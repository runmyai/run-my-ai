import { mkdirSync, mkdtempSync, readFileSync, rmSync, statSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { afterEach, describe, expect, it } from "vitest";
import type { SessionEntry } from "../../src/core/session-manager.ts";
import {
	loadEntriesFromFile,
	messageVersionsByPlace,
	nearestMessageAncestorId,
	repairSessionFile,
	SessionManager,
	shownMessagePath,
} from "../../src/core/session-manager.ts";

const dirs: string[] = [];
function tempDir(): string {
	const dir = mkdtempSync(join(tmpdir(), "pi-create-repair-"));
	dirs.push(dir);
	return dir;
}
afterEach(() => {
	for (const dir of dirs.splice(0)) rmSync(dir, { recursive: true, force: true });
});

function userMsg(text: string) {
	return { role: "user" as const, content: [{ type: "text" as const, text }], timestamp: Date.now() };
}
function assistantMsg(text: string) {
	return {
		role: "assistant" as const,
		content: [{ type: "text" as const, text }],
		api: "openai-completions",
		provider: "tokenwing",
		model: "standin-model",
		usage: {
			input: 1,
			output: 1,
			cacheRead: 0,
			cacheWrite: 0,
			totalTokens: 2,
			cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 },
		},
		stopReason: "stop" as const,
		timestamp: Date.now(),
	};
}

function writeEntries(path: string, lines: unknown[]): void {
	mkdirSync(join(path, ".."), { recursive: true });
	writeFileSync(path, `${lines.map((l) => (typeof l === "string" ? l : JSON.stringify(l))).join("\n")}\n`, "utf8");
}

function header(id = "chat-1", cwd = "/project/work") {
	return { type: "session", version: 3, id, timestamp: "2026-01-01T00:00:00.000Z", cwd };
}
function messageEntry(id: string, parentId: string | null, role: "user" | "assistant", text: string) {
	return {
		type: "message",
		id,
		parentId,
		timestamp: "2026-01-01T00:00:01.000Z",
		message: role === "user" ? userMsg(text) : assistantMsg(text),
	};
}

describe("SessionManager.createAtPath", () => {
	it("creates chat.jsonl at the exact path with header + runmyai-header", () => {
		const dir = tempDir();
		const path = join(dir, "chat.jsonl");
		const sm = SessionManager.createAtPath("/project/work", path, { id: "chat-123", pcId: "pc-1" });
		expect(sm.getSessionId()).toBe("chat-123");
		expect(sm.getSessionFile()).toBe(path);
		sm.appendMessage(userMsg("hello"));
		const lines = readFileSync(path, "utf8")
			.trim()
			.split("\n")
			.map((l) => JSON.parse(l));
		expect(lines[0]).toMatchObject({ type: "session", version: 3, id: "chat-123", cwd: resolve("/project/work") });
		expect(lines[1]).toMatchObject({
			type: "custom",
			customType: "runmyai-header",
			data: { formatVersion: 1, pcId: "pc-1" },
		});
		expect(lines[1].parentId).toBeNull();
		expect(lines[2].type).toBe("message");
	});

	it("refuses an invalid id and an existing non-empty file", () => {
		const dir = tempDir();
		const path = join(dir, "chat.jsonl");
		expect(() => SessionManager.createAtPath("/project/work", path, { id: "bad id!" })).toThrow();
		writeFileSync(path, "already here\n", "utf8");
		expect(() => SessionManager.createAtPath("/project/work", path, { id: "chat-9" })).toThrow(/already exists/);
		expect(readFileSync(path, "utf8")).toBe("already here\n");
	});
});

