// Job registry against a fake terminal-helper socket: notices, delivery
// rules, foreground waits, takeover after a harness restart.

import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { delimiter, join } from "node:path";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { HelperClient } from "../src/core/jobs/helper-client.ts";
import { JobRegistry, type SessionHandle } from "../src/core/jobs/registry.ts";
import { setExtractTextHandler } from "../src/core/tools/extract-text.ts";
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
		socketPath = helperAddress(tmp, "h.sock");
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

	it("with a wake handler (the app), news for the idle active chat asks the app to start the reply", async () => {
		const registry = makeRegistry();
		const woken: string[] = [];
		registry.setWakeHandler((sessionId) => woken.push(sessionId));
		registry.registerSession(handle());
		await registry.start();
		const record = await spawnVia(registry, "echo done");
		registry.markBackgrounded(record.jobId);
		fake.emitExit(record.jobId, 0);
		await waitFor(() => expect(registry.pendingNotices("sess-1").length).toBe(1));
		await new Promise((r) => setTimeout(r, 60));
		// Not the active chat (no model loaded for it): the news waits.
		expect(woken).toEqual([]);
		registry.setFocused("sess-1");
		await waitFor(() => expect(woken).toEqual(["sess-1"]));
		expect(sent).toEqual([]);
		expect(await registry.deliverNotices("sess-1")).toBe(1);
		expect(sent[0]!.opts.triggerTurn).toBe(true);
		expect(registry.pendingNotices("sess-1")).toEqual([]);
	});

	it("hands over what a quick command printed before its call waited for it, ended or still running", async () => {
		const registry = makeRegistry();
		registry.registerSession(handle());
		await registry.start();
		fake.burstOnSpawn = true;
		const quick = await spawnVia(registry, "echo burst");
		const chunks: Buffer[] = [];
		const outcome = await registry.waitForJob(quick.jobId, 5000, { onData: (c) => chunks.push(c) });
		expect(outcome.status).toBe("exited");
		expect(Buffer.concat(chunks).toString()).toBe("burst\n");
		fake.burstOnSpawn = false;
		fake.onSpawnRequest = (jobId) => fake.emitOutput(jobId, "first\n");
		const longer = await spawnVia(registry);
		const later: Buffer[] = [];
		const waited = registry.waitForJob(longer.jobId, 5000, { onData: (c) => later.push(c) });
		fake.emitOutput(longer.jobId, "second\n");
		fake.emitExit(longer.jobId, 0);
		await waited;
		expect(Buffer.concat(later).toString()).toBe("first\nsecond\n");
	});

	it("a port is told only for a command that goes on in the background", async () => {
		const registry = makeRegistry();
		registry.registerSession(handle());
		await registry.start();
		const seen = (jobId: string) => waitFor(() => expect(registry.getJob(jobId)?.listeningPorts).toEqual([5188]));
		const ended = await spawnVia(registry);
		const waited = registry.waitForJob(ended.jobId, 5000);
		fake.emitListening(ended.jobId, 5188);
		await seen(ended.jobId);
		fake.emitExit(ended.jobId, 0);
		await waited;
		expect(registry.pendingNotices("sess-1")).toEqual([]);
		const server = await spawnVia(registry);
		const first = registry.waitForJob(server.jobId, 200);
		fake.emitListening(server.jobId, 5188);
		await seen(server.jobId);
		expect(registry.pendingNotices("sess-1")).toEqual([]);
		expect((await first).status).toBe("background");
		expect(registry.pendingNotices("sess-1").map((n) => n.kind)).toEqual(["listening"]);
	});

	it("a deleted chat's jobs are stopped and forgotten, with no news left; another chat's go on", async () => {
		const registry = makeRegistry();
		registry.registerSession(handle());
		registry.registerSession({ ...handle(), sessionId: "sess-2" });
		await registry.start();
		const record = await spawnVia(registry);
		registry.markBackgrounded(record.jobId);
		const other = await registry.spawnJob({
			sessionId: "sess-2",
			kind: "command",
			command: "sleep 30",
			argv: ["/bin/bash", "-c", "sleep 30"],
			env: {},
			cwd: tmp,
		});
		registry.createNotice("sess-1", "finished", "older news");
		let done = false;
		const forgotten = registry.forgetSession("sess-1").then(() => {
			done = true;
		});
		await waitFor(() => expect(fake.stops.map((s) => s.jobId)).toEqual([record.jobId]));
		expect(done).toBe(false);
		fake.emitExit(record.jobId, 143);
		await forgotten;
		expect(registry.listJobs().map((j) => j.jobId)).toEqual([other.jobId]);
		await new Promise((r) => setTimeout(r, 60));
		expect(registry.pendingNotices("sess-1")).toEqual([]);
		// Nothing of it comes back with the logs after a restart.
		expect(readFileSync(join(agentDir, "job-registry.jsonl"), "utf8")).not.toContain(record.jobId);
		expect(readFileSync(join(agentDir, "job-notices.jsonl"), "utf8")).not.toContain("older news");
	});

	it("a job the user stopped in the active chat: the model is asked to go on (it may ask why)", async () => {
		const registry = makeRegistry();
		const woken: string[] = [];
		registry.setWakeHandler((sessionId) => woken.push(sessionId));
		registry.registerSession(handle());
		registry.setFocused("sess-1");
		await registry.start();
		const record = await spawnVia(registry);
		registry.markBackgrounded(record.jobId);
		await registry.stopJob(record.jobId, "user");
		fake.emitExit(record.jobId, 143);
		await waitFor(() => expect(woken).toEqual(["sess-1"]));
		expect(registry.pendingNotices("sess-1").map((n) => n.kind)).toEqual(["stopped"]);
	});

	it("while the model is busy, news goes in at its next step (the steering queue, never a cut)", async () => {
		const registry = makeRegistry();
		registry.registerSession(handle());
		registry.setFocused("sess-1");
		await registry.start();
		streaming = true;
		const record = await spawnVia(registry);
		registry.markBackgrounded(record.jobId);
		fake.emitExit(record.jobId, 1);
		await waitFor(() => expect(sent.length).toBe(1));
		expect(sent[0]!.opts.deliverAs).toBe("steer");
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

	it("an aborted wait that asks to stop stops the job at once and never backgrounds it", async () => {
		const registry = makeRegistry();
		registry.registerSession(handle());
		registry.setFocused("sess-1");
		await registry.start();
		const record = await spawnVia(registry);
		const controller = new AbortController();
		const waited = registry.waitForJob(record.jobId, 60_000, {
			signal: controller.signal,
			stopOnAbort: () => true,
		});
		controller.abort();
		const outcome = await waited;
		expect(outcome.status).toBe("stopped");
		await waitFor(() => expect(fake.stops).toEqual([{ jobId: record.jobId, graceMs: 0 }]));
		expect(registry.getJob(record.jobId)?.backgrounded).toBe(false);
		fake.emitExit(record.jobId, undefined, "SIGTERM");
		await waitFor(() => expect(registry.getJob(record.jobId)).toBeUndefined());
		await new Promise((r) => setTimeout(r, 60));
		expect(sent).toEqual([]);
		expect(registry.pendingNotices("sess-1")).toEqual([]);
	});

	it("a wait whose signal is already aborted settles at once", async () => {
		const registry = makeRegistry();
		registry.registerSession(handle());
		await registry.start();
		const record = await spawnVia(registry);
		const controller = new AbortController();
		controller.abort();
		const outcome = await registry.waitForJob(record.jobId, 60_000, {
			signal: controller.signal,
			stopOnAbort: () => true,
		});
		expect(outcome.status).toBe("stopped");
	});

	it("a paused chat on screen is not woken by finished news: it waits for the next message", async () => {
		const registry = makeRegistry();
		registry.registerSession({ ...handle(), isPaused: () => true });
		registry.setFocused("sess-1");
		await registry.start();
		const record = await spawnVia(registry);
		registry.markBackgrounded(record.jobId);
		fake.emitExit(record.jobId, 0);
		await waitFor(() => expect(registry.pendingNotices("sess-1").length).toBe(1));
		await new Promise((r) => setTimeout(r, 60));
		expect(sent).toEqual([]);
		await registry.flushNextTurn("sess-1");
		expect(sent).toHaveLength(1);
		expect(sent[0]!.opts.deliverAs).toBe("nextTurn");
	});

	it("ending the waiting: those jobs never wake the model (idle or busy), and it survives a restart", async () => {
		const registry = makeRegistry();
		registry.registerSession(handle());
		registry.setFocused("sess-1");
		await registry.start();
		const a = await spawnVia(registry, "npm run build");
		registry.markBackgrounded(a.jobId);
		const b = await spawnVia(registry, "npm run serve");
		registry.markBackgrounded(b.jobId);
		const quick = await spawnVia(registry, "echo hi");
		expect(registry.endWaiting("sess-1").sort()).toEqual([a.jobId, b.jobId].sort());
		expect(registry.getJob(quick.jobId)?.noWake).toBeUndefined();

		fake.emitExit(a.jobId, 0);
		await waitFor(() => expect(registry.pendingNotices("sess-1").length).toBe(1));
		streaming = true;
		fake.emitExit(b.jobId, 1);
		await waitFor(() => expect(registry.pendingNotices("sess-1").length).toBe(2));
		await new Promise((r) => setTimeout(r, 60));
		expect(sent).toEqual([]);

		const c = await spawnVia(registry, "sleep 40");
		registry.markBackgrounded(c.jobId);
		registry.endWaiting("sess-1");
		registry.dispose();
		const again = makeRegistry();
		await again.start();
		expect(again.getJob(c.jobId)?.noWake).toBe(true);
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
		expect(registry.pendingNotices("sess-1")[0]!.text).toContain(
			"The user stopped this background job before it finished",
		);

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
		expect(notice.text).toContain("Part of the app restarted. These background jobs are still running");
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
		expect(notice.text).toContain("A problem in the app ended these background jobs");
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
		expect(sent[0]!.content).toContain("has shown no output for");
		expect(sent[0]!.content).toContain(
			"and is not using the CPU or the disk. It may be stuck. Look at it and decide what to do.",
		);
		// New output restarts the ladder: no second reminder for a while,
		// then the next one a full first-point later.
		fake.emitOutput(record.jobId, "still alive\n");
		await new Promise((r) => setTimeout(r, 60));
		expect(sent.length).toBe(1);
		await waitFor(() => expect(sent.length).toBe(2), { timeout: 3000, interval: 10 });
		expect(sent[1]!.content).toContain("has shown no output for");
	});

	it.each([
		["the CPU", { cpuPercent: 40 }],
		["the disk", { diskBytes: 5_000_000 }],
	])("a quiet job that is using %s is left alone at the first two points, then told as working", async (_, use) => {
		Object.assign(fake, use);
		const registry = makeRegistry({ quietLadderMs: [50, 100, 300], quietStepMs: 5000 });
		registry.registerSession(handle());
		registry.setFocused("sess-1");
		await registry.start();
		const record = await spawnVia(registry, "sleep 62");
		registry.markBackgrounded(record.jobId);
		await new Promise((r) => setTimeout(r, 200));
		expect(sent).toEqual([]);
		await waitFor(() => expect(sent.length).toBe(1), { timeout: 3000, interval: 10 });
		expect(sent[0]!.content).toContain(
			"but it is still using the CPU or the disk. Look at it and decide what to do.",
		);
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
		const quietTexts = sent.map((s) => s.content).filter((c) => c.includes("has shown no output"));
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
		await waitFor(() => expect(sent.some((s) => s.content.includes("has shown no output"))).toBe(true), {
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
		expect(sent[0]!.content).toContain("has shown no output for");
		// The next ladder point after ~300 ms of silence is 400 ms: no
		// second reminder may fire immediately after the override.
		await new Promise((r) => setTimeout(r, 50));
		expect(sent.length).toBe(1);
		await waitFor(() => expect(sent.length).toBe(2), { timeout: 3000, interval: 10 });
		expect(sent[1]!.content).toContain("has shown no output for");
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
		await waitFor(() => expect(sent.some((s) => s.content.includes("has shown no output"))).toBe(true), {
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
		const quietTexts = sent.map((s) => s.content).filter((c) => c.includes("has shown no output"));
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
		const quietTexts = sent.map((s) => s.content).filter((c) => c.includes("has shown no output"));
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
		const quietTexts = sent.map((s) => s.content).filter((c) => c.includes("has shown no output"));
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

	it("a command job's PATH gets the shipped ripgrep's folder first; a user job's does not", async () => {
		const path = ["/usr/bin", "/bin"].join(delimiter);
		const rgDir = join(tmp, "runtime-ripgrep");
		mkdirSync(rgDir, { recursive: true });
		writeFileSync(join(rgDir, process.platform === "win32" ? "rg.exe" : "rg"), "");
		const previous = process.env.RUNMYAI_RUNTIME_BIN;
		process.env.RUNMYAI_RUNTIME_BIN = rgDir;
		try {
			const registry = makeRegistry();
			registry.registerSession(handle());
			await registry.start();
			const commandJob = await registry.spawnJob({
				sessionId: "sess-1",
				kind: "command",
				command: "rg -n x .",
				argv: ["rg", "-n", "x", "."],
				env: { PATH: path },
				cwd: tmp,
			});
			// (the user's own program folders may follow)
			expect(String(fake.spawnEnvs.get(commandJob.jobId)?.PATH).startsWith(`${rgDir}${delimiter}${path}`)).toBe(
				true,
			);

			const userJob = await registry.spawnJob({
				sessionId: "user",
				kind: "user",
				command: "rg -n x .",
				argv: ["rg", "-n", "x", "."],
				env: { PATH: path },
				cwd: tmp,
			});
			expect(String(fake.spawnEnvs.get(userJob.jobId)?.PATH)).toBe(path);
		} finally {
			if (previous === undefined) delete process.env.RUNMYAI_RUNTIME_BIN;
			else process.env.RUNMYAI_RUNTIME_BIN = previous;
		}
	});

	it("answers a helper extract-text ask through the extract channel, from the daemon's spool bytes", async () => {
		const seen: Array<{ text: string; ext: string }> = [];
		setExtractTextHandler(async (data, ext) => {
			seen.push({ text: Buffer.from(data).toString(), ext });
			return { text: `converted ${ext}` };
		});
		try {
			const registry = makeRegistry();
			registry.registerSession(handle());
			await registry.start();
			const record = await spawnVia(registry, "rg -n invoice .");
			const spoolDir = join(agentDir, "jobs", "extract");
			mkdirSync(spoolDir, { recursive: true });
			const spool = join(spoolDir, "ex1.bin");
			writeFileSync(spool, "PDFBYTES");
			const id = fake.emitExtractRequest(record.jobId, spool, "pdf");
			await waitFor(() => expect(fake.extractReplies).toEqual([{ id, text: "converted pdf" }]));
			expect(seen).toEqual([{ text: "PDFBYTES", ext: "pdf" }]);
		} finally {
			setExtractTextHandler(undefined);
		}
	});

	it("refuses an extract ask whose spool path is not the daemon's (no conversion, no read)", async () => {
		let calls = 0;
		setExtractTextHandler(async () => {
			calls++;
			return { text: "converted" };
		});
		try {
			const registry = makeRegistry();
			registry.registerSession(handle());
			await registry.start();
			const record = await spawnVia(registry, "rg -n invoice .");
			const outside = join(tmp, "evil.pdf");
			writeFileSync(outside, "PDFBYTES");
			const id = fake.emitExtractRequest(record.jobId, outside, "pdf");
			await waitFor(() => expect(fake.extractReplies).toHaveLength(1));
			expect(fake.extractReplies[0]!.id).toBe(id);
			expect(fake.extractReplies[0]!.text).toBeUndefined();
			expect(calls).toBe(0);
		} finally {
			setExtractTextHandler(undefined);
		}
	});

	it("answers an extract ask with an error (never a hang) when no app can convert", async () => {
		setExtractTextHandler(undefined);
		const registry = makeRegistry();
		registry.registerSession(handle());
		await registry.start();
		const record = await spawnVia(registry, "rg -n invoice .");
		const spoolDir = join(agentDir, "jobs", "extract");
		mkdirSync(spoolDir, { recursive: true });
		const spool = join(spoolDir, "ex1.bin");
		writeFileSync(spool, "PDFBYTES");
		const id = fake.emitExtractRequest(record.jobId, spool, "pdf");
		await waitFor(() => expect(fake.extractReplies).toHaveLength(1));
		expect(fake.extractReplies[0]!.id).toBe(id);
		expect(fake.extractReplies[0]!.text).toBeUndefined();
		expect(fake.extractReplies[0]!.error).toContain("no app");
	});

	it("events arriving with the spawn reply are not lost", async () => {
		const registry = makeRegistry();
		registry.registerSession(handle());
		await registry.start();
		fake.burstOnSpawn = true;
		const record = await spawnVia(registry, "fast");
		const outcome = await registry.waitForJob(record.jobId, 5000);
		expect(outcome.status).toBe("exited");
	});

	it("a helper disconnect settles waiters and notices", async () => {
		const registry = makeRegistry();
		registry.registerSession(handle());
		registry.setFocused("sess-1");
		await registry.start();
		const record = await spawnVia(registry, "sleep 30");
		const waited = registry.waitForJob(record.jobId, 60_000);
		await fake.close();
		const outcome = await Promise.race([waited, new Promise<string>((r) => setTimeout(() => r("hung"), 5000))]);
		expect(outcome).not.toBe("hung");
		await waitFor(() => expect(sent.some((n) => n.content.includes("A problem in the app ended"))).toBe(true));
	});
});

describe("job output as the model reads it", () => {
	it("keeps the text between two terminal codes on one line (sudo's session markers around root)", async () => {
		const { toModelText } = await import("../src/core/jobs/registry.ts");
		const raw =
			"[sudo] password for me: \r\n\u001b]3008;start=ab;user=me;type=session\u001b\\root\r\n\u001b]3008;end=ab\u001b\\";
		expect(toModelText(raw)).toBe("[sudo] password for me: \nroot\n");
		expect(toModelText("\u001b]0;title\u0007done\n")).toBe("done\n");
	});
});
