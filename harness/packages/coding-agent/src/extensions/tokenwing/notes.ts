import { readdirSync, readFileSync, statSync } from "node:fs";
import { basename, dirname, isAbsolute, join, resolve } from "node:path";
import type { AgentMessage } from "@earendil-works/pi-agent-core";
import { appNote } from "../../core/app-note.ts";
import { findGitPaths } from "../../core/footer-data-provider.ts";
import type { SessionEntry } from "../../core/session-manager.ts";
import { getResourcePathKey } from "../../core/source-info.ts";
import { canonicalizePath, isPathWithin, pathsEqual } from "../../utils/paths.ts";
import { estimateTextTokens } from "./context-fit.ts";

// The notes block wording (approved harness texts, section 4), kept in
// this one place so a wording change is a single edit.
const notesHeader = (mainFolderName: string): string => `Project notes for ${mainFolderName}:`;
// (the full path: a folder above may have a notes file of the same name)
const saveNotesText = (
	path: string,
): string => `${path} in the project folder is for what every later chat in this project should know. You get it at the start of each chat.

Save something there when the user tells you how they want things done in this project, or when you learn something a later chat needs and can't see from the project's files. For example:
- "Use tabs, not spaces."
- "Saved games stay JSON files, because the user wants to edit them by hand."
- "The build fails while the dev server is running. Stop the server first."

Write one short line for each, and tell the user what you saved. When something changes, correct its line.`;
const emptyNotesText = (path: string): string => `${path} is empty now.`;
const folderMovedText = (path: string): string =>
	`The project folder moved or was deleted, so this chat now works in a new folder: ${path}. Files from the old folder may be missing.`;
const filesKeptText =
	"The user went back to an earlier point in this chat but kept the newer files. Read a file again before you change it.";
const notesListLine = (path: string, heading: string | undefined): string => `- ${path} — ${heading ?? "no heading"}`;
const notesTruncationLine = (path: string, headings: readonly { text: string; line: number }[]): string => {
	const list = headings.length > 0 ? headings.map((h) => `${h.text} (line ${h.line})`).join(", ") : "none";
	return (
		`(The rest of ${path} is cut here: notes have a size limit. ` +
		`Its sections: ${list}. Keep this file short - under about 200 lines - ` +
		`by merging or removing old lines rather than adding new ones.)`
	);
};

/** A touched subfolder's notes stay in for this many user messages after its last touch. */
const SUBFOLDER_WINDOW_USER_MESSAGES = 10;
/** A subfolder touched this many times stays in regardless of the window. */
const SUBFOLDER_MIN_TOUCHES = 3;
/** At most this many subfolder notes files are included, most recently touched first. */
const MAX_SUBFOLDERS = 5;
/** Tool names whose file arguments mark a folder as touched. */
const TOUCH_TOOLS = new Set(["read", "edit", "write"]);

/** The notes token budget: `min(4000, max(2500, 5% of the context))`, counted with the estimator. */
export function notesBudgetTokens(contextWindow: number | undefined): number {
	if (contextWindow === undefined || !Number.isFinite(contextWindow) || contextWindow <= 0) return 4000;
	return Math.min(4000, Math.max(2500, Math.floor(contextWindow * 0.05)));
}

export interface NotesFile {
	path: string;
	content: string;
	firstHeading: string | undefined;
	headings: Array<{ text: string; line: number }>;
}

interface Candidate {
	file: NotesFile;
	/** Render order: main chain top-first, then subfolders. */
	displayOrder: number;
}

/** The notes files that apply to a chat right now, the most important first, and the room they have. */
export interface ProjectNotes {
	folderName: string;
	candidates: Candidate[];
	budget: number;
	/** The project's own notes file, where the model saves; undefined for a chat outside an opened folder. */
	saveTo?: { path: string; empty: boolean };
}

const fileCache = new Map<string, { mtimeMs: number; size: number; content: string }>();

/** A notes file's content, re-read when it changes on disk (mid-chat edits show next call). */
function readNotesContent(path: string): string | undefined {
	let stat: ReturnType<typeof statSync>;
	try {
		stat = statSync(path);
	} catch {
		return undefined;
	}
	if (!stat.isFile()) return undefined;
	const cached = fileCache.get(path);
	if (cached && cached.mtimeMs === stat.mtimeMs && cached.size === stat.size) return cached.content;
	let content: string;
	try {
		content = readFileSync(path, "utf8").replace(/^﻿/, "");
	} catch {
		return undefined;
	}
	fileCache.set(path, { mtimeMs: stat.mtimeMs, size: stat.size, content });
	return content;
}

