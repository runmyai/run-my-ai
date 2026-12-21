import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import type { AssistantMessage, UserMessage } from "@earendil-works/pi-ai";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { SessionManager } from "../src/core/session-manager.ts";
import {
	clearContextTokenCache,
	contextFitToDrop,
	countMessageTokens,
	estimateTextTokens,
	restoreUnfinishedReply,
	stripSecretPicks,
} from "../src/extensions/tokenwing/context-fit.ts";
import { resetTokenWingEngineState, setTokenWingEngine } from "../src/extensions/tokenwing/engine-state.ts";
import tokenWingExtension from "../src/extensions/tokenwing/index.ts";

const zeroUsage = {
	input: 0,
	output: 0,
	cacheRead: 0,
	cacheWrite: 0,
	totalTokens: 0,
	cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 },
};

function userMsg(text: string): UserMessage {
	return { role: "user", content: [{ type: "text", text }], timestamp: Date.now() };
}

function assistantMsg(text: string, stopReason: AssistantMessage["stopReason"], thinking = ""): AssistantMessage {
	return {
		role: "assistant",
		content: [...(thinking ? [{ type: "thinking" as const, thinking }] : []), { type: "text" as const, text }],
		api: "openai-completions",
		provider: "tokenwing",
		model: "flint-40b",
		usage: zeroUsage,
		stopReason,
		timestamp: Date.now(),
	};
}

type ContextHandler = (
	event: { type: "context"; messages: unknown[] },
	ctx: unknown,
) => Promise<{ messages?: unknown[] } | undefined>;

function captureHandler(): ContextHandler {
	let handler: ContextHandler | undefined;
	const pi = {
		registerProvider: vi.fn(),
		registerTool: vi.fn(),
		sendMessage: vi.fn(async () => {}),
		appendEntry: vi.fn(),
		getAllTools: () => [],
		getActiveTools: () => [],
		on: vi.fn((event: string, fn: ContextHandler) => {
			if (event === "context") handler = fn;
			return () => {};
		}),
	};
	tokenWingExtension(pi as never);
	expect(pi.registerProvider).toHaveBeenCalled();
	if (!handler) throw new Error("tokenwing extension did not register a context handler");
	return handler;
}

let tempDir: string;
let tokenizeCalls: string[];
let tokenizeFails: boolean;
let originalFetch: typeof globalThis.fetch;

function installTokenizeFetch(): void {
	tokenizeCalls = [];
	tokenizeFails = false;
	globalThis.fetch = (async (input: string | URL | Request, init?: RequestInit) => {
		const url = typeof input === "string" ? input : input instanceof URL ? input.href : input.url;
		if (!url.includes("/tokenize")) throw new Error(`unexpected fetch ${url}`);
		if (tokenizeFails) throw new Error("engine unreachable");
		const body = JSON.parse(String(init?.body ?? "{}")) as { content?: string };
		const content = body.content ?? "";
		tokenizeCalls.push(content);
		// Deterministic fake tokenizer: one token per two characters.
		return Response.json({ tokens: Array.from({ length: Math.ceil(content.length / 2) }, () => 0) });
	}) as typeof globalThis.fetch;
}

function fakeModel(contextWindow = 65536): Record<string, unknown> {
	return { api: "openai-completions", provider: "tokenwing", id: "flint-40b", contextWindow };
}

function ctxFor(manager: SessionManager, contextWindow?: number): Record<string, unknown> {
	return {
		sessionManager: manager,
		model: fakeModel(contextWindow),
	};
}

function shownMessages(manager: SessionManager): unknown[] {
	return manager
		.buildSessionContext()
		.messages.filter((m) => m.role !== "system")
		.map((m) => structuredClone(m));
}

beforeEach(() => {
	resetTokenWingEngineState();
	clearContextTokenCache();
	tempDir = mkdtempSync(join(tmpdir(), "pi-tokenwing-context-"));
	originalFetch = globalThis.fetch;
	installTokenizeFetch();
});

afterEach(() => {
	globalThis.fetch = originalFetch;
	rmSync(tempDir, { recursive: true, force: true });
	vi.restoreAllMocks();
});

