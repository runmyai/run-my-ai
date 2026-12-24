/**
 * A stdio connector process running as a helper pipe job, spoken to over the helper's
 * socket (the helper stops it when the app ends).
 *
 * Pipe jobs are real pipes, not a terminal: a PTY would echo input, translate newlines and
 * merge the server's stderr into its stdout (and a Node server resets its stdin TTY to cooked
 * mode at startup anyway), any of which corrupts JSON-RPC framing. The helper spawns the
 * program with piped stdio, streams stdout as output events, stderr as
 * `stream: "stderr"` events, and gives the program EOF on `close_stdin`. The harness's
 * scrubbed environment is the job's environment.
 */

import { mkdirSync } from "node:fs";
import { dirname } from "node:path";
import { type McpPipe, PipeTransport } from "@earendil-works/pi-mcp";
import type { HelperEvent, HelperSpawnSpec } from "../../core/jobs/helper-client.ts";

/** The slice of the helper client this pipe needs (satisfied by HelperClient). */
export interface HelperPipeClient {
	spawn(spec: HelperSpawnSpec): Promise<{ pid: number }>;
	write(jobId: string, dataB64: string): Promise<number>;
	closeStdin(jobId: string): Promise<void>;
	stop(jobId: string, graceMs?: number): Promise<void>;
	onEvent(handler: (event: HelperEvent) => void): () => void;
}

export interface HelperPipeOptions {
	client: HelperPipeClient;
	jobId: string;
	argv: string[];
	env: Record<string, string>;
	cwd: string;
	spoolPath: string;
	/** How long closing stdin may take to end the program before the job is stopped. */
	closeTimeoutMs?: number;
}

class HelperMcpPipe implements McpPipe {
	readonly exited: Promise<unknown>;
	private readonly resolveExited: (value: unknown) => void;
	private readonly rejectExited: (error: unknown) => void;
	private readonly options: HelperPipeOptions;
	private readonly stdoutHandler: (bytes: Uint8Array) => void;
	private readonly stderrHandler: (bytes: Uint8Array) => void;
	private settled = false;
	private writes: Promise<void> = Promise.resolve();
	private unsubscribe: (() => void) | undefined;

	constructor(
		options: HelperPipeOptions,
		onStdout: (bytes: Uint8Array) => void,
		onStderr: (bytes: Uint8Array) => void,
	) {
		this.options = options;
		this.stdoutHandler = onStdout;
		this.stderrHandler = onStderr;
		let resolveExited!: (value: unknown) => void;
		let rejectExited!: (error: unknown) => void;
		this.exited = new Promise((resolve, reject) => {
			resolveExited = resolve;
			rejectExited = reject;
		});
		this.resolveExited = resolveExited;
		this.rejectExited = rejectExited;
	}

	async start(): Promise<void> {
		const { client, jobId, spoolPath, cwd, env } = this.options;
		mkdirSync(dirname(spoolPath), { recursive: true });
		this.unsubscribe = client.onEvent((event) => this.onHelperEvent(event));
		await client.spawn({
			jobId,
			kind: "pipe",
			argv: this.options.argv,
			env,
			cwd,
			spoolPath,
			cols: 120,
			rows: 30,
		});
	}

	private onHelperEvent(event: HelperEvent): void {
		if (event.jobId !== this.options.jobId) return;
		if (event.type === "output") {
			const bytes = Buffer.from(event.dataB64, "base64");
			if (event.stream === "stderr") this.stderrHandler(bytes);
			else this.stdoutHandler(bytes);
		} else if (event.type === "exit") {
			this.settle(true, undefined);
		}
	}

	private settle(ok: boolean, error: unknown): void {
		if (this.settled) return;
		this.settled = true;
		this.unsubscribe?.();
		if (ok) this.resolveExited(undefined);
		else this.rejectExited(error);
	}

	write(data: Uint8Array | string): void {
		const bytes = typeof data === "string" ? Buffer.from(data, "utf8") : Buffer.from(data);
		const encoded = bytes.toString("base64");
		const { client, jobId } = this.options;
		this.writes = this.writes.then(async () => {
			if (this.settled) return;
			try {
				await client.write(jobId, encoded);
			} catch (error) {
				this.settle(false, error);
			}
		});
	}

	closeStdin(): void {
		void this.options.client.closeStdin(this.options.jobId).catch((error: unknown) => {
			this.settle(false, error);
		});
	}

	async close(): Promise<void> {
		await this.options.client.stop(this.options.jobId, 0).catch(() => undefined);
		// The exit event settles `exited`; never hang a shutdown on a helper that stopped answering.
		await Promise.race([this.exited.catch(() => undefined), new Promise((resolve) => setTimeout(resolve, 2_000))]);
		this.settle(true, undefined);
	}
}

/** A PipeTransport whose program is a helper pipe job (see the file header). */
export function createHelperPipeTransport(options: HelperPipeOptions): PipeTransport {
	return new PipeTransport({
		...(options.closeTimeoutMs === undefined ? {} : { closeTimeoutMs: options.closeTimeoutMs }),
		open: async (handlers) => {
			const pipe = new HelperMcpPipe(options, handlers.onStdout, handlers.onStderr);
			await pipe.start();
			return pipe;
		},
	});
}
