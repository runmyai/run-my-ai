// The undo/outside notice (extensions/tokenwing/undo-notice.ts): like-with-like
// comparison under git filters (item 9), no report for files the model touched
// itself when they are not in the snapshot (item 12), and undone files explained
// by the undo line instead of also showing as outside changes (item 10).
import { spawnSync } from "node:child_process";
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, beforeEach, describe, expect, it } from "vitest";
import type { ChatMetaData } from "../src/core/chat-meta.ts";
import { ShadowSnapshots, snapshotRepoName, undoGitAvailable } from "../src/core/undo/snapshots.ts";
import { computeUndoNotice } from "../src/extensions/tokenwing/undo-notice.ts";

const metaFor = (mainFolder: string): ChatMetaData => ({
	kind: "code",
	pin: null,
	archivedAt: null,
	sort: null,
	modelFileId: null,
	contextLength: null,
	mainFolder,
	extraFolders: [],
	allowedReads: [],
});

function readRound(path: string, tcId: string): unknown[] {
	return [
		{
			id: `a-${tcId}`,
			type: "message",
			parentId: "u1",
			timestamp: "2026-01-01T00:00:01.000Z",
			message: {
				role: "assistant",
				content: [{ type: "toolCall", id: tcId, name: "read", arguments: { path } }],
				api: "openai-completions",
				provider: "tokenwing",
				model: "flint-40b",
				usage: {},
				stopReason: "toolUse",
				timestamp: 0,
			},
		},
		{
			id: `r-${tcId}`,
			type: "message",
			parentId: `a-${tcId}`,
			timestamp: "2026-01-01T00:00:02.000Z",
			message: {
				role: "toolResult",
				toolCallId: tcId,
				toolName: "read",
				content: [{ type: "text", text: "ok" }],
				timestamp: 0,
			},
		},
	];
}

function userEntry(id = "u1"): unknown {
	return {
		id,
		type: "message",
		parentId: null,
		timestamp: "2026-01-01T00:00:00.000Z",
		message: { role: "user", content: "look at these", timestamp: 0 },
	};
}

