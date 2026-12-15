import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import {
	chmodSync,
	existsSync,
	lstatSync,
	mkdirSync,
	readdirSync,
	readFileSync,
	rmSync,
	statSync,
	symlinkSync,
	unlinkSync,
	writeFileSync,
} from "node:fs";
import { dirname, isAbsolute, join } from "node:path";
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
 * Put one work-tree path back to its state at [targetCommit] (or delete
 * it when absent there). Anything over the size limit — now or in the
 * target — is refused and never touched.
 */
export function restoreSnapshotPath(
	repo: ShadowSnapshots,
	targetCommit: string | undefined,
	relPath: string,
): RestoreStatus {
	const full = join(repo.workTree, relPath);
	const current = currentEntry(full);
	const treeEntry =
		targetCommit && repo.hasCommit(targetCommit) ? repo.treeFiles(targetCommit).get(relPath) : undefined;
	if (treeEntry) {
		if (treeEntry.size > SNAPSHOT_MAX_FILE_BYTES) return "refused";
		if (current !== "missing" && (current === "refused" || current.size > SNAPSHOT_MAX_FILE_BYTES)) return "refused";
		const bytes = targetCommit ? repo.readBlob(targetCommit, relPath) : undefined;
		if (bytes === undefined) return "refused";
		mkdirSync(dirname(full), { recursive: true });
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

/** One line of the helper's outside-backup manifest (`<backupDir>/manifest.jsonl`). */
export interface ManifestLine {
	path: string;
	jobId: string;
	at: number;
	seq: number;
	existed: boolean;
	mode?: number;
	sizeBytes: number;
	backup: string | null;
	skipped?: string;
}

/** The manifest lines in [backupDir], in order; damaged lines are skipped. */
export function readManifest(backupDir: string): ManifestLine[] {
	let text: string;
	try {
		text = readFileSync(join(backupDir, "manifest.jsonl"), "utf8");
	} catch {
		return [];
	}
	const lines: ManifestLine[] = [];
	for (const raw of text.split("\n")) {
		if (!raw.trim()) continue;
		try {
			const value = JSON.parse(raw) as Record<string, unknown>;
			if (
				typeof value.path !== "string" ||
				typeof value.jobId !== "string" ||
				typeof value.existed !== "boolean" ||
				(typeof value.backup !== "string" && value.backup !== null)
			) {
				continue;
			}
			lines.push({
				path: value.path,
				jobId: value.jobId,
				at: typeof value.at === "number" ? value.at : 0,
				seq: typeof value.seq === "number" ? value.seq : 0,
				existed: value.existed,
				mode: typeof value.mode === "number" ? value.mode : undefined,
				sizeBytes: typeof value.sizeBytes === "number" ? value.sizeBytes : 0,
				backup: value.backup as string | null,
				skipped: typeof value.skipped === "string" ? value.skipped : undefined,
			});
		} catch {}
	}
	return lines;
}

/**
 * Put one outside path back from its manifest backup (or delete it when
 * the job created it). Skipped lines (too-large, copy-failed) and
 * anything oversized now are refused and never touched.
 */
export function restoreOutsideLine(line: ManifestLine, backupDir: string): RestoreStatus {
	if (line.skipped || !isAbsolute(line.path)) return "refused";
	const current = currentEntry(line.path);
	if (!line.existed) {
		if (current === "missing") return "absent";
		if (current === "refused" || current.size > SNAPSHOT_MAX_FILE_BYTES) return "refused";
		unlinkSync(line.path);
		return "deleted";
	}
	if (!line.backup) return "refused";
	if (current !== "missing" && (current === "refused" || current.size > SNAPSHOT_MAX_FILE_BYTES)) return "refused";
	let bytes: Buffer;
	try {
		bytes = readFileSync(join(backupDir, line.backup));
	} catch {
		return "refused";
	}
	if (bytes.length > SNAPSHOT_MAX_FILE_BYTES) return "refused";
	mkdirSync(dirname(line.path), { recursive: true });
	writeFileSync(line.path, bytes);
	if (line.mode !== undefined) {
		try {
			chmodSync(line.path, line.mode & 0o7777);
		} catch {}
	}
	return "restored";
}

/** A text diff between two files outside any repo (backup vs current); undefined for binary/oversized. */
export function diffNoIndex(aPath: string | null, bPath: string | null): string | undefined {
	const check = (p: string | null): Buffer | undefined => {
		if (!p) return undefined;
		try {
			const st = statSync(p);
			if (!st.isFile() || st.size > SNAPSHOT_MAX_FILE_BYTES) return undefined;
			const bytes = readFileSync(p);
			return bytes.includes(0) ? undefined : bytes;
		} catch {
			return undefined;
		}
	};
	const a = aPath ? check(aPath) : Buffer.alloc(0);
	const b = bPath ? check(bPath) : Buffer.alloc(0);
	const aMissing = aPath !== null && a === undefined;
	const bMissing = bPath !== null && b === undefined;
	if (aMissing || bMissing) return undefined;
	const r = spawnSync("git", ["diff", "--no-index", "--", aPath ?? "/dev/null", bPath ?? "/dev/null"], {
		encoding: "utf8",
		maxBuffer: 128 * 1024 * 1024,
	});
	return r.stdout?.trim() ? r.stdout : undefined;
}

export interface UndoChatStore {
	chatId: string;
	undoDir: string;
	backupDir?: string;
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

/** Every chat's undo store under [undoRoot] (plus its backups dir when known), sized and timestamped. */
export function scanUndoChats(undoRoot: string, backupDirByChat: ReadonlyMap<string, string>): UndoChatStore[] {
	const byChat = new Map<string, UndoChatStore>();
	const add = (chatId: string, undoDir: string, backupDir: string | undefined): void => {
		const undo = existsSync(undoDir) ? dirUsage(undoDir) : { size: 0, last: 0 };
		const backups = backupDir && existsSync(backupDir) ? dirUsage(backupDir) : { size: 0, last: 0 };
		byChat.set(chatId, {
			chatId,
			undoDir,
			backupDir,
			sizeBytes: undo.size + backups.size,
			lastSnapshotAt: Math.max(undo.last, backups.last),
		});
	};
	try {
		for (const name of readdirSync(undoRoot)) {
			add(name, join(undoRoot, name), backupDirByChat.get(name));
		}
	} catch {}
	for (const [chatId, backupDir] of backupDirByChat) {
		if (!byChat.has(chatId)) add(chatId, join(undoRoot, chatId), backupDir);
	}
	return [...byChat.values()];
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
		if (chat.backupDir) rmSync(chat.backupDir, { recursive: true, force: true });
		total -= chat.sizeBytes;
		removed.push(chat.chatId);
	}
	return removed;
}
