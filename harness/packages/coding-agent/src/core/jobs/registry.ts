// Job registry: who owns which background job, the notices log, and the
// delivery rules that tell the model when jobs finish, fail, or wait.
// The helper (Rust) owns the processes; this owns the meaning. One live
// instance per harness process (the tokenwing engine-state pattern):
// rpc-mode wires the RPC event sink and session handles into it.

import {
	appendFileSync,
	closeSync,
	existsSync,
	mkdirSync,
	openSync,
	readFileSync,
	readSync,
	renameSync,
	rmSync,
	statSync,
	writeFileSync,
} from "node:fs";
import { homedir, tmpdir } from "node:os";
import { delimiter, dirname, isAbsolute, join, resolve, sep } from "node:path";
import { StringDecoder } from "node:string_decoder";
import { getAgentDir } from "../../config.ts";
import { sanitizeBinaryOutput } from "../../utils/shell.ts";
import { getToolPath } from "../../utils/tools-manager.ts";
import { isExtractableExt, MAX_EXTRACT_BYTES, requestExtractedText } from "../tools/extract-text.ts";
import { HelperClient, type HelperEvent, type HelperExitInfo, type HelperJobInfo } from "./helper-client.ts";
import {
	SECRET_PICK_WRONG_ANSWER_LINE,
	SECRET_SAVE_NOT_SAVED_LINE,
	secretPickQuestionText,
	secretSaveSavedLine,
} from "./secret-texts.ts";

export type JobKind = "command" | "user" | "terminal";

/**
 * Add the shared skills Node env to a command's environment: its
 * `node_modules/.bin` first on PATH and its `node_modules` on NODE_PATH
 * (ESM imports also resolve through the symlink in each installed skill).
 */
export function withSkillNodeEnv(env: Record<string, string | undefined>): Record<string, string> {
	const out: Record<string, string> = {};
	for (const [key, value] of Object.entries(env)) {
		if (value !== undefined) out[key] = value;
	}
	const skillsNode = process.env.RUNMYAI_SKILLS_NODE;
	if (!skillsNode) return out;
	const nodeModules = join(skillsNode, "node_modules");
	const bin = join(nodeModules, ".bin");
	const pathDirs = (out.PATH ?? "").split(delimiter).filter(Boolean);
	if (!pathDirs.includes(bin)) out.PATH = [bin, ...pathDirs].join(delimiter);
	const nodeDirs = (out.NODE_PATH ?? "").split(delimiter).filter(Boolean);
	if (!nodeDirs.includes(nodeModules)) out.NODE_PATH = [nodeModules, ...nodeDirs].join(delimiter);
	return out;
}
export type StopBy = "user" | "model" | "system";

export interface SessionHandle {
	sessionId: string;
	getSessionFile(): string | null;
	getCwd(): string;
	isStreaming(): boolean;
	/** The chat's last reply was paused by the user (its chat file says so): news then never wakes the model. */
	isPaused?(): boolean;
	appendJobEntry(data: Record<string, unknown>): void;
	/** Records a password fill in the chat file (display-only entry; never sent to the model). */
	appendPasswordEntered?(jobId: string): void;
	/** Appends the hidden secret-pick question as a custom message (display:false). */
	appendSecretPick?(text: string, details: Record<string, unknown>): Promise<void>;
	/** Records a finished secret pick (custom entry; the context strip reads it). */
	appendSecretPickDone?(data: Record<string, unknown>): void;
	sendNotice(
		content: string,
		opts: { deliverAs?: "steer" | "followUp" | "nextTurn"; triggerTurn?: boolean; noticeIds: string[] },
	): Promise<void>;
}

export interface JobRecord {
	jobId: string;
	sessionId: string;
	kind: JobKind;
	command: string;
	startedAt: number;
	spoolPath: string;
	pid?: number;
	helperPid?: number;
	backgrounded: boolean;
	stopBy?: StopBy;
	passwordCancelled?: boolean;
	/** Stopped because nobody answered its password prompt in time. */
	passwordUnanswered?: boolean;
	/** Runs out when a password prompt stays unanswered (see passwordAnswerMs). */
	passwordTimer?: ReturnType<typeof setTimeout>;
	/** A password fill is in: the next echo_on means the program accepted it. */
	passwordFilled?: boolean;
	readyText?: string;
	/** The job's tmp folder, removed when the job ends. */
	tmpDir?: string;
	/** Last output time (epoch ms) driving the quiet-reminder ladder. */
	lastOutputAt: number;
	/** Ladder points already fired in the current silence stretch. */
	quietStage: number;
	/** The model's own next-reminder choice for this job, if any. */
	remindOverride?: { kind: "at"; atMs: number } | { kind: "never" };
	quietTimer?: ReturnType<typeof setTimeout>;
	/** Waiting for input / a password right now (suppresses quiet reminders). */
	waiting: boolean;
	cpuPercent?: number;
	exit?: HelperExitInfo;
	newestLine?: string;
	listeningPorts?: number[];
	/** The user ended the waiting on this job: its news never wakes the model, it rides with the next message. */
	noWake?: boolean;
	/** Stopped because the app was closing (not the user's choice about this job). */
	appClosing?: boolean;
}

export interface PendingNotice {
	noticeId: string;
	sessionId: string;
	kind: string;
	text: string;
	jobId?: string;
	createdAt: number;
}

export type WaitOutcome =
	| { status: "exited"; exit: HelperExitInfo }
	| { status: "background"; reason: "timeout" | "aborted" | "waiting"; elapsedMs: number }
	/** The wait was aborted and the job is being stopped (with its process group), not moved to the background. */
	| { status: "stopped"; elapsedMs: number };

interface Waiter {
	resolve: (outcome: WaitOutcome) => void;
	onData?: (chunk: Buffer) => void;
	timer?: ReturnType<typeof setTimeout>;
	onAbort?: () => void;
	/** When the wait ends (epoch ms), and what ends it: for holding the wait while a password box is open. */
	deadline?: number;
	onTimeout?: () => void;
	/** The wait left when it was held (a password box open); undefined when not held. */
	heldRemaining?: number;
}

// (an OSC code ends at its own BEL or ESC \: one line can carry two, with text between, as sudo's session markers do)
const ANSI_RE = /\u001b\[[0-9;?]*[ -/]*[@-~]|\u001b\][^\u0007\u001b]*(\u0007|\u001b\\)|\u001b[@-Z\\-_]/g;

/** Raw terminal bytes → model-readable text: ANSI stripped, carriage-return
 * overwrites collapsed to the last segment per line, controls sanitised. */
export function toModelText(bytes: Buffer | string): string {
	let text = typeof bytes === "string" ? bytes : bytes.toString("utf8");
	text = text.replace(/\r\n/g, "\n").replace(ANSI_RE, "");
	text = sanitizeBinaryOutput(text);
	return text
		.split("\n")
		.map((line) => {
			const idx = line.lastIndexOf("\r");
			return idx >= 0 ? line.slice(idx + 1) : line;
		})
		.join("\n");
}

/** One-line command preview for notices (~120 chars, newlines flattened). */
export function commandPreview(command: string): string {
	const flat = command.replace(/\s+/g, " ").trim();
	return flat.length > 120 ? `${flat.slice(0, 117)}...` : flat;
}

export function formatDuration(ms: number): string {
	const totalSec = Math.round(ms / 1000);
	if (totalSec < 60) return `${totalSec} s`;
	const min = Math.floor(totalSec / 60);
	const sec = totalSec % 60;
	if (min < 60) return sec === 0 ? `${min} min` : `${min} min ${sec} s`;
	const hours = Math.floor(min / 60);
	return `${hours} h ${min % 60} min`;
}

function tailLines(text: string, count: number): string {
	const lines = text.replace(/\n+$/, "").split("\n");
	return lines.slice(-count).join("\n");
}

export function finishedNoticeText(command: string, exit: HelperExitInfo, tail: string): string {
	return `Background job finished: ${commandPreview(command)}\nExit code 0, ran ${formatDuration(exit.durationMs ?? 0)}.\nLast output:\n${tail.trim() ? tailLines(tail, 20) : "(no output)"}`;
}

export function failedNoticeText(command: string, exit: HelperExitInfo, tail: string): string {
	const head =
		exit.signal !== undefined
			? `Terminated by signal ${exit.signal}, ran ${formatDuration(exit.durationMs ?? 0)}.`
			: `Exit code ${exit.code ?? "?"}, ran ${formatDuration(exit.durationMs ?? 0)}.`;
	return `Background job failed: ${commandPreview(command)}\n${head} Its full output is kept with this chat.\nLast 20 lines:\n${tailLines(tail, 20)}`;
}

export function stoppedByUserNoticeText(command: string): string {
	return `The user stopped this background job before it finished: ${commandPreview(command)}\nDo not start the same job again on your own. If you still need its result, try another way, or ask the user whether you may start it again.`;
}

export function appClosedNoticeText(command: string): string {
	return `Background job stopped because the app was closed: ${commandPreview(command)}\nIt did not finish. Start it again if it is still needed.`;
}

export function passwordCancelledNoticeText(command: string): string {
	return `The user cancelled the password for ${commandPreview(command)}, so the command was stopped.`;
}

export function waitingInputNoticeText(jobId: string, command: string, tail: string): string {
	return `Background job ${jobId} (${commandPreview(command)}) is waiting for input. Last output:\n${tail}\nType the answer with the job tool, or leave it running.`;
}

export function passwordNoticeText(command: string): string {
	return `Command ${commandPreview(command)} is waiting for the user to type a password. Go on with work that doesn't need it; if nothing else can be done, tell the user you are waiting for the password and stop.`;
}

/** Who answered a password prompt: a saved password (by its name; never its value) or the user typing it. */
export function passwordEnteredLine(command: string, savedName?: string): string {
	return savedName
		? `The saved password "${savedName}" was entered for ${commandPreview(command)}.`
		: `The user typed the password for ${commandPreview(command)}.`;
}

export function passwordEnteredNoticeText(jobId: string, command: string, savedName?: string): string {
	return `${passwordEnteredLine(command, savedName)} It goes on as background job ${jobId}. You will be told when it finishes.`;
}

export function passwordUnansweredNoticeText(command: string, minutes: number): string {
	return `Nobody answered the password for ${commandPreview(command)} within ${minutes} minutes, so the command was stopped.`;
}

export function listeningNoticeText(jobId: string, command: string, port: number): string {
	return `Background job ${jobId} (${commandPreview(command)}) is now listening on port ${port}.`;
}

export function readyTextNoticeText(jobId: string, command: string, readyText: string): string {
	return `Background job ${jobId} (${commandPreview(command)}) now shows the text you asked for: "${readyText}".`;
}

