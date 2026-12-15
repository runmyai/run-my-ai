// The set_safety / permission_response RPC wiring, against a real harness
// process (no helper configured, no model): a valid snapshot is accepted,
// a malformed one is refused, and an answer for an unknown permission id
// is dropped with a stderr line while the process stays alive.

import { type ChildProcess, spawn } from "node:child_process";
import { mkdirSync, mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";
import { afterEach, describe, expect, it } from "vitest";

const here = dirname(fileURLToPath(import.meta.url));
const cliPath = resolve(here, "../src/cli.ts");
const sourceResolverUrl = pathToFileURL(resolve(here, "../src/experimental/source-resolver.ts")).href;

describe("safety RPC commands", () => {
	let child: ChildProcess | undefined;
	let tmp: string | undefined;
	let lines: Array<Record<string, unknown>>;
	let stderrText: string;

	async function startHarness(): Promise<void> {
		tmp = mkdtempSync(join(tmpdir(), "runmyai-rpc-safety-"));
		const project = join(tmp, "project");
		mkdirSync(project, { recursive: true });
		mkdirSync(join(tmp, "home"), { recursive: true });
		const env: NodeJS.ProcessEnv = {
			...process.env,
			PI_OFFLINE: "1",
			HOME: join(tmp, "home"),
			PI_CODING_AGENT_DIR: join(tmp, "agent"),
			TMPDIR: tmp,
		};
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
		if (tmp) rmSync(tmp, { recursive: true, force: true });
		tmp = undefined;
	});

	it("a minimal set_safety with only the undo fields keeps the other fields' last values", async () => {
		await startHarness();
		send({
			id: "s1",
			type: "set_safety",
			sessionId: "sess-x",
			mode: "full",
			switches: Array(16).fill("free"),
			offline: false,
			alwaysAllow: [{ kind: "website", value: "example.com" }],
		});
		await waitFor(() => lines.some((l) => l.id === "s1" && l.success === true), "full set_safety response");

		send({ id: "s2", type: "set_safety", sessionId: "sess-x", undoLimitBytes: 100, undoSkipPatterns: ["build/"] });
		await waitFor(() => lines.some((l) => l.id === "s2"), "minimal set_safety response");
		expect(lines.find((l) => l.id === "s2")).toMatchObject({
			type: "response",
			command: "set_safety",
			success: true,
			data: { sessionId: "sess-x", mode: "full" },
		});
	}, 90_000);

	it("accepts a snapshot, refuses a malformed one, drops unknown answers", async () => {
		await startHarness();
		send({
			id: "s1",
			type: "set_safety",
			sessionId: "sess-x",
			mode: "full",
			switches: Array(16).fill("free"),
			offline: false,
			alwaysAllow: [],
		});
		await waitFor(() => lines.some((l) => l.id === "s1"), "set_safety response");
		expect(lines.find((l) => l.id === "s1")).toMatchObject({
			type: "response",
			command: "set_safety",
			success: true,
			data: { sessionId: "sess-x", mode: "full", pending: [] },
		});

		send({
			id: "s2",
			type: "set_safety",
			mode: "full",
			switches: ["free"],
			offline: false,
			alwaysAllow: [],
		});
		await waitFor(() => lines.some((l) => l.id === "s2"), "invalid set_safety response");
		expect(lines.find((l) => l.id === "s2")).toMatchObject({ command: "set_safety", success: false });

		send({ type: "permission_response", id: "ghost:1", decision: "deny" });
		await waitFor(() => stderrText.includes("ghost:1"), "unknown-answer stderr line");

		send({ id: "s3", type: "get_state" });
		await waitFor(() => lines.some((l) => l.id === "s3" && l.success === true), "get_state response");
	}, 90_000);
});
