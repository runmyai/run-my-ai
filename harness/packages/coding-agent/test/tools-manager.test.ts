import type * as ChildProcess from "node:child_process";
import { spawnSync } from "node:child_process";
import type * as Os from "node:os";
import { platform } from "os";
import { afterEach, describe, expect, it, vi } from "vitest";
import { ensureTool, getToolPath, type ToolStatus } from "../src/utils/tools-manager.ts";

vi.mock("os", async (importOriginal) => {
	const actual = await importOriginal<typeof Os>();
	return {
		...actual,
		platform: vi.fn(() => "linux"),
	};
});

vi.mock("child_process", async (importOriginal) => {
	const actual = await importOriginal<typeof ChildProcess>();
	return {
		...actual,
		spawnSync: vi.fn(() => ({ error: new Error("not found") })),
	};
});

afterEach(() => {
	vi.mocked(platform).mockReturnValue("linux");
	vi.mocked(spawnSync).mockReturnValue({ error: new Error("not found") } as never);
});

describe("getToolPath", () => {
	it("returns the binary found on PATH", () => {
		vi.mocked(spawnSync).mockReturnValue({ error: undefined, status: 0 } as never);

		expect(getToolPath("fd")).toBe("fd");
		expect(getToolPath("rg")).toBe("rg");
	});

	it("falls back to fdfind when fd is not on PATH", () => {
		vi.mocked(spawnSync).mockImplementation(((command: string) =>
			command === "fdfind" ? { error: undefined, status: 0 } : { error: new Error("not found") }) as never);

		expect(getToolPath("fd")).toBe("fdfind");
		expect(getToolPath("rg")).toBeNull();
	});

	it("returns null when the tool is not on PATH", () => {
		expect(getToolPath("fd")).toBeNull();
		expect(getToolPath("rg")).toBeNull();
	});
});

describe("ensureTool", () => {
	it("returns the PATH binary without reporting a status", async () => {
		vi.mocked(spawnSync).mockReturnValue({ error: undefined, status: 0 } as never);
		const statuses: ToolStatus[] = [];

		expect(await ensureTool("rg", (status) => statuses.push(status))).toBe("rg");
		expect(statuses).toEqual([]);
	});

	it("reports a clear install message when the tool is missing", async () => {
		const statuses: ToolStatus[] = [];
		const consoleLog = vi.spyOn(console, "log").mockImplementation(() => {});

		const result = await ensureTool("fd", (status) => statuses.push(status));

		expect(result).toBeUndefined();
		expect(statuses).toEqual([
			{
				type: "warning",
				message:
					"fd not found. Install fd with your system package manager and ensure `fd` (or `fdfind` on Debian/Ubuntu) is on PATH.",
			},
		]);
		expect(consoleLog).not.toHaveBeenCalled();
		consoleLog.mockRestore();
	});

	it("reports the ripgrep install message when rg is missing", async () => {
		const statuses: ToolStatus[] = [];

		expect(await ensureTool("rg", (status) => statuses.push(status))).toBeUndefined();
		expect(statuses).toEqual([
			{
				type: "warning",
				message: "ripgrep not found. Install ripgrep with your system package manager and ensure `rg` is on PATH.",
			},
		]);
	});

	it("points Termux users at pkg install", async () => {
		vi.mocked(platform).mockReturnValue("android");
		const statuses: ToolStatus[] = [];

		expect(await ensureTool("fd", (status) => statuses.push(status))).toBeUndefined();
		expect(statuses).toEqual([{ type: "warning", message: "fd not found. Install with: pkg install fd" }]);
	});
});
