import { mkdirSync, mkdtempSync, realpathSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import type { AgentMessage } from "@earendil-works/pi-agent-core";
import { afterEach, beforeEach, describe, expect, it } from "vitest";
import type { SessionEntry } from "../src/core/session-manager.ts";
import { applyContextFit, countMessageTokens, estimateTextTokens } from "../src/extensions/tokenwing/context-fit.ts";
import {
	assembleProjectNotesText,
	folderMovedNoticeText,
	insertProjectNotes,
	notesBudgetTokens,
	notesReserveTokens,
} from "../src/extensions/tokenwing/notes.ts";

const BIG_CTX = 200_000;

function messageEntry(id: string, message: unknown): unknown {
	return { id, type: "message", message, timestamp: "2026-01-01T00:00:00.000Z" };
}

function userMsg(id: string): unknown {
	return messageEntry(id, { role: "user", content: "hello", timestamp: 0 });
}

function readTouch(id: string, callId: string, path: string): unknown[] {
	return [
		messageEntry(id, {
			role: "assistant",
			content: [{ type: "toolCall", id: callId, name: "read", arguments: { path } }],
			api: "openai-completions",
			provider: "tokenwing",
			model: "flint-40b",
			usage: {
				input: 0,
				output: 0,
				cacheRead: 0,
				cacheWrite: 0,
				totalTokens: 0,
				cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
			},
			stopReason: "toolUse",
			timestamp: 0,
		}),
		messageEntry(`${id}-result`, {
			role: "toolResult",
			toolCallId: callId,
			toolName: "read",
			content: [{ type: "text", text: "ok" }],
			isError: false,
			timestamp: 0,
		}),
	];
}

function asEntries(list: readonly unknown[]): SessionEntry[] {
	return list as unknown as SessionEntry[];
}

function gitInit(dir: string): void {
	mkdirSync(join(dir, ".git"), { recursive: true });
	writeFileSync(join(dir, ".git", "HEAD"), "ref: refs/heads/main\n");
}

function assemble(
	mainFolder: string | null | undefined,
	entries: readonly SessionEntry[],
	cwd: string,
	contextWindow = BIG_CTX,
	kind: "chat" | "code" | null = "code",
) {
	return assembleProjectNotesText({ mainFolder, kind, cwd, entries, contextWindow });
}

describe("project notes assembly", () => {
	let root: string;

	beforeEach(() => {
		root = realpathSync(mkdtempSync(join(tmpdir(), "pi-notes-")));
	});
	afterEach(() => rmSync(root, { recursive: true, force: true }));

	it("includes the main chain from the git top down, and never above it or the global file", () => {
		const repo = join(root, "repo");
		const main = join(repo, "proj", "deep");
		mkdirSync(main, { recursive: true });
		gitInit(repo);
		writeFileSync(join(root, "AGENTS.md"), "# Above\nabove-marker\n");
		writeFileSync(join(repo, "AGENTS.md"), "# Root\nroot-marker\n");
		writeFileSync(join(repo, "proj", "AGENTS.md"), "# Mid\nmid-marker\n");
		writeFileSync(join(main, "AGENTS.md"), "# Deep\ndeep-marker\n");

		const text = assemble(main, [], main);
		expect(text).toBeDefined();
		expect(text).toContain("Project notes for deep:");
		expect(text).toContain("root-marker");
		expect(text).toContain("mid-marker");
		expect(text).toContain("deep-marker");
		expect(text).not.toContain("above-marker");
		// Higher folders first, closest last.
		expect(text!.indexOf("root-marker")).toBeLessThan(text!.indexOf("deep-marker"));
	});

	it("uses only the opened folder when there is no git repo", () => {
		const main = join(root, "plain");
		mkdirSync(main, { recursive: true });
		writeFileSync(join(root, "AGENTS.md"), "above-marker\n");
		writeFileSync(join(main, "AGENTS.md"), "main-marker\n");

		const text = assemble(main, [], main);
		expect(text).toContain("main-marker");
		expect(text).not.toContain("above-marker");
	});

	it("falls back to CLAUDE.md, exact AGENTS.md wins a case tie, and the override file never loads", () => {
		const main = join(root, "proj");
		mkdirSync(main, { recursive: true });
		writeFileSync(join(main, "CLAUDE.md"), "claude-marker\n");
		expect(assemble(main, [], main)).toContain("claude-marker");

		writeFileSync(join(main, "AGENTS.md"), "exact-agents-marker\n");
		writeFileSync(join(main, "agents.md"), "lower-agents-marker\n");
		writeFileSync(join(main, "AGENTS.override.md"), "override-marker\n");
		const text = assemble(main, [], main);
		expect(text).toContain("exact-agents-marker");
		expect(text).not.toContain("lower-agents-marker");
		expect(text).not.toContain("override-marker");
		expect(text).not.toContain("claude-marker");
	});

	it("never loads AGENTS.override.md on its own", () => {
		const main = join(root, "proj");
		mkdirSync(main, { recursive: true });
		writeFileSync(join(main, "AGENTS.override.md"), "override-marker\n");
		expect(assemble(main, [], main)).toBeUndefined();
	});

	it("reads a symlinked notes file only once", () => {
		const repo = join(root, "repo");
		const sub = join(repo, "sub");
		mkdirSync(sub, { recursive: true });
		gitInit(repo);
		writeFileSync(join(repo, "AGENTS.md"), "shared-marker\n");
		symlinkSync(join(repo, "AGENTS.md"), join(sub, "AGENTS.md"));

		const entries = asEntries([userMsg("u1"), ...readTouch("a1", "c1", "sub/file.txt")]);
		const text = assemble(repo, entries, repo);
		expect(text).toBeDefined();
		expect(text!.split("shared-marker")).toHaveLength(2);
	});

	it("a Default chat (Projects, no folder picked) has the notes of its own folder only, never a folder above it", () => {
		writeFileSync(join(root, "AGENTS.md"), "above-marker\n");
		const cwd = join(root, "Default", "chat1", "files");
		mkdirSync(cwd, { recursive: true });
		writeFileSync(join(cwd, "AGENTS.md"), "own-folder-marker\n");
		const text = assemble(null, [], cwd);
		expect(text).toContain("own-folder-marker");
		expect(text).not.toContain("above-marker");
		// Without a known kind there are no notes.
		expect(assemble(undefined, [], cwd, BIG_CTX, null)).toBeUndefined();
	});

	it("has no notes for a Chat-kind chat, even with a main folder stored", () => {
		const main = join(root, "proj");
		mkdirSync(main, { recursive: true });
		writeFileSync(join(main, "AGENTS.md"), "marker\n");
		expect(assemble(main, [], main, BIG_CTX, "chat")).toBeUndefined();
		expect(
			notesReserveTokens({ mainFolder: main, kind: "chat", cwd: main, entries: [], contextWindow: BIG_CTX }),
		).toBe(0);
	});

	it("treats an empty notes file as no notes", () => {
		const main = join(root, "proj");
		mkdirSync(main, { recursive: true });
		writeFileSync(join(main, "AGENTS.md"), "  \n\n");
		expect(assemble(main, [], main)).toBeUndefined();
	});

	it("picks up a mid-chat edit on the next assembly", () => {
		const main = join(root, "proj");
		mkdirSync(main, { recursive: true });
		writeFileSync(join(main, "AGENTS.md"), "version-one\n");
		expect(assemble(main, [], main)).toContain("version-one");
		writeFileSync(join(main, "AGENTS.md"), "version-two-longer\n");
		const text = assemble(main, [], main);
		expect(text).toContain("version-two-longer");
		expect(text).not.toContain("version-one");
	});

	it("includes a touched subfolder's notes for 10 user messages, then drops them", () => {
		const main = join(root, "proj");
		const sub = join(main, "sub");
		mkdirSync(sub, { recursive: true });
		writeFileSync(join(sub, "AGENTS.md"), "sub-marker\n");
		writeFileSync(join(sub, "file.txt"), "x\n");

		const entries: unknown[] = [userMsg("u1"), ...readTouch("a1", "c1", "sub/file.txt")];
		expect(assemble(main, asEntries(entries), main)).toContain("sub-marker");

		for (let n = 2; n <= 10; n++) entries.push(userMsg(`u${n}`));
		expect(assemble(main, asEntries(entries), main)).toContain("sub-marker");

		entries.push(userMsg("u11"));
		expect(assemble(main, asEntries(entries), main)).toBeUndefined();
	});

	it("keeps a subfolder touched 3+ times past the 10-message window, at most 5 subfolders", () => {
		const main = join(root, "proj");
		mkdirSync(main, { recursive: true });
		const subs: string[] = [];
		for (let i = 0; i < 6; i++) {
			const sub = join(main, `sub${i}`);
			mkdirSync(sub, { recursive: true });
			writeFileSync(join(sub, "AGENTS.md"), `sub${i}-marker\n`);
			subs.push(`sub${i}`);
		}
		const entries: unknown[] = [userMsg("u1")];
		for (let i = 0; i < 3; i++) entries.push(...readTouch(`a${i}`, `c${i}`, "sub0/file.txt"));
		for (let i = 1; i < 6; i++) entries.push(...readTouch(`a1-${i}`, `c1-${i}`, `${subs[i]}/file.txt`));
		for (let n = 2; n <= 15; n++) entries.push(userMsg(`u${n}`));

		const text = assemble(main, asEntries(entries), main);
		expect(text).toBeDefined();
		// sub0 kept by the 3+ rule; the others were touched once and are past the window.
		expect(text).toContain("sub0-marker");
		expect(text).not.toContain("sub1-marker");
	});

	it("keeps at most the 5 most recently touched subfolders", () => {
		const main = join(root, "proj");
		mkdirSync(main, { recursive: true });
		for (let i = 0; i < 6; i++) {
			const sub = join(main, `sub${i}`);
			mkdirSync(sub, { recursive: true });
			writeFileSync(join(sub, "AGENTS.md"), `sub${i}-marker\n`);
		}
		const entries: unknown[] = [userMsg("u1")];
		for (let i = 0; i < 6; i++) entries.push(...readTouch(`a${i}`, `c${i}`, `sub${i}/file.txt`));

		const text = assemble(main, asEntries(entries), main);
		expect(text).toBeDefined();
		expect(text).not.toContain("sub0-marker");
		expect(text).toContain("sub5-marker");
	});

	it("only counts touches matched to a tool result", () => {
		const main = join(root, "proj");
		const sub = join(main, "sub");
		mkdirSync(sub, { recursive: true });
		writeFileSync(join(sub, "AGENTS.md"), "sub-marker\n");

		const callOnly = messageEntry("a1", {
			role: "assistant",
			content: [{ type: "toolCall", id: "c1", name: "read", arguments: { path: "sub/file.txt" } }],
			api: "openai-completions",
			provider: "tokenwing",
			model: "flint-40b",
			usage: {
				input: 0,
				output: 0,
				cacheRead: 0,
				cacheWrite: 0,
				totalTokens: 0,
				cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
			},
			stopReason: "toolUse",
			timestamp: 0,
		});
		expect(assemble(main, asEntries([userMsg("u1"), callOnly]), main)).toBeUndefined();
	});

	it("truncates an over-budget file with its headings and the shorten line, inside the budget", () => {
		const main = join(root, "proj");
		mkdirSync(main, { recursive: true });
		const lines: string[] = ["# Big notes"];
		for (let i = 1; i <= 1200; i++) {
			if (i % 100 === 0) lines.push(`## Section ${i / 100}`);
			lines.push(`line ${i} content here`);
		}
		const file = join(main, "AGENTS.md");
		writeFileSync(file, `${lines.join("\n")}\n`);

		const budget = notesBudgetTokens(10_000);
		expect(budget).toBe(2500);
		const text = assemble(main, [], main, 10_000);
		expect(text).toBeDefined();
		expect(estimateTextTokens(text!)).toBeLessThanOrEqual(budget);
		expect(text).toContain(`(The rest of ${file} is cut here: notes have a size limit. Its sections:`);
		expect(text).not.toContain(", ...");
		expect(text).toContain(
			"Keep this file short - under about 200 lines - by merging or removing old lines rather than adding new ones.)",
		);
		// The headings list covers headings past the kept first part.
		expect(text).toContain("Section 12 (line ");
		expect(text).not.toContain("line 1200 content here");
	});

	it("allocates closest-first: the main folder's file is whole while a parent's is cut", () => {
		const repo = join(root, "repo");
		const main = join(repo, "proj");
		mkdirSync(main, { recursive: true });
		gitInit(repo);
		const filler = (tag: string) => `${tag}-start\n${"word ".repeat(1400)}${tag}-end\n`;
		writeFileSync(join(repo, "AGENTS.md"), filler("root"));
		writeFileSync(join(main, "AGENTS.md"), filler("main"));

		const text = assemble(main, [], main, 10_000);
		expect(text).toBeDefined();
		expect(estimateTextTokens(text!)).toBeLessThanOrEqual(notesBudgetTokens(10_000));
		expect(text).toContain("main-end");
	});

	it("the folder-moved line folds in only for the next call (entry after the last user message)", () => {
		const moved = (id: string, path: unknown) => ({
			id,
			type: "custom",
			customType: "runmyai-folder-moved",
			data: { path },
			timestamp: "2026-01-01T00:00:00.000Z",
		});
		const line = (path: string) =>
			`The project folder moved or was deleted, so this chat now works in a new folder: ${path}. Files from the old folder may be missing.`;

		expect(folderMovedNoticeText(asEntries([userMsg("u1")]))).toBeNull();
		expect(folderMovedNoticeText(asEntries([userMsg("u1"), moved("m1", "/tmp/newproj")]))).toBe(line("/tmp/newproj"));
		// Appended just before its prompt: at the call, that user message already stands after
		// the entry — still told (that turn only).
		expect(folderMovedNoticeText(asEntries([userMsg("u1"), moved("m1", "/tmp/newproj"), userMsg("u2")]))).toBe(
			line("/tmp/newproj"),
		);
		// A second user message after the entry: already told, never again.
		expect(
			folderMovedNoticeText(asEntries([userMsg("u1"), moved("m1", "/tmp/newproj"), userMsg("u2"), userMsg("u3")])),
		).toBeNull();
		// The latest entry after the last user message wins; a relative path is not one.
		expect(
			folderMovedNoticeText(asEntries([userMsg("u1"), moved("m1", "/tmp/first"), moved("m2", "/tmp/second")])),
		).toBe(line("/tmp/second"));
		expect(folderMovedNoticeText(asEntries([userMsg("u1"), moved("m1", "relative/path")]))).toBeNull();
	});

	it("inserts the notes right after the existing system messages, or first when there are none", () => {
		const sys = (content: string) => ({ role: "system", content, timestamp: 0 });
		const user = { role: "user", content: "hi", timestamp: 0 };
		const withSystems = insertProjectNotes([sys("a"), sys("b"), user] as unknown as AgentMessage[], "NOTES");
		expect(withSystems.map((m) => m.role)).toEqual(["system", "system", "system", "user"]);
		expect(JSON.stringify(withSystems[2])).toContain("NOTES");

		const bare = insertProjectNotes([user] as unknown as AgentMessage[], "NOTES");
		expect(bare.map((m) => m.role)).toEqual(["system", "user"]);
	});

	it("a long chat fitted with the notes reserve plus the largest notes block stays under the context", async () => {
		const ctxLen = 32_768;
		const main = join(root, "proj");
		mkdirSync(main, { recursive: true });
		writeFileSync(join(main, "AGENTS.md"), `# Notes\n${"word ".repeat(2400)}\n`);

		const messages: AgentMessage[] = [];
		for (let i = 0; i < 40; i++) {
			messages.push({ role: "user", content: `question ${i} ${"x ".repeat(1000)}`, timestamp: i } as AgentMessage);
			messages.push({
				role: "assistant",
				content: [{ type: "text", text: `answer ${i} ${"y ".repeat(1000)}` }],
				api: "openai-completions",
				provider: "tokenwing",
				model: "flint-40b",
				usage: {
					input: 0,
					output: 0,
					cacheRead: 0,
					cacheWrite: 0,
					totalTokens: 0,
					cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
				},
				stopReason: "stop",
				timestamp: i,
			} as unknown as AgentMessage);
		}
		const failingFetch = (async () => {
			throw new Error("offline");
		}) as unknown as typeof globalThis.fetch;
		const notes = assemble(main, [], main, ctxLen);
		expect(notes).toBeDefined();
		expect(estimateTextTokens(notes!)).toBeLessThanOrEqual(notesBudgetTokens(ctxLen));
		const reserve = notesReserveTokens({
			mainFolder: main,
			kind: "code",
			cwd: main,
			entries: [],
			contextWindow: ctxLen,
		});
		// The reserve covers the assembled block (plus its margin), not the whole budget blindly.
		expect(reserve).toBeGreaterThanOrEqual(estimateTextTokens(notes!));
		expect(reserve).toBeLessThan(notesBudgetTokens(ctxLen) * 1.2);

		const fitted = await applyContextFit(
			messages,
			undefined,
			ctxLen - reserve,
			"notes-budget-session",
			"http://engine.test",
			failingFetch,
		);
		expect(fitted.length).toBeLessThan(messages.length);

		const tokenize = async (t: string) => estimateTextTokens(t);
		let total = estimateTextTokens(notes!);
		for (const m of fitted) total += (await countMessageTokens(m, tokenize)) + 8;
		expect(total).toBeLessThanOrEqual(ctxLen);
	});

	it("reserves nothing for a project chat with no notes file, so it fits exactly as before", async () => {
		const ctxLen = 32_768;
		const main = join(root, "proj");
		mkdirSync(main, { recursive: true });

		const reserve = notesReserveTokens({
			mainFolder: main,
			kind: "code",
			cwd: main,
			entries: [],
			contextWindow: ctxLen,
		});
		expect(reserve).toBe(0);

		const messages: AgentMessage[] = [];
		for (let i = 0; i < 40; i++) {
			messages.push({ role: "user", content: `question ${i} ${"x ".repeat(1000)}`, timestamp: i } as AgentMessage);
			messages.push({
				role: "assistant",
				content: [{ type: "text", text: `answer ${i} ${"y ".repeat(1000)}` }],
				api: "openai-completions",
				provider: "tokenwing",
				model: "flint-40b",
				usage: {
					input: 0,
					output: 0,
					cacheRead: 0,
					cacheWrite: 0,
					totalTokens: 0,
					cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
				},
				stopReason: "stop",
				timestamp: i,
			} as unknown as AgentMessage);
		}
		const failingFetch = (async () => {
			throw new Error("offline");
		}) as unknown as typeof globalThis.fetch;
		const plain = await applyContextFit(messages, undefined, ctxLen, "s1", "http://engine.test", failingFetch);
		const reserved = await applyContextFit(
			messages,
			undefined,
			ctxLen - reserve,
			"s2",
			"http://engine.test",
			failingFetch,
		);
		expect(reserved).toEqual(plain);
		expect(plain.length).toBeLessThan(messages.length);
	});
});
