// The set_chat_settings and store package RPC wiring, against a real harness
// process (no helper configured, no model): valid settings are accepted,
// malformed ones are refused, and the process stays alive.

import { type ChildProcess, spawn } from "node:child_process";
import { mkdirSync, mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";
import { afterEach, describe, expect, it } from "vitest";

const here = dirname(fileURLToPath(import.meta.url));
const cliPath = resolve(here, "../src/cli.ts");
const sourceResolverUrl = pathToFileURL(resolve(here, "../src/experimental/source-resolver.ts")).href;

describe("chat settings and store RPC commands", () => {
	let child: ChildProcess | undefined;
	let tmp: string | undefined;
	let lines: Array<Record<string, unknown>>;
	let stderrText: string;

	async function startHarness(options?: {
		env?: Record<string, string | undefined>;
		setup?: (dirs: { tmp: string; project: string; agentDir: string }) => void;
	}): Promise<void> {
		tmp = mkdtempSync(join(tmpdir(), "runmyai-rpc-settings-"));
		const project = join(tmp, "project");
		mkdirSync(project, { recursive: true });
		mkdirSync(join(tmp, "home"), { recursive: true });
		const agentDir = join(tmp, "agent");
		mkdirSync(agentDir, { recursive: true });
		const env: NodeJS.ProcessEnv = {
			...process.env,
			PI_OFFLINE: "1",
			HOME: join(tmp, "home"),
			PI_CODING_AGENT_DIR: agentDir,
			TMPDIR: tmp,
		};
		for (const [key, value] of Object.entries(options?.env ?? {})) {
			if (value === undefined) delete env[key];
			else env[key] = value;
		}
		options?.setup?.({ tmp, project, agentDir });
		delete env.RUNMYAI_TERM_HELPER;
		lines = [];
		stderrText = "";
		child = spawn(process.execPath, ["--import", sourceResolverUrl, cliPath, "--mode", "rpc"], {
			cwd: project,
			env,
			stdio: ["pipe", "pipe", "pipe"],
		});
		let buf = "";
		child.stdout?.setEncoding("utf8");
		child.stdout?.on("data", (chunk: string) => {
			buf += chunk;
			let idx = buf.indexOf("\n");
			while (idx >= 0) {
				const line = buf.slice(0, idx).trim();
				buf = buf.slice(idx + 1);
				if (line) {
					try {
						lines.push(JSON.parse(line) as Record<string, unknown>);
					} catch {
						// Non-JSON noise on stdout is not part of the protocol.
					}
				}
				idx = buf.indexOf("\n");
			}
		});
		child.stderr?.setEncoding("utf8");
		child.stderr?.on("data", (chunk: string) => {
			stderrText += chunk;
		});
	}

	function send(value: unknown): void {
		child?.stdin?.write(`${JSON.stringify(value)}\n`);
	}

	async function waitFor(predicate: () => boolean, what: string): Promise<void> {
		const deadline = Date.now() + 30_000;
		while (Date.now() < deadline) {
			if (predicate()) return;
			await new Promise((r) => setTimeout(r, 50));
		}
		throw new Error(`timed out waiting for ${what}; lines=${JSON.stringify(lines)} stderr=${stderrText}`);
	}

	afterEach(() => {
		child?.kill("SIGKILL");
		child = undefined;
		// (Windows lets go of its folder only once the program has ended)
		if (tmp) rmSync(tmp, { recursive: true, force: true, maxRetries: 20, retryDelay: 50 });
		tmp = undefined;
	});

	it("set_chat_settings takes the undo and skills fields, any of them absent", async () => {
		await startHarness();
		send({
			id: "s1",
			type: "set_chat_settings",
			sessionId: "sess-x",
			undoLimitBytes: 100,
			undoSkipPatterns: ["build/"],
		});
		await waitFor(() => lines.some((l) => l.id === "s1"), "set_chat_settings response");
		expect(lines.find((l) => l.id === "s1")).toMatchObject({
			type: "response",
			command: "set_chat_settings",
			success: true,
			data: { sessionId: "sess-x" },
		});
		send({ id: "s2", type: "set_chat_settings", sessionId: "sess-x", skillsDisabled: ["pdf"] });
		await waitFor(() => lines.some((l) => l.id === "s2"), "skills-only set_chat_settings response");
		expect(lines.find((l) => l.id === "s2")).toMatchObject({ command: "set_chat_settings", success: true });
	}, 90_000);

	it("refuses malformed settings and answers password commands for unknown jobs", async () => {
		await startHarness();
		send({ id: "s2", type: "set_chat_settings", undoLimitBytes: -1 });
		await waitFor(() => lines.some((l) => l.id === "s2"), "invalid set_chat_settings response");
		expect(lines.find((l) => l.id === "s2")).toMatchObject({ command: "set_chat_settings", success: false });
		send({ id: "s2a", type: "set_chat_settings", undoSkipPatterns: ["!keep"] });
		await waitFor(() => lines.some((l) => l.id === "s2a"), "negated skip pattern refused");
		expect(lines.find((l) => l.id === "s2a")).toMatchObject({ command: "set_chat_settings", success: false });

		send({ id: "s2b", type: "password_input", jobId: "ghost", value: "hunter2" });
		await waitFor(() => lines.some((l) => l.id === "s2b"), "password_input for an unknown job");
		expect(lines.find((l) => l.id === "s2b")).toMatchObject({ command: "password_input", success: false });

		send({ id: "s2c", type: "password_cancel", jobId: "ghost" });
		await waitFor(() => lines.some((l) => l.id === "s2c"), "password_cancel for an unknown job");
		expect(lines.find((l) => l.id === "s2c")).toMatchObject({ command: "password_cancel", success: true });

		send({ id: "s3", type: "get_state" });
		await waitFor(() => lines.some((l) => l.id === "s3" && l.success === true), "get_state response");
	}, 90_000);
});
