import {
	type Annotations,
	arr,
	bool,
	nul,
	num,
	opt,
	type Properties,
	type Static,
	str,
	union,
} from "@earendil-works/pi-schema";
import { openObject, stringLiteral, stringRecord } from "./schema-builders.ts";

function sessionAffinityFormat(options?: Annotations<"openai" | "openai-nosession" | "openrouter">) {
	return union([stringLiteral("openai"), stringLiteral("openai-nosession"), stringLiteral("openrouter")], options);
}

export const SessionAffinityFormatSchema = sessionAffinityFormat({
	description: "Session-affinity header format used to route related requests consistently.",
});

function thinkingTokenBudgetField(
	options?: Annotations<"thinking_token_budget" | "thinking_budget" | "thinking_budget_tokens">,
) {
	return union(
		[
			stringLiteral("thinking_token_budget"),
			stringLiteral("thinking_budget"),
			stringLiteral("thinking_budget_tokens"),
		],
		options,
	);
}

export const ThinkingTokenBudgetFieldSchema = thinkingTokenBudgetField({
	description:
		'Top-level request field name used by OpenAI-compatible endpoints to cap reasoning tokens. "thinking_token_budget" is used by vLLM, "thinking_budget" by Qwen, DashScope, or SGLang, and "thinking_budget_tokens" by llama.cpp.',
});

export const ChatTemplateKwargValueSchema = union([
	str(),
	num(),
	bool(),
	nul(),
	openObject({
		$var: union([
			stringLiteral("thinking.enabled"),
			stringLiteral("thinking.effort"),
			stringLiteral("thinking.budget"),
		]),
		omitWhenOff: opt(bool()),
	}),
]);

function percentileCutoffs(metric: string) {
	return openObject({
		p50: opt(num({ description: `${metric} at the 50th percentile.` })),
		p75: opt(num({ description: `${metric} at the 75th percentile.` })),
		p90: opt(num({ description: `${metric} at the 90th percentile.` })),
		p99: opt(num({ description: `${metric} at the 99th percentile.` })),
	});
}

export const OpenRouterRoutingSchema = openObject(
	{
		allow_fallbacks: opt(
			bool({ description: "Whether to allow backup providers to serve requests.", default: true }),
		),
		require_parameters: opt(
			bool({
				description: "Whether to filter providers to only those that support all parameters in the request.",
				default: false,
			}),
		),
		data_collection: opt(
			union([stringLiteral("deny"), stringLiteral("allow")], {
				description:
					'Data collection setting. "allow": allow providers that may store or train on data. "deny": only use providers that do not collect user data.',
				default: "allow",
			}),
		),
		zdr: opt(bool({ description: "Whether to restrict routing to only ZDR (Zero Data Retention) endpoints." })),
		enforce_distillable_text: opt(
			bool({ description: "Whether to restrict routing to only models that allow text distillation." }),
		),
		order: opt(
			arr(str(), {
				description:
					"An ordered list of provider names or slugs to try in sequence, falling back to the next if unavailable.",
			}),
		),
		only: opt(
			arr(str(), {
				description: "List of provider names or slugs to exclusively allow for this request.",
			}),
		),
		ignore: opt(arr(str(), { description: "List of provider names or slugs to skip for this request." })),
		quantizations: opt(
			arr(str(), {
				description:
					'A list of quantization levels to filter providers by, for example ["fp16", "bf16", "fp8", "fp6", "int8", "int4", "fp4", "fp32"].',
			}),
		),
		sort: opt(
			union(
				[
					str(),
					openObject({
						by: opt(str({ description: 'The sorting metric, such as "price", "throughput", or "latency".' })),
						partition: opt(
							union([str(), nul()], {
								description: 'Partitioning strategy: "model" or "none".',
								default: "model",
							}),
						),
					}),
				],
				{
					description:
						'Sorting strategy. Can be a string such as "price", "throughput", or "latency", or an object.',
				},
			),
		),
		max_price: opt(
			openObject(
				{
					prompt: opt(union([num(), str()], { description: "Price per million prompt tokens." })),
					completion: opt(union([num(), str()], { description: "Price per million completion tokens." })),
					image: opt(union([num(), str()], { description: "Price per image." })),
					audio: opt(union([num(), str()], { description: "Price per audio unit." })),
					request: opt(union([num(), str()], { description: "Price per request." })),
				},
				{ description: "Maximum price per million tokens in USD." },
			),
		),
		preferred_min_throughput: opt(
			union([num(), percentileCutoffs("Minimum tokens per second")], {
				description: "Preferred minimum throughput in tokens per second. A number applies to p50.",
			}),
		),
		preferred_max_latency: opt(
			union([num(), percentileCutoffs("Maximum latency in seconds")], {
				description: "Preferred maximum latency in seconds. A number applies to p50.",
			}),
		),
	},
	{
		description:
			"OpenRouter provider routing preferences. Controls which upstream providers OpenRouter routes requests to. Sent as the provider field in the OpenRouter API request body. See https://openrouter.ai/docs/guides/routing/provider-selection.",
	},
);

