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
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import type { ExtensionToolContext } from "../src/core/extensions/types.ts";
import { HelperClient } from "../src/core/jobs/helper-client.ts";
import { JobRegistry, type SessionHandle, setJobRegistryForTest } from "../src/core/jobs/registry.ts";
import {
	DEFAULT_SAFETY_SNAPSHOT,
	projectRootsFor,
	UNBOXED_CARD_TEXT,
	unboxedDeclineLine,
} from "../src/core/jobs/safety-policy.ts";
import { createBashToolDefinition } from "../src/core/tools/bash.ts";
import { FakeHelper } from "./fake-helper.ts";

type RpcEvent = Record<string, unknown>;

function makeHandle(tmp: string, project: string, roots?: () => string[]): SessionHandle {
	return {
		sessionId: "sess-1",
		getSessionFile: () => join(tmp, "chat.jsonl"),
		getCwd: () => project,
		isStreaming: () => false,
		appendJobEntry: () => {},
		sendNotice: async () => {},
		...(roots ? { getProjectRoots: roots } : {}),
	};
}

// Condition waits with a generous bound: under heavy machine load the
// bare vi.waitFor default (1 s) is not enough for events that are merely
// slow, which made these suites flaky while passing alone.
const waitFor = (cond: () => void, opts?: { timeout?: number; interval?: number }) =>
	vi.waitFor(cond, { timeout: Math.max(opts?.timeout ?? 0, 60000), interval: opts?.interval ?? 25 });

