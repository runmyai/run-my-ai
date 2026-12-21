/**
 * The harness-to-app text extraction channel for PDF/Word files: the
 * read tool and a command's ripgrep preprocessor (via the terminal
 * helper's extract asks, answered by the job registry from the bytes
 * the subcommand read) ask the connected app to convert a
 * file's BYTES (the app owns the converters), and get its text back.
 * rpc-mode registers the handler that emits `extract_text_request`
 * and waits for the app's `extract_text_response`; with no handler
 * (standalone Pi) or no capable app, requests fail at once and the
 * callers fall back.
 */

export interface ExtractTextResult {
	text?: string;
	error?: string;
}

/** One file's bytes to convert, by extension ("pdf" | "docx"). */
export type ExtractTextHandler = (data: Uint8Array, ext: string, signal: AbortSignal) => Promise<ExtractTextResult>;

/** The app extractor's file-size limit, mirrored here (50 MB): larger input is never sent. */
export const MAX_EXTRACT_BYTES = 50 * 1024 * 1024;

let handler: ExtractTextHandler | undefined;

const neverAbortSignal: AbortSignal = new AbortController().signal;

export function setExtractTextHandler(fn: ExtractTextHandler | undefined): void {
	handler = fn;
}

export function hasExtractTextHandler(): boolean {
	return handler !== undefined;
}

/** Ask the app to convert [data] (a PDF or .docx file's bytes); an error result when nobody can answer. */
export async function requestExtractedText(
	data: Uint8Array,
	ext: string,
	signal?: AbortSignal,
): Promise<ExtractTextResult> {
	if (!handler) return { error: "no app connected to extract text" };
	try {
		return await handler(data, ext, signal ?? neverAbortSignal);
	} catch (error) {
		return { error: error instanceof Error ? error.message : String(error) };
	}
}

/** Whether [path] is a PDF or Word (.docx) file the extract channel converts. */
export function isExtractablePath(path: string): boolean {
	const lower = path.toLowerCase();
	return lower.endsWith(".pdf") || lower.endsWith(".docx");
}

/** Whether [ext] is a PDF or Word (.docx) extension the extract channel converts. */
export function isExtractableExt(ext: string): boolean {
	const lower = ext.toLowerCase();
	return lower === "pdf" || lower === "docx";
}
