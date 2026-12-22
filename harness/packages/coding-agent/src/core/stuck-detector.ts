import { createHash } from "node:crypto";
import type { AssistantMessage } from "@earendil-works/pi-ai";

/** User-facing line when a reply is stopped for repeating its own text. */
export const STUCK_STOP_TEXT_TEXT = "Stopped: the reply repeated the same text over and over.";

export type StuckStopReason = "text";

export interface StuckStop {
	reason: StuckStopReason;
	text: string;
}

export interface ObservedToolEnd {
	toolName: string;
	args: unknown;
	resultText: string;
	isError: boolean;
}

function stableStringify(value: unknown): string {
	if (Array.isArray(value)) return `[${value.map(stableStringify).join(",")}]`;
	if (value && typeof value === "object") {
		const entries = Object.entries(value as Record<string, unknown>).sort(([a], [b]) => (a < b ? -1 : 1));
		return `{${entries.map(([k, v]) => `${JSON.stringify(k)}:${stableStringify(v)}`).join(",")}}`;
	}
	return JSON.stringify(value) ?? "undefined";
}

function plainText(text: string): string {
	return text
		.replace(/\x1b\[[0-9;]*m/g, "")
		.replace(/\s+/g, " ")
		.trim();
}

/** The whole result; only clock times and durations are left out (they differ in every run of the same step). */
function resultSignature(text: string): string {
	const timeless = plainText(text)
		.replace(/\b\d{1,2}:\d{2}(:\d{2}(\.\d+)?)?\b/g, "#")
		.replace(/\b\d+(\.\d+)?\s?(ms|s|secs?|seconds?|m|mins?|minutes?)\b/g, "#");
	return createHash("sha256").update(timeless).digest("hex");
}

function shortDetail(args: unknown): string {
	if (typeof args !== "object" || args === null) return "";
	const record = args as Record<string, unknown>;
	const detail =
		typeof record.path === "string"
			? record.path
			: typeof record.command === "string"
				? record.command
				: typeof record.value === "string"
					? record.value
					: "";
	return detail.replace(/\s+/g, " ").trim().slice(0, 60);
}

function describeStep(toolName: string, args: unknown): string {
	const detail = shortDetail(args);
	return detail ? `${toolName} ${detail}` : toolName;
}

/**
 * The stuck detector: watches one run's tool executions and streamed text and
 * queues a note for the model (the same steps again and again) or stops the run (repeated reply text mid-reply). Repeated steps
 * are only ever noted, never stopped: some loops are real work.
 * Pure observation: the session layer delivers notes at turn boundaries and
 * acts on stops.
 */
export class StuckDetector {
	private signatures: string[] = [];
	private descriptions: string[] = [];
	private notes: string[] = [];
	private _stopReason: StuckStopReason | undefined;

	/** Start a new run: all counters and queued notes reset. */
	resetRun(): void {
		this.signatures = [];
		this.descriptions = [];
		this.notes = [];
		this._stopReason = undefined;
	}

	get stopReason(): StuckStopReason | undefined {
		return this._stopReason;
	}

	/** Take the stop to report (once), with its user-facing line. */
	consumeStop(): StuckStop | undefined {
		if (!this._stopReason) return undefined;
		const stop: StuckStop = { reason: "text", text: STUCK_STOP_TEXT_TEXT };
		this._stopReason = undefined;
		return stop;
	}

	/** Drain queued notes (model-facing texts) in order. */
	takeNotes(): string[] {
		const texts = this.notes;
		this.notes = [];
		return texts;
	}

	private queuePatternNote(repeats: number, cycleLength: number): void {
		const steps = this.descriptions.slice(-cycleLength).join(" then ");
		const noun = cycleLength === 1 ? "step" : "steps";
		this.notes.push(
			`You have run the same ${noun} ${repeats} times in a row with the same result (${steps}). If that is intended, carry on. If not, try a different approach, or tell the user you are stuck.`,
		);
	}

	observeToolEnd(obs: ObservedToolEnd): void {
		const signature = `${obs.toolName}|${stableStringify(obs.args)}|${resultSignature(obs.resultText)}|${obs.isError ? 1 : 0}`;
		this.signatures.push(signature);
		this.descriptions.push(describeStep(obs.toolName, obs.args));

		// Pattern rule: smallest cycle (1-3 steps) whose trailing repetitions
		// reach a threshold acts on this step.
		for (const cycleLength of [1, 2, 3]) {
			const cycle = this.signatures.slice(-cycleLength).join("\u0000");
			let repeats = 0;
			for (let startIdx = this.signatures.length - cycleLength; startIdx >= 0; startIdx -= cycleLength) {
				if (this.signatures.slice(startIdx, startIdx + cycleLength).join("\u0000") !== cycle) break;
				repeats++;
			}
			if (repeats >= 5) {
				if (repeats === 5 || repeats === 10) this.queuePatternNote(repeats, cycleLength);
				break;
			}
		}
	}

	/**
	 * Observe a streaming partial assistant message. Returns true when the
	 * same long line has repeated five times consecutively (stop now).
	 */
	observePartial(message: AssistantMessage): boolean {
		if (this._stopReason === "text") return true;
		const lines: string[] = [];
		for (const block of message.content) {
			const text = block.type === "thinking" ? block.thinking : block.type === "text" ? block.text : "";
			for (const line of text.split("\n")) {
				const trimmed = line.trim();
				if (trimmed) lines.push(trimmed);
			}
		}
		if (lines.length < 5) return false;
		const last = lines[lines.length - 1];
		if (last.length < 20) return false;
		let run = 0;
		for (let i = lines.length - 1; i >= 0 && lines[i] === last; i--) run++;
		if (run >= 5) {
			this._stopReason = "text";
			return true;
		}
		return false;
	}
}
