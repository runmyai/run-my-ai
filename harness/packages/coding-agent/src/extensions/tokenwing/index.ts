import { dirname, join } from "node:path";
import type { AgentMessage } from "@earendil-works/pi-agent-core";
import { Type } from "typebox";
import { getAgentDir } from "../../config.ts";
import { chatMetaFromEntries } from "../../core/chat-meta.ts";
import type { ExtensionAPI, ExtensionContext } from "../../core/extensions/types.ts";
import type { CustomMessage } from "../../core/messages.ts";
import type { SessionEntry } from "../../core/session-manager.ts";
import { applyContextFit, restoreUnfinishedReply } from "./context-fit.ts";
import { getTokenWingEngine } from "./engine-state.ts";
import {
	buildMenuBlock,
	buildMenuItems,
	CORE_TOOL_NAMES,
	keptOpenedNames,
	type MenuItem,
	menuBudgetTokens,
	openedNamesFromEntries,
	pickMenuLines,
	toolInstructions,
	turnedOffLine,
	turnedOffSkillNames,
} from "./menu.ts";
import { assembleProjectNotesText, folderMovedNoticeText, insertProjectNotes, notesReserveTokens } from "./notes.ts";
import { createOpenToolDefinition } from "./open-tool.ts";
import { createTokenWingProvider } from "./provider.ts";
import { getSkillCatalog, isSkillDisabled, openSkill, type SkillSources } from "./skills.ts";
import { computeUndoNotice } from "./undo-notice.ts";

/**
 * The entry ids aligned with the hook's messages, when the zip between the
 * context entries and the messages holds (same length, same messages);
 * otherwise undefined and callers count uncached by content.
 */
function alignedEntryIds(
	contextEntries: readonly SessionEntry[],
	messages: readonly AgentMessage[],
): string[] | undefined {
	const messageEntries = contextEntries.filter(
		(e): e is Extract<SessionEntry, { type: "message" }> => e.type === "message" && e.message.role !== "system",
	);
	if (messageEntries.length !== messages.length) return undefined;
	for (let i = 0; i < messages.length; i++) {
		if (JSON.stringify(messageEntries[i].message) !== JSON.stringify(messages[i])) return undefined;
	}
	return messageEntries.map((e) => e.id);
}

/** Text of one message (string content, or its text blocks joined). */
function messageText(message: AgentMessage): string {
	const content = (message as { content?: unknown }).content;
	if (typeof content === "string") return content;
	if (Array.isArray(content)) {
		return content
			.filter(
				(b): b is { type: "text"; text: string } =>
					typeof b === "object" && b !== null && (b as { type?: unknown }).type === "text",
			)
			.map((b) => b.text)
			.join("\n");
	}
	return "";
}

/** The latest user message's text in [messages], or "" when there is none. */
function latestUserText(messages: readonly AgentMessage[]): string {
	for (let i = messages.length - 1; i >= 0; i--) {
		if (messages[i].role === "user") return messageText(messages[i]);
	}
	return "";
}

