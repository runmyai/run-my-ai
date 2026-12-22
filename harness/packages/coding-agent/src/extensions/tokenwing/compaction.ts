import type { AgentMessage } from "@earendil-works/pi-agent-core";
import type { Usage } from "@earendil-works/pi-ai";
import { serializeConversation } from "../../core/compaction/utils.ts";
import { convertToLlm } from "../../core/messages.ts";
import type { SessionEntry } from "../../core/session-manager.ts";
import { estimateTextTokens } from "./context-fit.ts";
import { messagesTokens } from "./trim.ts";

/**
 * The model's notes on a chat's older steps. It reads the shortened steps in a fresh context and writes what it needs
 * to go on, as a list of notes. The app numbers the notes and keeps them: the model only adds notes and replaces
 * outdated ones by number, so nothing depends on it copying what is saved already. What the user wants is marked
 * `USER:` and never shortened. Texts the model reads live in the constants below.
 */

export const COMPACTION_SYSTEM_TEXT =
	"You are writing your own notes about your chat with the user, so that you can continue the work from the notes alone. Do not answer the chat and do not call tools. Output only the notes.";

export const COMPACTION_TASK_TEXT = `The messages above are about to be erased from your context. Your notes will replace them. You will continue the work with only your notes and the newest messages. Write the notes so that you can carry on as well as if you still had every message. Write down what you know, not a retelling of the chat.

Go through the messages from the first to the last. Preserve:
- What the user wants you to follow: rules, preferences, decisions, corrections and way of working. Keep them until the user changes them.
- Facts the work depends on, such as names, numbers, paths, commands, settings and error messages.
- What you have come to understand: how things work, why they are done this way, what was tried and why it did not work.
- Where the work stands: what is done, what is in progress, what comes next, and which files were changed.
Also preserve everything else that matters, is useful, or may be needed or referred to later.

Keep the notes correct:
- Copy exact things exactly, and keep the user's own words where the wording matters.
- Write what really happened, not what was only planned.
- If something was uncertain or not tested, say so.
- If something changed, write only how it is now and what it replaced.
- Long outputs are shortened here ("… 120 lines cut"). You saw them in full, and chat_search finds them in full later.
- Newer messages exist that you cannot see here, so do not write that something was never done.`;

/** Said after the task: which message is the one being worked on. */
export const currentRequestText =
	"The user's last message above is the current request: write it down with every detail.";
export const newerMessagesText =
	"The user wrote newer messages after these, so none of the messages above is the current request.";

export const NOTES_FORMAT_TEXT = `Write the notes as a list, one point on each line. Start a point with USER: when it is something the user wants, decided or told you. For example:
USER: Never change the files in legacy/; another team still uses them.
USER: Use PostgreSQL instead of MySQL, because the hosting only offers PostgreSQL.
The server starts with \`npm run dev\` on port 3000; its settings are in config/server.json.
Sending e-mail through port 25 failed, because the provider blocks it. Port 587 works.
The login page is finished and tested. Next: the "forgot password" page.`;

/** Said last when there are notes already. */
export const EARLIER_NOTES_TEXT = `Your earlier notes are above, with their numbers. They stay saved: write only what is new. If something changed and an earlier note is no longer right, start the line with REPLACES and its number. For example:
REPLACES 2: USER: Use SQLite instead of PostgreSQL, because the app now runs on one PC only.`;

export const SHORTENING_TASK_TEXT = `These are your notes about the earlier part of this chat. They have grown long. Make them shorter, so that you can still continue the work from the notes alone. The USER notes stay as they are.

Join notes that say the same thing, and shorten notes about finished work to what may be needed or referred to later. Keep exact things exact: paths, names, numbers, commands and error messages.

To shorten or join notes, write their numbers and the new note, one line for each change. For example:
REPLACES 5, 6: the login page is finished and tested`;

/** The lines on top of the notes. */
export const compactedHeaderText =
	"These are your own notes about the earlier part of this chat. The original messages and outputs are saved in full. If something is missing from the notes, use chat_search instead of guessing.";

// ---------------------------------------------------------------------------
// The notes

export interface Note {
	number: number;
	text: string;
	/** Something the user wants, decided or told. */
	user: boolean;
}

/** One line of an answer: a note, and the numbers of the earlier notes it takes the place of. */
export interface WrittenNote {
	text: string;
	user: boolean;
	replaces: number[];
}

export interface CompactDetails {
	version: 2;
	notes: Note[];
}

