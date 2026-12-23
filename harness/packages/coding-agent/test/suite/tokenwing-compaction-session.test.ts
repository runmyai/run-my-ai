import type { AgentTool } from "@earendil-works/pi-agent-core";
import {
	type AssistantMessage,
	type Context,
	fauxAssistantMessage,
	fauxToolCall,
	getCurrentTools,
} from "@earendil-works/pi-ai";
import { Type } from "typebox";
import { afterEach, describe, expect, it } from "vitest";
import type { ExtensionAPI } from "../../src/core/extensions/types.ts";
import { COMPACTION_TASK_TEXT } from "../../src/extensions/tokenwing/compaction.ts";
import tokenWingExtension from "../../src/extensions/tokenwing/index.ts";
import { cutLinesText, cutNoteRefusedText } from "../../src/extensions/tokenwing/trim.ts";
import { createHarness, getMessageText, getToolResult, type Harness } from "./harness.ts";

const rows = (n: number, word = "row"): string => Array.from({ length: n }, (_, i) => `${word} ${i} plain`).join("\n");

/** A tool whose output is as long as its call asks for. */
const printRows: AgentTool = {
	name: "print_rows",
	label: "Print rows",
	description: "Prints rows",
	parameters: Type.Object({ count: Type.Number() }),
	execute: async (_id, params) => ({
		content: [{ type: "text", text: rows((params as { count: number }).count) }],
		details: {},
	}),
};

const written: unknown[] = [];
const write: AgentTool = {
	name: "write",
	label: "Write",
	description: "Writes a file",
	parameters: Type.Object({ path: Type.String(), content: Type.String() }),
	execute: async (_id, params) => {
		written.push(params);
		return { content: [{ type: "text", text: "ok" }], details: {} };
	},
};

const printStep = (count: number, text = ""): AssistantMessage =>
	fauxAssistantMessage([...(text ? [{ type: "text" as const, text }] : []), fauxToolCall("print_rows", { count })], {
		stopReason: "toolUse",
	});

/** Our extension on the scripted model: everything but the provider that talks to a real engine. */
const extension = (pi: ExtensionAPI): void => tokenWingExtension({ ...pi, registerProvider: () => {} } as ExtensionAPI);

const harnesses: Harness[] = [];

async function chat(contextWindow: number): Promise<Harness> {
	const harness = await createHarness({
		provider: "tokenwing",
		models: [{ id: "local", contextWindow, maxTokens: contextWindow }],
		tools: [printRows, write],
		extensionFactories: [extension],
	});
	harnesses.push(harness);
	return harness;
}

const compactions = (harness: Harness) => harness.sessionManager.getEntries().filter((e) => e.type === "compaction");
const edits = (harness: Harness) => harness.sessionManager.getEntries().filter((e) => e.type === "context_edit");
const requestText = (context: Context): string => JSON.stringify(context.messages);

afterEach(() => {
	while (harnesses.length > 0) harnesses.pop()?.cleanup();
	written.length = 0;
});

describe("shortening a chat", () => {
	it("is the whole compaction when it makes enough room, and the file keeps every word", async () => {
		const harness = await chat(200_000);
		harness.setResponses([printStep(3000), fauxAssistantMessage("Printed.")]);
		await harness.session.prompt("print");
		const seen: string[] = [];
		harness.setResponses([
			(context) => {
				seen.push(requestText(context));
				return fauxAssistantMessage("Yes.");
			},
		]);
		await harness.session.compact();
		expect(compactions(harness)).toHaveLength(0);
		expect(edits(harness)).toHaveLength(1);
		const end = harness.eventsOfType("compaction_end").at(-1);
		expect([end?.aborted, end?.errorMessage]).toEqual([false, undefined]);

		await harness.session.prompt("still there?");
		expect(seen[0]).toContain("row 0 plain");
		expect(seen[0]).toContain(cutLinesText(2987));
		expect(seen[0]!.length).toBeLessThan(5000);
		const file = harness.sessionManager
			.getEntries()
			.find((e) => e.type === "message" && e.message.role === "toolResult");
		expect(getMessageText(file?.type === "message" && file.message)).toBe(rows(3000));
	});

	it("refuses a write that holds the note for cut text", async () => {
		const harness = await chat(200_000);
		harness.setResponses([
			fauxAssistantMessage(fauxToolCall("write", { path: "a", content: cutLinesText(120) }), {
				stopReason: "toolUse",
			}),
			fauxAssistantMessage(fauxToolCall("write", { path: "a", content: "real" }), { stopReason: "toolUse" }),
			(context) => {
				expect(requestText(context)).toContain(cutNoteRefusedText);
				return fauxAssistantMessage("Written.");
			},
		]);
		await harness.session.prompt("write it");
		expect(written).toEqual([{ path: "a", content: "real" }]);
		expect(getMessageText(getToolResult(harness, "write"))).toBe("ok");
	});
});