describe("context fit rule (today's ContextFit.toDrop, ported)", () => {
	it("drops nothing when everything fits the reply room", () => {
		const messages = [userMsg("a"), assistantMsg("b", "stop")];
		// cost 2 * (1 + 8) = 18 <= 1000 - 125.
		expect(contextFitToDrop(messages, [1, 1], 1000)).toBe(0);
	});

	it("drops oldest until at most three quarters of the context remains, starting at a user message", () => {
		const messages = [
			userMsg("u1"),
			assistantMsg("a1", "stop"),
			userMsg("u2"),
			assistantMsg("a2", "stop"),
			userMsg("u3"),
		];
		// 200 tokens each (+8 overhead): total 1040 > 875 budget. Target 750:
		// start 0 cost 1040, 1: 832, 2: 624 <= 750 stop; index 2 is a user message.
		expect(contextFitToDrop(messages, [200, 200, 200, 200, 200], 1000)).toBe(2);
	});

	it("never drops the last message, and advances past non-user starts", () => {
		const messages = [assistantMsg("a", "stop"), userMsg("u")];
		expect(contextFitToDrop(messages, [100000, 100000], 1000)).toBe(1);
		expect(contextFitToDrop([userMsg("only")], [100000], 1000)).toBe(0);
	});
});

describe("wide-rune estimator (engine-unreachable fallback)", () => {
	it("counts narrow text at 3.6 chars per token and wide runes at one each", () => {
		expect(estimateTextTokens("")).toBe(0);
		expect(estimateTextTokens("a".repeat(36))).toBe(10);
		expect(estimateTextTokens("漢".repeat(10))).toBe(10);
		expect(estimateTextTokens("ab")).toBe(1);
		expect(estimateTextTokens(`${"a".repeat(18)}${"漢".repeat(5)}`)).toBe(10);
	});
});

describe("message token counting", () => {
	it("counts user text parts and assistant text and thinking, images at estimate plus 8", async () => {
		const count = async (text: string) => Math.ceil(text.length / 2);
		const user = {
			role: "user",
			content: [
				{ type: "text", text: "abcd" },
				{ type: "image", data: "AA==", mimeType: "image/png", estimatedTokens: 100 },
				{ type: "text", text: "ef" },
			],
			timestamp: 1,
		} as never;
		expect(await countMessageTokens(user, count)).toBe(2 + 1 + 108);
		const assistant = assistantMsg("abcd", "stop", "t".repeat(24));
		// Text 4 chars and thinking 24 chars, at one token per two chars.
		expect(await countMessageTokens(assistant as never, count)).toBe(2 + 12);
	});
});

describe("context hook: restoring the latest unfinished reply", () => {
	it("appends a synthetic assistant from the partial deltas when nothing was persisted", async () => {
		const manager = SessionManager.inMemory(tempDir);
		manager.appendMessage(userMsg("question"));
		manager.appendCustomEntry("runmyai-partial", { seq: 0, textDelta: "hello ", thinkingDelta: "thin" });
		manager.appendCustomEntry("runmyai-partial", { seq: 1, textDelta: "world", thinkingDelta: "king" });
		const handler = captureHandler();
		const result = await handler({ type: "context", messages: shownMessages(manager) }, ctxFor(manager));
		const messages = result!.messages as AssistantMessage[];
		expect(messages).toHaveLength(2);
		const synthetic = messages[1];
		expect(synthetic.role).toBe("assistant");
		expect(synthetic.stopReason).toBe("stop");
		expect(synthetic.content).toEqual([
			{ type: "thinking", thinking: "thinking", thinkingSignature: "reasoning_content" },
			{ type: "text", text: "hello world" },
		]);
		expect(synthetic.model).toBe("flint-40b");
		expect(synthetic.usage.totalTokens).toBe(0);
		const partials = manager.getEntries().filter((e) => e.type === "custom" && e.customType === "runmyai-partial");
		expect(synthetic.timestamp).toBe(Date.parse(partials.at(-1)!.timestamp));
	});

	it("flips a persisted aborted assistant of the same turn to stop instead of duplicating it", async () => {
		const manager = SessionManager.inMemory(tempDir);
		manager.appendMessage(userMsg("question"));
		manager.appendCustomEntry("runmyai-partial", { seq: 0, textDelta: "hello world", thinkingDelta: "" });
		manager.appendMessage(assistantMsg("hello world", "aborted"));
		const handler = captureHandler();
		const result = await handler({ type: "context", messages: shownMessages(manager) }, ctxFor(manager));
		const messages = result!.messages as AssistantMessage[];
		expect(messages).toHaveLength(2);
		expect(messages[1].stopReason).toBe("stop");
	});

	it("ignores partials of a finished turn (a completed assistant follows them)", async () => {
		const manager = SessionManager.inMemory(tempDir);
		manager.appendMessage(userMsg("question"));
		manager.appendCustomEntry("runmyai-partial", { seq: 0, textDelta: "hello", thinkingDelta: "" });
		manager.appendMessage(assistantMsg("hello", "stop"));
		const handler = captureHandler();
		const before = shownMessages(manager);
		const result = await handler({ type: "context", messages: before }, ctxFor(manager));
		expect(result?.messages).toBeUndefined();
	});

	it("leaves messages unchanged without partials or a binding", async () => {
		const manager = SessionManager.inMemory(tempDir);
		manager.appendMessage(userMsg("x".repeat(5000)));
		const handler = captureHandler();
		const before = shownMessages(manager);
		const result = await handler({ type: "context", messages: before }, ctxFor(manager, 1000));
		expect(result?.messages).toBeUndefined();
		expect(tokenizeCalls).toHaveLength(0);
	});
});

