import { existsSync, mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { type ExtractTextResult, setExtractTextHandler } from "../src/core/tools/extract-text.ts";
import { createGrepTool } from "../src/core/tools/grep.ts";
import { createReadTool } from "../src/core/tools/read.ts";

describe("PDF/Word in the read and grep tools", { timeout: 60000 }, () => {
	let dir: string;
	let handler: ReturnType<typeof vi.fn<(path: string, signal: AbortSignal) => Promise<ExtractTextResult>>>;

	beforeEach(() => {
		dir = mkdtempSync(join(tmpdir(), "pi-extract-tools-"));
		handler = vi.fn(async (path: string) => {
			if (path.endsWith("bad.pdf")) return { error: "cannot convert" };
			if (path.endsWith(".docx")) return { text: "first line\nsecond needle line\nthird a.b literal axb\n" };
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
		expect(handler.mock.calls[0][0]).toBe(join(dir, "doc.pdf"));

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
		writeFileSync(join(dir, "bad.pdf"), "%PDF-fake");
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
			(_path: string, signal: AbortSignal) =>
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

	it("grep finds a word only inside a .docx and reports the real path and line", async () => {
		writeFileSync(join(dir, "a.txt"), "nothing here\n");
		writeFileSync(join(dir, "b.docx"), "fake-docx");
		const tool = createGrepTool(dir);
		const result = await tool.execute("g1", { pattern: "needle" });
		const text = (result.content[0] as { text: string }).text;
		expect(text).toContain("b.docx:2: second needle line");
		expect(handler.mock.calls.some(([p]) => p.endsWith("b.docx"))).toBe(true);
	});

	it("grep honours ignore-case and literal over extracted text", async () => {
		writeFileSync(join(dir, "b.docx"), "fake-docx");
		const tool = createGrepTool(dir);
		const ci = await tool.execute("g1", { pattern: "NEEDLE", ignoreCase: true });
		expect((ci.content[0] as { text: string }).text).toContain("b.docx:2:");
		const lit = await tool.execute("g2", { pattern: "a.b", literal: true });
		const litText = (lit.content[0] as { text: string }).text;
		expect(litText).toContain("b.docx:3: third a.b literal axb");
		const regexOnly = await tool.execute("g3", { pattern: "a\\.b" });
		expect((regexOnly.content[0] as { text: string }).text).toContain("b.docx:3:");
	});

	it("grep searches at most 100 PDF/Word files and says so with the settled line", async () => {
		for (let i = 0; i < 101; i++) writeFileSync(join(dir, `f${String(i).padStart(3, "0")}.pdf`), "fake");
		let calls = 0;
		setExtractTextHandler(async () => {
			calls++;
			return { text: "needle\n" };
		});
		const tool = createGrepTool(dir);
		const result = await tool.execute("g1", { pattern: "needle" });
		const text = (result.content[0] as { text: string }).text;
		expect(calls).toBe(100);
		expect(text).toContain(
			"Searched inside the first 100 of 101 PDF and Word files here. Search a smaller folder to cover the rest.",
		);
	});

	it("grep follows the run's rules: gitignored and globbed-out documents are not converted", async () => {
		mkdirSync(join(dir, ".git"), { recursive: true });
		writeFileSync(join(dir, ".gitignore"), "ignored.pdf\n");
		writeFileSync(join(dir, "ignored.pdf"), "fake");
		writeFileSync(join(dir, "kept.pdf"), "fake");
		writeFileSync(join(dir, "note.txt"), "needle in text\n");
		const tool = createGrepTool(dir);
		await tool.execute("g1", { pattern: "needle" });
		const converted = handler.mock.calls.map(([p]) => p);
		expect(converted.some((p) => p.endsWith("ignored.pdf"))).toBe(false);
		expect(converted.some((p) => p.endsWith("kept.pdf"))).toBe(true);

		handler.mockClear();
		await tool.execute("g2", { pattern: "needle", glob: "*.txt" });
		expect(handler.mock.calls).toHaveLength(0);
	});

	it("grep converts at most 4 documents at a time", async () => {
		for (let i = 0; i < 20; i++) writeFileSync(join(dir, `c${String(i).padStart(2, "0")}.pdf`), "fake");
		let outstanding = 0;
		let maxOutstanding = 0;
		setExtractTextHandler(async () => {
			outstanding++;
			maxOutstanding = Math.max(maxOutstanding, outstanding);
			await new Promise((r) => setTimeout(r, 25));
			outstanding--;
			return { text: "needle\n" };
		});
		const tool = createGrepTool(dir);
		const result = await tool.execute("g1", { pattern: "needle", limit: 1000 });
		const text = (result.content[0] as { text: string }).text;
		expect(maxOutstanding).toBeLessThanOrEqual(4);
		expect(maxOutstanding).toBeGreaterThan(1);
		expect(text).toContain("c00.pdf:1: needle");
		expect(text).toContain("c19.pdf:1: needle");
	});

	it("bounds the session extract cache by total characters, oldest out first", async () => {
		const big = "x".repeat(20_000_000);
		writeFileSync(join(dir, "a.pdf"), "fake");
		writeFileSync(join(dir, "b.pdf"), "fake");
		const calls = new Map<string, number>();
		setExtractTextHandler(async (path) => {
			calls.set(path, (calls.get(path) ?? 0) + 1);
			return { text: big };
		});
		const tool = createGrepTool(dir);
		await tool.execute("g1", { pattern: "needle" });
		expect(calls.get(join(dir, "a.pdf"))).toBe(1);
		expect(calls.get(join(dir, "b.pdf"))).toBe(1);
		// Two 20M texts exceed the 32M-char bound: the oldest (a.pdf) was evicted, so a
		// second search reconverts a.pdf from the app cache but not b.pdf.
		await tool.execute("g2", { pattern: "needle" });
		expect(calls.get(join(dir, "a.pdf"))).toBe(2);
		expect(calls.get(join(dir, "b.pdf"))).toBe(1);
	});

	it("grep without an extract handler does not search documents and does not crash", async () => {
		setExtractTextHandler(undefined);
		writeFileSync(join(dir, "b.docx"), "fake-docx");
		writeFileSync(join(dir, "a.txt"), "needle in text\n");
		const tool = createGrepTool(dir);
		const result = await tool.execute("g1", { pattern: "needle" });
		const text = (result.content[0] as { text: string }).text;
		expect(text).toContain("a.txt:1:");
		expect(text).not.toContain("b.docx");
		expect(existsSync(join(dir, "b.docx"))).toBe(true);
	});
});
