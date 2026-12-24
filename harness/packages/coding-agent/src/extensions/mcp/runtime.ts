/**
 * The part of the MCP integration that talks to servers: connections, transports, and OAuth
 * sign-in. It pulls in the MCP client, so index.ts loads it through runtime.lazy.ts only when a
 * server is configured.
 */

import { homedir } from "node:os";
import { basename, join, resolve } from "node:path";
import { setTimeout as sleep } from "node:timers/promises";
import { pathToFileURL } from "node:url";
import {
	type AuthProvider,
	type CallToolResult,
	type GetPromptResult,
	JSON_RPC_ERROR_CODES,
	type ListResourcesResult,
	type ListResourceTemplatesResult,
	McpAuthRequiredError,
	McpClient,
	McpError,
	McpHttpError,
	McpInitializeRejectedError,
	type Prompt as McpPrompt,
	type McpProtocolMode,
	type McpRequestOptions,
	McpSessionExpiredError,
	McpTimeoutError,
	type Tool as McpTool,
	type McpTransport,
	PipeTransport,
	type ReadResourceResult,
	type Resource,
	type ResourceTemplate,
	STATELESS_PROTOCOL_VERSION,
	StdioTransport,
	StreamableHttpTransport,
} from "@earendil-works/pi-mcp";
import {
	type McpAuthProvider,
	McpOAuthAuthorizationRequiredError,
	type McpOAuthSettings,
	type OAuthChallenge,
} from "@earendil-works/pi-mcp/oauth";
import { getAgentDir, VERSION } from "../../config.ts";
import { resolveConfigValueOrThrow } from "../../core/resolve-config-value.ts";
import { sliceTail } from "../../core/tools/truncate.ts";
import { recordCommandGroup, unrecordCommandGroup } from "../../utils/command-groups.ts";
import type { McpServerEntry } from "./config.ts";
import { clearConnectorToolsChanged, connectorToolsChanged, recordConnectorTools } from "./connector-state.ts";
import { hasSecretReference, resolveSecretReferences } from "./credentials.ts";
import type { McpServerLog } from "./log.ts";
import { createMcpAuthProvider, type McpOAuthCredentialStore } from "./oauth.ts";
import type { McpResourceServer } from "./resources.ts";
import type { McpToolCaller } from "./tools.ts";

export { McpSignInCancelledError } from "@earendil-works/pi-mcp/oauth";
export { McpServerLog } from "./log.ts";
export { McpOAuthCredentialStore, signInMcpServer } from "./oauth.ts";

const DEFAULT_TIMEOUT_SECONDS = 60;
const STDERR_TAIL_CHARS = 2_000;
/** Delays between attempts to connect to an HTTP server that failed with a transient error. */
const CONNECT_RETRY_DELAYS_MS = [250, 1_000];
/**
 * Delays before reopening the tool change subscription of a server on MCP 2026-07-28 after it ended,
 * by the number of ends in a row. A subscription open longer than the last delay resets the count;
 * after the last delay, tool changes are not followed until the next connection.
 */
const LISTEN_RETRY_DELAYS_MS = [1_000, 5_000, 30_000];
/**
 * Bounds `server/discover` of a stdio server started again after it rejected `initialize`. It already
 * answered once; a legacy server that ignores the request must not hold up the error.
 */
const RESTART_CONNECT_TIMEOUT_MS = 10_000;

/**
 * `disconnected`: the connection dropped (for example the stdio server exited); the next call
 * reconnects.
 */
type ServerState = "connecting" | "connected" | "disconnected" | "needs-auth" | "failed" | "closed";

export type McpTransportFactory = (
	entry: McpServerEntry,
	cwd: string,
	authProvider: AuthProvider | undefined,
	agentDir: string,
) => McpTransport;

function errorMessage(error: unknown): string {
	return error instanceof Error ? error.message : String(error);
}

