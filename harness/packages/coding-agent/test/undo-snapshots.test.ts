import { spawnSync } from "node:child_process";
import { randomFillSync } from "node:crypto";
import {
	existsSync,
	mkdirSync,
	mkdtempSync,
	realpathSync,
	rmSync,
	symlinkSync,
	truncateSync,
	writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, beforeEach, describe, expect, it } from "vitest";
import {
	canonicalFolderPath,
	ShadowSnapshots,
	setUndoSkipPatterns,
	snapshotRepoName,
	undoGitAvailable,
	undoSafeChatId,
} from "../src/core/undo/snapshots.ts";

/** Total loose-object store size in KiB (`git count-objects -v`): an excluded file must not grow it. */
function objectSizeKiB(repoDir: string): number {
	const out = spawnSync("git", ["--git-dir", repoDir, "count-objects", "-v"], { encoding: "utf8" });
	const m = /^size:\s*(\d+)/m.exec(out.stdout ?? "");
	if (!m) throw new Error(`count-objects failed: ${out.stderr ?? out.stdout}`);
	return Number(m[1]);
}

function randomBytes(bytes: number): Buffer {
	return randomFillSync(Buffer.alloc(bytes));
}

describe("ShadowSnapshots", { timeout: 30000 }, () => {
	let root: string;
	let work: string;
	let repo: string;

	beforeEach(() => {
		root = mkdtempSync(join(tmpdir(), "pi-undo-"));
		work = join(root, "work");
		repo = join(root, "undo", "chat-1", "f0");
		mkdirSync(work, { recursive: true });
	});
	afterEach(() => {
		setUndoSkipPatterns([]);
		rmSync(root, { recursive: true, force: true });
	});

	it.skipIf(!undoGitAvailable())(
		"snapshots before/after an edit, dedupes unchanged trees, and never puts .git in the folder",
		() => {
			writeFileSync(join(work, "a.txt"), "before\n");
			const shadows = new ShadowSnapshots(repo, work);
			const first = shadows.snapshot("before");
			expect(first.deduped).toBe(false);
			expect(shadows.snapshot("again").deduped).toBe(true);

			writeFileSync(join(work, "a.txt"), "after\n");
			writeFileSync(join(work, "b.txt"), "new\n");
			const second = shadows.snapshot("after");
			expect(second.commit).not.toBe(first.commit);
			expect(shadows.changedPaths(first.commit, second.commit).sort()).toEqual(["a.txt", "b.txt"]);
			expect(existsSync(join(work, ".git"))).toBe(false);
			expect(existsSync(join(repo, "HEAD"))).toBe(true);
		},
	);

	it.skipIf(!undoGitAvailable())("records deletions and honours the folder .gitignore", () => {
		writeFileSync(join(work, ".gitignore"), "ignored.txt\n");
		writeFileSync(join(work, "keep.txt"), "keep\n");
		writeFileSync(join(work, "ignored.txt"), "ignored\n");
		const shadows = new ShadowSnapshots(repo, work);
		const first = shadows.snapshot("before");
		rmSync(join(work, "keep.txt"));
		const second = shadows.snapshot("after");
		expect(shadows.changedPaths(first.commit, second.commit)).toEqual(["keep.txt"]);
	});

	it.skipIf(!undoGitAvailable())("does not copy a newly created oversized file into the object store", () => {
		writeFileSync(join(work, "a.txt"), "small\n");
		const shadows = new ShadowSnapshots(repo, work);
		const first = shadows.snapshot("before");
		const sizeBefore = objectSizeKiB(repo);

		writeFileSync(join(work, "big.bin"), randomBytes(50 * 1024 * 1024));
		mkdirSync(join(work, "venv-after", "lib"), { recursive: true });
		writeFileSync(join(work, "venv-after", "pyvenv.cfg"), "home = /usr\n");
		writeFileSync(join(work, "venv-after", "lib", "x.py"), "x = 1\n");
		const second = shadows.snapshot("after");

		expect(shadows.changedPaths(first.commit, second.commit)).toEqual([]);
		expect(objectSizeKiB(repo) - sizeBefore).toBeLessThan(64);
	});

	it.skipIf(!undoGitAvailable())("drops a file that grows past 5 MB without copying the new contents", () => {
		writeFileSync(join(work, "grow.txt"), "small\n");
		const shadows = new ShadowSnapshots(repo, work);
		const first = shadows.snapshot("before");
		const sizeBefore = objectSizeKiB(repo);

		writeFileSync(join(work, "grow.txt"), randomBytes(6 * 1024 * 1024 + 1));
		const second = shadows.snapshot("after");

		expect(shadows.changedPaths(first.commit, second.commit)).toEqual(["grow.txt"]);
		expect(objectSizeKiB(repo) - sizeBefore).toBeLessThan(64);
	});

	it("names a folder's repo by its canonical path, not its position", () => {
		const a = join(root, "a");
		const b = join(root, "b");
		mkdirSync(a, { recursive: true });
		mkdirSync(b, { recursive: true });
		const link = join(root, "a-link");
		symlinkSync(a, link, "dir");

		expect(snapshotRepoName(a)).toMatch(/^f-[0-9a-f]{16}$/);
		expect(snapshotRepoName(a)).toBe(snapshotRepoName(a));
		expect(snapshotRepoName(join(a, "."))).toBe(snapshotRepoName(a));
		expect(snapshotRepoName(`${a}/`)).toBe(snapshotRepoName(a));
		expect(snapshotRepoName(link)).toBe(snapshotRepoName(a));
		expect(snapshotRepoName(b)).not.toBe(snapshotRepoName(a));
		expect(canonicalFolderPath(link)).toBe(realpathSync(a));
	});

	it.skipIf(!undoGitAvailable())("keeps user skip pattern folders out of the next snapshot", () => {
		writeFileSync(join(work, "a.txt"), "before\n");
		const shadows = new ShadowSnapshots(repo, work);
		const first = shadows.snapshot("before");

		setUndoSkipPatterns(["ignoredir/"]);
		mkdirSync(join(work, "ignoredir"), { recursive: true });
		writeFileSync(join(work, "ignoredir", "x.txt"), "skip me\n");
		writeFileSync(join(work, "a.txt"), "after\n");
		const second = shadows.snapshot("after");
		expect(shadows.changedPaths(first.commit, second.commit)).toEqual(["a.txt"]);

		setUndoSkipPatterns([]);
		writeFileSync(join(work, "ignoredir", "x.txt"), "now included\n");
		const third = shadows.snapshot("again");
		expect(shadows.changedPaths(second.commit, third.commit)).toEqual(["ignoredir/x.txt"]);
	});

	it.skipIf(!undoGitAvailable())("never copies files over 5 MB or Python-environment folders", () => {
		writeFileSync(join(work, "small.txt"), "small\n");
		writeFileSync(join(work, "big.bin"), Buffer.alloc(5 * 1024 * 1024 + 1, 1));
		mkdirSync(join(work, "venv", "lib"), { recursive: true });
		writeFileSync(join(work, "venv", "pyvenv.cfg"), "home = /usr\n");
		writeFileSync(join(work, "venv", "lib", "x.py"), "x = 1\n");
		const shadows = new ShadowSnapshots(repo, work);
		const first = shadows.snapshot("before");
		writeFileSync(join(work, "small.txt"), "small2\n");
		writeFileSync(join(work, "big.bin"), Buffer.alloc(5 * 1024 * 1024 + 2, 2));
		writeFileSync(join(work, "venv", "lib", "x.py"), "x = 2\n");
		const second = shadows.snapshot("after");
		expect(shadows.changedPaths(first.commit, second.commit)).toEqual(["small.txt"]);
	});

	it.skipIf(!undoGitAvailable())("never snapshots the app data folder inside the work tree", () => {
		const dataDir = join(work, "data");
		mkdirSync(join(dataDir, "chats", "c1"), { recursive: true });
		mkdirSync(join(dataDir, "undo", "c1"), { recursive: true });
		mkdirSync(join(dataDir, "secrets"), { recursive: true });
		writeFileSync(join(work, "keep.txt"), "keep\n");
		writeFileSync(join(dataDir, "chats", "c1", "chat.jsonl"), "{}\n");
		writeFileSync(join(dataDir, "undo", "c1", "repo"), "x");
		writeFileSync(join(dataDir, "secrets", "key.pem"), "secret\n");
		const shadows = new ShadowSnapshots(repo, work, [
			join(dataDir, "chats"),
			join(dataDir, "undo"),
			join(dataDir, "secrets"),
		]);
		const first = shadows.snapshot("before");
		expect([...shadows.treeFiles(first.commit).keys()]).toEqual(["keep.txt"]);

		// Changes inside the data folder never enter later snapshots either.
		writeFileSync(join(dataDir, "chats", "c1", "chat.jsonl"), '{"more"}\n');
		writeFileSync(join(work, "keep.txt"), "keep2\n");
		const second = shadows.snapshot("after");
		expect(shadows.changedPaths(first.commit, second.commit)).toEqual(["keep.txt"]);
	});

	it.skipIf(!undoGitAvailable())("a new skip pattern untracks files it already tracked", () => {
		mkdirSync(join(work, "genout"), { recursive: true });
		writeFileSync(join(work, "genout", "out.txt"), "built\n");
		writeFileSync(join(work, "a.txt"), "a\n");
		const shadows = new ShadowSnapshots(repo, work);
		const first = shadows.snapshot("before");
		expect(shadows.treeFiles(first.commit).has("genout/out.txt")).toBe(true);

		setUndoSkipPatterns(["genout/"]);
		const second = shadows.snapshot("after");
		expect(shadows.treeFiles(second.commit).has("genout/out.txt")).toBe(false);
		expect(shadows.treeFiles(second.commit).has("a.txt")).toBe(true);
		setUndoSkipPatterns([]);
	});

	it.skipIf(!undoGitAvailable())(
		"snapshots complete when thousands of files grow oversized at once (no pathspec overflow)",
		{ timeout: 120000 },
		() => {
			// (Windows gives a grown file real disk space, and its command lines are full sooner)
			const count = process.platform === "win32" ? 300 : 12000;
			// Long directory names inflate argv per path: the excluded pathspecs
			// must go out in batches, not one giant git invocation.
			const deep = join(work, "d".repeat(240), "e".repeat(240), "f".repeat(240));
			mkdirSync(deep, { recursive: true });
			writeFileSync(join(work, "small.txt"), "small\n");
			for (let i = 0; i < count; i++) writeFileSync(join(deep, `grow-${i}.bin`), "x");
			const shadows = new ShadowSnapshots(repo, work);
			const first = shadows.snapshot("before");
			expect(shadows.treeFiles(first.commit).size).toBe(count + 1);

			for (let i = 0; i < count; i++) truncateSync(join(deep, `grow-${i}.bin`), 6 * 1024 * 1024);
			const second = shadows.snapshot("after");
			expect([...shadows.treeFiles(second.commit).keys()]).toEqual(["small.txt"]);
		},
	);

	it.skipIf(!undoGitAvailable())("snapshots a work tree that sits inside an excluded dir (Chat-kind chats)", () => {
		const chatFiles = join(root, "chats", "Chat", "chat-1", "files");
		mkdirSync(chatFiles, { recursive: true });
		writeFileSync(join(chatFiles, "note.txt"), "hello\n");
		const shadows = new ShadowSnapshots(repo, chatFiles, [
			join(root, "chats"),
			join(root, "undo"),
			join(root, "secrets"),
		]);
		const first = shadows.snapshot("before");
		expect(shadows.treeFiles(first.commit).has("note.txt")).toBe(true);
		writeFileSync(join(chatFiles, "note.txt"), "changed\n");
		const second = shadows.snapshot("after");
		expect(shadows.readBlob(second.commit, "note.txt")?.toString("utf8")).toBe("changed\n");
	});

	it.skipIf(!undoGitAvailable())("user skip patterns with ** untrack at any depth", () => {
		const shadows = new ShadowSnapshots(repo, work);
		mkdirSync(join(work, "a", "x", "y"), { recursive: true });
		mkdirSync(join(work, "deep", "deeper"), { recursive: true });
		writeFileSync(join(work, "a", "b.txt"), "ab\n");
		writeFileSync(join(work, "a", "x", "b.txt"), "axb\n");
		writeFileSync(join(work, "a", "x", "y", "b.txt"), "axyb\n");
		writeFileSync(join(work, "deep", "deeper", "c.txt"), "c\n");
		writeFileSync(join(work, "keep.txt"), "keep\n");
		shadows.snapshot("before");
		setUndoSkipPatterns(["a/**/b.txt", "**/c.txt"]);
		const second = shadows.snapshot("after");
		const keys = [...shadows.treeFiles(second.commit).keys()].sort();
		expect(keys).toEqual(["keep.txt"]);
	});

	// (Windows allows no "*" in a name)
	it.skipIf(!undoGitAvailable() || process.platform === "win32")(
		"an oversized file with glob characters in its name stays out without excluding lookalikes",
		() => {
			const shadows = new ShadowSnapshots(repo, work);
			writeFileSync(join(work, "a*b.txt"), randomBytes(6 * 1024 * 1024));
			writeFileSync(join(work, "aXb.txt"), "small\n");
			const first = shadows.snapshot("before");
			const keys = [...shadows.treeFiles(first.commit).keys()];
			expect(keys).toEqual(["aXb.txt"]);
			expect(first.excluded).toContain("a*b.txt");
		},
	);

	it("sanitizes a chat id before it joins the undo path", () => {
		expect(undoSafeChatId("abc-123_X.y")).toBe("abc-123_X.y");
		expect(undoSafeChatId("../../evil")).toBe(".._.._evil");
		expect(undoSafeChatId("..")).toBe("_");
		expect(undoSafeChatId(String.raw`a/b\c`)).toBe("a_b_c");
	});
});
