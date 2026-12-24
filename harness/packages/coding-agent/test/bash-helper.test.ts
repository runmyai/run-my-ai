// The bash tool on the terminal helper: wait/background/abort rules against
// a fake helper socket, PATH/tool resolution, and one end-to-end run on the
// real helper binary (skipped when it has not been built).

import { type ChildProcess, spawn } from "node:child_process";
import { existsSync, mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { SteeringAbortError } from "@earendil-works/pi-agent-core";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import type { ExtensionToolContext } from "../src/core/extensions/types.ts";
import { HelperClient } from "../src/core/jobs/helper-client.ts";
import { JobRegistry, type SessionHandle, setJobRegistryForTest } from "../src/core/jobs/registry.ts";
import { createBashToolDefinition } from "../src/core/tools/bash.ts";
import { setExtractTextHandler } from "../src/core/tools/extract-text.ts";
import { getShellConfig, getShellEnv } from "../src/utils/shell.ts";
import { getToolPath } from "../src/utils/tools-manager.ts";
import { FakeHelper, helperAddress } from "./fake-helper.ts";

interface SentNotice {
	content: string;
	opts: { deliverAs?: string; triggerTurn?: boolean; noticeIds: string[] };
}

// Condition waits with a generous bound: under heavy machine load the
// bare vi.waitFor default (1 s) is not enough for events that are merely
// slow, which made these suites flaky while passing alone.
const waitFor = (cond: () => void, opts?: { timeout?: number; interval?: number }) =>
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
		socketPath = helperAddress(tmp, "h.sock");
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

	it("steering ending the wait backgrounds the job instead of stopping it", async () => {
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
		controller.abort(new SteeringAbortError());
		const result = await running;
		const text = (result.content[0] as { text: string }).text;
		expect(text).toContain("You stopped waiting");
		expect(text).toContain(`background job ${jobId}`);
		expect(registry.getJob(jobId)?.exit).toBeUndefined();
		expect(fake.stops).toEqual([]);
	});

	it("a pause of the run stops a command still in its first wait, with no background task or news", async () => {
		const tool = createBashToolDefinition(tmp);
		const controller = new AbortController();
		const running = tool.execute(
			"c3b",
			{ command: "npm test", wait_seconds: 600 },
			controller.signal,
			undefined,
			ctx(),
		);
		const jobId = await waitForFakeJob();
		fake.emitOutput(jobId, "running tests\n");
		await new Promise((r) => setTimeout(r, 30));
		controller.abort();
		await expect(running).rejects.toThrow("Command aborted");
		// Stopped at once (no grace), with its process group, and never made a background job.
		await waitFor(() => expect(fake.stops).toEqual([{ jobId, graceMs: 0 }]));
		expect(registry.getJob(jobId)?.backgrounded).toBe(false);
		fake.emitExit(jobId, undefined, "SIGTERM");
		await waitFor(() => expect(registry.getJob(jobId)).toBeUndefined());
		await new Promise((r) => setTimeout(r, 60));
		expect(sent).toEqual([]);
		expect(registry.pendingNotices("sess-1")).toEqual([]);
	});

	it("the model reads a command's output without terminal codes (colours, titles, sudo's markers)", async () => {
		const tool = createBashToolDefinition(tmp);
		const running = tool.execute("c-ansi", { command: "ls", wait_seconds: 30 }, undefined, undefined, ctx());
		const jobId = await waitForFakeJob();
		fake.emitOutput(
			jobId,
			"\u001b[01;34mdocs\u001b[0m\r\n\u001b]3008;start=ab;type=session\u001b\\root\r\n\u001b]3008;end=ab\u001b\\",
		);
		fake.emitExit(jobId, 0);
		const text = ((await running).content[0] as { text: string }).text;
		expect(text).toContain("docs\nroot");
		expect(text).not.toContain("3008");
		expect(text).not.toContain("[01;34m");
	});

	it("wait_seconds 0 starts in the background at once", async () => {
		const tool = createBashToolDefinition(tmp);
		const result = await tool.execute("c4", { command: "sleep 30", wait_seconds: 0 }, undefined, undefined, ctx());
		const text = (result.content[0] as { text: string }).text;
		expect(text).toContain("Started in the background as job");
		expect(result.details).toMatchObject({ background: true });
	});

	it("a password prompt keeps the command waiting while the box is open; its result comes back as usual", async () => {
		const tool = createBashToolDefinition(tmp);
		const rpcEvents: Array<Record<string, unknown>> = [];
		registry.setRpcEventSink((e) => rpcEvents.push(e));
		const running = tool.execute("c5", { command: "sudo whoami", wait_seconds: 1 }, undefined, undefined, ctx());
		let settled = false;
		void running.then(() => {
			settled = true;
		});
		const jobId = await waitForFakeJob();
		fake.emitEchoOff(jobId, "[sudo] password for user: ");
		await waitFor(() => expect(rpcEvents.some((e) => e.type === "job_password_wait")).toBe(true));
		// The box stays open past the 1 s wait: the command is not sent to the background.
		await new Promise((r) => setTimeout(r, 1500));
		expect(settled).toBe(false);
		fake.emitEchoOn(jobId);
		fake.emitOutput(jobId, "root\n");
		fake.emitExit(jobId, 0);
		const result = await running;
		const text = (result.content[0] as { text: string }).text;
		expect(text).toContain("root");
		expect(text).not.toContain("background job");
		await new Promise((r) => setTimeout(r, 60));
		expect(sent).toEqual([]);
		expect(registry.pendingNotices("sess-1")).toEqual([]);
	});

	it("the result says how the password prompt was answered: a saved password by name, or the user", async () => {
		const tool = createBashToolDefinition(tmp);
		const answered = async (savedName?: string): Promise<string> => {
			fake.jobs.clear();
			const running = tool.execute("c6", { command: "sudo whoami", wait_seconds: 1 }, undefined, undefined, ctx());
			const jobId = await waitForFakeJob();
			fake.emitEchoOff(jobId, "[sudo] password for user: ");
			await new Promise((r) => setTimeout(r, 50));
			await registry.passwordInput(jobId, "hunter2", savedName);
			fake.emitEchoOn(jobId);
			fake.emitOutput(jobId, "root\n");
			fake.emitExit(jobId, 0);
			return ((await running).content[0] as { text: string }).text;
		};
		const saved = await answered("Admin password for this PC");
		expect(saved).toContain('The saved password "Admin password for this PC" was entered for sudo whoami.');
		expect(saved).not.toContain("hunter2");
		expect(await answered()).toContain("The user typed the password for sudo whoami.");
	});

	it("Cancel at the box stops the command and its result says the user cancelled", async () => {
		const tool = createBashToolDefinition(tmp);
		const running = tool.execute("c7", { command: "sudo whoami", wait_seconds: 1 }, undefined, undefined, ctx());
		const jobId = await waitForFakeJob();
		fake.emitEchoOff(jobId, "[sudo] password for user: ");
		await new Promise((r) => setTimeout(r, 50));
		await registry.passwordCancel(jobId);
		expect(fake.stops.map((s) => s.jobId)).toContain(jobId);
		fake.emitExit(jobId, undefined, "SIGTERM");
		const result = await running;
		expect((result.content[0] as { text: string }).text).toContain(
			"The user cancelled the password for sudo whoami, so the command was stopped.",
		);
	});

	it("a password prompt nobody answers in time is stopped like a Cancel, and the result says so", async () => {
		registry.dispose();
		registry = new JobRegistry({
			client: new HelperClient(socketPath),
			agentDir: join(tmp, "agent"),
			bundleWindowMs: 5,
			passwordAnswerMs: 120_000,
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
		vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
		try {
			const tool = createBashToolDefinition(tmp);
			const running = tool.execute("c8", { command: "sudo whoami", wait_seconds: 1 }, undefined, undefined, ctx());
			await vi.waitFor(() => expect(fake.jobs.size).toBe(1));
			const jobId = [...fake.jobs.keys()][0]!;
			fake.emitEchoOff(jobId, "[sudo] password for user: ");
			await vi.waitFor(() => expect(registry.getJob(jobId)?.waiting).toBe(true));
			await vi.advanceTimersByTimeAsync(119_000);
			expect(fake.stops).toEqual([]); // not before the time is up
			await vi.advanceTimersByTimeAsync(2_000);
			await vi.waitFor(() => expect(fake.stops.map((s) => s.jobId)).toContain(jobId));
			fake.emitExit(jobId, undefined, "SIGTERM");
			const result = await running;
			expect((result.content[0] as { text: string }).text).toContain(
				"Nobody answered the password for sudo whoami within 2 minutes, so the command was stopped.",
			);
		} finally {
			vi.useRealTimers();
		}
	});

	it("the user's own terminal never asks for a password or input (a shell's prompt turns echo off)", async () => {
		const rpcEvents: Array<Record<string, unknown>> = [];
		registry.setRpcEventSink((e) => rpcEvents.push(e));
		const { jobId } = await registry.openTerminal("sess-1", { argv: ["/bin/bash"], cwd: tmp });
		fake.emitEchoOff(jobId, "user@pc:~$ ");
		fake.emitWaitingInput(jobId, "user@pc:~$ ");
		await new Promise((r) => setTimeout(r, 50));
		expect(rpcEvents.filter((e) => e.type === "job_password_wait" || e.type === "job_waiting_input")).toEqual([]);
		expect(sent).toEqual([]);
	});

	it("a chat terminal: opening gives its history and last output number; later output reaches the app live", async () => {
		const rpcEvents: Array<Record<string, unknown>> = [];
		registry.setRpcEventSink((e) => rpcEvents.push(e));
		const first = await registry.openTerminal("sess-1", { argv: ["/bin/bash"], cwd: tmp });
		expect(first).toMatchObject({ created: true, historyB64: "", seq: 0 });
		fake.emitOutput(first.jobId, "user@pc:~$ ");
		fake.emitOutput(first.jobId, "ls\r\n");
		await new Promise((r) => setTimeout(r, 50));
		const live = rpcEvents.filter((e) => e.type === "terminal_output");
		expect(live.map((e) => [e.sessionId, e.seq, Buffer.from(String(e.dataB64), "base64").toString()])).toEqual([
			["sess-1", 1, "user@pc:~$ "],
			["sess-1", 2, "ls\r\n"],
		]);
		// Opened again (another view): the history so far, numbered up to the last output it holds.
		const again = await registry.openTerminal("sess-1", { argv: ["/bin/bash"], cwd: tmp });
		expect(again.created).toBe(false);
		expect(Buffer.from(again.historyB64, "base64").toString()).toBe("user@pc:~$ ls\r\n");
		expect(again.seq).toBe(2);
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
		const rg = process.platform === "win32" ? "rg.exe" : "rg";
		writeFileSync(join(bin, rg), "");
		const prev = process.env.RUNMYAI_RUNTIME_BIN;
		process.env.RUNMYAI_RUNTIME_BIN = bin;
		try {
			expect(getToolPath("rg")).toBe(join(bin, rg));
		} finally {
			if (prev === undefined) delete process.env.RUNMYAI_RUNTIME_BIN;
			else process.env.RUNMYAI_RUNTIME_BIN = prev;
		}
	});

	it("end-to-end on the real helper binary: outlives the wait, finishes, notice arrives", async () => {
		const here = dirname(fileURLToPath(import.meta.url));
		const bin = join(
			here,
			"..",
			"..",
			"..",
			"..",
			"native",
			"term-helper",
			"target",
			"debug",
			process.platform === "win32" ? "term-helper.exe" : "term-helper",
		);
		if (!existsSync(bin)) return; // built separately (cargo build in native/term-helper)
		// Unix socket paths are capped (~108 bytes): keep this one short
		// even when the suite's temp root is a long path.
		const sockDir = mkdtempSync(join(tmpdir().length > 60 ? "/tmp" : tmpdir(), "th-e2e-"));
		e2eSockDir = sockDir;
		const sock = helperAddress(sockDir, "s.sock");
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

	it("end-to-end on the real helper: an rg search finds words inside PDF and Word files", async () => {
		const here = dirname(fileURLToPath(import.meta.url));
		const bin = join(
			here,
			"..",
			"..",
			"..",
			"..",
			"native",
			"term-helper",
			"target",
			"debug",
			process.platform === "win32" ? "term-helper.exe" : "term-helper",
		);
		if (!existsSync(bin)) return; // built separately (cargo build in native/term-helper)
		const project = join(tmp, "project");
		mkdirSync(project, { recursive: true });
		writeFileSync(join(project, "note.txt"), "invoice in text\n");
		writeFileSync(join(project, "doc.PDF"), "fake-pdf");
		writeFileSync(join(project, "inner.docx"), "fake-docx");
		const sockDir = mkdtempSync(join(tmpdir().length > 60 ? "/tmp" : tmpdir(), "th-rgpdf-"));
		e2eSockDir = sockDir;
		const sock = helperAddress(sockDir, "s.sock");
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
		realRegistry.registerSession({
			sessionId: "sess-1",
			getSessionFile: () => join(tmp, "chat.jsonl"),
			getCwd: () => project,
			isStreaming: () => false,
			appendJobEntry: () => {},
			sendNotice: async (content, opts) => {
				sent.push({ content, opts });
			},
		});
		realRegistry.setFocused("sess-1");
		await realRegistry.start();
		const seen: string[] = [];
		setExtractTextHandler(async (data, ext) => {
			seen.push(`${ext}:${Buffer.from(data).toString()}`);
			return { text: ext === "docx" ? "docx invoice line\n" : "extracted invoice line\n" };
		});
		try {
			const tool = createBashToolDefinition(project);
			const result = await tool.execute(
				"rgpdf",
				{ command: "rg -n invoice .", wait_seconds: 60 },
				undefined,
				undefined,
				{ ...ctx(), cwd: project } as ExtensionToolContext,
			);
			// rg colorizes on the PTY; read the plain text.
			const text = (result.content[0] as { text: string }).text.replace(/\x1b\[[0-9;]*m/g, "");
			expect(text).toContain("invoice in text");
			expect(text).toContain("doc.PDF");
			expect(text).toContain("extracted invoice line");
			expect(text).toContain("inner.docx");
			expect(text).toContain("docx invoice line");
			expect([...seen].sort()).toEqual(["docx:fake-docx", "pdf:fake-pdf"]);
		} finally {
			setExtractTextHandler(undefined);
			realRegistry.dispose();
		}
	});

	it("a user '!' command at a password prompt notifies the app, keeps waiting, and finishes after the answer", async () => {
		const here = dirname(fileURLToPath(import.meta.url));
		const bin = join(
			here,
			"..",
			"..",
			"..",
			"..",
			"native",
			"term-helper",
			"target",
			"debug",
			process.platform === "win32" ? "term-helper.exe" : "term-helper",
		);
		if (!existsSync(bin)) return; // built separately (cargo build in native/term-helper)
		const sockDir = mkdtempSync(join(tmpdir().length > 60 ? "/tmp" : tmpdir(), "th-userpw-"));
		e2eSockDir = sockDir;
		const sock = helperAddress(sockDir, "s.sock");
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
		// input, then reads a line. (On Windows only the question tells.)
		const script = "stty -echo; printf 'Password: '; read x; echo got";
		const record = await realRegistry.spawnJob({
			sessionId: "user",
			kind: "user",
			command: script,
			argv: [getShellConfig().shell, "-c", script],
			env: process.platform === "win32" ? (process.env as Record<string, string>) : {},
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
