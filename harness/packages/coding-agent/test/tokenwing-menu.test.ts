import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import type { ExtensionAPI } from "../src/core/extensions/types.ts";
import tokenWingExtension from "../src/extensions/tokenwing/index.ts";
import {
	buildMenuItems,
	findMenuItems,
	type MenuItem,
	makeToolLine,
	menuBudgetTokens,
} from "../src/extensions/tokenwing/menu.ts";
import { setDisabledSkills } from "../src/extensions/tokenwing/skills.ts";

/** The registered ability tool's execute, as the fake extension captures it. */
type AbilityExecute = (
	id: string,
	params: { name: string; args?: Record<string, unknown> },
	signal: undefined,
	onUpdate: undefined,
	ctx: unknown,
) => Promise<{ content: Array<{ type: string; text: string }>; isError?: boolean }>;

function fakeExtension(extraTools: Array<Record<string, unknown>> = []) {
	const tools: Array<Record<string, unknown>> = [];
	const handlers = new Map<string, unknown>();
	const appended: Array<{ type: string; data: unknown }> = [];
	const pi = {
		registerProvider: vi.fn(),
		registerTool: (def: Record<string, unknown>) => tools.push(def),
		on: (event: string, handler: unknown) => handlers.set(event, handler),
		appendEntry: (type: string, data: unknown) => appended.push({ type, data }),
		getAllTools: () => extraTools,
		getActiveTools: () => extraTools.map((t) => t.name as string),
	} as unknown as ExtensionAPI;
	tokenWingExtension(pi);
	return { tools, handlers, appended, pi };
}

function entriesWith(text: string, mainFolder: string | null, extra: unknown[] = []): unknown[] {
	return [
		{
			id: "meta1",
			type: "custom",
			customType: "runmyai-chat",
			data: { kind: "code", mainFolder },
			timestamp: "2026-01-01T00:00:00.000Z",
		},
		{
			id: "u1",
			type: "message",
			message: { role: "user", content: text, timestamp: 0 },
			timestamp: "2026-01-01T00:00:01.000Z",
		},
		...extra,
	];
}

function fakeCtx(entries: unknown[], cwd: string, executeTool?: unknown) {
	return {
		cwd,
		model: { contextWindow: 65536 },
		getContextUsage: () => ({ tokens: 1000, contextWindow: 65536 }),
		sessionManager: {
			getEntries: () => entries,
			buildContextEntries: () => entries,
			getBranch: () => entries,
			getCwd: () => cwd,
			getSessionId: () => "sess-1",
		},
		executeTool:
			executeTool ?? vi.fn(async () => ({ result: { content: [{ type: "text", text: "ok" }] }, isError: false })),
		signal: undefined,
	};
}

describe("menu lines and picker", () => {
	it("makes a tool line with fixed choices, optional marks and the first sentences", () => {
		const line = makeToolLine({
			name: "weather_forecast",
			description: "Gets the weather. Use whenever the user asks about weather in a place and needs a forecast.",
			parameters: {
				type: "object",
				properties: {
					place: { type: "string" },
					units: { anyOf: [{ const: "c" }, { const: "f" }] },
					days: { type: "integer" },
				},
				required: ["place"],
			},
		} as never);
		expect(line).toContain("- weather_forecast(place, units?: c|f, days?): Gets the weather.");
		expect(line).toContain("Use whenever the user asks about weather");
	});

	it("budgets whole lines: 3% of context with a 1,000-token floor", () => {
		expect(menuBudgetTokens(65536)).toBe(1966);
		expect(menuBudgetTokens(8000)).toBe(1000);
		expect(menuBudgetTokens(undefined)).toBe(1000);
	});

	it("finds by word match, whole lines only, inside the budget", () => {
		const item = (kind: "skill" | "tool", name: string, line: string, searchText: string): MenuItem => ({
			kind,
			name,
			line,
			shortLine: line,
			searchText,
		});
		const items = [
			item("skill", "cv-writer", "- cv-writer: Write a CV", "cv resume job application"),
			item("tool", "weather", "- weather(place): forecast", "weather forecast place"),
			item("tool", "mail", "- mail(to): send mail", "email inbox send message"),
		];
		expect(findMenuItems(items, "help with my resume please", 10000).map((i) => i.name)).toEqual(["cv-writer"]);
		expect(findMenuItems(items, "weather mail resume", 9)).toHaveLength(1);
	});

	it("collapses a group of more than 12 abilities to one line", () => {
		const tools = Array.from({ length: 13 }, (_, i) => ({
			name: `mcp__github__verb${i}_issues`,
			description: `Works on issues (${i}).`,
			parameters: { type: "object", properties: {}, required: [] },
			exposure: "direct",
			sourceInfo: {},
		}));
		const items = buildMenuItems({
			skills: [],
			tools: tools as never,
			activeTools: tools.map((t) => t.name),
		});
		expect(items).toHaveLength(1);
		expect(items[0]!.kind).toBe("group");
		expect(items[0]!.line).toContain('(13 abilities for: issue): call ability with name "github" to see them');
	});
});

