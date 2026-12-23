import { existsSync } from "node:fs";
import { dirname, join } from "node:path";
import type { AgentMessage } from "@earendil-works/pi-agent-core";
import { getCurrentSystemMessage } from "@earendil-works/pi-ai";
import { Type } from "typebox";
import { getAgentDir } from "../../config.ts";
import { appNote } from "../../core/app-note.ts";
import { chatMetaFromEntries } from "../../core/chat-meta.ts";
import { estimateTokens } from "../../core/compaction/compaction.ts";
import type { ExtensionAPI, ExtensionContext } from "../../core/extensions/types.ts";
import { getJobRegistry } from "../../core/jobs/registry.ts";
import { SAVE_SECRET_TOOL_DESCRIPTION, SAVE_SECRET_TOOL_RESULT } from "../../core/jobs/secret-texts.ts";
import type { CustomMessage } from "../../core/messages.ts";
import type { SessionEntry, SessionProjection } from "../../core/session-manager.ts";
import { undoSafeChatId } from "../../core/undo/snapshots.ts";
import { CHAT_SEARCH_TOOL_NAME, createChatSearchTool } from "./chat-search.ts";
import { type CompactDetails, compactSteps, latestNotes, type Summarizer } from "./compaction.ts";
import { estimateTextTokens, restoreUnfinishedReply, stripSecretPicks } from "./context-fit.ts";
import { insertDateLines } from "./date-line.ts";
import {
	buildMenuItems,
	CORE_TOOL_NAMES,
	findMenuItems,
	findNoMatchText,
	type MenuItem,
	menuBudgetTokens,
	nothingInstalledText,
	toolInstructions,
	turnedOffLine,
	turnedOffSkillNames,
	youHaveText,
} from "./menu.ts";
import { insertUserNews, projectNotes, touchedFiles } from "./notes.ts";
import { createOpenToolDefinition } from "./open-tool.ts";
import { openingEntryType, userInstructions, withOpening } from "./opening.ts";
import { createTokenWingProvider } from "./provider.ts";
import {
	getSkillCatalog,
	isSkillDisabled,
	openSkill,
	type SkillCatalogEntry,
	type SkillSources,
	skillsNodeModulesFor,
	skillsPythonPathFor,
} from "./skills.ts";
import { cutNoteRefusedText, hasCutNote, messagesTokens, shortenChat, shortenNewest, withEdits } from "./trim.ts";
import { computeUndoNotice } from "./undo-notice.ts";

/**
 * The entry ids of the hook's [messages], when they are the messages of [projection]; undefined when they are not
 * (a message still on its way into the chat file), and nothing can be told about where each one came from.
 */
function alignedEntryIds(projection: SessionProjection, messages: readonly AgentMessage[]): string[] | undefined {
	const shown = projection.entries.flatMap(({ sourceEntry, messages: own }) =>
		own.filter((m) => m.role !== "system").map((message) => ({ id: sourceEntry.id, message })),
	);
	const same =
		shown.length === messages.length &&
		shown.every(
			({ message }, i) => message.role === messages[i]!.role && message.timestamp === messages[i]!.timestamp,
		);
	return same ? shown.map(({ id }) => id) : undefined;
}

/** The text blocks of one assistant message, joined (the pick answer is its first line). */
function assistantText(message: unknown): string {
	const content = (message as { content?: unknown })?.content;
	if (typeof content === "string") return content;
	if (!Array.isArray(content)) return "";
	return content
		.filter(
			(b): b is { type: string; text: string } =>
				typeof b === "object" && b !== null && (b as { type?: unknown }).type === "text",
		)
		.map((b) => b.text)
		.join("\n");
}

/** Shown when a reply filled the context even after compacting. */
/** A chat that fills no more of the context than this once it is shortened needs no summary. */
const SHORT_ENOUGH = 0.35;

const contextFullText =
	"The context filled up before the reply was finished, even after compacting. Start a new chat or choose a longer context length.";

