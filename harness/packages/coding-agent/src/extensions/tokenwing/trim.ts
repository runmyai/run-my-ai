import type { AgentMessage } from "@earendil-works/pi-agent-core";
import type { ContextEditEntry, SessionProjection } from "../../core/session-manager.ts";
import { sliceHead, sliceTail } from "../../core/tools/truncate.ts";
import { estimateTextTokens } from "./context-fit.ts";

/**
 * Shortening the older steps of a chat without a model: reasoning goes, long
 * outputs keep their first and last lines, their errors and the lines used
 * later, a written file becomes its line count. What the user and the model
 * said stays word for word. The result is written as context edits, so only
 * what the model sees gets shorter; the chat file keeps every message whole.
 */

/** One message of the model's context and the chat entry it comes from. */
export interface ContextItem {
	id: string;
	message: AgentMessage;
}

/** Replaced contents by entry id (null: the message goes, nothing of it was left). */
export type ContextEdits = Map<string, ContextEditEntry["replacement"]>;

type Block = { type?: unknown; text?: unknown; thinking?: unknown; name?: unknown; id?: unknown; arguments?: unknown };

/** Outputs up to this many characters stay whole. */
const SHORT_CHARS = 800;
/** A longer line keeps its first and last part. */
const LINE_CHARS = 400;
/** What an image costs, about: the engine's count is only known while it is in the chat. */
const IMAGE_TOKENS = 1200;

export const cutLinesText = (lines: number): string => `… ${lines} ${lines === 1 ? "line" : "lines"} cut`;
const cutCharsText = (chars: number): string => `… [${chars} characters cut] …`;
const imageLeftOutText = "[image, not repeated here]";

const CUT_NOTE = /^… \d+ lines? cut$|… \[\d+ characters cut\] …/m;

/** The answer to a write or edit that carries such a note. */
export const cutNoteRefusedText =
	"Nothing was written: the text holds a note that only marks where an earlier message was shortened. Read the file if you need what it holds, then send the full text.";

/** Whether [text] carries a note of ours in the place of cut text: never real content to write into a file. */
export function hasCutNote(text: string): boolean {
	return CUT_NOTE.test(text);
}

/** The messages of the model's context after the compacted part, each with its chat entry. */
export function contextItems(projection: SessionProjection): ContextItem[] {
	return projection.entries.flatMap(({ sourceEntry, messages }) =>
		sourceEntry.type === "compaction"
			? []
			: messages.filter((m) => m.role !== "system").map((message) => ({ id: sourceEntry.id, message })),
	);
}

/**
 * Where the newest step starts, and where the part kept beside a summary starts. A step is one answer of the model
 * with its tool results. Kept: the last three steps, never further back than the user's latest message.
 */
export function stepBounds(items: readonly ContextItem[]): { newest: number; kept: number } {
	const starts = items.flatMap((item, i) => (item.message.role === "assistant" ? [i] : []));
	const newest = starts.at(-1) ?? items.length;
	const latestUser = items.findLastIndex((item) => item.message.role === "user");
	return { newest, kept: Math.min(newest, Math.max(starts.at(-3) ?? 0, latestUser)) };
}

function blocksOf(message: AgentMessage): Block[] {
	const content = (message as { content?: unknown }).content;
	if (typeof content === "string") return [{ type: "text", text: content }];
	return Array.isArray(content) ? (content as Block[]) : [];
}

export function messageText(message: AgentMessage): string {
	return blocksOf(message)
		.flatMap((b) => (b.type === "text" && typeof b.text === "string" ? [b.text] : []))
		.join("\n");
}

/** About how many tokens [messages] take, reasoning and tool calls counted too. */
export function messagesTokens(messages: readonly AgentMessage[]): number {
	let tokens = 0;
	for (const message of messages) {
		for (const block of blocksOf(message)) {
			if (block.type === "text" && typeof block.text === "string") tokens += estimateTextTokens(block.text);
			else if (block.type === "thinking" && typeof block.thinking === "string")
				tokens += estimateTextTokens(block.thinking);
			else if (block.type === "image") tokens += IMAGE_TOKENS;
			else if (block.type === "toolCall")
				tokens += estimateTextTokens(`${String(block.name)} ${JSON.stringify(block.arguments ?? {})}`);
		}
	}
	return tokens;
}

/** The names, paths and numbers in [text]: words that point at one thing, not everyday words. */
function markedWords(text: string): string[] {
	return (text.match(/[\w./-]{4,}/g) ?? []).flatMap((word) => {
		const bare = word.replace(/^[./-]+|[./-]+$/g, "");
		return bare.length >= 4 && /[\d_./-]|[a-z][A-Z]/.test(bare) ? [bare.toLowerCase()] : [];
	});
}