function headingsOf(content: string): NotesFile["headings"] {
	const headings: NotesFile["headings"] = [];
	const lines = content.split(/\r?\n/);
	for (let i = 0; i < lines.length; i++) {
		const m = /^#{1,6}\s+(.+?)\s*#*\s*$/.exec(lines[i]);
		if (m) headings.push({ text: m[1].trim(), line: i + 1 });
	}
	return headings;
}

/**
 * The one notes file a directory contributes: `AGENTS.md` in any casing
 * (the exact name wins a case-only tie), else `CLAUDE.md` in any casing.
 * `AGENTS.override.md` is never a candidate.
 */
function notesNameForDir(dir: string): string | undefined {
	let names: string[];
	try {
		names = readdirSync(dir);
	} catch {
		return undefined;
	}
	const exact = (want: string) => names.find((n) => n === want);
	const folded = (lower: string) => names.filter((n) => n.toLowerCase() === lower).sort()[0];
	return exact("AGENTS.md") ?? folded("agents.md") ?? exact("CLAUDE.md") ?? folded("claude.md");
}

/** The directory's notes file with its text; an empty file contributes nothing yet. */
function notesFileForDir(dir: string): NotesFile | undefined {
	const name = notesNameForDir(dir);
	if (!name) return undefined;
	const path = join(dir, name);
	const content = readNotesContent(path);
	if (content === undefined || content.trim().length === 0) return undefined;
	const headings = headingsOf(content);
	return { path, content, firstHeading: headings[0]?.text, headings };
}

/** Directories from the git top (or the folder itself without git) down to the main folder, inclusive. */
function mainChainDirs(main: string): string[] {
	const top = canonicalizePath(findGitPaths(main)?.repoDir ?? main);
	const dirs: string[] = [];
	let dir = main;
	for (;;) {
		dirs.unshift(dir);
		if (pathsEqual(dir, top)) break;
		const parent = dirname(dir);
		if (parent === dir || !isPathWithin(top, parent)) break;
		dir = parent;
	}
	return dirs;
}

/** One file the model read/edited/wrote, with its touch count and recency. */
export interface TouchedFile {
	/** Canonical absolute path. */
	path: string;
	touches: number;
	/** User-message count at its last touch (1-based). */
	lastTurn: number;
	/** Global touch order of its last touch. */
	lastOrder: number;
}

/**
 * The files the model read/edited/wrote, rebuilt from the shown-path
 * entries: an assistant tool call counts only matched to its result.
 * Relative paths resolve against the session cwd. Shared by the notes
 * subfolder rule and the changed-outside line — one scan.
 */
export function touchedFiles(entries: readonly SessionEntry[], cwd: string): TouchedFile[] {
	const resultIds = new Set<string>();
	for (const entry of entries) {
		if (entry.type === "message" && entry.message.role === "toolResult") {
			const id = (entry.message as { toolCallId?: unknown }).toolCallId;
			if (typeof id === "string") resultIds.add(id);
		}
	}
	const byPath = new Map<string, TouchedFile>();
	let userCount = 0;
	let order = 0;
	for (const entry of entries) {
		if (entry.type !== "message") continue;
		const message = entry.message;
		if (message.role === "user") {
			userCount++;
			continue;
		}
		if (message.role !== "assistant") continue;
		for (const block of message.content) {
			if (block.type !== "toolCall" || !TOUCH_TOOLS.has(block.name) || !resultIds.has(block.id)) continue;
			const args = block.arguments as { path?: unknown } | undefined;
			if (!args || typeof args.path !== "string") continue;
			const path = canonicalizePath(resolve(cwd, args.path));
			const key = getResourcePathKey(path);
			const touch = byPath.get(key) ?? { path, touches: 0, lastTurn: userCount, lastOrder: 0 };
			touch.touches++;
			touch.lastTurn = userCount;
			touch.lastOrder = order++;
			byPath.set(key, touch);
		}
	}
	return [...byPath.values()];
}

/**
 * Folders the model read/edited/wrote in under [main], from the touched
 * files grouped by folder, filtered by the window/count rule.
 */
