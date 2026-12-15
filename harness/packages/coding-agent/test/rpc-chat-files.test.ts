import { spawnSync } from "node:child_process";
import {
	existsSync,
	mkdirSync,
	mkdtempSync,
	readFileSync,
	realpathSync,
	rmSync,
	statSync,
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
import { SessionManager } from "../src/core/session-manager.ts";
import { snapshotRepoName, undoGitAvailable } from "../src/core/undo/snapshots.ts";
import { resetTokenWingEngineState, setTokenWingEngine } from "../src/extensions/tokenwing/engine-state.ts";
import tokenWingExtension from "../src/extensions/tokenwing/index.ts";
import { createTokenWingProvider } from "../src/extensions/tokenwing/provider.ts";
import { runRpcMode } from "../src/modes/rpc/rpc-mode.ts";
import { FakeHelper } from "./fake-helper.ts";
import { inMemoryCredentialStore } from "./model-runtime-test-utils.ts";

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
let hold: Promise<void> | null = null;
let chunkPlan: string[] | null = null;
let toolCallPlan: { name: string; args: string } | null = null;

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
let chunkGate: Promise<void> | null = null;
let chunkDelayMs = 0;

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
				data: [{ id: "flint-40b", capabilities: ["vision"], meta: { n_ctx: 65536, n_ctx_train: 262144 } }],
			});
		}
		if (method === "DELETE") return new Response(null, { status: 200 });
		if (failMode) return Response.json({ error: { message: "engine broke" } }, { status: 500 });
		if (toolCallPlan) {
			const plan = toolCallPlan;
			toolCallPlan = null;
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
	chunkGate = null;
	chunkDelayMs = 0;
	rpcIo.outputLines = [];
	rpcIo.lineHandler = undefined;
	originalFetch = globalThis.fetch;
	globalThis.fetch = fakeFetch();
	tempDir = mkdtempSync(join(tmpdir(), "pi-rpc-chat-files-"));
});

