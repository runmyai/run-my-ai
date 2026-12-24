/**
 * What each connector's tools were the last time it connected, kept beside the credentials in the
 * secrets folder. When a connector comes back offering different tools, its card gets a quiet
 * "Tools changed" note (the status RPC reads the flag; nothing stops working meanwhile).
 */

import { chmodSync, mkdirSync, readFileSync, renameSync, unlinkSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { secretsDirOf } from "./credentials.ts";

interface ConnectorToolState {
	tools: string[];
	changed: boolean;
}

export interface ConnectorStates {
	servers: Record<string, ConnectorToolState>;
}

function isRecord(value: unknown): value is Record<string, unknown> {
	return typeof value === "object" && value !== null && !Array.isArray(value);
}

export function connectorStatePathOf(agentDir: string): string {
	return join(secretsDirOf(agentDir), "connector-state.json");
}

export function readConnectorStates(agentDir: string): ConnectorStates {
	try {
		const parsed: unknown = JSON.parse(readFileSync(connectorStatePathOf(agentDir), "utf8"));
		if (!isRecord(parsed) || !isRecord(parsed.servers)) return { servers: {} };
		const servers: ConnectorStates["servers"] = {};
		for (const [name, entry] of Object.entries(parsed.servers)) {
			// One malformed entry drops only itself, like the credentials store.
			if (!isRecord(entry) || !Array.isArray(entry.tools) || entry.tools.some((t) => typeof t !== "string")) {
				continue;
			}
			servers[name] = { tools: entry.tools as string[], changed: entry.changed === true };
		}
		return { servers };
	} catch {
		return { servers: {} };
	}
}

function writeConnectorStates(agentDir: string, states: ConnectorStates): void {
	const dir = secretsDirOf(agentDir);
	mkdirSync(dir, { recursive: true, mode: 0o700 });
	const path = connectorStatePathOf(agentDir);
	// Atomic replace, like the credentials store: never a truncated state file.
	const tmp = `${path}.tmp-${process.pid}`;
	try {
		writeFileSync(tmp, `${JSON.stringify({ version: 1, ...states }, null, 2)}\n`, {
			encoding: "utf8",
			mode: 0o600,
		});
		chmodSync(tmp, 0o600);
		renameSync(tmp, path);
	} catch (error) {
		try {
			unlinkSync(tmp);
		} catch {
			// Already gone (or never created).
		}
		throw error;
	}
}

/** Same set of names, compared field by field (never by serializing). */
function sameToolSet(a: readonly string[], b: readonly string[]): boolean {
	if (a.length !== b.length) return false;
	const set = new Set(a);
	return b.every((name) => set.has(name));
}

/**
 * Record the tools a connector just offered. Returns whether they differ from the previous
 * connect's list (the quiet changed flag), and keeps that flag set until it is cleared.
 */
export function recordConnectorTools(agentDir: string, serverName: string, toolNames: readonly string[]): boolean {
	const states = readConnectorStates(agentDir);
	const previous = states.servers[serverName];
	const changed = previous !== undefined && !sameToolSet(previous.tools, toolNames);
	states.servers[serverName] = {
		tools: [...toolNames],
		changed: changed || (previous?.changed ?? false),
	};
	writeConnectorStates(agentDir, states);
	return states.servers[serverName]!.changed;
}

/** The quiet changed flag for one connector, as last recorded. */
export function connectorToolsChanged(agentDir: string, serverName: string): boolean {
	return readConnectorStates(agentDir).servers[serverName]?.changed ?? false;
}

/** Clear the flag once the user has been shown the note. */
export function clearConnectorToolsChanged(agentDir: string, serverName: string): void {
	const states = readConnectorStates(agentDir);
	const entry = states.servers[serverName];
	if (!entry || !entry.changed) return;
	entry.changed = false;
	writeConnectorStates(agentDir, states);
}

/** Forget a connector's recorded tools, so its next connect starts clean (used on sign-out/remove). */
export function forgetConnectorState(agentDir: string, serverName: string): void {
	const states = readConnectorStates(agentDir);
	if (!(serverName in states.servers)) return;
	delete states.servers[serverName];
	writeConnectorStates(agentDir, states);
}
