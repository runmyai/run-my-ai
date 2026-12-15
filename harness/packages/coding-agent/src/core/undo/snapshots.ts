import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { existsSync, mkdirSync, readdirSync, realpathSync, statSync, writeFileSync } from "node:fs";
import { dirname, join, relative, resolve, sep } from "node:path";

/** Files over this size are never copied into a snapshot (undo is for edits). */
export const SNAPSHOT_MAX_FILE_BYTES = 2 * 1024 * 1024;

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
	private excludeReady = false;
	private skipVersionApplied = -1;

	constructor(repoDir: string, workTree: string) {
		this.repoDir = repoDir;
		this.workTree = canonicalFolderPath(workTree);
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

	/** Creates the bare repo and its exclude file on first use. */
	init(): void {
		mkdirSync(this.repoDir, { recursive: true });
		const fresh = !existsSync(join(this.repoDir, "HEAD"));
		if (fresh) {
			const r = spawnSync("git", ["init", "-q", "--bare", this.repoDir], { encoding: "utf8" });
			if (r.status !== 0) throw new Error(`git init failed: ${(r.stderr ?? "").trim()}`);
		}
		mkdirSync(join(this.repoDir, "info"), { recursive: true });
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
		const patterns = [...SKIP_PATTERNS, ...userSkipPatterns];
		const walk = (dir: string, depth: number): void => {
			if (depth > 14) return;
			let entries: string[];
			try {
				entries = readdirSync(dir);
			} catch {
				return;
			}
			if (existsSync(join(dir, "pyvenv.cfg")) && resolve(dir) !== this.workTree) {
				patterns.push(`/${relative(this.workTree, dir).split(sep).join("/")}/`);
				return;
			}
			for (const name of entries) {
				const full = join(dir, name);
				let st: ReturnType<typeof statSync>;
				try {
					st = statSync(full);
				} catch {
					continue;
				}
				if (st.isDirectory()) {
					if (!PRUNED_DIR_NAMES.has(name)) walk(full, depth + 1);
				} else if (st.size > SNAPSHOT_MAX_FILE_BYTES) {
					patterns.push(`/${relative(this.workTree, full).split(sep).join("/")}`);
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
	 * Snapshots the folder now. Identical trees reuse the previous
	 * commit (deduped) instead of adding an empty one.
	 */
	snapshot(label: string): SnapshotResult {
		this.init();
		if (!this.excludeReady || this.skipVersionApplied !== userSkipVersion) this.regenerateExclude();
		// Decide what stays out BEFORE git hashes anything: a plain
		// `add -A` followed by dropping paths from the index would already
		// have copied an oversized file's blob into the object store (a
		// 5 GB download would land in <data>/undo/). Oversized and
		// Python-environment paths are removed from the index if tracked,
		// then pathspec-excluded from the add itself.
		const excluded = this.excludedCandidates();
		if (excluded.length > 0) {
			this.git(["rm", "-r", "--cached", "-q", "--ignore-unmatch", "--", ...excluded]);
		}
		const pathspecs = excluded.map((p) => `:(exclude,literal)${p}`);
		this.git(["add", "-A", "--", ".", ...pathspecs]);
		const tree = this.git(["write-tree"]);
		const prev = this.lastCommit();
		if (prev && this.treeOf(prev) === tree) {
			return { commit: prev, tree, deduped: true };
		}
		const args = ["commit-tree", tree, "-m", label];
		if (prev) args.push("-p", prev);
		const commit = this.git(args);
		this.git(["update-ref", "HEAD", commit]);
		return { commit, tree, deduped: false };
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
		const out = this.gitRaw(["ls-files", "-z", "-m", "-o", "--exclude-standard"]);
		const changed = [...new Set(out.split("\0").filter((p) => p.length > 0))];
		const drop = new Set<string>();
		for (const rel of changed) {
			const full = join(this.workTree, rel);
			let st: ReturnType<typeof statSync>;
			try {
				st = statSync(full);
			} catch {
				continue;
			}
			if (!st.isFile()) continue;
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
