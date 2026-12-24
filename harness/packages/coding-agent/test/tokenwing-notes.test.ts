import { mkdirSync, mkdtempSync, realpathSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import type { AgentMessage } from "@earendil-works/pi-agent-core";
import { afterEach, beforeEach, describe, expect, it } from "vitest";
import type { SessionEntry } from "../src/core/session-manager.ts";
import { estimateTextTokens } from "../src/extensions/tokenwing/context-fit.ts";
import {
	insertUserNews,
	notesBudgetTokens,
	projectNotes,
	projectNotesText,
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
	const notes = projectNotes({ mainFolder, kind, cwd, entries, contextWindow });
	return notes && projectNotesText(notes);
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

	// (Windows: names that differ only in case are one file)
	it.skipIf(process.platform === "win32")(
		"falls back to CLAUDE.md, exact AGENTS.md wins a case tie, and the override file never loads",
		() => {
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
		},
	);

	it("never loads AGENTS.override.md on its own", () => {
		const main = join(root, "proj");
		mkdirSync(main, { recursive: true });
		writeFileSync(join(main, "AGENTS.override.md"), "override-marker\n");
		expect(assemble(main, [], main)).not.toContain("override-marker");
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
	});

	it("tells an opened project where to save notes, also while its file is empty", () => {
		const main = join(root, "proj");
		mkdirSync(main);
		writeFileSync(join(main, "AGENTS.md"), "   \n\n");
		const empty = assemble(main, [], main)!;
		expect(empty).toContain(`Project notes for proj:\n\n${join(main, "AGENTS.md")} in the project folder is for`);
		expect(empty.endsWith(`${join(main, "AGENTS.md")} is empty now.`)).toBe(true);
		writeFileSync(join(main, "AGENTS.md"), "Use tabs.\n");
		const filled = assemble(main, [], main)!;
		expect(filled).toContain("what you saved");
		expect(filled).toContain("Use tabs.");
		expect(filled).not.toContain("is empty now");
	});

	it("names the project's own CLAUDE.md when that is its notes file", () => {
		const main = join(root, "proj");
		mkdirSync(main);
		writeFileSync(join(main, "CLAUDE.md"), "Use tabs.\n");
		const text = assemble(main, [], main)!;
		expect(text).toContain(`${join(main, "CLAUDE.md")} in the project folder is for`);
		expect(text).not.toContain("AGENTS.md");
	});

	it("does not tell a Default chat to save notes: no later chat reads them", () => {
		const cwd = join(root, "files");
		mkdirSync(cwd);
		writeFileSync(join(cwd, "AGENTS.md"), "");
		expect(assemble(null, [], cwd)).toBeUndefined();
		writeFileSync(join(cwd, "AGENTS.md"), "Use tabs.\n");
		const text = assemble(null, [], cwd)!;
		expect(text).toContain("Use tabs.");
		expect(text).not.toContain("what you saved");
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
		expect(assemble(main, asEntries(entries), main)).not.toContain("sub-marker");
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
		expect(assemble(main, asEntries([userMsg("u1"), callOnly]), main)).not.toContain("sub-marker");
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

	it("tells that the folder moved right before the user's next message, the same on every later call", () => {
		const user = (id: string, timestamp: number) => messageEntry(id, { role: "user", content: id, timestamp });
		const moved = (id: string, path: unknown) => ({
			id,
			type: "custom",
			customType: "runmyai-folder-moved",
			data: { path },
			timestamp: "2026-01-01T00:00:00.000Z",
		});
		const shown = (entries: unknown[]) => {
			const messages = entries.flatMap((e) => {
				const { message } = e as { message?: AgentMessage };
				return message ? [message] : [];
			});
			return insertUserNews(messages, asEntries(entries)).map((m) => String((m as { content: unknown }).content));
		};
		const line = (path: string) =>
			`[App note] The project folder moved or was deleted, so this chat now works in a new folder: ${path}. Files from the old folder may be missing.`;

		const first = [user("u1", 1), moved("m1", "/tmp/first"), moved("m2", "/tmp/second"), user("u2", 2)];
		expect(shown(first)).toEqual(["u1", line("/tmp/second"), "u2"]);
		expect(shown([...first, user("u3", 3)])).toEqual(["u1", line("/tmp/second"), "u2", "u3"]);
		// Nothing to tell yet without a next message; a relative path is not one.
		expect(shown([user("u1", 1), moved("m1", "/tmp/first")])).toEqual(["u1"]);
		expect(shown([user("u1", 1), moved("m1", "relative/path"), user("u2", 2)])).toEqual(["u1", "u2"]);
	});

	it("tells of a rewind that kept the files, with a moved folder in the same line", () => {
		const user = (id: string, timestamp: number) => messageEntry(id, { role: "user", content: id, timestamp });
		const custom = (customType: string, data: unknown) => ({ id: customType, type: "custom", customType, data });
		const kept = custom("runmyai-files-kept", {});
		const line =
			"[App note] The user went back to an earlier point in this chat but kept the newer files. Read a file again before you change it.";
		const messages = [1, 2].map((t) => ({ role: "user", content: `u${t}`, timestamp: t }) as AgentMessage);
		const shown = (entries: unknown[]) =>
			insertUserNews(messages, asEntries(entries)).map((m) => String((m as { content: unknown }).content));

		expect(shown([user("u1", 1), kept, kept, user("u2", 2)])).toEqual(["u1", line, "u2"]);
		const both = shown([user("u1", 1), kept, custom("runmyai-folder-moved", { path: "/tmp/x" }), user("u2", 2)]);
		expect(both).toHaveLength(3);
		expect(both[1]).toContain(`${line} The project folder moved`);
	});
});
