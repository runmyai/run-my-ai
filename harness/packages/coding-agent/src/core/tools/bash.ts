import { constants } from "node:fs";
import { access as fsAccess } from "node:fs/promises";
import { constants as osConstants } from "node:os";
import { spawn } from "child_process";
import { type Static, Type } from "typebox";
import { waitForChildProcess } from "../../utils/child-process.ts";
import { recordCommandGroup, unrecordCommandGroup } from "../../utils/command-groups.ts";
import {
	getShellConfig,
	getShellEnv,
	killProcessTree,
	SHELL_COMMAND_ENV_VAR,
	type ShellConfig,
	trackDetachedChildPid,
	untrackDetachedChildPid,
} from "../../utils/shell.ts";
import type { ExtensionContext, ToolDefinition } from "../extensions/types.ts";
import { getJobRegistry } from "../jobs/registry.ts";
import { declineLineFor } from "../jobs/safety-policy.ts";
import { OutputAccumulator, type OutputSnapshot } from "./output-accumulator.ts";
import { BASH_UPDATE_THROTTLE_MS, createShellRenderers } from "./renderers/bash.ts";
import { type TypeBoxAgentTool, wrapToolDefinition } from "./tool-definition-wrapper.ts";
import { DEFAULT_MAX_BYTES, DEFAULT_MAX_LINES, formatSize, type TruncationResult } from "./truncate.ts";

/**
 * Simple first-word admin detection: the first word of the first
 * non-empty line, by basename. The model's `admin: true` flag is the
 * reliable path; this catches the plain `sudo …` spelling.
 */
export function isAdminCommand(command: string): boolean {
	const first = command
		.split("\n")
		.map((line) => line.trim())
		.find((line) => line.length > 0);
	if (!first) return false;
	const token = first.split(/\s+/)[0] ?? "";
	const base = token.split("/").pop() ?? token;
	return base === "sudo" || base === "doas" || base === "pkexec";
}

const MAX_TIMEOUT_MS = 2_147_483_647;
/** Output limit of `structuredContent.output`, which programmatic callers such as codemode scripts receive. */
const STRUCTURED_OUTPUT_MAX_BYTES = 1024 * 1024;
const MAX_TIMEOUT_SECONDS = MAX_TIMEOUT_MS / 1000;

function resolveTimeoutMs(timeout: number | undefined): number | undefined {
	if (timeout === undefined) return undefined;
	if (!Number.isFinite(timeout) || timeout <= 0) {
		throw new Error("Invalid timeout: must be a finite number of seconds");
	}

	const timeoutMs = timeout * 1000;
	if (timeoutMs > MAX_TIMEOUT_MS) {
		throw new Error(`Invalid timeout: maximum is ${MAX_TIMEOUT_SECONDS} seconds`);
	}
	return timeoutMs;
}

const bashSchema = Type.Object({
	command: Type.String({ description: "Shell command to execute" }),
	wait_seconds: Type.Optional(
		Type.Number({
			description:
				"How long to wait for the command to finish before it carries on as a background job (default 10, at most 600; 0 starts it in the background at once)",
		}),
	),
	timeout: Type.Optional(Type.Number({ description: "Alias of wait_seconds" })),
	admin: Type.Optional(Type.Boolean({ description: "Set true only for commands that need administrator rights" })),
	ready_text: Type.Optional(
		Type.String({ description: "Text to watch for in the output; you will be told when it appears" }),
	),
	run_held: Type.Optional(
		Type.String({
			description:
				"`run_held` (optional): id of a held step from an earlier message in this turn (shown in that step's held result). When given, the harness runs that held step exactly as written and ignores your other arguments.",
		}),
	),
});

export const bashToolSystemPromptContribution = {
	snippet: "Run shell commands; long ones carry on as background jobs",
	guidelines: [
		"You can inspect PI_* environment variables for current model and session details.",
		"Long-running commands: give them a wait you can use, then keep working on something else; the job tool shows a running job's output and can stop it. Never start the same long command twice because its first start was backgrounded.",
	],
} as const;

export type BashToolInput = Static<typeof bashSchema>;

/**
 * Result for programmatic callers such as codemode scripts. A non-zero exit code is an error result for the model, but scripts still resolve to this value.
 * `output` is not limited like the model-facing output: callers decide how much of it reaches the model.
 */
