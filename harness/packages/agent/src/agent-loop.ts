/**
 * Agent loop that works with AgentMessage throughout.
 * Transforms to Message[] only at the LLM call boundary.
 */

import {
	type AssistantMessage,
	type AssistantMessageEvent,
	type ClientIdentity,
	EventStream,
	getCurrentTools,
	getToolStateChanges,
	mergeClientIdentity,
	normalizeContext,
	PI_ATTRIBUTION,
	type SystemMessage,
	type ToolResultMessage,
	type ToolStateChanges,
	toToolDeclaration,
	validateToolArguments,
} from "@earendil-works/pi-ai";
import { getDefaultStreamFn } from "./stream-fn.ts";
import type {
	AgentContext,
	AgentEvent,
	AgentLoopConfig,
	AgentMessage,
	AgentTool,
	AgentToolCall,
	AgentToolCallOutcome,
	AgentToolResult,
	PrepareNextTurnContext,
	StreamFn,
} from "./types.ts";

export type AgentEventSink = (event: AgentEvent) => Promise<void> | void;

/**
 * Request identity of agent loops: pi-ai's defaults with provider attribution to pi. `AgentLoopConfig.identity`
 * overrides it field by field.
 */
export const DEFAULT_AGENT_IDENTITY: ClientIdentity = { attribution: PI_ATTRIBUTION };

/**
 * Start an agent loop with a new prompt message.
 * The prompt is added to the context and events are emitted for it.
 */
export function agentLoop(
	prompts: AgentMessage[],
	context: AgentContext,
	config: AgentLoopConfig,
	signal: AbortSignal | undefined,
	streamFn: StreamFn,
): EventStream<AgentEvent, AgentMessage[]> {
	const stream = createAgentStream();

	void runAgentLoop(
		prompts,
		context,
		config,
		async (event) => {
			stream.push(event);
		},
		signal,
		streamFn,
	).then((messages) => {
		stream.end(messages);
	});

	return stream;
}

/**
 * Continue an agent loop from the current context without adding a new message.
 * Used for retries - context already has user message or tool results.
 *
 * **Important:** The last message in context must convert to a `user` or `toolResult` message
 * via `convertToLlm`. If it doesn't, the LLM provider will reject the request.
 * This cannot be validated here since `convertToLlm` is only called once per turn.
 */
export function agentLoopContinue(
	context: AgentContext,
	config: AgentLoopConfig,
	signal: AbortSignal | undefined,
	streamFn: StreamFn,
): EventStream<AgentEvent, AgentMessage[]> {
	if (context.messages.length === 0) {
		throw new Error("Cannot continue: no messages in context");
	}

	if (context.messages[context.messages.length - 1].role === "assistant") {
		throw new Error("Cannot continue from message role: assistant");
	}

	const stream = createAgentStream();

	void runAgentLoopContinue(
		context,
		config,
		async (event) => {
			stream.push(event);
		},
		signal,
		streamFn,
	).then((messages) => {
		stream.end(messages);
	});

	return stream;
}

export async function runAgentLoop(
	prompts: AgentMessage[],
	context: AgentContext,
	config: AgentLoopConfig,
	emit: AgentEventSink,
	signal: AbortSignal | undefined,
	streamFn: StreamFn,
): Promise<AgentMessage[]> {
	const initialMessages = declareToolChanges(context, prompts);
	const newMessages: AgentMessage[] = [...initialMessages];
	const currentContext: AgentContext = {
		...context,
		messages: [...context.messages, ...initialMessages],
	};

	await emit({ type: "agent_start" });
	await emit({ type: "turn_start" });
	for (const message of initialMessages) {
		await emit({ type: "message_start", message });
		await emit({ type: "message_end", message });
	}

	await runLoop(currentContext, newMessages, config, signal, emit, streamFn ?? getDefaultStreamFn());
	return newMessages;
}

/**
 * A paused reply to continue: the run's first response writes on from the end of [message] (the
 * provider continues the final assistant message, in its thinking or in its text), and the merged
 * message replaces it as one new message.
 */
export interface ResumeFrom {
	message: AssistantMessage;
	continueFinalMessage: "content" | "reasoning_content";
}

export async function runAgentLoopContinue(
	context: AgentContext,
	config: AgentLoopConfig,
	emit: AgentEventSink,
	signal: AbortSignal | undefined,
	streamFn: StreamFn,
	resume?: ResumeFrom,
): Promise<AgentMessage[]> {
	if (context.messages.length === 0) {
		throw new Error("Cannot continue: no messages in context");
	}

	// A resumed reply follows whatever its paused message followed; the paused message itself is the base.
	if (!resume && context.messages[context.messages.length - 1].role === "assistant") {
		throw new Error("Cannot continue from message role: assistant");
	}

	const newMessages: AgentMessage[] = [];
	const currentContext: AgentContext = { ...context, messages: [...context.messages] };

	await emit({ type: "agent_start" });
	await emit({ type: "turn_start" });

	await runLoop(currentContext, newMessages, config, signal, emit, streamFn ?? getDefaultStreamFn(), resume);
	return newMessages;
}

function createAgentStream(): EventStream<AgentEvent, AgentMessage[]> {
	return new EventStream<AgentEvent, AgentMessage[]>(
		(event: AgentEvent) => event.type === "agent_end",
		(event: AgentEvent) => (event.type === "agent_end" ? event.messages : []),
	);
}

/**
 * Main loop logic shared by agentLoop and agentLoopContinue.
 */
