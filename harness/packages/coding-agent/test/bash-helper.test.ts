// The bash tool on the terminal helper: wait/background/abort rules against
// a fake helper socket, PATH/tool resolution, and one end-to-end run on the
// real helper binary (skipped when it has not been built).

import { type ChildProcess, spawn } from "node:child_process";
import { existsSync, mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import type { ExtensionToolContext } from "../src/core/extensions/types.ts";
import { HelperClient } from "../src/core/jobs/helper-client.ts";
import { JobRegistry, type SessionHandle, setJobRegistryForTest } from "../src/core/jobs/registry.ts";
import { createBashToolDefinition } from "../src/core/tools/bash.ts";
import { getShellEnv } from "../src/utils/shell.ts";
import { getToolPath } from "../src/utils/tools-manager.ts";
import { FakeHelper } from "./fake-helper.ts";

interface SentNotice {
	content: string;
	opts: { deliverAs?: string; triggerTurn?: boolean; noticeIds: string[] };
}

// Condition waits with a generous bound: under heavy machine load the
// bare vi.waitFor default (1 s) is not enough for events that are merely
// slow, which made these suites flaky while passing alone.
const waitFor = (cond: () => void | Promise<void>, opts?: { timeout?: number; interval?: number }) =>
	vi.waitFor(cond, { timeout: Math.max(opts?.timeout ?? 0, 60000), interval: opts?.interval ?? 25 });

describe("bash tool on the helper", () => {
	let tmp: string;
	let fake: FakeHelper;
	let socketPath: string;
	let registry: JobRegistry;
	let sent: SentNotice[];
	let realHelper: ChildProcess | undefined;
	let e2eSockDir: string | undefined;

	beforeEach(async () => {
		tmp = mkdtempSync(join(tmpdir(), "runmyai-bash-helper-"));
		socketPath = join(tmp, "h.sock");
		fake = new FakeHelper();
		await fake.listen(socketPath);
		sent = [];
		registry = new JobRegistry({
			client: new HelperClient(socketPath),
			agentDir: join(tmp, "agent"),
			bundleWindowMs: 5,
		});
		setJobRegistryForTest(registry);
		registry.registerSession({
			sessionId: "sess-1",
			getSessionFile: () => join(tmp, "chat.jsonl"),
			getCwd: () => tmp,
			isStreaming: () => false,
			appendJobEntry: () => {},
			sendNotice: async (content, opts) => {
				sent.push({ content, opts });
			},
		} satisfies SessionHandle);
		registry.setFocused("sess-1");
		await registry.start();
	});

	afterEach(async () => {
		setJobRegistryForTest(undefined);
		realHelper?.kill();
		if (realHelper && realHelper.exitCode === null && realHelper.signalCode === null) {
			await Promise.race([
				new Promise((r) => realHelper!.once("exit", r)),
				new Promise((r) => setTimeout(r, 60_000)),
			]);
		}
		if (e2eSockDir) rmSync(e2eSockDir, { recursive: true, force: true });
		e2eSockDir = undefined;
		await fake.close();
		rmSync(tmp, { recursive: true, force: true });
	});

	function ctx(): ExtensionToolContext {
		return {
			cwd: tmp,
			sessionManager: {
				getSessionId: () => "sess-1",
				getSessionFile: () => join(tmp, "chat.jsonl"),
			},
			model: undefined,
			thinkingLevel: undefined,
		} as unknown as ExtensionToolContext;
	}

	async function waitForFakeJob(): Promise<string> {
		await waitFor(() => expect(fake.jobs.size).toBe(1));
		return [...fake.jobs.keys()][0]!;
	}

	it("backgrounds a command that outlives its wait, then notices its finish", async () => {
		const tool = createBashToolDefinition(tmp);
		const running = tool.execute("c1", { command: "sleep 30", wait_seconds: 1 }, undefined, undefined, ctx());
		const jobId = await waitForFakeJob();
		const result = await running;
		const text = (result.content[0] as { text: string }).text;
		expect(text).toContain("Still running after 1 seconds");
		expect(text).toContain(`background job ${jobId}`);
		expect(result.details).toMatchObject({ background: true, backgroundJobId: jobId });
		fake.emitOutput(jobId, "all done\n");
		fake.emitExit(jobId, 0);
		await waitFor(() => expect(sent.length).toBe(1));
		expect(sent[0]!.content).toContain("Background job finished: sleep 30");
		expect(sent[0]!.content).toContain("all done");
	});

	it("a command finishing within the wait returns its output and no notice", async () => {
		const tool = createBashToolDefinition(tmp);
		const running = tool.execute("c2", { command: "echo hi", wait_seconds: 10 }, undefined, undefined, ctx());
		const jobId = await waitForFakeJob();
		fake.emitOutput(jobId, "hi\n");
		fake.emitExit(jobId, 0);
		const result = await running;
		const text = (result.content[0] as { text: string }).text;
		expect(text).toContain("hi");
		expect(result.details?.background).toBeUndefined();
		await new Promise((r) => setTimeout(r, 60));
		expect(sent).toEqual([]);
		expect(registry.pendingNotices("sess-1")).toEqual([]);
	});

	it("aborting the wait backgrounds the job instead of stopping it", async () => {
		const tool = createBashToolDefinition(tmp);
		const controller = new AbortController();
		const running = tool.execute(
			"c3",
			{ command: "sleep 30", wait_seconds: 600 },
			controller.signal,
			undefined,
			ctx(),
		);
		const jobId = await waitForFakeJob();
		controller.abort();
		const result = await running;
		const text = (result.content[0] as { text: string }).text;
		expect(text).toContain("You stopped waiting");
		expect(text).toContain(`background job ${jobId}`);
		expect(registry.getJob(jobId)?.exit).toBeUndefined();
	});

	it("wait_seconds 0 starts in the background at once", async () => {
		const tool = createBashToolDefinition(tmp);
		const result = await tool.execute("c4", { command: "sleep 30", wait_seconds: 0 }, undefined, undefined, ctx());
		const text = (result.content[0] as { text: string }).text;
		expect(text).toContain("Started in the background as job");
		expect(result.details).toMatchObject({ background: true });
	});

	it("a password prompt during the wait backgrounds it and notices", async () => {
		const tool = createBashToolDefinition(tmp);
		// A sudo command now cards as admin before it spawns; allow it through.
		const rpcEvents: Array<Record<string, unknown>> = [];
		registry.setRpcEventSink((e) => rpcEvents.push(e));
		const running = tool.execute("c5", { command: "sudo true", wait_seconds: 600 }, undefined, undefined, ctx());
		await waitFor(() =>
			expect(rpcEvents.some((e) => e.type === "permission_request" && e.kind === "admin")).toBe(true),
		);
		const card = rpcEvents.find((e) => e.type === "permission_request" && e.kind === "admin")!;
		expect(registry.answerPermission(String(card.id), "allow_once")).toBe(true);
		const jobId = await waitForFakeJob();
		fake.emitEchoOff(jobId, "[sudo] password for user: ");
		const result = await running;
		const text = (result.content[0] as { text: string }).text;
		expect(text).toContain("waiting for the user to type a password");
		expect(text).toContain(`background job ${jobId}`);
		await waitFor(() => expect(sent.length).toBe(1));
		expect(sent[0]!.content).toContain("is waiting for the user to type a password");
	});

	it("rejects an out-of-range wait_seconds", async () => {
		const tool = createBashToolDefinition(tmp);
		await expect(
			tool.execute("c6", { command: "true", wait_seconds: 601 }, undefined, undefined, ctx()),
		).rejects.toThrow("Invalid wait_seconds");
	});

	it("shell env keeps the user's PATH; shipped tools resolve by runtime bin", () => {
		const before = process.env.PATH;
		process.env.PATH = "/custom/bin:/usr/bin";
		try {
			expect(getShellEnv().PATH).toBe("/custom/bin:/usr/bin");
		} finally {
			process.env.PATH = before;
		}
		const bin = join(tmp, "rtbin");
		mkdirSync(bin, { recursive: true });
		writeFileSync(join(bin, "rg"), "");
		const prev = process.env.RUNMYAI_RUNTIME_BIN;
		process.env.RUNMYAI_RUNTIME_BIN = bin;
		try {
			expect(getToolPath("rg")).toBe(join(bin, "rg"));
		} finally {
			if (prev === undefined) delete process.env.RUNMYAI_RUNTIME_BIN;
			else process.env.RUNMYAI_RUNTIME_BIN = prev;
		}
	});

	it("end-to-end on the real helper binary: outlives the wait, finishes, notice arrives", async () => {
		const here = dirname(fileURLToPath(import.meta.url));
		const bin = join(here, "..", "..", "..", "..", "native", "term-helper", "target", "debug", "term-helper");
		if (!existsSync(bin)) return; // built separately (cargo build in native/term-helper)
		// Unix socket paths are capped (~108 bytes): keep this one short
		// even when the suite's temp root is a long path.
		const sockDir = mkdtempSync(join(tmpdir().length > 60 ? "/tmp" : tmpdir(), "th-e2e-"));
		e2eSockDir = sockDir;
		const sock = join(sockDir, "s.sock");
		realHelper = spawn(bin, ["--agent-dir", join(sockDir, "agent"), "--socket", sock], {
			stdio: ["ignore", "ignore", "pipe"],
		});
		// Wait for the helper to bind its socket before anyone connects.
		{
			const deadline = Date.now() + 120_000;
			while (!existsSync(sock)) {
				if (Date.now() > deadline) throw new Error("helper socket never appeared");
				await new Promise((r) => setTimeout(r, 25));
			}
		}
		// Swap the registry onto the real helper.
		setJobRegistryForTest(undefined);
		const realRegistry = new JobRegistry({
			client: new HelperClient(sock),
			agentDir: join(sockDir, "agent"),
			bundleWindowMs: 5,
		});
		setJobRegistryForTest(realRegistry);
		realRegistry.registerSession({
			sessionId: "sess-1",
			getSessionFile: () => join(tmp, "chat.jsonl"),
			getCwd: () => tmp,
			isStreaming: () => false,
			appendJobEntry: () => {},
			sendNotice: async (content, opts) => {
				sent.push({ content, opts });
			},
		});
		realRegistry.setFocused("sess-1");
		await realRegistry.start();
		const tool = createBashToolDefinition(tmp);
		const result = await tool.execute(
			"e2e",
			{ command: "sleep 2; echo e2e-done", wait_seconds: 1 },
			undefined,
			undefined,
			ctx(),
		);
		const text = (result.content[0] as { text: string }).text;
		expect(text).toContain("Still running after 1 seconds");
		await waitFor(() => expect(sent.length).toBe(1), { timeout: 20000, interval: 100 });
		expect(sent[0]!.content).toContain("Background job finished");
		expect(sent[0]!.content).toContain("e2e-done");
		realRegistry.dispose();
	});

	it("a user '!' command at a password prompt notifies the app, keeps waiting, and finishes after the answer", async () => {
		const here = dirname(fileURLToPath(import.meta.url));
		const bin = join(here, "..", "..", "..", "..", "native", "term-helper", "target", "debug", "term-helper");
		if (!existsSync(bin)) return; // built separately (cargo build in native/term-helper)
		const sockDir = mkdtempSync(join(tmpdir().length > 60 ? "/tmp" : tmpdir(), "th-userpw-"));
		e2eSockDir = sockDir;
		const sock = join(sockDir, "s.sock");
		realHelper = spawn(bin, ["--agent-dir", join(sockDir, "agent"), "--socket", sock], {
			stdio: ["ignore", "ignore", "pipe"],
		});
		while (!existsSync(sock)) await new Promise((r) => setTimeout(r, 25));
		setJobRegistryForTest(undefined);
		const realRegistry = new JobRegistry({
			client: new HelperClient(sock),
			agentDir: join(sockDir, "agent"),
			bundleWindowMs: 5,
		});
		setJobRegistryForTest(realRegistry);
		const rpcEvents: Array<Record<string, unknown>> = [];
		realRegistry.setRpcEventSink((e) => rpcEvents.push(e));
		realRegistry.registerSession({
			sessionId: "sess-1",
			getSessionFile: () => join(tmp, "chat.jsonl"),
			getCwd: () => tmp,
			isStreaming: () => false,
			appendJobEntry: () => {},
			sendNotice: async (content, opts) => {
				sent.push({ content, opts });
			},
		});
		await realRegistry.start();

		// The user's own command (kind "user", as `!` runs it): hides typed
		// input, then reads a line.
		const record = await realRegistry.spawnJob({
			sessionId: "user",
			kind: "user",
			command: "stty -echo; read x; echo got",
			argv: ["/bin/bash", "-c", "stty -echo; read x; echo got"],
			env: {},
			cwd: tmp,
		});
		let settled = false;
		const chunks: Buffer[] = [];
		const waited = realRegistry
			.waitForJob(record.jobId, Number.POSITIVE_INFINITY, { onData: (c) => chunks.push(c) })
			.then((o) => {
				settled = true;
				return o;
			});
		// The app is told (job_password_wait) — and nothing else happens:
		// no model notice, the foreground wait does not settle.
		await waitFor(
			() => expect(rpcEvents.some((e) => e.type === "job_password_wait" && e.jobId === record.jobId)).toBe(true),
			{ timeout: 15000, interval: 50 },
		);
		await new Promise((r) => setTimeout(r, 300));
		expect(settled).toBe(false);
		expect(sent).toEqual([]);
		expect(realRegistry.pendingNotices("user")).toEqual([]);

		// Typing the answer lets it finish.
		await realRegistry.helperClient.write(record.jobId, Buffer.from("secret\n").toString("base64"));
		const outcome = await waited;
		expect(outcome.status).toBe("exited");
		expect(Buffer.concat(chunks).toString()).toContain("got");
		realRegistry.dispose();
	});
});