const bashOutputSchema = Type.Object({
	output: Type.String({ description: "Combined stdout and stderr, possibly truncated" }),
	truncated: Type.Boolean(),
	full_output_path: Type.Optional(Type.String({ description: "Full output, when truncated" })),
	full_output_error: Type.Optional(
		Type.String({ description: "Why the full output could not be saved, when truncated and saving failed" }),
	),
	exit_code: Type.Number(),
	wall_time_seconds: Type.Number(),
});

export type BashToolOutput = Static<typeof bashOutputSchema>;

export interface BashToolDetails {
	truncation?: TruncationResult;
	fullOutputPath?: string;
	/** Why the full output could not be saved to a temp file, when it could not. */
	fullOutputError?: string;
	/** Set when the command carried on as a background job instead of finishing here. */
	background?: boolean;
	backgroundJobId?: string;
}

/**
 * Pluggable operations for the bash tool.
 * Override these to delegate command execution to remote systems (for example SSH).
 */
export interface BashOperations {
	/**
	 * Execute a command and stream output.
	 * @param command The command to execute
	 * @param cwd Working directory
	 * @param options Execution options
	 * @returns Promise resolving to the exit code. Report signal terminations as 128 + signal number;
	 * a null exit code is treated as a failed command.
	 */
	exec: (
		command: string,
		cwd: string,
		options: {
			onData: (data: Buffer) => void;
			signal?: AbortSignal;
			timeout?: number;
			env?: NodeJS.ProcessEnv;
		},
	) => Promise<{ exitCode: number | null }>;
}

/**
 * Timeout of the local shell backend. Its message keeps the `timeout:<seconds>` form custom operations throw.
 * `shellExit` is set when the shell itself exited before the deadline, so the tool was only still waiting
 * because background processes kept writing to the inherited stdout/stderr pipes (#11613).
 */
class ShellTimeoutError extends Error {
	readonly shellExit: { exitCode: number; afterSeconds: number } | undefined;

	constructor(timeout: number | undefined, shellExit: { exitCode: number; afterSeconds: number } | undefined) {
		super(`timeout:${timeout}`);
		this.shellExit = shellExit;
	}
}

/** Shared process execution used by the built-in shell tools. */
export function createLocalShellOperations(shellName: string, resolveShellConfig: () => ShellConfig): BashOperations {
	return {
		exec: async (command, cwd, { onData, signal, timeout, env }) => {
			const timeoutMs = resolveTimeoutMs(timeout);
			if (signal?.aborted) {
				throw new Error("aborted");
			}
			const shellConfig = resolveShellConfig();
			try {
				await fsAccess(cwd, constants.F_OK);
			} catch {
				throw new Error(`Working directory does not exist: ${cwd}\nCannot execute ${shellName} commands.`);
			}

			const transport = shellConfig.commandTransport ?? "argv";
			const commandFromStdin = transport === "stdin";
			const shellEnv = env ?? getShellEnv();
			const child = spawn(
				shellConfig.shell,
				transport === "argv" ? [...shellConfig.args, command] : shellConfig.args,
				{
					cwd,
					detached: process.platform !== "win32",
					env: transport === "env" ? { ...shellEnv, [SHELL_COMMAND_ENV_VAR]: command } : shellEnv,
					stdio: [commandFromStdin ? "pipe" : "ignore", "pipe", "pipe"],
					windowsHide: true,
				},
			);
			if (commandFromStdin) {
				child.stdin?.on("error", () => {});
				child.stdin?.end(command);
			}
			if (child.pid) {
				trackDetachedChildPid(child.pid);
				recordCommandGroup(child.pid);
			}
			const startedAt = performance.now();
			let shellExitedAfterMs: number | undefined;
			child.once("exit", () => {
				shellExitedAfterMs = performance.now() - startedAt;
			});
			let timedOut = false;
			let exitedBeforeDeadlineAfterMs: number | undefined;
			let timeoutHandle: NodeJS.Timeout | undefined;
			const onAbort = () => {
				if (child.pid) killProcessTree(child.pid);
			};

			try {
				// Set timeout if provided.
				if (timeoutMs !== undefined) {
					timeoutHandle = setTimeout(() => {
						timedOut = true;
						exitedBeforeDeadlineAfterMs = shellExitedAfterMs;
						// Also when the shell already exited: on Unix the group kill still reaches background
						// processes holding the pipes. Windows cannot find them once the shell pid is gone.
						if (child.pid) killProcessTree(child.pid);
					}, timeoutMs);
				}
				// Stream stdout and stderr.
				child.stdout?.on("data", onData);
				child.stderr?.on("data", onData);
				// Handle abort signal by killing the entire process tree.
				if (signal) {
					if (signal.aborted) onAbort();
					else signal.addEventListener("abort", onAbort, { once: true });
				}
				// Handle shell spawn errors and wait for the process to terminate without hanging
				// on inherited stdio handles held by detached descendants.
				const exitCode = await waitForChildProcess(child);
				if (signal?.aborted) {
					throw new Error("aborted");
				}
				// A signal-killed shell has no exit code. Use the standard shell convention so
				// callers do not mistake the termination for a successful command.
				const signalCode = child.signalCode;
				const resolvedExitCode = exitCode ?? (signalCode ? 128 + (osConstants.signals[signalCode] ?? 0) : 1);
				if (timedOut) {
					throw new ShellTimeoutError(
						timeout,
						exitedBeforeDeadlineAfterMs !== undefined
							? { exitCode: resolvedExitCode, afterSeconds: Math.round(exitedBeforeDeadlineAfterMs / 100) / 10 }
							: undefined,
					);
				}
				return { exitCode: resolvedExitCode };
			} finally {
				if (child.pid) {
					untrackDetachedChildPid(child.pid);
					unrecordCommandGroup(child.pid);
				}
				if (timeoutHandle) clearTimeout(timeoutHandle);
				if (signal) signal.removeEventListener("abort", onAbort);
			}
		},
	};
}