/** The notes saved with the latest compaction; undefined when it wrote none in this form. */
export function latestNotes(entries: readonly SessionEntry[]): Note[] | undefined {
	for (let i = entries.length - 1; i >= 0; i--) {
		const entry = entries[i]!;
		if (entry.type !== "compaction") continue;
		const d = entry.details as CompactDetails | undefined;
		return d?.version === 2 && Array.isArray(d.notes) ? d.notes : undefined;
	}
	return undefined;
}

/** The shortened steps keep at most this much of an output, so nothing of theirs is cut again. */
const TOOL_RESULT_CHARS = 6000;

function transcriptText(messages: readonly AgentMessage[]): string {
	return serializeConversation(convertToLlm([...messages]), TOOL_RESULT_CHARS);
}

/** [text] for comparing: case, spaces and punctuation do not matter. */
const plain = (text: string): string =>
	text
		.toLowerCase()
		.replace(/[\s\p{P}\p{S}]+/gu, " ")
		.trim();

const BULLET = /^(?:[-*•]|\d+[.)])\s+/;
const NUMBER = /^\d+[.):]?\s+/;
const NUMBERS = String.raw`(\d+(?:\s*(?:,|&|\/|-|–|and|to)\s*\d+)*)`;
/** The note numbers in `4`, `4, 5 and 7`, `19/21` or `5-7`. */
const numbersIn = (text: string): number[] =>
	[...text.matchAll(/(\d+)(?:\s*(?:-|–|to)\s*(\d+))?/g)].flatMap(([, from, to]) => {
		const first = Number(from);
		const last = to === undefined ? first : Number(to);
		return last >= first && last - first < 100
			? Array.from({ length: last - first + 1 }, (_, i) => first + i)
			: [first, last];
	});
const USER_MARK = /^\**USER\**\s*:\**\s*/i;
const REPLACES_MARK = new RegExp(
	String.raw`^\**REPLACES\s+(?:notes?\s+)?${NUMBERS}\**\s*(?:\([^)\n]*\)\s*)?\**\s*:\**\s*`,
	"i",
);
/** The same inside a line, where a model may put it all the same (in capitals, so never as a word of its own). */
const REPLACES_INSIDE = new RegExp(String.raw`[\s(→–—-]*\**\bREPLACES\s+(?:notes?\s+)?${NUMBERS}\**\)?\s*:?\**\s*`);
/** The same said in words: every note named after them is meant ("supersedes the design in notes 6 and 21-28"). */
const IN_WORDS = /\b(?:supersedes?|replaces?)\b/i;
const NOTES_NAMED = new RegExp(String.raw`\bnotes?\s+${NUMBERS}`, "gi");
/** A line over a list of what the user wants, with or without the mark. */
const USER_LIST =
	/\buser\b.*\b(?:constraints?|rules?|preferences?|wants?|requirements?|decisions?|instructions?|wishes)\b/i;

/** The lines of an answer that make up its points: a line starts one unless it goes on with the one before it. */
function pointsOf(answer: string): Array<{ indent: number; bullet: boolean; text: string }> {
	const points: Array<{ indent: number; bullet: boolean; text: string }> = [];
	let fenced = false;
	for (const line of answer.split("\n")) {
		const text = line.trim();
		const indent = line.length - line.trimStart().length;
		const fence = text.startsWith("```");
		const last = points.at(-1);
		// (in a code block, or indented without being a point of its own)
		if (last && text && (fenced || fence || (indent >= 2 && !BULLET.test(text)))) {
			last.text += `\n${line.trimEnd()}`;
		} else if (text) points.push({ indent, bullet: BULLET.test(text), text });
		if (fence) fenced = !fenced;
	}
	return points;
}

/**
 * An answer's notes, read back: one per point, whatever marks the model puts around them. The points of a list belong
 * to the line over it: under `USER: constraints:` they are what the user wants too.
 */
