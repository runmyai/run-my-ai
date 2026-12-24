import {
	existsSync,
	mkdirSync,
	mkdtempSync,
	readdirSync,
	readFileSync,
	rmSync,
	statSync,
	writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { StdioTransport, StreamableHttpTransport } from "@earendil-works/pi-mcp";
import type { McpOAuthState } from "@earendil-works/pi-mcp/oauth";
import { afterEach, describe, expect, it, vi } from "vitest";
import type { McpServerEntry } from "../src/extensions/mcp/config.ts";
import {
	readConnectorCredentials,
	resolveSecretReferences,
	secretsDirOf,
	writeConnectorCredentials,
} from "../src/extensions/mcp/credentials.ts";
import { McpOAuthCredentialStore } from "../src/extensions/mcp/oauth.ts";
import { createDefaultTransport } from "../src/extensions/mcp/runtime.ts";

describe("connector credentials", () => {
	const dirs: string[] = [];
	const envKeys = ["PI_CODING_AGENT_DIR", "MCP_H18_LEAK", "MCP_H18_VAR"];
	const savedEnv = new Map(envKeys.map((key) => [key, process.env[key]]));

	afterEach(() => {
		for (const dir of dirs.splice(0)) rmSync(dir, { recursive: true, force: true });
		for (const key of envKeys) {
			const value = savedEnv.get(key);
			if (value === undefined) delete process.env[key];
			else process.env[key] = value;
		}
		vi.unstubAllEnvs();
	});

	/** An app-shaped layout: `<root>/harness/agent` with the secrets folder at `<root>/secrets`. */
	function layout() {
		const root = mkdtempSync(join(tmpdir(), "pi-mcp-secrets-"));
		dirs.push(root);
		const agentDir = join(root, "harness", "agent");
		mkdirSync(agentDir, { recursive: true });
		return { root, agentDir, secretsDir: join(root, "secrets") };
	}

	it("derives the secrets folder two levels above the agent dir", () => {
		expect(secretsDirOf("/data/harness/agent")).toBe(resolve("/data", "secrets"));
	});

	it("round-trips connector keys with owner-only file modes", () => {
		const { agentDir, secretsDir } = layout();
		writeConnectorCredentials(agentDir, { servers: { demo: { keys: { tok: "s3cr3t" } } } });
		expect(readConnectorCredentials(agentDir)).toEqual({ servers: { demo: { keys: { tok: "s3cr3t" } } } });
		const file = join(secretsDir, "credentials.json");
		if (process.platform !== "win32") expect(statSync(file).mode & 0o777).toBe(0o600);
		if (process.platform !== "win32") expect(statSync(secretsDir).mode & 0o777).toBe(0o700);
	});

	it("treats a missing or malformed store as empty", () => {
		const { agentDir, secretsDir } = layout();
		expect(readConnectorCredentials(agentDir)).toEqual({ servers: {} });
		mkdirSync(secretsDir, { recursive: true });
		writeFileSync(join(secretsDir, "credentials.json"), "{not json");
		expect(readConnectorCredentials(agentDir)).toEqual({ servers: {} });
		writeFileSync(join(secretsDir, "credentials.json"), JSON.stringify({ servers: { demo: { keys: { tok: 7 } } } }));
		expect(readConnectorCredentials(agentDir)).toEqual({ servers: {} });
	});

	it("one malformed entry does not drop every other connector's keys", () => {
		const { agentDir, secretsDir } = layout();
		mkdirSync(secretsDir, { recursive: true });
		writeFileSync(
			join(secretsDir, "credentials.json"),
			JSON.stringify({
				servers: {
					good: { keys: { tok: "kept" } },
					bad: { keys: { tok: 7 } },
					also_bad: "nope",
				},
			}),
		);
		expect(readConnectorCredentials(agentDir)).toEqual({ servers: { good: { keys: { tok: "kept" } } } });
	});

	it("writes atomically: no temp file is left behind", () => {
		const { agentDir, secretsDir } = layout();
		writeConnectorCredentials(agentDir, { servers: { demo: { keys: { tok: "v1" } } } });
		writeConnectorCredentials(agentDir, { servers: { demo: { keys: { tok: "v2" } } } });
		expect(readConnectorCredentials(agentDir).servers.demo?.keys.tok).toBe("v2");
		expect(readdirSync(secretsDir).filter((name) => name.includes(".tmp"))).toEqual([]);
	});

	it("only treats secret: at a word boundary as a reference", () => {
		const { agentDir } = layout();
		writeConnectorCredentials(agentDir, { servers: { demo: { keys: { tok: "s3cr3t" } } } });
		// Inside a larger word it is literal text, not a reference (and never throws).
		expect(resolveSecretReferences(agentDir, "demo", "mysecret:missing")).toBe("mysecret:missing");
		expect(resolveSecretReferences(agentDir, "demo", "prefix-secret:tok")).toBe("prefix-secret:tok");
		// After a boundary character it resolves.
		expect(resolveSecretReferences(agentDir, "demo", "TOKEN=secret:tok")).toBe("TOKEN=s3cr3t");
		expect(resolveSecretReferences(agentDir, "demo", "(secret:tok)")).toBe("(s3cr3t)");
		expect(resolveSecretReferences(agentDir, "demo", '"secret:tok"')).toBe('"s3cr3t"');
	});

	it("replaces secret: references anywhere in a value and refuses unknown keys", () => {
		const { agentDir } = layout();
		writeConnectorCredentials(agentDir, { servers: { demo: { keys: { tok: "s3cr3t" } } } });
		expect(resolveSecretReferences(agentDir, "demo", "Bearer secret:tok")).toBe("Bearer s3cr3t");
		expect(resolveSecretReferences(agentDir, "demo", "no refs")).toBe("no refs");
		expect(() => resolveSecretReferences(agentDir, "demo", "secret:missing")).toThrow(/saved key "missing"/);
		expect(() => resolveSecretReferences(agentDir, "other", "secret:tok")).toThrow(/saved key "tok"/);
	});

	it("resolves stdio env from the store and scrubs the inherited environment", () => {
		const { agentDir } = layout();
		writeConnectorCredentials(agentDir, { servers: { demo: { keys: { tok: "s3cr3t" } } } });
		process.env.MCP_H18_LEAK = "leak";
		process.env.MCP_H18_VAR = "from-env";
		const entry: McpServerEntry = {
			name: "demo",
			source: join(agentDir, "mcp.json"),
			config: {
				command: "node",
				// biome-ignore lint/suspicious/noTemplateCurlyInString: literal config value reference
				env: { TOKEN: "secret:tok", FROMVAR: "${MCP_H18_VAR}", PLAIN: "x" },
			},
		};
		const transport = createDefaultTransport(entry, agentDir, undefined, agentDir);
		if (!(transport instanceof StdioTransport)) throw new Error("expected a stdio transport");
		expect(transport.options.inheritEnv).toBe(false);
		expect(transport.options.env).toMatchObject({ TOKEN: "s3cr3t", FROMVAR: "from-env", PLAIN: "x" });
		expect(transport.options.env).not.toHaveProperty("MCP_H18_LEAK");
		expect(typeof transport.options.env?.PATH).toBe("string");
	});

	it("refuses a config whose secret was never saved", () => {
		const { agentDir } = layout();
		const entry: McpServerEntry = {
			name: "demo",
			source: join(agentDir, "mcp.json"),
			config: { command: "node", env: { TOKEN: "secret:tok" } },
		};
		expect(() => createDefaultTransport(entry, agentDir, undefined, agentDir)).toThrow(/saved key "tok"/);
	});

	it("resolves secret: references in HTTP headers", () => {
		const { agentDir } = layout();
		writeConnectorCredentials(agentDir, { servers: { demo: { keys: { tok: "s3cr3t" } } } });
		const entry: McpServerEntry = {
			name: "demo",
			source: join(agentDir, "mcp.json"),
			config: { url: "https://example.com/mcp", headers: { Authorization: "Bearer secret:tok" } },
		};
		const transport = createDefaultTransport(entry, agentDir, undefined, agentDir);
		if (!(transport instanceof StreamableHttpTransport)) throw new Error("expected an HTTP transport");
		expect(transport.options.headers).toEqual({ Authorization: "Bearer s3cr3t" });
	});

	it("keeps the OAuth token store in the secrets folder, never the agent dir", async () => {
		const { agentDir, secretsDir } = layout();
		vi.stubEnv("PI_CODING_AGENT_DIR", agentDir);
		const store = new McpOAuthCredentialStore();
		const state: McpOAuthState = {
			serverUrl: "https://example.com/mcp",
			tokens: { access_token: "a-token", token_type: "Bearer" },
		};
		await store.forServer("demo", "https://example.com/mcp").save(state);
		const file = join(secretsDir, "mcp-auth.json");
		expect(existsSync(file)).toBe(true);
		if (process.platform !== "win32") expect(statSync(file).mode & 0o777).toBe(0o600);
		expect(JSON.parse(readFileSync(file, "utf8")).demo).toBeUndefined(); // keyed by namespace|url below
		expect(existsSync(join(agentDir, "mcp-auth.json"))).toBe(false);
		const loaded = await store.forServer("demo", "https://example.com/mcp").load();
		expect(loaded?.tokens?.access_token).toBe("a-token");
	});
});
