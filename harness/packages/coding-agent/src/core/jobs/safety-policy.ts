// The safety policy the harness applies to every permission the helper
// asks about: the three modes over the sixteen switches, the Always-allow
// list, and the lines the model reads when something is declined. Pure
// functions over plain data — the wire (helper events in, app answers out)
// lives in registry.ts, the texts are the app's settled wording.

import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

// The shared sensitive-place list ships beside this module in every
// layout: in source and in the unbundled dist (tsc copies the JSON
// next to the JS), and at the bundle root (the package build copies
// it there). An import attribute would be rejected by the package
// build's module settings, and a bare require is left unbundled, so
// read the file through fs where each layout keeps it.
function loadSensitivePlaces(): string[] {
	for (const rel of ["./sensitive-places.json", "../sensitive-places.json"]) {
		try {
			const raw: unknown = JSON.parse(readFileSync(fileURLToPath(new URL(rel, import.meta.url)), "utf8"));
			if (Array.isArray(raw)) return raw.filter((v): v is string => typeof v === "string");
		} catch {
			// Try the next layout.
		}
	}
	return [];
}

const sensitivePlacesJson: string[] = loadSensitivePlaces();

/**
 * Home-relative places a boxed command may only enter after a card
 * (password stores, browser profiles, cloud credentials). One shared
 * JSON list: the helper embeds the same file, so the box judge and the
 * tool gate always agree.
 */
export const SENSITIVE_PLACE_DIMS: readonly string[] = sensitivePlacesJson;

/** Whether a canonical path sits at or under any of the given entries. */
export function isPathAllowed(path: string, allowedPaths: string[]): boolean {
	return allowedPaths.some((entry) => {
		const base = entry.length > 1 ? entry.replace(/\/+$/, "") : entry;
		return path === base || path.startsWith(`${base}/`);
	});
}

/** Whether a canonical path sits at or under any deny-list entry. */
export function isDeniedPath(path: string, denyPaths: string[]): boolean {
	return isPathAllowed(path, denyPaths);
}

/** Whether a canonical path is at or under a sensitive place under [homeDir]. */
export function isSensitivePath(path: string, homeDir: string): boolean {
	return SENSITIVE_PLACE_DIMS.some((dim) => isDeniedPath(path, [join(homeDir, dim)]));
}

/** Whether [target] is at or under any of the project roots. */
export function isInsideRoots(target: string, projectRoots: string[]): boolean {
	return insideRoots(target, projectRoots);
}

export interface ClassifiedToolPath {
	kind: string;
	place: string;
	path: string;
}

/**
 * Classify one canonical tool target the way the box judge phrases it:
 * a sensitive place is `private`; anything else is `read` or `write`
 * with the containing folder as the place (or the target itself for
 * directory targets like ls/grep/find).
 */
export function classifyToolPath(input: {
	canonical: string;
	homeDir: string;
	isWrite: boolean;
	targetIsDirectory?: boolean;
}): ClassifiedToolPath {
	const { canonical, homeDir, isWrite } = input;
	if (isSensitivePath(canonical, homeDir)) {
		return { kind: "private", place: canonical, path: canonical };
	}
	return {
		kind: isWrite ? "write" : "read",
		place: input.targetIsDirectory ? canonical : dirname(canonical),
		path: canonical,
	};
}

export type SafetyMode = "ask_every_time" | "ask_when_needed" | "full";
export type SafetySwitchValue = "free" | "asks";

export interface SafetyAlwaysAllow {
	kind: string;
	value: string;
}

export interface SafetySnapshot {
	mode: SafetyMode;
	/** Sixteen values; index 0 is switch 1. */
	switches: SafetySwitchValue[];
	offline: boolean;
	alwaysAllow: SafetyAlwaysAllow[];
	/** The undo store limit in bytes, when the app carries it on this push. */
	undoLimitBytes?: number;
	/** The user's extra undo skip patterns (gitignore-style), when carried on this push. */
	undoSkipPatterns?: string[];
	/** Skill names switched off for this chat (the app's effective list), when carried on this push. */
	skillsDisabled?: string[];
}

/** A safety push may carry any subset of fields; absent fields keep their last values. */
export type PartialSafetySnapshot = Partial<SafetySnapshot>;

/** Switch defaults: 1–5 free, 6–16 ask. */
export const DEFAULT_SAFETY_SNAPSHOT: SafetySnapshot = {
	mode: "ask_when_needed",
	switches: [
		"free",
		"free",
		"free",
		"free",
		"free",
		"asks",
		"asks",
		"asks",
		"asks",
		"asks",
		"asks",
		"asks",
		"asks",
		"asks",
		"asks",
		"asks",
	],
	offline: false,
	alwaysAllow: [],
};