function optionalCompatBoolean(options?: Annotations<boolean>) {
	return opt(bool(options));
}

function optionalSessionAffinityFormat(options?: Annotations<"openai" | "openai-nosession" | "openrouter">) {
	return opt(sessionAffinityFormat(options));
}

function optionalPromptCacheKeyMode(options?: Annotations<"auto" | "enabled" | "disabled">) {
	return opt(union([stringLiteral("auto"), stringLiteral("enabled"), stringLiteral("disabled")], options));
}

const OpenAICompletionsCompatProperties = {
	supportsStore: opt(
		bool({
			description: "Whether the provider supports the store field. Default: auto-detected from URL.",
		}),
	),
	supportsDeveloperRole: optionalCompatBoolean({
		description:
			"Whether to send system messages of reasoning models (the system prompt and mid-conversation system messages) with the developer role instead of system. Default: true only for api.openai.com.",
	}),
	supportsReasoningEffort: opt(
		bool({
			description: "Whether the provider supports reasoning_effort. Default: auto-detected from URL.",
		}),
	),
	supportsUsageInStreaming: opt(
		bool({
			description:
				"Whether the provider supports stream_options.include_usage for token usage in streaming responses.",
			default: true,
		}),
	),
	supportsFinishReason: opt(
		bool({
			description:
				"Whether streamed responses include finish_reason. When false, pi infers stop or toolUse when the stream ends.",
			default: true,
		}),
	),
	maxTokensField: opt(
		union([stringLiteral("max_completion_tokens"), stringLiteral("max_tokens")], {
			description: "Which field to use for max tokens. Default: auto-detected from URL.",
		}),
	),
	requiresToolResultName: opt(
		bool({ description: "Whether tool results require the name field. Default: auto-detected from URL." }),
	),
	requiresAssistantAfterToolResult: opt(
		bool({
			description:
				"Whether a user message after tool results requires an assistant message in between. Default: auto-detected from URL.",
		}),
	),
	requiresNonNullAssistantContent: opt(
		bool({
			description:
				'Whether replayed assistant messages with no text (e.g. tool-call-only messages) must send "" instead of null content. Default: false.',
		}),
	),
	requiresToolsWithToolHistory: opt(
		bool({
			description:
				'Whether requests without tools must send "tools": [] when the conversation contains tool calls or tool results. Needed by some proxies in front of Anthropic, such as older LiteLLM versions. Default: false, the field is omitted.',
		}),
	),
	requiresThinkingAsText: opt(
		bool({
			description:
				"Whether thinking blocks must be converted to text blocks with <thinking> delimiters. Default: auto-detected from URL.",
		}),
	),
	requiresReasoningContentOnAssistantMessages: opt(
		bool({
			description:
				"Whether all replayed assistant messages must include an empty reasoning_content field when reasoning is enabled. Default: auto-detected from URL.",
		}),
	),
	thinkingFormat: opt(
		union(
			[
				stringLiteral("openai"),
				stringLiteral("openrouter"),
				stringLiteral("deepseek"),
				// Deprecated alias: keep existing models.json files valid now that Ant Ling uses the DeepSeek toggle.
				stringLiteral("ant-ling"),
				stringLiteral("together"),
				stringLiteral("baseten"),
				stringLiteral("zai"),
				stringLiteral("qwen"),
				stringLiteral("chat-template"),
				stringLiteral("qwen-chat-template"),
				stringLiteral("string-thinking"),
			],
			{
				description:
					'Format for reasoning or thinking parameters. When omitted, Pi auto-detects the format from the provider URL. "openai" uses reasoning_effort, "openrouter" uses reasoning.effort, "deepseek" (deprecated alias: "ant-ling") uses thinking.type plus reasoning_effort when supported, "together" uses reasoning.enabled plus reasoning_effort when supported, "baseten" uses configurable chat_template_args plus reasoning_effort when supported, "zai" uses thinking.type, "qwen" uses top-level enable_thinking, "qwen-chat-template" uses chat_template_kwargs.enable_thinking and preserve_thinking, "chat-template" uses configurable chat_template_kwargs, and "string-thinking" uses top-level thinking.',
			},
		),
	),
	chatTemplateKwargs: opt(
		stringRecord(ChatTemplateKwargValueSchema, {
			description:
				'Kwargs sent as chat_template_kwargs when thinkingFormat is "chat-template". Use $var with "thinking.enabled", "thinking.effort", or "thinking.budget" for pi-controlled values.',
		}),
	),
	chatTemplateArgs: opt(
		stringRecord(ChatTemplateKwargValueSchema, {
			description:
				'Arguments sent as chat_template_args when thinkingFormat is "baseten". Use $var with "thinking.enabled", "thinking.effort", or "thinking.budget" for pi-controlled values.',
		}),
	),
	openRouterRouting: opt(OpenRouterRoutingSchema),
	zaiToolStream: opt(
		bool({
			description: "Whether z.ai supports top-level tool_stream for streaming tool call deltas.",
			default: false,
		}),
	),
	thinkingTokenBudgetField: opt(
		thinkingTokenBudgetField({
			description:
				'Top-level request field used to cap reasoning tokens from thinkingBudgets. Reasoning and the answer share max_tokens on these endpoints. "thinking_token_budget" is vLLM, "thinking_budget" is Qwen, DashScope, or SGLang, and "thinking_budget_tokens" is llama.cpp. Off by default and not set on the generated catalog.',
		}),
	),
	supportsThinkingTokenBudget: opt(
		bool({
			description:
				'Alias for thinkingTokenBudgetField: "thinking_token_budget" (vLLM). Prefer thinkingTokenBudgetField.',
			default: false,
		}),
	),
	supportsOpenAIGrammarTools: optionalCompatBoolean({
		description:
			"Whether the provider supports OpenAI custom tools with Lark or regex grammar formats. When false, grammar-constrained tools fall back to normal function tools. The generated catalog enables this for capable models.",
		default: false,
	}),
	supportsMidConvoSystemMessages: optionalCompatBoolean({
		description:
			"Whether the exact model accepts system or developer messages after the conversation has started. When false, later system messages are folded into the leading system message. The generated catalog enables this for verified models.",
		default: false,
	}),
	supportsMidConvoToolAdditions: opt(
		bool({
			description:
				"Whether system messages can introduce additional tools mid-conversation. Requires supportsMidConvoSystemMessages. The generated catalog enables this for capable models.",
			default: false,
		}),
	),
	supportsStrictMode: optionalCompatBoolean({
		description:
			"Whether the provider supports the strict field in tool definitions. Generated capable models enable it explicitly.",
		default: false,
	}),
	cacheControlFormat: opt(
		stringLiteral("anthropic", {
			description:
				"Cache control convention for prompt caching. Anthropic applies cache_control markers to the system prompt, last tool definition, and last user, assistant, or tool-result text content.",
		}),
	),
	sendSessionAffinityHeaders: optionalCompatBoolean({
		description:
			"Whether to send session-affinity data from options.sessionId. Default: true for OpenRouter endpoints, false otherwise.",
	}),
	sessionAffinityFormat: optionalSessionAffinityFormat({
		description:
			"Session-affinity header format. openai sends session_id, x-client-request-id, and x-session-affinity; openai-nosession sends x-client-request-id and x-session-affinity; openrouter sends x-session-id. Does not affect prompt_cache_key. Default: auto-detected.",
	}),
	promptCacheKeyMode: optionalPromptCacheKeyMode({
		description:
			"Controls the prompt_cache_key request field. auto sends it to api.openai.com, or with long cache retention when supportsLongCacheRetention is true; enabled sends it whenever caching is active, for compatible proxies; disabled never sends it. Default: auto.",
	}),
	supportsLongCacheRetention: optionalCompatBoolean({
		description:
			'Whether the provider supports long prompt cache retention (prompt_cache_retention: "24h" or Anthropic-style cache_control.ttl: "1h", depending on format). Default: auto-detected from provider and URL.',
	}),
	vllmPriority: opt(
		num({
			description:
				"vLLM scheduler priority sent as the top-level priority request field. Lower values are handled earlier and the server default is 0. Only meaningful with --scheduling-policy priority. Off by default and not set on the generated catalog.",
		}),
	),
};