async function runLoop(
	initialContext: AgentContext,
	newMessages: AgentMessage[],
	initialConfig: AgentLoopConfig,
	signal: AbortSignal | undefined,
	emit: AgentEventSink,
	streamFunction: StreamFn,
	resume?: ResumeFrom,
): Promise<void> {
	let currentContext = initialContext;
	let resumeFrom = resume;
	let config = initialConfig;
	let lastCompletedTurn: PrepareNextTurnContext | undefined;
	let explicitContinuation = false;
	const heldCalls: HeldToolCall[] = [];
	let heldCounter = 0;
	const executedNotes: string[] = [];
	// Check for steering messages at start (user may have typed while waiting)
	let pendingMessages: AgentMessage[] = (await config.getSteeringMessages?.()) || [];

	// Outer loop: continues when queued follow-up messages arrive after agent would stop
	while (true) {
		let hasMoreToolCalls = true;

		// Inner loop: process tool calls and steering messages
		while (hasMoreToolCalls || pendingMessages.length > 0) {
			let preparedMessages: AgentMessage[] = [];
			if (lastCompletedTurn) {
				const nextTurnSnapshot = await config.prepareNextTurn?.(lastCompletedTurn);
				if (nextTurnSnapshot) {
					currentContext = nextTurnSnapshot.context ?? currentContext;
					preparedMessages = nextTurnSnapshot.messages ?? [];
					config = {
						...config,
						model: nextTurnSnapshot.model ?? config.model,
						reasoning:
							nextTurnSnapshot.thinkingLevel === undefined
								? config.reasoning
								: nextTurnSnapshot.thinkingLevel === "off"
									? undefined
									: nextTurnSnapshot.thinkingLevel,
					};
				}
				// Preparation can be long-running (for example, compaction). Pick up steering
				// queued while it ran, appending to anything already pending so a message
				// sent during compaction is still delivered at this turn boundary. In
				// one-at-a-time mode that would deliver two messages in one turn, so
				// there the re-poll only happens when nothing is already pending.
				if (pendingMessages.length === 0 || config.steeringMode === "all") {
					const arrivedDuringPrepare = (await config.getSteeringMessages?.()) || [];
					if (arrivedDuringPrepare.length > 0) pendingMessages = [...pendingMessages, ...arrivedDuringPrepare];
				}
				await emit({ type: "turn_start" });
			}

			// Process prepared and queued messages before the next assistant response.
			for (const message of declareToolChanges(currentContext, [...preparedMessages, ...pendingMessages])) {
				await emit({ type: "message_start", message });
				await emit({ type: "message_end", message });
				currentContext.messages.push(message);
				newMessages.push(message);
			}
			pendingMessages = [];

			const requestUpdate = await config.prepareRequest?.(
				{
					context: currentContext,
					model: config.model,
					thinkingLevel: config.reasoning ?? "off",
				},
				signal,
			);
			if (requestUpdate) {
				currentContext = requestUpdate.context ?? currentContext;
				config = {
					...config,
					model: requestUpdate.model ?? config.model,
					reasoning:
						requestUpdate.thinkingLevel === undefined
							? config.reasoning
							: requestUpdate.thinkingLevel === "off"
								? undefined
								: requestUpdate.thinkingLevel,
				};
			}

			// Stream assistant response
			const outcome = await streamAssistantResponse(
				currentContext,
				config,
				signal,
				emit,
				streamFunction,
				resumeFrom,
			);
			resumeFrom = undefined;
			const message = outcome.message;
			if (outcome.injectedSteering) newMessages.push(...outcome.injectedSteering);
			newMessages.push(message);

			if (outcome.textCutSteering) {
				// Visible-text steering cut: the partial stands (aborted, interrupted
				// mark appended by the session layer), steering follows as user
				// messages in this same run instead of ending it.
				lastCompletedTurn = {
					message,
					toolResults: [],
					context: currentContext,
					newMessages,
				};
				const cutDecision = await config.finishTurn?.(lastCompletedTurn, signal);
				await emit({ type: "turn_end", message, toolResults: [] });
				if (cutDecision?.action === "end") {
					await emit({ type: "agent_end", messages: newMessages });
					return;
				}
				const cutFirst = outcome.textCutSteering[0];
				pendingMessages = withSteeringNote(
					outcome.textCutSteering,
					executedNotes,
					heldCalls.map((h) => `${describeToolCall(h.toolCall)} (held as ${h.id})`),
				);
				await noteSteeringText(config, pendingMessages, cutFirst);
				continue;
			}

			if (message.stopReason === "error" || message.stopReason === "aborted") {
				lastCompletedTurn = {
					message,
					toolResults: [],
					context: currentContext,
					newMessages,
				};
				await config.finishTurn?.(lastCompletedTurn, signal);
				await emit({ type: "turn_end", message, toolResults: [] });
				await emit({ type: "agent_end", messages: newMessages });
				return;
			}

			// Check for tool calls
			const toolCalls = message.content.filter((c) => c.type === "toolCall");

			const toolResults: ToolResultMessage[] = [];
			hasMoreToolCalls = false;
			const heldThisTurn = new Set<string>();
			const heldToolCallIds = new Set<string>();
			let sawSteeringThisTurn = outcome.steeringSeen === true;
			if (toolCalls.length > 0) {
				// A "length" stop means the output was cut off by the token limit, so
				// every tool call in the message may carry truncated arguments. Fail
				// them all instead of executing potentially borked calls.
				let executedToolBatch: ExecutedToolCallBatch;
				const steeringWaiting =
					message.stopReason !== "length" &&
					config.peekSteeringMessages !== undefined &&
					config.steeringMode === "all" &&
					(await config.peekSteeringMessages()).length > 0;
				if (steeringWaiting) sawSteeringThisTurn = true;
				if (steeringWaiting && toolCalls.some((tc) => !READ_LIKE_TOOLS.has(tc.name))) {
					// Steering arrived while the calls were being written: run the
					// read-like calls, hold the changing ones (answered with a held
					// result naming their short id), and let steering go in first.
					const readCalls = toolCalls.filter((tc) => READ_LIKE_TOOLS.has(tc.name));
					const changingCalls = toolCalls.filter((tc) => !READ_LIKE_TOOLS.has(tc.name));
					const heldIds = new Map<string, string>();
					for (const tc of changingCalls) {
						const id = `h${++heldCounter}`;
						heldIds.set(tc.id, id);
						heldCalls.push({ id, toolCall: tc });
						heldThisTurn.add(id);
						heldToolCallIds.add(tc.id);
					}
					const readBatch =
						readCalls.length > 0
							? await executeToolCalls(currentContext, message, config, signal, emit, {
									onlyToolCalls: readCalls,
									heldCalls,
								})
							: { messages: [], terminate: false };
					const heldMessages: ToolResultMessage[] = [];
					for (const tc of changingCalls) {
						const finalized: FinalizedToolCallOutcome = {
							toolCall: tc,
							result: {
								content: [{ type: "text", text: heldResultText(tc, heldIds.get(tc.id)!) }],
								details: { held: heldIds.get(tc.id)! },
							},
							isError: false,
						};
						await emit({
							type: "tool_execution_start",
							toolCallId: tc.id,
							toolName: tc.name,
							args: tc.arguments,
						});
						await emitToolExecutionEnd(finalized, emit);
						const heldMessage = createToolResultMessage(finalized);
						await emitToolResultMessage(heldMessage, emit);
						heldMessages.push(heldMessage);
					}
					const byId = new Map<string, ToolResultMessage>();
					for (const m of [...readBatch.messages, ...heldMessages]) byId.set(m.toolCallId, m);
					executedToolBatch = {
						messages: toolCalls.map((tc) => byId.get(tc.id)!).filter(Boolean),
						terminate: false,
					};
				} else {
					executedToolBatch =
						message.stopReason === "length"
							? await failToolCallsFromTruncatedMessage(toolCalls, emit)
							: await executeToolCalls(currentContext, message, config, signal, emit, { heldCalls });
				}
				toolResults.push(...executedToolBatch.messages);
				if (executedToolBatch.steeringSeen) sawSteeringThisTurn = true;
				hasMoreToolCalls = !executedToolBatch.terminate;

				for (const result of toolResults) {
					currentContext.messages.push(result);
					newMessages.push(result);
				}
				const resultById = new Map(toolResults.map((r) => [r.toolCallId, r]));
				for (const tc of toolCalls) {
					if (heldToolCallIds.has(tc.id)) continue;
					const result = resultById.get(tc.id);
					if (result) {
						executedNotes.push(`${describeToolCall(tc)}${result.isError ? " (failed)" : ""}`);
					}
				}
			}
			// Held calls from earlier turns that were not run or re-emitted this turn are dropped.
			for (let i = heldCalls.length - 1; i >= 0; i--) {
				if (!heldThisTurn.has(heldCalls[i].id)) heldCalls.splice(i, 1);
			}

			lastCompletedTurn = {
				message,
				toolResults,
				context: currentContext,
				newMessages,
			};
			const decision = await config.finishTurn?.(lastCompletedTurn, signal);
			await emit({ type: "turn_end", message, toolResults });

			if (decision?.action === "end") {
				await emit({ type: "agent_end", messages: newMessages });
				return;
			}

			explicitContinuation = decision?.action === "continue";
			pendingMessages = (await config.getSteeringMessages?.()) || [];
			if (pendingMessages.length > 0 && sawSteeringThisTurn) {
				const boundaryFirst = pendingMessages[0];
				pendingMessages = withSteeringNote(
					pendingMessages,
					executedNotes,
					heldCalls.map((h) => `${describeToolCall(h.toolCall)} (held as ${h.id})`),
				);
				await noteSteeringText(config, pendingMessages, boundaryFirst);
			}
			if (hasMoreToolCalls || pendingMessages.length > 0) {
				explicitContinuation = false;
			}
		}

		// Agent would stop here. Check for follow-up messages.
		const followUpMessages = (await config.getFollowUpMessages?.()) || [];
		if (followUpMessages.length > 0) {
			// Set as pending so inner loop processes them
			explicitContinuation = false;
			pendingMessages = followUpMessages;
			continue;
		}

		// No natural request was selected, so fulfill the continuation decision with one context-only turn.
		if (explicitContinuation) {
			explicitContinuation = false;
			continue;
		}

		// No more messages, exit
		break;
	}

	await emit({ type: "agent_end", messages: newMessages });
}

