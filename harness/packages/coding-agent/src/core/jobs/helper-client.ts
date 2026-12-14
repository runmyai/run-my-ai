// Client for the terminal helper (Rust, native/term-helper): one socket,
// newline-delimited JSON, requests answered by id, events unsolicited.
// The helper owns PTYs and jobs; this client is a thin pipe — all policy
// (waits, notices, ownership) lives in jobs/registry.ts.

import { connect, type Socket } from "node:net";

export interface HelperExitInfo {
	code?: number;
	signal?: string;
	durationMs?: number;
}

export interface HelperJobInfo {
	jobId: string;
	kind: string;
	pid: number;
	sessionId?: number;
	cgroupPath?: string;
	startedAtMs: number;
	state: "running" | "exited";
	exitCode?: number;
	signal?: string;
	durationMs?: number;
	spoolSize: number;
	listeningPorts: number[];
	/** (kind, place) pairs a boxed job was denied, helper-side record. */
	deniedAccesses?: Array<{ kind: string; place: string }>;
	lastOutputAtMs?: number;
	cpuPercent?: number;
	waiting?: boolean;
}

export interface HelperWelcome {
	protocol: number;
	helperPid: number;
	linuxMode?: string;
	linuxControllers?: string[];
	jobs: HelperJobInfo[];
	/** Landlock ABI the helper sees (0 = the safe workspace cannot run here). */
	landlockAbi?: number;
	/** Permission asks still pending in the helper (reconnect resync). */
	pendingPermissions?: HelperPermissionRequest[];
}

/** One permission question from the helper (`permission_request` event). */
export interface HelperPermissionRequest {
	id: string;
	jobId: string;
	kind: string;
	place: string;
	path?: string;
	host?: string;
	program?: string;
}

export type HelperEvent =
	| { type: "output"; jobId: string; seq: number; dataB64: string }
	| { type: "exit"; jobId: string; code?: number; signal?: string; durationMs: number }
	| { type: "waiting_input"; jobId: string; tailText: string }
	| { type: "echo_off" | "echo_on"; jobId: string; tailText: string }
	| { type: "listening"; jobId: string; port: number }
	| { type: "quiet"; jobId: string; cpuPercent: number; lastOutputAtMs?: number }
	| ({ type: "permission_request" } & HelperPermissionRequest);

/** The per-job safe-workspace spec carried by `spawn` (its `box` field). */
export interface HelperBoxSpec {
	version: number;
	profile: string;
	projectRoots: string[];
	tmpDir?: string;
	backupDir?: string;
	denyPaths: string[];
	preallowed: Array<{ kind: string; path: string }>;
	offline: boolean;
	admin: boolean;
}

export interface HelperSpawnSpec {
	jobId: string;
	kind: "command" | "user" | "terminal";
	argv: string[];
	env: Record<string, string>;
	cwd: string;
	spoolPath: string;
	cols: number;
	rows: number;
	box?: HelperBoxSpec;
}

interface Pending {
	resolve: (value: Record<string, unknown>) => void;
	reject: (error: Error) => void;
}

export class HelperClient {
	readonly address: string;
	private socket: Socket | undefined;
	private buffer = "";
	private nextId = 1;
	private readonly pending = new Map<string, Pending>();
	private readonly eventHandlers = new Set<(event: HelperEvent) => void>();
	private readonly welcomeHandlers = new Set<(welcome: HelperWelcome) => void>();
	private readonly disconnectHandlers = new Set<() => void>();
	private welcome: HelperWelcome | undefined;
	private connectPromise: Promise<HelperWelcome> | undefined;

	constructor(address: string) {
		this.address = address;
	}

	get configured(): boolean {
		return this.address.length > 0;
	}

	get connected(): boolean {
		return this.welcome !== undefined;
	}

	onEvent(handler: (event: HelperEvent) => void): () => void {
		this.eventHandlers.add(handler);
		return () => this.eventHandlers.delete(handler);
	}

	/** Fired after every successful hello (initial connect and reconnects). */
	onWelcome(handler: (welcome: HelperWelcome) => void): () => void {
		this.welcomeHandlers.add(handler);
		return () => this.welcomeHandlers.delete(handler);
	}

	get helperPid(): number | undefined {
		return this.welcome?.helperPid;
	}

	onDisconnect(handler: () => void): () => void {
		this.disconnectHandlers.add(handler);
		return () => this.disconnectHandlers.delete(handler);
	}

	/** Connect (once) and hello; resolves with the welcome (job list included). */
	async ensureConnected(): Promise<HelperWelcome> {
		if (this.welcome) return this.welcome;
		if (!this.connectPromise) {
			this.connectPromise = this.connectAndHello().finally(() => {
				this.connectPromise = undefined;
			});
		}
		return this.connectPromise;
	}

