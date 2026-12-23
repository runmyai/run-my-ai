import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import type { AgentMessage } from "@earendil-works/pi-agent-core";
import { getCurrentSystemMessage, type SystemMessage } from "@earendil-works/pi-ai";
import { getAgentDir } from "../../config.ts";
import { appNote } from "../../core/app-note.ts";
import type { SessionEntry } from "../../core/session-manager.ts";
import { estimateTextTokens } from "./context-fit.ts";
import { type MenuItem, menuBudgetTokens } from "./menu.ts";
import { fitNotesFiles, type ProjectNotes, projectNotesText } from "./notes.ts";

/**
 * The parts of the opening that can change: the installed skills, the user's own instructions and the project notes.
 * The engine keeps what it has read only up to the first word that changed, so the opening stays as it was at the
 * chat's start (or at its last compaction), and a change since then is told once at the end of the chat, as an app
 * note.
 */

/** The custom entry behind the opening: its start, then one entry per change. */
export const openingEntryType = "runmyai-opening";
/** The custom message type of a change; it is built per call and never saved as a message. */
export const openingChangeType = "runmyai-opening-change";

const skillsHeading =
	"Your installed skills. To use one, call ability with its name first, then follow its instructions:";
const abilitiesHeading = "Your installed abilities (run them with the ability tool):";
const namesOnlyLine = (names: string): string =>
	`- More, by name only: ${names}. Call ability with a name to see what it does.`;
const namesCutText = (count: number): string =>
	`and ${count} more (call ability with name "find" and args {"query": "a few words"} to look for one)`;
const newSkillsText = (list: string): string => `New skills were installed:\n${list}`;
const goneSkillsText = (names: string): string => `These skills are no longer installed: ${names}.`;
const newNotesText = (path: string, body: string): string => `Project notes in ${path}:\n${body}`;
const changedNotesText = (path: string, body: string): string =>
	`The project notes in ${path} changed. They now say:\n${body}`;
const goneNotesText = (path: string): string => `The project notes in ${path} were removed.`;
const instructionsText = (text: string): string =>
	`These are the user's instructions. Make sure to follow them, unless the user's new messages or the project notes say otherwise:\n${text}`;
const changedInstructionsText = (text: string): string => `The user updated their instructions. They now say:\n${text}`;

/** The most of the user's own instructions a chat gets (the app's box takes no more). */
const instructionsMaxChars = 8000;

/** What the user wrote in Settings for every chat, read from the app's data folder; undefined when there is nothing. */
export function userInstructions(path = join(dirname(dirname(getAgentDir())), "instructions.md")): string | undefined {
	try {
		return readFileSync(path, "utf-8").trim().slice(0, instructionsMaxChars) || undefined;
	} catch {
		return undefined;
	}
}

/**
 * The last words of each piece of the part every chat begins with, before the project notes and the folder: the tools
 * and rules, then the skills list, then the user's own instructions. The engine saves what it has read up to each of
 * them once, and a new chat goes on from the longest one that still fits.
 */
export function sharedOpeningEnds(systemText: string): string[] {
	const ends: string[] = [];
	for (const tags of [["</docs>", "</rules>"], ["</skills>"], ["</user_instructions>"]]) {
		const tag = tags.find((t) => systemText.includes(`\n${t}`));
		if (!tag) continue;
		const end = systemText.indexOf(`\n${tag}`) + 1 + tag.length;
		ends.push(systemText.slice(Math.max(0, end - 120), end));
	}
	return ends;
}

/** What the model has been told so far: a print of each skill line, each notes file and the user's instructions. */
interface Told {
	items: Record<string, string>;
	files: Record<string, string>;
	instructions?: string;
}

/** The first entry (no `at`) holds the opening's texts, a later one a change and the message it was told with. */
interface OpeningRecord {
	told: Told;
	skills?: string;
	instructions?: string;
	notes?: string;
	at?: { role: string; timestamp: number };
	text?: string;
}

const print = (text: string): string => createHash("sha256").update(text).digest("hex").slice(0, 12);