/** [working]: the job itself used the CPU or the disk in the last minute, only its output is missing. */
export function quietReminderText(jobId: string, command: string, silenceMs: number, working: boolean): string {
	const head = `Background job ${jobId} (${commandPreview(command)}) has shown no output for ${formatDuration(silenceMs)}`;
	return working
		? `${head}, but it is still using the CPU or the disk. Look at it and decide what to do.`
		: `${head} and is not using the CPU or the disk. It may be stuck. Look at it and decide what to do.`;
}

export function takeoverNoticeText(jobs: { jobId: string; command: string; startedAt: number }[], now: number): string {
	const lines = jobs.map(
		(j) =>
			`- ${j.jobId} — ${commandPreview(j.command)} — still running (started ${formatDuration(now - j.startedAt)} ago)`,
	);
	return `Part of the app restarted. These background jobs are still running:\n${lines.join("\n")}`;
}

export function helperCrashedNoticeText(jobs: { jobId: string; command: string }[]): string {
	const lines = jobs.map((j) => `- ${j.jobId} — ${commandPreview(j.command)}`);
	return `A problem in the app ended these background jobs:\n${lines.join("\n")}\nTheir saved output is kept with this chat. Start them again if they are still needed.`;
}

export function bundleNoticeTexts(texts: string[]): string {
	if (texts.length === 1) return texts[0]!;
	return `Some background jobs changed state:\n${texts.join("\n\n")}`;
}

export interface RegistryOptions {
	client: HelperClient;
	agentDir?: string;
	bundleWindowMs?: number;
	now?: () => number;
	/** Quiet-reminder ladder points in ms (default 10m, 30m, 1h, 2h, 3h, 5h, then every 5h). */
	quietLadderMs?: number[];
	/** Step between ladder points past the last listed one. */
	quietStepMs?: number;
	/** How long a hidden pick waits for the model's answer before falling back to the box (default 300s). */
	pickTimeoutMs?: number;
	/** How long a `$NAME` fill waits for the app's answer (default 300s: the app may be
	 *  sitting in the master-password dialog; on expiry the fill answers "no such name"). */
	fillTimeoutMs?: number;
	/** How long a save-secret pop-up waits for the user (default 300s; on expiry it answers not-saved). */
	saveTimeoutMs?: number;
	/** How long a command's password prompt waits for an answer before it is stopped like a Cancel (default 300s). */
	passwordAnswerMs?: number;
}

const DEFAULT_QUIET_LADDER_MS = [10 * 60_000, 30 * 60_000, 3_600_000, 7_200_000, 10_800_000, 18_000_000];

/** From this point of the ladder on (1 h) a job that is still working is reported too: it may be going in circles. */
const WORKING_FIRST_STAGE = 2;
/** What a job must have used in the last minute to count as working: CPU (% of one core) or disk. */
const WORKING_CPU_PERCENT = 2;
const WORKING_DISK_BYTES = 64 * 1024;

/** How much of a terminal's screen history the app gets when it opens the terminal. */
const TERMINAL_HISTORY_BYTES = 256 * 1024;

export class JobRegistry {
	private readonly client: HelperClient;
	private readonly agentDir: string;
	private readonly bundleWindowMs: number;
	private readonly now: () => number;
	private readonly quietLadderMs: number[];
	private readonly quietStepMs: number;
	private rpcEventSink: (event: Record<string, unknown>) => void = () => {};
	private readonly handles = new Map<string, SessionHandle>();
	private readonly jobs = new Map<string, JobRecord>();
	private readonly waiters = new Map<string, Waiter>();
	private readonly terminals = new Map<string, string>();
	private notices: PendingNotice[] = [];
	private readonly bundleTimers = new Map<string, ReturnType<typeof setTimeout>>();
	private readonly updatedAt = new Map<string, number>();
	private readonly readySeen = new Set<string>();
	private readonly takeoverNoticed = new Set<string>();
	private focusedSessionId: string | null = null;
	private wakeHandler: ((sessionId: string) => void) | null = null;
	/** The chats deleted in this run: no news is kept for them. */
	private readonly forgotten = new Set<string>();
	private hosting = false;
	private started = false;
	private unsubscribers: Array<() => void> = [];
	/** Events that arrived before their job's registry record (spawn reply race), replayed on registration. */
	private readonly bufferedEvents = new Map<string, HelperEvent[]>();
	private readonly crashNoticed = new Set<string>();
	/** Hidden secret picks waiting for the model's one-number answer, by pick id. */
	private readonly pendingPicks = new Map<
		string,
		{ pickId: string; jobId: string; sessionId: string; entryIds: string[]; timer?: ReturnType<typeof setTimeout> }
	>();
	/** `$NAME` fill requests waiting for the app's answer, by request id. */
	private readonly pendingFills = new Map<
		string,
		{
			resolve: (value: string | null) => void;
			reject: (error: Error) => void;
			timer: ReturnType<typeof setTimeout>;
			onAbort?: () => void;
			signal?: AbortSignal;
		}
	>();
	private fillSeq = 0;
	/** Save-secret pop-ups waiting for the app's answer, by request id. */
	private readonly pendingSaves = new Map<
		string,
		{
			resolve: (outcome: { saved: boolean; name?: string }) => void;
			reject: (error: Error) => void;
			sessionId: string;
			timer: ReturnType<typeof setTimeout>;
			onAbort?: () => void;
			signal?: AbortSignal;
		}
	>();
	private saveSeq = 0;
	private readonly pickTimeoutMs: number;
	private readonly fillTimeoutMs: number;
	private readonly saveTimeoutMs: number;
	private readonly passwordAnswerMs: number;
	/** What happened at a command's password prompt, by job, for its result (the bash tool takes them). */
	private readonly passwordNotes = new Map<string, string[]>();
	/** Foreground exits nobody waited on yet, for the next waitForJob (bounded). */
	private readonly recentExits = new Map<string, HelperExitInfo>();
	// Per-process salt: fill and save ids must not restart at the same value after a
	// harness restart and collide with requests the app still holds.
	private readonly harnessAskSalt = Math.random().toString(36).slice(2, 8);
	/** Jobs whose spawn is in flight: their helper events queue until registered. */
	private readonly spawningJobs = new Set<string>();
	private readonly spawnQueues = new Map<string, HelperEvent[]>();
	/** A command's output from before its call waits for it (a quick one can even have ended): handed over then. */
	private readonly earlyOutput = new Map<string, Buffer[]>();
	/** The first welcome ran the restart takeover; later ones only resync. */
	private takeoverDone = false;

	constructor(opts: RegistryOptions) {
		this.client = opts.client;
		this.agentDir = opts.agentDir ?? getAgentDir();
		this.bundleWindowMs = opts.bundleWindowMs ?? 1500;
		this.now = opts.now ?? Date.now;
		this.quietLadderMs = opts.quietLadderMs ?? DEFAULT_QUIET_LADDER_MS;
		this.quietStepMs =
			opts.quietStepMs ??
			(this.quietLadderMs.length > 1
				? this.quietLadderMs[this.quietLadderMs.length - 1]! - this.quietLadderMs[this.quietLadderMs.length - 2]!
				: (this.quietLadderMs[0] ?? 600_000));
		this.pickTimeoutMs = Math.max(1, opts.pickTimeoutMs ?? 300_000);
		this.fillTimeoutMs = Math.max(1, opts.fillTimeoutMs ?? 300_000);
		this.saveTimeoutMs = Math.max(1, opts.saveTimeoutMs ?? 300_000);
		this.passwordAnswerMs = Math.max(1, opts.passwordAnswerMs ?? 300_000);
	}

	get helperClient(): HelperClient {
		return this.client;
	}

	get isConfigured(): boolean {
		return this.client.configured;
	}

	setRpcEventSink(sink: (event: Record<string, unknown>) => void): void {
		this.rpcEventSink = sink;
	}

	private rpcEvent(event: Record<string, unknown>): void {
		try {
			this.rpcEventSink(event);
		} catch {
			// A broken listener must not fail the job bookkeeping.
		}
	}

	/** Load persisted records, subscribe to helper events, connect + take over. Best effort. */
	async start(): Promise<void> {
		if (this.started) return;
		this.started = true;
		this.loadLogs();
		this.unsubscribers.push(
			this.client.onEvent((event) => {
				void this.onHelperEvent(event).catch(() => {});
			}),
		);
		this.unsubscribers.push(
			this.client.onDisconnect(() => {
				this.handleHelperDisconnect();
			}),
		);
		this.unsubscribers.push(
			this.client.onWelcome((welcome) => {
				void this.takeover(welcome.jobs, welcome.helperPid).catch(() => {});
			}),
		);
		try {
			await this.client.ensureConnected();
		} catch {
			// Helper down at startup: the next spawn/command reconnects and
			// the welcome takeover runs then.
		}
	}

	dispose(): void {
		for (const record of this.jobs.values()) {
			if (record.quietTimer) clearTimeout(record.quietTimer);
			this.clearPasswordTimer(record);
		}
		for (const timer of this.bundleTimers.values()) clearTimeout(timer);
		this.bundleTimers.clear();
		for (const pick of this.pendingPicks.values()) {
			if (pick.timer) clearTimeout(pick.timer);
		}
		this.pendingPicks.clear();
		for (const id of [...this.pendingFills.keys()]) this.settleFill(id, null, new Error("Operation aborted"));
		for (const id of [...this.pendingSaves.keys()]) this.settleSave(id, null, new Error("Operation aborted"));
		for (const off of this.unsubscribers) off();
		this.unsubscribers = [];
		this.client.close();
		this.started = false;
	}

	// -- session handles -----------------------------------------------------

	registerSession(handle: SessionHandle): void {
		this.handles.set(handle.sessionId, handle);
	}

	unregisterSession(sessionId: string): void {
		this.handles.delete(sessionId);
	}

	/** The active chat: its model is loaded, so finished-job news may start a reply in it. */
	setFocused(sessionId: string | null): void {
		this.focusedSessionId = sessionId;
		if (sessionId && this.notices.some((n) => n.sessionId === sessionId)) this.scheduleBundle(sessionId);
	}

	/**
	 * Who starts the reply when news is ready for the idle active chat. Unset: the registry starts it itself
	 * (deliverNotices). The app sets it: it starts that reply as its own turn, so the reply is shown like any other.
	 */
	setWakeHandler(handler: ((sessionId: string) => void) | null): void {
		this.wakeHandler = handler;
	}

	setHosting(active: boolean): void {
		this.hosting = active;
		if (!active && this.focusedSessionId) this.scheduleBundle(this.focusedSessionId);
	}

	private handle(sessionId: string): SessionHandle | undefined {
		return this.handles.get(sessionId);
	}

	// -- persistence ----------------------------------------------------------

	private get jobsLogPath(): string {
		return join(this.agentDir, "job-registry.jsonl");
	}

