/**
 * The context handling for tokenwing sessions: put the latest unfinished
 * reply back into the model's context from its `runmyai-partial` deltas, then
 * drop the oldest messages until the rest fits the context (today's
 * oldest-out rule, counted with the engine's `/tokenize`).
 *
 * Counts are cached per message entry id for the process's life. The
 * wide-rune estimator is only the fallback when the engine cannot be reached
 * for `/tokenize`, logged once per session (stderr, never the RPC stdout).
 */

import type { AgentMessage } from "@earendil-works/pi-agent-core";
import type { AssistantMessage } from "@earendil-works/pi-ai";
import { nearestMessageAncestorId, type SessionEntry } from "../../core/session-manager.ts";

/**
 * Drop finished secret-pick pairs (the hidden question and the model's
 * one-number answer) from the context: the done records
 * (`runmyai-secret-pick-done` custom entries) say which picks finished
 * and whether an answer was written. Everything before a pair stays
 * byte-identical (the cached prefix is untouched); the answer's own
 * tool results go with it. Unfinished picks stay.
 */
export function stripSecretPicks(messages: AgentMessage[], entries: readonly SessionEntry[]): AgentMessage[] {
	const done = new Map<string, boolean>();
	for (const entry of entries) {
		if (entry.type !== "custom" || entry.customType !== "runmyai-secret-pick-done") continue;
		const data = entry.data as { pickId?: unknown; answered?: unknown } | undefined;
		if (typeof data?.pickId === "string") done.set(data.pickId, data.answered === true);
	}
	if (done.size === 0) return messages;
	const isPick = (m: AgentMessage): string | undefined => {
		if (m.role !== "custom") return undefined;
		const custom = m as { customType?: unknown; details?: { pickId?: unknown } };
		if (custom.customType !== "runmyai-secret-pick") return undefined;
		const pickId = custom.details?.pickId;
		return typeof pickId === "string" && done.has(pickId) ? pickId : undefined;
	};
	const drop = new Set<number>();
	const droppedToolCalls = new Set<string>();
	for (let i = 0; i < messages.length; i++) {
		const pickId = isPick(messages[i]!);
		if (pickId === undefined) continue;
		drop.add(i);
		if (!done.get(pickId)) continue;
		// The answer is the next assistant message after the question.
		for (let j = i + 1; j < messages.length; j++) {
			if (drop.has(j) || messages[j]!.role !== "assistant") continue;
			drop.add(j);
			const content = (messages[j] as { content?: unknown }).content;
			if (Array.isArray(content)) {
				for (const block of content) {
					if (
						typeof block === "object" &&
						block !== null &&
						(block as { type?: unknown }).type === "toolCall" &&
						typeof (block as { id?: unknown }).id === "string"
					) {
						droppedToolCalls.add((block as { id: string }).id);
					}
				}
			}
			break;
		}
	}
	if (drop.size === 0) return messages;
	const out = messages.filter(
		(m, i) => !drop.has(i) && !(m.role === "toolResult" && droppedToolCalls.has(m.toolCallId)),
	);
	return out.length === messages.length ? messages : out;
}

/** What a message costs besides its text (its role and the marks around it), in tokens. */
export const CONTEXT_FIT_MESSAGE_OVERHEAD = 8;

/** The tokens that must stay free for the reply. */
export function contextFitReplyRoom(contextLength: number): number {
	return Math.floor(contextLength / 8);
}

/** When too much is sent, messages go until this many tokens are left, so it does not happen again at once. */
export function contextFitTarget(contextLength: number): number {
	return Math.floor((contextLength * 3) / 4);
}

/**
 * How many of the oldest messages to leave out, given each message's [tokens];
 * 0 when all of them fit. The last message always stays, and what is sent
 * starts with a user message.
 */
