import type { ToolInfo } from "../../core/extensions/types.ts";
import type { SessionEntry } from "../../core/session-manager.ts";
import { estimateTextTokens } from "./context-fit.ts";
import {
	checkSkillNeeds,
	formatMissingNeed,
	isSkillDisabled,
	type SkillCatalogEntry,
	type SkillNeedsOptions,
} from "./skills.ts";

/**
 * The lazy menu: one short line per skill / package ability / connector,
 * made from the item's own description and argument schema, picked per
 * message by word match under a shared budget. The line-making and the
 * budget rules were measured against real models: the menu gets 3 % of the context, with a ~1,000-token floor.
 */

/** Tools always declared to the model (the core set the ability tool never hides). */
export const CORE_TOOL_NAMES: ReadonlySet<string> = new Set([
	"read",
	"edit",
	"write",
	"bash",
	"job",
	"ability",
	"open",
	"save_secret",
]);

export const MENU_HEADING = "Your installed abilities (run them with the ability tool):";

/**
 * Model-facing strings, kept behind these constants so changing them is a
 * one-line change each.
 */
export const menuNeedsMarker = (needs: string): string => `(needs ${needs})`;
export const findNoMatchText = (query: string, names: string): string =>
	`No ability matches "${query}". You have: ${names}`;
export const youHaveText = (names: string): string => `You have: ${names}`;
export const nothingInstalledText = "nothing installed";

export interface MenuItem {
	kind: "skill" | "tool" | "group";
	name: string;
	line: string;
	searchText: string;
	skill?: SkillCatalogEntry;
	tool?: ToolInfo;
	/** Group items: the member tool items behind the one line. */
	members?: MenuItem[];
}

/** The menu's token budget: at most 3% of the context, never under ~1,000 tokens. */
export function menuBudgetTokens(contextWindow: number | undefined): number {
	return Math.max(1000, Math.floor((contextWindow ?? 0) * 0.03));
}

/** First sentences of a description, accumulated to a readable length (the experiment's rule). */
export function firstSentences(description: string): string {
	let out = "";
	for (const sentence of description.replace(/\s+/g, " ").split(/(?<=[.!?:;])\s/)) {
		out = `${out} ${sentence}`.trim();
		if (out.length >= 40) break;
	}
	return out.length > 160 ? `${out.slice(0, 157)}...` : out;
}

function argShape(value: unknown): string {
	if (!value || typeof value !== "object") return "";
	const v = value as Record<string, unknown>;
	const anyOf = v.anyOf as Array<Record<string, unknown>> | undefined;
	if (Array.isArray(anyOf) && anyOf.every((x) => x.const !== undefined)) {
		return anyOf.map((x) => String(x.const)).join("|");
	}
	if (Array.isArray(v.enum)) return (v.enum as unknown[]).map(String).join("|");
	if (v.type === "object") {
		const properties = (v.properties ?? {}) as Record<string, unknown>;
		return `{${Object.entries(properties)
			.map(([k, x]) => k + (argShape(x) ? `: ${argShape(x)}` : ""))
			.join(", ")}}`;
	}
	if (v.type === "array") return `[${argShape(v.items) || String(v.items ?? "")}]`;
	return "";
}

/** One tool's menu line: `- name(arg: shape, opt?: shape): <first sentences>`. */
export function makeToolLine(tool: { name: string; description?: string; parameters?: unknown }): string {
	const parameters = (tool.parameters ?? {}) as { properties?: Record<string, unknown>; required?: string[] };
	const properties = parameters.properties ?? {};
	const required = new Set(parameters.required ?? []);
	const args = Object.entries(properties)
		.map(([k, v]) => `${k}${required.has(k) ? "" : "?"}${argShape(v) ? `: ${argShape(v)}` : ""}`)
		.join(", ");
	return `- ${tool.name}(${args}): ${firstSentences(tool.description ?? "")}`;
}

function groupNameOf(tool: ToolInfo): string | undefined {
	if (tool.namespace?.name) return tool.namespace.name;
	return /^mcp__(.+?)__/.exec(tool.name)?.[1];
}

function groupTopics(members: ToolInfo[], group: string): string {
	const topics = members.map((x) => {
		const rest = x.name.startsWith(`${group}__`) ? x.name.slice(group.length + 2) : x.name;
		return rest.split("__").at(-1)!.split("_").slice(1).join(" ").replace(/s$/, "");
	});
	return [...new Set(topics)].filter(Boolean).slice(0, 14).join(", ");
}

const GROUP_LIMIT = 12;

