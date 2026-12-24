import { spawnSync } from "node:child_process";
import { existsSync, readdirSync, readFileSync, statSync } from "node:fs";
import { basename, delimiter, dirname, join } from "node:path";
import { parseCommandArgs, substituteArgs } from "../../core/prompt-templates.ts";
import { loadSkillsFromDir, type Skill } from "../../core/skills.ts";
import { getResourcePathKey, type SourceInfo } from "../../core/source-info.ts";
import { parseFrontmatter, stripFrontmatter } from "../../utils/frontmatter.ts";
import { estimateTextTokens } from "./context-fit.ts";
import { PIPREQS_MAPPING } from "./pipreqs-mapping.ts";

/**
 * The skills catalog for our sessions: sources, precedence, switches and
 * needs, plus opening a skill. Pi's loader is reused for parsing
 * (`loadSkillsFromDir`: frontmatter, validation, gitignore-aware walk,
 * symlink dedupe) but not for the session catalog — our sessions run
 * with `--no-skills`, precedence here is project's-first (Pi's is
 * not), and the menu/switches/needs live in the extension.
 */

/** One python need: the import to probe and the package to install for it. */
export interface PythonNeed {
	module: string;
	package: string;
}

/** One Node package a skill's scripts use: its package name and install spec (name or name@version). */
export interface NodeNeed {
	name: string;
	package: string;
}

/** One repository file copied beside a skill at install (stored under `<skill>/_repo/<path>`). */
export interface RepoFileNeed {
	/** The path the skill text points at (e.g. `../../docs/x.md`). */
	from: string;
	/** The repository-relative path stored under `_repo/`. */
	path: string;
}

/** One admin-only install line a skill names (shown as missing; never run). */
export interface ProgramLineNeed {
	program: string;
	line: string;
}

export interface SkillNeeds {
	programs: string[];
	python: PythonNeed[];
	node: NodeNeed[];
	keys: string[];
	/** Other skills this one refers to (from its body and its install sidecar). */
	references: string[];
	/** Repository files copied beside this skill at install. */
	files: RepoFileNeed[];
	/** Admin-only install lines from the skill text (never run). */
	programLines: ProgramLineNeed[];
}

export function emptySkillNeeds(): SkillNeeds {
	return { programs: [], python: [], node: [], keys: [], references: [], files: [], programLines: [] };
}

export interface SkillCatalogEntry {
	name: string;
	description: string;
	filePath: string;
	baseDir: string;
	/** Which source directory supplied it: ".agents" | ".pi" | ".claude" | "ours". */
	sourceLabel: string;
	source: "project" | "user";
	disableModelInvocation: boolean;
	savedPrompt: boolean;
	/** The frontmatter `argument-hint`, when the skill declares one (grey hint in the `/` list). */
	argumentHint: string;
	/** `metadata.runmyai.store` (the store origin id), when the skill declares one. */
	storeOrigin: string;
	/** A higher-precedence skill of the same name exists; this one is only listed (Settings). */
	shadowed: boolean;
	/** Name is on the disabled list (see {@link setDisabledSkills}). */
	disabled: boolean;
	/** Declared + detected needs (stems for python). */
	needs: SkillNeeds;
	/** Load diagnostics for this file ("Can't load: …" in Settings; empty when clean). */
	diagnostics: string[];
	/** Pi source metadata for the file (as the loader reports it). */
	sourceInfo: SourceInfo;
}

// ---------------------------------------------------------------------------
// Saved skill keys (pushed by the app on set_skill_keys) and compatibility

/** Names of saved keys the app wants in every model command's environment. */
let savedSkillKeyNames: string[] = [];

/** Replace the saved skill-key names the app pushes to the harness. */
export function setSavedSkillKeys(names: readonly string[]): void {
	savedSkillKeyNames = [...new Set(names)].filter((name) => /^[A-Za-z_][A-Za-z0-9_]*$/.test(name));
}

/** The saved skill-key names in force (empty until the app pushes). */
export function savedSkillKeys(): readonly string[] {
	return savedSkillKeyNames;
}

const OS_TOKENS: Record<string, "linux" | "macos" | "windows"> = {
	linux: "linux",
	macos: "macos",
	darwin: "macos",
	osx: "macos",
	windows: "windows",
	win32: "windows",
};

/**
 * Whether a frontmatter `compatibility` value allows this system: hide only
 * when it names recognised OS tokens and none matches the current platform.
 * Unknown values (or no field) are accepted.
 */
export function compatibilityAllows(value: unknown, platform: NodeJS.Platform = process.platform): boolean {
	const text = Array.isArray(value) ? value.map((v) => String(v)).join(" ") : typeof value === "string" ? value : "";
	if (!text.trim()) return true;
	const mentioned = new Set<string>();
	for (const match of text.matchAll(/\b(macos|darwin|osx|windows|win32|linux)\b/gi)) {
		const os = OS_TOKENS[match[1]!.toLowerCase()];
		if (os) mentioned.add(os);
	}
	if (mentioned.size === 0) return true;
	const current = platform === "darwin" ? "macos" : platform === "win32" ? "windows" : "linux";
	return mentioned.has(current);
}

// ---------------------------------------------------------------------------
// Switches (pushed by the app on set_safety; absent push keeps the last list)

/**
 * Disabled-skills lists keyed by session id (the empty key is the default
 * bucket for reads without a session). One process serves many chats, and a
 * background chat's menu/ability must not be judged with the bound chat's
 * switches: pushes land under the session they name (see rpc-mode set_safety).
 */
const disabledBySession = new Map<string, string[]>();

/** Replace one session's disabled-skill list (the app's effective off list for that chat). */
export function setDisabledSkills(names: readonly string[], sessionId?: string): void {
	disabledBySession.set(sessionId ?? "", [...names]);
}

/** Forget one session's disabled list (its session was unregistered; a later push recreates it). */
export function clearDisabledSkills(sessionId?: string): void {
	disabledBySession.delete(sessionId ?? "");
}

/** The disabled-skill names in force for [sessionId] (empty for an unknown session). */
export function disabledSkillsFor(sessionId?: string): readonly string[] {
	return disabledBySession.get(sessionId ?? "") ?? [];
}

export function isSkillDisabled(name: string, sessionId?: string): boolean {
	return disabledSkillsFor(sessionId).includes(name);
}

// ---------------------------------------------------------------------------
// Catalog loading (cached per source set; a changed dir or file reloads)

interface CatalogCache {
	signature: string;
	entries: SkillCatalogEntry[];
}

const catalogCache = new Map<string, CatalogCache>();

