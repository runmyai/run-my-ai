import { type ChildProcess, spawn } from "node:child_process";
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
import { connect, type Socket } from "node:net";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { afterEach, beforeEach, describe, expect, it } from "vitest";
import {
	pruneUndoChats,
	readManifest,
	restoreOutsideLine,
	restoreSnapshotPath,
	type UndoChatStore,
} from "../src/core/undo/restores.ts";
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

			writeFileSync(join(work, "a.txt"), Buffer.alloc(3 * 1024 * 1024, 7));
			expect(restoreSnapshotPath(shadows, first.commit, "a.txt")).toBe("refused");
			expect(statSync(join(work, "a.txt")).size).toBe(3 * 1024 * 1024);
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
		expect(statSync(join(work, "run.sh")).mode & 0o777).toBe(0o755);
	});

	it("restores outside paths from manifest backups, deletes creations, and never touches skipped ones", () => {
		const outside = join(root, "outside");
		const backupDir = join(root, "chat", "backups");
		mkdirSync(join(backupDir, "j1"), { recursive: true });
		mkdirSync(outside, { recursive: true });
		writeFileSync(join(outside, "victim.txt"), "CHANGED\n");
		writeFileSync(join(outside, "created.txt"), "NEW\n");
		writeFileSync(join(outside, "big.bin"), Buffer.alloc(3 * 1024 * 1024, 9));
		writeFileSync(join(backupDir, "j1", "1-victim.txt"), "ORIGINAL\n");
		const lines = [
			{
				path: join(outside, "victim.txt"),
				jobId: "j1",
				at: 1,
				seq: 1,
				existed: true,
				mode: 420,
				sizeBytes: 9,
				backup: "j1/1-victim.txt",
			},
			{ path: join(outside, "created.txt"), jobId: "j1", at: 2, seq: 2, existed: false, sizeBytes: 0, backup: null },
			{
				path: join(outside, "big.bin"),
				jobId: "j1",
				at: 3,
				seq: 3,
				existed: true,
				sizeBytes: 3000001,
				backup: null,
				skipped: "too-large",
			},
		];
		writeFileSync(join(backupDir, "manifest.jsonl"), `${lines.map((l) => JSON.stringify(l)).join("\n")}\n`);

		const manifest = readManifest(backupDir);
		expect(manifest).toHaveLength(3);
		expect(restoreOutsideLine(manifest[0], backupDir)).toBe("restored");
		expect(readFileSync(join(outside, "victim.txt"), "utf8")).toBe("ORIGINAL\n");
		expect(restoreOutsideLine(manifest[1], backupDir)).toBe("deleted");
		expect(existsSync(join(outside, "created.txt"))).toBe(false);
		expect(restoreOutsideLine(manifest[2], backupDir)).toBe("refused");
		expect(statSync(join(outside, "big.bin")).size).toBe(3 * 1024 * 1024);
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

describe("real helper backups (backupDir set in the spawn)", { timeout: 60000 }, () => {
	let root: string;
	let child: ChildProcess | undefined;
	let sock: Socket | undefined;

	beforeEach(() => {
		root = mkdtempSync(join(tmpdir(), "pi-undo-helper-"));
	});
	afterEach(async () => {
		sock?.destroy();
		child?.kill();
		rmSync(root, { recursive: true, force: true });
	});

	it("writes manifest lines and backup copies for outside changes", async () => {
		const here = dirname(fileURLToPath(import.meta.url));
		const bin = join(here, "..", "..", "..", "..", "native", "term-helper", "target", "debug", "term-helper");
		if (!existsSync(bin)) return; // built separately (cargo build in native/term-helper)

		const project = join(root, "project");
		const outside = join(root, "outside");
		const tmpDir = join(root, "chat", "tmp");
		const backupDir = join(root, "chat", "backups");
		for (const d of [project, outside, tmpDir, backupDir]) mkdirSync(d, { recursive: true });
		const victim = join(outside, "victim.txt");
		const created = join(outside, "created.txt");
		const big = join(outside, "big.bin");
		writeFileSync(victim, "ORIGINAL\n");
		writeFileSync(big, Buffer.alloc(2_000_001, 3));

		const sockPath = join(root, "h.sock");
		child = spawn(bin, ["--agent-dir", join(root, "agent"), "--socket", sockPath], {
			stdio: ["ignore", "ignore", "pipe"],
		});
		const deadline = Date.now() + 10_000;
		while (!existsSync(sockPath)) {
			if (Date.now() > deadline) throw new Error("helper socket never appeared");
			await new Promise((r) => setTimeout(r, 25));
		}
		sock = connect(sockPath);
		sock.setEncoding("utf8");
		let buf = "";
		const exited = new Promise<void>((resolveExit, rejectExit) => {
			const timer = setTimeout(() => rejectExit(new Error("helper job never exited")), 30_000);
			sock!.on("data", (chunk: string) => {
				buf += chunk;
				let idx = buf.indexOf("\n");
				while (idx >= 0) {
					const line = buf.slice(0, idx);
					buf = buf.slice(idx + 1);
					if (line.trim()) {
						const msg = JSON.parse(line) as Record<string, unknown>;
						if (msg.type === "permission_request") {
							sock!.write(
								`${JSON.stringify({ type: "permission_reply", permissionId: msg.id, decision: "allow_once" })}\n`,
							);
						} else if (msg.type === "exit" && msg.jobId === "j1") {
							clearTimeout(timer);
							resolveExit();
						}
					}
					idx = buf.indexOf("\n");
				}
			});
		});
		const command = `printf CHANGED > ${victim}; printf NEW > ${created}; head -c 2000001 /dev/zero > ${big}`;
		sock.write(
			`${JSON.stringify({
				id: "b1",
				type: "spawn",
				jobId: "j1",
				kind: "command",
				argv: ["/bin/bash", "-c", command],
				env: { PATH: "/usr/bin:/bin" },
				cwd: project,
				spoolPath: join(root, "j1.out"),
				cols: 120,
				rows: 30,
				box: {
					version: 1,
					profile: "ask",
					projectRoots: [project],
					tmpDir,
					backupDir,
					denyPaths: [],
					preallowed: [],
					offline: false,
				},
			})}\n`,
		);
		await exited;

		expect(readFileSync(victim, "utf8")).toBe("CHANGED");
		const manifest = readManifest(backupDir);
		const byPath = new Map(manifest.map((l) => [l.path, l]));
		expect(byPath.get(victim)?.existed).toBe(true);
		expect(readFileSync(join(backupDir, byPath.get(victim)!.backup!), "utf8")).toBe("ORIGINAL\n");
		expect(byPath.get(created)?.existed).toBe(false);
		expect(byPath.get(big)?.skipped).toBe("too-large");
	});
});
