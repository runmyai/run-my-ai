import { lstatSync, readFileSync, readlinkSync } from "node:fs";
import { join, relative, sep } from "node:path";
import type { ChatMetaData } from "../../core/chat-meta.ts";
import type { SessionEntry } from "../../core/session-manager.ts";
import { gitBlobSha1 } from "../../core/undo/restores.ts";
import {
	ShadowSnapshots,
	SNAPSHOT_MAX_FILE_BYTES,
	snapshotRepoName,
	undoGitAvailable,
	undoTrackedFolders,
} from "../../core/undo/snapshots.ts";
import { isPathWithin } from "../../utils/paths.ts";
import { touchedFiles } from "./notes.ts";

// Wording from the approved harness texts, section 4 (after-undo line and
// changed-outside line), kept in this one place.
const undoLine = (files: string[]): string =>
	`The user undid some file changes (${capList(files)}). These files are back to how they were earlier in this chat.`;
const outsideHeading = "Changed outside this chat since you last saw them:";

/** The most of the changes one note shows: more than this is for the model to read itself. */
const MAX_LINES = 300;
const MAX_CHARS = 24_000;
/** ... and of the context: a small one must not fill up with them. */
const MAX_SHARE = 0.05;
const MAX_FILES = 30;

interface OutsideFile {
	path: string;
	/** As the note names it. */
	name: string;
	/** Its diff hunks; undefined when there is nothing to show (deleted, not text, too large). */
	hunks?: string;
	gone?: boolean;
}

const count = (n: number, what: string): string => `${n} line${n === 1 ? "" : "s"} ${what}`;

