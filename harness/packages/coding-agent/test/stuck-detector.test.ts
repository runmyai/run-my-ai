// The stuck detector: repeated-step tells at 5 and 8 repeats with a
// stop at the 10th, the fix-and-test progress question, the every-30-steps
// question, and the repeated-text mid-stream stop — plus the session wiring
// (notes in the transcript, runmyai_stuck stop consume) and the thinking-case
// steering display entry that the model context must skip.
import { existsSync, mkdirSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { Agent, type AgentTool } from "@earendil-works/pi-agent-core";
import {
	type AssistantMessage,
	createAssistantMessageEventStream,
	fauxAssistantMessage,
	fauxToolCall,
} from "@earendil-works/pi-ai";
import { Type } from "typebox";
import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { AgentSession } from "../src/core/agent-session.ts";
import { SessionManager } from "../src/core/session-manager.ts";
import { SettingsManager } from "../src/core/settings-manager.ts";
import { STUCK_PROGRESS_QUESTION, STUCK_STOP_TEXT_TEXT, StuckDetector } from "../src/core/stuck-detector.ts";
import { createModelRegistry, getModelRuntime, inMemoryCredentialStore } from "./model-runtime-test-utils.ts";
import { createHarness, getAssistantTexts, getUserTexts, type Harness } from "./suite/harness.ts";
import { createTestResourceLoader, fixtureModel } from "./utilities.ts";

function toolEnd(overrides: Partial<{ toolName: string; args: unknown; resultText: string; isError: boolean }> = {}) {
	return {
		toolName: "echo",
		args: { value: "x" },
		resultText: "done",
		isError: false,
		...overrides,
	};
}

describe("StuckDetector pattern rule", () => {
	it("tells at the 5th and 10th repeat and never stops", () => {
		const detector = new StuckDetector();
		detector.resetRun();
		for (let i = 0; i < 4; i++) detector.observeToolEnd(toolEnd());
		expect(detector.takeNotes()).toEqual([]);
		detector.observeToolEnd(toolEnd());
		const [first] = detector.takeNotes();
		expect(first).toBe(
			"Note: you have run the same step 5 times in a row with the same result (echo x). If that is intended, carry on. If not, try a different approach, or tell the user you are stuck.",
		);
		for (let i = 0; i < 4; i++) detector.observeToolEnd(toolEnd());
		expect(detector.takeNotes()).toEqual([]);
		detector.observeToolEnd(toolEnd());
		const [second] = detector.takeNotes();
		expect(second).toBe(
			"Note: the same step has now run 10 times in a row with the same result (echo x). If that is intended, carry on. If not, try a different approach, or tell the user you are stuck.",
		);
		for (let i = 0; i < 3; i++) detector.observeToolEnd(toolEnd());
		expect(detector.takeNotes()).toEqual([]);
		expect(detector.consumeStop()).toBeUndefined();
	});

	it("counts 2-step cycles and resets when a different step intervenes", () => {
		const detector = new StuckDetector();
		detector.resetRun();
		const a = toolEnd({ toolName: "read", args: { path: "a.py" } });
		const b = toolEnd({ toolName: "edit", args: { path: "b.py", content: "v1" } });
		for (let i = 0; i < 4; i++) {
			detector.observeToolEnd(a);
			detector.observeToolEnd(b);
		}
		expect(detector.takeNotes()).toEqual([]);
		detector.observeToolEnd(a);
		detector.observeToolEnd(b);
		expect(detector.takeNotes()[0]).toContain("you have run the same steps 5 times");
		detector.observeToolEnd(toolEnd({ toolName: "other" }));
		for (let i = 0; i < 4; i++) detector.observeToolEnd(toolEnd());
		expect(detector.takeNotes()).toEqual([]);
	});

	it("asks the progress question every 30 steps", () => {
		const detector = new StuckDetector();
		detector.resetRun();
		for (let i = 0; i < 29; i++) detector.observeToolEnd(toolEnd({ args: { value: `v${i}` } }));
		expect(detector.takeNotes()).toEqual([]);
		detector.observeToolEnd(toolEnd({ args: { value: "v29" } }));
		expect(detector.takeNotes()).toEqual([STUCK_PROGRESS_QUESTION]);
	});
});

describe("StuckDetector fix-and-test rule", () => {
	function bashFail(failedCount: number, intervening = true) {
		return {
			toolName: "bash",
			args: { command: "npm test" },
			resultText: `3 tests failed\n${failedCount} failed`,
			isError: true,
			intervening,
		};
	}

	it("asks at the 5th similar failure with changes in between", () => {
		const detector = new StuckDetector();
		detector.resetRun();
		for (let i = 0; i < 5; i++) {
			detector.observeToolEnd(bashFail(3));
			if (i < 4) detector.observeToolEnd(toolEnd({ toolName: "edit", args: { path: "f.py", content: `v${i}` } }));
		}
		expect(detector.takeNotes()).toContain(STUCK_PROGRESS_QUESTION);
	});

	it("stays quiet while the failure count keeps dropping", () => {
		const detector = new StuckDetector();
		detector.resetRun();
		for (const failed of [9, 7, 5, 3, 1, 0]) {
			detector.observeToolEnd(bashFail(failed));
			detector.observeToolEnd(toolEnd({ toolName: "edit", args: { path: "f.py", content: `v${failed}` } }));
		}
		expect(detector.takeNotes()).toEqual([]);
	});

	it("resets when the command succeeds", () => {
		const detector = new StuckDetector();
		detector.resetRun();
		for (let i = 0; i < 4; i++) {
			detector.observeToolEnd(bashFail(3));
			detector.observeToolEnd(toolEnd({ toolName: "edit", args: { path: "f.py", content: `v${i}` } }));
		}
		detector.observeToolEnd({
			toolName: "bash",
			args: { command: "npm test" },
			resultText: "all passed",
			isError: false,
		});
		detector.observeToolEnd(bashFail(3));
		expect(detector.takeNotes()).toEqual([]);
	});
});

describe("StuckDetector repeated-text rule", () => {
	function partial(text: string): AssistantMessage {
		return {
			role: "assistant",
			content: [{ type: "text", text }],
			api: "openai-completions",
			provider: "test",
			model: "test",
			usage: {
				input: 0,
				output: 0,
				cacheRead: 0,
				cacheWrite: 0,
				totalTokens: 0,
				cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 },
			},
			stopReason: "stop",
			timestamp: 0,
		};
	}

	it("stops when the same long line repeats five times consecutively", () => {
		const detector = new StuckDetector();
		detector.resetRun();
		const line = "the same long line again and again";
		for (let i = 1; i < 5; i++) {
			expect(detector.observePartial(partial(Array(i).fill(line).join("\n")))).toBe(false);
		}
		expect(detector.observePartial(partial(Array(5).fill(line).join("\n")))).toBe(true);
		expect(detector.stopReason).toBe("text");
	});

	it("ignores short lines and non-consecutive repeats", () => {
		const detector = new StuckDetector();
		detector.resetRun();
		expect(detector.observePartial(partial(Array(6).fill("short").join("\n")))).toBe(false);
		const long = "a much longer repeated line here";
		expect(
			detector.observePartial(
				partial(`${long}\nother text between them\n${long}\nother\n${long}\nother\n${long}\nother\n${long}`),
			),
		).toBe(false);
	});
});