/** [items] one per line, inside [budget] tokens: with shorter descriptions when they do not fit, then names only. */
function fitLines(items: readonly MenuItem[], budget: number): string {
	const tokens = (lines: readonly string[]) => estimateTextTokens(lines.join("\n"));
	for (const lines of [items.map((i) => i.line), items.map((i) => i.shortLine)]) {
		if (tokens(lines) <= budget) return lines.join("\n");
	}
	const names = items.map((i) => i.name);
	let shown = names.length;
	let nameLine = namesOnlyLine(names.join(", "));
	while (shown > 0 && tokens([nameLine]) > budget) {
		shown = Math.floor(shown * 0.9);
		nameLine = namesOnlyLine(`${names.slice(0, shown).join(", ")}, ${namesCutText(names.length - shown)}`);
	}
	if (shown < names.length) return nameLine;
	// As many descriptions as there is room for beside the names of the others.
	const lines: string[] = [];
	for (let i = 0; i < items.length; i++) {
		const next = [...lines, items[i]!.shortLine];
		if (tokens([...next, namesOnlyLine(names.slice(i + 1).join(", "))]) > budget) break;
		lines.push(items[i]!.shortLine);
	}
	return [...lines, namesOnlyLine(names.slice(lines.length).join(", "))].join("\n");
}

/** The installed skills (and abilities) as the opening lists them; undefined when nothing is installed. */
export function installedText(items: readonly MenuItem[], contextWindow: number | undefined): string | undefined {
	const budget = menuBudgetTokens(contextWindow);
	const skills = items.filter((i) => i.kind === "skill");
	const abilities = items.filter((i) => i.kind !== "skill");
	const share = skills.length > 0 && abilities.length > 0 ? Math.floor(budget / 2) : budget;
	const block = (heading: string, list: readonly MenuItem[]): string[] =>
		list.length > 0 ? [`${heading}\n${fitLines(list, share - estimateTextTokens(heading))}`] : [];
	const text = [...block(skillsHeading, skills), ...block(abilitiesHeading, abilities)].join("\n\n");
	return text || undefined;
}

export interface OpeningInput {
	messages: readonly AgentMessage[];
	/** The chat's entries on the shown path, in order. */
	branch: readonly SessionEntry[];
	items: readonly MenuItem[];
	/** The user's own instructions for every chat. */
	instructions?: string;
	/** The notes files that apply right now; undefined for a chat without project notes. */
	notes: ProjectNotes | undefined;
	/** Whether a notes file told earlier is still there. */
	exists: (path: string) => boolean;
	/** Notes files the model itself read or wrote after branch entry [index]: their change is no news. */
	touchedSince: (index: number) => ReadonlySet<string>;
	/** Skill names another line of this call already reports. */
	reported?: readonly string[];
	contextWindow: number | undefined;
	/** Saves a record in the chat file. */
	save: (record: OpeningRecord) => void;
}

/** What changed since [told], as one text (empty: nothing to tell), and the new state. */
function changesSince(told: Told, input: OpeningInput, recordIndex: number): { told: Told; text: string } {
	const items: Record<string, string> = Object.fromEntries(input.items.map((i) => [i.name, print(i.line)]));
	const parts: string[] = [];
	const added = input.items.filter((i) => told.items[i.name] !== items[i.name]);
	if (added.length > 0) parts.push(newSkillsText(fitLines(added, menuBudgetTokens(input.contextWindow))));
	const gone = Object.keys(told.items).filter((name) => !(name in items) && !input.reported?.includes(name));
	if (gone.length > 0) parts.push(goneSkillsText(gone.join(", ")));

	// (emptied: an open chat keeps what it was told, the next one starts without)
	const instructions = input.instructions ? print(input.instructions) : told.instructions;
	if (input.instructions && instructions !== told.instructions)
		parts.push(changedInstructionsText(input.instructions));

	const files = { ...told.files };
	const touched = input.touchedSince(recordIndex);
	if (input.notes) {
		const news = input.notes.candidates.filter(({ file }) => told.files[file.path] !== print(file.content));
		for (const { file } of news) files[file.path] = print(file.content);
		const toTell = news.filter(({ file }) => !touched.has(file.path));
		const textOf = (path: string, body: string): string =>
			told.files[path] === undefined ? newNotesText(path, body) : changedNotesText(path, body);
		const render = (chosen: ReadonlyMap<string, string>): string =>
			[...chosen].map(([path, body]) => textOf(path, body)).join("\n\n");
		const chosen = fitNotesFiles(toTell, input.notes.budget, render);
		if (chosen.size > 0) parts.push(render(chosen));
	}
	for (const path of Object.keys(told.files)) {
		if (input.exists(path)) continue;
		delete files[path];
		if (!touched.has(path)) parts.push(goneNotesText(path));
	}
	return { told: { items, files, instructions }, text: parts.join("\n\n") };
}

