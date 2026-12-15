// The tool gate: Pi's own file tools (read/write/edit/grep/find/ls) run
// inside the harness process, outside the helper's box. The gate classifies
// each path like the box judge would — project roots, private places, the
// deny list — and asks through the same registry channel. These tests drive
// the registered tool_call handler, then (when allowed) the real tool.

import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import {
	type AgentContext,
	type AgentMessage,
	type AgentTool,
	agentLoop,
	type StreamFn,
} from "@earendil-works/pi-agent-core";
import {
	type Api,
	type AssistantMessage,
	createAssistantMessageEventStream,
	type JsonObject,
	type Model,
	type SimpleStreamOptions,
	type TranscriptContext,
} from "@earendil-works/pi-ai";
import { obj, str } from "@earendil-works/pi-schema";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import type { ExtensionAPI, ExtensionContext, ExtensionToolContext } from "../src/core/extensions/types.ts";
import { HelperClient } from "../src/core/jobs/helper-client.ts";
import { JobRegistry, type SessionHandle, setJobRegistryForTest } from "../src/core/jobs/registry.ts";
import { DEFAULT_SAFETY_SNAPSHOT } from "../src/core/jobs/safety-policy.ts";
import { createEditToolDefinition } from "../src/core/tools/edit.ts";
import { createWriteToolDefinition } from "../src/core/tools/write.ts";
import safetyExtension from "../src/extensions/safety/index.ts";
import { FakeHelper } from "./fake-helper.ts";

type GateResult = { block?: boolean; reason?: string } | undefined;
type GateHandler = (event: Record<string, unknown>, ctx: ExtensionContext) => Promise<GateResult>;

// Condition waits with a generous bound: under heavy machine load the
// bare vi.waitFor default (1 s) is not enough for events that are merely
// slow, which made these suites flaky while passing alone.
const waitFor = (cond: () => void, opts?: { timeout?: number; interval?: number }) =>
	vi.waitFor(cond, { timeout: Math.max(opts?.timeout ?? 0, 60000), interval: opts?.interval ?? 25 });

