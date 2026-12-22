import type { AgentMessage } from "@earendil-works/pi-agent-core";
import type { AssistantMessage, ToolCall, ToolResultMessage } from "@earendil-works/pi-ai";
import { describe, expect, it } from "vitest";
import { SessionManager } from "../src/core/session-manager.ts";
import {
	type ContextItem,
	cutLinesText,
	hasCutNote,
	messageText,
	shortenChat,
	shortenNewest,
	stepBounds,
	trimOlderSteps,
	withEdits,
} from "../src/extensions/tokenwing/trim.ts";

type Call = Pick<ToolCall, "id" | "name" | "arguments">;

const user = (text: string): AgentMessage => ({ role: "user", content: [{ type: "text", text }], timestamp: 1 });

function assistant(text: string, calls: Call[] = [], thinking = ""): AssistantMessage {
	return {
		role: "assistant",
		content: [
			...(thinking ? [{ type: "thinking" as const, thinking }] : []),
			...(text ? [{ type: "text" as const, text }] : []),
			...calls.map((c) => ({ type: "toolCall" as const, ...c })),
		],
		api: "openai-completions",
		provider: "tokenwing",
		model: "m",
		usage: {
			input: 0,
			output: 0,
			cacheRead: 0,
			cacheWrite: 0,
			totalTokens: 0,
			cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 },
		},
		stopReason: calls.length > 0 ? "toolUse" : "stop",
		timestamp: 2,
	};
}

const result = (toolCallId: string, toolName: string, text: string, isError = false): ToolResultMessage => ({
	role: "toolResult",
	toolCallId,
	toolName,
	content: [{ type: "text", text }],
	isError,
	timestamp: 3,
});

const lines = (n: number, at: Record<number, string> = {}): string =>
	Array.from({ length: n }, (_, i) => at[i] ?? `plain words of row ${i} in the output`).join("\n");

const itemsOf = (messages: AgentMessage[]): ContextItem[] => messages.map((message, i) => ({ id: `e${i}`, message }));

/** What the model sees of [messages] once every step but the newest is shortened. */
function shown(messages: AgentMessage[]): AgentMessage[] {
	const items = itemsOf(messages);
	return withEdits(items, trimOlderSteps(items, stepBounds(items).newest)).map((item) => item.message);
}

