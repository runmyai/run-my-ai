// The safety policy table (modes x the 16 switches), Always-allow matching,
// decline lines, project roots and the secrets deny path. Pure functions:
// the channel that feeds them is covered in safety-channel.test.ts.

import { describe, expect, it } from "vitest";
import {
	accountServiceForHost,
	alwaysMatches,
	DEFAULT_SAFETY_SNAPSHOT,
	decidePermission,
	declineLineFor,
	effectivePermissionKind,
	type PermissionAskLike,
	permissionSwitch,
	projectRootsFor,
	secretsDenyPaths,
	unboxedDeclineLine,
	validateSafetySnapshot,
} from "../src/core/jobs/safety-policy.ts";

const ROOTS = ["/proj"];

interface Rep {
	switchNo: number;
	ask: PermissionAskLike;
	roots?: string[];
}

const REPS: Rep[] = [
	{ switchNo: 1, ask: { kind: "write", place: "/proj/sub" } },
	{ switchNo: 2, ask: { kind: "command", place: "/proj" } },
	{ switchNo: 3, ask: { kind: "website", place: "example.com", host: "example.com" } },
	{ switchNo: 4, ask: { kind: "package", place: "/usr/local/lib/tool" } },
	{ switchNo: 5, ask: { kind: "connector-read", place: "weather" } },
	{ switchNo: 6, ask: { kind: "read", place: "/outside" } },
	{ switchNo: 7, ask: { kind: "write", place: "/outside" } },
	{ switchNo: 8, ask: { kind: "private", place: "/home/u/.ssh", path: "/home/u/.ssh/id_rsa" } },
	{ switchNo: 9, ask: { kind: "send", place: "files.example.com", host: "files.example.com" } },
	{ switchNo: 10, ask: { kind: "account", place: "github.com", host: "github.com" } },
	{ switchNo: 11, ask: { kind: "connector-write", place: "mail" } },
	{ switchNo: 12, ask: { kind: "admin", place: "sudo apt install x" } },
	{ switchNo: 13, ask: { kind: "autostart", place: "/home/u/.config/autostart/x.desktop" } },
	{ switchNo: 14, ask: { kind: "run", place: "/home/u/bin/tool" } },
	{ switchNo: 15, ask: { kind: "device", place: "/dev/video0" } },
	{ switchNo: 15, ask: { kind: "window", place: "@/tmp/.X11-unix/X0" } },
	{ switchNo: 16, ask: { kind: "other", place: "203.0.113.9:53" } },
];

describe("switch mapping", () => {
	it("maps each representative kind to its switch", () => {
		for (const rep of REPS) {
			const kind = effectivePermissionKind(rep.ask);
			expect(permissionSwitch(kind, rep.ask, rep.roots ?? ROOTS), `switch for ${rep.ask.kind}`).toBe(rep.switchNo);
		}
	});

	it("reclassifies by place and host", () => {
		// A website ask to an account host is an account use (switch 10).
		const gh: PermissionAskLike = { kind: "website", place: "api.github.com", host: "api.github.com" };
		expect(effectivePermissionKind(gh)).toBe("account");
		expect(permissionSwitch("account", gh, ROOTS)).toBe(10);
		// Loopback / LAN gate places are other-kind cards of their own name (switch 16).
		const pc: PermissionAskLike = { kind: "other", place: "127.0.0.1:8080 (this PC)", host: "127.0.0.1" };
		expect(effectivePermissionKind(pc)).toBe("this PC");
		expect(permissionSwitch("this PC", pc, ROOTS)).toBe(16);
		const lan: PermissionAskLike = {
			kind: "other",
			place: "priv.example -> 192.168.77.7 (your local network)",
			host: "priv.example",
		};
		expect(effectivePermissionKind(lan)).toBe("local network");
		expect(permissionSwitch("local network", lan, ROOTS)).toBe(16);
		// The docker socket cards as docker (switch 14).
		const docker: PermissionAskLike = { kind: "run", place: "/var/run/docker.sock", path: "/var/run/docker.sock" };
		expect(effectivePermissionKind(docker)).toBe("docker");
		expect(permissionSwitch("docker", docker, ROOTS)).toBe(14);
		// Connector spellings from the texts and the design both land on 5 / 11.
		expect(permissionSwitch("connector read", { kind: "connector read", place: "w" }, ROOTS)).toBe(5);
		expect(permissionSwitch("connector write", { kind: "connector write", place: "w" }, ROOTS)).toBe(11);
	});

	it("splits write and read by the project roots", () => {
		expect(permissionSwitch("write", { kind: "write", place: "/proj/a" }, ROOTS)).toBe(1);
		expect(permissionSwitch("write", { kind: "write", place: "/projx/a" }, ROOTS)).toBe(7);
		expect(permissionSwitch("read", { kind: "read", place: "/outside" }, ROOTS)).toBe(6);
	});
});

