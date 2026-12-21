import type { AgentMessage } from "@earendil-works/pi-agent-core";
import type { Usage } from "@earendil-works/pi-ai";
import type { CompactionPreparation, CompactionResult } from "../../core/compaction/compaction.ts";
import { serializeConversation } from "../../core/compaction/utils.ts";
import { convertToLlm } from "../../core/messages.ts";
import type { SessionEntry } from "../../core/session-manager.ts";
import { estimateTextTokens } from "./context-fit.ts";

/**
 * Our own compaction, run through Pi's `session_before_compact`
 * hook: Pi owns the cut point, the entry append and the projection; this
 * module owns everything between preparation and the returned result —
 * the cheap trim, the stop rule, the summary call in a fresh context, the
 * details check, condensing of the already-compacted part, the archive the
 * look-back reads, and the stop switch. Model-facing lines live in the
 * constants below.
 */

export const COMPACTION_SYSTEM_TEXT =
	"You are compacting one chat so the same work can continue in less room. You read a trimmed transcript of earlier messages and write notes for the model that continues. Do not continue the chat, do not answer its questions, and do not call tools. Output only the notes, in the exact format requested.";

export const COMPACTION_TASK_TEXT = `Write the compacted part of this chat in exactly this format:
## Kept
then one line per kept item as ITEM <kind> <text>, where kind is instruction, decision, lesson, fact or promise. An instruction is something the user told the model to always or never do — copy it in the user's own words. A decision is a choice that still stands, with its reason in the same line. If a decision was replaced later, write one line: replaced: <the old decision in its exact words> — <what replaced it>. A lesson is something found out the hard way. A fact is anything exact that later work needs: file paths, names, numbers, commands, error messages — copy those exactly, never paraphrase them. A promise is an open task the model owes. Then one section per part of the chat, headed ## §<n> <short heading>, in order. In each section write what happened, keeping exact paths, names, numbers and error messages word for word; a user's "no" is a fact — write what was refused. Thinking is not included. Older sections may be shorter (a gist is enough), newer ones keep the details later work will use. End with ## Open and one line per open promise. Keep every line starting with its § label where the format asks for one.`;

export const CONDENSING_TASK_TEXT = `Shrink these compacting notes without losing anything still in force. Rules:
instructions and preferences stay word for word; decisions still in force stay with their reasons; a replaced
decision becomes one line; lessons stay, the stories behind them go; important facts stay exactly (paths, names,
numbers, error messages); a part that is only about work already finished becomes its heading and one gist line;
details stay only where a kept item needs them. Output the notes in the same format, nothing else.`;

/** Marker left where the cheap trim cut tool output (the full text is in the archive). */
export const cutMarkerText = (cutLines: number): string => `… ${cutLines} lines cut, full output in the archive`;

export const lookBackLineText = (archivePath: string): string =>
	`Earlier parts of this chat are compacted above. The full chat is saved at ${archivePath}: search it with rg and read the matching § sections when you need the exact words.`;

export const compactedHeaderText = (archivePath: string): string =>
	`The earlier part of this chat was compacted to save room. It is saved in full at ${archivePath}; open the § sections there when you need the exact words.`;

/**
 * The stop switch: after three compactions in a row that leave the chat full,
 * compaction stands down and this line is shown. (There is no user off-switch
 * for compaction itself: if the next step still cannot fit, the task stops
 * with a plain line instead.)
 */
export const stopSwitchText = `This chat is full again after compacting. Earlier messages take most of the room. A new chat may work better.`;

// ---------------------------------------------------------------------------
// Carried part (persisted in the compaction entry's details)

export type KeptKind = "instruction" | "decision" | "lesson" | "fact" | "promise";

export interface KeptItem {
	id: string;
	kind: KeptKind;
	text: string;
	/** False for a decision that was replaced (kept one line, dropped by later condensing). */
	inForce: boolean;
}

export interface CompactChapter {
	/** § label, e.g. "§3" (the archive uses the same numbering). */
	id: string;
	heading: string;
}