describe("when a chat compacts", () => {
	/** A step whose output fills [share] more of a context of 100,000 tokens, saying [text] first. */
	const step = (share: number, text = ""): AssistantMessage =>
		printStep(Math.round((share * 100_000 * 4) / 14.9), text);
	const reasons = (harness: Harness) => harness.eventsOfType("compaction_start").map((e) => e.reason);

	it("goes on past 85 % between silent steps, stops there after words, and carries the task on", async () => {
		const harness = await chat(100_000);
		harness.setResponses([
			step(0.6),
			step(0.28),
			() => {
				expect(harness.session.getContextUsage()?.percent).toBeGreaterThan(85);
				expect(reasons(harness)).toEqual([]);
				return step(0.01, "Halfway there.");
			},
			() => {
				expect(reasons(harness)).toEqual(["threshold"]);
				return fauxAssistantMessage("All done.");
			},
		]);
		await harness.session.prompt("a long task");
		expect(harness.getPendingResponseCount()).toBe(0);
		expect(getMessageText(harness.session.messages.at(-1))).toBe("All done.");
		expect(harness.eventsOfType("agent_end")).toHaveLength(1);
	});

	it("compacts at 95 % between any two steps", async () => {
		const harness = await chat(100_000);
		harness.setResponses([step(0.6), step(0.36), fauxAssistantMessage("Done.")]);
		await harness.session.prompt("a long task");
		expect(reasons(harness)).toEqual(["threshold"]);
		expect(getMessageText(harness.session.messages.at(-1))).toBe("Done.");
	});

	it("compacts at the pause after a compaction was asked for, without stopping the task", async () => {
		const harness = await chat(100_000);
		let asked: Promise<void> | undefined;
		harness.setResponses([
			step(0.3),
			() => {
				asked = harness.session.compactAtNextPause();
				return step(0.3);
			},
			() => {
				expect(reasons(harness)).toEqual(["manual"]);
				return fauxAssistantMessage("Done.");
			},
		]);
		await harness.session.prompt("a long task");
		await asked;
		expect(getMessageText(harness.session.messages.at(-1))).toBe("Done.");
		expect(edits(harness)).not.toHaveLength(0);
		expect(reasons(harness)).toEqual(["manual"]);
	});

	it("asked for during the last step, it runs before the reply ends; with no reply it runs at once", async () => {
		const harness = await chat(100_000);
		let asked: Promise<void> | undefined;
		harness.setResponses([
			step(0.3),
			() => {
				asked = harness.session.compactAtNextPause();
				return fauxAssistantMessage("Done.");
			},
		]);
		await harness.session.prompt("a task");
		await asked;
		expect(reasons(harness)).toEqual(["manual"]);
		harness.setResponses([step(0.3), fauxAssistantMessage("Again.")]);
		await harness.session.prompt("another");
		await harness.session.compactAtNextPause();
		expect(reasons(harness)).toEqual(["manual", "manual"]);
	});

	it("is dropped when the reply is paused before that pause came", async () => {
		const harness = await chat(100_000);
		let asked: Promise<void> | undefined;
		harness.setResponses([
			step(0.3),
			async (_context: Context, options: { signal?: AbortSignal } | undefined) => {
				asked = harness.session.compactAtNextPause();
				void harness.session.abort();
				await new Promise<void>((resolve) => {
					if (options?.signal?.aborted) resolve();
					else options?.signal?.addEventListener("abort", () => resolve());
				});
				return fauxAssistantMessage("Cut", { stopReason: "aborted" });
			},
		] as never);
		await harness.session.prompt("a task");
		await asked;
		expect(reasons(harness)).toEqual([]);
	});
});