export function cloneSafetySnapshot(snapshot: SafetySnapshot): SafetySnapshot {
	return {
		mode: snapshot.mode,
		switches: [...snapshot.switches],
		offline: snapshot.offline,
		alwaysAllow: snapshot.alwaysAllow.map((a) => ({ ...a })),
		...(snapshot.undoLimitBytes !== undefined ? { undoLimitBytes: snapshot.undoLimitBytes } : {}),
		...(snapshot.undoSkipPatterns !== undefined ? { undoSkipPatterns: [...snapshot.undoSkipPatterns] } : {}),
		...(snapshot.skillsDisabled !== undefined ? { skillsDisabled: [...snapshot.skillsDisabled] } : {}),
	};
}

/** A permission question as the helper (or a tool gate) phrases it. */
export interface PermissionAskLike {
	kind: string;
	place: string;
	path?: string;
	host?: string;
	program?: string;
}

const ACCOUNT_SERVICES: Array<[string, string]> = [
	["github.com", "GitHub"],
	["gitlab.com", "GitLab"],
];

/** The sign-in name for a known account host, else undefined. */
export function accountServiceForHost(host: string): string | undefined {
	const lower = host.toLowerCase();
	for (const [domain, name] of ACCOUNT_SERVICES) {
		if (lower === domain || lower.endsWith(`.${domain}`)) return name;
	}
	return undefined;
}

/**
 * The card kind an ask is decided and shown under. The helper speaks a
 * smaller vocabulary (loopback and LAN gate asks arrive as `other` with the
 * place naming the class, docker arrives as `run`); the harness knows the
 * job's command and the settled card kinds, so it reclassifies here.
 */
export function effectivePermissionKind(ask: PermissionAskLike): string {
	if ((ask.kind === "website" || ask.kind === "send") && accountServiceForHost(ask.host ?? ask.place)) {
		return "account";
	}
	if (ask.kind === "other" && ask.place.endsWith(" (this PC)")) return "this PC";
	if (ask.kind === "other" && ask.place.endsWith(" (your local network)")) return "local network";
	if (ask.kind === "run" && (ask.place.endsWith("docker.sock") || ask.place.endsWith("podman.sock"))) {
		return "docker";
	}
	return ask.kind;
}

function stripSuffix(place: string, suffix: string): string {
	return place.endsWith(suffix) ? place.slice(0, -suffix.length) : place;
}

function insideRoots(target: string, projectRoots: string[]): boolean {
	for (const root of projectRoots) {
		const base = root.length > 1 ? root.replace(/\/+$/, "") : root;
		if (target === base || target.startsWith(`${base}/`)) return true;
	}
	return false;
}

/** The switch (1–16) an effective kind falls under for this ask. */
export function permissionSwitch(kind: string, ask: PermissionAskLike, projectRoots: string[]): number {
	switch (kind) {
		case "command":
			return 2;
		case "website":
			return 3;
		case "package":
			return 4;
		case "connector-read":
		case "connector read":
			return 5;
		case "read":
			return 6;
		case "write":
			return insideRoots(ask.place || ask.path || "", projectRoots) ? 1 : 7;
		case "private":
			return 8;
		case "send":
			return 9;
		case "account":
			return 10;
		case "connector-write":
		case "connector write":
			return 11;
		case "admin":
			return 12;
		case "autostart":
			return 13;
		case "run":
		case "docker":
			return 14;
		case "device":
		case "window":
			return 15;
		default:
			return 16;
	}
}

/** The value an `always` answer records for this ask. */
export function alwaysValueFor(kind: string, ask: PermissionAskLike): string {
	if (kind === "website" || kind === "send" || kind === "account") return ask.host ?? ask.place;
	return ask.place;
}

const HOST_KINDS = new Set(["website", "send", "account"]);

/**
 * Whether the snapshot's Always-allow list already covers this ask: exact
 * kind, then the host itself or a parent domain the user allowed (never
 * the reverse), or the place itself or a folder above it.
 */
export function alwaysMatches(snapshot: SafetySnapshot, kind: string, ask: PermissionAskLike): boolean {
	for (const entry of snapshot.alwaysAllow) {
		if (entry.kind !== kind) continue;
		if (HOST_KINDS.has(kind)) {
			const host = (ask.host ?? ask.place).toLowerCase();
			const allowed = entry.value.toLowerCase();
			if (host === allowed || host.endsWith(`.${allowed}`)) return true;
			continue;
		}
		const candidates = [ask.place, ...(ask.path ? [ask.path] : [])];
		const allowed = entry.value.replace(/\/+$/, "");
		if (candidates.some((c) => c === allowed || c.startsWith(`${allowed}/`))) return true;
	}
	return false;
}

