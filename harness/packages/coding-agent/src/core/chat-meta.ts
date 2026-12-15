import type { SessionEntry } from "./session-manager.ts";

/**
 * The `runmyai-chat` snapshot fields the app keeps in sync over
 * `set_chat_meta`: the latest such custom entry wins, whole. Parsed in
 * this one place for both rpc-mode (the wire) and the TokenWing
 * extension (the chat's folder and kind).
 */
export interface ChatMetaData {
	kind: "chat" | "code" | null;
	pin: number | null;
	archivedAt: string | null;
	sort: number | null;
	modelFileId: string | null;
	contextLength: number | null;
	mainFolder: string | null;
	extraFolders: string[];
	/** Canonical paths the user picked with `@` in this chat (read-only allowances), deduped. */
	allowedReads: string[];
}

/** The latest `runmyai-chat` snapshot in [entries], with defaults before the first one. */
export function chatMetaFromEntries(entries: readonly SessionEntry[]): ChatMetaData {
	const data: ChatMetaData = {
		kind: null,
		pin: null,
		archivedAt: null,
		sort: null,
		modelFileId: null,
		contextLength: null,
		mainFolder: null,
		extraFolders: [],
		allowedReads: [],
	};
	for (let i = entries.length - 1; i >= 0; i--) {
		const entry = entries[i];
		if (entry.type !== "custom" || entry.customType !== "runmyai-chat") continue;
		const raw = entry.data as Record<string, unknown> | undefined;
		if (!raw || typeof raw !== "object") return data;
		if (raw.kind === "chat" || raw.kind === "code") data.kind = raw.kind;
		if (typeof raw.pin === "number") data.pin = raw.pin;
		if (typeof raw.archivedAt === "string") data.archivedAt = raw.archivedAt;
		if (typeof raw.sort === "number") data.sort = raw.sort;
		if (typeof raw.modelFileId === "string") data.modelFileId = raw.modelFileId;
		if (typeof raw.contextLength === "number") data.contextLength = raw.contextLength;
		if (typeof raw.mainFolder === "string") data.mainFolder = raw.mainFolder;
		if (Array.isArray(raw.extraFolders)) {
			data.extraFolders = raw.extraFolders.filter((f): f is string => typeof f === "string");
		}
		if (Array.isArray(raw.allowedReads)) {
			data.allowedReads = [...new Set(raw.allowedReads.filter((f): f is string => typeof f === "string"))];
		}
		return data;
	}
	return data;
}