describe("a summary", () => {
	const isSummaryCall = (context: Context): boolean =>
		requestText(context).includes(COMPACTION_TASK_TEXT.slice(0, 60));
	const talk = `${"Everyday words that nothing can shorten. ".repeat(1000)}`;

	it("is not written while the chat fills no more than 35 % of the context, however often it is compacted", async () => {
		for (const [contextWindow, summaries] of [
			[40_000, 0],
			[25_000, 1],
		] as const) {
			const harness = await chat(contextWindow);
			harness.setResponses([
				fauxAssistantMessage(talk),
				printStep(1),
				printStep(1),
				printStep(1),
				fauxAssistantMessage("Ok."),
			]);
			await harness.session.prompt("tell me");
			await harness.session.prompt("print");
			harness.setResponses([fauxAssistantMessage("Talked.")]);
			await harness.session.compact();
			expect(compactions(harness)).toHaveLength(summaries);
			if (summaries === 0) await harness.session.compact();
			expect(compactions(harness)).toHaveLength(summaries);
		}
	});

	it("goes by the engine's count where the estimate is far too low", async () => {
		const harness = await chat(40_000);
		const counted = { input: 30_000, output: 10, cacheRead: 0, cacheWrite: 0, totalTokens: 30_010 };
		const last = fauxAssistantMessage("Ok.");
		harness.setResponses([fauxAssistantMessage(talk), printStep(1), printStep(1), printStep(1), last]);
		await harness.session.prompt("tell me");
		await harness.session.prompt("print");
		const kept = harness.session.messages.at(-1);
		if (kept?.role === "assistant") Object.assign(kept.usage, counted);
		harness.setResponses([fauxAssistantMessage("Talked.")]);
		await harness.session.compact();
		expect(compactions(harness)).toHaveLength(1);
	});

	it("is written when shortening is not enough, and the last three steps stay beside it", async () => {
		const harness = await chat(25_000);
		harness.setResponses([
			fauxAssistantMessage(talk),
			printStep(1),
			printStep(400),
			printStep(400),
			fauxAssistantMessage("Printed."),
		]);
		await harness.session.prompt("tell me");
		await harness.session.prompt("print");
		const seen: string[] = [];
		harness.setResponses([
			(context) => {
				expect(isSummaryCall(context)).toBe(true);
				return fauxAssistantMessage("USER: be brief\nTalked.");
			},
			(context) => {
				seen.push(requestText(context));
				return fauxAssistantMessage(talk);
			},
			fauxAssistantMessage("Two."),
		]);
		await harness.session.compact();
		expect(compactions(harness)).toHaveLength(1);
		const roles = harness.session.messages.filter((m) => m.role !== "system").map((m) => m.role);
		expect(roles).toEqual(["compactionSummary", "assistant", "toolResult", "assistant", "toolResult", "assistant"]);

		await harness.session.prompt("go on");
		expect(seen[0]).toContain("1 USER: be brief");
		expect(seen[0]).toContain(cutLinesText(387));
		expect(seen[0]).not.toContain("Everyday words");

		// The second one keeps the first one's rule and section although the model writes neither.
		await harness.session.prompt("and on");
		harness.setResponses([fauxAssistantMessage("Talked more.")]);
		await harness.session.compact();
		const latest = compactions(harness).at(-1);
		expect(latest?.type === "compaction" && latest.summary).toMatch(/1 USER: be brief\n2 Talked\.\n3 Talked more\./);
	});

	it("that fails twice leaves the shortened chat, says why, and the task goes on", async () => {
		const harness = await chat(100_000);
		harness.setResponses([fauxAssistantMessage("word ".repeat(40_000)), printStep(13_000)]);
		harness.appendResponses([
			fauxAssistantMessage(""),
			fauxAssistantMessage(""),
			(context) => {
				expect(isSummaryCall(context)).toBe(false);
				return printStep(1);
			},
			fauxAssistantMessage("Done."),
		]);
		await harness.session.prompt("talk");
		await harness.session.prompt("a long task");
		expect(getMessageText(harness.session.messages.at(-1))).toBe("Done.");
		expect(harness.getPendingResponseCount()).toBe(0);
		expect(compactions(harness)).toHaveLength(0);
		const failed = harness.sessionManager
			.getEntries()
			.flatMap((e) => (e.type === "custom" && e.customType === "runmyai-compact-failed" ? [e.data] : []));
		expect(failed).toEqual([{ reason: "the model returned nothing" }]);
	});
});

