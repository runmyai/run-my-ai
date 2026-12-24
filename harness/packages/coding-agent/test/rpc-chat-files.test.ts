import { spawnSync } from "node:child_process";
import {
	existsSync,
	mkdirSync,
	mkdtempSync,
	readFileSync,
	realpathSync,
	renameSync,
	rmSync,
	symlinkSync,
	utimesSync,
	writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import type { AgentSessionRuntime } from "../src/core/agent-session-runtime.ts";
import {
	type CreateAgentSessionRuntimeFactory,
	createAgentSessionFromServices,
	createAgentSessionRuntime,
	createAgentSessionServices,
} from "../src/core/agent-session-runtime.ts";
import { HelperClient } from "../src/core/jobs/helper-client.ts";
import { JobRegistry, setJobRegistryForTest } from "../src/core/jobs/registry.ts";
import { ModelRuntime } from "../src/core/model-runtime.ts";
import { type FileEntry, SessionManager, shownMessagePath } from "../src/core/session-manager.ts";
import { snapshotRepoName, undoGitAvailable } from "../src/core/undo/snapshots.ts";
import { resetTokenWingEngineState, setTokenWingEngine } from "../src/extensions/tokenwing/engine-state.ts";
import tokenWingExtension from "../src/extensions/tokenwing/index.ts";
import { createTokenWingProvider } from "../src/extensions/tokenwing/provider.ts";
import { runRpcMode } from "../src/modes/rpc/rpc-mode.ts";
import { FakeHelper, helperAddress } from "./fake-helper.ts";
import { inMemoryCredentialStore } from "./model-runtime-test-utils.ts";
import { changesOfWhatWasRead, WENT_BACK } from "./prefix-check.ts";

const rpcIo = vi.hoisted(() => ({
	outputLines: [] as string[],
	lineHandler: undefined as ((line: string) => void) | undefined,
}));

vi.mock("../src/core/output-guard.js", () => ({
	flushRawStdout: vi.fn(async () => {}),
	takeOverStdout: vi.fn(),
	waitForRawStdoutBackpressure: vi.fn(async () => {}),
	writeRawStdout: (line: string) => {
		rpcIo.outputLines.push(line);
	},
}));

vi.mock("../src/modes/interactive/theme/theme.js", () => ({ theme: {} }));

vi.mock("../src/modes/rpc/jsonl.js", () => ({
	attachJsonlLineReader: vi.fn((_stream: NodeJS.ReadableStream, onLine: (line: string) => void) => {
		rpcIo.lineHandler = onLine;
		return () => {};
	}),
	serializeJsonLine: (value: unknown) => `${JSON.stringify(value)}\n`,
}));

interface CapturedRequest {
	method: string;
	url: string;
	headers: Record<string, string>;
	body: Record<string, unknown> | undefined;
}

function sseText(text: string): string {
	const chunk = (obj: unknown) => `data: ${JSON.stringify(obj)}\n\n`;
	return (
		chunk({
			id: "chatcmpl-1",
			object: "chat.completion.chunk",
			created: 0,
			model: "flint-40b",
			choices: [{ index: 0, delta: { role: "assistant", content: text } }],
		}) +
		chunk({
			id: "chatcmpl-1",
			object: "chat.completion.chunk",
			created: 0,
			model: "flint-40b",
			choices: [{ index: 0, delta: {}, finish_reason: "stop" }],
			usage: { prompt_tokens: 10, completion_tokens: 3, total_tokens: 13 },
		}) +
		"data: [DONE]\n\n"
	);
}

const captured: CapturedRequest[] = [];
let failMode = false;
/** The context size the fake engine reports (it can restart at another one). */
let engineContext = 65536;
let hold: Promise<void> | null = null;
let chunkPlan: string[] | null = null;
let toolCallPlan: { name: string; args: string } | null = null;
let toolCallPlans: Array<{ name: string; args: string }> | null = null;

let pairToolCallPlan: { id: string; name: string; args: string }[] | null = null;

/** One assistant message carrying several parallel tool calls (ids and args streamed per index). */
function ssePairToolCalls(calls: { id: string; name: string; args: string }[]): string {
	const chunk = (obj: unknown) => `data: ${JSON.stringify(obj)}\n\n`;
	const base = { id: "chatcmpl-1", object: "chat.completion.chunk", created: 0, model: "flint-40b" };
	return (
		chunk({
			...base,
			choices: [
				{
					index: 0,
					delta: {
						tool_calls: calls.map((c, index) => ({
							index,
							id: c.id,
							type: "function",
							function: { name: c.name, arguments: "" },
						})),
					},
					finish_reason: null,
				},
			],
		}) +
		calls
			.map((c, index) =>
				chunk({
					...base,
					choices: [
						{
							index: 0,
							delta: { tool_calls: [{ index, function: { arguments: c.args } }] },
							finish_reason: null,
						},
					],
				}),
			)
			.join("") +
		chunk({
			...base,
			choices: [{ index: 0, delta: {}, finish_reason: "tool_calls" }],
			usage: { prompt_tokens: 10, completion_tokens: 3, total_tokens: 13 },
		}) +
		"data: [DONE]\n\n"
	);
}

function sseToolCall(name: string, args: string): string {
	const chunk = (obj: unknown) => `data: ${JSON.stringify(obj)}\n\n`;
	const base = { id: "chatcmpl-1", object: "chat.completion.chunk", created: 0, model: "flint-40b" };
	return (
		chunk({
			...base,
			choices: [
				{
					index: 0,
					delta: { tool_calls: [{ index: 0, id: "call_1", type: "function", function: { name, arguments: "" } }] },
					finish_reason: null,
				},
			],
		}) +
		chunk({
			...base,
			choices: [
				{ index: 0, delta: { tool_calls: [{ index: 0, function: { arguments: args } }] }, finish_reason: null },
			],
		}) +
		chunk({
			...base,
			choices: [{ index: 0, delta: {}, finish_reason: "tool_calls" }],
			usage: { prompt_tokens: 10, completion_tokens: 3, total_tokens: 13 },
		}) +
		"data: [DONE]\n\n"
	);
}
function sseToolCalls(plans: Array<{ name: string; args: string }>): string {
	const chunk = (obj: unknown) => `data: ${JSON.stringify(obj)}\n\n`;
	const base = { id: "chatcmpl-1", object: "chat.completion.chunk", created: 0, model: "flint-40b" };
	let out = chunk({
		...base,
		choices: [
			{
				index: 0,
				delta: {
					tool_calls: plans.map((plan, i) => ({
						index: i,
						id: `call_${i + 1}`,
						type: "function",
						function: { name: plan.name, arguments: "" },
					})),
				},
				finish_reason: null,
			},
		],
	});
	for (const [i, plan] of plans.entries()) {
		out += chunk({
			...base,
			choices: [
				{
					index: 0,
					delta: { tool_calls: [{ index: i, function: { arguments: plan.args } }] },
					finish_reason: null,
				},
			],
		});
	}
	out += chunk({
		...base,
		choices: [{ index: 0, delta: {}, finish_reason: "tool_calls" }],
		usage: { prompt_tokens: 10, completion_tokens: 3, total_tokens: 13 },
	});
	return `${out}data: [DONE]\n\n`;
}
let chunkGate: Promise<void> | null = null;
let chunkDelayMs = 0;
/** The prompt the fake engine's /apply-template answers with (the exact-total fixture). */
let applyTemplatePrompt = "";

function sseDelta(text: string): string {
	return `data: ${JSON.stringify({
		id: "chatcmpl-1",
		object: "chat.completion.chunk",
		created: 0,
		model: "flint-40b",
		choices: [{ index: 0, delta: { content: text } }],
	})}\n\n`;
}

function sseFinish(): string {
	return `data: ${JSON.stringify({
		id: "chatcmpl-1",
		object: "chat.completion.chunk",
		created: 0,
		model: "flint-40b",
		choices: [{ index: 0, delta: {}, finish_reason: "stop" }],
		usage: { prompt_tokens: 10, completion_tokens: 3, total_tokens: 13 },
	})}\n\ndata: [DONE]\n\n`;
}

function fakeFetch(): typeof globalThis.fetch {
	return (async (input: string | URL | Request, init?: RequestInit) => {
		const url = typeof input === "string" ? input : input instanceof URL ? input.href : input.url;
		const method = (init?.method ?? "GET").toUpperCase();
		const headers: Record<string, string> = {};
		const raw = init?.headers;
		if (raw instanceof Headers) for (const [k, v] of raw) headers[k.toLowerCase()] = v;
		let body: Record<string, unknown> | undefined;
		if (typeof init?.body === "string") {
			try {
				body = JSON.parse(init.body) as Record<string, unknown>;
			} catch {}
		}
		captured.push({ method, url, headers, body });
		if (url.includes("/v1/models")) {
			return Response.json({
				object: "list",
				data: [{ id: "flint-40b", capabilities: ["vision"], meta: { n_ctx: engineContext, n_ctx_train: 262144 } }],
			});
		}
		if (url.includes("/tokenize")) {
			const content = typeof body?.content === "string" ? body.content : "";
			return Response.json({ tokens: Array.from({ length: Math.ceil(content.length / 4) }, () => 1) });
		}
		if (url.includes("/apply-template")) {
			return Response.json({ prompt: applyTemplatePrompt });
		}
		if (method === "DELETE") return new Response(null, { status: 200 });
		if (failMode) return Response.json({ error: { message: "engine broke" } }, { status: 500 });
		if (pairToolCallPlan) {
			const plan = pairToolCallPlan;
			pairToolCallPlan = null;
			return new Response(ssePairToolCalls(plan), {
				status: 200,
				headers: { "Content-Type": "text/event-stream" },
			});
		}
		if (toolCallPlans) {
			const plans = toolCallPlans;
			toolCallPlans = null;
			return new Response(sseToolCalls(plans), {
				status: 200,
				headers: { "Content-Type": "text/event-stream" },
			});
		}
		if (toolCallPlan) {
			const plan = toolCallPlan;
			toolCallPlan = null;
			toolCallPlans = null;
			return new Response(sseToolCall(plan.name, plan.args), {
				status: 200,
				headers: { "Content-Type": "text/event-stream" },
			});
		}
		if (chunkPlan) {
			const plan = chunkPlan;
			const gate = chunkGate;
			const delay = chunkDelayMs;
			const stream = new ReadableStream<Uint8Array>({
				async start(controller) {
					try {
						for (const chunk of plan) {
							controller.enqueue(new TextEncoder().encode(sseDelta(chunk)));
							if (delay > 0) await new Promise((r) => setTimeout(r, delay));
						}
						if (gate) await gate;
						controller.enqueue(new TextEncoder().encode(sseFinish()));
					} catch {}
					try {
						controller.close();
					} catch {}
				},
			});
			return new Response(stream, { status: 200, headers: { "Content-Type": "text/event-stream" } });
		}
		if (hold) {
			const gate = hold;
			const stream = new ReadableStream<Uint8Array>({
				async start(controller) {
					controller.enqueue(new TextEncoder().encode(`${sseText("hello").split("\n\n")[0]}\n\n`));
					await gate;
					controller.enqueue(new TextEncoder().encode(sseText("hello").split("\n\n").slice(1).join("\n\n")));
					controller.close();
				},
			});
			return new Response(stream, { status: 200, headers: { "Content-Type": "text/event-stream" } });
		}
		return new Response(sseText("hello"), { status: 200, headers: { "Content-Type": "text/event-stream" } });
	}) as typeof globalThis.fetch;
}

type ParsedLine = Record<string, any>;

function parsedLines(): ParsedLine[] {
	return rpcIo.outputLines
		.flatMap((l) => l.split("\n"))
		.filter((l) => l.trim())
		.map((l) => JSON.parse(l) as ParsedLine);
}

let tempDir: string;
let host: AgentSessionRuntime | undefined;
let originalFetch: typeof globalThis.fetch;

async function makeHost(options?: {
	withExtensions?: boolean;
	withTools?: boolean;
}): Promise<{ chatDir: string; filesDir: string; chatPath: string }> {
	const runtime = await ModelRuntime.create({
		credentials: inMemoryCredentialStore(),
		modelsPath: null,
		allowModelNetwork: false,
	});
	runtime.registerNativeProvider(createTokenWingProvider());
	setTokenWingEngine("bootstrap", { baseUrl: "http://engine.test", conversationId: "boot" });
	await runtime.refresh({ allowNetwork: true, providers: ["tokenwing"] });
	const model = runtime.getModel("tokenwing", "flint-40b")!;
	const agentDir = join(tempDir, "harness", "agent");
	// The extension derives the undo store from the agent dir the same way
	// the app's --agent-dir startup does.
	process.env.PI_CODING_AGENT_DIR = agentDir;
	const projectDir = join(tempDir, "project");
	mkdirSync(projectDir, { recursive: true });
	const factory: CreateAgentSessionRuntimeFactory = async ({ cwd, sessionManager, sessionStartEvent }) => {
		const services = await createAgentSessionServices({
			cwd,
			agentDir,
			modelRuntime: runtime,
			resourceLoaderOptions: {
				noExtensions: true,
				noSkills: true,
				noPromptTemplates: true,
				noThemes: true,
				// Like the app (--no-context-files): Pi's loader never loads notes;
				// the TokenWing extension is the only notes source.
				noContextFiles: true,
				...(options?.withExtensions ? { extensionFactories: [tokenWingExtension] } : {}),
			},
		});
		return {
			...(await createAgentSessionFromServices({
				services,
				sessionManager,
				sessionStartEvent,
				model,
				tools: options?.withTools ? undefined : [],
			})),
			services,
			diagnostics: services.diagnostics,
		};
	};
	const initial = SessionManager.create(projectDir, join(tempDir, "sessions"));
	host = await createAgentSessionRuntime(factory, { cwd: projectDir, agentDir, sessionManager: initial });
	void runRpcMode(host);
	await vi.waitFor(() => expect(rpcIo.lineHandler).toBeDefined());
	const chatDir = join(tempDir, "chats", "Chat", "chat-1");
	const filesDir = join(chatDir, "files");
	mkdirSync(filesDir, { recursive: true });
	return { chatDir, filesDir, chatPath: join(chatDir, "chat.jsonl") };
}

function send(obj: Record<string, unknown>): void {
	if (obj.type === "rewind" || obj.type === "compact")
		captured.push({ method: "", url: WENT_BACK, headers: {}, body: undefined });
	rpcIo.lineHandler!(JSON.stringify(obj));
}

async function waitResponse(id: string): Promise<ParsedLine> {
	let found: ParsedLine | undefined;
	await vi.waitFor(
		() => {
			found = parsedLines().find((r) => r.type === "response" && r.id === id);
			expect(found, `${id} response`).toBeDefined();
		},
		{ timeout: 15000, interval: 25 },
	);
	return found!;
}

function settledCount(): number {
	return parsedLines().filter((r) => r.type === "agent_settled").length;
}

async function waitSettledSince(before: number): Promise<void> {
	await vi.waitFor(() => expect(settledCount()).toBeGreaterThan(before), { timeout: 30000, interval: 25 });
}

let entriesCounter = 0;

function messageTexts(messages: ParsedLine[]): string[] {
	return messages
		.filter((m) => m.role === "user" || m.role === "assistant")
		.map((m) =>
			typeof m.content === "string"
				? m.content
				: ((m.content as ParsedLine[]) ?? [])
						.filter((c) => c.type === "text")
						.map((c) => c.text)
						.join(""),
		);
}

async function entries(): Promise<ParsedLine[]> {
	const id = `ge${++entriesCounter}`;
	send({ id, type: "get_entries" });
	const res = await waitResponse(id);
	return res.data.entries as ParsedLine[];
}

function gitRevParse(repoDir: string, ref: string): string {
	const out = spawnSync("git", ["--git-dir", repoDir, "rev-parse", ref], { encoding: "utf8" });
	if (out.status !== 0) throw new Error(`git rev-parse ${ref} failed: ${out.stderr ?? ""}`);
	return (out.stdout ?? "").trim();
}

async function promptAndSettle(id: string, message: string): Promise<void> {
	const before = settledCount();
	send({ id, type: "prompt", message });
	await waitResponse(id);
	await waitSettledSince(before);
}

beforeEach(() => {
	resetTokenWingEngineState();
	captured.length = 0;
	failMode = false;
	hold = null;
	chunkPlan = null;
	toolCallPlan = null;
	pairToolCallPlan = null;
	applyTemplatePrompt = "";
	chunkGate = null;
	chunkDelayMs = 0;
	rpcIo.outputLines = [];
	rpcIo.lineHandler = undefined;
	originalFetch = globalThis.fetch;
	engineContext = 65536;
	globalThis.fetch = fakeFetch();
	tempDir = mkdtempSync(join(tmpdir(), "pi-rpc-chat-files-"));
});

afterEach(async () => {
	globalThis.fetch = originalFetch;
	await host?.dispose();
	host = undefined;
	rmSync(tempDir, { recursive: true, force: true });
	// In every test here: nothing the engine has read changes.
	expect(changesOfWhatWasRead(captured)).toEqual([]);
});

describe("RPC chat files surface", { timeout: 30000 }, () => {
	it("new_session at a path creates chat.jsonl with the given id/cwd and runmyai-header", async () => {
		const { chatPath, filesDir } = await makeHost();
		send({ id: "ns1", type: "new_session", sessionId: "chat-1", cwd: filesDir, sessionPath: chatPath, pcId: "pc-1" });
		const res = await waitResponse("ns1");
		expect(res.success, JSON.stringify(res)).toBe(true);
		send({ id: "gs1", type: "get_state" });
		const state = await waitResponse("gs1");
		expect(state.data.sessionId).toBe("chat-1");
		expect(state.data.sessionFile).toBe(chatPath);
		send({ id: "se1", type: "set_engine", baseUrl: "http://engine.test", conversationId: "chat-1" });
		expect((await waitResponse("se1")).success).toBe(true);
		await promptAndSettle("p1", "hello");
		expect(existsSync(chatPath)).toBe(true);
		const lines = readFileSync(chatPath, "utf8")
			.trim()
			.split("\n")
			.map((l) => JSON.parse(l));
		expect(lines[0]).toMatchObject({ type: "session", version: 3, id: "chat-1", cwd: filesDir });
		expect(lines[1]).toMatchObject({
			type: "custom",
			customType: "runmyai-header",
			data: { formatVersion: 1, pcId: "pc-1" },
		});
	});

	it("open_session repairs a damaged file and reports the repair", async () => {
		const { chatPath, filesDir } = await makeHost();
		const header = {
			type: "session",
			version: 3,
			id: "chat-2",
			timestamp: "2026-01-01T00:00:00.000Z",
			cwd: filesDir,
		};
		const user = {
			type: "message",
			id: "u1",
			parentId: null,
			timestamp: "2026-01-01T00:00:01.000Z",
			message: { role: "user", content: [{ type: "text", text: "recovered question" }], timestamp: 1 },
		};
		const assistant = {
			type: "message",
			id: "a1",
			parentId: "missing-id",
			timestamp: "2026-01-01T00:00:02.000Z",
			message: {
				role: "assistant",
				content: [{ type: "text", text: "recovered answer" }],
				api: "openai-completions",
				provider: "tokenwing",
				model: "flint-40b",
				usage: {
					input: 1,
					output: 1,
					cacheRead: 0,
					cacheWrite: 0,
					totalTokens: 2,
					cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 },
				},
				stopReason: "stop",
				timestamp: 2,
			},
		};
		mkdirSync(join(tempDir, "chats", "Chat", "chat-2"), { recursive: true });
		const path2 = join(tempDir, "chats", "Chat", "chat-2", "chat.jsonl");
		void chatPath;
		void filesDir;
		const { writeFileSync: write } = await import("node:fs");
		write(
			path2,
			`${[JSON.stringify(header), JSON.stringify(user), "{damaged", JSON.stringify(assistant)].join("\n")}\n`,
			"utf8",
		);
		send({ id: "op1", type: "open_session", path: path2, cwd: filesDir });
		const res = await waitResponse("op1");
		expect(res.success, JSON.stringify(res)).toBe(true);
		expect(res.data.repaired.droppedLines).toBe(1);
		expect(res.data.sessionId).toBe("chat-2");
		send({ id: "gm1", type: "get_messages" });
		const msgs = await waitResponse("gm1");
		const texts = (msgs.data.messages as ParsedLine[]).map((m) => (m.content as ParsedLine[])[0]?.text);
		expect(texts).toContain("recovered question");
		expect(texts).toContain("recovered answer");
	});

	it("set_model takes a restarted engine's context size without a model-change entry", async () => {
		await makeHost();
		let n = 0;
		const select = async (context: number) => {
			engineContext = context;
			const id = `${++n}`;
			send({ id: `se${id}`, type: "set_engine", baseUrl: "http://engine.test", conversationId: "chat-c" });
			expect((await waitResponse(`se${id}`)).success).toBe(true);
			send({ id: `sm${id}`, type: "set_model", provider: "tokenwing", modelId: "flint-40b" });
			expect((await waitResponse(`sm${id}`)).success).toBe(true);
			send({ id: `gs${id}`, type: "get_state" });
			return (await waitResponse(`gs${id}`)).data.model.contextWindow;
		};
		const modelChanges = async () => (await entries()).filter((e) => e.type === "model_change").length;

		expect(await select(65536)).toBe(65536);
		const changes = await modelChanges();
		expect(await select(1048576)).toBe(1048576);
		expect(await select(32768)).toBe(32768);
		expect(await modelChanges()).toBe(changes);
	});

	it("set_chat_meta / get_chat_meta round-trip with pin clear and bookmark", async () => {
		await makeHost();
		send({ id: "se1", type: "set_engine", baseUrl: "http://engine.test", conversationId: "chat-x" });
		await waitResponse("se1");
		await promptAndSettle("p1", "hello");
		const setRes = await waitResponse(
			await (async () => {
				send({
					id: "mc1",
					type: "set_chat_meta",
					patch: {
						pin: 3,
						contextLength: 65536,
						modelFileId: "m1",
						sort: 1.5,
						mainFolder: "/work/proj",
						extraFolders: ["/work/other"],
						allowedReads: ["/work/reads/a.txt", "/work/reads/a.txt", "/work/reads/b.txt"],
					},
				});
				return "mc1";
			})(),
		);
		expect(setRes.data.chat.pin).toBe(3);
		expect(setRes.data.chat.contextLength).toBe(65536);
		send({ id: "mc2", type: "set_chat_meta", patch: { pin: null, title: "My Chat" } });
		const cleared = await waitResponse("mc2");
		expect(cleared.data.chat.pin).toBeNull();
		expect(cleared.data.chat.title).toBe("My Chat");
		send({ id: "mc3", type: "get_chat_meta" });
		const got = await waitResponse("mc3");
		expect(got.data.chat.modelFileId).toBe("m1");
		expect(got.data.chat.mainFolder).toBe("/work/proj");
		expect(got.data.chat.extraFolders).toEqual(["/work/other"]);
		expect(got.data.chat.allowedReads).toEqual(["/work/reads/a.txt", "/work/reads/b.txt"]);
		expect(got.data.chat.sort).toBe(1.5);
		expect(got.data.chat.createdAt).toBeTypeOf("string");
	});

	it("set_chat_meta with a sessionPath writes another chat's file and leaves the open one alone", async () => {
		const { chatPath, filesDir } = await makeHost();
		send({ id: "o1", type: "new_session", sessionId: "chat-1", cwd: filesDir, sessionPath: chatPath });
		await waitResponse("o1");
		const otherDir = join(tempDir, "chats", "Chat", "chat-2");
		const otherPath = join(otherDir, "chat.jsonl");
		const seed = SessionManager.createAtPath(otherDir, otherPath, { id: "chat-2" });
		seed.appendMessage({ role: "user", content: "first", timestamp: 1 });
		const openBefore = existsSync(chatPath) ? readFileSync(chatPath, "utf8") : "";

		send({
			id: "x1",
			type: "set_chat_meta",
			sessionPath: otherPath,
			chatId: "chat-2",
			patch: { title: "Renamed", pin: 2, bookmark: { node: 0, value: true } },
		});
		const res = await waitResponse("x1");
		expect(res.success).toBe(true);
		expect(res.data.chat.title).toBe("Renamed");
		const reread = SessionManager.open(otherPath);
		expect(reread.getSessionName()).toBe("Renamed");
		const entries = reread.getEntries();
		const snapshot = entries.filter((e) => e.type === "custom" && e.customType === "runmyai-chat").at(-1);
		expect((snapshot as { data: { pin: number } }).data.pin).toBe(2);
		const first = entries.find((e) => e.type === "message")!;
		expect(reread.getLabel(first.id)).toBe("bookmark");
		expect(existsSync(chatPath) ? readFileSync(chatPath, "utf8") : "").toBe(openBefore);
	});

	it("set_chat_meta refuses a sessionPath that is outside, not a chat file, or another chat's", async () => {
		const { chatPath, filesDir } = await makeHost();
		send({ id: "o1", type: "new_session", sessionId: "chat-1", cwd: filesDir, sessionPath: chatPath });
		await waitResponse("o1");
		const otherDir = join(tempDir, "chats", "Chat", "chat-2");
		const otherPath = join(otherDir, "chat.jsonl");
		const seed = SessionManager.createAtPath(otherDir, otherPath, { id: "chat-2" });
		seed.appendMessage({ role: "user", content: "first", timestamp: 1 });
		writeFileSync(join(otherDir, "notes.txt"), "x");
		const cases: [string, Record<string, unknown>][] = [
			["relative", { sessionPath: "chat.jsonl", chatId: "chat-2" }],
			["wrong name", { sessionPath: join(otherDir, "notes.txt"), chatId: "chat-2" }],
			["missing", { sessionPath: join(tempDir, "nope", "chat.jsonl"), chatId: "chat-2" }],
			["mismatched id", { sessionPath: otherPath, chatId: "chat-9" }],
			["no id", { sessionPath: otherPath }],
		];
		for (const [i, [label, extra]] of cases.entries()) {
			send({ id: `r${i}`, type: "set_chat_meta", patch: { pin: 1 }, ...extra });
			const res = await waitResponse(`r${i}`);
			expect(res.success, label).toBe(false);
		}
		const kinds = SessionManager.open(otherPath)
			.getEntries()
			.filter((e) => e.type === "custom" && e.customType === "runmyai-chat");
		expect(kinds.length).toBe(0);
	});

	it("set_chat_meta refuses relative folder paths", async () => {
		await makeHost();
		send({ id: "mc-rel1", type: "set_chat_meta", patch: { mainFolder: "relative/proj" } });
		const relMain = await waitResponse("mc-rel1");
		expect(relMain.success).toBe(false);
		expect(relMain.error).toContain("mainFolder");

		send({ id: "mc-rel2", type: "set_chat_meta", patch: { extraFolders: ["/abs/ok", "rel/no"] } });
		const relExtras = await waitResponse("mc-rel2");
		expect(relExtras.success).toBe(false);
		expect(relExtras.error).toContain("extraFolders");

		send({ id: "mc-rel4", type: "set_chat_meta", patch: { allowedReads: ["/abs/ok", "rel/no"] } });
		const relReads = await waitResponse("mc-rel4");
		expect(relReads.success).toBe(false);
		expect(relReads.error).toContain("allowedReads");

		send({ id: "mc-rel3", type: "get_chat_meta" });
		const got = await waitResponse("mc-rel3");
		expect(got.data.chat.mainFolder).toBeNull();
		expect(got.data.chat.extraFolders).toEqual([]);
		expect(got.data.chat.allowedReads).toEqual([]);
	});

	it("add_reply_records keeps the reply's stats and thinking time in the file", async () => {
		await makeHost();
		send({ id: "se1", type: "set_engine", baseUrl: "http://engine.test", conversationId: "chat-1" });
		await waitResponse("se1");
		await promptAndSettle("p1", "first question");
		let ents = await entries();
		const u1 = ents.find((e) => e.type === "message" && e.message.role === "user")!.id as string;
		const a1 = ents.find((e) => e.type === "message" && e.message.role === "assistant")!.id as string;
		const stats = { promptTokens: 12, replyTokens: 3 };
		send({ id: "ar1", type: "add_reply_records", entryId: a1, stats, thinkingMillis: 900.4 });
		const ok = await waitResponse("ar1");
		expect(ok.success, JSON.stringify(ok)).toBe(true);
		expect(ok.data.written).toBe(1);
		ents = await entries();
		const statsEntry = ents.find((e) => e.customType === "runmyai-reply-stats")!;
		expect(statsEntry.data).toEqual({ entryId: a1, stats, thinkingMillis: 900 });
		// The records name real entries of the right role.
		send({ id: "ar2", type: "add_reply_records", entryId: u1, stats });
		expect((await waitResponse("ar2")).success).toBe(false);
	});

	it("add_reply_records keeps the quoted rows of a user message in the file", async () => {
		await makeHost();
		send({ id: "se1", type: "set_engine", baseUrl: "http://engine.test", conversationId: "chat-1" });
		await waitResponse("se1");
		await promptAndSettle("p1", "first question");
		let ents = await entries();
		const u1 = ents.find((e) => e.type === "message" && e.message.role === "user")!.id as string;
		const a1 = ents.find((e) => e.type === "message" && e.message.role === "assistant")!.id as string;
		const rows = [{ quote: "blue sky", source: "from your earlier reply", comment: "why?" }];
		send({ id: "ar1", type: "add_reply_records", entryId: a1, rows: [{ entryId: u1, rows }] });
		const ok = await waitResponse("ar1");
		expect(ok.success, JSON.stringify(ok)).toBe(true);
		expect(ok.data.written).toBe(1);
		ents = await entries();
		expect(ents.find((e) => e.customType === "runmyai-rows")!.data).toEqual({ entryId: u1, rows });
		// The rows name a real user message.
		send({ id: "ar2", type: "add_reply_records", entryId: a1, rows: [{ entryId: a1, rows }] });
		expect((await waitResponse("ar2")).success).toBe(false);
	});

	it("retry re-asks a failed reply in its conv", async () => {
		await makeHost();
		send({ id: "se1", type: "set_engine", baseUrl: "http://engine.test", conversationId: "chat-r" });
		await waitResponse("se1");
		await promptAndSettle("p1", "question");
		let ents = await entries();
		const a1 = ents.find((e) => e.type === "message" && e.message.role === "assistant")!.id as string;

		// Failure + retry.
		failMode = true;
		await promptAndSettle("p2", "will fail");
		ents = await entries();
		const failed = [...ents].reverse().find((e) => e.type === "message" && e.message.role === "assistant")!;
		expect(failed.message.stopReason).toBe("error");
		failMode = false;
		send({ id: "rt0", type: "retry", entryId: a1 });
		expect((await waitResponse("rt0")).success).toBe(false);
		let releaseRetry!: () => void;
		hold = new Promise<void>((resolve) => {
			releaseRetry = resolve;
		});
		const settledBeforeRetry = settledCount();
		send({ id: "rt1", type: "retry", entryId: failed.id });
		const rtRes = await waitResponse("rt1");
		expect(rtRes.success, JSON.stringify(rtRes)).toBe(true);
		expect(settledCount()).toBe(settledBeforeRetry);
		releaseRetry();
		hold = null;
		await waitSettledSince(settledBeforeRetry);
		ents = await entries();
		const lastAssistant = [...ents].reverse().find((e) => e.type === "message" && e.message.role === "assistant")!;
		expect(lastAssistant.message.stopReason).toBe("stop");
		expect(ents.some((e) => e.customType === "runmyai-shown")).toBe(true);
	});

	it("guards switch/open/rewind/new while a reply is in progress, and prompt content keeps part order", async () => {
		const { chatPath } = await makeHost();
		send({ id: "se1", type: "set_engine", baseUrl: "http://engine.test", conversationId: "chat-g" });
		await waitResponse("se1");
		let release!: () => void;
		hold = new Promise<void>((resolve) => {
			release = resolve;
		});
		send({ id: "p1", type: "prompt", message: "slow reply" });
		await waitResponse("p1");
		await vi.waitFor(() => expect(captured.some((r) => r.method === "POST")).toBe(true), {
			timeout: 10000,
			interval: 25,
		});
		for (const cmd of [
			{ id: "g1", type: "switch_session", sessionPath: chatPath },
			{ id: "g2", type: "open_session", path: chatPath },
			{ id: "g3", type: "rewind", entryId: "whatever" },
			{ id: "g4", type: "new_session" },
		]) {
			send(cmd);
			const res = await waitResponse(cmd.id);
			expect(res.success, `${cmd.type}: ${JSON.stringify(res)}`).toBe(false);
			expect(res.error).toContain("A reply is in progress");
		}
		const settledBeforeRelease = settledCount();
		release();
		hold = null;
		await waitSettledSince(settledBeforeRelease);
		rpcIo.outputLines = [];
		const settledBeforeContent = settledCount();
		send({
			id: "pc1",
			type: "prompt",
			message: "",
			content: [
				{ type: "text", text: "before" },
				{
					type: "image",
					data: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==",
					mimeType: "image/png",
				},
				{ type: "text", text: "after" },
			],
		});
		await waitResponse("pc1");
		await waitSettledSince(settledBeforeContent);
		const post = [...captured].reverse().find((r) => r.method === "POST")!;
		const messages = post.body!.messages as ParsedLine[];
		const lastUser = messages.at(-1)!;
		const parts = lastUser.content as ParsedLine[];
		expect(parts.map((part) => part.type)).toEqual(["text", "image_url", "text"]);
		expect(parts[0].text).toBe("before");
		expect(parts[2].text).toBe("after");
		expect(parts[1].image_url.url).toMatch(/^data:image\/png;base64,/);
	});

	it("writes a throttled partial at 4 KB and a final delta when the reply is aborted", async () => {
		await makeHost();
		send({ id: "se1", type: "set_engine", baseUrl: "http://engine.test", conversationId: "chat-w" });
		await waitResponse("se1");
		chunkPlan = ["a".repeat(5000), "b".repeat(100)];
		let releaseGate!: () => void;
		chunkGate = new Promise<void>((resolve) => {
			releaseGate = resolve;
		});
		const before = settledCount();
		send({ id: "p1", type: "prompt", message: "long reply please" });
		await waitResponse("p1");
		// The 5 KB chunk crosses the size throttle while the reply is still held.
		await vi.waitFor(
			async () => {
				const partials = (await entries()).filter((e) => e.customType === "runmyai-partial");
				expect(partials.length).toBeGreaterThanOrEqual(1);
				expect(partials[0].data.seq).toBe(0);
				expect(partials[0].data.textDelta).toBe("a".repeat(5000));
			},
			{ timeout: 10000, interval: 50 },
		);
		send({ id: "ab1", type: "abort" });
		await waitResponse("ab1");
		await waitSettledSince(before);
		releaseGate();
		chunkPlan = null;
		chunkGate = null;
		const partials = (await entries()).filter((e) => e.customType === "runmyai-partial");
		expect(partials.map((p) => p.data.seq)).toEqual([0, 1]);
		expect(partials.map((p) => p.data.textDelta).join("")).toBe("a".repeat(5000) + "b".repeat(100));
	});

	it("writes a partial after two seconds of streaming small chunks, and none for a short reply", async () => {
		await makeHost();
		send({ id: "se1", type: "set_engine", baseUrl: "http://engine.test", conversationId: "chat-w2" });
		await waitResponse("se1");
		chunkPlan = Array.from({ length: 12 }, () => "x".repeat(10));
		chunkDelayMs = 300;
		let releaseGate!: () => void;
		chunkGate = new Promise<void>((resolve) => {
			releaseGate = resolve;
		});
		const before = settledCount();
		send({ id: "p1", type: "prompt", message: "slow drip" });
		await waitResponse("p1");
		await vi.waitFor(
			async () => {
				const partials = (await entries()).filter((e) => e.customType === "runmyai-partial");
				expect(partials.length).toBeGreaterThanOrEqual(1);
			},
			{ timeout: 15000, interval: 100 },
		);
		send({ id: "ab1", type: "abort" });
		await waitResponse("ab1");
		await waitSettledSince(before);
		releaseGate();
		chunkPlan = null;
		chunkGate = null;
		chunkDelayMs = 0;
		const allEntries = await entries();
		const partials = allEntries.filter((e) => e.customType === "runmyai-partial");
		const joined = partials.map((p) => p.data.textDelta).join("");
		const aborted = [...allEntries].reverse().find((e) => e.type === "message" && e.message.role === "assistant")!;
		expect(aborted.message.stopReason).toBe("aborted");
		expect(joined).toBe((aborted.message.content as ParsedLine[]).map((c) => c.text ?? "").join(""));
		expect(joined.length).toBeGreaterThanOrEqual(70);

		await promptAndSettle("p2", "short");
		const afterShort = (await entries()).filter((e) => e.customType === "runmyai-partial");
		expect(afterShort.map((p) => p.data.textDelta).join("")).toBe(joined);
	});

	it("restores an aborted reply into the next request's context", async () => {
		await makeHost({ withExtensions: true });
		send({ id: "se1", type: "set_engine", baseUrl: "http://engine.test", conversationId: "chat-w3" });
		await waitResponse("se1");
		chunkPlan = ["a".repeat(5000), "b".repeat(100)];
		let releaseGate!: () => void;
		chunkGate = new Promise<void>((resolve) => {
			releaseGate = resolve;
		});
		const before = settledCount();
		send({ id: "p1", type: "prompt", message: "long reply please" });
		await waitResponse("p1");
		await vi.waitFor(
			async () => {
				const partials = (await entries()).filter((e) => e.customType === "runmyai-partial");
				expect(partials.length).toBeGreaterThanOrEqual(1);
			},
			{ timeout: 10000, interval: 50 },
		);
		send({ id: "ab1", type: "abort" });
		await waitResponse("ab1");
		await waitSettledSince(before);
		releaseGate();
		chunkPlan = null;
		chunkGate = null;

		await promptAndSettle("p2", "continue");
		const post = [...captured].filter((r) => r.method === "POST").at(-1)!;
		const messages = post.body!.messages as ParsedLine[];
		const assistantTexts = messages
			.filter((m) => m.role === "assistant")
			.map((m) => (typeof m.content === "string" ? m.content : JSON.stringify(m.content)));
		expect(assistantTexts.join("\n")).toContain("a".repeat(5000) + "b".repeat(100));
	});

	it("snapshots the folder before and after a tool step, in a hidden repo", async () => {
		if (!undoGitAvailable()) return;
		const { chatPath } = await makeHost({ withTools: true });
		const projectDir = join(tempDir, "project");
		writeFileSync(join(projectDir, "a.txt"), "before\n");
		const projectLink = join(tempDir, "project-link");
		symlinkSync(projectDir, projectLink, "dir");
		send({
			id: "ns1",
			type: "new_session",
			sessionId: "chat-1",
			cwd: projectDir,
			sessionPath: chatPath,
			pcId: "pc-1",
		});
		expect((await waitResponse("ns1")).success).toBe(true);
		send({ id: "se1", type: "set_engine", baseUrl: "http://engine.test", conversationId: "chat-1" });
		await waitResponse("se1");
		// The same folder named three ways (cwd, trailing slash, symlink) is one tracked folder.
		send({
			id: "mc-d",
			type: "set_chat_meta",
			patch: { extraFolders: [`${projectDir}/`, projectLink] },
		});
		expect((await waitResponse("mc-d")).success).toBe(true);
		toolCallPlan = { name: "bash", args: JSON.stringify({ command: "printf changed > a.txt" }) };
		await promptAndSettle("p1", "change it");
		expect(readFileSync(join(projectDir, "a.txt"), "utf8")).toBe("changed");
		expect(existsSync(join(projectDir, ".git"))).toBe(false);
		const repoDir = join(tempDir, "undo", "chat-1", snapshotRepoName(projectDir));
		expect(existsSync(join(repoDir, "HEAD"))).toBe(true);
		const snaps = (await entries()).filter((e) => e.customType === "runmyai-snapshot");
		expect(snaps.map((s) => s.data.kind)).toEqual(["before", "after"]);
		expect(snaps[0].data.folders.map((f: { path: string }) => f.path)).toEqual([realpathSync(projectDir)]);
		expect(snaps[0].data.folders[0].commit).not.toBe(snaps[1].data.folders[0].commit);
		// (the turn's "before" is taken right before its first changing step; the step's own "after" follows)
		expect(snaps.map((s) => s.data.step)).toEqual([-1, 0]);
		expect(existsSync(chatPath)).toBe(true);
	});

	it("keeps each folder's snapshot history in its own repo after an extra folder is removed", async () => {
		if (!undoGitAvailable()) return;
		const { chatPath } = await makeHost({ withTools: true });
		const projectDir = join(tempDir, "project");
		const extraA = join(tempDir, "extra-a");
		const extraB = join(tempDir, "extra-b");
		mkdirSync(extraA, { recursive: true });
		mkdirSync(extraB, { recursive: true });
		writeFileSync(join(projectDir, "a.txt"), "one\n");
		writeFileSync(join(extraA, "a.txt"), "a1\n");
		writeFileSync(join(extraB, "b.txt"), "b1\n");
		send({
			id: "ns1",
			type: "new_session",
			sessionId: "chat-1",
			cwd: projectDir,
			sessionPath: chatPath,
			pcId: "pc-1",
		});
		expect((await waitResponse("ns1")).success).toBe(true);
		send({ id: "se1", type: "set_engine", baseUrl: "http://engine.test", conversationId: "chat-1" });
		await waitResponse("se1");
		send({ id: "mc1", type: "set_chat_meta", patch: { extraFolders: [extraA, extraB] } });
		expect((await waitResponse("mc1")).success).toBe(true);

		toolCallPlan = { name: "bash", args: JSON.stringify({ command: "printf two > a.txt" }) };
		await promptAndSettle("p1", "first");
		const canonA = realpathSync(extraA);
		const canonB = realpathSync(extraB);
		const commitOf = async (path: string): Promise<string | undefined> =>
			[...(await entries())]
				.reverse()
				.flatMap((e) =>
					e.customType === "runmyai-snapshot" ? (e.data.folders as Array<{ path: string; commit: string }>) : [],
				)
				.find((f) => f.path === path)?.commit;
		const aCommit1 = await commitOf(canonA);
		const bCommit1 = await commitOf(canonB);
		expect(aCommit1).toBeTypeOf("string");
		expect(bCommit1).toBeTypeOf("string");
		const repoA = join(tempDir, "undo", "chat-1", snapshotRepoName(extraA));
		const repoB = join(tempDir, "undo", "chat-1", snapshotRepoName(extraB));
		expect(gitRevParse(repoA, "HEAD")).toBe(aCommit1);
		expect(gitRevParse(repoB, "HEAD")).toBe(bCommit1);

		// Remove A; change both A and B on disk. Only B is tracked now.
		send({ id: "mc2", type: "set_chat_meta", patch: { extraFolders: [extraB] } });
		expect((await waitResponse("mc2")).success).toBe(true);
		writeFileSync(join(extraA, "a.txt"), "a2\n");
		writeFileSync(join(extraB, "b.txt"), "b2\n");
		const entriesBefore = (await entries()).length;
		toolCallPlan = { name: "bash", args: JSON.stringify({ command: "true" }) };
		await promptAndSettle("p2", "second");

		const later = (await entries()).slice(entriesBefore).filter((e) => e.customType === "runmyai-snapshot");
		const bFolder = later
			.flatMap((e) => e.data.folders as Array<{ path: string; commit: string }>)
			.find((f) => f.path === canonB);
		expect(bFolder).toBeDefined();
		expect(bFolder!.commit).not.toBe(bCommit1);
		// B's new history continues B's, and A's repo was not touched.
		expect(gitRevParse(repoB, `${bFolder!.commit}^`)).toBe(bCommit1);
		expect(gitRevParse(repoA, "HEAD")).toBe(aCommit1);
		expect(later.some((e) => (e.data.folders as Array<{ path: string }>).some((f) => f.path === canonA))).toBe(false);
	});

	function sentMessages(): ParsedLine[][] {
		return captured
			.filter((r) => r.method === "POST" && Array.isArray(r.body?.messages))
			.map((r) => r.body!.messages as ParsedLine[]);
	}

	it("sends the project notes as a system message after the existing system messages, for a Code chat", async () => {
		const { chatPath } = await makeHost({ withExtensions: true });
		const projectDir = join(tempDir, "project");
		writeFileSync(join(projectDir, "AGENTS.md"), "# Proj\nproj-notes-marker\n");
		writeFileSync(join(projectDir, "AGENTS.override.md"), "override-marker\n");
		mkdirSync(join(tempDir, "harness", "agent"), { recursive: true });
		writeFileSync(join(tempDir, "harness", "agent", "AGENTS.md"), "global-marker\n");
		send({
			id: "ns1",
			type: "new_session",
			sessionId: "chat-1",
			cwd: projectDir,
			sessionPath: chatPath,
			pcId: "pc-1",
		});
		expect((await waitResponse("ns1")).success).toBe(true);
		send({ id: "mc1", type: "set_chat_meta", patch: { kind: "code", mainFolder: projectDir } });
		expect((await waitResponse("mc1")).success).toBe(true);
		send({ id: "se1", type: "set_engine", baseUrl: "http://engine.test", conversationId: "chat-1" });
		await waitResponse("se1");
		await promptAndSettle("p1", "hello");

		const posts = sentMessages();
		expect(posts.length).toBeGreaterThanOrEqual(1);
		const messages = posts.at(-1)!;
		const notesIndex = messages.findIndex(
			(m) => m.role === "system" && String(m.content).includes("Project notes for project:"),
		);
		expect(notesIndex).toBeGreaterThanOrEqual(0);
		const notes = messages[notesIndex];
		expect(notes.role).toBe("system");
		expect(String(notes.content)).toContain("proj-notes-marker");
		expect(String(notes.content)).not.toContain("override-marker");
		expect(String(notes.content)).not.toContain("global-marker");
		const firstUser = messages.findIndex((m) => m.role === "user");
		expect(notesIndex).toBeLessThan(firstUser);
		expect(messages.slice(0, notesIndex).every((m) => m.role === "system")).toBe(true);
	});

	it("sends no project notes for a Chat-kind chat, even with an AGENTS.md in its files folder and a stored main folder", async () => {
		const { chatPath, filesDir } = await makeHost({ withExtensions: true });
		writeFileSync(join(filesDir, "AGENTS.md"), "chat-files-marker\n");
		send({
			id: "ns1",
			type: "new_session",
			sessionId: "chat-1",
			cwd: filesDir,
			sessionPath: chatPath,
			pcId: "pc-1",
		});
		expect((await waitResponse("ns1")).success).toBe(true);
		send({ id: "mc1", type: "set_chat_meta", patch: { kind: "chat", mainFolder: filesDir } });
		expect((await waitResponse("mc1")).success).toBe(true);
		send({ id: "se1", type: "set_engine", baseUrl: "http://engine.test", conversationId: "chat-1" });
		await waitResponse("se1");
		await promptAndSettle("p1", "hello");

		const posts = sentMessages();
		expect(posts.length).toBeGreaterThanOrEqual(1);
		for (const messages of posts) {
			expect(messages.some((m) => String(m.content ?? "").includes("Project notes for"))).toBe(false);
			expect(messages.some((m) => String(m.content ?? "").includes("chat-files-marker"))).toBe(false);
		}
	});

	it("includes a subfolder's notes in the call after the model reads there", async () => {
		const { chatPath } = await makeHost({ withExtensions: true, withTools: true });
		const projectDir = join(tempDir, "project");
		const sub = join(projectDir, "sub");
		mkdirSync(sub, { recursive: true });
		writeFileSync(join(sub, "notes.txt"), "sub file\n");
		writeFileSync(join(sub, "AGENTS.md"), "sub-notes-marker\n");
		send({
			id: "ns1",
			type: "new_session",
			sessionId: "chat-1",
			cwd: projectDir,
			sessionPath: chatPath,
			pcId: "pc-1",
		});
		expect((await waitResponse("ns1")).success).toBe(true);
		send({ id: "mc1", type: "set_chat_meta", patch: { kind: "code", mainFolder: projectDir } });
		expect((await waitResponse("mc1")).success).toBe(true);
		send({ id: "se1", type: "set_engine", baseUrl: "http://engine.test", conversationId: "chat-1" });
		await waitResponse("se1");
		toolCallPlan = { name: "read", args: JSON.stringify({ path: "sub/notes.txt" }) };
		await promptAndSettle("p1", "read it");

		const posts = sentMessages();
		expect(posts.length).toBeGreaterThanOrEqual(2);
		const hasSubNotes = (messages: ParsedLine[]) =>
			messages.some(
				(m) =>
					JSON.stringify(m.content).includes("[App note] Project notes in") &&
					JSON.stringify(m.content).includes("sub-notes-marker"),
			);
		expect(hasSubNotes(posts[0])).toBe(false);
		expect(hasSubNotes(posts.at(-1)!)).toBe(true);
		// What the engine has read stays as it was: the notes come after it.
		expect(posts.at(-1)!.slice(0, posts[0].length)).toEqual(posts[0]);
	});

	async function toolTurn(id: string, message: string, name: string, args: Record<string, unknown>): Promise<string> {
		toolCallPlan = { name, args: JSON.stringify(args) };
		await promptAndSettle(id, message);
		const ents = await entries();
		const users = ents.filter((e) => e.type === "message" && e.message.role === "user");
		return users.at(-1)!.id as string;
	}

	it("undo copies: a read step takes none, a write its one file, a command the whole folders after it", async () => {
		if (!undoGitAvailable()) return;
		const { chatPath } = await makeHost({ withTools: true });
		const projectDir = join(tempDir, "project");
		writeFileSync(join(projectDir, "a.txt"), "before\n");
		send({
			id: "ns1",
			type: "new_session",
			sessionId: "chat-1",
			cwd: projectDir,
			sessionPath: chatPath,
			pcId: "pc-1",
		});
		expect((await waitResponse("ns1")).success).toBe(true);
		send({ id: "se1", type: "set_engine", baseUrl: "http://engine.test", conversationId: "chat-1" });
		await waitResponse("se1");
		const copiesOf = async (at: string): Promise<Array<{ kind: string; step: number }>> =>
			(await entries())
				.filter((e) => e.type === "custom" && e.customType === "runmyai-snapshot" && e.data.at === at)
				.map((e) => ({ kind: e.data.kind as string, step: e.data.step as number }));

		const readAt = await toolTurn("p1", "look", "read", { path: "a.txt" });
		expect(await copiesOf(readAt)).toEqual([]);

		const writeAt = await toolTurn("p2", "write", "write", { path: "w.txt", content: "hi\n" });
		// (the turn's first changing step: the whole folders before it, then its one file after)
		expect(await copiesOf(writeAt)).toEqual([
			{ kind: "before", step: -1 },
			{ kind: "after", step: 0 },
		]);

		const runAt = await toolTurn("p3", "run", "bash", { command: "printf x > c.txt" });
		expect(await copiesOf(runAt)).toEqual([
			{ kind: "before", step: -1 },
			{ kind: "after", step: 0 },
		]);
		send({ id: "sc1", type: "snapshot_changes", at: runAt, step: 0 });
		const changes = (await waitResponse("sc1")).data.changes as ParsedLine[];
		expect(changes.map((c) => c.path)).toEqual([join(projectDir, "c.txt")]);
	});

	it("going back to before a turn that used no tools puts back the files the later turns made", async () => {
		if (!undoGitAvailable()) return;
		const { chatPath } = await makeHost({ withTools: true });
		const projectDir = join(tempDir, "project");
		send({
			id: "ns1",
			type: "new_session",
			sessionId: "chat-1",
			cwd: projectDir,
			sessionPath: chatPath,
			pcId: "pc-1",
		});
		expect((await waitResponse("ns1")).success).toBe(true);
		send({ id: "se1", type: "set_engine", baseUrl: "http://engine.test", conversationId: "chat-1" });
		await waitResponse("se1");
		await promptAndSettle("p1", "hi");
		const first = (await entries()).find((e) => e.type === "message" && e.message.role === "user")!.id as string;
		await toolTurn("p2", "make a page", "write", { path: "index.html", content: "<p>hi</p>\n" });
		expect(existsSync(join(projectDir, "index.html"))).toBe(true);

		send({ id: "fc1", type: "files_changed_since", at: first });
		expect((await waitResponse("fc1")).data.changed).toBe(true);
		send({ id: "rt1", type: "restore_to", at: first, phase: "before-turn" });
		const res = await waitResponse("rt1");
		expect(res.success, JSON.stringify(res)).toBe(true);
		expect(existsSync(join(projectDir, "index.html"))).toBe(false);
	});

	it("rewind drops a message and what follows from the chat; the next message is shown in its place", async () => {
		const { chatPath, filesDir } = await makeHost();
		send({ id: "ns1", type: "new_session", sessionId: "chat-1", cwd: filesDir, sessionPath: chatPath, pcId: "pc-1" });
		expect((await waitResponse("ns1")).success).toBe(true);
		send({ id: "se1", type: "set_engine", baseUrl: "http://engine.test", conversationId: "chat-1" });
		await waitResponse("se1");
		await promptAndSettle("p1", "first");
		await promptAndSettle("p2", "second");
		const userText = (e: ParsedLine): string =>
			typeof e.message.content === "string"
				? e.message.content
				: (e.message.content as ParsedLine[]).map((c) => c.text ?? "").join("");
		const shownUsers = async (): Promise<string[]> =>
			shownMessagePath((await entries()) as unknown as FileEntry[])
				.filter((e) => e.type === "message" && e.message.role === "user")
				.map((e) => userText(e as unknown as ParsedLine));
		let ents = await entries();
		const users = ents.filter((e) => e.type === "message" && e.message.role === "user");
		expect(await shownUsers()).toEqual(["first", "second"]);

		send({ id: "rw1", type: "rewind", entryId: users[1]!.id });
		expect((await waitResponse("rw1")).success).toBe(true);
		expect(await shownUsers()).toEqual(["first"]);

		await promptAndSettle("p3", "third");
		expect(await shownUsers()).toEqual(["first", "third"]);
		const post = captured.filter((r) => r.method === "POST" && r.url.includes("/chat/completions")).at(-1)!;
		expect(JSON.stringify(post.body!.messages)).not.toContain("second");

		// Closed and opened again right after a rewind: what is written then is still there at the next opening.
		const reopen = async (id: string) => {
			send({ id, type: "open_session", path: chatPath, cwd: filesDir });
			expect((await waitResponse(id)).success).toBe(true);
			send({ id: `${id}e`, type: "set_engine", baseUrl: "http://engine.test", conversationId: "chat-1" });
			await waitResponse(`${id}e`);
		};
		const third = (await entries()).filter((e) => e.type === "message" && e.message.role === "user").at(-1)!;
		send({ id: "rw1b", type: "rewind", entryId: third.id });
		expect((await waitResponse("rw1b")).success).toBe(true);
		await reopen("o1");
		expect(await shownUsers()).toEqual(["first"]);
		await promptAndSettle("p3b", "after reopening");
		await reopen("o2");
		expect(await shownUsers()).toEqual(["first", "after reopening"]);
		await promptAndSettle("p3c", "and on");
		const asked = JSON.stringify(
			captured.filter((r) => r.method === "POST" && r.url.includes("/chat/completions")).at(-1)!.body!.messages,
		);
		expect(asked).toContain("after reopening");
		expect(asked).not.toContain("third");

		// Back to before the very first message: the next one starts the chat, the old first stays hidden.
		send({ id: "rw2", type: "rewind", entryId: users[0]!.id });
		expect((await waitResponse("rw2")).success).toBe(true);
		expect(await shownUsers()).toEqual([]);
		await promptAndSettle("p4", "fresh");
		expect(await shownUsers()).toEqual(["fresh"]);

		ents = await entries();
		const assistant = ents.find((e) => e.type === "message" && e.message.role === "assistant")!;
		send({ id: "rw3", type: "rewind", entryId: assistant.id });
		expect((await waitResponse("rw3")).success).toBe(false);
	});

	it("a rewind keeps a compaction made before the message, and undoes one made after it", async () => {
		await makeHost();
		send({ id: "se1", type: "set_engine", baseUrl: "http://engine.test", conversationId: "chat-1" });
		await waitResponse("se1");
		await promptAndSettle("p1", "first");
		await promptAndSettle("p2", "second");
		const manager = host!.session.sessionManager;
		const reply = manager
			.getEntries()
			.filter((e) => e.type === "message" && e.message.role === "assistant")
			.at(-1)!;
		manager.appendContextEdit(reply.id, { content: [{ type: "text", text: "the short one" }] } as never);
		await promptAndSettle("p3", "third");
		const user = async (text: string) =>
			(await entries()).filter((e) => e.type === "message" && JSON.stringify(e.message).includes(text)).at(-1)!;
		const asked = () =>
			JSON.stringify(
				captured.filter((r) => r.method === "POST" && r.url.includes("/chat/completions")).at(-1)!.body!.messages,
			);

		send({ id: "rw1", type: "rewind", entryId: (await user("third")).id });
		expect((await waitResponse("rw1")).success).toBe(true);
		await promptAndSettle("p4", "fourth");
		expect(asked()).toContain("the short one");
		expect(asked()).not.toContain("third");

		send({ id: "rw2", type: "rewind", entryId: (await user("second")).id });
		expect((await waitResponse("rw2")).success).toBe(true);
		await promptAndSettle("p5", "fifth");
		expect(asked()).not.toContain("the short one");
		expect(asked()).toContain("first");
	});

	it("a compaction also has the model read what it left: the next request only adds to it, alone and inside a reply", async () => {
		const { chatPath } = await makeHost({ withExtensions: true, withTools: true });
		send({
			id: "ns1",
			type: "new_session",
			sessionId: "chat-1",
			cwd: join(tempDir, "project"),
			sessionPath: chatPath,
			pcId: "pc-1",
		});
		await waitResponse("ns1");
		send({ id: "se1", type: "set_engine", baseUrl: "http://engine.test", conversationId: "chat-1" });
		await waitResponse("se1");
		const posts = () => captured.filter((r) => r.method === "POST" && r.url.includes("/chat/completions"));
		const states = () =>
			parsedLines()
				.map((l) => l.type as string)
				.filter((t) => t.startsWith("compaction_"));
		await toolTurn("p1", "print", "bash", { command: "seq 1 2000" });
		for (const i of [2, 3, 4]) await toolTurn(`p${i}`, `small ${i}`, "bash", { command: `echo ${i}` });

		send({ id: "cp1", type: "compact", atNextPause: true });
		expect((await waitResponse("cp1")).success).toBe(true);
		expect(states()).toEqual(["compaction_start", "compaction_reading", "compaction_end"]);
		expect(parsedLines().find((l) => l.type === "compaction_end")!.compacted).toBe(true);
		const read = posts().at(-1)!.body!;
		expect([read.n_predict, read.add_generation_prompt]).toEqual([0, false]);
		expect(read.cache_disk_save).toBeUndefined();
		const toolNames = (body: Record<string, unknown>) => (body.tools as ParsedLine[]).map((t) => t.function.name);
		expect(toolNames(read)).toContain("chat_search");
		// (that it adds only: checked after every test)
		await promptAndSettle("p5", "after it");
		expect(posts().at(-1)!.body!.n_predict).toBeUndefined();
		expect(toolNames(posts().at(-1)!.body!)).toEqual(toolNames(read));

		// Asked for during a reply: between two steps, and a message sent into the reading does not stop it.
		await toolTurn("p6", "print more", "bash", { command: "seq 1 2000" });
		for (const i of [7, 8, 9]) await toolTurn(`p${i}`, `small ${i}`, "bash", { command: `echo ${i}` });
		const engine = globalThis.fetch;
		let release = (): void => {};
		const gate = new Promise<void>((resolve) => {
			release = resolve;
		});
		globalThis.fetch = (async (input: string | URL | Request, init?: RequestInit) => {
			const answer = await engine(input, init);
			if (String(init?.body).includes('"n_predict":0')) await gate;
			return answer;
		}) as typeof globalThis.fetch;
		rpcIo.outputLines = [];
		const before = settledCount();
		toolCallPlan = { name: "bash", args: JSON.stringify({ command: "sleep 0.5" }) };
		send({ id: "p10", type: "prompt", message: "a task" });
		await waitResponse("p10");
		send({ id: "cp2", type: "compact", atNextPause: true });
		await vi.waitFor(() => expect(states()).toEqual(["compaction_start", "compaction_reading"]), { timeout: 10000 });
		const asked = posts().length;
		send({ id: "sm", type: "set_steering_mode", mode: "all" });
		await waitResponse("sm");
		send({ id: "st1", type: "steer", message: "one more thing" });
		await waitResponse("st1");
		await new Promise((resolve) => setTimeout(resolve, 300));
		expect(posts()).toHaveLength(asked);
		release();
		await waitSettledSince(before);
		expect(states()).toEqual(["compaction_start", "compaction_reading", "compaction_end"]);
		expect(posts()).toHaveLength(asked + 1);
		expect(JSON.stringify(posts().at(-1)!.body!.messages)).toContain("one more thing");
	});

	it("snapshot_changes lists a step's files with diffs; undo_file puts one back and deletes a creation", async () => {
		if (!undoGitAvailable()) return;
		const { chatPath } = await makeHost({ withTools: true });
		const projectDir = join(tempDir, "project");
		writeFileSync(join(projectDir, "a.txt"), "before\n");
		send({
			id: "ns1",
			type: "new_session",
			sessionId: "chat-1",
			cwd: projectDir,
			sessionPath: chatPath,
			pcId: "pc-1",
		});
		expect((await waitResponse("ns1")).success).toBe(true);
		send({ id: "se1", type: "set_engine", baseUrl: "http://engine.test", conversationId: "chat-1" });
		await waitResponse("se1");
		const at = await toolTurn("p1", "change", "bash", { command: "printf changed > a.txt; printf new > b.txt" });

		send({ id: "sc1", type: "snapshot_changes", at, step: 0 });
		const changesRes = await waitResponse("sc1");
		expect(changesRes.success, JSON.stringify(changesRes)).toBe(true);
		const changes = changesRes.data.changes as ParsedLine[];
		const byPath = new Map(changes.map((c) => [c.path as string, c]));
		expect([...byPath.keys()].sort()).toEqual([join(projectDir, "a.txt"), join(projectDir, "b.txt")].sort());
		expect(byPath.get(join(projectDir, "a.txt"))!.kind).toBe("modified");
		expect(String(byPath.get(join(projectDir, "a.txt"))!.diff)).toContain("-before");
		expect(String(byPath.get(join(projectDir, "a.txt"))!.diff)).toContain("+changed");
		expect(byPath.get(join(projectDir, "b.txt"))!.kind).toBe("added");

		send({ id: "uf1", type: "undo_file", at, step: 0, path: join(projectDir, "a.txt") });
		expect((await waitResponse("uf1")).success).toBe(true);
		expect(readFileSync(join(projectDir, "a.txt"), "utf8")).toBe("before\n");
		send({ id: "uf2", type: "undo_file", at, step: 0, path: join(projectDir, "b.txt") });
		expect((await waitResponse("uf2")).success).toBe(true);
		expect(existsSync(join(projectDir, "b.txt"))).toBe(false);

		// An oversized file is never touched by undo.
		writeFileSync(join(projectDir, "big.bin"), Buffer.alloc(3 * 1024 * 1024, 5));
		const at2 = await toolTurn("p2", "again", "bash", { command: "true" });
		send({ id: "uf3", type: "undo_file", at: at2, step: 0, path: join(projectDir, "big.bin") });
		const bigRes = await waitResponse("uf3");
		expect(bigRes.success).toBe(false);
		expect(existsSync(join(projectDir, "big.bin"))).toBe(true);
	});

	it("snapshot_changes/undo_file by toolCallId isolate parallel calls that end in opposite order", async () => {
		if (!undoGitAvailable()) return;
		const { chatPath } = await makeHost({ withTools: true });
		const projectDir = join(tempDir, "project");
		writeFileSync(join(projectDir, "a.txt"), "beforeA\n");
		writeFileSync(join(projectDir, "b.txt"), "beforeB\n");
		send({
			id: "ns1",
			type: "new_session",
			sessionId: "chat-1",
			cwd: projectDir,
			sessionPath: chatPath,
			pcId: "pc-1",
		});
		expect((await waitResponse("ns1")).success).toBe(true);
		send({ id: "se1", type: "set_engine", baseUrl: "http://engine.test", conversationId: "chat-1" });
		await waitResponse("se1");
		// Two parallel calls in one message: call_1 starts first but sleeps, so call_2 ends first.
		pairToolCallPlan = [
			{ id: "call_1", name: "bash", args: JSON.stringify({ command: "sleep 0.4; printf changedA > a.txt" }) },
			{ id: "call_2", name: "bash", args: JSON.stringify({ command: "printf changedB > b.txt" }) },
		];
		await promptAndSettle("p1", "change both");
		expect(readFileSync(join(projectDir, "a.txt"), "utf8")).toBe("changedA");
		expect(readFileSync(join(projectDir, "b.txt"), "utf8")).toBe("changedB");
		const ents = await entries();
		const at = ents.filter((e) => e.type === "message" && e.message.role === "user").at(-1)!.id as string;
		const snaps = ents.filter((e) => e.customType === "runmyai-snapshot");
		const afterIndex = (callId: string) =>
			snaps.findIndex((s) => s.data.kind === "after" && s.data.toolCallId === callId);
		expect(afterIndex("call_1")).toBeGreaterThanOrEqual(0);
		expect(afterIndex("call_2")).toBeGreaterThanOrEqual(0);
		// The second call ends first (call_1 sleeps before writing).
		expect(afterIndex("call_2")).toBeLessThan(afterIndex("call_1"));

		send({ id: "sc1", type: "snapshot_changes", at, toolCallId: "call_1" });
		const res1 = await waitResponse("sc1");
		expect(res1.success, JSON.stringify(res1)).toBe(true);
		expect((res1.data.changes as ParsedLine[]).map((c) => c.path)).toEqual([join(projectDir, "a.txt")]);
		send({ id: "sc2", type: "snapshot_changes", at, toolCallId: "call_2" });
		const res2 = await waitResponse("sc2");
		expect((res2.data.changes as ParsedLine[]).map((c) => c.path)).toEqual([join(projectDir, "b.txt")]);

		// Undoing through the wrong call must not touch the other call's file.
		send({ id: "uf0", type: "undo_file", at, toolCallId: "call_2", path: join(projectDir, "a.txt") });
		expect((await waitResponse("uf0")).success).toBe(false);
		expect(readFileSync(join(projectDir, "a.txt"), "utf8")).toBe("changedA");

		send({ id: "uf2", type: "undo_file", at, toolCallId: "call_2", path: join(projectDir, "b.txt") });
		expect((await waitResponse("uf2")).success).toBe(true);
		expect(readFileSync(join(projectDir, "b.txt"), "utf8")).toBe("beforeB\n");
		expect(readFileSync(join(projectDir, "a.txt"), "utf8")).toBe("changedA");
		send({ id: "uf1", type: "undo_file", at, toolCallId: "call_1", path: join(projectDir, "a.txt") });
		expect((await waitResponse("uf1")).success).toBe(true);
		expect(readFileSync(join(projectDir, "a.txt"), "utf8")).toBe("beforeA\n");
	});

	it("context_usage sums its segments to the exact templated total, earlier row only after compaction", async () => {
		// Keep almost nothing recent, so the tiny fixture session can compact at all.
		mkdirSync(join(tempDir, "harness", "agent"), { recursive: true });
		writeFileSync(
			join(tempDir, "harness", "agent", "settings.json"),
			JSON.stringify({ compaction: { keepRecentTokens: 10 } }),
		);
		const { chatPath } = await makeHost({ withTools: true });
		const projectDir = join(tempDir, "project");
		writeFileSync(join(projectDir, "a.txt"), "before\n");
		send({
			id: "ns1",
			type: "new_session",
			sessionId: "chat-1",
			cwd: projectDir,
			sessionPath: chatPath,
			pcId: "pc-1",
		});
		expect((await waitResponse("ns1")).success).toBe(true);
		send({ id: "se1", type: "set_engine", baseUrl: "http://engine.test", conversationId: "chat-1" });
		await waitResponse("se1");
		await toolTurn("p1", "change", "bash", { command: "printf changed > a.txt" });

		// The fake engine tokenizes at 4 chars/token and templates to a 4000-char prompt: exact total 1000.
		applyTemplatePrompt = "x".repeat(4000);
		send({ id: "cu1", type: "context_usage" });
		const res1 = await waitResponse("cu1");
		expect(res1.success, JSON.stringify(res1)).toBe(true);
		const d1 = res1.data as Record<string, any>;
		expect(d1.tokens).toBe(1000);
		expect(d1.exact).toBe(true);
		expect(d1.rows.earlier ?? null).toBeNull();
		expect(d1.rows.chat).toBeGreaterThan(0);
		expect(d1.rows.files).toBeGreaterThan(0);
		expect(d1.rows.instructions + d1.rows.chat + d1.rows.files).toBe(1000);

		send({ id: "cmp1", type: "compact" });
		const compactRes = await waitResponse("cmp1");
		expect(compactRes.success, JSON.stringify(compactRes)).toBe(true);

		send({ id: "cu2", type: "context_usage" });
		const res2 = await waitResponse("cu2");
		expect(res2.success, JSON.stringify(res2)).toBe(true);
		const d2 = res2.data as Record<string, any>;
		expect(d2.rows.earlier).toBeGreaterThan(0);
		expect(d2.rows.instructions + d2.rows.earlier + d2.rows.chat + d2.rows.files).toBe(d2.tokens);

		// A templated total smaller than the counted segments (assembly divergence) falls
		// back to the segment sum — rows still sum to the total, never clamped.
		applyTemplatePrompt = "x".repeat(40);
		send({ id: "cu3", type: "context_usage" });
		const res3 = await waitResponse("cu3");
		expect(res3.success, JSON.stringify(res3)).toBe(true);
		const d3 = res3.data as Record<string, any>;
		expect(d3.exact).toBe(false);
		expect(d3.rows.instructions + d3.rows.earlier + d3.rows.chat + d3.rows.files).toBe(d3.tokens);
		expect(d3.tokens).toBeGreaterThan(10);
	});

	it("undo_file is refused while a reply is in progress", async () => {
		if (!undoGitAvailable()) return;
		const { chatPath } = await makeHost({ withTools: true });
		const projectDir = join(tempDir, "project");
		writeFileSync(join(projectDir, "a.txt"), "before\n");
		send({
			id: "ns1",
			type: "new_session",
			sessionId: "chat-1",
			cwd: projectDir,
			sessionPath: chatPath,
			pcId: "pc-1",
		});
		expect((await waitResponse("ns1")).success).toBe(true);
		send({ id: "se1", type: "set_engine", baseUrl: "http://engine.test", conversationId: "chat-1" });
		await waitResponse("se1");
		const at = await toolTurn("p1", "change", "bash", { command: "printf changed > a.txt" });

		let release!: () => void;
		hold = new Promise<void>((resolve) => {
			release = resolve;
		});
		const before = settledCount();
		send({ id: "p2", type: "prompt", message: "slow" });
		await waitResponse("p2");
		await vi.waitFor(() => expect(captured.some((r) => r.method === "POST")).toBe(true), {
			timeout: 10000,
			interval: 25,
		});
		send({ id: "uf1", type: "undo_file", at, step: 0, path: join(projectDir, "a.txt") });
		const res = await waitResponse("uf1");
		expect(res.success).toBe(false);
		expect(res.error).toContain("A reply is in progress");
		release();
		hold = null;
		await waitSettledSince(before);
	});

	it("a chat opened after the chats folder moved: going back still puts its files back", async () => {
		if (!undoGitAvailable()) return;
		await makeHost({ withTools: true });
		const from = join(tempDir, "chats", "Chat", "chat-m");
		mkdirSync(join(from, "files"), { recursive: true });
		writeFileSync(join(from, "files", "a.txt"), "v1\n");
		send({
			id: "ns1",
			type: "new_session",
			sessionId: "chat-m",
			cwd: join(from, "files"),
			sessionPath: join(from, "chat.jsonl"),
			pcId: "pc-1",
		});
		expect((await waitResponse("ns1")).success).toBe(true);
		send({ id: "se1", type: "set_engine", baseUrl: "http://engine.test", conversationId: "chat-m" });
		await waitResponse("se1");
		const at1 = await toolTurn("p1", "one", "bash", { command: "printf v2 > a.txt" });
		send({ id: "ns2", type: "new_session" });
		expect((await waitResponse("ns2")).success).toBe(true);

		const to = join(tempDir, "elsewhere", "Chat", "chat-m");
		mkdirSync(join(tempDir, "elsewhere", "Chat"), { recursive: true });
		renameSync(from, to);
		send({ id: "os1", type: "open_session", path: join(to, "chat.jsonl"), cwd: join(to, "files") });
		const opened = await waitResponse("os1");
		expect(opened.success, JSON.stringify(opened)).toBe(true);
		send({ id: "fc1", type: "files_changed_since", at: at1 });
		expect((await waitResponse("fc1")).data.changed).toBe(true);
		send({ id: "rt1", type: "restore_to", at: at1, phase: "before-turn" });
		const restored = await waitResponse("rt1");
		expect(restored.success, JSON.stringify(restored)).toBe(true);
		expect(readFileSync(join(to, "files", "a.txt"), "utf8")).toBe("v1\n");
		expect(existsSync(from)).toBe(false);
	});

	it("going back two turns restores only this chat's changes; the user's own edit stays", async () => {
		if (!undoGitAvailable()) return;
		const { chatPath } = await makeHost({ withTools: true });
		const projectDir = join(tempDir, "project");
		writeFileSync(join(projectDir, "a.txt"), "v1\n");
		writeFileSync(join(projectDir, "c.txt"), "c1\n");
		send({
			id: "ns1",
			type: "new_session",
			sessionId: "chat-1",
			cwd: projectDir,
			sessionPath: chatPath,
			pcId: "pc-1",
		});
		expect((await waitResponse("ns1")).success).toBe(true);
		send({ id: "se1", type: "set_engine", baseUrl: "http://engine.test", conversationId: "chat-1" });
		await waitResponse("se1");
		const at1 = await toolTurn("p1", "one", "bash", { command: "printf v2 > a.txt" });
		await toolTurn("p2", "two", "bash", { command: "printf v3 > a.txt" });
		writeFileSync(join(projectDir, "c.txt"), "c-user\n");

		send({ id: "fc1", type: "files_changed_since", at: at1 });
		expect((await waitResponse("fc1")).data.changed).toBe(true);

		send({ id: "rt1", type: "restore_to", at: at1, phase: "before-turn" });
		expect((await waitResponse("rt1")).success).toBe(true);
		expect(readFileSync(join(projectDir, "a.txt"), "utf8")).toBe("v1\n");
		expect(readFileSync(join(projectDir, "c.txt"), "utf8")).toBe("c-user\n");
	});

	it("flipping restores the after-turn state and keeps the user's own edit in the newer version", async () => {
		if (!undoGitAvailable()) return;
		const { chatPath } = await makeHost({ withTools: true });
		const projectDir = join(tempDir, "project");
		writeFileSync(join(projectDir, "a.txt"), "v1\n");
		send({
			id: "ns1",
			type: "new_session",
			sessionId: "chat-1",
			cwd: projectDir,
			sessionPath: chatPath,
			pcId: "pc-1",
		});
		expect((await waitResponse("ns1")).success).toBe(true);
		send({ id: "se1", type: "set_engine", baseUrl: "http://engine.test", conversationId: "chat-1" });
		await waitResponse("se1");
		const at = await toolTurn("p1", "change", "bash", { command: "printf v2 > a.txt" });

		writeFileSync(join(projectDir, "a.txt"), "v2+user\n");
		send({ id: "rt1", type: "restore_to", at, phase: "after-turn" });
		expect((await waitResponse("rt1")).success).toBe(true);
		expect(readFileSync(join(projectDir, "a.txt"), "utf8")).toBe("v2");

		// Flip back: the pre-flip snapshot kept the user's edit with this version.
		send({ id: "rt2", type: "restore_to", at, phase: "after-turn" });
		expect((await waitResponse("rt2")).success).toBe(true);
		expect(readFileSync(join(projectDir, "a.txt"), "utf8")).toBe("v2+user\n");
	});

	it("going back keeps a notes file the user created between turns (mine-only restore)", async () => {
		if (!undoGitAvailable()) return;
		const { chatPath } = await makeHost({ withTools: true });
		const projectDir = join(tempDir, "project");
		writeFileSync(join(projectDir, "a.txt"), "v1\n");
		send({
			id: "ns1",
			type: "new_session",
			sessionId: "chat-1",
			cwd: projectDir,
			sessionPath: chatPath,
			pcId: "pc-1",
		});
		expect((await waitResponse("ns1")).success).toBe(true);
		send({ id: "se1", type: "set_engine", baseUrl: "http://engine.test", conversationId: "chat-1" });
		await waitResponse("se1");
		const at1 = await toolTurn("p1", "one", "bash", { command: "printf v2 > a.txt; printf made > made.txt" });
		// The user's own files appear between turns (captured by the next
		// whole-folder snapshot, but never changed by this chat's steps).
		writeFileSync(join(projectDir, "notes.md"), "user notes\n");
		await toolTurn("p2", "two", "bash", { command: "printf v3 > a.txt" });

		send({ id: "rt1", type: "restore_to", at: at1, phase: "before-turn" });
		expect((await waitResponse("rt1")).success).toBe(true);
		expect(readFileSync(join(projectDir, "a.txt"), "utf8")).toBe("v1\n");
		expect(readFileSync(join(projectDir, "notes.md"), "utf8")).toBe("user notes\n");
		// The chat's own creation from turn one is deleted.
		expect(existsSync(join(projectDir, "made.txt"))).toBe(false);
	});

	it("going back never deletes a file that was oversized (excluded) at the target turn", async () => {
		if (!undoGitAvailable()) return;
		const { chatPath } = await makeHost({ withTools: true });
		const projectDir = join(tempDir, "project");
		const big = join(projectDir, "big.bin");
		writeFileSync(big, Buffer.alloc(3 * 1024 * 1024, 1));
		send({
			id: "ns1",
			type: "new_session",
			sessionId: "chat-1",
			cwd: projectDir,
			sessionPath: chatPath,
			pcId: "pc-1",
		});
		expect((await waitResponse("ns1")).success).toBe(true);
		send({ id: "se1", type: "set_engine", baseUrl: "http://engine.test", conversationId: "chat-1" });
		await waitResponse("se1");
		const at1 = await toolTurn("p1", "look", "bash", { command: "true" });

		// The user shrinks their own file; a skip-pattern change regenerates the
		// snapshot excludes, so the next snapshot finally includes it.
		writeFileSync(big, "small-now\n");
		send({ id: "ss1", type: "set_chat_settings", undoSkipPatterns: ["nothing-here/"] });
		expect((await waitResponse("ss1")).success).toBe(true);
		await toolTurn("p2", "again", "bash", { command: "true" });

		send({ id: "rt1", type: "restore_to", at: at1, phase: "before-turn" });
		expect((await waitResponse("rt1")).success).toBe(true);
		expect(readFileSync(big, "utf8")).toBe("small-now\n");
	});

	/** A chat in the project folder, with files there from before it; answers how a turn runs one command there. */
	async function projectChat(before: string) {
		const { chatPath } = await makeHost({ withTools: true });
		const dir = join(tempDir, "project");
		spawnSync("sh", ["-c", before], { cwd: dir });
		const open = { sessionId: "chat-1", cwd: dir, sessionPath: chatPath, pcId: "pc-1" };
		send({ id: "ns1", type: "new_session", ...open });
		expect((await waitResponse("ns1")).success).toBe(true);
		send({ id: "se1", type: "set_engine", baseUrl: "http://engine.test", conversationId: "chat-1" });
		await waitResponse("se1");
		const tree = () =>
			spawnSync("find", [".", "-mindepth", "1"], { cwd: dir, encoding: "utf8" }).stdout.split("\n").sort();
		const run = (id: string, command: string) => toolTurn(id, id, "bash", { command });
		const back = async (at: string): Promise<string[]> => {
			send({ id: `fc-${at}`, type: "files_changed_since", at });
			expect((await waitResponse(`fc-${at}`)).data.changed).toBe(true);
			send({ id: `rt-${at}`, type: "restore_to", at, phase: "before-turn" });
			const res = await waitResponse(`rt-${at}`);
			expect(res.success, JSON.stringify(res)).toBe(true);
			return res.data.left;
		};
		return { dir, tree, run, back };
	}

	it.each(["true", "git init -q", "git init -q && git add -A && git -c user.name=a -c user.email=a@b.c commit -qm x"])(
		"going back leaves the folder as it was: made folders, installs and nested projects go (%s)",
		async (git) => {
			if (!undoGitAvailable()) return;
			const chat = await projectChat(
				"mkdir -p mine/empty node_modules/old lib && echo x > node_modules/old/i.js && echo 1 > lib/a.txt",
			);
			const was = chat.tree();
			const at = await chat.run(
				"p1",
				`mkdir -p app/src/deep app/docs lib/more mine/app && echo a > app/src/a.ts && echo b > mine/app/b.ts && cd app && printf 'node_modules\\n' > .gitignore && ${git}`,
			);
			await chat.run(
				"p2",
				"mkdir -p app/node_modules/z app/build app/.venv && echo z > app/node_modules/z/i.js && echo o > app/build/o",
			);
			await chat.run(
				"p3",
				"echo c > app/src/c.ts && mkdir -p node_modules/extra && echo e > node_modules/extra/i.js",
			);
			expect(await chat.back(at)).toEqual([]);
			// (a node_modules from before stays as it is, with what was added to it)
			expect(chat.tree()).toEqual([...was, "./node_modules/extra", "./node_modules/extra/i.js"].sort());
		},
	);

	it("going back never deletes what could be the user's, and says what of the AI's stays", async () => {
		if (!undoGitAvailable()) return;
		const chat = await projectChat("printf 'dist\\n.env\\n' > .gitignore && mkdir later");
		const at = await chat.run(
			"p1",
			"mkdir -p app/dist app/build app/src && echo o > app/dist/o.js && echo K=1 > app/.env && echo a > app/src/a.ts && echo b > app/src/b.ts && echo m > app/build/m && head -c 6000000 /dev/zero > app/big.bin",
		);
		// The user since: a build folder worked in, a file edited, a folder and an install of their own.
		const soon = new Date(Date.now() + 60_000);
		writeFileSync(join(chat.dir, "app/build/m"), "mine\n");
		utimesSync(join(chat.dir, "app/build/m"), soon, soon);
		writeFileSync(join(chat.dir, "app/src/b.ts"), "mine\n");
		mkdirSync(join(chat.dir, "own/node_modules/q"), { recursive: true });
		await chat.run("p2", "echo c > app/src/c.ts");
		expect((await chat.back(at)).sort()).toEqual([
			"app/.env",
			"app/big.bin",
			"app/build",
			"app/dist",
			"app/src/b.ts",
		]);
		expect(readFileSync(join(chat.dir, "app/src/b.ts"), "utf8")).toBe("mine\n");
		expect(existsSync(join(chat.dir, "app/src/a.ts"))).toBe(false);
		for (const kept of ["later", "own/node_modules/q", "app/build/m", "app/dist/o.js"]) {
			expect(existsSync(join(chat.dir, kept)), kept).toBe(true);
		}
	});

	it("restore_to refuses instead of half-restoring when one folder's snapshot is gone", async () => {
		if (!undoGitAvailable()) return;
		const { chatPath } = await makeHost({ withTools: true });
		const projectDir = join(tempDir, "project");
		const extraDir = join(tempDir, "extra");
		mkdirSync(extraDir, { recursive: true });
		writeFileSync(join(projectDir, "a.txt"), "a0\n");
		writeFileSync(join(extraDir, "b.txt"), "b0\n");
		send({
			id: "ns1",
			type: "new_session",
			sessionId: "chat-1",
			cwd: projectDir,
			sessionPath: chatPath,
			pcId: "pc-1",
		});
		expect((await waitResponse("ns1")).success).toBe(true);
		send({
			id: "mc1",
			type: "set_chat_meta",
			patch: { kind: "code", mainFolder: projectDir, extraFolders: [extraDir] },
		});
		expect((await waitResponse("mc1")).success).toBe(true);
		send({ id: "se1", type: "set_engine", baseUrl: "http://engine.test", conversationId: "chat-1" });
		await waitResponse("se1");
		const at = await toolTurn("p1", "both", "bash", {
			command: `printf a1 > '${join(projectDir, "a.txt")}'; printf b1 > '${join(extraDir, "b.txt")}'`,
		});
		expect(readFileSync(join(extraDir, "b.txt"), "utf8")).toBe("b1");
		// The extra folder's snapshot store vanishes (pruned away).
		expect(existsSync(join(tempDir, "undo", "chat-1", snapshotRepoName(extraDir)))).toBe(true);
		rmSync(join(tempDir, "undo", "chat-1", snapshotRepoName(extraDir)), { recursive: true, force: true });

		send({ id: "rt1", type: "restore_to", at, phase: "before-turn" });
		const rt = await waitResponse("rt1");
		expect(rt.success).toBe(false);
		// Nothing was half-restored.
		expect(readFileSync(join(projectDir, "a.txt"), "utf8")).toBe("a1");
	});

	it("files_changed_since stays false after a read-only turn", async () => {
		if (!undoGitAvailable()) return;
		const { chatPath } = await makeHost({ withTools: true });
		const projectDir = join(tempDir, "project");
		writeFileSync(join(projectDir, "a.txt"), "v1\n");
		send({
			id: "ns1",
			type: "new_session",
			sessionId: "chat-1",
			cwd: projectDir,
			sessionPath: chatPath,
			pcId: "pc-1",
		});
		expect((await waitResponse("ns1")).success).toBe(true);
		send({ id: "se1", type: "set_engine", baseUrl: "http://engine.test", conversationId: "chat-1" });
		await waitResponse("se1");
		const at1 = await toolTurn("p1", "change", "bash", { command: "printf v2 > a.txt" });
		// A later turn that changes nothing on disk.
		const at2 = await toolTurn("p2", "look", "bash", { command: "true" });
		send({ id: "fc1", type: "files_changed_since", at: at2 });
		expect((await waitResponse("fc1")).data.changed).toBe(false);
		// Going back to before the first turn drops its change too.
		send({ id: "fc2", type: "files_changed_since", at: at1 });
		expect((await waitResponse("fc2")).data.changed).toBe(true);
	});
	it("restore_to a turn with no snapshot of its own is refused, not a silent success", async () => {
		if (!undoGitAvailable()) return;
		const { chatPath } = await makeHost({ withTools: true });
		const projectDir = join(tempDir, "project");
		writeFileSync(join(projectDir, "a.txt"), "v1\n");
		send({
			id: "ns1",
			type: "new_session",
			sessionId: "chat-1",
			cwd: projectDir,
			sessionPath: chatPath,
			pcId: "pc-1",
		});
		expect((await waitResponse("ns1")).success).toBe(true);
		send({ id: "se1", type: "set_engine", baseUrl: "http://engine.test", conversationId: "chat-1" });
		await waitResponse("se1");
		await promptAndSettle("p1", "just chat, no tools");
		const ents = await entries();
		const userEntry = ents.find((e) => e.type === "message" && e.message.role === "user")!;
		send({ id: "rt1", type: "restore_to", at: userEntry.id, phase: "before-turn" });
		expect((await waitResponse("rt1")).success).toBe(false);
	});

	it("parallel tool calls keep their own steps whichever ends first", async () => {
		if (!undoGitAvailable()) return;
		const { chatPath } = await makeHost({ withTools: true });
		const projectDir = join(tempDir, "project");
		writeFileSync(join(projectDir, "seed.txt"), "seed\n");
		send({
			id: "ns1",
			type: "new_session",
			sessionId: "chat-1",
			cwd: projectDir,
			sessionPath: chatPath,
			pcId: "pc-1",
		});
		expect((await waitResponse("ns1")).success).toBe(true);
		send({ id: "se1", type: "set_engine", baseUrl: "http://engine.test", conversationId: "chat-1" });
		await waitResponse("se1");
		toolCallPlans = [
			{ name: "bash", args: JSON.stringify({ command: "sleep 0.5; printf slow > slow.txt" }) },
			{ name: "bash", args: JSON.stringify({ command: "printf fast > fast.txt" }) },
		];
		const before = settledCount();
		send({ id: "p1", type: "prompt", message: "both" });
		await waitResponse("p1");
		await waitSettledSince(before);
		expect(readFileSync(join(projectDir, "slow.txt"), "utf8")).toBe("slow");
		expect(readFileSync(join(projectDir, "fast.txt"), "utf8")).toBe("fast");

		// Step 0 is the slow (first-listed) call even though it ended last:
		// undoing it removes only its file.
		const ents = await entries();
		const userEntry = ents.find((e) => e.type === "message" && e.message.role === "user")!;
		send({ id: "uf1", type: "undo_file", at: userEntry.id, step: 0, path: join(projectDir, "slow.txt") });
		expect((await waitResponse("uf1")).success).toBe(true);
		expect(existsSync(join(projectDir, "slow.txt"))).toBe(false);
		expect(readFileSync(join(projectDir, "fast.txt"), "utf8")).toBe("fast");
	});

	it("reports an outside change once, again for a new change, folded with the undo line", async () => {
		if (!undoGitAvailable()) return;
		const { chatPath } = await makeHost({ withExtensions: true, withTools: true });
		const projectDir = join(tempDir, "project");
		const aPath = join(projectDir, "a.txt");
		const bPath = join(projectDir, "b.txt");
		writeFileSync(aPath, "a1\n");
		writeFileSync(bPath, "b1\n");
		send({
			id: "ns1",
			type: "new_session",
			sessionId: "chat-1",
			cwd: projectDir,
			sessionPath: chatPath,
			pcId: "pc-1",
		});
		expect((await waitResponse("ns1")).success).toBe(true);
		send({ id: "mc1", type: "set_chat_meta", patch: { kind: "code", mainFolder: projectDir } });
		expect((await waitResponse("mc1")).success).toBe(true);
		send({ id: "se1", type: "set_engine", baseUrl: "http://engine.test", conversationId: "chat-1" });
		await waitResponse("se1");
		const at1 = await toolTurn("p1", "change b", "bash", { command: "printf b2 > b.txt" });
		await toolTurn("p2", "read a", "read", { path: "a.txt" });

		const lineIn = (messages: ParsedLine[], needle: string) =>
			messages.some(
				(m) => String(m.content ?? "").includes(needle) || JSON.stringify(m.content ?? "").includes(needle),
			);

		writeFileSync(aPath, "a2-external\n");
		await promptAndSettle("p3", "again");
		let posts = sentMessages();
		expect(lineIn(posts.at(-1)!, "Changed outside this chat since you last saw them:")).toBe(true);
		// (what changed, not only where)
		expect(JSON.stringify(posts.at(-1))).toContain(
			JSON.stringify("a.txt (1 line added, 1 removed)\n```diff\n@@ -1 +1 @@\n-a1\n+a2-external\n```").slice(1, -1),
		);

		await promptAndSettle("p4", "third");
		posts = sentMessages();
		// No new report: the one of the turn before stays where it was.
		expect(
			posts.at(-1)!.filter((m) => JSON.stringify(m.content ?? "").includes("Changed outside this chat")),
		).toHaveLength(1);

		writeFileSync(aPath, "a3-external\n");
		send({ id: "uf1", type: "undo_file", at: at1, step: 0, path: bPath });
		expect((await waitResponse("uf1")).success).toBe(true);
		expect(readFileSync(bPath, "utf8")).toBe("b1\n");

		await promptAndSettle("p5", "fifth");
		posts = sentMessages();
		const folded = posts
			.at(-1)!
			.filter(
				(m) =>
					JSON.stringify(m).includes("The user undid some file changes (") &&
					JSON.stringify(m).includes("Changed outside this chat since you last saw them:"),
			);
		expect(folded).toHaveLength(1);
		// (from the version it was told of, not from the older copy)
		expect(JSON.stringify(folded[0])).toContain("-a2-external\\n+a3-external");

		await promptAndSettle("p6", "sixth");
		posts = sentMessages();
		// Nothing new is reported: the two earlier reports stay where they were.
		expect(
			posts.at(-1)!.filter((m) => JSON.stringify(m.content ?? "").includes("The user undid some file changes")),
		).toHaveLength(1);
		expect(
			posts.at(-1)!.filter((m) => JSON.stringify(m.content ?? "").includes("Changed outside this chat")),
		).toHaveLength(2);
	});

	it("a file the model only read is known as it was then: a change is told with what changed, a file just read is no news", async () => {
		if (!undoGitAvailable()) return;
		const { chatPath } = await makeHost({ withExtensions: true, withTools: true });
		const projectDir = join(tempDir, "project");
		const aPath = join(projectDir, "a.txt");
		writeFileSync(aPath, "apple\nbanana\n");
		send({
			id: "ns1",
			type: "new_session",
			sessionId: "chat-1",
			cwd: projectDir,
			sessionPath: chatPath,
			pcId: "pc-1",
		});
		expect((await waitResponse("ns1")).success).toBe(true);
		send({ id: "mc1", type: "set_chat_meta", patch: { kind: "code", mainFolder: projectDir } });
		await waitResponse("mc1");
		send({ id: "se1", type: "set_engine", baseUrl: "http://engine.test", conversationId: "chat-1" });
		await waitResponse("se1");
		const notes = () =>
			(JSON.stringify(sentMessages().at(-1)).match(/Changed outside this chat[^"]*/g) ?? []) as string[];
		await toolTurn("p1", "read a", "read", { path: "a.txt" });
		writeFileSync(aPath, "apple\nmango\n");
		await promptAndSettle("p2", "what changed?");
		expect(notes()).toHaveLength(1);
		expect(notes()[0]).toContain("-banana\\n+mango");
		// Changed again, and the first step of the turn reads it: told once, with the turn's first request.
		writeFileSync(aPath, "apple\nmelon\n");
		await toolTurn("p3", "read it again", "read", { path: "a.txt" });
		expect(notes()).toHaveLength(2);
		expect(notes()[1]).toContain("-mango\\n+melon");
		// The model's own command changes it, and removes it: no news.
		await toolTurn("p4", "change it", "bash", { command: "echo pear > a.txt" });
		await toolTurn("p5", "remove it", "bash", { command: "rm a.txt" });
		await promptAndSettle("p6", "and now?");
		expect(notes()).toHaveLength(2);
	});

	it("what the app tells the model during a task, and after the chat is opened again, stays where it was told", async () => {
		if (!undoGitAvailable()) return;
		const { chatPath } = await makeHost({ withExtensions: true, withTools: true });
		const projectDir = join(tempDir, "project");
		const [aPath, bPath] = [join(projectDir, "a.txt"), join(projectDir, "b.txt")];
		writeFileSync(aPath, "a1\n");
		writeFileSync(bPath, "b1\n");
		writeFileSync(join(projectDir, "AGENTS.md"), "# Notes\nUse tabs.\n");
		const skill = join(tempDir, "skills", "bake-bread");
		mkdirSync(skill, { recursive: true });
		writeFileSync(join(skill, "SKILL.md"), "---\nname: bake-bread\ndescription: Use for bread.\n---\n\nKnead it.\n");
		send({
			id: "ns1",
			type: "new_session",
			sessionId: "chat-1",
			cwd: projectDir,
			sessionPath: chatPath,
			pcId: "pc-1",
		});
		expect((await waitResponse("ns1")).success).toBe(true);
		send({ id: "mc1", type: "set_chat_meta", patch: { kind: "code", mainFolder: projectDir } });
		await waitResponse("mc1");
		send({ id: "se1", type: "set_engine", baseUrl: "http://engine.test", conversationId: "chat-1" });
		await waitResponse("se1");
		await toolTurn("p1", "make c", "bash", { command: "printf c > c.txt" });
		await toolTurn("p2", "read a", "read", { path: "a.txt" });
		await toolTurn("p3", "read b", "read", { path: "b.txt" });
		await toolTurn("p4", "open the skill", "ability", { name: "bake-bread" });

		// Each of these is told with the first request of a turn that goes on for another step.
		const engine = globalThis.fetch;
		let during: (() => void) | undefined;
		globalThis.fetch = (async (input: string | URL | Request, init?: RequestInit) => {
			const answer = await engine(input, init);
			if (String(input).includes("/chat/completions")) {
				during?.();
				during = undefined;
			}
			return answer;
		}) as typeof globalThis.fetch;
		writeFileSync(aPath, "a2\n");
		await toolTurn("q1", "outside change before", "read", { path: "b.txt" });
		// (changed while the step runs: told after the step's result)
		during = () => {
			writeFileSync(bPath, "b2\n");
			toolCallPlan ??= { name: "read", args: JSON.stringify({ path: "a.txt" }) };
		};
		await toolTurn("q2", "outside change during", "read", { path: "a.txt" });
		send({ id: "cs1", type: "set_chat_settings", sessionId: "chat-1", skillsDisabled: ["bake-bread"] });
		await waitResponse("cs1");
		await toolTurn("q3", "skill off", "read", { path: "a.txt" });
		writeFileSync(join(tempDir, "instructions.md"), "Always be brief.");
		await toolTurn("q4", "instructions", "read", { path: "a.txt" });
		// News of a finished job starts a reply of its own, with a change of the notes and a file in the same request.
		writeFileSync(join(projectDir, "AGENTS.md"), "# Notes\nUse spaces.\n");
		writeFileSync(aPath, "a3\n");
		toolCallPlan = { name: "read", args: JSON.stringify({ path: "b.txt" }) };
		let before = settledCount();
		await host!.session.sendCustomMessage(
			{
				customType: "runmyai-job-notice",
				content: "[App note] The job ended.",
				display: false,
				details: { noticeIds: [], wake: true },
			},
			{ triggerTurn: true },
		);
		await waitSettledSince(before);
		// A finished password pick (question and answer) stays too.
		before = settledCount();
		await host!.session.sendCustomMessage(
			{
				customType: "runmyai-secret-pick",
				content: "[App note] Which one?",
				display: false,
				details: { pickId: "k1" },
			},
			{ triggerTurn: true },
		);
		await waitSettledSince(before);
		host!.session.sessionManager.appendCustomEntry("runmyai-secret-pick-done", { pickId: "k1", answered: true });
		await promptAndSettle("q5", "after the pick");

		const told = JSON.stringify(sentMessages().at(-1));
		for (const text of [
			"-a1\\\\n+a2",
			"-b1\\\\n+b2",
			"-a2\\\\n+a3",
			"was turned off",
			"Always be brief.",
			"Use spaces.",
			"Which one?",
		]) {
			expect(told.split(JSON.parse(`"${text}"`)).length - 1, text).toBe(1);
		}

		// The app closed and opened again: the chat is sent as it was.
		await host!.dispose();
		rpcIo.outputLines = [];
		rpcIo.lineHandler = undefined;
		await makeHost({ withExtensions: true, withTools: true });
		send({ id: "op2", type: "open_session", path: chatPath, cwd: projectDir });
		expect((await waitResponse("op2")).success).toBe(true);
		send({ id: "cs2", type: "set_chat_settings", sessionId: "chat-1", skillsDisabled: ["bake-bread"] });
		await waitResponse("cs2");
		send({ id: "se2", type: "set_engine", baseUrl: "http://engine.test", conversationId: "chat-1" });
		await waitResponse("se2");
		await promptAndSettle("r1", "still the same?");
		expect(JSON.stringify(sentMessages().at(-1)).length).toBeGreaterThan(told.length);
	});

	it("a rewind that put the files back tells the model nothing; one that kept them tells it once", async () => {
		if (!undoGitAvailable()) return;
		const { chatPath } = await makeHost({ withExtensions: true, withTools: true });
		const projectDir = join(tempDir, "project");
		writeFileSync(join(projectDir, "a.txt"), "a1\n");
		send({
			id: "ns1",
			type: "new_session",
			sessionId: "chat-1",
			cwd: projectDir,
			sessionPath: chatPath,
			pcId: "pc-1",
		});
		await waitResponse("ns1");
		send({ id: "mc1", type: "set_chat_meta", patch: { kind: "code", mainFolder: projectDir } });
		await waitResponse("mc1");
		send({ id: "se1", type: "set_engine", baseUrl: "http://engine.test", conversationId: "chat-1" });
		await waitResponse("se1");
		const texts = () => JSON.stringify(sentMessages().at(-1)!);
		const keptLine = "The user went back to an earlier point in this chat but kept the newer files.";

		await toolTurn("p1", "read a", "read", { path: "a.txt" });
		const changed = await toolTurn("p2", "change a", "bash", { command: "printf a2 > a.txt" });
		send({ id: "rt1", type: "restore_to", at: changed, phase: "before-turn" });
		expect((await waitResponse("rt1")).success).toBe(true);
		send({ id: "rw1", type: "rewind", entryId: changed });
		expect((await waitResponse("rw1")).success).toBe(true);
		expect(readFileSync(join(projectDir, "a.txt"), "utf8")).toBe("a1\n");
		await promptAndSettle("p3", "go on");
		expect(texts()).not.toContain("undid some file changes");
		expect(texts()).not.toContain("Changed outside this chat");

		const again = await toolTurn("p4", "change a again", "bash", { command: "printf a3 > a.txt" });
		send({ id: "rw2", type: "rewind", entryId: again, filesKept: true });
		expect((await waitResponse("rw2")).success).toBe(true);
		await promptAndSettle("p5", "and now");
		expect(texts().split(`[App note] ${keptLine}`)).toHaveLength(2);
		expect(texts().indexOf(keptLine)).toBeLessThan(texts().indexOf("and now"));
		await promptAndSettle("p6", "further");
		expect(texts().split(keptLine)).toHaveLength(2);
	});

	it("set_chat_settings' undoLimitBytes prunes the oldest chats' stores, never the open chat's; delete_chat_files removes a chat's stores", async () => {
		await makeHost();
		const undoOld = join(tempDir, "undo", "chat-old", "f-x");
		mkdirSync(undoOld, { recursive: true });
		writeFileSync(join(undoOld, "objects"), Buffer.alloc(5000, 1));
		utimesSync(join(undoOld, "objects"), new Date("2026-01-01T00:00:00Z"), new Date("2026-01-01T00:00:00Z"));

		// The limit rides set_chat_settings' optional undoLimitBytes (one channel).
		send({ id: "lim1", type: "set_chat_settings", undoLimitBytes: 100 });
		const limRes = await waitResponse("lim1");
		expect(limRes.success, JSON.stringify(limRes)).toBe(true);
		expect(existsSync(join(tempDir, "undo", "chat-old"))).toBe(false);

		// A set_chat_settings without the field keeps the last limit.
		const undoOlder = join(tempDir, "undo", "chat-older", "f-x");
		mkdirSync(undoOlder, { recursive: true });
		writeFileSync(join(undoOlder, "objects"), Buffer.alloc(5000, 3));
		utimesSync(join(undoOlder, "objects"), new Date("2026-01-01T00:00:00Z"), new Date("2026-01-01T00:00:00Z"));
		send({ id: "lim2", type: "set_chat_settings" });
		expect((await waitResponse("lim2")).success).toBe(true);
		expect(existsSync(join(tempDir, "undo", "chat-older"))).toBe(false);

		// The separate set_undo_limit command is gone.
		send({ id: "lim3", type: "set_undo_limit", undoLimitBytes: 100 });
		const gone = await waitResponse("lim3");
		expect(gone.success).toBe(false);
		expect(gone.error).toContain("Unknown command");

		const undoNew = join(tempDir, "undo", "chat-new", "f-x");
		mkdirSync(undoNew, { recursive: true });
		writeFileSync(join(undoNew, "objects"), "x");
		send({ id: "del1", type: "delete_chat_files", chatId: "chat-new" });
		expect((await waitResponse("del1")).success).toBe(true);
		expect(existsSync(join(tempDir, "undo", "chat-new"))).toBe(false);
	});

	it("answers a read tool's extract_text_request and reads the returned text", async () => {
		const { chatPath } = await makeHost({ withTools: true });
		const projectDir = join(tempDir, "project");
		writeFileSync(join(projectDir, "doc.pdf"), "%PDF-fake");
		send({
			id: "ns1",
			type: "new_session",
			sessionId: "chat-1",
			cwd: projectDir,
			sessionPath: chatPath,
			pcId: "pc-1",
		});
		expect((await waitResponse("ns1")).success).toBe(true);
		send({
			id: "se1",
			type: "set_engine",
			baseUrl: "http://engine.test",
			conversationId: "chat-1",
			extractText: true,
		});
		const engineRes = await waitResponse("se1");
		expect(engineRes.data.undoAvailable).toBe(true);
		toolCallPlan = { name: "read", args: JSON.stringify({ path: "doc.pdf" }) };
		const before = settledCount();
		send({ id: "p1", type: "prompt", message: "read it" });
		await waitResponse("p1");
		await vi.waitFor(
			() => {
				const req = parsedLines().find((r) => r.type === "extract_text_request");
				expect(req).toBeDefined();
				// The request carries the file's bytes, never its path.
				expect(req!.ext).toBe("pdf");
				expect(Buffer.from(String(req!.dataB64), "base64").toString()).toBe("%PDF-fake");
				expect(req!.path).toBeUndefined();
			},
			{ timeout: 15000, interval: 50 },
		);
		const req = parsedLines().find((r) => r.type === "extract_text_request")!;
		send({ type: "extract_text_response", id: req.id, text: "pdf-body-one\npdf-body-two\n" });
		await waitSettledSince(before);
		const toolResults = (await entries()).filter((e) => e.type === "message" && e.message.role === "toolResult");
		const joined = toolResults.map((e) => JSON.stringify(e.message.content)).join("\n");
		expect(joined).toContain("pdf-body-one");
		expect(joined).toContain("pdf-body-two");
	});

	it("get_commands lists disabled and broken skills for a folder on request, with missing needs", async () => {
		const { chatPath } = await makeHost({ withTools: true });
		const projectDir = join(tempDir, "project");
		const demoDir = join(projectDir, ".agents", "skills", "demo");
		mkdirSync(demoDir, { recursive: true });
		writeFileSync(
			join(demoDir, "SKILL.md"),
			'---\nname: demo\ndescription: Demo skill\nmetadata:\n  runmyai.needs-programs: "definitely-not-a-program-xyz"\n  runmyai.needs-python: "definitely-not-a-real-package-xyz"\n---\nbody\n',
		);
		const brokenDir = join(projectDir, ".agents", "skills", "broken");
		mkdirSync(brokenDir, { recursive: true });
		writeFileSync(join(brokenDir, "SKILL.md"), "---\nname: broken\n---\nno description\n");
		const otherDir = join(tempDir, "other-project");
		const otherSkillDir = join(otherDir, ".agents", "skills", "other-skill");
		mkdirSync(otherSkillDir, { recursive: true });
		writeFileSync(join(otherSkillDir, "SKILL.md"), "---\nname: other-skill\ndescription: Other skill\n---\nbody\n");

		send({
			id: "ns1",
			type: "new_session",
			sessionId: "chat-1",
			cwd: projectDir,
			sessionPath: chatPath,
			pcId: "pc-1",
		});
		expect((await waitResponse("ns1")).success).toBe(true);
		send({ id: "mc1", type: "set_chat_meta", patch: { kind: "code", mainFolder: projectDir } });
		expect((await waitResponse("mc1")).success).toBe(true);
		send({ id: "ss1", type: "set_chat_settings", skillsDisabled: ["demo"] });
		expect((await waitResponse("ss1")).success).toBe(true);

		// The plain read (the `/` list's shape) hides switched-off and broken skills.
		send({ id: "gc1", type: "get_commands" });
		const plain = (await waitResponse("gc1")).data.commands as Array<Record<string, unknown>>;
		const plainSkills = plain.filter((c) => String(c.name).startsWith("skill:")).map((c) => String(c.name));
		expect(plainSkills).not.toContain("skill:demo");
		expect(plainSkills).not.toContain("skill:broken");

		// The Settings read includes them, with disabled/diagnostics/missing needs.
		send({ id: "gc2", type: "get_commands", includeDisabled: true });
		const all = (await waitResponse("gc2")).data.commands as Array<Record<string, unknown>>;
		const demo = all.find((c) => c.name === "skill:demo")!;
		expect(demo.disabled).toBe(true);
		const missing = demo.needsMissing as { programs: string[]; python: Array<{ package: string }> };
		expect(missing.programs).toContain("definitely-not-a-program-xyz");
		expect(missing.python.map((p) => p.package)).toContain("definitely-not-a-real-package-xyz");
		const broken = all.find((c) => c.name === "skill:broken")!;
		expect(broken).toBeDefined();
		expect(String((broken.diagnostics as string[]).join(" "))).toContain("description");

		// A folder read names that folder's project (ours still merged in).
		send({ id: "gc3", type: "get_commands", includeDisabled: true, folder: otherDir });
		const other = (await waitResponse("gc3")).data.commands as Array<Record<string, unknown>>;
		expect(other.some((c) => c.name === "skill:other-skill")).toBe(true);
		expect(other.some((c) => c.name === "skill:demo")).toBe(false);

		// A relative folder is refused.
		send({ id: "gc4", type: "get_commands", folder: "relative/nope" });
		expect((await waitResponse("gc4")).success).toBe(false);

		send({ id: "sk1", type: "set_skill_keys", keys: ["RUNCOMFY_TOKEN"] });
		expect((await waitResponse("sk1")).success).toBe(true);
		send({ id: "sk2", type: "set_skill_keys", keys: ["not a name"] });
		expect((await waitResponse("sk2")).success).toBe(false);
		send({ id: "sk3", type: "set_skill_keys", keys: [] });
		expect((await waitResponse("sk3")).success).toBe(true);

		send({ id: "ss2", type: "set_chat_settings", skillsDisabled: [] });
		await waitResponse("ss2");
	});

	it("without the extract capability, a PDF read falls back at once and no request is emitted", async () => {
		const { chatPath } = await makeHost({ withTools: true });
		const projectDir = join(tempDir, "project");
		writeFileSync(join(projectDir, "doc.pdf"), "%PDF-fake");
		send({
			id: "ns1",
			type: "new_session",
			sessionId: "chat-1",
			cwd: projectDir,
			sessionPath: chatPath,
			pcId: "pc-1",
		});
		expect((await waitResponse("ns1")).success).toBe(true);
		send({ id: "se1", type: "set_engine", baseUrl: "http://engine.test", conversationId: "chat-1" });
		await waitResponse("se1");
		await toolTurn("p1", "read it", "read", { path: "doc.pdf" });
		expect(parsedLines().some((r) => r.type === "extract_text_request")).toBe(false);
		const toolResults = (await entries()).filter((e) => e.type === "message" && e.message.role === "toolResult");
		expect(toolResults.map((e) => JSON.stringify(e.message.content)).join("\n")).toContain(
			"could not be turned into text here",
		);
	});

	it("aborting during a pending extraction settles the turn at once", async () => {
		const { chatPath } = await makeHost({ withTools: true });
		const projectDir = join(tempDir, "project");
		writeFileSync(join(projectDir, "doc.pdf"), "%PDF-fake");
		send({
			id: "ns1",
			type: "new_session",
			sessionId: "chat-1",
			cwd: projectDir,
			sessionPath: chatPath,
			pcId: "pc-1",
		});
		expect((await waitResponse("ns1")).success).toBe(true);
		send({
			id: "se1",
			type: "set_engine",
			baseUrl: "http://engine.test",
			conversationId: "chat-1",
			extractText: true,
		});
		const engineRes = await waitResponse("se1");
		expect(engineRes.data.undoAvailable).toBe(true);
		toolCallPlan = { name: "read", args: JSON.stringify({ path: "doc.pdf" }) };
		const before = settledCount();
		send({ id: "p1", type: "prompt", message: "read it" });
		await waitResponse("p1");
		await vi.waitFor(() => expect(parsedLines().some((r) => r.type === "extract_text_request")).toBe(true), {
			timeout: 15000,
			interval: 50,
		});
		send({ id: "ab1", type: "abort" });
		await waitResponse("ab1");
		await waitSettledSince(before);
	});

	describe("pause and resume", () => {
		/** A reply that wrote [first] and then waits on the engine, paused there by an abort. */
		async function pausedAfter(first: string): Promise<void> {
			chunkPlan = [first];
			let releaseGate!: () => void;
			chunkGate = new Promise<void>((resolve) => {
				releaseGate = resolve;
			});
			const before = settledCount();
			send({ id: "pp1", type: "prompt", message: "tell me a story" });
			await waitResponse("pp1");
			await vi.waitFor(() => expect(parsedLines().some((r) => r.type === "message_update")).toBe(true), {
				timeout: 15000,
				interval: 25,
			});
			send({ id: "pa1", type: "abort" });
			await waitResponse("pa1");
			await waitSettledSince(before);
			releaseGate();
			chunkPlan = null;
			chunkGate = null;
		}

		function assistantText(entry: ParsedLine): string {
			return (entry.message.content as ParsedLine[]).map((c) => c.text ?? "").join("");
		}

		it("Resume continues a reply paused in its text: one new version written on from where it stopped", async () => {
			await makeHost();
			send({ id: "se1", type: "set_engine", baseUrl: "http://engine.test", conversationId: "chat-1" });
			await waitResponse("se1");
			await pausedAfter("Once upon a time");
			let ents = await entries();
			const u1 = ents.find((e) => e.type === "message" && e.message.role === "user")!.id as string;
			const paused = ents.filter((e) => e.type === "message" && e.message.role === "assistant").at(-1)!;
			expect(paused.message.stopReason).toBe("aborted");
			expect(assistantText(paused)).toBe("Once upon a time");

			chunkPlan = [" there was a fox."];
			const before = settledCount();
			send({ id: "r1", type: "resume" });
			const started = await waitResponse("r1");
			expect(started.success).toBe(true);
			expect(started.data.disposition).toBe("started");
			await waitSettledSince(before);
			chunkPlan = null;

			const post = captured.filter((r) => r.method === "POST" && r.url.includes("/chat/completions")).at(-1)!;
			expect(post.body!.continue_final_message).toBe("content");
			expect(post.body!.add_generation_prompt).toBe(false);
			const sent = post.body!.messages as ParsedLine[];
			expect(sent.at(-1)!.role).toBe("assistant");
			expect(sent.at(-1)!.content).toContain("Once upon a time");

			ents = await entries();
			const resumed = ents.filter((e) => e.type === "message" && e.message.role === "assistant").at(-1)!;
			expect(resumed.id).not.toBe(paused.id);
			expect(assistantText(resumed)).toBe("Once upon a time there was a fox.");
			expect(resumed.message.stopReason).toBe("stop");
			// A new version at the paused reply's place, shown; the paused one is marked as resumed (no "1/2").
			expect(ents.filter((e) => e.customType === "runmyai-shown").at(-1)?.data).toEqual({
				parent: u1,
				child: resumed.id,
			});
			expect(ents.filter((e) => e.customType === "runmyai-resumed").map((e) => e.data)).toEqual([
				{ entryId: paused.id },
			]);
			send({ id: "gm1", type: "get_messages" });
			const msgs = await waitResponse("gm1");
			expect(messageTexts(msgs.data.messages as ParsedLine[])).toEqual([
				"tell me a story",
				"Once upon a time there was a fox.",
			]);
		});

		it("a Pause while the message is read (no word yet): the reply is kept paused and Resume reads the message again", async () => {
			await makeHost();
			send({ id: "se1", type: "set_engine", baseUrl: "http://engine.test", conversationId: "chat-1" });
			await waitResponse("se1");
			// The engine answers nothing until released: the Pause comes while it still reads.
			chunkPlan = [];
			let releaseGate!: () => void;
			chunkGate = new Promise<void>((resolve) => {
				releaseGate = resolve;
			});
			const settled = settledCount();
			send({ id: "pp1", type: "prompt", message: "tell me a story" });
			expect((await waitResponse("pp1")).success).toBe(true);
			send({ id: "pa1", type: "abort" });
			await waitResponse("pa1");
			await waitSettledSince(settled);
			releaseGate();
			chunkGate = null;

			let ents = await entries();
			const paused = ents.filter((e) => e.type === "message" && e.message.role === "assistant").at(-1);
			expect(paused?.message.stopReason).toBe("aborted");
			expect(assistantText(paused!)).toBe("");

			chunkPlan = ["Once upon a time."];
			const before = settledCount();
			send({ id: "r1", type: "resume" });
			expect((await waitResponse("r1")).success).toBe(true);
			await waitSettledSince(before);
			chunkPlan = null;

			const post = captured.filter((r) => r.method === "POST" && r.url.includes("/chat/completions")).at(-1)!;
			expect(post.body!.continue_final_message).toBeUndefined();
			expect((post.body!.messages as ParsedLine[]).at(-1)!.role).toBe("user");
			ents = await entries();
			const resumed = ents.filter((e) => e.type === "message" && e.message.role === "assistant").at(-1)!;
			expect(assistantText(resumed)).toBe("Once upon a time.");
			send({ id: "gm1", type: "get_messages" });
			const msgs = await waitResponse("gm1");
			expect(messageTexts(msgs.data.messages as ParsedLine[])).toEqual(["tell me a story", "Once upon a time."]);
		});

		it("Resume is refused when the last reply was not paused", async () => {
			await makeHost();
			send({ id: "se1", type: "set_engine", baseUrl: "http://engine.test", conversationId: "chat-1" });
			await waitResponse("se1");
			await promptAndSettle("p1", "hi");
			send({ id: "r1", type: "resume" });
			const res = await waitResponse("r1");
			expect(res.success).toBe(false);
			expect(res.error).toBe("Nothing to resume");
		});

		it("a paused chat on screen is not woken by finished news; the news goes with the next message", async () => {
			const fake = new FakeHelper();
			const sockPath = helperAddress(tempDir, "h.sock");
			await fake.listen(sockPath);
			const registry = new JobRegistry({
				client: new HelperClient(sockPath),
				agentDir: join(tempDir, "harness", "agent"),
				bundleWindowMs: 5,
			});
			setJobRegistryForTest(registry);
			await registry.start();
			try {
				const { chatPath } = await makeHost();
				send({
					id: "ns1",
					type: "new_session",
					sessionId: "chat-1",
					cwd: join(tempDir, "project"),
					sessionPath: chatPath,
					pcId: "pc-1",
				});
				expect((await waitResponse("ns1")).success).toBe(true);
				send({ id: "se1", type: "set_engine", baseUrl: "http://engine.test", conversationId: "chat-1" });
				await waitResponse("se1");
				send({ id: "sf1", type: "set_focused", sessionId: "chat-1" });
				await waitResponse("sf1");
				await pausedAfter("Half a");

				const record = await registry.spawnJob({
					sessionId: "chat-1",
					kind: "command",
					command: "npm run build",
					argv: ["/bin/bash", "-c", "npm run build"],
					env: {},
					cwd: tempDir,
				});
				registry.markBackgrounded(record.jobId);
				const posts = captured.filter((r) => r.method === "POST").length;
				fake.emitExit(record.jobId, 0);
				await vi.waitFor(() => expect(registry.pendingNotices("chat-1").length).toBe(1), {
					timeout: 15000,
					interval: 25,
				});
				await new Promise((r) => setTimeout(r, 150));
				expect(captured.filter((r) => r.method === "POST").length).toBe(posts);
				expect(registry.pendingNotices("chat-1").length).toBe(1);

				await promptAndSettle("p2", "go on");
				const post = captured.filter((r) => r.method === "POST").at(-1)!;
				expect(JSON.stringify(post.body!.messages)).toContain("Background job finished: npm run build");
			} finally {
				setJobRegistryForTest(undefined);
				registry.dispose();
				await fake.close();
			}
		});

		it("a new message after a paused reply works as steering: the paused text stays in what the model reads", async () => {
			const { filesDir } = await makeHost();
			const lines = [
				{ type: "session", version: 3, id: "chat-2", timestamp: "2026-01-01T00:00:00.000Z", cwd: filesDir },
				{
					type: "message",
					id: "u1",
					parentId: null,
					timestamp: "2026-01-01T00:00:01.000Z",
					message: { role: "user", content: [{ type: "text", text: "tell me a story" }], timestamp: 1 },
				},
				{
					type: "message",
					id: "a1",
					parentId: "u1",
					timestamp: "2026-01-01T00:00:02.000Z",
					message: {
						role: "assistant",
						content: [{ type: "text", text: "Once upon a time there was a dragon" }],
						api: "openai-completions",
						provider: "tokenwing",
						model: "m",
						usage: {
							input: 0,
							output: 0,
							cacheRead: 0,
							cacheWrite: 0,
							totalTokens: 0,
							cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 },
						},
						stopReason: "aborted",
						timestamp: 2,
					},
				},
			];
			mkdirSync(join(tempDir, "chats", "Chat", "chat-2"), { recursive: true });
			const path2 = join(tempDir, "chats", "Chat", "chat-2", "chat.jsonl");
			writeFileSync(path2, `${lines.map((l) => JSON.stringify(l)).join("\n")}\n`, "utf8");
			send({ id: "op1", type: "open_session", path: path2, cwd: filesDir });
			expect((await waitResponse("op1")).success).toBe(true);
			send({ id: "se1", type: "set_engine", baseUrl: "http://engine.test", conversationId: "chat-2" });
			await waitResponse("se1");

			await promptAndSettle("p1", "make it a cat instead");
			const sent = JSON.stringify(captured.filter((r) => r.method === "POST").at(-1)!.body!.messages);
			expect(sent).toContain("Once upon a time there was a dragon");
			expect(sent.indexOf("Once upon a time there was a dragon")).toBeLessThan(
				sent.indexOf("make it a cat instead"),
			);
			const ents = await entries();
			expect(ents.find((e) => e.customType === "runmyai-interrupted")?.data).toEqual({ entryId: "a1" });
		});

		it("a new message after a Pause inside a tool call: the model reads the half call as it wrote it, and that it was stopped", async () => {
			const { filesDir } = await makeHost();
			const cutText = "Here it is.\n<tool_call>\n<function=write>\n<parameter=content>\none\ntw";
			const usage = {
				input: 0,
				output: 0,
				cacheRead: 0,
				cacheWrite: 0,
				totalTokens: 0,
				cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 },
			};
			const at = (n: number) => `2026-01-01T00:00:0${n}.000Z`;
			const lines = [
				{ type: "session", version: 3, id: "chat-3", timestamp: at(0), cwd: filesDir },
				{
					type: "message",
					id: "u1",
					parentId: null,
					timestamp: at(1),
					message: { role: "user", content: [{ type: "text", text: "write a file" }], timestamp: 1 },
				},
				{
					type: "message",
					id: "a1",
					parentId: "u1",
					timestamp: at(2),
					message: {
						role: "assistant",
						content: [
							{ type: "thinking", thinking: "A file then.", thinkingSignature: "reasoning_content" },
							{ type: "text", text: "Here it is." },
							{ type: "toolCall", id: "t1", name: "write", arguments: { path: "a.txt", content: "one" } },
						],
						cutText,
						api: "openai-completions",
						provider: "tokenwing",
						model: "flint-40b",
						usage,
						stopReason: "aborted",
						timestamp: 2,
					},
				},
			];
			mkdirSync(join(tempDir, "chats", "Chat", "chat-3"), { recursive: true });
			const path = join(tempDir, "chats", "Chat", "chat-3", "chat.jsonl");
			writeFileSync(path, `${lines.map((l) => JSON.stringify(l)).join("\n")}\n`, "utf8");
			send({ id: "op1", type: "open_session", path, cwd: filesDir });
			expect((await waitResponse("op1")).success).toBe(true);
			send({ id: "se1", type: "set_engine", baseUrl: "http://engine.test", conversationId: "chat-3" });
			await waitResponse("se1");
			await promptAndSettle("p1", "something else");
			const sent = captured.filter((r) => r.method === "POST" && r.body?.messages).at(-1)!.body!
				.messages as ParsedLine[];
			const reply = sent.find((m) => m.role === "assistant")!;
			expect([reply.reasoning_content, reply.content, reply.tool_calls]).toEqual([
				"A file then.",
				cutText,
				undefined,
			]);
			expect(sent.some((m) => m.role === "tool")).toBe(false);
			expect(JSON.stringify(sent)).toContain("The user paused you; this was stopped: `write a.txt`.");
		});

		it("Resume continues a half reply a crash left (only its deltas in the file)", async () => {
			const { filesDir } = await makeHost();
			const lines = [
				{ type: "session", version: 3, id: "chat-2", timestamp: "2026-01-01T00:00:00.000Z", cwd: filesDir },
				{
					type: "message",
					id: "u1",
					parentId: null,
					timestamp: "2026-01-01T00:00:01.000Z",
					message: { role: "user", content: [{ type: "text", text: "tell me a story" }], timestamp: 1 },
				},
				{
					type: "custom",
					customType: "runmyai-partial",
					id: "p1",
					parentId: "u1",
					timestamp: "2026-01-01T00:00:02.000Z",
					data: { seq: 0, textDelta: "Once upon", thinkingDelta: "" },
				},
			];
			mkdirSync(join(tempDir, "chats", "Chat", "chat-2"), { recursive: true });
			const path2 = join(tempDir, "chats", "Chat", "chat-2", "chat.jsonl");
			writeFileSync(path2, `${lines.map((l) => JSON.stringify(l)).join("\n")}\n`, "utf8");
			send({ id: "op1", type: "open_session", path: path2, cwd: filesDir });
			expect((await waitResponse("op1")).success).toBe(true);
			send({ id: "se1", type: "set_engine", baseUrl: "http://engine.test", conversationId: "chat-2" });
			await waitResponse("se1");

			chunkPlan = [" a time."];
			const before = settledCount();
			send({ id: "r1", type: "resume" });
			expect((await waitResponse("r1")).success).toBe(true);
			await waitSettledSince(before);
			chunkPlan = null;
			const post = captured.filter((r) => r.method === "POST" && r.url.includes("/chat/completions")).at(-1)!;
			expect(post.body!.continue_final_message).toBe("content");
			const ents = await entries();
			const reply = ents.filter((e) => e.type === "message" && e.message.role === "assistant").at(-1)!;
			expect(assistantText(reply)).toBe("Once upon a time.");
		});

		async function pausedInStep(): Promise<void> {
			const { chatPath } = await makeHost({ withTools: true });
			const projectDir = join(tempDir, "project");
			writeFileSync(join(projectDir, "doc.pdf"), "%PDF-fake");
			send({
				id: "ns1",
				type: "new_session",
				sessionId: "chat-1",
				cwd: projectDir,
				sessionPath: chatPath,
				pcId: "pc-1",
			});
			expect((await waitResponse("ns1")).success).toBe(true);
			send({
				id: "se1",
				type: "set_engine",
				baseUrl: "http://engine.test",
				conversationId: "chat-1",
				extractText: true,
			});
			await waitResponse("se1");
			toolCallPlan = { name: "read", args: JSON.stringify({ path: "doc.pdf" }) };
			const before = settledCount();
			send({ id: "p1", type: "prompt", message: "read it" });
			await waitResponse("p1");
			await vi.waitFor(() => expect(parsedLines().some((r) => r.type === "extract_text_request")).toBe(true), {
				timeout: 15000,
				interval: 50,
			});
			send({ id: "ab1", type: "abort" });
			await waitResponse("ab1");
			await waitSettledSince(before);
		}

		it("a Pause that stops a step: the next message tells the model what was stopped, once", async () => {
			await pausedInStep();
			const ents = await entries();
			const paused = ents.filter((e) => e.type === "message" && e.message.role === "assistant").at(-1)!;
			expect(paused.message.stopReason).toBe("aborted");
			expect(ents.find((e) => e.customType === "runmyai-pause-cut")?.data).toEqual({
				entryId: paused.id,
				cut: ["read doc.pdf"],
			});
			const note = "The user paused you; this was stopped: `read doc.pdf`.";
			await promptAndSettle("p2", "never mind");
			let post = captured.filter((r) => r.method === "POST").at(-1)!;
			expect(JSON.stringify(post.body!.messages)).toContain(note);
			await promptAndSettle("p3", "and again");
			post = captured.filter((r) => r.method === "POST").at(-1)!;
			expect(JSON.stringify(post.body!.messages).split(note).length - 1).toBe(1);
		});

		it("Resume after a Pause in a step: the line goes in and the turn carries on (no continuation)", async () => {
			await pausedInStep();
			const before = settledCount();
			send({ id: "r1", type: "resume" });
			expect((await waitResponse("r1")).success).toBe(true);
			await waitSettledSince(before);
			const post = captured.filter((r) => r.method === "POST" && r.url.includes("/chat/completions")).at(-1)!;
			expect(post.body!.continue_final_message).toBeUndefined();
			const sent = post.body!.messages as ParsedLine[];
			expect(JSON.stringify(sent.at(-1))).toContain("The user paused you; this was stopped: `read doc.pdf`.");
			const ents = await entries();
			const last = ents.filter((e) => e.type === "message" && e.message.role === "assistant").at(-1)!;
			expect(last.message.stopReason).toBe("stop");
			expect(ents.some((e) => e.customType === "runmyai-resumed")).toBe(true);
		});
	});
});
