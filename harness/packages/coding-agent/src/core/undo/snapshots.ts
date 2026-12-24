import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import {
	appendFileSync,
	existsSync,
	mkdirSync,
	readdirSync,
	readFileSync,
	realpathSync,
	statSync,
	writeFileSync,
} from "node:fs";
import { dirname, join, relative, resolve, sep } from "node:path";

/** Files over this size are never copied into a snapshot (undo is for edits). */
export const SNAPSHOT_MAX_FILE_BYTES = 5 * 1024 * 1024;

/**
 * Folder-skip patterns shipped with the undo copy (from the common
 * .gitignore templates: dependency and cache folders, never a folder
 * by its name alone beyond these template patterns). The folder's own
 * `.gitignore` is honoured by git itself on top of these.
 */
const SKIP_PATTERNS = [
	"build*/",
	"node_modules/",
	".venv/",
	"venv/",
	"__pycache__/",
	".tox/",
	".nox/",
	".mypy_cache/",
	".pytest_cache/",
	".ruff_cache/",
	"*.egg-info/",
	".eggs/",
	"target/",
	".git/",
	".svn/",
	".hg/",
];

/** Directory names the size walk never descends into (their trees are skipped whole, by pattern or by marker). */
const PRUNED_DIR_NAMES = new Set([
	"node_modules",
	".venv",
	"venv",
	"__pycache__",
	".tox",
	".nox",
	".mypy_cache",
	".pytest_cache",
	".ruff_cache",
	"target",
	".git",
	".svn",
	".hg",
]);

/**
 * A folder's identity path: absolute, with symlinks resolved when it
 * exists. `/x/proj`, `/x/proj/` and a symlink to the same folder are one
 * folder. Falls back to the resolved absolute path when it cannot be
 * read (a folder that does not exist yet still gets a stable name).
 */
export function canonicalFolderPath(folder: string): string {
	const resolved = resolve(folder);
	try {
		return realpathSync(resolved);
	} catch {
		return resolved;
	}
}

/**
 * The shadow repo directory name for one folder: derived from the
 * folder's canonical path, never from its position in a list, so the
 * same folder always maps to the same repo (across restarts and list
 * changes) and two folders never share one history.
 */
export function snapshotRepoName(folder: string): string {
	const hash = createHash("sha256").update(canonicalFolderPath(folder)).digest("hex").slice(0, 16);
	return `f-${hash}`;
}

/** Whether [folder] is the chat [chatId]'s own files folder (`<chat id>/files`), wherever the chats folder is. */
export function isOwnFilesFolder(folder: string, chatId: string): boolean {
	const parts = folder.split(/[\\/]+/).filter(Boolean);
	return parts.at(-1) === "files" && parts.at(-2) === chatId;
}

/**
 * A chat id made safe to join into a path: session ids come from the wire,
 * so anything outside `[A-Za-z0-9._-]` folds to `_` (and a bare `.`/`..`
 * becomes `_`), never a separator or a traversal.
 */
export function undoSafeChatId(chatId: string): string {
	const cleaned = chatId.replace(/[^A-Za-z0-9._-]/g, "_");
	return cleaned === "" || cleaned === "." || cleaned === ".." ? "_" : cleaned;
}

/**
 * The folders a chat snapshots and may restore, canonicalised and
 * deduped: the session cwd, its main folder and its extras. A Chat-kind
 * chat tracks exactly one folder (its own cwd) — its extras are never
 * snapshotted or restored, even if one is stored later.
 */
export function undoTrackedFolders(input: {
	cwd: string;
	mainFolder: string | null;
	extraFolders: readonly string[];
	kind: "chat" | "code" | null;
}): string[] {
	const folders: string[] = [];
	const seen = new Set<string>();
	const add = (folder: string | null | undefined): void => {
		if (!folder) return;
		const canonical = canonicalFolderPath(folder);
		if (seen.has(canonical)) return;
		seen.add(canonical);
		folders.push(canonical);
	};
	add(input.cwd);
	if (input.kind !== "chat") {
		add(input.mainFolder);
		for (const folder of input.extraFolders) add(folder);
	}
	return folders;
}

