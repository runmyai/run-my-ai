import {
	type ApiKeyAuth,
	type Credential,
	type CredentialStore,
	InMemoryCredentialStore,
	type Model,
	type Provider,
} from "@earendil-works/pi-ai";
import { ModelRegistry } from "../src/core/model-registry.ts";
import { ModelRuntime } from "../src/core/model-runtime.ts";
import { InMemoryCodingAgentModelsStore } from "../src/core/models-store.ts";
import { resolveConfigValue } from "../src/core/resolve-config-value.ts";

const runtimes = new WeakMap<ModelRegistry, ModelRuntime>();

/** Seed an in-memory credential store synchronously (test setups pass it straight into ModelRuntime.create). */
class ResolvingInMemoryCredentialStore extends InMemoryCredentialStore {
	override async read(providerId: string, options?: { signal?: AbortSignal }) {
		const credential = await super.read(providerId, options);
		if (credential?.type !== "api_key" || credential.key === undefined) return credential;
		return { ...credential, key: resolveConfigValue(credential.key, credential.env) };
	}
}

export function inMemoryCredentialStore(data: Record<string, Credential> = {}): InMemoryCredentialStore {
	const store = new ResolvingInMemoryCredentialStore();
	const map = (store as unknown as { credentials: Map<string, Credential> }).credentials;
	for (const [providerId, credential] of Object.entries(data)) map.set(providerId, credential);
	return store;
}

function wrap(runtime: ModelRuntime): ModelRegistry {
	const registry = new ModelRegistry(runtime);
	runtimes.set(registry, runtime);
	return registry;
}

/** Load optional models.json configuration without introducing file-backed catalog locks into unit tests. */
export async function createModelRegistry(credentials: CredentialStore, modelsPath?: string): Promise<ModelRegistry> {
	return wrap(
		await ModelRuntime.create({
			credentials,
			modelsPath,
			modelsStore: new InMemoryCodingAgentModelsStore(),
			allowModelNetwork: false,
		}),
	);
}

export async function createInMemoryModelRegistry(credentials: CredentialStore): Promise<ModelRegistry> {
	return wrap(await ModelRuntime.create({ credentials, modelsPath: null, allowModelNetwork: false }));
}

/** Test api-key auth: a stored/runtime key wins, otherwise the first set env var resolves. */
export function fixtureApiKeyAuth(name: string, envVars: readonly string[]): ApiKeyAuth {
	return {
		name,
		resolve: async ({ ctx, credential, signal }) => {
			signal.throwIfAborted();
			if (credential?.key) {
				return { auth: { apiKey: credential.key }, env: credential.env, source: "stored credential" };
			}
			for (const envVar of envVars) {
				const value = await ctx.env(envVar);
				signal.throwIfAborted();
				if (value) return { auth: { apiKey: value }, source: envVar };
			}
			return undefined;
		},
	};
}

function fixtureStream(): never {
	throw new Error("unused in tests");
}

function fixtureOAuth(name: string, isSubscription = false) {
	return {
		name,
		isSubscription,
		login: async () => {
			throw new Error("unused in tests");
		},
		refresh: async (credential: never) => credential,
		toAuth: async (credential: { access: string }) => ({ apiKey: credential.access }),
	};
}

function fixtureModel(provider: string, id: string, baseUrl: string): Model<"openai-completions"> {
	return {
		id,
		name: id,
		api: "openai-completions",
		provider,
		baseUrl,
		reasoning: false,
		input: ["text"],
		cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
		contextWindow: 128000,
		maxTokens: 8192,
	};
}

function fixtureProvider(
	id: string,
	name: string,
	baseUrl: string,
	envKey: string | undefined,
	withOAuth: boolean,
	subscription = false,
): Provider {
	const model = fixtureModel(
		id,
		id === "openai" ? "gpt-5.5" : id === "kimi-coding" ? "kimi-k2.6" : "claude-sonnet-4-6",
		baseUrl,
	);
	return {
		id,
		name,
		baseUrl,
		auth: {
			...(envKey ? { apiKey: fixtureApiKeyAuth(`${name} API key`, [envKey]) } : {}),
			...(withOAuth ? { oauth: fixtureOAuth(name, subscription) } : {}),
		},
		getModels: () => [model],
		stream: fixtureStream,
		streamSimple: fixtureStream,
	} satisfies Provider;
}

/** Registers a stand-in anthropic provider so auth tests can use stored credentials without built-in providers. */
export function registerAnthropicFixtureProvider(runtime: ModelRuntime): void {
	runtime.registerNativeProvider(
		fixtureProvider("anthropic", "Anthropic", "https://api.anthropic.com", "ANTHROPIC_API_KEY", true, true),
	);
}

/** Registers stand-in anthropic/openai/kimi-coding providers so auth tests can use stored credentials without built-in providers. */
export function registerAuthFixtureProviders(runtime: ModelRuntime): void {
	registerAnthropicFixtureProvider(runtime);
	runtime.registerNativeProvider(
		fixtureProvider("openai", "OpenAI", "https://api.openai.com/v1", "OPENAI_API_KEY", true, true),
	);
	runtime.registerNativeProvider(
		fixtureProvider("kimi-coding", "Kimi For Coding", "https://api.kimi.example/v1", undefined, true),
	);
}

export function getModelRuntime(modelRegistry: ModelRegistry): ModelRuntime {
	const runtime = runtimes.get(modelRegistry);
	if (!runtime) throw new Error("ModelRegistry was not created by the test helper");
	return runtime;
}
