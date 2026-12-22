// The `open` tool: opens a file, a folder or a local address for the user, outside the
// workspace, in their own app or browser. Anything that could run (programs, scripts,
// installers) opens its folder instead. The result lines are the approved harness texts
// (section 4), word for word. The Dart side keeps the same could-run list for link taps
// (lib/system/open_target.dart) — one rule, written once per language.

import { spawn } from "node:child_process";
import { closeSync, openSync, readSync, statSync } from "node:fs";
import { dirname, extname, isAbsolute, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { Type } from "typebox";
import type { ExtensionContext, ToolDefinition } from "../../core/extensions/types.ts";
import { openBrowser } from "../../utils/open-browser.ts";

/**
 * Extensions whose files could run something when opened, per platform: Chromium's dangerous
 * download types (components/safe_browsing/content/resources/download_file_types.asciipb
 * @ c5d0c57a9a309f02995fd5674e8d3f6666a42d7d — the entries with danger_level DANGEROUS or
 * ALLOW_ON_USER_GESTURE for the platform, platform-less settings applying everywhere), plus
 * PATHEXT at run time on Windows. The Dart side keeps the same lists for link taps.
 */
const CHROMIUM_PROGRAM_EXTENSIONS: Record<string, readonly string[]> = {
	windows: [
		"accda",
		"accdb",
		"accde",
		"accdr",
		"ad",
		"ade",
		"adp",
		"app",
		"application",
		"appref-ms",
		"appx",
		"appxbundle",
		"asp",
		"asx",
		"bas",
		"bash",
		"bat",
		"bgi",
		"cer",
		"cfg",
		"chi",
		"chm",
		"class",
		"cmd",
		"com",
		"cpi",
		"cpl",
		"crt",
		"crx",
		"csh",
		"der",
		"diagcab",
		"diagcfg",
		"diagpkg",
		"dll",
		"drv",
		"efi",
		"eml",
		"exe",
		"fon",
		"fxp",
		"gadget",
		"grp",
		"hlp",
		"hta",
		"htt",
		"img",
		"inf",
		"ini",
		"ins",
		"inx",
		"iqy",
		"isp",
		"isu",
		"jar",
		"jnlp",
		"job",
		"js",
		"jse",
		"ksh",
		"library-ms",
		"lnk",
		"local",
		"mad",
		"maf",
		"mag",
		"mam",
		"manifest",
		"maq",
		"mar",
		"mas",
		"mat",
		"mau",
		"mav",
		"maw",
		"mda",
		"mdb",
		"mde",
		"mdt",
		"mdw",
		"mdz",
		"mht",
		"mhtml",
		"mmc",
		"mof",
		"msc",
		"msg",
		"msh",
		"msh1",
		"msh1xml",
		"msh2",
		"msh2xml",
		"mshxml",
		"msi",
		"msix",
		"msixbundle",
		"msp",
		"mst",
		"ocx",
		"ops",
		"oxt",
		"paf",
		"partial",
		"pcd",
		"pif",
		"pl",
		"plg",
		"prf",
		"prg",
		"ps1",
		"ps1xml",
		"ps2",
		"ps2xml",
		"psc1",
		"psc2",
		"psm1",
		"pst",
		"py",
		"pyc",
		"pyd",
		"pyo",
		"pyw",
		"pyz",
		"pyzw",
		"rb",
		"reg",
		"rels",
		"rgs",
		"scf",
		"scr",
		"sct",
		"search-ms",
		"settingcontent-ms",
		"sh",
		"shar",
		"shb",
		"shs",
		"slk",
		"spl",
		"swf",
		"sys",
		"tcsh",
		"u3p",
		"url",
		"vb",
		"vbe",
		"vbs",
		"vbscript",
		"vdx",
		"vsd",
		"vsdm",
		"vsdx",
		"vsmacros",
		"vss",
		"vssm",
		"vssx",
		"vst",
		"vstm",
		"vstx",
		"vsw",
		"vsx",
		"vtx",
		"website",
		"ws",
		"wsc",
		"wsf",
		"wsh",
		"xbap",
		"xll",
		"xml",
		"xnk",
		"xrm-ms",
		"xsd",
		"xsl",
	],
	macos: [
		"action",
		"applescript",
		"as",
		"atloc",
		"bash",
		"caction",
		"cdr",
		"class",
		"command",
		"configprofile",
		"cpgz",
		"crx",
		"csh",
		"dart",
		"dc42",
		"definition",
		"diskcopy42",
		"dmg",
		"dmgpart",
		"dvdr",
		"dylib",
		"efi",
		"fileloc",
		"ftploc",
		"img",
		"imgpart",
		"inetloc",
		"internetconnect",
		"jar",
		"jnlp",
		"ksh",
		"mobileconfig",
		"mpkg",
		"ndif",
		"networkconnect",
		"osas",
		"osax",
		"oxt",
		"pax",
		"pkg",
		"pl",
		"py",
		"pyc",
		"pyd",
		"pyo",
		"pyw",
		"pyz",
		"pyzw",
		"rb",
		"scpt",
		"scptd",
		"seplugin",
		"service",
		"sh",
		"shar",
		"smi",
		"sparsebundle",
		"sparseimage",
		"spl",
		"swf",
		"tcsh",
		"toast",
		"udif",
		"webloc",
		"wflow",
		"workflow",
		"xip",
	],
	// (plus the Wine-handled bat/exe/lnk/msi: on Linux they run under Wine, so their folder opens)
	linux: [
		"apk",
		"bash",
		"bat",
		"class",
		"crx",
		"csh",
		"deb",
		"desktop",
		"efi",
		"exe",
		"jar",
		"jnlp",
		"ksh",
		"lnk",
		"msi",
		"out",
		"oxt",
		"pet",
		"pkg",
		"pl",
		"pup",
		"py",
		"pyc",
		"pyd",
		"pyo",
		"pyw",
		"pyz",
		"pyzw",
		"rb",
		"rpm",
		"run",
		"sh",
		"shar",
		"slp",
		"spl",
		"swf",
		"tcsh",
	],
	android: [
		"apk",
		"bash",
		"class",
		"crx",
		"csh",
		"dex",
		"dng",
		"jar",
		"jnlp",
		"ksh",
		"oxt",
		"sh",
		"shar",
		"spl",
		"swf",
		"tcsh",
	],
	chromeos: [
		"apk",
		"bash",
		"class",
		"crx",
		"csh",
		"dex",
		"jar",
		"jnlp",
		"ksh",
		"oxt",
		"sh",
		"shar",
		"spl",
		"swf",
		"tcsh",
	],
};

/** Platform options for the could-run rule (defaults: this process's platform and PATHEXT). */
export interface OpenPlatformOptions {
	platform?: string;
	pathext?: string;
}

function platformKey(platform: string): string {
	if (platform === "win32" || platform === "windows") return "windows";
	if (platform === "darwin" || platform === "macos") return "macos";
	if (platform === "android") return "android";
	if (platform === "chromeos") return "chromeos";
	return "linux";
}

/** The program extensions for [platform] (PATHEXT merged in on Windows), without dots, lowercased. */
export function programExtensionsFor(platform: string, pathext?: string): Set<string> {
	const key = platformKey(platform);
	const out = new Set(CHROMIUM_PROGRAM_EXTENSIONS[key]);
	if (key === "windows") {
		for (const part of (pathext ?? "").split(";")) {
			const ext = part.trim().toLowerCase().replace(/^\./, "");
			if (ext) out.add(ext);
		}
	}
	return out;
}

/**
 * Whether the existing file [path] could run something when opened: a program extension for
 * the platform, any executable bit (not on Windows, where mode bits say nothing), or a shebang.
 */
export function couldRunFile(path: string, opts: OpenPlatformOptions = {}): boolean {
	let mode: number;
	try {
		mode = statSync(path).mode;
	} catch {
		return false;
	}
	const platform = opts.platform ?? process.platform;
	const ext = extname(path).replace(/^\./, "").toLowerCase();
	if (ext && programExtensionsFor(platform, opts.pathext).has(ext)) return true;
	const isWindows = platformKey(platform) === "windows";
	if (!isWindows && (mode & 0o111) !== 0) return true;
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
	| { kind: "open"; spawn: string; shown: string; program: boolean; reveal?: boolean };

const LOCAL_HOSTS = new Set(["localhost", "127.0.0.1", "::1"]);

/**
 * What opening [target] (resolved against [cwd] when relative) should do: open it (a file or
 * folder's path, or a local address), open a program file's folder, refuse a website (nothing
 * is opened), or report it missing.
 */
export function classifyOpenTarget(target: string, cwd: string, opts: OpenPlatformOptions = {}): OpenVerdict {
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
				return classifyPath(fileURLToPath(url), cwd, trimmed, opts);
			} catch {
				return { kind: "missing", target: trimmed };
			}
		}
		if (url && trimmed.includes("://")) return { kind: "website" };
	}
	return classifyPath(trimmed, cwd, trimmed, opts);
}

