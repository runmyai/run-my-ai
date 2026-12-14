// Job registry against a fake terminal-helper socket: notices, delivery
// rules, foreground waits, takeover after a harness restart.

import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { createServer, type Server, type Socket } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { HelperClient } from "../src/core/jobs/helper-client.ts";
import { JobRegistry, type SessionHandle } from "../src/core/jobs/registry.ts";

interface FakeJob {
	jobId: string;
	chunks: Buffer[];
	exited?: { code?: number; signal?: string };
}

class FakeHelper {
	readonly jobs = new Map<string, FakeJob>();
	readonly written: Array<{ jobId: string; data: Buffer }> = [];
	helperPid = 777001;
	private server: Server | undefined;
	private sockets = new Set<Socket>();
	private seq = 9000;

	async listen(path: string): Promise<void> {
		this.server = createServer((socket) => {
			this.sockets.add(socket);
			socket.setEncoding("utf8");
			let buf = "";
			socket.on("data", (chunk: string) => {
				buf += chunk;
				let idx = buf.indexOf("\n");
				while (idx >= 0) {
					const line = buf.slice(0, idx);
					buf = buf.slice(idx + 1);
					if (line.trim()) this.onLine(socket, line);
					idx = buf.indexOf("\n");
				}
			});
			socket.on("close", () => this.sockets.delete(socket));
		});
		await new Promise<void>((resolve) => this.server!.listen(path, resolve));
	}

	private send(socket: Socket, value: unknown): void {
		socket.write(`${JSON.stringify(value)}\n`);
	}

	private broadcast(value: unknown): void {
		for (const socket of this.sockets) this.send(socket, value);
	}

	private onLine(socket: Socket, line: string): void {
		const msg = JSON.parse(line) as Record<string, unknown>;
		const id = msg.id;
		switch (msg.type) {
			case "hello":
				this.send(socket, {
					id,
					ok: true,
					protocol: 1,
					helperPid: this.helperPid,
					jobs: [...this.jobs.values()]
						.filter((j) => !j.exited)
						.map((j) => ({
							jobId: j.jobId,
							kind: "command",
							pid: 1,
							startedAtMs: 0,
							state: "running",
							spoolSize: 0,
							listeningPorts: [],
						})),
				});
				break;
			case "spawn": {
				const jobId = String(msg.jobId);
				this.jobs.set(jobId, { jobId, chunks: [] });
				// The real helper creates the spool file at spawn.
				if (typeof msg.spoolPath === "string") {
					mkdirSync(join(msg.spoolPath, ".."), { recursive: true });
					writeFileSync(msg.spoolPath, "");
				}
				this.send(socket, { id, ok: true, pid: ++this.seq, sessionId: this.seq });
				break;
			}
			case "write": {
				const data = Buffer.from(String(msg.dataB64), "base64");
				this.written.push({ jobId: String(msg.jobId), data });
				this.send(socket, { id, ok: true, written: data.length });
				break;
			}
			case "resize":
				this.send(socket, { id, ok: true });
				break;
			case "snapshot": {
				const job = this.jobs.get(String(msg.jobId));
				if (!job) {
					this.send(socket, { id, ok: false, error: `unknown job ${String(msg.jobId)}` });
					break;
				}
				const data = Buffer.concat(job.chunks);
				this.send(socket, {
					id,
					ok: true,
					dataB64: data.toString("base64"),
					size: data.length,
					frontTruncated: false,
					job: {
						jobId: job.jobId,
						kind: "command",
						pid: 1,
						startedAtMs: 0,
						state: job.exited ? "exited" : "running",
						exitCode: job.exited?.code,
						signal: job.exited?.signal,
						spoolSize: data.length,
						listeningPorts: [],
					},
				});
				break;
			}
			case "list":
				this.send(socket, {
					id,
					ok: true,
					jobs: [...this.jobs.values()].map((j) => ({
						jobId: j.jobId,
						kind: "command",
						pid: 1,
						startedAtMs: 0,
						state: j.exited ? "exited" : "running",
						spoolSize: 0,
						listeningPorts: [],
					})),
				});
				break;
			case "stop":
				this.send(socket, { id, ok: true, stopping: true });
				break;
			default:
				this.send(socket, { id, ok: false, error: `unknown type ${String(msg.type)}` });
		}
	}

	emitOutput(jobId: string, text: string): void {
		const job = this.jobs.get(jobId);
		if (!job) return;
		const chunk = Buffer.from(text);
		job.chunks.push(chunk);
		this.broadcast({ type: "output", jobId, seq: job.chunks.length, dataB64: chunk.toString("base64") });
	}

	emitExit(jobId: string, code?: number, signal?: string): void {
		const job = this.jobs.get(jobId);
		if (!job) return;
		job.exited = { code, signal };
		this.broadcast({ type: "exit", jobId, code, signal, durationMs: 1000 });
	}

	async close(): Promise<void> {
		for (const socket of this.sockets) socket.destroy();
		await new Promise<void>((resolve) => (this.server ? this.server.close(() => resolve()) : resolve()));
	}
}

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
});
