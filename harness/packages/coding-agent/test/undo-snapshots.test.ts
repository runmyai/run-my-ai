import { existsSync, mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { ShadowSnapshots, undoGitAvailable } from "../src/core/undo/snapshots.ts";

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
	afterEach(() => rmSync(root, { recursive: true, force: true }));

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

	it.skipIf(!undoGitAvailable())("never copies files over 2 MB or Python-environment folders", () => {
		writeFileSync(join(work, "small.txt"), "small\n");
		writeFileSync(join(work, "big.bin"), Buffer.alloc(2 * 1024 * 1024 + 1, 1));
		mkdirSync(join(work, "venv", "lib"), { recursive: true });
		writeFileSync(join(work, "venv", "pyvenv.cfg"), "home = /usr\n");
		writeFileSync(join(work, "venv", "lib", "x.py"), "x = 1\n");
		const shadows = new ShadowSnapshots(repo, work);
		const first = shadows.snapshot("before");
		writeFileSync(join(work, "small.txt"), "small2\n");
		writeFileSync(join(work, "big.bin"), Buffer.alloc(2 * 1024 * 1024 + 2, 2));
		writeFileSync(join(work, "venv", "lib", "x.py"), "x = 2\n");
		const second = shadows.snapshot("after");
		expect(shadows.changedPaths(first.commit, second.commit)).toEqual(["small.txt"]);
	});
});
