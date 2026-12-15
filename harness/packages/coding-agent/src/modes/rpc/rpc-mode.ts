/**
 * RPC mode: Headless operation with JSON stdin/stdout protocol.
 *
 * Used for embedding the agent in other applications.
 * Receives commands as JSON on stdin, outputs events and responses as JSON on stdout.
 *
 * Protocol:
 * - Commands: JSON objects with `type` field, optional `id` for correlation
 * - Responses: JSON objects with `type: "response"`, `command`, `success`, and optional `data`/`error`
 * - Events: AgentSessionEvent objects streamed as they occur
 * - Extension UI: Extension UI requests are emitted, client responds with extension_ui_response
 */

import * as crypto from "node:crypto";
import { existsSync, readdirSync, rmSync } from "node:fs";
import { basename, dirname, isAbsolute, join, relative, sep } from "node:path";
import type { AssistantMessage } from "@earendil-works/pi-ai";
import type { Component, OverlayHandle, TUI } from "@earendil-works/pi-tui";
import type { AgentSessionEvent } from "../../core/agent-session.ts";
import type { AgentSessionRuntime } from "../../core/agent-session-runtime.ts";
import { type ChatMetaData, chatMetaFromEntries } from "../../core/chat-meta.ts";
import type {
	ExtensionUIContext,
	ExtensionUIDialogOptions,
	ExtensionWidgetOptions,
	WorkingIndicatorOptions,
} from "../../core/extensions/index.ts";
import type { ReadonlyFooterDataProvider } from "../../core/footer-data-provider.ts";
import { getJobRegistry } from "../../core/jobs/registry.ts";
import { projectRootsFor, type SafetySnapshot, validateSafetySnapshot } from "../../core/jobs/safety-policy.ts";
import { KeybindingsManager } from "../../core/keybindings.ts";
import {
	flushRawStdout,
	takeOverStdout,
	waitForRawStdoutBackpressure,
	writeRawStdout,
} from "../../core/output-guard.ts";
import { nearestMessageAncestorId, repairSessionFile, shownMessagePath } from "../../core/session-manager.ts";
import { type ExtractTextResult, setExtractTextHandler } from "../../core/tools/extract-text.ts";
import { truncateHead } from "../../core/tools/truncate.ts";
import {
	diffNoIndex,
	type ManifestLine,
	pruneUndoChats,
	readManifest,
	restoreOutsideLine,
	restoreSnapshotPath,
	scanUndoChats,
} from "../../core/undo/restores.ts";
import {
	canonicalFolderPath,
	ShadowSnapshots,
	setUndoSkipPatterns,
	snapshotRepoName,
	undoGitAvailable,
	undoTrackedFolders,
} from "../../core/undo/snapshots.ts";
import {
	clearTokenWingEngine,
	onTokenWingEngineEvent,
	restoreTokenWingEngine,
	setTokenWingEngine,
	type TokenWingEngineSettings,
	tokenWingEngineEntryType,
	tokenWingEngineFromEntryData,
	tokenWingEngineSettingsEqual,
} from "../../extensions/tokenwing/engine-state.ts";
import { TokenWingContextError } from "../../extensions/tokenwing/provider.ts";
import { getSkillCatalog, setDisabledSkills } from "../../extensions/tokenwing/skills.ts";
import { isPathWithin } from "../../utils/paths.ts";
import { getShellConfig, killTrackedDetachedChildren } from "../../utils/shell.ts";
import { writeDiagnosticsToStderr } from "../diagnostics-stderr.ts";
import { type Theme, theme } from "../interactive/theme/theme.ts";
import { toJsonEvent } from "../json-event.ts";
import { attachJsonlLineReader, serializeJsonLine } from "./jsonl.ts";
import type {
	RpcChatMeta,
	RpcCommand,
	RpcExtensionUIRequest,
	RpcExtensionUIResponse,
	RpcExtractTextRequest,
	RpcFileChange,
	RpcResponse,
	RpcSessionState,
	RpcSlashCommand,
} from "./rpc-types.ts";

// Re-export types for consumers
export type {
	RpcCommand,
	RpcExtensionUIRequest,
	RpcExtensionUIResponse,
	RpcResponse,
	RpcSessionState,
} from "./rpc-types.ts";

/**
 * Run in RPC mode.
 * Listens for JSON commands on stdin, outputs events and responses on stdout.
 */
