import { spawnSync } from "node:child_process";
import {
	chmodSync,
	existsSync,
	mkdirSync,
	mkdtempSync,
	readFileSync,
	rmSync,
	statSync,
	symlinkSync,
	utimesSync,
	writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { pruneUndoChats, restoreSnapshotPath, type UndoChatStore } from "../src/core/undo/restores.ts";
import { ShadowSnapshots, undoGitAvailable, undoTrackedFolders } from "../src/core/undo/snapshots.ts";

function gitRepo(root: string): { work: string; repo: string; shadows: ShadowSnapshots } {
	const work = join(root, "work");
	const repo = join(root, "undo", "chat-1", "f-x");
	mkdirSync(work, { recursive: true });
	return { work, repo, shadows: new ShadowSnapshots(repo, work) };
}

describe("snapshot restore operations", { timeout: 60000 }, () => {
	let root: string;
	beforeEach(() => {
		root = mkdtempSync(join(tmpdir(), "pi-undo-restores-"));
	});
	afterEach(() => rmSync(root, { recursive: true, force: true }));

	it.skipIf(!undoGitAvailable())("diffEntries, treeFiles, readBlob and diffText read a snapshot range", () => {
		const { work, shadows } = gitRepo(root);
		writeFileSync(join(work, "a.txt"), "one\n");
		writeFileSync(join(work, "bin.dat"), Buffer.from([0, 1, 2, 3]));
		const first = shadows.snapshot("before");

		writeFileSync(join(work, "a.txt"), "two\n");
		writeFileSync(join(work, "b.txt"), "new\n");
		rmSync(join(work, "bin.dat"));
		const second = shadows.snapshot("after");

		expect(shadows.hasCommit(first.commit)).toBe(true);
		expect(shadows.parentCommit(second.commit)).toBe(first.commit);
		expect(shadows.diffEntries(first.commit, second.commit).sort((x, y) => x.path.localeCompare(y.path))).toEqual([
			{ path: "a.txt", kind: "modified" },
			{ path: "b.txt", kind: "added" },
			{ path: "bin.dat", kind: "deleted" },
		]);
		expect(shadows.treeFiles(first.commit).get("a.txt")?.size).toBe(4);
		expect(shadows.readBlob(first.commit, "a.txt")?.toString()).toBe("one\n");
		expect(shadows.readBlob(second.commit, "bin.dat")).toBeUndefined();
		const diff = shadows.diffText(first.commit, second.commit, "a.txt");
		expect(diff).toContain("-one");
		expect(diff).toContain("+two");
		expect(shadows.diffText(first.commit, second.commit, "bin.dat")).toBeUndefined();
	});

	it.skipIf(!undoGitAvailable())(
		"a one-file snapshot takes only the named paths, keeps the folder's rules, and never fails on a file not made yet",
		() => {
			const { work, shadows } = gitRepo(root);
			writeFileSync(join(work, ".gitignore"), "secret.env\n");
			writeFileSync(join(work, "a.txt"), "one\n");
			writeFileSync(join(work, "b.txt"), "one\n");
			const base = shadows.snapshot("before");

			writeFileSync(join(work, "a.txt"), "two\n");
			writeFileSync(join(work, "b.txt"), "two\n");
			writeFileSync(join(work, "secret.env"), "KEY=1\n");
			const one = shadows.snapshotPaths("after", ["a.txt", "secret.env", "not-made-yet.txt"]);
			expect(one.deduped).toBe(false);
			expect(shadows.diffEntries(base.commit, one.commit)).toEqual([{ path: "a.txt", kind: "modified" }]);
			// (b.txt changed too, but was not named: it waits for the next whole snapshot)
			expect(shadows.readBlob(one.commit, "b.txt")?.toString()).toBe("one\n");
			expect(one.excluded).toEqual(base.excluded);

			rmSync(join(work, "a.txt"));
			const gone = shadows.snapshotPaths("after", ["a.txt"]);
			expect(shadows.diffEntries(one.commit, gone.commit)).toEqual([{ path: "a.txt", kind: "deleted" }]);
			expect(shadows.snapshotPaths("before", ["not-made-yet.txt"]).deduped).toBe(true);

			// A fresh store (no whole snapshot in this process) takes a whole one instead.
			const fresh = new ShadowSnapshots(join(root, "undo", "chat-2", "f-x"), work);
			const whole = fresh.snapshotPaths("before", ["b.txt"]);
			expect(fresh.readBlob(whole.commit, "b.txt")?.toString()).toBe("two\n");
			expect(fresh.readBlob(whole.commit, "secret.env")).toBeUndefined();
		},
	);

	it.skipIf(!undoGitAvailable())(
		"restoreSnapshotPath writes the target bytes, deletes creations, and refuses oversized current files",
		() => {
			const { work, shadows } = gitRepo(root);
			writeFileSync(join(work, "a.txt"), "before\n");
			const first = shadows.snapshot("before");
			writeFileSync(join(work, "a.txt"), "after\n");
			writeFileSync(join(work, "b.txt"), "created\n");
			const second = shadows.snapshot("after");
			expect(second.commit).not.toBe(first.commit);

			expect(restoreSnapshotPath(shadows, first.commit, "a.txt")).toBe("restored");
			expect(readFileSync(join(work, "a.txt"), "utf8")).toBe("before\n");
			expect(restoreSnapshotPath(shadows, first.commit, "b.txt")).toBe("deleted");
			expect(existsSync(join(work, "b.txt"))).toBe(false);

			writeFileSync(join(work, "a.txt"), Buffer.alloc(6 * 1024 * 1024, 7));
			expect(restoreSnapshotPath(shadows, first.commit, "a.txt")).toBe("refused");
			expect(statSync(join(work, "a.txt")).size).toBe(6 * 1024 * 1024);
		},
	);

	it.skipIf(!undoGitAvailable())("restoreSnapshotPath recreates a symlink and an executable bit", () => {
		const { work, shadows } = gitRepo(root);
		writeFileSync(join(work, "target.txt"), "t\n");
		symlinkSync("target.txt", join(work, "link"));
		writeFileSync(join(work, "run.sh"), "#!/bin/sh\ntrue\n");
		chmodSync(join(work, "run.sh"), 0o755);
		const first = shadows.snapshot("before");

		rmSync(join(work, "link"));
		writeFileSync(join(work, "link"), "plain\n");
		chmodSync(join(work, "run.sh"), 0o644);
		shadows.snapshot("after");

		expect(restoreSnapshotPath(shadows, first.commit, "link")).toBe("restored");
		expect(readFileSync(join(work, "link"), "utf8")).toBe("t\n");
		expect(restoreSnapshotPath(shadows, first.commit, "run.sh")).toBe("restored");
		// (Windows has no such bit)
		if (process.platform !== "win32") expect(statSync(join(work, "run.sh")).mode & 0o777).toBe(0o755);
	});

	it.skipIf(!undoGitAvailable())("restoreSnapshotPath refuses a relPath that escapes the work tree", () => {
		const { work, shadows } = gitRepo(root);
		writeFileSync(join(work, "a.txt"), "one\n");
		const first = shadows.snapshot("before");
		const outside = join(root, "evil.txt");
		writeFileSync(outside, "untouched\n");
		expect(restoreSnapshotPath(shadows, first.commit, "../evil.txt")).toBe("refused");
		expect(readFileSync(outside, "utf8")).toBe("untouched\n");
	});

	it.skipIf(!undoGitAvailable())("restoreSnapshotPath refuses a relPath that escapes the work tree", () => {
		const { work, shadows } = gitRepo(root);
		writeFileSync(join(work, "a.txt"), "one\n");
		const first = shadows.snapshot("before");
		const outside = join(root, "evil.txt");
		writeFileSync(outside, "untouched\n");
		expect(restoreSnapshotPath(shadows, first.commit, "../evil.txt")).toBe("refused");
		expect(readFileSync(outside, "utf8")).toBe("untouched\n");
	});

	it("prunes whole chats oldest-first over the limit, never the open chat", () => {
		const undoRoot = join(root, "undo");
		const mkChat = (id: string, bytes: number, at: Date): UndoChatStore => {
			const dir = join(undoRoot, id, "f-x");
			mkdirSync(dir, { recursive: true });
			const file = join(dir, "objects");
			writeFileSync(file, Buffer.alloc(bytes, 1));
			utimesSync(file, at, at);
			return { chatId: id, undoDir: join(undoRoot, id), sizeBytes: bytes, lastSnapshotAt: at.getTime() };
		};
		const chats = [
			mkChat("old", 1000, new Date("2026-01-01T00:00:00Z")),
			mkChat("open", 1000, new Date("2026-01-02T00:00:00Z")),
			mkChat("new", 1000, new Date("2026-01-03T00:00:00Z")),
		];
		const removed = pruneUndoChats(chats, 1500, "open");
		expect(removed).toEqual(["old", "new"]);
		expect(existsSync(join(undoRoot, "old"))).toBe(false);
		expect(existsSync(join(undoRoot, "open"))).toBe(true);
		expect(existsSync(join(undoRoot, "new"))).toBe(false);
	});

	it.skipIf(!undoGitAvailable())("restore never writes through a symlinked leaf or a symlinked parent", () => {
		const { work, shadows } = gitRepo(root);
		const outside = join(root, "outside");
		mkdirSync(join(outside, "sub"), { recursive: true });
		writeFileSync(join(outside, "victim.txt"), "VICTIM\n");
		writeFileSync(join(outside, "sub", "inner.txt"), "INNER-VICTIM\n");
		mkdirSync(join(work, "sub"), { recursive: true });
		writeFileSync(join(work, "README.md"), "readme-before\n");
		writeFileSync(join(work, "sub", "inner.txt"), "inner-before\n");
		const first = shadows.snapshot("before");

		// Leaf swapped for a link to the outside victim.
		rmSync(join(work, "README.md"));
		symlinkSync(join(outside, "victim.txt"), join(work, "README.md"));
		// Parent swapped for a link to the outside folder.
		rmSync(join(work, "sub"), { recursive: true });
		symlinkSync(join(outside, "sub"), join(work, "sub"), "dir");

		expect(restoreSnapshotPath(shadows, first.commit, "README.md")).toBe("restored");
		expect(readFileSync(join(outside, "victim.txt"), "utf8")).toBe("VICTIM\n");
		expect(readFileSync(join(work, "README.md"), "utf8")).toBe("readme-before\n");

		expect(restoreSnapshotPath(shadows, first.commit, "sub/inner.txt")).toBe("refused");
		expect(readFileSync(join(outside, "sub", "inner.txt"), "utf8")).toBe("INNER-VICTIM\n");
	});

	it.skipIf(!undoGitAvailable())("restore applies git filters (autocrlf bytes come back as the user's bytes)", () => {
		const { work, repo, shadows } = gitRepo(root);
		shadows.init();
		spawnSync("git", ["--git-dir", repo, "config", "core.autocrlf", "true"]);
		writeFileSync(join(work, "crlf.txt"), Buffer.from("one\r\ntwo\r\n"));
		const first = shadows.snapshot("before");
		writeFileSync(join(work, "crlf.txt"), Buffer.from("changed\n"));
		shadows.snapshot("after");

		expect(restoreSnapshotPath(shadows, first.commit, "crlf.txt")).toBe("restored");
		expect(readFileSync(join(work, "crlf.txt"))).toEqual(Buffer.from("one\r\ntwo\r\n"));
	});
	it.skipIf(!undoGitAvailable())("line ends come back as they were, whatever the folder's .gitattributes says", () => {
		const { work, shadows } = gitRepo(root);
		shadows.init();
		writeFileSync(join(work, ".gitattributes"), "* text=auto eol=crlf\n");
		writeFileSync(join(work, "crlf.txt"), Buffer.from("one\r\ntwo\nthree\r\n"));
		const first = shadows.snapshot("before");
		writeFileSync(join(work, "crlf.txt"), Buffer.from("changed\n"));
		shadows.snapshot("after");

		expect(restoreSnapshotPath(shadows, first.commit, "crlf.txt")).toBe("restored");
		expect(readFileSync(join(work, "crlf.txt"))).toEqual(Buffer.from("one\r\ntwo\nthree\r\n"));
	});

	it("tracks exactly one folder for a Chat-kind chat", () => {
		const cwd = join(root, "files");
		const main = join(root, "proj");
		const extra = join(root, "extra");
		expect(undoTrackedFolders({ cwd, mainFolder: main, extraFolders: [extra], kind: "chat" })).toEqual([cwd]);
		expect(undoTrackedFolders({ cwd, mainFolder: main, extraFolders: [extra], kind: "code" })).toEqual(
			[cwd, main, extra].map((p) => p),
		);
		expect(undoTrackedFolders({ cwd, mainFolder: null, extraFolders: [], kind: null })).toEqual([cwd]);
	});
});
