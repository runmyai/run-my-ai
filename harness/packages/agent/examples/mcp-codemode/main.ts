/**
 * An Agent with the tools of an MCP server plus a codemode tool that calls them from JavaScript.
 *
 *   OPENAI_BASE_URL=http://127.0.0.1:11434/v1 OPENAI_MODEL=<model-id> \
 *     node packages/agent/examples/mcp-codemode/main.ts \
 *     npx -y @modelcontextprotocol/server-filesystem .
 *
 * The model is served by a local OpenAI-style server at OPENAI_BASE_URL.
 * The arguments are the command that starts a stdio MCP server.
 */

import { Agent } from "@earendil-works/pi-agent-core";
import { createModels, createProvider, type Model } from "@earendil-works/pi-ai";
import { openAICompletionsApi } from "@earendil-works/pi-ai/api/openai-completions.lazy";
import { McpClient, StdioTransport } from "@earendil-works/pi-mcp";
import { createCodemodeTool, createMcpTools, createNestedToolRunner } from "./tools.ts";

const [command, ...args] = process.argv.slice(2);
if (!command) {
	console.error("Usage: main.ts <mcp server command> [args...]");
	process.exit(1);
}

const baseUrl = process.env.OPENAI_BASE_URL;
const modelId = process.env.OPENAI_MODEL;
if (!baseUrl || !modelId) {
	console.error("Set OPENAI_BASE_URL and OPENAI_MODEL for a local OpenAI-style server.");
	process.exit(1);
}

const model: Model<"openai-completions"> = {
	id: modelId,
	name: modelId,
	api: "openai-completions",
	provider: "local-openai",
	baseUrl,
	reasoning: false,
	input: ["text", "image"],
	cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
	contextWindow: 128000,
	maxTokens: 8192,
};

const models = createModels();
models.setProvider(
	createProvider({
		id: "local-openai",
		name: "Local OpenAI-style server",
		baseUrl,
		auth: {
			apiKey: {
				name: "Local server API key",
				resolve: async ({ ctx }) => ({
					auth: { apiKey: (await ctx.env("OPENAI_API_KEY")) ?? "local" },
					source: "OPENAI_API_KEY",
				}),
			},
		},
		models: [model],
		api: { "openai-completions": openAICompletionsApi() },
	}),
);

const client = new McpClient({ name: "pi-agent-example", version: "1.0.0" });
await client.connect(new StdioTransport({ command, args }));

try {
	const agent = new Agent({
		initialState: { systemPrompt: "You are a helpful assistant.", model },
		streamFn: models.streamSimple.bind(models),
	});
	const mcpTools = await createMcpTools(client, "mcp");
	// The model can call the MCP tools directly or batch them in one codemode script.
	agent.state.tools = [...mcpTools, createCodemodeTool(mcpTools, createNestedToolRunner(agent))];

	agent.subscribe((event) => {
		if (event.type === "message_update" && event.assistantMessageEvent.type === "text_delta") {
			process.stdout.write(event.assistantMessageEvent.delta);
		} else if (event.type === "tool_execution_start") {
			console.log(`\n[${event.toolName}]`);
		}
	});
	await agent.prompt("Use codemode to list what the MCP tools can do, then summarize it in two sentences.");
	console.log();
} finally {
	await client.close();
}
