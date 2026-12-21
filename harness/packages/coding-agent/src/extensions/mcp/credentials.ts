/**
 * Connector keys: API keys and other secrets a connector needs, kept out of `mcp.json`.
 *
 * The store is `<data>/secrets/credentials.json`, two levels above the agent dir (`<data>/harness/agent`).
 * Config values refer to a saved key as `secret:<name>` (anywhere in the value, for example
 * `Authorization: Bearer secret:tok`); the runtime replaces the reference with the stored value at
 * connect time and writes it nowhere else. A value containing a reference is not expanded further:
 * stored secrets are literal.
 *
 * The file is owner-only (0600 in a 0700 folder) and written atomically (temp file + rename), so a
 * crash mid-write never truncates the store. A missing or wholly malformed store reads as empty; a
 * malformed single entry drops only that entry — the connector then fails closed on its missing
 * key instead of taking every other connector's keys with it.
 */

import { chmodSync, mkdirSync, readFileSync, renameSync, unlinkSync, writeFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";

export interface ConnectorKeys {
	servers: Record<string, { keys: Record<string, string> }>;
}

const EMPTY: ConnectorKeys = { servers: {} };

function isRecord(value: unknown): value is Record<string, unknown> {
	return typeof value === "object" && value !== null && !Array.isArray(value);
}

/** The secrets folder for an agent dir: `<data>/secrets` beside `<data>/harness/agent`. */
export function secretsDirOf(agentDir: string): string {
	return join(dirname(dirname(resolve(agentDir))), "secrets");
}

export function credentialsPathOf(agentDir: string): string {
	return join(secretsDirOf(agentDir), "credentials.json");
}

function parseCredentials(content: string): ConnectorKeys {
	const parsed: unknown = JSON.parse(content);
	if (!isRecord(parsed)) return EMPTY;
	const servers = parsed.servers === undefined ? {} : parsed.servers;
	if (!isRecord(servers)) return EMPTY;
	const out: ConnectorKeys["servers"] = {};
	for (const [name, entry] of Object.entries(servers)) {
		if (!isRecord(entry) || !isRecord(entry.keys)) continue;
		const keys: Record<string, string> = {};
		let valid = true;
		for (const [key, value] of Object.entries(entry.keys)) {
			if (typeof value !== "string") {
				valid = false;
				break;
			}
			keys[key] = value;
		}
		if (valid) out[name] = { keys };
	}
	return { servers: out };
}

export function readConnectorCredentials(agentDir: string): ConnectorKeys {
	try {
		return parseCredentials(readFileSync(credentialsPathOf(agentDir), "utf8"));
	} catch {
		return EMPTY;
	}
}

export function writeConnectorCredentials(agentDir: string, credentials: ConnectorKeys): void {
	const dir = secretsDirOf(agentDir);
	mkdirSync(dir, { recursive: true, mode: 0o700 });
	const path = credentialsPathOf(agentDir);
	// Atomic replace: a crash or a concurrent read must never see a truncated store.
	const tmp = `${path}.tmp-${process.pid}`;
	try {
		writeFileSync(tmp, `${JSON.stringify({ version: 1, ...credentials }, null, 2)}\n`, {
			encoding: "utf8",
			mode: 0o600,
		});
		chmodSync(tmp, 0o600);
		renameSync(tmp, path);
	} catch (error) {
		try {
			unlinkSync(tmp);
		} catch {
			// Already gone (or never created): the original error is the one that matters.
		}
		throw error;
	}
}

/**
 * A reference is `secret:<name>` at the start of the value or right after a separator
 * (space, `,`, `;`, `:`, `=`, `/`, a quote, or an opening bracket). Inside a larger word
 * (`mysecret:foo`) it is
 * literal text, not a reference — config values are user-authored, and a stray `secret:`
 * substring must never throw or silently substitute.
 */
const SECRET_REFERENCE = /(^|[\s,;:=/"'([{])(secret:([A-Za-z0-9][A-Za-z0-9._-]*))/g;
const SECRET_REFERENCE_TEST = /(^|[\s,;:=/"'([{])secret:/;

/** Whether a config value carries a `secret:` reference. */
export function hasSecretReference(value: string): boolean {
	return SECRET_REFERENCE_TEST.test(value);
}

/**
 * Replace every `secret:<name>` reference in `value` with the key saved for `serverName`.
 * Throws when a referenced key was never saved.
 */
export function resolveSecretReferences(agentDir: string, serverName: string, value: string): string {
	if (!hasSecretReference(value)) return value;
	const keys = readConnectorCredentials(agentDir).servers[serverName]?.keys ?? {};
	return value.replace(SECRET_REFERENCE, (_match, prefix: string, _ref: string, name: string) => {
		const secret = keys[name];
		if (secret === undefined) {
			throw new Error(
				`"${serverName}" needs the saved key "${name}", which isn't saved yet. Save it in Settings -> Connectors.`,
			);
		}
		return `${prefix}${secret}`;
	});
}
