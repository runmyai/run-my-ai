// The open tool (tokenwing extension): classification (files, folders, programs, local
// addresses, websites, missing) and the approved result lines, with the opener injected.
import { chmodSync, mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, beforeEach, describe, expect, it } from "vitest";
import type { ExtensionToolContext } from "../src/core/extensions/types.ts";
import { classifyOpenTarget, couldRunFile, createOpenToolDefinition } from "../src/extensions/tokenwing/open-tool.ts";

describe("open tool", () => {
	let root: string;

	beforeEach(() => {
		root = mkdtempSync(join(tmpdir(), "runmyai-open-"));
	});
	afterEach(() => {
		rmSync(root, { recursive: true, force: true });
	});

	function file(name: string, content = "hello\n", mode?: number): string {
		const path = join(root, name);
		mkdirSync(join(path, ".."), { recursive: true });
		writeFileSync(path, content);
		if (mode !== undefined) chmodSync(path, mode);
		return path;
	}

	it("classifies files, folders, programs, local addresses, websites and missing targets", () => {
		const notes = file("notes.txt");
		const dir = join(root, "folder");
		mkdirSync(dir);
		const script = file("run.sh");
		const shebang = file("tool", "#!/bin/sh\necho hi\n");
		const execBit = file("data.bin", "x", 0o755);
		const desktop = file("app.desktop", "[Desktop Entry]\n");
		const installer = file("setup.MSI", "x");
		const appBundle = join(root, "Thing.app");
		mkdirSync(appBundle);

		expect(classifyOpenTarget(notes, root)).toMatchObject({ kind: "open", spawn: notes, program: false });
		expect(classifyOpenTarget(dir, root)).toMatchObject({ kind: "open", spawn: dir, program: false });
		expect(classifyOpenTarget("notes.txt", root)).toMatchObject({ kind: "open", spawn: notes, program: false });
		expect(classifyOpenTarget(script, root)).toMatchObject({ kind: "open", spawn: root, program: true });
		expect(classifyOpenTarget(shebang, root)).toMatchObject({ kind: "open", spawn: root, program: true });
		expect(classifyOpenTarget(execBit, root)).toMatchObject({ kind: "open", spawn: root, program: true });
		expect(classifyOpenTarget(desktop, root)).toMatchObject({ kind: "open", spawn: root, program: true });
		expect(classifyOpenTarget(installer, root)).toMatchObject({ kind: "open", spawn: root, program: true });
		// A .app bundle is a directory: it opens as a folder.
		expect(classifyOpenTarget(appBundle, root)).toMatchObject({ kind: "open", spawn: appBundle, program: false });
		expect(classifyOpenTarget(join(root, "nope.txt"), root)).toEqual({
			kind: "missing",
			target: join(root, "nope.txt"),
		});

		for (const url of ["http://localhost:8080/x", "http://127.0.0.1:3000", "http://[::1]:9000/a"]) {
			expect(classifyOpenTarget(url, root), url).toMatchObject({ kind: "open", spawn: url, program: false });
		}
		expect(classifyOpenTarget("https://example.com/page", root)).toEqual({ kind: "website" });
		expect(classifyOpenTarget("http://example.com", root)).toEqual({ kind: "website" });
	});

	it("couldRunFile follows the one list: extensions, shebang, exec bit", () => {
		expect(couldRunFile(file("a.exe"))).toBe(true);
		expect(couldRunFile(file("a.bat"))).toBe(true);
		expect(couldRunFile(file("a.cmd"))).toBe(true);
		expect(couldRunFile(file("a.ps1"))).toBe(true);
		expect(couldRunFile(file("a.AppImage"))).toBe(true);
		expect(couldRunFile(file("a.txt"))).toBe(false);
		expect(couldRunFile(file("script", "#!/usr/bin/env python3\n"))).toBe(true);
		expect(couldRunFile(file("plain", "no shebang here\n"))).toBe(false);
		// A missing file is not classified by extension alone.
		expect(couldRunFile(join(root, "missing.sh"))).toBe(false);
	});

	async function run(target: string): Promise<{ text: string; spawned: string[] }> {
		const spawned: string[] = [];
		const tool = createOpenToolDefinition({ openTarget: (t) => spawned.push(t) });
		const result = await tool.execute("call1", { path: target }, undefined, undefined, {
			cwd: root,
		} as unknown as ExtensionToolContext);
		const text = (result.content[0] as { text: string }).text;
		return { text, spawned };
	}

	it("opens files and folders, answers with the approved lines", async () => {
		const notes = file("notes.txt");
		expect(await run(notes)).toEqual({ text: `Opened ${notes}.`, spawned: [notes] });

		const dir = join(root, "folder");
		mkdirSync(dir);
		expect(await run(dir)).toEqual({ text: `Opened ${dir}.`, spawned: [dir] });

		expect(await run("http://localhost:5173/")).toEqual({
			text: "Opened http://localhost:5173/.",
			spawned: ["http://localhost:5173/"],
		});
	});

	it("a program file opens its folder and says so; a shebang script and a .desktop too", async () => {
		const sh = file("run.sh");
		expect(await run(sh)).toEqual({
			text: `${sh} is a program, so its folder was opened instead.`,
			spawned: [root],
		});
		const desktop = file("app.desktop", "[Desktop Entry]\n");
		expect(await run(desktop)).toEqual({
			text: `${desktop} is a program, so its folder was opened instead.`,
			spawned: [root],
		});
		const shebang = file("tool", "#!/bin/sh\necho hi\n");
		expect(await run(shebang)).toEqual({
			text: `${shebang} is a program, so its folder was opened instead.`,
			spawned: [root],
		});
	});

	it("a website opens nothing and says so; a missing path says so", async () => {
		expect(await run("https://example.com")).toEqual({
			text: "Only files, folders and local addresses (localhost) can be opened.",
			spawned: [],
		});
		const missing = join(root, "gone.txt");
		expect(await run(missing)).toEqual({ text: `${missing} doesn't exist.`, spawned: [] });
		expect(await run("gone-relative.txt")).toEqual({ text: "gone-relative.txt doesn't exist.", spawned: [] });
	});
});