	private get noticesLogPath(): string {
		return join(this.agentDir, "job-notices.jsonl");
	}

	private appendLine(path: string, value: unknown): void {
		try {
			mkdirSync(dirname(path), { recursive: true });
			appendFileSync(path, `${JSON.stringify(value)}\n`, "utf8");
		} catch {
			// Best effort: in-memory state still covers this process.
		}
	}

	/** Stream a JSONL log line by line (bounded memory however long it grew). */
	private readLinesChunked(path: string, onLine: (line: string) => void): void {
		if (!existsSync(path)) return;
		const fd = openSync(path, "r");
		try {
			const decoder = new StringDecoder("utf8");
			const buf = Buffer.alloc(1024 * 1024);
			let rest = "";
			for (;;) {
				const read = readSync(fd, buf, 0, buf.length, null);
				if (read === 0) break;
				const lines = `${rest}${decoder.write(buf.subarray(0, read))}`.split("\n");
				rest = lines.pop() ?? "";
				for (const line of lines) {
					if (line.trim()) onLine(line);
				}
			}
			const tail = `${rest}${decoder.end()}`;
			if (tail.trim()) onLine(tail);
		} finally {
			closeSync(fd);
		}
	}

	private loadLogs(): void {
		this.jobs.clear();
		this.readLinesChunked(this.jobsLogPath, (line) => {
			try {
				const rec = JSON.parse(line) as Record<string, unknown>;
				const jobId = rec.jobId as string;
				if (rec.backgrounded === true && this.jobs.has(jobId)) {
					this.jobs.get(jobId)!.backgrounded = true;
					return;
				}
				if (rec.noWake === true && this.jobs.has(jobId)) {
					this.jobs.get(jobId)!.noWake = true;
					return;
				}
				if ((rec.remindNever === true || typeof rec.remindInMs === "number") && this.jobs.has(jobId)) {
					this.jobs.get(jobId)!.remindOverride =
						rec.remindNever === true
							? { kind: "never" }
							: { kind: "at", atMs: Number(rec.remindSetAt ?? 0) + Number(rec.remindInMs) };
					return;
				}
				if (rec.remindClear === true && this.jobs.has(jobId)) {
					this.jobs.get(jobId)!.remindOverride = undefined;
					return;
				}
				if (rec.ended === true && this.jobs.has(jobId)) {
					const existing = this.jobs.get(jobId)!;
					if (existing.backgrounded || existing.kind === "terminal") {
						existing.exit = {
							code: rec.exitCode as number | undefined,
							signal: rec.signal as string | undefined,
							durationMs: rec.durationMs as number | undefined,
						};
					} else {
						// Never backgrounded: drop it like the live path does.
						this.jobs.delete(jobId);
					}
					return;
				}
				if (typeof jobId === "string" && !this.jobs.has(jobId)) {
					this.jobs.set(jobId, {
						jobId,
						sessionId: String(rec.sessionId ?? ""),
						kind: (rec.kind as JobKind) ?? "command",
						command: String(rec.command ?? ""),
						startedAt: Number(rec.startedAt ?? 0),
						spoolPath: String(rec.spoolPath ?? ""),
						pid: rec.pid as number | undefined,
						helperPid: rec.helperPid as number | undefined,
						tmpDir: rec.tmpDir as string | undefined,
						backgrounded: false,
						lastOutputAt: Number(rec.startedAt ?? 0),
						quietStage: 0,
						waiting: false,
					});
				}
			} catch {
				// Damaged line: skip it, keep the rest.
			}
		});
		this.notices = [];
		const delivered = new Set<string>();
		const pending = new Map<string, PendingNotice>();
		this.readLinesChunked(this.noticesLogPath, (line) => {
			try {
				const rec = JSON.parse(line) as Record<string, unknown>;
				if (rec.delivered === true && typeof rec.noticeId === "string") delivered.add(rec.noticeId);
				else if (typeof rec.noticeId === "string" && typeof rec.text === "string") {
					pending.set(rec.noticeId, {
						noticeId: rec.noticeId,
						sessionId: String(rec.sessionId ?? ""),
						kind: String(rec.kind ?? ""),
						text: rec.text,
						jobId: rec.jobId as string | undefined,
						createdAt: Number(rec.createdAt ?? 0),
					});
				}
			} catch {
				// Damaged line: skip.
			}
		});
		this.notices = [...pending.values()].filter((n) => !delivered.has(n.noticeId));
		this.compactLogs();
	}

	/**
	 * Rewrite both logs from the folded state (live records and pending
	 * notices only), so they restart from a bounded size however long
	 * the process ran. Atomic via a sibling temp file + rename.
	 */
	private compactLogs(): void {
		try {
			const jobLines: string[] = [];
			for (const record of this.jobs.values()) {
				jobLines.push(
					JSON.stringify({
						jobId: record.jobId,
						sessionId: record.sessionId,
						kind: record.kind,
						command: record.command,
						startedAt: record.startedAt,
						spoolPath: record.spoolPath,
						pid: record.pid,
						helperPid: record.helperPid,
						...(record.tmpDir ? { tmpDir: record.tmpDir } : {}),
					}),
				);
				if (record.backgrounded) jobLines.push(JSON.stringify({ jobId: record.jobId, backgrounded: true }));
				if (record.noWake) jobLines.push(JSON.stringify({ jobId: record.jobId, noWake: true }));
				if (record.remindOverride?.kind === "never") {
					jobLines.push(JSON.stringify({ jobId: record.jobId, remindNever: true }));
				} else if (record.remindOverride?.kind === "at") {
					const now = this.now();
					jobLines.push(
						JSON.stringify({
							jobId: record.jobId,
							remindInMs: Math.max(0, record.remindOverride.atMs - now),
							remindSetAt: now,
						}),
					);
				}
				if (record.exit) {
					jobLines.push(
						JSON.stringify({
							jobId: record.jobId,
							ended: true,
							exitCode: record.exit.code,
							signal: record.exit.signal,
							durationMs: record.exit.durationMs,
						}),
					);
				}
			}
			this.rewriteLog(this.jobsLogPath, jobLines);
			this.rewriteLog(
				this.noticesLogPath,
				this.notices.map((n) => JSON.stringify(n)),
			);
		} catch {
			// Compaction is best effort: the uncompacted logs still fold.
		}
	}

	private rewriteLog(path: string, lines: string[]): void {
		mkdirSync(dirname(path), { recursive: true });
		const tmp = `${path}.compact-tmp`;
		writeFileSync(tmp, lines.length ? `${lines.join("\n")}\n` : "", "utf8");
		renameSync(tmp, path);
	}

	private mintJobId(): string {
		const rand = Math.random().toString(36).slice(2, 8).padEnd(6, "0");
		return `j${this.now().toString(36)}-${rand}`;
	}

	private mintNoticeId(): string {
		const rand = Math.random().toString(36).slice(2, 10).padEnd(8, "0");
		return `n${this.now().toString(36)}-${rand}`;
	}

	spoolPathFor(sessionId: string, jobId: string): string {
		const file = this.handle(sessionId)?.getSessionFile();
		const dir = file ? join(dirname(file), "jobs") : join(this.agentDir, "jobs");
		return join(dir, `${jobId}.out`);
	}

	/** Remove a job's tmp folder (best effort). */
	private cleanupTmpDir(record: JobRecord): void {
		if (!record.tmpDir) return;
		try {
			rmSync(record.tmpDir, { recursive: true, force: true });
		} catch {
			// A leftover tmp folder is harmless.
		}
	}

	// -- spawning -------------------------------------------------------------

	async spawnJob(opts: {
		sessionId: string;
		kind: JobKind;
		command: string;
		argv: string[];
		env: Record<string, string>;
		cwd: string;
		cols?: number;
		rows?: number;
		readyText?: string;
		signal?: AbortSignal;
		spoolPath?: string;
		/** Secret values the helper masks from the first output byte. */
		masks?: string[];
	}): Promise<JobRecord> {
		await this.client.ensureConnected();
		const jobId = this.mintJobId();
		const spoolPath = opts.spoolPath ?? this.spoolPathFor(opts.sessionId, jobId);
		mkdirSync(dirname(spoolPath), { recursive: true });
		// A model command gets its own tmp folder (TMPDIR, and rg's PDF / Word search through the helper).
		// Keep it short: Unix sockets (108-byte limit, e.g. Chrome) and Windows paths (260 characters) must not overflow.
		let tmpDir: string | undefined;
		if (opts.kind === "command") {
			const sessionFile = this.handle(opts.sessionId)?.getSessionFile();
			const nested = join(sessionFile ? dirname(sessionFile) : this.agentDir, "jobs", "tmp", jobId);
			tmpDir = nested.length > 60 ? join(tmpdir(), `rmai-${jobId}`) : nested;
		}
		// Model commands search with ripgrep (prepended), run skill Python scripts against our shared skills venv
		// when present, and fall back to shipped node/uv at the end of PATH if the PC lacks them. User/terminal jobs
		// keep the user's PATH untouched.
		let spawnEnv = opts.env;
		if (opts.kind === "command") {
			spawnEnv = withSkillNodeEnv(opts.env);
			const dirs = (spawnEnv.PATH ?? "").split(delimiter).filter(Boolean);
			const prepend: string[] = [];
			const rgPath = getToolPath("rg");
			if (rgPath && isAbsolute(rgPath)) prepend.push(dirname(rgPath));
			const skillsPython = process.env.RUNMYAI_SKILLS_PYTHON;
			if (skillsPython && isAbsolute(skillsPython) && existsSync(skillsPython)) {
				prepend.push(dirname(skillsPython));
			}
			const runtimeBin = (process.env.RUNMYAI_RUNTIME_BIN ?? "")
				.split(delimiter)
				.filter((d) => Boolean(d) && !prepend.includes(d) && !dirs.includes(d));
			const userBins: string[] = [];
			if (process.platform === "win32") {
				const appData = process.env.APPDATA;
				if (appData) userBins.push(join(appData, "npm"));
			} else {
				const home = process.env.HOME || homedir();
				userBins.push(join(home, ".npm-global", "bin"), join(home, ".local", "bin"));
			}
			const append = [...new Set([...runtimeBin, ...userBins])].filter(
				(d) => !prepend.includes(d) && !dirs.includes(d),
			);
			const filtered = dirs.filter((d) => !prepend.includes(d));
			const nextPath = [...prepend, ...filtered, ...append].join(delimiter);
			if (nextPath !== (spawnEnv.PATH ?? "")) {
				spawnEnv = { ...spawnEnv, PATH: nextPath };
			}
		}
		let spawnReply: Awaited<ReturnType<HelperClient["spawn"]>>;
		// No helper event for this job is handled before it is registered
		// below: events racing the spawn reply queue and replay after
		// job_started, in arrival order.
		this.spawningJobs.add(jobId);
		this.spawnQueues.set(jobId, []);
		try {
			spawnReply = await this.client.spawn({
				jobId,
				kind: opts.kind,
				argv: opts.argv,
				env: spawnEnv,
				cwd: opts.cwd,
				spoolPath,
				cols: opts.cols ?? 120,
				rows: opts.rows ?? 30,
				...(tmpDir ? { tmpDir } : {}),
				// Spawn-time masks: the helper registers them before the
				// process starts, so no output byte can spool unmasked.
				...(opts.masks?.length ? { masks: opts.masks } : {}),
			});
		} catch (error) {
			this.spawningJobs.delete(jobId);
			this.spawnQueues.delete(jobId);
			if (tmpDir) {
				try {
					rmSync(tmpDir, { recursive: true, force: true });
				} catch {
					// Best effort.
				}
			}
			throw error;
		}
		const { pid } = spawnReply;
		const record: JobRecord = {
			jobId,
			sessionId: opts.sessionId,
			kind: opts.kind,
			command: opts.command,
			startedAt: this.now(),
			spoolPath,
			pid,
			helperPid: this.client.helperPid,
			backgrounded: false,
			readyText: opts.readyText,
			tmpDir,
			lastOutputAt: this.now(),
			quietStage: 0,
			waiting: false,
		};
		this.jobs.set(jobId, record);
		const buffered = this.bufferedEvents.get(jobId);
		if (buffered) {
			this.bufferedEvents.delete(jobId);
			void (async () => {
				for (const e of buffered) await this.onHelperEvent(e);
			})();
		}
		this.appendLine(this.jobsLogPath, {
			jobId,
			sessionId: opts.sessionId,
			kind: opts.kind,
			command: opts.command,
			startedAt: record.startedAt,
			spoolPath,
			pid,
			helperPid: record.helperPid,
			...(tmpDir ? { tmpDir } : {}),
		});
		try {
			this.handle(opts.sessionId)?.appendJobEntry({
				jobId,
				kind: opts.kind,
				command: opts.command,
				startedAt: record.startedAt,
			});
		} catch {
			// The registry log still carries ownership.
		}
		this.rpcEvent({
			type: "job_started",
			jobId,
			sessionId: opts.sessionId,
			kind: opts.kind,
			command: opts.command,
			cwd: opts.cwd,
			spoolPath: record.spoolPath,
			startedAt: record.startedAt,
			backgrounded: false,
		});
		this.spawningJobs.delete(jobId);
		const queued = this.spawnQueues.get(jobId) ?? [];
		this.spawnQueues.delete(jobId);
		for (const event of queued) {
			try {
				await this.onHelperEvent(event);
			} catch {
				// Same loss tolerance as the live subscription.
			}
		}
		return record;
	}