function classifyPath(path: string, cwd: string, shown: string, opts: OpenPlatformOptions): OpenVerdict {
	const resolved = isAbsolute(path) ? resolve(path) : resolve(cwd, path);
	let isDir: boolean;
	try {
		isDir = statSync(resolved).isDirectory();
	} catch {
		return { kind: "missing", target: shown };
	}
	// A .app bundle is launched by `open` on macOS, not shown: reveal it in Finder instead
	// (other bundles Chromium does not list, .bundle/.framework, open as folders).
	if (
		isDir &&
		platformKey(opts.platform ?? process.platform) === "macos" &&
		extname(resolved).toLowerCase() === ".app"
	) {
		return { kind: "open", spawn: resolved, shown: resolved, program: true, reveal: true };
	}
	if (isDir) return { kind: "open", spawn: resolved, shown: resolved, program: false };
	if (couldRunFile(resolved, opts)) return { kind: "open", spawn: dirname(resolved), shown: resolved, program: true };
	return { kind: "open", spawn: resolved, shown: resolved, program: false };
}

const openSchema = Type.Object({
	path: Type.String({
		description: "The file, folder or web address to open for the user (a website, or a page running on this PC)",
	}),
});

/** The approved tool description (harness texts, section 4), word for word. */
export const OPEN_TOOL_DESCRIPTION =
	"Open a file, a folder or a web address for the user, in the app they normally use for it (their browser for a website). Use it when the user should see something you made or found. It returns at once.";