function sourceSignature(dirs: string[]): string {
	// Every candidate skill file's path + mtime + size, not just the top
	// folders' mtimes: editing a SKILL.md does not touch its folder's mtime.
	const parts: string[] = [];
	const walk = (dir: string, depth: number): void => {
		let names: string[];
		try {
			names = readdirSync(dir);
		} catch {
			parts.push(`${dir}:absent`);
			return;
		}
		try {
			parts.push(`${dir}:${statSync(dir).mtimeMs}`);
		} catch {
			parts.push(`${dir}:absent`);
			return;
		}
		if (depth > 8) return;
		for (const name of [...names].sort()) {
			if (name === ".git" || name === "node_modules") continue;
			const full = join(dir, name);
			let st: ReturnType<typeof statSync>;
			try {
				st = statSync(full);
			} catch {
				continue;
			}
			if (st.isDirectory()) {
				walk(full, depth + 1);
			} else if (name.endsWith(".md") || name === ".runmyai-skill.json") {
				parts.push(`${full}:${st.mtimeMs}:${st.size}`);
			}
		}
	};
	for (const dir of dirs) walk(dir, 0);
	return parts.join("\n");
}

interface LoadedSkillFile {
	skill: Skill;
	sourceLabel: string;
	source: "project" | "user";
}

/**
 * The declared-python-spec grammar: a package name, optional extras, and one
 * version clause. Anything else (a leading `-` flag, a URL, environment
 * markers) is dropped here, because these strings reach `uv pip install` as
 * argv on the user's Install tap.
 */
const PYTHON_SPEC_RE =
	/^[A-Za-z0-9][A-Za-z0-9._-]*(\[[A-Za-z0-9_,.-]+\])?(\s*(===|==|>=|<=|~=|!=|>|<)\s*[A-Za-z0-9][A-Za-z0-9._*+!-]*\s*)?$/;

/** Whether [spec] is a safe declared python package spec (see {@link PYTHON_SPEC_RE}). */
export function isValidPythonSpec(spec: string): boolean {
	return PYTHON_SPEC_RE.test(spec);
}

/** One skill's needs: declared in metadata plus detected python imports. */
export function declaredNeedsOf(metadata: Record<string, unknown> | undefined): SkillNeeds {
	const list = (key: string): string[] => {
		const value = metadata?.[key];
		if (typeof value !== "string") return [];
		return [
			...new Set(
				value
					.split(",")
					.map((s) => s.trim())
					.filter(Boolean),
			),
		];
	};
	return {
		...emptySkillNeeds(),
		programs: list("runmyai.needs-programs"),
		python: list("runmyai.needs-python")
			.filter((spec) => isValidPythonSpec(spec))
			.map((spec) => ({
				module: moduleForPackage(spec.split(/[<>=!~ ;]/)[0] ?? spec),
				package: spec,
			})),
	};
}

const NODE_PACKAGE_RE = /^(?:@[A-Za-z0-9][A-Za-z0-9._-]*\/)?[A-Za-z0-9][A-Za-z0-9._-]*$/;
const NODE_SPEC_RE =
	/^(?:@[A-Za-z0-9][A-Za-z0-9._-]*\/)?[A-Za-z0-9][A-Za-z0-9._-]*(?:@[A-Za-z0-9^~<>=*+| -][A-Za-z0-9._^~<>=*+| -]*)?$/;

/** Whether [name] is a valid npm package name (scoped names allowed). */
export function isValidNodePackageName(name: string): boolean {
	return NODE_PACKAGE_RE.test(name) && !name.includes("..") && !name.startsWith("-");
}

/** Whether [spec] is a safe npm install spec (name or name@version; no flags/URLs). */
export function isValidNodeSpec(spec: string): boolean {
	return NODE_SPEC_RE.test(spec) && !spec.includes("..") && !spec.startsWith("-");
}

function nodeSpec(name: string, version: unknown): string {
	if (typeof version !== "string") return name;
	const v = version.trim();
	if (!v || v === "*" || /^(?:file|link|workspace|git|github|https?|npm):/i.test(v)) return name;
	if (!/^[A-Za-z0-9^~<>=*+.\-| ]+$/.test(v)) return name;
	const spec = `${name}@${v}`;
	return isValidNodeSpec(spec) ? spec : name;
}

const NODE_BUILTINS = new Set([
	"assert",
	"async_hooks",
	"buffer",
	"child_process",
	"cluster",
	"console",
	"constants",
	"crypto",
	"dgram",
	"diagnostics_channel",
	"dns",
	"domain",
	"events",
	"fs",
	"http",
	"http2",
	"https",
	"inspector",
	"module",
	"net",
	"os",
	"path",
	"perf_hooks",
	"process",
	"punycode",
	"querystring",
	"readline",
	"repl",
	"stream",
	"string_decoder",
	"sys",
	"timers",
	"tls",
	"trace_events",
	"tty",
	"url",
	"util",
	"v8",
	"vm",
	"wasi",
	"worker_threads",
	"zlib",
]);

function nodePackageFromSpecifier(specifier: string): string | undefined {
	if (!specifier || specifier.startsWith(".") || specifier.startsWith("/") || specifier.startsWith("#"))
		return undefined;
	if (specifier.startsWith("node:")) return undefined;
	const parts = specifier.split("/");
	const name = specifier.startsWith("@") ? (parts.length >= 2 ? `${parts[0]}/${parts[1]}` : "") : (parts[0] ?? "");
	if (!name || NODE_BUILTINS.has(name) || !isValidNodePackageName(name)) return undefined;
	return name;
}

