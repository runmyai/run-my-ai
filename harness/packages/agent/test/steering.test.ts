// Steering during a streaming reply: the loop cuts the stream at a
// sentence end and applies the per-phase case — prompt restart, thinking
// continuation, visible-text cut, held tool calls, bash wait abort.
import {
	type Api,
	type AssistantMessage,
	createAssistantMessageEventStream,
	type JsonObject,
	type Message,
	type Model,
	type SimpleStreamOptions,
	type TranscriptContext,
	type UserMessage,
} from "@earendil-works/pi-ai";
import { obj, str } from "@earendil-works/pi-schema";
import { describe, expect, it } from "vitest";
import { Agent } from "../src/agent.ts";
import { agentLoop, isSteeringAbort } from "../src/agent-loop.ts";
import type { AgentContext, AgentEvent, AgentLoopConfig, AgentMessage, AgentTool, StreamFn } from "../src/types.ts";

function createUsage() {
	return {
		input: 0,
		output: 0,
		cacheRead: 0,
		cacheWrite: 0,
		totalTokens: 0,
		cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 },
	};
}

function createModel(): Model<"openai-responses"> {
	return {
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
}

function assistantMsg(
	content: AssistantMessage["content"],
	stopReason: AssistantMessage["stopReason"] = "stop",
): AssistantMessage {
	return {
		role: "assistant",
		content,
		api: "openai-responses",
		provider: "openai",
		model: "mock",
		usage: createUsage(),
		stopReason,
		timestamp: Date.now(),
	};
}

function userMsg(text: string): UserMessage {
	return { role: "user", content: [{ type: "text", text }], timestamp: Date.now() };
}

const tick = () => new Promise<void>((resolve) => setTimeout(resolve, 1));

interface AttemptScript {
	thinking?: string[];
	text?: string[];
	toolCalls?: Array<{ id: string; name: string; arguments: JsonObject }>;
	finalText?: string;
	hang?: boolean;
	onStart?: () => void;
	onChunk?: (index: number) => void;
}

interface RecordedCall {
	messages: AgentMessage[];
	continueFinalMessage?: "content" | "reasoning_content";
}

function clonePartial(message: AssistantMessage): AssistantMessage {
	return { ...message, content: message.content.map((b) => ({ ...b })) };
}

/** A stream function whose attempts emit scripted chunks and honor abort. */
function scriptedStreamFn(attempts: AttemptScript[], calls: RecordedCall[]): StreamFn {
	return (_model: Model<Api>, context: TranscriptContext, options?: SimpleStreamOptions) => {
		const index = calls.length;
		calls.push({
			messages: context.messages.map((m) => JSON.parse(JSON.stringify(m)) as AgentMessage),
			continueFinalMessage: options?.continueFinalMessage,
		});
		const script = attempts[Math.min(index, attempts.length - 1)];
		const stream = createAssistantMessageEventStream();
		void (async () => {
			await tick();
			const partial = assistantMsg([]);
			const pushAborted = () =>
				stream.push({
					type: "error",
					reason: "aborted",
					error: { ...clonePartial(partial), stopReason: "aborted" },
				});
			if (options?.signal?.aborted) {
				pushAborted();
				return;
			}
			stream.push({ type: "start", partial: clonePartial(partial) });
			script.onStart?.();
			if (script.hang) {
				await new Promise<void>((resolve) => {
					if (options?.signal?.aborted) resolve();
					else options?.signal?.addEventListener("abort", () => resolve(), { once: true });
				});
				pushAborted();
				return;
			}
			let chunkIndex = 0;
			for (const chunk of script.thinking ?? []) {
				if (options?.signal?.aborted) {
					pushAborted();
					return;
				}
				let block = partial.content.find((b) => b.type === "thinking");
				if (!block) {
					block = { type: "thinking", thinking: "", thinkingSignature: "reasoning_content" };
					partial.content.push(block);
					stream.push({
						type: "thinking_start",
						contentIndex: partial.content.length - 1,
						partial: clonePartial(partial),
					});
				}
				(block as { thinking: string }).thinking += chunk;
				stream.push({
					type: "thinking_delta",
					contentIndex: partial.content.length - 1,
					delta: chunk,
					partial: clonePartial(partial),
				});
				script.onChunk?.(chunkIndex++);
				await tick();
			}
			for (const chunk of script.text ?? []) {
				if (options?.signal?.aborted) {
					pushAborted();
					return;
				}
				let block = partial.content.find((b) => b.type === "text");
				if (!block) {
					block = { type: "text", text: "" };
					partial.content.push(block);
					stream.push({
						type: "text_start",
						contentIndex: partial.content.length - 1,
						partial: clonePartial(partial),
					});
				}
				(block as { text: string }).text += chunk;
				stream.push({
					type: "text_delta",
					contentIndex: partial.content.length - 1,
					delta: chunk,
					partial: clonePartial(partial),
				});
				script.onChunk?.(chunkIndex++);
				await tick();
			}
			if (options?.signal?.aborted) {
				pushAborted();
				return;
			}
			const content = [...partial.content];
			if (script.finalText && !content.some((b) => b.type === "text")) {
				content.push({ type: "text", text: script.finalText });
			}
			for (const tc of script.toolCalls ?? []) {
				content.push({ type: "toolCall", id: tc.id, name: tc.name, arguments: tc.arguments });
			}
			const final = assistantMsg(content, script.toolCalls?.length ? "toolUse" : "stop");
			stream.push({ type: "done", reason: final.stopReason as "stop" | "toolUse", message: final });
		})();
		return stream;
	};
}

interface Harness {
	steerFlag: boolean;
	steerMessage: AgentMessage;
	config: Partial<AgentLoopConfig>;
}

function steeringConfig(steerText: string): Harness {
	const harness: Harness = {
		steerFlag: false,
		steerMessage: userMsg(steerText),
		config: {},
	};
	harness.config = {
		steeringMode: "all",
		peekSteeringMessages: async () => (harness.steerFlag ? [harness.steerMessage] : []),
		getSteeringMessages: async () => {
			if (!harness.steerFlag) return [];
			harness.steerFlag = false;
			return [harness.steerMessage];
		},
		getFollowUpMessages: async () => [],
	};
	return harness;
}

async function runLoop(
	attempts: AttemptScript[],
	extra: Partial<AgentLoopConfig>,
	tools: AgentTool[] = [],
): Promise<{ events: AgentEvent[]; messages: AgentMessage[]; calls: RecordedCall[] }> {
	const calls: RecordedCall[] = [];
	const context: AgentContext = { messages: [], tools };
	const identityConverter = (messages: AgentMessage[]): Message[] =>
		messages.filter(
			(m) => m.role === "system" || m.role === "user" || m.role === "assistant" || m.role === "toolResult",
		) as Message[];
	const stream = agentLoop(
		[userMsg("do the task")],
		context,
		{ model: createModel(), convertToLlm: identityConverter, ...extra },
		undefined,
		scriptedStreamFn(attempts, calls),
	);
	const events: AgentEvent[] = [];
	for await (const event of stream) events.push(event);
	return { events, messages: await stream.result(), calls };
}

function textOf(message: AgentMessage): string {
	if (message.role !== "assistant" && message.role !== "user" && message.role !== "toolResult") return "";
	const content = message.content;
	if (typeof content === "string") return content;
	return content.map((b) => (b.type === "text" ? b.text : b.type === "thinking" ? b.thinking : "")).join("");
}

function thinkingOf(message: AgentMessage): string {
	if (message.role !== "assistant" || typeof message.content === "string") return "";
	return message.content.map((b) => (b.type === "thinking" ? b.thinking : "")).join("");
}

describe("steering during thinking", () => {
	it("lets the reply finish, then the message gets its own answer", async () => {
		const harness = steeringConfig("what is 2 + 2?");
		const { messages, calls } = await runLoop(
			[
				{
					thinking: ["First thought here. ", "Second thought ends. ", "Third thought ends. "],
					text: ["The story starts. ", "It goes on. ", "It ends."],
					onChunk: (i) => {
						if (i === 1) harness.steerFlag = true;
					},
				},
				{ text: ["It is 4."] },
			],
			harness.config,
		);

		expect(calls).toHaveLength(2);
		expect(messages.map((m) => m.role)).toEqual(["user", "assistant", "user", "assistant"]);
		expect(thinkingOf(messages[1])).toBe("First thought here. Second thought ends. Third thought ends. ");
		expect(textOf(messages[1])).toContain("The story starts. It goes on. It ends.");
		expect(messages[1].role === "assistant" && messages[1].stopReason).toBe("stop");
		expect(textOf(messages[2])).toContain("what is 2 + 2?");
		expect(textOf(messages[3])).toBe("It is 4.");
	});
});

describe("steering during visible text", () => {
	it("cuts at a sentence end, keeps the cut text interrupted, then delivers steering as a user message", async () => {
		const harness = steeringConfig("change course");
		const cuts: AssistantMessage[] = [];
		const notes: { message: AgentMessage; userText: string }[] = [];
		const { events, messages, calls } = await runLoop(
			[
				{
					text: ["Done first. ", "Second part ends here. ", "Third part never lands. "],
					onChunk: (i) => {
						if (i === 0) harness.steerFlag = true;
					},
				},
				{ text: ["Adjusted answer."] },
			],
			{
				...harness.config,
				onSteeringTextCut: (m) => {
					cuts.push(m);
				},
				onSteeringNote: (info) => {
					notes.push(info);
				},
			},
		);

		expect(calls).toHaveLength(2);
		expect(cuts).toHaveLength(1);
		const aborted = messages.find((m) => m.role === "assistant" && m.stopReason === "aborted");
		expect(aborted).toBeDefined();
		// Cut at the first sentence end after the steer arrived.
		expect(textOf(aborted!)).toBe("Done first. ");
		const steerIdx = messages.findIndex(
			(m) =>
				m.role === "user" &&
				textOf(m).startsWith("The user sent a new message while you were working: 'change course'."),
		);
		expect(steerIdx).toBeGreaterThan(messages.indexOf(aborted!));
		expect(textOf(messages[steerIdx])).not.toContain("Already done");
		expect(textOf(messages[steerIdx])).toContain("Planned but not run yet: nothing.");
		// The session layer is told the user's own words for the note-carrying entry (its persisted text
		// stays the note; the screen shows what was typed, recorded separately).
		expect(notes).toHaveLength(1);
		expect(notes[0].userText).toBe("change course");
		expect(notes[0].message).toBe(messages[steerIdx]);
		expect(textOf(messages[messages.length - 1])).toContain("Adjusted answer.");
		expect(events.filter((e) => e.type === "agent_end")).toHaveLength(1);
	});
});

describe("steering during prompt reading", () => {
	it("aborts the read and restarts the turn with steering appended, persisting no aborted attempt", async () => {
		const harness = steeringConfig("also check the other file");
		const { events, messages, calls } = await runLoop(
			[
				{
					hang: true,
					onStart: () => {
						harness.steerFlag = true;
					},
				},
				{ text: ["After steer answer."] },
			],
			harness.config,
		);

		expect(calls).toHaveLength(2);
		expect(calls[1].messages.map((m) => m.role)).toEqual(["user", "user"]);
		expect(messages.some((m) => m.role === "assistant" && m.stopReason === "aborted")).toBe(false);
		expect(textOf(messages[messages.length - 1])).toContain("After steer answer.");
		expect(events.filter((e) => e.type === "message_end" && e.message.role === "assistant")).toHaveLength(1);
	}, 10000);
});

function makeTool(name: string, seen: string[], schema: AgentTool["parameters"]) {
	const tool: AgentTool = {
		name,
		label: name,
		description: name,
		parameters: schema,
		async execute(_id, params) {
			seen.push(`${name}:${JSON.stringify(params)}`);
			return { content: [{ type: "text", text: `${name} done` }], details: {} };
		},
	};
	return tool;
}

describe("held tool calls", () => {
	const readSchema = obj({ path: str() });
	const editSchema = obj({ path: str(), content: str() });

	async function heldScenario(secondAttempt: AttemptScript) {
		const harness = steeringConfig("wait, use the other file");
		const seen: string[] = [];
		const tools = [makeTool("read", seen, readSchema), makeTool("edit", seen, editSchema)];
		const run = await runLoop(
			[
				{
					// No sentence terminator: steering must not cut the text before the calls are written.
					text: ["Working on it "],
					toolCalls: [
						{ id: "r1", name: "read", arguments: { path: "a.py" } },
						{ id: "e1", name: "edit", arguments: { path: "b.py", content: "new" } },
					],
					onChunk: () => {
						harness.steerFlag = true;
					},
				},
				secondAttempt,
				{ text: ["All done."] },
			],
			harness.config,
			tools,
		);
		return { ...run, seen };
	}

	it("runs read-like calls, holds changing ones with a held result, and executes a re-emitted call", async () => {
		const { messages, seen } = await heldScenario({
			toolCalls: [{ id: "e2", name: "edit", arguments: { path: "b.py", content: "new" } }],
		});

		expect(seen.filter((s) => s.startsWith("read:"))).toEqual(['read:{"path":"a.py"}']);
		expect(seen.filter((s) => s.startsWith("edit:"))).toEqual(['edit:{"path":"b.py","content":"new"}']);
		const heldResult = messages.find((m) => m.role === "toolResult" && m.toolCallId === "e1");
		expect(heldResult).toBeDefined();
		expect(textOf(heldResult!)).toBe(
			'Held — not run yet. The user sent a new message while this step was being written, so it was not run. To run it exactly as written, call edit again with run_held: "h1" (other arguments are ignored), or send the call again, change it, or drop it.',
		);
		const steer = messages.find((m) => m.role === "user" && textOf(m).startsWith("The user sent a new message"));
		expect(steer).toBeDefined();
		expect(textOf(steer!)).toContain("Planned but not run yet:");
		expect(textOf(steer!)).toContain("h1");
	});

	it("runs the held call exactly as written when run_held is given", async () => {
		const { seen } = await heldScenario({
			toolCalls: [{ id: "e2", name: "edit", arguments: { run_held: "h1" } }],
		});
		expect(seen.filter((s) => s.startsWith("edit:"))).toEqual(['edit:{"path":"b.py","content":"new"}']);
	});

	it("runs an ordinary call whose run_held names no held step ('true')", async () => {
		const { seen } = await heldScenario({
			toolCalls: [{ id: "e2", name: "edit", arguments: { path: "c.py", content: "x", run_held: "true" } }],
		});
		expect(seen.filter((s) => s.startsWith("edit:"))).toEqual(['edit:{"path":"c.py","content":"x"}']);
	});

	it("reports an unknown held id without executing anything", async () => {
		const { messages, seen } = await heldScenario({
			toolCalls: [{ id: "e2", name: "edit", arguments: { run_held: "h9" } }],
		});
		expect(seen.filter((s) => s.startsWith("edit:"))).toEqual([]);
		const result = messages.find((m) => m.role === "toolResult" && m.toolCallId === "e2");
		expect(textOf(result!)).toContain("No held step");
	});
});

describe("steering during a running bash wait", () => {
	it("aborts only the tool's wait; the run continues and steering is delivered", async () => {
		const harness = steeringConfig("skip the long command");
		let toolSawAbort = false;
		let sawSteeringReason = false;
		const bash: AgentTool = {
			name: "bash",
			label: "bash",
			description: "bash",
			parameters: obj({ command: str() }),
			async execute(_id, _params, signal) {
				harness.steerFlag = true;
				await new Promise<void>((resolve) => {
					if (signal?.aborted) resolve();
					else signal?.addEventListener("abort", () => resolve(), { once: true });
					setTimeout(resolve, 5000);
				});
				toolSawAbort = signal?.aborted ?? false;
				sawSteeringReason = isSteeringAbort(signal);
				return { content: [{ type: "text", text: "still running in background" }], details: {} };
			},
		};
		const { messages } = await runLoop(
			[
				{ toolCalls: [{ id: "b1", name: "bash", arguments: { command: "sleep 100" } }] },
				{ text: ["Switched course."] },
			],
			harness.config,
			[bash],
		);
		expect(toolSawAbort).toBe(true);
		// The tool can tell steering from a pause of the whole run (a pause stops the command).
		expect(sawSteeringReason).toBe(true);
		expect(messages.some((m) => m.role === "user" && textOf(m).startsWith("The user sent a new message"))).toBe(true);
		expect(textOf(messages[messages.length - 1])).toContain("Switched course.");
	}, 10000);
});

describe("steering arriving during preparation", () => {
	it("delivers it at the same turn boundary in all mode, alongside already-pending steering", async () => {
		const queue: AgentMessage[] = [];
		let prepared = false;
		const { messages, calls } = await runLoop(
			[
				{
					text: ["Turn one."],
					onChunk: () => {
						queue.push(userMsg("first steering"));
					},
				},
				{ text: ["Turn two."] },
				{ text: ["Turn three."] },
			],
			{
				steeringMode: "all",
				peekSteeringMessages: async () => [...queue],
				getSteeringMessages: async () => queue.splice(0),
				getFollowUpMessages: async () => [],
				prepareNextTurn: async () => {
					if (!prepared) {
						prepared = true;
						queue.push(userMsg("during preparation"));
					}
					return undefined;
				},
			},
		);
		expect(calls).toHaveLength(2);
		const secondRequestTexts = calls[1].messages.map((m) => textOf(m));
		// The first steering message carries the steering note prefix, so match by inclusion.
		expect(secondRequestTexts.some((t) => t.includes("first steering"))).toBe(true);
		expect(secondRequestTexts).toContain("during preparation");
		expect(messages[messages.length - 1]).toBeDefined();
	});
});

describe("Agent queue wiring", () => {
	it("agent.steer during thinking is delivered after the reply, its files kept beside the note", async () => {
		const calls: RecordedCall[] = [];
		const agent = new Agent({
			initialState: { model: createModel(), systemPrompt: "", tools: [] },
			streamFn: scriptedStreamFn(
				[
					{ thinking: ["Plan one here. ", "Plan two starts ", "plan two ends. "], text: ["First answer."] },
					{ text: ["Final answer."] },
				],
				calls,
			),
			sessionId: "steer-test",
		});
		agent.steeringMode = "all";
		let thinkingDeltas = 0;
		agent.subscribe((event) => {
			if (event.type === "message_update" && event.assistantMessageEvent.type === "thinking_delta") {
				thinkingDeltas++;
				if (thinkingDeltas === 2) {
					agent.steer({
						role: "user",
						content: [
							{ type: "text", text: "use the blue file instead" },
							{ type: "text", text: '<file name="blue.txt">blue</file>' },
						],
						timestamp: 1,
					});
				}
			}
		});
		await agent.prompt("do it");
		const last = agent.state.messages[agent.state.messages.length - 1];
		expect(calls).toHaveLength(2);
		const steered = agent.state.messages[agent.state.messages.length - 2];
		const content = steered.role === "user" && Array.isArray(steered.content) ? steered.content : [];
		expect(content[0]).toMatchObject({ type: "text" });
		expect(textOf(steered)).toContain("while you were working: 'use the blue file instead'.");
		expect(content[1]).toEqual({ type: "text", text: '<file name="blue.txt">blue</file>' });
		expect(textOf(last)).toContain("Final answer.");
	});
});

describe("news in the steering queue", () => {
	it("never cuts a thought; it goes in at the next step, after the reply's current message", async () => {
		const calls: RecordedCall[] = [];
		const agent = new Agent({
			initialState: { model: createModel(), systemPrompt: "", tools: [] },
			streamFn: scriptedStreamFn(
				[
					{ thinking: ["Plan one here. ", "Plan two starts ", "plan two ends. "], text: ["First answer."] },
					{ text: ["Saw it."] },
				],
				calls,
			),
			sessionId: "news-test",
		});
		agent.steeringMode = "all";
		let thinkingDeltas = 0;
		agent.subscribe((event) => {
			if (event.type === "message_update" && event.assistantMessageEvent.type === "thinking_delta") {
				thinkingDeltas++;
				if (thinkingDeltas === 2) {
					agent.steer({
						role: "custom",
						customType: "runmyai-job-notice",
						content: "Background job finished",
						display: false,
						timestamp: 1,
					} as never);
				}
			}
		});
		await agent.prompt("do it");
		const roles = agent.state.messages.map((m) => m.role);
		expect(roles).toEqual(["user", "assistant", "custom", "assistant"]);
		const first = agent.state.messages[1];
		expect(thinkingOf(first)).not.toContain("The user just said");
		expect(textOf(first)).toContain("First answer.");
		expect(calls).toHaveLength(2);
	});
});

describe("resuming a paused reply", () => {
	function resumeAgent(attempts: AttemptScript[], calls: RecordedCall[]): Agent {
		return new Agent({
			initialState: {
				model: createModel(),
				systemPrompt: "",
				tools: [],
				messages: [userMsg("tell me a story")],
			},
			streamFn: scriptedStreamFn(attempts, calls),
			sessionId: "resume-test",
		});
	}

	it("continues a reply paused in its text: the text is joined, one new message", async () => {
		const calls: RecordedCall[] = [];
		const agent = resumeAgent([{ text: [" lived a fox."] }], calls);
		const events: AgentEvent[] = [];
		agent.subscribe((e) => {
			events.push(e);
		});
		const paused = assistantMsg(
			[
				{ type: "thinking", thinking: "A short story.", thinkingSignature: "reasoning_content" },
				{ type: "text", text: "Once upon a time there" },
				{ type: "toolCall", id: "t1", name: "read", arguments: { path: "half" } },
			],
			"aborted",
		);
		await agent.resume(paused, "content");

		expect(calls).toHaveLength(1);
		expect(calls[0].continueFinalMessage).toBe("content");
		const sent = calls[0].messages[calls[0].messages.length - 1] as AssistantMessage;
		// Sent as a finished message (aborted ones are dropped before conversion), without the half tool call.
		expect(sent.stopReason).toBe("stop");
		expect(sent.content.some((b) => b.type === "toolCall")).toBe(false);
		expect(textOf(sent)).toContain("Once upon a time there");

		const last = agent.state.messages[agent.state.messages.length - 1] as AssistantMessage;
		expect(agent.state.messages).toHaveLength(2);
		expect(last.content.filter((b) => b.type === "text").map((b) => (b as { text: string }).text)).toEqual([
			"Once upon a time there lived a fox.",
		]);
		expect(thinkingOf(last)).toBe("A short story.");
		expect(last.stopReason).toBe("stop");
		expect(events.filter((e) => e.type === "message_start")).toHaveLength(1);
		expect(events.filter((e) => e.type === "message_end")).toHaveLength(1);
		const deltas = events.flatMap((e) => (e.type === "message_update" ? [e.assistantMessageEvent] : []));
		expect(deltas.filter((d) => d.type === "text_delta").map((d) => (d as { delta: string }).delta)).toEqual([
			" lived a fox.",
		]);
	});

	it("keeps when each part began, the pause left out", async () => {
		const paused = assistantMsg(
			[
				{ type: "thinking", thinking: "A short story.", thinkingSignature: "reasoning_content" },
				{ type: "text", text: "Once upon a time there" },
				{ type: "toolCall", id: "t1", name: "read", arguments: { path: "half" } },
			],
			"aborted",
		);
		// Thought from 1 s on, wrote from 5 s on, paused at 9 s.
		const agent = resumeAgent([{ text: [" lived a fox."] }], []);
		await agent.resume({ ...paused, durationMs: 9000, partsMs: [1000, 5000, 8000] }, "content");
		expect((agent.state.messages.at(-1) as AssistantMessage).partsMs).toEqual([-8000, -4000]);
		// A paused reply from before the times were kept.
		const old = resumeAgent([{ text: [" lived a fox."] }], []);
		await old.resume(paused, "content");
		expect(old.state.messages.at(-1)).not.toHaveProperty("partsMs");
	});

	it("continues a reply paused in its thinking in the thinking", async () => {
		const calls: RecordedCall[] = [];
		const agent = resumeAgent([{ thinking: [" then answer."], text: ["Hello."] }], calls);
		const paused = assistantMsg(
			[{ type: "thinking", thinking: "Plan first,", thinkingSignature: "reasoning_content" }],
			"aborted",
		);
		await agent.resume(paused, "reasoning_content");
		expect(calls[0].continueFinalMessage).toBe("reasoning_content");
		const last = agent.state.messages[agent.state.messages.length - 1];
		expect(thinkingOf(last)).toBe("Plan first, then answer.");
		expect(textOf(last)).toContain("Hello.");
	});

	it("a resumed reply paused again before a word keeps what it had, marked aborted", async () => {
		const calls: RecordedCall[] = [];
		const agent = resumeAgent([{ hang: true }], calls);
		const paused = assistantMsg([{ type: "text", text: "Half a line" }], "aborted");
		agent.subscribe((e) => {
			if (e.type === "message_start") setTimeout(() => agent.abort(), 5);
		});
		await agent.resume(paused, "content");
		const last = agent.state.messages[agent.state.messages.length - 1] as AssistantMessage;
		expect(last.stopReason).toBe("aborted");
		expect(textOf(last)).toBe("Half a line");
	});
});