export interface OpenToolOptions {
	/** How opening happens (tests record instead of spawning); default the platform opener. */
	openTarget?: (target: string, reveal?: boolean) => void;
	/** Platform overrides for the could-run rule (tests); defaults are this process's. */
	platform?: string;
	pathext?: string;
}

/** Reveals [target] in Finder (`open -R`), detached: a macOS .app bundle must not be launched. */
function revealInFinder(target: string): void {
	spawn("open", ["-R", target], { stdio: "ignore", detached: true, cwd: "/" })
		.on("error", () => {})
		.unref();
}

/** Who opens for the tool when an app is attached (RPC mode): the app opens the target in the user's session. */
let openHandler: ((target: string, reveal: boolean) => void) | undefined;

export function setOpenHandler(next: ((target: string, reveal: boolean) => void) | undefined): void {
	openHandler = next;
}

export function createOpenToolDefinition(
	options: OpenToolOptions = {},
): ToolDefinition<typeof openSchema, { target: string } | undefined> {
	const openTarget =
		options.openTarget ??
		((target: string, reveal?: boolean) => {
			if (openHandler) openHandler(target, reveal === true);
			else if (reveal) revealInFinder(target);
			else openBrowser(target);
		});
	return {
		name: "open",
		label: "open",
		description: OPEN_TOOL_DESCRIPTION,
		parameters: openSchema,
		async execute(_toolCallId, params, signal, _onUpdate, ctx: ExtensionContext) {
			if (signal?.aborted) throw new Error("Operation aborted");
			const verdict = classifyOpenTarget(params.path, ctx.cwd, options);
			if (verdict.kind === "website") {
				const url = params.path.trim();
				openTarget(url, false);
				return { content: [{ type: "text" as const, text: `Opened ${url}.` }], details: { target: params.path } };
			}
			const text =
				verdict.kind === "missing"
					? `${verdict.target} doesn't exist.`
					: verdict.program
						? `${verdict.shown} is a program, so its folder was opened instead.`
						: `Opened ${verdict.shown}.`;
			if (verdict.kind === "open") openTarget(verdict.spawn, verdict.reveal);
			return { content: [{ type: "text" as const, text }], details: { target: params.path } };
		},
	};
}
