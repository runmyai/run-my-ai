import { existsSync, mkdirSync, readdirSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { Agent } from "@earendil-works/pi-agent-core";
import type { Model } from "@earendil-works/pi-ai";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { AgentSession } from "../src/core/agent-session.ts";
import type { AgentSessionRuntime } from "../src/core/agent-session-runtime.ts";
import { DEFAULT_THINKING_LEVEL } from "../src/core/defaults.ts";
import { ModelRuntime } from "../src/core/model-runtime.ts";
import { SessionManager } from "../src/core/session-manager.ts";
import { SettingsManager } from "../src/core/settings-manager.ts";
import { continueFromWrittenText } from "../src/extensions/tokenwing/continuation.ts";
import {
	asTokenWingSideRequest,
	getTokenWingEngine,
	onTokenWingEngineEvent,
	resetTokenWingEngineState,
	restoreTokenWingEngine,
	setTokenWingEngine,
	type TokenWingEngineEvent,
	tokenWingChatTemplateKwargs,
	tokenWingEngineEntryType,
	tokenWingEngineFromEntryData,
	tokenWingEngineSettingsEqual,
} from "../src/extensions/tokenwing/engine-state.ts";
import { createTokenWingProvider } from "../src/extensions/tokenwing/provider.ts";
import { runRpcMode } from "../src/modes/rpc/rpc-mode.ts";
import { inMemoryCredentialStore } from "./model-runtime-test-utils.ts";
import { createTestResourceLoader } from "./utilities.ts";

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

const TIMINGS = { cache_n: 42, prompt_n: 10, predicted_n: 3, moe_stream: { tokens: 3 } };

function sseBody(): string {
	const chunk = (obj: unknown) => `data: ${JSON.stringify(obj)}\n\n`;
	return (
		chunk({
			id: "chatcmpl-1",
			object: "chat.completion.chunk",
			created: 0,
			model: "flint-40b",
			prompt_progress: { processed: 5, total: 10, cache: 2, time_ms: 12 },
			choices: [],
		}) +
		chunk({
			id: "chatcmpl-1",
			object: "chat.completion.chunk",
			created: 0,
			model: "flint-40b",
			choices: [{ index: 0, delta: { reasoning_content: "thinking " } }],
		}) +
		chunk({
			id: "chatcmpl-1",
			object: "chat.completion.chunk",
			created: 0,
			model: "flint-40b",
			choices: [{ index: 0, delta: { content: "hello" } }],
		}) +
		chunk({
			id: "chatcmpl-1",
			object: "chat.completion.chunk",
			created: 0,
			model: "flint-40b",
			choices: [{ index: 0, delta: {}, finish_reason: "stop" }],
			timings: TIMINGS,
			usage: { prompt_tokens: 10, completion_tokens: 3, total_tokens: 13 },
		}) +
		"data: [DONE]\n\n"
	);
}

function longSseBody(text: string): string {
	const chunk = (obj: unknown) => `data: ${JSON.stringify(obj)}\n\n`;
	let body = chunk({
		id: "chatcmpl-long",
		object: "chat.completion.chunk",
		created: 0,
		model: "flint-40b",
		choices: [{ index: 0, delta: { role: "assistant" } }],
	});
	for (let i = 0; i < text.length; i += 2000) {
		body += chunk({
			id: "chatcmpl-long",
			object: "chat.completion.chunk",
			created: 0,
			model: "flint-40b",
			choices: [{ index: 0, delta: { content: text.slice(i, i + 2000) } }],
		});
	}
	body += chunk({
		id: "chatcmpl-long",
		object: "chat.completion.chunk",
		created: 0,
		model: "flint-40b",
		choices: [{ index: 0, delta: {}, finish_reason: "stop" }],
		usage: { prompt_tokens: 10, completion_tokens: 9000, total_tokens: 9010 },
	});
	return `${body}data: [DONE]\n\n`;
}

function makeFakeEngine(captured: CapturedRequest[], replyBody: string = sseBody(), capabilities?: string[]) {
	return async (input: string | URL | Request, init?: RequestInit): Promise<Response> => {
		const url = typeof input === "string" ? input : input instanceof URL ? input.href : input.url;
		const method = (init?.method ?? "GET").toUpperCase();
		const headers: Record<string, string> = {};
		const rawHeaders = init?.headers;
		if (rawHeaders instanceof Headers) {
			for (const [k, v] of rawHeaders) headers[k.toLowerCase()] = v;
		} else if (Array.isArray(rawHeaders)) {
			for (const [k, v] of rawHeaders) headers[k.toLowerCase()] = v;
		} else if (rawHeaders) for (const [k, v] of Object.entries(rawHeaders)) headers[k.toLowerCase()] = String(v);
		let body: Record<string, unknown> | undefined;
		if (typeof init?.body === "string") {
			try {
				body = JSON.parse(init.body) as Record<string, unknown>;
			} catch {
				body = undefined;
			}
		}
		captured.push({ method, url, headers, body });
		const pathname = (() => {
			try {
				return new URL(url).pathname;
			} catch {
				return url;
			}
		})();
		if (pathname.endsWith("/v1/models") || pathname === "/models") {
			// The exact shape our engine returns (llama.cpp get_res_model_info):
			// running context in meta.n_ctx, trained length in meta.n_ctx_train.
			const modelInfo = (id: string, nCtx: number, nCtxTrain: number) => ({
				id,
				aliases: [id],
				tags: [],
				object: "model",
				architecture: { input_modalities: ["text"], output_modalities: ["text"] },
				created: 0,
				owned_by: "llamacpp",
				...(capabilities ? { capabilities } : {}),
				meta: {
					vocab_type: 2,
					n_vocab: 151936,
					n_ctx: nCtx,
					n_ctx_train: nCtxTrain,
					n_embd: 4096,
					n_params: 4040000000,
					size: 2400000000,
					ftype: "Q4_K_M",
				},
			});
			return Response.json({
				models: [],
				object: "list",
				data: [
					modelInfo("flint-40b", 32768, 131072),
					modelInfo("qwen3.8-flash-next", 131072, 262144),
					modelInfo("ling-3.0-flash", 65536, 65536),
				],
			});
		}
		if (pathname === "/props") {
			return Response.json({ default_generation_settings: { params: {}, n_ctx: 32768 }, total_slots: 1 });
		}
		if (pathname.endsWith("/apply-template")) {
			return Response.json({ prompt: "<templated>" });
		}
		if (pathname === "/completion") {
			return Response.json({ content: "continued", timings: { cache_n: 42, prompt_n: 3, predicted_n: 2 } });
		}
		if (method === "DELETE") {
			return new Response(null, { status: 200 });
		}
		return new Response(replyBody, { status: 200, headers: { "Content-Type": "text/event-stream" } });
	};
}

const context = {
	messages: [{ role: "user" as const, content: "hi", timestamp: 0 }],
};

async function createRuntime() {
	const runtime = await ModelRuntime.create({
		credentials: inMemoryCredentialStore(),
		modelsPath: null,
		allowModelNetwork: false,
	});
	runtime.registerNativeProvider(createTokenWingProvider());
	return runtime;
}

describe("tokenwing engine provider", () => {
	let captured: CapturedRequest[];
	let events: TokenWingEngineEvent[];
	let originalFetch: typeof globalThis.fetch;

	beforeEach(() => {
		resetTokenWingEngineState();
		captured = [];
		events = [];
		onTokenWingEngineEvent((e) => events.push(e));
		originalFetch = globalThis.fetch;
		globalThis.fetch = makeFakeEngine(captured) as typeof globalThis.fetch;
	});

	afterEach(() => {
		globalThis.fetch = originalFetch;
		resetTokenWingEngineState();
		rpcIo.outputLines = [];
		rpcIo.lineHandler = undefined;
	});

	it("stores engine settings per session and applies thinkingSwitch rules", () => {
		setTokenWingEngine("sess-a", { baseUrl: "http://a.test", conversationId: "chat-a" });
		setTokenWingEngine("sess-b", {
			baseUrl: "http://b.test",
			conversationId: "chat-b",
			thinking: { enabled: true, effort: "xhigh" },
		});
		expect(getTokenWingEngine("sess-a")?.conversationId).toBe("chat-a");
		expect(getTokenWingEngine("sess-b")?.baseUrl).toBe("http://b.test");
		expect(getTokenWingEngine("sess-c")).toBeUndefined();
		const settings = getTokenWingEngine("sess-b")!;
		// The app decides per model: kwargs are sent iff set_engine carried a thinking object.
		expect(tokenWingChatTemplateKwargs(settings)).toEqual({
			enable_thinking: true,
			reasoning_effort: "xhigh",
		});
		expect(tokenWingChatTemplateKwargs({ ...settings, thinking: { enabled: false, effort: "low" } })).toEqual({
			enable_thinking: false,
		});
		expect(tokenWingChatTemplateKwargs({ baseUrl: "http://x.test", conversationId: "c" })).toBeUndefined();
	});

	it("restores the latest valid saved settings from session entries and rejects damaged data", () => {
		const custom = (data: unknown) => ({ type: "custom", customType: tokenWingEngineEntryType, data });
		const restored = restoreTokenWingEngine("sess-x", [
			custom({ baseUrl: "http://old.test/", conversationId: "chat-old" }),
			{
				type: "custom",
				customType: "something-else",
				data: { baseUrl: "http://nope.test", conversationId: "nope" },
			},
			custom({
				baseUrl: "http://new.test//",
				conversationId: "chat-new",
				thinking: { enabled: true, effort: "low" },
				maxOutputTokens: 4096,
			}),
		]);
		expect(restored).toBe(true);
		expect(getTokenWingEngine("sess-x")).toEqual({
			baseUrl: "http://new.test",
			conversationId: "chat-new",
			thinking: { enabled: true, effort: "low" },
			maxOutputTokens: 4096,
		});
		// A damaged latest entry falls back to the earlier valid one.
		resetTokenWingEngineState();
		expect(
			restoreTokenWingEngine("sess-y", [
				custom({ baseUrl: "http://old.test", conversationId: "chat-old" }),
				custom({ baseUrl: "http://new.test", conversationId: "chat-new", maxOutputTokens: -1 }),
			]),
		).toBe(true);
		expect(getTokenWingEngine("sess-y")?.conversationId).toBe("chat-old");
		// An explicit clear entry (forks) wins over older saved entries.
		resetTokenWingEngineState();
		expect(
			restoreTokenWingEngine("sess-clear", [
				custom({ baseUrl: "http://old.test", conversationId: "chat-old" }),
				custom(null),
			]),
		).toBe(false);
		expect(getTokenWingEngine("sess-clear")).toBeUndefined();
		// No entry, or only damaged ones: nothing restored.
		resetTokenWingEngineState();
		expect(restoreTokenWingEngine("sess-z", [])).toBe(false);
		expect(restoreTokenWingEngine("sess-z", [custom(null), custom({ baseUrl: "http://x.test" })])).toBe(false);
		expect(
			tokenWingEngineFromEntryData({ baseUrl: "http://x.test", conversationId: "c", thinking: { enabled: "yes" } }),
		).toBeUndefined();
		expect(
			tokenWingEngineFromEntryData({ baseUrl: "http://x.test", conversationId: "c", maxOutputTokens: "many" }),
		).toBeUndefined();
		// Unknown fields (nothing secret) are dropped.
		expect(
			tokenWingEngineFromEntryData({ baseUrl: "http://x.test", conversationId: "c", apiKey: "secret" }),
		).not.toHaveProperty("apiKey");
	});

	it("sends conversation header, engine fields, and thinking kwargs only when set_engine carries thinking", async () => {
		setTokenWingEngine("sess-1", {
			baseUrl: "http://engine.test",
			conversationId: "chat-1",
			thinking: { enabled: true, effort: "xhigh" },
		});
		const runtime = await createRuntime();
		await runtime.refresh({ allowNetwork: true, providers: ["tokenwing"] });
		const qwen = runtime.getModel("tokenwing", "qwen3.8-flash-next")!;
		const result = await runtime.streamSimple(qwen, context, { sessionId: "sess-1" }).result();
		expect(result.stopReason).toBe("stop");
		const post = captured.find((r) => r.method === "POST" && r.url.includes("/chat/completions"))!;
		expect(post.headers["x-conversation-id"]).toBe("chat-1");
		expect(post.body?.timings_per_token).toBe(true);
		expect(post.body?.return_progress).toBe(true);
		expect(post.body?.chat_template_kwargs).toEqual({ enable_thinking: true, reasoning_effort: "xhigh" });
		expect(post.body?.cache_disk_save).toBeUndefined();
		expect(post.body).not.toHaveProperty("cache_disk_opening");

		// The end of the part every chat begins with goes along, so the engine saves it once.
		captured.length = 0;
		const systemPrompt = "Hello.\n\n<docs>\nPaths\n</docs>\n\n<cwd>\n/home/me\n</cwd>";
		await runtime.streamSimple(qwen, { ...context, systemPrompt }, { sessionId: "sess-1" }).result();
		const opened = captured.find((r) => r.method === "POST" && r.url.includes("/chat/completions"))!;
		expect(opened.body?.cache_disk_opening).toEqual(["Hello.\n\n<docs>\nPaths\n</docs>"]);

		// Only the openings: one request per thinking state that writes nothing, and the turn ends by itself.
		setTokenWingEngine("sess-1", {
			baseUrl: "http://engine.test",
			conversationId: "openings",
			openings: [{ enabled: false }, { enabled: true, effort: "low" }],
		});
		captured.length = 0;
		const made = await runtime.streamSimple(qwen, { ...context, systemPrompt }, { sessionId: "sess-1" }).result();
		expect(made.stopReason).toBe("stop");
		expect(made.content).toMatchObject([{ type: "text", text: "ok" }]);
		const bodies = captured
			.filter((r) => r.method === "POST" && r.url.includes("/chat/completions"))
			.map((r) => r.body!);
		expect(bodies.map((b) => b.chat_template_kwargs)).toEqual([
			{ enable_thinking: false },
			{ enable_thinking: true, reasoning_effort: "low" },
		]);
		for (const b of bodies) {
			expect(b).toMatchObject({ n_predict: 0, cache_disk_save: false, stream: false });
			expect(b.cache_disk_opening).toHaveLength(1);
		}

		// Without a thinking object in set_engine, nothing is sent (the Flint case).
		setTokenWingEngine("sess-1", { baseUrl: "http://engine.test", conversationId: "chat-1" });
		captured.length = 0;
		const flint = runtime.getModel("tokenwing", "flint-40b")!;
		await runtime.streamSimple(flint, context, { sessionId: "sess-1" }).result();
		const flintPost = captured.find((r) => r.method === "POST")!;
		expect(flintPost.body?.chat_template_kwargs).toBeUndefined();
	});

	it("sends the model maker's sampling settings from set_engine over Pi's own", async () => {
		const sampling = { temperature: 0.7, top_p: 0.8, top_k: 20, min_p: 0, presence_penalty: 1.5 };
		setTokenWingEngine("sess-1", {
			baseUrl: "http://engine.test",
			conversationId: "chat-1",
			thinking: { enabled: false },
			sampling,
		});
		const runtime = await createRuntime();
		await runtime.refresh({ allowNetwork: true, providers: ["tokenwing"] });
		const qwen = runtime.getModel("tokenwing", "qwen3.8-flash-next")!;
		await runtime.streamSimple(qwen, context, { sessionId: "sess-1", temperature: 0.2 }).result();
		const post = captured.find((r) => r.method === "POST" && r.url.includes("/chat/completions"))!;
		for (const [key, value] of Object.entries(sampling)) expect(post.body?.[key]).toBe(value);

		// Without sampling in set_engine, none is added.
		setTokenWingEngine("sess-1", { baseUrl: "http://engine.test", conversationId: "chat-1" });
		captured.length = 0;
		await runtime.streamSimple(qwen, context, { sessionId: "sess-1" }).result();
		const plain = captured.find((r) => r.method === "POST")!;
		expect(plain.body?.presence_penalty).toBeUndefined();
		expect(plain.body?.top_k).toBeUndefined();
	});

	it("never sends a top-level Pi reasoning field, whatever the Pi thinking level", async () => {
		// The engine rejects a top-level reasoning_effort together with
		// enable_thinking=false in the chat template kwargs. Pi's own thinking
		// level must never reach the wire; only set_engine's kwargs may.
		expect(DEFAULT_THINKING_LEVEL).toBe("off");
		setTokenWingEngine("sess-1", {
			baseUrl: "http://engine.test",
			conversationId: "chat-1",
			thinking: { enabled: false, effort: "low" },
		});
		const runtime = await createRuntime();
		await runtime.refresh({ allowNetwork: true, providers: ["tokenwing"] });
		const model = runtime.getModel("tokenwing", "qwen3.8-flash-next")!;
		for (const reasoning of ["off", "minimal", "low", "medium", "high", "xhigh"] as const) {
			captured.length = 0;
			// "off" is the absence of a reasoning option at this API.
			const reasoningOption = reasoning === "off" ? { sessionId: "sess-1" } : { sessionId: "sess-1", reasoning };
			await runtime.streamSimple(model, context, reasoningOption).result();
			const post = captured.find((r) => r.method === "POST")!;
			expect(post.body, `reasoning=${reasoning}`).not.toHaveProperty("reasoning_effort");
			expect(post.body, `reasoning=${reasoning}`).not.toHaveProperty("reasoning");
			expect(post.body, `reasoning=${reasoning}`).not.toHaveProperty("thinking");
			// The set_engine kwargs reach the engine unchanged.
			expect(post.body?.chat_template_kwargs).toEqual({ enable_thinking: false });
		}

		// Belt and braces: even if a caller's model compat makes Pi emit thinking
		// fields (zai: thinking + reasoning_effort, openrouter: reasoning), the
		// fetch wrapper strips them before the body reaches the engine.
		for (const thinkingFormat of ["zai", "openrouter"] as const) {
			captured.length = 0;
			const oddModel = { ...model, compat: { thinkingFormat } };
			await runtime.streamSimple(oddModel, context, { sessionId: "sess-1", reasoning: "high" }).result();
			const post = captured.find((r) => r.method === "POST")!;
			expect(post.body, `thinkingFormat=${thinkingFormat}`).not.toHaveProperty("reasoning_effort");
			expect(post.body, `thinkingFormat=${thinkingFormat}`).not.toHaveProperty("reasoning");
			expect(post.body, `thinkingFormat=${thinkingFormat}`).not.toHaveProperty("thinking");
			expect(post.body?.chat_template_kwargs).toEqual({ enable_thinking: false });
		}
	});

	it("compaction calls carry no top-level Pi reasoning field and keep the set_engine kwargs", async () => {
		const tempDir = join(
			tmpdir(),
			`pi-tokenwing-compact-reasoning-${Date.now()}-${Math.random().toString(36).slice(2)}`,
		);
		mkdirSync(tempDir, { recursive: true });
		const runtime = await createRuntime();
		const settingsManager = SettingsManager.create(tempDir, tempDir);
		settingsManager.applyOverrides({ compaction: { keepRecentTokens: 1 } });
		const sm = SessionManager.inMemory();
		setTokenWingEngine(sm.getSessionId(), {
			baseUrl: "http://engine.test",
			conversationId: "chat-a",
			thinking: { enabled: true, effort: "xhigh" },
		});
		await runtime.refresh({ allowNetwork: true, providers: ["tokenwing"] });
		const model = runtime.getModel("tokenwing", "qwen3.8-flash-next")!;
		const agent = new Agent({
			initialState: { model, systemPrompt: "Test", tools: [] },
			streamFn: (m, c, o) => runtime.streamSimple(m, c, o),
			sessionId: sm.getSessionId(),
		});
		const session = new AgentSession({
			agent,
			sessionManager: sm,
			settingsManager,
			cwd: tempDir,
			modelRuntime: runtime,
			resourceLoader: createTestResourceLoader(),
		});
		try {
			session.setThinkingLevel("high");
			await session.prompt("first question");
			await session.agent.waitForIdle();
			await session.prompt("second question");
			await session.agent.waitForIdle();
			captured.length = 0;
			const result = await session.compact();
			expect(result.summary).toContain("hello");
			const post = captured.find((r) => r.method === "POST")!;
			expect(post.body).not.toHaveProperty("reasoning_effort");
			expect(post.body).not.toHaveProperty("reasoning");
			expect(post.body).not.toHaveProperty("thinking");
			expect(post.body?.chat_template_kwargs).toEqual({ enable_thinking: true, reasoning_effort: "xhigh" });
			// The summary never saves its state over the chat's saved engine state.
			expect(post.body?.cache_disk_save).toBe(false);
		} finally {
			session.dispose();
			rmSync(tempDir, { recursive: true, force: true });
		}
	});

	it("sends no reply-length cap by default and exactly maxOutputTokens when set_engine gave one", async () => {
		setTokenWingEngine("sess-1", { baseUrl: "http://engine.test", conversationId: "chat-1" });
		const runtime = await createRuntime();
		await runtime.refresh({ allowNetwork: true, providers: ["tokenwing"] });
		const model = runtime.getModel("tokenwing", "flint-40b")!;
		// The model itself no longer carries Pi's old fixed 8192 ceiling.
		expect(model.maxTokens).toBe(model.contextWindow);
		await runtime.streamSimple(model, context, { sessionId: "sess-1" }).result();
		let post = captured.find((r) => r.method === "POST")!;
		expect(post.body).not.toHaveProperty("max_completion_tokens");
		expect(post.body).not.toHaveProperty("max_tokens");

		setTokenWingEngine("sess-1", {
			baseUrl: "http://engine.test",
			conversationId: "chat-1",
			maxOutputTokens: 1234,
		});
		captured.length = 0;
		await runtime.streamSimple(model, context, { sessionId: "sess-1" }).result();
		post = captured.find((r) => r.method === "POST")!;
		expect(post.body?.max_completion_tokens).toBe(1234);
		expect(post.body).not.toHaveProperty("max_tokens");
	});

	it("set_engine vision overrides the /v1/models capability rule for image input", async () => {
		const imageContext = {
			messages: [
				{
					role: "user" as const,
					content: [
						{ type: "text" as const, text: "look at this" },
						{ type: "image" as const, data: "ZmFrZQ==", mimeType: "image/png" },
					],
					timestamp: 0,
				},
			],
		};
		const userParts = (body: Record<string, unknown> | undefined): Array<{ type?: string; text?: string }> => {
			const messages = (body?.messages ?? []) as Array<{ content?: unknown }>;
			const parts: Array<{ type?: string; text?: string }> = [];
			for (const message of messages) {
				if (Array.isArray(message.content)) parts.push(...(message.content as Array<{ type?: string }>));
				else if (typeof message.content === "string") parts.push({ type: "text", text: message.content });
			}
			return parts;
		};
		const sentImage = (body: Record<string, unknown> | undefined): boolean =>
			userParts(body).some((part) => part.type === "image_url");
		const sentPlaceholder = (body: Record<string, unknown> | undefined): boolean =>
			userParts(body).some((part) => part.text?.includes("image omitted: model does not support images") ?? false);

		// vision: true, and /v1/models lists no vision capability: images pass.
		globalThis.fetch = makeFakeEngine(captured, sseBody()) as typeof globalThis.fetch;
		setTokenWingEngine("sess-1", {
			baseUrl: "http://engine.test",
			conversationId: "chat-1",
			vision: true,
		});
		let runtime = await createRuntime();
		await runtime.refresh({ allowNetwork: true, providers: ["tokenwing"] });
		let model = runtime.getModel("tokenwing", "flint-40b")!;
		expect(model.input).toEqual(["text", "image"]);
		captured.length = 0;
		await runtime.streamSimple(model, imageContext, { sessionId: "sess-1" }).result();
		expect(sentImage(captured.find((r) => r.method === "POST")?.body)).toBe(true);

		// vision: false, and /v1/models lists vision: images are replaced.
		globalThis.fetch = makeFakeEngine(captured, sseBody(), ["vision"]) as typeof globalThis.fetch;
		setTokenWingEngine("sess-1", {
			baseUrl: "http://engine.test",
			conversationId: "chat-1",
			vision: false,
		});
		runtime = await createRuntime();
		await runtime.refresh({ allowNetwork: true, providers: ["tokenwing"] });
		model = runtime.getModel("tokenwing", "flint-40b")!;
		expect(model.input).toEqual(["text"]);
		captured.length = 0;
		await runtime.streamSimple(model, imageContext, { sessionId: "sess-1" }).result();
		const replacedPost = captured.find((r) => r.method === "POST")!;
		expect(sentImage(replacedPost.body)).toBe(false);
		expect(sentPlaceholder(replacedPost.body)).toBe(true);

		// vision absent: the /v1/models capability rule decides, both ways.
		globalThis.fetch = makeFakeEngine(captured, sseBody(), ["vision"]) as typeof globalThis.fetch;
		setTokenWingEngine("sess-1", { baseUrl: "http://engine.test", conversationId: "chat-1" });
		runtime = await createRuntime();
		await runtime.refresh({ allowNetwork: true, providers: ["tokenwing"] });
		model = runtime.getModel("tokenwing", "flint-40b")!;
		expect(model.input).toEqual(["text", "image"]);
		captured.length = 0;
		await runtime.streamSimple(model, imageContext, { sessionId: "sess-1" }).result();
		expect(sentImage(captured.find((r) => r.method === "POST")?.body)).toBe(true);

		globalThis.fetch = makeFakeEngine(captured, sseBody()) as typeof globalThis.fetch;
		runtime = await createRuntime();
		await runtime.refresh({ allowNetwork: true, providers: ["tokenwing"] });
		model = runtime.getModel("tokenwing", "flint-40b")!;
		expect(model.input).toEqual(["text"]);
		captured.length = 0;
		await runtime.streamSimple(model, imageContext, { sessionId: "sess-1" }).result();
		const plainPost = captured.find((r) => r.method === "POST")!;
		expect(sentImage(plainPost.body)).toBe(false);
		expect(sentPlaceholder(plainPost.body)).toBe(true);
	});

	it("saved engine settings carry vision and reject a damaged vision value", () => {
		const base = { baseUrl: "http://engine.test", conversationId: "chat-1" };
		expect(tokenWingEngineFromEntryData({ ...base, vision: true })).toEqual({ ...base, vision: true });
		expect(tokenWingEngineFromEntryData({ ...base, vision: false })).toEqual({ ...base, vision: false });
		expect(tokenWingEngineFromEntryData({ ...base, vision: "yes" })).toBeUndefined();
		expect(tokenWingEngineSettingsEqual({ ...base, vision: true }, { ...base, vision: true })).toBe(true);
		expect(tokenWingEngineSettingsEqual({ ...base, vision: true }, { ...base, vision: false })).toBe(false);
		expect(tokenWingEngineSettingsEqual({ ...base, vision: true }, base)).toBe(false);
	});

	it("streams a reply longer than the old 8192 cap without stopping early", async () => {
		const longText = "abcd ".repeat(9000); // ~45k chars, well over 8192 tokens
		globalThis.fetch = makeFakeEngine(captured, longSseBody(longText)) as typeof globalThis.fetch;
		setTokenWingEngine("sess-1", { baseUrl: "http://engine.test", conversationId: "chat-1" });
		const runtime = await createRuntime();
		await runtime.refresh({ allowNetwork: true, providers: ["tokenwing"] });
		const model = runtime.getModel("tokenwing", "flint-40b")!;
		const result = await runtime.streamSimple(model, context, { sessionId: "sess-1" }).result();
		expect(result.stopReason).toBe("stop");
		const text = result.content
			.filter((c): c is Extract<typeof c, { type: "text" }> => c.type === "text")
			.map((c) => c.text)
			.join("");
		expect(text).toBe(longText);
		const post = captured.find((r) => r.method === "POST")!;
		expect(post.body).not.toHaveProperty("max_completion_tokens");
	});

	it("emits progress and final timings engine events", async () => {
		setTokenWingEngine("sess-1", { baseUrl: "http://engine.test", conversationId: "chat-1" });
		const runtime = await createRuntime();
		await runtime.refresh({ allowNetwork: true, providers: ["tokenwing"] });
		const model = runtime.getModel("tokenwing", "flint-40b")!;
		await runtime.streamSimple(model, context, { sessionId: "sess-1" }).result();
		// The response tap finishes asynchronously after the stream result.
		await vi.waitFor(() => expect(events.some((e) => e.type === "engine_timings")).toBe(true));
		const progress = events.filter((e) => e.type === "engine_progress");
		expect(progress).toHaveLength(1);
		expect(progress[0]).toMatchObject({ processed: 5, total: 10, cache: 2, timeMs: 12 });
		const timings = events.filter((e) => e.type === "engine_timings");
		expect(timings).toHaveLength(1);
		expect(timings[0]).toMatchObject({ timings: TIMINGS });
		// Engine events carry the session they belong to.
		expect(progress[0]).toMatchObject({ sessionId: "sess-1" });
		expect(timings[0]).toMatchObject({ sessionId: "sess-1" });
	});

	it("forwards one partial timings event per timed chunk, then the final timings", async () => {
		const chunk = (obj: unknown) => `data: ${JSON.stringify(obj)}\n\n`;
		const timed = (i: number) => ({ predicted_n: i + 1, prompt_n: 10, cache_n: 42 });
		let body = "";
		for (let i = 0; i < 5; i++) {
			body += chunk({
				id: "chatcmpl-1",
				object: "chat.completion.chunk",
				created: 0,
				model: "flint-40b",
				choices: [{ index: 0, delta: { content: `token${i} ` } }],
				timings: timed(i),
			});
		}
		body += chunk({
			id: "chatcmpl-1",
			object: "chat.completion.chunk",
			created: 0,
			model: "flint-40b",
			choices: [{ index: 0, delta: {}, finish_reason: "stop" }],
			usage: { prompt_tokens: 10, completion_tokens: 5, total_tokens: 15 },
		});
		body += "data: [DONE]\n\n";
		globalThis.fetch = makeFakeEngine(captured, body) as typeof globalThis.fetch;
		setTokenWingEngine("sess-1", { baseUrl: "http://engine.test", conversationId: "chat-1" });
		const runtime = await createRuntime();
		await runtime.refresh({ allowNetwork: true, providers: ["tokenwing"] });
		const model = runtime.getModel("tokenwing", "flint-40b")!;
		await runtime.streamSimple(model, context, { sessionId: "sess-1" }).result();
		await vi.waitFor(() => expect(events.some((e) => e.type === "engine_timings")).toBe(true));

		const partials = events.filter((e) => e.type === "engine_timings_partial");
		expect(partials).toHaveLength(5);
		for (let i = 0; i < 5; i++) {
			expect(partials[i]).toMatchObject({
				provider: "tokenwing",
				model: "flint-40b",
				sessionId: "sess-1",
				timings: timed(i),
			});
		}
		const finals = events.filter((e) => e.type === "engine_timings");
		expect(finals).toHaveLength(1);
		expect(finals[0]).toMatchObject({ sessionId: "sess-1", timings: timed(4) });
		// Every partial lands before the final event.
		const finalAt = events.indexOf(finals[0]!);
		for (const partial of partials) expect(events.indexOf(partial)).toBeLessThan(finalAt);
	});

	it("marks side requests with cache_disk_save: false", async () => {
		setTokenWingEngine("sess-1", { baseUrl: "http://engine.test", conversationId: "chat-1" });
		const runtime = await createRuntime();
		await runtime.refresh({ allowNetwork: true, providers: ["tokenwing"] });
		const model = runtime.getModel("tokenwing", "flint-40b")!;
		await runtime.streamSimple(model, context, asTokenWingSideRequest({ sessionId: "sess-1" })).result();
		const post = captured.find((r) => r.method === "POST")!;
		expect(post.body?.cache_disk_save).toBe(false);
	});

	it("reads the running context from meta.n_ctx, not the trained length", async () => {
		setTokenWingEngine("sess-1", { baseUrl: "http://engine.test", conversationId: "chat-1" });
		const runtime = await createRuntime();
		await runtime.refresh({ allowNetwork: true, providers: ["tokenwing"] });
		// flint: meta.n_ctx 32768 vs meta.n_ctx_train 131072 in the fake above.
		expect(runtime.getModel("tokenwing", "flint-40b")?.contextWindow).toBe(32768);
		expect(runtime.getModel("tokenwing", "flint-40b")?.maxTokens).toBe(32768);
		expect(runtime.getModel("tokenwing", "qwen3.8-flash-next")?.contextWindow).toBe(131072);
		expect(captured.some((r) => r.url.includes("/props"))).toBe(false);
	});

	it("falls back to /props n_ctx when /v1/models has no meta.n_ctx", async () => {
		const seen: string[] = [];
		globalThis.fetch = (async (input: string | URL | Request) => {
			const url = typeof input === "string" ? input : input instanceof URL ? input.href : input.url;
			seen.push(url);
			if (url.includes("/v1/models")) {
				return Response.json({
					object: "list",
					data: [{ id: "flint-40b", meta: { n_ctx_train: 131072 } }],
				});
			}
			if (url.includes("/props")) {
				return Response.json({ default_generation_settings: { params: {}, n_ctx: 49152 }, total_slots: 1 });
			}
			return new Response(sseBody(), { status: 200, headers: { "Content-Type": "text/event-stream" } });
		}) as typeof globalThis.fetch;
		setTokenWingEngine("sess-1", { baseUrl: "http://engine.test", conversationId: "chat-1" });
		const runtime = await createRuntime();
		await runtime.refresh({ allowNetwork: true, providers: ["tokenwing"] });
		expect(seen.some((u) => u.includes("/props"))).toBe(true);
		expect(runtime.getModel("tokenwing", "flint-40b")?.contextWindow).toBe(49152);
	});

	it("errors clearly instead of guessing 32768 when neither meta.n_ctx nor /props reports a context", async () => {
		globalThis.fetch = (async (input: string | URL | Request) => {
			const url = typeof input === "string" ? input : input instanceof URL ? input.href : input.url;
			if (url.includes("/v1/models")) {
				return Response.json({ object: "list", data: [{ id: "flint-40b" }] });
			}
			if (url.includes("/props")) {
				return Response.json({ total_slots: 1 });
			}
			return new Response(sseBody(), { status: 200, headers: { "Content-Type": "text/event-stream" } });
		}) as typeof globalThis.fetch;
		setTokenWingEngine("sess-1", { baseUrl: "http://engine.test", conversationId: "chat-1" });
		const runtime = await createRuntime();
		const result = await runtime.refresh({ allowNetwork: true, providers: ["tokenwing"] });
		const error = result.errors.get("tokenwing");
		expect(error?.message).toContain("did not report a context size");
		expect(error?.message).toContain("meta.n_ctx");
		expect(error?.message).toContain("/props");
		expect(runtime.getModel("tokenwing", "flint-40b")).toBeUndefined();
	});

	it("fails with a clear message when no engine is set for the session", async () => {
		setTokenWingEngine("sess-a", { baseUrl: "http://a.test", conversationId: "chat-a" });
		setTokenWingEngine("sess-b", { baseUrl: "http://b.test", conversationId: "chat-b" });
		const runtime = await createRuntime();
		const model: Model<"openai-completions"> = {
			id: "flint-40b",
			name: "Flint",
			api: "openai-completions",
			provider: "tokenwing",
			baseUrl: "http://engine.test",
			reasoning: true,
			input: ["text"],
			cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
			contextWindow: 32768,
			maxTokens: 8192,
		};
		const result = await runtime.streamSimple(model, context, { sessionId: "sess-unknown" }).result();
		expect(result.stopReason).toBe("error");
		expect(result.errorMessage).toContain("set_engine");
		expect(captured.some((r) => r.url.includes("/chat/completions"))).toBe(false);
	});

	it("sends the stop DELETE for the chat when the request is aborted", async () => {
		setTokenWingEngine("sess-1", { baseUrl: "http://engine.test", conversationId: "chat-9" });
		const runtime = await createRuntime();
		await runtime.refresh({ allowNetwork: true, providers: ["tokenwing"] });
		const model = runtime.getModel("tokenwing", "flint-40b")!;

		const delayedFetch: typeof globalThis.fetch = async (input, init) => {
			const url = typeof input === "string" ? input : input instanceof URL ? input.href : input.url;
			const method = (init?.method ?? "GET").toUpperCase();
			captured.push({ method, url, headers: {}, body: undefined });
			if (method === "DELETE") return new Response(null, { status: 200 });
			if (url.includes("/v1/models"))
				return Response.json({ data: [{ id: "flint-40b", meta: { n_ctx: 32768, n_ctx_train: 131072 } }] });
			const stream = new ReadableStream<Uint8Array>({
				start(controller) {
					controller.enqueue(
						new TextEncoder().encode(
							`data: ${JSON.stringify({ id: "c1", object: "chat.completion.chunk", created: 0, model: "flint-40b", choices: [{ index: 0, delta: { content: "partial" } }] })}\n\n`,
						),
					);
				},
			});
			return new Response(stream, { status: 200, headers: { "Content-Type": "text/event-stream" } });
		};

		const controller = new AbortController();
		const stream = runtime.streamSimple(model, context, {
			sessionId: "sess-1",
			signal: controller.signal,
			fetch: delayedFetch,
		});
		const iterator = stream[Symbol.asyncIterator]();
		const first = await iterator.next();
		expect(first.done).toBe(false);
		controller.abort();
		await vi.waitFor(() =>
			expect(captured.some((r) => r.method === "DELETE" && r.url.includes("/v1/stream?conv_id=chat-9"))).toBe(true),
		);
		await iterator.return?.();
	});

	it("keeps sending the stop DELETE until a late-registering engine request is cancelled", async () => {
		setTokenWingEngine("sess-1", { baseUrl: "http://engine.test", conversationId: "chat-late" });
		const runtime = await createRuntime();
		await runtime.refresh({ allowNetwork: true, providers: ["tokenwing"] });
		const model = runtime.getModel("tokenwing", "flint-40b")!;

		// Stand-in engine: registers the request 400ms after the POST, so a
		// DELETE sent on an immediate abort arrives before registration and
		// cancels nothing. Only a DELETE after registration cancels it.
		let registered = false;
		let cancelled = false;
		let missedDeletes = 0;
		let deleteCount = 0;
		let streamController: ReadableStreamDefaultController<Uint8Array> | undefined;
		const lateFetch: typeof globalThis.fetch = async (input, init) => {
			const url = typeof input === "string" ? input : input instanceof URL ? input.href : input.url;
			const method = (init?.method ?? "GET").toUpperCase();
			if (method === "DELETE") {
				deleteCount++;
				if (!registered) missedDeletes++;
				else {
					cancelled = true;
					try {
						streamController?.error(new Error("cancelled by DELETE"));
					} catch {
						// Already closed.
					}
				}
				return new Response(null, { status: 200 });
			}
			if (url.includes("/v1/models")) {
				return Response.json({ data: [{ id: "flint-40b", meta: { n_ctx: 32768, n_ctx_train: 131072 } }] });
			}
			const stream = new ReadableStream<Uint8Array>({
				start(controller) {
					streamController = controller;
					controller.enqueue(
						new TextEncoder().encode(
							`data: ${JSON.stringify({ id: "c1", object: "chat.completion.chunk", created: 0, model: "flint-40b", choices: [{ index: 0, delta: { content: "partial" } }] })}\n\n`,
						),
					);
					setTimeout(() => {
						registered = true;
					}, 400);
				},
			});
			return new Response(stream, { status: 200, headers: { "Content-Type": "text/event-stream" } });
		};

		const controller = new AbortController();
		const stream = runtime.streamSimple(model, context, {
			sessionId: "sess-1",
			signal: controller.signal,
			fetch: lateFetch,
		});
		const iterator = stream[Symbol.asyncIterator]();
		const first = await iterator.next();
		expect(first.done).toBe(false);
		// Abort long before the engine registers the request (~400ms).
		controller.abort();
		await vi.waitFor(() => expect(cancelled).toBe(true), { timeout: 5000, interval: 50 });
		expect(missedDeletes).toBeGreaterThanOrEqual(1);
		expect(deleteCount).toBeGreaterThanOrEqual(2);
		// Drain to completion so nothing dangles.
		for (let i = 0; i < 10; i++) {
			const next = await iterator.next();
			if (next.done) break;
		}
	});

	it("the stop of an aborted request never cancels the chat's next request", async () => {
		setTokenWingEngine("sess-1", { baseUrl: "http://engine.test", conversationId: "chat-next" });
		const runtime = await createRuntime();
		await runtime.refresh({ allowNetwork: true, providers: ["tokenwing"] });
		const model = runtime.getModel("tokenwing", "flint-40b")!;

		// The second request (a Resume or a new message right after a Pause) starts 300ms after the first was
		// aborted, well inside the repeated stop's window: no DELETE may reach the engine after it was sent.
		let posts = 0;
		let deletesAfterSecond = 0;
		const chunk = (text: string) =>
			new TextEncoder().encode(
				`data: ${JSON.stringify({ id: "c1", object: "chat.completion.chunk", created: 0, model: "flint-40b", choices: [{ index: 0, delta: { content: text } }] })}\n\n`,
			);
		const fetchStandIn: typeof globalThis.fetch = async (input, init) => {
			const url = typeof input === "string" ? input : input instanceof URL ? input.href : input.url;
			const method = (init?.method ?? "GET").toUpperCase();
			if (method === "DELETE") {
				if (posts >= 2) deletesAfterSecond++;
				return new Response(null, { status: 200 });
			}
			if (url.includes("/v1/models")) {
				return Response.json({ data: [{ id: "flint-40b", meta: { n_ctx: 32768, n_ctx_train: 131072 } }] });
			}
			// (an older engine, which cannot finish a reply)
			if (url.endsWith("/control")) return Response.json({ error: {} }, { status: 400 });
			posts++;
			const second = posts === 2;
			const stream = new ReadableStream<Uint8Array>({
				start(controller) {
					controller.enqueue(chunk(second ? "continued" : "partial"));
					if (second) {
						setTimeout(() => {
							controller.enqueue(
								new TextEncoder().encode(
									`data: ${JSON.stringify({ id: "c1", object: "chat.completion.chunk", created: 0, model: "flint-40b", choices: [{ index: 0, delta: {}, finish_reason: "stop" }] })}\n\ndata: [DONE]\n\n`,
								),
							);
							controller.close();
						}, 1500);
					}
				},
			});
			return new Response(stream, { status: 200, headers: { "Content-Type": "text/event-stream" } });
		};

		const firstController = new AbortController();
		const first = runtime.streamSimple(model, context, {
			sessionId: "sess-1",
			signal: firstController.signal,
			fetch: fetchStandIn,
		});
		const firstIterator = first[Symbol.asyncIterator]();
		expect((await firstIterator.next()).done).toBe(false);
		firstController.abort();
		await firstIterator.return?.();
		await new Promise((resolve) => setTimeout(resolve, 300));

		const second = runtime.streamSimple(model, context, { sessionId: "sess-1", fetch: fetchStandIn });
		const message = await second.result();
		expect(posts).toBe(2);
		expect(message.errorMessage).toBeUndefined();
		expect(message.stopReason).toBe("stop");
		expect(deletesAfterSecond).toBe(0);
	});

	it("a reply stopped while it is written ends with every word the engine wrote, and nothing is cut", async () => {
		setTokenWingEngine("sess-1", { baseUrl: "http://engine.test", conversationId: "chat-end" });
		const runtime = await createRuntime();
		await runtime.refresh({ allowNetwork: true, providers: ["tokenwing"] });
		const model = runtime.getModel("tokenwing", "flint-40b")!;
		const chunk = (choice: object) =>
			new TextEncoder().encode(
				`data: ${JSON.stringify({ id: "c7", object: "chat.completion.chunk", created: 0, model: "flint-40b", choices: [{ index: 0, ...choice }] })}\n\n`,
			);
		let deletes = 0;
		let finished: unknown;
		let out: ReadableStreamDefaultController<Uint8Array> | undefined;
		const engine: typeof globalThis.fetch = async (input, init) => {
			const url = String(input);
			if (init?.method === "DELETE") {
				deletes++;
				return new Response(null, { status: 200 });
			}
			if (url.endsWith("/control")) {
				finished = JSON.parse(String(init?.body));
				setTimeout(() => {
					out?.enqueue(chunk({ delta: { content: " last words" } }));
					out?.enqueue(chunk({ delta: {}, finish_reason: "length" }));
					out?.enqueue(new TextEncoder().encode("data: [DONE]\n\n"));
					out?.close();
				}, 50);
				return Response.json({ success: true });
			}
			const stream = new ReadableStream<Uint8Array>({
				start(controller) {
					out = controller;
					controller.enqueue(chunk({ delta: { content: "The" } }));
				},
			});
			init?.signal?.addEventListener("abort", () => out?.error(new Error("cut")), { once: true });
			return new Response(stream, { status: 200, headers: { "Content-Type": "text/event-stream" } });
		};
		const controller = new AbortController();
		const stream = runtime.streamSimple(model, context, {
			sessionId: "sess-1",
			signal: controller.signal,
			fetch: engine,
		});
		const iterator = stream[Symbol.asyncIterator]();
		for (let step = await iterator.next(); step.value?.type !== "text_delta"; ) step = await iterator.next();
		controller.abort();
		const message = await stream.result();
		expect(finished).toEqual({ id: "c7", action: "finish" });
		expect([message.stopReason, message.content]).toMatchObject([
			"aborted",
			[{ type: "text", text: "The last words" }],
		]);
		expect(deletes).toBe(0);
	});

	it("a reply stopped inside a tool call keeps what the model wrote, as it wrote it", async () => {
		setTokenWingEngine("sess-1", { baseUrl: "http://engine.test", conversationId: "chat-half" });
		const runtime = await createRuntime();
		await runtime.refresh({ allowNetwork: true, providers: ["tokenwing"] });
		const model = runtime.getModel("tokenwing", "flint-40b")!;
		const chunk = (choice: object) =>
			new TextEncoder().encode(
				`data: ${JSON.stringify({ id: "c8", object: "chat.completion.chunk", created: 0, model: "flint-40b", choices: [{ index: 0, ...choice }] })}\n\n`,
			);
		const half =
			"Here it is.\n<tool_call>\n<function=write>\n<parameter=path>\na.txt\n</parameter>\n<parameter=content>\none\ntw";
		let out: ReadableStreamDefaultController<Uint8Array> | undefined;
		const engine: typeof globalThis.fetch = async (input) => {
			if (String(input).endsWith("/control")) {
				setTimeout(() => {
					out?.enqueue(chunk({ delta: {}, finish_reason: "length" }));
					out?.close();
				}, 20);
				return Response.json({ success: true, text: `A file then.</think>${half}` });
			}
			const stream = new ReadableStream<Uint8Array>({
				start(controller) {
					out = controller;
					controller.enqueue(chunk({ delta: { reasoning_content: "A file then." } }));
					controller.enqueue(chunk({ delta: { content: "Here it is." } }));
					controller.enqueue(
						chunk({
							delta: {
								tool_calls: [
									{
										index: 0,
										id: "t1",
										type: "function",
										function: { name: "write", arguments: '{"path":"a.txt","content":"one' },
									},
								],
							},
						}),
					);
				},
			});
			return new Response(stream, { status: 200, headers: { "Content-Type": "text/event-stream" } });
		};
		const controller = new AbortController();
		const stream = runtime.streamSimple(model, context, {
			sessionId: "sess-1",
			signal: controller.signal,
			fetch: engine,
		});
		const iterator = stream[Symbol.asyncIterator]();
		for (let step = await iterator.next(); step.value?.type !== "toolcall_delta"; ) step = await iterator.next();
		controller.abort();
		const message = await stream.result();
		expect([message.stopReason, message.cutText]).toEqual(["aborted", half]);
		expect(message.content.map((b) => b.type)).toEqual(["thinking", "text", "toolCall"]);
	});

	it("continues from written text via /apply-template + /completion", async () => {
		const result = await continueFromWrittenText({
			baseUrl: "http://engine.test",
			messages: [{ role: "user", content: "hi", timestamp: 0 }],
			written: "partial think",
			added: " + more",
			conversationId: "chat-1",
			fetchFn: makeFakeEngine(captured) as typeof globalThis.fetch,
		});
		expect(result.text).toBe("continued");
		expect(result.timings).toMatchObject({ cache_n: 42, prompt_n: 3 });
		const templ = captured.find((r) => r.url.includes("/apply-template"))!;
		expect(templ.body?.messages).toEqual([{ role: "user", content: "hi", timestamp: 0 }]);
		const completion = captured.find((r) => r.url.endsWith("/completion"))!;
		expect(completion.body?.prompt).toBe("<templated>partial think + more");
		expect(completion.headers["x-conversation-id"]).toBe("chat-1");
	});

	it("sends continue_final_message only when asked, and keeps a thinking-only trailing assistant", async () => {
		setTokenWingEngine("sess-1", { baseUrl: "http://engine.test", conversationId: "chat-1" });
		const runtime = await createRuntime();
		await runtime.refresh({ allowNetwork: true, providers: ["tokenwing"] });
		const model = runtime.getModel("tokenwing", "qwen3.8-flash-next")!;
		const continuationContext = {
			messages: [
				{ role: "user" as const, content: "hi", timestamp: 0 },
				{
					role: "assistant" as const,
					content: [
						{ type: "thinking" as const, thinking: "partial thought", thinkingSignature: "reasoning_content" },
					],
					api: "openai-completions",
					provider: "tokenwing",
					model: "qwen3.8-flash-next",
					usage: {
						input: 0,
						output: 0,
						cacheRead: 0,
						cacheWrite: 0,
						totalTokens: 0,
						cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 },
					},
					stopReason: "stop" as const,
					timestamp: 1,
				},
			],
		};
		await runtime
			.streamSimple(model, continuationContext as never, {
				sessionId: "sess-1",
				continueFinalMessage: "reasoning_content",
			})
			.result();
		const post = captured.find((r) => r.method === "POST" && r.url.includes("/chat/completions"))!;
		expect(post.body?.continue_final_message).toBe("reasoning_content");
		expect(post.body?.add_generation_prompt).toBe(false);
		const sentMessages = post.body?.messages as Array<Record<string, unknown>> | undefined;
		expect(sentMessages?.[sentMessages.length - 1]?.reasoning_content).toContain("partial thought");

		captured.length = 0;
		await runtime.streamSimple(model, context, { sessionId: "sess-1" }).result();
		const plainPost = captured.find((r) => r.method === "POST" && r.url.includes("/chat/completions"))!;
		expect(plainPost.body).not.toHaveProperty("continue_final_message");
		expect(plainPost.body).not.toHaveProperty("add_generation_prompt");
	});

	it("binds the engine for the current session over RPC set_engine", async () => {
		setTokenWingEngine("sess-1", { baseUrl: "http://engine.test", conversationId: "chat-1" });
		const tempDir = join(tmpdir(), `pi-tokenwing-rpc-${Date.now()}-${Math.random().toString(36).slice(2)}`);
		mkdirSync(tempDir, { recursive: true });
		const runtime = await createRuntime();
		const model: Model<"openai-completions"> = {
			id: "flint-40b",
			name: "Flint",
			api: "openai-completions",
			provider: "tokenwing",
			baseUrl: "http://engine.test",
			reasoning: true,
			input: ["text"],
			cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
			contextWindow: 32768,
			maxTokens: 8192,
		};
		const sessionManager = SessionManager.inMemory();
		const agent = new Agent({
			initialState: { model, systemPrompt: "Test", tools: [] },
			streamFn: (m, c, o) => runtime.streamSimple(m, c, o),
			sessionId: sessionManager.getSessionId(),
		});
		const session = new AgentSession({
			agent,
			sessionManager,
			settingsManager: SettingsManager.create(tempDir, tempDir),
			cwd: tempDir,
			modelRuntime: runtime,
			resourceLoader: createTestResourceLoader(),
		});
		const runtimeHost = {
			session,
			newSession: vi.fn(async () => ({ cancelled: true })),
			switchSession: vi.fn(async () => ({ cancelled: true })),
			fork: vi.fn(async () => ({ cancelled: true, selectedText: "" })),
			dispose: vi.fn(async () => {}),
			setRebindSession: vi.fn(),
		} as unknown as AgentSessionRuntime;
		try {
			void runRpcMode(runtimeHost);
			await vi.waitFor(() => expect(rpcIo.lineHandler).toBeDefined());
			rpcIo.lineHandler!(
				JSON.stringify({
					id: "se-1",
					type: "set_engine",
					baseUrl: "http://engine.test",
					conversationId: "rpc-chat",
					thinking: { enabled: true, effort: "low" },
					maxOutputTokens: 4096,
					vision: true,
				}),
			);
			await vi.waitFor(() => {
				const lines = rpcIo.outputLines.flatMap((l) => l.split("\n")).filter((l) => l.trim());
				const response = lines.map((l) => JSON.parse(l)).find((r) => r.id === "se-1");
				expect(response?.success).toBe(true);
				expect(response?.data?.models).toContain("flint-40b");
			});
			expect(getTokenWingEngine(session.sessionId)?.conversationId).toBe("rpc-chat");
			expect(getTokenWingEngine(session.sessionId)?.thinking).toEqual({ enabled: true, effort: "low" });
			expect(getTokenWingEngine(session.sessionId)?.maxOutputTokens).toBe(4096);
			expect(getTokenWingEngine(session.sessionId)?.vision).toBe(true);
			// A non-boolean vision is refused and the previous settings stay.
			const beforeVision = rpcIo.outputLines.length;
			rpcIo.lineHandler!(
				JSON.stringify({
					id: "se-bad-vision",
					type: "set_engine",
					baseUrl: "http://engine.test",
					conversationId: "rpc-chat",
					vision: "yes",
				}),
			);
			await vi.waitFor(() => {
				const lines = rpcIo.outputLines
					.slice(beforeVision)
					.flatMap((l) => l.split("\n"))
					.filter((l) => l.trim());
				const response = lines.map((l) => JSON.parse(l)).find((r) => r.id === "se-bad-vision");
				expect(response?.success).toBe(false);
				expect(response?.error).toContain("vision");
			});
			expect(getTokenWingEngine(session.sessionId)?.vision).toBe(true);
			// A non-positive cap is refused and the previous settings stay.
			const before = rpcIo.outputLines.length;
			rpcIo.lineHandler!(
				JSON.stringify({
					id: "se-bad",
					type: "set_engine",
					baseUrl: "http://engine.test",
					conversationId: "rpc-chat",
					maxOutputTokens: -5,
				}),
			);
			await vi.waitFor(() => {
				const lines = rpcIo.outputLines
					.slice(before)
					.flatMap((l) => l.split("\n"))
					.filter((l) => l.trim());
				const response = lines.map((l) => JSON.parse(l)).find((r) => r.id === "se-bad");
				expect(response?.success).toBe(false);
				expect(response?.error).toContain("maxOutputTokens");
			});
			expect(getTokenWingEngine(session.sessionId)?.maxOutputTokens).toBe(4096);
			// Re-sending identical settings does not append another saved entry;
			// changed settings append one and become the restored binding.
			const savedEntries = () =>
				session.sessionManager
					.getEntries()
					.filter((e) => e.type === "custom" && e.customType === tokenWingEngineEntryType);
			expect(savedEntries()).toHaveLength(1);
			rpcIo.lineHandler!(
				JSON.stringify({
					id: "se-again",
					type: "set_engine",
					baseUrl: "http://engine.test",
					conversationId: "rpc-chat",
					thinking: { enabled: true, effort: "low" },
					maxOutputTokens: 4096,
					vision: true,
				}),
			);
			await vi.waitFor(() => {
				const lines = rpcIo.outputLines.flatMap((l) => l.split("\n")).filter((l) => l.trim());
				const response = lines.map((l) => JSON.parse(l)).find((r) => r.id === "se-again");
				expect(response?.success).toBe(true);
			});
			expect(savedEntries()).toHaveLength(1);
			rpcIo.lineHandler!(
				JSON.stringify({
					id: "se-changed",
					type: "set_engine",
					baseUrl: "http://engine.test",
					conversationId: "rpc-chat-2",
					thinking: { enabled: true, effort: "low" },
					maxOutputTokens: 4096,
					vision: true,
				}),
			);
			await vi.waitFor(() => {
				const lines = rpcIo.outputLines.flatMap((l) => l.split("\n")).filter((l) => l.trim());
				const response = lines.map((l) => JSON.parse(l)).find((r) => r.id === "se-changed");
				expect(response?.success).toBe(true);
			});
			expect(savedEntries()).toHaveLength(2);
			resetTokenWingEngineState();
			expect(restoreTokenWingEngine(session.sessionId, session.sessionManager.getEntries())).toBe(true);
			expect(getTokenWingEngine(session.sessionId)?.conversationId).toBe("rpc-chat-2");
			expect(getTokenWingEngine(session.sessionId)?.vision).toBe(true);
		} finally {
			session.dispose();
			rmSync(tempDir, { recursive: true, force: true });
		}
	});

	it("never falls back to another session's engine when only one is bound", async () => {
		setTokenWingEngine("sess-a", { baseUrl: "http://engine.test", conversationId: "chat-a" });
		const runtime = await createRuntime();
		await runtime.refresh({ allowNetwork: true, providers: ["tokenwing"] });
		const model = runtime.getModel("tokenwing", "flint-40b")!;
		for (const sessionId of ["sess-b", undefined]) {
			captured.length = 0;
			const result = await runtime.streamSimple(model, context, { sessionId }).result();
			expect(result.stopReason).toBe("error");
			expect(result.errorMessage).toContain("TokenWing engine is not set");
			expect(captured.some((r) => r.method === "POST")).toBe(false);
		}
		// The bound session itself still streams with its own conversation id.
		const ok = await runtime.streamSimple(model, context, { sessionId: "sess-a" }).result();
		expect(ok.stopReason).toBe("stop");
		expect(captured.find((r) => r.method === "POST")?.headers["x-conversation-id"]).toBe("chat-a");
	});

	it("compaction uses the chat's own engine binding when two chats are bound", async () => {
		const tempDir = join(tmpdir(), `pi-tokenwing-compact-${Date.now()}-${Math.random().toString(36).slice(2)}`);
		mkdirSync(tempDir, { recursive: true });
		const runtime = await createRuntime();
		const settingsManager = SettingsManager.create(tempDir, tempDir);
		settingsManager.applyOverrides({ compaction: { keepRecentTokens: 1 } });
		const sm = SessionManager.inMemory();
		// Bind before refresh: the provider only counts as configured once an
		// engine is active (auth resolve reads the last-set settings).
		setTokenWingEngine(sm.getSessionId(), { baseUrl: "http://engine.test", conversationId: "chat-a" });
		setTokenWingEngine("sess-other", { baseUrl: "http://engine.test", conversationId: "chat-other" });
		await runtime.refresh({ allowNetwork: true, providers: ["tokenwing"] });
		const model = runtime.getModel("tokenwing", "flint-40b")!;
		const agent = new Agent({
			initialState: { model, systemPrompt: "Test", tools: [] },
			streamFn: (m, c, o) => runtime.streamSimple(m, c, o),
			sessionId: sm.getSessionId(),
		});
		const session = new AgentSession({
			agent,
			sessionManager: sm,
			settingsManager,
			cwd: tempDir,
			modelRuntime: runtime,
			resourceLoader: createTestResourceLoader(),
		});
		try {
			await session.prompt("first question");
			await session.agent.waitForIdle();
			await session.prompt("second question");
			await session.agent.waitForIdle();
			captured.length = 0;
			const result = await session.compact();
			expect(result.summary).toContain("hello");
			const post = captured.find((r) => r.method === "POST")!;
			expect(post.headers["x-conversation-id"]).toBe("chat-a");
		} finally {
			session.dispose();
			rmSync(tempDir, { recursive: true, force: true });
		}
	});

	it("restores saved engine settings after a restart + switch_session, without a new set_engine", async () => {
		const flintModel: Model<"openai-completions"> = {
			id: "flint-40b",
			name: "Flint",
			api: "openai-completions",
			provider: "tokenwing",
			baseUrl: "http://engine.test",
			reasoning: true,
			input: ["text"],
			cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
			contextWindow: 32768,
			maxTokens: 32768,
		};
		const unknownModel: Model<"openai-completions"> = {
			...flintModel,
			id: "unknown",
			name: "unknown",
			provider: "unknown",
			baseUrl: "",
			reasoning: false,
			contextWindow: 0,
			maxTokens: 0,
		};
		const tempDir = join(tmpdir(), `pi-tokenwing-restart-${Date.now()}-${Math.random().toString(36).slice(2)}`);
		const sessionsDir = join(tempDir, "sessions");
		mkdirSync(sessionsDir, { recursive: true });
		const makeSession = (sm: SessionManager, runtime: ModelRuntime, model: Model<"openai-completions">) => {
			const agent = new Agent({
				initialState: { model, systemPrompt: "Test", tools: [] },
				streamFn: (m, c, o) => runtime.streamSimple(m, c, o),
				sessionId: sm.getSessionId(),
			});
			return new AgentSession({
				agent,
				sessionManager: sm,
				settingsManager: SettingsManager.create(tempDir, tempDir),
				cwd: tempDir,
				modelRuntime: runtime,
				resourceLoader: createTestResourceLoader(),
			});
		};
		const parsedLines = () =>
			rpcIo.outputLines
				.flatMap((l) => l.split("\n"))
				.filter((l) => l.trim())
				.map((l) => {
					try {
						return JSON.parse(l) as Record<string, unknown>;
					} catch {
						return null;
					}
				})
				.filter((r): r is Record<string, unknown> => r !== null);
		const waitForResponse = async (id: string) => {
			await vi.waitFor(() => {
				const response = parsedLines().find((r) => r.type === "response" && r.id === id);
				expect(response, `${id} response missing`).toBeDefined();
				expect(response?.success, `${id}: ${JSON.stringify(response)}`).toBe(true);
			});
		};
		const assistantEnds = () =>
			parsedLines().filter(
				(r) => r.type === "message_end" && (r.message as Record<string, unknown> | undefined)?.role === "assistant",
			);
		const sessions: AgentSession[] = [];
		try {
			// Phase 1: bind the engine over RPC on a file-backed session and chat once
			// (the first message flushes the session file, custom entry included).
			const runtime1 = await createRuntime();
			const smA = SessionManager.create(tempDir, sessionsDir);
			const sessionA = makeSession(smA, runtime1, flintModel);
			sessions.push(sessionA);
			const host1 = {
				session: sessionA,
				newSession: vi.fn(async () => ({ cancelled: true })),
				switchSession: vi.fn(async () => ({ cancelled: true })),
				fork: vi.fn(async () => ({ cancelled: true, selectedText: "" })),
				dispose: vi.fn(async () => {}),
				setRebindSession: vi.fn(),
				takeUnreportedDiagnostics: vi.fn(() => []),
			} as unknown as AgentSessionRuntime;
			void runRpcMode(host1);
			await vi.waitFor(() => expect(rpcIo.lineHandler).toBeDefined());
			rpcIo.lineHandler!(
				JSON.stringify({
					id: "se1",
					type: "set_engine",
					baseUrl: "http://engine.test/",
					conversationId: "chat-restored",
					thinking: { enabled: true, effort: "low" },
					maxOutputTokens: 4096,
				}),
			);
			await waitForResponse("se1");
			rpcIo.lineHandler!(
				JSON.stringify({ id: "sm1", type: "set_model", provider: "tokenwing", modelId: "flint-40b" }),
			);
			await waitForResponse("sm1");
			rpcIo.lineHandler!(JSON.stringify({ id: "p1", type: "prompt", message: "hello phase1" }));
			await vi.waitFor(() => {
				const end = assistantEnds().at(-1);
				const message = end?.message as Record<string, unknown> | undefined;
				expect(message?.stopReason).toBe("stop");
			});
			const files = readdirSync(sessionsDir);
			expect(files).toHaveLength(1);
			const fileA = join(sessionsDir, files[0]!);
			expect(existsSync(fileA)).toBe(true);
			const saved = smA.getEntries().find((e) => e.type === "custom" && e.customType === tokenWingEngineEntryType);
			expect(saved?.type === "custom" ? saved.data : undefined).toEqual({
				baseUrl: "http://engine.test",
				conversationId: "chat-restored",
				thinking: { enabled: true, effort: "low" },
				maxOutputTokens: 4096,
			});
			sessionA.dispose();

			// Phase 2: fresh process memory (state reset), boot on a different chat,
			// then switch_session back to the saved chat.
			resetTokenWingEngineState();
			rpcIo.outputLines = [];
			rpcIo.lineHandler = undefined;
			captured.length = 0;
			const runtime2 = await createRuntime();
			const sessionB = makeSession(SessionManager.inMemory(), runtime2, flintModel);
			const sessionA2 = makeSession(SessionManager.open(fileA, sessionsDir), runtime2, unknownModel);
			sessions.push(sessionB, sessionA2);
			let rebind2: (() => Promise<void>) | undefined;
			const host2 = {
				session: sessionB,
				newSession: vi.fn(async () => ({ cancelled: true })),
				switchSession: vi.fn(async () => {
					(host2 as unknown as { session: AgentSession }).session = sessionA2;
					await rebind2?.();
					return { cancelled: false };
				}),
				fork: vi.fn(async () => ({ cancelled: true, selectedText: "" })),
				dispose: vi.fn(async () => {}),
				setRebindSession: vi.fn((cb: () => Promise<void>) => {
					rebind2 = cb;
				}),
				takeUnreportedDiagnostics: vi.fn(() => []),
			} as unknown as AgentSessionRuntime;
			void runRpcMode(host2);
			await vi.waitFor(() => expect(rpcIo.lineHandler).toBeDefined());
			expect(getTokenWingEngine(sessionA2.sessionId)).toBeUndefined();

			// A chat with no saved settings still fails with the clear set_engine message.
			// (Two unrelated settings exist so auth resolves and the single-engine
			// fallback cannot mask the missing per-session binding.)
			setTokenWingEngine("other-1", { baseUrl: "http://engine.test", conversationId: "chat-other-1" });
			setTokenWingEngine("other-2", { baseUrl: "http://engine.test", conversationId: "chat-other-2" });
			rpcIo.lineHandler!(JSON.stringify({ id: "pb", type: "prompt", message: "hello from B" }));
			await vi.waitFor(() => {
				const end = assistantEnds().at(-1);
				const message = end?.message as Record<string, unknown> | undefined;
				expect(message?.errorMessage).toContain("TokenWing engine is not set");
			});
			expect(captured.some((r) => r.method === "POST")).toBe(false);

			// Switch back: settings (and the model) restore from the session file.
			rpcIo.lineHandler!(JSON.stringify({ id: "sw1", type: "switch_session", sessionPath: fileA }));
			await waitForResponse("sw1");
			expect(getTokenWingEngine(sessionA2.sessionId)).toEqual({
				baseUrl: "http://engine.test",
				conversationId: "chat-restored",
				thinking: { enabled: true, effort: "low" },
				maxOutputTokens: 4096,
			});
			expect(sessionA2.model?.id).toBe("flint-40b");

			// No new set_engine: the prompt reaches the engine with the saved binding.
			captured.length = 0;
			rpcIo.lineHandler!(JSON.stringify({ id: "p2", type: "prompt", message: "hello again" }));
			await vi.waitFor(() => {
				const end = assistantEnds().at(-1);
				const message = end?.message as Record<string, unknown> | undefined;
				expect(message?.stopReason).toBe("stop");
			});
			const post = captured.find((r) => r.method === "POST")!;
			expect(post.headers["x-conversation-id"]).toBe("chat-restored");
			expect(post.body?.chat_template_kwargs).toEqual({ enable_thinking: true, reasoning_effort: "low" });
			expect(post.body?.max_completion_tokens).toBe(4096);
		} finally {
			for (const s of sessions) s.dispose();
			rmSync(tempDir, { recursive: true, force: true });
		}
	});

	it("fork does not keep the parent chat's saved engine binding", async () => {
		const flintModel: Model<"openai-completions"> = {
			id: "flint-40b",
			name: "Flint",
			api: "openai-completions",
			provider: "tokenwing",
			baseUrl: "http://engine.test",
			reasoning: true,
			input: ["text"],
			cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
			contextWindow: 32768,
			maxTokens: 32768,
		};
		const tempDir = join(tmpdir(), `pi-tokenwing-fork-${Date.now()}-${Math.random().toString(36).slice(2)}`);
		const sessionsDir = join(tempDir, "sessions");
		mkdirSync(sessionsDir, { recursive: true });
		const runtime = await createRuntime();
		setTokenWingEngine("bootstrap", { baseUrl: "http://engine.test", conversationId: "chat-bootstrap" });
		await runtime.refresh({ allowNetwork: true, providers: ["tokenwing"] });
		const makeSession = (sm: SessionManager) => {
			const agent = new Agent({
				initialState: { model: flintModel, systemPrompt: "Test", tools: [] },
				streamFn: (m, c, o) => runtime.streamSimple(m, c, o),
				sessionId: sm.getSessionId(),
			});
			return new AgentSession({
				agent,
				sessionManager: sm,
				settingsManager: SettingsManager.create(tempDir, tempDir),
				cwd: tempDir,
				modelRuntime: runtime,
				resourceLoader: createTestResourceLoader(),
			});
		};
		const sessions: AgentSession[] = [];
		try {
			// Parent chat file with a saved binding (as a fork would copy it).
			const smParent = SessionManager.create(tempDir, sessionsDir);
			const parentEntryId = smParent.appendMessage({ role: "user", content: "hello parent", timestamp: Date.now() });
			smParent.appendModelChange("tokenwing", "flint-40b");
			smParent.appendCustomEntry(tokenWingEngineEntryType, {
				baseUrl: "http://engine.test",
				conversationId: "chat-parent",
				thinking: { enabled: true },
				maxOutputTokens: 2048,
			});
			// The forked chat: new session file carrying copies of the parent entries.
			const smFork = SessionManager.create(tempDir, sessionsDir);
			smFork.appendMessage({ role: "user", content: "hello parent", timestamp: Date.now() });
			smFork.appendModelChange("tokenwing", "flint-40b");
			smFork.appendCustomEntry(tokenWingEngineEntryType, {
				baseUrl: "http://engine.test",
				conversationId: "chat-parent",
				thinking: { enabled: true },
				maxOutputTokens: 2048,
			});
			const boot = makeSession(SessionManager.inMemory());
			const forked = makeSession(smFork);
			sessions.push(boot, forked);
			resetTokenWingEngineState();
			setTokenWingEngine("bootstrap", { baseUrl: "http://engine.test", conversationId: "chat-bootstrap" });
			let rebind: (() => Promise<void>) | undefined;
			const host = {
				session: boot,
				newSession: vi.fn(async () => ({ cancelled: true })),
				switchSession: vi.fn(async () => ({ cancelled: true })),
				fork: vi.fn(async () => {
					(host as unknown as { session: AgentSession }).session = forked;
					await rebind?.();
					return { cancelled: false, selectedText: "hello parent" };
				}),
				dispose: vi.fn(async () => {}),
				setRebindSession: vi.fn((cb: () => Promise<void>) => {
					rebind = cb;
				}),
				takeUnreportedDiagnostics: vi.fn(() => []),
			} as unknown as AgentSessionRuntime;
			void runRpcMode(host);
			await vi.waitFor(() => expect(rpcIo.lineHandler).toBeDefined());
			rpcIo.lineHandler!(JSON.stringify({ id: "f1", type: "fork", entryId: parentEntryId }));
			await vi.waitFor(() => {
				const lines = rpcIo.outputLines.flatMap((l) => l.split("\n")).filter((l) => l.trim());
				const response = lines.map((l) => JSON.parse(l)).find((r) => r.id === "f1");
				expect(response?.success, JSON.stringify(response)).toBe(true);
			});
			expect(getTokenWingEngine(forked.sessionId)).toBeUndefined();
			captured.length = 0;
			rpcIo.lineHandler!(JSON.stringify({ id: "pf", type: "prompt", message: "hello fork" }));
			await vi.waitFor(() => {
				const lines = rpcIo.outputLines.flatMap((l) => l.split("\n")).filter((l) => l.trim());
				const ends = lines
					.map((l) => JSON.parse(l))
					.filter((r) => r.type === "message_end" && r.message?.role === "assistant");
				expect(ends.at(-1)?.message?.errorMessage).toContain("TokenWing engine is not set");
			});
			expect(captured.some((r) => r.method === "POST")).toBe(false);
		} finally {
			for (const s of sessions) s.dispose();
			rmSync(tempDir, { recursive: true, force: true });
		}
	});

	it("switch_session restore does not hang when the engine never answers models", async () => {
		const flintModel: Model<"openai-completions"> = {
			id: "flint-40b",
			name: "Flint",
			api: "openai-completions",
			provider: "tokenwing",
			baseUrl: "http://engine.test",
			reasoning: true,
			input: ["text"],
			cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
			contextWindow: 32768,
			maxTokens: 32768,
		};
		// /v1/models hangs until the caller's signal aborts.
		globalThis.fetch = ((input: string | URL | Request, init?: RequestInit) => {
			const url = typeof input === "string" ? input : input instanceof URL ? input.href : input.url;
			if (url.includes("/v1/models")) {
				return new Promise<Response>((_resolve, reject) => {
					init?.signal?.addEventListener("abort", () => reject(new Error("aborted")), { once: true });
				});
			}
			return Promise.resolve(
				new Response(sseBody(), { status: 200, headers: { "Content-Type": "text/event-stream" } }),
			);
		}) as typeof globalThis.fetch;
		const tempDir = join(tmpdir(), `pi-tokenwing-timeout-${Date.now()}-${Math.random().toString(36).slice(2)}`);
		const sessionsDir = join(tempDir, "sessions");
		mkdirSync(sessionsDir, { recursive: true });
		const smA = SessionManager.create(tempDir, sessionsDir);
		smA.appendMessage({ role: "user", content: "hello", timestamp: Date.now() });
		smA.appendModelChange("tokenwing", "flint-40b");
		smA.appendCustomEntry(tokenWingEngineEntryType, {
			baseUrl: "http://engine.test",
			conversationId: "chat-a",
		});
		const fileA = smA.getSessionFile()!;
		const runtime = await createRuntime();
		const makeSession = (sm: SessionManager) => {
			const agent = new Agent({
				initialState: { model: flintModel, systemPrompt: "Test", tools: [] },
				streamFn: (m, c, o) => runtime.streamSimple(m, c, o),
				sessionId: sm.getSessionId(),
			});
			return new AgentSession({
				agent,
				sessionManager: sm,
				settingsManager: SettingsManager.create(tempDir, tempDir),
				cwd: tempDir,
				modelRuntime: runtime,
				resourceLoader: createTestResourceLoader(),
			});
		};
		const boot = makeSession(SessionManager.inMemory());
		const target = makeSession(SessionManager.open(fileA, sessionsDir));
		let rebind: (() => Promise<void>) | undefined;
		const host = {
			session: boot,
			newSession: vi.fn(async () => ({ cancelled: true })),
			switchSession: vi.fn(async () => {
				(host as unknown as { session: AgentSession }).session = target;
				await rebind?.();
				return { cancelled: false };
			}),
			fork: vi.fn(async () => ({ cancelled: true, selectedText: "" })),
			dispose: vi.fn(async () => {}),
			setRebindSession: vi.fn((cb: () => Promise<void>) => {
				rebind = cb;
			}),
			takeUnreportedDiagnostics: vi.fn(() => []),
		} as unknown as AgentSessionRuntime;
		try {
			void runRpcMode(host);
			await vi.waitFor(() => expect(rpcIo.lineHandler).toBeDefined());
			const started = Date.now();
			rpcIo.lineHandler!(JSON.stringify({ id: "sw1", type: "switch_session", sessionPath: fileA }));
			await vi.waitFor(
				() => {
					const lines = rpcIo.outputLines.flatMap((l) => l.split("\n")).filter((l) => l.trim());
					const response = lines.map((l) => JSON.parse(l)).find((r) => r.id === "sw1");
					expect(response?.success, JSON.stringify(response)).toBe(true);
				},
				{ timeout: 9000, interval: 50 },
			);
			expect(Date.now() - started).toBeLessThan(9000);
		} finally {
			boot.dispose();
			target.dispose();
			rmSync(tempDir, { recursive: true, force: true });
		}
	});

	it("emits engine_timings before agent_settled", async () => {
		const tempDir = join(tmpdir(), `pi-tokenwing-order-${Date.now()}-${Math.random().toString(36).slice(2)}`);
		mkdirSync(tempDir, { recursive: true });
		const runtime = await createRuntime();
		const sm = SessionManager.inMemory();
		setTokenWingEngine(sm.getSessionId(), { baseUrl: "http://engine.test", conversationId: "chat-1" });
		await runtime.refresh({ allowNetwork: true, providers: ["tokenwing"] });
		const model = runtime.getModel("tokenwing", "flint-40b")!;
		const agent = new Agent({
			initialState: { model, systemPrompt: "Test", tools: [] },
			streamFn: (m, c, o) => runtime.streamSimple(m, c, o),
			sessionId: sm.getSessionId(),
		});
		const session = new AgentSession({
			agent,
			sessionManager: sm,
			settingsManager: SettingsManager.create(tempDir, tempDir),
			cwd: tempDir,
			modelRuntime: runtime,
			resourceLoader: createTestResourceLoader(),
		});
		const order: string[] = [];
		const unsubscribe = onTokenWingEngineEvent((e) => order.push(`engine:${e.type}`));
		const unsubscribeSession = session.subscribe((event) => order.push(event.type));
		try {
			await session.prompt("hi");
			await session.agent.waitForIdle();
			await vi.waitFor(() => expect(order).toContain("engine:engine_timings"), { timeout: 3000, interval: 20 });
			const timingsAt = order.indexOf("engine:engine_timings");
			const settledAt = order.indexOf("agent_settled");
			expect(settledAt).toBeGreaterThanOrEqual(0);
			expect(timingsAt).toBeLessThan(settledAt);
		} finally {
			unsubscribe();
			unsubscribeSession();
			session.dispose();
			rmSync(tempDir, { recursive: true, force: true });
		}
	});
});