export function contextFitToDrop(
	messages: readonly { role: string }[],
	tokens: readonly number[],
	contextLength: number,
): number {
	const costFrom = (start: number): number => {
		let cost = 0;
		for (let i = start; i < messages.length; i++) {
			cost += tokens[i] + CONTEXT_FIT_MESSAGE_OVERHEAD;
		}
		return cost;
	};

	if (costFrom(0) <= contextLength - contextFitReplyRoom(contextLength)) return 0;
	const last = messages.length - 1;
	let start = 0;
	while (start < last && costFrom(start) > contextFitTarget(contextLength)) {
		start++;
	}
	while (start < last && messages[start].role !== "user") {
		start++;
	}
	return start;
}

// Wide-rune estimator (fallback only): wide runes count one token each,
// everything else at 3.6 characters per token.
const CHARS_PER_TOKEN = 3.6;
const WIDE_RUNE_RANGES: readonly (readonly [number, number])[] = [
	[0x1100, 0x11ff],
	[0x2e80, 0x9fff],
	[0xa960, 0xa97f],
	[0xac00, 0xd7af],
	[0xf900, 0xfaff],
	[0xff00, 0xff60],
	[0xff65, 0xff9f],
	[0xa000, 0xa4cf],
	[0x20000, 0x2fa1f],
];

function isWideRune(codePoint: number): boolean {
	return WIDE_RUNE_RANGES.some(([lo, hi]) => codePoint >= lo && codePoint <= hi);
}

/** Estimated tokens in [text]: wide (CJK etc.) characters count 1 each, everything else at 3.6 chars/token. */
export function estimateTextTokens(text: string): number {
	if (!text) return 0;
	let wide = 0;
	let narrow = 0;
	for (const char of text) {
		if (isWideRune(char.codePointAt(0) ?? 0)) wide++;
		else narrow++;
	}
	return Math.max(1, Math.ceil(wide + narrow / CHARS_PER_TOKEN));
}

type TokenizeText = (text: string) => Promise<number>;

interface ContentPartLike {
	type?: string;
	text?: unknown;
	thinking?: unknown;
	estimatedTokens?: unknown;
	maxTokens?: unknown;
	name?: unknown;
	arguments?: unknown;
}

function imageEstimate(part: ContentPartLike): number {
	const estimated = part.estimatedTokens ?? part.maxTokens;
	return typeof estimated === "number" && Number.isFinite(estimated) && estimated > 0 ? estimated : 0;
}

/**
 * One message's token count: user text parts tokenized separately, image
 * parts at their stored estimate + 8, assistant text and thinking tokenized
 * like text. Thinking counts because through the harness earlier thinking
 * is sent to the engine (reasoning_content; each template decides what it
 * keeps), unlike the direct-engine app, which never resent it — counting it
 * is the conservative side when a template drops old thinking.
 */
export async function countMessageTokens(message: AgentMessage, tokenize: TokenizeText): Promise<number> {
	const content = (message as { content?: unknown }).content;
	if (typeof content === "string") {
		return content ? await tokenize(content) : 0;
	}
	if (!Array.isArray(content)) return 0;
	let total = 0;
	for (const part of content as ContentPartLike[]) {
		if (part.type === "text" && typeof part.text === "string" && part.text) {
			total += await tokenize(part.text);
		} else if (part.type === "thinking" && typeof part.thinking === "string" && part.thinking) {
			total += await tokenize(part.thinking);
		} else if (part.type === "image") {
			total += imageEstimate(part) + CONTEXT_FIT_MESSAGE_OVERHEAD;
		} else if (part.type === "toolCall") {
			total += await tokenize(`${String(part.name ?? "")} ${JSON.stringify(part.arguments ?? "")}`);
		}
	}
	return total;
}

/** Whether [messages] are sure to fit, without counting their tokens: a token is at least a third of a character. */
function surelyFits(messages: readonly AgentMessage[], contextLength: number): boolean {
	let most = 0;
	for (const message of messages) {
		const content = (message as { content?: unknown }).content;
		let textChars = 0;
		if (typeof content === "string") {
			textChars = content.length;
		} else if (Array.isArray(content)) {
			for (const part of content as ContentPartLike[]) {
				if (part.type === "text" && typeof part.text === "string") textChars += part.text.length;
				else if (part.type === "thinking" && typeof part.thinking === "string") textChars += part.thinking.length;
				else if (part.type === "image") most += imageEstimate(part) + 16;
			}
		}
		most += textChars * 3 + CONTEXT_FIT_MESSAGE_OVERHEAD;
	}
	return most <= contextLength - contextFitReplyRoom(contextLength);
}