	/**
	 * The moment a job becomes a background job (only model commands can):
	 * flips the flag, persists it for the takeover fold, and tells the app.
	 */
	markBackgrounded(jobId: string): void {
		const record = this.jobs.get(jobId);
		if (!record || record.backgrounded || record.kind !== "command") return;
		record.backgrounded = true;
		this.appendLine(this.jobsLogPath, { jobId, backgrounded: true });
		this.rpcEvent({ type: "job_backgrounded", jobId, sessionId: record.sessionId });
		// What came before it was a background job, and nobody was told.
		const early = this.earlyOutput.get(jobId);
		this.earlyOutput.delete(jobId);
		if (early) this.noticeReadyText(record, toModelText(Buffer.concat(early)));
		for (const port of record.listeningPorts ?? []) this.noticeListening(record, port);
		this.scheduleQuiet(record);
	}

	// -- quiet reminders --------------------------------------------------------
	// The ladder lives here (registry): the helper only reports output times
	// and CPU. Points: ladder…, then every quietStepMs. Any new output
	// restarts the schedule from the first point and clears a pending
	// model override; servers and waiting jobs are never reminded.

	private ladderPoint(stage: number): number {
		if (stage < this.quietLadderMs.length) return this.quietLadderMs[stage]!;
		const last = this.quietLadderMs[this.quietLadderMs.length - 1] ?? 600_000;
		return last + (stage - this.quietLadderMs.length + 1) * this.quietStepMs;
	}

	/** First ladder point strictly after [silenceMs], and its stage. */
	private nextLadderPoint(silenceMs: number): { pointMs: number; stage: number } {
		let stage = 0;
		while (this.ladderPoint(stage) <= silenceMs) stage++;
		return { pointMs: this.ladderPoint(stage), stage };
	}

	private quietEligible(record: JobRecord): boolean {
		return (
			record.kind === "command" &&
			record.backgrounded &&
			!record.exit &&
			!record.waiting &&
			!record.listeningPorts?.length
		);
	}

	private scheduleQuiet(record: JobRecord): void {
		if (record.quietTimer) {
			clearTimeout(record.quietTimer);
			record.quietTimer = undefined;
		}
		if (!this.quietEligible(record)) return;
		const now = this.now();
		let fireAt: number;
		if (record.remindOverride?.kind === "never") return;
		else if (record.remindOverride?.kind === "at") fireAt = record.remindOverride.atMs;
		else fireAt = record.lastOutputAt + this.ladderPoint(record.quietStage);
		const delay = Math.min(Math.max(fireAt - now, 0), 2_147_483_647);
		record.quietTimer = setTimeout(() => {
			record.quietTimer = undefined;
			if (fireAt > this.now()) {
				this.scheduleQuiet(record); // clamped timer: re-evaluate
				return;
			}
			void this.fireQuiet(record);
		}, delay);
	}

	private async fireQuiet(record: JobRecord): Promise<void> {
		if (!this.quietEligible(record)) return;
		const now = this.now();
		const silenceMs = Math.max(0, now - record.lastOutputAt);
		let diskBytes = 0;
		try {
			const snap = await this.client.snapshot(record.jobId, 0);
			if (snap.job.cpuPercent !== undefined) record.cpuPercent = snap.job.cpuPercent;
			diskBytes = snap.job.diskBytes ?? 0;
		} catch {
			// Snapshot unavailable: the last known CPU figure counts.
		}
		const working = (record.cpuPercent ?? 0) >= WORKING_CPU_PERCENT || diskBytes >= WORKING_DISK_BYTES;
		const viaOverride = record.remindOverride?.kind === "at";
		const stage = record.quietStage;
		if (viaOverride) {
			record.remindOverride = undefined;
			// Persist the clear, or a restart fold would resurrect the
			// spent override and fire it again at once.
			this.appendLine(this.jobsLogPath, { jobId: record.jobId, remindClear: true });
		}
		// The ladder resumes from this point: the next due point is the
		// first one strictly after the silence so far. (Without this, an
		// early override would leave quietStage at a point already past
		// and refire immediately.)
		record.quietStage = this.nextLadderPoint(silenceMs).stage;
		// A job that is plainly working is left alone at the first points (a time the model set itself always counts).
		if (viaOverride || !working || stage >= WORKING_FIRST_STAGE) {
			this.createNotice(
				record.sessionId,
				"quiet",
				quietReminderText(record.jobId, record.command, silenceMs, working),
				record.jobId,
			);
		}
		this.scheduleQuiet(record);
	}

	/**
	 * The model's own quiet reminder choice for one job (job tool `remind`):
	 * replaces only the next reminder; after it fires, the default ladder
	 * resumes from that point. Persisted so a restart keeps it.
	 */
	setReminder(jobId: string, reminder: { kind: "never" } | { kind: "in"; ms: number }): void {
		const record = this.jobs.get(jobId);
		if (!record) throw new Error(`Unknown background job ${jobId}. Use list to see the running jobs.`);
		if (reminder.kind === "never") {
			record.remindOverride = { kind: "never" };
			this.appendLine(this.jobsLogPath, { jobId, remindNever: true });
		} else {
			const setAt = this.now();
			record.remindOverride = { kind: "at", atMs: setAt + reminder.ms };
			this.appendLine(this.jobsLogPath, { jobId, remindInMs: reminder.ms, remindSetAt: setAt });
		}
		this.scheduleQuiet(record);
	}

	getJob(jobId: string): JobRecord | undefined {
		return this.jobs.get(jobId);
	}

	listJobs(sessionId?: string): JobRecord[] {
		return [...this.jobs.values()]
			.filter((j) => j.kind !== "terminal")
			.filter((j) => sessionId === undefined || j.sessionId === sessionId)
			.sort((a, b) => a.startedAt - b.startedAt);
	}

	// -- waiting (bash tool foreground) --------------------------------------

	waitForJob(
		jobId: string,
		waitMs: number,
		opts: {
			signal?: AbortSignal;
			onData?: (chunk: Buffer) => void;
			/** Asked when the signal aborts: true stops the job (process group) instead of moving it to the background. */
			stopOnAbort?: () => boolean;
		} = {},
	): Promise<WaitOutcome> {
		const record = this.jobs.get(jobId);
		const early = this.earlyOutput.get(jobId) ?? [];
		this.earlyOutput.delete(jobId);
		for (const chunk of early) opts.onData?.(chunk);
		if (record?.exit) {
			const exit = record.exit;
			// Consume a foreground exit that raced ahead of any waiter
			// (queued at spawn): drop the record like the live path does.
			if (!record.backgrounded && record.kind !== "terminal") this.dropForegroundRecord(record);
			return Promise.resolve({ status: "exited", exit });
		}
		const stashed = this.recentExits.get(jobId);
		if (stashed) {
			this.recentExits.delete(jobId);
			return Promise.resolve({ status: "exited", exit: stashed });
		}
		return new Promise<WaitOutcome>((resolve) => {
			const previous = this.waiters.get(jobId);
			if (previous) this.settleWaiter(jobId, { status: "background", reason: "timeout", elapsedMs: waitMs });
			const waiter: Waiter = { resolve, onData: opts.onData };
			const startedAt = this.now();
			const settle = (outcome: WaitOutcome) => this.settleWaiter(jobId, outcome);
			if (Number.isFinite(waitMs)) {
				waiter.onTimeout = () =>
					settle({ status: "background", reason: "timeout", elapsedMs: this.now() - startedAt });
				waiter.deadline = this.now() + waitMs;
				waiter.timer = setTimeout(waiter.onTimeout, waitMs);
			}
			const onAbort = () => {
				if (opts.stopOnAbort?.()) {
					settle({ status: "stopped", elapsedMs: this.now() - startedAt });
					void this.stopJob(jobId, "user", 0);
				} else {
					settle({ status: "background", reason: "aborted", elapsedMs: this.now() - startedAt });
				}
			};
			this.waiters.set(jobId, waiter);
			if (opts.signal) {
				if (opts.signal.aborted) {
					onAbort();
					return;
				}
				waiter.onAbort = onAbort;
				opts.signal.addEventListener("abort", waiter.onAbort, { once: true });
			}
		});
	}

