import type { AgentMessage } from "@earendil-works/pi-agent-core";
import { Type } from "typebox";
import type { ToolDefinition } from "../../core/extensions/types.ts";
import type { ReadonlySessionManager } from "../../core/session-manager.ts";
import { messageText } from "./trim.ts";

/**
 * The way back into the original chat once parts of it were shortened or
 * summarised: a word search over the messages the model no longer sees whole,
 * and opening the one it wants. The chat file keeps every message as it was;
 * a piece is one message, numbered by its place in the chat.
 */

export const CHAT_SEARCH_TOOL_NAME = "chat_search";

export const CHAT_SEARCH_DESCRIPTION =
	"Finds the original text of earlier parts of this chat that were shortened or summarised. Give query with words to look for: you get the matching pieces with their numbers. Give open with a number to read that piece.";
const QUERY_DESCRIPTION = "Words, a name, a path or an exact phrase to look for";
const OPEN_DESCRIPTION = "Number of the piece to read";
const FROM_LINE_DESCRIPTION = "With open: the line to start at (default 1)";

const nothingToSearchText = "Nothing in this chat was shortened or summarised: you see all of it.";
const nothingFoundText = (query: string): string => `Nothing earlier in this chat matches "${query}".`;
const nothingAskedText = "Give query to search, or open with the number of a piece to read it.";
const noSuchPieceText = (number: number): string => `There is no earlier piece #${number}.`;
const morePiecesText = (count: number): string =>
	`${count} more ${count === 1 ? "piece matches" : "pieces match"}: use more exact words to narrow it down.`;
const moreLinesText = (from: number, to: number, total: number): string =>
	`[Lines ${from}-${to} of ${total}. Go on with from_line ${to + 1}.]`;

export interface ChatPiece {
	number: number;
	/** Who wrote it: "user", "assistant", or the tool whose output it is. */
	from: string;
	lines: string[];
}

/** Matching pieces listed, and matching lines shown of each. */
const MAX_PIECES = 8;
const MAX_LINES = 3;
/** About how much of a line a match shows, and how much of a piece one call reads. */
const MATCH_CHARS = 240;
const OPEN_CHARS = 16_000;
/** Longer lines are read in parts of this size, so every line can be reached. */
const LINE_CHARS = 2000;

function pieceText(message: AgentMessage): string {
	const parts: string[] = [];
	const text = messageText(message);
	if (message.role === "assistant") {
		for (const block of message.content) {
			if (block.type === "thinking" && block.thinking.trim()) parts.push(`[Reasoning]\n${block.thinking.trim()}`);
		}
		if (text) parts.push(text);
		for (const block of message.content) {
			if (block.type !== "toolCall") continue;
			const args = Object.entries(block.arguments).map(
				([name, value]) => `${name}: ${typeof value === "string" ? value : JSON.stringify(value)}`,
			);
			parts.push(`[Called ${block.name}]\n${args.join("\n")}`);
		}
	} else if (text) parts.push(text);
	return parts.join("\n\n");
}

/** The messages of the chat that the model no longer sees, or sees shortened. */
export function hiddenPieces(manager: ReadonlySessionManager): ChatPiece[] {
	const whole = new Set<string>();
	const edited = new Set<string>();
	for (const { sourceEntry, messages } of manager.buildSessionProjection().entries) {
		if (sourceEntry.type === "context_edit") edited.add(sourceEntry.targetId);
		else if (messages.length > 0) whole.add(sourceEntry.id);
	}
	const pieces: ChatPiece[] = [];
	let number = 0;
	for (const entry of manager.getBranch()) {
		if (entry.type !== "message") continue;
		const { message } = entry;
		if (message.role !== "user" && message.role !== "assistant" && message.role !== "toolResult") continue;
		number++;
		if (whole.has(entry.id) && !edited.has(entry.id)) continue;
		// (its own answers only repeat other pieces)
		if (message.role === "toolResult" && message.toolName === CHAT_SEARCH_TOOL_NAME) continue;
		const text = pieceText(message);
		if (!text.trim()) continue;
		const lines = text
			.split("\n")
			.flatMap((line) =>
				line.length <= LINE_CHARS ? [line] : line.match(new RegExp(`.{1,${LINE_CHARS}}`, "gsu"))!,
			);
		pieces.push({ number, from: message.role === "toolResult" ? `${message.toolName} output` : message.role, lines });
	}
	return pieces;
}

