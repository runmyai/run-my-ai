import type { AgentMessage } from "@earendil-works/pi-agent-core";
import { describe, expect, it } from "vitest";
import type { CompactionPreparation } from "../src/core/compaction/compaction.ts";
import {
	type CompactDetails,
	cheapTrimMessages,
	checkSummary,
	extractInstructions,
	mechanicalSummary,
	renderArchive,
	runOurCompaction,
	type Summarizer,
} from "../src/extensions/tokenwing/compaction.ts";

function user(text: string): AgentMessage {
	return { role: "user", content: [{ type: "text", text }], timestamp: 1 } as AgentMessage;
}
function assistant(
	text: string,
	toolCalls: { id: string; name: string; args: Record<string, unknown> }[] = [],
): AgentMessage {
	return {
		role: "assistant",
		content: [
			{ type: "text", text },
			...toolCalls.map((c) => ({ type: "toolCall", id: c.id, name: c.name, arguments: c.args })),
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
		stopReason: "stop",
		timestamp: 2,
	} as AgentMessage;
}
function result(callId: string, text: string, isError = false): AgentMessage {
	return {
		role: "toolResult",
		toolCallId: callId,
		toolName: "bash",
		content: [{ type: "text", text }],
		isError,
		timestamp: 3,
	} as unknown as AgentMessage;
}
function blockText(message: AgentMessage): string {
	return ((message as { content?: unknown }).content as Array<{ text: string }>)[0]!.text;
}

function prep(messages: AgentMessage[]): CompactionPreparation {
	return {
		firstKeptEntryId: "kept-1",
		messagesToSummarize: messages,
		turnPrefixMessages: [],
		isSplitTurn: false,
		tokensBefore: 10000,
		fileOps: { read: new Set(), written: new Set(), edited: new Set() },
		settings: { enabled: true, reserveTokens: 16384, keepRecentTokens: 20000 },
	} as CompactionPreparation;
}

const longOutput = Array.from({ length: 60 }, (_, i) => `line ${i} filler`).join("\n");

function baseMessages(): AgentMessage[] {
	return [
		user("always deploy on Fridays after noon"),
		assistant("ok", [{ id: "c1", name: "bash", args: { command: "make build" } }]),
		result("c1", "built fine"),
		assistant("finished the build step"),
	];
}

describe("cheap trim", () => {
	it("keeps head, tail and later-used lines of a long output, with the cut marker", () => {
		const messages = [
			user("please look at the specialtripline in the output"),
			assistant("running", [{ id: "c1", name: "bash", args: { command: "x" } }]),
			result("c1", longOutput.replace("line 30 filler", "the specialtripline is here")),
			assistant("done"),
		];
		const trimmed = cheapTrimMessages(messages);
		const text = blockText(trimmed[2]!);
		expect(text).toContain("line 0 filler");
		expect(text).toContain("line 59 filler");
		expect(text).toContain("the specialtripline is here");
		expect(text).toContain("lines cut, full output in the archive");
		expect(text.split("\n").length).toBeLessThan(20);
	});

	it("shortens writes and edits, collapses repeats, drops thinking and images", () => {
		const messages = [
			user("do it"),
			assistant("working", [{ id: "w1", name: "write", args: { path: "a.ts" } }]),
			result("w1", "ok"),
			assistant("again", [{ id: "w2", name: "write", args: { path: "a.ts" } }]),
			result("w2", "ok"),
			{
				role: "assistant",
				content: [
					{ type: "thinking", thinking: "secret reasoning" },
					{ type: "text", text: "hi" },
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
				stopReason: "stop",
				timestamp: 4,
			} as AgentMessage,
			{
				role: "user",
				content: [{ type: "image", data: "zzz", mimeType: "image/png" }],
				timestamp: 5,
			} as unknown as AgentMessage,
		];
		const trimmed = cheapTrimMessages(messages);
		expect(blockText(trimmed[2]!)).toBe("wrote a.ts (1 line)");
		expect(blockText(trimmed[4]!)).toContain("Same as before");
		const thinkingMsg = trimmed[5]!;
		expect(JSON.stringify(thinkingMsg)).not.toContain("secret reasoning");
		const imgMsg = trimmed[6]!;
		expect(JSON.stringify(imgMsg)).toContain("[image in the archive]");
	});
});

describe("stop rule (mechanical summary, no model call)", () => {
	it("uses the mechanical summary when the trim already shrank the part past 70%", async () => {
		let calls = 0;
		const summarize: Summarizer = async () => {
			calls++;
			return { text: "should not be called" };
		};
		const messages = [
			user("always keep the file in src/app.ts"),
			assistant("writing", [{ id: "w1", name: "write", args: { path: "src/app.ts" } }]),
			result("w1", longOutput),
			assistant("done"),
		];
		const outcome = await runOurCompaction({
			preparation: prep(messages),
			archivePath: "/chat/archive.md",
			contextWindow: 100000,
			summarize,
		});
		expect(calls).toBe(0);
		expect(outcome.cancelled).toBe(false);
		if (!outcome.cancelled) {
			expect(outcome.result.summary).toContain("always keep the file in src/app.ts");
			expect(outcome.result.summary).toContain("§1");
			expect(outcome.result.details!.items.some((i) => i.kind === "instruction")).toBe(true);
			expect(outcome.result.details!.chapters).toHaveLength(1);
		}
	});
});

describe("summary call + details check", () => {
	it("accepts a summary that carries the instruction and kept items verbatim", async () => {
		const summarize: Summarizer = async () =>
			({
				text: [
					"## Kept",
					"ITEM instruction always deploy on Fridays after noon",
					"ITEM decision Build with make build because plain npm fails in the box",
					"",
					"## §1 First task",
					"## Open",
					"- deploy on Friday",
				].join("\n"),
			}) as never;
		const outcome = await runOurCompaction({
			preparation: prep(baseMessages()),
			archivePath: "/chat/archive.md",
			contextWindow: 100000,
			summarize: summarize as Summarizer,
		});
		expect(outcome.cancelled).toBe(false);
		if (!outcome.cancelled) {
			expect(outcome.result.summary).toContain("The earlier part of this chat was compacted");
			expect(outcome.result.details!.items.map((i) => i.kind)).toContain("decision");
			expect(outcome.result.firstKeptEntryId).toBe("kept-1");
		}
	});

	it("retries once with the missing list, then cancels", async () => {
		let calls = 0;
		const summarize: Summarizer = async (_s, userText) => {
			calls++;
			if (calls === 1) return { text: "## §1 x\nnothing kept" } as never;
			expect(userText).toContain("instruction missing");
			return { text: "## Kept\nITEM instruction always deploy on Fridays after noon\n\n## §1 x" } as never;
		};
		const outcome = await runOurCompaction({
			preparation: prep(baseMessages()),
			archivePath: "/chat/archive.md",
			contextWindow: 100000,
			summarize: summarize as Summarizer,
		});
		expect(calls).toBe(2);
		expect(outcome.cancelled).toBe(false);
	});

	it("cancels after two bad summaries", async () => {
		const summarize: Summarizer = async () => ({ text: "nope" }) as never;
		const outcome = await runOurCompaction({
			preparation: prep(baseMessages()),
			archivePath: "/chat/archive.md",
			contextWindow: 100000,
			summarize: summarize as Summarizer,
		});
		expect(outcome.cancelled).toBe(true);
	});
});

describe("condensing", () => {
	it("keeps the previous carried part when condensing drops an in-force item", async () => {
		const previousDetails: CompactDetails = {
			version: 1,
			items: [{ id: "K1", kind: "instruction", text: "always deploy on Fridays after noon", inForce: true }],
			chapters: [{ id: "§1", heading: "h" }],
			nextItem: 2,
			nextChapter: 2,
			ineffectiveStreak: 0,
		};
		const seen: string[] = [];
		const summarize: Summarizer = async (_s, userText) => {
			seen.push(userText);
			if (userText.includes("Shrink these compacting notes")) return { text: "## §1 g" } as never;
			return { text: "## Kept\nITEM instruction always deploy on Fridays after noon\n\n## §2 x" } as never;
		};
		const outcome = await runOurCompaction({
			preparation: { ...prep(baseMessages()), previousSummary: `PREV ${"x".repeat(120000)}` },
			previousDetails,
			previousSummary: `PREV ${"x".repeat(120000)}`,
			archivePath: "/chat/archive.md",
			contextWindow: 100000,
			summarize: summarize as Summarizer,
		});
		expect(outcome.cancelled).toBe(false);
		// The condensing call saw only the carried part, never the raw messages.
		expect(seen[0]).toContain("PREV");
		expect(seen[0]).not.toContain("built fine");
		if (!outcome.cancelled) {
			expect(outcome.result.details!.items[0]!.text).toBe("always deploy on Fridays after noon");
		}
	});
});

describe("helpers", () => {
	it("extracts standing instructions only", () => {
		const found = extractInstructions([
			user("hello there, how are you today?"),
			user("always run the tests before pushing, please"),
		]);
		expect(found).toEqual(["always run the tests before pushing, please"]);
	});

	it("checks verbatim presence", () => {
		expect(
			checkSummary({ summary: "has always deploy here", instructions: ["always deploy"], items: [], chapters: [] }),
		).toEqual([]);
		expect(
			checkSummary({
				summary: "nope",
				instructions: ["always deploy"],
				items: [],
				chapters: [{ id: "§9", heading: "h" }],
			}).length,
		).toBe(2);
	});

	it("mechanical summary numbers chapters from the given start", () => {
		const { text, chapters } = mechanicalSummary({
			trimmed: [user("first ask"), assistant("answer one")],
			instructions: [],
			headerLine: "HDR",
			firstChapter: 5,
		});
		expect(chapters).toEqual([{ id: "§5", heading: "first ask" }]);
		expect(text).toContain("## §5 first ask");
	});

	it("renders the archive with § headings per user turn", () => {
		const entries = [
			{ type: "message", id: "e1", parentId: null, timestamp: "t", message: user("first question") },
			{ type: "message", id: "e2", parentId: "e1", timestamp: "t", message: assistant("first answer") },
			{ type: "message", id: "e3", parentId: "e2", timestamp: "t", message: user("second question") },
		] as never;
		const text = renderArchive(entries);
		expect(text).toContain("## §1 first question");
		expect(text).toContain("## §2 second question");
		expect(text).toContain("[Assistant]: first answer");
	});
});

describe("audit round I fixes", () => {
	const shrinkable = () => [
		user("always deploy on Fridays after noon"),
		assistant("writing", [{ id: "w1", name: "write", args: { path: "src/app.ts" } }]),
		result("w1", longOutput),
		assistant("done"),
	];

	it("I-1: the stop-rule path carries the previous part forward (and fires on repeats)", async () => {
		let calls = 0;
		const summarize: Summarizer = async () => {
			calls++;
			return { text: "unused" } as never;
		};
		const previousDetails: CompactDetails = {
			version: 1,
			items: [
				{ id: "K7", kind: "decision", text: "Build with make build because npm fails in the box", inForce: true },
			],
			chapters: [{ id: "§1", heading: "old" }],
			nextItem: 8,
			nextChapter: 2,
			ineffectiveStreak: 0,
		};
		const outcome = await runOurCompaction({
			preparation: prep(shrinkable()),
			previousDetails,
			previousSummary:
				"## Kept\nITEM decision Build with make build because npm fails in the box\n\n## §1 old\nolder gist",
			archivePath: "/chat/archive.md",
			contextWindow: 100000,
			summarize: summarize as Summarizer,
		});
		expect(calls).toBe(0); // stop rule must fire without a model call
		expect(outcome.cancelled).toBe(false);
		if (!outcome.cancelled) {
			expect(outcome.result.summary).toContain("Build with make build because npm fails in the box");
			expect(outcome.result.summary).toContain("older gist");
			const kept = outcome.result.details!.items.find((i) => i.id === "K7");
			expect(kept?.inForce).toBe(true);
		}
	});

	it("I-2: a summary dropping a previous decision fails the check and cancels after retry", async () => {
		const previousDetails: CompactDetails = {
			version: 1,
			items: [
				{ id: "K3", kind: "decision", text: "Build with make build because npm fails in the box", inForce: true },
			],
			chapters: [],
			nextItem: 4,
			nextChapter: 1,
			ineffectiveStreak: 0,
		};
		const summarize: Summarizer = async () =>
			({ text: "## Kept\nITEM instruction always deploy on Fridays after noon\n\n## §1 x" }) as never;
		const outcome = await runOurCompaction({
			preparation: prep(baseMessages()),
			previousDetails,
			previousSummary: "## Kept\nITEM decision Build with make build because npm fails in the box",
			archivePath: "/chat/archive.md",
			contextWindow: 100000,
			summarize: summarize as Summarizer,
		});
		expect(outcome.cancelled).toBe(true);
	});

	it("I-3: a replaced decision flips the old item out of force", async () => {
		const previousDetails: CompactDetails = {
			version: 1,
			items: [
				{ id: "K3", kind: "decision", text: "Build with make build because npm fails in the box", inForce: true },
			],
			chapters: [],
			nextItem: 4,
			nextChapter: 1,
			ineffectiveStreak: 0,
		};
		const summarize: Summarizer = async () =>
			({
				text: [
					"## Kept",
					"ITEM instruction always deploy on Fridays after noon",
					"ITEM decision replaced: Build with make build because npm fails in the box — use npm now that the box works",
					"",
					"## §1 x",
				].join("\n"),
			}) as never;
		const outcome = await runOurCompaction({
			preparation: prep(baseMessages()),
			previousDetails,
			previousSummary: "## Kept\nITEM decision Build with make build because npm fails in the box",
			archivePath: "/chat/archive.md",
			contextWindow: 100000,
			summarize: summarize as Summarizer,
		});
		expect(outcome.cancelled).toBe(false);
		if (!outcome.cancelled) {
			const old = outcome.result.details!.items.find((i) => i.id === "K3");
			expect(old?.inForce).toBe(false);
		}
	});

	it("I-4a: weak markers and long pastes are not promoted to instructions", () => {
		const found = extractInstructions([
			user("keep the tests passing please, they are important"),
			user("only the admins can see this dashboard page"),
			user("never push straight to main"),
			user(`long paste ${"word ".repeat(200)}only here`),
		]);
		expect(found).toEqual(["never push straight to main"]);
	});
});
