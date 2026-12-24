// The job tool against a fake helper: list/output/write/stop wording and
// behaviour, plus the default tool set.
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import type { ExtensionToolContext } from "../src/core/extensions/types.ts";
import { HelperClient } from "../src/core/jobs/helper-client.ts";
import { JobRegistry, type SessionHandle, setJobRegistryForTest } from "../src/core/jobs/registry.ts";
import { DEFAULT_TOOL_NAMES } from "../src/core/settings-manager.ts";
import { createCodingTools } from "../src/core/tools/index.ts";
import { createJobToolDefinition } from "../src/core/tools/job.ts";
import { FakeHelper, helperAddress } from "./fake-helper.ts";

describe("job tool", () => {
	let tmp: string;
	let fake: FakeHelper;
	let socketPath: string;
	let registry: JobRegistry;

	beforeEach(async () => {
		tmp = mkdtempSync(join(tmpdir(), "runmyai-job-tool-"));
		socketPath = helperAddress(tmp, "h.sock");
		fake = new FakeHelper();
		await fake.listen(socketPath);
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
			sendNotice: async () => {},
		} satisfies SessionHandle);
		registry.setFocused("sess-1");
		await registry.start();
	});

	afterEach(async () => {
		setJobRegistryForTest(undefined);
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

	async function spawnBackgrounded(command: string): Promise<string> {
		const record = await registry.spawnJob({
			sessionId: "sess-1",
			kind: "command",
			command,
			argv: ["/bin/bash", "-c", command],
			env: {},
			cwd: tmp,
		});
		registry.markBackgrounded(record.jobId);
		return record.jobId;
	}

	it("lists nothing when no job runs", async () => {
		const tool = createJobToolDefinition(tmp);
		const result = await tool.execute("j1", { action: "list" }, undefined, undefined, ctx());
		expect((result.content[0] as { text: string }).text).toBe("No background jobs are running.");
	});

	it("lists, shows output, and writes into a running job", async () => {
		const jobId = await spawnBackgrounded("cat");
		fake.emitOutput(jobId, "first line\nsecond line\n");
		await vi.waitFor(() => expect(registry.getJob(jobId)?.newestLine).toContain("second line"));
		const tool = createJobToolDefinition(tmp);

		const list = await tool.execute("j2", { action: "list" }, undefined, undefined, ctx());
		const listText = (list.content[0] as { text: string }).text;
		expect(listText).toContain("Running background jobs:");
		expect(listText).toContain(jobId);
		expect(listText).toContain("second line");

		const out = await tool.execute(
			"j3",
			{ action: "output", job_id: jobId, max_lines: 1 },
			undefined,
			undefined,
			ctx(),
		);
		const outText = (out.content[0] as { text: string }).text;
		expect(outText).toContain("still running");
		expect(outText).toContain("second line");
		expect(outText).not.toContain("first line");

		const wrote = await tool.execute(
			"j4",
			{ action: "write", job_id: jobId, text: "hello" },
			undefined,
			undefined,
			ctx(),
		);
		expect((wrote.content[0] as { text: string }).text).toBe(`Wrote to job ${jobId}: "hello" + Enter.`);
		await vi.waitFor(() => expect(fake.written.length).toBe(1));
		expect(fake.written[0]!.data.toString()).toBe("hello\n");

		await tool.execute(
			"j5",
			{ action: "write", job_id: jobId, text: "raw", enter: false },
			undefined,
			undefined,
			ctx(),
		);
		await vi.waitFor(() => expect(fake.written.length).toBe(2));
		expect(fake.written[1]!.data.toString()).toBe("raw");
	});

	it("stop ends politely when the job exits within the grace", async () => {
		const jobId = await spawnBackgrounded("sleep 30");
		const tool = createJobToolDefinition(tmp, { stopGraceMs: 5000 });
		const stopping = tool.execute("j6", { action: "stop", job_id: jobId }, undefined, undefined, ctx());
		setTimeout(() => fake.emitExit(jobId, undefined, "SIGTERM"), 80);
		const result = await stopping;
		expect((result.content[0] as { text: string }).text).toBe(
			`Job ${jobId} stopped (it ended on the polite request).`,
		);
	});

	it("stop on a finished job says so; write to a finished job is an error", async () => {
		const jobId = await spawnBackgrounded("true");
		fake.emitExit(jobId, 3);
		await vi.waitFor(() => expect(registry.getJob(jobId)?.exit).toBeDefined());
		const tool = createJobToolDefinition(tmp);
		const stopped = await tool.execute("j7", { action: "stop", job_id: jobId }, undefined, undefined, ctx());
		expect((stopped.content[0] as { text: string }).text).toContain("has already finished (exit code 3)");
		await expect(
			tool.execute("j8", { action: "write", job_id: jobId, text: "x" }, undefined, undefined, ctx()),
		).rejects.toThrow("already finished");
	});

	it("remind sets the model's own quiet reminder time, with the approved wording", async () => {
		const jobId = await spawnBackgrounded("sleep 30");
		const tool = createJobToolDefinition(tmp);
		expect(tool.description).toContain(
			'`remind` sets when you are reminded about a quiet job: `after` (for example "45m", "3h"), or "never" for a job meant to run quietly for a long time.',
		);

		const in45 = await tool.execute(
			"jr1",
			{ action: "remind", job_id: jobId, after: "45m" },
			undefined,
			undefined,
			ctx(),
		);
		expect((in45.content[0] as { text: string }).text).toBe(`You will be reminded about job ${jobId} in 45 min.`);

		const in3h = await tool.execute(
			"jr2",
			{ action: "remind", job_id: jobId, after: "3h" },
			undefined,
			undefined,
			ctx(),
		);
		expect((in3h.content[0] as { text: string }).text).toBe(`You will be reminded about job ${jobId} in 3 h 0 min.`);

		const never = await tool.execute(
			"jr3",
			{ action: "remind", job_id: jobId, after: "never" },
			undefined,
			undefined,
			ctx(),
		);
		expect((never.content[0] as { text: string }).text).toBe(
			`You will not be reminded about job ${jobId} while it is quiet.`,
		);
		expect(registry.getJob(jobId)?.remindOverride).toEqual({ kind: "never" });

		await expect(
			tool.execute("jr4", { action: "remind", job_id: jobId }, undefined, undefined, ctx()),
		).rejects.toThrow("after is required");
		await expect(
			tool.execute("jr5", { action: "remind", job_id: jobId, after: "soon" }, undefined, undefined, ctx()),
		).rejects.toThrow('Invalid after "soon"');
	});

	it("remind on a finished job is an error", async () => {
		const jobId = await spawnBackgrounded("true");
		fake.emitExit(jobId, 0);
		await vi.waitFor(() => expect(registry.getJob(jobId)?.exit).toBeDefined());
		const tool = createJobToolDefinition(tmp);
		await expect(
			tool.execute("jr6", { action: "remind", job_id: jobId, after: "45m" }, undefined, undefined, ctx()),
		).rejects.toThrow("already finished");
	});

	it("unknown jobs are named plainly", async () => {
		const tool = createJobToolDefinition(tmp);
		await expect(
			tool.execute("j9", { action: "output", job_id: "nope" }, undefined, undefined, ctx()),
		).rejects.toThrow("Unknown background job nope");
	});

	it("the default tool set is read/bash/edit/write/job, and coding tools include job", () => {
		expect(DEFAULT_TOOL_NAMES).toEqual(["read", "bash", "edit", "write", "job"]);
		const names = createCodingTools(tmp).map((t) => t.name);
		expect(names).toContain("job");
	});
});