export type PermissionDecision = { action: "allow" } | { action: "card"; kind: string; switch: number };

/**
 * Decide one ask under a snapshot. Reading inside the project roots is
 * free in every mode; Full access frees everything (the keyring gate and
 * the deny list live helper-side); Ask every time cards everything except
 * starting a command; Ask when needed follows the switches. An Always
 * entry allows before any card, in every mode.
 */
export function decidePermission(
	snapshot: SafetySnapshot,
	ask: PermissionAskLike,
	projectRoots: string[],
): PermissionDecision {
	const kind = effectivePermissionKind(ask);
	if (kind === "read" && insideRoots(ask.place || ask.path || "", projectRoots)) return { action: "allow" };
	if (snapshot.mode === "full") return { action: "allow" };
	// Admin has no Always button: every admin run cards in the ask modes.
	if (kind !== "admin" && alwaysMatches(snapshot, kind, ask)) return { action: "allow" };
	const switchNo = permissionSwitch(kind, ask, projectRoots);
	if (snapshot.mode === "ask_every_time") {
		return switchNo === 2 ? { action: "allow" } : { action: "card", kind, switch: switchNo };
	}
	return snapshot.switches[switchNo - 1] === "free" ? { action: "allow" } : { action: "card", kind, switch: switchNo };
}

/** The card text for running without the safe workspace (settled wording). */
export const UNBOXED_CARD_TEXT = "The safe workspace can't run on this system. Run this command without it?";

const DECLINE_TAIL = "Don't try another way to get it. Carry on without it, or ask the user.";

/** The settled decline line for one refused ask. */
export function declineLineFor(ask: PermissionAskLike): string {
	const kind = effectivePermissionKind(ask);
	if (kind === "admin") return `The user declined running this as admin. ${DECLINE_TAIL}`;
	let what: string;
	switch (kind) {
		case "read":
		case "private":
			what = `reading ${ask.path ?? ask.place}`;
			break;
		case "write":
			what = `changing files in ${ask.place}`;
			break;
		case "run":
			what = `running ${ask.place}`;
			break;
		case "package":
			what = `using ${ask.place}`;
			break;
		case "website":
			what = `visiting ${ask.host ?? ask.place}`;
			break;
		case "send":
			what = `sending data to ${ask.host ?? ask.place}`;
			break;
		case "this PC":
			what = `reaching ${stripSuffix(ask.place, " (this PC)")} on this computer`;
			break;
		case "local network":
			what = `reaching ${ask.host ?? stripSuffix(ask.place, " (your local network)")} on the local network`;
			break;
		case "account": {
			const host = ask.host ?? ask.place;
			what = `using the user's ${accountServiceForHost(host) ?? host} sign-in`;
			break;
		}
		case "autostart":
			what = `making ${ask.place} start by itself`;
			break;
		case "window":
			what = "opening a window";
			break;
		case "device":
			what = `using the ${ask.place}`;
			break;
		case "connector-read":
		case "connector read":
			what = `looking things up in ${ask.place}`;
			break;
		case "connector-write":
		case "connector write":
			what = `making changes in ${ask.place}`;
			break;
		case "docker":
			what = "using Docker";
			break;
		default:
			what = ask.place;
			break;
	}
	return `The user declined: ${what}. ${DECLINE_TAIL}`;
}

/** The decline line when the user says no to running without the box. */
export function unboxedDeclineLine(): string {
	return `The user declined: running this command without the safe workspace. ${DECLINE_TAIL}`;
}

/**
 * A chat's project roots: the session working folder and the main folder,
 * plus the extra folders only for project ("code") chats — a chat-kind
 * chat has exactly one folder of its own, so its extras never widen the box.
 */
export function projectRootsFor(input: {
	cwd: string;
	mainFolder?: string | null;
	extraFolders?: string[];
	chatKind?: string | null;
}): string[] {
	const roots: string[] = [];
	const add = (folder: string | null | undefined) => {
		if (folder && !roots.includes(folder)) roots.push(folder);
	};
	add(input.cwd);
	add(input.mainFolder);
	if (input.chatKind === "code") {
		for (const folder of input.extraFolders ?? []) add(folder);
	}
	return roots;
}

/**
 * The paths a boxed command must never open: the app data folder's
 * `secrets/` part, where the password store lives (it does not exist yet;
 * the name is settled here so the store lands inside the deny list).
 * The app lays its data out as `<data>/harness/agent`, so the data
 * folder is two levels above the agent dir — the same rule the undo
 * store uses.
 */
export function secretsDenyPaths(agentDir: string): string[] {
	return [join(dirname(dirname(agentDir)), "secrets")];
}

