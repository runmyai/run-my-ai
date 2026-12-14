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

	function makeRegistry(): JobRegistry {
		const registry = new JobRegistry({
			client: new HelperClient(socketPath),
			agentDir,
			bundleWindowMs: 5,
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
		await vi.waitFor(() => expect(sent.length).toBe(1));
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
		await vi.waitFor(() => expect(sent.length).toBe(1));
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
		await vi.waitFor(() => expect(registry.pendingNotices("sess-1").length).toBe(1));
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
		await vi.waitFor(() => expect(sent.length).toBe(1));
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
		await vi.waitFor(() => expect(registry.pendingNotices("sess-1").length).toBe(1));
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
		await vi.waitFor(() => expect(second.pendingNotices("sess-1").length).toBe(1));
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
		await vi.waitFor(() => expect(registry.pendingNotices("sess-1").length).toBe(1));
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
		await vi.waitFor(() => expect(existsSync(record.spoolPath)).toBe(false));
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
		await vi.waitFor(() => expect(registry.getJob(record.jobId)?.exit).toBeDefined());
		expect(existsSync(record.spoolPath)).toBe(true);
		expect(registry.listJobs().map((j) => j.jobId)).toEqual([record.jobId]);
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