/** Network failures and overloaded or restarting servers, which are worth another attempt. */
function isTransientError(error: unknown): boolean {
	if (error instanceof McpHttpError) {
		return error.status === 408 || error.status === 429 || (error.status >= 500 && error.status !== 501);
	}
	return error instanceof TypeError;
}

function signInRequiredMessage(entry: McpServerEntry): string {
	return `MCP server "${entry.name}" requires sign-in. Run /mcp to sign in.`;
}

/** The model-facing line when a connector cannot be reached at all. */
function disconnectedLine(name: string, details: string): string {
	return `"${name}" is disconnected right now, so this didn't run. Tell the user it couldn't be reached, and carry on without it unless it's essential — then say so and stop. Details: ${details}`;
}

/** HTTP servers authenticate with OAuth unless the config supplies an `Authorization` header or `auth`. */
function usesOAuth(entry: McpServerEntry): boolean {
	const { config } = entry;
	if (!("url" in config)) return false;
	return !Object.keys(config.headers ?? {}).some((header) => header.toLowerCase() === "authorization");
}

/** `~` and `~/…` (also `~\…` on Windows) name the home directory, like in a shell. */
function expandHome(value: string): string {
	if (value === "~") return homedir();
	if (value.startsWith("~/") || (process.platform === "win32" && value.startsWith("~\\"))) {
		return join(homedir(), value.slice(2));
	}
	return value;
}

/**
 * The environment a stdio server starts with besides its configured values: only what programs
 * need to launch and behave (paths, temp folder, locale). The harness's own environment — its
 * agent dir, engine address, anything a chat put there — never leaks into a connector process.
 */
const BASE_ENV_KEYS = [
	"PATH",
	"PATHEXT",
	"HOME",
	"USERPROFILE",
	"APPDATA",
	"LOCALAPPDATA",
	"SystemRoot",
	"windir",
	"ComSpec",
	"TMPDIR",
	"TEMP",
	"TMP",
	"TZ",
	"LANG",
	"LC_ALL",
	"LC_CTYPE",
] as const;

function scrubbedBaseEnv(): Record<string, string> {
	const env: Record<string, string> = {};
	for (const key of BASE_ENV_KEYS) {
		const value = process.env[key];
		if (value !== undefined) env[key] = value;
	}
	return env;
}

/**
 * One configured value at connect time: a `secret:` reference resolves from the connector's saved
 * keys (and is then literal — never expanded again); anything else keeps the usual `$VAR`/`!cmd`
 * resolution.
 */
function resolveConnectorValue(agentDir: string, serverName: string, value: string, what: string): string {
	return hasSecretReference(value)
		? resolveSecretReferences(agentDir, serverName, value)
		: resolveConfigValueOrThrow(value, what);
}

/** A stdio server resolved for launch: its argv, scrubbed environment, and working folder. */
export interface StdioLaunch {
	entry: McpServerEntry;
	argv: string[];
	env: Record<string, string>;
	cwd: string;
}

/** Resolve a stdio server's launch (secrets and `$VAR`/`!cmd` references in its env values). */
export function resolveStdioLaunch(entry: McpServerEntry, cwd: string, agentDir: string): StdioLaunch {
	if ("url" in entry.config) throw new Error(`MCP server "${entry.name}" is not a stdio server`);
	const { config, name } = entry;
	const env: Record<string, string> = scrubbedBaseEnv();
	for (const [key, value] of Object.entries(config.env ?? {})) {
		env[key] = resolveConnectorValue(agentDir, name, value, `MCP server "${name}" env "${key}"`);
	}
	return {
		entry,
		argv: [expandHome(config.command), ...(config.args ?? []).map(expandHome)],
		env,
		cwd: resolve(cwd, expandHome(config.cwd ?? ".")),
	};
}

