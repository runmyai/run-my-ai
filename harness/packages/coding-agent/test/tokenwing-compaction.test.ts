import type { AgentMessage } from "@earendil-works/pi-agent-core";
import { fauxAssistantMessage, fauxToolCall } from "@earendil-works/pi-ai";
import { describe, expect, it } from "vitest";
import type { SessionEntry } from "../src/core/session-manager.ts";
import {
	COMPACTION_TASK_TEXT,
	compactedHeaderText,
	compactSteps,
	currentRequestText,
	EARLIER_NOTES_TEXT,
	latestNotes,
	mergeNotes,
	NOTES_FORMAT_TEXT,
	type Note,
	newerMessagesText,
	notesFromOlder,
	parseNotes,
	renderNotes,
	SHORTENING_TASK_TEXT,
	type Summarizer,
	shortenNotes,
	splitBetweenSteps,
} from "../src/extensions/tokenwing/compaction.ts";

const user = (text: string): AgentMessage => ({ role: "user", content: [{ type: "text", text }], timestamp: 1 });
const step = (id: string, output: string): AgentMessage[] => [
	fauxAssistantMessage(fauxToolCall("bash", { command: `run ${id}` }, { id }), { stopReason: "toolUse" }),
	{
		role: "toolResult",
		toolCallId: id,
		toolName: "bash",
		content: [{ type: "text", text: output }],
		isError: false,
		timestamp: 3,
	},
];
const H = compactedHeaderText;
const chat = [user("Deploy the site, never on a Friday"), ...step("a", "built fine"), ...step("b", "deployed")];

/** A model that gives [answers] in turn (an Error is thrown) and records what it was asked. */
function scripted(...answers: (string | Error)[]): { summarize: Summarizer; asked: string[] } {
	const asked: string[] = [];
	const summarize: Summarizer = async (_system, userText) => {
		asked.push(userText);
		const answer = answers[asked.length - 1];
		if (answer === undefined) throw new Error("asked too often");
		if (typeof answer !== "string") throw answer;
		return { text: answer };
	};
	return { summarize, asked };
}

const compactWith = (
	model: { summarize: Summarizer },
	rest: Partial<Omit<Parameters<typeof compactSteps>[0], "summarize">> = {},
) => compactSteps({ messages: chat, contextWindow: 100_000, ...rest, summarize: model.summarize });

const note = (number: number, text: string, isUser = false): Note => ({ number, text, user: isUser });
const wrote = (text: string, isUser = false, replaces: number[] = []) => ({ text, user: isUser, replaces });

describe("the notes a model writes", () => {
	it("are one per line, whatever marks it puts around them", () => {
		const answer = [
			"Here are the notes:",
			"",
			"USER: never deploy on a Friday",
			"- **USER:** keep the code in TypeScript",
			"* The port is 8080",
			"REPLACES 4: store.py uses SQLite",
			"- **REPLACES 5, 6**: the login page is finished",
			"REPLACES 7 and 8: USER: use Postgres",
			"USER: REPLACES 9: no Google login",
			"REPLACES 19/21: the tests pass",
			"REPLACES 5-7, 12: all pages are built",
			"REPLACES 10 (rules in the database): USER: the rules are in rules.json",
			"300 sensors were read",
			"(none)",
		].join("\n");
		expect(parseNotes(answer)).toEqual([
			wrote("never deploy on a Friday", true),
			wrote("keep the code in TypeScript", true),
			wrote("The port is 8080"),
			wrote("store.py uses SQLite", false, [4]),
			wrote("the login page is finished", false, [5, 6]),
			wrote("use Postgres", true, [7, 8]),
			wrote("no Google login", true, [9]),
			wrote("the tests pass", false, [19, 21]),
			wrote("all pages are built", false, [5, 6, 7, 12]),
			wrote("the rules are in rules.json", true, [10]),
			wrote("300 sensors were read"),
		]);
	});

	it("count when a mark stands inside the line or lacks its colon", () => {
		const answer = [
			"USER: wants to edit the rules by hand → **REPLACES 20**: the rules are in rules.json again",
			"The site is live (REPLACES 7)",
			"**USER constraints**: only the standard library",
			"This replaces 3 files",
			"USER: use SQLite. (Supersedes the JSON store design of notes 21–23.)",
			"This replaces the JSON decision (old note 6, and what store.py does in notes 15 and 16)",
			"The user's folder is ~/budget",
		].join("\n");
		expect(parseNotes(answer)).toEqual([
			wrote("wants to edit the rules by hand: the rules are in rules.json again", true, [20]),
			wrote("The site is live", false, [7]),
			wrote("**USER constraints**: only the standard library", true),
			wrote("This replaces 3 files"),
			wrote("use SQLite. (Supersedes the JSON store design of notes 21–23.)", true, [21, 22, 23]),
			wrote(
				"This replaces the JSON decision (old note 6, and what store.py does in notes 15 and 16)",
				false,
				[6, 15, 16],
			),
			wrote("The user's folder is ~/budget"),
		]);
	});

	it("of a list under a line about what the user wants are the user's too, until the list ends", () => {
		const answer = [
			"USER: hard constraints (still in force):",
			"- only the standard library",
			"- amounts as integer cents",
			"The sample file:",
			"- 40 rows",
			"**User's preferences:**",
			"- short answers",
			"The script is finished.",
			"- it is tested",
		].join("\n");
		expect(parseNotes(answer).map((n) => n.user)).toEqual([
			true,
			true,
			true,
			false,
			false,
			false,
			true,
			false,
			false,
		]);
	});

	it("under a point are notes of their own, so that each can be replaced", () => {
		const answer = [
			"- Decisions so far:",
			"  - rules in the database",
			"  - USER: the limit is 300 EUR",
			"- USER preferences:",
			"  1. short answers",
			"- The script works:",
			"  tested twice",
		].join("\n");
		expect(parseNotes(answer)).toEqual([
			wrote("Decisions so far:"),
			wrote("rules in the database"),
			wrote("the limit is 300 EUR", true),
			wrote("USER preferences:", true),
			wrote("1. short answers", true),
			wrote("The script works:\n  tested twice"),
		]);
	});

	it("lose the numbers the model gives them, and go on over indented lines and code", () => {
		const answer =
			"1 USER: only email\n2 The page works:\n  tested twice\n3. The command:\n```\nnpm run dev\n- x\n```\n4 Done";
		expect(parseNotes(answer)).toEqual([
			wrote("only email", true),
			wrote("The page works:\n  tested twice"),
			wrote("The command:\n```\nnpm run dev\n- x\n```"),
			wrote("Done"),
		]);
	});

	it("keep a heading as a point of its own, not one that only says that these are notes", () => {
		expect(parseNotes("## Notes\n## Login page\n- it works")).toEqual([wrote("Login page:"), wrote("it works")]);
	});
});

