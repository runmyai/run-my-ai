// A fake terminal-helper socket server for registry/tool tests: speaks the
// helper protocol in-memory, tests drive output/exit events by hand.
import { mkdirSync, writeFileSync } from "node:fs";
import { createServer, type Server, type Socket } from "node:net";
import { basename, join } from "node:path";

export interface FakeJob {
	jobId: string;
	chunks: Buffer[];
	exited?: { code?: number; signal?: string };
	listeningPorts?: number[];
	waiting?: boolean;
}

/** The address of a helper of the test folder [dir]: a socket in it, on Windows a pipe named after it. */
export function helperAddress(dir: string, name: string): string {
	return process.platform === "win32" ? `\\\\.\\pipe\\${basename(dir)}-${name}` : join(dir, name);
}

export class FakeHelper {
	readonly jobs = new Map<string, FakeJob>();
	readonly written: Array<{ jobId: string; data: Buffer; secret?: boolean }> = [];
	/** stop requests received, in order. */
	readonly stops: Array<{ jobId: string; graceMs?: number }> = [];
	/** The `env` each spawn carried, by job id. */
	readonly spawnEnvs = new Map<string, Record<string, unknown>>();
	/** The masks each spawn carried, by job id. */
	readonly spawnMasks = new Map<string, string[]>();
	/** Values registered for masking, by job id. */
	readonly registeredMasks = new Map<string, string[]>();
	/** extract_text_reply answers received, in order. */
	readonly extractReplies: Array<{ id: string; text?: string; error?: string }> = [];
	/** Runs when a spawn arrives, before the spawn reply is sent: tests emit
	 * output/exit events that race the registration this way. */
	onSpawnRequest: ((jobId: string) => void) | undefined;
	/** When true, spawn replies with output+exit in the same write. */
	burstOnSpawn = false;
	helperPid = 777001;
	/** Reported as lastOutputAtMs in hello/snapshot job info (0 = omit-ish now). */
	lastOutputAtMs = 0;
	cpuPercent = 0;
	diskBytes = 0;
	private server: Server | undefined;
	private sockets = new Set<Socket>();
	private seq = 9000;

	async listen(path: string): Promise<void> {
		this.server = createServer((socket) => {
			this.sockets.add(socket);
			socket.on("error", () => {
				// A registry disposing mid-flight resets its socket; that is
				// a normal disconnect for the fake, not a test failure.
			});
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
							listeningPorts: j.listeningPorts ?? [],
							lastOutputAtMs: this.lastOutputAtMs || Date.now(),
							cpuPercent: this.cpuPercent,
							diskBytes: this.diskBytes,
							waiting: j.waiting ?? false,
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
				if (msg.env !== undefined && typeof msg.env === "object") {
					this.spawnEnvs.set(jobId, msg.env as Record<string, unknown>);
				}
				if (Array.isArray(msg.masks))
					this.spawnMasks.set(
						jobId,
						msg.masks.filter((v): v is string => typeof v === "string"),
					);
				this.onSpawnRequest?.(jobId);
				const reply = {
					id,
					ok: true,
					pid: ++this.seq,
					sessionId: this.seq,
				};
				if (this.burstOnSpawn) {
					// Reply, output and exit in ONE write: events arriving
					// in the same chunk as the spawn reply.
					const job = this.jobs.get(jobId)!;
					const chunk = Buffer.from("burst\n");
					job.chunks.push(chunk);
					job.exited = { code: 0 };
					socket.write(
						`${JSON.stringify(reply)}\n` +
							`${JSON.stringify({ type: "output", jobId, seq: job.chunks.length, dataB64: chunk.toString("base64") })}\n` +
							`${JSON.stringify({ type: "exit", jobId, code: 0, durationMs: 1000 })}\n`,
					);
				} else {
					this.send(socket, reply);
				}
				break;
			}
			case "register_masks": {
				const jobId = String(msg.jobId);
				const values =
					(msg.values as unknown[] | undefined)?.filter((v): v is string => typeof v === "string") ?? [];
				this.registeredMasks.set(jobId, [...(this.registeredMasks.get(jobId) ?? []), ...values]);
				this.send(socket, { id, ok: true });
				break;
			}
			case "extract_text_reply": {
				this.extractReplies.push({
					id: String(msg.extractId),
					...(typeof msg.text === "string" ? { text: msg.text } : {}),
					...(typeof msg.error === "string" ? { error: msg.error } : {}),
				});
				this.send(socket, { id, ok: true, resolved: true });
				break;
			}
			case "write": {
				const data = Buffer.from(String(msg.dataB64), "base64");
				this.written.push({ jobId: String(msg.jobId), data, secret: msg.secret === true });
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
					seq: job.chunks.length,
					job: {
						jobId: job.jobId,
						kind: "command",
						pid: 1,
						startedAtMs: 0,
						state: job.exited ? "exited" : "running",
						exitCode: job.exited?.code,
						signal: job.exited?.signal,
						spoolSize: data.length,
						listeningPorts: job.listeningPorts ?? [],
						lastOutputAtMs: this.lastOutputAtMs || Date.now(),
						cpuPercent: this.cpuPercent,
						diskBytes: this.diskBytes,
						waiting: job.waiting ?? false,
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
						listeningPorts: j.listeningPorts ?? [],
						lastOutputAtMs: this.lastOutputAtMs || Date.now(),
						cpuPercent: this.cpuPercent,
						diskBytes: this.diskBytes,
						waiting: j.waiting ?? false,
					})),
				});
				break;
			case "stop":
				this.stops.push({
					jobId: String(msg.jobId),
					...(typeof msg.graceMs === "number" ? { graceMs: msg.graceMs } : {}),
				});
				this.send(socket, { id, ok: true, stopping: true });
				break;
			default:
				this.send(socket, { id, ok: false, error: `unknown type ${String(msg.type)}` });
		}
	}

	emitOutput(jobId: string, text: string): void {
		const job = this.jobs.get(jobId);
		if (!job) return;
		job.waiting = false;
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

	emitEchoOff(jobId: string, tailText = "Password: "): void {
		const job = this.jobs.get(jobId);
		if (job) job.waiting = true;
		this.broadcast({ type: "echo_off", jobId, tailText });
	}

	emitEchoOn(jobId: string): void {
		const job = this.jobs.get(jobId);
		if (job) job.waiting = false;
		this.broadcast({ type: "echo_on", jobId, tailText: "" });
	}

	emitWaitingInput(jobId: string, tailText = "Name? "): void {
		const job = this.jobs.get(jobId);
		if (job) job.waiting = true;
		this.broadcast({ type: "waiting_input", jobId, tailText });
	}

	/** Raise an extract-text ask the way the helper's per-job listener does; returns its id. */
	emitExtractRequest(jobId: string, path: string, ext: string): string {
		const id = `ex${this.seq++}`;
		this.broadcast({ type: "extract_text_request", id, jobId, path, ext });
		return id;
	}

	emitListening(jobId: string, port: number): void {
		const job = this.jobs.get(jobId);
		if (job) {
			job.listeningPorts ??= [];
			if (!job.listeningPorts.includes(port)) job.listeningPorts.push(port);
		}
		this.broadcast({ type: "listening", jobId, port });
	}

	/** Destroy the current sockets only (the server stays up for a reconnect). */
	dropConnections(): void {
		for (const socket of this.sockets) socket.destroy();
	}

	async close(): Promise<void> {
		for (const socket of this.sockets) socket.destroy();
		await new Promise<void>((resolve) => (this.server ? this.server.close(() => resolve()) : resolve()));
	}
}