export async function runRpcMode(runtimeHost: AgentSessionRuntime): Promise<never> {
	takeOverStdout();
	let session = runtimeHost.session;
	let unsubscribe: (() => void) | undefined;
	let unsubscribeBackpressure: (() => void) | undefined;

	const output = (obj: RpcResponse | RpcExtensionUIRequest | object) => {
		writeRawStdout(serializeJsonLine(obj));
	};

	const success = <T extends RpcCommand["type"]>(
		id: string | undefined,
		command: T,
		data?: object | null,
	): RpcResponse => {
		if (data === undefined) {
			return { id, type: "response", command, success: true } as RpcResponse;
		}
		return { id, type: "response", command, success: true, data } as RpcResponse;
	};

	const error = (id: string | undefined, command: string, message: string): RpcResponse => {
		return { id, type: "response", command, success: false, error: message };
	};

	// Pending PDF/Word extraction requests waiting for the app's answer.
	// The app declares the capability on set_engine (its first bind
	// command); without it the tools fall back at once instead of waiting.
	let extractCapable = false;
	let extractSeq = 0;
	const pendingExtractRequests = new Map<string, (result: ExtractTextResult) => void>();
	const EXTRACT_TIMEOUT_MS = 30_000;
	const requestExtractViaApp = (path: string, signal: AbortSignal): Promise<ExtractTextResult> => {
		if (!extractCapable) return Promise.resolve({ error: "the app cannot extract text" });
		return new Promise<ExtractTextResult>((resolveRequest) => {
			const id = `extract-${++extractSeq}`;
			const done = (result: ExtractTextResult): void => {
				clearTimeout(timer);
				signal.removeEventListener("abort", onAbort);
				pendingExtractRequests.delete(id);
				resolveRequest(result);
			};
			const onAbort = (): void => done({ error: "aborted" });
			const timer = setTimeout(() => done({ error: "extraction timed out" }), EXTRACT_TIMEOUT_MS);
			signal.addEventListener("abort", onAbort, { once: true });
			pendingExtractRequests.set(id, done);
			output({ type: "extract_text_request", id, path } as RpcExtractTextRequest);
		});
	};
	setExtractTextHandler(requestExtractViaApp);

	// Pending extension UI requests waiting for response
	const pendingExtensionRequests = new Map<
		string,
		{ resolve: (value: any) => void; reject: (error: Error) => void }
	>();

	// Responses that arrive before their waiter (re-)registers — e.g. two keys
	// in one stdin chunk for a custom screen — are queued per request id until
	// consumed, never dropped. Bounded so junk responses cannot grow it forever.
	const queuedExtensionResponses = new Map<string, RpcExtensionUIResponse[]>();
	const MAX_QUEUED_EXTENSION_RESPONSES = 128;

	function queueExtensionResponse(response: RpcExtensionUIResponse): void {
		const pending = pendingExtensionRequests.get(response.id);
		if (pending) {
			pendingExtensionRequests.delete(response.id);
			pending.resolve(response);
			return;
		}
		const queued = queuedExtensionResponses.get(response.id) ?? [];
		if (queued.length < MAX_QUEUED_EXTENSION_RESPONSES) queued.push(response);
		queuedExtensionResponses.set(response.id, queued);
	}

	function nextExtensionResponse(id: string): Promise<RpcExtensionUIResponse> {
		const queued = queuedExtensionResponses.get(id);
		const first = queued?.shift();
		if (queued && queued.length === 0) queuedExtensionResponses.delete(id);
		if (first) return Promise.resolve(first);
		return new Promise<RpcExtensionUIResponse>((resolve, reject) => {
			pendingExtensionRequests.set(id, { resolve, reject });
		});
	}

	// ui.custom screens currently waiting for a key: done() fires these so the
	// wait ends at once instead of hanging until the next app key press.
	const customCloseWaiters = new Map<string, () => void>();

	// Open ui.custom screens by id, for Stop: cancelling closes the screen
	// (with the closed message) exactly like an app-side cancel.
	const openCustomScreens = new Map<string, () => void>();

	function cancelOpenCustomScreens(): void {
		for (const cancel of [...openCustomScreens.values()]) cancel();
	}

	// --- Component transport for ui.custom/widgets/footers over RPC ---
	// Components render to text lines (with ANSI colours); the client draws
	// them and sends key presses back. Custom screens render at the app's
	// width (sent with its responses; 100 is only the fallback before the
	// first width arrives). Widgets/footers keep the fixed width for now.
	const RPC_RENDER_WIDTH = 100;
	const rpcKeybindings = KeybindingsManager.create();
	const widgetComponents = new Map<string, Component>();
	// The current footer/header components, kept like widgets so a replace or
	// clear disposes the old one (a disposed footer stops its timers).
	let currentFooterComponent: Component | undefined;
	let currentHeaderComponent: Component | undefined;

	interface RpcComponentHost {
		main?: Component;
		overlay?: Component;
		overlayHidden: boolean;
		mainHidden: boolean;
		focused?: Component;
	}

	function rpcTargetComponent(host: RpcComponentHost): Component | undefined {
		if (host.overlay && !host.overlayHidden) return host.overlay;
		return host.mainHidden ? undefined : host.main;
	}

	function renderRpcComponent(component: Component | undefined, width: number = RPC_RENDER_WIDTH): string[] {
		if (!component) return [];
		try {
			return [...component.render(width)];
		} catch {
			return [];
		}
	}

	function rpcOverlayHandle(
		host: RpcComponentHost,
		which: "overlay" | "main",
		notifyRender: () => void,
	): OverlayHandle {
		const isHidden = () => (which === "overlay" ? host.overlayHidden : host.mainHidden);
		const setHidden = (hidden: boolean) => {
			if (which === "overlay") host.overlayHidden = hidden;
			else host.mainHidden = hidden;
			notifyRender();
		};
		return {
			hide: () => {
				if (which === "overlay") host.overlay = undefined;
				else host.mainHidden = true;
				notifyRender();
			},
			setHidden,
			isHidden,
			focus: () => {
				host.focused = which === "overlay" ? host.overlay : host.main;
				notifyRender();
			},
			unfocus: () => {
				host.focused = undefined;
				notifyRender();
			},
			isFocused: () => rpcTargetComponent(host) !== undefined && host.focused === rpcTargetComponent(host),
			getBounds: () => undefined,
		};
	}

	function createRpcTuiStub(host: RpcComponentHost, notifyRender: () => void): TUI {
		const stub = {
			render: (_width: number) => renderRpcComponent(rpcTargetComponent(host)),
			requestRender: () => notifyRender(),
			renderNow: () => notifyRender(),
			setFocus: (component: Component | null) => {
				host.focused = component ?? undefined;
			},
			getFocusedComponent: () => host.focused ?? rpcTargetComponent(host) ?? null,
			showOverlay: (component: Component) => {
				host.overlay = component;
				host.overlayHidden = false;
				host.focused = component;
				notifyRender();
				return rpcOverlayHandle(host, "overlay", notifyRender);
			},
			hideOverlay: () => {
				host.overlay = undefined;
				notifyRender();
			},
			hasOverlay: () => host.overlay !== undefined,
			start: () => {},
			stop: () => {},
			addChild: () => {},
			removeChild: () => {},
			clear: () => {},
			addInputListener: () => () => {},
			removeInputListener: () => {},
			setSuspendSignalHandler: () => {},
			onTerminalColorSchemeChange: () => () => {},
			setTerminalColorSchemeNotifications: () => {},
			getShowHardwareCursor: () => false,
			setShowHardwareCursor: () => {},
			getClearOnShrink: () => false,
			setClearOnShrink: () => {},
			queryTerminalColors: async () => ({ foreground: "#ffffff", background: "#000000" }),
		};
		return stub as unknown as TUI;
	}

	function disposeRpcComponent(component: Component | undefined): void {
		try {
			(component as (Component & { dispose?(): void }) | undefined)?.dispose?.();
		} catch {
			// Dispose is best-effort.
		}
	}

	// Extension shutdown requests (ctx.shutdown()) wait until input is attached, no command is
	// being handled, and the session is idle. See checkShutdownRequested().
	let shutdownRequested = false;
	let shuttingDown = false;
	let inputReady = false;
	let activeCommands = 0;
	// SIGTERM/SIGHUP received so far. Only a repeated signal forces exit during shutdown.
	let signalCount = 0;

	/** Helper for dialog methods with signal/timeout support */
	function createDialogPromise<T>(
		opts: ExtensionUIDialogOptions | undefined,
		defaultValue: T,
		request: Record<string, unknown>,
		parseResponse: (response: RpcExtensionUIResponse) => T,
	): Promise<T> {
		if (opts?.signal?.aborted) return Promise.resolve(defaultValue);

		const id = crypto.randomUUID();
		return new Promise((resolve, reject) => {
			let timeoutId: ReturnType<typeof setTimeout> | undefined;

			const cleanup = () => {
				if (timeoutId) clearTimeout(timeoutId);
				opts?.signal?.removeEventListener("abort", onAbort);
				pendingExtensionRequests.delete(id);
			};

			const onAbort = () => {
				cleanup();
				resolve(defaultValue);
			};
			opts?.signal?.addEventListener("abort", onAbort, { once: true });

			if (opts?.timeout) {
				timeoutId = setTimeout(() => {
					cleanup();
					resolve(defaultValue);
				}, opts.timeout);
			}

			pendingExtensionRequests.set(id, {
				resolve: (response: RpcExtensionUIResponse) => {
					cleanup();
					resolve(parseResponse(response));
				},
				reject,
			});
			output({ type: "extension_ui_request", id, ...request } as RpcExtensionUIRequest);
		});
	}

	/**
	 * Create an extension UI context that uses the RPC protocol.
	 */
	const createExtensionUIContext = (): ExtensionUIContext => ({
		select: (title, options, opts) =>
			createDialogPromise(opts, undefined, { method: "select", title, options, timeout: opts?.timeout }, (r) =>
				"cancelled" in r && r.cancelled ? undefined : "value" in r ? r.value : undefined,
			),

		confirm: (title, message, opts) =>
			createDialogPromise(opts, false, { method: "confirm", title, message, timeout: opts?.timeout }, (r) =>
				"cancelled" in r && r.cancelled ? false : "confirmed" in r ? r.confirmed : false,
			),

		input: (title, placeholder, opts) =>
			createDialogPromise(opts, undefined, { method: "input", title, placeholder, timeout: opts?.timeout }, (r) =>
				"cancelled" in r && r.cancelled ? undefined : "value" in r ? r.value : undefined,
			),

		notify(message: string, type?: "info" | "warning" | "error"): void {
			// Fire and forget - no response needed
			output({
				type: "extension_ui_request",
				id: crypto.randomUUID(),
				method: "notify",
				message,
				notifyType: type,
			} as RpcExtensionUIRequest);
		},

		onTerminalInput(): () => void {
			// Raw terminal input not supported in RPC mode
			return () => {};
		},

		setStatus(key: string, text: string | undefined): void {
			// Fire and forget - no response needed
			output({
				type: "extension_ui_request",
				id: crypto.randomUUID(),
				method: "setStatus",
				statusKey: key,
				statusText: text,
			} as RpcExtensionUIRequest);
		},

		setWorkingMessage(message?: string): void {
			output({
				type: "extension_ui_request",
				id: crypto.randomUUID(),
				method: "setWorkingMessage",
				message,
			} as RpcExtensionUIRequest);
		},

		setWorkingVisible(visible: boolean): void {
			output({
				type: "extension_ui_request",
				id: crypto.randomUUID(),
				method: "setWorkingVisible",
				visible,
			} as RpcExtensionUIRequest);
		},

		setWorkingIndicator(options?: WorkingIndicatorOptions): void {
			output({
				type: "extension_ui_request",
				id: crypto.randomUUID(),
				method: "setWorkingIndicator",
				options,
			} as RpcExtensionUIRequest);
		},

		setHiddenThinkingLabel(label?: string): void {
			output({
				type: "extension_ui_request",
				id: crypto.randomUUID(),
				method: "setHiddenThinkingLabel",
				label,
			} as RpcExtensionUIRequest);
		},

		setWidget(key: string, content: unknown, options?: ExtensionWidgetOptions): void {
			const previous = widgetComponents.get(key);
			if (previous) {
				disposeRpcComponent(previous);
				widgetComponents.delete(key);
			}
			if (typeof content === "function") {
				const host: RpcComponentHost = { overlayHidden: false, mainHidden: false };
				let component: Component | undefined;
				const notify = () => {
					output({
						type: "extension_ui_request",
						id: crypto.randomUUID(),
						method: "setWidget",
						widgetKey: key,
						widgetLines: renderRpcComponent(component),
						widgetPlacement: options?.placement,
					} as RpcExtensionUIRequest);
				};
				const made = (content as (tui: TUI, theme: Theme) => Component)(createRpcTuiStub(host, notify), theme);
				component = made;
				host.main = made;
				widgetComponents.set(key, made);
				notify();
				return;
			}
			if (content === undefined || Array.isArray(content)) {
				output({
					type: "extension_ui_request",
					id: crypto.randomUUID(),
					method: "setWidget",
					widgetKey: key,
					widgetLines: content as string[] | undefined,
					widgetPlacement: options?.placement,
				} as RpcExtensionUIRequest);
			}
		},

		setFooter(factory: unknown): void {
			if (currentFooterComponent) {
				disposeRpcComponent(currentFooterComponent);
				currentFooterComponent = undefined;
			}
			if (factory === undefined) {
				output({
					type: "extension_ui_request",
					id: crypto.randomUUID(),
					method: "setFooter",
					footerLines: undefined,
				} as RpcExtensionUIRequest);
				return;
			}
			const host: RpcComponentHost = { overlayHidden: false, mainHidden: false };
			const footerData = {
				getGitBranch: () => undefined,
				getExtensionStatuses: () => new Map<string, string>(),
				getAvailableProviderCount: () => 0,
				onBranchChange: () => () => {},
			} as unknown as ReadonlyFooterDataProvider;
			let footerComponent: Component | undefined;
			const sendFooter = () => {
				output({
					type: "extension_ui_request",
					id: crypto.randomUUID(),
					method: "setFooter",
					footerLines: renderRpcComponent(footerComponent),
				} as RpcExtensionUIRequest);
			};
			const made = (factory as (tui: TUI, theme: Theme, footerData: ReadonlyFooterDataProvider) => Component)(
				createRpcTuiStub(host, sendFooter),
				theme,
				footerData,
			);
			footerComponent = made;
			host.main = made;
			currentFooterComponent = made;
			sendFooter();
		},

		setHeader(factory: unknown): void {
			if (currentHeaderComponent) {
				disposeRpcComponent(currentHeaderComponent);
				currentHeaderComponent = undefined;
			}
			if (factory === undefined) {
				output({
					type: "extension_ui_request",
					id: crypto.randomUUID(),
					method: "setHeader",
					headerLines: undefined,
				} as RpcExtensionUIRequest);
				return;
			}
			const host: RpcComponentHost = { overlayHidden: false, mainHidden: false };
			let headerComponent: Component | undefined;
			const sendHeader = () => {
				output({
					type: "extension_ui_request",
					id: crypto.randomUUID(),
					method: "setHeader",
					headerLines: renderRpcComponent(headerComponent),
				} as RpcExtensionUIRequest);
			};
			const made = (factory as (tui: TUI, theme: Theme) => Component)(createRpcTuiStub(host, sendHeader), theme);
			headerComponent = made;
			host.main = made;
			currentHeaderComponent = made;
			sendHeader();
		},

		setTitle(title: string): void {
			// Fire and forget - host can implement terminal title control
			output({
				type: "extension_ui_request",
				id: crypto.randomUUID(),
				method: "setTitle",
				title,
			} as RpcExtensionUIRequest);
		},

		async custom(factory: unknown, options?: { overlay?: boolean; onHandle?: (handle: OverlayHandle) => void }) {
			const id = crypto.randomUUID();
			const host: RpcComponentHost = { overlayHidden: false, mainHidden: false };
			let closed = false;
			let resolveDone: ((value: never) => void) | undefined;
			const donePromise = new Promise<never>((resolve) => {
				resolveDone = resolve;
			});
			const notifyClosed = () => {
				pendingExtensionRequests.delete(id);
				queuedExtensionResponses.delete(id);
				output({
					type: "extension_ui_request",
					id,
					method: "customClosed",
				} as RpcExtensionUIRequest);
			};
			const done = (result: never) => {
				if (closed) return;
				closed = true;
				openCustomScreens.delete(id);
				notifyClosed();
				customCloseWaiters.get(id)?.();
				resolveDone?.(result);
			};
			openCustomScreens.set(id, () => done(undefined as never));
			// The app's width for this screen in characters; fallback until sent.
			let screenWidth = RPC_RENDER_WIDTH;
			let queued = false;
			const sendLines = () => {
				if (closed) return;
				output({
					type: "extension_ui_request",
					id,
					method: "custom",
					lines: renderRpcComponent(rpcTargetComponent(host), screenWidth),
				} as RpcExtensionUIRequest);
			};
			const requestRender = () => {
				if (queued || closed) return;
				queued = true;
				queueMicrotask(() => {
					queued = false;
					sendLines();
				});
			};
			const makeFactory = factory as (
				tui: TUI,
				theme: Theme,
				keybindings: KeybindingsManager,
				done: (result: never) => void,
			) => Component | Promise<Component>;
			const component = await makeFactory(createRpcTuiStub(host, requestRender), theme, rpcKeybindings, done);
			host.main = component;
			host.focused = component;
			if (closed) {
				disposeRpcComponent(component);
				return donePromise;
			}
			if (options?.overlay) {
				options.onHandle?.(rpcOverlayHandle(host, "main", requestRender));
			}
			sendLines();
			// done() (from a timer, a key handler, or Stop) must win the wait at
			// once, without another key from the app.
			const closeWait = new Promise<"closed">((resolve) => {
				customCloseWaiters.set(id, () => resolve("closed"));
			});
			try {
				while (!closed) {
					const keyPromise = nextExtensionResponse(id);
					const winner = await Promise.race([
						keyPromise.then((r) => ({ kind: "key" as const, r })),
						closeWait.then(() => ({ kind: "closed" as const })),
					]);
					if (winner.kind === "closed") break;
					const response = winner.r;
					if ("cancelled" in response && response.cancelled) {
						closed = true;
						notifyClosed();
						disposeRpcComponent(host.overlay);
						disposeRpcComponent(component);
						return undefined as never;
					}
					// App width (with a key, or resize-only): re-render at it below.
					// Like a terminal resize, invalidate first: components may cache
					// lines rendered at the old width.
					if ("width" in response && response.width !== undefined) {
						const width = Math.floor(response.width);
						if (Number.isFinite(width) && width >= 1 && width <= 10000 && width !== screenWidth) {
							screenWidth = width;
							try {
								rpcTargetComponent(host)?.invalidate?.();
							} catch {
								// A throwing invalidate must not kill the RPC loop.
							}
						}
					}
					const key = "key" in response ? response.key : undefined;
					if (key) {
						try {
							rpcTargetComponent(host)?.handleInput?.(key);
						} catch {
							// A throwing component handler must not kill the RPC loop.
						}
					}
					if (!closed) sendLines();
				}
			} finally {
				customCloseWaiters.delete(id);
			}
			if (!closed) return donePromise;
			const result = await donePromise;
			disposeRpcComponent(host.overlay);
			disposeRpcComponent(component);
			return result;
		},

		pasteToEditor(text: string): void {
			// Paste handling not supported in RPC mode - falls back to setEditorText
			this.setEditorText(text);
		},

		setEditorText(text: string): void {
			// Fire and forget - host can implement editor control
			output({
				type: "extension_ui_request",
				id: crypto.randomUUID(),
				method: "set_editor_text",
				text,
			} as RpcExtensionUIRequest);
		},

		getEditorText(): string {
			// Synchronous method can't wait for RPC response
			// Host should track editor state locally if needed
			return "";
		},

		async editor(title: string, prefill?: string): Promise<string | undefined> {
			const id = crypto.randomUUID();
			return new Promise((resolve, reject) => {
				pendingExtensionRequests.set(id, {
					resolve: (response: RpcExtensionUIResponse) => {
						if ("cancelled" in response && response.cancelled) {
							resolve(undefined);
						} else if ("value" in response) {
							resolve(response.value);
						} else {
							resolve(undefined);
						}
					},
					reject,
				});
				output({ type: "extension_ui_request", id, method: "editor", title, prefill } as RpcExtensionUIRequest);
			});
		},

		addAutocompleteProvider(): void {
			// Autocomplete provider composition is not supported in RPC mode
		},

		setEditorComponent(): void {
			// Custom editor components not supported in RPC mode
		},

		getEditorComponent() {
			// Custom editor components not supported in RPC mode
			return undefined;
		},

		get theme() {
			return theme;
		},

		getAllThemes() {
			return [];
		},

		getTheme(_name: string) {
			return undefined;
		},

		setTheme(_theme: string | Theme) {
			// Theme switching not supported in RPC mode
			return { success: false, error: "Theme switching not supported in RPC mode" };
		},

		getToolsExpanded() {
			// Tool expansion not supported in RPC mode - no TUI
			return false;
		},

		setToolsExpanded(_expanded: boolean) {
			// Tool expansion not supported in RPC mode - no TUI
		},
	});

	// Restores the engine settings saved in this session's file (set_engine
	// appends them as a custom entry), then refreshes tokenwing models and
	// re-selects the chat's saved model, so a prompt works after a harness
	// restart + switch_session without a new set_engine. The app's re-send
	// stays a safety net; a chat with no saved settings is left untouched.
	const restoreSavedEngineSettings = async (): Promise<void> => {
		if (!restoreTokenWingEngine(session.sessionId, session.sessionManager.getEntries())) return;
		try {
			// Bounded: a switch must not hang on an engine that never answers.
			await session.modelRuntime.refresh({
				allowNetwork: true,
				providers: ["tokenwing"],
				signal: AbortSignal.timeout(3000),
			});
			const saved = session.sessionManager.buildSessionContext().model;
			if (!saved || saved.provider !== "tokenwing") return;
			const model = session.modelRuntime
				.getAvailableSnapshot()
				.find((m) => m.provider === saved.provider && m.id === saved.modelId);
			if (model) await session.setModel(model);
		} catch {
			// Engine unreachable or model gone: the app's set_engine re-send fixes it.
		}
	};

	// A fork/clone is a new chat: the parent's saved binding copied into its
	// session file must not carry over (same conversation id would merge two
	// chats server-side). Clear in memory and append a null entry, which wins
	// over older entries on any later restore; the app's set_engine binds it.
	const clearForkedEngineBinding = (): void => {
		clearTokenWingEngine(session.sessionId);
		session.sessionManager.appendCustomEntry(tokenWingEngineEntryType, null);
	};

	// A reply in flight must never be aborted by switching chats underneath it:
	// the app queues cross-chat work itself and switches when the reply ends.
	const replyGuard = (): string | null => (session.isStreaming ? "A reply is in progress" : null);

	// The user message a reply belongs to: walk message ancestors until a user
	// message (auto-retry chains leave several assistant entries after it).
	const userPlaceOf = (entry: { id: string }): string | undefined => {
		const byId = new Map(session.sessionManager.getEntries().map((e) => [e.id, e] as const));
		let current = byId.get(entry.id);
		const seen = new Set<string>();
		while (current && !seen.has(current.id)) {
			seen.add(current.id);
			const place = nearestMessageAncestorId(byId, current);
			if (!place) return undefined;
			const placeEntry = byId.get(place);
			if (!placeEntry || placeEntry.type !== "message") return undefined;
			if (placeEntry.message.role === "user") return place;
			current = placeEntry;
		}
		return undefined;
	};

	/**
	 * The user entry of the turn [id] belongs to: the id itself for a user message, else its
	 * reply's user message. Undo RPCs accept either, so a version flip can name the flipped
	 * reply's entry directly.
	 */
	const turnEntryIdOf = (id: string): string => {
		const entry = session.sessionManager.getEntry(id);
		if (!entry) return id;
		if (entry.type === "message" && entry.message.role === "user") return id;
		return userPlaceOf(entry) ?? id;
	};

	const readChatMetaData = (): ChatMetaData => chatMetaFromEntries(session.sessionManager.getEntries());

	const chatMetaSnapshot = (): RpcChatMeta => {
		const entries = session.sessionManager.getEntries();
		const header = session.sessionManager.getHeader();
		let updatedAt = header?.timestamp ?? "";
		for (const entry of entries) {
			if (entry.timestamp > updatedAt) updatedAt = entry.timestamp;
		}
		return {
			title: session.sessionName,
			createdAt: header?.timestamp ?? entries[0]?.timestamp ?? updatedAt,
			updatedAt: updatedAt || new Date().toISOString(),
			...readChatMetaData(),
		};
	};

	// Move the leaf to the deepest shown message (the file's last entry is
	// often a hidden one, and the shown path is what the app displays).
	const restoreShownLeaf = (): void => {
		try {
			const path = shownMessagePath(session.sessionManager.getEntries());
			const deepest = path.at(-1);
			if (deepest && session.sessionManager.getLeafId() !== deepest.id) {
				session.sessionManager.branch(deepest.id);
				session.refreshContext();
			}
		} catch {
			// The shown path is guidance for the open view; the file itself is intact.
		}
	};

	// Half-reply writer: while a reply streams, append only what was added
	// since the last partial as a runmyai-partial delta (so the file grows
	// linearly), throttled to >= 4 KB added or >= 2 s elapsed, with one final
	// delta when the reply ends aborted/error or the process shuts down. The
	// context hook reads these back when the reply never landed.
	interface PartialTurn {
		text: string;
		thinking: string;
		writtenText: string;
		writtenThinking: string;
		seq: number;
		lastWriteAt: number;
	}

	let partialTurn: PartialTurn | undefined;

	const partialTextOf = (message: AssistantMessage): string =>
		message.content.map((block) => (block.type === "text" ? block.text : "")).join("");

	const partialThinkingOf = (message: AssistantMessage): string =>
		message.content.map((block) => (block.type === "thinking" ? block.thinking : "")).join("");

	const flushPartialTurn = (force: boolean): void => {
		const turn = partialTurn;
		if (!turn) return;
		const textDelta = turn.text.slice(turn.writtenText.length);
		const thinkingDelta = turn.thinking.slice(turn.writtenThinking.length);
		if (!textDelta && !thinkingDelta) return;
		if (!force) {
			const added = Buffer.byteLength(textDelta, "utf8") + Buffer.byteLength(thinkingDelta, "utf8");
			if (added < 4096 && Date.now() - turn.lastWriteAt < 2000) return;
		}
		try {
			session.sessionManager.appendCustomEntry("runmyai-partial", { seq: turn.seq, textDelta, thinkingDelta });
		} catch {
			// Partials are crash insurance only; a failed append must not fail the reply.
			return;
		}
		turn.seq++;
		turn.writtenText = turn.text;
		turn.writtenThinking = turn.thinking;
		turn.lastWriteAt = Date.now();
	};

	const trackPartialEvent = (event: AgentSessionEvent): void => {
		if (event.type === "agent_start") {
			partialTurn = undefined;
		} else if (event.type === "message_start" && event.message.role === "assistant" && partialTurn?.text) {
			// A new assistant message in the same run (tool turn): its partials start a new reply.
			partialTurn = undefined;
		} else if (event.type === "message_update" && event.message.role === "assistant") {
			partialTurn ??= {
				text: "",
				thinking: "",
				writtenText: "",
				writtenThinking: "",
				seq: 0,
				lastWriteAt: Date.now(),
			};
			const assistant = event.message as AssistantMessage;
			partialTurn.text = partialTextOf(assistant);
			partialTurn.thinking = partialThinkingOf(assistant);
			flushPartialTurn(false);
		} else if (event.type === "agent_end") {
			const turn = partialTurn;
			partialTurn = undefined;
			if (!turn) return;
			const lastAssistant = [...event.messages].reverse().find((m): m is AssistantMessage => m.role === "assistant");
			if (lastAssistant && (lastAssistant.stopReason === "error" || lastAssistant.stopReason === "aborted")) {
				partialTurn = turn;
				turn.text = partialTextOf(lastAssistant);
				turn.thinking = partialThinkingOf(lastAssistant);
				flushPartialTurn(true);
				partialTurn = undefined;
			}
		}
	};

	// Undo snapshots: before/after each tool execution (and at turn end) the tracked folders are snapshotted
	// into per-chat shadow repositories; each new commit is recorded as a runmyai-snapshot entry keyed by the
	// turn's user message and the step index. Nothing is taken while git is unavailable.
	const snapshotRepos = new Map<string, ShadowSnapshots>();
	let snapshotStep = 0;

	const latestUserEntryId = (): string | undefined => {
		const entries = session.sessionManager.getEntries();
		for (let i = entries.length - 1; i >= 0; i--) {
			const entry = entries[i];
			if (entry.type === "message" && entry.message.role === "user") return entry.id;
		}
		return undefined;
	};

	// Tracked folders, canonicalised (trailing slashes and symlinks
	// resolved) and deduped by identity: the same folder named three
	// ways is one folder with one repo, whatever order the list changes in.
	// A Chat-kind chat tracks exactly its own folder (never its extras).
	const snapshotFolders = (): string[] => {
		const meta = readChatMetaData();
		return undoTrackedFolders({
			cwd: session.sessionManager.getCwd(),
			mainFolder: meta.mainFolder,
			extraFolders: meta.extraFolders,
			kind: meta.kind,
		});
	};

	const undoRootFor = (chatId: string): string =>
		join(dirname(dirname(runtimeHost.services.agentDir)), "undo", chatId);

	const repoForFolder = (folder: string): ShadowSnapshots => {
		let repo = snapshotRepos.get(folder);
		if (!repo) {
			repo = new ShadowSnapshots(join(undoRootFor(session.sessionId), snapshotRepoName(folder)), folder);
			snapshotRepos.set(folder, repo);
		}
		return repo;
	};

	const takeSnapshots = (
		kind: "before" | "after" | "turn-end",
		step: number,
		toolCallId?: string,
		atOverride?: string,
	): void => {
		try {
			if (!undoGitAvailable()) return;
			const at = atOverride ?? latestUserEntryId();
			if (!at) return;
			const folders: Array<{ path: string; commit: string }> = [];
			const tracked = snapshotFolders();
			for (const folder of tracked) {
				// Named by the folder's identity, not its position: removing an
				// earlier folder must never hand its history to the next one.
				const repo = repoForFolder(folder);
				try {
					const result = repo.snapshot(kind);
					if (!result.deduped) folders.push({ path: folder, commit: result.commit });
				} catch (error) {
					console.error(
						`[undo] snapshot failed for ${folder}: ${error instanceof Error ? error.message : String(error)}`,
					);
				}
			}
			if (folders.length > 0) {
				session.sessionManager.appendCustomEntry("runmyai-snapshot", {
					at,
					step,
					kind,
					toolCallId: toolCallId ?? null,
					folders,
				});
			}
		} catch (error) {
			console.error(`[undo] snapshot failed: ${error instanceof Error ? error.message : String(error)}`);
		}
	};

	const trackSnapshotEvent = (event: AgentSessionEvent): void => {
		if (event.type === "agent_start") {
			snapshotStep = 0;
		} else if (event.type === "tool_execution_start") {
			takeSnapshots("before", snapshotStep, event.toolCallId);
		} else if (event.type === "tool_execution_end") {
			takeSnapshots("after", snapshotStep, event.toolCallId);
			snapshotStep++;
		} else if (event.type === "agent_end") {
			takeSnapshots("turn-end", snapshotStep);
			snapshotStep = 0;
			pruneUndoNow();
		}
	};

	// ---- Undo restores, outside backups and pruning (H14-T2) ----
	// The undo limit rides set_safety's optional undoLimitBytes (one
	// channel for the app's settings); default 2 GB for all chats' stores.
	let undoLimitBytes = 2_000_000_000;

	const chatBackupsDir = (): string | undefined => {
		const file = session.sessionManager.getSessionFile();
		return file ? join(dirname(file), "backups") : undefined;
	};

	const backupDirByChat = (): Map<string, string> => {
		const map = new Map<string, string>();
		const chatsRoot = join(dirname(dirname(runtimeHost.services.agentDir)), "chats");
		try {
			for (const kind of readdirSync(chatsRoot)) {
				for (const chatId of readdirSync(join(chatsRoot, kind))) {
					const dir = join(chatsRoot, kind, chatId, "backups");
					if (existsSync(dir)) map.set(chatId, dir);
				}
			}
		} catch {}
		return map;
	};

	const pruneUndoNow = (): void => {
		try {
			const undoRoot = join(dirname(dirname(runtimeHost.services.agentDir)), "undo");
			const removed = pruneUndoChats(scanUndoChats(undoRoot, backupDirByChat()), undoLimitBytes, session.sessionId);
			if (removed.length > 0) console.error(`[undo] pruned undo stores over the limit: ${removed.join(", ")}`);
		} catch (error) {
			console.error(`[undo] prune failed: ${error instanceof Error ? error.message : String(error)}`);
		}
	};

	interface SnapshotFolderRef {
		path: string;
		commit: string;
	}
	interface SnapshotRec {
		index: number;
		id: string;
		at: string;
		step: number;
		kind: string;
		folders: SnapshotFolderRef[];
	}
	const snapshotRecs = (): SnapshotRec[] => {
		const out: SnapshotRec[] = [];
		const entries = session.sessionManager.getEntries();
		entries.forEach((entry, index) => {
			if (entry.type !== "custom" || entry.customType !== "runmyai-snapshot") return;
			const data = entry.data as Record<string, unknown> | undefined;
			if (!data || typeof data !== "object") return;
			if (typeof data.at !== "string" || typeof data.step !== "number" || typeof data.kind !== "string") return;
			if (!Array.isArray(data.folders)) return;
			const folders: SnapshotFolderRef[] = [];
			for (const f of data.folders as Array<Record<string, unknown>>) {
				if (f && typeof f.path === "string" && typeof f.commit === "string") {
					folders.push({ path: canonicalFolderPath(f.path), commit: f.commit });
				}
			}
			out.push({ index, id: entry.id, at: data.at, step: data.step, kind: data.kind, folders });
		});
		return out;
	};

	const userTurnIds = (): string[] =>
		session.sessionManager
			.getEntries()
			.filter((e) => e.type === "message" && e.message.role === "user")
			.map((e) => e.id);

	/** jobId -> the user entry of the turn that started it (the user entry before its runmyai-job entry). */
	const jobTurnById = (): Map<string, string> => {
		const map = new Map<string, string>();
		let latestUser: string | undefined;
		for (const entry of session.sessionManager.getEntries()) {
			if (entry.type === "message" && entry.message.role === "user") latestUser = entry.id;
			if (entry.type === "custom" && entry.customType === "runmyai-job" && latestUser) {
				const data = entry.data as Record<string, unknown> | undefined;
				if (data && typeof data.jobId === "string") map.set(data.jobId, latestUser);
			}
		}
		return map;
	};

	const folderTimeline = (recs: SnapshotRec[], folder: string) =>
		recs.flatMap((r) => {
			const f = r.folders.find((x) => x.path === folder);
			return f ? [{ index: r.index, at: r.at, step: r.step, kind: r.kind, commit: f.commit }] : [];
		});

	const turnCommits = (
		recs: SnapshotRec[],
		folder: string,
		at: string,
	): { before?: string; after?: string } | undefined => {
		const full = folderTimeline(recs, folder);
		const mine = full.filter((x) => x.at === at);
		if (mine.length === 0) return undefined;
		const beforeEntry = mine.find((x) => x.kind === "before");
		const before = beforeEntry?.commit ?? [...full].reverse().find((x) => x.index < mine[0].index)?.commit;
		return { before, after: mine.at(-1)!.commit };
	};

	const stepCommits = (
		recs: SnapshotRec[],
		folder: string,
		at: string,
		step: number,
	): { before?: string; after?: string } => {
		const full = folderTimeline(recs, folder);
		const beforeEntry = full.find((x) => x.at === at && x.step === step && x.kind === "before");
		const afterEntry = full.find((x) => x.at === at && x.step === step && x.kind === "after");
		const bound = afterEntry?.index ?? full.find((x) => x.at === at)?.index ?? Number.POSITIVE_INFINITY;
		const before = beforeEntry?.commit ?? [...full].reverse().find((x) => x.index < bound)?.commit;
		return { before, after: afterEntry?.commit ?? before };
	};

	const recordUndo = (files: string[]): void => {
		if (files.length > 0) session.sessionManager.appendCustomEntry("runmyai-undo", { files });
	};

	const canonicalFilePath = (path: string): string => join(canonicalFolderPath(dirname(path)), basename(path));

	const folderOfFile = (absCanonical: string): string | undefined =>
		snapshotFolders()
			.filter((f) => isPathWithin(f, absCanonical))
			.sort((a, b) => b.length - a.length)[0];

	runtimeHost.setRebindSession(async () => {
		await rebindSession();
		// stderr, never stdout: stdout carries the RPC protocol.
		writeDiagnosticsToStderr(runtimeHost.takeUnreportedDiagnostics());
	});

	const rebindSession = async (): Promise<void> => {
		const previousJobSessionId = session.sessionId;
		session = runtimeHost.session;
		partialTurn = undefined;
		snapshotRepos.clear();
		snapshotStep = 0;
		// Background jobs: point the registry at the live session (notices,
		// job entries, spool paths). The previous session's handle is dropped.
		if (previousJobSessionId && previousJobSessionId !== session.sessionId) {
			jobRegistry.unregisterSession(previousJobSessionId);
		}
		jobRegistry.registerSession({
			sessionId: session.sessionId,
			getSessionFile: () => session.sessionManager.getSessionFile() ?? null,
			getCwd: () => session.sessionManager.getCwd(),
			getProjectRoots: () => {
				const meta = readChatMetaData();
				return projectRootsFor({
					cwd: session.sessionManager.getCwd(),
					mainFolder: meta.mainFolder,
					extraFolders: meta.extraFolders,
					chatKind: meta.kind,
				});
			},
			isStreaming: () => session.isStreaming,
			appendJobEntry: (data) => {
				session.sessionManager.appendCustomEntry("runmyai-job", data);
			},
			sendNotice: (content, opts) =>
				session.sendCustomMessage(
					{ customType: "runmyai-job-notice", content, display: false, details: { noticeIds: opts.noticeIds } },
					{ deliverAs: opts.deliverAs, triggerTurn: opts.triggerTurn },
				),
		});
		// Subscribe before binding so events emitted by session_start handlers (e.g. appended entries) reach the client.
		unsubscribe?.();
		unsubscribeBackpressure?.();
		unsubscribe = session.subscribe((event) => {
			trackPartialEvent(event);
			trackSnapshotEvent(event);
			const jsonEvent = toJsonEvent(event);
			if (
				event.type === "tool_execution_start" ||
				event.type === "tool_execution_update" ||
				event.type === "tool_execution_end"
			) {
				output({
					...jsonEvent,
					toolLabel: session.getToolDefinition(event.toolName)?.label ?? event.toolName,
				});
			} else {
				output(jsonEvent);
			}
			if (event.type === "agent_settled") {
				checkShutdownRequested();
			}
			if (event.type === "agent_end") {
				const stuck = session.consumeStuckStop();
				if (stuck) output({ type: "runmyai_stuck", reason: stuck.reason, text: stuck.text });
			}
		});
		unsubscribeBackpressure = session.agent.subscribe(async () => {
			await waitForRawStdoutBackpressure();
		});
		await session.bindExtensions({
			uiContext: createExtensionUIContext(),
			mode: "rpc",
			commandContextActions: {
				waitForIdle: () => session.waitForIdle(),
				newSession: async (options) => runtimeHost.newSession(options),
				fork: async (entryId, forkOptions) => {
					const result = await runtimeHost.fork(entryId, forkOptions);
					return { cancelled: result.cancelled };
				},
				navigateTree: async (targetId, options) => {
					const result = await session.navigateTree(targetId, {
						summarize: options?.summarize,
						customInstructions: options?.customInstructions,
						replaceInstructions: options?.replaceInstructions,
						label: options?.label,
					});
					return { cancelled: result.cancelled };
				},
				switchSession: async (sessionPath, options) => {
					return runtimeHost.switchSession(sessionPath, options);
				},
				reload: async () => {
					await session.reload();
				},
			},
			shutdownHandler: () => {
				shutdownRequested = true;
				// An idle session has no command response or agent_settled left to check the flag.
				// Check on the next tick so the requesting handler finishes first.
				setImmediate(checkShutdownRequested);
			},
			onError: (err) => {
				output({ type: "extension_error", extensionPath: err.extensionPath, event: err.event, error: err.error });
			},
		});
		await restoreSavedEngineSettings();
		restoreShownLeaf();
		pruneUndoNow();
	};

	const registerSignalHandlers = (): void => {
		const signals: NodeJS.Signals[] = ["SIGTERM", "SIGHUP"];

		for (const signal of signals) {
			const exitCode = signal === "SIGHUP" ? 129 : 143;
			// Handlers stay registered until exit: without one, a signal during shutdown would kill
			// the process before dispose() finishes (for example a pending MCP token refresh).
			process.on(signal, () => {
				signalCount++;
				killTrackedDetachedChildren();
				if (!shuttingDown) {
					void shutdown(exitCode, signal);
				} else if (signalCount > 1) {
					// Process managers often close stdin and send SIGTERM together, so one signal
					// during shutdown is not a request to skip cleanup; a repeated one is.
					process.exit(exitCode);
				}
			});
		}
	};

	// Forward TokenWing engine progress/timings to the client as RPC events.
	const unsubscribeEngineEvents = onTokenWingEngineEvent((event) => {
		output(event);
	});

	// Background jobs: helper events become RPC events; the registry (core/jobs)
	// is shared with the bash/job tools and delivers notices into sessions.
	const jobRegistry = getJobRegistry();
	jobRegistry.setRpcEventSink((event) => output(event));
	void jobRegistry.start();

	await rebindSession();
	registerSignalHandlers();

	// Handle a single command
	const handleCommand = async (command: RpcCommand): Promise<RpcResponse | undefined> => {
		const id = command.id;

		switch (command.type) {
			// =================================================================
			// Prompting
			// =================================================================

			case "prompt": {
				if (command.atEntryId) {
					const guard = replyGuard();
					if (guard) return error(id, "prompt", guard);
					const target = session.sessionManager.getEntry(command.atEntryId);
					if (!target) return error(id, "prompt", `Entry not found: ${command.atEntryId}`);
					if (target.type !== "message" || target.message.role !== "user") {
						return error(id, "prompt", "atEntryId must name a user message");
					}
					const byId = new Map(session.sessionManager.getEntries().map((e) => [e.id, e] as const));
					const place = nearestMessageAncestorId(byId, target);
					if (place) session.sessionManager.branch(place);
					else session.sessionManager.resetLeaf();
					session.refreshContext();
				}
				// Start prompt handling immediately, but emit the authoritative response only after
				// prompt preflight succeeds. Queued and immediately handled prompts also count as success.
				let preflightSucceeded = false;
				// Extension commands run inside prompt(); defer shutdown requests until it settles.
				activeCommands++;
				// Pending job notices ride along ahead of this message.
				void jobRegistry.flushNextTurn(session.sessionId);
				void session
					.prompt(command.message ?? "", {
						images: command.images,
						content: command.content,
						streamingBehavior: command.streamingBehavior,
						source: "rpc",
						preflightResult: (disposition) => {
							preflightSucceeded = true;
							output(success(id, "prompt", { disposition }));
						},
					})
					.catch((e) => {
						if (!preflightSucceeded) {
							output(error(id, "prompt", e.message));
						}
					})
					.finally(() => {
						activeCommands--;
						checkShutdownRequested();
					});
				return undefined;
			}

			case "steer": {
				const disposition = await session.steer(command.message, command.images, { source: "rpc" });
				return success(id, "steer", { disposition });
			}

			case "follow_up": {
				const disposition = await session.followUp(command.message, command.images, { source: "rpc" });
				return success(id, "follow_up", { disposition });
			}

			case "abort": {
				// Stop is a normal stop even while a custom screen waits for the
				// user: close the screens (with their closed message) first.
				cancelOpenCustomScreens();
				await session.abort();
				return success(id, "abort");
			}

			case "clear_queue": {
				return success(id, "clear_queue", session.clearQueue());
			}

			case "new_session": {
				const guard = replyGuard();
				if (guard) return error(id, "new_session", guard);
				const result = await runtimeHost.newSession({
					parentSession: command.parentSession,
					cwdOverride: command.cwd,
					sessionPath: command.sessionPath,
					id: command.sessionId,
					pcId: command.pcId,
				});
				return success(id, "new_session", result);
			}

			case "open_session": {
				const guard = replyGuard();
				if (guard) return error(id, "open_session", guard);
				let repaired: { droppedLines: number; synthesizedHeader: boolean };
				try {
					repaired = repairSessionFile(command.path, {
						fallbackId: basename(dirname(command.path)),
						fallbackCwd: command.cwd ?? dirname(command.path),
					});
				} catch (e) {
					return error(id, "open_session", e instanceof Error ? e.message : String(e));
				}
				const result = await runtimeHost.switchSession(
					command.path,
					command.cwd ? { cwdOverride: command.cwd } : undefined,
				);
				return success(id, "open_session", { cancelled: result.cancelled, sessionId: session.sessionId, repaired });
			}

			case "set_chat_meta": {
				const patch = command.patch;
				if (patch.pin !== undefined && patch.pin !== null && !Number.isInteger(patch.pin)) {
					return error(id, "set_chat_meta", "set_chat_meta pin must be an integer or null");
				}
				if (patch.sort !== undefined && patch.sort !== null && !Number.isFinite(patch.sort)) {
					return error(id, "set_chat_meta", "set_chat_meta sort must be a number or null");
				}
				if (patch.archived !== undefined && typeof patch.archived !== "boolean") {
					return error(id, "set_chat_meta", "set_chat_meta archived must be a boolean");
				}
				if (patch.kind !== undefined && patch.kind !== "chat" && patch.kind !== "code") {
					return error(id, "set_chat_meta", 'set_chat_meta kind must be "chat" or "code"');
				}
				if (
					patch.modelFileId !== undefined &&
					patch.modelFileId !== null &&
					typeof patch.modelFileId !== "string"
				) {
					return error(id, "set_chat_meta", "set_chat_meta modelFileId must be a string or null");
				}
				if (
					patch.contextLength !== undefined &&
					patch.contextLength !== null &&
					!(Number.isInteger(patch.contextLength) && patch.contextLength > 0)
				) {
					return error(id, "set_chat_meta", "set_chat_meta contextLength must be a positive integer or null");
				}
				if (patch.title !== undefined && typeof patch.title !== "string") {
					return error(id, "set_chat_meta", "set_chat_meta title must be a string");
				}
				if (patch.mainFolder !== undefined && patch.mainFolder !== null && typeof patch.mainFolder !== "string") {
					return error(id, "set_chat_meta", "set_chat_meta mainFolder must be a string or null");
				}
				if (typeof patch.mainFolder === "string" && !isAbsolute(patch.mainFolder)) {
					return error(id, "set_chat_meta", "set_chat_meta mainFolder must be an absolute path or null");
				}
				if (
					patch.extraFolders !== undefined &&
					(!Array.isArray(patch.extraFolders) || patch.extraFolders.some((f) => typeof f !== "string"))
				) {
					return error(id, "set_chat_meta", "set_chat_meta extraFolders must be a list of strings");
				}
				if (Array.isArray(patch.extraFolders) && patch.extraFolders.some((f) => !isAbsolute(f))) {
					return error(id, "set_chat_meta", "set_chat_meta extraFolders must be absolute paths");
				}
				if (
					patch.allowedReads !== undefined &&
					(!Array.isArray(patch.allowedReads) || patch.allowedReads.some((f) => typeof f !== "string"))
				) {
					return error(id, "set_chat_meta", "set_chat_meta allowedReads must be a list of strings");
				}
				if (Array.isArray(patch.allowedReads) && patch.allowedReads.some((f) => !isAbsolute(f))) {
					return error(id, "set_chat_meta", "set_chat_meta allowedReads must be absolute paths");
				}
				if (patch.bookmark) {
					if (!session.sessionManager.getEntry(patch.bookmark.entryId)) {
						return error(id, "set_chat_meta", `Entry not found: ${patch.bookmark.entryId}`);
					}
					session.sessionManager.appendLabelChange(
						patch.bookmark.entryId,
						patch.bookmark.value ? "bookmark" : undefined,
					);
				}
				const current = readChatMetaData();
				const next = { ...current };
				if (patch.pin !== undefined) next.pin = patch.pin;
				if (patch.archived !== undefined) next.archivedAt = patch.archived ? new Date().toISOString() : null;
				if (patch.sort !== undefined) next.sort = patch.sort;
				if (patch.kind !== undefined) next.kind = patch.kind;
				if (patch.modelFileId !== undefined) next.modelFileId = patch.modelFileId;
				if (patch.contextLength !== undefined) next.contextLength = patch.contextLength;
				if (patch.mainFolder !== undefined) next.mainFolder = patch.mainFolder;
				if (patch.extraFolders !== undefined) next.extraFolders = [...patch.extraFolders];
				if (patch.allowedReads !== undefined) next.allowedReads = [...new Set(patch.allowedReads)];
				const changed =
					next.kind !== current.kind ||
					next.pin !== current.pin ||
					next.archivedAt !== current.archivedAt ||
					next.sort !== current.sort ||
					next.modelFileId !== current.modelFileId ||
					next.contextLength !== current.contextLength ||
					next.mainFolder !== current.mainFolder ||
					next.extraFolders.length !== current.extraFolders.length ||
					next.extraFolders.some((f, i) => f !== current.extraFolders[i]) ||
					next.allowedReads.length !== current.allowedReads.length ||
					next.allowedReads.some((f, i) => f !== current.allowedReads[i]);
				if (changed) session.sessionManager.appendCustomEntry("runmyai-chat", { ...next });
				if (patch.title !== undefined) session.setSessionName(patch.title);
				return success(id, "set_chat_meta", { chat: chatMetaSnapshot() });
			}

			case "get_chat_meta": {
				return success(id, "get_chat_meta", { chat: chatMetaSnapshot() });
			}

			case "folder_moved": {
				// The app picked a new main folder for this chat (the old one was moved or
				// deleted): leave the line as a custom entry for the next model call to fold
				// in (tokenwing's context_with_system), never as part of a user message.
				if (typeof command.path !== "string" || !isAbsolute(command.path)) {
					return error(id, "folder_moved", "folder_moved path must be an absolute path");
				}
				const entryId = session.sessionManager.appendCustomEntry("runmyai-folder-moved", { path: command.path });
				return success(id, "folder_moved", { entryId });
			}

			case "register_branch": {
				if (!session.sessionManager.getEntry(command.entryId)) {
					return error(id, "register_branch", `Entry not found: ${command.entryId}`);
				}
				if (!command.conversationId?.trim()) {
					return error(id, "register_branch", "register_branch requires a non-empty conversationId");
				}
				const entries = session.sessionManager.getEntries();
				const latest = [...entries].reverse().find((e) => e.type === "custom" && e.customType === "runmyai-branch");
				const latestData =
					latest?.type === "custom" ? (latest.data as { at?: unknown; convId?: unknown } | undefined) : undefined;
				if (latestData?.at !== command.entryId || latestData?.convId !== command.conversationId) {
					session.sessionManager.appendCustomEntry("runmyai-branch", {
						at: command.entryId,
						convId: command.conversationId,
						forkedFrom: command.forkedFrom ?? null,
					});
				}
				return success(id, "register_branch");
			}

			case "select_version": {
				const guard = replyGuard();
				if (guard) return error(id, "select_version", guard);
				const entry = session.sessionManager.getEntry(command.entryId);
				if (!entry) return error(id, "select_version", `Entry not found: ${command.entryId}`);
				const byId = new Map(session.sessionManager.getEntries().map((e) => [e.id, e] as const));
				const parent = nearestMessageAncestorId(byId, entry);
				session.sessionManager.appendCustomEntry("runmyai-shown", { parent, child: command.entryId });
				const path = shownMessagePath(session.sessionManager.getEntries());
				const deepest = path.at(-1);
				if (deepest) session.sessionManager.branch(deepest.id);
				session.refreshContext();
				return success(id, "select_version", {
					leafId: deepest?.id ?? null,
					pathEntryIds: path.map((e) => e.id),
				});
			}

			case "regenerate": {
				const guard = replyGuard();
				if (guard) return error(id, "regenerate", guard);
				const entry = session.sessionManager.getEntry(command.entryId);
				if (!entry) return error(id, "regenerate", `Entry not found: ${command.entryId}`);
				if (entry.type !== "message" || entry.message.role !== "assistant") {
					return error(id, "regenerate", "regenerate needs an assistant message");
				}
				const userEntryId = userPlaceOf(entry);
				if (!userEntryId) {
					return error(id, "regenerate", "regenerate needs an assistant message whose parent is a user message");
				}
				session.sessionManager.branch(userEntryId);
				session.refreshContext();
				// Answer once the turn has started, like prompt; later failures arrive as events.
				let preflightSucceeded = false;
				activeCommands++;
				void session
					.continueTurn({
						preflightResult: () => {
							preflightSucceeded = true;
							output(success(id, "regenerate"));
						},
					})
					.catch((e) => {
						if (!preflightSucceeded) {
							output(error(id, "regenerate", e instanceof Error ? e.message : String(e)));
						}
					})
					.finally(() => {
						activeCommands--;
						checkShutdownRequested();
					});
				return undefined;
			}

			case "retry": {
				const guard = replyGuard();
				if (guard) return error(id, "retry", guard);
				const entry = session.sessionManager.getEntry(command.entryId);
				if (!entry) return error(id, "retry", `Entry not found: ${command.entryId}`);
				if (
					entry.type !== "message" ||
					entry.message.role !== "assistant" ||
					(entry.message.stopReason !== "error" && entry.message.stopReason !== "aborted")
				) {
					return error(id, "retry", "retry needs a failed assistant message");
				}
				const userEntryId = userPlaceOf(entry);
				if (!userEntryId) {
					return error(id, "retry", "retry needs an assistant message whose parent is a user message");
				}
				session.sessionManager.branch(userEntryId);
				session.refreshContext();
				// Answer once the turn has started, like prompt; the shown-version
				// entry is appended when the turn ends, failures before that as an error.
				let preflightSucceeded = false;
				activeCommands++;
				void session
					.continueTurn({
						preflightResult: () => {
							preflightSucceeded = true;
							output(success(id, "retry"));
						},
					})
					.then(() => {
						const fresh = [...session.sessionManager.getEntries()]
							.reverse()
							.find((e) => e.type === "message" && e.message.role === "assistant");
						if (fresh) {
							session.sessionManager.appendCustomEntry("runmyai-shown", {
								parent: userEntryId,
								child: fresh.id,
							});
						}
					})
					.catch((e) => {
						if (!preflightSucceeded) {
							output(error(id, "retry", e instanceof Error ? e.message : String(e)));
						}
					})
					.finally(() => {
						activeCommands--;
						checkShutdownRequested();
					});
				return undefined;
			}

			case "snapshot_changes": {
				if (!session.sessionManager.getEntry(command.at)) {
					return error(id, "snapshot_changes", `Entry not found: ${command.at}`);
				}
				try {
					const at = turnEntryIdOf(command.at);
					const changes: RpcFileChange[] = [];
					const recs = snapshotRecs();
					for (const folder of snapshotFolders()) {
						const repo = repoForFolder(folder);
						const range =
							command.step !== undefined
								? stepCommits(recs, folder, at, command.step)
								: turnCommits(recs, folder, at);
						if (!range?.before || !range.after) continue;
						if (!repo.hasCommit(range.before) || !repo.hasCommit(range.after)) continue;
						for (const change of repo.diffEntries(range.before, range.after)) {
							const entry: RpcFileChange = {
								path: join(folder, ...change.path.split("/")),
								kind: change.kind,
							};
							const diff = repo.diffText(range.before, range.after, change.path);
							if (diff) entry.diff = truncateHead(diff).content;
							changes.push(entry);
						}
					}
					const backupDir = chatBackupsDir();
					if (backupDir) {
						const jobs = jobTurnById();
						const seenOutside = new Set<string>();
						for (const line of readManifest(backupDir)) {
							if (jobs.get(line.jobId) !== at || seenOutside.has(line.path)) continue;
							seenOutside.add(line.path);
							const diff =
								line.existed && line.backup
									? diffNoIndex(join(backupDir, line.backup), line.path)
									: !line.existed
										? diffNoIndex(null, line.path)
										: undefined;
							changes.push({
								path: line.path,
								kind: line.existed ? "modified" : "added",
								...(diff ? { diff: truncateHead(diff).content } : {}),
							});
						}
					}
					changes.sort((a, b) => a.path.localeCompare(b.path));
					return success(id, "snapshot_changes", { changes });
				} catch (e) {
					return error(id, "snapshot_changes", e instanceof Error ? e.message : String(e));
				}
			}

			case "undo_file": {
				const guard = replyGuard();
				if (guard) return error(id, "undo_file", guard);
				if (!session.sessionManager.getEntry(command.at)) {
					return error(id, "undo_file", `Entry not found: ${command.at}`);
				}
				if (!isAbsolute(command.path)) {
					return error(id, "undo_file", "undo_file path must be absolute");
				}
				try {
					const target = canonicalFilePath(command.path);
					const folder = folderOfFile(target);
					if (folder) {
						const rel = relative(folder, target).split(sep).join("/");
						const repo = repoForFolder(folder);
						const range = stepCommits(snapshotRecs(), folder, turnEntryIdOf(command.at), command.step);
						if (!range.before || !repo.hasCommit(range.before)) {
							return error(id, "undo_file", "no snapshot for this step (it may have been pruned)");
						}
						const changed =
							range.after && repo.hasCommit(range.after)
								? repo.diffEntries(range.before, range.after).map((c) => c.path)
								: [];
						if (!changed.includes(rel)) {
							return error(id, "undo_file", "this file was not changed in this step");
						}
						const status = restoreSnapshotPath(repo, range.before, rel);
						if (status === "refused") {
							return error(id, "undo_file", "undo_file refused: the file is over the 2 MB undo limit");
						}
						recordUndo([target]);
						return success(id, "undo_file");
					}
					const backupDir = chatBackupsDir();
					const jobs = jobTurnById();
					const line = backupDir
						? readManifest(backupDir).find(
								(l) => jobs.get(l.jobId) === turnEntryIdOf(command.at) && canonicalFilePath(l.path) === target,
							)
						: undefined;
					if (!line || !backupDir) {
						return error(
							id,
							"undo_file",
							"this file is not in the chat's folders and was not changed by this turn's jobs",
						);
					}
					if (restoreOutsideLine(line, backupDir) === "refused") {
						return error(
							id,
							"undo_file",
							"undo_file refused: the file was not backed up or is over the 2 MB undo limit",
						);
					}
					recordUndo([target]);
					return success(id, "undo_file");
				} catch (e) {
					return error(id, "undo_file", e instanceof Error ? e.message : String(e));
				}
			}

			case "restore_to": {
				const guard = replyGuard();
				if (guard) return error(id, "restore_to", guard);
				if (!session.sessionManager.getEntry(command.at)) {
					return error(id, "restore_to", `Entry not found: ${command.at}`);
				}
				const turns = userTurnIds();
				const atIdx = turns.indexOf(turnEntryIdOf(command.at));
				if (atIdx < 0) {
					return error(id, "restore_to", "restore_to at must be a user message");
				}
				try {
					// Targets are resolved before any pre-flip snapshot is taken.
					const recsBefore = snapshotRecs();
					const targets = new Map<string, string | undefined>();
					for (const folder of snapshotFolders()) {
						const range = turnCommits(recsBefore, folder, turnEntryIdOf(command.at));
						targets.set(folder, command.phase === "before-turn" ? range?.before : range?.after);
					}
					if (command.phase === "after-turn") {
						// Before switching, snapshot the current tree as the current
						// version's turn-end: the user's own edits since are kept
						// with the version they belong to (flipping back is redo).
						const shown = shownMessagePath(session.sessionManager.getEntries());
						const deepest = shown.at(-1);
						const shownUser = deepest ? userPlaceOf(deepest) : undefined;
						if (shownUser) {
							const stepCount = recsBefore.filter((r) => r.at === shownUser && r.kind === "after").length;
							takeSnapshots("turn-end", stepCount, undefined, shownUser);
						}
					}
					const restored: string[] = [];
					const recsNow = snapshotRecs();
					for (const folder of snapshotFolders()) {
						const target = targets.get(folder);
						if (!target) continue;
						const repo = repoForFolder(folder);
						if (!repo.hasCommit(target)) continue;
						const latest = folderTimeline(recsNow, folder).at(-1)?.commit ?? repo.lastCommit();
						if (!latest || !repo.hasCommit(latest)) continue;
						for (const change of repo.diffEntries(target, latest)) {
							const status = restoreSnapshotPath(repo, target, change.path);
							if (status === "restored" || status === "deleted") {
								restored.push(join(folder, ...change.path.split("/")));
							}
						}
					}
					const backupDir = chatBackupsDir();
					if (backupDir) {
						const jobs = jobTurnById();
						const minTurn = command.phase === "before-turn" ? atIdx : atIdx + 1;
						const chosen = new Map<string, ManifestLine>();
						for (const line of readManifest(backupDir)) {
							const turnId = jobs.get(line.jobId);
							if (!turnId || turns.indexOf(turnId) < minTurn) continue;
							const key = canonicalFilePath(line.path);
							if (!chosen.has(key)) chosen.set(key, line);
						}
						for (const [abs, line] of chosen) {
							const status = restoreOutsideLine(line, backupDir);
							if (status === "restored" || status === "deleted") restored.push(abs);
						}
					}
					recordUndo([...new Set(restored)]);
					return success(id, "restore_to");
				} catch (e) {
					return error(id, "restore_to", e instanceof Error ? e.message : String(e));
				}
			}

			case "files_changed_since": {
				const entry = session.sessionManager.getEntry(command.at);
				if (!entry) {
					return error(id, "files_changed_since", `Entry not found: ${command.at}`);
				}
				try {
					const entries = session.sessionManager.getEntries();
					const atIndex = entries.findIndex((e) => e.id === turnEntryIdOf(command.at));
					let changed = snapshotRecs().some((r) => r.index > atIndex);
					const backupDir = chatBackupsDir();
					if (!changed && backupDir) {
						const turns = userTurnIds();
						const atIdx = turns.indexOf(turnEntryIdOf(command.at));
						if (atIdx >= 0) {
							const jobs = jobTurnById();
							changed = readManifest(backupDir).some((l) => {
								const turnId = jobs.get(l.jobId);
								return turnId !== undefined && turns.indexOf(turnId) >= atIdx;
							});
						}
					}
					return success(id, "files_changed_since", { changed });
				} catch (e) {
					return error(id, "files_changed_since", e instanceof Error ? e.message : String(e));
				}
			}

			case "delete_chat_files": {
				if (
					!command.chatId?.trim() ||
					!/^[A-Za-z0-9._-]+$/.test(command.chatId) ||
					command.chatId === "." ||
					command.chatId === ".."
				) {
					return error(id, "delete_chat_files", "delete_chat_files requires a chatId");
				}
				if (command.chatId === session.sessionId) {
					return error(id, "delete_chat_files", "the open chat cannot be deleted this way");
				}
				try {
					rmSync(join(dirname(dirname(runtimeHost.services.agentDir)), "undo", command.chatId), {
						recursive: true,
						force: true,
					});
					const backups = backupDirByChat().get(command.chatId);
					if (backups) rmSync(backups, { recursive: true, force: true });
					return success(id, "delete_chat_files");
				} catch (e) {
					return error(id, "delete_chat_files", e instanceof Error ? e.message : String(e));
				}
			}

			// =================================================================
			// State
			// =================================================================

			case "get_state": {
				const state: RpcSessionState = {
					model: session.model,
					thinkingLevel: session.thinkingLevel,
					isStreaming: session.isStreaming,
					isCompacting: session.isCompacting,
					steeringMode: session.steeringMode,
					followUpMode: session.followUpMode,
					sessionFile: session.sessionFile,
					sessionId: session.sessionId,
					sessionName: session.sessionName,
					autoCompactionEnabled: session.autoCompactionEnabled,
					messageCount: session.messages.length,
					pendingMessageCount: session.pendingMessageCount,
				};
				return success(id, "get_state", state);
			}

			// =================================================================
			// Model
			// =================================================================

			case "set_model": {
				const models = session.modelRuntime.getAvailableSnapshot();
				const model = models.find((m) => m.provider === command.provider && m.id === command.modelId);
				if (!model) {
					return error(id, "set_model", `Model not found: ${command.provider}/${command.modelId}`);
				}
				// Re-selecting the current model is a no-op: setModel appends a model-change entry to the chat file,
				// and the app re-sends set_model with every send.
				if (session.model?.provider !== model.provider || session.model?.id !== model.id) {
					await session.setModel(model);
				}
				return success(id, "set_model", model);
			}

			case "cycle_model": {
				const result = await session.cycleModel();
				if (!result) {
					return success(id, "cycle_model", null);
				}
				return success(id, "cycle_model", result);
			}

			case "get_available_models": {
				const models = session.modelRuntime.getAvailableSnapshot();
				return success(id, "get_available_models", { models });
			}

			// =================================================================
			// Thinking
			// =================================================================

			case "set_thinking_level": {
				session.setThinkingLevel(command.level);
				return success(id, "set_thinking_level");
			}

			case "cycle_thinking_level": {
				const level = session.cycleThinkingLevel();
				if (!level) {
					return success(id, "cycle_thinking_level", null);
				}
				return success(id, "cycle_thinking_level", { level });
			}

			case "get_available_thinking_levels": {
				const levels = session.getAvailableThinkingLevels();
				return success(id, "get_available_thinking_levels", { levels });
			}

			// =================================================================
			// Queue Modes
			// =================================================================

			case "set_steering_mode": {
				session.setSteeringMode(command.mode);
				return success(id, "set_steering_mode");
			}

			case "set_follow_up_mode": {
				session.setFollowUpMode(command.mode);
				return success(id, "set_follow_up_mode");
			}

			// =================================================================
			// Compaction
			// =================================================================

			case "compact": {
				const result = await session.compact(command.customInstructions);
				return success(id, "compact", result);
			}

			case "set_auto_compaction": {
				session.setAutoCompactionEnabled(command.enabled);
				return success(id, "set_auto_compaction");
			}

			// =================================================================
			// Retry
			// =================================================================

			case "set_auto_retry": {
				session.setAutoRetryEnabled(command.enabled);
				return success(id, "set_auto_retry");
			}

			case "abort_retry": {
				session.abortRetry();
				return success(id, "abort_retry");
			}

			// =================================================================
			// Bash
			// =================================================================

			case "bash": {
				const eventResult = await session.extensionRunner.emitUserBash({
					type: "user_bash",
					command: command.command,
					excludeFromContext: command.excludeFromContext ?? false,
					cwd: session.sessionManager.getCwd(),
				});

				if (eventResult?.result) {
					session.recordBashResult(command.command, eventResult.result, {
						excludeFromContext: command.excludeFromContext,
					});
					return success(id, "bash", eventResult.result);
				}

				const result = await session.executeBash(command.command, undefined, {
					excludeFromContext: command.excludeFromContext,
					id,
					operations: eventResult?.operations,
				});
				return success(id, "bash", result);
			}

			case "abort_bash": {
				session.abortBash();
				return success(id, "abort_bash");
			}

			// =================================================================
			// Session
			// =================================================================

			case "get_session_stats": {
				const stats = session.getSessionStats();
				return success(id, "get_session_stats", stats);
			}

			case "export_html": {
				const path = await session.exportToHtml(command.outputPath);
				return success(id, "export_html", { path });
			}

			case "switch_session": {
				const guard = replyGuard();
				if (guard) return error(id, "switch_session", guard);
				const result = await runtimeHost.switchSession(command.sessionPath);
				return success(id, "switch_session", result);
			}

			case "fork": {
				const guard = replyGuard();
				if (guard) return error(id, "fork", guard);
				const result = await runtimeHost.fork(command.entryId);
				if (!result.cancelled) clearForkedEngineBinding();
				return success(id, "fork", { text: result.selectedText, cancelled: result.cancelled });
			}

			case "clone": {
				const guard = replyGuard();
				if (guard) return error(id, "clone", guard);
				const leafId = session.sessionManager.getLeafId();
				if (!leafId) {
					return error(id, "clone", "Cannot clone session: no current entry selected");
				}
				const result = await runtimeHost.fork(leafId, { position: "at" });
				if (!result.cancelled) clearForkedEngineBinding();
				return success(id, "clone", { cancelled: result.cancelled });
			}

			case "get_fork_messages": {
				const messages = session.getUserMessagesForForking();
				return success(id, "get_fork_messages", { messages });
			}

			case "get_entries": {
				const sessionManager = session.sessionManager;
				let entries = sessionManager.getEntries();
				if (command.since !== undefined) {
					const sinceIndex = entries.findIndex((e) => e.id === command.since);
					if (sinceIndex === -1) {
						return error(id, "get_entries", `Entry not found: ${command.since}`);
					}
					entries = entries.slice(sinceIndex + 1);
				}
				return success(id, "get_entries", { entries, leafId: sessionManager.getLeafId() });
			}

			case "get_tree": {
				const sessionManager = session.sessionManager;
				return success(id, "get_tree", { tree: sessionManager.getTree(), leafId: sessionManager.getLeafId() });
			}

			case "get_last_assistant_text": {
				const text = session.getLastAssistantText();
				return success(id, "get_last_assistant_text", { text });
			}

			case "set_session_name": {
				const name = command.name.trim();
				if (!name) {
					return error(id, "set_session_name", "Session name cannot be empty");
				}
				session.setSessionName(name);
				return success(id, "set_session_name");
			}

			// =================================================================
			// Messages
			// =================================================================

			case "get_messages": {
				return success(id, "get_messages", { messages: session.messages });
			}

			// =================================================================
			// Commands (available for invocation via prompt)
			// =================================================================

			case "get_commands": {
				const commands: RpcSlashCommand[] = [];

				for (const command of session.extensionRunner.getRegisteredCommands()) {
					commands.push({
						name: command.invocationName,
						description: command.description,
						source: "extension",
						sourceInfo: command.sourceInfo,
					});
				}

				for (const template of session.promptTemplates) {
					commands.push({
						name: template.name,
						description: template.description,
						source: "prompt",
						sourceInfo: template.sourceInfo,
					});
				}

				// Our catalog (project skills win, then ours) merges ahead of the loader's own
				// list; switched-off skills are hidden. Loader duplicates of catalog names drop.
				const catalogNames = new Set<string>();
				const skillMeta = readChatMetaData();
				const catalog = getSkillCatalog({
					projectDir: skillMeta.mainFolder,
					oursDir: join(dirname(dirname(runtimeHost.services.agentDir)), "skills"),
				});
				for (const entry of catalog) {
					if (entry.disabled) continue;
					catalogNames.add(entry.name);
					commands.push({
						name: `skill:${entry.name}`,
						description: entry.description,
						source: "skill",
						sourceInfo: entry.sourceInfo,
						skillSource: entry.sourceLabel,
						skillPath: entry.filePath,
						...(entry.shadowed ? { shadowed: true } : {}),
						skillNeeds: entry.needs,
					});
				}

				for (const skill of session.resourceLoader.getSkills().skills) {
					if (catalogNames.has(skill.name)) continue;
					commands.push({
						name: `skill:${skill.name}`,
						description: skill.description,
						source: "skill",
						sourceInfo: skill.sourceInfo,
					});
				}

				return success(id, "get_commands", { commands });
			}

			case "set_engine": {
				const baseUrl = command.baseUrl?.trim();
				const conversationId = command.conversationId?.trim();
				if (!baseUrl) return error(id, "set_engine", "set_engine requires a non-empty baseUrl");
				if (!conversationId) return error(id, "set_engine", "set_engine requires a non-empty conversationId");
				if (command.thinking !== undefined && typeof command.thinking.enabled !== "boolean") {
					return error(id, "set_engine", "set_engine thinking.enabled must be a boolean");
				}
				if (
					command.maxOutputTokens !== undefined &&
					!(
						typeof command.maxOutputTokens === "number" &&
						Number.isFinite(command.maxOutputTokens) &&
						command.maxOutputTokens > 0
					)
				) {
					return error(id, "set_engine", "set_engine maxOutputTokens must be a positive number");
				}
				if (command.vision !== undefined && typeof command.vision !== "boolean") {
					return error(id, "set_engine", "set_engine vision must be a boolean");
				}
				if (command.extractText !== undefined && typeof command.extractText !== "boolean") {
					return error(id, "set_engine", "set_engine extractText must be a boolean");
				}
				extractCapable = command.extractText === true;
				const settings: TokenWingEngineSettings = {
					baseUrl: baseUrl.replace(/\/+$/, ""),
					conversationId,
					...(command.thinking
						? {
								thinking: {
									enabled: command.thinking.enabled,
									...(command.thinking.effort ? { effort: command.thinking.effort } : {}),
								},
							}
						: {}),
					...(command.maxOutputTokens !== undefined ? { maxOutputTokens: command.maxOutputTokens } : {}),
					...(command.vision !== undefined ? { vision: command.vision } : {}),
				};
				setTokenWingEngine(session.sessionId, settings);
				// Saved in the chat's session file so the binding survives a
				// harness restart (restored on switch/resume). No secrets here.
				// Session files are append-only, so a changed binding supersedes by
				// appending (newest wins on restore); an identical re-send — the
				// app re-sends on every chat open — appends nothing.
				const savedEntries = session.sessionManager.getEntries();
				let alreadySaved = false;
				for (let i = savedEntries.length - 1; i >= 0; i--) {
					const entry = savedEntries[i];
					if (entry.type !== "custom" || entry.customType !== tokenWingEngineEntryType) continue;
					if (entry.data === null) break;
					const saved = tokenWingEngineFromEntryData(entry.data);
					alreadySaved = saved !== undefined && tokenWingEngineSettingsEqual(saved, settings);
					break;
				}
				if (!alreadySaved) {
					session.sessionManager.appendCustomEntry(tokenWingEngineEntryType, { ...settings });
				}
				const refreshed = await session.modelRuntime.refresh({ allowNetwork: true, providers: ["tokenwing"] });
				const contextError = refreshed.errors.get("tokenwing");
				if (contextError instanceof TokenWingContextError) {
					return error(id, "set_engine", contextError.message);
				}
				const models = session.modelRuntime
					.getAvailableSnapshot()
					.filter((m) => m.provider === "tokenwing")
					.map((m) => m.id);
				return success(id, "set_engine", { conversationId, models, undoAvailable: undoGitAvailable() });
			}

			// =================================================================
			// Background jobs (terminal helper)
			// =================================================================

			case "get_jobs": {
				const jobs = jobRegistry.listJobs().map((j) => ({
					jobId: j.jobId,
					kind: j.kind,
					command: j.command,
					sessionId: j.sessionId,
					state: j.exit ? "exited" : "running",
					startedAt: j.startedAt,
					durationMs: j.exit?.durationMs,
					exitCode: j.exit?.code,
					signal: j.exit?.signal,
					pid: j.pid,
					spoolPath: j.spoolPath,
					newestLine: j.newestLine,
					backgrounded: j.backgrounded,
					waiting: j.waiting,
				}));
				return success(id, "get_jobs", { jobs });
			}

			case "stop_job": {
				if (!jobRegistry.getJob(command.jobId)) {
					return error(id, "stop_job", `Unknown job: ${command.jobId}`);
				}
				await jobRegistry.stopJob(command.jobId, "user", command.graceMs);
				return success(id, "stop_job", { jobId: command.jobId, stopping: true });
			}

			case "stop_all_jobs": {
				const stopping = await jobRegistry.stopAllJobs("user");
				return success(id, "stop_all_jobs", { stopping });
			}

			case "get_job_notices": {
				const notices = jobRegistry.pendingNotices(command.sessionId ?? session.sessionId).map((n) => ({
					noticeId: n.noticeId,
					kind: n.kind,
					text: n.text,
					jobId: n.jobId,
					createdAt: n.createdAt,
				}));
				return success(id, "get_job_notices", { notices });
			}

			case "deliver_notices": {
				const delivered = await jobRegistry.deliverNotices(command.sessionId ?? session.sessionId);
				return success(id, "deliver_notices", { delivered });
			}

			case "set_focused": {
				jobRegistry.setFocused(command.sessionId);
				return success(id, "set_focused", { sessionId: command.sessionId });
			}

			case "set_hosting": {
				jobRegistry.setHosting(command.active);
				return success(id, "set_hosting", { active: command.active });
			}

			case "terminal_open": {
				// The terminal belongs to the chat the app names (its session
				// id + main folder), not to whichever session the harness is
				// currently on — the app switches sessions for replies.
				if (!command.sessionId) return error(id, "terminal_open", "terminal_open requires a sessionId");
				const shell = getShellConfig();
				const { jobId, created, spoolPath } = await jobRegistry.openTerminal(command.sessionId, {
					argv: [shell.shell],
					cwd: command.cwd || session.sessionManager.getCwd(),
					spoolPath: command.spoolPath,
				});
				return success(id, "terminal_open", { jobId, created, cols: 120, rows: 30, spoolPath });
			}

			case "terminal_write": {
				if (!command.sessionId) return error(id, "terminal_write", "terminal_write requires a sessionId");
				await jobRegistry.terminalWrite(command.sessionId, command.dataB64);
				return success(id, "terminal_write", {});
			}

			case "terminal_resize": {
				if (!command.sessionId) return error(id, "terminal_resize", "terminal_resize requires a sessionId");
				await jobRegistry.terminalResize(command.sessionId, command.cols, command.rows);
				return success(id, "terminal_resize", {});
			}

			case "set_safety": {
				const validated = validateSafetySnapshot(command);
				if (!validated.ok) return error(id, "set_safety", validated.error);
				// No session named: this bind's chat (the app re-sends on every bind).
				const sessionId = command.sessionId ?? session.sessionId;
				// A push may carry any subset of fields (a minimal push with only
				// the undo fields is fine): absent fields keep their last values,
				// merged over the snapshot now in force for this session.
				const base = jobRegistry.safetySnapshotFor(sessionId);
				const merged: SafetySnapshot = {
					mode: validated.snapshot.mode ?? base.mode,
					switches: validated.snapshot.switches ?? base.switches,
					offline: validated.snapshot.offline ?? base.offline,
					alwaysAllow: validated.snapshot.alwaysAllow ?? base.alwaysAllow,
					...(validated.snapshot.undoLimitBytes !== undefined
						? { undoLimitBytes: validated.snapshot.undoLimitBytes }
						: base.undoLimitBytes !== undefined
							? { undoLimitBytes: base.undoLimitBytes }
							: {}),
					...(validated.snapshot.undoSkipPatterns !== undefined
						? { undoSkipPatterns: validated.snapshot.undoSkipPatterns }
						: base.undoSkipPatterns !== undefined
							? { undoSkipPatterns: base.undoSkipPatterns }
							: {}),
					...(validated.snapshot.skillsDisabled !== undefined
						? { skillsDisabled: validated.snapshot.skillsDisabled }
						: base.skillsDisabled !== undefined
							? { skillsDisabled: base.skillsDisabled }
							: {}),
				};
				jobRegistry.setSafety(merged, sessionId);
				// The undo limit rides this snapshot: a value resets it (null →
				// the 2 GB default), absent keeps the last one. The skip patterns
				// likewise replace the user's list when carried. Pruning runs on
				// every push, with whichever limit now stands.
				if (command.undoLimitBytes !== undefined) {
					undoLimitBytes = command.undoLimitBytes ?? 2_000_000_000;
				}
				if (validated.snapshot.undoSkipPatterns !== undefined) {
					setUndoSkipPatterns(validated.snapshot.undoSkipPatterns);
				}
				if (validated.snapshot.skillsDisabled !== undefined) {
					setDisabledSkills(validated.snapshot.skillsDisabled);
				}
				pruneUndoNow();
				return success(id, "set_safety", {
					sessionId,
					mode: merged.mode,
					pending: jobRegistry.pendingForSession(sessionId),
				});
			}

			case "extract_text_response": {
				// The app's answer to one extract_text_request (its id is the
				// request's). No command response goes back for it.
				pendingExtractRequests.get(command.id)?.({
					...(typeof command.text === "string" ? { text: command.text } : {}),
					...(typeof command.error === "string" ? { error: command.error } : {}),
				});
				return undefined;
			}

			default: {
				const unknownCommand = command as { type: string };
				return error(id, unknownCommand.type, `Unknown command: ${unknownCommand.type}`);
			}
		}
	};

	let detachInput = () => {};

	/** Dispose the runtime and exit. Runs once; later calls (stdin EOF after a signal) do nothing. */
	async function shutdown(exitCode = 0, signal?: NodeJS.Signals): Promise<void> {
		if (shuttingDown) return;
		shuttingDown = true;
		flushPartialTurn(true);
		cancelOpenCustomScreens();
		jobRegistry.dispose();
		unsubscribeEngineEvents();
		unsubscribe?.();
		unsubscribeBackpressure?.();
		await runtimeHost.dispose();
		detachInput();
		process.stdin.pause();
		if (signal !== "SIGTERM") {
			await flushRawStdout();
		}
		// dispose() only starts killing a running `bash` command, which on Windows loses the race with
		// exit. After the last await, so it also catches a shell spawned after the abort.
		killTrackedDetachedChildren();
		process.exit(exitCode);
	}

	/**
	 * Shut down if an extension requested it and nothing still needs the process: input is attached,
	 * no command (including a prompt that has not settled) is being handled, and the session is idle.
	 * Each of those ending calls this again.
	 */
	function checkShutdownRequested(): void {
		if (!shutdownRequested || shuttingDown || !inputReady || activeCommands > 0 || !session.isIdle) return;
		void shutdown();
	}

	const handleInputLine = async (line: string) => {
		let parsed: unknown;
		try {
			parsed = JSON.parse(line);
		} catch (parseError: unknown) {
			output(
				error(
					undefined,
					"parse",
					`Failed to parse command: ${parseError instanceof Error ? parseError.message : String(parseError)}`,
				),
			);
			await waitForRawStdoutBackpressure();
			return;
		}

		// Handle extension UI responses
		if (
			typeof parsed === "object" &&
			parsed !== null &&
			"type" in parsed &&
			parsed.type === "extension_ui_response"
		) {
			const response = parsed as RpcExtensionUIResponse;
			queueExtensionResponse(response);
			return;
		}

		// Permission answers ride the same side channel (no command response;
		// unknown ids are dropped by the registry with a stderr line).
		if (typeof parsed === "object" && parsed !== null && "type" in parsed && parsed.type === "permission_response") {
			const response = parsed as { id?: unknown; decision?: unknown };
			const decision =
				response.decision === "allow_once" || response.decision === "always" ? response.decision : "deny";
			jobRegistry.answerPermission(typeof response.id === "string" ? response.id : "", decision);
			return;
		}

		const command = parsed as RpcCommand;
		activeCommands++;
		try {
			let response: RpcResponse | undefined;
			try {
				response = await handleCommand(command);
			} finally {
				activeCommands--;
			}
			if (response) {
				output(response);
				await waitForRawStdoutBackpressure();
			}
			checkShutdownRequested();
		} catch (commandError: unknown) {
			output(
				error(
					command.id,
					command.type,
					commandError instanceof Error ? commandError.message : String(commandError),
				),
			);
			await waitForRawStdoutBackpressure();
		}
	};

	const onInputEnd = () => {
		void shutdown();
	};
	process.stdin.on("end", onInputEnd);

	detachInput = (() => {
		const detachJsonl = attachJsonlLineReader(process.stdin, (line) => {
			void handleInputLine(line);
		});
		return () => {
			detachJsonl();
			process.stdin.off("end", onInputEnd);
		};
	})();
	inputReady = true;
	// Handle a shutdown requested during startup (e.g. from session_start).
	checkShutdownRequested();

	// Keep process alive forever
	return new Promise(() => {});
}