const SWITCH_VALUES = new Set(["free", "asks"]);
const MODES = new Set(["ask_every_time", "ask_when_needed", "full"]);

/**
 * Validate an untrusted snapshot (the set_safety wire input). Any field
 * may be absent (a minimal push carrying only the undo fields is fine);
 * absent fields keep their last values when the caller merges.
 */
export function validateSafetySnapshot(
	input: unknown,
): { ok: true; snapshot: PartialSafetySnapshot } | { ok: false; error: string } {
	if (!input || typeof input !== "object") return { ok: false, error: "set_safety requires an object" };
	const raw = input as Record<string, unknown>;
	if (raw.mode !== undefined && (typeof raw.mode !== "string" || !MODES.has(raw.mode))) {
		return { ok: false, error: "set_safety mode must be ask_every_time, ask_when_needed or full" };
	}
	if (raw.switches !== undefined) {
		if (!Array.isArray(raw.switches) || raw.switches.length !== 16) {
			return { ok: false, error: "set_safety switches must hold 16 values" };
		}
		for (const value of raw.switches) {
			if (typeof value !== "string" || !SWITCH_VALUES.has(value)) {
				return { ok: false, error: "set_safety switches must be free or asks" };
			}
		}
	}
	if (raw.offline !== undefined && typeof raw.offline !== "boolean") {
		return { ok: false, error: "set_safety offline must be a boolean" };
	}
	if (
		raw.undoLimitBytes !== undefined &&
		raw.undoLimitBytes !== null &&
		(typeof raw.undoLimitBytes !== "number" || !Number.isFinite(raw.undoLimitBytes) || raw.undoLimitBytes < 0)
	) {
		return { ok: false, error: "set_safety undoLimitBytes must be a non-negative number" };
	}
	if (raw.skillsDisabled !== undefined && raw.skillsDisabled !== null) {
		if (!Array.isArray(raw.skillsDisabled) || raw.skillsDisabled.length > 512) {
			return { ok: false, error: "set_safety skillsDisabled must be a list of at most 512 names" };
		}
		for (const name of raw.skillsDisabled) {
			if (typeof name !== "string" || name.trim().length === 0 || name.length > 200) {
				return { ok: false, error: "set_safety skillsDisabled entries must be non-empty names" };
			}
		}
	}
	if (raw.undoSkipPatterns !== undefined && raw.undoSkipPatterns !== null) {
		if (!Array.isArray(raw.undoSkipPatterns) || raw.undoSkipPatterns.length > 200) {
			return { ok: false, error: "set_safety undoSkipPatterns must be a list of at most 200 patterns" };
		}
		for (const pattern of raw.undoSkipPatterns) {
			if (
				typeof pattern !== "string" ||
				pattern.trim().length === 0 ||
				pattern.length > 200 ||
				pattern.startsWith("!")
			) {
				return {
					ok: false,
					error: "set_safety undoSkipPatterns entries must be non-empty patterns of at most 200 chars, without '!'",
				};
			}
		}
	}
	const alwaysAllow: SafetyAlwaysAllow[] = [];
	if (raw.alwaysAllow !== undefined) {
		if (!Array.isArray(raw.alwaysAllow)) return { ok: false, error: "set_safety alwaysAllow must be a list" };
		for (const item of raw.alwaysAllow) {
			if (!item || typeof item !== "object")
				return { ok: false, error: "set_safety alwaysAllow entries need kind and value" };
			const entry = item as Record<string, unknown>;
			if (
				typeof entry.kind !== "string" ||
				entry.kind.length === 0 ||
				typeof entry.value !== "string" ||
				entry.value.length === 0
			) {
				return { ok: false, error: "set_safety alwaysAllow entries need kind and value" };
			}
			alwaysAllow.push({ kind: entry.kind, value: entry.value });
		}
	}
	const snapshot: PartialSafetySnapshot = {
		...(raw.mode !== undefined ? { mode: raw.mode as SafetyMode } : {}),
		...(raw.switches !== undefined ? { switches: [...(raw.switches as SafetySwitchValue[])] } : {}),
		...(raw.offline !== undefined ? { offline: raw.offline as boolean } : {}),
		...(raw.alwaysAllow !== undefined ? { alwaysAllow } : {}),
		...(typeof raw.undoLimitBytes === "number" ? { undoLimitBytes: raw.undoLimitBytes } : {}),
		...(Array.isArray(raw.undoSkipPatterns) ? { undoSkipPatterns: [...(raw.undoSkipPatterns as string[])] } : {}),
		...(Array.isArray(raw.skillsDisabled) ? { skillsDisabled: [...(raw.skillsDisabled as string[])] } : {}),
	};
	return { ok: true, snapshot };
}