describe("ability tool and menu injection", { timeout: 60000 }, () => {
	let root: string;
	let project: string;
	let ours: string;

	beforeEach(() => {
		root = mkdtempSync(join(tmpdir(), "pi-menu-"));
		project = join(root, "project");
		ours = join(root, "skills");
		mkdirSync(project, { recursive: true });
		mkdirSync(join(ours, "cv-writer"), { recursive: true });
		writeFileSync(
			join(ours, "cv-writer", "SKILL.md"),
			"---\nname: cv-writer\ndescription: Write or improve a CV or resume. Use whenever the user wants a CV.\n---\n# CV writer\nPROFILE AT A GLANCE first\n",
		);
		process.env.PI_CODING_AGENT_DIR = join(root, "harness", "agent");
		mkdirSync(join(root, "harness", "agent"), { recursive: true });
	});
	afterEach(() => {
		setDisabledSkills([]);
		setDisabledSkills([], "sess-1");
		delete process.env.PI_CODING_AGENT_DIR;
		rmSync(root, { recursive: true, force: true });
	});

	it("prepareLoadout hides package tools but keeps the core set declared", () => {
		const { tools } = fakeExtension();
		const ability = tools.find((t) => t.name === "ability")!;
		const prepare = ability.prepareLoadout as (l: unknown) => { hiddenDeclarations?: string[] };
		const declared = ["read", "edit", "write", "bash", "job", "weather_forecast", "ability"].map((name) => ({
			name,
		}));
		const out = prepare({
			declared,
			callable: declared,
			registered: declared,
			getExposure: () => "direct",
			getNamespace: () => undefined,
			getPromptGuidelines: () => [],
		});
		expect(out.hiddenDeclarations).toEqual(["weather_forecast"]);
	});

	it("opens a skill by name and records it", async () => {
		const { tools, appended } = fakeExtension();
		const ability = tools.find((t) => t.name === "ability")!;
		const entries = entriesWith("write my cv", project, [
			{
				id: "meta2",
				type: "custom",
				customType: "runmyai-chat",
				data: { kind: "code", mainFolder: project },
				timestamp: "2026-01-01T00:00:00.000Z",
			},
		]);
		// Catalog sources: ours is <data>/skills = root/skills (agent dir root/harness/agent).
		const result = await (ability.execute as AbilityExecute)(
			"c1",
			{ name: "cv-writer" },
			undefined,
			undefined,
			fakeCtx(entries, project),
		);
		expect(JSON.stringify(result.content)).toContain("PROFILE AT A GLANCE");
		expect(appended.some((a) => a.type === "runmyai-skill")).toBe(true);
	});

	it("runs a tool, answers with instructions on no-args/error, and lists groups", async () => {
		const weather = {
			name: "weather_forecast",
			description: "Gets the weather forecast for a place.",
			parameters: { type: "object", properties: { place: { type: "string" } }, required: ["place"] },
			exposure: "direct",
			sourceInfo: {},
		};
		const { tools } = fakeExtension([weather]);
		const ability = tools.find((t) => t.name === "ability")!;
		const ctx = fakeCtx(
			entriesWith("hi", project),
			project,
			vi.fn(async () => ({
				result: { content: [{ type: "text", text: "sunny" }] },
				isError: false,
			})),
		);
		const noArgs = await (ability.execute as AbilityExecute)(
			"c1",
			{ name: "weather_forecast" },
			undefined,
			undefined,
			ctx,
		);
		expect(JSON.stringify(noArgs.content)).toContain("How to use weather_forecast:");
		expect(ctx.executeTool).not.toHaveBeenCalled();

		const ran = await (ability.execute as AbilityExecute)(
			"c2",
			{ name: "weather_forecast", args: { place: "Paris" } },
			undefined,
			undefined,
			ctx,
		);
		expect(JSON.stringify(ran.content)).toContain("sunny");

		const failingCtx = fakeCtx(
			entriesWith("hi", project),
			project,
			vi.fn(async () => ({
				result: { content: [{ type: "text", text: "boom" }] },
				isError: true,
			})),
		);
		const failed = await (ability.execute as AbilityExecute)(
			"c3",
			{ name: "weather_forecast", args: { place: "Paris" } },
			undefined,
			undefined,
			failingCtx,
		);
		expect(JSON.stringify(failed.content)).toContain("boom");
		expect(JSON.stringify(failed.content)).toContain("How to use weather_forecast:");
		expect(failed.isError).toBe(true);

		const unknown = await (ability.execute as AbilityExecute)("c4", { name: "nope" }, undefined, undefined, ctx);
		expect((unknown.content as Array<{ text: string }>)[0]!.text).toContain('There is no ability "nope". You have:');
		expect(unknown.isError).toBe(true);
	});

	it("find returns matching lines", async () => {
		const weather = {
			name: "weather_forecast",
			description: "Gets the weather forecast for a place.",
			parameters: { type: "object", properties: { place: { type: "string" } }, required: ["place"] },
			exposure: "direct",
			sourceInfo: {},
		};
		const { tools } = fakeExtension([weather]);
		const ability = tools.find((t) => t.name === "ability")!;
		const found = await (ability.execute as AbilityExecute)(
			"c1",
			{ name: "find", args: { query: "weather place" } },
			undefined,
			undefined,
			fakeCtx(entriesWith("hi", project), project),
		);
		expect(JSON.stringify(found.content)).toContain("weather_forecast");
	});

	it("lists every installed skill in the opening, whatever the message says", async () => {
		const { handlers, appended } = fakeExtension();
		const handler = handlers.get("context_with_system") as (e: unknown, c: unknown) => unknown;
		const entries = entriesWith("hello", project);
		const messages = [
			{ role: "system", content: "", sections: { rules: "RULES", cwd: "CWD" }, timestamp: 0 },
			{ role: "user", content: "hello", timestamp: 0 },
		];
		const out = (await handler({ messages }, fakeCtx(entries, project))) as {
			messages: Array<{ role: string; sections?: Record<string, string> }>;
		};
		const { sections } = out.messages[0]!;
		expect(Object.keys(sections!)).toEqual(["rules", "skills", "project_notes", "cwd"]);
		expect(sections!.skills).toContain(
			"Your installed skills. To use one, call ability with its name first, then follow its instructions:\n- cv-writer: Write or improve a CV or resume. Use whenever the user wants a CV.",
		);
		expect(out.messages.filter((m) => m.role === "system")).toHaveLength(1);
		expect(appended.map((a) => a.type)).toContain("runmyai-opening");
	});

	it("expands /skill: labels anywhere in the input text", async () => {
		const { handlers } = fakeExtension();
		const handler = handlers.get("input") as (e: unknown, c: unknown) => Promise<unknown>;
		const entries = entriesWith("hi", project);
		const out = (await handler(
			{ text: "please use /skill:cv-writer for Anu the nurse" },
			fakeCtx(entries, project),
		)) as {
			action: string;
			text?: string;
		};
		expect(out.action).toBe("transform");
		expect(out.text).toContain("PROFILE AT A GLANCE");
		expect(out.text).not.toContain("/skill:");
		expect(out.text).toContain("for Anu the nurse");
	});

	it("expands multiple labels in one message, saved prompts take the following text as args", async () => {
		mkdirSync(join(ours, "greet"), { recursive: true });
		writeFileSync(
			join(ours, "greet", "SKILL.md"),
			'---\nname: greet\ndescription: Greets someone.\ndisable-model-invocation: true\nmetadata:\n  runmyai.saved-prompt: "true"\n---\nSay $ARGUMENTS!\n',
		);
		const { handlers } = fakeExtension();
		const handler = handlers.get("input") as (e: unknown, c: unknown) => Promise<unknown>;
		const out = (await handler(
			{ text: "start /skill:greet hello there y /skill:cv-writer tail" },
			fakeCtx(entriesWith("hi", project), project),
		)) as { action: string; text?: string };
		expect(out.action).toBe("transform");
		expect(out.text).toContain("Say hello there y!");
		expect(out.text).toContain("PROFILE AT A GLANCE");
		expect(out.text).not.toContain("/skill:");
		expect(out.text).toContain("tail");
	});

	it("lists a group by name through ability", async () => {
		const tools = Array.from({ length: 13 }, (_, i) => ({
			name: `mcp__github__issue_${i}`,
			description: `Works on issue ${i}.`,
			parameters: { type: "object", properties: { id: { type: "integer" } }, required: ["id"] },
			exposure: "direct",
			sourceInfo: {},
		}));
		const { tools: registered } = fakeExtension(tools);
		const ability = registered.find((t) => t.name === "ability")!;
		const out = await (ability.execute as AbilityExecute)(
			"c1",
			{ name: "github" },
			undefined,
			undefined,
			fakeCtx(entriesWith("hi", project), project),
		);
		const text = JSON.stringify(out.content);
		expect(text).toContain("github can do this (call ability with one of these names and its args):");
		expect(text).toContain("mcp__github__issue_0");
		expect(text).toContain("mcp__github__issue_12");
	});

	it("turned-off skill: one notice line once, ability answers with the same line", async () => {
		setDisabledSkills(["cv-writer"], "sess-1");
		const { tools, handlers, appended } = fakeExtension();
		const handler = handlers.get("context_with_system") as (e: unknown, c: unknown) => unknown;
		const opened = {
			id: "sk1",
			type: "custom",
			customType: "runmyai-skill",
			data: { name: "cv-writer", at: "u1" },
			timestamp: "2026-01-01T00:00:02.000Z",
		};
		const entries = entriesWith("please write my cv", project, [opened]);
		const messages = [
			{ role: "system", content: "base prompt", timestamp: 0 },
			{ role: "user", content: "please write my cv", timestamp: 0 },
		];
		const out = (await handler({ messages }, fakeCtx(entries, project))) as {
			messages: Array<Record<string, unknown>>;
		};
		const texts = out.messages.map((m) => String((m as { content?: unknown }).content ?? ""));
		expect(
			texts.some((t) =>
				t.includes(
					'The skill "cv-writer" was turned off. Carry on without it, or ask the user to turn it back on in Settings.',
				),
			),
		).toBe(true);
		expect(texts.some((t) => t.includes("cv-writer [skill]:"))).toBe(false);
		expect(appended.some((a) => a.type === "runmyai-skill-off")).toBe(true);

		const marked = [
			...entries,
			{
				id: "off1",
				type: "custom",
				customType: "runmyai-skill-off",
				data: { names: ["cv-writer"] },
				timestamp: "2026-01-01T00:00:03.000Z",
			},
		];
		const out2 = (await handler({ messages }, fakeCtx(marked, project))) as
			| { messages: Array<Record<string, unknown>> }
			| undefined;
		// Undefined means "messages unchanged" (the handler contract).
		const texts2 = (out2?.messages ?? messages).map((m) => String((m as { content?: unknown }).content ?? ""));
		expect(texts2.some((t) => t.includes("was turned off"))).toBe(false);

		const ability = tools.find((t) => t.name === "ability")!;
		const denied = await (ability.execute as AbilityExecute)(
			"c9",
			{ name: "cv-writer" },
			undefined,
			undefined,
			fakeCtx(entries, project),
		);
		expect((denied.content as Array<{ text: string }>)[0]!.text).toContain('The skill "cv-writer" was turned off.');
		expect(JSON.stringify(denied.content)).not.toContain("PROFILE AT A GLANCE");
		expect(denied.isError).toBe(true);
	});

	it("ability does not open a disable-model-invocation skill by name (user-only stays user-only)", async () => {
		mkdirSync(join(ours, "private-skill"), { recursive: true });
		writeFileSync(
			join(ours, "private-skill", "SKILL.md"),
			"---\nname: private-skill\ndescription: Hidden from the model.\ndisable-model-invocation: true\n---\nSECRET-BODY\n",
		);
		const { tools } = fakeExtension();
		const ability = tools.find((t) => t.name === "ability")!;
		const denied = await (ability.execute as AbilityExecute)(
			"c1",
			{ name: "private-skill" },
			undefined,
			undefined,
			fakeCtx(entriesWith("hi", project), project),
		);
		expect(JSON.stringify(denied.content)).not.toContain("SECRET-BODY");
		expect(denied.isError).toBe(true);
	});
});
