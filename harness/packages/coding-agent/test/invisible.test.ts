import type { Context } from "@earendil-works/pi-ai";
import { describe, expect, it } from "vitest";
import { cleanInvisible, stripInvisible } from "../src/extensions/tokenwing/invisible.ts";

describe("invisible characters", () => {
	it("removes zero-width spaces, bidi overrides and tag characters; keeps joiners and ordinary text", () => {
		expect(stripInvisible("a​b‮c⁦d\u{E0041}\u{E007F}e﻿f⁠g")).toBe("abcdefg");
		// A family emoji (zero-width joiners) and a word with a non-joiner stay whole.
		expect(stripInvisible("👨‍👩‍👧 می‌خواهم")).toBe("👨‍👩‍👧 می‌خواهم");
		expect(stripInvisible("plain text")).toBe("plain text");
	});

	it("cleans the system text, system messages, tool descriptions and tool results, never the user's or the model's words", () => {
		const context: Context = {
			systemPrompt: "notes​ here",
			messages: [
				{ role: "system", content: "skill‮ list", sections: { a: "x⁦y", b: null }, timestamp: 1 },
				{ role: "user", content: "my​ words", timestamp: 2 },
				{
					role: "toolResult",
					toolCallId: "c1",
					toolName: "read",
					content: [{ type: "text", text: "file\u{E0049} text" }],
					isError: false,
					timestamp: 3,
				},
			],
			tools: [{ name: "read", description: "Reads​ a file", parameters: {} }],
		};
		const cleaned = cleanInvisible(context);
		expect(cleaned.systemPrompt).toBe("notes here");
		expect(cleaned.messages[0]).toMatchObject({ content: "skill list", sections: { a: "xy", b: null } });
		expect(cleaned.messages[1]).toBe(context.messages[1]);
		expect(cleaned.messages[2]).toMatchObject({ content: [{ type: "text", text: "file text" }] });
		expect(cleaned.tools?.[0]?.description).toBe("Reads a file");
		// The same input gives the same output (the engine's saved memory of the chat stays valid).
		expect(cleanInvisible(context)).toEqual(cleaned);
	});
});