describe("shortening the older steps", () => {
	it("cuts a long output to its first and last lines, its errors and the lines used later", () => {
		const output = lines(200, {
			60: "src/data/loader.ts was changed",
			90: "Error: port taken",
			120: "something else",
		});
		const [, , cut] = shown([
			user("build it"),
			assistant("", [{ id: "c1", name: "bash", arguments: { command: "make" } }]),
			result("c1", "bash", output),
			assistant("", [{ id: "c2", name: "read", arguments: { path: "src/data/loader.ts" } }]),
			result("c2", "read", "short"),
		]);
		const text = messageText(cut!);
		expect(text).toContain("row 0 ");
		expect(text).toContain("row 199 ");
		expect(text).toContain("src/data/loader.ts was changed");
		expect(text).toContain("Error: port taken");
		expect(text).not.toContain("something else");
		expect(text).toContain(cutLinesText(55));
		expect(text.split("\n").length).toBeLessThan(25);
	});

	it("cuts one very long line by its characters, without splitting a character pair", () => {
		const [, , cut] = shown([
			user("fetch"),
			assistant("", [{ id: "c1", name: "bash", arguments: { command: "curl" } }]),
			result("c1", "bash", "😀".repeat(50_000)),
			assistant("done"),
		]);
		const text = messageText(cut!);
		expect(text.length).toBeLessThan(1000);
		expect(hasCutNote(text)).toBe(true);
		expect(text.isWellFormed()).toBe(true);
	});

	it("caps an output of many long lines too", () => {
		const row = "abc def ghi ".repeat(60);
		const [, , cut] = shown([
			user("log"),
			assistant("", [{ id: "c1", name: "bash", arguments: { command: "cat log" } }]),
			result("c1", "bash", Array(40).fill(row).join("\n"), true),
			assistant("done"),
		]);
		expect(messageText(cut!).length).toBeLessThan(5200);
	});

	it("turns a written file into its line count and keeps short ones", () => {
		const [, big, , small] = shown([
			user("write"),
			assistant("Writing.", [{ id: "w1", name: "write", arguments: { path: "a.ts", content: `${lines(120)}\n` } }]),
			result("w1", "write", "ok"),
			assistant("", [{ id: "w2", name: "write", arguments: { path: "b.ts", content: "one\ntwo" } }]),
			result("w2", "write", "ok"),
			assistant("done"),
		]) as AssistantMessage[];
		expect(big!.content).toEqual([
			{ type: "text", text: "Writing." },
			{ type: "toolCall", id: "w1", name: "write", arguments: { path: "a.ts", content: cutLinesText(120) } },
		]);
		expect(small!.content).toMatchObject([{ arguments: { content: "one\ntwo" } }]);
	});

	it("shortens the long texts of an edit and leaves its path and shape", () => {
		const [, edit] = shown([
			user("edit"),
			assistant("", [
				{
					id: "e1",
					name: "edit",
					arguments: { path: "a.ts", edits: [{ oldText: "x", newText: lines(100) }] },
				},
			]),
			result("e1", "edit", "ok"),
			assistant("done"),
		]) as AssistantMessage[];
		const call = edit!.content[0] as unknown as { arguments: { path: string; edits: { newText: string }[] } };
		expect(call.arguments.path).toBe("a.ts");
		expect(call.arguments.edits[0]).toMatchObject({ oldText: "x" });
		expect(call.arguments.edits[0]!.newText).toContain(cutLinesText(85));
	});

	it("takes reasoning out, a message of reasoning alone goes whole", () => {
		const out = shown([
			user("hi"),
			assistant("", [], "only thoughts"),
			assistant("Hello.", [], "some thoughts"),
			user("again"),
			assistant("Yes.", [], "newest thoughts"),
		]);
		expect(out.map(messageText)).toEqual(["hi", "Hello.", "again", "Yes."]);
		expect(JSON.stringify(out)).not.toContain("some thoughts");
		expect(JSON.stringify(out)).toContain("newest thoughts");
	});

	it("never touches what the user and the model wrote, nor the newest step", () => {
		const long = lines(500);
		const messages = [
			user(long),
			assistant(long, [{ id: "c1", name: "bash", arguments: { command: "x" } }]),
			result("c1", "bash", long),
		];
		expect(shown(messages)).toEqual(messages);
		expect(shown([...messages, assistant("ok")]).slice(0, 2)).toEqual(messages.slice(0, 2));
	});

	it("shows the same output once and an opened skill whole", () => {
		const out = shown([
			user("go"),
			assistant("", [{ id: "a", name: "ability", arguments: { name: "pdf" } }]),
			result("a", "ability", lines(300)),
			assistant("", [{ id: "r1", name: "read", arguments: { path: "a" } }]),
			result("r1", "read", lines(100)),
			assistant("", [{ id: "r2", name: "read", arguments: { path: "a" } }]),
			result("r2", "read", lines(100)),
			assistant("done"),
		]);
		expect(messageText(out[2]!)).toBe(lines(300));
		expect(messageText(out[4]!)).toContain(cutLinesText(90));
		expect(messageText(out[6]!)).toBe("[the same as the earlier read output]");
	});

	it("replaces an older image by a note next to its path", () => {
		const [first] = shown([
			{
				role: "user",
				content: [
					{ type: "text", text: "[Attached image; its file: /home/x/a.png]" },
					{ type: "image", data: "zzz", mimeType: "image/png" },
				],
				timestamp: 1,
			},
			assistant("A cat."),
			user("thanks"),
			assistant("Welcome."),
		]);
		expect(first!.role === "user" && first!.content).toEqual([
			{ type: "text", text: "[Attached image; its file: /home/x/a.png]" },
			{ type: "text", text: "[image, not repeated here]" },
		]);
	});

	it("changes nothing the second time", () => {
		const messages = [
			user("go"),
			assistant("", [{ id: "w1", name: "write", arguments: { path: "a.ts", content: lines(120) } }], "hm"),
			result("w1", "write", lines(300, { 100: "Error: x" })),
			assistant("", [{ id: "c1", name: "bash", arguments: { command: "x".repeat(5000) } }]),
			result("c1", "bash", "y".repeat(90_000)),
			assistant("done"),
		];
		const once = itemsOf(shown(messages));
		expect(trimOlderSteps(once, stepBounds(once).newest).size).toBe(0);
	});
});