/** The part of [line] around the first of [words] in it. */
function excerpt(line: string, words: readonly string[]): string {
	const text = line.trim();
	if (text.length <= MATCH_CHARS) return text;
	const lower = text.toLowerCase();
	const at = Math.min(...words.map((w) => lower.indexOf(w)).filter((i) => i >= 0));
	const start = Math.max(0, Math.min(at - MATCH_CHARS / 3, text.length - MATCH_CHARS));
	const part = Array.from(text.slice(start, start + MATCH_CHARS))
		.join("")
		.toWellFormed();
	return `${start > 0 ? "…" : ""}${part}${start + MATCH_CHARS < text.length ? "…" : ""}`;
}

/** Pieces with the exact phrase come first, then those with the most of its words; of equals, the newest. */
export function searchPieces(pieces: readonly ChatPiece[], query: string): string {
	const phrase = query.trim().toLowerCase().replace(/\s+/g, " ");
	const words = [...new Set(phrase.split(" "))];
	const found = pieces.flatMap((piece) => {
		const lines = piece.lines.map((line) => {
			const lower = line.toLowerCase().replace(/\s+/g, " ");
			if (lower.includes(phrase)) return words.length + 1;
			return words.filter((w) => lower.includes(w)).length;
		});
		const all = piece.lines.join("\n").toLowerCase();
		const score = Math.max(words.filter((w) => all.includes(w)).length, ...lines);
		return score > 0 ? [{ piece, lines, score }] : [];
	});
	if (found.length === 0) return nothingFoundText(query);
	// With every word somewhere, a piece that has only some of them is noise.
	const best = Math.max(...found.map((f) => f.score));
	const good = found.filter((f) => f.score >= Math.min(best, words.length));
	good.sort((a, b) => b.score - a.score || b.piece.number - a.piece.number);
	const out = good.slice(0, MAX_PIECES).map(({ piece, lines }) => {
		const shown = lines
			.map((score, i) => ({ score, i }))
			.filter((l) => l.score > 0)
			.sort((a, b) => b.score - a.score || a.i - b.i)
			.slice(0, MAX_LINES)
			.sort((a, b) => a.i - b.i);
		const size = piece.lines.length === 1 ? "1 line" : `${piece.lines.length} lines`;
		return [
			`#${piece.number} ${piece.from} (${size})`,
			...shown.map(({ i }) => `  ${i + 1}: ${excerpt(piece.lines[i]!, [phrase, ...words])}`),
		].join("\n");
	});
	if (good.length > MAX_PIECES) out.push(morePiecesText(good.length - MAX_PIECES));
	return out.join("\n\n");
}

/** One piece from line [from] on, as much as one answer holds. */
export function openPiece(piece: ChatPiece, from: number): string {
	const start = Math.min(Math.max(1, Math.floor(from)), piece.lines.length);
	let end = start - 1;
	for (let chars = 0; end < piece.lines.length; end++) {
		chars += piece.lines[end]!.length + 1;
		if (chars > OPEN_CHARS) break;
	}
	const more = end < piece.lines.length ? `\n\n${moreLinesText(start, end, piece.lines.length)}` : "";
	return `#${piece.number} ${piece.from}\n${piece.lines.slice(start - 1, end).join("\n")}${more}`;
}

const parameters = Type.Object({
	query: Type.Optional(Type.String({ description: QUERY_DESCRIPTION })),
	open: Type.Optional(Type.Number({ description: OPEN_DESCRIPTION })),
	from_line: Type.Optional(Type.Number({ description: FROM_LINE_DESCRIPTION })),
});

export function createChatSearchTool(): ToolDefinition<typeof parameters> {
	return {
		name: CHAT_SEARCH_TOOL_NAME,
		label: "Search chat",
		description: CHAT_SEARCH_DESCRIPTION,
		parameters,
		exposure: "model-only",
		// (offered once there is something to look back at)
		defaultActive: false,
		execute: async (_toolCallId, { query, open, from_line }, _signal, _onUpdate, ctx) => {
			const pieces = hiddenPieces(ctx.sessionManager);
			const answer = (): string => {
				if (pieces.length === 0) return nothingToSearchText;
				if (open !== undefined) {
					const piece = pieces.find((p) => p.number === open);
					return piece ? openPiece(piece, from_line ?? 1) : noSuchPieceText(open);
				}
				return query?.trim() ? searchPieces(pieces, query) : nothingAskedText;
			};
			return { content: [{ type: "text", text: answer() }], details: undefined };
		},
	};
}