export function parseNotes(answer: string): WrittenNote[] {
	const points = pointsOf(answer);
	// The model may number its notes too, as it saw them. (One line that starts with a number is just a note.)
	const top = points.filter((p) => p.indent === 0);
	const numbered = top.length > 1 && top.filter((p) => NUMBER.test(p.text)).length > top.length / 2;
	let list: { indent: number; bullet: boolean; user: boolean } | undefined;
	return points.flatMap((point, i): WrittenNote[] => {
		let text = point.text;
		if (numbered && point.indent === 0) text = text.replace(NUMBER, "");
		text = text.replace(/^[-*•]\s+/, "");
		if (i === 0 && /^(?:here (?:are|is)|these are)\b[^\n]*:$/i.test(text)) return [];
		text = text.replace(/^#+\s*(.*?)[:\s]*(?=\n|$)/, "$1:");
		let user = false;
		let replaces: number[] = [];
		for (;;) {
			const mark = USER_MARK.exec(text);
			const target = REPLACES_MARK.exec(text);
			if (!mark && !target) break;
			if (mark) user = true;
			else replaces = numbersIn(target![1]!);
			text = text.slice((mark ?? target)![0].length);
		}
		const inside = REPLACES_INSIDE.exec(text);
		if (inside && replaces.length === 0) {
			replaces = numbersIn(inside[1]!);
			text = `${text.slice(0, inside.index)}: ${text.slice(inside.index + inside[0].length)}`.replace(
				/^: |: $/g,
				"",
			);
		}
		const inWords = IN_WORDS.exec(text);
		if (inWords && replaces.length === 0) {
			replaces = [...text.slice(inWords.index).matchAll(NOTES_NAMED)].flatMap((m) => numbersIn(m[1]!));
		}
		// ("USER wants ...", "USER constraints: ...": the mark without its colon)
		user ||= /^\**USER\b/.test(text);
		text = text.trim();

		const inList =
			list && (point.indent > list.indent || (point.indent === list.indent && point.bullet && !list.bullet));
		if (!inList) list = undefined;
		else user ||= list!.user;
		if (/:\**$/.test(text)) list = { indent: point.indent, bullet: point.bullet, user: user || USER_LIST.test(text) };

		const words = plain(text);
		if (words === "" || /^(?:none|notes|my notes|new notes|no changes|no new notes)$/.test(words)) return [];
		return [{ text, user, replaces }];
	});
}

export const renderNotes = (notes: readonly Note[]): string =>
	notes.map((n) => `${n.number} ${n.user ? "USER: " : ""}${n.text}`).join("\n");

/**
 * [saved] with [written] added. A note takes the place of the ones it names; what the user wants is only replaced by
 * something the user wants, and a note that names nothing saved is just new.
 */
export function mergeNotes(saved: readonly Note[], written: readonly WrittenNote[]): Note[] {
	let notes = [...saved];
	let next = Math.max(0, ...notes.map((n) => n.number)) + 1;
	for (const { text, user, replaces } of written) {
		notes = notes.filter((n) => !replaces.includes(n.number) || (n.user && !user));
		const said = plain(text);
		if (notes.some((n) => plain(n.text) === said && n.user === user)) continue;
		notes.push({ number: next++, text, user });
	}
	return notes;
}

/** [saved] with the notes the model made shorter; every other note, and what the user wants, stays as it is. */
export function shortenNotes(saved: readonly Note[], written: readonly WrittenNote[]): Note[] {
	let notes = [...saved];
	for (const { text, replaces } of written) {
		const old = notes.filter((n) => !n.user && replaces.includes(n.number));
		if (old.length === 0 || text.length >= old.reduce((sum, n) => sum + n.text.length, 0)) continue;
		// (in the place of the first one, under its number: later notes may build on the order)
		notes = notes.flatMap((n) => {
			if (n === old[0]) return [{ ...n, text }];
			return old.includes(n) ? [] : [n];
		});
	}
	return notes;
}

/**
 * The notes of a chat compacted before notes were numbered (`## Kept` items, `## §n` sections, `## Open`), or by
 * another program: one note per item, section and open task, else the whole text as one note.
 */
export function notesFromOlder(summary: string): Note[] {
	const written: WrittenNote[] = [];
	for (const part of summary.split(/^(?=##[ \t])/m)) {
		const m = /^##[ \t]+(?:§[ \t]*\d+[ \t]*)?(.*)\n?([\s\S]*)$/.exec(part);
		if (!m) continue;
		const heading = m[1]!.trim();
		const lines = m[2]!.split("\n").filter((l) => l.trim());
		if (/^kept$/i.test(heading)) {
			for (const line of lines) {
				const item = /^ITEM\s+(\w+)\s+(.*)$/.exec(line);
				written.push({ text: item?.[2] ?? line, user: item?.[1] === "instruction", replaces: [] });
			}
		} else if (/^open$/i.test(heading)) {
			for (const line of lines) {
				written.push({ text: `Still to do: ${line.trim().replace(BULLET, "")}`, user: false, replaces: [] });
			}
		} else {
			const body = lines.map((l) => `  ${l.trim()}`).join("\n");
			written.push({ text: body ? `${heading}:\n${body}` : heading, user: false, replaces: [] });
		}
	}
	if (written.length === 0 && summary.trim()) written.push({ text: summary.trim(), user: false, replaces: [] });
	return mergeNotes([], written);
}

// ---------------------------------------------------------------------------
// Writing the notes

/** One call to the model in a fresh context; throws when no complete answer came. */
export type Summarizer = (system: string, userText: string) => Promise<{ text: string; usage?: Usage }>;

/** The share of the context the notes that can be shortened may take before they are. */
const SHORTEN_SHARE = 0.15;

/** [messages] in [count] parts of about the same size, cut between steps. */
export function splitBetweenSteps(messages: readonly AgentMessage[], count: number): AgentMessage[][] {
	const sizes = messages.map((m) => messagesTokens([m]));
	const total = sizes.reduce((sum, size) => sum + size, 0);
	const parts: AgentMessage[][] = [[]];
	let before = 0;
	messages.forEach((message, i) => {
		// (cut where that is nearer to an even share than after this message; never between a call and its results)
		const share = (total * parts.length) / count;
		const between = message.role !== "toolResult" && parts.at(-1)!.length > 0;
		if (parts.length < count && between && before + sizes[i]! / 2 > share) parts.push([]);
		parts.at(-1)!.push(message);
		before += sizes[i]!;
	});
	return parts;
}

/**
 * The notes of a chat after [messages], its next steps (already shortened), joined it. Throws when the model failed
 * twice in a row to write notes on them.
 */
export async function compactSteps(input: {
	messages: readonly AgentMessage[];
	previousNotes?: readonly Note[];
	/** The text the last compaction left, for a chat whose notes are not in this form yet. */
	previousSummary?: string;
	contextWindow: number;
	/** Whether a message of the user comes after [messages]. */
	userWroteLater?: boolean;
	signal?: AbortSignal;
	summarize: Summarizer;
}): Promise<{ summary: string; notes: Note[]; usage?: Usage }> {
	const { messages, contextWindow, signal, summarize } = input;
	let notes = [...(input.previousNotes ?? notesFromOlder(input.previousSummary ?? ""))];
	const notesBlock = () => (notes.length > 0 ? `<notes>\n${renderNotes(notes)}\n</notes>\n\n` : "");

	if (estimateTextTokens(renderNotes(notes.filter((n) => !n.user))) > contextWindow * SHORTEN_SHARE) {
		try {
			const { text } = await summarize(COMPACTION_SYSTEM_TEXT, `${notesBlock()}${SHORTENING_TASK_TEXT}`);
			notes = shortenNotes(notes, parseNotes(text));
		} catch {
			// (not shortened this time: they stay as they were)
			signal?.throwIfAborted();
		}
	}

	const tokens = estimateTextTokens(transcriptText(messages)) + estimateTextTokens(renderNotes(notes));
	let usage: Usage | undefined;
	// In one go up to half of the context, so there is room to think and write; else in two halves (more only when
	// the chat was written with a larger context than it has now).
	const parts = splitBetweenSteps(messages, Math.ceil(tokens / (contextWindow / 2)));
	const asks = (steps: readonly AgentMessage[]) => steps.some((m) => m.role === "user");
	for (const [i, steps] of parts.entries()) {
		const newer = input.userWroteLater || parts.slice(i + 1).some(asks);
		const task = [
			COMPACTION_TASK_TEXT,
			...(newer ? [newerMessagesText] : asks(steps) ? [currentRequestText] : []),
			NOTES_FORMAT_TEXT,
			...(notes.length > 0 ? [EARLIER_NOTES_TEXT] : []),
		].join("\n\n");
		const userText = `<conversation>\n${transcriptText(steps)}\n</conversation>\n\n${notesBlock()}${task}`;
		const write = async () => {
			const answer = await summarize(COMPACTION_SYSTEM_TEXT, userText);
			if (!answer.text.trim()) throw new Error("the model returned nothing");
			return answer;
		};
		const answer = await write().catch((error) => {
			if (signal?.aborted) throw error;
			return write();
		});
		usage = answer.usage;
		notes = mergeNotes(notes, parseNotes(answer.text));
	}
	return { summary: `${compactedHeaderText}\n\n${renderNotes(notes)}`, notes, usage };
}