export default function tokenWingExtension(pi: ExtensionAPI): void {
	pi.registerProvider(createTokenWingProvider());
	pi.registerTool(createOpenToolDefinition());

	// --- Skills catalog + menu helpers (shared actuals above) -------------

	const entriesOf = (ctx: ExtensionContext): SessionEntry[] => {
		try {
			return ctx.sessionManager.getEntries();
		} catch {
			return [];
		}
	};

	/** Catalog sources for this chat: the main folder's project skills (code chats) plus our folder. */
	const skillSourcesFor = (entries: readonly SessionEntry[]): SkillSources => {
		const meta = chatMetaFromEntries(entries);
		return {
			projectDir: meta.kind === "chat" ? null : meta.mainFolder,
			oursDir: join(dirname(dirname(getAgentDir())), "skills"),
		};
	};

	const skillsPythonPath = (): string | null => process.env.RUNMYAI_SKILLS_PYTHON ?? null;

	const latestUserEntryId = (entries: readonly SessionEntry[]): string | null => {
		for (let i = entries.length - 1; i >= 0; i--) {
			const entry = entries[i];
			if (entry.type === "message" && entry.message.role === "user") return entry.id;
		}
		return null;
	};

	const openOptionsFor = (ctx: ExtensionContext) => {
		const contextWindow = ctx.model?.contextWindow;
		const tokens = ctx.getContextUsage()?.tokens;
		return {
			contextWindow,
			freeTokens:
				contextWindow !== undefined && tokens !== null && tokens !== undefined
					? Math.max(0, contextWindow - tokens)
					: contextWindow,
			pythonPath: skillsPythonPath(),
		};
	};

	const recordSkillOpen = (ctx: ExtensionContext, name: string): void => {
		pi.appendEntry("runmyai-skill", { name, at: latestUserEntryId(entriesOf(ctx)) });
	};

	const menuItemsFor = (ctx: ExtensionContext): MenuItem[] =>
		buildMenuItems({
			skills: getSkillCatalog(skillSourcesFor(entriesOf(ctx))),
			tools: pi.getAllTools(),
			activeTools: pi.getActiveTools(),
		});

	const availableNames = (items: readonly MenuItem[]): string => {
		if (items.length === 0) return "nothing installed";
		const shown = items.slice(0, 40).map((i) => i.name);
		const rest = items.length - shown.length;
		return rest > 0 ? `${shown.join(", ")}, and ${rest} more` : shown.join(", ");
	};

	const skillArgText = (args: Record<string, unknown> | undefined): string => {
		if (!args) return "";
		for (const key of ["arguments", "text", "input"]) {
			if (typeof args[key] === "string") return args[key] as string;
		}
		return Object.values(args)
			.map((v) => (typeof v === "string" ? v : JSON.stringify(v)))
			.join(" ");
	};

	const textResult = (text: string, isError = false) => ({
		content: [{ type: "text" as const, text }],
		details: undefined,
		...(isError ? { isError: true } : {}),
	});

	// The ability tool: opens skills, lists groups/searches, and runs package
	// tools through executeTool. Its prepareLoadout hides every declared tool
	// outside the core set, so package/connector declarations cost nothing;
	// their menu lines (below) are how the model knows them.
	pi.registerTool({
		name: "ability",
		label: "ability",
		description:
			'Runs one of your installed abilities (listed in the conversation), for example name "weather_forecast" with args {"place": "Paris"}. Leave out args to get an ability\'s full instructions first.',
		parameters: Type.Object({
			name: Type.String(),
			args: Type.Optional(Type.Record(Type.String(), Type.Unknown())),
		}),
		exposure: "model-only",
		reachesTools: () => "all",
		prepareLoadout: (loadout) => {
			const hiddenDeclarations = loadout.declared.map((t) => t.name).filter((n) => !CORE_TOOL_NAMES.has(n));
			return hiddenDeclarations.length > 0 ? { hiddenDeclarations } : undefined;
		},
		execute: async (_toolCallId, params, signal, _onUpdate, ctx) => {
			const name = params.name;
			const args = params.args;
			const entries = entriesOf(ctx);
			const catalog = getSkillCatalog(skillSourcesFor(entries));

			// (1) A skill name opens the skill (switches applied).
			const skill = catalog.find((e) => e.name === name && !e.shadowed);
			if (skill) {
				if (isSkillDisabled(skill.name)) return textResult(turnedOffLine(skill.name), true);
				const opened = await openSkill(skill, skillArgText(args), openOptionsFor(ctx));
				pi.appendEntry("runmyai-skill", { name: skill.name, at: latestUserEntryId(entries) });
				return textResult(opened.text);
			}

			const items = buildMenuItems({ skills: catalog, tools: pi.getAllTools(), activeTools: pi.getActiveTools() });

			// (2) A group name lists its abilities.
			const group = items.find((i) => i.kind === "group" && i.name === name);
			if (group?.members) {
				return textResult(
					`${name} can do this (call ability with one of these names and its args):\n${group.members.map((m) => m.line).join("\n")}`,
				);
			}

			// (3) find word-matches the whole catalog.
			if (name === "find") {
				const query =
					typeof args?.query === "string" ? args.query : typeof args?.text === "string" ? args.text : "";
				const picked = pickMenuLines(items, query, {
					budgetTokens: menuBudgetTokens(ctx.model?.contextWindow),
					openedNames: [],
				});
				if (picked.length === 0) {
					return textResult(
						query
							? `No ability matches "${query}". You have: ${availableNames(items)}`
							: `You have: ${availableNames(items)}`,
					);
				}
				return textResult(picked.map((i) => i.line).join("\n"));
			}

			// (4) A tool name runs through executeTool; no-args (with required
			// args) or a failed call answers with its full instructions.
			const tool = pi.getAllTools().find((t) => t.name === name);
			if (tool) {
				const required = (tool.parameters as { required?: unknown } | undefined)?.required;
				const requiredNames = Array.isArray(required)
					? required.filter((r): r is string => typeof r === "string")
					: [];
				if (requiredNames.length > 0 && (args === undefined || Object.keys(args).length === 0)) {
					return textResult(toolInstructions(tool));
				}
				const outcome = await ctx.executeTool(name, args ?? {}, { signal });
				const outcomeText = outcome.result.content
					.filter((b) => b.type === "text")
					.map((b) => b.text)
					.join("\n");
				if (outcome.isError) {
					return textResult(`${outcomeText}${outcomeText ? "\n" : ""}${toolInstructions(tool)}`, true);
				}
				return { content: outcome.result.content, details: undefined };
			}

			return textResult(`There is no ability "${name}". You have: ${availableNames(items)}`, true);
		},
	});

	// /skill:name labels anywhere in the sent text expand to the opened skill;
	// a saved prompt takes the text after its label (up to the next label) as
	// its arguments. Unknown names stay literal; disabled ones are replaced by
	// the turned-off line only when opened earlier in this chat.
	pi.on("input", async (event, ctx) => {
		const text = event.text;
		if (!text.includes("/skill:")) return undefined;
		const entries = entriesOf(ctx);
		const catalog = getSkillCatalog(skillSourcesFor(entries));
		const matches = [...text.matchAll(/\/skill:([A-Za-z0-9][A-Za-z0-9_-]*)/g)];
		if (matches.length === 0) return undefined;
		const openedBefore = new Set<string>();
		for (const entry of entries) {
			if (entry.type === "custom" && entry.customType === "runmyai-skill") {
				const n = (entry.data as { name?: unknown } | undefined)?.name;
				if (typeof n === "string") openedBefore.add(n);
			}
		}
		let out = "";
		let cursor = 0;
		let changed = false;
		for (let i = 0; i < matches.length; i++) {
			const match = matches[i]!;
			const start = match.index;
			const end = start + match[0].length;
			const name = match[1]!;
			const skill = catalog.find((e) => e.name === name && !e.shadowed);
			if (!skill) continue;
			if (isSkillDisabled(skill.name)) {
				if (!openedBefore.has(skill.name)) continue;
				out += `${text.slice(cursor, start)}${turnedOffLine(skill.name)}`;
				cursor = end;
				changed = true;
				continue;
			}
			const nextStart = matches[i + 1]?.index ?? text.length;
			const argText = skill.savedPrompt ? text.slice(end, nextStart) : "";
			const consumeEnd = skill.savedPrompt ? nextStart : end;
			let opened: Awaited<ReturnType<typeof openSkill>>;
			try {
				opened = await openSkill(skill, argText, openOptionsFor(ctx));
			} catch {
				continue;
			}
			recordSkillOpen(ctx, skill.name);
			out += `${text.slice(cursor, start)}${opened.text}`;
			cursor = consumeEnd;
			changed = true;
		}
		if (!changed) return undefined;
		out += text.slice(cursor);
		return { action: "transform" as const, text: out };
	});

	// Before each LLM call: put the latest unfinished reply back from its
	// partial deltas, then drop the oldest messages until the rest fits the
	// model's context (engine-counted, estimator only when unreachable).
	pi.on("context", async (event, ctx) => {
		const manager = ctx.sessionManager;
		let entries: ReturnType<typeof manager.getEntries>;
		try {
			entries = manager.getEntries();
		} catch {
			return undefined;
		}
		const contextEntries = manager.buildContextEntries();
		const entryIds = alignedEntryIds(contextEntries, event.messages);
		const restored = restoreUnfinishedReply(event.messages, entries, entryIds, ctx.model);
		const restoreChanged = restored !== event.messages;

		let messages = restored;
		let fitChanged = false;
		const settings = getTokenWingEngine(manager.getSessionId());
		const contextLength = ctx.model?.contextWindow;
		if (settings && contextLength) {
			// The project notes are added after this fit (context_with_system
			// below): assemble them first (cheap; file reads are cached) and
			// reserve their estimated size, so fitted history plus the notes
			// stays under the real context length — and a chat with no notes
			// reserves nothing and fits exactly as before.
			const meta = chatMetaFromEntries(entries);
			const reserve = notesReserveTokens({
				mainFolder: meta.mainFolder,
				kind: meta.kind,
				cwd: manager.getCwd(),
				entries: contextEntries,
				contextWindow: contextLength,
			});
			const fitted = await applyContextFit(
				messages,
				restoreChanged ? undefined : entryIds,
				reserve > 0 && reserve < contextLength ? contextLength - reserve : contextLength,
				manager.getSessionId(),
				settings.baseUrl,
			);
			if (fitted !== messages) {
				messages = fitted;
				fitChanged = true;
			}
		}
		return restoreChanged || fitChanged ? { messages } : undefined;
	});

	// After the fit, with the full transcript: the project notes as one
	// system message right after the existing system messages. Pi's own
	// loader never loads notes for our sessions (--no-context-files); this
	// extension is the only notes source, rebuilt per call from disk. The
	// same handler folds in the after-undo / changed-outside notice (one
	// custom message, reported once via its persisted marker entry).
	pi.on("context_with_system", async (event, ctx) => {
		const manager = ctx.sessionManager;
		let entries: ReturnType<typeof manager.getEntries>;
		let contextEntries: ReturnType<typeof manager.buildContextEntries>;
		try {
			entries = manager.getEntries();
			contextEntries = manager.buildContextEntries();
		} catch {
			return undefined;
		}
		let messages = event.messages;
		let changed = false;
		const meta = chatMetaFromEntries(entries);
		if (meta.mainFolder) {
			const text = assembleProjectNotesText({
				mainFolder: meta.mainFolder,
				kind: meta.kind,
				cwd: manager.getCwd(),
				entries: contextEntries,
				contextWindow: ctx.model?.contextWindow,
			});
			if (text) {
				messages = insertProjectNotes(messages, text);
				changed = true;
			}
		}
		// A folder-moved line the app left for the next call (its custom entry stands just
		// before that prompt): told once, here, never as part of the user's own message.
		const moved = folderMovedNoticeText(entries);
		if (moved) {
			messages = insertProjectNotes(messages, moved);
			changed = true;
		}

		// The lazy menu: one matched block right after the notes, recomputed
		// per call from the latest user message. After a compaction the
		// kept-after-compaction names take the opened set's place.
		try {
			const compacted = contextEntries.some((e) => e.type === "compaction");
			const block = await buildMenuBlock({
				items: menuItemsFor(ctx),
				userText: latestUserText(messages),
				contextWindow: ctx.model?.contextWindow,
				openedNames: compacted ? keptOpenedNames(entries) : openedNamesFromEntries(entries),
				needsOptions: { pythonPath: skillsPythonPath() },
			});
			if (block) {
				messages = insertProjectNotes(messages, block);
				changed = true;
			}
		} catch {}

		// Turned off mid-task: opened skills now switched off get one line,
		// once (persisted marker), folded into the undo/outside notice when
		// both fire so they ride a single custom message.
		const turnedOff = turnedOffSkillNames(entries);
		const turnedText = turnedOff.map((n) => turnedOffLine(n)).join(" ");
		if (turnedOff.length > 0) {
			pi.appendEntry("runmyai-skill-off", { names: turnedOff });
		}

		const notice = computeUndoNotice({
			allEntries: entries,
			contextEntries,
			cwd: manager.getCwd(),
			meta,
			undoRoot: join(dirname(dirname(getAgentDir())), "undo", manager.getSessionId()),
		});
		if (notice) {
			pi.appendEntry("runmyai-outside", notice.marker);
			const message: CustomMessage = {
				role: "custom",
				customType: notice.marker.files.length > 0 ? "runmyai-outside" : "runmyai-undo",
				content: turnedText ? `${notice.content} ${turnedText}` : notice.content,
				display: false,
				details: notice.marker,
				timestamp: Date.now(),
			};
			messages = [...messages, message];
			changed = true;
		} else if (turnedText) {
			const message: CustomMessage = {
				role: "custom",
				customType: "runmyai-skill-off",
				content: turnedText,
				display: false,
				details: { names: turnedOff },
				timestamp: Date.now(),
			};
			messages = [...messages, message];
			changed = true;
		}
		return changed ? { messages } : undefined;
	});
}