export const OpenAICompletionsCompatSchema = openObject(OpenAICompletionsCompatProperties, {
	description:
		"Compatibility settings for OpenAI-compatible completions APIs. Use this to override URL-based auto-detection for custom providers.",
	additionalProperties: true,
});

const SystemOneCompatProperties = {
	imageInput: opt(
		union([stringLiteral("assets"), stringLiteral("images"), stringLiteral("state-image-urls")], {
			description:
				'How the service takes classifier images. "assets" sends TypeSafe\'s assets map (PNG and JPEG) and references the images from the state, as TypeSafe and Jev on Workers AI expect. "images" sends Clef\'s images list of data URLs (PNG, JPEG, and WebP, at most four), as Clef on Workers AI expects. "state-image-urls" places image_url parts before the state, as OpenRouter expects; OpenRouter drops assets without an error. Auto-detected from the provider, baseUrl, and model ID. Classifier models read it from the provider-level compat; models and modelOverrides entries apply to chat models only.',
		}),
	),
	sendImageOptInHeader: optionalCompatBoolean({
		description:
			"Whether requests with images send the TypeSafe-Danger-Zone-Images: true header, which TypeSafe's own API requires for its experimental image input. Defaults to true for the typesafe-system-one API unless the model is detected as OpenRouter.",
	}),
};