/** A text counter for the context ring's breakdown: engine `/tokenize` when reachable,
 * the wide-rune estimator (logged once) otherwise; per-entry message counts are cached
 * in the same cache the fit uses, so both count a message identically. */
export function createContextCounter(
	baseUrl: string | null,
	sessionId: string,
	fetchFn: typeof globalThis.fetch = globalThis.fetch,
): {
	text(text: string): Promise<number>;
	message(entryId: string, message: AgentMessage): Promise<number>;
	readonly fellBack: boolean;
} {
	let fellBack = baseUrl === null;
	const tokenize: TokenizeText = async (text) => {
		if (fellBack || baseUrl === null) {
			fellBack = true;
			logFallbackOnce(sessionId);
			return estimateTextTokens(text);
		}
		try {
			return await tokenizeText(baseUrl, text, fetchFn);
		} catch {
			fellBack = true;
			logFallbackOnce(sessionId);
			return estimateTextTokens(text);
		}
	};
	return {
		text: tokenize,
		async message(entryId, message) {
			const key = `${sessionId}\0${entryId}`;
			const cached = tokenCountCache.get(key);
			if (cached !== undefined) return cached;
			const count = await countMessageTokens(message, tokenize);
			if (!fellBack) cacheTokenCount(key, count);
			return count;
		},
		get fellBack() {
			return fellBack;
		},
	};
}

const tokenCountCache = new Map<string, number>();

/** Bounds the per-entry token cache: past this many entries the whole cache
 * is dropped — recounting is cheap, unbounded growth for the process's life is not. */
const TOKEN_COUNT_CACHE_MAX = 8192;

function cacheTokenCount(key: string, count: number): void {
	if (tokenCountCache.size > TOKEN_COUNT_CACHE_MAX) tokenCountCache.clear();
	tokenCountCache.set(key, count);
}
const fallbackLoggedSessions = new Set<string>();

/** Test helper: drop cached counts and the fallback-logged set. */
export function clearContextTokenCache(): void {
	tokenCountCache.clear();
	fallbackLoggedSessions.clear();
}

export async function tokenizeText(baseUrl: string, text: string, fetchFn: typeof globalThis.fetch): Promise<number> {
	const response = await fetchFn(`${baseUrl.replace(/\/+$/, "")}/tokenize`, {
		method: "POST",
		headers: { "Content-Type": "application/json" },
		body: JSON.stringify({ content: text }),
	});
	if (!response.ok) throw new Error(`/tokenize responded ${response.status}`);
	const payload = (await response.json()) as { tokens?: unknown };
	if (!Array.isArray(payload.tokens)) throw new Error("/tokenize response has no tokens array");
	return payload.tokens.length;
}

function logFallbackOnce(sessionId: string): void {
	if (fallbackLoggedSessions.has(sessionId)) return;
	fallbackLoggedSessions.add(sessionId);
	// stderr, never stdout: stdout carries the RPC protocol.
	console.error(`tokenwing context fit: /tokenize unreachable for session ${sessionId}; using estimated token counts`);
}

/**
 * Drop the oldest messages until the rest fits [contextLength], counting with
 * the engine's `/tokenize` (cached per entry id) and falling back to the
 * estimator for this call when the engine is unreachable. Returns the input
 * array unchanged when nothing is dropped. [entryIds], when given, aligns
 * with [messages] by index; without it messages are counted uncached.
 */
