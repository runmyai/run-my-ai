// The tool gate: Pi's own file tools (read/write/edit/grep/find/ls) run
// inside the harness process, outside the helper's box, so a model could
// otherwise write ~/.bashrc without anything asking. This extension judges
// each tool call's path the way the box judge would — project roots,
// private places, the deny list — and asks through the registry's one
// permission channel. Active in RPC mode only; elsewhere (interactive,
// Pi's own tests) the tools keep their stock behaviour.

import { appendFileSync, copyFileSync, mkdirSync, realpathSync, type Stats, statSync } from "node:fs";
import { homedir } from "node:os";
import { basename, dirname, join, resolve } from "node:path";
import { chatMetaFromEntries } from "../../core/chat-meta.ts";
import type { ExtensionAPI, ToolCallEvent } from "../../core/extensions/types.ts";
import { isToolCallEventType } from "../../core/extensions/types.ts";
import { getJobRegistry } from "../../core/jobs/registry.ts";
import {
	type ClassifiedToolPath,
	classifyToolPath,
	declineLineFor,
	isInsideRoots,
	projectRootsFor,
} from "../../core/jobs/safety-policy.ts";
import { resolveToCwd } from "../../core/tools/path-utils.ts";

interface ToolTarget {
	rawPath: string;
	isWrite: boolean;
	targetIsDirectory: boolean;
	label: string;
}

function targetOf(event: ToolCallEvent, cwd: string): ToolTarget | undefined {
	if (isToolCallEventType("read", event)) {
		return {
			rawPath: event.input.path,
			isWrite: false,
			targetIsDirectory: false,
			label: `read ${event.input.path}`,
		};
	}
	if (isToolCallEventType("write", event)) {
		return {
			rawPath: event.input.path,
			isWrite: true,
			targetIsDirectory: false,
			label: `write ${event.input.path}`,
		};
	}
	if (isToolCallEventType("edit", event)) {
		return {
			rawPath: event.input.path,
			isWrite: true,
			targetIsDirectory: false,
			label: `edit ${event.input.path}`,
		};
	}
	if (isToolCallEventType("grep", event)) {
		return {
			rawPath: event.input.path ?? cwd,
			isWrite: false,
			targetIsDirectory: true,
			label: `grep ${event.input.pattern} ${event.input.path ?? "."}`,
		};
	}
	if (isToolCallEventType("find", event)) {
		return {
			rawPath: event.input.path ?? cwd,
			isWrite: false,
			targetIsDirectory: true,
			label: `find ${event.input.pattern} ${event.input.path ?? "."}`,
		};
	}
	if (isToolCallEventType("ls", event)) {
		return {
			rawPath: event.input.path ?? cwd,
			isWrite: false,
			targetIsDirectory: true,
			label: `ls ${event.input.path ?? "."}`,
		};
	}
	return undefined;
}

/**
 * Canonicalise a path by its nearest existing ancestor: symlinks in the
 * existing prefix resolve, the not-yet-existing rest stays lexical (the
 * write tools create files, and their parent folders may be new).
 */
function canonicalPath(target: string): string {
	let current = resolve(target);
	const rest: string[] = [];
	for (;;) {
		try {
			const real = realpathSync(current);
			return rest.length ? resolve(real, ...rest.reverse()) : real;
		} catch {
			const parent = dirname(current);
			if (parent === current) return resolve(target);
			rest.push(basename(current));
			current = parent;
		}
	}
}

function sanitizeSegment(name: string): string {
	const cleaned = name
		.split("")
		.map((c) => (c.length === 1 && /[A-Za-z0-9._-]/.test(c) ? c : "_"))
		.join("");
	return cleaned.length ? cleaned : "file";
}

/**
 * Backup-before-write for outside writes, in the helper's own format
 * (design §8): a copy under `<chatDir>/backups/<toolCallId>/<seq>-<name>`
 * plus one manifest line, so one restore reads both writers' backups.
 * Files over 2 MB are recorded `too-large`, never copied.
 */
function backupBeforeToolWrite(input: { backupDir: string; canonical: string; toolCallId: string }): void {
	const { backupDir, canonical, toolCallId } = input;
	const seq = 1;
	const fields: Record<string, unknown> = {
		path: canonical,
		jobId: toolCallId,
		at: Date.now(),
		seq,
	};
	let stat: Stats;
	try {
		stat = statSync(canonical);
	} catch {
		fields.existed = false;
		fields.backup = null;
		fields.sizeBytes = 0;
		mkdirSync(backupDir, { recursive: true });
		appendFileSync(join(backupDir, "manifest.jsonl"), `${JSON.stringify(fields)}\n`, "utf8");
		return;
	}
	fields.existed = true;
	fields.mode = stat.mode & 0o7777;
	fields.sizeBytes = stat.size;
	if (!stat.isFile()) {
		fields.backup = null;
	} else if (stat.size > 2_000_000) {
		fields.backup = null;
		fields.skipped = "too-large";
	} else {
		const dirId = sanitizeSegment(toolCallId);
		const name = `${seq}-${sanitizeSegment(basename(canonical))}`;
		const dest = join(backupDir, dirId, name);
		try {
			mkdirSync(dirname(dest), { recursive: true });
			copyFileSync(canonical, dest);
			fields.backup = `${dirId}/${name}`;
		} catch {
			fields.backup = null;
			fields.skipped = "copy-failed";
		}
	}
	mkdirSync(backupDir, { recursive: true });
	appendFileSync(join(backupDir, "manifest.jsonl"), `${JSON.stringify(fields)}\n`, "utf8");
}

export default function safetyExtension(pi: ExtensionAPI): void {
	pi.on("tool_call", async (event, ctx) => {
		if (ctx.mode !== "rpc") return undefined;
		const target = targetOf(event, ctx.cwd);
		if (!target) return undefined;
		const registry = getJobRegistry();
		const sessionId = ctx.sessionManager.getSessionId();
		const classify = (canonical: string): ClassifiedToolPath =>
			classifyToolPath({
				canonical,
				homeDir: homedir(),
				isWrite: target.isWrite,
				targetIsDirectory: target.targetIsDirectory,
			});
		const canonical = canonicalPath(resolveToCwd(target.rawPath, ctx.cwd));
		const ask = classify(canonical);
		const decision = await registry.requestPermission({
			sessionId,
			kind: ask.kind,
			place: ask.place,
			path: ask.path,
			commandLabel: target.label,
		});
		if (decision === "deny") {
			return { block: true, reason: declineLineFor(ask) };
		}
		// Re-check right before the tool runs its write: a folder swapped
		// for a symlink between the ask and now (by a running background
		// job) must not redirect the write to the new target.
		const canonicalNow = canonicalPath(resolveToCwd(target.rawPath, ctx.cwd));
		if (canonicalNow !== canonical) {
			return { block: true, reason: declineLineFor(classify(canonicalNow)) };
		}
		if (target.isWrite) {
			const sessionFile = ctx.sessionManager.getSessionFile();
			if (sessionFile) {
				const meta = chatMetaFromEntries(ctx.sessionManager.getEntries());
				const roots = projectRootsFor({
					cwd: ctx.cwd,
					mainFolder: meta.mainFolder,
					extraFolders: meta.extraFolders,
					chatKind: meta.kind,
				});
				if (!isInsideRoots(canonicalNow, roots)) {
					backupBeforeToolWrite({
						backupDir: join(dirname(sessionFile), "backups"),
						canonical: canonicalNow,
						toolCallId: event.toolCallId,
					});
				}
			}
		}
		return undefined;
	});
}