describe("context hook: the fit", () => {
	it("drops the oldest messages by /tokenize counts and caches per entry id", async () => {
		const manager = SessionManager.inMemory(tempDir);
		const texts = ["u1", "a1", "u2", "a2", "u3"];
		manager.appendMessage(userMsg(texts[0].repeat(200)));
		manager.appendMessage(assistantMsg(texts[1].repeat(200), "stop"));
		manager.appendMessage(userMsg(texts[2].repeat(200)));
		manager.appendMessage(assistantMsg(texts[3].repeat(200), "stop"));
		manager.appendMessage(userMsg(texts[4].repeat(200)));
		setTokenWingEngine(manager.getSessionId(), { baseUrl: "http://engine.test", conversationId: "chat-1" });
		const handler = captureHandler();
		const ctx = ctxFor(manager, 1000);
		const result = await handler({ type: "context", messages: shownMessages(manager) }, ctx);
		const kept = result!.messages as UserMessage[];
		// 200 tokens per message (400 chars / 2): toDrop lands on the third message.
		expect(kept).toHaveLength(3);
		expect(kept[0].role).toBe("user");
		expect(JSON.stringify(kept[0].content)).toContain("u2u2");
		const callsAfterFirst = tokenizeCalls.length;
		expect(callsAfterFirst).toBeGreaterThan(0);
		// Second call: counts come from the per-entry cache.
		await handler({ type: "context", messages: shownMessages(manager) }, ctx);
		expect(tokenizeCalls.length).toBe(callsAfterFirst);
	});

	it("drops oldest messages when thinking alone pushes the chat over the limit", async () => {
		const manager = SessionManager.inMemory(tempDir);
		manager.appendMessage(userMsg("u".repeat(100)));
		manager.appendMessage(assistantMsg("ok", "stop", "t".repeat(2000)));
		manager.appendMessage(userMsg("last question"));
		setTokenWingEngine(manager.getSessionId(), { baseUrl: "http://engine.test", conversationId: "chat-1" });
		const handler = captureHandler();
		const result = await handler({ type: "context", messages: shownMessages(manager) }, ctxFor(manager, 1000));
		const kept = result!.messages as UserMessage[];
		// Thinking is resent through the harness, so it counts: 50 + (1000 + 1) + 7 tokens
		// plus overheads exceeds the 875 budget, and the drop lands on the last user message.
		expect(kept).toHaveLength(1);
		expect(JSON.stringify(kept[0].content)).toContain("last question");
	});

	it("falls back to the estimator when /tokenize is unreachable, logging once per session", async () => {
		const errorSpy = vi.spyOn(console, "error").mockImplementation(() => {});
		tokenizeFails = true;
		const manager = SessionManager.inMemory(tempDir);
		for (let i = 0; i < 5; i++) {
			const text = `${i}`.repeat(1200);
			if (i % 2 === 0) manager.appendMessage(userMsg(text));
			else manager.appendMessage(assistantMsg(text, "stop"));
		}
		setTokenWingEngine(manager.getSessionId(), { baseUrl: "http://engine.test", conversationId: "chat-1" });
		const handler = captureHandler();
		const ctx = ctxFor(manager, 1000);
		const first = await handler({ type: "context", messages: shownMessages(manager) }, ctx);
		const kept = first!.messages as UserMessage[];
		// Estimator: 1200 / 3.6 = 334 tokens each; drop lands on the last user message.
		expect(kept).toHaveLength(1);
		expect(kept[0].role).toBe("user");
		await handler({ type: "context", messages: shownMessages(manager) }, ctx);
		expect(errorSpy.mock.calls.filter((c) => String(c[0]).includes("tokenize"))).toHaveLength(1);
	});

	it("skips counting entirely when the messages surely fit", async () => {
		const manager = SessionManager.inMemory(tempDir);
		manager.appendMessage(userMsg("short"));
		manager.appendMessage(assistantMsg("reply", "stop"));
		setTokenWingEngine(manager.getSessionId(), { baseUrl: "http://engine.test", conversationId: "chat-1" });
		const handler = captureHandler();
		const result = await handler({ type: "context", messages: shownMessages(manager) }, ctxFor(manager));
		expect(result?.messages).toBeUndefined();
		expect(tokenizeCalls).toHaveLength(0);
	});

	it("restores only the latest attempt when the deltas start again (a resumed reply writes it whole)", () => {
		const at = (id: string, parentId: string | null, data: Record<string, unknown>) => ({
			id,
			type: "custom",
			customType: "runmyai-partial",
			parentId,
			timestamp: "2026-01-01T00:00:01.000Z",
			data,
		});
		const entries = [
			{ id: "u1", type: "message", parentId: null, timestamp: "2026-01-01T00:00:00.000Z", message: userMsg("q") },
			at("p1", "u1", { seq: 0, textDelta: "Once ", thinkingDelta: "" }),
			at("p2", "p1", { seq: 1, textDelta: "upon", thinkingDelta: "" }),
			at("p3", "u1", { seq: 0, textDelta: "Once upon a time", thinkingDelta: "" }),
		] as never[];
		const messages = [userMsg("q")] as never[];
		const restored = restoreUnfinishedReply(messages, entries, ["u1"], undefined) as AssistantMessage[];
		expect(restored).toHaveLength(2);
		expect(restored[1].content).toEqual([{ type: "text", text: "Once upon a time" }]);
	});

	describe("context hook: partial restore never attaches to the wrong turn", () => {
		it("does nothing when the entry alignment is unavailable (unit: no entry ids)", () => {
			const user = {
				id: "u1",
				type: "message",
				parentId: null,
				timestamp: "2026-01-01T00:00:00.000Z",
				message: userMsg("q1"),
			};
			const partial = {
				id: "p1",
				type: "custom",
				customType: "runmyai-partial",
				parentId: "u1",
				timestamp: "2026-01-01T00:00:01.000Z",
				data: { textDelta: "stale partial", thinkingDelta: "" },
			};
			const entries = [user, partial] as never[];
			const messages = [userMsg("q1"), userMsg("a newer prompt")] as never[];
			// Unaligned (undefined) and length-mismatched ids both restore nothing:
			// the stale partial must never land after the newer user message.
			expect(restoreUnfinishedReply(messages, entries, undefined, undefined)).toBe(messages);
			expect(restoreUnfinishedReply(messages, entries, ["u1"], undefined)).toBe(messages);
		});

		it("does nothing when the shown messages carry an extra prompt the entries do not know", async () => {
			const manager = SessionManager.inMemory(tempDir);
			manager.appendMessage(userMsg("question"));
			manager.appendCustomEntry("runmyai-partial", { seq: 0, textDelta: "hello ", thinkingDelta: "" });
			manager.appendMessage(userMsg("a newer prompt"));
			const handler = captureHandler();
			const messages = [...shownMessages(manager), userMsg("not in the entries")];
			const result = await handler({ type: "context", messages }, ctxFor(manager));
			expect(result?.messages).toBeUndefined();
		});

		it("does nothing across a compaction summary, a job notice, or a branch summary", async () => {
			// Compaction: the partial's turn is summarized away.
			{
				const manager = SessionManager.inMemory(tempDir);
				manager.appendMessage(userMsg("old question"));
				manager.appendCustomEntry("runmyai-partial", { seq: 0, textDelta: "old partial", thinkingDelta: "" });
				const keptId = manager.appendMessage(userMsg("newer question"));
				manager.appendCompaction("summary of the old turn", keptId, 100);
				const handler = captureHandler();
				const result = await handler({ type: "context", messages: shownMessages(manager) }, ctxFor(manager));
				expect(result?.messages).toBeUndefined();
			}
			// Job notice (custom message) between the turns.
			{
				const manager = SessionManager.inMemory(tempDir);
				manager.appendMessage(userMsg("question"));
				manager.appendCustomEntry("runmyai-partial", { seq: 0, textDelta: "partial", thinkingDelta: "" });
				manager.appendMessage({
					role: "custom",
					customType: "runmyai-job-notice",
					content: "Background job finished",
					display: false,
					timestamp: Date.now(),
				});
				manager.appendMessage(userMsg("next question"));
				const handler = captureHandler();
				const result = await handler({ type: "context", messages: shownMessages(manager) }, ctxFor(manager));
				expect(result?.messages).toBeUndefined();
			}
			// Branch summary replacing the partial's reply.
			{
				const manager = SessionManager.inMemory(tempDir);
				const userId = manager.appendMessage(userMsg("question"));
				manager.appendCustomEntry("runmyai-partial", { seq: 0, textDelta: "partial", thinkingDelta: "" });
				manager.branchWithSummary(userId, "summary of the other branch");
				const handler = captureHandler();
				const result = await handler({ type: "context", messages: shownMessages(manager) }, ctxFor(manager));
				expect(result?.messages).toBeUndefined();
			}
		});

		describe("context_with_system: the undo notice is also saved as a custom message", () => {
			it("injects the undo line now and persists it via sendMessage, once", async () => {
				const manager = SessionManager.inMemory(tempDir);
				manager.appendCustomEntry("runmyai-chat", { kind: "chat", mainFolder: null });
				manager.appendMessage(userMsg("question"));
				manager.appendCustomEntry("runmyai-undo", { files: ["/proj/a.txt"] });

				const sent: Array<Record<string, unknown>> = [];
				const appended: Array<{ type: string; data: unknown }> = [];
				let systemHandler: ((e: unknown, c: unknown) => unknown) | undefined;
				const pi = {
					registerProvider: vi.fn(),
					registerTool: vi.fn(),
					sendMessage: vi.fn(async (message: Record<string, unknown>) => {
						sent.push(message);
					}),
					appendEntry: vi.fn((type: string, data: unknown) => {
						appended.push({ type, data });
					}),
					getAllTools: () => [],
					getActiveTools: () => [],
					on: vi.fn((event: string, fn: unknown) => {
						if (event === "context_with_system") systemHandler = fn as typeof systemHandler;
						return () => {};
					}),
				};
				tokenWingExtension(pi as never);
				if (!systemHandler) throw new Error("tokenwing extension did not register a context_with_system handler");
				const ctx = {
					sessionManager: manager,
					model: { contextWindow: 65536 },
					getContextUsage: () => ({ tokens: 10, contextWindow: 65536 }),
				};
				const messages = [
					{ role: "system", content: "base prompt", timestamp: 0 },
					{ role: "user", content: "question", timestamp: 0 },
				];
				const out = (await systemHandler({ messages }, ctx)) as { messages: Array<Record<string, unknown>> };
				const texts = out.messages.map((m) => String(m.content ?? ""));
				expect(texts.some((t) => t.includes("The user undid some file changes"))).toBe(true);
				// Persisted for later turns (a saved custom message), exactly once.
				expect(sent).toHaveLength(1);
				expect(String(sent[0]!.content)).toContain("The user undid some file changes");

				// With the marker recorded, the next call neither re-injects nor re-sends.
				const marker = appended.find((a) => a.type === "runmyai-outside");
				expect(marker).toBeDefined();
				manager.appendCustomEntry("runmyai-outside", marker!.data);
				const again = (await systemHandler({ messages }, ctx)) as
					| { messages: Array<Record<string, unknown>> }
					| undefined;
				// Only the date line is added now; the undo line is not.
				expect(
					again?.messages.some((m) => String(m.content ?? "").includes("The user undid some file changes")),
				).toBe(false);
				expect(sent).toHaveLength(1);
			});
		});
	});
});

