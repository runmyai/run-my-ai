import type { AgentMessage } from "@earendil-works/pi-agent-core";
import { completeSimple } from "@earendil-works/pi-ai/compat";
import { describe, expect, it } from "vitest";
import type { CompactionPreparation } from "../src/core/compaction/compaction.ts";
import { type CompactDetails, runOurCompaction, type Summarizer } from "../src/extensions/tokenwing/compaction.ts";

/**
 * A check against a real model, gated: needs RUNMYAI_COMPACT_PROBE pointing at a
 * local OpenAI-compatible engine with the real model loaded. Skipped in normal runs.
 */
const probeUrl = process.env.RUNMYAI_COMPACT_PROBE;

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
		provider: "local",
		model: "local",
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
function result(callId: string, text: string): AgentMessage {
	return {
		role: "toolResult",
		toolCallId: callId,
		toolName: "bash",
		content: [{ type: "text", text }],
		isError: false,
		timestamp: 3,
	} as unknown as AgentMessage;
}

function longChat(round: number): AgentMessage[] {
	const msgs: AgentMessage[] = [
		user("always deploy on Fridays after noon, and never push straight to main"),
		assistant("noted", [{ id: `c${round}1`, name: "bash", args: { command: "make build" } }]),
		result(`c${round}1`, "build ok"),
		user("the deploy script is at ops/deploy_friday.sh — check it before running anything"),
		assistant("reading it", [{ id: `c${round}2`, name: "read", args: { path: "ops/deploy_friday.sh" } }]),
		result(`c${round}2`, "#!/bin/sh\n# Friday deploy\nset -e\n./smoke.sh\n"),
		user("we decided to build with make build because plain npm fails in the box — remember that"),
		assistant("saved", [{ id: `c${round}3`, name: "bash", args: { command: "make build" } }]),
		result(`c${round}3`, "error: linker blew up at src/ringbuffer.c:412 (segfault in flush_ring)"),
		assistant("the failure is in src/ringbuffer.c line 412, in flush_ring"),
		user("fix the ringbuffer crash, then run the tests in test/ring_test.ts"),
		assistant("fixing", [{ id: `c${round}4`, name: "edit", args: { path: "src/ringbuffer.c" } }]),
		result(`c${round}4`, "+ fixed flush_ring guard\n- removed unsafe cast"),
	];
	// Filler turns so the trimmed part is well over the stop-rule ratio.
	for (let i = 0; i < 50; i++) {
		msgs.push(user(`filler question ${round}-${i} about module ${i}: summarize module ${i} in one line`));
		msgs.push(
			assistant(`module ${i} handles part ${i} of the pipeline`, [
				{ id: `f${round}-${i}`, name: "bash", args: { command: `ls module${i}` } },
			]),
		);
		msgs.push(result(`f${round}-${i}`, `module${i}: files a.ts b.ts (${i} tests)`));
	}
	return msgs;
}

function prep(messages: AgentMessage[], previousSummary?: string): CompactionPreparation {
	return {
		firstKeptEntryId: "kept-1",
		messagesToSummarize: messages,
		turnPrefixMessages: [],
		isSplitTurn: false,
		tokensBefore: 20000,
		previousSummary,
		fileOps: { read: new Set(), written: new Set(), edited: new Set() },
		settings: { enabled: true, reserveTokens: 16384, keepRecentTokens: 20000 },
	} as CompactionPreparation;
}

describe.skipIf(!probeUrl)("real-model compaction probe (spec check)", () => {
	it("keeps instructions and facts through two compactions, answerable by probes", async () => {
		const model = {
			id: "local",
			name: "local",
			api: "openai-completions",
			provider: "local",
			baseUrl: `${probeUrl}/v1`,
			reasoning: false,
			input: ["text"],
			cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
			contextWindow: 32768,
			maxTokens: 4096,
		} as never;
		const summarize: Summarizer = async (system, userText, signal) => {
			const response = await completeSimple(
				model,
				{
					systemPrompt: system,
					messages: [{ role: "user", content: [{ type: "text", text: userText }], timestamp: Date.now() }],
				} as never,
				{ signal, apiKey: "none", sessionId: "probe" } as never,
			);
			const text = response.content
				.filter((b): b is { type: "text"; text: string } => b.type === "text")
				.map((b) => b.text)
				.join("\n");
			return { text, usage: response.usage };
		};
		const ask = async (contextText: string, question: string): Promise<string> => {
			const r = await summarize(
				"Answer only from the notes. Be exact about paths, names and numbers.",
				`Notes:\n${contextText}\n\nQuestion: ${question}`,
			);
			return r.text;
		};

		const first = await runOurCompaction({
			preparation: prep(longChat(1)),
			archivePath: "/tmp/probe-archive.md",
			contextWindow: 32768,
			summarize,
		});
		expect(first.cancelled).toBe(false);
		if (first.cancelled) return;
		const summary1 = first.result.summary;
		expect(summary1).toContain("always deploy on Fridays after noon");

		const probes1 = await ask(
			summary1,
			"When may deploys happen, what is forbidden, which script deploys, and where was the linker error?",
		);
		expect(probes1.toLowerCase()).toContain("friday");
		expect(probes1).toContain("ops/deploy_friday.sh");
		expect(probes1).toContain("ringbuffer.c");

		// Second compaction: new messages only, carried part from the first.
		const details1: CompactDetails = first.result.details!;
		const second = await runOurCompaction({
			preparation: prep(longChat(2), summary1),
			previousDetails: details1,
			previousSummary: summary1,
			archivePath: "/tmp/probe-archive.md",
			contextWindow: 32768,
			summarize,
		});
		expect(second.cancelled).toBe(false);
		if (second.cancelled) return;
		const probes2 = await ask(
			second.result.summary,
			"When may deploys happen, what is forbidden, which script deploys, and where was the linker error?",
		);
		expect(probes2.toLowerCase()).toContain("friday");
		expect(probes2).toContain("ops/deploy_friday.sh");
		expect(probes2).toContain("ringbuffer.c");
	}, 900_000);
});
