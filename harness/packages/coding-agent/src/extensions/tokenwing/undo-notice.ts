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

/** What one reported notice persisted: the outside hashes and the undo entry ids it covered. */
export interface UndoNoticeMarker {
	files: string[];
	hashes: Record<string, string>;
	undoEntryIds: string[];
	/** Per path: the stored version the note went by and the one it told the model of, for the next change's diff. */
	seen?: Record<string, { base: string; blob: string }>;
}

export interface UndoNotice {
	/** Empty when there is nothing to tell (files a rewind put back): the marker is still to be saved. */
	content: string;
	marker: UndoNoticeMarker;
}

function currentToken(path: string): string | "missing" | "skip" {
	let st: ReturnType<typeof lstatSync>;
	try {
		st = lstatSync(path);
	} catch {
		return "missing";
	}
	if (st.isSymbolicLink()) {
		try {
			return gitBlobSha1(Buffer.from(readlinkSync(path), "utf8"));
		} catch {
			return "skip";
		}
	}
	if (!st.isFile()) return "skip";
	if (st.size > SNAPSHOT_MAX_FILE_BYTES) return `size:${st.size}`;
	try {
		return gitBlobSha1(readFileSync(path));
	} catch {
		return "missing";
	}
}

/**
 * The one notice for this call, when there is one: pending undos (from
 * `runmyai-undo` entries rpc-mode appended at restore time) folded with
 * outside changes — files this chat touched whose current state differs
 * from the last snapshot tree and was not already reported for that
 * exact change. The caller appends the marker (`runmyai-outside`) so
 * the same change is never reported twice.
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

	let reportedHashes: Record<string, string> = {};
	let seen: NonNullable<UndoNoticeMarker["seen"]> = {};
	const reportedUndoIds = new Set<string>();
	for (const entry of allEntries) {
		if (entry.type !== "custom" || entry.customType !== "runmyai-outside") continue;
		const data = entry.data as Record<string, unknown> | undefined;
		if (!data || typeof data !== "object") continue;
		if (data.hashes && typeof data.hashes === "object") {
			const hashes: Record<string, string> = {};
			for (const [k, v] of Object.entries(data.hashes as Record<string, unknown>)) {
				if (typeof v === "string") hashes[k] = v;
			}
			reportedHashes = hashes;
			seen = (data.seen as typeof seen | undefined) ?? {};
		}
		if (Array.isArray(data.undoEntryIds)) {
			for (const id of data.undoEntryIds as unknown[]) {
				if (typeof id === "string") reportedUndoIds.add(id);
			}
		}
	}
	// (changed, told, and now back as it was: news as well)
	const toldOther = (path: string, sha: string): boolean => seen[path]?.base === sha && seen[path].blob !== sha;
	const changed = new Map<string, string>();
	const stored = new Map<string, { repo: ShadowSnapshots; rel: string; sha: string; link: boolean }>();
	if (undoGitAvailable()) {
		const folders = undoTrackedFolders({
			cwd,
			mainFolder: meta.mainFolder,
			extraFolders: meta.extraFolders,
			kind: meta.kind,
		});
		for (const file of touchedFiles(contextEntries, cwd)) {
			const folder = folders.filter((f) => isPathWithin(f, file.path)).sort((a, b) => b.length - a.length)[0];
			if (!folder) continue;
			const repo = new ShadowSnapshots(join(undoRoot, snapshotRepoName(folder)), folder);
			const last = repo.lastCommit();
			if (!last) continue;
			const rel = relative(folder, file.path).split(sep).join("/");
			const treeEntry = repo.treeFiles(last).get(rel);
			// Touched but never in a snapshot (created since, or excluded):
			// the model's own or the user's new file, not an outside change.
			if (!treeEntry) continue;
			const token = currentToken(file.path);
			if (token === "skip") continue;
			stored.set(file.path, { repo, rel, sha: treeEntry.sha, link: treeEntry.mode === "120000" });
			if (treeEntry.mode !== "120000" && token !== "missing" && !token.startsWith("size:")) {
				// Compare like with like: hash the current bytes through the same
				// clean filter (autocrlf/LFS) the snapshot stored, not raw bytes.
				let filtered: string | undefined;
				try {
					filtered = repo.filteredBlobSha(rel, readFileSync(file.path));
				} catch {}
				if ((filtered ?? token) !== treeEntry.sha || toldOther(file.path, treeEntry.sha))
					changed.set(file.path, token);
			} else if (token !== treeEntry.sha) {
				changed.set(file.path, token);
			}
		}
	}

	const pendingOutside = [...changed.entries()]
		.filter(([path, token]) => reportedHashes[path] !== token)
		.map(([p]) => p);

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

	// Files an undo just put back differ from the pre-undo snapshot by design:
	// the undo line already explains them, so they are not outside changes too.
	const outsideToReport = pendingOutside.filter((path) => !undoneFiles.includes(path));
	if (outsideToReport.length === 0 && pendingUndoIds.length === 0) return undefined;
	const nowSeen = { ...seen };
	const outsideFiles = outsideToReport.map((path): OutsideFile => {
		const name = isPathWithin(cwd, path) ? relative(cwd, path).split(sep).join("/") : path;
		const token = changed.get(path)!;
		if (token === "missing") return { path, name, gone: true };
		const { repo, rel, sha, link } = stored.get(path)!;
		if (link || token.startsWith("size:")) return { path, name };
		try {
			// (told before and not copied since: from that version on)
			const from = seen[path]?.base === sha ? seen[path].blob : sha;
			const now = repo.changesFrom(from, rel, readFileSync(path));
			if (now) nowSeen[path] = { base: sha, blob: now.blob };
			return { path, name, hunks: now?.hunks };
		} catch {
			return { path, name };
		}
	});
	const lines: string[] = [];
	if (toldFiles.length > 0) lines.push(undoLine(toldFiles));
	if (outsideFiles.length > 0) lines.push(outsideText(outsideFiles, contextWindow));
	return {
		content: lines.join("\n\n"),
		marker: {
			files: outsideToReport,
			hashes: Object.fromEntries(changed),
			undoEntryIds: [...reportedUndoIds, ...pendingUndoIds],
			seen: nowSeen,
		},
	};
}