/**
 * Declare tool loadout changes to the model.
 *
 * `context.tools` is what the runtime can execute; the transcript's system messages declare
 * what the model may call. Before each request the difference becomes `toolsAdded` and
 * `toolsRemoved` on a system message. When a pending system message exists, its tool fields
 * are treated as intent and replaced with the delta between the committed transcript and
 * the executable set, so replay always yields exactly `context.tools`. Otherwise a new
 * system message is inserted before the first non-system pending message.
 */
function declareToolChanges(context: AgentContext, pendingMessages: AgentMessage[]): AgentMessage[] {
	let systemIndex = -1;
	for (let i = pendingMessages.length - 1; i >= 0; i--) {
		if (pendingMessages[i].role === "system") {
			systemIndex = i;
			break;
		}
	}
	const pending = pendingMessages[systemIndex] as SystemMessage | undefined;
	const baseline = pending
		? pendingMessages.map((message, index) =>
				index === systemIndex ? withToolChanges(pending, NO_CHANGES) : message,
			)
		: pendingMessages;
	const changes = getToolStateChanges(
		getCurrentTools([...context.messages, ...baseline]),
		(context.tools ?? []).map(toToolDeclaration),
	);
	const unchanged = changes.toolsAdded.length === 0 && changes.toolsRemoved.length === 0;

	if (pending) {
		// Keep the caller's message object when it already declares no tool changes.
		if (unchanged && !pending.toolsAdded?.length && !pending.toolsRemoved?.length) return pendingMessages;
		return baseline.map((message, index) => (index === systemIndex ? withToolChanges(pending, changes) : message));
	}
	if (unchanged) return pendingMessages;
	const update = withToolChanges({ role: "system", content: "", timestamp: Date.now() }, changes);
	const insertIndex = pendingMessages.findIndex((message) => message.role !== "system");
	const index = insertIndex === -1 ? pendingMessages.length : insertIndex;
	return [...pendingMessages.slice(0, index), update, ...pendingMessages.slice(index)];
}

const NO_CHANGES: ToolStateChanges = { toolsAdded: [], toolsRemoved: [] };

/** Copy a system message with its tool fields replaced by `changes`; empty lists omit the field. */
function withToolChanges(message: SystemMessage, { toolsAdded, toolsRemoved }: ToolStateChanges): SystemMessage {
	const { toolsAdded: _added, toolsRemoved: _removed, ...rest } = message;
	return {
		...rest,
		...(toolsAdded.length > 0 ? { toolsAdded } : {}),
		...(toolsRemoved.length > 0 ? { toolsRemoved } : {}),
	};
}

/** Tools whose calls may run even when steering is waiting (they change nothing). */
const READ_LIKE_TOOLS = new Set(["read", "look_back"]);

interface HeldToolCall {
	id: string;
	toolCall: AgentToolCall;
}

interface StreamOutcome {
	message: AssistantMessage;
	/** Steering messages already emitted (message_start/end) inside the stream restart (prompt case). */
	injectedSteering?: AgentMessage[];
	/** Visible-text cut: steering drained at the cut, to deliver as the next turn's pending messages. */
	textCutSteering?: AgentMessage[];
	/** Steering was peeked at some point while this reply streamed. */
	steeringSeen?: boolean;
}

