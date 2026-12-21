import { createHash } from "node:crypto";
import {
	chmodSync,
	lstatSync,
	mkdirSync,
	readdirSync,
	rmSync,
	statSync,
	symlinkSync,
	unlinkSync,
	writeFileSync,
} from "node:fs";
import { dirname, isAbsolute, join, resolve, sep } from "node:path";
import { type ShadowSnapshots, SNAPSHOT_MAX_FILE_BYTES } from "./snapshots.ts";

/** The git blob id of [content] (what a snapshot tree stores for the path). */
export function gitBlobSha1(content: Buffer): string {
	return createHash("sha1").update(`blob ${content.length}\0`).update(content).digest("hex");
}

export type RestoreStatus = "restored" | "deleted" | "refused" | "absent";

function currentEntry(full: string): { size: number; symlink: boolean } | "missing" | "refused" {
	let st: ReturnType<typeof lstatSync>;
	try {
		st = lstatSync(full);
	} catch {
		return "missing";
	}
	if (st.isSymbolicLink()) return { size: st.size, symlink: true };
	if (!st.isFile()) return "refused";
	return { size: st.size, symlink: false };
}

/**
 * Whether any parent directory of [full] (from [root] down to the leaf's
 * folder) is a symlink. Restores refuse through linked parents: writing
 * there could land outside the folder the snapshot belongs to.
 */
function hasSymlinkParent(root: string, full: string): boolean {
	const rel = full.startsWith(root + sep) ? full.slice(root.length + 1) : full;
	const parts = rel.split(sep).filter((x) => x.length > 0);
	let current = root;
	for (let i = 0; i < parts.length - 1; i++) {
		current = join(current, parts[i]!);
		try {
			if (lstatSync(current).isSymbolicLink()) return true;
		} catch {
			return false; // missing from here down: nothing linked below an absent folder
		}
	}
	return false;
}

/** Whether any parent directory of [full] from the filesystem root down is a symlink. */
function _hasSymlinkAncestor(full: string): boolean {
	const parts = resolve(full)
		.split(sep)
		.filter((x) => x.length > 0);
	let current: string = sep;
	for (let i = 0; i < parts.length - 1; i++) {
		current = join(current, parts[i]!);
		try {
			if (lstatSync(current).isSymbolicLink()) return true;
		} catch {
			return false;
		}
	}
	return false;
}

/**
 * Creates [dir] component by component from [root] down, refusing (false)
 * when any existing component is a symlink or not a directory — a recursive
 * mkdir through a swapped-in link would create directories in its target
 * before any later check could refuse. [root] itself is trusted (the
 * canonical work tree, resp. an ancestor chain already checked).
 */
function ensureParentsNoSymlink(root: string, dir: string): boolean {
	const absRoot = resolve(root);
	const absDir = resolve(dir);
	const rootPrefix = absRoot.endsWith(sep) ? absRoot : absRoot + sep;
	const rel = absDir === absRoot ? "" : absDir.startsWith(rootPrefix) ? absDir.slice(rootPrefix.length) : "";
	const parts = rel.split(sep).filter((x) => x.length > 0);
	let current = absRoot;
	try {
		if (!lstatSync(current).isDirectory() || lstatSync(current).isSymbolicLink()) return false;
	} catch {
		return false;
	}
	for (const part of parts) {
		current = join(current, part);
		try {
			const st = lstatSync(current);
			if (st.isSymbolicLink() || !st.isDirectory()) return false;
		} catch {
			try {
				mkdirSync(current);
			} catch {
				return false;
			}
		}
	}
	return true;
}

/** Removes [full] when it is a symlink (never its target), so a following write cannot go through it. */
function unlinkLeafIfSymlink(full: string): void {
	try {
		if (lstatSync(full).isSymbolicLink()) unlinkSync(full);
	} catch {}
}

/**
 * Put one work-tree path back to its state at [targetCommit] (or delete
 * it when absent there). Anything over the size limit — now or in the
 * target — is refused and never touched, as is any path whose parent
 * chain passes through a symlink; a symlinked leaf is unlinked first,
 * never written through. Bytes come back through git's filters
 * (`readBlobFiltered`), so CRLF/LFS content returns as the user's bytes.
 */
