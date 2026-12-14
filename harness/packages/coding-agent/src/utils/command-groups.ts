/**
 * Durable record of detached command process groups the harness starts for
 * the model or the user (the bash/powershell tools).
 *
 * Pi starts those commands detached (their own process group) so a long
 * command cannot block shutdown. A normal harness stop ends them via
 * `killTrackedDetachedChildren`, but a crash (kill -9) cannot: the groups
 * would outlive the harness. The app reads this record on harness exit and
 * at startup and ends every recorded group that is still the same process,
 * so nothing Pi started for a chat outlives Pi. The pid is guarded by the
 * process start time from /proc so a reused pid is never killed.
 *
 * The record is append-only: one JSON object per line
 * (`{"pid":N,"startTime":T}` to add, `{"pid":N,"startTime":null}` to
 * remove), folded in order by readers. Appending never rewrites what
 * another writer (the app's cleanup, in its own process) may have added
 * meanwhile, so concurrent starts/ends cannot lose entries the way a
 * whole-file read-modify-write could. A legacy whole-file JSON array is
 * still read. Past [`MAX_RECORD_LINES`] lines the harness rewrites the
 * folded survivors only.
 */

import { appendFileSync, mkdirSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { getAgentDir } from "../config.ts";

export interface CommandGroupRecord {
	pid: number;
	/** jiffies field 22 of /proc/<pid>/stat at spawn time. */
	startTime: number;
}

export function commandGroupsPath(agentDir: string = getAgentDir()): string {
	return join(agentDir, "command-groups.json");
}

/** The /proc start time (field 22) of [pid], or undefined when it cannot be read (non-Linux, gone). */
export function readProcessStartTime(pid: number, platform: string = process.platform): number | undefined {
	if (platform !== "linux") return undefined;
	try {
		const stat = readFileSync(`/proc/${pid}/stat`, "utf8");
		// comm may contain spaces/parens; fields after the closing paren start at state (field 3).
		const close = stat.lastIndexOf(")");
		if (close < 0) return undefined;
		const rest = stat.slice(close + 2).split(" ");
		// rest[0] is field 3 (state); field 22 (starttime) is rest[19].
		const value = Number(rest[19]);
		return Number.isFinite(value) ? value : undefined;
	} catch {
		return undefined;
	}
}

/** Append-only lines past this count are compacted to the folded survivors. */
const MAX_RECORD_LINES = 1000;

/** Folds record lines in order: an add sets its pid's entry, a null startTime removes it. */
function foldRecords(text: string): { records: CommandGroupRecord[]; lines: number } {
	const byPid = new Map<number, CommandGroupRecord>();
	let lines = 0;
	for (const line of text.split("\n")) {
		const trimmed = line.trim();
		if (!trimmed) continue;
		lines++;
		let parsed: unknown;
		try {
			parsed = JSON.parse(trimmed);
		} catch {
			continue; // Damaged line: skip it, keep the rest.
		}
		const apply = (entry: unknown): void => {
			if (typeof entry !== "object" || entry === null) return;
			const pid = (entry as { pid?: unknown }).pid;
			if (typeof pid !== "number") return;
			const startTime = (entry as { startTime?: unknown }).startTime;
			if (startTime === null) byPid.delete(pid);
			else if (typeof startTime === "number") byPid.set(pid, { pid, startTime });
		};
		if (Array.isArray(parsed)) parsed.forEach(apply);
		else apply(parsed);
	}
	return { records: [...byPid.values()], lines };
}

function readFolded(file: string): { records: CommandGroupRecord[]; lines: number } {
	try {
		return foldRecords(readFileSync(file, "utf8"));
	} catch {
		return { records: [], lines: 0 };
	}
}

function appendRecord(file: string, entry: { pid: number; startTime: number | null }): void {
	try {
		mkdirSync(dirname(file), { recursive: true });
		// A legacy/damaged file may not end with a newline; never glue lines together.
		let prefix = "";
		try {
			const existing = readFileSync(file, "utf8");
			if (existing && !existing.endsWith("\n")) prefix = "\n";
		} catch {
			// No file yet.
		}
		appendFileSync(file, `${prefix}${JSON.stringify(entry)}\n`, "utf8");
		const folded = readFolded(file);
		if (folded.lines > MAX_RECORD_LINES) {
			const tmp = `${file}.tmp-${process.pid}`;
			const body = folded.records.map((r) => JSON.stringify(r)).join("\n");
			writeFileSync(tmp, body ? `${body}\n` : "", "utf8");
			renameSync(tmp, file);
		}
	} catch {
		// Best-effort: the in-memory tracking still covers a normal stop.
	}
}

/** Record a just-started detached command group (the spawn pid becomes its group id). */
export function recordCommandGroup(
	pid: number,
	agentDir: string = getAgentDir(),
	platform: string = process.platform,
): void {
	if (platform === "win32") return;
	const startTime = readProcessStartTime(pid, platform);
	if (startTime === undefined) return;
	const file = commandGroupsPath(agentDir);
	appendRecord(file, { pid, startTime });
}

/** Drop a command group from the record (its command ended). */
export function unrecordCommandGroup(
	pid: number,
	agentDir: string = getAgentDir(),
	platform: string = process.platform,
): void {
	if (platform !== "linux") return;
	const file = commandGroupsPath(agentDir);
	appendRecord(file, { pid, startTime: null });
}

/** Every recorded command group (for the app’s cleanup; exported for tests). */
export function readCommandGroups(agentDir: string = getAgentDir()): CommandGroupRecord[] {
	return readFolded(commandGroupsPath(agentDir)).records;
}

/** Whether [pid] still is the process recorded with [startTime] (not a reused pid). */
export function isSameProcess(pid: number, startTime: number, platform: string = process.platform): boolean {
	return readProcessStartTime(pid, platform) === startTime;
}
