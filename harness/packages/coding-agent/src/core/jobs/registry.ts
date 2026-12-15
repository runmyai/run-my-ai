// Job registry: who owns which background job, the notices log, and the
// delivery rules that tell the model when jobs finish, fail, or wait.
// The helper (Rust) owns the processes; this owns the meaning. One live
// instance per harness process (the tokenwing engine-state pattern):
// rpc-mode wires the RPC event sink and session handles into it.

import { appendFileSync, existsSync, mkdirSync, readFileSync, rmSync } from "node:fs";
import { dirname, join } from "node:path";
import { getAgentDir } from "../../config.ts";
import { sanitizeBinaryOutput } from "../../utils/shell.ts";
import {
	type HelperBoxSpec,
	HelperClient,
	type HelperEvent,
	type HelperExitInfo,
	type HelperJobInfo,
	type HelperPermissionRequest,
} from "./helper-client.ts";
import {
	alwaysValueFor,
	cloneSafetySnapshot,
	DEFAULT_SAFETY_SNAPSHOT,
	decidePermission,
	declineLineFor,
	effectivePermissionKind,
	isDeniedPath,
	isPathAllowed,
	type PermissionAskLike,
	type SafetySnapshot,
	secretsDenyPaths,
	UNBOXED_CARD_TEXT,
	unboxedDeclineLine,
} from "./safety-policy.ts";

export type JobKind = "command" | "user" | "terminal";
export type StopBy = "user" | "model" | "system";

export interface SessionHandle {
	sessionId: string;
	getSessionFile(): string | null;
	getCwd(): string;
	isStreaming(): boolean;
	appendJobEntry(data: Record<string, unknown>): void;
	sendNotice(
		content: string,
		opts: { deliverAs?: "followUp" | "nextTurn"; triggerTurn?: boolean; noticeIds: string[] },
	): Promise<void>;
	/** The chat's project folders for the box spec; defaults to the session cwd. */
	getProjectRoots?(): string[];
}

/** One judged access a job was refused (kind as the helper phrased it). */
export interface DeniedAccess {
	kind: string;
	place: string;
	path?: string;
	host?: string;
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
	readyText?: string;
	/** Marked "needs admin" by the model; permission/sandbox effects are later chunks'. */
	admin?: boolean;
	/** Project roots the job's box was built with (policy reads them back). */
	projectRoots?: string[];
	/** The job's box tmp folder, removed when the job ends. */
	tmpDir?: string;
	/** The spawn reply said the box could not run (see the hello Landlock ABI). */
	boxUnavailable?: boolean;
	/** Judged accesses refused for this job, in order, one per kind+place. */
	deniedAccesses?: DeniedAccess[];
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
	| { status: "background"; reason: "timeout" | "aborted" | "waiting" | "password"; elapsedMs: number };

interface Waiter {
	resolve: (outcome: WaitOutcome) => void;
	onData?: (chunk: Buffer) => void;
	timer?: ReturnType<typeof setTimeout>;
	onAbort?: () => void;
}

interface PendingPermission {
	id: string;
	jobId: string;
	sessionId: string;
	kind: string;
	place: string;
	path?: string;
	host?: string;
	program?: string;
	commandLabel: string;
	/** Harness-originated asks (tool gate, admin card) resolve in-process instead of forwarding to the helper. */
	onAnswer?: (decision: "allow_once" | "always" | "deny") => void;
}

const ANSI_RE = /\u001b\[[0-9;?]*[ -/]*[@-~]|\u001b\][^\u0007]*(\u0007|\u001b\\)|\u001b[@-Z\\-_]/g;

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
	return `Background job stopped by the user: ${commandPreview(command)}\nIt did not finish. Do not start it again unless the user asks.`;
}

export function waitingInputNoticeText(jobId: string, command: string, tail: string): string {
	return `Background job ${jobId} (${commandPreview(command)}) is waiting for input. Last output:\n${tail}\nType the answer with the job tool, or leave it running.`;
}

export function passwordNoticeText(command: string): string {
	return `Command ${commandPreview(command)} is waiting for the user to type a password. Go on with work that doesn't need it; if nothing else can be done, tell the user you are waiting for the password and stop.`;
}

export function listeningNoticeText(jobId: string, command: string, port: number): string {
	return `Background job ${jobId} (${commandPreview(command)}) is now listening on port ${port}.`;
}

export function readyTextNoticeText(jobId: string, command: string, readyText: string): string {
	return `Background job ${jobId} (${commandPreview(command)}) now shows the text you asked for: "${readyText}".`;
}

