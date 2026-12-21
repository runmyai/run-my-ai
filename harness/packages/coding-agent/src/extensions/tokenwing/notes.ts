import { readdirSync, readFileSync, statSync } from "node:fs";
import { basename, dirname, isAbsolute, join, resolve } from "node:path";
import type { AgentMessage } from "@earendil-works/pi-agent-core";
import type { SystemMessage } from "@earendil-works/pi-ai";
import { findGitPaths } from "../../core/footer-data-provider.ts";
import type { SessionEntry } from "../../core/session-manager.ts";
import { getResourcePathKey } from "../../core/source-info.ts";
import { canonicalizePath, isPathWithin, pathsEqual } from "../../utils/paths.ts";
import { CONTEXT_FIT_MESSAGE_OVERHEAD, estimateTextTokens } from "./context-fit.ts";

// The notes block wording (approved harness texts, section 4), kept in
// this one place so a wording change is a single edit.
const notesHeader = (mainFolderName: string): string => `Project notes for ${mainFolderName}:`;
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

/** The notes token budget: `min(4000, max(2500, 5% of the context))`, counted with the fit's estimator. */
export function notesBudgetTokens(contextWindow: number | undefined): number {
	if (contextWindow === undefined || !Number.isFinite(contextWindow) || contextWindow <= 0) return 4000;
	return Math.min(4000, Math.max(2500, Math.floor(contextWindow * 0.05)));
}

/**
 * What the fit must hold back for the notes assembled for this same
 * call: their estimated size plus a margin, or zero when there are no
 * notes (a project chat with no notes file fits exactly as before).
 * The margin is 10% of the estimate plus one message overhead: the fit
 * counts history with the engine's `/tokenize` when reachable while the
 * notes are sized with the estimator, and 10% covers that divergence
 * for typical text (the estimator is conservative at 3.6 chars/token
 * for narrow text); the overhead covers the system message's own
 * framing.
 */
export function notesReserveTokens(options: ProjectNotesOptions): number {
	const text = assembleProjectNotesText(options);
	if (!text) return 0;
	const estimate = estimateTextTokens(text);
	return estimate + Math.ceil(estimate * 0.1) + CONTEXT_FIT_MESSAGE_OVERHEAD;
}

interface NotesFile {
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
 * `AGENTS.override.md` is never a candidate. An empty file contributes
 * nothing yet.
 */
function notesFileForDir(dir: string): NotesFile | undefined {
	let names: string[];
	try {
		names = readdirSync(dir);
	} catch {
		return undefined;
	}
	const exact = (want: string) => names.find((n) => n === want);
	const folded = (lower: string) => names.filter((n) => n.toLowerCase() === lower).sort()[0];
	const name = exact("AGENTS.md") ?? folded("agents.md") ?? exact("CLAUDE.md") ?? folded("claude.md");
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
 * The notes block for one model call, or undefined when the chat is
 * Chat-kind, has no main folder, or has no notes file with content. Rebuilt from disk and the
 * entries on every call: the main-folder chain (git top to the folder)
 * is always in; touched subfolders follow the window/count rule.
 * Allocation is closest-first within the notes budget; a file that does
 * not fit whole is truncated with its headings, never dropped silently
 * while budget remains.
 */
export function assembleProjectNotesText(options: ProjectNotesOptions): string | undefined {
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
	if (candidates.length === 0) return undefined;

	const mainDir = chainDirs.at(-1)!;
	const mainCandidate = chainCandidates.find((c) => pathsEqual(dirname(c.file.path), mainDir));
	const ancestors = chainCandidates.filter((c) => c !== mainCandidate).reverse();
	const priority: Candidate[] = [...(mainCandidate ? [mainCandidate] : []), ...subCandidates, ...ancestors];

	const budget = notesBudgetTokens(contextWindow);
	const chosen = new Map<string, string>();
	const render = (): string => {
		const included = candidates
			.filter((c) => chosen.has(c.file.path))
			.sort((a, b) => a.displayOrder - b.displayOrder);
		const parts = [
			notesHeader(basename(main)),
			...included.map((c) => notesListLine(c.file.path, c.file.firstHeading)),
		];
		const sections = included.map((c) => `## ${c.file.path}\n${chosen.get(c.file.path)!}`);
		return [...parts, "", sections.join("\n\n")].join("\n");
	};
	const fits = (): boolean => estimateTextTokens(render()) <= budget;
	const bodyOf = (content: string): string => (content.endsWith("\n") ? content.slice(0, -1) : content);

	for (const candidate of priority) {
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

	if (chosen.size === 0) return undefined;
	const text = render();
	return estimateTextTokens(text) <= budget ? text : undefined;
}

/**
 * The folder-moved line for the next model call, or null. The app appends a
 * `runmyai-folder-moved` custom entry {path} just before the prompt that follows picking a new
 * main folder for a chat whose old one was moved or deleted; it folds into that call (and its
 * tool-loop calls) only — once a second user message stands after the entry, the line has been
 * told and is never repeated. (At the first call the current user message already stands after
 * the entry: the prompt is persisted before the call runs.)
 */
export function folderMovedNoticeText(entries: readonly SessionEntry[]): string | null {
	let movedAt = -1;
	let movedPath: string | null = null;
	let usersAfter = 0;
	for (let i = 0; i < entries.length; i++) {
		const entry = entries[i]!;
		if (entry.type === "message" && entry.message.role === "user") {
			if (movedAt >= 0) usersAfter++;
		} else if (entry.type === "custom" && entry.customType === "runmyai-folder-moved") {
			const path = (entry.data as { path?: unknown } | undefined)?.path;
			if (typeof path === "string" && isAbsolute(path)) {
				movedAt = i;
				movedPath = path;
				usersAfter = 0;
			}
		}
	}
	if (movedPath === null || usersAfter > 1) return null;
	return `The project folder moved or was deleted, so this chat now works in a new folder: ${movedPath}. Files from the old folder may be missing.`;
}

/** The notes as one system message right after the existing system messages (or first when there are none). */
export function insertProjectNotes(messages: readonly AgentMessage[], text: string): AgentMessage[] {
	let at = 0;
	while (at < messages.length && messages[at].role === "system") at++;
	const note: SystemMessage = { role: "system", content: text, timestamp: Date.now() };
	return [...messages.slice(0, at), note, ...messages.slice(at)];
}
