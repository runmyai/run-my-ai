import { mkdirSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { Agent, type AgentTool, type StreamFn } from "@earendil-works/pi-agent-core";
import { createAssistantMessageEventStream, type Model } from "@earendil-works/pi-ai/compat";
import { Type } from "typebox";
import { afterEach, describe, expect, it, vi } from "vitest";
import { AgentSession } from "../src/core/agent-session.ts";
import type { AgentSessionRuntime } from "../src/core/agent-session-runtime.ts";
import { SessionManager } from "../src/core/session-manager.ts";
import { SettingsManager } from "../src/core/settings-manager.ts";
import { runRpcMode } from "../src/modes/rpc/rpc-mode.ts";
import { createInMemoryModelRegistry, getModelRuntime, inMemoryCredentialStore } from "./model-runtime-test-utils.ts";
import { createTestExtensionsResult, createTestResourceLoader, fixtureModel } from "./utilities.ts";

const rpcIo = vi.hoisted(() => ({
	outputLines: [] as string[],
	lineHandler: undefined as ((line: string) => void) | undefined,
}));

vi.mock("../src/core/output-guard.js", () => ({
	flushRawStdout: vi.fn(async () => {}),
	takeOverStdout: vi.fn(),
	waitForRawStdoutBackpressure: vi.fn(async () => {}),
	writeRawStdout: (line: string) => {
		rpcIo.outputLines.push(line);
	},
}));

vi.mock("../src/modes/interactive/theme/theme.js", () => ({ theme: {} }));

vi.mock("../src/modes/rpc/jsonl.js", () => ({
	attachJsonlLineReader: vi.fn((_stream: NodeJS.ReadableStream, onLine: (line: string) => void) => {
		rpcIo.lineHandler = onLine;
		return () => {};
	}),
	serializeJsonLine: (value: unknown) => `${JSON.stringify(value)}\n`,
}));

type ParsedLine = Record<string, any>;

function parsedLines(): ParsedLine[] {
	return rpcIo.outputLines
		.flatMap((line) => line.split("\n"))
		.filter((line) => line.trim().length > 0)
		.map((line) => JSON.parse(line) as ParsedLine);
}

interface Harness {
	lineHandler: (line: string) => void;
	records: () => ParsedLine[];
	cleanup: () => Promise<void>;
	tempDir: string;
}

async function startRpc(options: {
	extensionFactory?: (pi: any) => void;
	streamFn?: StreamFn;
	tools?: AgentTool[];
}): Promise<Harness> {
	rpcIo.outputLines = [];
	rpcIo.lineHandler = undefined;
	const tempDir = join(tmpdir(), `pi-rpc-ui-${Date.now()}-${Math.random().toString(36).slice(2)}`);
	mkdirSync(tempDir, { recursive: true });
	const model: Model<any> = fixtureModel("anthropic", "claude-sonnet-4-6");
	const sessionManager = SessionManager.inMemory();
	const agent = new Agent({
		initialState: { model, systemPrompt: "Test", tools: options.tools ?? [] },
		streamFn: options.streamFn ?? (() => createAssistantMessageEventStream()),
		sessionId: sessionManager.getSessionId(),
	});
	const modelRegistry = await createInMemoryModelRegistry(inMemoryCredentialStore());
	getModelRuntime(modelRegistry).registerProvider("anthropic", {
		name: "Anthropic",
		baseUrl: "https://example.test/v1",
		apiKey: "test-key",
		api: "openai-completions",
		models: [model],
	});
	const extensionsResult = options.extensionFactory
		? await createTestExtensionsResult([options.extensionFactory], tempDir)
		: undefined;
	const session = new AgentSession({
		agent,
		sessionManager,
		settingsManager: SettingsManager.create(tempDir, tempDir),
		cwd: tempDir,
		modelRuntime: getModelRuntime(modelRegistry),
		resourceLoader: createTestResourceLoader(extensionsResult ? { extensionsResult } : undefined),
	});
	const runtimeHost = {
		session,
		newSession: vi.fn(async () => ({ cancelled: true })),
		switchSession: vi.fn(async () => ({ cancelled: true })),
		fork: vi.fn(async () => ({ cancelled: true, selectedText: "" })),
		dispose: vi.fn(async () => {}),
		setRebindSession: vi.fn(),
	} as unknown as AgentSessionRuntime;
	void runRpcMode(runtimeHost);
	await vi.waitFor(() => expect(rpcIo.lineHandler).toBeDefined());
	return {
		lineHandler: rpcIo.lineHandler!,
		records: parsedLines,
		tempDir,
		cleanup: async () => {
			try {
				await session.abort();
			} catch {}
			session.dispose();
			rmSync(tempDir, { recursive: true, force: true });
		},
	};
}

describe("RPC extension UI transport", () => {
	afterEach(() => {
		rpcIo.outputLines = [];
		rpcIo.lineHandler = undefined;
	});

	it("drives ui.custom with rendered lines and key responses; forwards widget/footer factories", async () => {
		const seen: { custom?: string } = {};
		const harness = await startRpc({
			extensionFactory: (pi) => {
				pi.registerCommand("uitest", {
					handler: async (_args: string, ctx: any) => {
						ctx.ui.setWidget("status", () => ({ render: () => ["widget-line"] }));
						ctx.ui.setFooter(() => ({ render: () => ["footer-line"] }));
						ctx.ui.setWorkingVisible(false);
						const result = await ctx.ui.custom(
							(_tui: unknown, _theme: unknown, _kb: unknown, done: (r: string) => void) => ({
								render: () => ["Pick a number:", "1) one", "2) two"],
								handleInput: (data: string) => {
									if (data === "2") done("two");
								},
							}),
						);
						seen.custom = result;
					},
				});
			},
		});
		try {
			harness.lineHandler(JSON.stringify({ id: "p1", type: "prompt", message: "/uitest" }));
			await vi.waitFor(() => {
				const lines = harness.records();
				expect(lines.some((r) => r.method === "setWidget" && r.widgetLines?.includes("widget-line"))).toBe(true);
				expect(lines.some((r) => r.method === "setFooter" && r.footerLines?.includes("footer-line"))).toBe(true);
				expect(lines.some((r) => r.method === "setWorkingVisible" && r.visible === false)).toBe(true);
				const custom = lines.find((r) => r.method === "custom");
				expect(custom?.lines).toContain("Pick a number:");
				return custom;
			});
			const custom = harness.records().find((r) => r.method === "custom")!;
			harness.lineHandler(JSON.stringify({ type: "extension_ui_response", id: custom.id, key: "2" }));
			await vi.waitFor(() => expect(seen.custom).toBe("two"));
		} finally {
			await harness.cleanup();
		}
	});

	it("renders ui.custom at the app width and re-renders on resize", async () => {
		const seen: { custom?: string } = {};
		const harness = await startRpc({
			extensionFactory: (pi) => {
				pi.registerCommand("widthtest", {
					handler: async (_args: string, ctx: any) => {
						const result = await ctx.ui.custom(
							(_tui: unknown, _theme: unknown, _kb: unknown, done: (r: string) => void) => {
								// Cached like real components (e.g. the question example):
								// a resize only shows when the transport invalidates.
								let cached: string[] | undefined;
								return {
									render: (width: number) => {
										if (!cached) cached = [`width-${width}`];
										return cached;
									},
									invalidate: () => {
										cached = undefined;
									},
									handleInput: (data: string) => {
										if (data === "q") done("done");
									},
								};
							},
						);
						seen.custom = result;
					},
				});
			},
		});
		try {
			const latestCustom = () =>
				harness
					.records()
					.filter((r) => r.method === "custom")
					.at(-1);
			harness.lineHandler(JSON.stringify({ id: "p1", type: "prompt", message: "/widthtest" }));
			// Fallback width before the app sends any width.
			await vi.waitFor(() => expect(latestCustom()?.lines).toContain("width-100"));
			const id = latestCustom()!.id as string;
			// The app passes its width with the screen...
			harness.lineHandler(JSON.stringify({ type: "extension_ui_response", id, width: 60 }));
			await vi.waitFor(() => expect(latestCustom()?.lines).toContain("width-60"));
			// ...and a new width on resize (no key).
			harness.lineHandler(JSON.stringify({ type: "extension_ui_response", id, width: 120 }));
			await vi.waitFor(() => expect(latestCustom()?.lines).toContain("width-120"));
			// An invalid width is ignored; the last good width renders again.
			const before = harness.records().filter((r) => r.method === "custom").length;
			harness.lineHandler(JSON.stringify({ type: "extension_ui_response", id, width: 0 }));
			await vi.waitFor(() => {
				const customs = harness.records().filter((r) => r.method === "custom");
				expect(customs.length).toBeGreaterThan(before);
				expect(customs.at(-1)?.lines).toContain("width-120");
			});
			// Keys still work after resizes.
			harness.lineHandler(JSON.stringify({ type: "extension_ui_response", id, key: "q" }));
			await vi.waitFor(() => expect(seen.custom).toBe("done"));
		} finally {
			await harness.cleanup();
		}
	});

	it("does not lose a second key sent before the screen re-registers its wait", async () => {
		const seen: { custom?: string } = {};
		const harness = await startRpc({
			extensionFactory: (pi) => {
				pi.registerCommand("keystest", {
					handler: async (_args: string, ctx: any) => {
						const result = await ctx.ui.custom(
							(_tui: unknown, _theme: unknown, _kb: unknown, done: (r: string) => void) => {
								const keys: string[] = [];
								return {
									render: () => ["keys screen"],
									handleInput: (data: string) => {
										keys.push(data);
										if (keys.join("") === "ab") done("ab");
									},
								};
							},
						);
						seen.custom = result;
					},
				});
			},
		});
		try {
			harness.lineHandler(JSON.stringify({ id: "p1", type: "prompt", message: "/keystest" }));
			await vi.waitFor(() => expect(harness.records().some((r) => r.method === "custom")).toBe(true));
			const id = harness.records().find((r) => r.method === "custom")!.id as string;
			// Two keys in one stdin write: the second arrives before the loop
			// has re-registered its pending request for the next key.
			harness.lineHandler(JSON.stringify({ type: "extension_ui_response", id, key: "a" }));
			harness.lineHandler(JSON.stringify({ type: "extension_ui_response", id, key: "b" }));
			await vi.waitFor(() => expect(seen.custom).toBe("ab"));
		} finally {
			await harness.cleanup();
		}
	});

	it("does not lose a key sent right after a width message in the same write", async () => {
		const seen: { custom?: string } = {};
		const harness = await startRpc({
			extensionFactory: (pi) => {
				pi.registerCommand("widthkeytest", {
					handler: async (_args: string, ctx: any) => {
						const result = await ctx.ui.custom(
							(_tui: unknown, _theme: unknown, _kb: unknown, done: (r: string) => void) => ({
								render: (width: number) => [`width-${width}`],
								handleInput: (data: string) => {
									if (data === "q") done("done");
								},
							}),
						);
						seen.custom = result;
					},
				});
			},
		});
		try {
			harness.lineHandler(JSON.stringify({ id: "p1", type: "prompt", message: "/widthkeytest" }));
			await vi.waitFor(() => expect(harness.records().some((r) => r.method === "custom")).toBe(true));
			const id = harness.records().find((r) => r.method === "custom")!.id as string;
			harness.lineHandler(JSON.stringify({ type: "extension_ui_response", id, width: 60 }));
			harness.lineHandler(JSON.stringify({ type: "extension_ui_response", id, key: "q" }));
			await vi.waitFor(() => expect(seen.custom).toBe("done"));
			expect(harness.records().some((r) => r.method === "custom" && (r.lines ?? []).includes("width-60"))).toBe(
				true,
			);
		} finally {
			await harness.cleanup();
		}
	});

	it("disposes the old footer/header on replace and on clear", async () => {
		const seen: { disposed?: Record<string, number> } = {};
		const harness = await startRpc({
			extensionFactory: (pi) => {
				pi.registerCommand("footertest2", {
					handler: async (_args: string, ctx: any) => {
						const disposed: Record<string, number> = {};
						const count = (k: string) => {
							disposed[k] = (disposed[k] ?? 0) + 1;
						};
						const plain = (label: string, key: string) => ({
							render: () => [label],
							dispose: () => count(key),
						});
						const timedFooter = (tui: any) => {
							let n = 0;
							const timer = setInterval(() => {
								n++;
								tui.requestRender();
							}, 15);
							return {
								render: () => [`footer-a${n}`],
								dispose: () => {
									clearInterval(timer);
									count("a");
								},
							};
						};
						ctx.ui.setHeader(() => plain("header-a", "h1"));
						ctx.ui.setFooter(timedFooter);
						await new Promise((r) => setTimeout(r, 80));
						ctx.ui.setFooter(() => plain("footer-b", "b"));
						ctx.ui.setHeader(() => plain("header-b", "h2"));
						await new Promise((r) => setTimeout(r, 40));
						ctx.ui.setFooter(undefined);
						ctx.ui.setHeader(undefined);
						seen.disposed = disposed;
					},
				});
			},
		});
		try {
			harness.lineHandler(JSON.stringify({ id: "p1", type: "prompt", message: "/footertest2" }));
			await vi.waitFor(() => expect(seen.disposed).toEqual({ a: 1, b: 1, h1: 1, h2: 1 }));
			const footerLines = harness
				.records()
				.filter((r) => r.method === "setFooter")
				.flatMap((r) => r.footerLines ?? []);
			// The timer-driven footer updated before it was replaced.
			expect(footerLines).toContain("footer-a0");
			expect(footerLines).toContain("footer-a1");
			expect(footerLines).toContain("footer-b");
			const headerLines = harness
				.records()
				.filter((r) => r.method === "setHeader")
				.flatMap((r) => r.headerLines ?? []);
			expect(headerLines).toContain("header-a");
			expect(headerLines).toContain("header-b");
		} finally {
			await harness.cleanup();
		}
	});

	it("tells the app when a custom screen closes, however it ends", async () => {
		const seen: { byKey?: string; byTimer?: string; byStop?: string } = {};
		const harness = await startRpc({
			extensionFactory: (pi) => {
				pi.registerCommand("closetest", {
					handler: async (_args: string, ctx: any) => {
						seen.byKey = await ctx.ui.custom(
							(_tui: unknown, _theme: unknown, _kb: unknown, done: (r: string) => void) => ({
								render: () => ["key screen"],
								handleInput: (data: string) => {
									if (data === "x") done("by-key");
								},
							}),
						);
						seen.byTimer = await ctx.ui.custom(
							(_tui: unknown, _theme: unknown, _kb: unknown, done: (r: string) => void) => {
								setTimeout(() => done("by-timer"), 30);
								return { render: () => ["timer screen"] };
							},
						);
						seen.byStop = await ctx.ui.custom(
							(_tui: unknown, _theme: unknown, _kb: unknown, _done: (r: unknown) => void) => ({
								render: () => ["stop screen"],
							}),
						);
					},
				});
				pi.registerCommand("footertest", {
					handler: async (_args: string, ctx: any) => {
						let footerTui: any;
						let version = 1;
						ctx.ui.setFooter((tui: any) => {
							footerTui = tui;
							return { render: () => [`footer-v${version}`] };
						});
						await new Promise((r) => setTimeout(r, 50));
						version = 2;
						footerTui.requestRender();
					},
				});
			},
		});
		try {
			const closedIds: string[] = [];
			const collectClosed = () => {
				for (const r of harness.records()) {
					if (r.method === "customClosed" && !closedIds.includes(r.id)) closedIds.push(r.id);
				}
			};
			harness.lineHandler(JSON.stringify({ id: "p1", type: "prompt", message: "/closetest" }));
			// 1) key-driven close -> customClosed with that screen's id.
			await vi.waitFor(() => expect(harness.records().some((r) => r.method === "custom")).toBe(true));
			const keyScreen = harness
				.records()
				.filter((r) => r.method === "custom")
				.at(-1)!;
			harness.lineHandler(JSON.stringify({ type: "extension_ui_response", id: keyScreen.id, key: "x" }));
			await vi.waitFor(() => {
				collectClosed();
				expect(seen.byKey).toBe("by-key");
				expect(closedIds).toContain(keyScreen.id);
			});
			// 2) timer-driven close: no key sent, done() alone must end the wait.
			await vi.waitFor(() => {
				collectClosed();
				expect(seen.byTimer).toBe("by-timer");
				expect(closedIds.length).toBe(2);
			});
			// 3) Stop while the third screen waits: closes it, settled normally.
			await vi.waitFor(() =>
				expect(
					harness.records().some((r) => r.method === "custom" && (r.lines ?? []).includes("stop screen")),
				).toBe(true),
			);
			const stopScreen = harness
				.records()
				.filter((r) => r.method === "custom")
				.at(-1)!;
			const mark = harness.records().length;
			harness.lineHandler(JSON.stringify({ id: "ab1", type: "abort" }));
			await vi.waitFor(() => {
				collectClosed();
				expect(seen.byStop).toBeUndefined();
				expect(closedIds).toContain(stopScreen.id);
				expect(
					harness
						.records()
						.slice(mark)
						.some((r) => r.type === "agent_settled" || (r.type === "response" && r.id === "p1")),
				).toBe(true);
			});
			// 4) footer redraw forwards new lines.
			harness.lineHandler(JSON.stringify({ id: "p2", type: "prompt", message: "/footertest" }));
			await vi.waitFor(() => {
				const footers = harness
					.records()
					.filter((r) => r.method === "setFooter")
					.map((r) => r.footerLines);
				expect(footers.some((l: string[]) => l?.includes("footer-v1"))).toBe(true);
				expect(footers.some((l: string[]) => l?.includes("footer-v2"))).toBe(true);
			});
		} finally {
			await harness.cleanup();
		}
	});

	it("enriches tool execution events with the tool display label", async () => {
		let calls = 0;
		const probeTool: AgentTool = {
			name: "probe",
			label: "Probe Tool",
			description: "probe",
			parameters: Type.Object({}),
			execute: async () => ({ content: [{ type: "text", text: "probed" }], details: {} }),
		} as AgentTool;
		const streamFn = (() => {
			calls++;
			const stream = createAssistantMessageEventStream();
			queueMicrotask(() => {
				if (calls === 1) {
					const partial = {
						role: "assistant",
						content: [{ type: "toolCall", id: "call-1", name: "probe", arguments: {} }],
						api: "openai-completions",
						provider: "anthropic",
						model: "claude-sonnet-4-6",
						usage: {
							input: 0,
							output: 0,
							cacheRead: 0,
							cacheWrite: 0,
							totalTokens: 0,
							cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 },
						},
						stopReason: "toolUse",
						timestamp: Date.now(),
					} as any;
					stream.push({ type: "start", partial });
					stream.push({ type: "done", reason: "toolUse", message: partial });
				} else {
					const partial = {
						role: "assistant",
						content: [{ type: "text", text: "done" }],
						api: "openai-completions",
						provider: "anthropic",
						model: "claude-sonnet-4-6",
						usage: {
							input: 0,
							output: 0,
							cacheRead: 0,
							cacheWrite: 0,
							totalTokens: 0,
							cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 },
						},
						stopReason: "stop",
						timestamp: Date.now(),
					} as any;
					stream.push({ type: "start", partial });
					stream.push({ type: "done", reason: "stop", message: partial });
				}
			});
			return stream;
		}) as StreamFn;
		const harness = await startRpc({
			tools: [probeTool],
			streamFn,
			extensionFactory: (pi) => {
				pi.registerTool({
					name: "probe",
					label: "Probe Tool",
					description: "probe",
					parameters: Type.Object({}),
					execute: async () => ({ content: [{ type: "text", text: "probed" }] }),
				});
			},
		});
		try {
			harness.lineHandler(JSON.stringify({ id: "p1", type: "prompt", message: "use probe" }));
			await vi.waitFor(() => {
				const lines = harness.records();
				const start = lines.find((r) => r.type === "tool_execution_start");
				expect(start?.toolName).toBe("probe");
				expect(start?.toolLabel).toBe("Probe Tool");
				expect(lines.some((r) => r.type === "tool_execution_end" && r.toolLabel === "Probe Tool")).toBe(true);
			});
		} finally {
			await harness.cleanup();
		}
	});
});