describe("stop texts", () => {
	it("are the decided lines (broken-reply stop only; repeated steps never stop)", () => {
		expect(STUCK_STOP_TEXT_TEXT).toBe("Stopped: the reply repeated the same text over and over.");
		expect(STUCK_PROGRESS_QUESTION).toBe("Are you making progress, or stuck in a loop?");
	});
});

describe("runmyai-steer display entry", () => {
	it("is in the file/tree but never in the model context", () => {
		const manager = SessionManager.inMemory();
		manager.appendMessage({
			role: "user",
			content: [{ type: "text", text: "do it" }],
			timestamp: Date.now(),
		});
		manager.appendMessage({
			role: "assistant",
			content: [
				{
					type: "thinking",
					thinking: "thinking\n\nThe user just said: 'change course'",
					thinkingSignature: "reasoning_content",
				},
				{ type: "text", text: "done" },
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
			stopReason: "stop",
			timestamp: Date.now(),
		});
		const entryId = manager.appendCustomMessageEntry("runmyai-steer", "change course", true, { steeringCount: 1 });
		expect(manager.getEntry(entryId)?.type).toBe("custom_message");

		const context = manager.buildSessionContext();
		const serialized = JSON.stringify(context.messages);
		expect(serialized).toContain("The user just said: 'change course'");
		// The display entry itself (as a message of its own) must not reach the model:
		expect(context.messages.some((m) => m.role === "custom")).toBe(false);
		expect(context.messages.filter((m) => m.role === "user")).toHaveLength(1);
	});
});

describe("AgentSession stuck integration", () => {
	let harness: Harness | undefined;
	afterEach(() => {
		harness?.cleanup();
		harness = undefined;
	});

	it("tells at 5 and 10 repeats and never stops the run", async () => {
		const echoSchema = Type.Object({ value: Type.String() });
		const echo: AgentTool<typeof echoSchema> = {
			name: "echo",
			label: "Echo",
			description: "Echo",
			parameters: echoSchema,
			execute: async (_id, params) => ({
				content: [{ type: "text" as const, text: `echo ${params.value}` }],
				details: {},
			}),
		};
		harness = await createHarness({ tools: [echo] });
		harness.setResponses([
			...Array.from({ length: 12 }, () =>
				fauxAssistantMessage(fauxToolCall("echo", { value: "x" }), { stopReason: "toolUse" }),
			),
			fauxAssistantMessage("finished"),
		]);
		await harness.session.prompt("start");

		const noteTexts = harness.session.messages.flatMap((m) => {
			if (m.role !== "custom" || m.customType !== "runmyai-stuck") return [];
			return [
				typeof m.content === "string"
					? m.content
					: m.content.map((b) => (b.type === "text" ? b.text : "")).join(""),
			];
		});
		expect(noteTexts).toHaveLength(2);
		expect(noteTexts[0]).toContain("you have run the same step 5 times");
		expect(noteTexts[1]).toContain("has now run 10 times");
		expect(harness.session.consumeStuckStop()).toBeUndefined();
		expect(getAssistantTexts(harness)).toContain("finished");
		expect(getUserTexts(harness)).toEqual(["start"]);
	});
});

describe("thinking steering display entry in session", () => {
	let session: AgentSession | undefined;
	let tempDir: string;

	beforeEach(() => {
		tempDir = join(tmpdir(), `pi-stuck-test-${Date.now()}`);
		mkdirSync(tempDir, { recursive: true });
	});
	afterEach(() => {
		session?.dispose();
		session = undefined;
		if (tempDir && existsSync(tempDir)) rmSync(tempDir, { recursive: true });
	});

	it("appends the display entry after the assistant entry and keeps it out of context", async () => {
		const model = fixtureModel("anthropic", "claude-sonnet-4-6")!;
		let calls = 0;
		const agent = new Agent({
			getApiKey: () => "test-key",
			initialState: { model, systemPrompt: "Test", tools: [] },
			streamFn: (_model, _context, options) => {
				calls++;
				const stream = createAssistantMessageEventStream();
				const partial: AssistantMessage = {
					role: "assistant",
					content: [],
					api: "anthropic-messages",
					provider: "anthropic",
					model: "mock",
					usage: {
						input: 0,
						output: 0,
						cacheRead: 0,
						cacheWrite: 0,
						totalTokens: 0,
						cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 },
					},
					stopReason: "stop",
					timestamp: Date.now(),
				};
				void (async () => {
					await new Promise((r) => setTimeout(r, 1));
					stream.push({ type: "start", partial: { ...partial, content: [] } });
					if (calls === 1) {
						const chunks = ["First thought here. ", "Second starts ", "continues and ends. ", "never lands "];
						for (const chunk of chunks) {
							if (options?.signal?.aborted) {
								stream.push({
									type: "error",
									reason: "aborted",
									error: { ...partial, content: [...partial.content], stopReason: "aborted" },
								});
								return;
							}
							partial.content = [
								{
									type: "thinking",
									thinking: chunks.slice(0, chunks.indexOf(chunk) + 1).join(""),
									thinkingSignature: "reasoning_content",
								},
							];
							stream.push({
								type: "thinking_delta",
								contentIndex: 0,
								delta: chunk,
								partial: { ...partial, content: [...partial.content] },
							});
							await new Promise((r) => setTimeout(r, 1));
						}
						stream.push({ type: "done", reason: "stop", message: { ...partial, content: [...partial.content] } });
					} else {
						stream.push({
							type: "done",
							reason: "stop",
							message: {
								...partial,
								content: [
									{ type: "thinking", thinking: "and finishes. ", thinkingSignature: "reasoning_content" },
									{ type: "text", text: "Final." },
								],
							},
						});
					}
				})();
				return stream;
			},
		});
		const sessionManager = SessionManager.inMemory();
		const settingsManager = SettingsManager.create(tempDir, tempDir);
		const authStorage = inMemoryCredentialStore();
		const modelRegistry = await createModelRegistry(authStorage, tempDir);
		await authStorage.modify("anthropic", async () => ({ type: "api_key", key: "test-key" }));
		getModelRuntime(modelRegistry).registerProvider("anthropic", {
			name: "Anthropic",
			baseUrl: "https://example.test/v1",
			api: "openai-completions",
			models: [model],
		});
		session = new AgentSession({
			agent,
			sessionManager,
			settingsManager,
			cwd: tempDir,
			modelRuntime: getModelRuntime(modelRegistry),
			resourceLoader: createTestResourceLoader(),
		});
		session.setSteeringMode("all");

		let thinkingDeltas = 0;
		session.subscribe((event) => {
			if (event.type === "message_update" && event.assistantMessageEvent.type === "thinking_delta") {
				thinkingDeltas++;
				if (thinkingDeltas === 2) void session!.steer("change course");
			}
		});
		await session.prompt("do it");

		const entries = sessionManager.getEntries();
		const steerEntries = entries.filter((e) => e.type === "custom_message" && e.customType === "runmyai-steer");
		expect(steerEntries).toHaveLength(1);
		expect(steerEntries[0]).toMatchObject({ display: true });
		const context = sessionManager.buildSessionContext();
		expect(context.messages.some((m) => m.role === "custom")).toBe(false);
		const lastAssistant = [...context.messages].reverse().find((m) => m.role === "assistant");
		expect(JSON.stringify(lastAssistant?.content)).toContain("The user just said: 'change course'");
		// Delivered into the thinking: no longer on the waiting list the app shows.
		expect(session!.getSteeringMessages()).toEqual([]);
	});

	it("records what the user typed for a note-carrying steering entry (runmyai-steer-text)", async () => {
		const model = fixtureModel("anthropic", "claude-sonnet-4-6")!;
		let calls = 0;
		const agent = new Agent({
			getApiKey: () => "test-key",
			initialState: { model, systemPrompt: "Test", tools: [] },
			streamFn: (_model, _context, options) => {
				calls++;
				const stream = createAssistantMessageEventStream();
				const partial: AssistantMessage = {
					role: "assistant",
					content: [],
					api: "anthropic-messages",
					provider: "anthropic",
					model: "mock",
					usage: {
						input: 0,
						output: 0,
						cacheRead: 0,
						cacheWrite: 0,
						totalTokens: 0,
						cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 },
					},
					stopReason: "stop",
					timestamp: Date.now(),
				};
				void (async () => {
					await new Promise((r) => setTimeout(r, 1));
					stream.push({ type: "start", partial: { ...partial, content: [] } });
					if (calls === 1) {
						const chunks = ["First sentence here. ", "Second part ", "never lands. "];
						for (const chunk of chunks) {
							if (options?.signal?.aborted) {
								stream.push({
									type: "error",
									reason: "aborted",
									error: { ...partial, content: [...partial.content], stopReason: "aborted" },
								});
								return;
							}
							partial.content = [{ type: "text", text: chunks.slice(0, chunks.indexOf(chunk) + 1).join("") }];
							stream.push({
								type: "text_delta",
								contentIndex: 0,
								delta: chunk,
								partial: { ...partial, content: [...partial.content] },
							});
							await new Promise((r) => setTimeout(r, 1));
						}
						stream.push({ type: "done", reason: "stop", message: { ...partial, content: [...partial.content] } });
					} else {
						stream.push({
							type: "done",
							reason: "stop",
							message: { ...partial, content: [{ type: "text", text: "Adjusted." }] },
						});
					}
				})();
				return stream;
			},
		});
		const sessionManager = SessionManager.inMemory();
		const settingsManager = SettingsManager.create(tempDir, tempDir);
		const authStorage = inMemoryCredentialStore();
		const modelRegistry = await createModelRegistry(authStorage, tempDir);
		await authStorage.modify("anthropic", async () => ({ type: "api_key", key: "test-key" }));
		getModelRuntime(modelRegistry).registerProvider("anthropic", {
			name: "Anthropic",
			baseUrl: "https://example.test/v1",
			api: "openai-completions",
			models: [model],
		});
		session = new AgentSession({
			agent,
			sessionManager,
			settingsManager,
			cwd: tempDir,
			modelRuntime: getModelRuntime(modelRegistry),
			resourceLoader: createTestResourceLoader(),
		});
		session.setSteeringMode("all");

		let textDeltas = 0;
		session.subscribe((event) => {
			if (event.type === "message_update" && event.assistantMessageEvent.type === "text_delta") {
				textDeltas++;
				if (textDeltas === 1) void session!.steer("change course");
			}
		});
		await session.prompt("do it");

		const entries = sessionManager.getEntries();
		// The persisted user entry still carries the model's note (replay byte-identical)...
		const noteEntry = entries.find(
			(e) =>
				e.type === "message" &&
				e.message.role === "user" &&
				JSON.stringify(e.message.content).includes(
					"The user sent a new message while you were working: 'change course'.",
				),
		);
		expect(noteEntry).toBeDefined();
		// ...and a hidden runmyai-steer-text entry records what the user typed, pointing at it.
		const typed = entries.filter((e) => e.type === "custom" && e.customType === "runmyai-steer-text");
		expect(typed).toHaveLength(1);
		expect(typed[0]).toMatchObject({ data: { entryId: noteEntry!.id, text: "change course" } });
		const context = sessionManager.buildSessionContext();
		expect(JSON.stringify(context.messages)).toContain(
			"The user sent a new message while you were working: 'change course'.",
		);
		// Delivered inside the note: no longer on the waiting list the app shows.
		expect(session!.getSteeringMessages()).toEqual([]);
	});
});