export async function applyContextFit(
	messages: AgentMessage[],
	entryIds: readonly (string | undefined)[] | undefined,
	contextLength: number,
	sessionId: string,
	baseUrl: string,
	fetchFn: typeof globalThis.fetch = globalThis.fetch,
): Promise<AgentMessage[]> {
	if (!Number.isFinite(contextLength) || contextLength <= 0 || messages.length === 0) return messages;
	if (surelyFits(messages, contextLength)) return messages;

	let useEstimator = false;
	const tokenize: TokenizeText = async (text) => {
		if (useEstimator) return estimateTextTokens(text);
		try {
			return await tokenizeText(baseUrl, text, fetchFn);
		} catch {
			useEstimator = true;
			logFallbackOnce(sessionId);
			return estimateTextTokens(text);
		}
	};

	const tokens: number[] = [];
	for (let i = 0; i < messages.length; i++) {
		const entryId = entryIds?.[i];
		const cacheKey = entryId ? `${sessionId}\0${entryId}` : undefined;
		const cached = cacheKey ? tokenCountCache.get(cacheKey) : undefined;
		if (cached !== undefined) {
			tokens.push(cached);
			continue;
		}
		const count = await countMessageTokens(messages[i], tokenize);
		tokens.push(count);
		if (cacheKey && !useEstimator) cacheTokenCount(cacheKey, count);
	}

	const drop = contextFitToDrop(messages, tokens, contextLength);
	return drop > 0 ? messages.slice(drop) : messages;
}

interface PartialDelta {
	textDelta: string;
	thinkingDelta: string;
	timestamp: string;
	seq?: number;
}

function partialDeltaOf(entry: SessionEntry): PartialDelta | undefined {
	if (entry.type !== "custom" || entry.customType !== "runmyai-partial") return undefined;
	const data = entry.data as Record<string, unknown> | undefined;
	if (!data || typeof data !== "object") return undefined;
	const textDelta = typeof data.textDelta === "string" ? data.textDelta : "";
	const thinkingDelta = typeof data.thinkingDelta === "string" ? data.thinkingDelta : "";
	if (!textDelta && !thinkingDelta) return undefined;
	return {
		textDelta,
		thinkingDelta,
		timestamp: entry.timestamp,
		...(typeof data.seq === "number" ? { seq: data.seq } : {}),
	};
}

/**
 * The deltas joined, as the chat-file reader joins them: a delta whose seq starts again (0, or not above the one
 * before) begins a new attempt at the reply (a resumed one writes it whole again), and only the latest counts.
 */
function joinDeltas(deltas: readonly PartialDelta[]): { text: string; thinking: string } {
	let text = "";
	let thinking = "";
	let previous: number | undefined;
	for (const delta of deltas) {
		if (delta.seq !== undefined && (delta.seq === 0 || (previous !== undefined && delta.seq <= previous))) {
			text = "";
			thinking = "";
		}
		if (delta.seq !== undefined) previous = delta.seq;
		text += delta.textDelta;
		thinking += delta.thinkingDelta;
	}
	return { text, thinking };
}

/**
 * The half reply right after the user message [userEntryId] (its `runmyai-partial` deltas, a reply that never
 * reached the file), as the chat-file reader shows it; undefined when there is none.
 */
export function halfReplyAfter(
	entries: readonly SessionEntry[],
	userEntryId: string,
): { text: string; thinking: string } | undefined {
	const byId = new Map(entries.map((e) => [e.id, e] as const));
	const deltas: PartialDelta[] = [];
	for (const entry of entries) {
		const delta = partialDeltaOf(entry);
		if (delta && nearestMessageAncestorId(byId, entry) === userEntryId) deltas.push(delta);
	}
	const joined = joinDeltas(deltas);
	return joined.text || joined.thinking ? joined : undefined;
}

/** The user message whose reply [entry] belongs to: walk message ancestors until a user message. */
function userPlaceOf(entry: SessionEntry, byId: ReadonlyMap<string, SessionEntry>): string | undefined {
	const seen = new Set<string>();
	let current: SessionEntry | undefined = entry;
	while (current && !seen.has(current.id)) {
		seen.add(current.id);
		const place = nearestMessageAncestorId(byId, current);
		if (!place) return undefined;
		const placeEntry = byId.get(place);
		if (!placeEntry) return undefined;
		const role = (placeEntry as { message?: { role?: unknown } }).message?.role;
		if (role === "user") return place;
		if (role !== "assistant") return undefined;
		current = placeEntry;
	}
	return undefined;
}

