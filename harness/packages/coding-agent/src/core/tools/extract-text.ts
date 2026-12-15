/**
 * The harness-to-app text extraction channel for PDF/Word files: the
 * read and grep tools ask the connected app to convert a file (the app
 * owns the converters), and get its text back. rpc-mode registers the
 * handler that emits `extract_text_request` and waits for the app's
 * `extract_text_response`; with no handler (standalone Pi) or no
 * capable app, requests fail at once and the tools fall back.
 */

export interface ExtractTextResult {
	text?: string;
	error?: string;
}

export type ExtractTextHandler = (path: string, signal: AbortSignal) => Promise<ExtractTextResult>;

let handler: ExtractTextHandler | undefined;

const neverAbortSignal: AbortSignal = new AbortController().signal;

export function setExtractTextHandler(fn: ExtractTextHandler | undefined): void {
	handler = fn;
}

export function hasExtractTextHandler(): boolean {
	return handler !== undefined;
}

/** Ask the app for [path]'s extracted text; an error result when nobody can answer. */
export async function requestExtractedText(path: string, signal?: AbortSignal): Promise<ExtractTextResult> {
	if (!handler) return { error: "no app connected to extract text" };
	try {
		return await handler(path, signal ?? neverAbortSignal);
	} catch (error) {
		return { error: error instanceof Error ? error.message : String(error) };
	}
}

/** Whether [path] is a PDF or Word (.docx) file the read/grep tools extract. */
export function isExtractablePath(path: string): boolean {
	const lower = path.toLowerCase();
	return lower.endsWith(".pdf") || lower.endsWith(".docx");
}
