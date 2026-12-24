// The open tool (tokenwing extension): classification (files, folders, programs, local
// addresses, websites, missing) and the approved result lines, with the opener injected.
import { chmodSync, mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, beforeEach, describe, expect, it } from "vitest";
import type { ExtensionToolContext } from "../src/core/extensions/types.ts";
import {
	classifyOpenTarget,
	couldRunFile,
	createOpenToolDefinition,
	setOpenHandler,
} from "../src/extensions/tokenwing/open-tool.ts";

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
		// (Windows has no such bit)
		if (process.platform !== "win32")
			expect(classifyOpenTarget(execBit, root)).toMatchObject({ kind: "open", spawn: root, program: true });
		expect(classifyOpenTarget(desktop, root, { platform: "linux" })).toMatchObject({
			kind: "open",
			spawn: root,
			program: true,
		});
		expect(classifyOpenTarget(installer, root, { platform: "win32" })).toMatchObject({
			kind: "open",
			spawn: root,
			program: true,
		});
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

	it("classifies by platform: a Windows .js, a macOS .command, a Linux .desktop open their folder", () => {
		const js = file("run.js");
		expect(classifyOpenTarget(js, root, { platform: "win32" })).toMatchObject({
			kind: "open",
			spawn: root,
			program: true,
		});
		expect(classifyOpenTarget(js, root, { platform: "linux" })).toMatchObject({
			kind: "open",
			spawn: js,
			program: false,
		});
		const cmd = file("setup.command");
		expect(classifyOpenTarget(cmd, root, { platform: "darwin" })).toMatchObject({
			kind: "open",
			spawn: root,
			program: true,
		});
		const desktop = file("app.desktop", "[Desktop Entry]\n");
		expect(classifyOpenTarget(desktop, root, { platform: "linux" })).toMatchObject({
			kind: "open",
			spawn: root,
			program: true,
		});
		const lnk = file("shortcut.lnk");
		expect(classifyOpenTarget(lnk, root, { platform: "win32" })).toMatchObject({
			kind: "open",
			spawn: root,
			program: true,
		});
	});

	it("couldRunFile follows Chromium's per-platform lists, plus PATHEXT on Windows", () => {
		const win = { platform: "win32" };
		const mac = { platform: "darwin" };
		const linux = { platform: "linux" };
		// Windows: ShellExecute runs all of these.
		expect(couldRunFile(file("a.exe"), win)).toBe(true);
		expect(couldRunFile(file("a.bat"), win)).toBe(true);
		expect(couldRunFile(file("a.cmd"), win)).toBe(true);
		expect(couldRunFile(file("a.ps1"), win)).toBe(true);
		expect(couldRunFile(file("a.js"), win)).toBe(true);
		expect(couldRunFile(file("a.lnk"), win)).toBe(true);
		expect(couldRunFile(file("a.scr"), win)).toBe(true);
		expect(couldRunFile(file("a.msi"), win)).toBe(true);
		// macOS: open runs these.
		expect(couldRunFile(file("a.command"), mac)).toBe(true);
		expect(couldRunFile(file("a.dmg"), mac)).toBe(true);
		expect(couldRunFile(file("a.pkg"), mac)).toBe(true);
		expect(couldRunFile(file("a.scpt"), mac)).toBe(true);
		// Linux: .desktop and friends.
		expect(couldRunFile(file("a.desktop"), linux)).toBe(true);
		expect(couldRunFile(file("a.deb"), linux)).toBe(true);
		// The lists are per platform: the same file is plain elsewhere.
		expect(couldRunFile(file("b.js"), linux)).toBe(false);
		expect(couldRunFile(file("b.exe"), linux)).toBe(true); // Wine-handled types count on Linux
		expect(couldRunFile(file("b.desktop"), win)).toBe(false);
		expect(couldRunFile(file("b.command"), linux)).toBe(false);
		expect(couldRunFile(file("a.txt"), win)).toBe(false);
		// PATHEXT adds Windows extensions at run time (and is ignored elsewhere).
		expect(couldRunFile(file("a.foo"), { platform: "win32", pathext: ".FOO;.BAR" })).toBe(true);
		expect(couldRunFile(file("a.foo"), { platform: "linux", pathext: ".FOO" })).toBe(false);
		// Shebang and (off Windows) the executable bit count on every platform.
		expect(couldRunFile(file("script", "#!/usr/bin/env python3\n"), linux)).toBe(true);
		expect(couldRunFile(file("plain", "no shebang here\n"), linux)).toBe(false);
		// A missing file is not classified by extension alone.
		expect(couldRunFile(join(root, "missing.sh"))).toBe(false);
	});

	async function run(target: string, platform?: string): Promise<{ text: string; spawned: string[] }> {
		const spawned: string[] = [];
		const tool = createOpenToolDefinition({
			platform,
			openTarget: (t, reveal) => spawned.push(reveal ? `${t} (reveal)` : t),
		});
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

	it("with an app attached, the app opens the target (the harness's own opener cannot reach the desktop)", async () => {
		const handed: string[] = [];
		setOpenHandler((target, reveal) => handed.push(reveal ? `${target} (reveal)` : target));
		try {
			const tool = createOpenToolDefinition({ platform: "linux" });
			const result = await tool.execute("call1", { path: "http://localhost:8765/" }, undefined, undefined, {
				cwd: root,
			} as unknown as ExtensionToolContext);
			expect((result.content[0] as { text: string }).text).toBe("Opened http://localhost:8765/.");
			expect(handed).toEqual(["http://localhost:8765/"]);
		} finally {
			setOpenHandler(undefined);
		}
	});

	it("a program file opens its folder and says so; a shebang script and a .desktop too", async () => {
		const sh = file("run.sh");
		expect(await run(sh)).toEqual({
			text: `${sh} is a program, so its folder was opened instead.`,
			spawned: [root],
		});
		const desktop = file("app.desktop", "[Desktop Entry]\n");
		expect(await run(desktop, "linux")).toEqual({
			text: `${desktop} is a program, so its folder was opened instead.`,
			spawned: [root],
		});
		const shebang = file("tool", "#!/bin/sh\necho hi\n");
		expect(await run(shebang)).toEqual({
			text: `${shebang} is a program, so its folder was opened instead.`,
			spawned: [root],
		});
		if (process.platform === "linux") {
			for (const name of ["app.exe", "setup.msi", "run.bat", "shortcut.lnk"]) {
				const wine = file(name, "x");
				expect(await run(wine)).toEqual({
					text: `${wine} is a program, so its folder was opened instead.`,
					spawned: [root],
				});
			}
		}
	});

	it("a macOS .app bundle is revealed in Finder, not launched; elsewhere it is a folder", async () => {
		const app = join(root, "Thing.app");
		mkdirSync(app);
		expect(classifyOpenTarget(app, root, { platform: "darwin" })).toMatchObject({
			kind: "open",
			spawn: app,
			program: true,
			reveal: true,
		});
		expect(classifyOpenTarget(app, root, { platform: "linux" })).toMatchObject({
			kind: "open",
			spawn: app,
			program: false,
		});
		expect(await run(app, "darwin")).toEqual({
			text: `${app} is a program, so its folder was opened instead.`,
			spawned: [`${app} (reveal)`],
		});
		expect(await run(app, "linux")).toEqual({ text: `Opened ${app}.`, spawned: [app] });
	});

	it("a website opens in the browser; a missing path says so", async () => {
		expect(await run("https://example.com")).toEqual({
			text: "Opened https://example.com.",
			spawned: ["https://example.com"],
		});
		const missing = join(root, "gone.txt");
		expect(await run(missing)).toEqual({ text: `${missing} doesn't exist.`, spawned: [] });
		expect(await run("gone-relative.txt")).toEqual({ text: "gone-relative.txt doesn't exist.", spawned: [] });
	});
});