	/** Stops a wait's clock (a password box is open); releaseWaiter starts it again with what was left. */
	private holdWaiter(waiter: Waiter): void {
		if (waiter.heldRemaining !== undefined || waiter.deadline === undefined) return;
		if (waiter.timer) clearTimeout(waiter.timer);
		waiter.timer = undefined;
		waiter.heldRemaining = Math.max(0, waiter.deadline - this.now());
	}

	private releaseWaiter(waiter: Waiter): void {
		if (waiter.heldRemaining === undefined || !waiter.onTimeout) return;
		const left = waiter.heldRemaining;
		waiter.heldRemaining = undefined;
		waiter.deadline = this.now() + left;
		waiter.timer = setTimeout(waiter.onTimeout, left);
	}

	/** Per-job bookkeeping that must not outlive the job (bounded growth). */
	private pruneJobMaps(jobId: string): void {
		this.updatedAt.delete(jobId);
		this.takeoverNoticed.delete(jobId);
		for (const key of [...this.readySeen]) {
			if (key.startsWith(`${jobId}:`)) this.readySeen.delete(key);
		}
	}

	/** Drop a quick foreground record: spool gone. */
	private dropForegroundRecord(record: JobRecord): void {
		try {
			rmSync(record.spoolPath, { force: true });
		} catch {
			// Already gone.
		}
		this.jobs.delete(record.jobId);
		this.pruneJobMaps(record.jobId);
	}

	private settleWaiter(jobId: string, outcome: WaitOutcome): void {
		const waiter = this.waiters.get(jobId);
		if (!waiter) return;
		this.waiters.delete(jobId);
		if (waiter.timer) clearTimeout(waiter.timer);
		if (outcome.status === "background") {
			this.markBackgrounded(jobId);
		}
		waiter.resolve(outcome);
	}

	// -- stopping -------------------------------------------------------------

	async stopJob(jobId: string, by: StopBy, graceMs?: number): Promise<void> {
		const record = this.jobs.get(jobId);
		if (!record || record.exit) return;
		record.stopBy ??= by;
		this.cancelSecretPickForJob(jobId);
		try {
			await this.client.stop(jobId, graceMs);
		} catch {
			// Helper unreachable: the exit path (or takeover) reports it.
		}
	}

	/** Stops every running job; [appClosing]: the app is closing (their news says so, not that the user stopped them). */
	async stopAllJobs(by: StopBy = "user", appClosing = false): Promise<string[]> {
		const running = [...this.jobs.values()].filter((j) => !j.exit && j.kind !== "terminal");
		if (appClosing) for (const j of running) j.appClosing = true;
		await Promise.all(running.map((j) => this.stopJob(j.jobId, by)));
		return running.map((j) => j.jobId);
	}

	/** Stops a chat's running jobs, its terminal too; done when they have ended ([waitMs] at most). */
	async stopSession(sessionId: string, waitMs = 10_000): Promise<string[]> {
		const running = [...this.jobs.values()].filter((j) => j.sessionId === sessionId && !j.exit);
		await Promise.all(running.map((j) => this.stopJob(j.jobId, "user")));
		for (const end = this.now() + waitMs; running.some((j) => !j.exit) && this.now() < end; ) {
			await new Promise((resolve) => setTimeout(resolve, 50));
		}
		return running.map((j) => j.jobId);
	}

	/**
	 * A deleted chat: its running jobs (its terminal too) are stopped, and their records and news go, now and for
	 * whatever still comes. Done when the jobs have ended ([waitMs] at most).
	 */
	async forgetSession(sessionId: string, waitMs = 10_000): Promise<void> {
		this.forgotten.add(sessionId);
		const jobs = [...this.jobs.values()].filter((j) => j.sessionId === sessionId);
		await this.stopSession(sessionId, waitMs);
		for (const job of jobs) {
			// (One that did not end in time stays known: stopping every task when the app closes reaches it.)
			if (job.exit) this.jobs.delete(job.jobId);
		}
		const news = this.notices.filter((n) => n.sessionId === sessionId);
		this.notices = this.notices.filter((n) => n.sessionId !== sessionId);
		for (const n of news) this.appendLine(this.noticesLogPath, { noticeId: n.noticeId, delivered: true });
		this.compactLogs();
	}

	/** Type into a job's terminal (job tool `write`). */
	async writeJob(jobId: string, text: string): Promise<void> {
		await this.client.write(jobId, Buffer.from(text, "utf8").toString("base64"));
	}

	/** A line for a command still in its wait: it is added to the command's result. */
	private notePassword(jobId: string, line: string): void {
		this.passwordNotes.set(jobId, [...(this.passwordNotes.get(jobId) ?? []), line]);
		while (this.passwordNotes.size > 128) {
			const oldest = this.passwordNotes.keys().next().value;
			if (oldest === undefined) break;
			this.passwordNotes.delete(oldest);
		}
	}

	/** The password lines of [jobId]'s wait, once (the bash tool adds them to the command's result). */
	takePasswordNotes(jobId: string): string[] {
		const notes = this.passwordNotes.get(jobId) ?? [];
		this.passwordNotes.delete(jobId);
		return notes;
	}

	private clearPasswordTimer(record: JobRecord): void {
		if (record.passwordTimer) clearTimeout(record.passwordTimer);
		record.passwordTimer = undefined;
	}

	/**
	 * Fill a password prompt: the value goes to the helper as a secret write (masked there, never logged).
	 * [savedName]: the saved password it came from (its name only), else the user typed it.
	 */
	async passwordInput(jobId: string, value: string, savedName?: string): Promise<void> {
		const record = this.jobs.get(jobId);
		if (record) {
			record.passwordFilled = true;
			this.clearPasswordTimer(record);
			if (this.waiters.has(jobId)) this.notePassword(jobId, passwordEnteredLine(record.command, savedName));
		}
		await this.client.write(jobId, Buffer.from(`${value}\n`, "utf8").toString("base64"), true);
		// The chat file gets a display-only entry at this place ("Password
		// entered" in the app); custom entries never reach the model.
		if (record) this.handle(record.sessionId)?.appendPasswordEntered?.(jobId);
		// The model last heard the command was waiting for a password: it learns that changed (a reply paused for
		// the password gets this with the command's result, if it ended meanwhile, when it goes on).
		// (a command still in its wait gives its result itself)
		if (record?.kind === "command" && !record.exit && !this.waiters.has(jobId)) {
			this.createNotice(
				record.sessionId,
				"password_entered",
				passwordEnteredNoticeText(jobId, record.command, savedName),
				jobId,
			);
		}
	}

	/** Cancel at the password box: stop the job; its stopped notice carries the cancel line. */
	async passwordCancel(jobId: string): Promise<void> {
		const record = this.jobs.get(jobId);
		if (!record) return;
		record.passwordCancelled = true;
		this.clearPasswordTimer(record);
		// (a command still in its wait says so in its result; a background one in its stopped news)
		if (this.waiters.has(jobId)) this.notePassword(jobId, passwordCancelledNoticeText(record.command));
		this.cancelSecretPickForJob(jobId);
		await this.stopJob(jobId, "user");
	}

	/** Nobody answered [record]'s password prompt in time: stopped like a Cancel, and the model is told so. */
	private async passwordUnanswered(record: JobRecord): Promise<void> {
		record.passwordTimer = undefined;
		if (record.exit) return;
		if (!record.waiting) {
			// It wrote on without an answer: no password prompt after all, so its wait goes on.
			const waiter = this.waiters.get(record.jobId);
			if (waiter) this.releaseWaiter(waiter);
			return;
		}
		record.passwordUnanswered = true;
		const line = passwordUnansweredNoticeText(record.command, Math.round(this.passwordAnswerMs / 60_000));
		if (this.waiters.has(record.jobId)) this.notePassword(record.jobId, line);
		this.cancelSecretPickForJob(record.jobId);
		await this.stopJob(record.jobId, "user");
	}

	/** Write a secret value to a job's terminal (masked by the helper; never logged). */
	async writeSecret(jobId: string, value: string, enter: boolean): Promise<void> {
		await this.client.write(jobId, Buffer.from(`${value}${enter ? "\n" : ""}`, "utf8").toString("base64"), true);
	}

	/** Register values for masking in a job's output and spool (best effort). */
	async registerSecretMasks(jobId: string, values: string[]): Promise<void> {
		if (values.length === 0) return;
		try {
			await this.client.registerMasks(jobId, values);
		} catch {
			// Masking is the helper's backstop; a missed registration must
			// not fail the command that needed the secret.
		}
	}

	// -- saved secrets: the hidden pick, $NAME fills, the save pop-up --------
	// Values never enter the modelled context here: the pick lists names
	// and uses only, fills transit in memory (app -> here -> helper spawn
	// env, masked by the helper), and a saved value never reaches the
	// harness at all (the app writes its store).

	/**
	 * Ask the model to choose among [entries] for a waiting job (the
	 * hidden pick): appends the numbered question as a hidden custom
	 * message. The model's next reply is read by answerSecretPickText.
	 * Returns the pick id.
	 */
	async requestSecretPick(opts: {
		jobId: string;
		promptTail: string;
		commandLabel: string;
		entries: Array<{ id: string; name: string; uses: Array<{ program: string; target: string }> }>;
	}): Promise<string> {
		const record = this.jobs.get(opts.jobId);
		if (!record) throw new Error(`unknown job ${opts.jobId}`);
		const handle = this.handle(record.sessionId);
		if (!handle?.appendSecretPick) throw new Error("secret picks are not available for this session");
		const pickId = this.mintNoticeId().replace(/^n/, "pick-");
		const pick = {
			pickId,
			jobId: opts.jobId,
			sessionId: record.sessionId,
			entryIds: opts.entries.map((e) => e.id),
			timer: undefined as ReturnType<typeof setTimeout> | undefined,
		};
		// Nothing waits forever: an unanswered pick (the answering turn
		// died without an abort) falls back to the empty box.
		pick.timer = setTimeout(() => {
			if (this.pendingPicks.get(pickId) === pick) {
				this.resolveSecretPick(pick, { entryId: null, wrongAnswer: false, answered: false, notify: true });
			}
		}, this.pickTimeoutMs);
		pick.timer.unref?.();
		this.pendingPicks.set(pickId, pick);
		const text = secretPickQuestionText({
			prompt: opts.promptTail,
			command: opts.commandLabel,
			entries: opts.entries,
		});
		await handle.appendSecretPick(text, { pickId, jobId: opts.jobId });
		// The model reads the question once its reply ends, and the reply waits for a command still in its call: it
		// goes on in the background, or neither would ever move.
		this.settleWaiter(opts.jobId, {
			status: "background",
			reason: "waiting",
			elapsedMs: this.now() - record.startedAt,
		});
		return pickId;
	}

