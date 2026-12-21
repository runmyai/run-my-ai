// The job tool: show a background job's output, type into it, stop it, or
// list what is still running. All state lives in the job registry
// (core/jobs/registry.ts) over the terminal helper.

import { type Static, Type } from "typebox";
import type { ExtensionContext, ToolDefinition } from "../extensions/types.ts";
import { commandPreview, formatDuration, getJobRegistry } from "../jobs/registry.ts";
import { unknownJobSecretLine } from "../jobs/secret-texts.ts";

/** Parses a `remind` after value: "never", or "<n>m" / "<n>h" → ms. */
export function parseRemindAfter(after: string): { kind: "never" } | { kind: "in"; ms: number } | null {
	const value = after.trim().toLowerCase();
	if (value === "never") return { kind: "never" };
	const match = /^(\d+)(m|h)$/.exec(value);
	if (!match) return null;
	const amount = Number(match[1]);
	return { kind: "in", ms: amount * (match[2] === "h" ? 3_600_000 : 60_000) };
}

import { type TypeBoxAgentTool, wrapToolDefinition } from "./tool-definition-wrapper.ts";

const jobSchema = Type.Object({
	action: Type.Union(
		[
			Type.Literal("output"),
			Type.Literal("write"),
			Type.Literal("stop"),
			Type.Literal("list"),
			Type.Literal("remind"),
		],
		{
			description: "What to do with a background job",
		},
	),
	job_id: Type.Optional(
		Type.String({ description: "The background job (from the run-command tool's result or a notice)" }),
	),
	text: Type.Optional(Type.String({ description: "Text to type into the job (write)" })),
	secret_name: Type.Optional(
		Type.String({
			description:
				"Name of a saved password or key to type instead of text (write); it is never shown in the result",
		}),
	),
	enter: Type.Optional(Type.Boolean({ description: "Append Enter after text (default true)" })),
	max_lines: Type.Optional(Type.Number({ description: "output: how many of the newest lines to show (default 100)" })),
	after: Type.Optional(Type.String({ description: "When to be reminded: a time like 45m or 3h, or never" })),
});

export const jobToolSystemPromptContribution = {
	snippet: "Work with background jobs: show output, type into them, stop them",
	guidelines: [],
} as const;

export type JobToolInput = Static<typeof jobSchema>;

export interface JobToolDetails {
	jobId?: string;
	action?: string;
}

export interface JobToolOptions {
	/** Grace period for `stop` before the job is force-stopped. Default 5000 ms. */
	stopGraceMs?: number;
}