/**
 * Create bash operations using pi's built-in local shell execution backend.
 *
 * This is useful for extensions that intercept user_bash and still want pi's
 * standard local shell behavior while wrapping or rewriting commands.
 */
export function createLocalBashOperations(options?: { shellPath?: string }): BashOperations {
	// With a terminal helper configured, commands run in its PTYs (the `!`
	// user-bash path lands here; the bash tool itself goes through the
	// registry directly so it can apply wait/background rules).
	if (process.env.RUNMYAI_TERM_HELPER) {
		return createHelperBashOperations(options?.shellPath);
	}
	return createLocalShellOperations("bash", () => getShellConfig(options?.shellPath));
}

/**
 * Bash operations backed by the terminal helper: the command runs as a
 * foreground "user" job, output streams through, and an abort stops the job
 * for real (the user's own command — unlike the model tool's wait, an abort
 * here means stop). The stdin command transport (legacy WSL bash) cannot
 * run in a PTY job and falls back to the local spawn.
 */
export function createHelperBashOperations(shellPath?: string): BashOperations {
	const local = createLocalShellOperations("bash", () => getShellConfig(shellPath));
	return {
		exec: async (command, cwd, { onData, signal, timeout, env }) => {
			const shellConfig = getShellConfig(shellPath);
			const transport = shellConfig.commandTransport ?? "argv";
			if (transport === "stdin") {
				return local.exec(command, cwd, { onData, signal, timeout, env });
			}
			const registry = getJobRegistry();
			const shellEnv = env ?? getShellEnv();
			const spawnEnv: Record<string, string> = {};
			for (const [key, value] of Object.entries(shellEnv)) {
				if (value !== undefined) spawnEnv[key] = value;
			}
			let argv: string[];
			if (transport === "env") {
				spawnEnv[SHELL_COMMAND_ENV_VAR] = command;
				argv = [shellConfig.shell, ...shellConfig.args];
			} else {
				argv = [shellConfig.shell, ...shellConfig.args, command];
			}
			const record = await registry.spawnJob({
				sessionId: "user",
				kind: "user",
				command,
				argv,
				env: spawnEnv,
				cwd,
			});
			const outcome = await registry.waitForJob(
				record.jobId,
				timeout !== undefined ? (resolveTimeoutMs(timeout) ?? Number.POSITIVE_INFINITY) : Number.POSITIVE_INFINITY,
				{ signal, onData },
			);
			if (outcome.status === "background") {
				await registry.stopJob(record.jobId, "user", 0).catch(() => {});
				throw new Error("aborted");
			}
			// The spool stays: the job tool and the panel read a job's output
			// after it finishes, including these foreground user jobs.
			return {
				exitCode:
					outcome.exit.code ??
					(outcome.exit.signal
						? 128 + ((osConstants.signals as Record<string, number | undefined>)[outcome.exit.signal] ?? 0)
						: 1),
			};
		},
	};
}