function touchedSubfolders(entries: readonly SessionEntry[], cwd: string, main: string, currentTurn: number): string[] {
	const byFolder = new Map<string, { folder: string; touches: number; lastTurn: number; lastOrder: number }>();
	for (const file of touchedFiles(entries, cwd)) {
		const folder = canonicalizePath(dirname(file.path));
		if (!isPathWithin(main, folder) || pathsEqual(folder, main)) continue;
		const key = getResourcePathKey(folder);
		const touch = byFolder.get(key) ?? { folder, touches: 0, lastTurn: file.lastTurn, lastOrder: file.lastOrder };
		touch.touches += file.touches;
		touch.lastTurn = Math.max(touch.lastTurn, file.lastTurn);
		touch.lastOrder = Math.max(touch.lastOrder, file.lastOrder);
		byFolder.set(key, touch);
	}
	return [...byFolder.values()]
		.filter((t) => t.touches >= SUBFOLDER_MIN_TOUCHES || currentTurn - t.lastTurn < SUBFOLDER_WINDOW_USER_MESSAGES)
		.sort((a, b) => b.lastOrder - a.lastOrder)
		.slice(0, MAX_SUBFOLDERS)
		.map((t) => t.folder);
}

export interface ProjectNotesOptions {
	/** The chat's main folder from its snapshot; none: a Projects chat's own folder (the cwd), else no notes. */
	mainFolder: string | null | undefined;
	/** The chat's kind from its snapshot; a Chat-kind chat never gets notes, even with a main folder stored. */
	kind: "chat" | "code" | null;
	/** The session cwd, for resolving relative tool paths. */
	cwd: string;
	/** Shown-path entries, for touched subfolders. */
	entries: readonly SessionEntry[];
	contextWindow: number | undefined;
}

/**
 * The notes files that apply to a chat: the main folder's and those above it up to the git top, and those of the
 * subfolders worked in lately. Closest first: the main folder's own, then the subfolders', then the ones above.
 */
export function projectNotes(options: ProjectNotesOptions): ProjectNotes | undefined {
	const { mainFolder, kind, cwd, entries, contextWindow } = options;
	// A Projects chat with no folder of its own picked (a Default chat) has its notes in the folder it works in, that
	// folder only: never the folders above it (the app's data folder may sit inside some git project).
	const ownFolder = !mainFolder && kind === "code";
	const folder = mainFolder || (ownFolder ? cwd : undefined);
	if (kind === "chat" || !folder || !isAbsolute(folder)) return undefined;
	const main = canonicalizePath(folder);

	const chainDirs = ownFolder ? [main] : mainChainDirs(main);
	const candidates: Candidate[] = [];
	const seenKeys = new Set<string>();
	const addCandidate = (file: NotesFile): Candidate | undefined => {
		const key = getResourcePathKey(file.path);
		if (seenKeys.has(key)) return undefined;
		seenKeys.add(key);
		const candidate: Candidate = { file, displayOrder: candidates.length };
		candidates.push(candidate);
		return candidate;
	};
	const chainCandidates: Candidate[] = [];
	for (const dir of chainDirs) {
		const file = notesFileForDir(dir);
		if (file) {
			const candidate = addCandidate(file);
			if (candidate) chainCandidates.push(candidate);
		}
	}
	let currentTurn = 0;
	for (const entry of entries) {
		if (entry.type === "message" && entry.message.role === "user") currentTurn++;
	}
	const subCandidates: Candidate[] = [];
	for (const folder of touchedSubfolders(entries, cwd, main, currentTurn)) {
		const file = notesFileForDir(folder);
		if (file) {
			const candidate = addCandidate(file);
			if (candidate) subCandidates.push(candidate);
		}
	}
	// (a Default chat's folder is its own: no later chat reads its notes, so nothing is to be saved there)
	if (candidates.length === 0 && ownFolder) return undefined;

	const mainDir = chainDirs.at(-1)!;
	const mainCandidate = chainCandidates.find((c) => pathsEqual(dirname(c.file.path), mainDir));
	const ancestors = chainCandidates.filter((c) => c !== mainCandidate).reverse();
	const priority: Candidate[] = [...(mainCandidate ? [mainCandidate] : []), ...subCandidates, ...ancestors];

	return {
		folderName: basename(main),
		candidates: priority,
		budget: notesBudgetTokens(contextWindow),
		...(ownFolder
			? {}
			: { saveTo: { path: join(main, notesNameForDir(main) ?? "AGENTS.md"), empty: !mainCandidate } }),
	};
}

/**
 * The texts of [candidates] (the first ones first) that fit in [budget] tokens once [render]ed together; a file that
 * does not fit whole is cut, with its headings named.
 */