describe("the 16 switches x 3 modes table", () => {
	const switched = REPS.filter((r) => r.switchNo !== 15 || r.ask.kind === "device");
	for (const mode of ["ask_when_needed", "ask_every_time", "full"] as const) {
		it(`mode ${mode}`, () => {
			const snapshot = { ...DEFAULT_SAFETY_SNAPSHOT, mode };
			for (const rep of switched) {
				const decision = decidePermission(snapshot, rep.ask, rep.roots ?? ROOTS);
				const cards = mode === "full" ? false : mode === "ask_every_time" ? rep.switchNo !== 2 : rep.switchNo > 5;
				expect(decision.action === "card", `${mode} switch ${rep.switchNo} (${rep.ask.kind})`).toBe(cards);
			}
		});
	}

	it("ask_every_time still lets the project-read part of switch 6 through", () => {
		const snapshot = { ...DEFAULT_SAFETY_SNAPSHOT, mode: "ask_every_time" as const };
		const inside: PermissionAskLike = { kind: "read", place: "/proj/docs", path: "/proj/docs/a.md" };
		expect(decidePermission(snapshot, inside, ROOTS).action).toBe("allow");
		// …but writing inside still asks in that mode.
		expect(decidePermission(snapshot, { kind: "write", place: "/proj/docs" }, ROOTS).action).toBe("card");
	});

	it("flipping a switch flips only its own row", () => {
		const websiteAsks = {
			...DEFAULT_SAFETY_SNAPSHOT,
			switches: DEFAULT_SAFETY_SNAPSHOT.switches.map((v, i) => (i === 2 ? ("asks" as const) : v)),
		};
		expect(decidePermission(websiteAsks, REPS[2]!.ask, ROOTS).action).toBe("card");
		const readsFree = {
			...DEFAULT_SAFETY_SNAPSHOT,
			switches: DEFAULT_SAFETY_SNAPSHOT.switches.map((v, i) => (i === 5 ? ("free" as const) : v)),
		};
		expect(decidePermission(readsFree, { kind: "read", place: "/outside" }, ROOTS).action).toBe("allow");
		expect(decidePermission(readsFree, { kind: "write", place: "/outside" }, ROOTS).action).toBe("card");
	});
});