export interface BashSpawnContext {
	command: string;
	cwd: string;
	env: NodeJS.ProcessEnv;
}

export type BashSpawnHook = (context: BashSpawnContext) => BashSpawnContext;

function resolveSpawnContext(
	command: string,
	cwd: string,
	spawnHook: BashSpawnHook | undefined,
	exposeSessionEnvironment: boolean,
	ctx: ExtensionContext | undefined,
): BashSpawnContext {
	const env = { ...getShellEnv() };
	delete env.PI_SESSION_ID;
	delete env.PI_SESSION_FILE;
	delete env.PI_PROVIDER;
	delete env.PI_MODEL;
	delete env.PI_REASONING_LEVEL;
	if (exposeSessionEnvironment && ctx) {
		const model = ctx.model;
		env.PI_SESSION_ID = ctx.sessionManager.getSessionId();
		const sessionFile = ctx.sessionManager.getSessionFile();
		if (sessionFile) env.PI_SESSION_FILE = sessionFile;
		if (model) {
			env.PI_PROVIDER = model.provider;
			env.PI_MODEL = model.id;
		}
		if (ctx.thinkingLevel) env.PI_REASONING_LEVEL = ctx.thinkingLevel;
	}
	const baseContext: BashSpawnContext = { command, cwd, env };
	return spawnHook ? spawnHook(baseContext) : baseContext;
}

export interface BashToolOptions {
	/** Custom operations for command execution. Default: local shell */
	operations?: BashOperations;
	/** Command prefix prepended to every command (for example shell setup commands) */
	commandPrefix?: string;
	/** Optional explicit shell path from settings */
	shellPath?: string;
	/** Expose current Pi session metadata as PI_* environment variables. Default: true */
	exposeSessionEnvironment?: boolean;
	/** Hook to adjust command, cwd, or env before execution */
	spawnHook?: BashSpawnHook;
}

export type BashRenderState = {
	startedAt: number | undefined;
	endedAt: number | undefined;
	interval: NodeJS.Timeout | undefined;
};

export interface ShellToolConfig {
	name: string;
	label: string;
	shellName: string;
	prompt: string;
	promptSnippet: string;
	promptGuidelines?: readonly string[];
	tempFilePrefix: string;
}