/** The changed files with what changed in them, as far as it fits; the rest by name. */
function outsideText(files: readonly OutsideFile[], contextWindow: number | undefined): string {
	let lines = MAX_LINES;
	let chars = Math.min(MAX_CHARS, (contextWindow ?? Number.POSITIVE_INFINITY) * MAX_SHARE * 3.6);
	const parts = files.slice(0, MAX_FILES).map(({ name, hunks, gone }) => {
		if (gone) return `${name} (deleted)`;
		if (!hunks) return `${name} (changed)`;
		const added = hunks.match(/^\+/gm)?.length ?? 0;
		const removed = hunks.match(/^-/gm)?.length ?? 0;
		const size = [
			added ? count(added, "added") : "",
			removed ? (added ? `${removed} removed` : count(removed, "removed")) : "",
		]
			.filter(Boolean)
			.join(", ");
		if (added + removed > lines || hunks.length > chars) return `${name} (${size}; too long to show here)`;
		lines -= added + removed;
		chars -= hunks.length;
		// (a fence longer than any in the text)
		const fence = "`".repeat(Math.max(3, ...[...hunks.matchAll(/`{3,}/g)].map((m) => m[0].length + 1)));
		return `${name} (${size})\n${fence}diff\n${hunks}\n${fence}`;
	});
	const rest = files.length - parts.length;
	return [outsideHeading, ...parts, ...(rest > 0 ? [`and ${rest} more files`] : [])].join("\n");
}

function capList(names: string[]): string {
	const shown = names.slice(0, 10);
	const rest = names.length - shown.length;
	return rest > 0 ? `${shown.join(", ")}, and ${rest} more` : shown.join(", ");
}

/** What one notice left in the chat file (every one counts, a later one over an earlier). */
export interface UndoNoticeMarker {
	/** The files it told as changed. */
	files: string[];
	/** The undo entries it covered. */
	undoEntryIds: string[];
	/** Per file: the version the model knows, and the copy (or, without one, the last copy of the folder) at that time. */
	seen: Record<string, { base: string; blob: string }>;
}

export interface UndoNotice {
	/** Empty when there is nothing to tell (files a rewind put back): the marker is still to be saved. */
	content: string;
	marker: UndoNoticeMarker;
}

/** The last answers of [versionOf], by file: a chat works on the same files step after step. */
const versions = new Map<string, { stamp: string; blob: string }>();

/** What [path] holds now, as a stored version's id; "missing", "size:..." or "link:..." when it is no such file. */
function versionOf(repo: ShadowSnapshots, repoDir: string, rel: string, path: string): string {
	try {
		const st = lstatSync(path);
		if (st.isSymbolicLink()) return `link:${readlinkSync(path)}`;
		if (!st.isFile() || st.size > SNAPSHOT_MAX_FILE_BYTES) return `size:${st.size}`;
		const key = `${repoDir}\0${path}`;
		const stamp = `${st.size}:${st.mtimeMs}:${st.ctimeMs}`;
		const known = versions.get(key);
		if (known?.stamp === stamp) return known.blob;
		// (through the same filters as the copies, so that the two compare)
		const blob = repo.store(rel, readFileSync(path));
		if (!blob) return `size:${st.size}`;
		if (versions.size > 5000) versions.clear();
		versions.set(key, { stamp, blob });
		return blob;
	} catch {
		return "missing";
	}
}

/**
 * The one notice for this call, when there is one: pending undos (from `runmyai-undo` entries rpc-mode appended at
 * restore time) folded with outside changes: files this chat touched that are no longer as the model last saw them. It
 * saw a file when a step of its own read or wrote it, when a copy of the folder was made after a step, and when a
 * change was told. The caller appends the marker (`runmyai-outside`), so the same change is never told twice.
 */
export function computeUndoNotice(input: {
	allEntries: readonly SessionEntry[];
	contextEntries: readonly SessionEntry[];
	cwd: string;
	meta: ChatMetaData;
	undoRoot: string;
	contextWindow?: number;
}): UndoNotice | undefined {
	const { allEntries, contextEntries, cwd, meta, undoRoot, contextWindow } = input;

	const seen = new Map<string, { base: string; blob: string }>();
	const reportedUndoIds = new Set<string>();
	/** (of chats from before `seen`: the content last told, by its plain hash) */
	let toldBefore: Record<string, unknown> = {};
	for (const entry of allEntries) {
		if (entry.type !== "custom" || entry.customType !== "runmyai-outside") continue;
		const data = entry.data as (Partial<UndoNoticeMarker> & { hashes?: Record<string, unknown> }) | undefined;
		if (!data || typeof data !== "object") continue;
		if (data.hashes) toldBefore = data.hashes;
		for (const [path, version] of Object.entries(data.seen ?? {})) seen.set(path, version);
		for (const id of data.undoEntryIds ?? []) reportedUndoIds.add(id);
	}

	const undoneFiles: string[] = [];
	const toldFiles: string[] = [];
	const pendingUndoIds: string[] = [];
	for (const entry of allEntries) {
		if (entry.type !== "custom" || entry.customType !== "runmyai-undo" || reportedUndoIds.has(entry.id)) continue;
		const data = entry.data as Record<string, unknown> | undefined;
		if (!data || !Array.isArray(data.files)) continue;
		for (const f of data.files as unknown[]) {
			if (typeof f !== "string") continue;
			if (!undoneFiles.includes(f)) undoneFiles.push(f);
			if (data.told !== false && !toldFiles.includes(f)) toldFiles.push(f);
		}
		pendingUndoIds.push(entry.id);
	}

	const nowSeen: UndoNoticeMarker["seen"] = {};
	const outside: OutsideFile[] = [];
	if (undoGitAvailable()) {
		const folders = undoTrackedFolders({
			cwd,
			mainFolder: meta.mainFolder,
			extraFolders: meta.extraFolders,
			kind: meta.kind,
		});
		// (the step right before this call; a message of the user after it means that time has passed)
		const lastReply = contextEntries.findLastIndex(
			(e) => e.type === "message" && (e.message.role === "assistant" || e.message.role === "user"),
		);
		const justTouched = new Set(touchedFiles(contextEntries.slice(Math.max(0, lastReply)), cwd).map((f) => f.path));
		const repos = new Map<
			string,
			{ repo: ShadowSnapshots; dir: string; last: string; tree: Map<string, { sha: string }> }
		>();
		for (const { path } of touchedFiles(contextEntries, cwd)) {
			const folder = folders.filter((f) => isPathWithin(f, path)).sort((a, b) => b.length - a.length)[0];
			if (!folder) continue;
			let copies = repos.get(folder);
			if (!copies) {
				const dir = join(undoRoot, snapshotRepoName(folder));
				const repo = new ShadowSnapshots(dir, folder);
				const last = repo.lastCommit();
				copies = { repo, dir, last: last ?? "", tree: last ? repo.treeFiles(last) : new Map() };
				repos.set(folder, copies);
			}
			const { repo, dir, last, tree } = copies;
			const rel = relative(folder, path).split(sep).join("/");
			const copy = tree.get(rel)?.sha;
			const base = copy ?? `none:${last}`;
			const before = seen.get(path);
			const now = versionOf(repo, dir, rel, path);
			// (a newer copy than what was seen came with a step; a file without one is taken as it is after a step)
			const seenThen = before?.base === base ? before.blob : copy;
			if (seenThen !== now) nowSeen[path] = { base, blob: now };
			const known = justTouched.has(path) ? now : (seenThen ?? now);
			if (known === now || now.startsWith("link:")) continue;
			// Files an undo put back are told by its own line.
			if (undoneFiles.includes(path)) continue;
			if (toldBefore[path] !== undefined && now !== "missing" && toldBefore[path] === plainHash(path)) continue;
			const name = isPathWithin(cwd, path) ? relative(cwd, path).split(sep).join("/") : path;
			const both = [known, now].every((version) => /^[0-9a-f]{40}$/.test(version));
			outside.push({ path, name, gone: now === "missing", hunks: both ? hunksOf(repo, known, now) : undefined });
		}
	}

	if (outside.length === 0 && pendingUndoIds.length === 0 && Object.keys(nowSeen).length === 0) return undefined;
	const lines: string[] = [];
	if (toldFiles.length > 0) lines.push(undoLine(toldFiles));
	if (outside.length > 0) lines.push(outsideText(outside, contextWindow));
	return {
		content: lines.join("\n\n"),
		marker: { files: outside.map(({ path }) => path), undoEntryIds: pendingUndoIds, seen: nowSeen },
	};
}

function hunksOf(repo: ShadowSnapshots, from: string, to: string): string | undefined {
	try {
		return repo.hunks(from, to);
	} catch {
		return undefined;
	}
}

function plainHash(path: string): string | undefined {
	try {
		return gitBlobSha1(readFileSync(path));
	} catch {
		return undefined;
	}
}