/** git's name for a file with nothing in it. */
const EMPTY_BLOB = "e69de29bb2d1d6434b8b29ae775ad8c2e48c5391";

/** Every folder above [paths] ("a/b/c.txt": "a/b" and "a"). */
export function parentFolders(paths: Iterable<string>): Set<string> {
	const out = new Set<string>();
	for (const path of paths) {
		for (let at = path.lastIndexOf("/"); at > 0; at = path.lastIndexOf("/", at - 1)) {
			const dir = path.slice(0, at);
			if (out.has(dir)) break;
			out.add(dir);
		}
	}
	return out;
}

/** Whether [rel] was kept out of a copy: named in its `excluded`, itself or a folder it is in ("node_modules/"). */
export function isKeptOut(excluded: ReadonlySet<string>, rel: string): boolean {
	if (excluded.has(rel)) return true;
	for (let at = rel.indexOf("/"); at >= 0; at = rel.indexOf("/", at + 1)) {
		if (excluded.has(rel.slice(0, at + 1))) return true;
	}
	return false;
}

/** The app user's extra skip patterns (Settings), added to the shipped patterns at the next snapshot. */
let userSkipPatterns: string[] = [];
let userSkipVersion = 0;

/** Replace the user's undo skip patterns (validated by the caller); takes effect at the next snapshot. */
export function setUndoSkipPatterns(patterns: readonly string[]): void {
	userSkipPatterns = [...patterns];
	userSkipVersion++;
}

let gitAvailableCache: boolean | undefined;

/** Whether a `git` is on PATH (the harness runs with the user's PATH). Cached: it does not change mid-session. */
export function undoGitAvailable(): boolean {
	if (gitAvailableCache === undefined) {
		const r = spawnSync("git", ["--version"], { encoding: "utf8" });
		gitAvailableCache = r.status === 0;
	}
	return gitAvailableCache;
}

export interface SnapshotResult {
	commit: string;
	tree: string;
	/** True when the tree was unchanged since the last snapshot: no new commit was made. */
	deduped: boolean;
	/**
	 * Work-tree-relative paths present on disk but kept out of this snapshot
	 * (oversized, Python environments, skip patterns, the app data folder,
	 * git-ignored) — recorded so a later restore never reads "absent in the
	 * snapshot" as "created later" for these. A folder kept out whole is one entry, "node_modules/".
	 */
	excluded: string[];
	/** The other folders that hold no copied file (see `withoutCopy`); absent when they could not be listed. */
	dirs?: string[];
}

/**
 * A literal relative path as a gitignore pattern (glob metacharacters
 * escaped, so a file named `a*b.txt` stays one file instead of a pattern).
 */
