// The permission channel between the helper, the registry (policy) and the
// app-facing RPC events: cards, answers, Always caching, decline lines,
// the box spec per spawn, pending across a registry restart, and the
// unboxed card. Fake helper for the channel units; the real helper binary
// for the end-to-end runs (skipped when it has not been built).

import { type ChildProcess, spawn } from "node:child_process";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { fauxAssistantMessage, fauxToolCall } from "@earendil-works/pi-ai";
import { Type } from "typebox";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import type { ExtensionToolContext } from "../src/core/extensions/types.ts";
import { HelperClient } from "../src/core/jobs/helper-client.ts";
import { JobRegistry, type SessionHandle, setJobRegistryForTest } from "../src/core/jobs/registry.ts";
import { sessionEntryToContextMessages } from "../src/core/session-manager.ts";
import { createBashToolDefinition } from "../src/core/tools/bash.ts";
import { createJobToolDefinition } from "../src/core/tools/job.ts";
import tokenWingExtension from "../src/extensions/tokenwing/index.ts";
import { setSavedSkillKeys } from "../src/extensions/tokenwing/skills.ts";
import { FakeHelper, helperAddress } from "./fake-helper.ts";
import { createHarness, createTestUiContext } from "./suite/harness.ts";

type RpcEvent = Record<string, unknown>;

const passwordEnteredJobs: string[] = [];
const pickTexts: Array<{ text: string; details: Record<string, unknown> }> = [];
const pickDones: Array<Record<string, unknown>> = [];

function makeHandle(tmp: string, project: string): SessionHandle {
	return {
		sessionId: "sess-1",
		getSessionFile: () => join(tmp, "chat.jsonl"),
		getCwd: () => project,
		isStreaming: () => false,
		appendJobEntry: () => {},
		appendPasswordEntered: (jobId) => {
			passwordEnteredJobs.push(jobId);
		},
		appendSecretPick: async (text, details) => {
			pickTexts.push({ text, details });
		},
		appendSecretPickDone: (data) => {
			pickDones.push(data);
		},
		sendNotice: async () => {},
	};
}

// Condition waits with a generous bound: under heavy machine load the
// bare vi.waitFor default (1 s) is not enough for events that are merely
// slow, which made these suites flaky while passing alone.
const waitFor = (cond: () => void, opts?: { timeout?: number; interval?: number }) =>
	vi.waitFor(cond, { timeout: Math.max(opts?.timeout ?? 0, 60000), interval: opts?.interval ?? 25 });

