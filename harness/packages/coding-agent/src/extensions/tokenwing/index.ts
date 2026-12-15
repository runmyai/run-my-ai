import { dirname, join } from "node:path";
import type { AgentMessage } from "@earendil-works/pi-agent-core";
import { getAgentDir } from "../../config.ts";
import { chatMetaFromEntries } from "../../core/chat-meta.ts";
import type { ExtensionAPI } from "../../core/extensions/types.ts";
import type { CustomMessage } from "../../core/messages.ts";
import type { SessionEntry } from "../../core/session-manager.ts";
import { applyContextFit, restoreUnfinishedReply } from "./context-fit.ts";
import { getTokenWingEngine } from "./engine-state.ts";
import { assembleProjectNotesText, folderMovedNoticeText, insertProjectNotes, notesReserveTokens } from "./notes.ts";
import { createOpenToolDefinition } from "./open-tool.ts";
import { createTokenWingProvider } from "./provider.ts";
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

export default function tokenWingExtension(pi: ExtensionAPI): void {
	pi.registerProvider(createTokenWingProvider());
	pi.registerTool(createOpenToolDefinition());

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
	pi.on("context_with_system", (event, ctx) => {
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
				content: notice.content,
				display: false,
				details: notice.marker,
				timestamp: Date.now(),
			};
			messages = [...messages, message];
			changed = true;
		}
		return changed ? { messages } : undefined;
	});
}
