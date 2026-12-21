import { describe, expect, it } from "vitest";
import { clampThinkingLevel, getSupportedThinkingLevels } from "../src/models.ts";
import { customCompletionsModel } from "./custom-model.ts";

describe("getSupportedThinkingLevels", () => {
	it("supports only off for non-reasoning models", () => {
		const model = customCompletionsModel({ reasoning: false });
		expect(getSupportedThinkingLevels(model)).toEqual(["off"]);
	});

	it("excludes xhigh and max when the model has no thinking level map", () => {
		const model = customCompletionsModel({ reasoning: true });
		expect(getSupportedThinkingLevels(model)).toEqual(["off", "minimal", "low", "medium", "high"]);
	});

	it("includes xhigh and max when the map names them", () => {
		const model = customCompletionsModel({
			reasoning: true,
			thinkingLevelMap: { xhigh: "xhigh", max: "max" },
		});
		expect(getSupportedThinkingLevels(model)).toEqual(["off", "minimal", "low", "medium", "high", "xhigh", "max"]);
	});

	it("excludes levels mapped to null", () => {
		const model = customCompletionsModel({
			reasoning: true,
			thinkingLevelMap: { off: null, minimal: null, low: null, medium: null, high: "high", xhigh: null, max: null },
		});
		expect(getSupportedThinkingLevels(model)).toEqual(["high"]);
	});

	it("excludes off when the map disables it but keeps level holes", () => {
		const model = customCompletionsModel({
			reasoning: true,
			thinkingLevelMap: {
				off: null,
				minimal: null,
				low: "low",
				medium: null,
				high: "high",
				xhigh: null,
				max: "max",
			},
		});
		expect(getSupportedThinkingLevels(model)).toEqual(["low", "high", "max"]);
	});

	it("includes off when unmapped and only the mapped levels above high", () => {
		const model = customCompletionsModel({
			reasoning: true,
			thinkingLevelMap: { xhigh: "xhigh", max: null },
		});
		expect(getSupportedThinkingLevels(model)).toEqual(["off", "minimal", "low", "medium", "high", "xhigh"]);
	});
});

describe("clampThinkingLevel", () => {
	it("keeps a supported level", () => {
		const model = customCompletionsModel({ reasoning: true, thinkingLevelMap: { xhigh: "xhigh", max: "max" } });
		expect(clampThinkingLevel(model, "xhigh")).toBe("xhigh");
	});

	it("clamps xhigh and max down to high when they are unsupported", () => {
		const model = customCompletionsModel({ reasoning: true });
		expect(clampThinkingLevel(model, "xhigh")).toBe("high");
		expect(clampThinkingLevel(model, "max")).toBe("high");
	});

	it("clamps to the next supported level above a hole", () => {
		const model = customCompletionsModel({
			reasoning: true,
			thinkingLevelMap: {
				off: null,
				minimal: null,
				low: "low",
				medium: null,
				high: "high",
				xhigh: null,
				max: "max",
			},
		});
		expect(clampThinkingLevel(model, "off")).toBe("low");
		expect(clampThinkingLevel(model, "medium")).toBe("high");
		expect(clampThinkingLevel(model, "xhigh")).toBe("max");
	});

	it("clamps any level to off for non-reasoning models", () => {
		const model = customCompletionsModel({ reasoning: false });
		expect(clampThinkingLevel(model, "high")).toBe("off");
	});
});
