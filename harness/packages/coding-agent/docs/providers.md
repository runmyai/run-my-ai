# Providers

Pi does not include hosted AI providers, accounts, or a model catalog. It talks to model servers you configure:

- A local OpenAI-style server (Ollama, LM Studio, vLLM, llama.cpp, or a proxy) added in [`models.json`](models.md#configure-a-compatible-endpoint).
- A llama.cpp router, discovered through the `llama.cpp` provider extension (see [Local Models with llama.cpp](llama-cpp.md)).
- A custom provider from an extension, for servers with their own protocol or dynamic model discovery (see [Custom Providers](custom-provider.md)).

Pi does not sign in to providers and does not store provider credentials. There is no `/login`, no `auth.json`, and no environment-variable key lookup for built-in providers.

## Configure a provider key

For a server that needs a key, set the provider's `apiKey` in `models.json`. The value can be:

- a literal string (for a local server that ignores it, any dummy value works),
- an environment interpolation such as `$MY_SERVER_API_KEY` or `${MY_SERVER_API_KEY}`,
- a leading `!command` whose output is the key (for a secret manager).

`$$` produces a literal `$` and `$!` a literal `!`. Example:

```json
{
  "providers": {
    "local": {
      "baseUrl": "http://127.0.0.1:11434/v1",
      "api": "openai-completions",
      "apiKey": "$LOCAL_LLM_API_KEY",
      "models": [{ "id": "qwen2.5-coder:7b" }]
    }
  }
}
```

Only the optional `apiKey` field is resolved this way. Pi never reads provider keys from the process environment on its own; reference the variable explicitly as above.

For one run, pass `--api-key <key>` instead; it applies to the selected model's provider for that process only and is not saved.

## llama.cpp

The built-in `builtin:llama.cpp` extension provides a `llama.cpp` provider backed by a llama.cpp router server. Configure its address with environment variables:

```bash
export LLAMA_BASE_URL=http://127.0.0.1:9931
export LLAMA_API_KEY=optional-secret
```

See [Local Models with llama.cpp](llama-cpp.md) for server startup and model layout.

## Custom providers

Extensions can register providers with custom streaming, model discovery, or request-time auth resolution. See [Custom Providers](custom-provider.md). Extensions are trusted code running inside Pi; review them before loading.