	/**
	 * Read the model's reply to the oldest waiting pick of [sessionId]:
	 * a strict one-number first line picks that entry (0 = none);
	 * anything else is none, answered wrong. Records the done entry
	 * the context strip reads, tells the app, and (when wrong) tells
	 * the model in the settled words. Returns whether a pick waited.
	 */
	/** Whether any secret pick waits for [sessionId] (callers scan entries only then). */
	hasPendingSecretPick(sessionId: string): boolean {
		for (const pick of this.pendingPicks.values()) {
			if (pick.sessionId === sessionId) return true;
		}
		return false;
	}

	answerSecretPickText(sessionId: string, text: string, deliveredPickIds: ReadonlySet<string>): boolean {
		// Only a pick already delivered into this session's context can be
		// answered by this message: a followUp pick queued behind the
		// current turn must not be consumed by that turn's next reply.
		let oldest: { pickId: string; jobId: string; sessionId: string; entryIds: string[] } | undefined;
		for (const pick of this.pendingPicks.values()) {
			if (pick.sessionId !== sessionId) continue;
			if (!deliveredPickIds.has(pick.pickId)) continue;
			oldest = pick;
			break;
		}
		if (!oldest) return false;
		const firstLine = text.split("\n")[0] ?? "";
		const match = /^\s*(\d{1,3})\s*$/.exec(firstLine);
		const n = match ? Number(match[1]) : Number.NaN;
		const wrong = !match || n > oldest.entryIds.length;
		const entryId = !wrong && n >= 1 ? oldest.entryIds[n - 1]! : null;
		this.resolveSecretPick(oldest, { entryId, wrongAnswer: wrong, answered: true, notify: true });
		return true;
	}

	private resolveSecretPick(
		pick: {
			pickId: string;
			jobId: string;
			sessionId: string;
			entryIds: string[];
			timer?: ReturnType<typeof setTimeout>;
		},
		outcome: { entryId: string | null; wrongAnswer: boolean; answered: boolean; notify: boolean },
	): void {
		this.pendingPicks.delete(pick.pickId);
		if (pick.timer) clearTimeout(pick.timer);
		this.handle(pick.sessionId)?.appendSecretPickDone?.({
			pickId: pick.pickId,
			jobId: pick.jobId,
			entryId: outcome.entryId,
			wrongAnswer: outcome.wrongAnswer,
			answered: outcome.answered,
		});
		if (outcome.notify) {
			this.rpcEvent({
				type: "secret_pick_done",
				jobId: pick.jobId,
				sessionId: pick.sessionId,
				entryId: outcome.entryId,
				wrongAnswer: outcome.wrongAnswer,
			});
		}
		if (outcome.wrongAnswer) {
			this.createNotice(pick.sessionId, "secret_pick", SECRET_PICK_WRONG_ANSWER_LINE, pick.jobId);
		}
	}

	/** Resolve a job's waiting pick as none, silently (the job ended). */
	private cancelSecretPickForJob(jobId: string): void {
		for (const pick of [...this.pendingPicks.values()]) {
			if (pick.jobId === jobId) {
				this.resolveSecretPick(pick, { entryId: null, wrongAnswer: false, answered: false, notify: false });
			}
		}
	}

	/** Resolve a session's waiting picks as none, with the app told (its turn stopped). */
	cancelSecretPicksForSession(sessionId: string): void {
		for (const pick of [...this.pendingPicks.values()]) {
			if (pick.sessionId === sessionId) {
				this.resolveSecretPick(pick, { entryId: null, wrongAnswer: false, answered: false, notify: true });
			}
		}
	}

	/**
	 * Ask the app for the value of the saved secret called [name]
	 * (`$NAME` fills, job-tool secret writes): null when the app has
	 * no such name. Rejects "Operation aborted" on signal abort.
	 */
	requestSecretFill(name: string, signal?: AbortSignal): Promise<string | null> {
		if (signal?.aborted) return Promise.reject(new Error("Operation aborted"));
		const id = `fill:${this.harnessAskSalt}-${++this.fillSeq}`;
		return new Promise<string | null>((resolve, reject) => {
			// Expiry answers "no such name", never an abort text: the caller
			// (bash/job) fails with its settled unknown-name line. Only a
			// real abort signal rejects.
			const timer = setTimeout(() => this.settleFill(id, null), this.fillTimeoutMs);
			timer.unref?.();
			const pending: typeof this.pendingFills extends Map<string, infer V> ? V : never = {
				resolve,
				reject,
				timer,
				signal,
			};
			pending.onAbort = () => this.settleFill(id, null, new Error("Operation aborted"));
			this.pendingFills.set(id, pending);
			signal?.addEventListener("abort", pending.onAbort, { once: true });
			this.rpcEvent({ type: "secret_fill_request", id, name });
		});
	}

	private settleFill(id: string, value: string | null, error?: Error): boolean {
		const pending = this.pendingFills.get(id);
		if (!pending) return false;
		this.pendingFills.delete(id);
		clearTimeout(pending.timer);
		if (pending.signal && pending.onAbort) pending.signal.removeEventListener("abort", pending.onAbort);
		if (error) pending.reject(error);
		else pending.resolve(value);
		return true;
	}

	/** The app's answer to one secret_fill_request. Returns whether it was known. */
	answerSecretFill(id: string, value: string | null): boolean {
		return this.settleFill(id, value);
	}

	/**
	 * Show the save pop-up for one save-secret tool call: the app
	 * answers with the outcome; the model is told here, in a notice,
	 * never by the tool result itself.
	 */
	requestSecretSave(
		sessionId: string,
		description: string,
		signal?: AbortSignal,
	): Promise<{ saved: boolean; name?: string }> {
		if (signal?.aborted) return Promise.reject(new Error("Operation aborted"));
		const id = `save:${this.harnessAskSalt}-${++this.saveSeq}`;
		return new Promise<{ saved: boolean; name?: string }>((resolve, reject) => {
			// Expiry answers not-saved (told to the model like any decline
			// of the pop-up), never an abort text. Only a real abort rejects.
			const timer = setTimeout(() => {
				if (this.settleSave(id, { saved: false })) {
					this.createNotice(sessionId, "secret_save", SECRET_SAVE_NOT_SAVED_LINE);
				}
			}, this.saveTimeoutMs);
			timer.unref?.();
			const pending: typeof this.pendingSaves extends Map<string, infer V> ? V : never = {
				resolve,
				reject,
				sessionId,
				timer,
				signal,
			};
			pending.onAbort = () => this.settleSave(id, null, new Error("Operation aborted"));
			this.pendingSaves.set(id, pending);
			signal?.addEventListener("abort", pending.onAbort, { once: true });
			this.rpcEvent({ type: "secret_save_request", id, sessionId, description });
		});
	}

	private settleSave(id: string, outcome: { saved: boolean; name?: string } | null, error?: Error): boolean {
		const pending = this.pendingSaves.get(id);
		if (!pending) return false;
		this.pendingSaves.delete(id);
		clearTimeout(pending.timer);
		if (pending.signal && pending.onAbort) pending.signal.removeEventListener("abort", pending.onAbort);
		if (error) pending.reject(error);
		else if (outcome) pending.resolve(outcome);
		return true;
	}

	/** The app's answer to one secret_save_request; also tells the model. */
	answerSecretSave(id: string, saved: boolean, name?: string): boolean {
		const pending = this.pendingSaves.get(id);
		if (!pending) return false;
		this.settleSave(id, saved ? { saved: true, name } : { saved: false });
		this.createNotice(
			pending.sessionId,
			"secret_save",
			saved ? secretSaveSavedLine(name ?? "") : SECRET_SAVE_NOT_SAVED_LINE,
		);
		return true;
	}

	/** The stopped notice for a user stop, with the cancel line when the password box was cancelled. */
	private stoppedNoticeText(record: JobRecord): string {
		if (record.appClosing) return appClosedNoticeText(record.command);
		if (record.passwordUnanswered) {
			return passwordUnansweredNoticeText(record.command, Math.round(this.passwordAnswerMs / 60_000));
		}
		return record.passwordCancelled
			? passwordCancelledNoticeText(record.command)
			: stoppedByUserNoticeText(record.command);
	}

	// -- terminal -------------------------------------------------------------

	/**
	 * Opens (or finds) the chat's terminal and returns its screen history so far with the number of the last output
	 * it holds: every later output reaches the app as a `terminal_output` event with a higher number, so the app
	 * joins history and live output without a gap or a repeat.
	 */
	async openTerminal(
		sessionId: string,
		spec: { argv: string[]; cwd: string; spoolPath?: string },
	): Promise<{ jobId: string; created: boolean; spoolPath: string; historyB64: string; seq: number }> {
		const history = async (jobId: string): Promise<{ historyB64: string; seq: number }> => {
			const snap = await this.client.snapshot(jobId, TERMINAL_HISTORY_BYTES);
			return { historyB64: snap.dataB64, seq: snap.seq ?? 0 };
		};
		const existingId = this.terminals.get(sessionId);
		const existing = existingId ? this.jobs.get(existingId) : undefined;
		if (existing && !existing.exit) {
			return {
				jobId: existing.jobId,
				created: false,
				spoolPath: existing.spoolPath,
				...(await history(existing.jobId)),
			};
		}
		const handle = this.handle(sessionId);
		const chatDir = handle?.getSessionFile() ? dirname(handle.getSessionFile()!) : join(this.agentDir, "jobs");
		// The app names the spool when the chat is not the loaded session
		// (its folder is the authority then); otherwise derive it as before.
		const spoolPath = spec.spoolPath ?? join(chatDir, "jobs", "terminal.out");
		const record = await this.spawnJob({
			sessionId,
			kind: "terminal",
			command: spec.argv.join(" "),
			argv: spec.argv,
			env: {},
			cwd: spec.cwd,
			spoolPath,
		});
		this.terminals.set(sessionId, record.jobId);
		return { jobId: record.jobId, created: true, spoolPath: record.spoolPath, ...(await history(record.jobId)) };
	}

	terminalJobId(sessionId: string): string | undefined {
		const id = this.terminals.get(sessionId);
		const record = id ? this.jobs.get(id) : undefined;
		return record && !record.exit ? id : undefined;
	}

	async terminalWrite(sessionId: string, dataB64: string): Promise<void> {
		const jobId = this.terminalJobId(sessionId);
		if (!jobId) throw new Error("no terminal is open for this chat");
		await this.client.write(jobId, dataB64);
	}

	async terminalResize(sessionId: string, cols: number, rows: number): Promise<void> {
		const jobId = this.terminalJobId(sessionId);
		if (!jobId) throw new Error("no terminal is open for this chat");
		await this.client.resize(jobId, cols, rows);
	}

