import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, describe, expect, it } from "vitest";
import type { HelperEvent, HelperSpawnSpec } from "../src/core/jobs/helper-client.ts";
import { createHelperPipeTransport, type HelperPipeClient } from "../src/extensions/mcp/helper-pipe.ts";

class FakeHelperClient implements HelperPipeClient {
	spec: HelperSpawnSpec | undefined;
	writes: string[] = [];
	closes = 0;
	stops: string[] = [];
	private handlers = new Set<(event: HelperEvent) => void>();
	exitOnCloseStdin = true;

	async spawn(spec: HelperSpawnSpec) {
		this.spec = spec;
		return { pid: 4242 };
	}
	async write(_jobId: string, dataB64: string): Promise<number> {
		this.writes.push(Buffer.from(dataB64, "base64").toString("utf8"));
		return 1;
	}
	async closeStdin(jobId: string): Promise<void> {
		this.closes++;
		if (this.exitOnCloseStdin) this.emit({ type: "exit", jobId, code: 0, durationMs: 5 });
	}
	async stop(jobId: string): Promise<void> {
		this.stops.push(jobId);
		this.emit({ type: "exit", jobId, code: 0, durationMs: 5 });
	}
	onEvent(handler: (event: HelperEvent) => void): () => void {
		this.handlers.add(handler);
		return () => this.handlers.delete(handler);
	}
	emit(event: HelperEvent): void {
		for (const handler of this.handlers) handler(event);
	}
	output(jobId: string, text: string, stream?: string): void {
		this.emit({
			type: "output",
			jobId,
			seq: 1,
			dataB64: Buffer.from(text, "utf8").toString("base64"),
			...(stream ? { stream } : {}),
		});
	}
}

describe("helper pipe transport", () => {
	const dirs: string[] = [];
	afterEach(() => {
		for (const dir of dirs.splice(0)) rmSync(dir, { recursive: true, force: true });
	});

	function setup(client: FakeHelperClient) {
		const dir = mkdtempSync(join(tmpdir(), "pi-mcp-pipe-"));
		dirs.push(dir);
		const transport = createHelperPipeTransport({
			client,
			jobId: "mcp-demo-1",
			argv: ["node", "srv.js", "--flag"],
			env: { TOKEN: "s3cr3t" },
			cwd: "/work",
			spoolPath: join(dir, "job.out"),
			closeTimeoutMs: 50,
		});
		return { transport };
	}

	it("spawns the server directly as a pipe job and streams both directions", async () => {
		const client = new FakeHelperClient();
		const { transport } = setup(client);
		const seen: string[] = [];
		transport.onMessage((message) => seen.push(JSON.stringify(message)));
		await transport.start();
		expect(client.spec).toMatchObject({
			jobId: "mcp-demo-1",
			kind: "pipe",
			argv: ["node", "srv.js", "--flag"],
			env: { TOKEN: "s3cr3t" },
			cwd: "/work",
		});

		await transport.send({ jsonrpc: "2.0", id: 1, method: "ping" });
		expect(client.writes).toEqual(['{"jsonrpc":"2.0","id":1,"method":"ping"}\n']);

		client.output("mcp-demo-1", '{"jsonrpc":"2.0","id":1,"result":{}}\n');
		client.output("mcp-demo-1", "some log\n", "stderr");
		client.output("someone-else", '{"jsonrpc":"2.0","id":9,"result":{}}\n');
		await viWait(() => expect(seen).toHaveLength(1));
		expect(seen[0]).toContain('"result"');
		expect(transport.stderr).toContain("some log");

		// Closing stdin ends the program (EOF); no stop needed when it exits in time.
		await transport.close();
		expect(client.closes).toBe(1);
		expect(client.stops).toEqual([]);
	});

	it("stops the job when the program does not exit on stdin close", async () => {
		const client = new FakeHelperClient();
		client.exitOnCloseStdin = false;
		const { transport } = setup(client);
		await transport.start();
		await transport.close();
		expect(client.closes).toBe(1);
		expect(client.stops).toEqual(["mcp-demo-1"]);
	});
});

async function viWait(cond: () => void): Promise<void> {
	const deadline = Date.now() + 5000;
	for (;;) {
		try {
			cond();
			return;
		} catch (error) {
			if (Date.now() > deadline) throw error;
			await new Promise((resolve) => setTimeout(resolve, 10));
		}
	}
}
