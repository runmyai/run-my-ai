import { mkdirSync, renameSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import type { AgentMessage } from "@earendil-works/pi-agent-core";
import { Type } from "typebox";
import { getAgentDir } from "../../config.ts";
import { chatMetaFromEntries } from "../../core/chat-meta.ts";
import type { ExtensionAPI, ExtensionContext } from "../../core/extensions/types.ts";
import { getJobRegistry } from "../../core/jobs/registry.ts";
import { SAVE_SECRET_TOOL_DESCRIPTION, SAVE_SECRET_TOOL_RESULT } from "../../core/jobs/secret-texts.ts";
import { type CustomMessage, createCustomMessage } from "../../core/messages.ts";
import type { SessionEntry } from "../../core/session-manager.ts";
import { undoSafeChatId } from "../../core/undo/snapshots.ts";
import {
	compactStreakOf,
	latestCompactDetails,
	renderArchive,
	runOurCompaction,
	type Summarizer,
	stopSwitchText,
} from "./compaction.ts";
import { applyContextFit, restoreUnfinishedReply, stripSecretPicks } from "./context-fit.ts";
import { insertDateLines } from "./date-line.ts";
import { getTokenWingEngine } from "./engine-state.ts";
import {
	buildMenuBlock,
	buildMenuItems,
	CORE_TOOL_NAMES,
	findNoMatchText,
	keptOpenedNames,
	type MenuItem,
	menuBudgetTokens,
	nothingInstalledText,
	openedNamesFromEntries,
	pickMenuLines,
	toolInstructions,
	turnedOffLine,
	turnedOffSkillNames,
	youHaveText,
} from "./menu.ts";
import { assembleProjectNotesText, folderMovedNoticeText, insertProjectNotes, notesReserveTokens } from "./notes.ts";
import { createOpenToolDefinition } from "./open-tool.ts";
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
		(e): e is Extract<SessionEntry, { type: "message" }> | Extract<SessionEntry, { type: "custom_message" }> =>
			(e.type === "message" && e.message.role !== "system") || e.type === "custom_message",
	);
	if (messageEntries.length !== messages.length) return undefined;
	for (let i = 0; i < messages.length; i++) {
		const entry = messageEntries[i]!;
		const expected =
			entry.type === "custom_message"
				? createCustomMessage(entry.customType, entry.content ?? [], entry.display, entry.details, entry.timestamp)
				: entry.message;
		if (JSON.stringify(expected) !== JSON.stringify(messages[i])) return undefined;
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
				const picked = pickMenuLines(items, query, {
					budgetTokens: menuBudgetTokens(ctx.model?.contextWindow),
					openedNames: [],
				});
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

		// Finished secret picks leave the context (question and answer);
		// the prefix before them is untouched for the cached prefix.
		const stripped = stripSecretPicks(restored, entries);
		const stripChanged = stripped !== restored;

		let messages = stripped;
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
		return restoreChanged || stripChanged || fitChanged ? { messages } : undefined;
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
		let messages = insertDateLines(event.messages, entries);
		let changed = messages.length !== event.messages.length;
		const meta = chatMetaFromEntries(entries);
		if (meta.mainFolder || meta.kind === "code") {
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
			const catalog = getSkillCatalog(skillSourcesFor(ctx));
			const block = await buildMenuBlock({
				items: menuItemsFor(ctx, catalog),
				userText: latestUserText(messages),
				contextWindow: ctx.model?.contextWindow,
				openedNames: compacted ? keptOpenedNames(entries) : openedNamesFromEntries(entries),
				needsOptions: {
					pythonPath: skillsPythonPath(),
					nodeModulesDir: skillsNodeModules(),
					installedSkillNames: [...new Set(catalog.filter((e) => !e.shadowed && !e.disabled).map((e) => e.name))],
				},
			});
			if (block) {
				messages = insertProjectNotes(messages, block);
				changed = true;
			}
		} catch {}

		// Turned off mid-task: opened skills now switched off get one line,
		// once (persisted marker), folded into the undo/outside notice when
		// both fire so they ride a single custom message.
		const turnedOff = turnedOffSkillNames(entries, sessionIdOf(ctx));
		const turnedText = turnedOff.map((n) => turnedOffLine(n)).join(" ");
		if (turnedOff.length > 0) {
			pi.appendEntry("runmyai-skill-off", { names: turnedOff });
		}

		const notice = computeUndoNotice({
			allEntries: entries,
			contextEntries,
			cwd: manager.getCwd(),
			meta,
			undoRoot: join(dirname(dirname(getAgentDir())), "undo", undoSafeChatId(manager.getSessionId())),
		});
		if (notice) {
			pi.appendEntry("runmyai-outside", notice.marker);
			const content = turnedText ? `${notice.content} ${turnedText}` : notice.content;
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
				content: turnedText,
				display: false,
				details: { names: turnedOff },
				timestamp: Date.now(),
			};
			messages = [...messages, message];
			changed = true;
			try {
				pi.sendMessage(
					{ customType: "runmyai-skill-off", content: turnedText, display: false, details: { names: turnedOff } },
					{ triggerTurn: false },
				);
			} catch {}
		}
		return changed ? { messages } : undefined;
	});

	// --- Our own compaction, through Pi's hook ------------------------------
	// Pi owns the cut, the entry append and the events; the compaction module
	// owns the trim, the summary, the check and the carried part. Triggers:
	// the Compact button (manual), 80% at agent end, 95% at turn end. Pi's own
	// automatic compaction stays off (the app binds with it disabled).
	let compactingNow = false;
	let stopSwitchFired = false;

	pi.on("session_before_compact", async (event, ctx) => {
		const fail = (reason: string) => {
			pi.appendEntry("runmyai-compact-failed", { reason });
			return { cancel: true };
		};
		const model = ctx.model;
		if (!model) return fail("no model is selected");
		if (stopSwitchFired) return fail(stopSwitchText);
		const previousDetails = latestCompactDetails(event.branchEntries);
		const streak = compactStreakOf(event.branchEntries);
		if (streak >= 3) {
			stopSwitchFired = true;
			// One line for one event (I-5): the stop entry only, no failure twin.
			pi.appendEntry("runmyai-compact-stop", { reason: stopSwitchText });
			return { cancel: true };
		}
		// The archive lives in the session cwd (a root the read tool may enter
		// even for Chat-kind chats, whose session dir sits outside files/) —
		// I-4b. Look-back is read/rg over this file.
		const archivePath = join(ctx.cwd, "archive.md");
		const summarize: Summarizer = async (system, userText, signal) => {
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
					{ signal: signal ?? event.signal, sessionId: sessionIdOf(ctx), cacheRetention: "none" },
				)
				.result();
			if (response.stopReason === "error") throw new Error(response.errorMessage ?? "model error");
			if (response.stopReason === "length") throw new Error("the summary hit the length cap and is incomplete");
			if (response.content.some((b) => b.type === "toolCall")) throw new Error("the model tried to call a tool");
			const text = response.content
				.filter((b): b is { type: "text"; text: string } => b.type === "text")
				.map((b) => b.text)
				.join("\n");
			return { text, usage: response.usage };
		};
		compactingNow = true;
		try {
			const outcome = await runOurCompaction({
				preparation: event.preparation,
				previousDetails,
				previousSummary: event.preparation.previousSummary,
				archivePath,
				contextWindow: model.contextWindow,
				signal: event.signal,
				summarize,
			});
			if (outcome.cancelled) return fail(outcome.reason);
			// Stop switch bookkeeping: a compaction whose summary alone is at
			// least three quarters of what was there before barely helped.
			const after = outcome.result.estimatedTokensAfter ?? 0;
			const ineffective = after >= event.preparation.tokensBefore * 0.75;
			outcome.result.details!.ineffectiveStreak = ineffective ? streak + 1 : 0;
			if (outcome.result.details!.ineffectiveStreak >= 3) {
				stopSwitchFired = true;
				pi.appendEntry("runmyai-compact-stop", { reason: stopSwitchText });
			}
			// The look-back archive: whole branch as text, §§ by user turn.
			try {
				mkdirSync(dirname(archivePath), { recursive: true });
				const tmp = `${archivePath}.tmp`;
				writeFileSync(tmp, renderArchive(event.branchEntries));
				renameSync(tmp, archivePath);
			} catch (e) {
				console.error(`[compaction] archive write failed: ${e instanceof Error ? e.message : String(e)}`);
			}
			return { compaction: outcome.result };
		} catch (e) {
			return fail(e instanceof Error ? e.message : String(e));
		} finally {
			compactingNow = false;
		}
	});

	const maybeTrigger = (ctx: ExtensionContext, fraction: number): void => {
		if (compactingNow || stopSwitchFired) return;
		try {
			const tokens = ctx.getContextUsage()?.tokens;
			const window = ctx.model?.contextWindow;
			if (tokens && window && tokens >= window * fraction) {
				// Claim the slot before Pi queues the compaction (I-6): a second
				// trigger between here and the hook must not double-fire. The
				// hook's finally and the compact/failed events release it; a
				// synchronous throw here releases it immediately (I-2 residue).
				compactingNow = true;
				try {
					ctx.compact();
				} catch {
					compactingNow = false;
				}
			}
		} catch {}
	};

	pi.on("session_compact", async () => {
		compactingNow = false;
	});

	pi.on("session_compact_failed", async () => {
		compactingNow = false;
	});

	pi.on("agent_end", async (_event, ctx) => {
		maybeTrigger(ctx, 0.8);
	});

	pi.on("turn_end", async (_event, ctx) => {
		maybeTrigger(ctx, 0.95);
	});
}
