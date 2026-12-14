import type { AgentMessage } from "@earendil-works/pi-agent-core";
import type { ExtensionAPI } from "../../core/extensions/types.ts";
import type { SessionEntry } from "../../core/session-manager.ts";
import { applyContextFit, restoreUnfinishedReply } from "./context-fit.ts";
import { getTokenWingEngine } from "./engine-state.ts";
import { createTokenWingProvider } from "./provider.ts";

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
		const entryIds = alignedEntryIds(manager.buildContextEntries(), event.messages);
		const restored = restoreUnfinishedReply(event.messages, entries, entryIds, ctx.model);
		const restoreChanged = restored !== event.messages;

		let messages = restored;
		let fitChanged = false;
		const settings = getTokenWingEngine(manager.getSessionId());
		const contextLength = ctx.model?.contextWindow;
		if (settings && contextLength) {
			const fitted = await applyContextFit(
				messages,
				restoreChanged ? undefined : entryIds,
				contextLength,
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
}