/** Index just past the first sentence boundary in `text`, or -1 when there is none yet. */
function sentenceEndIndex(text: string): number {
	const match = /[.!?…]+["'”’)\]]?\s|\n\s*\n/.exec(text);
	return match ? match.index + match[0].length : -1;
}

function thinkingTextOf(message: AssistantMessage): string {
	return message.content.map((b) => (b.type === "thinking" ? b.thinking : "")).join("");
}

function textOfMessage(message: AgentMessage): string {
	if (!("content" in message)) return "";
	const content: unknown = message.content;
	if (typeof content === "string") return content;
	if (!Array.isArray(content)) return "";
	return content
		.map((block: unknown) => {
			if (typeof block !== "object" || block === null) return "";
			const b = block as { type?: unknown; text?: unknown; thinking?: unknown };
			if (b.type === "text" && typeof b.text === "string") return b.text;
			if (b.type === "thinking" && typeof b.thinking === "string") return b.thinking;
			return "";
		})
		.join("\n");
}

function describeToolCall(toolCall: AgentToolCall): string {
	const args = toolCall.arguments as Record<string, unknown>;
	const detail =
		typeof args.path === "string"
			? args.path
			: typeof args.command === "string"
				? args.command
				: typeof args.value === "string"
					? args.value
					: "";
	const trimmed = detail.replace(/\s+/g, " ").trim().slice(0, 60);
	return trimmed ? `${toolCall.name} ${trimmed}` : toolCall.name;
}

function stableStringify(value: unknown): string {
	if (Array.isArray(value)) return `[${value.map(stableStringify).join(",")}]`;
	if (value && typeof value === "object") {
		const entries = Object.entries(value as Record<string, unknown>).sort(([a], [b]) => (a < b ? -1 : 1));
		return `{${entries.map(([k, v]) => `${JSON.stringify(k)}:${stableStringify(v)}`).join(",")}}`;
	}
	return JSON.stringify(value) ?? "undefined";
}

function heldResultText(toolCall: AgentToolCall, heldId: string): string {
	return `Held — not run yet. The user sent a new message while this step was being written, so it was not run. To run it exactly as written, call ${toolCall.name} again with run_held: "${heldId}" (other arguments are ignored), or send the call again, change it, or drop it.`;
}

function unknownHeldText(heldId: string): string {
	return `No held step "${heldId}" exists (it may already have run or been dropped). Send the call in full instead.`;
}

function steeringNote(firstText: string, done: string[], planned: string[]): string {
	const doneText = done.length > 0 ? done.join("; ") : "nothing";
	const plannedText = planned.length > 0 ? planned.join("; ") : "nothing";
	return (
		`The user sent a new message while you were working: '${firstText}'. ` +
		"Read it and adjust your work to it. Do not drop anything you were doing or planned to do unless this message changes it. " +
		`Already done before it arrived: ${doneText}. Planned but not run yet: ${plannedText}. ` +
		"If the message is only a question, answer it briefly and don't change your work because of it."
	);
}

/** Replace the first steering message's text with the steering note (which quotes it). */
function withSteeringNote(messages: AgentMessage[], done: string[], planned: string[]): AgentMessage[] {
	if (messages.length === 0) return messages;
	const [first, ...rest] = messages;
	if (first.role !== "user") return messages;
	const note = steeringNote(textOfMessage(first), done, planned);
	if (typeof first.content === "string") {
		return [{ ...first, content: note }, ...rest];
	}
	let replaced = false;
	const content = first.content.map((block) => {
		if (!replaced && block.type === "text") {
			replaced = true;
			return { ...block, text: note };
		}
		return block;
	});
	const nextContent = replaced ? content : [{ type: "text" as const, text: note }, ...content];
	return [{ ...first, content: nextContent }, ...rest];
}

/** Tells the session layer what the user typed for a note-carrying steering entry (registered message). */
async function noteSteeringText(
	config: AgentLoopConfig,
	noted: AgentMessage[],
	originalFirst: AgentMessage | undefined,
): Promise<void> {
	if (!config.onSteeringNote || !originalFirst || originalFirst.role !== "user" || noted.length === 0) return;
	await config.onSteeringNote({ message: noted[0], userText: textOfMessage(originalFirst) });
}

function thinkingInsertText(steering: AgentMessage[]): string {
	return steering.map((m) => `The user just said: '${textOfMessage(m)}'`).join("\n");
}

function sumUsage(a: AssistantMessage["usage"], b: AssistantMessage["usage"]): AssistantMessage["usage"] {
	return {
		input: a.input + b.input,
		output: a.output + b.output,
		cacheRead: a.cacheRead + b.cacheRead,
		cacheWrite: a.cacheWrite + b.cacheWrite,
		totalTokens: a.totalTokens + b.totalTokens,
		cost: {
			input: a.cost.input + b.cost.input,
			output: a.cost.output + b.cost.output,
			cacheRead: a.cost.cacheRead + b.cost.cacheRead,
			cacheWrite: a.cost.cacheWrite + b.cost.cacheWrite,
			total: a.cost.total + b.cost.total,
		},
	};
}

/**
 * Merge a continuation attempt's partial/final message onto the base it continues from: the thinking
 * joined, and the base's text (a reply resumed in its text) joined in front of the attempt's.
 */
function mergeContinuation(base: AssistantMessage, attempt: AssistantMessage): AssistantMessage {
	const baseThinking = base.content.find((b) => b.type === "thinking");
	const attemptThinking = attempt.content.find((b) => b.type === "thinking");
	const thinking = `${baseThinking?.type === "thinking" ? baseThinking.thinking : ""}${attemptThinking?.type === "thinking" ? attemptThinking.thinking : ""}`;
	const content: AssistantMessage["content"] = [];
	if (thinking) {
		content.push({
			type: "thinking",
			thinking,
			thinkingSignature:
				(baseThinking?.type === "thinking" ? baseThinking.thinkingSignature : undefined) ??
				(attemptThinking?.type === "thinking" ? attemptThinking.thinkingSignature : undefined) ??
				"reasoning_content",
		});
	}
	const baseText = base.content.map((b) => (b.type === "text" ? b.text : "")).join("");
	let textJoined = baseText === "";
	for (const block of attempt.content) {
		if (block.type === "thinking") continue;
		if (!textJoined && block.type === "text") {
			content.push({ ...block, text: baseText + block.text });
			textJoined = true;
		} else {
			if (!textJoined && block.type === "toolCall") {
				content.push({ type: "text", text: baseText });
				textJoined = true;
			}
			content.push(block);
		}
	}
	if (!textJoined) content.push({ type: "text", text: baseText });
	return { ...attempt, content, usage: sumUsage(base.usage, attempt.usage) };
}

/**
 * Stream an assistant response from the LLM.
 * This is where AgentMessage[] gets transformed to Message[] for the LLM.
 */
async function streamAssistantResponse(
	context: AgentContext,
	config: AgentLoopConfig,
	signal: AbortSignal | undefined,
	emit: AgentEventSink,
	streamFunction: StreamFn,
	resume?: ResumeFrom,
): Promise<StreamOutcome> {
	const injectedSteering: AgentMessage[] = [];
	let sawSteering = false;
	// Set when a thinking steering cut merges a partial to continue from, or by a resumed reply.
	let continuationBase: AssistantMessage | null = null;
	// Where the continuation writes on: in the thinking (a steering cut) or where the resumed reply paused.
	let continueMode: "content" | "reasoning_content" = "reasoning_content";
	if (resume) {
		// The paused message stands in the last slot as a finished one (pi-ai's message transform drops
		// aborted assistants before conversion); its partial tool calls go, the model writes them again.
		const { errorMessage: _dropped, ...rest } = resume.message;
		continuationBase = {
			...rest,
			content: resume.message.content.filter((b) => b.type !== "toolCall"),
			stopReason: "stop",
		};
		continueMode = resume.continueFinalMessage;
		context.messages.push(continuationBase);
		await emit({ type: "message_start", message: { ...continuationBase } });
	}

	for (;;) {
		// Apply context transform if configured (AgentMessage[] → AgentMessage[])
		let messages = context.messages;
		if (config.transformContext) {
			messages = await config.transformContext(messages, signal);
		}

		// Convert to LLM-compatible messages (AgentMessage[] → Message[])
		const llmMessages = await config.convertToLlm(messages);
		const llmContext = normalizeContext({ messages: llmMessages });

		// Resolve API key (important for expiring tokens)
		const resolvedApiKey =
			(config.getApiKey ? await config.getApiKey(config.model.provider) : undefined) || config.apiKey;

		// Per-attempt abort: steering cuts abort only this stream attempt;
		// the run-wide signal (Stop) still aborts everything via the link below.
		const child = new AbortController();
		const onRunAbort = () => child.abort();
		if (signal) {
			if (signal.aborted) child.abort();
			else signal.addEventListener("abort", onRunAbort, { once: true });
		}

		const response = await streamFunction(config.model, llmContext, {
			...config,
			apiKey: resolvedApiKey,
			identity: mergeClientIdentity(DEFAULT_AGENT_IDENTITY, config.identity),
			signal: child.signal,
			...(continuationBase ? { continueFinalMessage: continueMode } : {}),
		});
		// Record the requested level, whichever stream function answered.
		const result = async () => Object.assign(await response.result(), { thinkingLevel: config.reasoning ?? "off" });

		let partialMessage: AssistantMessage | null = continuationBase;
		let addedPartial = continuationBase !== null;
		let continuationStarted = continuationBase === null;
		type Phase = "prompt" | "thinking" | "text" | "toolcall";
		let phase: Phase = continuationBase ? (continueMode === "content" ? "text" : "thinking") : "prompt";
		let steerSeen: { phase: Phase; length: number; at: number } | undefined;
		let cutDecision: Phase | undefined;
		let finalRaw: AssistantMessage | undefined;

		const phaseText = (m: AssistantMessage): string =>
			phase === "thinking" ? thinkingTextOf(m) : m.content.map((b) => (b.type === "text" ? b.text : "")).join("");
		const peekSteering = async (): Promise<AgentMessage[]> =>
			config.peekSteeringMessages ? await config.peekSteeringMessages() : [];
		// Mid-turn steering cuts are this host's pinned-"all" behaviour; other
		// modes keep stock boundary-only delivery.
		const steeringCutsEnabled = config.peekSteeringMessages !== undefined && config.steeringMode === "all";

		const iterator = response[Symbol.asyncIterator]();
		// One retained pending next() across prompt-phase timeouts, so an event
		// arriving after several timeouts is delivered to this consumer, not lost.
		let pendingNext: Promise<IteratorResult<AssistantMessageEvent>> | undefined;
		while (true) {
			let step: IteratorResult<AssistantMessageEvent>;
			if (phase === "prompt" && steeringCutsEnabled && !cutDecision) {
				pendingNext ??= iterator.next();
				const raced = await Promise.race([
					pendingNext.then((s): { kind: "next"; step: typeof s } => ({ kind: "next", step: s })),
					new Promise<{ kind: "timeout" }>((resolve) => setTimeout(() => resolve({ kind: "timeout" }), 25)),
				]);
				if (raced.kind === "timeout") {
					if ((await peekSteering()).length > 0 && !cutDecision) {
						sawSteering = true;
						cutDecision = "prompt";
						child.abort();
					}
					continue;
				}
				pendingNext = undefined;
				step = raced.step;
			} else {
				step = await (pendingNext ?? iterator.next());
				pendingNext = undefined;
			}
			if (step.done) break;
			const event = step.value;

			if (event.type === "done" || event.type === "error") {
				finalRaw = await result();
				break;
			}
			if (event.type === "start") {
				if (continuationBase && !continuationStarted) {
					// Continuation attempt: the merged partial already occupies the last slot.
					continuationStarted = true;
				} else if (continuationBase) {
					partialMessage = mergeContinuation(continuationBase, event.partial);
					context.messages[context.messages.length - 1] = partialMessage;
					await emit({ type: "message_update", assistantMessageEvent: event, message: { ...partialMessage } });
				} else {
					partialMessage = event.partial;
					context.messages.push(partialMessage);
					addedPartial = true;
					await emit({ type: "message_start", message: { ...partialMessage } });
				}
				continue;
			}

			// Content events: track phase, then (below) steering.
			if (event.type.startsWith("thinking_")) phase = "thinking";
			else if (event.type.startsWith("text_")) phase = "text";
			else if (event.type.startsWith("toolcall_")) phase = "toolcall";

			if (partialMessage) {
				partialMessage = continuationBase ? mergeContinuation(continuationBase, event.partial) : event.partial;
				context.messages[context.messages.length - 1] = partialMessage;
				await emit({
					type: "message_update",
					assistantMessageEvent: event,
					message: { ...partialMessage },
				});
			}

			if (
				!cutDecision &&
				steeringCutsEnabled &&
				(phase === "thinking" || phase === "text" || phase === "toolcall")
			) {
				const steering = await peekSteering();
				if (steering.length > 0) {
					sawSteering = true;
					if (phase === "toolcall") {
						// Never cut a tool call being written; the execution boundary handles it.
					} else if (!steerSeen) {
						steerSeen = { phase, length: phaseText(partialMessage!).length, at: Date.now() };
					} else if (steerSeen.phase === phase) {
						const suffix = phaseText(partialMessage!).slice(steerSeen.length);
						if (sentenceEndIndex(suffix) >= 0 || suffix.length > 1500 || Date.now() - steerSeen.at > 3000) {
							cutDecision = phase;
							child.abort();
						}
					}
				}
			}
		}
		signal?.removeEventListener("abort", onRunAbort);
		if (!finalRaw) finalRaw = await result();
		// A cut only applies when the attempt actually aborted; a stream that
		// completed anyway (abort arrived too late to matter) finishes normally
		// and its steering stays queued for the next boundary delivery.
		const appliedCut = cutDecision && finalRaw.stopReason === "aborted" ? cutDecision : undefined;

		if (appliedCut === "prompt") {
			// Discard the aborted attempt (it wrote nothing); inject steering and restart the turn.
			if (addedPartial && !continuationBase) context.messages.pop();
			const steering = config.getSteeringMessages ? await config.getSteeringMessages() : [];
			for (const message of steering) {
				context.messages.push(message);
				injectedSteering.push(message);
				await emit({ type: "message_start", message });
				await emit({ type: "message_end", message });
			}
			continuationBase = null;
			continue;
		}

		if (appliedCut === "thinking") {
			const attemptThinking = thinkingTextOf(finalRaw);
			const mergedThinking = `${continuationBase ? thinkingTextOf(continuationBase) : ""}${attemptThinking}`;
			const taken = config.getSteeringMessages ? await config.getSteeringMessages() : [];
			// Only the user's words go into the thought; anything else waiting (news) goes in at the next step.
			const steering = taken.filter((m) => m.role === "user");
			config.requeueSteeringMessages?.(taken.filter((m) => m.role !== "user"));
			const insert = thinkingInsertText(steering);
			const separator =
				mergedThinking && !mergedThinking.endsWith("\n\n")
					? "\n\n"
					: mergedThinking.endsWith("\n") && !mergedThinking.endsWith("\n\n")
						? "\n"
						: "";
			const merged: AssistantMessage = {
				...finalRaw,
				content: [
					{
						type: "thinking",
						thinking: `${mergedThinking}${separator}${insert}\n`,
						thinkingSignature:
							finalRaw.content.find((b) => b.type === "thinking")?.type === "thinking"
								? (finalRaw.content.find((b) => b.type === "thinking") as { thinkingSignature?: string })
										.thinkingSignature
								: ((
										continuationBase?.content.find((b) => b.type === "thinking") as
											| { thinkingSignature?: string }
											| undefined
									)?.thinkingSignature ?? "reasoning_content"),
					},
				],
				// The slot is transient (the continuation's final message replaces it
				// at message_end) and must not read "aborted": pi-ai's message
				// transform drops aborted assistants before conversion.
				stopReason: "stop",
			};
			if (addedPartial) {
				context.messages[context.messages.length - 1] = merged;
			} else {
				context.messages.push(merged);
				addedPartial = true;
				await emit({ type: "message_start", message: { ...merged } });
			}
			await emit({
				type: "message_update",
				assistantMessageEvent: {
					type: "thinking_delta",
					contentIndex: 0,
					delta: `${separator}${insert}\n`,
					partial: merged,
				},
				message: { ...merged },
			});
			await config.onThinkingSteer?.({ steering, assistantMessage: merged });
			continuationBase = merged;
			continueMode = "reasoning_content";
			continue;
		}

		const finalMessage = continuationBase ? mergeContinuation(continuationBase, finalRaw) : finalRaw;
		if (addedPartial) {
			context.messages[context.messages.length - 1] = finalMessage;
		} else {
			context.messages.push(finalMessage);
			await emit({ type: "message_start", message: { ...finalMessage } });
		}
		await emit({ type: "message_end", message: finalMessage });

		if (appliedCut === "text") {
			const steering = config.getSteeringMessages ? await config.getSteeringMessages() : [];
			await config.onSteeringTextCut?.(finalMessage);
			return {
				message: finalMessage,
				...(injectedSteering.length > 0 ? { injectedSteering } : {}),
				textCutSteering: steering,
				steeringSeen: sawSteering,
			};
		}
		return {
			message: finalMessage,
			...(injectedSteering.length > 0 ? { injectedSteering } : {}),
			steeringSeen: sawSteering,
		};
	}
}

/**
 * Fail all tool calls from an assistant message that was truncated by the
 * output token limit. Streamed tool-call arguments are finalized with a
 * best-effort JSON salvage parser, so a truncated message can yield tool calls
 * whose arguments parse and validate but are silently incomplete. None of them
 * are safe to execute; report each as an error so the model can re-issue them.
 */
async function failToolCallsFromTruncatedMessage(
	toolCalls: AgentToolCall[],
	emit: AgentEventSink,
): Promise<ExecutedToolCallBatch> {
	const messages: ToolResultMessage[] = [];
	for (const toolCall of toolCalls) {
		await emit({
			type: "tool_execution_start",
			toolCallId: toolCall.id,
			toolName: toolCall.name,
			args: toolCall.arguments,
		});
		const finalized: FinalizedToolCallOutcome = {
			toolCall,
			result: createErrorToolResult(
				`Tool call "${toolCall.name}" was not executed: the response hit the output token limit, so its arguments may be truncated. Re-issue the tool call with complete arguments.`,
			),
			isError: true,
		};
		await emitToolExecutionEnd(finalized, emit);
		const toolResultMessage = createToolResultMessage(finalized);
		await emitToolResultMessage(toolResultMessage, emit);
		messages.push(toolResultMessage);
	}
	return { messages, terminate: false };
}

/**
 * Execute tool calls from an assistant message.
 */
async function executeToolCalls(
	currentContext: AgentContext,
	assistantMessage: AssistantMessage,
	config: AgentLoopConfig,
	signal: AbortSignal | undefined,
	emit: AgentEventSink,
	options?: { onlyToolCalls?: AgentToolCall[]; heldCalls?: HeldToolCall[] },
): Promise<ExecutedToolCallBatch> {
	const toolCalls = options?.onlyToolCalls ?? assistantMessage.content.filter((c) => c.type === "toolCall");
	const hasSequentialToolCall = toolCalls.some(
		(tc) => currentContext.tools?.find((t) => t.name === tc.name)?.executionMode === "sequential",
	);
	if (config.toolExecution === "sequential" || hasSequentialToolCall) {
		return executeToolCallsSequential(
			currentContext,
			assistantMessage,
			toolCalls,
			config,
			signal,
			emit,
			options?.heldCalls,
		);
	}
	return executeToolCallsParallel(
		currentContext,
		assistantMessage,
		toolCalls,
		config,
		signal,
		emit,
		options?.heldCalls,
	);
}

/** The abort reason a `bash` call's signal carries when steering (not a stop of the run) ended its wait. */
export class SteeringAbortError extends Error {
	constructor() {
		super("A message from the user is waiting");
		this.name = "SteeringAbortError";
	}
}

/** Whether [signal] was aborted by waiting steering rather than by a stop of the whole run. */
export function isSteeringAbort(signal: AbortSignal | undefined): boolean {
	return signal?.reason instanceof SteeringAbortError;
}

/**
 * For a `bash` call, a child signal that also aborts when steering is waiting,
 * so steering ends the tool's wait without aborting the run. Other tools keep
 * the run signal. Caller must run `cleanup` when execution settles.
 */
function steeringChildSignal(
	toolCall: AgentToolCall,
	config: AgentLoopConfig,
	signal: AbortSignal | undefined,
): { signal: AbortSignal | undefined; cleanup: () => void; sawSteering: () => boolean } {
	if (toolCall.name !== "bash" || !config.peekSteeringMessages || config.steeringMode !== "all")
		return { signal, cleanup: () => {}, sawSteering: () => false };
	const child = new AbortController();
	let sawSteering = false;
	const onAbort = () => child.abort();
	if (signal?.aborted) child.abort();
	else signal?.addEventListener("abort", onAbort, { once: true });
	const timer = setInterval(() => {
		void config
			.peekSteeringMessages?.()
			.then((messages) => {
				if (messages.length > 0) {
					sawSteering = true;
					child.abort(new SteeringAbortError());
				}
			})
			.catch(() => {});
	}, 50);
	(timer as { unref?: () => void }).unref?.();
	return {
		signal: child.signal,
		sawSteering: () => sawSteering,
		cleanup: () => {
			clearInterval(timer);
			signal?.removeEventListener("abort", onAbort);
		},
	};
}

type ExecutedToolCallBatch = {
	messages: ToolResultMessage[];
	terminate: boolean;
	steeringSeen?: boolean;
};

async function executeToolCallsSequential(
	currentContext: AgentContext,
	assistantMessage: AssistantMessage,
	toolCalls: AgentToolCall[],
	config: AgentLoopConfig,
	signal: AbortSignal | undefined,
	emit: AgentEventSink,
	heldCalls?: HeldToolCall[],
): Promise<ExecutedToolCallBatch> {
	const finalizedCalls: FinalizedToolCallOutcome[] = [];
	const messages: ToolResultMessage[] = [];
	let sawSteeringAny = false;

	for (const toolCall of toolCalls) {
		await emit({
			type: "tool_execution_start",
			toolCallId: toolCall.id,
			toolName: toolCall.name,
			args: toolCall.arguments,
		});

		const preparation = await prepareToolCall(
			currentContext,
			assistantMessage,
			toolCall,
			config,
			signal,
			undefined,
			heldCalls,
		);
		let finalized: FinalizedToolCallOutcome;
		if (preparation.kind === "immediate") {
			finalized = {
				toolCall,
				result: preparation.result,
				isError: preparation.isError,
			};
		} else {
			const child = steeringChildSignal(preparation.toolCall, config, signal);
			try {
				const executed = await executePreparedToolCall(
					preparation,
					child.signal,
					emitToolExecutionUpdate(toolCall, emit),
				);
				finalized = await finalizeExecutedToolCall(
					currentContext,
					assistantMessage,
					preparation,
					executed,
					config,
					signal,
				);
			} finally {
				if (child.sawSteering()) sawSteeringAny = true;
				child.cleanup();
			}
		}

		await emitToolExecutionEnd(finalized, emit);
		const toolResultMessage = createToolResultMessage(finalized);
		await emitToolResultMessage(toolResultMessage, emit);
		finalizedCalls.push(finalized);
		messages.push(toolResultMessage);
	}

	return {
		messages,
		terminate: shouldTerminateToolBatch(finalizedCalls),
		...(sawSteeringAny ? { steeringSeen: true } : {}),
	};
}

async function executeToolCallsParallel(
	currentContext: AgentContext,
	assistantMessage: AssistantMessage,
	toolCalls: AgentToolCall[],
	config: AgentLoopConfig,
	signal: AbortSignal | undefined,
	emit: AgentEventSink,
	heldCalls?: HeldToolCall[],
): Promise<ExecutedToolCallBatch> {
	const finalizedCalls: FinalizedToolCallEntry[] = [];
	const sawSteeringFlags: boolean[] = [];

	for (const toolCall of toolCalls) {
		await emit({
			type: "tool_execution_start",
			toolCallId: toolCall.id,
			toolName: toolCall.name,
			args: toolCall.arguments,
		});

		const preparation = await prepareToolCall(
			currentContext,
			assistantMessage,
			toolCall,
			config,
			signal,
			undefined,
			heldCalls,
		);
		if (preparation.kind === "immediate") {
			const finalized = {
				toolCall,
				result: preparation.result,
				isError: preparation.isError,
			} satisfies FinalizedToolCallOutcome;
			await emitToolExecutionEnd(finalized, emit);
			finalizedCalls.push(finalized);
			continue;
		}

		finalizedCalls.push(async () => {
			if (signal?.aborted) {
				const finalized = {
					toolCall,
					result: createErrorToolResult("Operation aborted"),
					isError: true,
				} satisfies FinalizedToolCallOutcome;
				await emitToolExecutionEnd(finalized, emit);
				return finalized;
			}
			const child = steeringChildSignal(preparation.toolCall, config, signal);
			try {
				const executed = await executePreparedToolCall(
					preparation,
					child.signal,
					emitToolExecutionUpdate(toolCall, emit),
				);
				const finalized = await finalizeExecutedToolCall(
					currentContext,
					assistantMessage,
					preparation,
					executed,
					config,
					signal,
				);
				await emitToolExecutionEnd(finalized, emit);
				if (child.sawSteering()) sawSteeringFlags.push(true);
				return finalized;
			} finally {
				child.cleanup();
			}
		});
	}

	const orderedFinalizedCalls = await Promise.all(
		finalizedCalls.map((entry) => (typeof entry === "function" ? entry() : Promise.resolve(entry))),
	);
	const messages: ToolResultMessage[] = [];
	for (const finalized of orderedFinalizedCalls) {
		const toolResultMessage = createToolResultMessage(finalized);
		await emitToolResultMessage(toolResultMessage, emit);
		messages.push(toolResultMessage);
	}

	return {
		messages,
		terminate: shouldTerminateToolBatch(orderedFinalizedCalls),
		...(sawSteeringFlags.length > 0 ? { steeringSeen: true } : {}),
	};
}

type PreparedToolCall = {
	kind: "prepared";
	toolCall: AgentToolCall;
	tool: AgentTool<any>;
	args: unknown;
};

type ImmediateToolCallOutcome = {
	kind: "immediate";
	result: AgentToolResult<any>;
	isError: boolean;
};

type ExecutedToolCallOutcome = {
	result: AgentToolResult<any>;
	isError: boolean;
	durationMs: number;
};

type FinalizedToolCallOutcome = AgentToolCallOutcome;

/** The `beforeToolCall` and `afterToolCall` hooks of {@link AgentLoopConfig}. */
export type ToolCallHooks = Pick<AgentLoopConfig, "beforeToolCall" | "afterToolCall">;

type ToolUpdateSink = (partialResult: AgentToolResult<any>) => Promise<void> | void;

type FinalizedToolCallEntry = FinalizedToolCallOutcome | (() => Promise<FinalizedToolCallOutcome>);

function shouldTerminateToolBatch(finalizedCalls: FinalizedToolCallOutcome[]): boolean {
	return finalizedCalls.length > 0 && finalizedCalls.every((finalized) => finalized.result.terminate === true);
}

function prepareToolCallArguments(tool: AgentTool<any>, toolCall: AgentToolCall): AgentToolCall {
	if (!tool.prepareArguments) {
		return toolCall;
	}
	const preparedArguments = tool.prepareArguments(toolCall.arguments);
	if (preparedArguments === toolCall.arguments) {
		return toolCall;
	}
	return {
		...toolCall,
		arguments: preparedArguments as Record<string, any>,
	};
}

async function prepareToolCall(
	currentContext: AgentContext,
	assistantMessage: AssistantMessage,
	toolCall: AgentToolCall,
	config: ToolCallHooks,
	signal: AbortSignal | undefined,
	tools: readonly AgentTool<any>[] = currentContext.tools ?? [],
	heldCalls?: HeldToolCall[],
): Promise<PreparedToolCall | ImmediateToolCallOutcome> {
	// Once aborted, skip preparation and the hooks; callers still record this result, so no call
	// is left without one (#9986).
	if (signal?.aborted) {
		return {
			kind: "immediate",
			result: createErrorToolResult("Operation aborted"),
			isError: true,
		};
	}
	// Held-step go: run_held substitutes the held call as written (other arguments
	// ignored); an identical re-emission drops its held twin. Both run before
	// tool lookup and validation, so the substituted call is what gets checked.
	if (heldCalls) {
		const rawArgs = toolCall.arguments as { run_held?: unknown };
		if (typeof rawArgs?.run_held === "string") {
			const heldIndex = heldCalls.findIndex((h) => h.id === rawArgs.run_held);
			if (heldIndex < 0) {
				return {
					kind: "immediate",
					result: createErrorToolResult(unknownHeldText(rawArgs.run_held)),
					isError: true,
				};
			}
			const held = heldCalls.splice(heldIndex, 1)[0];
			toolCall = { ...held.toolCall, id: toolCall.id };
		} else {
			const twinIndex = heldCalls.findIndex(
				(h) =>
					h.toolCall.name === toolCall.name &&
					stableStringify(h.toolCall.arguments) === stableStringify(toolCall.arguments),
			);
			if (twinIndex >= 0) heldCalls.splice(twinIndex, 1);
		}
	}
	const tool = tools.find((t) => t.name === toolCall.name);
	if (!tool) {
		return {
			kind: "immediate",
			result: createErrorToolResult(`Tool ${toolCall.name} not found`),
			isError: true,
		};
	}

	try {
		const preparedToolCall = prepareToolCallArguments(tool, toolCall);
		const validatedArgs = validateToolArguments(tool, preparedToolCall);
		if (config.beforeToolCall) {
			const beforeResult = await config.beforeToolCall(
				{
					assistantMessage,
					toolCall,
					args: validatedArgs,
					context: currentContext,
				},
				signal,
			);
			if (signal?.aborted) {
				return {
					kind: "immediate",
					result: createErrorToolResult("Operation aborted"),
					isError: true,
				};
			}
			if (beforeResult?.block) {
				const result = createErrorToolResult(beforeResult.reason || "Tool execution was blocked");
				if (beforeResult.terminate === true) {
					result.terminate = true;
				}
				return {
					kind: "immediate",
					result,
					isError: true,
				};
			}
		}
		return {
			kind: "prepared",
			toolCall,
			tool,
			args: validatedArgs,
		};
	} catch (error) {
		return {
			kind: "immediate",
			result: createErrorToolResult(error instanceof Error ? error.message : String(error)),
			isError: true,
		};
	}
}

function emitToolExecutionUpdate(toolCall: AgentToolCall, emit: AgentEventSink): ToolUpdateSink {
	return (partialResult) =>
		emit({
			type: "tool_execution_update",
			toolCallId: toolCall.id,
			toolName: toolCall.name,
			args: toolCall.arguments,
			partialResult,
		});
}

/** Options for {@link runToolCall}. */
export interface RunToolCallOptions extends ToolCallHooks {
	/** Tools the call resolves against. */
	tools: readonly AgentTool<any>[];
	/** Passed to the hooks as the message that issued the call. */
	assistantMessage: AssistantMessage;
	/** Passed to the hooks as the current agent context. */
	context: AgentContext;
	signal?: AbortSignal;
	onUpdate?: ToolUpdateSink;
}

/**
 * Run one tool call through the same steps as a model-issued call: argument preparation, schema
 * validation, `beforeToolCall`, execution, and `afterToolCall`. Emits no events and adds no
 * messages. Tools that call other tools use this so the hooks (for example permission checks)
 * apply to those calls too.
 *
 * Never rejects for tool failures: an aborted `signal`, unknown tools, validation errors, blocked
 * calls, and thrown errors come back as `isError: true`. An aborted `signal` is checked first,
 * before the hooks run.
 */
export async function runToolCall(toolCall: AgentToolCall, options: RunToolCallOptions): Promise<AgentToolCallOutcome> {
	const { assistantMessage, context, signal } = options;
	const preparation = await prepareToolCall(context, assistantMessage, toolCall, options, signal, options.tools);
	if (preparation.kind === "immediate") {
		return { toolCall, result: preparation.result, isError: preparation.isError };
	}
	const executed = await executePreparedToolCall(preparation, signal, options.onUpdate ?? (() => {}));
	return finalizeExecutedToolCall(context, assistantMessage, preparation, executed, options, signal);
}

async function executePreparedToolCall(
	prepared: PreparedToolCall,
	signal: AbortSignal | undefined,
	onUpdate: ToolUpdateSink,
): Promise<ExecutedToolCallOutcome> {
	const updateEvents: Promise<void>[] = [];
	let acceptingUpdates = true;
	const startedAt = performance.now();
	const elapsed = () => Math.round(performance.now() - startedAt);

	try {
		const result = await prepared.tool.execute(
			prepared.toolCall.id,
			prepared.args as never,
			signal,
			(partialResult) => {
				if (!acceptingUpdates) return;
				updateEvents.push(Promise.resolve(onUpdate(partialResult)));
			},
		);
		const durationMs = elapsed();
		acceptingUpdates = false;
		await Promise.all(updateEvents);
		return { result, isError: result.isError === true, durationMs };
	} catch (error) {
		const durationMs = elapsed();
		acceptingUpdates = false;
		await Promise.all(updateEvents);
		return {
			result: createErrorToolResult(error instanceof Error ? error.message : String(error)),
			isError: true,
			durationMs,
		};
	} finally {
		acceptingUpdates = false;
	}
}

async function finalizeExecutedToolCall(
	currentContext: AgentContext,
	assistantMessage: AssistantMessage,
	prepared: PreparedToolCall,
	executed: ExecutedToolCallOutcome,
	config: ToolCallHooks,
	signal: AbortSignal | undefined,
): Promise<FinalizedToolCallOutcome> {
	let result = executed.result;
	let isError = executed.isError;

	if (config.afterToolCall) {
		try {
			const afterResult = await config.afterToolCall(
				{
					assistantMessage,
					toolCall: prepared.toolCall,
					args: prepared.args,
					result,
					isError,
					context: currentContext,
				},
				signal,
			);
			if (afterResult) {
				// Structured content not replaced along with the content may no longer match it.
				const structuredContent =
					afterResult.structuredContent ?? (afterResult.content ? undefined : result.structuredContent);
				result = {
					...result,
					content: afterResult.content ?? result.content,
					details: afterResult.details ?? result.details,
					usage: afterResult.usage ?? result.usage,
					terminate: afterResult.terminate ?? result.terminate,
				};
				if (structuredContent === undefined) delete result.structuredContent;
				else result.structuredContent = structuredContent;
				isError = afterResult.isError ?? isError;
			}
		} catch (error) {
			result = createErrorToolResult(error instanceof Error ? error.message : String(error));
			isError = true;
		}
	}

	return {
		toolCall: prepared.toolCall,
		result,
		isError,
		durationMs: executed.durationMs,
	};
}

function createErrorToolResult(message: string): AgentToolResult<any> {
	return {
		content: [{ type: "text", text: message }],
		details: {},
	};
}

async function emitToolExecutionEnd(finalized: FinalizedToolCallOutcome, emit: AgentEventSink): Promise<void> {
	await emit({
		type: "tool_execution_end",
		toolCallId: finalized.toolCall.id,
		toolName: finalized.toolCall.name,
		result: finalized.result,
		isError: finalized.isError,
		...(finalized.durationMs === undefined ? {} : { durationMs: finalized.durationMs }),
	});
}

function createToolResultMessage(finalized: FinalizedToolCallOutcome): ToolResultMessage {
	return {
		role: "toolResult",
		toolCallId: finalized.toolCall.id,
		toolName: finalized.toolCall.name,
		// Untyped tools (JS extensions) can return results without content; normalize
		// so the null never enters session history or provider payloads.
		content: finalized.result.content ?? [],
		details: finalized.result.details,
		usage: finalized.result.usage,
		isError: finalized.isError,
		...(finalized.durationMs === undefined ? {} : { durationMs: finalized.durationMs }),
		timestamp: Date.now(),
	};
}

async function emitToolResultMessage(toolResultMessage: ToolResultMessage, emit: AgentEventSink): Promise<void> {
	await emit({ type: "message_start", message: toolResultMessage });
	await emit({ type: "message_end", message: toolResultMessage });
}
