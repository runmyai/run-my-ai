import { spawnSync } from "node:child_process";
import { existsSync, mkdirSync, readdirSync, statSync, writeFileSync } from "node:fs";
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

	constructor(repoDir: string, workTree: string) {
		this.repoDir = repoDir;
		this.workTree = resolve(workTree);
	}

	private get indexFile(): string {
		return join(this.repoDir, "idx");
	}

	private git(args: string[]): string {
		const r = spawnSync("git", ["--git-dir", this.repoDir, "--work-tree", this.workTree, ...args], {
			encoding: "utf8",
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
	 * per-snapshot index filter below covers files that grow later.
	 */
	regenerateExclude(): void {
		const patterns = [...SKIP_PATTERNS];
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

	/**
	 * Snapshots the folder now. Identical trees reuse the previous
	 * commit (deduped) instead of adding an empty one.
	 */
	snapshot(label: string): SnapshotResult {
		this.init();
		if (!this.excludeReady) this.regenerateExclude();
		this.git(["add", "-A", "--", "."]);
		this.filterIndex();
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
	 * Drops oversized and Python-environment paths from the index after
	 * `add -A` (covers files that grew or appeared since the exclude
	 * file was generated). Only paths git reports as changed are
	 * stat-checked and marker-checked.
	 */
	private filterIndex(): void {
		const hasHead = this.lastCommit() !== undefined;
		const out = hasHead
			? this.gitRaw(["diff", "--cached", "--name-only", "-z", "HEAD"])
			: this.gitRaw(["ls-files", "-z"]);
		const changed = out.split("\0").filter((p) => p.length > 0);
		const drop: string[] = [];
		for (const rel of changed) {
			const full = join(this.workTree, rel);
			let st: ReturnType<typeof statSync>;
			try {
				st = statSync(full);
			} catch {
				continue; // Deleted: the deletion itself is the change to keep.
			}
			if (!st.isFile()) continue;
			if (st.size > SNAPSHOT_MAX_FILE_BYTES || this.insidePyvenv(dirname(full))) drop.push(rel);
		}
		if (drop.length > 0) {
			this.git(["rm", "-r", "--cached", "-q", "--ignore-unmatch", "--", ...drop]);
		}
	}

	private insidePyvenv(fromDir: string): boolean {
		let dir = fromDir;
		for (;;) {
			if (existsSync(join(dir, "pyvenv.cfg"))) return true;
			if (resolve(dir) === this.workTree) return false;
			const parent = dirname(dir);
			if (parent === dir) return false;
			dir = parent;
		}
	}
}
