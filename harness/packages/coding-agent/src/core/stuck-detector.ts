import type { AssistantMessage } from "@earendil-works/pi-ai";

/** The progress question injected by the fix-and-test rule and every ~30 steps. */
export const STUCK_PROGRESS_QUESTION = "Are you making progress, or stuck in a loop?";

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

function normalizeForSignature(text: string): string {
	return text
		.replace(/\x1b\[[0-9;]*m/g, "")
		.replace(/\s+/g, " ")
		.trim()
		.replace(/\d+(\.\d+)?/g, "#")
		.slice(0, 500);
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

interface FixTestEntry {
	count: number;
	errorSig: string;
	failedCount: number | null;
	lastStepIndex: number;
}

/**
 * The stuck detector: watches one run's tool executions and streamed text and
 * queues notes for the model (pattern repeats, fix-and-test loops, every-30-
 * steps) or stops the run (repeated reply text mid-reply). Repeated steps
 * are only ever noted, never stopped: some loops are real work.
 * Pure observation: the session layer delivers notes at turn boundaries and
 * acts on stops.
 */
export class StuckDetector {
	private signatures: string[] = [];
	private descriptions: string[] = [];
	private notes: Array<{ kind: "pattern" | "question"; text: string }> = [];
	private fixTest = new Map<string, FixTestEntry>();
	private stepCount = 0;
	private _stopReason: StuckStopReason | undefined;

	/** Start a new run: all counters and queued notes reset. */
	resetRun(): void {
		this.signatures = [];
		this.descriptions = [];
		this.notes = [];
		this.fixTest.clear();
		this.stepCount = 0;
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
		const texts = this.notes.map((n) => n.text);
		this.notes = [];
		return texts;
	}

	private queuePatternNote(repeats: number, cycleLength: number): void {
		const steps = this.descriptions.slice(-cycleLength).join(" then ");
		const noun = cycleLength === 1 ? "step" : "steps";
		const text =
			repeats === 5
				? `Note: you have run the same ${noun} ${repeats} times in a row with the same result (${steps}). If that is intended, carry on. If not, try a different approach, or tell the user you are stuck.`
				: `Note: the same ${noun} ${cycleLength === 1 ? "has" : "have"} now run ${repeats} times in a row with the same result (${steps}). If that is intended, carry on. If not, try a different approach, or tell the user you are stuck.`;
		// A pattern warning replaces any progress question queued this turn.
		this.notes = this.notes.filter((n) => n.kind !== "question");
		this.notes.push({ kind: "pattern", text });
	}

	private queueQuestion(): void {
		if (this.notes.some((n) => n.kind === "pattern")) return;
		if (this.notes.some((n) => n.kind === "question")) return;
		this.notes.push({ kind: "question", text: STUCK_PROGRESS_QUESTION });
	}

	observeToolEnd(obs: ObservedToolEnd): void {
		this.stepCount++;
		const signature = `${obs.toolName}|${stableStringify(obs.args)}|${normalizeForSignature(obs.resultText)}|${obs.isError ? 1 : 0}`;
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

		this.observeFixTest(obs);
		if (this.stepCount % 30 === 0) this.queueQuestion();
	}

	private observeFixTest(obs: ObservedToolEnd): void {
		if (obs.toolName !== "bash") return;
		const command = shortDetail(obs.args);
		if (!command) return;
		const key = command;
		if (!obs.isError) {
			this.fixTest.delete(key);
			return;
		}
		const lines = obs.resultText
			.split("\n")
			.map((l) => l.trim())
			.filter(Boolean);
		const lastLine = lines.length > 0 ? normalizeForSignature(lines[lines.length - 1]) : "";
		const exitMatch = /exit code[:\s]*(-?\d+)/i.exec(obs.resultText);
		const errorSig = `${exitMatch ? exitMatch[1] : ""}|${lastLine}`;
		const failedMatch = /(\d+)\s+(?:failed|errors?)\b/.exec(obs.resultText.slice(-2000));
		const failedCount = failedMatch ? Number(failedMatch[1]) : null;
		const prev = this.fixTest.get(key);
		const interveningChange = prev !== undefined && this.stepCount > prev.lastStepIndex + 1;
		let count: number;
		if (prev && prev.errorSig === errorSig && interveningChange) {
			// Fewer failures than last time is progress: start the count over.
			count =
				failedCount !== null && prev.failedCount !== null && failedCount < prev.failedCount ? 1 : prev.count + 1;
		} else {
			count = 1;
		}
		this.fixTest.set(key, { count, errorSig, failedCount, lastStepIndex: this.stepCount });
		if (count === 5 || count === 10) this.queueQuestion();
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
