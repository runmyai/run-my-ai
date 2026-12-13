import { spawnSync } from "node:child_process";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { describe, expect, it } from "vitest";

const packageRoot = resolve(dirname(fileURLToPath(import.meta.url)), "..");
const aiEntryUrl = new URL("../src/index.ts", import.meta.url).href;
const compatEntryUrl = new URL("../src/compat.ts", import.meta.url).href;
const completionsLazyUrl = new URL("../src/api/openai-completions.lazy.ts", import.meta.url).href;

const SDK_SPECIFIERS = ["openai"] as const;

type ProbeResult = {
	loadedSpecifiers: string[];
};

function runProbe(action: string): ProbeResult {
	const script = `
		import { registerHooks } from "node:module";

		const targets = new Set(${JSON.stringify(SDK_SPECIFIERS)});
		const loaded = [];

		registerHooks({
			resolve(specifier, context, nextResolve) {
				if (targets.has(specifier)) {
					loaded.push(specifier);
				}
				return nextResolve(specifier, context);
			},
		});

		const mod = await import(${JSON.stringify(aiEntryUrl)});
		${action}
		console.log(JSON.stringify({ loadedSpecifiers: [...new Set(loaded)] }));
	`;

	const result = spawnSync(process.execPath, ["--input-type=module", "--eval", script], {
		cwd: packageRoot,
		encoding: "utf8",
	});

	if (result.status !== 0) {
		throw new Error(`Probe failed (exit ${result.status})\nSTDOUT:\n${result.stdout}\nSTDERR:\n${result.stderr}`);
	}

	const stdoutLines = result.stdout
		.split(/\r?\n/)
		.map((line) => line.trim())
		.filter((line) => line.length > 0);
	const lastLine = stdoutLines.at(-1);
	if (!lastLine) {
		throw new Error(`Probe produced no output\nSTDERR:\n${result.stderr}`);
	}

	return JSON.parse(lastLine) as ProbeResult;
}

describe("lazy module loading", () => {
	it("does not load the OpenAI SDK when importing the root barrel", () => {
		const result = runProbe("");
		expect(result.loadedSpecifiers).toEqual([]);
	});

	it("does not load the OpenAI SDK when importing the openai-completions lazy wrapper", () => {
		const result = runProbe(`
			await import(${JSON.stringify(completionsLazyUrl)});
		`);
		expect(result.loadedSpecifiers).toEqual([]);
	});

	it("does not load the OpenAI SDK when importing the compat entrypoint", () => {
		const result = runProbe(`
			await import(${JSON.stringify(compatEntryUrl)});
		`);
		expect(result.loadedSpecifiers).toEqual([]);
	});

	it("loads the OpenAI SDK only when streaming through the lazy API wrapper", () => {
		const result = runProbe(`
			const compat = await import(${JSON.stringify(compatEntryUrl)});
			const model = {
				id: "custom-model",
				name: "Custom Model",
				api: "openai-completions",
				provider: "custom",
				baseUrl: "https://example.test/v1",
				reasoning: false,
				input: ["text"],
				cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
				contextWindow: 128000,
				maxTokens: 8192,
			};
			const context = { messages: [{ role: "user", content: "hi" }] };
			try {
				await compat.openAICompletionsApi().streamSimple(model, context, { apiKey: "test" }).result();
			} catch {}
		`);

		expect(result.loadedSpecifiers).toEqual(["openai"]);
	});

	it("loads the OpenAI SDK only when dispatching through streamSimple", () => {
		const result = runProbe(`
			const compat = await import(${JSON.stringify(compatEntryUrl)});
			const model = {
				id: "custom-model",
				name: "Custom Model",
				api: "openai-completions",
				provider: "custom",
				baseUrl: "https://example.test/v1",
				reasoning: false,
				input: ["text"],
				cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
				contextWindow: 128000,
				maxTokens: 8192,
			};
			const context = { messages: [{ role: "user", content: "hi" }] };
			try {
				await compat.streamSimple(model, context, { apiKey: "test" }).result();
			} catch {}
		`);

		expect(result.loadedSpecifiers).toEqual(["openai"]);
	});
});
