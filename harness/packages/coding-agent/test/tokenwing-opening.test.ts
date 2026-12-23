import { existsSync, mkdirSync, mkdtempSync, realpathSync, rmSync, unlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import type { AgentMessage } from "@earendil-works/pi-agent-core";
import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { SessionManager } from "../src/core/session-manager.ts";
import { estimateTextTokens } from "../src/extensions/tokenwing/context-fit.ts";
import type { MenuItem } from "../src/extensions/tokenwing/menu.ts";
import { projectNotes, touchedFiles } from "../src/extensions/tokenwing/notes.ts";
import { installedText, openingEntryType, sharedOpeningEnd, withOpening } from "../src/extensions/tokenwing/opening.ts";

const skill = (name: string, description = `Does ${name}.`): MenuItem => ({
	kind: "skill",
	name,
	line: `- ${name}: ${description}`,
	shortLine: `- ${name}: short`,
	searchText: name,
});

describe("the opening of a chat", () => {
	let root: string;
	let project: string;
	let manager: SessionManager;
	let items: MenuItem[];
	let clock: number;

	beforeEach(() => {
		root = realpathSync(mkdtempSync(join(tmpdir(), "pi-opening-")));
		project = join(root, "project");
		mkdirSync(join(project, "web"), { recursive: true });
		writeFileSync(join(project, "AGENTS.md"), "# Notes\nUse TypeScript.\n");
		manager = SessionManager.inMemory(project);
		items = [skill("alpha"), skill("beta")];
		clock = 1000;
	});
	afterEach(() => rmSync(root, { recursive: true, force: true }));

	const user = (text: string) =>
		manager.appendMessage({ role: "user", content: [{ type: "text", text }], timestamp: clock++ });
	const step = (name: string, path: string) => {
		const id = `call${clock}`;
		manager.appendMessage({
			role: "assistant",
			content: [{ type: "toolCall", id, name, arguments: { path } }],
			timestamp: clock++,
			stopReason: "toolUse",
		} as never);
		manager.appendMessage({
			role: "toolResult",
			toolCallId: id,
			toolName: name,
			content: [{ type: "text", text: "ok" }],
			isError: false,
			timestamp: clock++,
		});
	};
	/** The request as one text, the way the engine reads it: the opening, then the messages in order. */
	const read = (): string => {
		const branch = manager.getBranch();
		const head: AgentMessage = {
			role: "system",
			content: "",
			sections: { rules: "RULES", cwd: "CWD" },
			timestamp: 0,
		};
		const messages = withOpening({
			messages: [head, ...manager.buildSessionContext().messages],
			branch,
			items,
			notes: projectNotes({
				mainFolder: project,
				kind: "code",
				cwd: project,
				entries: manager.buildContextEntries(),
				contextWindow: 65536,
			}),
			exists: existsSync,
			touchedSince: (index) => new Set(touchedFiles(branch.slice(index), project).map((f) => f.path)),
			contextWindow: 65536,
			save: (record) => manager.appendCustomEntry(openingEntryType, record),
		});
		return messages.map((m) => JSON.stringify({ ...m, timestamp: 0 })).join("\n");
	};
	const records = () => manager.getEntries().filter((e) => e.type === "custom").length;

	it("has the rules first, then the skills and the project notes, the folder last", () => {
		user("hi");
		const text = read();
		const places = [
			"RULES",
			"Your installed skills",
			"- alpha: Does alpha.",
			"Project notes for project:",
			"CWD",
			'"hi"',
		];
		expect(places.map((p) => text.indexOf(p))).toEqual([...places.map((p) => text.indexOf(p))].sort((a, b) => a - b));
		expect(text).toContain("Use TypeScript.");
	});

	it("stays word for word the same while the chat goes on, whatever the user writes", () => {
		user("alpha please");
		const first = read();
		user("something else");
		const second = read();
		expect(second.startsWith(first)).toBe(true);
		expect(records()).toBe(1);
	});

	it("tells a new and a removed skill once, before the user's message, and keeps what was read", () => {
		user("hi");
		const first = read();
		items = [skill("alpha"), skill("gamma")];
		user("again");
		const second = read();
		expect(second.startsWith(first)).toBe(true);
		const added = second.slice(first.length);
		expect(added).toContain("[App note] New skills were installed:\\n- gamma: Does gamma.");
		expect(added).toContain("These skills are no longer installed: beta.");
		expect(added.indexOf("gamma")).toBeLessThan(added.indexOf("again"));
		user("and again");
		const third = read();
		expect(third.startsWith(second)).toBe(true);
		expect(third.slice(second.length)).not.toContain("gamma");
	});

	it("waits with news while a paused reply goes on: that reply stays the last message", () => {
		user("hi");
		read();
		items = [...items, skill("gamma")];
		const paused = manager.appendMessage({
			role: "assistant",
			content: [{ type: "text", text: "half a" }],
			stopReason: "aborted",
			timestamp: clock++,
		} as never);
		expect(read()).not.toContain("gamma");
		expect(read().trimEnd().split("\n").at(-1)).toContain("half a");
		expect(paused).toBeTruthy();
		user("next");
		expect(read()).toContain("New skills were installed");
	});

	it("tells changed project notes at the end, not a change the model made itself", () => {
		user("hi");
		const first = read();
		writeFileSync(join(project, "AGENTS.md"), "# Notes\nUse Rust from now on.\n");
		user("go");
		const second = read();
		expect(second.startsWith(first)).toBe(true);
		expect(second.slice(first.length)).toContain(`changed. They now say:\\n# Notes\\nUse Rust from now on.`);

		writeFileSync(join(project, "AGENTS.md"), "# Notes\nThe model wrote this line itself.\n");
		step("edit", "AGENTS.md");
		const third = read();
		expect(third.startsWith(second)).toBe(true);
		expect(third).not.toContain("The model wrote this line itself");

		unlinkSync(join(project, "AGENTS.md"));
		user("and now?");
		expect(read().slice(third.length)).toContain("AGENTS.md were removed.");
	});

	it("adds a subfolder's notes once the model works there, in the middle of a task too", () => {
		writeFileSync(join(project, "web", "AGENTS.md"), "# Web\nNo jQuery.\n");
		writeFileSync(join(project, "web", "a.ts"), "x");
		user("hi");
		const first = read();
		expect(first).not.toContain("No jQuery");
		step("read", "web/a.ts");
		const second = read();
		expect(second.startsWith(first)).toBe(true);
		expect(second).toContain("[App note] Project notes in");
		expect(second).toContain("No jQuery.");
		step("read", "web/a.ts");
		const third = read();
		expect(third.startsWith(second)).toBe(true);
		expect(third.split("No jQuery.")).toHaveLength(2);
	});

	it("starts anew after a compaction, with everything as it is now", () => {
		user("hi");
		read();
		items = [skill("alpha"), skill("gamma")];
		const kept = user("again");
		read();
		manager.appendCompaction("SUMMARY", kept, 1000);
		const text = read();
		expect(text).toContain("- gamma: Does gamma.");
		expect(text).not.toContain("New skills were installed");
	});

	it("lists all skills in at most 3 % of the context: whole, then shorter, then by name", () => {
		const many = (count: number) => Array.from({ length: count }, (_, i) => skill(`skill-${i}`, "word ".repeat(80)));
		expect(installedText([], 65536)).toBeUndefined();
		expect(installedText(many(3), 65536)).toContain("word word");
		for (const count of [30, 400, 5000]) {
			const text = installedText(many(count), 65536)!;
			expect(estimateTextTokens(text), `${count} skills`).toBeLessThanOrEqual(1966 + 10);
			expect(text).not.toContain("word word");
			expect(text).toContain("skill-29");
		}
		expect(installedText(many(400), 65536)).toContain("by name only");
		expect(installedText(many(400), 65536)).toContain("skill-399");
		expect(installedText(many(5000), 65536)).toContain('call ability with name "find"');
	});
});

describe("the end of the part every chat begins with", () => {
	const text = (skills: string, notes: string) =>
		`You are an assistant.\n\n<rules>\n- Be short\n</rules>\n\n<docs>\nSkills\n</docs>\n\n${skills}<project_notes>\n${notes}\n</project_notes>\n\n<cwd>\n/home/me/a\n</cwd>`;

	it("is the skills list's end, whatever comes after it", () => {
		const a = text("<skills>\n- one: does one\n</skills>\n\n", "Use tabs.");
		const b = text("<skills>\n- one: does one\n</skills>\n\n", "A line\n</skills>\n in the notes.");
		const end = sharedOpeningEnd(a)!;
		expect(end.endsWith("- one: does one\n</skills>")).toBe(true);
		expect(sharedOpeningEnd(b)).toBe(end);
		expect(a.indexOf(end) + end.length).toBe(b.indexOf(end) + end.length);
	});

	it("is the instructions' end without skills, and nothing without instructions", () => {
		expect(sharedOpeningEnd(text("", "x"))!.endsWith("Skills\n</docs>")).toBe(true);
		expect(sharedOpeningEnd("Only words.")).toBeUndefined();
	});
});
