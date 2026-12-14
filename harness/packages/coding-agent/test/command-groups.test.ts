import { spawn } from "node:child_process";
import { existsSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, describe, expect, it } from "vitest";
import {
	commandGroupsPath,
	isSameProcess,
	readCommandGroups,
	readProcessStartTime,
	recordCommandGroup,
	unrecordCommandGroup,
} from "../src/utils/command-groups.ts";

const agentDirs: string[] = [];
const childPids: number[] = [];

function makeAgentDir(): string {
	const dir = mkdtempSync(join(tmpdir(), "pi-command-groups-"));
	agentDirs.push(dir);
	return dir;
}

/** Starts a detached `sleep` (its own process group, like the bash tool's commands). */
function spawnSleeper(seconds = 30): number {
	const child = spawn("sleep", [String(seconds)], { detached: true, stdio: "ignore" });
	const pid = child.pid;
	if (pid === undefined) throw new Error("sleep did not start");
	childPids.push(pid);
	child.unref();
	return pid;
}

afterEach(() => {
	for (const pid of childPids.splice(0)) {
		try {
			process.kill(pid, "SIGKILL");
		} catch {
			// Already ended.
		}
	}
	for (const dir of agentDirs.splice(0)) {
		rmSync(dir, { recursive: true, force: true });
	}
});

describe("command-groups record", () => {
	it("records a detached command with its start time", () => {
		if (process.platform !== "linux") return;
		const dir = makeAgentDir();
		const pid = spawnSleeper();
		recordCommandGroup(pid, dir);
		const records = readCommandGroups(dir);
		expect(records).toEqual([{ pid, startTime: readProcessStartTime(pid) }]);
		expect(records[0]?.startTime).toBeTypeOf("number");
		expect(isSameProcess(pid, records[0]?.startTime ?? -1)).toBe(true);
		expect(isSameProcess(pid, (records[0]?.startTime ?? 0) + 1)).toBe(false);
	});

	it("removes the record when the command ends", () => {
		if (process.platform !== "linux") return;
		const dir = makeAgentDir();
		const pid = spawnSleeper();
		recordCommandGroup(pid, dir);
		expect(readCommandGroups(dir)).toHaveLength(1);
		unrecordCommandGroup(pid, dir);
		expect(readCommandGroups(dir)).toEqual([]);
	});

	it("handles a damaged record file", () => {
		if (process.platform !== "linux") return;
		const dir = makeAgentDir();
		const file = commandGroupsPath(dir);
		writeFileSync(file, "{not json", "utf8");
		expect(readCommandGroups(dir)).toEqual([]);
		writeFileSync(file, JSON.stringify([{ pid: "x" }, 42, null]), "utf8");
		expect(readCommandGroups(dir)).toEqual([]);
		// Recording over the damage recovers a valid record with just the new entry.
		const pid = spawnSleeper();
		expect(() => recordCommandGroup(pid, dir)).not.toThrow();
		expect(readCommandGroups(dir)).toEqual([{ pid, startTime: readProcessStartTime(pid) }]);
		expect(() => unrecordCommandGroup(pid, dir)).not.toThrow();
		expect(readCommandGroups(dir)).toEqual([]);
	});

	it("does nothing on non-Linux", () => {
		const dir = makeAgentDir();
		const pid = spawnSleeper();
		recordCommandGroup(pid, dir, "win32");
		recordCommandGroup(pid, dir, "darwin");
		expect(existsSync(commandGroupsPath(dir))).toBe(false);
		expect(readCommandGroups(dir)).toEqual([]);
		expect(readProcessStartTime(pid, "win32")).toBeUndefined();
		expect(readProcessStartTime(pid, "darwin")).toBeUndefined();
		if (process.platform === "linux") {
			recordCommandGroup(pid, dir);
			expect(readCommandGroups(dir)).toHaveLength(1);
			unrecordCommandGroup(pid, dir, "win32");
			expect(readCommandGroups(dir)).toHaveLength(1);
		}
	});
});