interface Limits {
	head: number;
	tail: number;
	/** At most this many lines between them: lines whose names are used later, and errors when [errors] is set. */
	between: number;
	errors?: boolean;
	chars: number;
}

const OUTPUT: Limits = { head: 5, tail: 8, between: 15, errors: true, chars: 3000 };
const FAILED: Limits = { head: 10, tail: 15, between: 20, errors: true, chars: 5000 };
const READ: Limits = { head: 10, tail: 0, between: 20, chars: 3000 };
const ARGUMENT: Limits = { head: 10, tail: 5, between: 0, chars: 1500 };

const ERROR_LINE = /\b(error|failed|failure|exception|traceback|fatal|panic)\b/i;

function shortLine(line: string): string {
	if (line.length <= LINE_CHARS) return line;
	const head = sliceHead(line, LINE_CHARS - 100);
	const tail = sliceTail(line, 60);
	return `${head}${cutCharsText(line.length - head.length - tail.length)}${tail}`;
}

/** [text] shortened to [limits], or [text] itself when that would not make it shorter. */
export function trimText(text: string, limits: Limits, usedLater: ReadonlySet<string>): string {
	if (text.length <= SHORT_CHARS || hasCutNote(text)) return text;
	const lines = text.split("\n");
	const middle = { from: limits.head, to: lines.length - limits.tail };
	const kept = new Set<number>();
	if (middle.to - middle.from > 2) {
		for (let i = 0; i < limits.head; i++) kept.add(i);
		for (let i = middle.to; i < lines.length; i++) kept.add(i);
		for (let i = middle.from, left = limits.between; i < middle.to && left > 0; i++) {
			const line = lines[i]!;
			if (!(limits.errors && ERROR_LINE.test(line)) && !markedWords(line).some((w) => usedLater.has(w))) continue;
			kept.add(i);
			left--;
		}
	} else {
		for (let i = 0; i < lines.length; i++) kept.add(i);
	}
	const out: string[] = [];
	let cut = 0;
	for (let i = 0; i < lines.length; i++) {
		if (!kept.has(i)) {
			cut++;
			continue;
		}
		if (cut > 0) out.push(cutLinesText(cut));
		cut = 0;
		out.push(shortLine(lines[i]!));
	}
	if (cut > 0) out.push(cutLinesText(cut));
	let short = out.join("\n");
	if (short.length > limits.chars) {
		const head = sliceHead(short, Math.floor(limits.chars * 0.6));
		const tail = sliceTail(short, Math.floor(limits.chars * 0.4));
		short = `${head}${cutCharsText(short.length - head.length - tail.length)}${tail}`;
	}
	return short.length < text.length ? short : text;
}

const NOTHING_USED: ReadonlySet<string> = new Set();

/** Tool-call arguments with every long text in them shortened; the same object when nothing was long. */
function trimArguments(value: unknown): unknown {
	if (typeof value === "string") return trimText(value, ARGUMENT, NOTHING_USED);
	if (Array.isArray(value)) {
		const out = value.map(trimArguments);
		return out.some((v, i) => v !== value[i]) ? out : value;
	}
	if (typeof value === "object" && value !== null) {
		const entries = Object.entries(value);
		const out = entries.map(([k, v]) => [k, trimArguments(v)] as const);
		return out.some(([, v], i) => v !== entries[i]![1]) ? Object.fromEntries(out) : value;
	}
	return value;
}

function trimCall(block: Block): Block {
	const args = block.arguments as Record<string, unknown> | undefined;
	if (block.name === "write" && typeof args?.content === "string") {
		if (args.content.length <= SHORT_CHARS || hasCutNote(args.content)) return block;
		const lines = args.content.replace(/\n$/, "").split("\n").length;
		return { ...block, arguments: { ...args, content: cutLinesText(lines) } };
	}
	const short = trimArguments(args);
	return short === args ? block : { ...block, arguments: short };
}

/** [message]'s content without its reasoning; undefined when it has none. */
export function withoutReasoning(message: AgentMessage): ContextEditEntry["replacement"] | undefined {
	const blocks = blocksOf(message);
	const rest = blocks.filter((b) => b.type !== "thinking");
	if (rest.length === blocks.length) return undefined;
	return rest.length === 0 ? null : ({ content: rest } as ContextEditEntry["replacement"]);
}