	private async connectAndHello(): Promise<HelperWelcome> {
		if (!this.configured) throw new Error("terminal helper is not configured (RUNMYAI_TERM_HELPER unset)");
		const socket = connect(this.address);
		this.socket = socket;
		socket.setEncoding("utf8");
		socket.on("data", (chunk: string) => this.onData(chunk));
		const closed = new Promise<never>((_resolve, reject) => {
			// Handled via the race below; this catch only marks the promise
			// handled for the case where hello wins and close comes later.
			socket.once("error", (err) => reject(err instanceof Error ? err : new Error(String(err))));
			socket.once("close", () => {
				if (this.socket === socket) this.socket = undefined;
				this.welcome = undefined;
				for (const pending of this.pending.values()) pending.reject(new Error("terminal helper disconnected"));
				this.pending.clear();
				for (const handler of this.disconnectHandlers) handler();
			});
		});
		closed.catch(() => {});
		try {
			await new Promise<void>((resolve, reject) => {
				socket.once("connect", resolve);
				socket.once("error", reject);
			});
			const reply = await Promise.race([this.requestRaw("hello", { protocol: 1, harnessPid: process.pid }), closed]);
			this.welcome = reply as unknown as HelperWelcome;
			for (const handler of this.welcomeHandlers) handler(this.welcome);
			return this.welcome;
		} catch (error) {
			socket.destroy();
			throw error instanceof Error ? error : new Error(String(error));
		}
	}

	private onData(chunk: string): void {
		this.buffer += chunk;
		let idx = this.buffer.indexOf("\n");
		while (idx >= 0) {
			const line = this.buffer.slice(0, idx);
			this.buffer = this.buffer.slice(idx + 1);
			if (line.trim()) this.onLine(line);
			idx = this.buffer.indexOf("\n");
		}
	}

	private onLine(line: string): void {
		let msg: Record<string, unknown>;
		try {
			msg = JSON.parse(line) as Record<string, unknown>;
		} catch {
			return;
		}
		if (typeof msg.id === "string" && this.pending.has(msg.id)) {
			const pending = this.pending.get(msg.id)!;
			this.pending.delete(msg.id);
			if (msg.ok === true) pending.resolve(msg);
			else pending.reject(new Error(typeof msg.error === "string" ? msg.error : "helper request failed"));
			return;
		}
		if (typeof msg.type === "string") {
			const event = msg as unknown as HelperEvent;
			for (const handler of this.eventHandlers) handler(event);
		}
	}

	private requestRaw(type: string, fields: Record<string, unknown>): Promise<Record<string, unknown>> {
		const socket = this.socket;
		if (!socket) return Promise.reject(new Error("terminal helper is not connected"));
		const id = `r${this.nextId++}`;
		const promise = new Promise<Record<string, unknown>>((resolve, reject) => {
			this.pending.set(id, { resolve, reject });
		});
		socket.write(`${JSON.stringify({ id, type, ...fields })}\n`);
		return promise;
	}

	private async request(type: string, fields: Record<string, unknown>): Promise<Record<string, unknown>> {
		await this.ensureConnected();
		return this.requestRaw(type, fields);
	}

	async spawn(spec: HelperSpawnSpec): Promise<{
		pid: number;
		sessionId?: number;
		boxed?: boolean;
		boxUnavailable?: boolean;
		landlockAbi?: number;
		gatePort?: number;
	}> {
		const reply = await this.request("spawn", { ...spec });
		return {
			pid: Number(reply.pid ?? 0),
			sessionId: reply.sessionId as number | undefined,
			boxed: reply.boxed as boolean | undefined,
			boxUnavailable: reply.boxUnavailable as boolean | undefined,
			landlockAbi: reply.landlockAbi as number | undefined,
			gatePort: reply.gatePort as number | undefined,
		};
	}

	/** Answer a pending permission ask; resolves whether the helper still held it. */
	async permissionReply(permissionId: string, decision: "allow_once" | "always" | "deny"): Promise<boolean> {
		const reply = await this.request("permission_reply", { permissionId, decision });
		return reply.resolved === true;
	}

	async write(jobId: string, dataB64: string): Promise<number> {
		const reply = await this.request("write", { jobId, dataB64 });
		return Number(reply.written ?? 0);
	}

	async resize(jobId: string, cols: number, rows: number): Promise<void> {
		await this.request("resize", { jobId, cols, rows });
	}

	async snapshot(
		jobId: string,
		maxBytes: number,
		fromOffset?: number,
	): Promise<{ dataB64: string; size: number; frontTruncated: boolean; job: HelperJobInfo }> {
		const fields: Record<string, unknown> = { jobId, maxBytes };
		if (fromOffset !== undefined) fields.fromOffset = fromOffset;
		const reply = await this.request("snapshot", fields);
		return reply as unknown as { dataB64: string; size: number; frontTruncated: boolean; job: HelperJobInfo };
	}

	async list(): Promise<HelperJobInfo[]> {
		const reply = await this.request("list", {});
		return (reply.jobs as HelperJobInfo[] | undefined) ?? [];
	}

	async stop(jobId: string, graceMs?: number): Promise<void> {
		const fields: Record<string, unknown> = { jobId };
		if (graceMs !== undefined) fields.graceMs = graceMs;
		await this.request("stop", fields);
	}

	close(): void {
		this.socket?.destroy();
		this.socket = undefined;
		this.welcome = undefined;
	}
}