export default function tokenWingExtension(pi: ExtensionAPI): void {
	// The hidden pick's answer: the model's next reply in this session is
	// read as the one-number pick (anything else is none). Only in RPC
	// mode, where the app tracks the waiting job behind it.
	pi.on("message_end", async (event, ctx) => {
		if (ctx.mode !== "rpc") return undefined;
		if (event.message.role !== "assistant") return undefined;
		if (!getJobRegistry().hasPendingSecretPick(ctx.sessionManager.getSessionId())) return undefined;
		// Which picks have actually reached this session's context (a
		// followUp pick queued behind the current turn has not, and this
		// message must not answer it).
		const delivered = new Set<string>();
		for (const entry of ctx.sessionManager.getEntries()) {
			if (entry.type !== "custom_message" || entry.customType !== "runmyai-secret-pick") continue;
			const pickId = (entry as { details?: { pickId?: unknown } }).details?.pickId;
			if (typeof pickId === "string") delivered.add(pickId);
		}
		getJobRegistry().answerSecretPickText(ctx.sessionManager.getSessionId(), assistantText(event.message), delivered);
		return undefined;
	});

	pi.registerProvider(createTokenWingProvider());
	pi.registerTool(createOpenToolDefinition());
	pi.registerTool(createChatSearchTool());

	// The save-secret tool: offers the user the save pop-up (the app
	// answers through the registry; the outcome reaches the model as a
	// notice, never as this result). No value argument exists.
	pi.registerTool({
		name: "save_secret",
		label: "Save password",
		description: SAVE_SECRET_TOOL_DESCRIPTION,
		parameters: Type.Object({
			description: Type.String({ description: 'The name to offer, e.g. "GitHub token"' }),
		}),
		execute: async (_toolCallId, params, signal, _onUpdate, ctx) => {
			if (signal?.aborted) throw new Error("Operation aborted");
			await getJobRegistry().requestSecretSave(ctx.sessionManager.getSessionId(), params.description, signal);
			return {
				content: [{ type: "text" as const, text: SAVE_SECRET_TOOL_RESULT }],
				details: undefined,
			};
		},
	});

	// --- Skills catalog + menu helpers (shared actuals above) -------------

	const entriesOf = (ctx: ExtensionContext): SessionEntry[] => {
		try {
			return ctx.sessionManager.getEntries();
		} catch {
			return [];
		}
	};

	/** The session of an extension context (its chat's disabled-skills bucket). */
	const sessionIdOf = (ctx: ExtensionContext): string => {
		try {
			return ctx.sessionManager.getSessionId();
		} catch {
			return "";
		}
	};

	/** Catalog sources for this chat: the main folder's project skills (code chats) plus our folder. */
	const skillSourcesFor = (ctx: ExtensionContext): SkillSources => {
		const meta = chatMetaFromEntries(entriesOf(ctx));
		return {
			projectDir: meta.kind === "chat" ? null : meta.mainFolder,
			oursDir: join(dirname(dirname(getAgentDir())), "skills"),
			sessionId: sessionIdOf(ctx),
		};
	};

	const skillsPythonPath = (): string | null => skillsPythonPathFor(getAgentDir()) ?? null;
	const skillsNodeModules = (): string | null => skillsNodeModulesFor(getAgentDir()) ?? null;

	const latestUserEntryId = (entries: readonly SessionEntry[]): string | null => {
		for (let i = entries.length - 1; i >= 0; i--) {
			const entry = entries[i];
			if (entry.type === "message" && entry.message.role === "user") return entry.id;
		}
		return null;
	};

	const openOptionsFor = (ctx: ExtensionContext, catalog?: readonly SkillCatalogEntry[]) => {
		const contextWindow = ctx.model?.contextWindow;
		const tokens = ctx.getContextUsage()?.tokens;
		return {
			contextWindow,
			freeTokens:
				contextWindow !== undefined && tokens !== null && tokens !== undefined
					? Math.max(0, contextWindow - tokens)
					: contextWindow,
			pythonPath: skillsPythonPath(),
			nodeModulesDir: skillsNodeModules(),
			...(catalog
				? {
						availableSkillNames: [
							...new Set(catalog.filter((e) => !e.shadowed && !e.disabled).map((e) => e.name)),
						],
						installedSkillNames: [
							...new Set(catalog.filter((e) => !e.shadowed && !e.disabled).map((e) => e.name)),
						],
					}
				: {}),
		};
	};

	const recordSkillOpen = (ctx: ExtensionContext, name: string): void => {
		pi.appendEntry("runmyai-skill", { name, at: latestUserEntryId(entriesOf(ctx)) });
	};

	const menuItemsFor = (ctx: ExtensionContext, catalog?: readonly SkillCatalogEntry[]): MenuItem[] =>
		buildMenuItems({
			skills: catalog ?? getSkillCatalog(skillSourcesFor(ctx)),
			tools: pi.getAllTools(),
			activeTools: pi.getActiveTools(),
		});

	const availableNames = (items: readonly MenuItem[]): string => {
		if (items.length === 0) return nothingInstalledText;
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
			"Runs one of your installed skills by its name from the list of installed skills. Leave out args to get the skill's full instructions first.",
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
			const name = params.name.trim().replace(/^["'`]+|["'`]+$/g, "");
			const args = params.args;
			const entries = entriesOf(ctx);
			const catalog = getSkillCatalog(skillSourcesFor(ctx));

			// (1) A skill name opens the skill (switches applied).
			const skill = catalog.find(
				(e) => e.name === name && !e.shadowed && !e.disableModelInvocation && e.description.trim() !== "",
			);
			if (skill) {
				if (isSkillDisabled(skill.name, sessionIdOf(ctx))) return textResult(turnedOffLine(skill.name), true);
				const opened = await openSkill(skill, skillArgText(args), openOptionsFor(ctx, catalog));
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
				const picked = findMenuItems(items, query, menuBudgetTokens(ctx.model?.contextWindow));
				if (picked.length === 0) {
					return textResult(
						query ? findNoMatchText(query, availableNames(items)) : youHaveText(availableNames(items)),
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

	// A note that stands for cut text must never end up in a file: the model saw it in place of what an earlier
	// step wrote, and copied it.
	pi.on("tool_call", async (event) => {
		if (event.toolName !== "write" && event.toolName !== "edit") return undefined;
		const input = event.input as { content?: unknown; edits?: { newText?: unknown }[] };
		const texts = [input.content, ...(Array.isArray(input.edits) ? input.edits.map((e) => e?.newText) : [])];
		if (!texts.some((text) => typeof text === "string" && hasCutNote(text))) return undefined;
		return { block: true, reason: cutNoteRefusedText };
	});

	// /skill:name labels anywhere in the sent text expand to the opened skill;
	// a saved prompt takes the text after its label (up to the next label) as
	// its arguments. Unknown names stay literal; disabled ones are replaced by
	// the turned-off line only when opened earlier in this chat.
	pi.on("input", async (event, ctx) => {
		const text = event.text;
		if (!text.includes("/skill:")) return undefined;
		const entries = entriesOf(ctx);
		const catalog = getSkillCatalog(skillSourcesFor(ctx));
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
			const skill = catalog.find((e) => e.name === name && !e.shadowed && e.description.trim() !== "");
			if (!skill) continue;
			if (isSkillDisabled(skill.name, sessionIdOf(ctx))) {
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
				opened = await openSkill(skill, argText, openOptionsFor(ctx, catalog));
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

	// Before each LLM call: put the latest unfinished reply back from its partial deltas, and leave out the finished
	// secret picks (question and answer). Nothing else is ever left out here: a chat that gets too long is compacted.
	pi.on("context", async (event, ctx) => {
		const manager = ctx.sessionManager;
		let entries: ReturnType<typeof manager.getEntries>;
		try {
			entries = manager.getEntries();
		} catch {
			return undefined;
		}
		const entryIds = alignedEntryIds(manager.buildSessionProjection(), event.messages);
		const restored = restoreUnfinishedReply(event.messages, entries, entryIds, ctx.model);
		const messages = stripSecretPicks(restored, entries);
		return messages !== event.messages ? { messages } : undefined;
	});

	// Then, with the full transcript: the opening's own parts (installed skills, project notes), the date lines, and
	// the news of this call. Pi's own loader never loads notes or skills for our sessions (--no-context-files,
	// --no-skills); this extension is their only source.
	pi.on("context_with_system", async (event, ctx) => {
		const manager = ctx.sessionManager;
		let entries: ReturnType<typeof manager.getEntries>;
		let branch: ReturnType<typeof manager.getBranch>;
		let contextEntries: ReturnType<typeof manager.buildContextEntries>;
		try {
			entries = manager.getEntries();
			branch = manager.getBranch();
			contextEntries = manager.buildContextEntries();
		} catch {
			return undefined;
		}
		const meta = chatMetaFromEntries(entries);

		// Turned off mid-task: opened skills now switched off get one line,
		// once (persisted marker), folded into the undo/outside notice when
		// both fire so they ride a single custom message.
		// (A paused reply that goes on must stay the last message: all news waits for the call after it.)
		const goesOn = event.messages.at(-1)?.role === "assistant";
		const turnedOff = goesOn ? [] : turnedOffSkillNames(entries, sessionIdOf(ctx));
		const turnedText = turnedOff.map((n) => turnedOffLine(n)).join(" ");

		let messages = event.messages;
		try {
			const cwd = manager.getCwd();
			messages = withOpening({
				messages,
				branch,
				items: menuItemsFor(ctx, getSkillCatalog(skillSourcesFor(ctx))),
				instructions: userInstructions(),
				notes: projectNotes({
					mainFolder: meta.mainFolder,
					kind: meta.kind,
					cwd,
					entries: contextEntries,
					contextWindow: ctx.model?.contextWindow,
				}),
				exists: existsSync,
				touchedSince: (index) => new Set(touchedFiles(branch.slice(index), cwd).map((f) => f.path)),
				reported: turnedOff,
				contextWindow: ctx.model?.contextWindow,
				save: (record) => pi.appendEntry(openingEntryType, record),
			});
		} catch {}
		messages = insertDateLines(insertUserNews(messages, branch), entries);
		let changed =
			messages.length !== event.messages.length || messages.some((message, i) => message !== event.messages[i]);

		if (turnedOff.length > 0) {
			pi.appendEntry("runmyai-skill-off", { names: turnedOff });
		}

		const notice = goesOn
			? undefined
			: computeUndoNotice({
					allEntries: entries,
					contextEntries,
					cwd: manager.getCwd(),
					meta,
					undoRoot: join(dirname(dirname(getAgentDir())), "undo", undoSafeChatId(manager.getSessionId())),
				});
		if (notice) {
			pi.appendEntry("runmyai-outside", notice.marker);
		}
		const news = [notice?.content, turnedText].filter(Boolean).join(" ");
		if (notice?.content) {
			const content = appNote(news);
			const message: CustomMessage = {
				role: "custom",
				customType: notice.marker.files.length > 0 ? "runmyai-outside" : "runmyai-undo",
				content,
				display: false,
				details: notice.marker,
				timestamp: Date.now(),
			};
			messages = [...messages, message];
			changed = true;
			// Also saved as a custom message: the copy above covers this call, the
			// persisted one rides every later context (and survives a failed call).
			try {
				pi.sendMessage(
					{ customType: message.customType, content, display: false, details: notice.marker },
					{ triggerTurn: false },
				);
			} catch {}
		} else if (turnedText) {
			const message: CustomMessage = {
				role: "custom",
				customType: "runmyai-skill-off",
				content: appNote(turnedText),
				display: false,
				details: { names: turnedOff },
				timestamp: Date.now(),
			};
			messages = [...messages, message];
			changed = true;
			try {
				pi.sendMessage(
					{
						customType: "runmyai-skill-off",
						content: appNote(turnedText),
						display: false,
						details: { names: turnedOff },
					},
					{ triggerTurn: false },
				);
			} catch {}
		}
		return changed ? { messages } : undefined;
	});

	// --- Our own compaction, through Pi's hook ------------------------------
	// Pi decides when (see _compactionSettings in agent-session.ts), writes the entries and sends the events; the
	// compaction module owns the trim, the summary, the check and the carried part.
	/** The chat's size after the last failed summary; undefined once one worked. */
	let sizeAtFailure: number | undefined;

	/** From the first compaction on, the model can look things up in the original chat. */
	const offerChatSearch = (): void => {
		const active = pi.getActiveTools();
		if (!active.includes(CHAT_SEARCH_TOOL_NAME)) pi.setActiveTools([...active, CHAT_SEARCH_TOOL_NAME]);
	};

	pi.on("session_start", async (_event, ctx) => {
		const compacted = ctx.sessionManager
			.buildContextEntries()
			.some((e) => e.type === "compaction" || (e.type === "context_edit" && e.replacement !== null));
		if (compacted) offerChatSearch();
	});

	pi.on("session_before_compact", async (event, ctx) => {
		const fail = (reason: string) => {
			pi.appendEntry("runmyai-compact-failed", { reason });
			return { cancel: true };
		};
		const model = ctx.model;
		if (!model) return fail("no model is selected");
		const summarize: Summarizer = async (system, userText) => {
			const response = await ctx.modelRegistry
				.streamSimple(
					model,
					{
						systemPrompt: system,
						messages: [
							{
								role: "user",
								content: [{ type: "text", text: userText }],
								timestamp: Date.now(),
							} as never,
						],
					},
					{ signal: event.signal, sessionId: sessionIdOf(ctx), cacheRetention: "none" },
				)
				.result();
			event.signal.throwIfAborted();
			if (response.stopReason === "error") throw new Error(response.errorMessage ?? "model error");
			if (response.stopReason === "length") throw new Error("the summary hit the length cap and is incomplete");
			if (response.content.some((b) => b.type === "toolCall")) throw new Error("the model tried to call a tool");
			const text = response.content
				.filter((b): b is { type: "text"; text: string } => b.type === "text")
				.map((b) => b.text)
				.join("\n");
			return { text, usage: response.usage };
		};
		const projection = ctx.sessionManager.buildSessionProjection();
		const chat = shortenChat(projection);
		// (what every request carries besides the messages: the instructions, the tools and the compacted part)
		const system = getCurrentSystemMessage(projection.messages);
		const fixed = (system ? estimateTokens(system) : 0) + estimateTextTokens(event.preparation.previousSummary ?? "");
		const size = fixed + messagesTokens(withEdits(chat.items, chat.edits).map((item) => item.message));
		// (in the engine's own count where there is one: the estimate can be far off, as for Chinese or Hindi)
		const before = fixed + messagesTokens(chat.items.map((item) => item.message));
		const tokens = event.preparation.tokensBefore * (size / before);
		// After a failed summary the next automatic try waits until the chat has grown again: the shortened steps do
		// for now, and trying at every step would hold up the task.
		const failedJustNow =
			event.reason === "threshold" &&
			sizeAtFailure !== undefined &&
			size < sizeAtFailure + model.contextWindow * 0.1;
		if (tokens <= model.contextWindow * SHORT_ENOUGH || chat.kept === 0 || failedJustNow) {
			shortenNewest(chat, 0, fixed, model.contextWindow);
			if (chat.edits.size > 0) offerChatSearch();
			return { edits: chat.edits };
		}
		try {
			const { summary, notes, usage } = await compactSteps({
				messages: withEdits(chat.items.slice(0, chat.kept), chat.edits).map((item) => item.message),
				previousNotes: latestNotes(event.branchEntries),
				previousSummary: event.preparation.previousSummary,
				contextWindow: model.contextWindow,
				userWroteLater: chat.items.slice(chat.kept).some((item) => item.message.role === "user"),
				signal: event.signal,
				summarize,
			});
			sizeAtFailure = undefined;
			offerChatSearch();
			const summaryTokens = estimateTextTokens(summary);
			shortenNewest(
				chat,
				chat.kept,
				system ? estimateTokens(system) + summaryTokens : summaryTokens,
				model.contextWindow,
			);
			const keptIds = new Set(chat.items.slice(chat.kept).map((item) => item.id));
			const details: CompactDetails = { version: 2, notes };
			return {
				// (the summarised messages are gone from the model's context: only what stays beside it is edited)
				edits: new Map([...chat.edits].filter(([id]) => keptIds.has(id))),
				compaction: {
					summary,
					firstKeptEntryId: chat.items[chat.kept]!.id,
					tokensBefore: event.preparation.tokensBefore,
					estimatedTokensAfter: summaryTokens,
					usage,
					details,
				},
			};
		} catch (e) {
			if (event.signal.aborted) return { cancel: true };
			const failure = e instanceof Error ? e.message : String(e);
			sizeAtFailure = size;
			pi.appendEntry("runmyai-compact-failed", { reason: failure });
			shortenNewest(chat, 0, fixed, model.contextWindow);
			if (chat.edits.size > 0) offerChatSearch();
			return { edits: chat.edits, failure };
		}
	});

	// A reply cut off because the context filled up, again after compacting: said in the chat, under what was written.
	pi.on("agent_settled", async (_event, ctx) => {
		for (const entry of ctx.sessionManager.getBranch().toReversed()) {
			if (entry.type === "custom" && entry.customType === "runmyai-compact-stop") return;
			if (entry.type !== "message") continue;
			if (entry.message.role === "assistant" && entry.message.stopReason === "length") {
				pi.appendEntry("runmyai-compact-stop", { reason: contextFullText });
			}
			return;
		}
	});
}