export function quietReminderText(
	jobId: string,
	command: string,
	silenceMs: number,
	totalMs: number,
	cpuPercent: number,
	nextInMs: number | null,
): string {
	const head = `Background job ${jobId} (${commandPreview(command)}) has produced no output for ${formatDuration(silenceMs)} (running ${formatDuration(totalMs)} in all). CPU use in the last minute: ${cpuPercent}%. Check it, leave it, or stop it`;
	return nextInMs === null
		? `${head}.`
		: `${head}; you will be reminded again in ${formatDuration(nextInMs)} unless you set your own time with the job tool.`;
}

export function takeoverNoticeText(jobs: { jobId: string; command: string; startedAt: number }[], now: number): string {
	const lines = jobs.map(
		(j) =>
			`- ${j.jobId} — ${commandPreview(j.command)} — still running (started ${formatDuration(now - j.startedAt)} ago)`,
	);
	return `The harness restarted; your background jobs kept running:\n${lines.join("\n")}\nNothing was lost. Jobs that finished while the harness was down are reported separately, as usual.`;
}

export function helperCrashedNoticeText(jobs: { jobId: string; command: string }[]): string {
	const lines = jobs.map((j) => `- ${j.jobId} — ${commandPreview(j.command)}`);
	return `The terminal helper crashed, so these background jobs ended:\n${lines.join("\n")}\nTheir saved output is kept with this chat. Starting them again is up to you.`;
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
}