export function createJobToolDefinition(
	cwd: string,
	options?: JobToolOptions,
): ToolDefinition<typeof jobSchema, JobToolDetails | undefined> {
	const stopGraceMs = options?.stopGraceMs ?? 5000;
	return {
		name: "job",
		label: "Job",
		description:
			'Work with a background job started by the run-command tool. `output` shows a job\'s recent output, `write` types into it (for answering questions and prompts), `stop` ends it politely, `list` shows the jobs that are still running. You are told on your own when a job finishes, fails, or waits for input — use this tool when you need to check, answer, or stop one, not to poll. remind: Set when to be reminded about a quiet job: `after` (for example "45m", "3h"), or "never" for a job meant to run quietly for a long time.',
		promptSnippet: jobToolSystemPromptContribution.snippet,
		promptGuidelines: jobToolSystemPromptContribution.guidelines.length
			? [...jobToolSystemPromptContribution.guidelines]
			: undefined,
		parameters: jobSchema,
		async execute(
			_toolCallId,
			{ action, job_id, text, secret_name, enter, max_lines, after }: JobToolInput,
			signal?: AbortSignal,
			_onUpdate?,
			_ctx?: ExtensionContext,
		) {
			void cwd;
			const registry = getJobRegistry();
			if (!registry.isConfigured) {
				throw new Error("Background jobs are not available right now (the terminal helper is not configured).");
			}
			if (signal?.aborted) throw new Error("Operation aborted");

			if (action === "list") {
				const running = registry.listJobs().filter((j) => !j.exit && j.backgrounded);
				if (running.length === 0) {
					return { content: [{ type: "text", text: "No background jobs are running." }], details: { action } };
				}
				const now = Date.now();
				const lines = running.map((j) => {
					const ports = j.listeningPorts?.length ? ` — listening on port ${j.listeningPorts.join(", ")}` : "";
					const last = j.newestLine ? ` — last output: "${j.newestLine.slice(0, 80)}"` : "";
					return `- ${j.jobId} — ${commandPreview(j.command)} — running ${formatDuration(now - j.startedAt)}${ports}${last}`;
				});
				return {
					content: [{ type: "text", text: `Running background jobs:\n${lines.join("\n")}` }],
					details: { action },
				};
			}

			if (!job_id) throw new Error(`job_id is required for the ${action} action. Use list to see the running jobs.`);
			const record = registry.getJob(job_id);
			if (!record) throw new Error(`Unknown background job ${job_id}. Use list to see the running jobs.`);
			const preview = commandPreview(record.command);

			if (action === "output") {
				const tail = await registry.snapshotText(job_id, Math.max(1, Math.floor(max_lines ?? 100)));
				const head = record.exit
					? `Job ${job_id} (${preview}) — finished${record.exit.signal !== undefined ? ` (killed by ${record.exit.signal})` : record.exit.code !== undefined ? ` (exit code ${record.exit.code})` : ""}, ran ${formatDuration(record.exit.durationMs ?? Date.now() - record.startedAt)}.`
					: `Job ${job_id} (${preview}) — still running, started ${formatDuration(Date.now() - record.startedAt)} ago.`;
				return {
					content: [{ type: "text", text: `${head}\n${tail.trim() ? tail : "(no output)"}` }],
					details: { jobId: job_id, action },
				};
			}

			if (action === "remind") {
				if (record.exit) {
					throw new Error(
						`Job ${job_id} has already finished${record.exit.signal !== undefined ? ` (killed by ${record.exit.signal})` : ` (exit code ${record.exit.code ?? "?"})`}. There is nothing to remind about.`,
					);
				}
				if (after === undefined) {
					throw new Error("after is required for the remind action. Use a time like 45m or 3h, or never.");
				}
				const parsed = parseRemindAfter(after);
				if (!parsed) {
					throw new Error(`Invalid after "${after}": use a time like 45m or 3h, or never.`);
				}
				registry.setReminder(job_id, parsed);
				return {
					content: [
						{
							type: "text",
							text:
								parsed.kind === "never"
									? `You will not be reminded about job ${job_id} while it is quiet.`
									: `You will be reminded about job ${job_id} in ${formatDuration(parsed.ms)}.`,
						},
					],
					details: { jobId: job_id, action },
				};
			}

			if (action === "write") {
				if (text === undefined && secret_name === undefined) {
					throw new Error("text (or secret_name) is required for the write action.");
				}
				if (record.exit) {
					throw new Error(
						`Job ${job_id} has already finished${record.exit.signal !== undefined ? ` (killed by ${record.exit.signal})` : ` (exit code ${record.exit.code ?? "?"})`}. There is nothing to write to.`,
					);
				}
				const withEnter = enter !== false;
				if (secret_name !== undefined) {
					const value = await registry.requestSecretFill(secret_name, signal);
					if (value === null) throw new Error(unknownJobSecretLine(secret_name));
					await registry.writeSecret(job_id, value, withEnter);
					return {
						content: [
							{
								type: "text",
								text: `Wrote the saved password or key "${secret_name}" to job ${job_id}${withEnter ? " + Enter" : ""}.`,
							},
						],
						details: { jobId: job_id, action },
					};
				}
				await registry.writeJob(job_id, `${text ?? ""}${withEnter ? "\n" : ""}`);
				return {
					content: [
						{
							type: "text",
							text: `Wrote to job ${job_id}: ${JSON.stringify(text)}${withEnter ? " + Enter" : ""}.`,
						},
					],
					details: { jobId: job_id, action },
				};
			}

			// stop
			if (record.exit) {
				const how =
					record.exit.signal !== undefined
						? `killed by ${record.exit.signal}`
						: `exit code ${record.exit.code ?? "?"}`;
				return {
					content: [
						{
							type: "text",
							text: `Job ${job_id} has already finished (${how}). Its output is kept with this chat; there is nothing to stop.`,
						},
					],
					details: { jobId: job_id, action },
				};
			}
			const stopStarted = Date.now();
			await registry.stopJob(job_id, "model", stopGraceMs);
			// Poll for the exit; ending before the grace expires means the
			// polite request worked (the helper forces at grace expiry).
			while (!record.exit && Date.now() - stopStarted < stopGraceMs + 3000) {
				if (signal?.aborted) throw new Error("Operation aborted");
				await new Promise((r) => setTimeout(r, 100));
			}
			if (!record.exit) {
				return {
					content: [{ type: "text", text: `Job ${job_id} has not stopped yet; it is still ending.` }],
					details: { jobId: job_id, action },
				};
			}
			const polite = Date.now() - stopStarted < stopGraceMs;
			return {
				content: [
					{
						type: "text",
						text: polite
							? `Job ${job_id} stopped (it ended on the polite request).`
							: `Job ${job_id} would not stop politely and was force-stopped.`,
					},
				],
				details: { jobId: job_id, action },
			};
		},
	};
}

export function createJobTool(cwd: string, options?: JobToolOptions): TypeBoxAgentTool<typeof jobSchema> {
	return wrapToolDefinition(createJobToolDefinition(cwd, options));
}