function nodeImportsOf(code: string): string[] {
	const found = new Set<string>();
	const patterns = [
		/\brequire\s*\(\s*["']([^"']+)["']\s*\)/g,
		/\bimport\s+(?:type\s+)?(?:[^"'\n]*?\s+from\s+)?["']([^"']+)["']/g,
		/\bexport\s+(?:type\s+)?(?:[^"'\n]*?\s+from\s+)["']([^"']+)["']/g,
	];
	for (const re of patterns) {
		for (const match of code.matchAll(re)) {
			const name = nodePackageFromSpecifier(match[1] ?? "");
			if (name) found.add(name);
		}
	}
	return [...found];
}

/** Node packages needed by the skill's package.json dependencies and its .js/.mjs/.cjs/.ts imports. */
export function detectNodeNeeds(baseDir: string): NodeNeed[] {
	const byName = new Map<string, NodeNeed>();
	try {
		const pkg = JSON.parse(readFileSync(join(baseDir, "package.json"), "utf-8")) as {
			dependencies?: Record<string, unknown>;
		};
		const deps =
			pkg && typeof pkg === "object" && pkg.dependencies && typeof pkg.dependencies === "object"
				? pkg.dependencies
				: {};
		for (const [name, version] of Object.entries(deps)) {
			if (!isValidNodePackageName(name)) continue;
			const spec = nodeSpec(name, version);
			if (isValidNodeSpec(spec)) byName.set(name, { name, package: spec });
		}
	} catch {}
	const files: string[] = [];
	const walk = (dir: string, depth: number): void => {
		if (depth > 6) return;
		try {
			for (const e of readdirSync(dir, { withFileTypes: true })) {
				if (e.isDirectory()) {
					if (e.name.startsWith(".") || e.name === "node_modules") continue;
					walk(join(dir, e.name), depth + 1);
				} else if (e.isFile() && /\.(?:js|mjs|cjs|ts)$/.test(e.name)) {
					files.push(join(dir, e.name));
				}
			}
		} catch {}
	};
	walk(baseDir, 0);
	for (const file of files) {
		let code: string;
		try {
			code = readFileSync(file, "utf-8");
		} catch {
			continue;
		}
		for (const name of nodeImportsOf(code)) {
			if (!byName.has(name)) byName.set(name, { name, package: name });
		}
	}
	return [...byName.values()];
}

const KEY_IGNORE = new Set([
	"PATH",
	"HOME",
	"USER",
	"LOGNAME",
	"SHELL",
	"PWD",
	"OLDPWD",
	"TMPDIR",
	"TMP",
	"TEMP",
	"LANG",
	"LC_ALL",
	"LC_CTYPE",
	"TERM",
	"NODE_ENV",
	"PYTHONPATH",
	"VIRTUAL_ENV",
	"CI",
	"DEBUG",
	"HOST",
	"PORT",
	"DISPLAY",
	"WAYLAND_DISPLAY",
	"XDG_CONFIG_HOME",
	"XDG_CACHE_HOME",
	"XDG_DATA_HOME",
	"HTTP_PROXY",
	"HTTPS_PROXY",
	"NO_PROXY",
	"LD_LIBRARY_PATH",
]);
const KEYISH_RE = /(?:^|_)(?:KEY|TOKEN|SECRET|PASSWORD|PASS|AUTH|CREDENTIAL|CREDENTIALS|APIKEY)$|API_KEY$/i;
const KEY_CONTEXT_RE =
	/(?:\bkey\b|\btoken\b|\bsecret\b|\bpassword\b|\bpasswd\b|\bcredential|\benvironment variable|\benv var)/i;

/** Conservative uppercase env-style key names a SKILL.md tells the user to set. */
export function detectKeyNames(body: string): string[] {
	const found = new Set<string>();
	const add = (name: string, context: string): void => {
		if (!/^[A-Z][A-Z0-9_]{2,}$/.test(name) || KEY_IGNORE.has(name)) return;
		if (!KEYISH_RE.test(name) && !KEY_CONTEXT_RE.test(context)) return;
		found.add(name);
	};
	for (const line of body.split(/\r?\n/)) {
		for (const m of line.matchAll(/(?:^|[\s`"'$(])(?:export\s+)?([A-Z][A-Z0-9_]{2,})\s*=/g)) {
			add(m[1]!, line);
		}
		for (const m of line.matchAll(/`([A-Z][A-Z0-9_]{2,})`/g)) {
			add(m[1]!, line);
		}
		for (const m of line.matchAll(/\$([A-Z][A-Z0-9_]{2,})/g)) {
			add(m[1]!, line);
		}
	}
	return [...found];
}

const ADMIN_LINE_RE =
	/^(?:sudo\s+)?(?:brew|apt|apt-get|dnf|yum|pacman|zypper|apk|snap|flatpak|choco|winget|scoop|port|pkg|msiexec)\b/i;

/** Admin-only install lines a SKILL.md names, with the program names taken from their arguments. */
export function detectProgramLines(body: string): ProgramLineNeed[] {
	const out: ProgramLineNeed[] = [];
	const seen = new Set<string>();
	const process = (rawLine: string): void => {
		const tidy = rawLine
			.trim()
			.replace(/^[$>]\s*/, "")
			.trim();
		if (!tidy || tidy.startsWith("#")) return;
		if (!/^sudo\b/i.test(tidy) && !ADMIN_LINE_RE.test(tidy)) return;
		const install = /\b(?:install|add|-S)\b(.*)$/i.exec(tidy);
		if (!install) return;
		const rest = install[1]!.split(/[;&|]/)[0] ?? "";
		for (let token of rest.split(/\s+/)) {
			token = token.replace(/^["']|["']$/g, "").trim();
			if (!token || token.startsWith("-") || token.includes("=") || token === "\\") continue;
			let program = token;
			if (!program.startsWith("@")) program = program.split("@")[0] ?? program;
			if (!/^[A-Za-z0-9][A-Za-z0-9._+-]*$/.test(program)) continue;
			const key = `${program}\n${tidy}`;
			if (seen.has(key)) continue;
			seen.add(key);
			out.push({ program, line: tidy });
		}
	};
	for (const raw of body.split(/\r?\n/)) {
		process(raw);
		for (const span of raw.matchAll(/`([^`\n]+)`/g)) {
			if (span[1]) process(span[1]);
		}
	}
	return out;
}

interface SkillSidecar {
	repoFiles?: RepoFileNeed[];
	companionNames?: string[];
}

/** The app's install sidecar beside a skill (repo file mappings and companions it brought in). */
export function readSkillSidecar(baseDir: string): SkillSidecar {
	try {
		const raw = JSON.parse(readFileSync(join(baseDir, ".runmyai-skill.json"), "utf-8")) as Record<string, unknown>;
		const files: RepoFileNeed[] = [];
		if (Array.isArray(raw.repoFiles)) {
			for (const item of raw.repoFiles) {
				if (item && typeof item === "object") {
					const from = (item as { from?: unknown }).from;
					const path = (item as { path?: unknown }).path;
					if (typeof from === "string" && typeof path === "string" && from && path) files.push({ from, path });
				}
			}
		}
		const names: string[] = [];
		if (Array.isArray(raw.companions)) {
			for (const item of raw.companions) {
				if (!item || typeof item !== "object") continue;
				const obj = item as { name?: unknown; skill?: unknown; folder?: unknown };
				const name =
					typeof obj.name === "string" ? obj.name : typeof obj.skill === "string" ? obj.skill : obj.folder;
				if (typeof name === "string" && name.trim()) names.push(name.trim());
			}
		}
		return { repoFiles: files, companionNames: names };
	} catch {
		return { repoFiles: [], companionNames: [] };
	}
}

/** The package to install for an import name, from the vendored pipreqs mapping (itself when unknown). */
export function packageForImport(moduleName: string): string {
	return PIPREQS_MAPPING[moduleName] ?? moduleName;
}

let packageToModuleCache: Map<string, string> | undefined;
/** The import name a declared package provides (pipreqs reversed; else its name with -/. as _). */
function moduleForPackage(packageName: string): string {
	packageToModuleCache ??= (() => {
		const map = new Map<string, string>();
		for (const [mod, pkg] of Object.entries(PIPREQS_MAPPING)) {
			const key = pkg.toLowerCase();
			if (!map.has(key)) map.set(key, mod);
		}
		return map;
	})();
	return packageToModuleCache.get(packageName.toLowerCase()) ?? packageName.replace(/[-.]/g, "_");
}

/**
 * Python 3.14's `sys.stdlib_module_names` plus the modules removed in recent releases, used only until
 * the env python can be asked for its own list (cached per interpreter path + mtime).
 */
const FALLBACK_PYTHON_STDLIB: ReadonlySet<string> = new Set(
	`__future__ _abc _aix_support _android_support _apple_support _ast _ast_unparse _asyncio _bisect _blake2 _bz2
	_codecs _codecs_cn _codecs_hk _codecs_iso2022 _codecs_jp _codecs_kr _codecs_tw _collections _collections_abc
	_colorize _compat_pickle _contextvars _csv _ctypes _curses _curses_panel _datetime _dbm _decimal
	_elementtree _frozen_importlib _frozen_importlib_external _functools _gdbm _hashlib _heapq _hmac _imp
	_interpchannels _interpqueues _interpreters _io _ios_support _json _locale _lsprof _lzma _markupbase _md5
	_multibytecodec _multiprocessing _opcode _opcode_metadata _operator _osx_support _overlapped _pickle
	_posixshmem _posixsubprocess _py_abc _py_warnings _pydatetime _pydecimal _pyio _pylong _pyrepl _queue
	_random _remote_debugging _scproxy _sha1 _sha2 _sha3 _signal _sitebuiltins _socket _sqlite3 _sre _ssl _stat
	_statistics _string _strptime _struct _suggestions _symtable _sysconfig _thread _threading_local _tkinter
	_tokenize _tracemalloc _types _typing _uuid _warnings _weakref _weakrefset _winapi _wmi _zoneinfo _zstd abc
	aifc annotationlib antigravity argparse array ast asynchat asyncio asyncore atexit audioop base64 bdb
	binascii binhex bisect builtins bz2 cProfile calendar cgi cgitb chunk cmath cmd code codecs codeop
	collections colorsys compileall compression concurrent configparser contextlib contextvars copy copyreg
	crypt csv ctypes curses dataclasses datetime dbm decimal difflib dis distutils doctest email encodings
	ensurepip enum errno faulthandler fcntl filecmp fileinput fnmatch formatter fractions ftplib functools gc
	genericpath getopt getpass gettext glob graphlib grp gzip hashlib heapq hmac html http idlelib imaplib
	imghdr imp importlib inspect io ipaddress itertools json keyword lib2to3 linecache locale logging lzma
	mailbox mailcap marshal math mimetypes mmap modulefinder msilib msvcrt multiprocessing netrc nis nntplib nt
	ntpath nturl2path numbers opcode operator optparse os ossaudiodev parser pathlib pdb pickle pickletools
	pipes pkgutil platform plistlib poplib posix posixpath pprint profile pstats pty pwd py_compile pyclbr pydoc
	pydoc_data pyexpat queue quopri random re readline reprlib resource rlcompleter runpy sched secrets select
	selectors shelve shlex shutil signal site smtpd smtplib sndhdr socket socketserver spwd sqlite3 sre_compile
	sre_constants sre_parse ssl stat statistics string stringprep struct subprocess sunau symbol symtable sys
	sysconfig syslog tabnanny tarfile telnetlib tempfile termios textwrap this threading time timeit tkinter
	token tokenize tomllib trace traceback tracemalloc tty turtle turtledemo types typing unicodedata unittest
	urllib uu uuid venv warnings wave weakref webbrowser winreg winsound wsgiref xdrlib xml xmlrpc zipapp
	zipfile zipimport zlib zoneinfo`.split(/\s+/),
);

const stdlibCache = new Map<string, { mtimeMs: number; names: ReadonlySet<string> }>();

/** The file names a program named [name] can have on the PATH. */
function programFiles(name: string): string[] {
	return process.platform === "win32" ? [name, `${name}.exe`, `${name}.cmd`, `${name}.bat`] : [name];
}

function resolvePythonExecutable(pythonPath: string): string | undefined {
	if (pythonPath.includes("/") || pythonPath.includes("\\")) return pythonPath;
	for (const dir of (process.env.PATH ?? "").split(delimiter).filter(Boolean)) {
		for (const name of programFiles(pythonPath)) {
			const candidate = join(dir, name);
			try {
				if (statSync(candidate).isFile()) return candidate;
			} catch {}
		}
	}
	return undefined;
}

/**
 * The stdlib module names of the env python at [pythonPath] (`sys.stdlib_module_names`, asked once
 * and cached per interpreter path + mtime); the small built-in list when no python is there yet.
 */
export function pythonStdlibNames(pythonPath: string | null | undefined): ReadonlySet<string> {
	if (!pythonPath) return FALLBACK_PYTHON_STDLIB;
	const resolved = resolvePythonExecutable(pythonPath);
	if (!resolved) return FALLBACK_PYTHON_STDLIB;
	let mtimeMs: number;
	try {
		mtimeMs = statSync(resolved).mtimeMs;
	} catch {
		return FALLBACK_PYTHON_STDLIB;
	}
	const cached = stdlibCache.get(resolved);
	if (cached && cached.mtimeMs === mtimeMs) return cached.names;
	try {
		const r = spawnSync(resolved, ["-c", "import sys,json;print(json.dumps(sorted(sys.stdlib_module_names)))"], {
			encoding: "utf8",
			timeout: 10_000,
		});
		const parsed = JSON.parse((r.stdout ?? "").trim()) as unknown;
		if (Array.isArray(parsed) && parsed.every((x) => typeof x === "string")) {
			const names = new Set(parsed as string[]);
			stdlibCache.set(resolved, { mtimeMs, names });
			return names;
		}
	} catch {}
	return FALLBACK_PYTHON_STDLIB;
}

/** Replace Python strings and comments with spaces (keeping newlines), so only real code is parsed. */
function stripPythonStringsAndComments(source: string): string {
	const out = new Array<string>(source.length);
	const blank = (from: number, to: number): void => {
		for (let k = from; k < to; k++) out[k] = source[k] === "\n" ? "\n" : " ";
	};
	let i = 0;
	while (i < source.length) {
		const ch = source[i]!;
		if (ch === "#") {
			let j = i;
			while (j < source.length && source[j] !== "\n") j++;
			blank(i, j);
			i = j;
			continue;
		}
		if (ch === '"' || ch === "'") {
			const triple = source.startsWith(ch.repeat(3), i);
			const quoteLen = triple ? 3 : 1;
			const start = i;
			i += quoteLen;
			while (i < source.length) {
				if (source[i] === "\\") {
					i += 2;
					continue;
				}
				if (triple) {
					if (source.startsWith(ch.repeat(3), i)) {
						i += 3;
						break;
					}
					i++;
				} else {
					if (source[i] === ch) {
						i++;
						break;
					}
					if (source[i] === "\n") break;
					i++;
				}
			}
			if (i > source.length) i = source.length;
			blank(start, i);
			continue;
		}
		out[i] = ch;
		i++;
	}
	return out.join("");
}

function pythonImportsOf(
	code: string,
	local: ReadonlySet<string>,
	stdlib: ReadonlySet<string> = FALLBACK_PYTHON_STDLIB,
): string[] {
	const clean = stripPythonStringsAndComments(code);
	const found = new Set<string>();
	const add = (name: string | undefined): void => {
		const top = name?.split(".")[0];
		if (top && !stdlib.has(top) && !local.has(top)) found.add(top);
	};
	const stmtRe = /(?:^|[;\n])[ \t]*(import|from)[ \t]+/g;
	for (const match of clean.matchAll(stmtRe)) {
		const keyword = match[1];
		const rest = clean.slice((match.index ?? 0) + match[0].length);
		if (keyword === "from") {
			const mod = /^([A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*)*)/.exec(rest);
			add(mod?.[1]);
		} else {
			const lineEnd = rest.search(/[\n;]/);
			const line = lineEnd < 0 ? rest : rest.slice(0, lineEnd);
			for (const part of line.split(",")) {
				const mod = /^[ \t]*([A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*)*)/.exec(part);
				add(mod?.[1]);
			}
		}
	}
	return [...found];
}

/** Declared needs plus python imports detected in the skill's scripts and fenced python blocks. */
export function detectSkillNeeds(
	entry: { baseDir: string; filePath: string },
	body: string,
	stdlib: ReadonlySet<string> = FALLBACK_PYTHON_STDLIB,
): SkillNeeds {
	let metadata: Record<string, unknown> | undefined;
	try {
		const parsed = parseFrontmatter<Record<string, unknown>>(readFileSync(entry.filePath, "utf-8"));
		metadata = parsed.frontmatter.metadata as Record<string, unknown> | undefined;
	} catch {}
	const declared = declaredNeedsOf(metadata);
	const pyFiles: string[] = [];
	// The skill's own modules and packages (any folder holding .py files): never libraries.
	const local = new Set<string>();
	const walkPy = (dir: string, depth: number, parents: string[]): void => {
		if (depth > 6) return;
		try {
			for (const e of readdirSync(dir, { withFileTypes: true })) {
				if (e.isDirectory()) {
					if (e.name.startsWith(".") || e.name === "node_modules") continue;
					walkPy(join(dir, e.name), depth + 1, [...parents, e.name]);
				} else if (e.isFile() && e.name.endsWith(".py")) {
					pyFiles.push(join(dir, e.name));
					for (const name of [...parents, basename(e.name, ".py")]) local.add(name);
				}
			}
		} catch {}
	};
	walkPy(entry.baseDir, 0, []);
	const byModule = new Map<string, PythonNeed>(declared.python.map((n) => [n.module, n]));
	const scan = (code: string): void => {
		for (const name of pythonImportsOf(code, local, stdlib)) {
			if (!byModule.has(name)) byModule.set(name, { module: name, package: packageForImport(name) });
		}
	};
	for (const file of pyFiles) {
		try {
			scan(readFileSync(file, "utf-8"));
		} catch {}
	}
	try {
		const reqs = readFileSync(join(entry.baseDir, "requirements.txt"), "utf-8");
		for (const raw of reqs.split(/\r?\n/)) {
			const spec = raw.split("#")[0]!.trim();
			if (!spec || spec.startsWith("-") || !isValidPythonSpec(spec)) continue;
			const base = spec.split(/[[<>=!~ ;]/)[0]!;
			const module = moduleForPackage(base);
			if (!byModule.has(module)) byModule.set(module, { module, package: spec });
		}
	} catch {}
	for (const block of body.matchAll(/```python\n([\s\S]*?)```/g)) {
		if (block[1]) scan(block[1]);
	}
	const node = detectNodeNeeds(entry.baseDir);
	const sidecar = readSkillSidecar(entry.baseDir);
	const programLines = detectProgramLines(body);
	const programs = [...declared.programs];
	for (const pl of programLines) {
		if (!programs.includes(pl.program)) programs.push(pl.program);
	}
	const references = [...new Set([...detectReferencedSkills(body), ...(sidecar.companionNames ?? [])])].filter(
		(name) => name.toLowerCase() !== basename(entry.baseDir).toLowerCase(),
	);
	return {
		programs,
		python: [...byModule.values()],
		node,
		keys: detectKeyNames(body),
		references,
		files: sidecar.repoFiles ?? [],
		programLines,
	};
}

/** Whether a SKILL.md file's frontmatter `compatibility` allows this system. */
export function skillFileCompatibilityAllows(filePath: string, platform: NodeJS.Platform = process.platform): boolean {
	try {
		const content = readFileSync(filePath, "utf-8");
		const { frontmatter } = parseFrontmatter<Record<string, unknown>>(content);
		return compatibilityAllows(frontmatter.compatibility, platform);
	} catch {
		return true;
	}
}

export interface SkillSources {
	/** The opened project's folder (its .agents/.pi/.claude skills); null for chat-only catalogs. */
	projectDir: string | null;
	/** Our own skills folder (`<data>/skills`). */
	oursDir: string;
	/** The chat whose disabled-skills list marks entries switched off (default bucket when absent). */
	sessionId?: string;
}

/**
 * The catalog for one chat: project sources (`.agents` > `.pi` > `.claude`
 * under the main folder) in precedence order, then ours. The first
 * definition of a name wins; later ones are kept, marked shadowed, for
 * Settings. Cached by source signature so mid-chat drops/edits show on
 * the next call.
 */
export function getSkillCatalog(sources: SkillSources): SkillCatalogEntry[] {
	const projectDirs: Array<{ label: string; dir: string }> = sources.projectDir
		? [
				{ label: ".agents", dir: join(sources.projectDir, ".agents", "skills") },
				{ label: ".pi", dir: join(sources.projectDir, ".pi", "skills") },
				{ label: ".claude", dir: join(sources.projectDir, ".claude", "skills") },
			]
		: [];
	const allDirs = [...projectDirs.map((d) => d.dir), sources.oursDir];
	const cacheKey = allDirs.join("\n");
	const signature = sourceSignature(allDirs);
	const cached = catalogCache.get(cacheKey);
	if (cached && cached.signature === signature) {
		return cached.entries.map((e) => ({ ...e, disabled: isSkillDisabled(e.name, sources.sessionId) }));
	}

	const loaded: LoadedSkillFile[] = [];
	const diagnosticsByPath = new Map<string, string[]>();
	const diagnosticSource = new Map<string, { label: string; source: "project" | "user" }>();
	const collect = (dir: string, label: string, source: "project" | "user"): void => {
		const result = loadSkillsFromDir({ dir, source });
		for (const d of result.diagnostics) {
			if (!d.path) continue;
			const list = diagnosticsByPath.get(d.path) ?? [];
			list.push(d.message);
			diagnosticsByPath.set(d.path, list);
			if (!diagnosticSource.has(d.path)) diagnosticSource.set(d.path, { label, source });
		}
		for (const skill of result.skills) loaded.push({ skill, sourceLabel: label, source });
	};
	for (const { label, dir } of projectDirs) collect(dir, label, "project");
	collect(sources.oursDir, "ours", "user");

	const seenNames = new Set<string>();
	const seenFiles = new Set<string>();
	const entries: SkillCatalogEntry[] = [];
	for (const { skill, sourceLabel, source } of loaded) {
		const fileKey = getResourcePathKey(skill.filePath);
		if (seenFiles.has(fileKey)) continue;
		seenFiles.add(fileKey);
		let savedPrompt = false;
		let argumentHint = "";
		let storeOrigin = "";
		let needs: SkillNeeds = emptySkillNeeds();
		let compatible = true;
		try {
			const content = readFileSync(skill.filePath, "utf-8");
			const { frontmatter } = parseFrontmatter<Record<string, unknown>>(content);
			compatible = compatibilityAllows(frontmatter.compatibility);
			const metadata = frontmatter.metadata as Record<string, unknown> | undefined;
			savedPrompt = metadata?.["runmyai.saved-prompt"] === "true";
			argumentHint = typeof frontmatter["argument-hint"] === "string" ? frontmatter["argument-hint"] : "";
			storeOrigin = typeof metadata?.["runmyai.store"] === "string" ? metadata["runmyai.store"] : "";
			needs = detectSkillNeeds({ baseDir: skill.baseDir, filePath: skill.filePath }, stripFrontmatter(content));
		} catch {}
		if (!compatible) continue;
		const shadowed = seenNames.has(skill.name);
		if (!shadowed) seenNames.add(skill.name);
		entries.push({
			name: skill.name,
			description: skill.description,
			filePath: skill.filePath,
			baseDir: skill.baseDir,
			sourceLabel,
			source,
			disableModelInvocation: skill.disableModelInvocation,
			savedPrompt,
			argumentHint,
			storeOrigin,
			shadowed,
			disabled: isSkillDisabled(skill.name, sources.sessionId),
			needs,
			diagnostics: diagnosticsByPath.get(skill.filePath) ?? [],
			sourceInfo: skill.sourceInfo,
		});
	}
	// Skill files the loader dropped (no description, unreadable frontmatter):
	// kept as broken entries (empty description + diagnostics) so Settings can
	// list them as "Can't load". They never reach the menu/open paths, which
	// skip empty descriptions, and get_commands hides them outside its
	// includeDisabled read. A working skill of the same name shadows them.
	const loadedNames = new Set(entries.map((e) => e.name));
	for (const [path, messages] of diagnosticsByPath) {
		if (seenFiles.has(getResourcePathKey(path))) continue;
		const meta = diagnosticSource.get(path) ?? { label: "ours", source: "user" as const };
		const baseDir = dirname(path);
		let name = basename(path) === "SKILL.md" ? basename(baseDir) : basename(path).replace(/\.md$/, "");
		let savedPrompt = false;
		let argumentHint = "";
		let storeOrigin = "";
		let needs: SkillNeeds = emptySkillNeeds();
		let compatible = true;
		try {
			const content = readFileSync(path, "utf-8");
			const { frontmatter } = parseFrontmatter<Record<string, unknown>>(content);
			compatible = compatibilityAllows(frontmatter.compatibility);
			if (typeof frontmatter.name === "string" && frontmatter.name.trim()) name = frontmatter.name.trim();
			const metadata = frontmatter.metadata as Record<string, unknown> | undefined;
			savedPrompt = metadata?.["runmyai.saved-prompt"] === "true";
			argumentHint = typeof frontmatter["argument-hint"] === "string" ? frontmatter["argument-hint"] : "";
			storeOrigin = typeof metadata?.["runmyai.store"] === "string" ? metadata["runmyai.store"] : "";
			needs = detectSkillNeeds({ baseDir, filePath: path }, stripFrontmatter(content));
		} catch {}
		if (!compatible) continue;
		entries.push({
			name,
			description: "",
			filePath: path,
			baseDir,
			sourceLabel: meta.label,
			source: meta.source,
			disableModelInvocation: false,
			savedPrompt,
			argumentHint,
			storeOrigin,
			shadowed: loadedNames.has(name),
			disabled: isSkillDisabled(name, sources.sessionId),
			needs,
			diagnostics: messages,
			sourceInfo: { path, source: "local", scope: meta.source, origin: "top-level", baseDir },
		});
	}
	catalogCache.set(cacheKey, { signature, entries });
	return entries.map((e) => ({ ...e, disabled: isSkillDisabled(e.name, sources.sessionId) }));
}

// ---------------------------------------------------------------------------
// Needs checking

export interface SkillNeedsCheck {
	missingPrograms: string[];
	missingPython: PythonNeed[];
	missingNode: NodeNeed[];
	missingKeys: string[];
	missingReferences: string[];
	missingFiles: RepoFileNeed[];
}

export interface SkillNeedsOptions {
	pythonPath?: string | null;
	nodeModulesDir?: string | null;
	pathDirs?: string[];
	savedKeyNames?: readonly string[];
	installedSkillNames?: readonly string[];
	baseDir?: string;
}

const siteEntriesCache = new Map<string, { signature: string; names: string[] }>();

function pythonSitePackagesDirs(pythonPath: string): string[] {
	const resolved = resolvePythonExecutable(pythonPath);
	if (!resolved) return [];
	const binDir = dirname(resolved);
	const envRoot = basename(binDir).toLowerCase() === "scripts" ? dirname(binDir) : dirname(binDir);
	const out: string[] = [];
	const add = (p: string): void => {
		try {
			if (statSync(p).isDirectory() && !out.includes(p)) out.push(p);
		} catch {}
	};
	add(join(envRoot, "Lib", "site-packages"));
	try {
		for (const name of readdirSync(join(envRoot, "lib"))) {
			if (name.startsWith("python")) {
				add(join(envRoot, "lib", name, "site-packages"));
				add(join(envRoot, "lib", name, "dist-packages"));
			}
		}
	} catch {}
	return out;
}

function pythonModuleInstalled(module: string, pythonPath: string): boolean {
	if (pythonStdlibNames(pythonPath).has(module)) return true;
	const wanted = module.toLowerCase();
	for (const dir of pythonSitePackagesDirs(pythonPath)) {
		let signature: string;
		try {
			signature = String(statSync(dir).mtimeMs);
		} catch {
			continue;
		}
		let cached = siteEntriesCache.get(dir);
		if (!cached || cached.signature !== signature) {
			try {
				cached = { signature, names: readdirSync(dir) };
				siteEntriesCache.set(dir, cached);
			} catch {
				continue;
			}
		}
		for (const entry of cached.names) {
			const lower = entry.toLowerCase();
			if (lower === wanted || lower.startsWith(`${wanted}.`)) return true;
		}
	}
	return false;
}

/**
 * What of [needs] the environment lacks: programs by PATH lookup over
 * [pathDirs], python libraries by their files in the shared env's
 * site-packages (stdlib from the cached interpreter query), Node packages
 * by their package.json in the shared node_modules, keys by the saved names
 * the app pushed, references by installed skill names, and copied repo files
 * by their `_repo/<path>` file.
 */
export async function checkSkillNeeds(needs: SkillNeeds, options: SkillNeedsOptions): Promise<SkillNeedsCheck> {
	const baseDirs = options.pathDirs ?? (process.env.PATH ?? "").split(delimiter).filter(Boolean);
	const dirs = [...baseDirs];
	if (!options.pathDirs) {
		if (options.pythonPath) dirs.push(dirname(options.pythonPath));
		if (options.nodeModulesDir) dirs.push(join(options.nodeModulesDir, ".bin"));
		const uvBin = join(dirname(dirname(process.env.RUNMYAI_SKILLS_PYTHON ?? "")), "uv-tools", "bin");
		if (process.env.RUNMYAI_SKILLS_PYTHON && existsSync(uvBin)) dirs.push(uvBin);
	}
	const missingPrograms = needs.programs.filter((program) => {
		const names = programFiles(program);
		return !dirs.some((dir) => names.some((name) => existsSync(join(dir, name))));
	});
	const missingPython = needs.python.filter((n) => {
		if (!options.pythonPath) return true;
		return !pythonModuleInstalled(n.module, options.pythonPath);
	});
	const missingNode = needs.node.filter((n) => {
		if (!options.nodeModulesDir) return true;
		const pkgDir = join(options.nodeModulesDir, ...n.name.split("/"));
		return !existsSync(join(pkgDir, "package.json"));
	});
	const saved = new Set(options.savedKeyNames ?? savedSkillKeys());
	const missingKeys = needs.keys.filter((key) => !saved.has(key));
	const installed = options.installedSkillNames
		? new Set(options.installedSkillNames.map((name) => name.toLowerCase()))
		: undefined;
	const missingReferences = installed ? needs.references.filter((ref) => !installed.has(ref.toLowerCase())) : [];
	const missingFiles = needs.files.filter((file) => {
		if (!options.baseDir) return true;
		return !existsSync(join(options.baseDir, "_repo", ...file.path.split("/")));
	});
	return { missingPrograms, missingPython, missingNode, missingKeys, missingReferences, missingFiles };
}

// ---------------------------------------------------------------------------
// Opening a skill

/**
 * The shared skills env's python: `RUNMYAI_SKILLS_PYTHON` when the app names
 * it, else the conventional `<data>/runtime/skills-env` python beside the
 * runtime (created on first install), when it is there.
 */
export function skillsPythonPathFor(agentDir: string): string | undefined {
	const fromEnv = process.env.RUNMYAI_SKILLS_PYTHON;
	if (fromEnv) return fromEnv;
	const candidate =
		process.platform === "win32"
			? join(dirname(dirname(agentDir)), "runtime", "skills-env", "Scripts", "python.exe")
			: join(dirname(dirname(agentDir)), "runtime", "skills-env", "bin", "python");
	return existsSync(candidate) ? candidate : undefined;
}

/**
 * The shared skills Node folder: `RUNMYAI_SKILLS_NODE` when the app names it,
 * else the conventional `<data>/runtime/skills-node` beside the runtime, when
 * it is there.
 */
export function skillsNodeDirFor(agentDir: string): string | undefined {
	const fromEnv = process.env.RUNMYAI_SKILLS_NODE;
	if (fromEnv) return fromEnv;
	const candidate = join(dirname(dirname(agentDir)), "runtime", "skills-node");
	return existsSync(candidate) ? candidate : undefined;
}

/** The shared node_modules folder inside [skillsNodeDirFor], when there is one. */
export function skillsNodeModulesFor(agentDir: string): string | undefined {
	const dir = skillsNodeDirFor(agentDir);
	return dir ? join(dir, "node_modules") : undefined;
}

export interface OpenSkillOptions extends SkillNeedsOptions {
	/** Tokens free in the context right now (the share is a quarter of this). */
	freeTokens?: number;
	contextWindow?: number;
	/** Installed skill names in this session (used to report missing referenced skills). */
	availableSkillNames?: readonly string[];
}

/** One missing python need as the model-facing lists spell it (module shown when it differs from the package). */
export function formatMissingNeed(n: PythonNeed): string {
	return n.package === n.module ? `Python library ${n.package}` : `Python library ${n.package} (import ${n.module})`;
}

export interface OpenSkillResult {
	text: string;
	cut: boolean;
	needs: SkillNeeds;
	missingPrograms: string[];
	missingPython: PythonNeed[];
	missingNode: NodeNeed[];
	missingKeys: string[];
	missingReferences: string[];
	missingFiles: RepoFileNeed[];
}

/**
 * Lines before the trimmed body starts in [content] (frontmatter plus any blank
 * lines the trim removed), so cut-line heading numbers count in the FILE the
 * model is told to read, not in the stripped body.
 */
const bodyLineOffset = (content: string): number => {
	const normalized = content
		.replace(/^\uFEFF/, "")
		.replace(/\r\n/g, "\n")
		.replace(/\r/g, "\n");
	let start = 0;
	if (normalized.startsWith("---")) {
		const end = normalized.indexOf("\n---", 3);
		if (end >= 0) start = end + 4;
	}
	const before = normalized.slice(0, start);
	const fmLines = before ? before.split("\n").length - 1 : 0;
	const rest = normalized.slice(start);
	const leading = rest.length - rest.trimStart().length;
	const leadingLines = rest.slice(0, leading).split("\n").length - 1;
	return fmLines + leadingLines;
};

const OUTLINE = (body: string, offset = 0): Array<{ text: string; line: number }> => {
	const headings: Array<{ text: string; line: number }> = [];
	const lines = body.split(/\r?\n/);
	for (let i = 0; i < lines.length; i++) {
		const m = /^#{1,6}\s+(.+?)\s*#*\s*$/.exec(lines[i]);
		if (m) headings.push({ text: m[1].trim(), line: offset + i + 1 });
	}
	return headings;
};

/** Detects other skill names referenced via Skill-tool instructions inside a skill body. */
export function detectReferencedSkills(body: string): string[] {
	const found = new Set<string>();
	const patterns = [
		/\bSkill\s+tool\s+(?:with|for|to\s+(?:call|run|invoke|load))\s+[`"']([A-Za-z0-9][A-Za-z0-9_-]*)[`"']/gi,
		/\bcall\s+(?:the\s+)?Skill(?:\s+tool)?\s+(?:with|on)\s+[`"']([A-Za-z0-9][A-Za-z0-9_-]*)[`"']/gi,
		/\buse\s+(?:the\s+)?[`"']([A-Za-z0-9][A-Za-z0-9_-]*)[`"']\s+skill\b/gi,
	];
	for (const re of patterns) {
		for (const m of body.matchAll(re)) {
			const name = m[1];
			if (name && name.toLowerCase() !== "skill" && name.toLowerCase() !== "ability") {
				found.add(name);
			}
		}
	}
	return [...found];
}

/**
 * Open one skill: its body (whole, or cut to its share of the free context with its headings and the
 * approved cut line), framed for the model, with a missing-needs note appended when something is
 * missing. Saved prompts substitute their `$ARGUMENTS` from [args] and carry no framing.
 */
export async function openSkill(
	entry: SkillCatalogEntry,
	args: string,
	options: OpenSkillOptions,
): Promise<OpenSkillResult> {
	const content = readFileSync(entry.filePath, "utf-8");
	const body = stripFrontmatter(content).trim();
	const needs = detectSkillNeeds(entry, body, pythonStdlibNames(options.pythonPath));
	const checked = await checkSkillNeeds(needs, {
		...options,
		baseDir: entry.baseDir,
		installedSkillNames: options.installedSkillNames ?? options.availableSkillNames,
	});
	const { missingPrograms, missingPython, missingNode, missingKeys, missingReferences, missingFiles } = checked;

	const mentionsSkillTool = /\bSkill\s+tool\b/i.test(body);
	const repoFiles = needs.files;
	const repoFilesLine =
		!entry.savedPrompt && repoFiles.length > 0
			? `Repo files for this skill are under ${join(entry.baseDir, "_repo")}/; ${repoFiles
					.map((f) => `${f.from} -> ${join(entry.baseDir, "_repo", ...f.path.split("/"))}`)
					.join("; ")}\n`
			: "";
	const framing = entry.savedPrompt
		? ""
		: `Instructions of the ${entry.name} skill (its files are in ${entry.baseDir}):\n${mentionsSkillTool ? "Where these instructions mention the Skill tool, use the ability tool.\n" : ""}${repoFilesLine}\n`;

	const free = options.freeTokens ?? options.contextWindow ?? 0;
	const share = Math.max(1000, Math.floor((free > 0 ? free : 4000) * 0.25));
	const headings = OUTLINE(body, bodyLineOffset(content));
	const cutLine = (count: number): string => {
		const list =
			count > 0
				? headings
						.slice(0, count)
						.map((h) => `${h.text} (line ${h.line})`)
						.join(", ")
				: "none";
		return `(The rest of ${entry.name} is cut here: it's longer than the room this chat has. Its sections: ${list}. Read ${entry.filePath} for the rest when you need it.)`;
	};

	let opened: string;
	let cut = false;
	const rendered = entry.savedPrompt ? substituteArgs(body, parseCommandArgs(args)) : `${framing}${body}`;
	if (estimateTextTokens(rendered) <= share) {
		opened = rendered;
	} else {
		cut = true;
		const source = entry.savedPrompt ? rendered : body;
		// Longest kept prefix (in characters) whose framed, cut-lined text still fits the share;
		// the headings list shrinks first when it alone busts the share.
		let headingCount = headings.length;
		const fitsWith = (prefix: string, count: number): boolean =>
			estimateTextTokens(`${framing}${prefix}${prefix ? "\n" : ""}${cutLine(count)}`) <= share;
		while (headingCount > 0 && !fitsWith("", headingCount)) headingCount--;
		let lo = 0;
		let hi = source.length;
		while (lo < hi) {
			const mid = (lo + hi + 1) >> 1;
			if (fitsWith(source.slice(0, mid), headingCount)) lo = mid;
			else hi = mid - 1;
		}
		let kept = source.slice(0, lo);
		const lastNl = kept.lastIndexOf("\n");
		if (lastNl > kept.length / 4) kept = kept.slice(0, lastNl);
		opened = `${framing}${kept}${kept ? "\n" : ""}${cutLine(headingCount)}`;
	}

	const notes: string[] = [];
	if (entry.diagnostics.length > 0) {
		notes.push(`Diagnostics: ${entry.diagnostics.join("; ")}.`);
	}
	const missing = [
		...missingPrograms,
		...missingPython.map(formatMissingNeed),
		...missingNode.map((n) => `Node library ${n.name}`),
		...missingKeys.map((k) => `key ${k}`),
		...missingFiles.map((f) => `file ${f.from}`),
	];
	if (missing.length > 0) {
		notes.push(
			`Not found: ${missing.join(", ")}. If you need them, install them (for a project, inside the project). If that fails, tell the user what's missing.`,
		);
	}
	if (!entry.savedPrompt && options.availableSkillNames) {
		const have = new Set(options.availableSkillNames.map((n) => n.toLowerCase()));
		const missingRefs = [...new Set([...detectReferencedSkills(body), ...missingReferences])].filter(
			(ref) => ref.toLowerCase() !== entry.name.toLowerCase() && !have.has(ref.toLowerCase()),
		);
		if (missingRefs.length > 0) {
			const avail = options.availableSkillNames.length > 0 ? options.availableSkillNames.join(", ") : "none";
			notes.push(`Referenced skill(s) not installed: ${missingRefs.join(", ")}. Available skills: ${avail}.`);
		}
	}
	if (!entry.savedPrompt && missing.length === 0) {
		notes.push(
			"If a program or library this skill uses is missing, install it the way the skill or the tool's own site says, then carry on.",
		);
	}
	const text = notes.length > 0 ? `${opened}\n\n${notes.join("\n")}` : opened;
	return {
		text,
		cut,
		needs,
		missingPrograms,
		missingPython,
		missingNode,
		missingKeys,
		missingReferences,
		missingFiles,
	};
}
