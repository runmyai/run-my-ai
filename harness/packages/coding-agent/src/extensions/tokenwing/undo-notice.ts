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
const outsideLine = (files: string[]): string =>
	`Changed outside this chat since you last saw them: ${capList(files)}. Continue with the current versions of these files.`;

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
}): UndoNotice | undefined {
	const { allEntries, contextEntries, cwd, meta, undoRoot } = input;

	const changed = new Map<string, string>();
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
			if (treeEntry.mode !== "120000" && token !== "missing" && !token.startsWith("size:")) {
				// Compare like with like: hash the current bytes through the same
				// clean filter (autocrlf/LFS) the snapshot stored, not raw bytes.
				let filtered: string | undefined;
				try {
					filtered = repo.filteredBlobSha(rel, readFileSync(file.path));
				} catch {}
				if ((filtered ?? token) !== treeEntry.sha) changed.set(file.path, token);
			} else if (token !== treeEntry.sha) {
				changed.set(file.path, token);
			}
		}
	}

	let reportedHashes: Record<string, string> = {};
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
		}
		if (Array.isArray(data.undoEntryIds)) {
			for (const id of data.undoEntryIds as unknown[]) {
				if (typeof id === "string") reportedUndoIds.add(id);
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
	const lines: string[] = [];
	if (toldFiles.length > 0) lines.push(undoLine(toldFiles));
	if (outsideToReport.length > 0) lines.push(outsideLine(outsideToReport));
	return {
		content: lines.join(" "),
		marker: {
			files: outsideToReport,
			hashes: Object.fromEntries(changed),
			undoEntryIds: [...reportedUndoIds, ...pendingUndoIds],
		},
	};
}