export function createDefaultTransport(
	entry: McpServerEntry,
	cwd: string,
	authProvider: AuthProvider | undefined,
	agentDir: string = getAgentDir(),
): McpTransport {
	const { config, name } = entry;
	if ("url" in config) {
		const headers: Record<string, string> = {};
		for (const [key, value] of Object.entries(config.headers ?? {})) {
			headers[key] = resolveConnectorValue(agentDir, name, value, `MCP server "${name}" header "${key}"`);
		}
		return new StreamableHttpTransport({
			url: config.url,
			headers,
			authProvider,
		});
	}
	const launch = resolveStdioLaunch(entry, cwd, agentDir);
	return new StdioTransport({
		command: launch.argv[0]!,
		args: launch.argv.slice(1),
		cwd: launch.cwd,
		env: launch.env,
		inheritEnv: false,
		stderr: "pipe",
	});
}

/** Servers that do not implement `resources/templates/list` have no templates. */
async function withoutTemplates<T>(list: () => Promise<T>, empty: T): Promise<T> {
	try {
		return await list();
	} catch (error) {
		if (error instanceof McpError && error.code === JSON_RPC_ERROR_CODES.methodNotFound) return empty;
		throw error;
	}
}

function listTemplates(client: McpClient, options: McpRequestOptions = {}): Promise<ResourceTemplate[]> {
	return withoutTemplates(() => client.listResourceTemplates(options), []);
}

/** One configured server. Reconnects lazily when a call finds the connection gone. */
export class McpServerConnection implements McpToolCaller, McpResourceServer {
	readonly entry: McpServerEntry;
	state: ServerState = "connecting";
	error: string | undefined;
	tools: McpTool[] = [];
	/** Prompts the server listed at connect, for the `/` list. Empty when it offers none. */
	prompts: McpPrompt[] = [];
	/** Whether the tools differ from the previous connect's (a quiet note on the connector's card). */
	toolsChanged = false;
	/**
	 * Whether the server offers resources, which the resource tools list and read on demand. They are
	 * not listed at connect: listing every resource can take long (a large drive, say).
	 */
	hasResources = false;
	/** Server instructions from `initialize`, describing its tools as a group. */
	instructions: string | undefined;
	/** Last OAuth challenge from the server; sign-in uses its resource metadata URL and scope. */
	challenge: OAuthChallenge | undefined;
	private client: McpClient | undefined;
	/** When this connection last served a call (or connected). The idle stop reads it. */
	private lastUsedAt = 0;
	private recordedStdioPid: number | undefined;
	private opening: Promise<McpClient> | undefined;
	/** Aborted by `close()`; cancels a connect in progress, including the wait between retries. */
	private readonly shutdown = new AbortController();
	/** Stderr of the last stdio server that failed to connect. */
	private stderrTail: string | undefined;
	private readonly cwd: string;
	private readonly agentDir: string;
	private readonly pipeTransport: ((launch: StdioLaunch) => McpTransport | undefined) | undefined;
	private readonly createTransport: McpTransportFactory;
	private readonly authProvider: McpAuthProvider | undefined;
	private readonly onTools: (connection: McpServerConnection) => void;
	private readonly onChange: ((connection: McpServerConnection) => void) | undefined;
	private readonly log: McpServerLog | undefined;

	constructor(options: {
		entry: McpServerEntry;
		cwd: string;
		createTransport: McpTransportFactory;
		credentials: McpOAuthCredentialStore;
		onTools: (connection: McpServerConnection) => void;
		/** Called when `state`, `error`, or `tools` change. */
		onChange?: (connection: McpServerConnection) => void;
		/** Receives the server's log messages (`notifications/message`). */
		log?: McpServerLog;
		/** Agent dir the connector's saved keys live beside. Defaults to the process agent dir. */
		agentDir?: string;
		/**
		 * Offered a pipe transport for stdio servers (a terminal-helper job, stopped with the app). Returning
		 * undefined keeps the direct spawn; the launch is already resolved (argv/env/cwd).
		 */
		pipeTransport?: (launch: StdioLaunch) => McpTransport | undefined;
	}) {
		this.entry = options.entry;
		this.cwd = options.cwd;
		this.agentDir = options.agentDir ?? getAgentDir();
		this.pipeTransport = options.pipeTransport;
		this.createTransport = options.createTransport;
		this.onTools = options.onTools;
		this.onChange = options.onChange;
		this.log = options.log;
		const url = this.oauthUrl;
		this.authProvider = url
			? createMcpAuthProvider({
					serverUrl: url,
					store: options.credentials.forServer(this.entry.name, url),
					settings: () => this.oauthSettings(),
					onChallenge: (challenge) => {
						this.challenge = challenge;
					},
				})
			: undefined;
	}

