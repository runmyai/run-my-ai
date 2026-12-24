import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { stream as streamOpenAICompletions } from "../src/api/openai-completions.ts";
import { normalizeContext } from "../src/compat.ts";
import type { Model } from "../src/types.ts";
import { customCompletionsModel } from "./custom-model.ts";

class PayloadCaptured extends Error {
	constructor() {
		super("payload captured");
		this.name = "PayloadCaptured";
	}
}

interface OpenAICompletionsCachePayload {
	prompt_cache_key?: string;
	prompt_cache_retention?: string;
}

function stopAfterPayload<TPayload>(capture: (payload: TPayload) => void): (payload: unknown) => never {
	return (payload: unknown): never => {
		capture(payload as TPayload);
		throw new PayloadCaptured();
	};
}

describe("Cache Retention (PI_CACHE_RETENTION)", () => {
	const originalEnv = process.env.PI_CACHE_RETENTION;

	beforeEach(() => {
		delete process.env.PI_CACHE_RETENTION;
	});

	afterEach(() => {
		if (originalEnv !== undefined) {
			process.env.PI_CACHE_RETENTION = originalEnv;
		} else {
			delete process.env.PI_CACHE_RETENTION;
		}
	});

	const context = normalizeContext({
		systemPrompt: "You are a helpful assistant.",
		messages: [{ role: "user", content: "Hello", timestamp: Date.now() }],
	});

	describe("OpenAI Completions Provider", () => {
		function createCompletionsModel(compat?: Model<"openai-completions">["compat"]): Model<"openai-completions"> {
			return {
				id: "test-model",
				name: "Test Model",
				api: "openai-completions",
				provider: "test-openai-completions",
				baseUrl: "https://my-proxy.example.com/v1",
				reasoning: false,
				input: ["text"],
				cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
				contextWindow: 128000,
				maxTokens: 4096,
				compat,
			};
		}

		it("should set prompt_cache_retention for non-api.openai.com baseUrl by default", async () => {
			let capturedPayload: any = null;

			try {
				const s = streamOpenAICompletions(createCompletionsModel(), context, {
					apiKey: "fake-key",
					cacheRetention: "long",
					sessionId: "session-completions",
					onPayload: stopAfterPayload((payload) => {
						capturedPayload = payload;
					}),
				});

				for await (const event of s) {
					if (event.type === "error") break;
				}
			} catch {
				// Expected to fail
			}

			expect(capturedPayload).not.toBeNull();
			expect(capturedPayload.prompt_cache_key).toBe("session-completions");
			expect(capturedPayload.prompt_cache_retention).toBe("24h");
		});

		it("should omit prompt_cache_retention when supportsLongCacheRetention is false", async () => {
			let capturedPayload: any = null;

			try {
				const s = streamOpenAICompletions(createCompletionsModel({ supportsLongCacheRetention: false }), context, {
					apiKey: "fake-key",
					cacheRetention: "long",
					sessionId: "session-completions-false",
					onPayload: stopAfterPayload((payload) => {
						capturedPayload = payload;
					}),
				});

				for await (const event of s) {
					if (event.type === "error") break;
				}
			} catch {
				// Expected to fail
			}

			expect(capturedPayload).not.toBeNull();
			expect(capturedPayload.prompt_cache_key).toBeUndefined();
			expect(capturedPayload.prompt_cache_retention).toBeUndefined();
		});

		it.each([
			customCompletionsModel({
				provider: "opencode",
				id: "deepseek-v4.1-flash",
				baseUrl: "https://opencode.ai/zen/v1",
				compat: { supportsLongCacheRetention: false },
			}),
			customCompletionsModel({
				provider: "opencode",
				id: "deepseek-v4-pro",
				baseUrl: "https://opencode.ai/zen/v1",
				compat: { supportsLongCacheRetention: false },
			}),
			customCompletionsModel({
				provider: "opencode",
				id: "minimax-m2.7",
				baseUrl: "https://opencode.ai/zen/v1",
				compat: { supportsLongCacheRetention: false },
			}),
		] as const)("should omit long cache retention for $provider/$id", async (model) => {
			let capturedPayload: OpenAICompletionsCachePayload | undefined;

			try {
				const s = streamOpenAICompletions(model, context, {
					apiKey: "fake-key",
					cacheRetention: "long",
					sessionId: "session-opencode-long-cache-unsupported",
					onPayload: stopAfterPayload<OpenAICompletionsCachePayload>((payload) => {
						capturedPayload = payload;
					}),
				});

				for await (const event of s) {
					if (event.type === "error") break;
				}
			} catch {
				// Expected to fail
			}

			expect(model.compat?.supportsLongCacheRetention).toBe(false);
			expect(capturedPayload).toBeDefined();
			expect(capturedPayload?.prompt_cache_key).toBeUndefined();
			expect(capturedPayload?.prompt_cache_retention).toBeUndefined();
		});

		it.each([
			customCompletionsModel({ provider: "cerebras", id: "gpt-oss-120b", baseUrl: "https://api.cerebras.ai/v1" }),
			customCompletionsModel({ provider: "cerebras", id: "qwen-3.8-27b", baseUrl: "https://api.cerebras.ai/v1" }),
		] as const)("should omit strict field on tools for cerebras/$id", async (model) => {
			const contextWithTools = {
				messages: [
					{
						role: "system" as const,
						content: "test",
						toolsAdded: [
							{
								name: "t1",
								description: "strict tool",
								parameters: {
									type: "object" as const,
									properties: { x: { type: "string" } },
									required: ["x"],
								},
								constrainedSampling: { type: "json_schema" as const },
							},
							{
								name: "t2",
								description: "non-strict tool",
								parameters: {
									type: "object" as const,
									properties: { y: { type: "string" } },
									required: ["y"],
								},
							},
						],
						timestamp: 0,
					},
					{ role: "user" as const, content: "hello", timestamp: 1 },
				],
			};

			let capturedPayload: any;

			try {
				const s = streamOpenAICompletions(model, contextWithTools as any, {
					apiKey: "fake-key",
					sessionId: "test",
					onPayload: stopAfterPayload((payload: any) => {
						capturedPayload = payload;
					}),
				});

				for await (const event of s) {
					if (event.type === "error") break;
				}
			} catch {
				// Expected to fail
			}

			expect(model.compat?.supportsStrictMode).toBeUndefined();
			expect(capturedPayload).toBeDefined();
			const tools = capturedPayload?.tools as any[] | undefined;
			expect(tools).toBeDefined();
			for (const tool of tools!) {
				expect(tool.function).not.toHaveProperty("strict");
			}
		});
	});
});