export function restoreSnapshotPath(
	repo: ShadowSnapshots,
	targetCommit: string | undefined,
	relPath: string,
): RestoreStatus {
	if (isAbsolute(relPath) || relPath.split(/[\\/]/).includes("..")) return "refused";
	const full = join(repo.workTree, relPath);
	if (hasSymlinkParent(repo.workTree, full)) return "refused";
	const current = currentEntry(full);
	const treeEntry =
		targetCommit && repo.hasCommit(targetCommit) ? repo.treeFiles(targetCommit).get(relPath) : undefined;
	if (treeEntry) {
		if (treeEntry.size > SNAPSHOT_MAX_FILE_BYTES) return "refused";
		if (current !== "missing" && (current === "refused" || current.size > SNAPSHOT_MAX_FILE_BYTES)) return "refused";
		const bytes = targetCommit ? repo.readBlobFiltered(targetCommit, relPath) : undefined;
		if (bytes === undefined || bytes.length > SNAPSHOT_MAX_FILE_BYTES) return "refused";
		if (!ensureParentsNoSymlink(repo.workTree, dirname(full))) return "refused";
		if (hasSymlinkParent(repo.workTree, full)) return "refused";
		unlinkLeafIfSymlink(full);
		if (treeEntry.mode === "120000") {
			try {
				unlinkSync(full);
			} catch {}
			symlinkSync(bytes.toString("utf8"), full);
			return "restored";
		}
		writeFileSync(full, bytes);
		try {
			chmodSync(full, treeEntry.mode === "100755" ? 0o755 : 0o644);
		} catch {}
		return "restored";
	}
	if (current === "missing") return "absent";
	if (current === "refused" || current.size > SNAPSHOT_MAX_FILE_BYTES) return "refused";
	unlinkSync(full);
	return "deleted";
}

export interface UndoChatStore {
	chatId: string;
	undoDir: string;
	sizeBytes: number;
	lastSnapshotAt: number;
}

function dirUsage(dir: string): { size: number; last: number } {
	let size = 0;
	let last = 0;
	const walk = (d: string): void => {
		let names: string[];
		try {
			names = readdirSync(d);
		} catch {
			return;
		}
		for (const name of names) {
			const full = join(d, name);
			let st: ReturnType<typeof statSync>;
			try {
				st = statSync(full);
			} catch {
				continue;
			}
			last = Math.max(last, st.mtimeMs);
			if (st.isDirectory()) walk(full);
			else if (st.isFile()) size += st.size;
		}
	};
	walk(dir);
	return { size, last };
}

/** Every chat's undo store under [undoRoot], sized and timestamped. */
export function scanUndoChats(undoRoot: string): UndoChatStore[] {
	const stores: UndoChatStore[] = [];
	try {
		for (const name of readdirSync(undoRoot)) {
			const undoDir = join(undoRoot, name);
			const usage = dirUsage(undoDir);
			stores.push({ chatId: name, undoDir, sizeBytes: usage.size, lastSnapshotAt: usage.last });
		}
	} catch {}
	return stores;
}

/**
 * Evict whole chats' stores oldest-first (by last snapshot time) until
 * the total is under [limitBytes]; the open chat is never evicted.
 * Returns the removed chat ids.
 */
export function pruneUndoChats(chats: readonly UndoChatStore[], limitBytes: number, keepChatId: string): string[] {
	let total = chats.reduce((sum, c) => sum + c.sizeBytes, 0);
	const removed: string[] = [];
	const oldestFirst = [...chats].sort(
		(a, b) => a.lastSnapshotAt - b.lastSnapshotAt || a.chatId.localeCompare(b.chatId),
	);
	for (const chat of oldestFirst) {
		if (total <= limitBytes) break;
		if (chat.chatId === keepChatId) continue;
		rmSync(chat.undoDir, { recursive: true, force: true });
		total -= chat.sizeBytes;
		removed.push(chat.chatId);
	}
	return removed;
}