export interface CompactDetails {
	version: 1;
	items: KeptItem[];
	chapters: CompactChapter[];
	nextItem: number;
	nextChapter: number;
	/** Consecutive compactions that left the chat full (the stop switch). */
	ineffectiveStreak: number;
}

const KIND_RE = /^(instruction|decision|lesson|fact|promise)$/;

/** The carried part of the latest of our compaction entries, if any. */
export function latestCompactDetails(entries: readonly SessionEntry[]): CompactDetails | undefined {
	for (let i = entries.length - 1; i >= 0; i--) {
		const entry = entries[i]!;
		if (entry.type !== "compaction") continue;
		const d = entry.details as CompactDetails | undefined;
		if (d && d.version === 1 && Array.isArray(d.items) && Array.isArray(d.chapters)) return d;
	}
	return undefined;
}

/** The stop-switch streak after the last word (details win by position over streak markers). */
export function compactStreakOf(entries: readonly SessionEntry[]): number {
	for (let i = entries.length - 1; i >= 0; i--) {
		const entry = entries[i]!;
		if (entry.type === "compaction") {
			const d = entry.details as CompactDetails | undefined;
			if (d && d.version === 1) return d.ineffectiveStreak;
		}
		if (entry.type === "custom" && entry.customType === "runmyai-compact-streak") {
			const n = (entry.data as { count?: unknown } | undefined)?.count;
			return typeof n === "number" && n > 0 ? n : 0;
		}
	}
	return 0;
}

// ---------------------------------------------------------------------------
// Cheap trim

interface ToolCallShape {
	name: string;
	args: Record<string, unknown>;
}

function textOf(message: AgentMessage): string {
	const content = (message as { content?: unknown }).content;
	if (typeof content === "string") return content;
	if (!Array.isArray(content)) return "";
	return content
		.filter(
			(b): b is { type: "text"; text: string } =>
				typeof b === "object" && b !== null && (b as { type?: unknown }).type === "text",
		)
		.map((b) => b.text)
		.join("\n");
}

function toolText(message: AgentMessage): string {
	const content = (message as { content?: unknown }).content;
	if (typeof content === "string") return content;
	if (!Array.isArray(content)) return "";
	return content
		.filter(
			(b): b is { type: "text"; text: string } =>
				typeof b === "object" && b !== null && (b as { type?: unknown }).type === "text",
		)
		.map((b) => b.text)
		.join("\n");
}

/** Distinctive words (paths, names, numbers) the later text uses — lines carrying them stay verbatim. */
function usedWordsOf(messages: readonly AgentMessage[]): Set<string> {
	const words = new Set<string>();
	for (const m of messages) {
		if (m.role === "toolResult") continue;
		for (const w of textOf(m)
			.toLowerCase()
			.match(/[a-z0-9_./-]{5,}/g) ?? [])
			words.add(w);
	}
	return words;
}

function lineKept(line: string, used: ReadonlySet<string>): boolean {
	if (/^\s*(error|failed|exception|traceback|fatal)\b/i.test(line)) return true;
	const lower = line.toLowerCase();
	for (const w of lower.match(/[a-z0-9_./-]{5,}/g) ?? []) {
		if (used.has(w)) return true;
	}
	return false;
}

/** Head + used-lines + tail of a long tool output, with the cut marker between. */
export function trimLongText(
	text: string,
	used: ReadonlySet<string>,
	head: number,
	tail: number,
	middleCap: number,
): string {
	const lines = text.split("\n");
	if (lines.length <= head + tail + 2) return text;
	const kept = new Set<number>();
	for (let i = 0; i < head; i++) kept.add(i);
	for (let i = Math.max(head, lines.length - tail); i < lines.length; i++) kept.add(i);
	const middleIdx = lines
		.map((l, i) => (i >= head && i < lines.length - tail && lineKept(l, used) ? i : -1))
		.filter((i) => i >= 0)
		.slice(0, middleCap);
	for (const i of middleIdx) kept.add(i);
	const out: string[] = [];
	let runStart = -1;
	for (let i = 0; i < lines.length; i++) {
		if (kept.has(i)) {
			if (runStart >= 0) {
				out.push(cutMarkerText(runStart === 0 ? i : i - runStart - (runStart === 0 ? 0 : 0)));
				runStart = -1;
			}
			out.push(lines[i]!);
		} else if (runStart < 0) {
			runStart = i;
		}
	}
	if (runStart >= 0) out.push(cutMarkerText(lines.length - runStart));
	return out.join("\n");
}