export function fitNotesFiles(
	candidates: readonly Candidate[],
	budget: number,
	render: (chosen: ReadonlyMap<string, string>) => string,
): Map<string, string> {
	const chosen = new Map<string, string>();
	const fits = (): boolean => estimateTextTokens(render(chosen)) <= budget;
	const bodyOf = (content: string): string => (content.endsWith("\n") ? content.slice(0, -1) : content);

	for (const candidate of candidates) {
		chosen.set(candidate.file.path, bodyOf(candidate.file.content));
		if (fits()) continue;
		chosen.delete(candidate.file.path);

		// Truncated-with-headings, sized to what is left. The headings
		// list itself is shortened first if it alone busts the budget.
		let headingCount = candidate.file.headings.length;
		const sectionFor = (prefix: string, count: number): string =>
			`## ${candidate.file.path}\n${prefix}${prefix ? "\n" : ""}${notesTruncationLine(candidate.file.path, candidate.file.headings.slice(0, count))}`;
		while (headingCount > 0) {
			chosen.set(candidate.file.path, sectionFor("", headingCount).slice(candidate.file.path.length + 4));
			if (fits()) break;
			chosen.delete(candidate.file.path);
			headingCount--;
		}
		if (!chosen.has(candidate.file.path)) {
			chosen.set(candidate.file.path, sectionFor("", 0).slice(candidate.file.path.length + 4));
			if (!fits()) {
				chosen.delete(candidate.file.path);
				continue;
			}
		}
		// Longest kept prefix (in characters) that still fits.
		const full = candidate.file.content;
		let lo = 0;
		let hi = full.length;
		while (lo < hi) {
			const mid = (lo + hi + 1) >> 1;
			chosen.set(
				candidate.file.path,
				sectionFor(full.slice(0, mid), headingCount).slice(candidate.file.path.length + 4),
			);
			if (fits()) lo = mid;
			else hi = mid - 1;
		}
		let prefix = full.slice(0, lo);
		const cut = prefix.lastIndexOf("\n");
		if (cut > prefix.length / 4) prefix = prefix.slice(0, cut);
		chosen.set(candidate.file.path, sectionFor(prefix, headingCount).slice(candidate.file.path.length + 4));
		if (!fits()) chosen.delete(candidate.file.path);
	}

	return chosen;
}

/** The opening's project notes: what to save in them, the files' list, then their texts. */
export function projectNotesText({ folderName, candidates, budget, saveTo }: ProjectNotes): string | undefined {
	const render = (chosen: ReadonlyMap<string, string>): string => {
		const included = candidates
			.filter((c) => chosen.has(c.file.path))
			.sort((a, b) => a.displayOrder - b.displayOrder);
		const list = included.map((c) => notesListLine(c.file.path, c.file.firstHeading)).join("\n");
		const sections = included.map((c) => `## ${c.file.path}\n${chosen.get(c.file.path)!}`);
		if (!saveTo) return [`${notesHeader(folderName)}\n${list}`, ...sections].join("\n\n");
		return [
			notesHeader(folderName),
			saveNotesText(saveTo.path),
			...(saveTo.empty ? [emptyNotesText(saveTo.path)] : []),
			...(list ? [list] : []),
			...sections,
		].join("\n\n");
	};
	const chosen = fitNotesFiles(candidates, budget, render);
	return chosen.size > 0 || saveTo ? render(chosen) : undefined;
}

/** The custom entry of a rewind that left the files as they were. */
export const filesKeptEntryType = "runmyai-files-kept";
/** The custom message type of [insertUserNews]' lines; they are built per call and never saved as messages. */
export const userNewsType = "runmyai-user-news";

/** What a custom entry the app left says of something the user did; undefined for every other entry. */
function userNewsOf(entry: SessionEntry): string | undefined {
	if (entry.type !== "custom") return undefined;
	if (entry.customType === filesKeptEntryType) return filesKeptText;
	if (entry.customType !== "runmyai-folder-moved") return undefined;
	const path = (entry.data as { path?: unknown } | undefined)?.path;
	return typeof path === "string" && isAbsolute(path) ? folderMovedText(path) : undefined;
}

/**
 * [messages] with one line for what the user did between two messages (the chat's folder moved, a rewind that kept
 * the files): right before the user's next message, the same on every later call, so what the engine has read
 * stays valid.
 */
export function insertUserNews(messages: readonly AgentMessage[], entries: readonly SessionEntry[]): AgentMessage[] {
	const out = [...messages];
	// (of the same kind, the last one counts)
	let news = new Map<string, string>();
	for (const entry of entries) {
		const text = userNewsOf(entry);
		if (text) news.set((entry as { customType: string }).customType, text);
		if (news.size === 0 || entry.type !== "message" || entry.message.role !== "user") continue;
		const { timestamp } = entry.message;
		const at = out.findIndex((m) => m.role === "user" && m.timestamp === timestamp);
		if (at >= 0) {
			const content = appNote([...news.values()].join(" "));
			out.splice(at, 0, { role: "custom", customType: userNewsType, content, display: false, timestamp });
		}
		news = new Map();
	}
	return out;
}
