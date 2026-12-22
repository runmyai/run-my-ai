import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { type ExtractTextResult, setExtractTextHandler } from "../src/core/tools/extract-text.ts";
import { createGrepTool } from "../src/core/tools/grep.ts";
import { createReadTool } from "../src/core/tools/read.ts";

describe("PDF/Word in the read tool; grep stays text-only", { timeout: 60000 }, () => {
	let dir: string;
	let handler: ReturnType<
		typeof vi.fn<(data: Uint8Array, ext: string, signal: AbortSignal) => Promise<ExtractTextResult>>
	>;

	beforeEach(() => {
		dir = mkdtempSync(join(tmpdir(), "pi-extract-tools-"));
		handler = vi.fn(async (data: Uint8Array, ext: string) => {
			if (new TextDecoder().decode(data).includes("bad")) return { error: "cannot convert" };
			if (ext === "docx") return { text: "first line\nsecond needle line\nthird a.b literal axb\n" };
			const lines = Array.from({ length: 20000 }, (_, i) => `line ${i + 1} padding padding`);
			return { text: lines.join("\n") };
		});
		setExtractTextHandler(handler);
	});
	afterEach(() => {
		setExtractTextHandler(undefined);
		rmSync(dir, { recursive: true, force: true });
	});

	it("reads a PDF's extracted text with offset/limit past the attachment cut", async () => {
		writeFileSync(join(dir, "doc.pdf"), "%PDF-fake");
		const tool = createReadTool(dir);
		const page = await tool.execute("c1", { path: "doc.pdf", offset: 15001, limit: 3 });
		const text = (page.content[0] as { text: string }).text;
		expect(text).toContain("line 15001 padding");
		expect(text).toContain("line 15003 padding");
		expect(text).not.toContain("line 1 padding");
		expect(handler).toHaveBeenCalledTimes(1);
		expect(Buffer.from(handler.mock.calls[0]![0]).toString()).toBe("%PDF-fake");
		expect(handler.mock.calls[0]![1]).toBe("pdf");

		const head = await tool.execute("c2", { path: "doc.pdf", limit: 2 });
		expect((head.content[0] as { text: string }).text).toContain("line 1 padding");
	});

	it("reads a Word file's extracted text and describes the support", async () => {
		writeFileSync(join(dir, "doc.docx"), "fake-docx");
		const tool = createReadTool(dir);
		expect(tool.description).toContain(
			"PDF and Word (.docx) files are read as text; pictures inside them are not included.",
		);
		const result = await tool.execute("c1", { path: "doc.docx" });
		expect((result.content[0] as { text: string }).text).toContain("second needle line");
	});

	it("returns the settled fallback line when extraction fails or no app is connected", async () => {
		writeFileSync(join(dir, "bad.pdf"), "bad-pdf-bytes");
		const tool = createReadTool(dir);
		const failed = await tool.execute("c1", { path: "bad.pdf" });
		expect((failed.content[0] as { text: string }).text).toBe(
			"bad.pdf could not be turned into text here. Read it with a command instead (for example pdftotext or pandoc), or ask the user to attach it.",
		);

		setExtractTextHandler(undefined);
		writeFileSync(join(dir, "doc.pdf"), "%PDF-fake");
		const noApp = await tool.execute("c2", { path: "doc.pdf" });
		expect((noApp.content[0] as { text: string }).text).toContain("could not be turned into text here");
	});

	it("an aborted read during a pending extraction ends at once", async () => {
		writeFileSync(join(dir, "doc.pdf"), "%PDF-fake");
		setExtractTextHandler(
			(_data: Uint8Array, _ext: string, signal: AbortSignal) =>
				new Promise<ExtractTextResult>((resolve) => {
					signal.addEventListener("abort", () => resolve({ error: "aborted" }), { once: true });
				}),
		);
		const tool = createReadTool(dir);
		const controller = new AbortController();
		const pending = tool.execute("c1", { path: "doc.pdf" }, controller.signal);
		setTimeout(() => controller.abort(), 20);
		await expect(pending).rejects.toThrow(/aborted/i);
	});

	it("grep stays text-only: documents are not searched or converted by the grep tool", async () => {
		writeFileSync(join(dir, "a.txt"), "needle in text\n");
		writeFileSync(join(dir, "b.docx"), "fake-docx");
		writeFileSync(join(dir, "c.pdf"), "%PDF-fake");
		const tool = createGrepTool(dir);
		const result = await tool.execute("g1", { pattern: "needle" });
		const text = (result.content[0] as { text: string }).text;
		expect(text).toContain("a.txt:1: needle in text");
		expect(text).not.toContain("b.docx");
		expect(text).not.toContain("c.pdf");
		// The grep tool never asks for extraction: PDF/Word search lives in the
		// run command's ripgrep preprocessor (see the helper extract channel).
		expect(handler).not.toHaveBeenCalled();
	});

	it("grep finds nothing in a documents-only folder and says so plainly", async () => {
		writeFileSync(join(dir, "b.docx"), "fake-docx");
		const tool = createGrepTool(dir);
		const result = await tool.execute("g1", { pattern: "needle" });
		const text = (result.content[0] as { text: string }).text;
		expect(text).toBe("No matches found");
		expect(handler).not.toHaveBeenCalled();
	});
});