describe("always allow matching", () => {
	const withAlways = (alwaysAllow: { kind: string; value: string }[]) => ({
		...DEFAULT_SAFETY_SNAPSHOT,
		alwaysAllow,
	});

	it("matches the exact place and anything under it", () => {
		const snap = withAlways([{ kind: "read", value: "/outside" }]);
		expect(alwaysMatches(snap, "read", { kind: "read", place: "/outside" })).toBe(true);
		expect(alwaysMatches(snap, "read", { kind: "read", place: "/outside/sub" })).toBe(true);
		expect(alwaysMatches(snap, "read", { kind: "read", place: "/outsidex" })).toBe(false);
		expect(alwaysMatches(snap, "write", { kind: "write", place: "/outside" })).toBe(false);
		// A matched ask never cards, even in ask-every-time mode.
		expect(
			decidePermission({ ...snap, mode: "ask_every_time" }, { kind: "read", place: "/outside/sub" }, ROOTS).action,
		).toBe("allow");
	});

	it("matches hosts by exact value or a parent the user allowed, never the reverse", () => {
		const parent = withAlways([{ kind: "website", value: "example.com" }]);
		expect(
			alwaysMatches(parent, "website", { kind: "website", place: "api.example.com", host: "api.example.com" }),
		).toBe(true);
		expect(alwaysMatches(parent, "website", { kind: "website", place: "example.com", host: "example.com" })).toBe(
			true,
		);
		expect(alwaysMatches(parent, "send", { kind: "send", place: "api.example.com", host: "api.example.com" })).toBe(
			false,
		);
		const childOnly = withAlways([{ kind: "website", value: "api.example.com" }]);
		expect(alwaysMatches(childOnly, "website", { kind: "website", place: "example.com", host: "example.com" })).toBe(
			false,
		);
	});

	it("matches account hosts through the reclassification", () => {
		const snap = withAlways([{ kind: "account", value: "github.com" }]);
		const ask: PermissionAskLike = { kind: "website", place: "api.github.com", host: "api.github.com" };
		expect(decidePermission(snap, ask, ROOTS).action).toBe("allow");
	});
});

describe("decline lines (word for word)", () => {
	const tail = "Don't try another way to get it. Carry on without it, or ask the user.";
	const cases: Array<[PermissionAskLike, string]> = [
		[{ kind: "read", place: "/outside", path: "/outside/x.txt" }, `reading /outside/x.txt`],
		[{ kind: "private", place: "/home/u/.ssh", path: "/home/u/.ssh/id_rsa" }, `reading /home/u/.ssh/id_rsa`],
		[{ kind: "write", place: "/outside" }, `changing files in /outside`],
		[{ kind: "run", place: "/home/u/bin/tool" }, `running /home/u/bin/tool`],
		[{ kind: "package", place: "/usr/local/lib/tool" }, `using /usr/local/lib/tool`],
		[{ kind: "website", place: "example.com", host: "example.com" }, `visiting example.com`],
		[{ kind: "send", place: "up.example.com", host: "up.example.com" }, `sending data to up.example.com`],
		[
			{ kind: "other", place: "127.0.0.1:8080 (this PC)", host: "127.0.0.1" },
			`reaching 127.0.0.1:8080 on this computer`,
		],
		[
			{ kind: "other", place: "priv.example -> 192.168.77.7 (your local network)", host: "priv.example" },
			`reaching priv.example on the local network`,
		],
		[{ kind: "account", place: "github.com", host: "github.com" }, `using the user's GitHub sign-in`],
		[
			{ kind: "autostart", place: "/home/u/.config/autostart/x.desktop" },
			`making /home/u/.config/autostart/x.desktop start by itself`,
		],
		[{ kind: "window", place: "@/tmp/.X11-unix/X0" }, `opening a window`],
		[{ kind: "device", place: "/dev/video0" }, `using the /dev/video0`],
		[{ kind: "connector-read", place: "weather" }, `looking things up in weather`],
		[{ kind: "connector-write", place: "mail" }, `making changes in mail`],
		[{ kind: "run", place: "/var/run/docker.sock" }, `using Docker`],
		[{ kind: "other", place: "some socket" }, `some socket`],
	];
	it("builds each settled line", () => {
		for (const [ask, what] of cases) {
			expect(declineLineFor(ask), ask.kind).toBe(`The user declined: ${what}. ${tail}`);
		}
	});

	it("uses the settled admin form and the unboxed form", () => {
		expect(declineLineFor({ kind: "admin", place: "sudo apt" })).toBe(
			`The user declined running this as admin. ${tail}`,
		);
		expect(unboxedDeclineLine()).toBe(`The user declined: running this command without the safe workspace. ${tail}`);
	});

	it("names account services", () => {
		expect(accountServiceForHost("github.com")).toBe("GitHub");
		expect(accountServiceForHost("api.gitlab.com")).toBe("GitLab");
		expect(accountServiceForHost("example.com")).toBeUndefined();
	});
});

