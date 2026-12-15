// The `open` tool: opens a file, a folder or a local address for the user, outside the
// workspace, in their own app or browser. Anything that could run (programs, scripts,
// installers) opens its folder instead. The result lines are the approved harness texts
// (section 4), word for word. The Dart side keeps the same could-run list for link taps
// (lib/system/open_target.dart) — one rule, written once per language.

import { closeSync, openSync, readSync, statSync } from "node:fs";
import { dirname, extname, isAbsolute, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { Type } from "typebox";
import type { ExtensionContext, ToolDefinition } from "../../core/extensions/types.ts";
import { openBrowser } from "../../utils/open-browser.ts";

/** Extensions whose files could run something when opened (checked case-insensitively). */
const PROGRAM_EXTENSIONS = new Set([".desktop", ".exe", ".bat", ".cmd", ".ps1", ".msi", ".app", ".sh", ".appimage"]);

/** Whether the existing file [path] could run something when opened: a program extension, any executable bit, or a shebang. */
export function couldRunFile(path: string): boolean {
	let mode: number;
	try {
		mode = statSync(path).mode;
	} catch {
		return false;
	}
	if (PROGRAM_EXTENSIONS.has(extname(path).toLowerCase())) return true;
	if ((mode & 0o111) !== 0) return true;
	let fd: number;
	try {
		fd = openSync(path, "r");
	} catch {
		return false;
	}
	try {
		const buf = Buffer.alloc(2);
		readSync(fd, buf, 0, 2, 0);
		return buf.toString("utf8") === "#!";
	} catch {
		return false;
	} finally {
		closeSync(fd);
	}
}

export type OpenVerdict =
	| { kind: "missing"; target: string }
	| { kind: "website" }
	| { kind: "open"; spawn: string; shown: string; program: boolean };

const LOCAL_HOSTS = new Set(["localhost", "127.0.0.1", "::1"]);

/**
 * What opening [target] (resolved against [cwd] when relative) should do: open it (a file or
 * folder's path, or a local address), open a program file's folder, refuse a website (nothing
 * is opened), or report it missing.
 */
export function classifyOpenTarget(target: string, cwd: string): OpenVerdict {
	const trimmed = target.trim();
	if (!trimmed) return { kind: "missing", target };
	// A Windows drive path is a path however it looks to a URL parser.
	if (!/^[a-zA-Z]:[\\/]/.test(trimmed)) {
		let url: URL | null = null;
		try {
			url = new URL(trimmed);
		} catch {
			url = null;
		}
		if (url && (url.protocol === "http:" || url.protocol === "https:")) {
			const host = url.hostname.replace(/^\[|\]$/g, "");
			return LOCAL_HOSTS.has(host)
				? { kind: "open", spawn: trimmed, shown: trimmed, program: false }
				: { kind: "website" };
		}
		if (url && url.protocol === "file:") {
			try {
				return classifyPath(fileURLToPath(url), cwd, trimmed);
			} catch {
				return { kind: "missing", target: trimmed };
			}
		}
		if (url && trimmed.includes("://")) return { kind: "website" };
	}
	return classifyPath(trimmed, cwd, trimmed);
}

function classifyPath(path: string, cwd: string, shown: string): OpenVerdict {
	const resolved = isAbsolute(path) ? resolve(path) : resolve(cwd, path);
	let isDir: boolean;
	try {
		isDir = statSync(resolved).isDirectory();
	} catch {
		return { kind: "missing", target: shown };
	}
	if (isDir) return { kind: "open", spawn: resolved, shown: resolved, program: false };
	if (couldRunFile(resolved)) return { kind: "open", spawn: dirname(resolved), shown: resolved, program: true };
	return { kind: "open", spawn: resolved, shown: resolved, program: false };
}

const openSchema = Type.Object({
	path: Type.String({ description: "The file, folder or local address to open for the user" }),
});

/** The approved tool description (harness texts, section 4), word for word. */
export const OPEN_TOOL_DESCRIPTION =
	"Open a file, a folder or a local web address on the user's computer, in the app they normally use for it. Use it when the user should see something you made or found. It returns at once.";

export interface OpenToolOptions {
	/** How opening happens (tests record instead of spawning); default the platform opener. */
	openTarget?: (target: string) => void;
}

export function createOpenToolDefinition(
	options: OpenToolOptions = {},
): ToolDefinition<typeof openSchema, { target: string } | undefined> {
	const openTarget = options.openTarget ?? openBrowser;
	return {
		name: "open",
		label: "open",
		description: OPEN_TOOL_DESCRIPTION,
		parameters: openSchema,
		async execute(_toolCallId, params, signal, _onUpdate, ctx: ExtensionContext) {
			if (signal?.aborted) throw new Error("Operation aborted");
			const verdict = classifyOpenTarget(params.path, ctx.cwd);
			const text =
				verdict.kind === "missing"
					? `${verdict.target} doesn't exist.`
					: verdict.kind === "website"
						? "Only files, folders and local addresses (localhost) can be opened."
						: verdict.program
							? `${verdict.shown} is a program, so its folder was opened instead.`
							: `Opened ${verdict.shown}.`;
			if (verdict.kind === "open") openTarget(verdict.spawn);
			return { content: [{ type: "text" as const, text }], details: { target: params.path } };
		},
	};
}