describe("passwords and secrets over the fake helper", () => {
	let tmp: string;
	let project: string;
	let fake: FakeHelper;
	let registry: JobRegistry;
	let events: RpcEvent[];

	beforeEach(async () => {
		pickTexts.length = 0;
		pickDones.length = 0;
		tmp = mkdtempSync(join(tmpdir(), "runmyai-passwords-"));
		project = join(tmp, "project");
		mkdirSync(project, { recursive: true });
		fake = new FakeHelper();
		await fake.listen(helperAddress(tmp, "h.sock"));
		events = [];
		registry = new JobRegistry({
			client: new HelperClient(helperAddress(tmp, "h.sock")),
			// The app layout: agent dir inside the data folder's harness folder.
			agentDir: join(tmp, "data", "harness", "agent"),
			bundleWindowMs: 5,
		});
		setJobRegistryForTest(registry);
		registry.setRpcEventSink((e) => events.push(e));
		registry.registerSession(makeHandle(tmp, project));
		await registry.start();
	});

	afterEach(async () => {
		setJobRegistryForTest(undefined);
		await fake.close();
		rmSync(tmp, { recursive: true, force: true });
	});

	async function spawnCommand(command = "cat /outside/x.txt") {
		return registry.spawnJob({
			sessionId: "sess-1",
			kind: "command",
			command,
			argv: ["cat", "/outside/x.txt"],
			env: {},
			cwd: project,
		});
	}

	it("passwordInput writes the value to the job as a secret fill", async () => {
		const record = await spawnCommand();
		await registry.passwordInput(record.jobId, "hunter2");
		await waitFor(() => expect(fake.written).toHaveLength(1));
		expect(fake.written[0].jobId).toBe(record.jobId);
		expect(fake.written[0].data.toString("utf8")).toBe("hunter2\n");
		expect(fake.written[0].secret).toBe(true);
		// ...and records the fill in the chat file (display-only entry).
		expect(passwordEnteredJobs).toEqual([record.jobId]);
		// ...and the model learns the command goes on (it last heard it was waiting for a password).
		expect(registry.pendingNotices("sess-1").map((n) => n.text)).toContainEqual(
			expect.stringContaining("The user typed the password for cat /outside/x.txt. It goes on as background job"),
		);
		// A plain custom entry never reaches the model context.
		expect(
			sessionEntryToContextMessages({
				type: "custom",
				customType: "runmyai-password-entered",
				data: { jobId: record.jobId },
				id: "x1",
				parentId: null,
				timestamp: new Date().toISOString(),
			} as never),
		).toEqual([]);
	});

	it("echo_on after a password fill reports the acceptance once", async () => {
		const record = await spawnCommand();
		await registry.passwordInput(record.jobId, "hunter2");
		fake.emitEchoOn(record.jobId);
		await waitFor(() =>
			expect(events.some((e) => e.type === "job_password_accepted" && e.jobId === record.jobId)).toBe(true),
		);
		fake.emitEchoOn(record.jobId);
		await new Promise((resolve) => setTimeout(resolve, 50));
		expect(events.filter((e) => e.type === "job_password_accepted")).toHaveLength(1);
	});

	it("passwordCancel stops the job and the stopped notice carries the cancel line", async () => {
		const record = await spawnCommand();
		registry.markBackgrounded(record.jobId);
		await registry.passwordCancel(record.jobId);
		fake.emitExit(record.jobId, 1);
		await waitFor(() => expect(registry.pendingNotices("sess-1").some((n) => n.jobId === record.jobId)).toBe(true));
		const notice = registry.pendingNotices("sess-1").find((n) => n.jobId === record.jobId)!;
		expect(notice.text).toContain(
			"The user cancelled the password for cat /outside/x.txt, so the command was stopped.",
		);
	});

	it("helper events racing the spawn registration are queued, not dropped", async () => {
		fake.onSpawnRequest = (jobId) => {
			fake.emitEchoOff(jobId, "Password: ");
		};
		try {
			const record = await spawnCommand();
			await waitFor(() =>
				expect(events.some((e) => e.type === "job_password_wait" && e.jobId === record.jobId)).toBe(true),
			);
		} finally {
			fake.onSpawnRequest = undefined;
		}
	});

	it("a reconnect takeover settles crashed jobs", async () => {
		const record = await spawnCommand();
		const waiting = registry.waitForJob(record.jobId, 60_000);
		// The helper lost the job while disconnected: the reconnect takeover
		// ends it, settles the waiter and reports the crash.
		fake.jobs.delete(record.jobId);
		fake.dropConnections();
		const outcome = await waiting;
		expect(outcome.status).toBe("background");
		await waitFor(() =>
			expect(registry.pendingNotices("sess-1").some((n) => n.text.includes("A problem in the app ended"))).toBe(
				true,
			),
		);
	}, 15_000);

	it("a same-process helper reconnect resyncs silently, with no false restart notice", async () => {
		const record = await spawnCommand();
		fake.helperPid = 888002;
		fake.dropConnections();
		await waitFor(() => expect(registry.helperClient.connected).toBe(false));
		await registry.helperClient.ensureConnected();
		// The takeover ran (the record follows the new helper pid)…
		await waitFor(() => expect(registry.getJob(record.jobId)?.helperPid).toBe(888002));
		await new Promise((resolve) => setTimeout(resolve, 100));
		expect(registry.getJob(record.jobId)?.exit).toBeUndefined();
		expect(registry.pendingNotices("sess-1").some((n) => n.text.includes("Part of the app restarted"))).toBe(false);
	}, 15_000);

	it("a pick for a command still in its call lets the call go on: the model reads the question after its reply", async () => {
		const record = await spawnCommand();
		const waiting = registry.waitForJob(record.jobId, 60_000);
		fake.emitEchoOff(record.jobId, "Password: ");
		await waitFor(() => expect(events.some((e) => e.type === "job_password_wait")).toBe(true));
		await registry.requestSecretPick({
			jobId: record.jobId,
			promptTail: "Password: ",
			commandLabel: record.command,
			entries: [{ id: "e1", name: "One", uses: [] }],
		});
		expect(await waiting).toMatchObject({ status: "background", reason: "waiting" });
	});

	it("job_password_wait and job_waiting_input carry their session", async () => {
		const record = await spawnCommand();
		fake.emitEchoOff(record.jobId, "Password: ");
		await waitFor(() => expect(events.some((e) => e.type === "job_password_wait")).toBe(true));
		expect(events.find((e) => e.type === "job_password_wait")).toMatchObject({
			jobId: record.jobId,
			sessionId: "sess-1",
			commandLabel: "cat /outside/x.txt",
		});
		fake.emitWaitingInput(record.jobId, "Name? ");
		await waitFor(() => expect(events.some((e) => e.type === "job_waiting_input")).toBe(true));
		expect(events.find((e) => e.type === "job_waiting_input")).toMatchObject({
			jobId: record.jobId,
			sessionId: "sess-1",
		});
	});

	it("the hidden pick asks in its exact words and a strict number answer fills the entry", async () => {
		const record = await spawnCommand();
		const pickId = await registry.requestSecretPick({
			jobId: record.jobId,
			promptTail: "Password for 'https://github.com':",
			commandLabel: record.command,
			entries: [
				{ id: "e1", name: "Password for gitlab.com", uses: [{ program: "git", target: "gitlab.com" }] },
				{
					id: "e2",
					name: "Admin password for this PC (user harin)",
					uses: [{ program: "admin", target: "harin" }],
				},
			],
		});
		expect(pickId).toBeTruthy();
		expect(pickTexts).toHaveLength(1);
		expect(pickTexts[0]!.text).toContain(
			"A command needs a password (Password for 'https://github.com':, from cat /outside/x.txt). Saved passwords:",
		);
		expect(pickTexts[0]!.text).toContain("0. None of these");
		expect(pickTexts[0]!.text).toContain("1. Password for gitlab.com - used for git gitlab.com");
		expect(pickTexts[0]!.text).toContain("2. Admin password for this PC (user harin) - used for admin harin");
		expect(pickTexts[0]!.text).toContain("Answer with just the number.");
		// Not yet delivered to the model: an assistant message now (the
		// current turn continuing) must not consume the pick.
		expect(registry.answerSecretPickText("sess-1", "2", new Set())).toBe(false);
		expect(registry.answerSecretPickText("sess-1", "2", new Set([pickId]))).toBe(true);
		await waitFor(() => expect(pickDones).toHaveLength(1));
		expect(pickDones[0]).toMatchObject({ jobId: record.jobId, entryId: "e2", answered: true });
		expect(events).toContainEqual(
			expect.objectContaining({ type: "secret_pick_done", jobId: record.jobId, entryId: "e2", wrongAnswer: false }),
		);
	});

	it("a non-number pick answer is none, told to the model in its exact words", async () => {
		const record = await spawnCommand();
		const pickId = await registry.requestSecretPick({
			jobId: record.jobId,
			promptTail: "Password:",
			commandLabel: record.command,
			entries: [{ id: "e1", name: "One", uses: [] }],
		});
		expect(registry.answerSecretPickText("sess-1", "the first one, definitely", new Set([pickId]))).toBe(true);
		await waitFor(() => expect(pickDones).toHaveLength(1));
		expect(pickDones[0]).toMatchObject({ entryId: null, wrongAnswer: true, answered: true });
		expect(events).toContainEqual(
			expect.objectContaining({ type: "secret_pick_done", entryId: null, wrongAnswer: true }),
		);
		await waitFor(() =>
			expect(
				registry
					.pendingNotices("sess-1")
					.some((n) =>
						n.text.includes(
							'Your last answer was not a number, so it was taken as "none of these". The user is being asked to type the password.',
						),
					),
			).toBe(true),
		);
	});

	it("secret fills round-trip through the app, unknown names answer null", async () => {
		const pending = registry.requestSecretFill("MYKEY");
		await waitFor(() =>
			expect(events.some((e) => e.type === "secret_fill_request" && e.name === "MYKEY")).toBe(true),
		);
		const request = events.find((e) => e.type === "secret_fill_request")!;
		expect(registry.answerSecretFill(String(request.id), "s3cr3t-value")).toBe(true);
		await expect(pending).resolves.toBe("s3cr3t-value");

		const missing = registry.requestSecretFill("NOPE");
		await waitFor(() => expect(events.some((e) => e.type === "secret_fill_request" && e.name === "NOPE")).toBe(true));
		const missingRequest = events.find((e) => e.type === "secret_fill_request" && e.name === "NOPE")!;
		registry.answerSecretFill(String(missingRequest.id), null);
		await expect(missing).resolves.toBeNull();
	});

	it("save-secret answers tell the model the outcome", async () => {
		const pending = registry.requestSecretSave("sess-1", "GitHub token");
		await waitFor(() =>
			expect(events.some((e) => e.type === "secret_save_request" && e.description === "GitHub token")).toBe(true),
		);
		const request = events.find((e) => e.type === "secret_save_request")!;
		expect(registry.answerSecretSave(String(request.id), true, "GitHub token")).toBe(true);
		await expect(pending).resolves.toEqual({ saved: true, name: "GitHub token" });
		await waitFor(() =>
			expect(
				registry.pendingNotices("sess-1").some((n) => n.text.includes('saved the password as "GitHub token"')),
			).toBe(true),
		);
	});

	it("a $NAME fill rides the spawn env masked, and never reaches the result", async () => {
		const tool = createBashToolDefinition(project);
		const ctx2 = {
			cwd: project,
			sessionManager: {
				getSessionId: () => "sess-1",
				getSessionFile: () => join(tmp, "chat.jsonl"),
			},
			model: undefined,
			thinkingLevel: undefined,
		} as unknown as ExtensionToolContext;
		const running = tool.execute(
			"f1",
			{ command: 'printf %s "$MYKEY"', wait_seconds: 10 },
			undefined,
			undefined,
			ctx2,
		);
		await waitFor(() =>
			expect(events.some((e) => e.type === "secret_fill_request" && e.name === "MYKEY")).toBe(true),
		);
		const fillRequest = events.find((e) => e.type === "secret_fill_request")!;
		expect(registry.answerSecretFill(String(fillRequest.id), "s3cr3t-value")).toBe(true);
		await waitFor(() => expect(fake.jobs.size).toBe(1));
		const jobId = [...fake.jobs.keys()][0]!;
		expect(fake.spawnEnvs.get(jobId)?.MYKEY).toBe("s3cr3t-value");
		expect(fake.spawnMasks.get(jobId), "masks ride the spawn itself, before any output can spool").toEqual([
			"s3cr3t-value",
		]);
		await waitFor(() => expect(fake.registeredMasks.get(jobId)).toEqual(["s3cr3t-value"]));
		fake.emitExit(jobId, 0);
		const result = await running;
		expect(JSON.stringify(result)).not.toContain("s3cr3t-value");
	});

	it("saved skill keys ride every command env without a $NAME token, masked", async () => {
		setSavedSkillKeys(["RUNCOMFY_TOKEN"]);
		try {
			const tool = createBashToolDefinition(project);
			const ctx2 = {
				cwd: project,
				sessionManager: {
					getSessionId: () => "sess-1",
					getSessionFile: () => join(tmp, "chat.jsonl"),
				},
				model: undefined,
				thinkingLevel: undefined,
			} as unknown as ExtensionToolContext;
			const running = tool.execute(
				"f-skill-key",
				{ command: "printf ok", wait_seconds: 10 },
				undefined,
				undefined,
				ctx2,
			);
			await waitFor(() =>
				expect(events.some((e) => e.type === "secret_fill_request" && e.name === "RUNCOMFY_TOKEN")).toBe(true),
			);
			const fillRequest = events.find((e) => e.type === "secret_fill_request" && e.name === "RUNCOMFY_TOKEN")!;
			expect(registry.answerSecretFill(String(fillRequest.id), "skill-key-value")).toBe(true);
			await waitFor(() => expect(fake.jobs.size).toBe(1));
			const jobId = [...fake.jobs.keys()][0]!;
			expect(fake.spawnEnvs.get(jobId)?.RUNCOMFY_TOKEN).toBe("skill-key-value");
			expect(fake.spawnMasks.get(jobId)).toContain("skill-key-value");
			fake.emitExit(jobId, 0);
			const result = await running;
			expect(JSON.stringify(result)).not.toContain("skill-key-value");
		} finally {
			setSavedSkillKeys([]);
		}
	});

	it("model commands get the shared skills node bin on PATH and NODE_PATH", async () => {
		const previous = process.env.RUNMYAI_SKILLS_NODE;
		const nodeDir = join(tmp, "runtime", "skills-node");
		process.env.RUNMYAI_SKILLS_NODE = nodeDir;
		try {
			const tool = createBashToolDefinition(project);
			const ctx2 = {
				cwd: project,
				sessionManager: {
					getSessionId: () => "sess-1",
					getSessionFile: () => join(tmp, "chat.jsonl"),
				},
				model: undefined,
				thinkingLevel: undefined,
			} as unknown as ExtensionToolContext;
			const running = tool.execute(
				"f-node-env",
				{ command: "printf ok", wait_seconds: 10 },
				undefined,
				undefined,
				ctx2,
			);
			await waitFor(() => expect(fake.jobs.size).toBe(1));
			const jobId = [...fake.jobs.keys()][0]!;
			const env = fake.spawnEnvs.get(jobId)!;
			expect(env.NODE_PATH).toContain(join(nodeDir, "node_modules"));
			expect(env.PATH).toContain(join(nodeDir, "node_modules", ".bin"));
			fake.emitExit(jobId, 0);
			await running;
		} finally {
			if (previous === undefined) delete process.env.RUNMYAI_SKILLS_NODE;
			else process.env.RUNMYAI_SKILLS_NODE = previous;
		}
	});

	it("a $NAME with no saved key is an ordinary shell variable: the command runs, nothing filled", async () => {
		const tool = createBashToolDefinition(project);
		const ctx2 = {
			cwd: project,
			sessionManager: {
				getSessionId: () => "sess-1",
				getSessionFile: () => join(tmp, "chat.jsonl"),
			},
			model: undefined,
			thinkingLevel: undefined,
		} as unknown as ExtensionToolContext;
		const running = tool.execute("f2", { command: "echo $NOPE", wait_seconds: 10 }, undefined, undefined, ctx2);
		await waitFor(() => expect(events.some((e) => e.type === "secret_fill_request" && e.name === "NOPE")).toBe(true));
		const fillRequest = events.find((e) => e.type === "secret_fill_request" && e.name === "NOPE")!;
		registry.answerSecretFill(String(fillRequest.id), null);
		await waitFor(() => expect(fake.jobs.size).toBe(1));
		const jobId = [...fake.jobs.keys()][0]!;
		expect(fake.spawnEnvs.get(jobId)?.NOPE, "the shell's own value stands").toBeUndefined();
		expect(fake.spawnMasks.get(jobId) ?? []).toEqual([]);
		fake.emitExit(jobId, 0);
		await running;
	});

	it("the job tool writes a named secret through the secret path, value never shown", async () => {
		const record = await spawnCommand();
		const tool = createJobToolDefinition(project);
		const ctx2 = {
			cwd: project,
			sessionManager: {
				getSessionId: () => "sess-1",
				getSessionFile: () => join(tmp, "chat.jsonl"),
			},
			model: undefined,
			thinkingLevel: undefined,
		} as unknown as ExtensionToolContext;
		const writing = tool.execute(
			"j1",
			{ action: "write", job_id: record.jobId, secret_name: "MYKEY" },
			undefined,
			undefined,
			ctx2,
		);
		await waitFor(() =>
			expect(events.some((e) => e.type === "secret_fill_request" && e.name === "MYKEY")).toBe(true),
		);
		const fillRequest = events.find((e) => e.type === "secret_fill_request")!;
		registry.answerSecretFill(String(fillRequest.id), "job-secret-value");
		const result = await writing;
		expect(JSON.stringify(result)).not.toContain("job-secret-value");
		expect(fake.written).toEqual([expect.objectContaining({ jobId: record.jobId, secret: true })]);
		expect(fake.written[0]!.data.toString("utf8")).toBe("job-secret-value\n");

		const unknown = tool.execute(
			"j2",
			{ action: "write", job_id: record.jobId, secret_name: "NOPE" },
			undefined,
			undefined,
			ctx2,
		);
		await waitFor(() => expect(events.some((e) => e.type === "secret_fill_request" && e.name === "NOPE")).toBe(true));
		const missingRequest = events.find((e) => e.type === "secret_fill_request" && e.name === "NOPE")!;
		registry.answerSecretFill(String(missingRequest.id), null);
		await expect(unknown).rejects.toThrow("There is no saved password or key called NOPE.");
	});

	it("real stack: the faux model answers the pick with 2, and what it read stays in later requests", async () => {
		const harness = await createHarness({ extensionFactories: [tokenWingExtension] });
		const reg2 = new JobRegistry({
			client: new HelperClient(helperAddress(tmp, "h.sock")),
			agentDir: join(tmp, "data9", "harness", "agent"),
			bundleWindowMs: 5,
		});
		const reg2Events: RpcEvent[] = [];
		reg2.setRpcEventSink((e) => reg2Events.push(e));
		const session = harness.session;
		reg2.registerSession({
			sessionId: session.sessionId,
			getSessionFile: () => session.sessionManager.getSessionFile() ?? null,
			getCwd: () => harness.tempDir,
			isStreaming: () => session.isStreaming,
			appendJobEntry: (data) => session.sessionManager.appendCustomEntry("runmyai-job", data),
			appendPasswordEntered: () => {},
			appendSecretPick: async (text, details) => {
				await session.sendCustomMessage(
					{ customType: "runmyai-secret-pick", content: text, display: false, details },
					{ triggerTurn: true },
				);
			},
			appendSecretPickDone: (data) => {
				session.sessionManager.appendCustomEntry("runmyai-secret-pick-done", data);
			},
			sendNotice: async (content, opts) =>
				session.sendCustomMessage(
					{ customType: "runmyai-job-notice", content, display: false, details: { noticeIds: opts.noticeIds } },
					{ deliverAs: opts.deliverAs, triggerTurn: opts.triggerTurn },
				),
		});
		setJobRegistryForTest(reg2);
		try {
			await reg2.start();
			await harness.session.bindExtensions({ mode: "rpc", uiContext: createTestUiContext() });
			const requests: string[] = [];
			harness.setResponses([
				(context) => {
					requests.push(JSON.stringify(context.messages));
					return fauxAssistantMessage("2");
				},
				(context) => {
					requests.push(JSON.stringify(context.messages));
					return fauxAssistantMessage("after pick");
				},
			]);
			const record = await reg2.spawnJob({
				sessionId: session.sessionId,
				kind: "command",
				command: "git fetch",
				argv: ["git", "fetch"],
				env: {},
				cwd: project,
			});
			await reg2.requestSecretPick({
				jobId: record.jobId,
				promptTail: "Password for 'https://github.com':",
				commandLabel: "git fetch",
				entries: [
					{ id: "e1", name: "Password for gitlab.com", uses: [{ program: "git", target: "gitlab.com" }] },
					{
						id: "e2",
						name: "Admin password for this PC (user harin)",
						uses: [{ program: "admin", target: "harin" }],
					},
				],
			});
			await waitFor(() =>
				expect(reg2Events.some((e) => e.type === "secret_pick_done" && e.entryId === "e2")).toBe(true),
			);
			// The pick question was in the request the model answered…
			expect(requests[0]).toContain("A command needs a password");
			// …and neither it nor the "2" answer is in the next request.
			await harness.session.prompt("next please");
			await waitFor(() =>
				expect(
					harness.session.messages.some(
						(m) => m.role === "assistant" && JSON.stringify(m.content).includes("after pick"),
					),
				).toBe(true),
			);
			expect(requests).toHaveLength(2);
			// (taken out, the whole chat would be read again)
			expect(requests[1]!.startsWith(requests[0]!.slice(0, -1))).toBe(true);
		} finally {
			reg2.dispose();
			harness.cleanup();
			// Restore the suite registry for the afterEach disposal pattern.
			setJobRegistryForTest(registry);
		}
	}, 30_000);

	it("picks, fills and saves time out instead of hanging forever", async () => {
		const fake2 = new FakeHelper();
		await fake2.listen(helperAddress(tmp, "h6.sock"));
		const reg2 = new JobRegistry({
			client: new HelperClient(helperAddress(tmp, "h6.sock")),
			agentDir: join(tmp, "data6", "harness", "agent"),
			bundleWindowMs: 5,
			pickTimeoutMs: 30,
			fillTimeoutMs: 30,
			saveTimeoutMs: 30,
		} as never);
		const events2: RpcEvent[] = [];
		reg2.setRpcEventSink((e) => events2.push(e));
		reg2.registerSession({ ...makeHandle(tmp, project), sessionId: "sess-16" });
		try {
			await reg2.start();
			const record = await reg2.spawnJob({
				sessionId: "sess-16",
				kind: "command",
				command: "git fetch",
				argv: ["git", "fetch"],
				env: {},
				cwd: project,
			});
			await reg2.requestSecretPick({
				jobId: record.jobId,
				promptTail: "Password:",
				commandLabel: "git fetch",
				entries: [{ id: "e1", name: "One", uses: [] }],
			});
			await waitFor(() => expect(pickDones.some((d) => d.jobId === record.jobId)).toBe(true));
			expect(events2.some((e) => e.type === "secret_pick_done" && e.entryId === null)).toBe(true);
			// A timed-out fill answers "no such name" (never an abort text);
			// a timed-out save answers not-saved, told to the model as such.
			await expect(reg2.requestSecretFill("MYKEY")).resolves.toBeNull();
			await expect(reg2.requestSecretSave("sess-16", "Token")).resolves.toEqual({ saved: false });
			await waitFor(() =>
				expect(
					reg2.pendingNotices("sess-16").some((n) => n.text.includes("The user did not save the password.")),
				).toBe(true),
			);
		} finally {
			reg2.dispose();
			await fake2.close();
		}
	}, 15_000);

	it("a job ending resolves its waiting pick silently", async () => {
		const record = await spawnCommand();
		await registry.requestSecretPick({
			jobId: record.jobId,
			promptTail: "Password:",
			commandLabel: record.command,
			entries: [{ id: "e1", name: "One", uses: [] }],
		});
		fake.emitExit(record.jobId, 1);
		await waitFor(() => expect(pickDones.some((d) => d.jobId === record.jobId)).toBe(true));
		expect(events.some((e) => e.type === "secret_pick_done" && e.jobId === record.jobId)).toBe(false);
	});

	it("real stack busy: a mid-turn assistant message does not consume a queued pick", async () => {
		let slowEntered = false;
		let releaseSlow: (() => void) | undefined;
		const slowGate = new Promise<void>((resolve) => {
			releaseSlow = resolve;
		});
		const harness = await createHarness({
			extensionFactories: [
				(pi) => {
					pi.registerTool({
						name: "slow",
						label: "Slow",
						description: "Blocks until released",
						parameters: Type.Object({}),
						execute: async () => {
							slowEntered = true;
							await slowGate;
							return { content: [{ type: "text", text: "slow done" }], details: {} };
						},
					});
				},
				tokenWingExtension,
			],
		});
		const reg2 = new JobRegistry({
			client: new HelperClient(helperAddress(tmp, "h.sock")),
			agentDir: join(tmp, "data10", "harness", "agent"),
			bundleWindowMs: 5,
		});
		const reg2Events: RpcEvent[] = [];
		reg2.setRpcEventSink((e) => reg2Events.push(e));
		const session = harness.session;
		reg2.registerSession({
			sessionId: session.sessionId,
			getSessionFile: () => session.sessionManager.getSessionFile() ?? null,
			getCwd: () => harness.tempDir,
			isStreaming: () => session.isStreaming,
			appendJobEntry: (data) => session.sessionManager.appendCustomEntry("runmyai-job", data),
			appendPasswordEntered: () => {},
			appendSecretPick: async (text, details) => {
				await session.sendCustomMessage(
					{ customType: "runmyai-secret-pick", content: text, display: false, details },
					session.isStreaming ? { deliverAs: "followUp" } : { triggerTurn: true },
				);
			},
			appendSecretPickDone: (data) => {
				session.sessionManager.appendCustomEntry("runmyai-secret-pick-done", data);
			},
			sendNotice: async (content, opts) =>
				session.sendCustomMessage(
					{ customType: "runmyai-job-notice", content, display: false, details: { noticeIds: opts.noticeIds } },
					{ deliverAs: opts.deliverAs, triggerTurn: opts.triggerTurn },
				),
		});
		setJobRegistryForTest(reg2);
		try {
			await reg2.start();
			await harness.session.bindExtensions({ mode: "rpc", uiContext: createTestUiContext() });
			const requests: string[] = [];
			const capture = (reply: string) => (context: { messages: unknown }) => {
				requests.push(JSON.stringify(context.messages));
				return fauxAssistantMessage(reply);
			};
			harness.setResponses([
				fauxAssistantMessage([fauxToolCall("slow", {})], { stopReason: "toolUse" }),
				capture("still working"),
				capture("1"),
				capture("after pick"),
			]);
			const promptPromise = harness.session.prompt("start");
			await waitFor(() => expect(slowEntered).toBe(true));
			const record = await reg2.spawnJob({
				sessionId: session.sessionId,
				kind: "command",
				command: "git fetch",
				argv: ["git", "fetch"],
				env: {},
				cwd: project,
			});
			await reg2.requestSecretPick({
				jobId: record.jobId,
				promptTail: "Password:",
				commandLabel: "git fetch",
				entries: [{ id: "e1", name: "One", uses: [{ program: "git", target: "github.com" }] }],
			});
			releaseSlow?.();
			await promptPromise;
			// The pick resolved only from the model's actual answer turn,
			// after the queued question was delivered.
			await waitFor(() =>
				expect(reg2Events.some((e) => e.type === "secret_pick_done" && e.entryId === "e1")).toBe(true),
			);
			expect(requests[0]).not.toContain("A command needs a password");
			expect(requests[1]).toContain("A command needs a password");
			await harness.session.prompt("next");
			await waitFor(() =>
				expect(
					harness.session.messages.some(
						(m) => m.role === "assistant" && JSON.stringify(m.content).includes("after pick"),
					),
				).toBe(true),
			);
			expect(requests[2]!.startsWith(requests[1]!.slice(0, -1))).toBe(true);
		} finally {
			reg2.dispose();
			harness.cleanup();
			setJobRegistryForTest(registry);
		}
	}, 30_000);
});