describe("where the steps start", () => {
	const step = (id: string): AgentMessage[] => [
		assistant("", [{ id, name: "bash", arguments: {} }]),
		result(id, "bash", "ok"),
	];

	it("keeps the last three steps of a long task", () => {
		const items = itemsOf([user("go"), ...step("1"), ...step("2"), ...step("3"), ...step("4"), ...step("5")]);
		expect(stepBounds(items)).toEqual({ newest: 9, kept: 5 });
	});

	it("never goes further back than the user's latest message", () => {
		const items = itemsOf([user("a"), ...step("1"), assistant("Done."), user("b"), ...step("2")]);
		expect(stepBounds(items)).toEqual({ newest: 5, kept: 4 });
	});

	it("keeps the newest step when the user wrote after it, and copes with no step at all", () => {
		expect(stepBounds(itemsOf([user("a"), ...step("1"), user("b")]))).toEqual({ newest: 1, kept: 1 });
		expect(stepBounds(itemsOf([user("a")]))).toEqual({ newest: 1, kept: 0 });
	});
});

describe("a chat on disk", () => {
	function chatOf(messages: AgentMessage[]): SessionManager {
		const manager = SessionManager.inMemory("/tmp");
		for (const message of messages) manager.appendMessage(message as never);
		return manager;
	}

	it("is measured once: mostly tool output is enough, mostly talk is not", () => {
		const outputs = chatOf([
			user("go"),
			assistant("", [{ id: "1", name: "bash", arguments: {} }]),
			result("1", "bash", lines(2000)),
			assistant("done"),
		]);
		expect(shortenChat(outputs.buildSessionProjection()).enough).toBe(true);
		const talk = chatOf([user(lines(2000)), assistant("fine"), user("and?"), assistant("done")]);
		expect(shortenChat(talk.buildSessionProjection())).toMatchObject({ enough: false, edits: new Map() });
	});

	it("measures what is there now, so an already shortened chat is not enough again", () => {
		const manager = chatOf([
			user("go"),
			assistant("", [{ id: "1", name: "bash", arguments: {} }]),
			result("1", "bash", lines(2000)),
			assistant("done"),
		]);
		for (const [id, edit] of shortenChat(manager.buildSessionProjection()).edits) manager.appendContextEdit(id, edit);
		const again = shortenChat(manager.buildSessionProjection());
		expect(again.enough).toBe(false);
		expect(again.edits.size).toBe(0);
		expect(manager.getEntries().filter((e) => e.type === "message")[2]).toMatchObject({
			message: { content: [{ text: lines(2000) }] },
		});
	});

	it("takes the newest step's reasoning only while the chat would stay over half full", () => {
		const thoughts = "one two three four ".repeat(2000);
		const manager = chatOf([
			user("go"),
			assistant("", [{ id: "1", name: "bash", arguments: {} }]),
			result("1", "bash", lines(2000)),
			assistant("done", [], thoughts),
		]);
		const room = shortenChat(manager.buildSessionProjection());
		shortenNewest(room, 0, 0, 100_000);
		expect(room.edits.has(room.items[3]!.id)).toBe(false);
		const full = shortenChat(manager.buildSessionProjection());
		shortenNewest(full, 0, 0, 16_000);
		expect(full.edits.get(full.items[3]!.id)).toEqual({ content: [{ type: "text", text: "done" }] });
	});
});

describe("the note in place of cut text", () => {
	it("is told apart from real content", () => {
		expect(hasCutNote(cutLinesText(1))).toBe(true);
		expect(hasCutNote(`head\n${cutLinesText(120)}\ntail`)).toBe(true);
		expect(hasCutNote("… and 12 lines cut from the film")).toBe(false);
		expect(hasCutNote("const cut = 3; // 3 lines cut")).toBe(false);
	});
});
