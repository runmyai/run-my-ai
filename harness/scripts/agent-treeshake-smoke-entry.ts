import { Agent } from "@earendil-works/pi-agent-core";
import { createModels, createProvider, type Model } from "@earendil-works/pi-ai";
import { openAICompletionsApi } from "@earendil-works/pi-ai/api/openai-completions.lazy";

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

const models = createModels();
models.setProvider(
	createProvider({
		id: "local-openai",
		name: "Local OpenAI-style server",
		baseUrl: model.baseUrl,
		auth: {
			apiKey: {
				name: "Local server API key",
				resolve: async () => ({ auth: { apiKey: "local" }, source: "local" }),
			},
		},
		models: [model],
		api: { "openai-completions": openAICompletionsApi() },
	}),
);

export const agent = new Agent({
	initialState: { model },
	streamFn: models.streamSimple.bind(models),
});