describe("joining newer notes", () => {
	const saved = [note(1, "never on a Friday", true), note(2, "files live at data/<name>.json"), note(3, "port 8080")];

	it("keeps what is saved, gives new ones the next numbers and doubles nothing", () => {
		expect(mergeNotes(saved, [wrote("Port 8080."), wrote("restart it")])).toEqual([...saved, note(4, "restart it")]);
	});

	it("takes an outdated note out for the one that replaces it", () => {
		const merged = mergeNotes(saved, parseNotes("REPLACES 2: store.py uses SQLite (data/store.db), not JSON files"));
		expect(renderNotes(merged)).toBe(
			"1 USER: never on a Friday\n3 port 8080\n4 store.py uses SQLite (data/store.db), not JSON files",
		);
	});

	it("replaces what the user wants only by something the user wants", () => {
		expect(mergeNotes(saved, [wrote("deploy any day", false, [1])])).toEqual([...saved, note(4, "deploy any day")]);
		expect(mergeNotes(saved, [wrote("Fridays are fine now", true, [1])]).map((n) => n.number)).toEqual([2, 3, 4]);
	});

	it("keeps a note that names a number that is not there", () => {
		expect(mergeNotes(saved, [wrote("the site is built", false, [12])])).toEqual([
			...saved,
			note(4, "the site is built"),
		]);
	});
});

describe("making long notes shorter", () => {
	const saved = [
		note(1, "never on a Friday", true),
		note(2, "built the login page"),
		note(3, "tested the login page"),
	];

	it("joins the named notes and leaves every other one, and what the user wants, as it is", () => {
		const shorter = shortenNotes(
			saved,
			parseNotes("REPLACES 2, 3: login page built, tested\nREPLACES 1: Fridays\nnew"),
		);
		expect(shorter).toEqual([saved[0], note(2, "login page built, tested")]);
		expect(shortenNotes(saved, parseNotes("I can not do that."))).toEqual(saved);
		// (longer than what it stands for: not taken)
		expect(shortenNotes(saved, [wrote("x".repeat(200), false, [2])])).toEqual(saved);
	});

	it("happens before the new steps are read, once the notes are long", async () => {
		const story = "word ".repeat(20_000).trim();
		const model = scripted("REPLACES 1: Short.", "Built.");
		const { summary } = await compactWith(model, { previousNotes: [note(1, story)] });
		expect(model.asked[0]).toContain(SHORTENING_TASK_TEXT);
		expect(model.asked[0]).not.toContain("<conversation>");
		expect(model.asked[1]).not.toContain(story);
		expect(summary).toBe(`${H}\n\n1 Short.\n2 Built.`);
	});

	it("that fails leaves them as long as they were; what the user wants alone never starts it", async () => {
		const story = "word ".repeat(20_000).trim();
		const failing = scripted(new Error("engine gone"), "Built.");
		expect((await compactWith(failing, { previousNotes: [note(1, story)] })).summary).toContain(story);
		const model = scripted("Built.");
		expect((await compactWith(model, { previousNotes: [note(1, story, true)] })).notes).toHaveLength(2);
	});
});

