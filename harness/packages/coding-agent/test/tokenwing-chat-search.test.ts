import type { AgentMessage } from "@earendil-works/pi-agent-core";
import { fauxAssistantMessage, fauxThinking, fauxToolCall } from "@earendil-works/pi-ai";
import { describe, expect, it } from "vitest";
import { SessionManager } from "../src/core/session-manager.ts";
import { type ChatPiece, hiddenPieces, openPiece, searchPieces } from "../src/extensions/tokenwing/chat-search.ts";

const piece = (number: number, text: string): ChatPiece => ({ number, from: "user", lines: text.split("\n") });
const user = (text: string): AgentMessage => ({ role: "user", content: text, timestamp: 1 }) as AgentMessage;
const output = (toolName: string, text: string): AgentMessage =>
	({
		role: "toolResult",
		toolCallId: "c",
		toolName,
		content: [{ type: "text", text }],
		isError: false,
		timestamp: 1,
	}) as AgentMessage;

describe("the pieces that can be searched", () => {
	it("are the summarised and shortened messages, as they were, numbered by their place in the chat", () => {
		const manager = SessionManager.inMemory();
		const append = (message: AgentMessage) => manager.appendMessage(message as never);
		append(user("first"));
		append(
			fauxAssistantMessage([fauxThinking("hmm"), fauxToolCall("bash", { command: "ls", n: 2 })], {
				stopReason: "toolUse",
			}),
		);
		append(output("chat_search", "an old search"));
		const kept = append(output("bash", "long original"));
		append(user("last"));
		manager.appendContextEdit(kept, { content: [{ type: "text", text: "short" }] });
		expect(hiddenPieces(manager).map((p) => p.number)).toEqual([4]);
		manager.appendCompaction("summary", kept, 100);
		expect(hiddenPieces(manager)).toEqual([
			{ number: 1, from: "user", lines: ["first"] },
			{ number: 2, from: "assistant", lines: ["[Reasoning]", "hmm", "", "[Called bash]", "command: ls", "n: 2"] },
			{ number: 4, from: "bash output", lines: ["long original"] },
		]);
	});
});

describe("searching", () => {
	const pieces = [
		piece(1, "Use the red door.\nIt is open."),
		piece(2, "a door\nthat is red"),
		piece(3, "only a door"),
		piece(4, `${"x".repeat(900)} The Red  Door ${"y".repeat(900)}`),
	];

	it("puts the exact phrase first, then every word anywhere, and leaves the rest out", () => {
		const found = searchPieces(pieces, "red door");
		expect([...found.matchAll(/^#(\d+)/gm)].map((m) => m[1])).toEqual(["4", "1", "2"]);
		expect(found).toContain("#1 user (2 lines)\n  1: Use the red door.");
	});

	it("shows only the part of a long line around the match", () => {
		const line = searchPieces([pieces[3]!], "red").split("\n")[1]!;
		expect(line).toContain("The Red  Door");
		expect(line.length).toBeLessThan(260);
	});

	it("falls back to the pieces with the most words, and says when nothing matches", () => {
		expect(searchPieces(pieces, "door knob")).toContain("#3 user");
		expect(searchPieces(pieces, "window")).toBe('Nothing earlier in this chat matches "window".');
	});

	it("says how many more pieces match", () => {
		const many = Array.from({ length: 11 }, (_, i) => piece(i + 1, "same words"));
		expect(searchPieces(many, "same words")).toContain("3 more pieces match");
	});
});

describe("opening a piece", () => {
	it("reads it part by part to its end", () => {
		const long = piece(7, Array.from({ length: 3000 }, (_, i) => `line ${i + 1}`).join("\n"));
		const first = openPiece(long, 1);
		const next = Number(/from_line (\d+)/.exec(first)![1]);
		expect(first).toContain(`line ${next - 1}\n`);
		expect(openPiece(long, next)).toContain(`#7 user\nline ${next}\n`);
		expect(openPiece(long, 99_999)).toBe("#7 user\nline 3000");
	});

	it("reaches every part of one very long line", () => {
		const manager = SessionManager.inMemory();
		manager.appendMessage(user(`${"a".repeat(30_000)}END`) as never);
		const last = manager.appendMessage(user("next") as never);
		manager.appendCompaction("summary", last, 100);
		const [long] = hiddenPieces(manager);
		expect(openPiece(long!, 16)).toContain("END");
	});
});