export function createShellToolDefinition(
	cwd: string,
	config: ShellToolConfig,
	options?: BashToolOptions,
): ToolDefinition<typeof bashSchema, BashToolDetails | undefined, BashRenderState> {
	const ops = options?.operations ?? createLocalBashOperations({ shellPath: options?.shellPath });
	const commandPrefix = options?.commandPrefix;
	const exposeSessionEnvironment = options?.exposeSessionEnvironment ?? true;
	const spawnHook = options?.spawnHook;
	return {
		name: config.name,
		label: config.label,
		description: `Run a ${config.shellName} command here and show its output. How long to wait before carrying on without it is wait_seconds (default 10, at most 600; 0 starts it in the background at once). A command that outlives the wait keeps running as a background job: you are told when it finishes, fails, or needs input — do not poll for it. To look at a background job, write to it, or stop it, use the job tool. Set admin: true only for commands that need administrator rights. Set ready_text to be told when a long-running command shows a text you are waiting for (for example a server's "ready" line). Returns stdout and stderr. Output is truncated to last ${DEFAULT_MAX_LINES} lines or ${DEFAULT_MAX_BYTES / 1024}KB (whichever is hit first). If truncated, ${config.name === "bash" ? "the full output is kept with this chat (the newest 5 MB)" : "full output is saved to a temp file"}.`,
		promptSnippet: config.promptSnippet,
		promptGuidelines: exposeSessionEnvironment && config.promptGuidelines ? [...config.promptGuidelines] : undefined,
		parameters: bashSchema,
		outputSchema: bashOutputSchema,
		constrainedSampling: { type: "json_schema", strict: "prefer" },
		async execute(
			_toolCallId,
			{ command, timeout, wait_seconds, admin, ready_text }: BashToolInput,
			signal?: AbortSignal,
			onUpdate?,
			ctx?: ExtensionContext,
		) {
			const waitSecondsInput = wait_seconds ?? timeout;
			if (
				waitSecondsInput !== undefined &&
				(!Number.isFinite(waitSecondsInput) || waitSecondsInput < 0 || waitSecondsInput > 600)
			) {
				throw new Error("Invalid wait_seconds: must be between 0 and 600 seconds");
			}
			const waitMs = (waitSecondsInput ?? 10) * 1000;
			const resolvedCommand = commandPrefix ? `${commandPrefix}\n${command}` : command;
			const spawnContext = resolveSpawnContext(
				resolvedCommand,
				ctx?.cwd || cwd,
				spawnHook,
				exposeSessionEnvironment,
				ctx,
			);
			const output = new OutputAccumulator({ tempFilePrefix: config.tempFilePrefix });
			let acceptingOutput = true;
			let updateTimer: NodeJS.Timeout | undefined;
			let updateDirty = false;
			let lastUpdateAt = 0;

			const emitOutputUpdate = () => {
				if (!onUpdate || !updateDirty) return;
				updateDirty = false;
				lastUpdateAt = Date.now();
				const snapshot = output.snapshot({ persistIfTruncated: true });
				onUpdate({
					content: [{ type: "text", text: snapshot.content || "" }],
					details: {
						truncation: snapshot.truncation.truncated ? snapshot.truncation : undefined,
						...outputFileDetails(snapshot),
					},
				});
			};

			const clearUpdateTimer = () => {
				if (updateTimer) {
					clearTimeout(updateTimer);
					updateTimer = undefined;
				}
			};

			const scheduleOutputUpdate = () => {
				if (!onUpdate) return;
				updateDirty = true;
				const delay = BASH_UPDATE_THROTTLE_MS - (Date.now() - lastUpdateAt);
				if (delay <= 0) {
					clearUpdateTimer();
					emitOutputUpdate();
					return;
				}
				updateTimer ??= setTimeout(() => {
					updateTimer = undefined;
					emitOutputUpdate();
				}, delay);
			};

			if (onUpdate) {
				onUpdate({ content: [], details: undefined });
			}

			const handleData = (data: Buffer) => {
				if (!acceptingOutput) return;
				output.append(data);
				scheduleOutputUpdate();
			};

			const finishOutput = async () => {
				acceptingOutput = false;
				output.finish();
				clearUpdateTimer();
				emitOutputUpdate();
				// The file path is only final after closing: a write can still fail while the file flushes.
				await output.closeTempFile();
				return output.snapshot({ persistIfTruncated: true });
			};

			const formatOutput = (snapshot: OutputSnapshot, emptyText = "(no output)", fullOutputNote?: string) => {
				const truncation = snapshot.truncation;
				let text = snapshot.content || emptyText;
				let details: BashToolDetails | undefined;
				if (truncation.truncated) {
					details = { truncation, ...outputFileDetails(snapshot) };
					const file = snapshot.fullOutputFile;
					// On the helper path the full output lives in the job spool
					// with the chat, not in the accumulator's temp file.
					const fullOutput =
						fullOutputNote ??
						(file?.kind === "failed"
							? `Could not save the full output: ${file.error}`
							: `Full output: ${file?.path}`);
					const startLine = truncation.totalLines - truncation.outputLines + 1;
					const endLine = truncation.totalLines;
					if (truncation.lastLinePartial) {
						const lastLineSize = formatSize(output.getLastLineBytes());
						text += `\n\n[Showing last ${formatSize(truncation.outputBytes)} of line ${startLine} (line is ${lastLineSize}). ${fullOutput}]`;
					} else if (truncation.truncatedBy === "lines") {
						text += `\n\n[Showing lines ${startLine}-${endLine} of ${truncation.totalLines}. ${fullOutput}]`;
					} else {
						text += `\n\n[Showing lines ${startLine}-${endLine} of ${truncation.totalLines} (${formatSize(DEFAULT_MAX_BYTES)} limit). ${fullOutput}]`;
					}
				}
				return { text, details };
			};

			const appendStatus = (text: string, status: string) => `${text ? `${text}\n\n` : ""}${status}`;
			const startedAt = performance.now();

			try {
				let exitCode: number | null;
				let helperJobId: string | undefined;
				// Shell config is resolved only on the helper path: with custom
				// operations or no helper configured, resolution stays inside
				// the local ops exactly as before (tests mock it there).
				const helperMayRun = options?.operations === undefined && getJobRegistry().isConfigured;
				const shellConfigForHelper = helperMayRun ? getShellConfig(options?.shellPath) : undefined;
				const useHelper = helperMayRun && (shellConfigForHelper?.commandTransport ?? "argv") !== "stdin";
				if (useHelper && shellConfigForHelper) {
					const registry = getJobRegistry();
					const transport = shellConfigForHelper.commandTransport ?? "argv";
					const spawnEnv: Record<string, string> = {};
					for (const [key, value] of Object.entries(spawnContext.env)) {
						if (value !== undefined) spawnEnv[key] = value;
					}
					let argv: string[];
					if (transport === "env") {
						spawnEnv[SHELL_COMMAND_ENV_VAR] = spawnContext.command;
						argv = [shellConfigForHelper.shell, ...shellConfigForHelper.args];
					} else {
						argv = [shellConfigForHelper.shell, ...shellConfigForHelper.args, spawnContext.command];
					}
					// Administrator commands card before anything spawns (Full
					// access answers free inside requestPermission); a decline
					// throws the settled line and no job is created.
					const wantsAdmin = admin === true || isAdminCommand(command);
					if (wantsAdmin) {
						const decision = await registry.requestPermission({
							sessionId: ctx?.sessionManager.getSessionId() ?? "",
							kind: "admin",
							place: command,
							commandLabel: command,
							signal,
						});
						if (decision === "deny") {
							throw new Error(signal?.aborted ? "aborted" : declineLineFor({ kind: "admin", place: command }));
						}
					}
					const record = await registry.spawnJob({
						sessionId: ctx?.sessionManager.getSessionId() ?? "",
						kind: "command",
						command,
						argv,
						env: spawnEnv,
						cwd: spawnContext.cwd,
						readyText: ready_text,
						admin: wantsAdmin,
						signal,
					});
					helperJobId = record.jobId;
					if (waitMs === 0) {
						registry.markBackgrounded(record.jobId);
						await finishOutput();
						const declines = registry.declineLinesFor(record.jobId);
						return {
							content: [
								{
									type: "text",
									text: `Started in the background as job ${record.jobId}. You will be told when it finishes, fails, or needs input.\nCommand: ${command}${declines.length ? `\n${declines.join("\n")}` : ""}`,
								},
							],
							details: { background: true, backgroundJobId: record.jobId },
						};
					}
					const outcome = await registry.waitForJob(record.jobId, waitMs, { signal, onData: handleData });
					if (outcome.status === "background") {
						const snapshot = await finishOutput();
						const { text, details } = formatOutput(
							snapshot,
							undefined,
							"Full output is kept with this chat (the newest 5 MB).",
						);
						const secs = Math.round(outcome.elapsedMs / 100) / 10;
						const header =
							outcome.reason === "aborted"
								? `You stopped waiting after ${secs} seconds; the command keeps running as background job ${record.jobId} and you will be told when it finishes.`
								: outcome.reason === "waiting"
									? `Still running after ${secs} seconds and waiting for input; it continues as background job ${record.jobId}. You will be told what it needs.`
									: outcome.reason === "password"
										? `Still running after ${secs} seconds and waiting for the user to type a password; it continues as background job ${record.jobId}.`
										: `Still running after ${waitSecondsInput ?? 10} seconds; it continues as background job ${record.jobId} and you will be told when it finishes.`;
						const declines = registry.declineLinesFor(record.jobId);
						return {
							content: [
								{
									type: "text",
									text: `${header}\nCommand: ${command}\nOutput so far:\n${text}${declines.length ? `\n\n${declines.join("\n")}` : ""}`,
								},
							],
							details: { ...details, background: true, backgroundJobId: record.jobId },
						};
					}
					exitCode =
						outcome.exit.code ??
						(outcome.exit.signal
							? 128 + ((osConstants.signals as Record<string, number | undefined>)[outcome.exit.signal] ?? 0)
							: 1);
				} else {
					try {
						const result = await ops.exec(spawnContext.command, spawnContext.cwd, {
							onData: handleData,
							signal,
							timeout: waitSecondsInput,
							env: spawnContext.env,
						});
						exitCode = result.exitCode;
					} catch (err) {
						const snapshot = await finishOutput();
						const { text } = formatOutput(snapshot, "");
						if (err instanceof Error && err.message === "aborted") {
							throw new Error(appendStatus(text, "Command aborted"));
						}
						if (err instanceof Error && err.message.startsWith("timeout:")) {
							const timeoutSecs = err.message.split(":")[1];
							let status = `Command timed out after ${timeoutSecs} seconds`;
							if (err instanceof ShellTimeoutError && err.shellExit) {
								// Both facts matter: the command's real result, and that its background processes
								// were still writing output when the timeout hit (#11613).
								status += `. The shell exited with code ${err.shellExit.exitCode} after ${err.shellExit.afterSeconds} seconds, but background processes it started kept writing output until the timeout.`;
							}
							throw new Error(appendStatus(text, status));
						}
						throw err;
					}
				}

				const snapshot = await finishOutput();
				const formatted = formatOutput(
					snapshot,
					undefined,
					useHelper ? "Full output is kept with this chat (the newest 5 MB)." : undefined,
				);
				// Refused accesses ride under the output, once per kind+place,
				// so the model stops there instead of retrying blindly.
				const declines = useHelper && helperJobId ? getJobRegistry().declineLinesFor(helperJobId) : [];
				const outputText = declines.length ? `${formatted.text}\n\n${declines.join("\n")}` : formatted.text;
				const { details } = formatted;
				if (exitCode === null) {
					throw new Error(appendStatus(outputText, "Command terminated without an exit code"));
				}
				const wallTimeSeconds = Math.round((performance.now() - startedAt) / 100) / 10;
				const fullOutput = await output.readFullOutput(STRUCTURED_OUTPUT_MAX_BYTES);
				const structuredContent: BashToolOutput = {
					output: fullOutput.content,
					truncated: fullOutput.truncated,
					...(fullOutput.truncated && snapshot.fullOutputFile?.kind === "saved"
						? { full_output_path: snapshot.fullOutputFile.path }
						: {}),
					...(fullOutput.truncated && snapshot.fullOutputFile?.kind === "failed"
						? { full_output_error: snapshot.fullOutputFile.error }
						: {}),
					exit_code: exitCode,
					wall_time_seconds: wallTimeSeconds,
				};
				if (exitCode !== 0) {
					return {
						content: [{ type: "text", text: appendStatus(outputText, `Command exited with code ${exitCode}`) }],
						details,
						structuredContent,
						isError: true,
					};
				}
				return { content: [{ type: "text", text: outputText }], details, structuredContent };
			} finally {
				clearUpdateTimer();
			}
		},
		...createShellRenderers(config.prompt),
	};
}

