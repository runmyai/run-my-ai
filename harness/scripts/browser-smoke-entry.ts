import { createAssistantMessageEventStream, type Model, validateToolArguments } from "@earendil-works/pi-ai";
import { complete, getApiProviders, streamSimple } from "@earendil-works/pi-ai/compat";
import { Agent, streamProxy } from "@earendil-works/pi-agent-core";
import { obj, str } from "@earendil-works/pi-schema";

// Keep this entry browser-safe. It is bundled by scripts/check-browser-smoke.mjs
// to catch accidental Node-only runtime imports in browser-facing package exports.
const model: Model<"openai-completions"> = {
	id: "local-model",
	name: "local-model",
	api: "openai-completions",
	provider: "local-openai",
	baseUrl: "http://127.0.0.1:11434/v1",
	reasoning: false,
	input: ["text"],
	cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
	contextWindow: 128000,
	maxTokens: 8192,
};
const schema = obj({ prompt: str() });
const args = validateToolArguments(
	{ name: "prompt", description: "", parameters: schema },
	{ type: "toolCall", id: "1", name: "prompt", arguments: { prompt: 1 } },
);
const stream = createAssistantMessageEventStream();

const agent = new Agent({ initialState: { model }, streamFn: streamSimple });
agent.steer({ role: "user", content: [{ type: "text", text: "queued" }], timestamp: 0 });

console.log(
	model.id,
	getApiProviders().length,
	typeof complete,
	schema.type,
	args.prompt,
	typeof stream.push,
	agent.hasQueuedMessages(),
	typeof streamProxy,
);