const DEFAULT_QUIET_LADDER_MS = [10 * 60_000, 30 * 60_000, 3_600_000, 7_200_000, 10_800_000, 18_000_000];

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
	private hosting = false;
	private started = false;
	private unsubscribers: Array<() => void> = [];
	// Safety policy state: per-session snapshots over a global fallback, the
	// permission asks waiting on the app, the unboxed cards waiting before a
	// spawn, and the helper's Landlock ABI from its latest hello.
	private readonly safetyBySession = new Map<string, SafetySnapshot>();
	private globalSafety: SafetySnapshot | undefined;
	private readonly pendingPermissions = new Map<string, PendingPermission>();
	private readonly unboxedPending = new Map<
		string,
		{ resolve: (decision: string) => void; reject: (error: Error) => void }
	>();
	private readonly unknownAnswersNoted = new Set<string>();
	private readonly declinedByDeletedJob = new Map<string, DeniedAccess[]>();
	private harnessAskSeq = 0;
	private readonly withdrawnPermissionIds = new Set<string>();
	private landlockAbi: number | undefined;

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
			this.client.onWelcome((welcome) => {
				this.landlockAbi = welcome.landlockAbi;
				void this.takeover(welcome.jobs, welcome.helperPid)
					.catch(() => {})
					.then(() => this.reemitPendingPermissions(welcome.pendingPermissions ?? []))
					.catch(() => {});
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
		}
		for (const timer of this.bundleTimers.values()) clearTimeout(timer);
		this.bundleTimers.clear();
		for (const pending of this.unboxedPending.values()) pending.reject(new Error("command was not started"));
		this.unboxedPending.clear();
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
		this.withdrawPendingForSession(sessionId);
		this.handles.delete(sessionId);
	}

	setFocused(sessionId: string | null): void {
		this.focusedSessionId = sessionId;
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

	private loadLogs(): void {
		this.jobs.clear();
		if (existsSync(this.jobsLogPath)) {
			for (const line of readFileSync(this.jobsLogPath, "utf8").split("\n")) {
				if (!line.trim()) continue;
				try {
					const rec = JSON.parse(line) as Record<string, unknown>;
					const jobId = rec.jobId as string;
					if (rec.backgrounded === true && this.jobs.has(jobId)) {
						this.jobs.get(jobId)!.backgrounded = true;
						continue;
					}
					if ((rec.remindNever === true || typeof rec.remindInMs === "number") && this.jobs.has(jobId)) {
						this.jobs.get(jobId)!.remindOverride =
							rec.remindNever === true
								? { kind: "never" }
								: { kind: "at", atMs: Number(rec.remindSetAt ?? 0) + Number(rec.remindInMs) };
						continue;
					}
					if (rec.remindClear === true && this.jobs.has(jobId)) {
						this.jobs.get(jobId)!.remindOverride = undefined;
						continue;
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
						continue;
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
							projectRoots: Array.isArray(rec.projectRoots)
								? (rec.projectRoots.filter((r) => typeof r === "string") as string[])
								: undefined,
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
			}
		}
		this.notices = [];
		const delivered = new Set<string>();
		const pending = new Map<string, PendingNotice>();
		if (existsSync(this.noticesLogPath)) {
			for (const line of readFileSync(this.noticesLogPath, "utf8").split("\n")) {
				if (!line.trim()) continue;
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
			}
		}
		this.notices = [...pending.values()].filter((n) => !delivered.has(n.noticeId));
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

	// -- safety policy ----------------------------------------------------------

	/** Cache a safety snapshot (per session, or global when no session is named). */
	setSafety(snapshot: SafetySnapshot, sessionId?: string): void {
		const copy = cloneSafetySnapshot(snapshot);
		if (sessionId) this.safetyBySession.set(sessionId, copy);
		else this.globalSafety = copy;
		// Switching to Full access answers waiting cards with yes (the spec):
		// the command unfreezes without the app having to answer each card.
		if (copy.mode === "full") {
			for (const pending of [...this.pendingPermissions.values()]) {
				if (sessionId && pending.sessionId !== sessionId) continue;
				this.pendingPermissions.delete(pending.id);
				this.client.permissionReply(pending.id, "allow_once").catch(() => {});
			}
		}
	}

	/** The waiting cards of one session, shaped like the permission_request events (for the set_safety reply). */
	pendingForSession(sessionId: string): Array<Record<string, unknown>> {
		const out: Array<Record<string, unknown>> = [];
		for (const pending of this.pendingPermissions.values()) {
			if (pending.sessionId !== sessionId) continue;
			out.push({
				type: "permission_request",
				id: pending.id,
				jobId: pending.jobId,
				sessionId: pending.sessionId,
				kind: effectivePermissionKind(pending),
				place: pending.place,
				...(pending.path ? { path: pending.path } : {}),
				...(pending.host ? { host: pending.host } : {}),
				...(pending.program ? { program: pending.program } : {}),
				commandLabel: pending.commandLabel,
			});
		}
		return out;
	}

	/** The snapshot in force for a session: its own, else the global, else the defaults. */
	safetySnapshotFor(sessionId?: string): SafetySnapshot {
		const own = sessionId ? this.safetyBySession.get(sessionId) : undefined;
		if (own) return own;
		if (!this.globalSafety) this.globalSafety = cloneSafetySnapshot(DEFAULT_SAFETY_SNAPSHOT);
		return this.globalSafety;
	}

	private safetySnapshotOwner(sessionId: string): SafetySnapshot {
		const own = this.safetyBySession.get(sessionId);
		if (own) return own;
		if (!this.globalSafety) this.globalSafety = cloneSafetySnapshot(DEFAULT_SAFETY_SNAPSHOT);
		return this.globalSafety;
	}

	private noteUnknownAnswer(id: string): void {
		if (this.unknownAnswersNoted.has(id)) return;
		this.unknownAnswersNoted.add(id);
		process.stderr.write(`safety: permission_response for unknown id ${id} dropped\n`);
	}

	/**
	 * Withdraw one pending card: the app is told it is gone, a
	 * harness-side waiter resolves deny (with no decline record — the
	 * turn or session ended, nobody declined), and a helper-side ask
	 * is answered deny so its frozen thread unblocks. Late answers
	 * for withdrawn ids are ignored quietly (see answerPermission).
	 */
	private withdrawPending(pending: PendingPermission): void {
		if (!this.pendingPermissions.delete(pending.id)) return;
		this.withdrawnPermissionIds.add(pending.id);
		while (this.withdrawnPermissionIds.size > 256) {
			const oldest = this.withdrawnPermissionIds.values().next().value;
			if (oldest === undefined) break;
			this.withdrawnPermissionIds.delete(oldest);
		}
		this.rpcEvent({ type: "permission_withdrawn", id: pending.id, sessionId: pending.sessionId });
		if (pending.onAnswer) pending.onAnswer("deny");
		else this.client.permissionReply(pending.id, "deny").catch(() => {});
	}

	private withdrawPendingForJob(jobId: string): void {
		for (const pending of [...this.pendingPermissions.values()]) {
			if (pending.jobId === jobId) this.withdrawPending(pending);
		}
	}

	private withdrawPendingForSession(sessionId: string): void {
		for (const pending of [...this.pendingPermissions.values()]) {
			if (pending.sessionId === sessionId) this.withdrawPending(pending);
		}
	}

	/**
	 * Route the app's answer for one permission id: to the waiting unboxed
	 * card, or to the helper (recording an Always entry or a denial on the
	 * way). Unknown ids are dropped with one stderr line. Returns whether
	 * the id was known.
	 */
	answerPermission(id: string, decision: "allow_once" | "always" | "deny"): boolean {
		const unboxed = this.unboxedPending.get(id);
		if (unboxed) {
			this.unboxedPending.delete(id);
			unboxed.resolve(decision);
			return true;
		}
		const pending = this.pendingPermissions.get(id);
		if (!pending) {
			if (this.withdrawnPermissionIds.has(id)) return true;
			this.noteUnknownAnswer(id);
			return false;
		}
		this.pendingPermissions.delete(id);
		const ask: PermissionAskLike = pending;
		const kind = effectivePermissionKind(ask);
		if (decision === "deny") {
			if (pending.jobId) this.recordDenied(pending.jobId, pending);
			this.rpcEvent({ type: "safety_denied", jobId: pending.jobId, kind, place: pending.place });
		} else if (decision === "always" && kind !== "admin") {
			const owner = this.safetySnapshotOwner(pending.sessionId);
			const value = alwaysValueFor(kind, ask);
			if (!owner.alwaysAllow.some((a) => a.kind === kind && a.value === value)) {
				owner.alwaysAllow.push({ kind, value });
			}
		}
		if (pending.onAnswer) {
			pending.onAnswer(decision);
			return true;
		}
		this.client.permissionReply(id, decision).then(
			(resolved) => {
				if (!resolved) this.noteUnknownAnswer(id);
			},
			() => {},
		);
		return true;
	}

	/**
	 * One permission ask originated by the harness itself (the tool gate,
	 * the admin card) — the same channel as a helper ask: the deny list
	 * refuses without a card in every mode, free or Always-matched asks
	 * answer at once, the rest become a `permission_request` RPC event
	 * the app answers through `answerPermission`.
	 */
	async requestPermission(opts: {
		sessionId: string;
		kind: string;
		place: string;
		path?: string;
		host?: string;
		program?: string;
		commandLabel: string;
		/** The turn's abort signal: aborting withdraws the card and resolves deny. */
		signal?: AbortSignal;
		/** Canonical paths the user allowed reads to (chat-meta `@` allowances). */
		allowedReads?: string[];
	}): Promise<"allow_once" | "always" | "deny"> {
		const ask: PermissionAskLike = {
			kind: opts.kind,
			place: opts.place,
			path: opts.path,
			host: opts.host,
			program: opts.program,
		};
		const kind = effectivePermissionKind(ask);
		const denyPaths = secretsDenyPaths(this.agentDir);
		const targets = [opts.path, opts.place].filter((v): v is string => Boolean(v));
		if (targets.some((t) => isDeniedPath(t, denyPaths))) {
			this.rpcEvent({ type: "safety_denied", jobId: "", kind, place: opts.place });
			return "deny";
		}
		if (
			opts.allowedReads?.length &&
			(kind === "read" || kind === "private") &&
			isPathAllowed(opts.path ?? opts.place, opts.allowedReads)
		) {
			return "allow_once";
		}
		const handle = this.handle(opts.sessionId);
		const roots = handle?.getProjectRoots?.() ?? (handle ? [handle.getCwd()] : []);
		const decision = decidePermission(this.safetySnapshotFor(opts.sessionId), ask, roots);
		if (decision.action === "allow") return "allow_once";
		if (opts.signal?.aborted) return "deny";
		const id = `tool:${++this.harnessAskSeq}`;
		return new Promise<"allow_once" | "always" | "deny">((resolve) => {
			this.pendingPermissions.set(id, {
				id,
				jobId: "",
				sessionId: opts.sessionId,
				kind: opts.kind,
				place: opts.place,
				path: opts.path,
				host: opts.host,
				program: opts.program,
				commandLabel: opts.commandLabel,
				onAnswer: (d) => resolve(d),
			});
			opts.signal?.addEventListener(
				"abort",
				() => {
					const pending = this.pendingPermissions.get(id);
					if (pending) this.withdrawPending(pending);
				},
				{ once: true },
			);
			this.rpcEvent({
				type: "permission_request",
				id,
				jobId: "",
				sessionId: opts.sessionId,
				kind: decision.kind,
				place: opts.place,
				...(opts.path ? { path: opts.path } : {}),
				...(opts.host ? { host: opts.host } : {}),
				...(opts.program ? { program: opts.program } : {}),
				commandLabel: opts.commandLabel,
			});
		});
	}

	/** Record one refused access on its job (once per kind+place). */
	private recordDenied(jobId: string, denied: DeniedAccess): boolean {
		const record = this.jobs.get(jobId);
		if (!record) return false;
		record.deniedAccesses ??= [];
		if (record.deniedAccesses.some((d) => d.kind === denied.kind && d.place === denied.place)) return false;
		record.deniedAccesses.push({ ...denied });
		return true;
	}

	/**
	 * The settled decline lines for a job's refused accesses, in order.
	 * Foreground records are dropped at exit (below), so denials of a
	 * dropped record are kept in a small side map until read — bounded,
	 * oldest first, since only refused foreground commands add entries.
	 */
	declineLinesFor(jobId: string): string[] {
		const denied = this.jobs.get(jobId)?.deniedAccesses ?? this.declinedByDeletedJob.get(jobId);
		if (!denied) return [];
		return denied.map((d) => declineLineFor({ kind: d.kind, place: d.place, path: d.path, host: d.host }));
	}

	/** A finished/failed notice text plus the job's decline lines, when it has any. */
	private noticeWithDeclines(jobId: string, text: string): string {
		const lines = this.declineLinesFor(jobId);
		return lines.length ? `${text}\n${lines.join("\n")}` : text;
	}

	/**
	 * Decide one helper ask: auto-allow (free switch, Always entry, Full)
	 * answers at once; anything else becomes a card for the app. Returns
	 * whether the helper got an answer without a card.
	 */
	private handlePermissionAsk(ask: HelperPermissionRequest): boolean {
		const record = this.jobs.get(ask.jobId);
		if (!record) {
			// An ask for a job we do not know (never spawned here, or its record
			// was lost): fail closed and say so once.
			this.client.permissionReply(ask.id, "deny").catch(() => {});
			this.noteUnknownAnswer(ask.jobId);
			return true;
		}
		const snapshot = this.safetySnapshotFor(record.sessionId);
		const decision = decidePermission(snapshot, ask, record.projectRoots ?? []);
		if (decision.action === "allow") {
			this.pendingPermissions.delete(ask.id);
			this.client.permissionReply(ask.id, "allow_once").catch(() => {});
			return true;
		}
		const pending: PendingPermission = {
			id: ask.id,
			jobId: ask.jobId,
			sessionId: record.sessionId,
			kind: ask.kind,
			place: ask.place,
			path: ask.path,
			host: ask.host,
			program: ask.program,
			commandLabel: record.command,
		};
		this.pendingPermissions.set(ask.id, pending);
		this.rpcEvent({
			type: "permission_request",
			id: ask.id,
			jobId: ask.jobId,
			sessionId: record.sessionId,
			kind: decision.kind,
			place: ask.place,
			...(ask.path ? { path: ask.path } : {}),
			...(ask.host ? { host: ask.host } : {}),
			...(ask.program ? { program: ask.program } : {}),
			commandLabel: record.command,
		});
		return false;
	}

	/** Re-run the helper's still-pending asks after a (re)connect: the card round trip survives a harness restart. */
	private reemitPendingPermissions(pending: HelperPermissionRequest[]): void {
		for (const item of pending) {
			if (typeof item?.id !== "string" || typeof item?.jobId !== "string" || typeof item?.kind !== "string")
				continue;
			this.handlePermissionAsk(item);
		}
	}

	/**
	 * The no-Landlock card, before anything spawns: resolves true when the
	 * user allows running this one command without the safe workspace.
	 * Rejecting (deny, or the registry going away) stops the command.
	 */
	private async askUnboxed(
		opts: { sessionId: string; command: string; cwd: string },
		jobId: string,
		signal?: AbortSignal,
	): Promise<void> {
		if (signal?.aborted) throw new Error("aborted");
		const id = `${jobId}:unboxed`;
		let settle: { resolve: (decision: string) => void; reject: (error: Error) => void } | undefined;
		const answer = new Promise<string>((resolve, reject) => {
			settle = { resolve, reject };
			this.unboxedPending.set(id, settle);
		});
		const onAbort = () => {
			if (!this.unboxedPending.delete(id)) return;
			this.rpcEvent({ type: "permission_withdrawn", id, sessionId: opts.sessionId });
			settle?.reject(new Error("aborted"));
		};
		signal?.addEventListener("abort", onAbort, { once: true });
		try {
			this.rpcEvent({
				type: "permission_request",
				id,
				jobId,
				sessionId: opts.sessionId,
				kind: "unboxed",
				place: opts.cwd,
				commandLabel: opts.command,
				text: UNBOXED_CARD_TEXT,
			});
			const decision = await answer;
			if (decision === "deny") throw new Error(unboxedDeclineLine());
		} finally {
			signal?.removeEventListener("abort", onAbort);
			this.unboxedPending.delete(id);
		}
	}

	/** Remove a job's box tmp folder (best effort). */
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
		admin?: boolean;
		signal?: AbortSignal;
		spoolPath?: string;
	}): Promise<JobRecord> {
		await this.client.ensureConnected();
		const jobId = this.mintJobId();
		const spoolPath = opts.spoolPath ?? this.spoolPathFor(opts.sessionId, jobId);
		mkdirSync(dirname(spoolPath), { recursive: true });
		// Model commands run boxed; the user's own commands and the Terminal
		// tab do not. The box check reads the helper's hello Landlock ABI
		// (the same probe the spawn reply uses), so a system with no
		// Landlock gets its card before anything runs, not after.
		let box: HelperBoxSpec | undefined;
		let projectRoots: string[] | undefined;
		let tmpDir: string | undefined;
		if (opts.kind === "command") {
			const snapshot = this.safetySnapshotFor(opts.sessionId);
			const handle = this.handle(opts.sessionId);
			projectRoots = [...new Set(handle?.getProjectRoots?.() ?? [opts.cwd])].filter(Boolean);
			if (projectRoots.length === 0) projectRoots = [opts.cwd];
			const sessionFile = handle?.getSessionFile();
			const base = sessionFile ? dirname(sessionFile) : this.agentDir;
			tmpDir = join(base, "jobs", "tmp", jobId);
			if (!opts.admin && this.landlockAbi === 0) {
				// Admin spawns need no Landlock, so no unboxed card for them.
				await this.askUnboxed(
					{ sessionId: opts.sessionId, command: opts.command, cwd: opts.cwd },
					jobId,
					opts.signal,
				);
			} else {
				box = {
					version: 1,
					profile: opts.admin ? "admin" : snapshot.mode === "full" ? "full" : "ask",
					projectRoots,
					tmpDir,
					backupDir: join(base, "backups"),
					denyPaths: secretsDenyPaths(this.agentDir),
					preallowed: snapshot.alwaysAllow.map((a) => ({ kind: a.kind, path: a.value })),
					offline: snapshot.offline,
					admin: opts.admin ?? false,
				};
			}
		}
		let spawnReply: Awaited<ReturnType<HelperClient["spawn"]>>;
		try {
			spawnReply = await this.client.spawn({
				jobId,
				kind: opts.kind,
				argv: opts.argv,
				env: opts.env,
				cwd: opts.cwd,
				spoolPath,
				cols: opts.cols ?? 120,
				rows: opts.rows ?? 30,
				...(box ? { box } : {}),
			});
		} catch (error) {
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
			admin: opts.admin,
			projectRoots,
			tmpDir,
			boxUnavailable: spawnReply.boxUnavailable,
			lastOutputAt: this.now(),
			quietStage: 0,
			waiting: false,
		};
		this.jobs.set(jobId, record);
		this.appendLine(this.jobsLogPath, {
			jobId,
			sessionId: opts.sessionId,
			kind: opts.kind,
			command: opts.command,
			startedAt: record.startedAt,
			spoolPath,
			pid,
			helperPid: record.helperPid,
			...(projectRoots ? { projectRoots } : {}),
			...(tmpDir ? { tmpDir } : {}),
		});
		try {
			this.handle(opts.sessionId)?.appendJobEntry({
				jobId,
				kind: opts.kind,
				command: opts.command,
				startedAt: record.startedAt,
				...(opts.admin ? { admin: true } : {}),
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
			spoolPath: record.spoolPath,
			startedAt: record.startedAt,
			backgrounded: false,
		});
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
		let cpuPercent = record.cpuPercent ?? 0;
		try {
			const snap = await this.client.snapshot(record.jobId, 0);
			if (snap.job.cpuPercent !== undefined) cpuPercent = snap.job.cpuPercent;
		} catch {
			// Snapshot unavailable: quote the last known CPU figure.
		}
		record.cpuPercent = cpuPercent;
		const viaOverride = record.remindOverride?.kind === "at";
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
		const next = this.nextLadderPoint(silenceMs);
		const nextAt = record.lastOutputAt + next.pointMs;
		const nextInMs = record.remindOverride?.kind === "never" ? null : Math.max(0, nextAt - now);
		this.createNotice(
			record.sessionId,
			"quiet",
			quietReminderText(record.jobId, record.command, silenceMs, now - record.startedAt, cpuPercent, nextInMs),
			record.jobId,
		);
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
		opts: { signal?: AbortSignal; onData?: (chunk: Buffer) => void } = {},
	): Promise<WaitOutcome> {
		const record = this.jobs.get(jobId);
		if (record?.exit) {
			return Promise.resolve({ status: "exited", exit: record.exit });
		}
		return new Promise<WaitOutcome>((resolve) => {
			const previous = this.waiters.get(jobId);
			if (previous) this.settleWaiter(jobId, { status: "background", reason: "timeout", elapsedMs: waitMs });
			const waiter: Waiter = { resolve, onData: opts.onData };
			const startedAt = this.now();
			const settle = (outcome: WaitOutcome) => this.settleWaiter(jobId, outcome);
			if (Number.isFinite(waitMs)) {
				waiter.timer = setTimeout(
					() => settle({ status: "background", reason: "timeout", elapsedMs: this.now() - startedAt }),
					waitMs,
				);
			}
			if (opts.signal) {
				if (opts.signal.aborted) {
					settle({ status: "background", reason: "aborted", elapsedMs: this.now() - startedAt });
					return;
				}
				waiter.onAbort = () =>
					settle({ status: "background", reason: "aborted", elapsedMs: this.now() - startedAt });
				opts.signal.addEventListener("abort", waiter.onAbort, { once: true });
			}
			this.waiters.set(jobId, waiter);
		});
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
		this.withdrawPendingForJob(jobId);
		try {
			await this.client.stop(jobId, graceMs);
		} catch {
			// Helper unreachable: the exit path (or takeover) reports it.
		}
	}

	async stopAllJobs(by: StopBy = "user"): Promise<string[]> {
		const running = [...this.jobs.values()].filter((j) => !j.exit && j.kind !== "terminal");
		await Promise.all(running.map((j) => this.stopJob(j.jobId, by)));
		return running.map((j) => j.jobId);
	}

	/** Type into a job's terminal (job tool `write`). */
	async writeJob(jobId: string, text: string): Promise<void> {
		await this.client.write(jobId, Buffer.from(text, "utf8").toString("base64"));
	}

	// -- terminal -------------------------------------------------------------

	async openTerminal(
		sessionId: string,
		spec: { argv: string[]; cwd: string; spoolPath?: string },
	): Promise<{ jobId: string; created: boolean; spoolPath: string }> {
		const existingId = this.terminals.get(sessionId);
		const existing = existingId ? this.jobs.get(existingId) : undefined;
		if (existing && !existing.exit) return { jobId: existing.jobId, created: false, spoolPath: existing.spoolPath };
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
		return { jobId: record.jobId, created: true, spoolPath: record.spoolPath };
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

	createNotice(sessionId: string, kind: string, text: string, jobId?: string): PendingNotice {
		const notice: PendingNotice = {
			noticeId: this.mintNoticeId(),
			sessionId,
			kind,
			text,
			jobId,
			createdAt: this.now(),
		};
		this.notices.push(notice);
		this.appendLine(this.noticesLogPath, notice);
		this.tryDeliver(sessionId);
		return notice;
	}

	private tryDeliver(sessionId: string): void {
		const handle = this.handle(sessionId);
		if (!handle || this.hosting) return;
		if (handle.isStreaming()) {
			void this.flushNotices(sessionId, "followUp");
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
			if (handle.isStreaming()) void this.flushNotices(sessionId, "followUp");
			else if (this.focusedSessionId === sessionId) void this.flushNotices(sessionId, "trigger");
		}, this.bundleWindowMs);
		this.bundleTimers.set(sessionId, timer);
	}

	/** Deliver every pending notice for a session. Returns how many were sent. */
	async flushNotices(sessionId: string, mode: "followUp" | "nextTurn" | "trigger"): Promise<number> {
		const handle = this.handle(sessionId);
		const pending = this.notices.filter((n) => n.sessionId === sessionId);
		if (!handle || pending.length === 0) return 0;
		const text = bundleNoticeTexts(pending.map((n) => n.text));
		try {
			await handle.sendNotice(text, {
				deliverAs: mode === "trigger" ? undefined : mode,
				triggerTurn: mode === "trigger",
				noticeIds: pending.map((n) => n.noticeId),
			});
		} catch {
			return 0;
		}
		for (const notice of pending) {
			this.appendLine(this.noticesLogPath, { noticeId: notice.noticeId, delivered: true });
		}
		const sent = new Set(pending.map((n) => n.noticeId));
		this.notices = this.notices.filter((n) => !sent.has(n.noticeId));
		return pending.length;
	}

	/** App bar button: deliver now (trigger when idle, followUp when busy). */
	async deliverNotices(sessionId: string): Promise<number> {
		const handle = this.handle(sessionId);
		if (!handle) return 0;
		return this.flushNotices(sessionId, handle.isStreaming() ? "followUp" : "trigger");
	}

	/** Before a user prompt: pending notices ride along as nextTurn. */
	async flushNextTurn(sessionId: string): Promise<number> {
		return this.flushNotices(sessionId, "nextTurn");
	}

	// -- helper events ----------------------------------------------------------

	private async onHelperEvent(event: HelperEvent): Promise<void> {
		const record = this.jobs.get(event.jobId);
		if (!record) return;
		switch (event.type) {
			case "output": {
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
				this.waiters.get(event.jobId)?.onData?.(chunk);
				if (record.readyText && !this.waiters.has(event.jobId)) {
					const key = `${event.jobId}:${record.readyText}`;
					if (!this.readySeen.has(key) && text.includes(record.readyText)) {
						this.readySeen.add(key);
						this.createNotice(
							record.sessionId,
							"ready_text",
							readyTextNoticeText(event.jobId, record.command, record.readyText),
							event.jobId,
						);
					}
				}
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
				this.withdrawPendingForJob(event.jobId);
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
				// Refusals the helper recorded itself (offline, the deny list)
				// never reached a card; merge them before the waiter settles
				// so the tool result can carry their decline lines.
				try {
					const snap = await this.client.snapshot(event.jobId, 1024);
					for (const denied of snap.job.deniedAccesses ?? []) {
						if (this.recordDenied(event.jobId, denied)) {
							this.rpcEvent({
								type: "safety_denied",
								jobId: event.jobId,
								kind: effectivePermissionKind(denied),
								place: denied.place,
							});
						}
					}
				} catch {
					// Snapshot unavailable: card-recorded denials still stand.
				}
				this.settleWaiter(event.jobId, { status: "exited", exit });
				this.cleanupTmpDir(record);
				this.rpcEvent({
					type: "job_finished",
					jobId: event.jobId,
					...(exit.code !== undefined ? { exitCode: exit.code } : {}),
					...(exit.signal !== undefined ? { signal: exit.signal } : {}),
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
					// keeps the fold honest across restarts.
					try {
						rmSync(record.spoolPath, { force: true });
					} catch {
						// Already gone.
					}
					// The waiter settles after this handler returns, and the
					// bash tool reads decline lines then — keep them aside.
					if (record.deniedAccesses?.length) {
						this.declinedByDeletedJob.set(event.jobId, record.deniedAccesses);
						while (this.declinedByDeletedJob.size > 128) {
							const oldest = this.declinedByDeletedJob.keys().next().value;
							if (oldest === undefined) break;
							this.declinedByDeletedJob.delete(oldest);
						}
					}
					this.jobs.delete(event.jobId);
					break;
				}
				if (record.kind === "terminal" || hadWaiter) break;
				const tail = await this.tailText(event.jobId).catch(() => "");
				if (record.stopBy === "user") {
					this.createNotice(record.sessionId, "stopped", stoppedByUserNoticeText(record.command), event.jobId);
				} else if (record.stopBy === "model") {
					// The model asked for the stop; it already knows.
				} else if (exit.signal === undefined && exit.code === 0) {
					this.createNotice(
						record.sessionId,
						"finished",
						this.noticeWithDeclines(event.jobId, finishedNoticeText(record.command, exit, tail)),
						event.jobId,
					);
				} else {
					this.createNotice(
						record.sessionId,
						"failed",
						this.noticeWithDeclines(event.jobId, failedNoticeText(record.command, exit, tail)),
						event.jobId,
					);
				}
				break;
			}
			case "waiting_input": {
				// The app always hears about it (password box / input line);
				// model notices and settling waits are for model commands
				// only — a foreground `!` command keeps waiting in its call.
				this.rpcEvent({ type: "job_waiting_input", jobId: event.jobId, tailText: event.tailText });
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
				this.rpcEvent({ type: "job_password_wait", jobId: event.jobId, promptTail: event.tailText });
				record.waiting = true;
				this.scheduleQuiet(record);
				if (record.kind !== "command") break;
				if (this.waiters.has(event.jobId)) {
					this.settleWaiter(event.jobId, {
						status: "background",
						reason: "password",
						elapsedMs: this.now() - record.startedAt,
					});
				}
				this.createNotice(record.sessionId, "password", passwordNoticeText(record.command), event.jobId);
				break;
			}
			case "echo_on": {
				if (record.waiting) {
					record.waiting = false;
					this.scheduleQuiet(record);
				}
				break;
			}
			case "listening": {
				if (record.kind === "terminal") break;
				record.listeningPorts ??= [];
				if (!record.listeningPorts.includes(event.port)) record.listeningPorts.push(event.port);
				this.scheduleQuiet(record); // servers never get quiet reminders
				this.createNotice(
					record.sessionId,
					"listening",
					listeningNoticeText(event.jobId, record.command, event.port),
					event.jobId,
				);
				break;
			}
			case "quiet": {
				// Silence sync only: the ladder here owns reminder notices.
				if (typeof event.lastOutputAtMs === "number") record.lastOutputAt = event.lastOutputAtMs;
				if (typeof event.cpuPercent === "number") record.cpuPercent = event.cpuPercent;
				this.scheduleQuiet(record);
				break;
			}
			case "permission_request": {
				this.handlePermissionAsk(event);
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

	// -- takeover ---------------------------------------------------------------

	private async takeover(liveJobs: HelperJobInfo[], helperPid: number): Promise<void> {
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
				if (!record.backgrounded) {
					this.markBackgrounded(record.jobId);
				} else {
					this.scheduleQuiet(record);
				}
				if (!this.takeoverNoticed.has(record.jobId)) {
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
					for (const denied of info.deniedAccesses ?? []) this.recordDenied(record.jobId, denied);
					this.cleanupTmpDir(record);
					const tail = toModelText(Buffer.from(snap.dataB64, "base64"));
					if (record.stopBy === "user") {
						this.createNotice(record.sessionId, "stopped", stoppedByUserNoticeText(record.command), record.jobId);
					} else if (info.signal === undefined && info.exitCode === 0) {
						this.createNotice(
							record.sessionId,
							"finished",
							this.noticeWithDeclines(record.jobId, finishedNoticeText(record.command, record.exit, tail)),
							record.jobId,
						);
					} else {
						this.createNotice(
							record.sessionId,
							"failed",
							this.noticeWithDeclines(record.jobId, failedNoticeText(record.command, record.exit, tail)),
							record.jobId,
						);
					}
					continue;
				}
			} catch {
				// Snapshot failed: fall through to the ended-by-helper path.
			}
			record.exit = { signal: "unknown", durationMs: this.now() - record.startedAt };
			this.cleanupTmpDir(record);
			const list = crashedBySession.get(record.sessionId) ?? [];
			list.push(record);
			crashedBySession.set(record.sessionId, list);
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