	get name(): string {
		return this.entry.name;
	}

	private get closed(): boolean {
		return this.shutdown.signal.aborted;
	}

	get timeoutMs(): number {
		return (this.entry.config.timeout ?? DEFAULT_TIMEOUT_SECONDS) * 1000;
	}

	/** Server URL when the server authenticates with OAuth. */
	get oauthUrl(): string | undefined {
		return usesOAuth(this.entry) && "url" in this.entry.config ? this.entry.config.url : undefined;
	}

	oauthSettings(): McpOAuthSettings {
		const oauth = "url" in this.entry.config ? this.entry.config.oauth : undefined;
		if (!oauth) return {};
		return {
			clientId: oauth.clientId,
			clientSecret:
				oauth.clientSecret === undefined
					? undefined
					: resolveConnectorValue(
							this.agentDir,
							this.entry.name,
							oauth.clientSecret,
							`MCP server "${this.entry.name}" oauth.clientSecret`,
						),
			callbackPort: oauth.callbackPort,
			callbackUrl: oauth.callbackUrl,
			scope: oauth.scope,
			clientName: oauth.clientName,
			clientRegistration: oauth.clientRegistration,
			authServerMetadataUrl: oauth.authServerMetadataUrl ? new URL(oauth.authServerMetadataUrl) : undefined,
		};
	}

	getClient(): Promise<McpClient> {
		if (this.closed) return Promise.reject(new Error(`MCP server "${this.entry.name}" is shut down`));
		if (this.client?.connectionState === "connected") return Promise.resolve(this.client);
		this.opening ??= this.open().finally(() => {
			this.opening = undefined;
		});
		return this.opening;
	}

	callTool(name: string, args: Record<string, unknown>, options: McpRequestOptions): Promise<CallToolResult> {
		return this.withClient((client) => client.callTool(name, args, options));
	}

	getPrompt(name: string, args: Record<string, string>, options: McpRequestOptions): Promise<GetPromptResult> {
		return this.withClient((client) => client.getPrompt(name, args, options), true);
	}

	readResource(uri: string, options: McpRequestOptions): Promise<ReadResourceResult> {
		return this.withClient((client) => client.readResource(uri, options), true);
	}

	resourcesPage(cursor: string | undefined, options: McpRequestOptions): Promise<ListResourcesResult> {
		return this.withClient((client) => client.listResourcesPage(cursor, options), true);
	}

	resourceTemplatesPage(cursor: string | undefined, options: McpRequestOptions): Promise<ListResourceTemplatesResult> {
		return this.withClient(
			(client) =>
				withoutTemplates(() => client.listResourceTemplatesPage(cursor, options), { resourceTemplates: [] }),
			true,
		);
	}

	allResources(options: McpRequestOptions): Promise<Resource[]> {
		return this.withClient((client) => client.listResources(options), true);
	}

	allResourceTemplates(options: McpRequestOptions): Promise<ResourceTemplate[]> {
		return this.withClient((client) => listTemplates(client, options), true);
	}