const sameTold = (a: Told, b: Told): boolean =>
	a.instructions === b.instructions &&
	[
		[a.items, b.items],
		[a.files, b.files],
	].every(([x, y]) => {
		const keys = Object.keys(x!);
		return keys.length === Object.keys(y!).length && keys.every((k) => x![k] === y![k]);
	});

/** [messages] with the opening's own parts in it, in their order, and each change where it was told. */
export function withOpening(input: OpeningInput): AgentMessage[] {
	// The records since the last compaction: the chat is read anew after one, so the opening starts anew too.
	const records: Array<{ record: OpeningRecord; index: number }> = [];
	for (let i = input.branch.length - 1; i >= 0; i--) {
		const entry = input.branch[i]!;
		if (entry.type === "compaction") break;
		if (entry.type !== "custom" || entry.customType !== openingEntryType) continue;
		records.unshift({ record: entry.data as OpeningRecord, index: i });
	}
	// (a chat gone back to a message after its first record starts anew as well)
	while (records.length > 0 && records[0]!.record.at) records.shift();

	const last = records.at(-1);
	if (!last) {
		const told: Told = {
			items: Object.fromEntries(input.items.map((i) => [i.name, print(i.line)])),
			files: Object.fromEntries((input.notes?.candidates ?? []).map(({ file }) => [file.path, print(file.content)])),
			instructions: input.instructions && print(input.instructions),
		};
		const start: OpeningRecord = {
			told,
			skills: installedText(input.items, input.contextWindow),
			instructions: input.instructions && instructionsText(input.instructions),
			notes: input.notes && projectNotesText(input.notes),
		};
		input.save(start);
		records.push({ record: start, index: input.branch.length });
	} else {
		const change = changesSince(last.record.told, input, last.index);
		const lastMessage = input.messages.at(-1);
		// (a paused reply that goes on must stay the last message: the news waits for the next call)
		if (lastMessage && lastMessage.role !== "assistant" && !sameTold(change.told, last.record.told)) {
			const record: OpeningRecord = {
				told: change.told,
				at: { role: lastMessage.role, timestamp: lastMessage.timestamp },
				...(change.text ? { text: change.text } : {}),
			};
			input.save(record);
			records.push({ record, index: input.branch.length });
		}
	}

	const { skills, instructions, notes } = records[0]!.record;
	const current = getCurrentSystemMessage(input.messages);
	const { cwd, ...before } = current?.sections ?? {};
	const sections: Record<string, string | null> = {
		...before,
		...(skills ? { skills: `<skills>\n${skills}\n</skills>` } : {}),
		...(instructions ? { user_instructions: `<user_instructions>\n${instructions}\n</user_instructions>` } : {}),
		...(notes ? { project_notes: `<project_notes>\n${notes}\n</project_notes>` } : {}),
		...(cwd ? { cwd } : {}),
	};
	const head: SystemMessage = { ...(current ?? { role: "system", content: "", timestamp: 0 }), sections };
	const out: AgentMessage[] = current || Object.keys(sections).length > 0 ? [head] : [];
	out.push(...input.messages.filter((m) => m.role !== "system"));
	for (const { record } of records.slice(1)) {
		const { at, text } = record;
		if (!at || !text) continue;
		const index = out.findLastIndex((m) => m.role === at.role && m.timestamp === at.timestamp);
		if (index < 0) continue;
		// (before the user's own message, so that what the user asks is read last)
		out.splice(at.role === "user" ? index : index + 1, 0, {
			role: "custom",
			customType: openingChangeType,
			content: appNote(text),
			display: false,
			timestamp: at.timestamp,
		});
	}
	return out;
}