function escapeGitignoreLiteral(relPosix: string): string {
	return relPosix
		.split("/")
		.map((seg) =>
			seg
				.replace(/\\/g, "\\\\")
				.replace(/[*?[\]]/g, (c) => `\\${c}`)
				.replace(/^([#!])/, "\\$1")
				.replace(/ $/, "\\ "),
		)
		.join("/");
}

/**
 * One chat folder's hidden snapshot history: a bare Git repository kept
 * outside the folder (its own index file, never a `.git` in the work
 * tree), snapshotting the whole folder before/after each step so
 * command changes can be undone too. The mechanism is the measured
 * shadow-repo one (temp index + write-tree + commit-tree).
 */
export class ShadowSnapshots {
	readonly repoDir: string;
	readonly workTree: string;
	/** Absolute folders never snapshotted (the app's chats/undo/secrets/agent dirs), wherever they sit. */
	private readonly excludeDirs: string[];
	private excludeReady = false;
	private skipVersionApplied = -1;
	/** What this process's last whole-folder snapshot found without a copy (a one-file snapshot carries it on). */
	private lastWithoutCopy: { excluded: string[]; dirs?: string[] } | undefined;

	constructor(repoDir: string, workTree: string, excludeDirs: readonly string[] = []) {
		this.repoDir = repoDir;
		this.workTree = canonicalFolderPath(workTree);
		// An excluded dir that contains the work tree itself never applies: a
		// Chat-kind chat's cwd is <data>/chats/Chat/<id>/files, inside the
		// chats dir, and excluding the ancestor would empty every snapshot.
		// Candidates only ever live under the work tree, so ancestor excludes
		// can only ever wrongly drop the folder's own files.
		this.excludeDirs = excludeDirs
			.map((d) => canonicalFolderPath(d))
			.filter((d) => !(this.workTree === d || this.workTree.startsWith(d + sep)));
	}

	/** Whether absolute [path] is inside one of the never-snapshot folders. */
	private isInExcludeDir(path: string): boolean {
		const abs = resolve(path);
		return this.excludeDirs.some((d) => abs === d || abs.startsWith(d + sep));
	}

	/** The excluded folders inside the work tree, as anchored exclude patterns. */
	private excludeDirPatterns(): string[] {
		const patterns: string[] = [];
		for (const dir of this.excludeDirs) {
			const rel = relative(this.workTree, dir);
			if (rel && !rel.startsWith("..")) patterns.push(`/${escapeGitignoreLiteral(rel.split(sep).join("/"))}/`);
		}
		return patterns;
	}

	private get indexFile(): string {
		return join(this.repoDir, "idx");
	}

	private git(args: string[]): string {
		const r = spawnSync("git", ["--git-dir", this.repoDir, "--work-tree", this.workTree, ...args], {
			encoding: "utf8",
			maxBuffer: 128 * 1024 * 1024,
			env: {
				...process.env,
				GIT_INDEX_FILE: this.indexFile,
				GIT_AUTHOR_NAME: "Run My AI",
				GIT_AUTHOR_EMAIL: "undo@runmyai.local",
				GIT_COMMITTER_NAME: "Run My AI",
				GIT_COMMITTER_EMAIL: "undo@runmyai.local",
			},
		});
		if (r.status !== 0) {
			throw new Error(`git ${args[0]} failed: ${(r.stderr ?? "").trim() || `exit ${r.status}`}`);
		}
		return (r.stdout ?? "").trim();
	}

	private gitRaw(args: string[]): string {
		const r = spawnSync("git", ["--git-dir", this.repoDir, "--work-tree", this.workTree, ...args], {
			encoding: "utf8",
			maxBuffer: 128 * 1024 * 1024,
			env: { ...process.env, GIT_INDEX_FILE: this.indexFile },
		});
		if (r.status !== 0) {
			throw new Error(`git ${args[0]} failed: ${(r.stderr ?? "").trim() || `exit ${r.status}`}`);
		}
		return r.stdout ?? "";
	}

	/** Creates the bare repo on first use; true when it is new. */
	private create(): boolean {
		if (existsSync(join(this.repoDir, "HEAD"))) return false;
		mkdirSync(join(this.repoDir, "info"), { recursive: true });
		// A copy holds the file's own bytes: neither the PC's Git settings (Git for Windows turns line ends into CRLF)
		// nor the folder's .gitattributes may change them.
		writeFileSync(join(this.repoDir, "info", "attributes"), "* -text -ident\n");
		const r = spawnSync("git", ["init", "-q", "--bare", this.repoDir], { encoding: "utf8" });
		if (r.status !== 0) throw new Error(`git init failed: ${(r.stderr ?? "").trim()}`);
		// (Windows' paths of more than 260 characters)
		appendFileSync(join(this.repoDir, "config"), "[core]\n\tlongpaths = true\n");
		return true;
	}

	/** Creates the bare repo and its exclude file on first use. */
	init(): void {
		const fresh = this.create();
		if (fresh || !existsSync(join(this.repoDir, "info", "exclude"))) this.regenerateExclude();
	}

	/**
	 * Rebuilds `info/exclude`: the shipped skip patterns plus every file
	 * currently over the size limit and every Python-environment folder
	 * (found by its `pyvenv.cfg`), as anchored paths. Runs at init; the
	 * per-snapshot candidate exclusion below covers files that appear or
	 * grow later, before anything is hashed into the object store.
	 */
	regenerateExclude(): void {
		const patterns = [...SKIP_PATTERNS, ...userSkipPatterns, ...this.excludeDirPatterns()];
		const walk = (dir: string, depth: number): void => {
			if (depth > 14) return;
			let entries: string[];
			try {
				entries = readdirSync(dir);
			} catch {
				return;
			}
			if (existsSync(join(dir, "pyvenv.cfg")) && resolve(dir) !== this.workTree) {
				patterns.push(`/${escapeGitignoreLiteral(relative(this.workTree, dir).split(sep).join("/"))}/`);
				return;
			}
			for (const name of entries) {
				const full = join(dir, name);
				if (this.isInExcludeDir(full)) continue;
				let st: ReturnType<typeof statSync>;
				try {
					st = statSync(full);
				} catch {
					continue;
				}
				if (st.isDirectory()) {
					if (!PRUNED_DIR_NAMES.has(name)) walk(full, depth + 1);
				} else if (st.size > SNAPSHOT_MAX_FILE_BYTES) {
					patterns.push(`/${escapeGitignoreLiteral(relative(this.workTree, full).split(sep).join("/"))}`);
				}
			}
		};
		if (existsSync(this.workTree)) walk(this.workTree, 0);
		writeFileSync(join(this.repoDir, "info", "exclude"), `${[...new Set(patterns)].join("\n")}\n`);
		this.excludeReady = true;
		this.skipVersionApplied = userSkipVersion;
	}

	/** The latest snapshot commit, or undefined before the first. */
	lastCommit(): string | undefined {
		try {
			return this.git(["rev-parse", "--verify", "-q", "HEAD"]) || undefined;
		} catch {
			return undefined;
		}
	}

	treeOf(commit: string): string {
		return this.git(["rev-parse", `${commit}^{tree}`]);
	}

	/** Paths whose content differs between two snapshot commits (either may be a tree sha). */
	changedPaths(from: string, to: string): string[] {
		if (from === to) return [];
		const out = this.gitRaw(["diff", "--name-only", "-z", from, to]);
		return out.split("\0").filter((p) => p.length > 0);
	}

	/** Whether [commit] exists in this repo (a pruned repo reads as no snapshot). */
	hasCommit(commit: string): boolean {
		try {
			return this.git(["rev-parse", "--verify", "-q", `${commit}^{commit}`]).length > 0;
		} catch {
			return false;
		}
	}

	/** The parent commit, or undefined at the root commit. */
	parentCommit(commit: string): string | undefined {
		try {
			return this.git(["rev-parse", `${commit}^`]) || undefined;
		} catch {
			return undefined;
		}
	}

	/** Every/blob entry in a commit's tree, by work-tree-relative path. */
	treeFiles(commit: string): Map<string, { sha: string; size: number; mode: string }> {
		const out = this.gitRaw(["ls-tree", "-r", "-l", "-z", commit]);
		const files = new Map<string, { sha: string; size: number; mode: string }>();
		for (const entry of out.split("\0")) {
			if (!entry) continue;
			const tab = entry.indexOf("\t");
			if (tab < 0) continue;
			const meta = entry.slice(0, tab).split(/\s+/);
			const path = entry.slice(tab + 1);
			const size = Number(meta[3]);
			files.set(path, { sha: meta[2], size: Number.isFinite(size) ? size : 0, mode: meta[0] });
		}
		return files;
	}

	/** A blob's bytes at [commit], or undefined when the path is absent there. */
	readBlob(commit: string, relPath: string): Buffer | undefined {
		const r = spawnSync(
			"git",
			["--git-dir", this.repoDir, "--work-tree", this.workTree, "cat-file", "blob", `${commit}:${relPath}`],
			{ maxBuffer: 128 * 1024 * 1024, env: { ...process.env, GIT_INDEX_FILE: this.indexFile } },
		);
		return r.status === 0 ? r.stdout : undefined;
	}

	/**
	 * A blob's bytes as the work tree would hold them: `cat-file --filters`
	 * applies the configured smudge conversion (CRLF expansion, LFS) to the
	 * stored (clean-side) blob, so a restore writes the user's bytes back —
	 * never the raw blob. When the filters fail on a blob that exists (an
	 * unfetched LFS pointer, say), undefined is returned so the restore is
	 * refused rather than writing the stored bytes as the file's content.
	 */
	readBlobFiltered(commit: string, relPath: string): Buffer | undefined {
		const r = spawnSync(
			"git",
			["--git-dir", this.repoDir, "--work-tree", this.workTree, "cat-file", "--filters", `${commit}:${relPath}`],
			{ maxBuffer: 128 * 1024 * 1024, env: { ...process.env, GIT_INDEX_FILE: this.indexFile } },
		);
		return r.status === 0 ? r.stdout : undefined;
	}

	/**
	 * The blob id [bytes] would store for [relPath] (the clean filter applied,
	 * via `git hash-object --path`), or undefined when git cannot say. Used to
	 * compare a work-tree file against a snapshot tree entry like with like.
	 */
	filteredBlobSha(relPath: string, bytes: Buffer): string | undefined {
		const r = spawnSync(
			"git",
			["--git-dir", this.repoDir, "--work-tree", this.workTree, "hash-object", "--path", relPath, "--stdin"],
			{
				maxBuffer: 1024 * 1024,
				env: { ...process.env, GIT_INDEX_FILE: this.indexFile },
				input: bytes,
			},
		);
		if (r.status !== 0) return undefined;
		const out = (r.stdout ?? "").toString().trim();
		return /^[0-9a-f]{40}$/.test(out) ? out : undefined;
	}

	/** Stores [bytes] as a version of [relPath] beside the copies and answers its blob id; undefined when git cannot. */
	store(relPath: string, bytes: Buffer): string | undefined {
		// (no `init`: a chat that only reads needs no walk over the folder, and the first copy still makes it)
		try {
			this.create();
		} catch {
			return undefined;
		}
		const r = spawnSync(
			"git",
			["--git-dir", this.repoDir, "--work-tree", this.workTree, "hash-object", "-w", "--path", relPath, "--stdin"],
			{ env: { ...process.env, GIT_INDEX_FILE: this.indexFile }, input: bytes },
		);
		const blob = (r.stdout ?? "").toString().trim();
		return r.status === 0 && /^[0-9a-f]{40}$/.test(blob) ? blob : undefined;
	}

	/** The diff hunks between two stored versions (blob ids); undefined when either is not text. */
	hunks(from: string, to: string): string | undefined {
		const out = this.gitRaw(["diff", "--no-color", "--no-ext-diff", "--no-textconv", "-U2", from, to]);
		const start = out.search(/^@@ /m);
		return start < 0 ? undefined : out.slice(start).trimEnd();
	}

	/** Named-status diff between two commits (renames read as delete + add). */
	diffEntries(from: string, to: string): Array<{ path: string; kind: "added" | "modified" | "deleted" }> {
		if (from === to) return [];
		const out = this.gitRaw(["diff", "--name-status", "-z", "--no-renames", from, to]);
		const tokens = out.split("\0");
		const entries: Array<{ path: string; kind: "added" | "modified" | "deleted" }> = [];
		for (let i = 0; i + 1 < tokens.length; i += 2) {
			const status = tokens[i];
			const path = tokens[i + 1];
			if (!status || !path) continue;
			const kind = status.startsWith("A") ? "added" : status.startsWith("D") ? "deleted" : "modified";
			entries.push({ path, kind });
		}
		return entries;
	}

	/** The unified diff of one path between two commits; undefined for binary content. */
	diffText(from: string, to: string, relPath: string): string | undefined {
		const a = this.readBlob(from, relPath);
		const b = this.readBlob(to, relPath);
		const isBinary = (buf: Buffer | undefined): boolean => buf?.includes(0) ?? false;
		if (isBinary(a) || isBinary(b)) return undefined;
		const out = this.gitRaw(["diff", "--no-renames", from, to, "--", relPath]);
		return out.trim() ? out : undefined;
	}

	/**
	 * Runs one git command prefix over [paths] in argv-sized batches (a folder can hold thousands of excluded paths). A
	 * whole command line has at most 32,767 characters on Windows.
	 */
	private gitMany(prefix: string[], paths: readonly string[]): void {
		let batch: string[] = [];
		let length = 0;
		for (const path of paths) {
			if (batch.length === 200 || (batch.length > 0 && length + path.length > 24_000)) {
				this.git([...prefix, ...batch]);
				batch = [];
				length = 0;
			}
			batch.push(path);
			length += path.length + 3;
		}
		if (batch.length > 0) this.git([...prefix, ...batch]);
	}

	/** Whether [relPath] matches one user skip pattern (gitignore-style, segment-wise). */
	private matchesUserSkip(relPath: string): boolean {
		const segs = relPath.split("/");
		const glob = (seg: string, p: string): boolean => {
			const re = new RegExp(
				"^" +
					p
						.replace(/[.+^${}()|[\]\\]/g, "\\$&")
						.replace(/\*/g, "[^/]*")
						.replace(/\?/g, "[^/]") +
					"$",
			);
			return re.test(seg);
		};
		// `**` matches zero or more whole segments; a fully-consumed pattern
		// matches a leading directory prefix too (its contents follow).
		const matchFrom = (patSegs: string[], pi: number, si: number): boolean => {
			if (pi === patSegs.length) return true;
			const p = patSegs[pi]!;
			if (p === "**") {
				for (let k = si; k <= segs.length; k++) {
					if (matchFrom(patSegs, pi + 1, k)) return true;
				}
				return false;
			}
			if (si >= segs.length) return false;
			return glob(segs[si]!, p) && matchFrom(patSegs, pi + 1, si + 1);
		};
		for (const raw of userSkipPatterns) {
			const pat = raw.replace(/^\//, "").replace(/\/$/, "");
			if (!pat) continue;
			const patSegs = pat.split("/");
			if (patSegs.length === 1) {
				if (patSegs[0] === "**") return true;
				if (segs.some((seg) => glob(seg, patSegs[0]!))) return true;
			} else if (matchFrom(patSegs, 0, 0)) {
				return true;
			}
		}
		return false;
	}

	/**
	 * What is in the folder without a copy, after a whole snapshot: `excluded`, the paths kept out ([drop] and the
	 * ignored ones; a folder kept out whole is one entry, "node_modules/"), so a restore can tell "excluded then" from
	 * "created later"; `dirs`, the other folders that hold no copied file (empty, or with only kept-out paths in them),
	 * which a tree of files does not name.
	 */
	private withoutCopy(drop: readonly string[]): { excluded: string[]; dirs?: string[] } {
		const list = (...args: string[]) =>
			this.gitRaw(["ls-files", "-z", "-o", ...args, "--exclude-standard", "--directory"])
				.split("\0")
				.filter((x) => x.length > 0);
		const plain = list().filter((x) => x.endsWith("/"));
		// (git names a folder with only ignored folders in it as ignored too)
		const excluded = new Set(list("-i").filter((x) => !plain.includes(x)));
		for (const rel of drop) {
			let isDir = false;
			try {
				isDir = statSync(join(this.workTree, rel)).isDirectory();
			} catch {}
			excluded.add(isDir ? `${rel}/` : rel);
		}
		const dirs: string[] = [];
		const walk = (rel: string): void => {
			if (excluded.has(`${rel}/`)) return;
			dirs.push(rel);
			try {
				for (const e of readdirSync(join(this.workTree, rel), { withFileTypes: true })) {
					if (e.isDirectory()) walk(`${rel}/${e.name}`);
				}
			} catch {}
		};
		for (const top of plain) walk(top.slice(0, -1));
		// (git never names a repository's own folder)
		const copied = this.gitRaw(["ls-files", "-z"]).split("\0");
		for (const dir of ["", ...parentFolders(copied), ...dirs]) {
			const repo = dir ? `${dir}/.git` : ".git";
			if (existsSync(join(this.workTree, repo))) excluded.add(`${repo}/`);
		}
		return { excluded: [...excluded].sort(), dirs };
	}

	/**
	 * Snapshots the folder now. Identical trees reuse the previous
	 * commit (deduped) instead of adding an empty one.
	 */
	snapshot(label: string): SnapshotResult {
		this.init();
		if (!this.excludeReady || this.skipVersionApplied !== userSkipVersion) this.regenerateExclude();
		// Decide what stays out BEFORE git hashes anything: a plain
		// `add -A` followed by dropping paths from the index would already
		// have copied an oversized file's blob into the object store (a
		// 5 GB download would land in <data>/undo/). Oversized, Python-
		// environment, data-folder and newly-skipped paths leave the index
		// (batched), then the add excludes them via temporary anchored
		// patterns appended to the exclude file (any number, no argv ceiling).
		const excluded = this.excludedCandidates();
		const skipTracked = this.gitRaw(["ls-files", "-z"])
			.split("\0")
			.filter((x) => x.length > 0 && this.matchesUserSkip(x));
		const drop = [...new Set([...excluded, ...skipTracked])];
		if (drop.length > 0) {
			this.gitMany(["rm", "-r", "--cached", "-q", "--ignore-unmatch", "--"], drop);
		}
		// Keep the drop paths out of the add itself via temporary anchored
		// exclude patterns (no argv ceiling, and nothing oversized is hashed).
		const excludeFile = join(this.repoDir, "info", "exclude");
		let savedExclude: string | undefined;
		if (drop.length > 0) {
			try {
				savedExclude = readFileSync(excludeFile, "utf8");
			} catch {}
			writeFileSync(
				excludeFile,
				`${savedExclude ?? ""}${drop.map((x) => `/${escapeGitignoreLiteral(x)}`).join("\n")}\n`,
			);
		}
		try {
			this.git(["add", "-A", "--", "."]);
		} finally {
			if (savedExclude !== undefined) writeFileSync(excludeFile, savedExclude);
		}
		const tree = this.git(["write-tree"]);
		const present = this.withoutCopy(drop);
		this.lastWithoutCopy = present;
		const prev = this.lastCommit();
		if (prev && this.treeOf(prev) === tree) {
			return { commit: prev, tree, deduped: true, ...present };
		}
		const args = ["commit-tree", tree, "-m", label];
		if (prev) args.push("-p", prev);
		const commit = this.git(args);
		this.git(["update-ref", "HEAD", commit]);
		return { commit, tree, deduped: false, ...present };
	}

	/**
	 * Snapshots only [relPaths] (work-tree-relative): the last snapshot's tree with those paths as they are on
	 * disk now (changed, added or deleted), with no walk of the folder. The rules of a whole snapshot hold:
	 * ignored, skipped, oversized and Python-environment paths stay out. Without an earlier whole snapshot in
	 * this process (its excluded list is needed for restores) it takes a whole one instead.
	 */
	snapshotPaths(label: string, relPaths: readonly string[]): SnapshotResult {
		this.init();
		const prev = this.lastCommit();
		if (!prev || this.lastWithoutCopy === undefined || this.skipVersionApplied !== userSkipVersion) {
			return this.snapshot(label);
		}
		const without = this.lastWithoutCopy;
		const keep = relPaths.filter((rel) => {
			if (!rel || rel.startsWith("..") || rel.split("/").some((seg) => PRUNED_DIR_NAMES.has(seg))) return false;
			const full = join(this.workTree, rel);
			if (this.isInExcludeDir(full) || this.matchesUserSkip(rel) || this.pyvenvRoot(dirname(full))) return false;
			try {
				const st = statSync(full);
				if (!st.isFile() || st.size > SNAPSHOT_MAX_FILE_BYTES) return false;
			} catch {
				// Not on disk: a deletion to record when the last snapshot had it, else nothing (a file about to be made).
				return this.gitRaw(["ls-files", "-z", "--", rel]).length > 0;
			}
			return true;
		});
		// Ignored paths (the folder's .gitignore, the shipped patterns) stay out as in a whole snapshot.
		const ignored = new Set(
			keep.length === 0
				? []
				: (
						spawnSync(
							"git",
							[
								"--git-dir",
								this.repoDir,
								"--work-tree",
								this.workTree,
								"check-ignore",
								"-z",
								"--stdin",
								"--no-index",
							],
							{
								encoding: "utf8",
								input: `${keep.join("\0")}\0`,
								env: { ...process.env, GIT_INDEX_FILE: this.indexFile },
							},
						).stdout ?? ""
					)
						.split("\0")
						.filter((x) => x.length > 0),
		);
		const add = keep.filter((rel) => !ignored.has(rel));
		if (add.length > 0) this.gitMany(["add", "-A", "--"], add);
		const tree = this.git(["write-tree"]);
		if (this.treeOf(prev) === tree) return { commit: prev, tree, deduped: true, ...without };
		const commit = this.git(["commit-tree", tree, "-m", label, "-p", prev]);
		this.git(["update-ref", "HEAD", commit]);
		return { commit, tree, deduped: false, ...without };
	}

	/** Packs the store's loose copies when git thinks there are enough of them (cheap when there are not). */
	pack(): void {
		try {
			this.git(["gc", "--auto", "--quiet"]);
		} catch {
			// A failed pack leaves the copies as they are: they still restore.
		}
	}

	/**
	 * Paths (relative to the work tree) that must not enter the next
	 * tree: every currently-oversized file and every Python-environment
	 * folder among the paths git reports as changed or untracked (with
	 * the shadow repo's exclude file in effect, so the shipped skip
	 * patterns and the folder's `.gitignore` are already applied).
	 * Environment folders collapse to their root directory; deleted
	 * paths stat-fail and are kept — staging their deletion is the
	 * change to record.
	 */
	private excludedCandidates(): string[] {
		const list = () =>
			this.gitRaw(["ls-files", "-z", "-m", "-o", "--exclude-standard"])
				.split("\0")
				.filter((p) => p.length > 0);
		let changed = list();
		// A project in the folder with a git repository of its own (`cargo new`, `create-next-app`) is one unreadable entry
		// ("app/") to git, unless a path inside it is already known: each gets a stand-in path, which the add drops again.
		for (let depth = 0; depth < 14; depth++) {
			const nested = changed.filter((p) => p.endsWith("/"));
			if (nested.length === 0) break;
			for (const rel of nested) {
				this.git(["update-index", "--add", "--cacheinfo", `100644,${EMPTY_BLOB},${rel}.runmyai-stand-in`]);
			}
			changed = list();
		}
		const drop = new Set<string>();
		for (const rel of new Set(changed)) {
			const full = join(this.workTree, rel);
			let st: ReturnType<typeof statSync>;
			try {
				st = statSync(full);
			} catch {
				continue;
			}
			if (!st.isFile()) continue;
			if (this.isInExcludeDir(full)) {
				drop.add(rel);
				continue;
			}
			const venvRoot = this.pyvenvRoot(dirname(full));
			if (venvRoot) {
				drop.add(relative(this.workTree, venvRoot).split(sep).join("/"));
			} else if (st.size > SNAPSHOT_MAX_FILE_BYTES) {
				drop.add(rel);
			}
		}
		return [...drop];
	}

	/** The nearest enclosing Python-environment folder below the work-tree root, if any. */
	private pyvenvRoot(fromDir: string): string | undefined {
		let dir = fromDir;
		while (resolve(dir) !== this.workTree) {
			if (existsSync(join(dir, "pyvenv.cfg"))) return dir;
			const parent = dirname(dir);
			if (parent === dir) return undefined;
			dir = parent;
		}
		return undefined;
	}
}