// ---------------------------------------------------------------------------
// End to end on the real helper binary (boxed commands, frozen reads).
// ---------------------------------------------------------------------------

const here = dirname(fileURLToPath(import.meta.url));
const HELPER_BIN = join(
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

describe.skipIf(!existsSync(HELPER_BIN))("passwords end to end on the real helper", () => {
	let tmp: string;
	let project: string;
	let sockDir: string;
	let sock: string;
	let outsideFile: string;
	let helper: ChildProcess | undefined;
	const registries: JobRegistry[] = [];

	async function startHelper(env: Record<string, string> = {}): Promise<void> {
		helper = spawn(HELPER_BIN, ["--agent-dir", join(sockDir, "agent"), "--socket", sock], {
			stdio: ["ignore", "ignore", "pipe"],
			env: { ...process.env, ...env },
		});
		const deadline = Date.now() + 120_000;
		while (!existsSync(sock)) {
			if (Date.now() > deadline) throw new Error("helper socket never appeared");
			await new Promise((r) => setTimeout(r, 25));
		}
	}

	function makeRegistry(events: RpcEvent[]): JobRegistry {
		const registry = new JobRegistry({
			client: new HelperClient(sock),
			agentDir: join(sockDir, "agent"),
			bundleWindowMs: 5,
		});
		registries.push(registry);
		setJobRegistryForTest(registry);
		registry.setRpcEventSink((e) => events.push(e));
		registry.registerSession(makeHandle(tmp, project));
		return registry;
	}

	function ctx(): ExtensionToolContext {
		return {
			cwd: project,
			sessionManager: {
				getSessionId: () => "sess-1",
				getSessionFile: () => join(tmp, "chat.jsonl"),
			},
			model: undefined,
			thinkingLevel: undefined,
		} as unknown as ExtensionToolContext;
	}

	beforeEach(() => {
		tmp = mkdtempSync(join(tmpdir(), "runmyai-passwords-e2e-"));
		project = join(tmp, "project");
		mkdirSync(project, { recursive: true });
		sockDir = mkdtempSync(join(tmpdir().length > 60 ? "/tmp" : tmpdir(), "th-safe-"));
		sock = helperAddress(sockDir, "s.sock");
		outsideFile = join(tmp, "outside.txt");
		writeFileSync(outsideFile, "outside-body\n");
	});

	afterEach(async () => {
		setJobRegistryForTest(undefined);
		for (const r of registries) r.dispose();
		registries.length = 0;
		helper?.kill();
		if (helper && helper.exitCode === null && helper.signalCode === null) {
			await Promise.race([new Promise((r) => helper!.once("exit", r)), new Promise((r) => setTimeout(r, 60_000))]);
		}
		helper = undefined;
		rmSync(sockDir, { recursive: true, force: true });
		rmSync(tmp, { recursive: true, force: true });
	});

	it("a $NAME secret never reaches the spool or the result on the real helper", async () => {
		await startHelper();
		const events: RpcEvent[] = [];
		const registry = makeRegistry(events);
		await registry.start();
		const tool = createBashToolDefinition(project);
		const running = tool.execute(
			"s10",
			{ command: 'printf %s "$MYKEY"; sleep 2', wait_seconds: 1 },
			undefined,
			undefined,
			ctx(),
		);
		// Answer the fill; allow any incidental system-read cards on the way.
		const answered = new Set<string>();
		let settled = false;
		void running.then(
			() => {
				settled = true;
			},
			() => {
				settled = true;
			},
		);
		while (!settled) {
			await new Promise((resolve) => setTimeout(resolve, 25));
			for (const e of events.filter((x) => x.type === "secret_fill_request" && !answered.has(String(x.id)))) {
				answered.add(String(e.id));
				registry.answerSecretFill(String(e.id), e.name === "MYKEY" ? "e2e-secret-value" : null);
			}
		}
		const result = await running;
		const text = (result.content[0] as { text: string }).text;
		expect(text).not.toContain("e2e-secret-value");
		const started = events.find((e) => e.type === "job_started")!;
		// The job backgrounded (its spool is kept); wait for its finish, then
		// the spool itself must hold only the mask, never the value.
		await waitFor(() => expect(events.some((e) => e.type === "job_finished")).toBe(true));
		const spool = readFileSync(String(started.spoolPath), "utf8");
		expect(spool).not.toContain("e2e-secret-value");
		expect(spool).toContain("[hidden]");
	}, 30_000);
});