	/**
	 * Run a request, reconnecting when needed. `readOnly` requests are retried once after a transient
	 * HTTP error; tool calls are not, since they may have run.
	 */
	private async withClient<T>(run: (client: McpClient) => Promise<T>, readOnly = false): Promise<T> {
		this.lastUsedAt = Date.now();
		for (let attempt = 1; ; attempt++) {
			const client = await this.getClient();
			try {
				return await run(client);
			} catch (error) {
				if (readOnly && attempt === 1 && error instanceof McpHttpError && isTransientError(error)) {
					await new Promise((resolve) => setTimeout(resolve, CONNECT_RETRY_DELAYS_MS[0]));
					continue;
				}
				if (error instanceof McpSessionExpiredError && attempt === 1) {
					// The server no longer knows the session (restart, deploy), so it did not run the request.
					// Retry once on a new session. The old client is detached but not closed: closing would
					// fail its other in-flight calls, which instead get the same 404 and retry the same way.
					if (this.client === client) this.client = undefined;
					continue;
				}
				if (!this.needsSignIn(error)) throw error;
				await this.dropClient(client);
				this.markNeedsAuth();
				throw new Error(signInRequiredMessage(this.entry));
			}
		}
	}

	/** Connect again with fresh credentials, for example after signing in. */
	async reconnect(): Promise<void> {
		await this.opening?.catch(() => undefined);
		if (this.client) await this.dropClient(this.client);
		await this.getClient();
	}

	/**
	 * Stop an idle connection without shutting the server down: the process/session ends and the
	 * tools and prompts are withdrawn, but the next call reconnects (and re-lists) on its own.
	 * Returns whether it stopped anything.
	 */
	async suspendIfIdle(limitMs: number, now: number = Date.now()): Promise<boolean> {
		if (this.closed || !this.client || now - this.lastUsedAt <= limitMs) return false;
		const client = this.client;
		this.client = undefined;
		this.tools = [];
		this.prompts = [];
		this.hasResources = false;
		this.instructions = undefined;
		this.state = "disconnected";
		this.error = undefined;
		this.onTools(this);
		this.changed();
		await client.close().catch(() => undefined);
		return true;
	}

	/** The user saw the "tools changed" note; clear its flag. */
	acknowledgeToolsChanged(): void {
		clearConnectorToolsChanged(this.agentDir, this.entry.name);
		this.toolsChanged = false;
	}

	/** Disconnect after the stored credentials were removed. */
	async signOut(): Promise<void> {
		await this.opening?.catch(() => undefined);
		if (this.client) await this.dropClient(this.client);
		if (!this.closed) this.markNeedsAuth();
	}

	/** OAuth servers that still reject the request after a refresh need the user to sign in again. */
	private needsSignIn(error: unknown): boolean {
		return (
			error instanceof McpOAuthAuthorizationRequiredError ||
			(this.authProvider !== undefined && error instanceof McpAuthRequiredError)
		);
	}

	private markNeedsAuth(): void {
		this.state = "needs-auth";
		this.error = undefined;
		this.changed();
	}

	private changed(): void {
		this.onChange?.(this);
	}

	private async dropClient(client: McpClient): Promise<void> {
		if (this.client === client) this.client = undefined;
		await client.close().catch(() => undefined);
	}

	private async open(): Promise<McpClient> {
		this.state = "connecting";
		this.changed();
		const retries = "url" in this.entry.config ? CONNECT_RETRY_DELAYS_MS : [];
		const configured = this.entry.config.protocol;
		let protocol: McpProtocolMode = configured ?? "auto";
		/** Set once a stdio server was started again with the stateless revision; reported if that fails too. */
		let rejected: McpInitializeRejectedError | undefined;
		for (let attempt = 0; ; ) {
			this.stderrTail = undefined;
			try {
				return await this.connectOnce(protocol, rejected ? RESTART_CONNECT_TIMEOUT_MS : undefined);
			} catch (error) {
				// A stdio server that only speaks the stateless revision may exit after rejecting `initialize`
				// (rmcp servers do), or refuse it on that process; start it once more with that revision.
				// Not after a timeout: that server ignores requests it does not know.
				const restart =
					configured === undefined &&
					!rejected &&
					!("url" in this.entry.config) &&
					error instanceof McpInitializeRejectedError &&
					!(error.discoverError instanceof McpTimeoutError);
				if (restart && !this.closed) {
					rejected = error;
					protocol = STATELESS_PROTOCOL_VERSION;
					continue;
				}
				const reported = rejected ?? error;
				const delay = retries[attempt++];
				if (this.closed || delay === undefined || !isTransientError(error)) {
					throw this.connectFailed(reported);
				}
				await sleep(delay, undefined, { signal: this.shutdown.signal }).catch(() => undefined);
				if (this.closed) throw this.connectFailed(reported);
			}
		}
	}

