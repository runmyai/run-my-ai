import type { AgentMessage } from "@earendil-works/pi-agent-core";
import type { SessionEntry } from "../../core/session-manager.ts";
import { tokenWingEngineEntryType } from "./engine-state.ts";

const WEEKDAYS = ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"];
const MONTHS = [
	"January",
	"February",
	"March",
	"April",
	"May",
	"June",
	"July",
	"August",
	"September",
	"October",
	"November",
	"December",
];

/** The custom message type of the line; it is built per call and never saved in the chat file. */
export const dateLineType = "runmyai-date";

/**
 * The wording of the line (kept out of the instructions on purpose: a line
 * that changes there would make the model read the whole chat again).
 */
export function dateLineText(when: Date, system: string, model: string | undefined): string {
	const day = `${WEEKDAYS[when.getDay()]}, ${when.getDate()} ${MONTHS[when.getMonth()]} ${when.getFullYear()}`;
	return `Date: ${day} · System: ${system}${model ? ` · Model: ${model}` : ""}`;
}

function systemName(): string {
	if (process.platform === "win32") return "Windows";
	if (process.platform === "darwin") return "macOS";
	return "Linux";
}

/**
 * One short line with the date, the system and the model's name before the
 * first user message, and again before a later one when its calendar day
 * (local time) or the model differs from the last line. Everything comes from
 * what is stored (message timestamps, the saved engine settings' model name,
 * model changes), so the same chat gives the same lines on every call and the
 * engine's cached text stays valid.
 */
export function insertDateLines(messages: readonly AgentMessage[], entries: readonly SessionEntry[]): AgentMessage[] {
	// The model's name in force at each user message, found by walking the file in order.
	// (Only a name the app gave: the engine's model id is a file path on the user's disk, never shown to the
	// model. Without a name the line leaves the model part out.)
	const nameAt = new Map<number, string | undefined>();
	let named: string | undefined;
	for (const entry of entries) {
		if (entry.type === "custom" && entry.customType === tokenWingEngineEntryType) {
			const name = (entry.data as { modelName?: unknown } | null | undefined)?.modelName;
			if (typeof name === "string" && name.trim()) named = name.trim();
		} else if (entry.type === "message" && entry.message.role === "user") {
			nameAt.set(entry.message.timestamp, named);
		}
	}
	const system = systemName();
	const out: AgentMessage[] = [];
	let lastDay: string | undefined;
	let lastName: string | undefined;
	let first = true;
	for (const message of messages) {
		if (message.role === "user") {
			const when = new Date(message.timestamp);
			const day = `${when.getFullYear()}-${when.getMonth()}-${when.getDate()}`;
			const name = nameAt.has(message.timestamp) ? nameAt.get(message.timestamp) : named;
			if (first || day !== lastDay || name !== lastName) {
				out.push({
					role: "custom",
					customType: dateLineType,
					content: dateLineText(when, system, name),
					display: false,
					timestamp: message.timestamp,
				});
				first = false;
				lastDay = day;
				lastName = name;
			}
		}
		out.push(message);
	}
	return out;
}
