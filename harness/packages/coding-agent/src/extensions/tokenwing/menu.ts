import type { ToolInfo } from "../../core/extensions/types.ts";
import type { SessionEntry } from "../../core/session-manager.ts";
import { CHAT_SEARCH_TOOL_NAME } from "./chat-search.ts";
import { estimateTextTokens } from "./context-fit.ts";
import { isSkillDisabled, type SkillCatalogEntry } from "./skills.ts";

/**
 * What is installed, as short lines: one per skill, package ability or big connector, made from the item's own
 * description and argument schema. The opening lists them all in at most 3 % of the context (~1,000 tokens at
 * least); the full instructions of one come only when the model asks for them with the ability tool.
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
	CHAT_SEARCH_TOOL_NAME,
]);

/**
 * Model-facing strings, kept behind these constants so changing them is a
 * one-line change each.
 */
export const findNoMatchText = (query: string, names: string): string =>
	`No ability matches "${query}". You have: ${names}`;
export const youHaveText = (names: string): string => `You have: ${names}`;
export const nothingInstalledText = "nothing installed";

export interface MenuItem {
	kind: "skill" | "tool" | "group";
	name: string;
	line: string;
	/** [line] with only the start of the description, for a list that has little room. */
	shortLine: string;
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
			line: `- ${skill.name}: ${skill.description}`,
			shortLine: `- ${skill.name}: ${firstSentences(skill.description)}`,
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
			shortLine: makeToolLine(tool),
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
					shortLine: makeToolLine(tool),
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
			shortLine: makeToolLine(tool),
			searchText: `${tool.name} ${tool.description ?? ""}`,
			tool,
		}));
		items.push({
			kind: "group",
			name: group,
			line: `- ${group} (${members.length} abilities for: ${groupTopics(members, group)}): call ability with name "${group}" to see them`,
			shortLine: `- ${group} (${members.length} abilities): call ability with name "${group}" to see them`,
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

/** The items whose name or description holds words of [query], the most words first, within the token budget. */
export function findMenuItems(items: readonly MenuItem[], query: string, budgetTokens: number): MenuItem[] {
	const words = query
		.toLowerCase()
		.split(/\W+/)
		.filter((w) => w.length > 2);
	const scored = items
		.map((item) => ({ item, score: scoreWords(item.searchText, words) }))
		.filter(({ score }) => score > 0)
		.sort((a, b) => b.score - a.score || a.item.name.localeCompare(b.item.name));
	const picked: MenuItem[] = [];
	let spent = 0;
	for (const { item } of scored) {
		const cost = estimateTextTokens(item.line) + 1;
		if (spent + cost > budgetTokens) continue;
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

/** Every skill or ability name used in [entries], most recent first. */
function usedNames(entries: readonly SessionEntry[]): string[] {
	const names: string[] = [];
	for (const entry of entries) {
		if (entry.type === "custom" && entry.customType === "runmyai-skill") {
			const name = (entry.data as { name?: unknown } | undefined)?.name;
			if (typeof name === "string" && name) names.push(name);
		} else if (entry.type === "message" && entry.message.role === "assistant") {
			for (const block of entry.message.content) {
				if (block.type !== "toolCall" || block.name !== "ability") continue;
				const name = (block.arguments as { name?: unknown } | undefined)?.name;
				if (typeof name === "string" && name && name !== "find") names.push(name);
			}
		}
	}
	return [...new Set(names.reverse())];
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
	return usedNames(entries).filter(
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