function trimResultText(
	text: string,
	call: ToolCallShape | undefined,
	isError: boolean,
	used: ReadonlySet<string>,
): string {
	const lines = text.split("\n");
	const name = call?.name ?? "";
	if (name === "write") {
		const path = typeof call?.args.path === "string" ? call.args.path : "the file";
		return lines.length === 1 ? `wrote ${path} (1 line)` : `wrote ${path} (${lines.length} lines)`;
	}
	if (name === "edit") {
		const changed = lines.filter((l) => l.startsWith("+") || l.startsWith("-"));
		if (changed.length > 0 && changed.length < lines.length) {
			return [...changed, cutMarkerText(lines.length - changed.length)].join("\n");
		}
		return trimLongText(text, used, 6, 3, 30);
	}
	if (name === "read") {
		return trimLongText(text, used, 40, 0, 60);
	}
	if (isError) {
		return trimLongText(text, used, 10, 10, 60);
	}
	return trimLongText(text, used, 3, 3, 40);
}

/**
 * The cheap harness step over one part of the chat: old outputs trimmed to
 * head/tail plus later-used lines (marker names the archive), reads to first
 * lines plus used lines, writes to one line, edits to changed lines,
 * repeats shown once, failures kept fuller, images to a note, thinking out.
 * Pure: returns new messages where changed, the input order preserved.
 */
export function cheapTrimMessages(messages: readonly AgentMessage[]): AgentMessage[] {
	const callById = new Map<string, ToolCallShape>();
	for (const m of messages) {
		if (m.role !== "assistant") continue;
		const content = (m as { content?: unknown }).content;
		if (!Array.isArray(content)) continue;
		for (const b of content) {
			if (typeof b !== "object" || b === null) continue;
			const block = b as { type?: unknown; id?: unknown; name?: unknown; arguments?: unknown };
			if (block.type === "toolCall" && typeof block.id === "string" && typeof block.name === "string") {
				callById.set(block.id, {
					name: block.name,
					args: (block.arguments as Record<string, unknown> | undefined) ?? {},
				});
			}
		}
	}
	const used = usedWordsOf(messages);
	const seenResults = new Map<string, number>();
	const out: AgentMessage[] = [];
	for (const m of messages) {
		if (m.role === "toolResult") {
			const tr = m as unknown as { toolCallId?: string; isError?: boolean };
			const text = toolText(m);
			const call = tr.toolCallId ? callById.get(tr.toolCallId) : undefined;
			let next = text;
			const seen = seenResults.get(text) ?? 0;
			if (seen > 0 && text.length > 0) {
				next = "Same as before (full output in the archive).";
			} else {
				seenResults.set(text, seen + 1);
				next = trimResultText(text, call, tr.isError === true, used);
			}
			if (next === text) {
				out.push(m);
				continue;
			}
			out.push({ ...m, content: [{ type: "text", text: next }] } as AgentMessage);
			continue;
		}
		const content = (m as { content?: unknown }).content;
		if (Array.isArray(content)) {
			let changed = false;
			const blocks = content.flatMap((b) => {
				const block = b as { type?: unknown };
				if (block.type === "thinking") {
					changed = true;
					return [];
				}
				if (block.type === "image") {
					changed = true;
					return [{ type: "text", text: "[image in the archive]" }];
				}
				return [b];
			});
			out.push(changed ? ({ ...m, content: blocks } as AgentMessage) : m);
			continue;
		}
		out.push(m);
	}
	return out;
}