	private async connectOnce(protocol: McpProtocolMode, connectTimeoutMs?: number): Promise<McpClient> {
		const log = this.log;
		const client = new McpClient({
			name: "pi",
			version: VERSION,
			protocol,
			requestTimeoutMs: this.timeoutMs,
			...(connectTimeoutMs === undefined ? {} : { connectTimeoutMs: Math.min(connectTimeoutMs, this.timeoutMs) }),
			roots: [{ uri: pathToFileURL(this.cwd).href, name: basename(this.cwd) }],
			// Servers on the stateless revision send log messages only for requests that ask for them.
			...(log ? { logLevel: "info" as const } : {}),
		});
		if (log) client.onNotification("notifications/message", (params) => log.write(this.entry.name, params));
		// Closing the client fails its pending initialize or discovery requests and closes the transport.
		// Memoized: a second `client.close()` returns before the first finished closing the transport.
		let closing: Promise<void> | undefined;
		const closeClient = () => {
			closing ??= client.close().catch(() => undefined);
			return closing;
		};
		this.shutdown.signal.addEventListener("abort", closeClient, { once: true });
		let transport: McpTransport | undefined;
		try {
			const piped = !("url" in this.entry.config)
				? this.pipeTransport?.(resolveStdioLaunch(this.entry, this.cwd, this.agentDir))
				: undefined;
			transport = piped ?? this.createTransport(this.entry, this.cwd, this.authProvider, this.agentDir);
			await client.connect(transport);
			if (transport instanceof StdioTransport && transport.pid !== undefined) {
				this.recordedStdioPid = transport.pid;
				recordCommandGroup(transport.pid);
			}
			client.onNotification("notifications/tools/list_changed", () => {
				void this.refreshTools(client);
			});
			client.onNotification("notifications/prompts/list_changed", () => {
				void this.refreshPrompts(client);
			});
			const stdio =
				transport instanceof StdioTransport || transport instanceof PipeTransport ? transport : undefined;
			client.onClose(() => this.handleClientClose(client, stdio));
			// Servers without the tools capability (prompts or resources only) do not answer tools/list.
			const tools = client.serverCapabilities?.tools ? await client.listTools() : [];
			// Prompts are extras for the `/` list; a server that advertises them but does not answer
			// prompts/list (or answers method-not-found) simply has none to offer.
			const prompts = client.serverCapabilities?.prompts
				? await withoutTemplates(() => client.listPrompts(), [])
				: [];
			if (this.closed) throw new Error("shut down while connecting");
			if (client.connectionState !== "connected") throw new Error("connection closed during setup");
			this.client = client;
			this.tools = tools;
			this.prompts = prompts;
			this.lastUsedAt = Date.now();
			this.toolsChanged = client.serverCapabilities?.tools
				? recordConnectorTools(
						this.agentDir,
						this.entry.name,
						tools.map((tool) => tool.name),
					)
				: connectorToolsChanged(this.agentDir, this.entry.name);
			this.hasResources = client.serverCapabilities?.resources !== undefined;
			this.instructions = client.instructions?.trim() || undefined;
			this.state = "connected";
			this.error = undefined;
			this.onTools(this);
			this.changed();
			if (client.protocolVersion === STATELESS_PROTOCOL_VERSION && client.serverCapabilities?.tools?.listChanged) {
				void this.watchToolChanges(client);
			}
			return client;
		} catch (error) {
			await closeClient();
			this.unrecordStdioPid();
			if (transport instanceof StdioTransport || transport instanceof PipeTransport) {
				this.stderrTail = sliceTail(transport.stderr.trim(), STDERR_TAIL_CHARS) || undefined;
			}
			throw error;
		} finally {
			this.shutdown.signal.removeEventListener("abort", closeClient);
		}
	}