/** All menu items for this chat: skill lines, tool lines, and one line per big group. */
export function buildMenuItems(input: {
	skills: readonly SkillCatalogEntry[];
	tools: readonly ToolInfo[];
	activeTools: readonly string[];
}): MenuItem[] {
	const items: MenuItem[] = [];
	for (const skill of input.skills) {
		if (skill.shadowed || skill.disabled || skill.disableModelInvocation || skill.description.trim() === "") continue;
		items.push({
			kind: "skill",
			name: skill.name,
			line: `- ${skill.name} [skill]: ${skill.description} -> call ability with name "${skill.name}" first and follow what it says`,
			searchText: `${skill.name} ${skill.description}`,
			skill,
		});
	}
	const active = new Set(input.activeTools);
	const byGroup = new Map<string, ToolInfo[]>();
	const singles: ToolInfo[] = [];
	for (const tool of input.tools) {
		if (!active.has(tool.name) || CORE_TOOL_NAMES.has(tool.name)) continue;
		const group = groupNameOf(tool);
		if (group) {
			const list = byGroup.get(group) ?? [];
			list.push(tool);
			byGroup.set(group, list);
		} else {
			singles.push(tool);
		}
	}
	for (const tool of singles) {
		items.push({
			kind: "tool",
			name: tool.name,
			line: makeToolLine(tool),
			searchText: `${tool.name} ${tool.description ?? ""}`,
			tool,
		});
	}
	for (const [group, members] of byGroup) {
		if (members.length <= GROUP_LIMIT) {
			for (const tool of members) {
				items.push({
					kind: "tool",
					name: tool.name,
					line: makeToolLine(tool),
					searchText: `${tool.name} ${tool.description ?? ""}`,
					tool,
				});
			}
			continue;
		}
		const memberItems: MenuItem[] = members.map((tool) => ({
			kind: "tool" as const,
			name: tool.name,
			line: makeToolLine(tool),
			searchText: `${tool.name} ${tool.description ?? ""}`,
			tool,
		}));
		items.push({
			kind: "group",
			name: group,
			line: `- ${group} (${members.length} abilities for: ${groupTopics(members, group)}): call ability with name "${group}" to see them`,
			searchText: `${group} ${groupTopics(members, group)} ${members.map((m) => m.name).join(" ")}`,
			members: memberItems,
		});
	}
	return items;
}

function scoreWords(text: string, words: string[]): number {
	const haystack = text.toLowerCase();
	let score = 0;
	for (const w of words) {
		if (haystack.includes(w)) score++;
	}
	return score;
}

/**
 * Pick the menu lines for one user message: already-opened items first
 * (most recent first), then word-match hits by score, whole lines only,
 * within the token budget.
 */
export function pickMenuLines(
	items: readonly MenuItem[],
	userText: string,
	options: { budgetTokens: number; openedNames: readonly string[] },
): MenuItem[] {
	const words = userText
		.toLowerCase()
		.split(/\W+/)
		.filter((w) => w.length > 2);
	const openedRank = new Map(options.openedNames.map((name, i) => [name, i] as const));
	const scored = items
		.map((item) => ({ item, score: scoreWords(item.searchText, words) }))
		.filter(({ item, score }) => score > 0 || openedRank.has(item.name));
	scored.sort((a, b) => {
		const ra = openedRank.get(a.item.name);
		const rb = openedRank.get(b.item.name);
		if (ra !== undefined || rb !== undefined) {
			if (ra === undefined) return 1;
			if (rb === undefined) return -1;
			return ra - rb;
		}
		if (b.score !== a.score) return b.score - a.score;
		return a.item.name.localeCompare(b.item.name);
	});
	const picked: MenuItem[] = [];
	let spent = estimateTextTokens(MENU_HEADING);
	for (const { item } of scored) {
		const cost = estimateTextTokens(item.line) + 1;
		if (spent + cost > options.budgetTokens) continue;
		spent += cost;
		picked.push(item);
	}
	return picked;
}

/** Full instructions for one tool: its description plus its JSON argument schema (the experiment wording). */
export function toolInstructions(tool: { name: string; description?: string; parameters?: unknown }): string {
	return `How to use ${tool.name}: ${tool.description ?? ""}\nArguments: ${JSON.stringify(tool.parameters ?? {})}`;
}

/** The approved turned-off line for one skill name. */
export function turnedOffLine(name: string): string {
	return `The skill "${name}" was turned off. Carry on without it, or ask the user to turn it back on in Settings.`;
}

interface AbilityUse {
	name: string;
	/** User-message count when the use happened (1-based). */
	turn: number;
	/** Global use order. */
	order: number;
}

/**
 * Skill opens (`runmyai-skill` entries) and ability calls in [entries], in
 * order. Shared by the kept-after-compaction set and the turned-off scan.
 */
function abilityUses(entries: readonly SessionEntry[]): AbilityUse[] {
	const uses: AbilityUse[] = [];
	let turn = 0;
	let order = 0;
	for (const entry of entries) {
		if (entry.type === "message" && entry.message.role === "user") {
			turn++;
			continue;
		}
		if (entry.type === "custom" && entry.customType === "runmyai-skill") {
			const name = (entry.data as { name?: unknown } | undefined)?.name;
			if (typeof name === "string" && name) uses.push({ name, turn, order: order++ });
			continue;
		}
		if (entry.type !== "message" || entry.message.role !== "assistant") continue;
		for (const block of entry.message.content) {
			if (block.type !== "toolCall" || block.name !== "ability") continue;
			const name = (block.arguments as { name?: unknown } | undefined)?.name;
			if (typeof name === "string" && name && name !== "find") uses.push({ name, turn, order: order++ });
		}
	}
	return uses;
}

