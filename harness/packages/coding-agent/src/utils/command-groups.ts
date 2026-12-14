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
 */

import { readFileSync, renameSync, writeFileSync } from "node:fs";
import { join } from "node:path";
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

function readRecords(file: string): CommandGroupRecord[] {
	try {
		const parsed = JSON.parse(readFileSync(file, "utf8")) as unknown;
		if (!Array.isArray(parsed)) return [];
		return parsed.filter(
			(entry): entry is CommandGroupRecord =>
				typeof entry === "object" &&
				entry !== null &&
				typeof (entry as { pid?: unknown }).pid === "number" &&
				typeof (entry as { startTime?: unknown }).startTime === "number",
		);
	} catch {
		return [];
	}
}

function writeRecords(file: string, records: CommandGroupRecord[]): void {
	try {
		const tmp = `${file}.tmp-${process.pid}`;
		writeFileSync(tmp, JSON.stringify(records), "utf8");
		renameSync(tmp, file);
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
	const records = readRecords(file).filter((r) => r.pid !== pid);
	records.push({ pid, startTime });
	writeRecords(file, records);
}

/** Drop a command group from the record (its command ended). */
export function unrecordCommandGroup(
	pid: number,
	agentDir: string = getAgentDir(),
	platform: string = process.platform,
): void {
	if (platform !== "linux") return;
	const file = commandGroupsPath(agentDir);
	const records = readRecords(file).filter((r) => r.pid !== pid);
	writeRecords(file, records);
}

/** Every recorded command group (for the app’s cleanup; exported for tests). */
export function readCommandGroups(agentDir: string = getAgentDir()): CommandGroupRecord[] {
	return readRecords(commandGroupsPath(agentDir));
}

/** Whether [pid] still is the process recorded with [startTime] (not a reused pid). */
export function isSameProcess(pid: number, startTime: number, platform: string = process.platform): boolean {
	return readProcessStartTime(pid, platform) === startTime;
}