// ---------------------------------------------------------------------------
// Rendering + token estimates

export function serializeTrimmed(messages: readonly AgentMessage[]): string {
	return serializeConversation(convertToLlm([...messages]) as never);
}

export function estimateMessagesTokens(messages: readonly AgentMessage[]): number {
	return estimateTextTokens(serializeTrimmed(messages));
}

/** User-turn blocks of a rendered part, for chaptering (a block starts at a user message). */
export function chapterOf(messages: readonly AgentMessage[]): AgentMessage[][] {
	const blocks: AgentMessage[][] = [];
	for (const m of messages) {
		if (m.role === "user" || blocks.length === 0) blocks.push([m]);
		else blocks.at(-1)!.push(m);
	}
	return blocks;
}

// Strong markers only (I-4a): weak words (keep/only/stop) promote ordinary
// messages to forever-items, and instructions are never dropped afterwards.
const INSTRUCTION_RE = /\b(always|never|must|don't|do not|remember to|make sure|from now on)\b/i;

/** Standing instructions, in the user's own words (deterministic extraction for the check). */
export function extractInstructions(messages: readonly AgentMessage[]): string[] {
	const out: string[] = [];
	for (const m of messages) {
		if (m.role !== "user") continue;
		const text = textOf(m).trim();
		if (text.length < 20 || text.length > 600 || out.length >= 20) continue;
		if (INSTRUCTION_RE.test(text) && !out.includes(text)) out.push(text);
	}
	return out;
}

/** ITEM lines (and equivalent kind bullets) a summary model wrote, lifted into kept items. */
export function parseItemLines(text: string): { kind: KeptKind; text: string }[] {
	const out: { kind: KeptKind; text: string }[] = [];
	for (const line of text.split("\n")) {
		const trimmed = line.trim();
		const m =
			/^ITEM\s+(\S+)\s+(.+)$/.exec(trimmed) ??
			/^[-*]\s*(Instruction|Decision|Lesson|Fact|Promise):\s+(.+)$/i.exec(trimmed);
		if (!m) continue;
		const kind = m[1]!.toLowerCase();
		if (!KIND_RE.test(kind)) continue;
		out.push({ kind: kind as KeptKind, text: m[2]!.trim() });
	}
	return out;
}

/** Chapter headings a summary model wrote (`## §<n> <heading>`), in order. */
export function parseChapterHeadings(text: string): CompactChapter[] {
	const out: CompactChapter[] = [];
	for (const line of text.split("\n")) {
		const m = /^##\s+(§\d+)\s+(.+)$/.exec(line.trim());
		if (m) out.push({ id: m[1]!, heading: m[2]!.trim() });
	}
	return out;
}

// ---------------------------------------------------------------------------
// The mechanical (stop-rule) summary: no model call.

export function mechanicalSummary(input: {
	trimmed: readonly AgentMessage[];
	instructions: readonly string[];
	headerLine: string;
	firstChapter: number;
	previousText?: string;
}): { text: string; chapters: CompactChapter[] } {
	const blocks = chapterOf(input.trimmed);
	const chapters: CompactChapter[] = [];
	// The previous carried part rides along verbatim (I-1): without it the
	// mechanical summary would drop every earlier decision/fact while the
	// map still claimed them, and the verbatim check below would (rightly)
	// refuse it on every repeat compaction.
	const sections: string[] = [
		input.headerLine,
		...(input.previousText ? ["", input.previousText] : []),
		"",
		"## Kept",
	];
	for (const instruction of input.instructions) sections.push(`ITEM instruction ${instruction}`);
	blocks.forEach((block, i) => {
		const n = input.firstChapter + i;
		const heading = firstLine(textOf(block[0]!), 70);
		chapters.push({ id: `§${n}`, heading });
		const lines = block
			.flatMap((m) => textOf(m).split("\n"))
			.map((l) => l.trim())
			.filter(Boolean)
			.slice(0, 4)
			.map((l) => (l.length > 200 ? `${l.slice(0, 200)}…` : l));
		sections.push("", `## §${n} ${heading}`, ...lines.map((l) => `§${n} ${l}`));
	});
	return { text: sections.join("\n"), chapters };
}

function firstLine(text: string, cap: number): string {
	const line =
		text
			.split("\n")
			.map((l) => l.trim())
			.find(Boolean) ?? "";
	return line.length > cap ? `${line.slice(0, cap)}…` : line;
}

// ---------------------------------------------------------------------------
// Details check

export function checkSummary(input: {
	summary: string;
	instructions: readonly string[];
	items: readonly KeptItem[];
	chapters: readonly CompactChapter[];
}): string[] {
	const missing: string[] = [];
	for (const instruction of input.instructions) {
		if (!input.summary.includes(instruction)) missing.push(`instruction missing: ${instruction.slice(0, 80)}`);
	}
	for (const item of input.items) {
		if (!input.summary.includes(item.text)) missing.push(`kept item missing: ${item.text.slice(0, 80)}`);
	}
	for (const chapter of input.chapters) {
		if (!input.summary.includes(chapter.id)) missing.push(`chapter ${chapter.id} missing`);
	}
	return missing;
}

// ---------------------------------------------------------------------------
// Archive (the look-back's full original chat)

export function renderArchive(entries: readonly SessionEntry[]): string {
	const parts: string[] = [];
	let chapter = 0;
	for (const entry of entries) {
		if (entry.type !== "message") continue;
		const message = entry.message;
		if (message.role === "user") {
			chapter++;
			parts.push(`## §${chapter} ${firstLine(textOf(message), 90)}`);
			parts.push(textOf(message));
		} else if (message.role === "assistant") {
			const text = textOf(message);
			if (text) parts.push(`[Assistant]: ${text}`);
			const content = (message as { content?: unknown }).content;
			if (Array.isArray(content)) {
				for (const b of content) {
					const block = b as { type?: unknown; thinking?: unknown; name?: unknown; arguments?: unknown };
					if (block.type === "thinking" && typeof block.thinking === "string" && block.thinking) {
						parts.push(`[Thinking]: ${block.thinking}`);
					} else if (block.type === "toolCall") {
						parts.push(`[Called ${String(block.name ?? "")}]: ${JSON.stringify(block.arguments ?? {})}`);
					}
				}
			}
		} else if (message.role === "toolResult") {
			const text = toolText(message);
			if (text) parts.push(`[Tool result]: ${text}`);
		}
	}
	return parts.join("\n\n");
}

// ---------------------------------------------------------------------------
// The compaction run

export type Summarizer = (
	system: string,
	userText: string,
	signal?: AbortSignal,
) => Promise<{ text: string; usage?: Usage }>;

export type CompactOutcome =
	| { cancelled: true; reason: string }
	| { cancelled: false; result: CompactionResult<CompactDetails> };

function mergeItems(
	previous: readonly KeptItem[],
	fresh: readonly { kind: KeptKind; text: string }[],
	nextItemStart: number,
	instructions: readonly string[],
): { items: KeptItem[]; nextItem: number } {
	// Previous items keep their IDs (the map/archive refer to them); new
	// items take fresh IDs. A fresh copy of a previous item does not
	// duplicate it, and a fresh "replaced" line flips the old item out.
	const items: KeptItem[] = previous.map((i) => ({ ...i }));
	const byKey = new Map<string, KeptItem>(items.map((i) => [`${i.kind}\0${i.text}`, i]));
	let next = nextItemStart;
	const push = (kind: KeptKind, text: string, inForce: boolean) => {
		const key: string = `${kind}\0${text}`;
		const existing = byKey.get(key);
		if (existing) {
			existing.inForce = inForce;
			return;
		}
		const item: KeptItem = { id: `K${next++}`, kind, text, inForce };
		items.push(item);
		byKey.set(key, item);
	};
	for (const instruction of instructions) push("instruction", instruction, true);
	for (const item of fresh) {
		const replaced = /^replaced\b/i.test(item.text);
		if (replaced) {
			// The replaced line names the old item in its exact words: flip
			// that item out of force (I-3). The fresh line itself is kept as
			// the one-line record, not in force.
			for (const existing of items) {
				if (existing.kind === item.kind && existing.inForce && item.text.includes(existing.text)) {
					existing.inForce = false;
				}
			}
		}
		push(item.kind, item.text, !replaced);
	}
	return { items, nextItem: next };
}

export async function runOurCompaction(input: {
	preparation: CompactionPreparation;
	previousDetails?: CompactDetails;
	previousSummary?: string;
	archivePath: string;
	contextWindow?: number;
	signal?: AbortSignal;
	summarize: Summarizer;
}): Promise<CompactOutcome> {
	const { preparation } = input;
	const all = [...preparation.messagesToSummarize, ...preparation.turnPrefixMessages];
	const trimmed = cheapTrimMessages(all);
	const headerLine = compactedHeaderText(input.archivePath);
	const instructions = extractInstructions(all);
	const previous = input.previousDetails;

	// Stop rule: the trimmed part is about 30% of its size — no model call.
	const originalTokens = Math.max(1, estimateMessagesTokens(all));
	const trimmedTokens = estimateMessagesTokens(trimmed);
	const firstChapter = previous?.nextChapter ?? 1;
	if (trimmedTokens <= originalTokens * 0.3) {
		const mech = mechanicalSummary({
			trimmed,
			instructions,
			headerLine,
			firstChapter,
			previousText: input.previousSummary,
		});
		const merged = mergeItems(previous?.items ?? [], [], previous?.nextItem ?? 1, instructions);
		const chapters = [...(previous?.chapters ?? []), ...mech.chapters];
		const missing = checkSummary({
			summary: mech.text,
			instructions,
			items: merged.items.filter((i) => i.inForce),
			chapters: mech.chapters,
		});
		if (missing.length === 0) {
			const details: CompactDetails = {
				version: 1,
				items: merged.items,
				chapters,
				nextItem: merged.nextItem,
				nextChapter: firstChapter + mech.chapters.length,
				ineffectiveStreak: 0,
			};
			return {
				cancelled: false,
				result: {
					summary: mech.text,
					firstKeptEntryId: preparation.firstKeptEntryId,
					tokensBefore: preparation.tokensBefore,
					estimatedTokensAfter: estimateTextTokens(mech.text),
					details,
				},
			};
		}
	}

	// Condense the already-compacted part first when it has grown past 15% of
	// the context (condensing works from the carried part only).
	let carriedText = input.previousSummary;
	const window = input.contextWindow ?? 0;
	if (previous && carriedText && window > 0 && estimateTextTokens(carriedText) > window * 0.15) {
		try {
			const condensed = await input.summarize(
				COMPACTION_SYSTEM_TEXT,
				`<previous-summary>\n${carriedText}\n</previous-summary>\n\n${CONDENSING_TASK_TEXT}`,
				input.signal,
			);
			const inForce = previous.items.filter((i) => i.inForce);
			const missing = checkSummary({ summary: condensed.text, instructions: [], items: inForce, chapters: [] });
			if (missing.length === 0 && condensed.text.trim()) carriedText = condensed.text;
		} catch {
			// Keep the previous carried part as it was.
		}
	}

	const trimmedText = serializeTrimmed(trimmed);
	let summaryText = "";
	let usage: Usage | undefined;
	let lastError = "the model returned nothing";
	for (let attempt = 0; attempt < 2; attempt++) {
		try {
			const extra =
				attempt === 1 && lastError
					? `\n\nThe previous attempt was missing: ${lastError}. Include those exactly.`
					: "";
			const userText = carriedText
				? `<conversation>\n${trimmedText}\n</conversation>\n\n<previous-summary>\n${carriedText}\n</previous-summary>\n\n${COMPACTION_TASK_TEXT}${extra}`
				: `<conversation>\n${trimmedText}\n</conversation>\n\n${COMPACTION_TASK_TEXT}${extra}`;
			// Chunk long inputs (>~50% of the window) with a running summary.
			const windowHalf = window > 0 ? Math.floor(window / 2) : Number.POSITIVE_INFINITY;
			if (estimateTextTokens(userText) <= windowHalf || window === 0) {
				const r = await input.summarize(COMPACTION_SYSTEM_TEXT, userText, input.signal);
				summaryText = r.text;
				usage = r.usage;
			} else {
				let running = carriedText ?? "";
				const blocks = chapterOf(trimmed);
				let chunk: AgentMessage[] = [];
				const flush = async () => {
					if (chunk.length === 0) return;
					const chunkText = serializeTrimmed(chunk);
					const prompt = running
						? `<conversation>\n${chunkText}\n</conversation>\n\n<previous-summary>\n${running}\n</previous-summary>\n\n${COMPACTION_TASK_TEXT}`
						: `<conversation>\n${chunkText}\n</conversation>\n\n${COMPACTION_TASK_TEXT}`;
					const r = await input.summarize(COMPACTION_SYSTEM_TEXT, prompt, input.signal);
					running = r.text;
					usage = r.usage;
					chunk = [];
				};
				for (const block of blocks) {
					if (chunk.length > 0 && estimateTextTokens(serializeTrimmed([...chunk, ...block])) > windowHalf)
						await flush();
					chunk.push(...block);
				}
				await flush();
				summaryText = running;
			}
		} catch (e) {
			lastError = e instanceof Error ? e.message : String(e);
			summaryText = "";
		}
		if (!summaryText.trim()) {
			lastError = "the model returned nothing";
			continue;
		}
		const fresh = parseItemLines(summaryText);
		const merged = mergeItems(previous?.items ?? [], fresh, previous?.nextItem ?? 1, instructions);
		// Chapters come from the summary's own headings (the model may group
		// turns); renumbered past the previous map so IDs never collide, and
		// the heading lines in the text are rewritten to match.
		const parsedChapters = parseChapterHeadings(summaryText);
		const missing: string[] = [];
		for (const instruction of instructions) {
			if (!summaryText.includes(instruction)) missing.push(`instruction missing: ${instruction.slice(0, 80)}`);
		}
		for (const item of merged.items) {
			if (item.inForce && !summaryText.includes(item.text)) {
				missing.push(`kept item missing: ${item.text.slice(0, 80)}`);
			}
		}
		if (parsedChapters.length === 0) missing.push("no chapter headings (## §<n> ...) in the summary");
		if (missing.length > 0) {
			lastError = missing.join("; ");
			continue;
		}
		const offset = firstChapter - 1;
		const renumbered = parsedChapters.map((c, i) => ({ id: `§${firstChapter + i}`, heading: c.heading }));
		const rewritten = summaryText.replace(/^##\s+§(\d+)\s+/gm, (_m, n: string) => `## §${offset + Number(n)} `);
		const chapters: CompactChapter[] = [...(previous?.chapters ?? []), ...renumbered];
		const withHeader = rewritten.startsWith(headerLine) ? rewritten : `${headerLine}\n\n${rewritten}`;
		const details: CompactDetails = {
			version: 1,
			items: merged.items,
			chapters,
			nextItem: merged.nextItem,
			nextChapter: firstChapter + renumbered.length,
			ineffectiveStreak: 0,
		};
		return {
			cancelled: false,
			result: {
				summary: withHeader,
				firstKeptEntryId: preparation.firstKeptEntryId,
				tokensBefore: preparation.tokensBefore,
				estimatedTokensAfter: estimateTextTokens(withHeader),
				usage,
				details,
			},
		};
	}
	return { cancelled: true, reason: lastError };
}