	private connectFailed(error: unknown): Error {
		if (this.needsSignIn(error) && !this.closed) {
			this.markNeedsAuth();
			return new Error(signInRequiredMessage(this.entry));
		}
		this.state = this.closed ? "closed" : "failed";
		this.error = this.stderrTail ? `${errorMessage(error)}\n${this.stderrTail}` : errorMessage(error);
		this.changed();
		const details = `MCP server "${this.entry.name}" failed to connect: ${this.error}`;
		return new Error(disconnectedLine(this.entry.name, details));
	}

	/** The transport dropped. The next call reconnects; until then the status shows why. */
	private unrecordStdioPid(): void {
		if (this.recordedStdioPid !== undefined) {
			unrecordCommandGroup(this.recordedStdioPid);
			this.recordedStdioPid = undefined;
		}
	}

	private handleClientClose(client: McpClient, stdio: { stderr: string } | undefined): void {
		this.unrecordStdioPid();
		if (this.client !== client || this.closed) return;
		this.client = undefined;
		this.state = "disconnected";
		const stderr = stdio ? sliceTail(stdio.stderr.trim(), STDERR_TAIL_CHARS) : undefined;
		this.error = stderr ? `Connection closed\n${stderr}` : "Connection closed";
		this.changed();
	}

	/**
	 * Servers on MCP 2026-07-28 send tool list changes only on a `subscriptions/listen` stream. Keep one
	 * open while `client` is the connection, reopen it when it ends, and refresh the tools after
	 * reopening: changes in between were missed.
	 */
	private async watchToolChanges(client: McpClient): Promise<void> {
		const current = () => this.client === client && !this.closed && client.connectionState === "connected";
		const lastDelay = LISTEN_RETRY_DELAYS_MS[LISTEN_RETRY_DELAYS_MS.length - 1] ?? 0;
		let ends = 0;
		for (let opened = 0; current(); opened++) {
			const openedAt = Date.now();
			try {
				const subscription = await client.listen({ toolsListChanged: true }, { signal: this.shutdown.signal });
				if (!subscription.notifications.toolsListChanged) {
					subscription.close();
					return;
				}
				if (opened > 0) void this.refreshTools(client);
				await subscription.closed;
			} catch {
				// A failed subscription is reopened below, like one that ended.
			}
			ends = Date.now() - openedAt > lastDelay ? 1 : ends + 1;
			const delay = LISTEN_RETRY_DELAYS_MS[ends - 1];
			if (delay === undefined || !current()) return;
			await sleep(delay, undefined, { signal: this.shutdown.signal }).catch(() => undefined);
		}
	}

	private async refreshPrompts(client: McpClient): Promise<void> {
		try {
			const prompts = await withoutTemplates(() => client.listPrompts(), []);
			if (this.client !== client || this.closed) return;
			this.prompts = prompts;
			this.onTools(this);
		} catch (error) {
			this.error = `Failed to refresh prompts: ${errorMessage(error)}`;
		}
		this.changed();
	}

	private async refreshTools(client: McpClient): Promise<void> {
		try {
			const tools = await client.listTools();
			if (this.client !== client || this.closed) return;
			this.tools = tools;
			this.toolsChanged = recordConnectorTools(
				this.agentDir,
				this.entry.name,
				tools.map((tool) => tool.name),
			);
			this.onTools(this);
		} catch (error) {
			this.error = `Failed to refresh tools: ${errorMessage(error)}`;
		}
		this.changed();
	}

	/** Resolves once no transport of this server is open, including one that was still connecting. */
	async close(): Promise<void> {
		this.unrecordStdioPid();
		this.shutdown.abort();
		this.state = "closed";
		this.changed();
		const client = this.client;
		this.client = undefined;
		await Promise.all([client?.close().catch(() => undefined), this.opening?.catch(() => undefined)]);
		// A refresh the server already answered may have rotated the refresh token; exiting before the
		// new tokens are saved would lose the grant.
		await this.authProvider?.settled();
	}
}
