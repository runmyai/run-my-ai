// Job registry against a fake terminal-helper socket: notices, delivery
// rules, foreground waits, takeover after a harness restart.

import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { HelperClient } from "../src/core/jobs/helper-client.ts";
import { JobRegistry, type SessionHandle } from "../src/core/jobs/registry.ts";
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

describe("job registry", () => {
	let tmp: string;
	let fake: FakeHelper;
	let socketPath: string;
	let agentDir: string;
	let streaming: boolean;
	let sent: SentNotice[];
	let jobEntries: Array<Record<string, unknown>>;
	let registries: JobRegistry[];

	beforeEach(async () => {
		tmp = mkdtempSync(join(tmpdir(), "runmyai-jobs-"));
		agentDir = join(tmp, "agent");
		mkdirSync(agentDir, { recursive: true });
		socketPath = join(tmp, "h.sock");
		fake = new FakeHelper();
		await fake.listen(socketPath);
		streaming = false;
		sent = [];
		jobEntries = [];
		registries = [];
	});

	afterEach(async () => {
		for (const registry of registries) registry.dispose();
		await fake.close();
		rmSync(tmp, { recursive: true, force: true });
	});

	function handle(): SessionHandle {
		return {
			sessionId: "sess-1",
			getSessionFile: () => join(tmp, "chat.jsonl"),
			getCwd: () => tmp,
			isStreaming: () => streaming,
			appendJobEntry: (data) => jobEntries.push(data),
			sendNotice: async (content, opts) => {
				sent.push({ content, opts });
			},
		};
	}

	function makeRegistry(opts: { quietLadderMs?: number[]; quietStepMs?: number } = {}): JobRegistry {
		const registry = new JobRegistry({
			client: new HelperClient(socketPath),
			agentDir,
			bundleWindowMs: 5,
			quietLadderMs: opts.quietLadderMs,
			quietStepMs: opts.quietStepMs,
		});
		registries.push(registry);
		return registry;
	}

	async function spawnVia(registry: JobRegistry, command = "sleep 30") {
		return registry.spawnJob({
			sessionId: "sess-1",
			kind: "command",
			command,
			argv: ["/bin/bash", "-c", command],
			env: {},
			cwd: tmp,
		});
	}

	it("records the job entry and delivers the finished notice to the focused idle chat", async () => {
		const registry = makeRegistry();
		registry.registerSession(handle());
		registry.setFocused("sess-1");
		await registry.start();
		const record = await spawnVia(registry, "echo done");
		expect(jobEntries).toEqual([
			{ jobId: record.jobId, kind: "command", command: "echo done", startedAt: expect.any(Number) },
		]);
		expect(existsSync(record.spoolPath)).toBe(true);
		registry.markBackgrounded(record.jobId);
		fake.emitOutput(record.jobId, "done\n");
		fake.emitExit(record.jobId, 0);
		await waitFor(() => expect(sent.length).toBe(1));
		expect(sent[0]!.content).toContain("Background job finished: echo done");
		expect(sent[0]!.content).toContain("done");
		expect(sent[0]!.opts.triggerTurn).toBe(true);
		expect(registry.pendingNotices("sess-1")).toEqual([]);
	});

	it("delivers as followUp while the model is busy", async () => {
		const registry = makeRegistry();
		registry.registerSession(handle());
		registry.setFocused("sess-1");
		await registry.start();
		streaming = true;
		const record = await spawnVia(registry);
		registry.markBackgrounded(record.jobId);
		fake.emitExit(record.jobId, 1);
		await waitFor(() => expect(sent.length).toBe(1));
		expect(sent[0]!.opts.deliverAs).toBe("followUp");
		expect(sent[0]!.content).toContain("Background job failed: sleep 30");
		expect(sent[0]!.content).toContain("Exit code 1");
	});

	it("holds notices for a chat that is not on screen until deliver_notices", async () => {
		const registry = makeRegistry();
		registry.registerSession(handle());
		await registry.start();
		const record = await spawnVia(registry);
		registry.markBackgrounded(record.jobId);
		fake.emitExit(record.jobId, 0);
		await waitFor(() => expect(registry.pendingNotices("sess-1").length).toBe(1));
		await new Promise((r) => setTimeout(r, 60));
		expect(sent).toEqual([]);
		const delivered = await registry.deliverNotices("sess-1");
		expect(delivered).toBe(1);
		expect(sent[0]!.opts.triggerTurn).toBe(true);
	});

	it("a foreground wait resolves with the exit and creates no notice", async () => {
		const registry = makeRegistry();
		registry.registerSession(handle());
		await registry.start();
		const record = await spawnVia(registry, "echo hi");
		const chunks: Buffer[] = [];
		const waited = registry.waitForJob(record.jobId, 5000, { onData: (c) => chunks.push(c) });
		fake.emitOutput(record.jobId, "hi\n");
		fake.emitExit(record.jobId, 0);
		const outcome = await waited;
		expect(outcome.status).toBe("exited");
		expect(Buffer.concat(chunks).toString()).toContain("hi");
		await new Promise((r) => setTimeout(r, 60));
		expect(sent).toEqual([]);
		expect(registry.pendingNotices("sess-1")).toEqual([]);
	});

	it("a wait timeout backgrounds the job and its later exit is noticed", async () => {
		const registry = makeRegistry();
		registry.registerSession(handle());
		registry.setFocused("sess-1");
		await registry.start();
		const record = await spawnVia(registry);
		const outcome = await registry.waitForJob(record.jobId, 30);
		expect(outcome).toEqual({ status: "background", reason: "timeout", elapsedMs: expect.any(Number) });
		fake.emitExit(record.jobId, 0);
		await waitFor(() => expect(sent.length).toBe(1));
		expect(sent[0]!.content).toContain("Background job finished");
	});

	it("aborting the wait backgrounds instead of stopping the job", async () => {
		const registry = makeRegistry();
		registry.registerSession(handle());
		await registry.start();
		const record = await spawnVia(registry);
		const controller = new AbortController();
		const waited = registry.waitForJob(record.jobId, 60_000, { signal: controller.signal });
		controller.abort();
		const outcome = await waited;
		expect(outcome.status).toBe("background");
		if (outcome.status === "background") expect(outcome.reason).toBe("aborted");
		// Still running in the helper: no exit arrived, job is tracked running.
		expect(registry.getJob(record.jobId)?.exit).toBeUndefined();
	});

	it("a user stop is noticed, a model stop is not", async () => {
		const registry = makeRegistry();
		registry.registerSession(handle());
		await registry.start();
		const a = await spawnVia(registry, "sleep 31");
		registry.markBackgrounded(a.jobId);
		await registry.stopJob(a.jobId, "user");
		fake.emitExit(a.jobId, undefined, "SIGTERM");
		await waitFor(() => expect(registry.pendingNotices("sess-1").length).toBe(1));
		expect(registry.pendingNotices("sess-1")[0]!.text).toContain("stopped by the user");

		const b = await spawnVia(registry, "sleep 32");
		registry.markBackgrounded(b.jobId);
		await registry.stopJob(b.jobId, "model");
		fake.emitExit(b.jobId, undefined, "SIGTERM");
		await new Promise((r) => setTimeout(r, 80));
		expect(registry.pendingNotices("sess-1").length).toBe(1);
	});

	it("takes over live jobs after a restart and tells the model", async () => {
		const first = makeRegistry();
		first.registerSession(handle());
		await first.start();
		const record = await spawnVia(first, "sleep 33");
		first.dispose();
		registries = registries.filter((r) => r !== first);

		const second = makeRegistry();
		second.registerSession(handle());
		await second.start();
		await waitFor(() => expect(second.pendingNotices("sess-1").length).toBe(1));
		const notice = second.pendingNotices("sess-1")[0]!;
		expect(notice.kind).toBe("takeover");
		expect(notice.text).toContain("The harness restarted; your background jobs kept running");
		expect(notice.text).toContain(record.jobId);
		expect(second.getJob(record.jobId)?.exit).toBeUndefined();
	});

	it("reports jobs that ended with a crashed helper", async () => {
		// Seed a registry log from a previous helper incarnation (pid 111).
		writeFileSync(
			join(agentDir, "job-registry.jsonl"),
			`${JSON.stringify({
				jobId: "jseeded1",
				sessionId: "sess-1",
				kind: "command",
				command: "sleep 34",
				startedAt: Date.now() - 5000,
				spoolPath: join(tmp, "jobs", "jseeded1.out"),
				pid: 111,
				helperPid: 111,
			})}\n`,
		);
		const registry = makeRegistry();
		registry.registerSession(handle());
		await registry.start();
		await waitFor(() => expect(registry.pendingNotices("sess-1").length).toBe(1));
		const notice = registry.pendingNotices("sess-1")[0]!;
		expect(notice.kind).toBe("helper_crashed");
		expect(notice.text).toContain("The terminal helper crashed");
		// The seeded record is in the log file the registry folded.
		expect(readFileSync(join(agentDir, "job-registry.jsonl"), "utf8")).toContain("jseeded1");
	});

	it("a quick foreground command leaves no record and no spool behind", async () => {
		const registry = makeRegistry();
		registry.registerSession(handle());
		await registry.start();
		const record = await spawnVia(registry, "echo quick");
		expect(existsSync(record.spoolPath)).toBe(true);
		const waited = registry.waitForJob(record.jobId, 5000);
		fake.emitOutput(record.jobId, "quick\n");
		fake.emitExit(record.jobId, 0);
		const outcome = await waited;
		expect(outcome.status).toBe("exited");
		// Never backgrounded: spool deleted, record dropped, list/get_jobs clean.
		await waitFor(() => expect(existsSync(record.spoolPath)).toBe(false));
		expect(registry.getJob(record.jobId)).toBeUndefined();
		expect(registry.listJobs()).toEqual([]);
		expect(registry.pendingNotices("sess-1")).toEqual([]);
	});

	it("backgrounding emits job_backgrounded and keeps the spool and record", async () => {
		const registry = makeRegistry();
		const rpcEvents: Array<Record<string, unknown>> = [];
		registry.setRpcEventSink((e) => rpcEvents.push(e));
		registry.registerSession(handle());
		await registry.start();
		const record = await spawnVia(registry, "sleep 30");
		const outcome = await registry.waitForJob(record.jobId, 30);
		expect(outcome.status).toBe("background");
		const bgEvent = rpcEvents.find((e) => e.type === "job_backgrounded");
		expect(bgEvent).toMatchObject({ jobId: record.jobId, sessionId: "sess-1" });
		fake.emitExit(record.jobId, 0);
		await waitFor(() => expect(registry.getJob(record.jobId)?.exit).toBeDefined());
		expect(existsSync(record.spoolPath)).toBe(true);
		expect(registry.listJobs().map((j) => j.jobId)).toEqual([record.jobId]);
	});

	it("quiet reminders follow the ladder and restart on new output", async () => {
		const registry = makeRegistry({ quietLadderMs: [100, 200, 400], quietStepMs: 200 });
		registry.registerSession(handle());
		registry.setFocused("sess-1");
		await registry.start();
		const record = await spawnVia(registry, "sleep 60");
		registry.markBackgrounded(record.jobId);
		// First reminder at ~100 ms of silence, waking the idle focused chat.
		await waitFor(() => expect(sent.length).toBe(1), { timeout: 3000, interval: 10 });
		expect(sent[0]!.content).toContain("has produced no output for");
		expect(sent[0]!.content).toContain("you will be reminded again in");
		// New output restarts the ladder: no second reminder for a while,
		// then the next one a full first-point later.
		fake.emitOutput(record.jobId, "still alive\n");
		await new Promise((r) => setTimeout(r, 60));
		expect(sent.length).toBe(1);
		await waitFor(() => expect(sent.length).toBe(2), { timeout: 3000, interval: 10 });
		expect(sent[1]!.content).toContain("has produced no output for");
	});

	it("remind after overrides the next reminder; never stops quiet reminders but exit still wakes", async () => {
		const registry = makeRegistry({ quietLadderMs: [100, 200, 400], quietStepMs: 200 });
		registry.registerSession(handle());
		registry.setFocused("sess-1");
		await registry.start();
		const record = await spawnVia(registry, "sleep 61");
		registry.markBackgrounded(record.jobId);
		registry.setReminder(record.jobId, { kind: "in", ms: 300 });
		await new Promise((r) => setTimeout(r, 160));
		expect(sent).toEqual([]);
		await waitFor(() => expect(sent.length).toBe(1), { timeout: 3000, interval: 10 });

		registry.setReminder(record.jobId, { kind: "never" });
		await new Promise((r) => setTimeout(r, 350));
		expect(sent.length).toBe(1);
		fake.emitExit(record.jobId, 0);
		await waitFor(() => expect(sent.length).toBe(2));
		expect(sent[1]!.content).toContain("Background job finished");
	});

	it("servers and waiting jobs get no quiet reminders", async () => {
		const registry = makeRegistry({ quietLadderMs: [100, 200, 400], quietStepMs: 200 });
		registry.registerSession(handle());
		registry.setFocused("sess-1");
		await registry.start();
		const server = await spawnVia(registry, "python3 -m http.server");
		registry.markBackgrounded(server.jobId);
		fake.emitListening(server.jobId, 8000);
		const waiter = await spawnVia(registry, "read x");
		registry.markBackgrounded(waiter.jobId);
		fake.emitWaitingInput(waiter.jobId, "Name? ");
		await new Promise((r) => setTimeout(r, 450));
		const quietTexts = sent.map((s) => s.content).filter((c) => c.includes("has produced no output"));
		expect(quietTexts).toEqual([]);
	});

	it("takeover resumes the quiet ladder from the last output time", async () => {
		const ladder = { quietLadderMs: [100, 200, 400], quietStepMs: 200 };
		const first = makeRegistry(ladder);
		first.registerSession(handle());
		await first.start();
		const record = await spawnVia(first, "sleep 62");
		first.markBackgrounded(record.jobId);
		first.dispose();
		registries = registries.filter((r) => r !== first);
		// The helper last produced output 150 ms ago (past the first point).
		fake.lastOutputAtMs = Date.now() - 150;
		const second = makeRegistry(ladder);
		second.registerSession(handle());
		second.setFocused("sess-1");
		fake.lastOutputAtMs = Date.now() - 150;
		await second.start();
		await waitFor(() => expect(sent.some((s) => s.content.includes("has produced no output"))).toBe(true), {
			timeout: 3000,
			interval: 10,
		});
	});

	it("a remind override fires once, then the ladder resumes at the next point (no immediate refire)", async () => {
		const registry = makeRegistry({ quietLadderMs: [100, 200, 400], quietStepMs: 200 });
		registry.registerSession(handle());
		registry.setFocused("sess-1");
		await registry.start();
		const record = await spawnVia(registry, "sleep 63");
		registry.markBackgrounded(record.jobId);
		registry.setReminder(record.jobId, { kind: "in", ms: 300 });
		await waitFor(() => expect(sent.length).toBe(1), { timeout: 3000, interval: 10 });
		expect(sent[0]!.content).toContain("has produced no output for");
		// The next ladder point after ~300 ms of silence is 400 ms: no
		// second reminder may fire immediately after the override.
		await new Promise((r) => setTimeout(r, 50));
		expect(sent.length).toBe(1);
		await waitFor(() => expect(sent.length).toBe(2), { timeout: 3000, interval: 10 });
		expect(sent[1]!.content).toContain("has produced no output for");
		expect(sent[1]!.content).toContain("you will be reminded again in");
	});

	it("an override cleared by new output does not resurrect after a restart", async () => {
		const ladder = { quietLadderMs: [100, 200, 400], quietStepMs: 200 };
		const first = makeRegistry(ladder);
		first.registerSession(handle());
		await first.start();
		const record = await spawnVia(first, "sleep 64");
		first.markBackgrounded(record.jobId);
		first.setReminder(record.jobId, { kind: "in", ms: 60_000 });
		fake.emitOutput(record.jobId, "alive\n");
		// The output event arrives over the socket: wait until the clear lands.
		await waitFor(() => expect(first.getJob(record.jobId)?.remindOverride).toBeUndefined());
		first.dispose();
		registries = registries.filter((r) => r !== first);
		// The helper last produced output 150 ms ago (past the first point).
		fake.lastOutputAtMs = Date.now() - 150;
		const second = makeRegistry(ladder);
		second.registerSession(handle());
		second.setFocused("sess-1");
		await second.start();
		await waitFor(() => expect(sent.some((s) => s.content.includes("has produced no output"))).toBe(true), {
			timeout: 3000,
			interval: 10,
		});
	});

	it("remind never survives a harness restart", async () => {
		const ladder = { quietLadderMs: [100, 200, 400], quietStepMs: 200 };
		const first = makeRegistry(ladder);
		first.registerSession(handle());
		await first.start();
		const record = await spawnVia(first, "sleep 65");
		first.markBackgrounded(record.jobId);
		first.setReminder(record.jobId, { kind: "never" });
		first.dispose();
		registries = registries.filter((r) => r !== first);
		fake.lastOutputAtMs = Date.now() - 150;
		const second = makeRegistry(ladder);
		second.registerSession(handle());
		second.setFocused("sess-1");
		await second.start();
		await new Promise((r) => setTimeout(r, 350));
		const quietTexts = sent.map((s) => s.content).filter((c) => c.includes("has produced no output"));
		expect(quietTexts).toEqual([]);
	});

	it("a server taken over after a restart gets no quiet reminders", async () => {
		const ladder = { quietLadderMs: [100, 200, 400], quietStepMs: 200 };
		const first = makeRegistry(ladder);
		first.registerSession(handle());
		await first.start();
		const record = await spawnVia(first, "python3 -m http.server");
		first.markBackgrounded(record.jobId);
		fake.emitListening(record.jobId, 8000);
		first.dispose();
		registries = registries.filter((r) => r !== first);
		fake.lastOutputAtMs = Date.now() - 150;
		const second = makeRegistry(ladder);
		second.registerSession(handle());
		second.setFocused("sess-1");
		await second.start();
		await new Promise((r) => setTimeout(r, 350));
		const quietTexts = sent.map((s) => s.content).filter((c) => c.includes("has produced no output"));
		expect(quietTexts).toEqual([]);
	});

	it("a job waiting for input at takeover gets no quiet reminders", async () => {
		const ladder = { quietLadderMs: [100, 200, 400], quietStepMs: 200 };
		const first = makeRegistry(ladder);
		first.registerSession(handle());
		await first.start();
		const record = await spawnVia(first, "read x");
		first.markBackgrounded(record.jobId);
		fake.emitWaitingInput(record.jobId, "Name? ");
		first.dispose();
		registries = registries.filter((r) => r !== first);
		fake.lastOutputAtMs = Date.now() - 150;
		const second = makeRegistry(ladder);
		second.registerSession(handle());
		second.setFocused("sess-1");
		await second.start();
		await new Promise((r) => setTimeout(r, 350));
		const quietTexts = sent.map((s) => s.content).filter((c) => c.includes("has produced no output"));
		expect(quietTexts).toEqual([]);
	});

	it("a user-kind job's waiting prompt does not end its foreground wait", async () => {
		const registry = makeRegistry();
		registry.registerSession(handle());
		await registry.start();
		const record = await registry.spawnJob({
			sessionId: "user",
			kind: "user",
			command: "read x",
			argv: ["/bin/bash", "-c", "read x"],
			env: {},
			cwd: tmp,
		});
		let settled = false;
		const waited = registry.waitForJob(record.jobId, Number.POSITIVE_INFINITY).then((o) => {
			settled = true;
			return o;
		});
		fake.emitWaitingInput(record.jobId, "Name? ");
		await new Promise((r) => setTimeout(r, 80));
		expect(settled).toBe(false);
		fake.emitExit(record.jobId, 0);
		const outcome = await waited;
		expect(outcome.status).toBe("exited");
	});
});