describe("repairSessionFile", () => {
	it("drops a damaged middle line, relinks its child, and leaves a note in its place", () => {
		const dir = tempDir();
		const path = join(dir, "chat.jsonl");
		writeEntries(path, [
			header(),
			messageEntry("u1", null, "user", "question"),
			"{not json",
			messageEntry("a1", "missing-id", "assistant", "answer"),
			messageEntry("u2", "a1", "user", "follow-up"),
		]);
		const result = repairSessionFile(path, { fallbackId: "chat-1", fallbackCwd: "/project/work" });
		expect(result.droppedLines).toBe(1);
		expect(result.synthesizedHeader).toBe(false);
		const entries = loadEntriesFromFile(path);
		const note = entries.find((e) => e.type === "custom_message");
		expect(note?.type).toBe("custom_message");
		if (note?.type === "custom_message") {
			expect(note.customType).toBe("runmyai-damaged");
			expect(note.parentId).toBe("u1");
		}
		const a1 = entries.find((e) => e.id === "a1");
		expect(a1 && a1.type !== "session" ? a1.parentId : undefined).toBe(note?.id);
		// The shown path still walks question -> note -> answer -> follow-up.
		expect(shownMessagePath(entries).map((e) => e.id)).toEqual(["u1", "a1", "u2"]);
	});

	it("does not move a following entry on another branch onto the note", () => {
		const dir = tempDir();
		const path = join(dir, "chat.jsonl");
		writeEntries(path, [
			header(),
			messageEntry("u1", null, "user", "question"),
			messageEntry("a1", "u1", "assistant", "answer on the shown branch"),
			"{damaged",
			// a2 is a sibling version under u1 (its parent is intact) — repair
			// must not reparent it onto the note, which sits after a1.
			messageEntry("a2", "u1", "assistant", "answer on another branch"),
			messageEntry("u2", "a1", "user", "follow-up"),
		]);
		const result = repairSessionFile(path, { fallbackId: "chat-1", fallbackCwd: "/project/work" });
		expect(result.droppedLines).toBe(1);
		const entries = loadEntriesFromFile(path);
		const a2 = entries.find((e) => e.id === "a2");
		expect(a2 && a2.type !== "session" ? a2.parentId : undefined).toBe("u1");
		const versions = messageVersionsByPlace(entries);
		expect(versions.get("u1")?.map((e) => e.id)).toEqual(["a1", "a2"]);
		// Default shown version at u1 is the newest (a2); a2 was not moved under a1.
		expect(shownMessagePath(entries).map((e) => e.id)).toEqual(["u1", "a2"]);
	});

	it("shows after a rewind only what was written there since, with no choice saved for it", () => {
		const path = join(tempDir(), "chat.jsonl");
		const rewind = {
			type: "custom",
			id: "r1",
			parentId: "a1",
			timestamp: "2026-01-01T00:00:00.000Z",
			customType: "runmyai-shown",
			data: { parent: "a1", child: null },
		};
		const before = [
			header(),
			messageEntry("u1", null, "user", "question"),
			messageEntry("a1", "u1", "assistant", "answer"),
			messageEntry("u2", "a1", "user", "rewound"),
			rewind,
		];
		writeEntries(path, before);
		expect(shownMessagePath(loadEntriesFromFile(path)).map((e) => e.id)).toEqual(["u1", "a1"]);
		writeEntries(path, [...before, messageEntry("u3", "a1", "user", "sent after the app was opened again")]);
		expect(shownMessagePath(loadEntriesFromFile(path)).map((e) => e.id)).toEqual(["u1", "a1", "u3"]);
	});

	it("synthesizes a header when the first line is damaged", () => {
		const dir = tempDir();
		const path = join(dir, "chat.jsonl");
		writeEntries(path, [
			"{{{garbage",
			messageEntry("u1", null, "user", "question"),
			messageEntry("a1", "u1", "assistant", "answer"),
		]);
		const result = repairSessionFile(path, { fallbackId: "chat-9", fallbackCwd: "/project/work" });
		expect(result.synthesizedHeader).toBe(true);
		expect(result.droppedLines).toBe(1);
		const entries = loadEntriesFromFile(path);
		expect(entries[0]).toMatchObject({ type: "session", id: "chat-9", cwd: "/project/work" });
		expect(entries.some((e) => e.type === "custom_message")).toBe(true);
		expect(shownMessagePath(entries).map((e) => e.id)).toEqual(["u1", "a1"]);
	});

	it("drops a torn last line and a zero-filled tail", () => {
		const dir = tempDir();
		const torn = join(dir, "torn.jsonl");
		writeEntries(torn, [header(), messageEntry("u1", null, "user", "hello")]);
		writeFileSync(torn, `${readFileSync(torn, "utf8")}{"type":"message","id":"a1","parentId":"u1","timesta`, "utf8");
		const tornResult = repairSessionFile(torn, { fallbackId: "chat-1", fallbackCwd: "/project/work" });
		expect(tornResult.droppedLines).toBe(1);
		expect(loadEntriesFromFile(torn).map((e) => e.type)).toContain("custom_message");

		const zeroed = join(dir, "zeroed.jsonl");
		writeEntries(zeroed, [header(), messageEntry("u1", null, "user", "hello")]);
		writeFileSync(zeroed, readFileSync(zeroed, "utf8") + "\0".repeat(4096), "utf8");
		const zeroResult = repairSessionFile(zeroed, { fallbackId: "chat-1", fallbackCwd: "/project/work" });
		expect(zeroResult.droppedLines).toBe(1);
		expect(loadEntriesFromFile(zeroed).some((e) => e.id === "u1")).toBe(true);
	});

	it("leaves a clean file byte-identical with mtime unchanged", () => {
		const dir = tempDir();
		const path = join(dir, "chat.jsonl");
		writeEntries(path, [
			header(),
			{
				type: "custom",
				id: "h1",
				parentId: null,
				timestamp: "2026-01-01T00:00:00.500Z",
				customType: "runmyai-header",
				data: { formatVersion: 1, pcId: "pc-1" },
			},
			messageEntry("u1", "h1", "user", "hello"),
			messageEntry("a1", "u1", "assistant", "answer"),
		]);
		const before = readFileSync(path, "utf8");
		const mtime = statSync(path).mtimeMs;
		const result = repairSessionFile(path, { fallbackId: "chat-1", fallbackCwd: "/project/work" });
		expect(result).toEqual({ droppedLines: 0, synthesizedHeader: false });
		expect(readFileSync(path, "utf8")).toBe(before);
		expect(statSync(path).mtimeMs).toBe(mtime);
	});

	it("refuses a newer formatVersion and leaves the file untouched", () => {
		const dir = tempDir();
		const path = join(dir, "chat.jsonl");
		writeEntries(path, [
			header(),
			{
				type: "custom",
				id: "h1",
				parentId: null,
				timestamp: "2026-01-01T00:00:00.500Z",
				customType: "runmyai-header",
				data: { formatVersion: 2, pcId: "pc-1" },
			},
			messageEntry("u1", "h1", "user", "hello"),
		]);
		const before = readFileSync(path, "utf8");
		expect(() => repairSessionFile(path, { fallbackId: "chat-1", fallbackCwd: "/project/work" })).toThrow(
			/newer format/,
		);
		expect(readFileSync(path, "utf8")).toBe(before);
	});
});