describe("chats compacted before", () => {
	it("bring their items, sections and open tasks along as notes", () => {
		const older =
			"HEADER\n\n## Kept\nITEM instruction never on Friday\nITEM fact port 8080\nreplaced: MySQL — Postgres\n\n## §1 Setup\nInstalled it.\nStarted it.\n\n## Open\n- write tests";
		expect(notesFromOlder(older)).toEqual([
			note(1, "never on Friday", true),
			note(2, "port 8080"),
			note(3, "replaced: MySQL — Postgres"),
			note(4, "Setup:\n  Installed it.\n  Started it."),
			note(5, "Still to do: write tests"),
		]);
		expect(notesFromOlder("It built the site.")).toEqual([note(1, "It built the site.")]);
		expect(notesFromOlder("")).toEqual([]);
	});

	it("give no notes of the new form, only the latest compaction counts", () => {
		const compaction = (details: unknown) => ({ type: "compaction", details }) as unknown as SessionEntry;
		const notes = [note(1, "a")];
		expect(latestNotes([compaction({ version: 2, notes })])).toEqual(notes);
		expect(latestNotes([compaction({ version: 2, notes }), compaction({ version: 1, items: [] })])).toBeUndefined();
		expect(latestNotes([])).toBeUndefined();
	});
});

describe("writing the notes", () => {
	it("tells the model what it saved, and keeps that whatever the model leaves out", async () => {
		const model = scripted("Built and deployed.\nStill to do: check it");
		const { summary, notes } = await compactWith(model, { previousNotes: [note(3, "never on a Friday", true)] });
		expect(summary).toBe(`${H}\n\n3 USER: never on a Friday\n4 Built and deployed.\n5 Still to do: check it`);
		expect(notes).toHaveLength(3);
		const asked = model.asked[0]!;
		expect(asked).toContain("[Tool result]: built fine");
		expect(asked).toContain("<notes>\n3 USER: never on a Friday\n</notes>");
		expect(asked.endsWith(`${currentRequestText}\n\n${NOTES_FORMAT_TEXT}\n\n${EARLIER_NOTES_TEXT}`)).toBe(true);
	});

	it("says nothing about earlier notes when there are none", async () => {
		const model = scripted("Built.");
		await compactWith(model);
		expect(model.asked[0]).toContain(COMPACTION_TASK_TEXT);
		expect(model.asked[0]).not.toContain("REPLACES");
		expect(model.asked[0]).not.toContain("<notes>");
	});

	it("tries a second time, then gives up with the reason", async () => {
		expect((await compactWith(scripted(new Error("engine gone"), "Done."))).summary).toContain("1 Done.");
		await expect(compactWith(scripted("", "  "))).rejects.toThrow("the model returned nothing");
	});

	it("does not try again once it was stopped", async () => {
		const stop = new AbortController();
		const asked: string[] = [];
		const summarize: Summarizer = async (_system, text) => {
			asked.push(text);
			stop.abort();
			throw new Error("stopped");
		};
		const run = compactSteps({ messages: chat, contextWindow: 100_000, signal: stop.signal, summarize });
		await expect(run).rejects.toThrow("stopped");
		expect(asked).toHaveLength(1);
	});

	it("reads more than half a context in two halves, the second knowing the notes on the first", async () => {
		const messages = [user("go"), ...step("a", "alpha ".repeat(700)), ...step("b", "beta ".repeat(800))];
		const model = scripted("Alpha is read.\nStill to do: b", "REPLACES 2: b is read too");
		const { summary } = await compactWith(model, { messages, contextWindow: 3200 });
		expect(model.asked).toHaveLength(2);
		expect(model.asked[0]).not.toContain("beta");
		expect(model.asked[1]).not.toContain("alpha alpha");
		expect(model.asked[1]).toContain("<notes>\n1 Alpha is read.\n2 Still to do: b\n</notes>");
		expect(summary).toBe(`${H}\n\n1 Alpha is read.\n3 b is read too`);
	});

	it("names the current request only where no newer message of the user follows", async () => {
		const ask = async (messages: AgentMessage[], userWroteLater: boolean, contextWindow: number) => {
			const model = scripted("A.", "B.");
			await compactSteps({ messages, contextWindow, userWroteLater, summarize: model.summarize });
			return model.asked.map((text) => [text.includes(currentRequestText), text.includes(newerMessagesText)]);
		};
		const a = step("a", "alpha ".repeat(700));
		const b = step("b", "beta ".repeat(800));
		expect(await ask(chat, false, 100_000)).toEqual([[true, false]]);
		expect(await ask(chat, true, 100_000)).toEqual([[false, true]]);
		// (in two halves: asked in the first one, or asked anew in the second one)
		expect(await ask([user("go"), ...a, ...b], false, 3200)).toEqual([
			[true, false],
			[false, false],
		]);
		expect(await ask([user("go"), ...a, user("and"), ...b], false, 3200)).toEqual([
			[false, true],
			[true, false],
		]);
	});

	it("never cuts between a call and its results", () => {
		const messages = [user("go"), ...step("a", "x".repeat(9000)), ...step("b", "y"), ...step("c", "z")];
		const parts = splitBetweenSteps(messages, 2);
		expect(parts.map((p) => p.length)).toEqual([3, 4]);
		expect(splitBetweenSteps([user("only one")], 2)).toHaveLength(1);
	});
});