	// -- notices --------------------------------------------------------------

	pendingNotices(sessionId?: string): PendingNotice[] {
		return this.notices.filter((n) => sessionId === undefined || n.sessionId === sessionId);
	}

	private noticeReadyText(record: JobRecord, text: string): void {
		if (!record.readyText || !text.includes(record.readyText)) return;
		const key = `${record.jobId}:${record.readyText}`;
		if (this.readySeen.has(key)) return;
		this.readySeen.add(key);
		this.createNotice(
			record.sessionId,
			"ready_text",
			readyTextNoticeText(record.jobId, record.command, record.readyText),
			record.jobId,
		);
	}

	private noticeListening(record: JobRecord, port: number): void {
		if (record.exit) return;
		this.createNotice(
			record.sessionId,
			"listening",
			listeningNoticeText(record.jobId, record.command, port),
			record.jobId,
		);
	}

	createNotice(sessionId: string, kind: string, text: string, jobId?: string): PendingNotice {
		const notice: PendingNotice = {
			noticeId: this.mintNoticeId(),
			sessionId,
			kind,
			text,
			jobId,
			createdAt: this.now(),
		};
		if (this.forgotten.has(sessionId)) return notice;
		this.notices.push(notice);
		this.appendLine(this.noticesLogPath, notice);
		this.tryDeliver(sessionId, jobId);
		return notice;
	}

	private tryDeliver(sessionId: string, jobId?: string): void {
		const handle = this.handle(sessionId);
		if (!handle || this.hosting) return;
		// The user ended the waiting on this job: its news waits for the next message.
		if (jobId !== undefined && this.jobs.get(jobId)?.noWake) return;
		if (handle.isStreaming()) {
			void this.flushNotices(sessionId, "steer");
		} else if (this.focusedSessionId === sessionId) {
			this.scheduleBundle(sessionId);
		}
		// Not focused: stays pending for the app bar / next message.
	}

	private scheduleBundle(sessionId: string): void {
		const existing = this.bundleTimers.get(sessionId);
		if (existing) clearTimeout(existing);
		const timer = setTimeout(() => {
			this.bundleTimers.delete(sessionId);
			const handle = this.handle(sessionId);
			if (!handle || this.hosting) return;
			if (handle.isStreaming()) void this.flushNotices(sessionId, "steer");
			// A paused reply is never woken: the news waits for Resume or the next message.
			else if (this.focusedSessionId === sessionId && !handle.isPaused?.()) {
				if (this.wakeHandler) this.wakeHandler(sessionId);
				else void this.flushNotices(sessionId, "trigger");
			}
		}, this.bundleWindowMs);
		this.bundleTimers.set(sessionId, timer);
	}

	/** Deliver every pending notice for a session. Returns how many were sent. */
	/** now: added to the idle chat at once, no reply started (a resumed reply then reads it first). */
	async flushNotices(sessionId: string, mode: "steer" | "followUp" | "nextTurn" | "trigger" | "now"): Promise<number> {
		const handle = this.handle(sessionId);
		const pending = this.notices.filter((n) => n.sessionId === sessionId);
		if (!handle || pending.length === 0) return 0;
		const text = bundleNoticeTexts(pending.map((n) => n.text));
		// Taken before the send: a trigger's send lasts its whole reply, and the same news must not go twice.
		const sent = new Set(pending.map((n) => n.noticeId));
		this.notices = this.notices.filter((n) => !sent.has(n.noticeId));
		try {
			await handle.sendNotice(text, {
				deliverAs: mode === "trigger" || mode === "now" ? undefined : mode,
				triggerTurn: mode === "trigger",
				noticeIds: pending.map((n) => n.noticeId),
			});
		} catch {
			// Not delivered: the news waits again, in front of anything newer.
			this.notices = [...pending, ...this.notices];
			return 0;
		}
		for (const notice of pending) {
			this.appendLine(this.noticesLogPath, { noticeId: notice.noticeId, delivered: true });
		}
		return pending.length;
	}

	/** App bar button: deliver now (trigger when idle, followUp when busy). */
	async deliverNotices(sessionId: string): Promise<number> {
		const handle = this.handle(sessionId);
		if (!handle) return 0;
		return this.flushNotices(sessionId, handle.isStreaming() ? "steer" : "trigger");
	}

	/**
	 * The user ended the waiting in a chat: the session's running background commands no longer wake the
	 * model when they finish (they keep running). Returns the jobs it applied to.
	 */
	endWaiting(sessionId: string): string[] {
		const ended: string[] = [];
		for (const record of this.jobs.values()) {
			if (record.sessionId !== sessionId || record.exit || !record.backgrounded || record.kind !== "command")
				continue;
			if (record.noWake) continue;
			record.noWake = true;
			this.appendLine(this.jobsLogPath, { jobId: record.jobId, noWake: true });
			ended.push(record.jobId);
		}
		return ended;
	}

	/** Before a user prompt: pending notices ride along as nextTurn. */
	async flushNextTurn(sessionId: string): Promise<number> {
		return this.flushNotices(sessionId, "nextTurn");
	}

	// -- helper events ----------------------------------------------------------

	private async onHelperEvent(event: HelperEvent): Promise<void> {
		// Events racing a spawn queue until the job is registered (and
		// job_started has gone out); spawnJob replays them in order.
		if (this.spawningJobs.has(event.jobId)) {
			this.spawnQueues.get(event.jobId)?.push(event);
			return;
		}
		const record = this.jobs.get(event.jobId);
		if (!record) {
			// Events can arrive with (or just before) the spawn reply
			// lands the registry record: buffer per job (bounded) and
			// replay at registration instead of dropping them — a
			// quick exit must not vanish.
			const buf = this.bufferedEvents.get(event.jobId) ?? [];
			if (buf.length < 1000) {
				buf.push(event);
				this.bufferedEvents.set(event.jobId, buf);
			}
			return;
		}
		switch (event.type) {
			case "output": {
				// A chat terminal's output goes to the app as it comes (the terminal on screen is live).
				if (record.kind === "terminal") {
					this.rpcEvent({
						type: "terminal_output",
						sessionId: record.sessionId,
						jobId: record.jobId,
						seq: event.seq,
						dataB64: event.dataB64,
					});
				}
				// New output restarts the quiet ladder (and clears a pending
				// model override and any waiting state).
				record.lastOutputAt = this.now();
				record.quietStage = 0;
				record.waiting = false;
				if (record.remindOverride) {
					record.remindOverride = undefined;
					this.appendLine(this.jobsLogPath, { jobId: record.jobId, remindClear: true });
				}
				this.scheduleQuiet(record);
				const chunk = Buffer.from(event.dataB64, "base64");
				const text = toModelText(chunk);
				const lines = text.split("\n").filter((l) => l.length > 0);
				if (lines.length) record.newestLine = lines[lines.length - 1];
				const waiter = this.waiters.get(event.jobId);
				if (waiter) waiter.onData?.(chunk);
				else if (!record.backgrounded && record.kind !== "terminal") {
					const early = this.earlyOutput.get(event.jobId) ?? [];
					early.push(chunk);
					this.earlyOutput.set(event.jobId, early);
				} else this.noticeReadyText(record, text);
				if (!this.waiters.has(event.jobId) && record.kind !== "terminal") {
					const now = this.now();
					if (now - (this.updatedAt.get(event.jobId) ?? 0) >= 500) {
						this.updatedAt.set(event.jobId, now);
						this.rpcEvent({
							type: "job_updated",
							jobId: event.jobId,
							state: "running",
							newestLine: record.newestLine ?? "",
						});
					}
				}
				break;
			}
			case "exit": {
				this.cancelSecretPickForJob(event.jobId);
				this.clearPasswordTimer(record);
				if (record.quietTimer) {
					clearTimeout(record.quietTimer);
					record.quietTimer = undefined;
				}
				const exit: HelperExitInfo = { code: event.code, signal: event.signal, durationMs: event.durationMs };
				const hadWaiter = this.waiters.has(event.jobId);
				record.exit = exit;
				this.appendLine(this.jobsLogPath, {
					jobId: event.jobId,
					ended: true,
					exitCode: exit.code,
					signal: exit.signal,
					durationMs: exit.durationMs,
				});
				this.settleWaiter(event.jobId, { status: "exited", exit });
				this.pruneJobMaps(event.jobId);
				this.cleanupTmpDir(record);
				this.rpcEvent({
					type: "job_finished",
					jobId: event.jobId,
					...(exit.code !== undefined ? { exitCode: exit.code } : {}),
					...(exit.signal !== undefined ? { signal: exit.signal } : {}),
					...(exit.durationMs !== undefined ? { durationMs: exit.durationMs } : {}),
				});
				if (record.stopBy) {
					this.rpcEvent({ type: "job_stopped", jobId: event.jobId });
				}
				if (!record.backgrounded && record.kind !== "terminal") {
					// A quick foreground command (or a `!` user command): its
					// output is already in the tool result / the chat, and
					// Pi's own full-output file covers truncation. Drop the
					// spool and the record so the list, marks and disk only
					// carry real background jobs. The ended log line above
					// keeps the fold honest across restarts. An exit nobody
					// waited on (it raced the spawn registration) is stashed
					// for the waitForJob that follows.
					if (!hadWaiter) {
						this.recentExits.set(event.jobId, exit);
						while (this.recentExits.size > 128) {
							const oldest = this.recentExits.keys().next().value;
							if (oldest === undefined) break;
							this.recentExits.delete(oldest);
							this.earlyOutput.delete(oldest);
						}
					}
					this.dropForegroundRecord(record);
					break;
				}
				if (record.kind === "terminal" || hadWaiter) break;
				const tail = await this.tailText(event.jobId).catch(() => "");
				if (record.stopBy === "user") {
					this.createNotice(record.sessionId, "stopped", this.stoppedNoticeText(record), event.jobId);
				} else if (record.stopBy === "model") {
					// The model asked for the stop; it already knows.
				} else if (exit.signal === undefined && exit.code === 0) {
					this.createNotice(
						record.sessionId,
						"finished",
						finishedNoticeText(record.command, exit, tail),
						event.jobId,
					);
				} else {
					this.createNotice(record.sessionId, "failed", failedNoticeText(record.command, exit, tail), event.jobId);
				}
				break;
			}
			case "waiting_input": {
				// The user's own terminal: they type there themselves (a shell's
				// prompt looks like a wait), so no input line and no notice.
				if (record.kind === "terminal") break;
				// The app always hears about it (password box / input line);
				// model notices and settling waits are for model commands
				// only — a foreground `!` command keeps waiting in its call.
				this.rpcEvent({
					type: "job_waiting_input",
					jobId: event.jobId,
					sessionId: record.sessionId,
					commandLabel: record.command,
					tailText: event.tailText,
				});
				record.waiting = true;
				this.scheduleQuiet(record);
				if (record.kind !== "command") break;
				if (this.waiters.has(event.jobId)) {
					this.settleWaiter(event.jobId, {
						status: "background",
						reason: "waiting",
						elapsedMs: this.now() - record.startedAt,
					});
				}
				this.createNotice(
					record.sessionId,
					"waiting_input",
					waitingInputNoticeText(event.jobId, record.command, event.tailText),
					event.jobId,
				);
				break;
			}
			case "echo_off": {
				// The user's own terminal: a shell's line editor turns echo off at
				// every prompt, and the user types a real password there themselves.
				if (record.kind === "terminal") break;
				this.rpcEvent({
					type: "job_password_wait",
					jobId: event.jobId,
					sessionId: record.sessionId,
					commandLabel: record.command,
					promptTail: event.tailText,
				});
				record.waiting = true;
				this.scheduleQuiet(record);
				if (record.kind !== "command") break;
				// Nobody answers within the time: the command is stopped, as if the user cancelled.
				this.clearPasswordTimer(record);
				record.passwordTimer = setTimeout(() => void this.passwordUnanswered(record), this.passwordAnswerMs);
				// A command still in its first wait keeps waiting while the user answers the password box: the
				// model gets its result as for any command (nothing is told before; Cancel stops it).
				const waiter = this.waiters.get(event.jobId);
				if (waiter) {
					this.holdWaiter(waiter);
					break;
				}
				this.createNotice(record.sessionId, "password", passwordNoticeText(record.command), event.jobId);
				break;
			}
			case "echo_on": {
				this.clearPasswordTimer(record);
				if (record.waiting) {
					record.waiting = false;
					this.scheduleQuiet(record);
				}
				// The password prompt is over: a held wait goes on with the time it had left.
				const heldWaiter = this.waiters.get(event.jobId);
				if (heldWaiter) this.releaseWaiter(heldWaiter);
				// Echo came back after our fill: the program accepted the
				// password (the app may now save a ticked typed value).
				if (record.passwordFilled) {
					record.passwordFilled = false;
					this.rpcEvent({ type: "job_password_accepted", jobId: event.jobId });
				}
				break;
			}
			case "listening": {
				if (record.kind === "terminal") break;
				record.listeningPorts ??= [];
				if (!record.listeningPorts.includes(event.port)) record.listeningPorts.push(event.port);
				this.scheduleQuiet(record); // servers never get quiet reminders
				// (a command still in its call may end any moment: told only if it goes on in the background)
				if (record.backgrounded) this.noticeListening(record, event.port);
				break;
			}
			case "quiet": {
				// Silence sync only: the ladder here owns reminder notices.
				if (typeof event.lastOutputAtMs === "number") record.lastOutputAt = event.lastOutputAtMs;
				if (typeof event.cpuPercent === "number") record.cpuPercent = event.cpuPercent;
				this.scheduleQuiet(record);
				break;
			}
			case "extract_text_request": {
				// A job's rg preprocessor asked for one file's text. The
				// subcommand read the bytes and the daemon spooled them under
				// <agentDir>/jobs/extract; only that spool may be read here
				// — never a path the job chose. The daemon deletes the spool
				// on its reply; reading it here removes it first.
				const spoolDir = resolve(join(this.agentDir, "jobs", "extract"));
				const spool = resolve(event.path);
				let result: { text?: string; error?: string };
				if (!isExtractableExt(event.ext)) {
					result = { error: "not a PDF or Word file" };
				} else if (!isAbsolute(event.path) || !(spool === spoolDir || spool.startsWith(spoolDir + sep))) {
					result = { error: "bad extract spool path" };
				} else {
					try {
						const st = statSync(spool);
						if (!st.isFile() || st.size > MAX_EXTRACT_BYTES) throw new Error("spool unavailable");
						const data = readFileSync(spool);
						result = await requestExtractedText(data, event.ext);
					} catch {
						result = { error: "extract spool unavailable" };
					} finally {
						try {
							rmSync(spool, { force: true });
						} catch {}
					}
				}
				await this.client.extractTextReply(event.id, result).catch(() => {});
				break;
			}
		}
	}

