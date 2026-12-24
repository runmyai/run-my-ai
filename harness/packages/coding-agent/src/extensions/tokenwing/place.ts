import type { AgentMessage } from "@earendil-works/pi-agent-core";
import { appNote } from "../../core/app-note.ts";
import type { SessionEntry } from "../../core/session-manager.ts";

/**
 * A fixed place in the chat: right after what was its last message when something was told there. What the app tells
 * the model is put into every later request at the same place, word for word: a model whose memory cannot go back
 * reads the whole chat again when anything before the end differs.
 */
export interface Place {
	role: string;
	timestamp: number;
	/** The app's own messages after it (they get another time once they are in the chat file, so they are counted). */
	after?: number;
}

/** The place after the last of [messages]; undefined when there is none to go by. */
export function placeAtEnd(messages: readonly AgentMessage[]): Place | undefined {
	let after = 0;
	for (let i = messages.length - 1; i >= 0; i--) {
		const { role, timestamp } = messages[i]!;
		if (role === "custom") after++;
		else return role === "system" ? undefined : { role, timestamp, ...(after > 0 ? { after } : {}) };
	}
	return undefined;
}

/** The message of [messages] that [place] is right after; undefined when it left the chat. */
export function messageAt(messages: readonly AgentMessage[], place: Place): AgentMessage | undefined {
	let index = messages.findLastIndex((m) => m.role === place.role && m.timestamp === place.timestamp);
	if (index < 0) return undefined;
	for (let n = place.after ?? 0; n > 0 && messages[index + 1]?.role === "custom"; n--) index++;
	return messages[index];
}

/** The custom message type of a note told in the middle of a chat; it is built per call and never saved as a message. */
export const toldNoteType = "runmyai-told";
/** The custom message type of a change of the opening; built per call too. */
export const openingChangeType = "runmyai-opening-change";
const toldTypes = new Set([toldNoteType, openingChangeType]);

/** What an entry of a note told in the middle of a chat holds besides its own data. */
export interface ToldNote {
	at: Place;
	text: string;
}

const toldNoteOf = (entry: SessionEntry): ToldNote | undefined => {
	if (entry.type !== "custom" || (entry.customType !== "runmyai-outside" && entry.customType !== "runmyai-skill-off"))
		return undefined;
	const data = entry.data as Partial<ToldNote> | undefined;
	return data?.at && data.text ? (data as ToldNote) : undefined;
};

/**
 * [out] (made from the chat's own [messages]) with every note told so far where it was told: those saved in
 * [branch], then [now], the one of this call.
 */
export function insertToldNotes(
	out: readonly AgentMessage[],
	messages: readonly AgentMessage[],
	branch: readonly SessionEntry[],
	now?: ToldNote,
): AgentMessage[] {
	const notes = [...branch.map(toldNoteOf), now].filter((note) => note !== undefined);
	const result = [...out];
	for (const { at, text } of notes) {
		const message = messageAt(messages, at);
		let index = message ? result.indexOf(message) + 1 : 0;
		if (index === 0) continue;
		// (after what was told there before it)
		while (toldTypes.has((result[index] as { customType?: string } | undefined)?.customType ?? "")) index++;
		result.splice(index, 0, {
			role: "custom",
			customType: toldNoteType,
			content: appNote(text),
			display: false,
			timestamp: at.timestamp,
		});
	}
	return result;
}