/** Where a snapshot's full output went: its file, or why it could not be saved. */
function outputFileDetails(snapshot: OutputSnapshot): Pick<BashToolDetails, "fullOutputPath" | "fullOutputError"> {
	const file = snapshot.fullOutputFile;
	if (file === undefined) return {};
	return file.kind === "saved" ? { fullOutputPath: file.path } : { fullOutputError: file.error };
}

const bashToolConfig: ShellToolConfig = {
	name: "bash",
	label: "bash",
	shellName: "bash",
	prompt: "$",
	promptSnippet: bashToolSystemPromptContribution.snippet,
	promptGuidelines: bashToolSystemPromptContribution.guidelines,
	tempFilePrefix: "pi-bash",
};

export function createBashToolDefinition(
	cwd: string,
	options?: BashToolOptions,
): ToolDefinition<typeof bashSchema, BashToolDetails | undefined, BashRenderState> {
	return createShellToolDefinition(cwd, bashToolConfig, options);
}

export function createBashTool(cwd: string, options?: BashToolOptions): TypeBoxAgentTool<typeof bashSchema> {
	const definition = createBashToolDefinition(cwd, options);
	const tool = wrapToolDefinition(definition);
	Object.assign(tool, {
		promptSnippet: definition.promptSnippet,
		promptGuidelines: definition.promptGuidelines,
	});
	return tool;
}
