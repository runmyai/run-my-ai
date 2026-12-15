import { spawnSync } from "node:child_process";
import { existsSync, readdirSync, readFileSync, statSync } from "node:fs";
import { join } from "node:path";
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

export interface SkillNeeds {
	programs: string[];
	python: PythonNeed[];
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
// Switches (pushed by the app on set_safety; absent push keeps the last list)

let disabledSkillNames: string[] = [];

/** Replace the disabled-skill name list (the app's effective off list for the bound chat). */
export function setDisabledSkills(names: readonly string[]): void {
	disabledSkillNames = [...names];
}

export function isSkillDisabled(name: string): boolean {
	return disabledSkillNames.includes(name);
}

// ---------------------------------------------------------------------------
// Catalog loading (cached per source set; a changed dir or file reloads)

interface CatalogCache {
	signature: string;
	entries: SkillCatalogEntry[];
}

const catalogCache = new Map<string, CatalogCache>();

function sourceSignature(dirs: string[]): string {
	const parts: string[] = [];
	for (const dir of dirs) {
		try {
			parts.push(`${dir}:${statSync(dir).mtimeMs}`);
		} catch {
			parts.push(`${dir}:absent`);
		}
	}
	return parts.join("\n");
}

interface LoadedSkillFile {
	skill: Skill;
	sourceLabel: string;
	source: "project" | "user";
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
		programs: list("runmyai.needs-programs"),
		python: list("runmyai.needs-python").map((spec) => ({
			module: moduleForPackage(spec.split(/[<>=!~ ;]/)[0] ?? spec),
			package: spec,
		})),
	};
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
 * A small built-in stdlib list, used only until the env python can be asked for its own
 * `sys.stdlib_module_names` (cached per interpreter path + mtime): the common top-level modules.
 */
const FALLBACK_PYTHON_STDLIB: ReadonlySet<string> = new Set([
	"__future__",
	"abc",
	"argparse",
	"array",
	"ast",
	"asyncio",
	"base64",
	"binascii",
	"bisect",
	"calendar",
	"collections",
	"concurrent",
	"configparser",
	"contextlib",
	"copy",
	"csv",
	"dataclasses",
	"datetime",
	"decimal",
	"difflib",
	"email",
	"enum",
	"errno",
	"faulthandler",
	"fileinput",
	"fnmatch",
	"fractions",
	"ftplib",
	"functools",
	"gc",
	"getopt",
	"gettext",
	"glob",
	"gzip",
	"hashlib",
	"heapq",
	"html",
	"http",
	"importlib",
	"inspect",
	"io",
	"ipaddress",
	"itertools",
	"json",
	"keyword",
	"logging",
	"math",
	"mmap",
	"operator",
	"os",
	"pathlib",
	"pickle",
	"platform",
	"pprint",
	"queue",
	"random",
	"re",
	"secrets",
	"select",
	"shutil",
	"signal",
	"socket",
	"sqlite3",
	"statistics",
	"string",
	"struct",
	"subprocess",
	"sys",
	"sysconfig",
	"tempfile",
	"textwrap",
	"threading",
	"time",
	"tkinter",
	"tokenize",
	"trace",
	"traceback",
	"types",
	"typing",
	"unicodedata",
	"unittest",
	"urllib",
	"uuid",
	"warnings",
	"weakref",
	"xml",
	"zipfile",
	"zoneinfo",
	"zlib",
]);

const stdlibCache = new Map<string, { mtimeMs: number; names: ReadonlySet<string> }>();

function resolvePythonExecutable(pythonPath: string): string | undefined {
	if (pythonPath.includes("/") || pythonPath.includes("\\")) return pythonPath;
	for (const dir of (process.env.PATH ?? "").split(":").filter(Boolean)) {
		const candidate = join(dir, pythonPath);
		try {
			if (statSync(candidate).isFile()) return candidate;
		} catch {}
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

function localModuleNames(scriptsDir: string): Set<string> {
	const names = new Set<string>();
	try {
		for (const entry of readdirSync(scriptsDir, { withFileTypes: true })) {
			if (entry.isFile() && entry.name.endsWith(".py")) names.add(entry.name.slice(0, -3));
		}
	} catch {}
	return names;
}

function pythonImportsOf(
	code: string,
	local: ReadonlySet<string>,
	stdlib: ReadonlySet<string> = FALLBACK_PYTHON_STDLIB,
): string[] {
	const found = new Set<string>();
	for (const match of code.matchAll(/^\s*(?:import|from)\s+([A-Za-z_][\w]*)/gm)) {
		const name = match[1];
		if (name && !stdlib.has(name) && !local.has(name)) found.add(name);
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
	const scriptsDir = join(entry.baseDir, "scripts");
	const local = localModuleNames(scriptsDir);
	const byModule = new Map<string, PythonNeed>(declared.python.map((n) => [n.module, n]));
	const scan = (code: string): void => {
		for (const name of pythonImportsOf(code, local, stdlib)) {
			if (!byModule.has(name)) byModule.set(name, { module: name, package: packageForImport(name) });
		}
	};
	try {
		for (const entryName of readdirSync(scriptsDir, { withFileTypes: true })) {
			if (!entryName.isFile() || !entryName.name.endsWith(".py")) continue;
			try {
				scan(readFileSync(join(scriptsDir, entryName.name), "utf-8"));
			} catch {}
		}
	} catch {}
	for (const block of body.matchAll(/```python\n([\s\S]*?)```/g)) {
		if (block[1]) scan(block[1]);
	}
	return { programs: declared.programs, python: [...byModule.values()] };
}

export interface SkillSources {
	/** The opened project's folder (its .agents/.pi/.claude skills); null for chat-only catalogs. */
	projectDir: string | null;
	/** Our own skills folder (`<data>/skills`). */
	oursDir: string;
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
		return cached.entries.map((e) => ({ ...e, disabled: isSkillDisabled(e.name) }));
	}

	const loaded: LoadedSkillFile[] = [];
	const diagnosticsByPath = new Map<string, string[]>();
	const collect = (dir: string, label: string, source: "project" | "user"): void => {
		const result = loadSkillsFromDir({ dir, source });
		for (const d of result.diagnostics) {
			if (!d.path) continue;
			const list = diagnosticsByPath.get(d.path) ?? [];
			list.push(d.message);
			diagnosticsByPath.set(d.path, list);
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
		let needs: SkillNeeds = { programs: [], python: [] };
		try {
			const content = readFileSync(skill.filePath, "utf-8");
			const { frontmatter } = parseFrontmatter<Record<string, unknown>>(content);
			const metadata = frontmatter.metadata as Record<string, unknown> | undefined;
			savedPrompt = metadata?.["runmyai.saved-prompt"] === "true";
			needs = detectSkillNeeds({ baseDir: skill.baseDir, filePath: skill.filePath }, stripFrontmatter(content));
		} catch {}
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
			shadowed,
			disabled: isSkillDisabled(skill.name),
			needs,
			diagnostics: diagnosticsByPath.get(skill.filePath) ?? [],
			sourceInfo: skill.sourceInfo,
		});
	}
	catalogCache.set(cacheKey, { signature, entries });
	return entries.map((e) => ({ ...e, disabled: isSkillDisabled(e.name) }));
}

// ---------------------------------------------------------------------------
// Needs checking

export interface SkillNeedsCheck {
	missingPrograms: string[];
	missingPython: PythonNeed[];
}

/**
 * What of [needs] the environment lacks: programs by PATH lookup over
 * [pathDirs], python libraries by one batched probe in [pythonPath]
 * (the shared env's python; null means no env yet, so all python needs
 * read missing).
 */
export async function checkSkillNeeds(
	needs: SkillNeeds,
	options: { pythonPath?: string | null; pathDirs?: string[] },
): Promise<SkillNeedsCheck> {
	const dirs = options.pathDirs ?? (process.env.PATH ?? "").split(":").filter(Boolean);
	const missingPrograms = needs.programs.filter((program) => {
		const names = process.platform === "win32" ? [program, `${program}.exe`] : [program];
		return !dirs.some((dir) => names.some((name) => existsSync(join(dir, name))));
	});
	let missingPython: PythonNeed[] = [];
	if (needs.python.length > 0) {
		if (!options.pythonPath) {
			missingPython = [...needs.python];
		} else {
			const script = [
				"import importlib.util, json, sys",
				"print(json.dumps([m for m in sys.argv[1:] if importlib.util.find_spec(m) is None]))",
			].join("\n");
			const r = spawnSync(options.pythonPath, ["-c", script, ...needs.python.map((n) => n.module)], {
				encoding: "utf8",
				timeout: 10_000,
			});
			try {
				const parsed = JSON.parse((r.stdout ?? "").trim()) as unknown;
				missingPython = Array.isArray(parsed)
					? needs.python.filter((n) => parsed.includes(n.module))
					: [...needs.python];
			} catch {
				missingPython = [...needs.python];
			}
		}
	}
	return { missingPrograms, missingPython };
}

// ---------------------------------------------------------------------------
// Opening a skill

export interface OpenSkillOptions {
	/** Tokens free in the context right now (the share is a quarter of this). */
	freeTokens?: number;
	contextWindow?: number;
	pythonPath?: string | null;
	pathDirs?: string[];
}

export interface OpenSkillResult {
	text: string;
	cut: boolean;
	needs: SkillNeeds;
	missingPrograms: string[];
	missingPython: PythonNeed[];
}

const OUTLINE = (body: string): Array<{ text: string; line: number }> => {
	const headings: Array<{ text: string; line: number }> = [];
	const lines = body.split(/\r?\n/);
	for (let i = 0; i < lines.length; i++) {
		const m = /^#{1,6}\s+(.+?)\s*#*\s*$/.exec(lines[i]);
		if (m) headings.push({ text: m[1].trim(), line: i + 1 });
	}
	return headings;
};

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
	const { missingPrograms, missingPython } = await checkSkillNeeds(needs, options);

	const free = options.freeTokens ?? options.contextWindow ?? 0;
	const share = Math.max(1000, Math.floor((free > 0 ? free : 4000) * 0.25));
	const headings = OUTLINE(body);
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
	const rendered = entry.savedPrompt
		? substituteArgs(body, parseCommandArgs(args))
		: `Instructions of the ${entry.name} skill (its files are in ${entry.baseDir}):\n\n${body}`;
	if (estimateTextTokens(rendered) <= share) {
		opened = rendered;
	} else {
		cut = true;
		const framing = entry.savedPrompt
			? ""
			: `Instructions of the ${entry.name} skill (its files are in ${entry.baseDir}):\n\n`;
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

	const missing = [
		...missingPrograms,
		...missingPython.map((n) =>
			n.package === n.module ? `Python library ${n.package}` : `Python library ${n.package} (import ${n.module})`,
		),
	];
	const text =
		missing.length > 0
			? `${opened}\n\nMissing: ${missing.join(", ")}. Say exactly what's missing and how to get it, try another way first, and carry on with the rest.`
			: opened;
	return { text, cut, needs, missingPrograms, missingPython };
}