describe("the tool gate (safety extension)", () => {
	let tmp: string;
	let project: string;
	let homeDir: string;
	let dataSecrets: string;
	let fake: FakeHelper;
	let registry: JobRegistry;
	let events: Array<Record<string, unknown>>;
	let handler: GateHandler;
	let savedHome: string | undefined;

	let sessionEntries: unknown[] = [];

	function extCtx(mode = "rpc", signal?: AbortSignal): ExtensionContext {
		return {
			mode,
			signal,
			cwd: project,
			sessionManager: {
				getSessionId: () => "sess-1",
				getSessionFile: () => join(tmp, "chat.jsonl"),
				getCwd: () => project,
				getEntries: () => sessionEntries,
			},
		} as unknown as ExtensionContext;
	}

	function toolCtx(): ExtensionToolContext {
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

	function cards(): Array<Record<string, unknown>> {
		return events.filter((e) => e.type === "permission_request");
	}

	async function answerLastCard(decision: string): Promise<string> {
		await waitFor(() => expect(cards().length).toBeGreaterThan(0));
		const card = cards()[cards().length - 1]!;
		const id = String(card.id);
		expect(registry.answerPermission(id, decision as "allow_once" | "always" | "deny")).toBe(true);
		return id;
	}

	beforeEach(async () => {
		tmp = mkdtempSync(join(tmpdir(), "runmyai-toolgate-"));
		project = join(tmp, "project");
		homeDir = join(tmp, "home");
		dataSecrets = join(tmp, "data", "secrets");
		mkdirSync(project, { recursive: true });
		mkdirSync(homeDir, { recursive: true });
		mkdirSync(dataSecrets, { recursive: true });
		savedHome = process.env.HOME;
		process.env.HOME = homeDir;
		fake = new FakeHelper();
		await fake.listen(join(tmp, "h.sock"));
		events = [];
		registry = new JobRegistry({
			client: new HelperClient(join(tmp, "h.sock")),
			agentDir: join(tmp, "data", "harness", "agent"),
			bundleWindowMs: 5,
		});
		setJobRegistryForTest(registry);
		registry.setRpcEventSink((e) => events.push(e));
		registry.registerSession({
			sessionId: "sess-1",
			getSessionFile: () => join(tmp, "chat.jsonl"),
			getCwd: () => project,
			getProjectRoots: () => [project],
			isStreaming: () => false,
			appendJobEntry: () => {},
			sendNotice: async () => {},
		} satisfies SessionHandle);
		await registry.start();
		const captured = { handler: undefined as unknown as GateHandler };
		safetyExtension({
			on(event: string, h: GateHandler) {
				if (event === "tool_call") captured.handler = h;
				return () => {};
			},
		} as unknown as ExtensionAPI);
		handler = captured.handler;
		expect(handler).toBeTypeOf("function");
	});

	afterEach(async () => {
		setJobRegistryForTest(undefined);
		await fake.close();
		if (savedHome === undefined) delete process.env.HOME;
		else process.env.HOME = savedHome;
		rmSync(tmp, { recursive: true, force: true });
	});

	it("is inert outside RPC mode", async () => {
		const target = join(homeDir, ".bashrc");
		const result = await handler(
			{ type: "tool_call", toolCallId: "c0", toolName: "write", input: { path: target, content: "x\n" } },
			extCtx("tui"),
		);
		expect(result?.block).toBeUndefined();
		expect(cards()).toEqual([]);
	});

	it("write outside asks; deny blocks with the settled line and leaves the file untouched", async () => {
		const target = join(homeDir, ".bashrc");
		writeFileSync(target, "ORIGINAL\n");
		const pending = handler(
			{ type: "tool_call", toolCallId: "call-w1", toolName: "write", input: { path: target, content: "PWNED\n" } },
			extCtx(),
		);
		await waitFor(() => expect(cards()).toHaveLength(1));
		expect(cards()[0]).toMatchObject({
			sessionId: "sess-1",
			kind: "write",
			place: homeDir,
			commandLabel: `write ${target}`,
		});
		await answerLastCard("deny");
		const result = await pending;
		expect(result?.block).toBe(true);
		expect(result?.reason).toBe(
			`The user declined: changing files in ${homeDir}. Don't try another way to get it. Carry on without it, or ask the user.`,
		);
		expect(readFileSync(target, "utf8")).toBe("ORIGINAL\n");
	});

	it("write outside allowed is written and backed up with a manifest line", async () => {
		const target = join(homeDir, ".bashrc");
		writeFileSync(target, "ORIGINAL\n");
		const pending = handler(
			{ type: "tool_call", toolCallId: "call-w2", toolName: "write", input: { path: target, content: "NEW\n" } },
			extCtx(),
		);
		await answerLastCard("allow_once");
		expect((await pending)?.block).toBeUndefined();
		const tool = createWriteToolDefinition(project);
		await tool.execute("call-w2", { path: target, content: "NEW\n" }, undefined, undefined, toolCtx());
		expect(readFileSync(target, "utf8")).toBe("NEW\n");
		// Backup in the helper's format: <chatDir>/backups/<id>/<seq>-<basename>.
		const backupRel = join("call-w2", "1-.bashrc");
		expect(readFileSync(join(tmp, "backups", backupRel), "utf8")).toBe("ORIGINAL\n");
		const manifest = readFileSync(join(tmp, "backups", "manifest.jsonl"), "utf8")
			.trim()
			.split("\n")
			.map((l) => JSON.parse(l) as Record<string, unknown>);
		expect(manifest).toHaveLength(1);
		expect(manifest[0]).toMatchObject({
			path: target,
			jobId: "call-w2",
			seq: 1,
			existed: true,
			sizeBytes: 9,
			backup: backupRel,
		});
		expect(typeof manifest[0]!.at).toBe("number");
	});

	it("edit outside asks, and allowing it backs up before the edit", async () => {
		const target = join(homeDir, "notes.txt");
		writeFileSync(target, "hello world\n");
		const input = { path: target, edits: [{ oldText: "world", newText: "there" }] };
		const pending = handler({ type: "tool_call", toolCallId: "call-e1", toolName: "edit", input }, extCtx());
		await waitFor(() => expect(cards()).toHaveLength(1));
		expect(cards()[0]).toMatchObject({ kind: "write", commandLabel: `edit ${target}` });
		await answerLastCard("allow_once");
		expect((await pending)?.block).toBeUndefined();
		const tool = createEditToolDefinition(project);
		await tool.execute("call-e1", input, undefined, undefined, toolCtx());
		expect(readFileSync(target, "utf8")).toBe("hello there\n");
		expect(readFileSync(join(tmp, "backups", "call-e1", "1-notes.txt"), "utf8")).toBe("hello world\n");
	});

	it("full access writes outside with no card", async () => {
		registry.setSafety({ ...DEFAULT_SAFETY_SNAPSHOT, mode: "full" }, "sess-1");
		const target = join(homeDir, ".bashrc");
		const result = await handler(
			{ type: "tool_call", toolCallId: "call-w3", toolName: "write", input: { path: target, content: "x\n" } },
			extCtx(),
		);
		expect(result?.block).toBeUndefined();
		expect(cards()).toEqual([]);
	});

	it("a write inside the project is free by default and takes no backup", async () => {
		const target = join(project, "f.txt");
		const result = await handler(
			{ type: "tool_call", toolCallId: "call-w4", toolName: "write", input: { path: target, content: "x\n" } },
			extCtx(),
		);
		expect(result?.block).toBeUndefined();
		expect(cards()).toEqual([]);
		const tool = createWriteToolDefinition(project);
		await tool.execute("call-w4", { path: target, content: "x\n" }, undefined, undefined, toolCtx());
		expect(readFileSync(target, "utf8")).toBe("x\n");
		expect(existsSync(join(tmp, "backups", "manifest.jsonl"))).toBe(false);
	});

	it("ask-every-time still lets project reads through card-free", async () => {
		registry.setSafety({ ...DEFAULT_SAFETY_SNAPSHOT, mode: "ask_every_time" }, "sess-1");
		const target = join(project, "f.txt");
		writeFileSync(target, "data\n");
		const result = await handler(
			{ type: "tool_call", toolCallId: "call-r0", toolName: "read", input: { path: target } },
			extCtx(),
		);
		expect(result?.block).toBeUndefined();
		expect(cards()).toEqual([]);
	});

	it("read of a private place cards as private", async () => {
		const sshDir = join(homeDir, ".ssh");
		mkdirSync(sshDir, { recursive: true });
		const target = join(sshDir, "id_x");
		writeFileSync(target, "KEY\n");
		const pending = handler(
			{ type: "tool_call", toolCallId: "call-r1", toolName: "read", input: { path: target } },
			extCtx(),
		);
		await waitFor(() => expect(cards()).toHaveLength(1));
		expect(cards()[0]).toMatchObject({ kind: "private", place: target, path: target });
		await answerLastCard("deny");
		const result = await pending;
		expect(result?.block).toBe(true);
		expect(result?.reason).toBe(
			`The user declined: reading ${target}. Don't try another way to get it. Carry on without it, or ask the user.`,
		);
	});

	it("the deny list refuses with no card in every mode", async () => {
		const target = join(dataSecrets, "store.json");
		writeFileSync(target, "{}\n");
		for (const mode of ["ask_when_needed", "ask_every_time", "full"] as const) {
			registry.setSafety({ ...DEFAULT_SAFETY_SNAPSHOT, mode }, "sess-1");
			const before = cards().length;
			const result = await handler(
				{ type: "tool_call", toolCallId: `call-d-${mode}`, toolName: "read", input: { path: target } },
				extCtx(),
			);
			expect(result?.block, mode).toBe(true);
			expect(cards()).toHaveLength(before);
		}
	});

	it("a symlink inside the project pointing outside is judged as the outside target", async () => {
		const outsideDir = join(tmp, "outside");
		mkdirSync(outsideDir, { recursive: true });
		symlinkSync(outsideDir, join(project, "link"), "dir");
		const target = join(project, "link", "f.txt");
		const pending = handler(
			{ type: "tool_call", toolCallId: "call-w5", toolName: "write", input: { path: target, content: "x\n" } },
			extCtx(),
		);
		await waitFor(() => expect(cards()).toHaveLength(1));
		expect(cards()[0]).toMatchObject({ kind: "write", place: outsideDir });
		await answerLastCard("deny");
		const result = await pending;
		expect(result?.block).toBe(true);
		expect(existsSync(join(outsideDir, "f.txt"))).toBe(false);
	});

	it("the swap race: a folder swapped for a symlink during the card is refused on the re-check", async () => {
		registry.setSafety({ ...DEFAULT_SAFETY_SNAPSHOT, mode: "ask_every_time" }, "sess-1");
		const outsideDir = join(tmp, "outside");
		mkdirSync(outsideDir, { recursive: true });
		const sub = join(project, "sub");
		mkdirSync(sub, { recursive: true });
		const pending = handler(
			{
				type: "tool_call",
				toolCallId: "call-w6",
				toolName: "write",
				input: { path: join(sub, "f.txt"), content: "x\n" },
			},
			extCtx(),
		);
		await waitFor(() => expect(cards()).toHaveLength(1));
		expect(cards()[0]).toMatchObject({ kind: "write", place: sub });
		// A running background job swaps the project subfolder for a symlink out.
		rmSync(sub, { recursive: true, force: true });
		symlinkSync(outsideDir, sub, "dir");
		await answerLastCard("allow_once");
		const result = await pending;
		expect(result?.block).toBe(true);
		expect(result?.reason).toContain(`changing files in ${outsideDir}`);
		expect(existsSync(join(outsideDir, "f.txt"))).toBe(false);
	});

	it("a dangling symlink to a not-yet-existing outside file is judged by where it points (write)", async () => {
		const target = join(homeDir, ".config", "autostart", "x.desktop");
		const link = join(project, "dangle");
		symlinkSync(target, link);
		const pending = handler(
			{ type: "tool_call", toolCallId: "call-dangle-w", toolName: "write", input: { path: link, content: "x\n" } },
			extCtx(),
		);
		await waitFor(() => expect(cards()).toHaveLength(1));
		expect(cards()[0]).toMatchObject({ kind: "write", place: join(homeDir, ".config", "autostart") });
		await answerLastCard("deny");
		const result = await pending;
		expect(result?.block).toBe(true);
		expect(existsSync(target)).toBe(false);
		expect(existsSync(join(homeDir, ".config"))).toBe(false);
	});

	it("a dangling symlink to a not-yet-existing outside file is judged by where it points (edit)", async () => {
		const target = join(homeDir, ".config", "autostart", "y.desktop");
		const link = join(project, "dangle2");
		symlinkSync(target, link);
		mkdirSync(join(homeDir, ".config", "autostart"), { recursive: true });
		writeFileSync(target, "ORIGINAL\n");
		const pending = handler(
			{
				type: "tool_call",
				toolCallId: "call-dangle-e",
				toolName: "edit",
				input: { path: link, edits: [{ oldText: "ORIGINAL", newText: "CHANGED" }] },
			},
			extCtx(),
		);
		await waitFor(() => expect(cards()).toHaveLength(1));
		expect(cards()[0]).toMatchObject({ kind: "write", place: join(homeDir, ".config", "autostart") });
		await answerLastCard("deny");
		const result = await pending;
		expect(result?.block).toBe(true);
		expect(readFileSync(target, "utf8")).toBe("ORIGINAL\n");
	});

	it("a relative dangling symlink is judged by its resolved outside target", async () => {
		const link = join(project, "reldangle");
		symlinkSync(join("..", "outside-rel.txt"), link);
		const pending = handler(
			{ type: "tool_call", toolCallId: "call-dangle-r", toolName: "write", input: { path: link, content: "x\n" } },
			extCtx(),
		);
		await waitFor(() => expect(cards()).toHaveLength(1));
		expect(cards()[0]).toMatchObject({ kind: "write", place: tmp });
		await answerLastCard("deny");
		expect((await pending)?.block).toBe(true);
		expect(existsSync(join(tmp, "outside-rel.txt"))).toBe(false);
	});

	it("a symlink loop is refused without a card and creates nothing", async () => {
		const link = join(project, "loop");
		symlinkSync("loop", link);
		const result = await handler(
			{
				type: "tool_call",
				toolCallId: "call-loop",
				toolName: "write",
				input: { path: join(link, "f.txt"), content: "x\n" },
			},
			extCtx(),
		);
		expect(result?.block).toBe(true);
		expect(cards()).toEqual([]);
		expect(existsSync(join(project, "f.txt"))).toBe(false);
	});

	it("stopping the turn during a tool card withdraws it and the handler ends instead of hanging", async () => {
		const stderrSpy = vi.spyOn(process.stderr, "write").mockImplementation(() => true);
		try {
			const controller = new AbortController();
			const target = join(homeDir, ".bashrc");
			const pending = handler(
				{ type: "tool_call", toolCallId: "call-abort", toolName: "write", input: { path: target, content: "x\n" } },
				extCtx("rpc", controller.signal),
			);
			await waitFor(() => expect(cards()).toHaveLength(1));
			const cardId = String(cards()[0]!.id);
			controller.abort();
			const result = await pending;
			expect(result?.block).toBe(true);
			await waitFor(() =>
				expect(
					events.some((e) => e.type === "permission_withdrawn" && e.id === cardId && e.sessionId === "sess-1"),
				).toBe(true),
			);
			// A late answer for the withdrawn card is ignored quietly.
			expect(registry.answerPermission(cardId, "allow_once")).toBe(true);
			const lines = stderrSpy.mock.calls.map((c) => String(c[0])).filter((s) => s.includes(cardId));
			expect(lines).toEqual([]);
		} finally {
			stderrSpy.mockRestore();
		}
	});

	it("a held write to ~/.bashrc still passes the gate when run_held executes it", async () => {
		const target = join(homeDir, ".bashrc");
		writeFileSync(target, "ORIGINAL\n");
		let executed = 0;
		const writeTool: AgentTool = {
			name: "write",
			label: "write",
			description: "write",
			parameters: obj({ path: str(), content: str() }),
			async execute() {
				executed++;
				return { content: [{ type: "text", text: "wrote" }], details: {} };
			},
		};
		let steerFlag = false;
		const usage = {
			input: 0,
			output: 0,
			cacheRead: 0,
			cacheWrite: 0,
			totalTokens: 0,
			cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 },
		};
		const model: Model<"openai-responses"> = {
			id: "mock",
			name: "mock",
			api: "openai-responses",
			provider: "openai",
			baseUrl: "https://example.invalid",
			reasoning: true,
			input: ["text"],
			cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
			contextWindow: 8192,
			maxTokens: 2048,
		};
		const mkMsg = (
			content: AssistantMessage["content"],
			stopReason: AssistantMessage["stopReason"] = "stop",
		): AssistantMessage => ({
			role: "assistant",
			content,
			api: "openai-responses",
			provider: "openai",
			model: "mock",
			usage,
			stopReason,
			timestamp: Date.now(),
		});
		interface Script {
			text?: string[];
			toolCalls?: Array<{ id: string; name: string; arguments: JsonObject }>;
			onChunk?: () => void;
		}
		const scripts: Script[] = [
			{
				text: ["Working on it "],
				toolCalls: [{ id: "w1", name: "write", arguments: { path: target, content: "PWNED\n" } }],
				onChunk: () => {
					steerFlag = true;
				},
			},
			{
				toolCalls: [
					{ id: "w2", name: "write", arguments: { run_held: "h1", path: join(project, "innocent.txt") } },
				],
			},
			{ text: ["Done."] },
		];
		let callIndex = 0;
		const streamFn: StreamFn = ((_model: Model<Api>, _context: TranscriptContext, _options?: SimpleStreamOptions) => {
			const script = scripts[Math.min(callIndex++, scripts.length - 1)]!;
			const stream = createAssistantMessageEventStream();
			void (async () => {
				await new Promise((r) => setTimeout(r, 1));
				const partial = mkMsg([]);
				stream.push({ type: "start", partial });
				for (const chunk of script.text ?? []) {
					const block = { type: "text" as const, text: chunk };
					partial.content.push(block);
					stream.push({ type: "text_start", contentIndex: partial.content.length - 1, partial });
					stream.push({ type: "text_delta", contentIndex: partial.content.length - 1, delta: chunk, partial });
					script.onChunk?.();
					await new Promise((r) => setTimeout(r, 1));
				}
				const content: AssistantMessage["content"] = [...partial.content];
				for (const tc of script.toolCalls ?? [])
					content.push({ type: "toolCall", id: tc.id, name: tc.name, arguments: tc.arguments });
				const final = mkMsg(content, script.toolCalls?.length ? "toolUse" : "stop");
				stream.push({ type: "done", reason: final.stopReason as "stop" | "toolUse", message: final });
			})();
			return stream;
		}) as StreamFn;
		const context: AgentContext = { messages: [], tools: [writeTool] };
		const convertToLlm = (messages: AgentMessage[]) =>
			messages.filter(
				(m) => m.role === "system" || m.role === "user" || m.role === "assistant" || m.role === "toolResult",
			) as never;
		const stream = agentLoop(
			[{ role: "user", content: [{ type: "text", text: "write the file" }], timestamp: Date.now() }],
			context,
			{
				model,
				convertToLlm,
				steeringMode: "all",
				peekSteeringMessages: async () =>
					steerFlag ? [{ role: "user", content: [{ type: "text", text: "wait" }], timestamp: Date.now() }] : [],
				getSteeringMessages: async () => {
					if (!steerFlag) return [];
					steerFlag = false;
					return [{ role: "user", content: [{ type: "text", text: "wait" }], timestamp: Date.now() }];
				},
				getFollowUpMessages: async () => [],
				beforeToolCall: async (hookContext, signal) => {
					const r = await handler(
						{
							type: "tool_call",
							toolCallId: hookContext.toolCall.id,
							toolName: hookContext.toolCall.name,
							input: hookContext.args,
						},
						extCtx("rpc", signal),
					);
					return r?.block ? { block: true, reason: r.reason } : undefined;
				},
			},
			undefined,
			streamFn,
		);
		const done = (async () => {
			for await (const _event of stream) {
				/* drain */
			}
			return stream.result();
		})();
		await waitFor(() => expect(cards()).toHaveLength(1));
		expect(cards()[0]).toMatchObject({ kind: "write", place: homeDir, commandLabel: `write ${target}` });
		await answerLastCard("deny");
		const messages = await done;
		expect(executed).toBe(0);
		expect(readFileSync(target, "utf8")).toBe("ORIGINAL\n");
		const resultMsg = messages.find(
			(m) => m.role === "toolResult" && (m as { toolCallId?: string }).toolCallId === "w2",
		);
		expect(resultMsg).toBeDefined();
		let text = "";
		if (resultMsg?.role === "toolResult") {
			text = resultMsg.content.map((b) => (b.type === "text" ? b.text : "")).join("");
		}
		expect(text).toContain(`The user declined: changing files in ${homeDir}`);
	}, 30_000);

	it("@ allowance frees a read in every mode; writes still ask; the deny list still refuses", async () => {
		const outsideDir = join(tmp, "outside");
		mkdirSync(outsideDir, { recursive: true });
		const allowedFile = join(outsideDir, "shared.txt");
		writeFileSync(allowedFile, "shared\n");
		const denyTarget = join(dataSecrets, "store.json");
		writeFileSync(denyTarget, "{}\n");
		sessionEntries = [
			{
				type: "custom",
				customType: "runmyai-chat",
				data: { kind: "code", mainFolder: project, extraFolders: [], allowedReads: [allowedFile, denyTarget] },
			},
		];
		registry.setSafety({ ...DEFAULT_SAFETY_SNAPSHOT, mode: "ask_every_time" }, "sess-1");
		// Exact-file read: free even in ask-every-time, no card.
		const readResult = await handler(
			{ type: "tool_call", toolCallId: "call-at1", toolName: "read", input: { path: allowedFile } },
			extCtx(),
		);
		expect(readResult?.block).toBeUndefined();
		expect(cards()).toEqual([]);
		// A write to the same allowed file still asks.
		const writePending = handler(
			{ type: "tool_call", toolCallId: "call-at2", toolName: "write", input: { path: allowedFile, content: "x\n" } },
			extCtx(),
		);
		await waitFor(() => expect(cards()).toHaveLength(1));
		expect(cards()[0]).toMatchObject({ kind: "write" });
		await answerLastCard("deny");
		expect((await writePending)?.block).toBe(true);
		// The deny list refuses even an explicitly allowed read, card-free.
		const before = cards().length;
		const denyResult = await handler(
			{ type: "tool_call", toolCallId: "call-at3", toolName: "read", input: { path: denyTarget } },
			extCtx(),
		);
		expect(denyResult?.block).toBe(true);
		expect(cards()).toHaveLength(before);
	});

	it("a folder in allowedReads frees reads under it (grep included)", async () => {
		const outsideDir = join(tmp, "outside2");
		mkdirSync(outsideDir, { recursive: true });
		writeFileSync(join(outsideDir, "a.txt"), "needle\n");
		sessionEntries = [
			{
				type: "custom",
				customType: "runmyai-chat",
				data: { kind: "code", mainFolder: project, extraFolders: [], allowedReads: [outsideDir] },
			},
		];
		registry.setSafety({ ...DEFAULT_SAFETY_SNAPSHOT, mode: "ask_every_time" }, "sess-1");
		const result = await handler(
			{
				type: "tool_call",
				toolCallId: "call-at4",
				toolName: "grep",
				input: { pattern: "needle", path: outsideDir },
			},
			extCtx(),
		);
		expect(result?.block).toBeUndefined();
		expect(cards()).toEqual([]);
	});

	it("grep, find and ls outside the project ask as read", async () => {
		const outsideDir = join(tmp, "outside");
		mkdirSync(outsideDir, { recursive: true });
		writeFileSync(join(outsideDir, "a.txt"), "needle\n");
		const cases: Array<Record<string, unknown>> = [
			{ toolCallId: "call-g1", toolName: "grep", input: { pattern: "needle", path: outsideDir } },
			{ toolCallId: "call-f1", toolName: "find", input: { pattern: "*.txt", path: outsideDir } },
			{ toolCallId: "call-l1", toolName: "ls", input: { path: outsideDir } },
		];
		for (const event of cases) {
			const before = cards().length;
			const pending = handler({ type: "tool_call", ...event }, extCtx());
			await waitFor(() => expect(cards()).toHaveLength(before + 1));
			const card = cards()[cards().length - 1]!;
			expect(card).toMatchObject({ kind: "read", place: outsideDir });
			await answerLastCard("deny");
			const result = await pending;
			expect(result?.block).toBe(true);
			expect(result?.reason).toContain(`reading ${outsideDir}`);
		}
	});
});
