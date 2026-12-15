import { stat as fsStat, mkdtemp, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { createInterface } from "node:readline";
import { spawn } from "child_process";
import path from "path";
import { type Static, Type } from "typebox";
import { ensureTool } from "../../utils/tools-manager.ts";
import type { ExtensionContext, ToolDefinition } from "../extensions/types.ts";
import { hasExtractTextHandler, isExtractablePath, requestExtractedText } from "./extract-text.ts";
import { resolveToCwd } from "./path-utils.ts";
import { grepRenderers } from "./renderers/grep.ts";
import { type TypeBoxAgentTool, wrapToolDefinition } from "./tool-definition-wrapper.ts";
import {
	DEFAULT_MAX_BYTES,
	formatSize,
	GREP_MAX_LINE_LENGTH,
	type TruncationResult,
	truncateHead,
	truncateLine,
} from "./truncate.ts";

const grepSchema = Type.Object({
	pattern: Type.String({ description: "Search pattern (regex or literal string)" }),
	path: Type.Optional(Type.String({ description: "Directory or file to search (default: current directory)" })),
	glob: Type.Optional(
		Type.String({
			description:
				"Filter files by glob pattern relative to path, e.g. 'src/**/*.ts'. Without '/', e.g. '*.ts', it matches file names at any depth",
		}),
	),
	ignoreCase: Type.Optional(Type.Boolean({ description: "Case-insensitive search (default: false)" })),
	literal: Type.Optional(
		Type.Boolean({ description: "Treat pattern as literal string instead of regex (default: false)" }),
	),
	context: Type.Optional(
		Type.Number({ description: "Number of lines to show before and after each match (default: 0)" }),
	),
	limit: Type.Optional(Type.Number({ description: "Maximum number of matches to return (default: 100)" })),
});

export const grepToolSystemPromptContribution = {
	snippet: "Search file contents for patterns (respects .gitignore)",
	guidelines: [],
} as const;

export type GrepToolInput = Static<typeof grepSchema>;
const DEFAULT_LIMIT = 100;

export interface GrepToolDetails {
	truncation?: TruncationResult;
	matchLimitReached?: number;
	linesTruncated?: boolean;
}

/**
 * Pluggable operations for the grep tool.
 * The search itself always runs the local ripgrep; to search a remote system, override the tool's execute().
 */
export interface GrepOperations {
	/** Check if path is a directory. Throws if path does not exist. */
	isDirectory: (absolutePath: string) => Promise<boolean> | boolean;
	/**
	 * @deprecated Ignored. Context lines come directly from ripgrep. Override the tool's execute() for remote search.
	 */
	readFile?: (absolutePath: string) => Promise<string> | string;
}

const defaultGrepOperations: GrepOperations = {
	isDirectory: async (p) => (await fsStat(p)).isDirectory(),
};

/** Decode a ripgrep JSON text field (path or line). Non-UTF-8 data arrives base64-encoded in `bytes`. */
function decodeRgText(data: { text?: string; bytes?: string } | undefined): string {
	if (typeof data?.text === "string") return data.text;
	if (typeof data?.bytes === "string") return Buffer.from(data.bytes, "base64").toString("utf-8");
	return "";
}

export interface GrepToolOptions {
	/** Custom operations for grep. Default: local filesystem plus ripgrep */
	operations?: GrepOperations;
}

export function createGrepToolDefinition(
	cwd: string,
	options?: GrepToolOptions,
): ToolDefinition<typeof grepSchema, GrepToolDetails | undefined> {
	const customOps = options?.operations;
	// Session cache of extracted document texts, by path + mtime + size, bounded by total
	// characters (32 MB): the oldest entry goes first; the app's disk cache makes refills cheap.
	const EXTRACT_CACHE_MAX_CHARS = 32 * 1024 * 1024;
	const extractCache = new Map<string, string | undefined>();
	let extractCacheChars = 0;
	const extractCacheGet = (key: string): string | undefined => {
		const value = extractCache.get(key);
		if (value !== undefined) {
			// Refresh recency: reinserting moves the entry to the newest end.
			extractCache.delete(key);
			extractCache.set(key, value);
		}
		return value;
	};
	const extractCacheSet = (key: string, text: string | undefined): void => {
		const previous = extractCache.get(key);
		if (previous !== undefined) extractCacheChars -= previous.length;
		extractCache.set(key, text);
		if (text !== undefined) extractCacheChars += text.length;
	};
	/** Evict oldest entries until the cache is back under its character bound (after a conversion batch). */
	const pruneExtractCache = (): void => {
		while (extractCacheChars > EXTRACT_CACHE_MAX_CHARS && extractCache.size > 0) {
			const oldestKey = extractCache.keys().next().value as string;
			const oldest = extractCache.get(oldestKey);
			extractCache.delete(oldestKey);
			if (oldest !== undefined) extractCacheChars -= oldest.length;
		}
	};
	return {
		name: "grep",
		label: "grep",
		description: `Search file contents for a pattern. Returns matching lines with file paths and line numbers. Respects .gitignore. Output is truncated to ${DEFAULT_LIMIT} matches or ${DEFAULT_MAX_BYTES / 1024}KB (whichever is hit first). Long lines are truncated to ${GREP_MAX_LINE_LENGTH} chars.`,
		promptSnippet: grepToolSystemPromptContribution.snippet,
		parameters: grepSchema,
		async execute(
			_toolCallId,
			{
				pattern,
				path: searchDir,
				glob,
				ignoreCase,
				literal,
				context,
				limit,
			}: {
				pattern: string;
				path?: string;
				glob?: string;
				ignoreCase?: boolean;
				literal?: boolean;
				context?: number;
				limit?: number;
			},
			signal?: AbortSignal,
			_onUpdate?,
			ctx?: ExtensionContext,
		) {
			return new Promise((resolve, reject) => {
				if (signal?.aborted) {
					reject(new Error("Operation aborted"));
					return;
				}
				let settled = false;
				const settle = (fn: () => void) => {
					if (!settled) {
						settled = true;
						fn();
					}
				};

				(async () => {
					try {
						const rgPath = await ensureTool("rg");
						if (!rgPath) {
							settle(() =>
								reject(new Error("ripgrep (rg) is not available. Install ripgrep and ensure `rg` is on PATH.")),
							);
							return;
						}

						const searchPath = resolveToCwd(searchDir || ".", ctx?.cwd || cwd);
						const ops = customOps ?? defaultGrepOperations;
						let isDirectory: boolean;
						try {
							isDirectory = await ops.isDirectory(searchPath);
						} catch {
							settle(() => reject(new Error(`Path not found: ${searchPath}`)));
							return;
						}

						// Clamp so String() never yields exponent notation, which rg rejects.
						const contextValue =
							context && context > 0 ? Math.min(Math.floor(context), Number.MAX_SAFE_INTEGER) : 0;
						const effectiveLimit = Math.max(1, Math.floor(limit ?? DEFAULT_LIMIT));
						const formatPath = (filePath: string): string => {
							if (isDirectory) {
								const relative = path.relative(searchPath, path.resolve(searchPath, filePath));
								if (relative && !relative.startsWith("..")) {
									return relative.replace(/\\/g, "/");
								}
							}
							return path.basename(filePath);
						};

						// --no-config: the tool contract (literal, glob, limit, ...) must not depend on
						// ambient user config like RIPGREP_CONFIG_PATH. Users can customize via bash or extensions.
						const args: string[] = ["--no-config", "--json", "--line-number", "--color=never", "--hidden"];
						if (ignoreCase) args.push("--ignore-case");
						if (literal) args.push("--fixed-strings");
						// rg never matches a leading "./" ("./src/*.ts" finds nothing), so drop it; "!" negates.
						const globPattern = glob ? glob.replace(/^(!?)(?:\.\/)+/, "$1") : undefined;
						if (globPattern) args.push("--glob", globPattern);
						// rg emits the surrounding lines as `context` events, so no matched file is ever read here (#9276).
						if (contextValue > 0) args.push("--context", String(contextValue));
						// rg roots --glob at its own cwd, so a directory search runs inside searchPath (#11807).
						// It searches "." because rg canonicalizes its cwd: with an absolute path, a symlinked
						// searchPath (macOS /tmp) would no longer lie under the glob root.
						args.push("--", pattern, isDirectory ? "." : searchPath);

						// Shared across the text run and the extracted-documents run below.
						let matchCount = 0;
						let matchLimitReached = false;
						let linesTruncated = false;
						let aborted = false;
						const outputLines: string[] = [];
						let outputBytes = 0;
						let outputLineCount = 0;
						let capLine: string | undefined;

						const runRipgrep = (
							runArgs: string[],
							spawnCwd: string | undefined,
							mapPath: (filePath: string) => string,
						): Promise<void> =>
							new Promise<void>((resolveRun, rejectRun) => {
								const child = spawn(rgPath, runArgs, {
									cwd: spawnCwd,
									stdio: ["ignore", "pipe", "pipe"],
								});
								const rl = createInterface({ input: child.stdout });
								let stderr = "";
								let killedDueToLimit = false;
								let lastFile: string | undefined;
								// Set at the last allowed match. rg still sends that match's trailing context, kept up to
								// trailingContextEnd, and the limit notice waits for proof of one more match.
								let limitHit = false;
								let trailingContextEnd = 0;
								let done = false;
								const cleanup = () => {
									rl.close();
									signal?.removeEventListener("abort", onAbort);
								};
								const stopChild = (dueToLimit = false) => {
									if (!child.killed) {
										killedDueToLimit = dueToLimit;
										child.kill();
									}
								};
								const onAbort = () => {
									aborted = true;
									stopChild();
								};
								signal?.addEventListener("abort", onAbort, { once: true });
								child.stderr?.on("data", (chunk) => {
									stderr += chunk.toString();
								});
								const finish = () => {
									done = true;
									stopChild(true);
								};
								const pushLine = (filePath: string, lineNumber: number, lineText: string, isMatch: boolean) => {
									lastFile = filePath;
									const relativePath = formatPath(filePath);
									// Strip only the line terminator: a lone CR inside a line is content, as in the read tool.
									const sanitized = lineText.replace(/\r?\n?$/, "");
									// Truncate long lines so grep output stays compact.
									const { text: truncatedText, wasTruncated } = truncateLine(sanitized);
									if (wasTruncated) linesTruncated = true;
									const line = isMatch
										? `${relativePath}:${lineNumber}: ${truncatedText}`
										: `${relativePath}-${lineNumber}- ${truncatedText}`;
									// Byte truncation below drops everything past the cap, so keep counting but stop storing (#9276).
									// outputBytes counts a newline after every line; the joined output has one fewer.
									if (outputBytes - 1 <= DEFAULT_MAX_BYTES) outputLines.push(line);
									outputBytes += Buffer.byteLength(line, "utf-8") + 1;
									outputLineCount++;
								};
								rl.on("line", (line) => {
									if (done || !line.trim()) return;
									let event: any;
									try {
										event = JSON.parse(line);
									} catch {
										return;
									}
									const isMatch = event.type === "match";
									if (!isMatch && event.type !== "context") return;
									const filePath = mapPath(decodeRgText(event.data?.path));
									const lineNumber = event.data?.line_number;
									if (!filePath || typeof lineNumber !== "number") return;
									const lineText = decodeRgText(event.data?.lines);
									if (!limitHit) {
										pushLine(filePath, lineNumber, lineText, isMatch);
										if (!isMatch) return;
										matchCount++;
										if (matchCount >= effectiveLimit) {
											limitHit = true;
											trailingContextEnd = lineNumber + contextValue;
										}
										return;
									}
									const inWindow = filePath === lastFile && lineNumber <= trailingContextEnd;
									// A match inside the last match's trailing context is shown as context.
									if (inWindow) pushLine(filePath, lineNumber, lineText, false);
									// Only another match proves that the limit cut results off.
									if (isMatch) matchLimitReached = true;
									if (matchLimitReached && !(inWindow && lineNumber < trailingContextEnd)) finish();
								});
								child.on("error", (error) => {
									cleanup();
									rejectRun(new Error(`Failed to run ripgrep: ${error.message}`));
								});
								child.on("close", (code) => {
									cleanup();
									if (aborted) {
										rejectRun(new Error("Operation aborted"));
									} else if (!killedDueToLimit && code !== 0 && code !== 1) {
										rejectRun(new Error(stderr.trim() || `ripgrep exited with code ${code}`));
									} else {
										resolveRun();
									}
								});
							});

						// PDF/Word documents in the search root: list them with the run's own
						// rules (rg --files with the same hidden/glob args), convert the
						// first 100 in path order, and rg over their texts in temp files so
						// the pattern semantics are exactly ripgrep's.
						const searchExtractedDocuments = async (): Promise<string | undefined> => {
							const listFiles = (filesArgs: string[]): Promise<string[]> =>
								new Promise<string[]>((resolveList, rejectList) => {
									const child = spawn(rgPath, filesArgs, {
										cwd: searchPath,
										stdio: ["ignore", "pipe", "pipe"],
									});
									let out = "";
									let err = "";
									child.stdout.on("data", (c) => {
										out += c.toString();
									});
									child.stderr?.on("data", (c) => {
										err += c.toString();
									});
									child.on("error", rejectList);
									child.on("close", (code) => {
										if (code === 0 || code === 1) resolveList(out.split("\n").filter(Boolean));
										else rejectList(new Error(err.trim() || `ripgrep exited with code ${code}`));
									});
								});
							let candidates: string[];
							if (!isDirectory) {
								candidates = isExtractablePath(searchPath) ? [searchPath] : [];
							} else {
								const filesArgs = ["--no-config", "--files", "--hidden"];
								if (globPattern) filesArgs.push("--glob", globPattern);
								filesArgs.push("--", ".");
								const listed = await listFiles(filesArgs);
								candidates = [
									...new Set(
										listed.map((l) => path.resolve(searchPath, l)).filter((p) => isExtractablePath(p)),
									),
								].sort();
							}
							if (candidates.length === 0) return undefined;
							const total = candidates.length;
							const cap =
								total > 100
									? `Searched inside the first 100 of ${total} PDF and Word files here. Search a smaller folder to cover the rest.`
									: undefined;
							const take = candidates.slice(0, 100);
							// Convert at most 4 documents at a time: the app runs each
							// conversion on its own (pdfium/isolate), and 100 at once would
							// spike memory on a small laptop.
							const texts: Array<string | undefined> = new Array(take.length);
							const convertOne = async (index: number): Promise<void> => {
								const abs = take[index];
								let key: string;
								try {
									const st = await fsStat(abs);
									if (!st.isFile()) return;
									key = `${abs}\0${st.mtimeMs}\0${st.size}`;
								} catch {
									return;
								}
								if (extractCache.has(key)) {
									texts[index] = extractCacheGet(key);
									return;
								}
								const res = await requestExtractedText(abs, signal);
								extractCacheSet(key, res.text);
								texts[index] = res.text;
							};
							let nextIndex = 0;
							const worker = async (): Promise<void> => {
								while (nextIndex < take.length) {
									const index = nextIndex++;
									await convertOne(index);
								}
							};
							await Promise.all(Array.from({ length: Math.min(4, take.length) }, () => worker()));
							pruneExtractCache();
							if (signal?.aborted) return cap;
							const tempFiles: string[] = [];
							const realByTemp = new Map<string, string>();
							let tempDir: string | undefined;
							try {
								tempDir = await mkdtemp(path.join(tmpdir(), "pi-grep-extract-"));
								for (let i = 0; i < take.length; i++) {
									const text = texts[i];
									if (text === undefined) continue;
									const tempPath = path.join(tempDir, `${i}.txt`);
									await writeFile(tempPath, text);
									tempFiles.push(tempPath);
									realByTemp.set(tempPath, take[i]);
								}
								if (tempFiles.length > 0) {
									const extractArgs = ["--no-config", "--json", "--line-number", "--color=never"];
									if (ignoreCase) extractArgs.push("--ignore-case");
									if (literal) extractArgs.push("--fixed-strings");
									if (contextValue > 0) extractArgs.push("--context", String(contextValue));
									extractArgs.push("--", pattern, ...tempFiles);
									await runRipgrep(extractArgs, undefined, (p) => realByTemp.get(p) ?? p);
								}
							} finally {
								if (tempDir) await rm(tempDir, { recursive: true, force: true }).catch(() => {});
							}
							return cap;
						};

						try {
							await runRipgrep(args, isDirectory ? searchPath : undefined, (p) => p);
							if (!customOps && !matchLimitReached && hasExtractTextHandler()) {
								capLine = await searchExtractedDocuments();
							}
							if (aborted || signal?.aborted) {
								settle(() => reject(new Error("Operation aborted")));
								return;
							}
							if (matchCount === 0) {
								settle(() =>
									resolve({
										content: [
											{
												type: "text",
												text: capLine ? `No matches found\n\n${capLine}` : "No matches found",
											},
										],
										details: undefined,
									}),
								);
								return;
							}
							const rawOutput = outputLines.join("\n");
							// Apply byte truncation. There is no line limit here because the match limit already capped rows.
							const truncation = truncateHead(rawOutput, { maxLines: Number.MAX_SAFE_INTEGER });
							truncation.totalLines = outputLineCount;
							truncation.totalBytes = outputBytes - 1;
							let output = truncation.content;
							const details: GrepToolDetails = {};
							// Build actionable notices for truncation and match limits.
							const notices: string[] = [];
							if (matchLimitReached) {
								notices.push(
									`${effectiveLimit} matches limit reached. Use limit=${effectiveLimit * 2} for more, or refine pattern`,
								);
								details.matchLimitReached = effectiveLimit;
							}
							if (truncation.truncated) {
								notices.push(`${formatSize(DEFAULT_MAX_BYTES)} limit reached`);
								details.truncation = truncation;
							}
							if (linesTruncated) {
								notices.push(
									`Some lines truncated to ${GREP_MAX_LINE_LENGTH} chars. Use read tool to see full lines`,
								);
								details.linesTruncated = true;
							}
							if (notices.length > 0) output += `\n\n[${notices.join(". ")}]`;
							if (capLine) output += `\n\n${capLine}`;
							settle(() =>
								resolve({
									content: [{ type: "text", text: output }],
									details: Object.keys(details).length > 0 ? details : undefined,
								}),
							);
						} catch (err) {
							settle(() => reject(err as Error));
						}
					} catch (err) {
						settle(() => reject(err as Error));
					}
				})();
			});
		},
		...grepRenderers,
	};
}

export function createGrepTool(cwd: string, options?: GrepToolOptions): TypeBoxAgentTool<typeof grepSchema> {
	return wrapToolDefinition(createGrepToolDefinition(cwd, options));
}