describe("a context that fills up", () => {
	const tooBig = (): AssistantMessage =>
		fauxAssistantMessage("", {
			stopReason: "error",
			errorMessage: "request (120000 tokens) exceeds the available context size (100000 tokens), try increasing it",
		});
	const cutOff = (): AssistantMessage => fauxAssistantMessage("A long rep", { stopReason: "length" });
	const contextFullNotes = (harness: Harness) =>
		harness.sessionManager.getEntries().filter((e) => e.type === "custom" && e.customType === "runmyai-compact-stop");

	it("compacts and does the failed step once more", async () => {
		const harness = await chat(100_000);
		harness.setResponses([printStep(3000), printStep(3000), tooBig(), fauxAssistantMessage("Done.")]);
		await harness.session.prompt("a long task");
		expect(harness.eventsOfType("compaction_start").map((e) => e.reason)).toEqual(["overflow"]);
		expect(getMessageText(harness.session.messages.at(-1))).toBe("Done.");
		expect(contextFullNotes(harness)).toHaveLength(0);
	});

	it("stops when it still does not fit, without leaving messages out", async () => {
		const harness = await chat(100_000);
		harness.setResponses([printStep(3000), printStep(3000), tooBig(), tooBig(), fauxAssistantMessage("not reached")]);
		await harness.session.prompt("a long task");
		expect(harness.getPendingResponseCount()).toBe(1);
		const ends = harness.eventsOfType("agent_end");
		const last = ends.at(-1)!.messages.findLast((m) => m.role === "assistant");
		expect(last?.role === "assistant" && last.errorMessage).toContain("exceeds the available context size");
	});

	it("writes a cut-off reply once more, and says so when it is cut off again", async () => {
		const harness = await chat(100_000);
		harness.setResponses([printStep(3000), printStep(1), cutOff(), fauxAssistantMessage("Whole.")]);
		await harness.session.prompt("a long task");
		expect(getMessageText(harness.session.messages.at(-1))).toBe("Whole.");
		expect(contextFullNotes(harness)).toHaveLength(0);

		harness.setResponses([printStep(3000), printStep(1), cutOff(), cutOff()]);
		await harness.session.prompt("another");
		expect(contextFullNotes(harness)).toHaveLength(1);
	});
});

describe("searching the original chat", () => {
	const toolNames = (context: Context): string[] => getCurrentTools(context.messages).map((tool) => tool.name);

	it("is offered from the first compaction on, and brings back what was cut", async () => {
		const harness = await chat(200_000);
		const offered: boolean[] = [];
		const seen: string[] = [];
		const look = (context: Context): void => {
			offered.push(toolNames(context).includes("chat_search"));
			seen.push(requestText(context));
		};
		harness.setResponses([
			(context) => {
				look(context);
				return printStep(3000);
			},
			fauxAssistantMessage("Printed."),
		]);
		await harness.session.prompt("print");
		await harness.session.compact();
		harness.setResponses([
			(context) => {
				look(context);
				return fauxAssistantMessage(fauxToolCall("chat_search", { query: "row 1234" }), { stopReason: "toolUse" });
			},
			(context) => {
				look(context);
				return fauxAssistantMessage("Found.");
			},
		]);
		await harness.session.prompt("what was row 1234?");
		expect(offered).toEqual([false, true, true]);
		expect(seen[1]).not.toContain("row 1234 plain");
		expect(seen[2]).toContain("print_rows output (3000 lines)");
		expect(seen[2]).toContain("1235: row 1234 plain");
	});
});