/** Shortens every message of [items] before the newest step (which starts at [newest]). */
export function trimOlderSteps(items: readonly ContextItem[], newest: number): ContextEdits {
	const calls = new Map<string, string>();
	const usedLater = new Set<string>();
	const seen = new Set<string>();
	const repeats = new Set<string>();
	for (const { id, message } of items.slice(0, newest)) {
		if (message.role === "assistant") {
			for (const b of blocksOf(message)) {
				if (b.type === "toolCall") calls.set(String(b.id), String(b.name));
			}
		} else if (message.role === "toolResult") {
			const text = messageText(message);
			const key = `${message.toolName}\0${text}`;
			if (text.length > SHORT_CHARS && !hasCutNote(text) && seen.has(key)) repeats.add(id);
			seen.add(key);
		}
	}

	const edits: ContextEdits = new Map();
	// Backwards, so the words met so far are the ones used after each message.
	for (let i = items.length - 1; i >= 0; i--) {
		const { id, message } = items[i]!;
		const blocks = blocksOf(message);
		if (i < newest) {
			const next = blocks.flatMap((block): Block[] => {
				if (block.type === "image") return [{ type: "text", text: imageLeftOutText }];
				if (message.role === "assistant") {
					if (block.type === "thinking") return [];
					return [block.type === "toolCall" ? trimCall(block) : block];
				}
				if (block.type !== "text" || typeof block.text !== "string") return [block];
				if (message.role === "custom") return [{ ...block, text: trimText(block.text, OUTPUT, usedLater) }];
				if (message.role !== "toolResult") return [block];
				const tool = calls.get(message.toolCallId) ?? message.toolName;
				// (the instructions of an opened skill: still in force, so they stay whole)
				if (tool === "ability") return [block];
				if (repeats.has(id)) return [{ ...block, text: `[the same as the earlier ${tool} output]` }];
				const limits = message.isError ? FAILED : tool === "read" ? READ : OUTPUT;
				return [{ ...block, text: trimText(block.text, limits, usedLater) }];
			});
			const same =
				next.length === blocks.length &&
				next.every((b, j) => b === blocks[j] || (b.type === "text" && b.text === blocks[j]!.text));
			const editable = ["user", "assistant", "toolResult", "custom"].includes(message.role);
			if (editable && !same) {
				edits.set(id, next.length === 0 ? null : ({ content: next } as ContextEditEntry["replacement"]));
			}
		}
		if (message.role === "assistant" || message.role === "user") {
			for (const word of markedWords(messageText(message))) usedLater.add(word);
			for (const b of blocks) {
				if (b.type !== "toolCall") continue;
				for (const word of markedWords(JSON.stringify(b.arguments ?? {}))) usedLater.add(word);
			}
		}
	}
	return edits;
}

/** [items] as the model sees them with [edits] in place. */
export function withEdits(items: readonly ContextItem[], edits: ContextEdits): ContextItem[] {
	return items.flatMap((item) => {
		const edit = edits.get(item.id);
		if (edit === undefined) return [item];
		return edit === null ? [] : [{ id: item.id, message: { ...item.message, ...edit } as AgentMessage }];
	});
}

/** Shortened older steps this small (a share of what they were) make a summary needless. */
const ENOUGH_SHARE = 0.35;

export interface ShortenedChat {
	items: ContextItem[];
	/** Where the newest step, and the part kept beside a summary, start in [items]. */
	newest: number;
	kept: number;
	edits: ContextEdits;
	/** The shortening alone made enough room. */
	enough: boolean;
}

/** Shortens the steps of a chat before the newest one and measures once what that brought. */
export function shortenChat(projection: SessionProjection): ShortenedChat {
	const items = contextItems(projection);
	const { newest, kept } = stepBounds(items);
	const edits = trimOlderSteps(items, newest);
	const older = items.slice(0, newest);
	const before = messagesTokens(older.map((item) => item.message));
	const after = messagesTokens(withEdits(older, edits).map((item) => item.message));
	return { items, newest, kept, edits, enough: before > 0 && after <= before * ENOUGH_SHARE };
}

/**
 * The newest step stays whole; only when the chat would still fill more than half of the context does its
 * reasoning go too. [rest] is what the model sees besides [chat]'s messages from [from] on.
 */
export function shortenNewest(chat: ShortenedChat, from: number, rest: number, contextWindow: number): void {
	const messages = withEdits(chat.items.slice(from), chat.edits).map((item) => item.message);
	if (rest + messagesTokens(messages) <= contextWindow / 2) return;
	const newest = chat.items[chat.newest];
	const replacement = newest && withoutReasoning(newest.message);
	if (newest && replacement !== undefined) chat.edits.set(newest.id, replacement);
}