export const SystemOneCompatSchema = openObject(SystemOneCompatProperties, {
	description: "Compatibility settings for System One classifier APIs.",
	additionalProperties: true,
});

const ProviderCompatPropertyOverrides = {
	supportsDeveloperRole: optionalCompatBoolean({
		description: "Whether the provider supports the developer role instead of system. Defaults are API-specific.",
	}),
	supportsMidConvoSystemMessages: optionalCompatBoolean({
		description:
			"Whether the exact model accepts system or developer messages after the conversation has started. When false, later system messages are folded into the leading system message.",
		default: false,
	}),
	sessionAffinityFormat: optionalSessionAffinityFormat({
		description: "Session-affinity header format. Defaults are API-specific or auto-detected.",
	}),
	promptCacheKeyMode: optionalPromptCacheKeyMode({
		description:
			"Controls the prompt_cache_key request field for openai-completions: auto keeps the API default, enabled sends it whenever caching is active, disabled never sends it. Default: auto.",
	}),
	supportsMidConvoEffort: optionalCompatBoolean({
		description:
			"Whether thinking level changes are sent inside the conversation instead of changing the request's effort, so a change keeps the prompt cache.",
		default: false,
	}),
	supportsLongCacheRetention: optionalCompatBoolean({
		description:
			"Whether the provider supports long prompt cache retention. Defaults are API-specific or auto-detected.",
	}),
	supportsStrictMode: optionalCompatBoolean({
		description: "Whether the provider supports strict tool schemas. Defaults are API-specific.",
	}),
	supportsOpenAIGrammarTools: optionalCompatBoolean({
		description:
			"Whether the provider supports OpenAI custom tools with Lark or regex grammar formats. When false, grammar-constrained tools fall back to normal function tools.",
		default: false,
	}),
	sendSessionAffinityHeaders: optionalCompatBoolean({
		description: "Whether to send session-affinity data from options.sessionId. Defaults are API-specific.",
	}),
} satisfies Properties;

const ProviderCompatProperties = {
	...OpenAICompletionsCompatProperties,
	...SystemOneCompatProperties,
	...ProviderCompatPropertyOverrides,
};

/** Compatibility schema for each API whose models accept compat. Mirrors the compat type of Model. */
export const CompatSchemasByApi = {
	"openai-completions": OpenAICompletionsCompatSchema,
	"typesafe-system-one": SystemOneCompatSchema,
} as const;

export const ProviderCompatSchema = openObject(ProviderCompatProperties, {
	description: "Provider and model compatibility overrides.",
	additionalProperties: true,
});

export type ChatTemplateKwargValue = Static<typeof ChatTemplateKwargValueSchema>;
/** Provider and model compatibility overrides in models.json: every API's compat fields. */
export type ProviderCompat = Static<typeof ProviderCompatSchema>;
/** Top-level request field used to cap reasoning tokens on OpenAI-compatible servers. */
export type ThinkingTokenBudgetField = Static<typeof ThinkingTokenBudgetFieldSchema>;
export type SessionAffinityFormat = Static<typeof SessionAffinityFormatSchema>;
/** OpenRouter provider routing preferences. */
export interface OpenRouterRouting extends Static<typeof OpenRouterRoutingSchema> {}

/** Compatibility settings for OpenAI-compatible completions APIs. */
export interface OpenAICompletionsCompat extends Static<typeof OpenAICompletionsCompatSchema> {}
/** Compatibility settings for System One classifier APIs. */
export interface SystemOneCompat extends Static<typeof SystemOneCompatSchema> {}