function zeroUsage(): AssistantMessage["usage"] {
	return {
		input: 0,
		output: 0,
		cacheRead: 0,
		cacheWrite: 0,
		totalTokens: 0,
		cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 },
	};
}

/**
 * Put the latest unfinished reply back into [messages]: the `runmyai-partial`
 * deltas of the last turn that no completed assistant follows on the shown
 * path are joined and restored — a persisted aborted assistant of that turn
 * has its stop reason replaced with "stop" in the copy (no duplicate),
 * otherwise a synthetic assistant (thinking kept) is inserted after its user
 * message. Returns [messages] unchanged when there is nothing to restore.
 * [entryIds], when aligned with [messages], pinpoints the turn's user message.
 */
export function restoreUnfinishedReply(
	messages: AgentMessage[],
	entries: readonly SessionEntry[],
	entryIds: readonly (string | undefined)[] | undefined,
	model: { api: string; provider: string; id: string } | undefined,
): AgentMessage[] {
	const byId = new Map(entries.map((e) => [e.id, e] as const));
	const deltaByEntryId = new Map<string, PartialDelta>();
	for (const entry of entries) {
		const delta = partialDeltaOf(entry);
		if (delta) deltaByEntryId.set(entry.id, delta);
	}
	if (deltaByEntryId.size === 0) return messages;

	const lastDeltaEntry = [...entries].reverse().find((e) => deltaByEntryId.has(e.id))!;
	const userEntryId = userPlaceOf(lastDeltaEntry, byId);
	if (!userEntryId) return messages;

	const group = entries.filter((e) => deltaByEntryId.has(e.id) && userPlaceOf(e, byId) === userEntryId);
	const { text, thinking } = joinDeltas(group.map((e) => deltaByEntryId.get(e.id)!));
	if (!text && !thinking) return messages;

	// Unaligned ids (a compaction summary, a job notice, a branch summary or a
	// context edit broke the zip): restore nothing. Guessing the turn from the
	// last user message would attach this partial to the wrong turn.
	if (entryIds === undefined || entryIds.length !== messages.length) return messages;
	const userIndex = entryIds.indexOf(userEntryId);
	if (userIndex < 0 || messages[userIndex].role !== "user") return messages;

	const nextUserIndex = messages.findIndex((m, i) => i > userIndex && m.role === "user");
	const segmentEnd = nextUserIndex < 0 ? messages.length : nextUserIndex;
	const segment = messages.slice(userIndex + 1, segmentEnd);
	const hasCompleted = segment.some(
		(m) =>
			m.role === "assistant" &&
			((m as AssistantMessage).stopReason === "stop" || (m as AssistantMessage).stopReason === "length"),
	);
	if (hasCompleted) return messages;

	if (segment.length === 1 && segment[0].role === "assistant") {
		const assistant = segment[0] as AssistantMessage;
		if (assistant.stopReason !== "error" && assistant.stopReason !== "aborted") return messages;
		const restored: AssistantMessage = { ...assistant, stopReason: "stop" };
		delete restored.errorMessage;
		const out = messages.slice();
		out[userIndex + 1] = restored;
		return out;
	}
	if (segment.length > 0) return messages;

	const lastDelta = deltaByEntryId.get(group.at(-1)!.id)!;
	const synthetic: AssistantMessage = {
		role: "assistant",
		content: [
			// The signature names the field the thinking goes back in, as live replies carry it.
			...(thinking ? [{ type: "thinking" as const, thinking, thinkingSignature: "reasoning_content" }] : []),
			...(text ? [{ type: "text" as const, text }] : []),
		],
		api: model?.api ?? "openai-completions",
		provider: model?.provider ?? "tokenwing",
		model: model?.id ?? "unknown",
		usage: zeroUsage(),
		stopReason: "stop",
		timestamp: Date.parse(lastDelta.timestamp) || Date.now(),
	};
	const out = messages.slice();
	out.splice(userIndex + 1, 0, synthetic);
	return out;
}
