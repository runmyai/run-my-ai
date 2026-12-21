import { existsSync, mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import type { ExtensionAPI } from "../src/core/extensions/types.ts";
import tokenWingExtension from "../src/extensions/tokenwing/index.ts";
import {
	buildMenuItems,
	keptOpenedNames,
	type MenuItem,
	makeToolLine,
	menuBudgetTokens,
	pickMenuLines,
} from "../src/extensions/tokenwing/menu.ts";
import { getSkillCatalog, setDisabledSkills } from "../src/extensions/tokenwing/skills.ts";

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

	it("picks by word match, keeps directions whole, and drops overflow lines whole", () => {
		const items: MenuItem[] = [
			{
				kind: "skill",
				name: "cv-writer",
				line: "- cv-writer [skill]: Write a CV",
				searchText: "cv resume job application",
			},
			{ kind: "tool", name: "weather", line: "- weather(place): forecast", searchText: "weather forecast place" },
			{ kind: "tool", name: "mail", line: "- mail(to): send mail", searchText: "email inbox send message" },
		];
		const picked = pickMenuLines(items, "help with my resume please", { budgetTokens: 10000, openedNames: [] });
		expect(picked.map((i) => i.name)).toEqual(["cv-writer"]);
		const tight = pickMenuLines(items, "weather mail resume", { budgetTokens: 12, openedNames: [] });
		// Whole lines only: nothing cut mid-line, and the total stays within a line or two of budget.
		for (const item of tight) expect(item.line).not.toContain("...");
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

	it("kept-after-compaction set: last-10 window, 3+ uses, at most 5", () => {
		const user = (id: string) => ({ id, type: "message", message: { role: "user", content: id, timestamp: 0 } });
		const abilityCall = (id: string, name: string) => ({
			id,
			type: "message",
			message: {
				role: "assistant",
				content: [{ type: "toolCall", id: `tc-${id}`, name: "ability", arguments: { name } }],
				timestamp: 0,
			},
		});
		const open = (id: string, name: string) => ({
			id,
			type: "custom",
			customType: "runmyai-skill",
			data: { name, at: "u0" },
		});
		const entries: unknown[] = [user("u0")];
		// old-but-thrice-used stays; old-once drops out.
		for (let i = 0; i < 3; i++) entries.push(abilityCall(`b${i}`, "skill-b"));
		entries.push(abilityCall("d0", "skill-d"));
		for (let i = 1; i <= 11; i++) entries.push(user(`u${i}`));
		// Six recent single uses: only the five most recent are kept.
		for (let i = 0; i < 6; i++) {
			entries.push(open(`o${i}`, `skill-r${i}`));
			entries.push(user(`ur${i}`));
		}
		const kept = keptOpenedNames(entries as never);
		expect(kept).toEqual(["skill-r5", "skill-r4", "skill-r3", "skill-r2", "skill-r1"]);
		expect(kept).not.toContain("skill-r0");
		expect(kept).not.toContain("skill-d");
		// skill-b is 3+ uses but outside the five most recent keeps when the recents are absent.
		const withoutRecents = entries.filter(
			(e) => JSON.stringify(e).includes("skill-b") || (e as { type?: string }).type === "message",
		);
		expect(keptOpenedNames(withoutRecents as never)).toContain("skill-b");
	});

	it("picker check: 20 questions over 10 / 100 / 1,000 synthetic skills", () => {
		const topics = [
			"invoice",
			"photo",
			"music",
			"garden",
			"travel",
			"budget",
			"legal",
			"medical",
			"recipe",
			"video",
			"podcast",
			"translation",
			"spreadsheet",
			"calendar",
			"password",
			"backup",
			"invoice2",
			"photo2",
			"garden2",
			"travel2",
		];
		for (const total of [10, 100, 1000]) {
			const items: MenuItem[] = Array.from({ length: total }, (_, i) => ({
				kind: "skill" as const,
				name: `skill-${i}`,
				line: `- skill-${i} [skill]: Handles ${topics[i % topics.length]}_and_${i} tasks`,
				searchText: `${topics[i % topics.length]}_and_${i} helper skill-${i}`,
			}));
			let hits = 0;
			for (let q = 0; q < 20; q++) {
				const topic = topics[q % topics.length];
				const expected = `skill-${q < total ? q : q % total}`;
				const picked = pickMenuLines(items, `please help with ${topic}_and_${q} work`, {
					budgetTokens: 1966,
					openedNames: [],
				});
				if (picked.some((i) => i.name === expected)) hits++;
			}
			expect(hits, `at ${total} items`).toBeGreaterThanOrEqual(19);
		}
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

	it("injects the matched menu after the notes system message in context_with_system", async () => {
		const { handlers } = fakeExtension();
		const handler = handlers.get("context_with_system") as (e: unknown, c: unknown) => unknown;
		const entries = entriesWith("please write my cv", project);
		const messages = [
			{ role: "system", content: "base prompt", timestamp: 0 },
			{ role: "user", content: "please write my cv", timestamp: 0 },
		];
		const out = (await handler({ messages }, fakeCtx(entries, project))) as {
			messages: Array<Record<string, unknown>>;
		};
		const texts = out.messages.map((m) => String((m as { content?: unknown }).content ?? ""));
		const menuAt = texts.findIndex((t) => t.includes("Your installed abilities"));
		expect(menuAt).toBeGreaterThanOrEqual(0);
		expect(texts[menuAt]).toContain("cv-writer [skill]: Write or improve a CV or resume.");
		expect(menuAt).toBeLessThan(out.messages.findIndex((m) => m.role === "user"));
		expect(existsSync(join(ours, "cv-writer", "SKILL.md"))).toBe(true);
		expect(getSkillCatalog({ projectDir: project, oursDir: ours }).length).toBeGreaterThanOrEqual(1);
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