describe("project roots per chat kind", () => {
	it("a chat-kind chat has exactly its own folder: extras are ignored", () => {
		expect(projectRootsFor({ cwd: "/a", mainFolder: "/m", extraFolders: ["/x", "/y"], chatKind: "chat" })).toEqual([
			"/a",
			"/m",
		]);
	});

	it("a code/project chat adds its extra folders", () => {
		expect(projectRootsFor({ cwd: "/a", mainFolder: "/m", extraFolders: ["/x", "/y"], chatKind: "code" })).toEqual([
			"/a",
			"/m",
			"/x",
			"/y",
		]);
	});

	it("no meta entry is treated like a chat (extras ignored), duplicates collapse", () => {
		expect(projectRootsFor({ cwd: "/a", mainFolder: "/a", extraFolders: ["/x"], chatKind: null })).toEqual(["/a"]);
		expect(projectRootsFor({ cwd: "/a", mainFolder: null, extraFolders: [], chatKind: "code" })).toEqual(["/a"]);
	});
});

describe("secrets deny path", () => {
	it("is <data>/secrets for the app layout <data>/harness/agent", () => {
		expect(secretsDenyPaths("/data/harness/agent")).toEqual(["/data/secrets"]);
		expect(secretsDenyPaths("/x/y/agent")).toEqual(["/x/secrets"]);
	});
});

describe("snapshot validation", () => {
	it("accepts a full snapshot", () => {
		const out = validateSafetySnapshot({
			mode: "full",
			switches: Array(16).fill("asks"),
			offline: true,
			alwaysAllow: [{ kind: "website", value: "example.com" }],
		});
		expect(out.ok).toBe(true);
		if (out.ok) {
			expect(out.snapshot.mode).toBe("full");
			expect(out.snapshot.switches).toHaveLength(16);
			expect(out.snapshot.offline).toBe(true);
		}
	});

	it("accepts a minimal undo-only snapshot and validates the undo fields", () => {
		const minimal = validateSafetySnapshot({ undoLimitBytes: 100, undoSkipPatterns: ["build/", "*.tmp"] });
		expect(minimal.ok).toBe(true);
		if (minimal.ok) {
			expect(minimal.snapshot.undoLimitBytes).toBe(100);
			expect(minimal.snapshot.undoSkipPatterns).toEqual(["build/", "*.tmp"]);
			expect(minimal.snapshot.mode).toBeUndefined();
		}
		for (const bad of [
			{ undoLimitBytes: -1 },
			{ undoLimitBytes: "100" },
			{ undoSkipPatterns: [""] },
			{ undoSkipPatterns: ["  "] },
			{ undoSkipPatterns: ["!keep"] },
			{ undoSkipPatterns: Array(201).fill("x") },
			{ undoSkipPatterns: ["x".repeat(201)] },
			{ undoSkipPatterns: "x/" },
		]) {
			expect(validateSafetySnapshot(bad).ok, JSON.stringify(bad)).toBe(false);
		}
	});

	it("rejects malformed snapshots with a reason", () => {
		for (const bad of [
			{ mode: "sometimes", switches: Array(16).fill("free"), offline: false, alwaysAllow: [] },
			{ mode: "full", switches: Array(15).fill("free"), offline: false, alwaysAllow: [] },
			{ mode: "full", switches: [...Array(15).fill("free"), "maybe"], offline: false, alwaysAllow: [] },
			{ mode: "full", switches: Array(16).fill("free"), offline: "no", alwaysAllow: [] },
			{ mode: "full", switches: Array(16).fill("free"), offline: false, alwaysAllow: [{ kind: "read" }] },
			"nope",
		]) {
			const out = validateSafetySnapshot(bad);
			expect(out.ok, JSON.stringify(bad)).toBe(false);
		}
	});
});