describe("shown path helpers with interleaved hidden entries", () => {
	it("places versions by nearest message ancestor and honors runmyai-shown", () => {
		const sm = SessionManager.inMemory("/project/work");
		const u1 = sm.appendMessage(userMsg("question"));
		sm.appendCustomEntry("runmyai-attachments", { entryId: u1, attachments: [] });
		const a1 = sm.appendMessage(assistantMsg("answer one"));
		sm.appendLabelChange(a1, "bookmark");
		const u2 = sm.appendMessage(userMsg("follow-up"));
		sm.branch(u1);
		const a2 = sm.appendMessage(assistantMsg("answer two"));
		const entries = sm.getEntries();

		const byId = new Map(entries.map((e) => [e.id, e] as const));
		// a1's parent is the attachments custom entry; its place is still u1.
		expect(nearestMessageAncestorId(byId, entries.find((e) => e.id === a1)!)).toBe(u1);
		expect(nearestMessageAncestorId(byId, entries.find((e) => e.id === u2)!)).toBe(a1);
		const versions = messageVersionsByPlace(entries);
		expect(versions.get(u1)?.map((e) => e.id)).toEqual([a1, a2]);
		// Default shown = newest version at each place.
		expect(shownMessagePath(entries).map((e) => e.id)).toEqual([u1, a2]);

		const withShown: SessionEntry[] = [
			...entries,
			{
				type: "custom",
				id: "shown-1",
				parentId: a2,
				timestamp: "2026-01-01T00:00:09.000Z",
				customType: "runmyai-shown",
				data: { parent: u1, child: a1 },
			},
		];
		expect(shownMessagePath(withShown).map((e) => e.id)).toEqual([u1, a1, u2]);
	});
});

describe("system message entries are not places", () => {
	it("the first user message after Pi's system entry sits at the chat start (place null), as the app reads it", () => {
		const ts = "2026-12-15T00:00:00.000Z";
		const entries = [
			{
				type: "message",
				id: "s",
				parentId: null,
				timestamp: ts,
				message: { role: "system", content: "", timestamp: 0 },
			},
			{
				type: "message",
				id: "u1",
				parentId: "s",
				timestamp: ts,
				message: { role: "user", content: "hi", timestamp: 0 },
			},
			{
				type: "message",
				id: "u2",
				parentId: "s",
				timestamp: ts,
				message: { role: "user", content: "hi again", timestamp: 0 },
			},
		] as unknown as SessionEntry[];
		const byId = new Map(entries.map((e) => [e.id, e]));
		expect(nearestMessageAncestorId(byId, entries[1])).toBeNull();
		const groups = messageVersionsByPlace(entries);
		expect(groups.get(null)?.map((e) => e.id)).toEqual(["u1", "u2"]);
		expect(groups.has("s")).toBe(false);
	});
});
