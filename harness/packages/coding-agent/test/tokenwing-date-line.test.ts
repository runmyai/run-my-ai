import { describe, expect, it } from "vitest";
import type { SessionEntry } from "../src/core/session-manager.ts";
import { dateLineText, insertDateLines } from "../src/extensions/tokenwing/date-line.ts";
import { tokenWingEngineEntryType } from "../src/extensions/tokenwing/engine-state.ts";

const day = (d: number, h = 10) => new Date(2026, 11, d, h).getTime();
const user = (ts: number) => ({ role: "user", content: [{ type: "text", text: `q${ts}` }], timestamp: ts });
const reply = (ts: number) => ({ role: "assistant", content: [{ type: "text", text: "a" }], timestamp: ts });
const msgEntry = (id: string, message: { timestamp: number }) => ({ id, type: "message", message, timestamp: "" });
const engine = (modelName: string) => ({
	id: `e-${modelName}`,
	type: "custom",
	customType: tokenWingEngineEntryType,
	data: { modelName },
});
const lines = (out: readonly unknown[]) =>
	(out as Array<{ role: string; customType?: string; content: unknown }>)
		.filter((m) => m.customType === "runmyai-date")
		.map((m) => String(m.content));

function run(entries: unknown[]) {
	const messages = (entries as Array<{ type: string; message?: unknown }>)
		.filter((e) => e.type === "message")
		.map((e) => e.message) as never[];
	return insertDateLines(messages, entries as unknown as SessionEntry[]);
}

describe("the date / system / model line", () => {
	it("has the exact wording", () => {
		expect(dateLineText(new Date(2026, 11, 16, 9), "Linux", "Qwen3.8 Flash Next")).toBe(
			"Date: Wednesday, 16 December 2026 · System: Linux · Model: Qwen3.8 Flash Next",
		);
	});

	it("puts one line before the first user message and none before a second one the same day", () => {
		const out = run([
			engine("M1"),
			msgEntry("1", user(day(16))),
			msgEntry("2", reply(day(16))),
			msgEntry("3", user(day(16, 12))),
		]);
		expect(lines(out)).toHaveLength(1);
		expect((out[0] as { customType?: string }).customType).toBe("runmyai-date");
		expect(lines(out)[0]).toContain("Date: Wednesday, 16 December 2026");
		expect(lines(out)[0]).toContain("Model: M1");
	});

	it("adds a new line when the day changes", () => {
		const out = run([engine("M1"), msgEntry("1", user(day(16))), msgEntry("2", user(day(17)))]);
		expect(lines(out)).toHaveLength(2);
		expect(lines(out)[1]).toContain("Thursday, 17 December 2026");
		expect((out[2] as { customType?: string }).customType).toBe("runmyai-date");
	});

	it("adds a new line when the model changes", () => {
		const out = run([engine("M1"), msgEntry("1", user(day(16))), engine("M2"), msgEntry("2", user(day(16, 12)))]);
		expect(lines(out)).toHaveLength(2);
		expect(lines(out)[1]).toContain("Model: M2");
	});

	it("gives byte-identical messages on every call", () => {
		const entries = [engine("M1"), msgEntry("1", user(day(16))), msgEntry("2", user(day(17)))];
		expect(JSON.stringify(run(entries))).toBe(JSON.stringify(run(entries)));
	});
});