afterEach(async () => {
	globalThis.fetch = originalFetch;
	await host?.dispose();
	host = undefined;
	rmSync(tempDir, { recursive: true, force: true });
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

	it("register_branch is idempotent and select_version moves the shown path", async () => {
		await makeHost();
		send({ id: "se1", type: "set_engine", baseUrl: "http://engine.test", conversationId: "chat-1" });
		await waitResponse("se1");
		await promptAndSettle("p1", "first question");
		let ents = await entries();
		const u1 = ents.find((e) => e.type === "message" && e.message.role === "user")!.id as string;
		const a1 = ents.find((e) => e.type === "message" && e.message.role === "assistant")!.id as string;
		send({ id: "rb1", type: "register_branch", entryId: a1, conversationId: "chat-1-b1", forkedFrom: "chat-1" });
		expect((await waitResponse("rb1")).success).toBe(true);
		send({ id: "rb2", type: "register_branch", entryId: a1, conversationId: "chat-1-b1", forkedFrom: "chat-1" });
		expect((await waitResponse("rb2")).success).toBe(true);
		ents = await entries();
		expect(ents.filter((e) => e.customType === "runmyai-branch")).toHaveLength(1);

		// Edit: new version of u1 under the same place, with its own reply.
		const settledBeforeEdit = settledCount();
		send({ id: "p2", type: "prompt", message: "edited question", atEntryId: u1 });
		await waitResponse("p2");
		await waitSettledSince(settledBeforeEdit);
		ents = await entries();
		const users = ents.filter((e) => e.type === "message" && e.message.role === "user");
		expect(users.map((e) => (e.message.content as ParsedLine[])[0].text)).toEqual([
			"first question",
			"edited question",
		]);
		send({ id: "gm1", type: "get_messages" });
		let msgs = await waitResponse("gm1");
		expect(messageTexts(msgs.data.messages as ParsedLine[])).toEqual(["edited question", "hello"]);
		// Flip back to the first version.
		send({ id: "sv1", type: "select_version", entryId: u1 });
		const sv = await waitResponse("sv1");
		expect(sv.success, JSON.stringify(sv)).toBe(true);
		expect(sv.data.pathEntryIds.slice(-2)).toEqual([u1, a1]); // path may lead with Pi's system entry
		send({ id: "gm2", type: "get_messages" });
		msgs = await waitResponse("gm2");
		expect(messageTexts(msgs.data.messages as ParsedLine[])).toEqual(["first question", "hello"]);
		// Errors.
		send({ id: "p3", type: "prompt", message: "x", atEntryId: a1 });
		const badAt = await waitResponse("p3");
		expect(badAt.success).toBe(false);
		send({ id: "sv2", type: "select_version", entryId: "nope" });
		expect((await waitResponse("sv2")).success).toBe(false);
	});

	it("regenerate writes a new version of the reply; retry re-asks a failed reply in its conv", async () => {
		await makeHost();
		send({ id: "se1", type: "set_engine", baseUrl: "http://engine.test", conversationId: "chat-r" });
		await waitResponse("se1");
		await promptAndSettle("p1", "question");
		let ents = await entries();
		const a1 = ents.find((e) => e.type === "message" && e.message.role === "assistant")!.id as string;
		const u1 = ents.find((e) => e.type === "message" && e.message.role === "user")!.id as string;
		send({ id: "rg0", type: "regenerate", entryId: u1 });
		expect((await waitResponse("rg0")).success).toBe(false);
		let releaseRegen!: () => void;
		hold = new Promise<void>((resolve) => {
			releaseRegen = resolve;
		});
		const settledBeforeRegen = settledCount();
		send({ id: "rg1", entryId: a1, type: "regenerate" });
		const rgRes = await waitResponse("rg1");
		expect(rgRes.success, JSON.stringify(rgRes)).toBe(true);
		// Answered once the turn started, while the held reply has not ended.
		expect(settledCount()).toBe(settledBeforeRegen);
		releaseRegen();
		hold = null;
		await waitSettledSince(settledBeforeRegen);
		ents = await entries();
		const assistants = ents.filter((e) => e.type === "message" && e.message.role === "assistant");
		expect(assistants).toHaveLength(2);
		expect(assistants[1].id).not.toBe(a1);

		// Failure + retry.
		failMode = true;
		await promptAndSettle("p2", "will fail");
		ents = await entries();
		const failed = [...ents].reverse().find((e) => e.type === "message" && e.message.role === "assistant")!;
		expect(failed.message.stopReason).toBe("error");
		failMode = false;
		send({ id: "rt0", type: "retry", entryId: assistants[0].id });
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

	it("guards switch/open/select/new while a reply is in progress, and prompt content keeps part order", async () => {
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
			{ id: "g3", type: "select_version", entryId: "whatever" },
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
		expect(snaps[0].data.step).toBe(0);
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
			messages.some((m) => m.role === "system" && String(m.content).includes("sub-notes-marker"));
		expect(hasSubNotes(posts[0])).toBe(false);
		expect(hasSubNotes(posts.at(-1)!)).toBe(true);
	});

	async function toolTurn(id: string, message: string, name: string, args: Record<string, unknown>): Promise<string> {
		toolCallPlan = { name, args: JSON.stringify(args) };
		await promptAndSettle(id, message);
		const ents = await entries();
		const users = ents.filter((e) => e.type === "message" && e.message.role === "user");
		return users.at(-1)!.id as string;
	}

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

	it("going back restores outside files from the helper's backups and leaves too-large ones alone", async () => {
		if (!undoGitAvailable()) return;
		const fake = new FakeHelper();
		const sockPath = join(tempDir, "h.sock");
		await fake.listen(sockPath);
		const registry = new JobRegistry({
			client: new HelperClient(sockPath),
			agentDir: join(tempDir, "harness", "agent"),
			bundleWindowMs: 5,
		});
		setJobRegistryForTest(registry);
		await registry.start();
		try {
			const { chatPath, chatDir } = await makeHost({ withExtensions: true, withTools: true });
			const projectDir = join(tempDir, "project");
			const outside = join(tempDir, "outside");
			mkdirSync(outside, { recursive: true });
			const victim = join(outside, "victim.txt");
			const created = join(outside, "created.txt");
			const big = join(outside, "big.bin");
			writeFileSync(victim, "ORIGINAL\n");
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
			const at = await toolTurn("p1", "job", "bash", {
				command: `printf CHANGED > ${victim}; printf NEW > ${created}; head -c 3000001 /dev/zero > ${big}`,
				wait_seconds: 0,
			});
			const jobEntry = (await entries()).find((e) => e.customType === "runmyai-job");
			expect(jobEntry).toBeDefined();
			const jobId = jobEntry!.data.jobId as string;

			// The job's effects, and the backups the helper wrote before them
			// (the log the restored-from-box build produces; here written as the
			// helper writes it, since the box spec is not plumbed through the
			// TS spawn yet).
			writeFileSync(victim, "CHANGED\n");
			writeFileSync(created, "NEW\n");
			writeFileSync(big, Buffer.alloc(3_000_001, 0));
			const backupDir = join(chatDir, "backups");
			mkdirSync(join(backupDir, jobId), { recursive: true });
			writeFileSync(join(backupDir, jobId, "1-victim.txt"), "ORIGINAL\n");
			const manifest = [
				{
					path: victim,
					jobId,
					at: 1,
					seq: 1,
					existed: true,
					mode: 420,
					sizeBytes: 9,
					backup: `${jobId}/1-victim.txt`,
				},
				{ path: created, jobId, at: 2, seq: 2, existed: false, sizeBytes: 0, backup: null },
				{
					path: big,
					jobId,
					at: 3,
					seq: 3,
					existed: true,
					sizeBytes: 3_000_001,
					backup: null,
					skipped: "too-large",
				},
			];
			writeFileSync(join(backupDir, "manifest.jsonl"), `${manifest.map((l) => JSON.stringify(l)).join("\n")}\n`);

			send({ id: "rt1", type: "restore_to", at, phase: "before-turn" });
			expect((await waitResponse("rt1")).success).toBe(true);
			expect(readFileSync(victim, "utf8")).toBe("ORIGINAL\n");
			expect(existsSync(created)).toBe(false);
			expect(statSync(big).size).toBe(3_000_001);
		} finally {
			registry.dispose();
			setJobRegistryForTest(undefined);
			await fake.close();
		}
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
		expect(posts.at(-1)!.some((m) => JSON.stringify(m).includes(aPath))).toBe(true);

		await promptAndSettle("p4", "third");
		posts = sentMessages();
		expect(lineIn(posts.at(-1)!, "Changed outside this chat")).toBe(false);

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

		await promptAndSettle("p6", "sixth");
		posts = sentMessages();
		expect(lineIn(posts.at(-1)!, "The user undid some file changes")).toBe(false);
		expect(lineIn(posts.at(-1)!, "Changed outside this chat")).toBe(false);
	});

	it("set_safety's undoLimitBytes prunes the oldest chats' stores, never the open chat's; delete_chat_files removes a chat's stores", async () => {
		await makeHost();
		const switches = [...Array(5).fill("free"), ...Array(11).fill("asks")];
		const undoOld = join(tempDir, "undo", "chat-old", "f-x");
		mkdirSync(undoOld, { recursive: true });
		writeFileSync(join(undoOld, "objects"), Buffer.alloc(5000, 1));
		utimesSync(join(undoOld, "objects"), new Date("2026-01-01T00:00:00Z"), new Date("2026-01-01T00:00:00Z"));
		const backupsOld = join(tempDir, "chats", "Chat", "chat-old", "backups");
		mkdirSync(backupsOld, { recursive: true });
		writeFileSync(join(backupsOld, "bk"), Buffer.alloc(5000, 2));

		// The limit rides set_safety's optional undoLimitBytes (one channel).
		send({ id: "lim1", type: "set_safety", mode: "ask_when_needed", switches, undoLimitBytes: 100 });
		const limRes = await waitResponse("lim1");
		expect(limRes.success, JSON.stringify(limRes)).toBe(true);
		expect(existsSync(join(tempDir, "undo", "chat-old"))).toBe(false);
		expect(existsSync(backupsOld)).toBe(false);

		// A set_safety without the field keeps the last limit.
		const undoOlder = join(tempDir, "undo", "chat-older", "f-x");
		mkdirSync(undoOlder, { recursive: true });
		writeFileSync(join(undoOlder, "objects"), Buffer.alloc(5000, 3));
		utimesSync(join(undoOlder, "objects"), new Date("2026-01-01T00:00:00Z"), new Date("2026-01-01T00:00:00Z"));
		send({ id: "lim2", type: "set_safety", mode: "ask_when_needed", switches });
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
		const backupsNew = join(tempDir, "chats", "Code", "chat-new", "backups");
		mkdirSync(backupsNew, { recursive: true });
		writeFileSync(join(backupsNew, "bk"), "y");
		send({ id: "del1", type: "delete_chat_files", chatId: "chat-new" });
		expect((await waitResponse("del1")).success).toBe(true);
		expect(existsSync(join(tempDir, "undo", "chat-new"))).toBe(false);
		expect(existsSync(backupsNew)).toBe(false);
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
				expect(req!.path).toBe(join(projectDir, "doc.pdf"));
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
});