describe("secret pick strip", () => {
	const pickMessage = {
		role: "custom" as const,
		customType: "runmyai-secret-pick",
		content:
			"A command needs a password (Password:, from git fetch). Saved passwords:\n0. None of these\n1. One\nAnswer with just the number.",
		display: false,
		details: { pickId: "pick-1", jobId: "j1" },
		timestamp: 1,
	};
	const doneEntry = (answered: boolean) =>
		({
			type: "custom",
			customType: "runmyai-secret-pick-done",
			id: "done-1",
			parentId: null,
			timestamp: new Date(0).toISOString(),
			data: { pickId: "pick-1", jobId: "j1", entryId: "e1", answered },
		}) as never;

	it("drops a finished question+answer pair, prefix untouched", () => {
		const messages = [
			userMsg("before"),
			assistantMsg("earlier reply", "stop"),
			pickMessage,
			assistantMsg("1", "stop"),
			userMsg("after"),
		] as never[];
		const stripped = stripSecretPicks(messages, [doneEntry(true)]);
		expect(stripped.map((m) => m.role)).toEqual(["user", "assistant", "user"]);
		expect(stripped).toEqual([messages[0], messages[1], messages[4]]);
	});

	it("keeps an unfinished pick, and an unanswered done pick drops only the question", () => {
		const messages = [userMsg("before"), pickMessage, assistantMsg("unrelated later reply", "stop")] as never[];
		expect(stripSecretPicks(messages, [])).toBe(messages);
		const stripped = stripSecretPicks(messages, [doneEntry(false)]);
		expect(stripped.map((m) => m.role)).toEqual(["user", "assistant"]);
	});
});