/** Every opened/used ability name in [entries], most recent first (the picker's always-keep set). */
export function openedNamesFromEntries(entries: readonly SessionEntry[]): string[] {
	const seen = new Set<string>();
	const names: string[] = [];
	for (const use of abilityUses(entries).reverse()) {
		if (seen.has(use.name)) continue;
		seen.add(use.name);
		names.push(use.name);
	}
	return names;
}

/** A name stays after compaction when used within the last 10 user messages or 3+ times. */
const KEPT_WINDOW_USER_MESSAGES = 10;
const KEPT_MIN_USES = 3;
/** At most this many kept names return after a compaction, most recent first. */
const KEPT_MAX = 5;

/**
 * The kept-after-compaction names (design §5.3): opened/used within the
 * last 10 user messages or 3+ times, at most 5, most recent first.
 * Computed from the full entry list, so names survive even when the
 * shown (post-compaction) path no longer carries the opens.
 */
export function keptOpenedNames(entries: readonly SessionEntry[]): string[] {
	let currentTurn = 0;
	for (const entry of entries) {
		if (entry.type === "message" && entry.message.role === "user") currentTurn++;
	}
	const byName = new Map<string, { uses: number; lastTurn: number; lastOrder: number }>();
	for (const use of abilityUses(entries)) {
		const agg = byName.get(use.name) ?? { uses: 0, lastTurn: use.turn, lastOrder: use.order };
		agg.uses++;
		agg.lastTurn = use.turn;
		agg.lastOrder = use.order;
		byName.set(use.name, agg);
	}
	return [...byName.entries()]
		.filter(([, agg]) => agg.uses >= KEPT_MIN_USES || currentTurn - agg.lastTurn < KEPT_WINDOW_USER_MESSAGES)
		.sort((a, b) => b[1].lastOrder - a[1].lastOrder)
		.slice(0, KEPT_MAX)
		.map(([name]) => name);
}

/**
 * Skills opened in this chat that are now switched off and whose
 * turned-off line has not been told yet (`runmyai-skill-off` markers),
 * most recent first.
 */
export function turnedOffSkillNames(entries: readonly SessionEntry[], sessionId?: string): string[] {
	const reported = new Set<string>();
	for (const entry of entries) {
		if (entry.type !== "custom" || entry.customType !== "runmyai-skill-off") continue;
		const names = (entry.data as { names?: unknown } | undefined)?.names;
		if (Array.isArray(names)) {
			for (const n of names) if (typeof n === "string") reported.add(n);
		}
	}
	return openedNamesFromEntries(entries).filter(
		(name) =>
			!reported.has(name) &&
			isSkillDisabled(name, sessionId) &&
			entries.some(
				(e) =>
					e.type === "custom" &&
					e.customType === "runmyai-skill" &&
					(e.data as { name?: unknown } | undefined)?.name === name,
			),
	);
}

export type MenuNeedsOptions = SkillNeedsOptions;

/**
 * The menu block for one message, or undefined when nothing matches.
 * Skill lines gain a needs marker when something they need is missing;
 * the budget (heading included) is rechecked with markers on.
 */
export async function buildMenuBlock(input: {
	items: readonly MenuItem[];
	userText: string;
	contextWindow: number | undefined;
	openedNames: readonly string[];
	needsOptions: MenuNeedsOptions;
}): Promise<string | undefined> {
	const budget = menuBudgetTokens(input.contextWindow);
	const picked = pickMenuLines(input.items, input.userText, {
		budgetTokens: budget,
		openedNames: input.openedNames,
	});
	if (picked.length === 0) return undefined;
	const lines: string[] = [];
	let spent = estimateTextTokens(MENU_HEADING);
	for (const item of picked) {
		let line = item.line;
		if (item.kind === "skill" && item.skill) {
			const check = await checkSkillNeeds(item.skill.needs, {
				...input.needsOptions,
				baseDir: item.skill.baseDir,
			});
			const missing = [
				...check.missingPrograms,
				...check.missingPython.map(formatMissingNeed),
				...check.missingNode.map((n) => `Node library ${n.name}`),
				...check.missingKeys.map((k) => `key ${k}`),
				...check.missingFiles.map((f) => `file ${f.from}`),
			];
			if (missing.length > 0) line = `${line} ${menuNeedsMarker(missing.join(", "))}`;
		}
		const cost = estimateTextTokens(line) + 1;
		if (spent + cost > budget) continue;
		spent += cost;
		lines.push(line);
	}
	if (lines.length === 0) return undefined;
	return `${MENU_HEADING}\n${lines.join("\n")}`;
}