	private async tailText(jobId: string): Promise<string> {
		const snap = await this.client.snapshot(jobId, 64 * 1024);
		return toModelText(Buffer.from(snap.dataB64, "base64"));
	}

	/** Model-facing tail of a job's output (job tool `output`). */
	async snapshotText(jobId: string, maxLines: number): Promise<string> {
		const snap = await this.client.snapshot(jobId, 1024 * 1024);
		const text = toModelText(Buffer.from(snap.dataB64, "base64"));
		return tailLines(text, Math.max(1, maxLines));
	}

	/**
	 * The helper socket closed: settle foreground waiters as backgrounded, and
	 * notice the crash per session at once instead of at the next
	 * request. Reconnect takeover does not repeat the notice.
	 */
	private handleHelperDisconnect(): void {
		const crashedBySession = new Map<string, JobRecord[]>();
		for (const record of this.jobs.values()) {
			if (record.exit || record.kind === "terminal") continue;
			this.settleWaiter(record.jobId, { status: "background", reason: "timeout", elapsedMs: 0 });
			if (!this.crashNoticed.has(record.jobId)) {
				this.crashNoticed.add(record.jobId);
				const list = crashedBySession.get(record.sessionId) ?? [];
				list.push(record);
				crashedBySession.set(record.sessionId, list);
			}
		}
		for (const [sessionId, jobs] of crashedBySession) {
			this.createNotice(
				sessionId,
				"helper_crashed",
				helperCrashedNoticeText(jobs.map((j) => ({ jobId: j.jobId, command: j.command }))),
			);
		}
	}

	// -- takeover ---------------------------------------------------------------

	private async takeover(liveJobs: HelperJobInfo[], helperPid: number): Promise<void> {
		// Only the first welcome (after a harness restart) announces a
		// takeover; a same-process helper reconnect resyncs silently.
		const firstTakeover = !this.takeoverDone;
		this.takeoverDone = true;
		const liveById = new Map(liveJobs.map((j) => [j.jobId, j]));
		const takeoverBySession = new Map<string, JobRecord[]>();
		const crashedBySession = new Map<string, JobRecord[]>();
		for (const record of this.jobs.values()) {
			if (record.exit || record.kind === "terminal") continue;
			const live = liveById.get(record.jobId);
			if (live) {
				record.pid = live.pid;
				record.helperPid = helperPid;
				// Resume the quiet ladder from the helper's last-output time:
				// points already passed count as fired, the next one is due next.
				if (typeof live.lastOutputAtMs === "number") record.lastOutputAt = live.lastOutputAtMs;
				if (typeof live.cpuPercent === "number") record.cpuPercent = live.cpuPercent;
				// Servers and waiting jobs stay excluded from quiet reminders
				// across the restart too.
				if (live.listeningPorts?.length) record.listeningPorts = [...live.listeningPorts];
				if (typeof live.waiting === "boolean") record.waiting = live.waiting;
				record.quietStage = this.nextLadderPoint(Math.max(0, this.now() - record.lastOutputAt)).stage;
				// A job still running after a harness restart is a background
				// job now (its foreground wait died with the old process).
				// On a same-process reconnect its waiter may still live:
				// never flip it to backgrounded behind its back.
				if (!record.backgrounded && firstTakeover) {
					this.markBackgrounded(record.jobId);
				} else {
					this.scheduleQuiet(record);
				}
				if (firstTakeover && !this.takeoverNoticed.has(record.jobId)) {
					this.takeoverNoticed.add(record.jobId);
					const list = takeoverBySession.get(record.sessionId) ?? [];
					list.push(record);
					takeoverBySession.set(record.sessionId, list);
				}
				continue;
			}
			// Not live in the helper: exited while we were down, or the
			// helper itself restarted (different pid) and its jobs ended.
			try {
				const snap = await this.client.snapshot(record.jobId, 1024);
				const info = snap.job;
				if (info.state === "exited") {
					record.exit = { code: info.exitCode, signal: info.signal, durationMs: info.durationMs };
					this.appendLine(this.jobsLogPath, {
						jobId: record.jobId,
						ended: true,
						exitCode: info.exitCode,
						signal: info.signal,
						durationMs: info.durationMs,
					});
					this.settleWaiter(record.jobId, { status: "exited", exit: record.exit });
					this.pruneJobMaps(record.jobId);
					this.cleanupTmpDir(record);
					const tail = toModelText(Buffer.from(snap.dataB64, "base64"));
					if (record.stopBy === "user") {
						this.createNotice(record.sessionId, "stopped", this.stoppedNoticeText(record), record.jobId);
					} else if (info.signal === undefined && info.exitCode === 0) {
						this.createNotice(
							record.sessionId,
							"finished",
							finishedNoticeText(record.command, record.exit, tail),
							record.jobId,
						);
					} else {
						this.createNotice(
							record.sessionId,
							"failed",
							failedNoticeText(record.command, record.exit, tail),
							record.jobId,
						);
					}
					continue;
				}
			} catch {
				// Snapshot failed: fall through to the ended-by-helper path.
			}
			record.exit = { signal: "unknown", durationMs: this.now() - record.startedAt };
			this.settleWaiter(record.jobId, { status: "exited", exit: record.exit });
			this.pruneJobMaps(record.jobId);
			this.cleanupTmpDir(record);
			if (!this.crashNoticed.has(record.jobId)) {
				this.crashNoticed.add(record.jobId);
				const list = crashedBySession.get(record.sessionId) ?? [];
				list.push(record);
				crashedBySession.set(record.sessionId, list);
			}
		}
		for (const [sessionId, jobs] of takeoverBySession) {
			this.createNotice(
				sessionId,
				"takeover",
				takeoverNoticeText(
					jobs.map((j) => ({ jobId: j.jobId, command: j.command, startedAt: j.startedAt })),
					this.now(),
				),
			);
		}
		for (const [sessionId, jobs] of crashedBySession) {
			this.createNotice(
				sessionId,
				"helper_crashed",
				helperCrashedNoticeText(jobs.map((j) => ({ jobId: j.jobId, command: j.command }))),
			);
		}
	}
}

let instance: JobRegistry | undefined;

/** The process-wide registry (created lazily from the environment). */
export function getJobRegistry(): JobRegistry {
	if (!instance) {
		instance = new JobRegistry({
			client: new HelperClient(process.env.RUNMYAI_TERM_HELPER ?? ""),
		});
	}
	return instance;
}

/** Test hook: install (or clear, with undefined) the process-wide registry. */
export function setJobRegistryForTest(registry: JobRegistry | undefined): void {
	instance?.dispose();
	instance = registry;
}