describe("safety channel over the fake helper", () => {
	let tmp: string;
	let project: string;
	let fake: FakeHelper;
	let registry: JobRegistry;
	let events: RpcEvent[];

	beforeEach(async () => {
		tmp = mkdtempSync(join(tmpdir(), "runmyai-safety-chan-"));
		project = join(tmp, "project");
		mkdirSync(project, { recursive: true });
		fake = new FakeHelper();
		await fake.listen(join(tmp, "h.sock"));
		events = [];
		registry = new JobRegistry({
			client: new HelperClient(join(tmp, "h.sock")),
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

	it("cards an ask with session and command label; deny records the decline line", async () => {
		const record = await spawnCommand();
		const id = fake.emitPermissionRequest(record.jobId, {
			kind: "read",
			place: "/outside",
			path: "/outside/x.txt",
		});
		await waitFor(() => expect(events.some((e) => e.type === "permission_request")).toBe(true));
		const card = events.find((e) => e.type === "permission_request")!;
		expect(card).toMatchObject({
			id,
			jobId: record.jobId,
			sessionId: "sess-1",
			kind: "read",
			place: "/outside",
			path: "/outside/x.txt",
			commandLabel: "cat /outside/x.txt",
		});
		expect(registry.answerPermission(id, "deny")).toBe(true);
		await waitFor(() => expect(fake.permissionReplies).toHaveLength(1));
		expect(fake.permissionReplies[0]).toMatchObject({ permissionId: id, decision: "deny", resolved: true });
		expect(events).toContainEqual(
			expect.objectContaining({ type: "safety_denied", jobId: record.jobId, kind: "read", place: "/outside" }),
		);
		expect(registry.declineLinesFor(record.jobId)).toEqual([
			"The user declined: reading /outside/x.txt. Don't try another way to get it. Carry on without it, or ask the user.",
		]);
	});

	it("allow_once forwards without a denial record", async () => {
		const record = await spawnCommand();
		const id = fake.emitPermissionRequest(record.jobId, { kind: "read", place: "/outside" });
		await waitFor(() => expect(events.some((e) => e.type === "permission_request")).toBe(true));
		expect(registry.answerPermission(id, "allow_once")).toBe(true);
		await waitFor(() => expect(fake.permissionReplies).toHaveLength(1));
		expect(fake.permissionReplies[0]).toMatchObject({ decision: "allow_once" });
		expect(events.some((e) => e.type === "safety_denied")).toBe(false);
		expect(registry.declineLinesFor(record.jobId)).toEqual([]);
	});

	it("answering always caches the entry and later asks under it pass card-free", async () => {
		// `send` (switch 9) asks under the defaults, unlike free `website`.
		const first = await spawnCommand("curl -T f https://api.example.com/");
		const id1 = fake.emitPermissionRequest(first.jobId, {
			kind: "send",
			place: "api.example.com",
			host: "api.example.com",
		});
		await waitFor(() => expect(events.some((e) => e.type === "permission_request")).toBe(true));
		expect(registry.answerPermission(id1, "always")).toBe(true);
		expect(registry.safetySnapshotFor("sess-1").alwaysAllow).toContainEqual({
			kind: "send",
			value: "api.example.com",
		});
		const cardsBefore = events.filter((e) => e.type === "permission_request").length;
		const second = await spawnCommand("curl -T f https://sub.api.example.com/");
		const id2 = fake.emitPermissionRequest(second.jobId, {
			kind: "send",
			place: "sub.api.example.com",
			host: "sub.api.example.com",
		});
		await waitFor(() =>
			expect(fake.permissionReplies.some((r) => r.permissionId === id2 && r.decision === "allow_once")).toBe(true),
		);
		expect(events.filter((e) => e.type === "permission_request")).toHaveLength(cardsBefore);
	});

	it("a full-access chat auto-allows and spawns the full profile", async () => {
		registry.setSafety({ ...DEFAULT_SAFETY_SNAPSHOT, mode: "full" }, "sess-1");
		const record = await spawnCommand();
		expect(fake.boxSpecs.get(record.jobId)).toMatchObject({ profile: "full" });
		const id = fake.emitPermissionRequest(record.jobId, { kind: "read", place: "/outside" });
		await waitFor(() => expect(fake.permissionReplies.map((r) => r.permissionId)).toContain(id));
		expect(events.some((e) => e.type === "permission_request")).toBe(false);
	});

	it("switching a session to full resolves its waiting cards as allow_once", async () => {
		const record = await spawnCommand();
		const id = fake.emitPermissionRequest(record.jobId, { kind: "read", place: "/outside" });
		await vi.waitFor(() => expect(events.some((e) => e.type === "permission_request")).toBe(true));
		registry.setSafety({ ...DEFAULT_SAFETY_SNAPSHOT, mode: "full" }, "sess-1");
		await vi.waitFor(() => expect(fake.permissionReplies.map((r) => r.permissionId)).toContain(id));
		expect(fake.permissionReplies.find((r) => r.permissionId === id)?.decision).toBe("allow_once");
		expect(registry.pendingForSession("sess-1")).toEqual([]);
		expect(registry.declineLinesFor(record.jobId)).toEqual([]);
		// A late app answer for the resolved card is unknown now.
		expect(registry.answerPermission(id, "deny")).toBe(false);
	});

	it("pendingForSession lists waiting cards shaped like permission_request events", async () => {
		const first = await spawnCommand();
		const id1 = fake.emitPermissionRequest(first.jobId, { kind: "read", place: "/outside", path: "/outside/x.txt" });
		await vi.waitFor(() => expect(events.some((e) => e.type === "permission_request")).toBe(true));
		const second = await spawnCommand("cat /etc/hosts");
		const id2 = fake.emitPermissionRequest(second.jobId, { kind: "read", place: "/etc/../outside" });
		await vi.waitFor(() => expect(registry.pendingForSession("sess-1")).toHaveLength(2));
		expect(registry.pendingForSession("sess-1")).toEqual([
			expect.objectContaining({
				type: "permission_request",
				id: id1,
				jobId: first.jobId,
				sessionId: "sess-1",
				kind: "read",
				commandLabel: "cat /outside/x.txt",
			}),
			expect.objectContaining({ type: "permission_request", id: id2, jobId: second.jobId, sessionId: "sess-1" }),
		]);
		expect(registry.pendingForSession("sess-other")).toEqual([]);
	});

	it("builds the box spec for command jobs and none for user jobs", async () => {
		registry.setSafety(
			{
				...DEFAULT_SAFETY_SNAPSHOT,
				offline: true,
				alwaysAllow: [{ kind: "website", value: "example.com" }],
			},
			"sess-1",
		);
		const record = await spawnCommand();
		expect(fake.boxSpecs.get(record.jobId)).toEqual({
			version: 1,
			profile: "ask",
			projectRoots: [project],
			tmpDir: join(tmp, "jobs", "tmp", record.jobId),
			backupDir: join(tmp, "backups"),
			denyPaths: [join(tmp, "data", "secrets")],
			preallowed: [{ kind: "website", path: "example.com" }],
			offline: true,
			admin: false,
		});
		const user = await registry.spawnJob({
			sessionId: "user",
			kind: "user",
			command: "ls",
			argv: ["ls"],
			env: {},
			cwd: project,
		});
		expect(fake.boxSpecs.has(user.jobId)).toBe(false);
	});

	it("merges helper-recorded denials at exit into decline lines", async () => {
		const record = await spawnCommand();
		fake.setDeniedAccesses(record.jobId, [{ kind: "website", place: "no.example" }]);
		fake.emitExit(record.jobId, 1);
		await waitFor(() => expect(registry.declineLinesFor(record.jobId)).toHaveLength(1));
		expect(registry.declineLinesFor(record.jobId)[0]).toBe(
			"The user declined: visiting no.example. Don't try another way to get it. Carry on without it, or ask the user.",
		);
		await waitFor(() =>
			expect(
				events.some((e) => e.type === "safety_denied" && e.kind === "website" && e.place === "no.example"),
			).toBe(true),
		);
	});

	it("a background job's failed notice carries its decline lines", async () => {
		const record = await spawnCommand();
		registry.markBackgrounded(record.jobId);
		const id = fake.emitPermissionRequest(record.jobId, {
			kind: "read",
			place: "/outside",
			path: "/outside/x.txt",
		});
		await waitFor(() => expect(events.some((e) => e.type === "permission_request")).toBe(true));
		expect(registry.answerPermission(id, "deny")).toBe(true);
		fake.emitOutput(record.jobId, "partial\n");
		fake.emitExit(record.jobId, 1);
		await waitFor(() => expect(registry.pendingNotices("sess-1").some((n) => n.jobId === record.jobId)).toBe(true));
		const notice = registry.pendingNotices("sess-1").find((n) => n.jobId === record.jobId)!;
		expect(notice.text).toContain("Background job failed");
		expect(notice.text).toContain(
			"The user declined: reading /outside/x.txt. Don't try another way to get it. Carry on without it, or ask the user.",
		);
	});

	it("a background job's finished notice carries its decline lines", async () => {
		// Switch 3 (websites) asks in this snapshot, so the ask cards.
		registry.setSafety(
			{
				...DEFAULT_SAFETY_SNAPSHOT,
				switches: DEFAULT_SAFETY_SNAPSHOT.switches.map((v, i) => (i === 2 ? ("asks" as const) : v)),
			},
			"sess-1",
		);
		const record = await spawnCommand("cat /outside/x.txt; true");
		registry.markBackgrounded(record.jobId);
		const id = fake.emitPermissionRequest(record.jobId, {
			kind: "website",
			place: "no.example",
			host: "no.example",
		});
		await waitFor(() => expect(events.some((e) => e.type === "permission_request" && e.id === id)).toBe(true));
		expect(registry.answerPermission(id, "deny")).toBe(true);
		fake.emitExit(record.jobId, 0);
		await waitFor(() => expect(registry.pendingNotices("sess-1").some((n) => n.jobId === record.jobId)).toBe(true));
		const notice = registry.pendingNotices("sess-1").find((n) => n.jobId === record.jobId)!;
		expect(notice.text).toContain("Background job finished");
		expect(notice.text).toContain(
			"The user declined: visiting no.example. Don't try another way to get it. Carry on without it, or ask the user.",
		);
	});

	it("drops answers for unknown ids with one stderr line", () => {
		const spy = vi.spyOn(process.stderr, "write").mockImplementation(() => true);
		try {
			expect(registry.answerPermission("ghost:1", "deny")).toBe(false);
			expect(registry.answerPermission("ghost:1", "allow_once")).toBe(false);
			const lines = spy.mock.calls.map((c) => String(c[0])).filter((s) => s.includes("ghost:1"));
			expect(lines).toHaveLength(1);
		} finally {
			spy.mockRestore();
		}
	});

	it("sudo via the bash tool cards admin; deny never spawns", async () => {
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
		const running = tool.execute("a1", { command: "sudo true", wait_seconds: 10 }, undefined, undefined, ctx2);
		await waitFor(() => expect(events.some((e) => e.type === "permission_request" && e.kind === "admin")).toBe(true));
		const card = events.find((e) => e.type === "permission_request" && e.kind === "admin")!;
		expect(card).toMatchObject({ sessionId: "sess-1", commandLabel: "sudo true" });
		expect(registry.answerPermission(String(card.id), "deny")).toBe(true);
		await expect(running).rejects.toThrow(
			"The user declined running this as admin. Don't try another way to get it. Carry on without it, or ask the user.",
		);
		expect(fake.jobs.size).toBe(0);
	});

	it("the admin flag cards admin; allow spawns with the admin box profile", async () => {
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
			"a2",
			{ command: "true", admin: true, wait_seconds: 10 },
			undefined,
			undefined,
			ctx2,
		);
		await waitFor(() => expect(events.some((e) => e.type === "permission_request" && e.kind === "admin")).toBe(true));
		const card = events.find((e) => e.type === "permission_request" && e.kind === "admin")!;
		expect(registry.answerPermission(String(card.id), "allow_once")).toBe(true);
		await waitFor(() => expect(fake.jobs.size).toBe(1));
		const jobId = [...fake.jobs.keys()][0]!;
		expect(fake.boxSpecs.get(jobId)).toMatchObject({ profile: "admin", admin: true });
		fake.emitExit(jobId, 0);
		await running;
	});

	it("stopping a job withdraws its pending card; a late answer is ignored quietly", async () => {
		const stderrSpy = vi.spyOn(process.stderr, "write").mockImplementation(() => true);
		try {
			const record = await spawnCommand();
			const id = fake.emitPermissionRequest(record.jobId, { kind: "read", place: "/outside" });
			await waitFor(() => expect(events.some((e) => e.type === "permission_request")).toBe(true));
			await registry.stopJob(record.jobId, "user");
			await waitFor(() =>
				expect(
					events.some((e) => e.type === "permission_withdrawn" && e.id === id && e.sessionId === "sess-1"),
				).toBe(true),
			);
			await waitFor(() =>
				expect(fake.permissionReplies.some((r) => r.permissionId === id && r.decision === "deny")).toBe(true),
			);
			fake.emitExit(record.jobId, 1);
			// The exit path must not withdraw a second time: wait until the
			// exit was processed (record dropped), then count is stable.
			await waitFor(() => expect(registry.getJob(record.jobId)).toBeUndefined());
			expect(events.filter((e) => e.type === "permission_withdrawn" && e.id === id)).toHaveLength(1);
			expect(registry.answerPermission(id, "allow_once")).toBe(true);
			const lines = stderrSpy.mock.calls.map((c) => String(c[0])).filter((s) => s.includes(id));
			expect(lines).toEqual([]);
		} finally {
			stderrSpy.mockRestore();
		}
	});

	it("a job ending during its card withdraws the card exactly once", async () => {
		const record = await spawnCommand();
		const id = fake.emitPermissionRequest(record.jobId, { kind: "read", place: "/outside" });
		await waitFor(() => expect(events.some((e) => e.type === "permission_request")).toBe(true));
		fake.emitExit(record.jobId, 1);
		await waitFor(() => expect(events.some((e) => e.type === "permission_withdrawn" && e.id === id)).toBe(true));
		expect(events.filter((e) => e.type === "permission_withdrawn" && e.id === id)).toHaveLength(1);
	});

	it("closing a session withdraws its pending cards", async () => {
		const record = await spawnCommand();
		const id = fake.emitPermissionRequest(record.jobId, { kind: "read", place: "/outside" });
		await waitFor(() => expect(events.some((e) => e.type === "permission_request")).toBe(true));
		registry.unregisterSession("sess-1");
		await waitFor(() =>
			expect(events.some((e) => e.type === "permission_withdrawn" && e.id === id && e.sessionId === "sess-1")).toBe(
				true,
			),
		);
		registry.registerSession(makeHandle(tmp, project));
	});

	it("aborting during the admin card withdraws it, spawns nothing, and ends the tool at once", async () => {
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
		const controller = new AbortController();
		const running = tool.execute(
			"a3",
			{ command: "sudo true", wait_seconds: 10 },
			controller.signal,
			undefined,
			ctx2,
		);
		await waitFor(() => expect(events.some((e) => e.type === "permission_request" && e.kind === "admin")).toBe(true));
		const card = events.find((e) => e.type === "permission_request" && e.kind === "admin")!;
		controller.abort();
		await expect(running).rejects.toThrow("aborted");
		expect(
			events.some((e) => e.type === "permission_withdrawn" && e.id === card.id && e.sessionId === "sess-1"),
		).toBe(true);
		expect(fake.jobs.size).toBe(0);
	});

	it("keeps safety snapshots per session over the global fallback", () => {
		registry.setSafety({ ...DEFAULT_SAFETY_SNAPSHOT, mode: "full" }, "sess-1");
		expect(registry.safetySnapshotFor("sess-1").mode).toBe("full");
		expect(registry.safetySnapshotFor("sess-2").mode).toBe("ask_when_needed");
		registry.setSafety({ ...DEFAULT_SAFETY_SNAPSHOT, offline: true });
		expect(registry.safetySnapshotFor("sess-2").offline).toBe(true);
		expect(registry.safetySnapshotFor("sess-1").mode).toBe("full");
	});
});

// ---------------------------------------------------------------------------
// End to end on the real helper binary (boxed commands, frozen reads).
// ---------------------------------------------------------------------------

const here = dirname(fileURLToPath(import.meta.url));
const HELPER_BIN = join(here, "..", "..", "..", "..", "native", "term-helper", "target", "debug", "term-helper");

describe.skipIf(!existsSync(HELPER_BIN))("safety end to end on the real helper", () => {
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

	function makeRegistry(events: RpcEvent[], roots?: () => string[]): JobRegistry {
		const registry = new JobRegistry({
			client: new HelperClient(sock),
			agentDir: join(sockDir, "agent"),
			bundleWindowMs: 5,
		});
		registries.push(registry);
		setJobRegistryForTest(registry);
		registry.setRpcEventSink((e) => events.push(e));
		registry.registerSession(makeHandle(tmp, project, roots));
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
		tmp = mkdtempSync(join(tmpdir(), "runmyai-safety-e2e-"));
		project = join(tmp, "project");
		mkdirSync(project, { recursive: true });
		sockDir = mkdtempSync(join(tmpdir().length > 60 ? "/tmp" : tmpdir(), "th-safe-"));
		sock = join(sockDir, "s.sock");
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

	it("deny carries the decline line under the output; allow_once lets the read work", async () => {
		await startHelper();
		const events: RpcEvent[] = [];
		const registry = makeRegistry(events);
		await registry.start();
		const tool = createBashToolDefinition(project);
		const command = `cat ${outsideFile}`;

		const deniedRun = tool.execute("s1", { command, wait_seconds: 10 }, undefined, undefined, ctx());
		await waitFor(() => expect(events.some((e) => e.type === "permission_request" && e.kind === "read")).toBe(true));
		const card = events.find((e) => e.type === "permission_request")!;
		expect(card).toMatchObject({ sessionId: "sess-1", commandLabel: command });
		expect(registry.answerPermission(String(card.id), "deny")).toBe(true);
		const denied = await deniedRun;
		const deniedText = (denied.content[0] as { text: string }).text;
		expect(deniedText).toContain(
			`The user declined: reading ${outsideFile}. Don't try another way to get it. Carry on without it, or ask the user.`,
		);
		expect(deniedText).not.toContain("outside-body");

		const allowedRun = tool.execute("s2", { command, wait_seconds: 10 }, undefined, undefined, ctx());
		await waitFor(() => expect(events.filter((e) => e.type === "permission_request")).toHaveLength(2));
		const card2 = events.filter((e) => e.type === "permission_request")[1]!;
		expect(registry.answerPermission(String(card2.id), "allow_once")).toBe(true);
		const allowed = await allowedRun;
		expect((allowed.content[0] as { text: string }).text).toContain("outside-body");
	}, 30_000);

	it("a full-access chat reads outside with no card", async () => {
		await startHelper();
		const events: RpcEvent[] = [];
		const registry = makeRegistry(events);
		await registry.start();
		registry.setSafety({ ...DEFAULT_SAFETY_SNAPSHOT, mode: "full" }, "sess-1");
		const tool = createBashToolDefinition(project);
		const result = await tool.execute(
			"s3",
			{ command: `cat ${outsideFile}`, wait_seconds: 10 },
			undefined,
			undefined,
			ctx(),
		);
		expect((result.content[0] as { text: string }).text).toContain("outside-body");
		expect(events.some((e) => e.type === "permission_request")).toBe(false);
	}, 30_000);

	it("a chat-kind chat does not count extraFolders as project roots", async () => {
		await startHelper();
		const extraDir = join(tmp, "extra");
		mkdirSync(extraDir, { recursive: true });
		const events: RpcEvent[] = [];
		const registry = makeRegistry(events, () =>
			projectRootsFor({ cwd: project, mainFolder: project, extraFolders: [extraDir], chatKind: "chat" }),
		);
		await registry.start();
		const tool = createBashToolDefinition(project);
		const target = join(extraDir, "f.txt");
		const run = tool.execute(
			"s4",
			{ command: `printf x > ${target}`, wait_seconds: 10 },
			undefined,
			undefined,
			ctx(),
		);
		await waitFor(() => expect(events.some((e) => e.type === "permission_request" && e.kind === "write")).toBe(true));
		const card = events.find((e) => e.type === "permission_request")!;
		registry.answerPermission(String(card.id), "deny");
		const result = await run;
		expect((result.content[0] as { text: string }).text).toContain(
			`The user declined: changing files in ${extraDir}. Don't try another way to get it. Carry on without it, or ask the user.`,
		);
		expect(existsSync(target)).toBe(false);
	}, 30_000);

	it("a pending card survives a harness restart and answering it unfreezes the command", async () => {
		await startHelper();
		const events1: RpcEvent[] = [];
		const registry1 = makeRegistry(events1);
		await registry1.start();
		const tool = createBashToolDefinition(project);
		const copied = join(project, "copied.txt");
		const run = tool.execute(
			"s5",
			{ command: `cat ${outsideFile} > copied.txt`, wait_seconds: 1 },
			undefined,
			undefined,
			ctx(),
		);
		await waitFor(() => expect(events1.some((e) => e.type === "permission_request")).toBe(true));
		const cardId = String(events1.find((e) => e.type === "permission_request")!.id);
		await run; // backgrounds after the wait; the job stays frozen at the card
		registry1.dispose();

		const events2: RpcEvent[] = [];
		const registry2 = makeRegistry(events2);
		await registry2.start();
		await waitFor(() => expect(events2.some((e) => e.type === "permission_request" && e.id === cardId)).toBe(true));
		expect(registry2.answerPermission(cardId, "allow_once")).toBe(true);
		// The redirect creates the file before the read freezes, so wait for content.
		await waitFor(
			() => {
				try {
					return readFileSync(copied, "utf8").includes("outside-body");
				} catch {
					return false;
				}
			},
			{ timeout: 10_000 },
		);
	}, 30_000);

	it("no Landlock: the unboxed card comes before the command, deny keeps it from running", async () => {
		await startHelper({ RUNMYAI_TEST_LANDLOCK_ABI: "0" });
		const events: RpcEvent[] = [];
		const registry = makeRegistry(events);
		await registry.start();
		const tool = createBashToolDefinition(project);
		const marker = join(project, "marker.txt");

		const deniedRun = tool.execute(
			"s6",
			{ command: `touch ${marker}`, wait_seconds: 10 },
			undefined,
			undefined,
			ctx(),
		);
		await waitFor(() => expect(events.some((e) => e.kind === "unboxed")).toBe(true));
		const card = events.find((e) => e.kind === "unboxed")!;
		expect(card.text).toBe(UNBOXED_CARD_TEXT);
		expect(existsSync(marker)).toBe(false);
		registry.answerPermission(String(card.id), "deny");
		await expect(deniedRun).rejects.toThrow(unboxedDeclineLine());
		expect(existsSync(marker)).toBe(false);

		const allowedRun = tool.execute(
			"s7",
			{ command: `touch ${marker}`, wait_seconds: 10 },
			undefined,
			undefined,
			ctx(),
		);
		await waitFor(() => expect(events.filter((e) => e.kind === "unboxed")).toHaveLength(2));
		const card2 = events.filter((e) => e.kind === "unboxed")[1]!;
		registry.answerPermission(String(card2.id), "allow_once");
		await allowedRun;
		expect(existsSync(marker)).toBe(true);
	}, 30_000);

	it("admin spawn runs unboxed: the stand-in sudo reads a path the box would card, with no second card", async () => {
		await startHelper();
		// A stand-in `sudo` on PATH: execs its arguments, never a real sudo.
		const binDir = join(tmp, "bin");
		mkdirSync(binDir, { recursive: true });
		writeFileSync(join(binDir, "sudo"), '#!/bin/sh\nexec "$@"\n', { mode: 0o755 });
		const savedPath = process.env.PATH;
		process.env.PATH = `${binDir}:${savedPath ?? ""}`;
		try {
			const events: RpcEvent[] = [];
			const registry = makeRegistry(events);
			await registry.start();
			const tool = createBashToolDefinition(project);
			const running = tool.execute(
				"s8",
				{ command: `sudo cat ${outsideFile}`, wait_seconds: 10 },
				undefined,
				undefined,
				ctx(),
			);
			await waitFor(() =>
				expect(events.some((e) => e.type === "permission_request" && e.kind === "admin")).toBe(true),
			);
			const card = events.find((e) => e.type === "permission_request" && e.kind === "admin")!;
			expect(registry.answerPermission(String(card.id), "allow_once")).toBe(true);
			const result = await running;
			expect((result.content[0] as { text: string }).text).toContain("outside-body");
			// Only the admin card: no box read card for the outside file.
			expect(events.filter((e) => e.type === "permission_request")).toHaveLength(1);
		} finally {
			if (savedPath === undefined) delete process.env.PATH;
			else process.env.PATH = savedPath;
		}
	}, 30_000);

	it("aborting during the unboxed card withdraws it and nothing spawns", async () => {
		await startHelper({ RUNMYAI_TEST_LANDLOCK_ABI: "0" });
		const events: RpcEvent[] = [];
		const registry = makeRegistry(events);
		await registry.start();
		const tool = createBashToolDefinition(project);
		const marker = join(project, "marker-abort.txt");
		const controller = new AbortController();
		const running = tool.execute(
			"s9",
			{ command: `touch ${marker}`, wait_seconds: 10 },
			controller.signal,
			undefined,
			ctx(),
		);
		await waitFor(() => expect(events.some((e) => e.kind === "unboxed")).toBe(true));
		const card = events.find((e) => e.kind === "unboxed")!;
		controller.abort();
		await expect(running).rejects.toThrow("aborted");
		expect(
			events.some((e) => e.type === "permission_withdrawn" && e.id === card.id && e.sessionId === "sess-1"),
		).toBe(true);
		expect(existsSync(marker)).toBe(false);
	}, 30_000);
});