describe("undo/outside notice comparisons", { timeout: 60000 }, () => {
	let root: string;
	let work: string;
	let undoRoot: string;

	beforeEach(() => {
		root = mkdtempSync(join(tmpdir(), "pi-undo-notice-"));
		work = join(root, "work");
		undoRoot = join(root, "undo", "chat-1");
		mkdirSync(work, { recursive: true });
	});
	afterEach(() => rmSync(root, { recursive: true, force: true }));

	const notice = (extra: unknown[]) => {
		// (the user's next message: the files were read a while ago)
		const entries = [userEntry(), ...extra, userEntry("u2")] as never[];
		return computeUndoNotice({
			allEntries: entries,
			contextEntries: entries,
			cwd: work,
			meta: metaFor(work),
			undoRoot,
		});
	};

	it.skipIf(!undoGitAvailable())("does not false-report a CRLF file unchanged under autocrlf (item 9)", () => {
		const repoDir = join(undoRoot, snapshotRepoName(work));
		const shadows = new ShadowSnapshots(repoDir, work);
		shadows.init();
		spawnSync("git", ["--git-dir", repoDir, "config", "core.autocrlf", "true"]);
		const file = join(work, "crlf.txt");
		writeFileSync(file, Buffer.from("one\r\ntwo\r\n"));
		shadows.snapshot("before");
		// Same bytes on disk again (the model's read touched nothing): the
		// notice must not claim an outside change.
		writeFileSync(file, Buffer.from("one\r\ntwo\r\n"));
		expect(notice(readRound("crlf.txt", "tc1"))).toBeUndefined();
	});

	it.skipIf(!undoGitAvailable())("does not report a touched file that is not in the snapshot (item 12)", () => {
		const shadows = new ShadowSnapshots(join(undoRoot, snapshotRepoName(work)), work);
		writeFileSync(join(work, "a.txt"), "a\n");
		shadows.snapshot("before");
		const fresh = join(work, "fresh.txt");
		writeFileSync(fresh, "created by the user after the snapshot\n");
		const first = notice(readRound("fresh.txt", "tc1"))!;
		expect([first.content, first.marker.files]).toEqual(["", []]);
	});

	it.skipIf(!undoGitAvailable())(
		"undone files are explained by the undo line, not also as outside changes (item 10)",
		() => {
			const shadows = new ShadowSnapshots(join(undoRoot, snapshotRepoName(work)), work);
			const file = join(work, "a.txt");
			writeFileSync(file, "v1\n");
			shadows.snapshot("before");
			writeFileSync(file, "v2-user\n");
			const undoEntry = {
				id: "undo1",
				type: "custom",
				customType: "runmyai-undo",
				parentId: "u1",
				timestamp: "2026-01-01T00:00:03.000Z",
				data: { files: [file] },
			};
			const result = notice([...readRound("a.txt", "tc1"), undoEntry]);
			expect(result).toBeDefined();
			expect(result!.content).toContain("The user undid some file changes");
			expect(result!.content).not.toContain("Changed outside");

			// Put back by a rewind: the chat no longer holds the change, so nothing is told, and it is no outside change.
			const rewound = notice([...readRound("a.txt", "tc1"), { ...undoEntry, data: { files: [file], told: false } }]);
			expect(rewound!.content).toBe("");
			expect(rewound!.marker).toMatchObject({ files: [], undoEntryIds: ["undo1"] });
		},
	);

	it.skipIf(!undoGitAvailable())(
		"shows what changed as far as it fits, the rest by name; deleted and not-text files by name",
		() => {
			const shadows = new ShadowSnapshots(join(undoRoot, snapshotRepoName(work)), work);
			const names = ["a.txt", "long.txt", "gone.txt", "pic.bin", "md.md"];
			writeFileSync(join(work, "a.txt"), "one\ntwo\nthree\nfour\nfive\n");
			writeFileSync(join(work, "long.txt"), "x\n");
			writeFileSync(join(work, "gone.txt"), "x\n");
			writeFileSync(join(work, "pic.bin"), Buffer.from([0, 1, 2]));
			writeFileSync(join(work, "md.md"), "text\n");
			shadows.snapshot("before");
			writeFileSync(join(work, "a.txt"), "one\ntwo\nTHREE\nfour\nfive\n");
			writeFileSync(join(work, "long.txt"), `${Array.from({ length: 400 }, (_, i) => `line ${i}`).join("\n")}\n`);
			rmSync(join(work, "gone.txt"));
			writeFileSync(join(work, "pic.bin"), Buffer.from([0, 9, 9]));
			writeFileSync(join(work, "md.md"), "text\n```js\n1\n```\n");
			const reads = names.flatMap((n) => readRound(n, `tc-${n}`));
			const first = notice(reads)!;
			expect(first.content).toBe(
				[
					"Changed outside this chat since you last saw them:",
					"a.txt (1 line added, 1 removed)\n```diff\n@@ -1,5 +1,5 @@\n one\n two\n-three\n+THREE\n four\n five\n```",
					"long.txt (400 lines added, 1 removed; too long to show here)",
					"gone.txt (deleted)",
					"pic.bin (changed)",
					"md.md (3 lines added)\n````diff\n@@ -1 +1,4 @@\n text\n+```js\n+1\n+```\n````",
				].join("\n"),
			);
			const marker = (data: unknown) => ({
				id: "m1",
				type: "custom",
				customType: "runmyai-outside",
				parentId: "u1",
				timestamp: "",
				data,
			});
			expect(notice([...reads, marker(first.marker)])).toBeUndefined();
			// Put back as it was: told as well, from the version it was told of.
			writeFileSync(join(work, "a.txt"), "one\ntwo\nthree\nfour\nfive\n");
			const back = notice([...reads, marker(first.marker)])!;
			expect(back.content).toContain("-THREE\n+three");
			expect(back.marker.files).toEqual([join(work, "a.txt")]);
			expect(notice([...reads, marker(first.marker), marker(back.marker)])).toBeUndefined();
		},
	);
});
