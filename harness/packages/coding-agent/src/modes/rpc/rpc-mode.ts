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
import { existsSync, readFileSync, renameSync, rmSync } from "node:fs";
import { basename, dirname, isAbsolute, join, relative, resolve, sep } from "node:path";
import type { AssistantMessage } from "@earendil-works/pi-ai";
import type { Component, OverlayHandle, TUI } from "@earendil-works/pi-tui";
import type { AgentSessionEvent } from "../../core/agent-session.ts";
import type { AgentSessionRuntime } from "../../core/agent-session-runtime.ts";
import { appNote } from "../../core/app-note.ts";
import { type ChatMetaData, chatMetaFromEntries } from "../../core/chat-meta.ts";
import type {
	ExtensionUIContext,
	ExtensionUIDialogOptions,
	ExtensionWidgetOptions,
	WorkingIndicatorOptions,
} from "../../core/extensions/index.ts";
import type { ReadonlyFooterDataProvider } from "../../core/footer-data-provider.ts";
import { getJobRegistry } from "../../core/jobs/registry.ts";
import { KeybindingsManager } from "../../core/keybindings.ts";
import {
	flushRawStdout,
	takeOverStdout,
	waitForRawStdoutBackpressure,
	writeRawStdout,
} from "../../core/output-guard.ts";
import {
	nearestMessageAncestorId,
	repairSessionFile,
	type SessionEntry,
	SessionManager,
	shownMessagePath,
} from "../../core/session-manager.ts";
import { type ExtractTextResult, setExtractTextHandler } from "../../core/tools/extract-text.ts";
import { resolveToCwd } from "../../core/tools/path-utils.ts";
import { truncateHead } from "../../core/tools/truncate.ts";
import {
	type FolderState,
	pruneUndoChats,
	removeMadeFolders,
	restoreSnapshotPath,
	scanUndoChats,
} from "../../core/undo/restores.ts";
import {
	canonicalFolderPath,
	isKeptOut,
	isOwnFilesFolder,
	ShadowSnapshots,
	setUndoSkipPatterns,
	snapshotRepoName,
	undoGitAvailable,
	undoSafeChatId,
	undoTrackedFolders,
} from "../../core/undo/snapshots.ts";
import { getConnectorActions, onConnectorAuthExpired } from "../../extensions/mcp/status.ts";
import {
	CONTEXT_FIT_MESSAGE_OVERHEAD,
	createContextCounter,
	halfReplyAfter,
	tokenizeText,
} from "../../extensions/tokenwing/context-fit.ts";
import {
	clearTokenWingEngine,
	getActiveTokenWingEngine,
	getTokenWingEngine,
	onTokenWingEngineEvent,
	restoreTokenWingEngine,
	setTokenWingEngine,
	type TokenWingEngineSettings,
	tokenWingEngineEntryType,
	tokenWingEngineFromEntryData,
	tokenWingEngineSettingsEqual,
} from "../../extensions/tokenwing/engine-state.ts";
import { filesKeptEntryType } from "../../extensions/tokenwing/notes.ts";
import { setOpenHandler } from "../../extensions/tokenwing/open-tool.ts";
import { TokenWingContextError } from "../../extensions/tokenwing/provider.ts";
import {
	checkSkillNeeds,
	clearDisabledSkills,
	getSkillCatalog,
	isSkillDisabled,
	setDisabledSkills,
	setSavedSkillKeys,
	skillFileCompatibilityAllows,
	skillsNodeModulesFor,
	skillsPythonPathFor,
} from "../../extensions/tokenwing/skills.ts";
import { isPathWithin } from "../../utils/paths.ts";
import { getShellConfig, killTrackedDetachedChildren } from "../../utils/shell.ts";
import { writeDiagnosticsToStderr } from "../diagnostics-stderr.ts";
import { type Theme, theme } from "../interactive/theme/theme.ts";
import { toJsonEvent } from "../json-event.ts";
import { attachJsonlLineReader, serializeJsonLine } from "./jsonl.ts";
import type {
	RpcChatMeta,
	RpcCommand,
	RpcConnectorAuthExpiredEvent,
	RpcExtensionUIRequest,
	RpcExtensionUIResponse,
	RpcExtractTextRequest,
	RpcFileChange,
	RpcOpenRequestEvent,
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
/** The settings a `set_chat_settings` push may carry, checked: absent fields stay absent; an error names the bad one. */
function chatSettingsOf(
	raw: Record<string, unknown>,
): { undoLimitBytes?: number | null; undoSkipPatterns?: string[]; skillsDisabled?: string[] } | string {
	const out: { undoLimitBytes?: number | null; undoSkipPatterns?: string[]; skillsDisabled?: string[] } = {};
	const limit = raw.undoLimitBytes;
	if (limit !== undefined) {
		if (limit !== null && (typeof limit !== "number" || !Number.isFinite(limit) || limit < 0)) {
			return "set_chat_settings undoLimitBytes must be a non-negative number";
		}
		out.undoLimitBytes = limit;
	}
	const skills = raw.skillsDisabled;
	if (skills !== undefined && skills !== null) {
		if (!Array.isArray(skills) || skills.length > 512) {
			return "set_chat_settings skillsDisabled must be a list of at most 512 names";
		}
		for (const name of skills) {
			if (typeof name !== "string" || name.trim().length === 0 || name.length > 200) {
				return "set_chat_settings skillsDisabled entries must be non-empty names";
			}
		}
		out.skillsDisabled = [...skills];
	}
	const patterns = raw.undoSkipPatterns;
	if (patterns !== undefined && patterns !== null) {
		if (!Array.isArray(patterns) || patterns.length > 200) {
			return "set_chat_settings undoSkipPatterns must be a list of at most 200 patterns";
		}
		for (const pattern of patterns) {
			if (
				typeof pattern !== "string" ||
				pattern.trim().length === 0 ||
				pattern.length > 200 ||
				pattern.startsWith("!")
			) {
				return "set_chat_settings undoSkipPatterns entries must be non-empty patterns of at most 200 chars, without '!'";
			}
		}
		out.undoSkipPatterns = [...patterns];
	}
	return out;
}

/** Tools that change one named file (its `path` argument): undo copies only that file around them. */
const FILE_TOOLS = new Set(["write", "edit"]);
/** Tools that never change files: no undo copy around them. Any tool not named here may change files. */
/** The request fields a model's sampling settings may set (the app sends the model maker's set for the thinking state). */
const SAMPLING_KEYS = new Set(["temperature", "top_p", "top_k", "min_p", "presence_penalty"]);

const READ_ONLY_TOOLS = new Set(["read", "ls", "grep", "find", "open", "save_secret"]);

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
	const requestExtractViaApp = (data: Uint8Array, ext: string, signal: AbortSignal): Promise<ExtractTextResult> => {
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
			output({
				type: "extract_text_request",
				id,
				ext,
				dataB64: Buffer.from(data).toString("base64"),
			} as RpcExtractTextRequest);
		});
	};
	setExtractTextHandler(requestExtractViaApp);

	// The model's open tool: the app opens the target on the user's desktop.
	setOpenHandler((target, reveal) => {
		output({ type: "open_request", target, reveal } as RpcOpenRequestEvent);
	});

	// A connector whose sign-in expired gets a card in the chat.
	onConnectorAuthExpired((name) => {
		output({ type: "connector_auth_expired", name } as RpcConnectorAuthExpiredEvent);
	});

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

	// The open chat's paused reply: the last message on the shown path, an assistant message the user
	// stopped (Pause). The chat file says it, so it holds after a restart too.
	const pausedReply = (entries: readonly SessionEntry[] = session.sessionManager.getEntries()) => {
		const last = shownMessagePath(entries).at(-1);
		return last?.type === "message" && last.message.role === "assistant" && last.message.stopReason === "aborted"
			? last
			: undefined;
	};

	// The one line the model is told with the next thing sent after a Pause that stopped something:
	// the `runmyai-pause-cut` record of the paused message [entryId], or nothing.
	const pauseNoteFor = (entries: readonly SessionEntry[], entryId: string): string | undefined => {
		const record = [...entries]
			.reverse()
			.find(
				(e) =>
					e.type === "custom" &&
					e.customType === "runmyai-pause-cut" &&
					(e.data as { entryId?: unknown } | undefined)?.entryId === entryId,
			);
		const cut = record?.type === "custom" ? (record.data as { cut?: unknown } | undefined)?.cut : undefined;
		const items = Array.isArray(cut) ? cut.filter((c): c is string => typeof c === "string" && c !== "") : [];
		if (items.length === 0) return undefined;
		return `The user paused you; ${items.length === 1 ? "this was" : "these were"} stopped: ${items.map((i) => `\`${i}\``).join(", ")}.`;
	};

	// The steps running at this moment (a command in its first wait, a connector
	// call ...): what a Pause now stops. A command is named by its command line, other steps by their tool.
	const runningSteps = (): string[] => {
		const pending = session.agent.state.pendingToolCalls;
		if (pending.size === 0) return [];
		const steps: string[] = [];
		for (const message of session.agent.state.messages) {
			if (message.role !== "assistant") continue;
			for (const block of message.content) {
				if (block.type !== "toolCall" || !pending.has(block.id)) continue;
				const args = (block.arguments ?? {}) as Record<string, unknown>;
				const detail =
					typeof args.command === "string" ? args.command : typeof args.path === "string" ? args.path : "";
				const name = session.getToolDefinition(block.name)?.label ?? block.name;
				const step = block.name === "bash" && detail ? detail : detail ? `${name} ${detail}` : name;
				steps.push(step.replace(/\s+/g, " ").trim().slice(0, 200));
			}
		}
		return steps;
	};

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

	const chatMetaSnapshot = (sm: SessionManager = session.sessionManager, title = session.sessionName): RpcChatMeta => {
		const entries = sm.getEntries();
		const header = sm.getHeader();
		let updatedAt = header?.timestamp ?? "";
		for (const entry of entries) {
			if (entry.timestamp > updatedAt) updatedAt = entry.timestamp;
		}
		return {
			title,
			createdAt: header?.timestamp ?? entries[0]?.timestamp ?? updatedAt,
			updatedAt: updatedAt || new Date().toISOString(),
			...chatMetaFromEntries(entries),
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

	// Undo snapshots of the tracked folders, in per-chat shadow repositories; each new commit is recorded as a
	// runmyai-snapshot entry keyed by the turn's user message and the step index. Taken: the whole folders right
	// before a reply's first step that may change files (the turn's "before", with the user's own edits) and
	// after every such step; only the named file around the file tools' later edits; nothing for steps that only
	// read; the whole folders when a background job of this chat ends. Nothing while git is unavailable.
	const snapshotRepos = new Map<string, ShadowSnapshots>();
	let snapshotStep = 0;
	/** Whether this reply's "before" (the whole folders) is taken yet. */
	let turnBaseTaken = false;

	/**
	 * A rewind's place, until the next message written there is chosen as the shown one: the rewind's "nothing
	 * after this place" choice would hide it otherwise. Settled at the first event after that message is in the
	 * file (listeners hear message_end before the session writes it).
	 */
	let rewound: { sessionId: string; place: string | null; entriesBefore: number } | undefined;

	const settleRewound = (event: AgentSessionEvent): void => {
		if (!rewound) return;
		if (rewound.sessionId !== session.sessionId) {
			rewound = undefined;
			return;
		}
		if (event.type !== "message_start" && event.type !== "tool_execution_start" && event.type !== "agent_end") return;
		// (only a message written after the rewind: the rewound one is still in the file, at the same place)
		const entries = session.sessionManager.getEntries();
		const user = entries.slice(rewound.entriesBefore).find((e) => e.type === "message" && e.message.role === "user");
		if (!user) return;
		const byId = new Map(entries.map((e) => [e.id, e] as const));
		if ((nearestMessageAncestorId(byId, user) ?? null) !== rewound.place) return;
		session.sessionManager.appendCustomEntry("runmyai-shown", { parent: rewound.place, child: user.id });
		rewound = undefined;
	};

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
		join(dirname(dirname(runtimeHost.services.agentDir)), "undo", undoSafeChatId(chatId));

	/** Folders a snapshot never enters, wherever the data folder sits (chats, undo, secrets, the agent dir). */
	const dataExcludeDirs = (): string[] => {
		const dataRoot = dirname(dirname(runtimeHost.services.agentDir));
		return [
			join(dataRoot, "chats"),
			join(dataRoot, "undo"),
			join(dataRoot, "secrets"),
			runtimeHost.services.agentDir,
		];
	};

	/**
	 * Where a folder recorded with a copy is now: the chat's own files folder moves with the chats folder (the user
	 * moved it in Settings), and its copies are still its own. Any other folder is the one recorded.
	 */
	const folderNow = (recorded: string): string => {
		const cwd = canonicalFolderPath(session.sessionManager.getCwd());
		return isOwnFilesFolder(recorded, session.sessionId) && isOwnFilesFolder(cwd, session.sessionId)
			? cwd
			: canonicalFolderPath(recorded);
	};

	/** The chat's own files folder moved: its store, named by the folder's path, takes the new path's name. */
	const adoptMovedStore = (): void => {
		try {
			const folder = canonicalFolderPath(session.sessionManager.getCwd());
			const root = undoRootFor(session.sessionId);
			const now = join(root, snapshotRepoName(folder));
			if (!isOwnFilesFolder(folder, session.sessionId) || existsSync(now)) return;
			for (const entry of [...session.sessionManager.getEntries()].reverse()) {
				if (entry.type !== "custom" || entry.customType !== "runmyai-snapshot") continue;
				for (const f of (entry.data as { folders?: Array<{ path?: unknown }> } | undefined)?.folders ?? []) {
					if (typeof f?.path !== "string" || !isOwnFilesFolder(f.path, session.sessionId)) continue;
					const before = join(root, snapshotRepoName(f.path));
					if (!existsSync(before)) continue;
					renameSync(before, now);
					return;
				}
			}
		} catch (error) {
			console.error(`[undo] the moved chat's copies were not found again: ${error}`);
		}
	};

	const repoForFolder = (folder: string): ShadowSnapshots => {
		let repo = snapshotRepos.get(folder);
		if (!repo) {
			repo = new ShadowSnapshots(
				join(undoRootFor(session.sessionId), snapshotRepoName(folder)),
				folder,
				dataExcludeDirs(),
			);
			snapshotRepos.set(folder, repo);
		}
		return repo;
	};

	/**
	 * The assistant entry owning the step of [toolCallId] (the last assistant
	 * message holding that call; without one, the latest assistant entry).
	 * Snapshots key by this reply, not only by its user message, so a
	 * regenerated reply's steps are told apart from the first reply's.
	 */
	const replyEntryIdForStep = (toolCallId?: string): string | undefined => {
		const entries = session.sessionManager.getEntries();
		if (toolCallId) {
			for (let i = entries.length - 1; i >= 0; i--) {
				const entry = entries[i];
				if (entry.type !== "message" || entry.message.role !== "assistant") continue;
				if (entry.message.content.some((b) => b.type === "toolCall" && b.id === toolCallId)) return entry.id;
			}
		}
		for (let i = entries.length - 1; i >= 0; i--) {
			const entry = entries[i];
			if (entry.type === "message" && entry.message.role === "assistant") return entry.id;
		}
		return undefined;
	};

	const takeSnapshots = (
		kind: "before" | "after" | "turn-end" | "job-end",
		step: number,
		toolCallId?: string,
		atOverride?: string,
		/** Only these absolute paths (the file tools' one file); folders holding none of them are left out. */
		paths?: readonly string[],
	): void => {
		try {
			if (!undoGitAvailable()) return;
			const at = atOverride ?? latestUserEntryId();
			if (!at) return;
			const reply = replyEntryIdForStep(toolCallId);
			const folders: Array<{ path: string } & FolderState> = [];
			const tracked = snapshotFolders();
			for (const folder of tracked) {
				// Named by the folder's identity, not its position: removing an
				// earlier folder must never hand its history to the next one.
				// Deduped before/after snapshots still record their (reused)
				// commit, so every step owns its bracket even in parallel calls
				// whose trees coincide; turn-end repeats are skipped.
				const repo = repoForFolder(folder);
				let rels: string[] | undefined;
				if (paths) {
					rels = paths
						.map((p) => relative(folder, p))
						.filter((rel) => rel && !rel.startsWith("..") && !isAbsolute(rel))
						.map((rel) => rel.split(sep).join("/"));
					if (rels.length === 0) continue;
				}
				try {
					const result = rels ? repo.snapshotPaths(kind, rels) : repo.snapshot(kind);
					if (!result.deduped || (kind !== "turn-end" && kind !== "job-end")) {
						folders.push({
							path: folder,
							commit: result.commit,
							excluded: result.excluded,
							...(result.dirs ? { dirs: result.dirs } : {}),
						});
					}
				} catch (error) {
					console.error(
						`[undo] snapshot failed for ${folder}: ${error instanceof Error ? error.message : String(error)}`,
					);
				}
			}
			if (folders.length > 0) {
				session.sessionManager.appendCustomEntry("runmyai-snapshot", {
					at,
					...(reply ? { reply } : {}),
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

	/** Step index per in-flight tool call, assigned at start (parallel calls end in any order). */
	const snapshotStepByToolCall = new Map<string, number>();
	/** The one file of an in-flight file tool call (the end event carries no arguments). */
	const snapshotFileByToolCall = new Map<string, string>();

	/** The one file a file tool call changes, absolute and with its folder's symlinks resolved; undefined otherwise. */
	const fileToolPath = (toolName: string, args: unknown): string | undefined => {
		if (!FILE_TOOLS.has(toolName)) return undefined;
		const path = (args as { path?: unknown } | undefined)?.path;
		if (typeof path !== "string" || path.trim() === "") return undefined;
		const abs = resolveToCwd(path, session.sessionManager.getCwd());
		return join(canonicalFolderPath(dirname(abs)), basename(abs));
	};

	const trackSnapshotEvent = (event: AgentSessionEvent): void => {
		if (event.type === "agent_start") {
			snapshotStep = 0;
			snapshotStepByToolCall.clear();
			snapshotFileByToolCall.clear();
			turnBaseTaken = false;
		} else if (event.type === "tool_execution_start") {
			const step = snapshotStep;
			snapshotStepByToolCall.set(event.toolCallId, step);
			snapshotStep = step + 1;
			if (READ_ONLY_TOOLS.has(event.toolName)) return;
			const file = fileToolPath(event.toolName, event.args);
			if (file) snapshotFileByToolCall.set(event.toolCallId, file);
			if (!turnBaseTaken) {
				// (the turn's user message is in the file by now, unlike at agent_start)
				turnBaseTaken = true;
				takeSnapshots("before", -1);
			} else if (file) {
				takeSnapshots("before", step, event.toolCallId, undefined, [file]);
			}
		} else if (event.type === "tool_execution_end") {
			const step = snapshotStepByToolCall.get(event.toolCallId) ?? snapshotStep;
			snapshotStepByToolCall.delete(event.toolCallId);
			const file = snapshotFileByToolCall.get(event.toolCallId);
			snapshotFileByToolCall.delete(event.toolCallId);
			if (READ_ONLY_TOOLS.has(event.toolName)) return;
			// (a file tool: its one file; any other step may change files anywhere, so the whole folders)
			if (FILE_TOOLS.has(event.toolName)) {
				if (file) takeSnapshots("after", step, event.toolCallId, undefined, [file]);
			} else {
				takeSnapshots("after", step, event.toolCallId);
			}
		} else if (event.type === "agent_end") {
			snapshotStep = 0;
			snapshotStepByToolCall.clear();
			snapshotFileByToolCall.clear();
			pruneUndoNow();
			for (const repo of snapshotRepos.values()) repo.pack();
		}
	};

	/** A background job of this chat ended: the whole folders, so its changes are a copy of their own. */
	const snapshotAfterJob = (jobId: string): void => {
		const record = jobRegistry.getJob(jobId);
		if (!record || !record.backgrounded || record.kind !== "command" || record.sessionId !== session.sessionId)
			return;
		takeSnapshots("job-end", -2, undefined, jobTurnById().get(jobId));
	};

	// ---- Undo restores and pruning ----
	// The undo limit rides set_chat_settings' optional undoLimitBytes; default 2 GB for all chats' stores.
	let undoLimitBytes = 2_000_000_000;

	const pruneUndoNow = (): void => {
		try {
			const undoRoot = join(dirname(dirname(runtimeHost.services.agentDir)), "undo");
			const removed = pruneUndoChats(scanUndoChats(undoRoot), undoLimitBytes, session.sessionId);
			if (removed.length > 0) console.error(`[undo] pruned undo stores over the limit: ${removed.join(", ")}`);
		} catch (error) {
			console.error(`[undo] prune failed: ${error instanceof Error ? error.message : String(error)}`);
		}
	};

	interface SnapshotFolderRef {
		path: string;
		commit: string;
		/** Present-but-excluded paths at that snapshot (absent on legacy entries). */
		excluded?: string[];
		/** The folders with no copied file in them at that snapshot (absent on legacy entries). */
		dirs?: string[];
	}
	interface SnapshotRec {
		time: number;
		index: number;
		id: string;
		at: string;
		/** The assistant entry owning the step (absent on legacy entries). */
		reply?: string;
		step: number;
		kind: string;
		toolCallId?: string;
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
					folders.push({
						path: folderNow(f.path),
						commit: f.commit,
						...(Array.isArray(f.excluded)
							? { excluded: (f.excluded as unknown[]).filter((x): x is string => typeof x === "string") }
							: {}),
						...(Array.isArray(f.dirs)
							? { dirs: (f.dirs as unknown[]).filter((x): x is string => typeof x === "string") }
							: {}),
					});
				}
			}
			out.push({
				index,
				time: Date.parse(entry.timestamp),
				id: entry.id,
				at: data.at,
				...(typeof data.reply === "string" ? { reply: data.reply } : {}),
				step: data.step,
				kind: data.kind,
				toolCallId: typeof data.toolCallId === "string" ? data.toolCallId : undefined,
				folders,
			});
		});
		return out;
	};

	const userTurnIds = (): string[] =>
		session.sessionManager
			.getEntries()
			.filter((e) => e.type === "message" && e.message.role === "user")
			.map((e) => e.id);

	/**
	 * jobId -> the user entry of the turn that started it. Covers both job
	 * ids (from their runmyai-job entries) and toolCall ids (whose assistant
	 * message sits after its user message here).
	 */
	const jobTurnById = (): Map<string, string> => {
		const map = new Map<string, string>();
		let latestUser: string | undefined;
		for (const entry of session.sessionManager.getEntries()) {
			if (entry.type === "message" && entry.message.role === "user") {
				latestUser = entry.id;
				continue;
			}
			if (entry.type === "custom" && entry.customType === "runmyai-job" && latestUser) {
				const data = entry.data as Record<string, unknown> | undefined;
				if (data && typeof data.jobId === "string") map.set(data.jobId, latestUser);
				continue;
			}
			if (entry.type === "message" && entry.message.role === "assistant" && latestUser) {
				for (const block of entry.message.content) {
					if (block.type === "toolCall") map.set(block.id, latestUser);
				}
			}
		}
		return map;
	};

	/**
	 * The shown reply group [id] belongs to: every assistant entry of its turn
	 * on the shown path (from its user entry to the next user entry). Records
	 * key by the exact assistant entry owning their step, and a reply spans
	 * several assistant messages, so one id never matches the whole reply:
	 * group membership is what distinguishes regenerated versions (a
	 * superseded version's ids are off the shown path). An assistant entry
	 * not on the shown path matches only itself (plus its group-mates'
	 * ancestor chain is not consulted — direct callers name a shown entry).
	 */
	const replyGroupOf = (id: string): Set<string> | undefined => {
		const entry = session.sessionManager.getEntry(id);
		if (!entry) return undefined;
		const userId = turnEntryIdOf(id);
		const path = shownMessagePath(session.sessionManager.getEntries());
		const userIdx = path.findIndex((e) => e.id === userId);
		const group = new Set<string>();
		if (userIdx >= 0) {
			for (let i = userIdx + 1; i < path.length; i++) {
				const e = path[i]!;
				if (e.type === "message" && e.message.role === "user") break;
				if (e.type === "message" && e.message.role === "assistant") group.add(e.id);
			}
		}
		if (group.size === 0 && entry.type === "message" && entry.message.role === "assistant") group.add(id);
		return group.size > 0 ? group : undefined;
	};

	/** Whether a snapshot record belongs to [replyGroup] (legacy records without one match any). */
	const recMatchesReply = (rec: { reply?: string }, replyGroup: ReadonlySet<string> | undefined): boolean =>
		replyGroup === undefined || rec.reply === undefined || replyGroup.has(rec.reply);

	const folderTimeline = (recs: SnapshotRec[], folder: string) =>
		recs.flatMap((r) => {
			const f = r.folders.find((x) => x.path === folder);
			return f
				? [
						{
							index: r.index,
							at: r.at,
							reply: r.reply,
							step: r.step,
							kind: r.kind,
							toolCallId: r.toolCallId,
							commit: f.commit,
							excluded: f.excluded ?? [],
							dirs: f.dirs,
							time: r.time,
						},
					]
				: [];
		});

	const turnCommits = (
		recs: SnapshotRec[],
		folder: string,
		at: string,
		replyGroup?: ReadonlySet<string>,
	): { before?: string; after?: string } | undefined => {
		const full = folderTimeline(recs, folder);
		const mine = full.filter((x) => x.at === at && recMatchesReply(x, replyGroup));
		if (mine.length === 0) return undefined;
		const beforeEntry = mine.find((x) => x.kind === "before");
		const before = beforeEntry?.commit ?? [...full].reverse().find((x) => x.index < mine[0]!.index)?.commit;
		return { before, after: mine.at(-1)!.commit };
	};

	/** The folder before and after the turn [at], for what a tree of files does not show; undefined without a start copy. */
	const madeInTurn = (recs: SnapshotRec[], folder: string, at: string) => {
		const group = replyGroupOf(at);
		const mine = folderTimeline(recs, folder).filter((x) => x.at === at && recMatchesReply(x, group));
		const [before, after] = [mine[0], mine.at(-1)];
		return before?.kind === "before" && after ? { before, after, endedAt: after.time } : undefined;
	};

	const stepCommits = (
		recs: SnapshotRec[],
		folder: string,
		at: string,
		step: number,
		replyGroup?: ReadonlySet<string>,
	): { before?: string; after?: string } => {
		const full = folderTimeline(recs, folder);
		const beforeEntry = full.find(
			(x) => x.at === at && x.step === step && x.kind === "before" && recMatchesReply(x, replyGroup),
		);
		const afterEntry = full.find(
			(x) => x.at === at && x.step === step && x.kind === "after" && recMatchesReply(x, replyGroup),
		);
		const bound = afterEntry?.index ?? full.find((x) => x.at === at)?.index ?? Number.POSITIVE_INFINITY;
		const before = beforeEntry?.commit ?? [...full].reverse().find((x) => x.index < bound)?.commit;
		return { before, after: afterEntry?.commit ?? before };
	};

	/** The same bracket as stepCommits, addressed by the tool call's own id instead of its
	 * order: parallel calls can end in a different order than they started, so an index can
	 * point at another call (and its before-state). The before entry is missing when the
	 * snapshot deduped (tree unchanged at start); the fallback is then the last commit
	 * before this call's after entry, mirroring stepCommits. */
	const stepCommitsById = (
		recs: SnapshotRec[],
		folder: string,
		at: string,
		toolCallId: string,
	): { before?: string; after?: string } => {
		const full = folderTimeline(recs, folder);
		const beforeEntry = full.find((x) => x.at === at && x.toolCallId === toolCallId && x.kind === "before");
		const afterEntry = full.find((x) => x.at === at && x.toolCallId === toolCallId && x.kind === "after");
		const bound = afterEntry?.index ?? full.find((x) => x.at === at)?.index ?? Number.POSITIVE_INFINITY;
		const before = beforeEntry?.commit ?? [...full].reverse().find((x) => x.index < bound)?.commit;
		return { before, after: afterEntry?.commit ?? before };
	};

	/** The folder-relative paths attributed to one call: its bracket's diff minus any path an
	 * earlier-ending parallel call in the same turn already accounts for (its edit landed in
	 * this call's tree before this call ended, so the raw bracket diff would list it here too).
	 * Undefined when the bracket has no usable commits. */
	const attributedStepPaths = (
		recs: SnapshotRec[],
		folder: string,
		at: string,
		toolCallId: string,
		repo: ShadowSnapshots,
	): Set<string> | undefined => {
		const range = stepCommitsById(recs, folder, at, toolCallId);
		if (!range.before || !range.after || !repo.hasCommit(range.before) || !repo.hasCommit(range.after))
			return undefined;
		const own = new Set(repo.diffEntries(range.before, range.after).map((c) => c.path));
		const full = folderTimeline(recs, folder);
		const myAfter = full.find((x) => x.at === at && x.toolCallId === toolCallId && x.kind === "after")?.index;
		if (myAfter === undefined) return own;
		const earlier = new Set(
			full
				.filter(
					(x) =>
						x.at === at && x.kind === "after" && x.toolCallId && x.toolCallId !== toolCallId && x.index < myAfter,
				)
				.map((x) => x.toolCallId as string),
		);
		for (const otherId of earlier) {
			const other = stepCommitsById(recs, folder, at, otherId);
			if (!other.before || !other.after || !repo.hasCommit(other.before) || !repo.hasCommit(other.after)) continue;
			for (const c of repo.diffEntries(other.before, other.after)) own.delete(c.path);
		}
		return own;
	};

	/** The excluded paths recorded on the snapshot [commit] of [folder] (empty for legacy entries). */
	const excludedAtCommit = (recs: SnapshotRec[], folder: string, commit: string | undefined): Set<string> => {
		if (!commit) return new Set();
		for (const x of folderTimeline(recs, folder)) {
			if (x.commit === commit) return new Set(x.excluded);
		}
		return new Set();
	};

	/** [told]: whether the model hears of it. A rewind's are not: the chat no longer holds what was undone. */
	const recordUndo = (files: string[], told = true): void => {
		if (files.length > 0) session.sessionManager.appendCustomEntry("runmyai-undo", { files, told });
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
		adoptMovedStore();
		// Background jobs: point the registry at the live session (notices,
		// job entries, spool paths). The previous session's handle is dropped.
		if (previousJobSessionId && previousJobSessionId !== session.sessionId) {
			jobRegistry.unregisterSession(previousJobSessionId);
			clearDisabledSkills(previousJobSessionId);
		}
		jobRegistry.registerSession({
			sessionId: session.sessionId,
			getSessionFile: () => session.sessionManager.getSessionFile() ?? null,
			getCwd: () => session.sessionManager.getCwd(),
			isStreaming: () => session.isStreaming,
			isPaused: () => pausedReply() !== undefined,
			appendJobEntry: (data) => {
				session.sessionManager.appendCustomEntry("runmyai-job", data);
			},
			appendPasswordEntered: (jobId) => {
				session.sessionManager.appendCustomEntry("runmyai-password-entered", { jobId });
			},
			appendSecretPick: async (text, details) => {
				// Timed to arrive when the current reply ends if busy
				// (the job waits frozen meanwhile), else it wakes the model.
				await session.sendCustomMessage(
					{ customType: "runmyai-secret-pick", content: appNote(text), display: false, details },
					session.isStreaming ? { deliverAs: "followUp" } : { triggerTurn: true },
				);
			},
			appendSecretPickDone: (data) => {
				session.sessionManager.appendCustomEntry("runmyai-secret-pick-done", data);
			},
			sendNotice: (content, opts) =>
				session.sendCustomMessage(
					{
						customType: "runmyai-job-notice",
						content: appNote(content),
						display: false,
						// wake: the news started a reply of its own (the app shows it apart from the one before)
						details: { noticeIds: opts.noticeIds, wake: opts.triggerTurn === true },
					},
					{ deliverAs: opts.deliverAs, triggerTurn: opts.triggerTurn },
				),
		});
		// Subscribe before binding so events emitted by session_start handlers (e.g. appended entries) reach the client.
		unsubscribe?.();
		unsubscribeBackpressure?.();
		unsubscribe = session.subscribe((event) => {
			trackPartialEvent(event);
			trackSnapshotEvent(event);
			settleRewound(event);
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
			} else if (event.type === "message_start" && event.message.role === "user") {
				// A steering message the model reads with a note: the app shows what the user typed, never the note.
				const userText = session.steeringTextOf(event.message);
				output(userText === undefined ? jsonEvent : { ...jsonEvent, userText });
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
	jobRegistry.setRpcEventSink((event) => {
		output(event);
		if (event.type === "job_finished" && typeof event.jobId === "string") snapshotAfterJob(event.jobId);
	});
	// The file tools reach files the harness's box refuses (allowed by the user, or in Full access) through the
	// helper, after the tools' own permission check.
	// News for the idle active chat: the app starts the reply (deliver_notices) as one of its own turns.
	jobRegistry.setWakeHandler((sessionId) => output({ type: "job_news_ready", sessionId }));
	void jobRegistry.start();

	await rebindSession();
	registerSignalHandlers();

	// Handle a single command
	const handleCommand = async (command: RpcCommand): Promise<RpcResponse | undefined> => {
		const id = command.id;

		/**
		 * After a turn that wrote a new version at [place] (an edit's user message, a regenerated or retried
		 * reply): the first chat message the turn wrote is that version; it becomes the shown one at that place
		 * (the file's last choice decides what a reopen or a session switch shows and what the model sees).
		 * A reply stopped before it wrote anything (an empty aborted message, or none) does not: [previous] is
		 * shown again and the session goes back onto the shown path, so the model sees the reply it saw before.
		 */
		const recordShownVersion = (before: Set<string>, place: string | null, previous: string): boolean => {
			const fresh = session.sessionManager
				.getEntries()
				.find(
					(e) =>
						!before.has(e.id) &&
						e.type === "message" &&
						(e.message.role === "user" || e.message.role === "assistant"),
				);
			const empty =
				fresh?.type === "message" &&
				fresh.message.role === "assistant" &&
				fresh.message.stopReason === "aborted" &&
				!fresh.message.content.some(
					(c) =>
						(c.type === "text" && c.text.trim() !== "") ||
						(c.type === "thinking" && c.thinking.trim() !== "") ||
						c.type === "toolCall",
				);
			if (fresh && !empty) {
				session.sessionManager.appendCustomEntry("runmyai-shown", { parent: place, child: fresh.id });
				return true;
			}
			session.sessionManager.appendCustomEntry("runmyai-shown", { parent: place, child: previous });
			const deepest = shownMessagePath(session.sessionManager.getEntries()).at(-1);
			if (deepest) session.sessionManager.branch(deepest.id);
			session.refreshContext();
			return false;
		};

		switch (command.type) {
			// =================================================================
			// Prompting
			// =================================================================

			case "prompt": {
				// Start prompt handling immediately, but emit the authoritative response only after
				// prompt preflight succeeds. Queued and immediately handled prompts also count as success.
				let preflightSucceeded = false;
				// Extension commands run inside prompt(); defer shutdown requests until it settles.
				activeCommands++;
				// Pending job notices ride along ahead of this message.
				void jobRegistry.flushNextTurn(session.sessionId);
				// A new message after a Pause that stopped something carries the line saying what (once: the
				// paused reply is no longer the last one after it).
				if (!session.isStreaming) {
					const entries = session.sessionManager.getEntries();
					const paused = pausedReply(entries);
					const note = paused ? pauseNoteFor(entries, paused.id) : undefined;
					if (note) {
						void session.sendCustomMessage(
							{ customType: "runmyai-pause-note", content: appNote(note), display: false },
							{ deliverAs: "nextTurn" },
						);
					}
					// A new message after a paused reply works as steering that cut it: what the reply had written stays
					// (marked interrupted) and the model reads it with this message.
					if (
						paused?.type === "message" &&
						paused.message.role === "assistant" &&
						paused.message.content.some(
							(c) => (c.type === "text" && c.text !== "") || (c.type === "thinking" && c.thinking !== ""),
						)
					) {
						session.sessionManager.appendCustomEntry("runmyai-interrupted", { entryId: paused.id });
						session.refreshContext();
					}
				}
				void session
					.prompt(command.message ?? "", {
						images: command.images,
						content: command.content,
						attachments: command.attachments,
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
				const disposition = await session.steer(command.message, command.images, {
					source: "rpc",
					content: command.content,
					attachments: command.attachments,
				});
				return success(id, "steer", { disposition });
			}

			case "follow_up": {
				const disposition = await session.followUp(command.message, command.images, {
					source: "rpc",
					content: command.content,
					attachments: command.attachments,
				});
				return success(id, "follow_up", { disposition });
			}

			case "abort": {
				// Stop is a normal stop even while a custom screen waits for the
				// user: close the screens (with their closed message) first.
				cancelOpenCustomScreens();
				// A hidden pick the stopped turn never answered falls back
				// to the empty box (the app is told, per pick).
				jobRegistry.cancelSecretPicksForSession(session.sessionId);
				// What this Pause stops is kept with the paused message, for the line the model gets next.
				const cut = session.isStreaming ? runningSteps() : [];
				await session.abort();
				if (cut.length > 0) {
					const paused = [...session.sessionManager.getEntries()]
						.reverse()
						.find((e) => e.type === "message" && e.message.role === "assistant");
					if (
						paused?.type === "message" &&
						paused.message.role === "assistant" &&
						paused.message.stopReason === "aborted"
					) {
						session.sessionManager.appendCustomEntry("runmyai-pause-cut", { entryId: paused.id, cut });
					}
				}
				return success(id, "abort");
			}

			case "clear_queue": {
				return success(id, "clear_queue", session.clearQueue());
			}

			case "take_back_follow_up": {
				return success(id, "take_back_follow_up", { taken: session.takeBackFollowUp(command.message) });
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
				// A chat that is not the open one: its own file is opened, written and dropped
				// here; the open session is never switched or touched.
				let other: SessionManager | undefined;
				if (command.sessionPath !== undefined) {
					const path = command.sessionPath;
					if (
						typeof path !== "string" ||
						!isAbsolute(path) ||
						basename(path) !== "chat.jsonl" ||
						typeof command.chatId !== "string" ||
						!existsSync(path)
					) {
						return error(
							id,
							"set_chat_meta",
							"set_chat_meta sessionPath must be an existing absolute chat.jsonl with its chatId",
						);
					}
					if (resolve(path) !== resolve(session.sessionManager.getSessionFile() ?? "")) {
						try {
							other = SessionManager.open(path);
						} catch (e) {
							return error(id, "set_chat_meta", e instanceof Error ? e.message : String(e));
						}
						if (other.getSessionId() !== command.chatId) {
							return error(id, "set_chat_meta", "set_chat_meta sessionPath is not the file of that chat");
						}
					}
				}
				const sm = other ?? session.sessionManager;
				if (patch.bookmark) {
					// A chat that is not open names the message by node number (the n-th user or
					// assistant message entry in file order), as the app counts them.
					const entryId =
						patch.bookmark.entryId ??
						(other && typeof patch.bookmark.node === "number"
							? sm
									.getEntries()
									.filter(
										(e) =>
											e.type === "message" && (e.message.role === "user" || e.message.role === "assistant"),
									)[patch.bookmark.node]?.id
							: undefined);
					if (!entryId || !sm.getEntry(entryId)) {
						return error(
							id,
							"set_chat_meta",
							`Entry not found: ${patch.bookmark.entryId ?? patch.bookmark.node}`,
						);
					}
					sm.appendLabelChange(entryId, patch.bookmark.value ? "bookmark" : undefined);
				}
				const current = chatMetaFromEntries(sm.getEntries());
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
				if (changed) sm.appendCustomEntry("runmyai-chat", { ...next });
				if (other) {
					if (patch.title !== undefined && patch.title !== other.getSessionName())
						other.appendSessionInfo(patch.title);
					return success(id, "set_chat_meta", { chat: chatMetaSnapshot(other, other.getSessionName()) });
				}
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

			case "add_reply_records": {
				// What the app knows of a finished reply and the harness does not (its stats and thinking time, the
				// quoted rows of its user messages): kept in the chat file, so the app's view rebuilt from the file
				// has them (the reader takes runmyai-reply-stats / runmyai-rows).
				const reply = session.sessionManager.getEntry(command.entryId);
				if (reply?.type !== "message" || reply.message.role !== "assistant") {
					return error(id, "add_reply_records", `Not an assistant message: ${command.entryId}`);
				}
				// Every named user message is checked before anything is written: a bad one writes nothing.
				const isUser = (entryId: string) => {
					const user = session.sessionManager.getEntry(entryId);
					return user?.type === "message" && user.message.role === "user";
				};
				const rowItems = Array.isArray(command.rows) ? command.rows : [];
				const badRow = rowItems.find((item) => !isUser(item.entryId));
				if (badRow) return error(id, "add_reply_records", `Not a user message: ${badRow.entryId}`);
				let written = 0;
				const hasStats = command.stats != null && typeof command.stats === "object";
				const hasThinking = typeof command.thinkingMillis === "number" && Number.isFinite(command.thinkingMillis);
				if (hasStats || hasThinking) {
					session.sessionManager.appendCustomEntry("runmyai-reply-stats", {
						entryId: command.entryId,
						...(hasStats ? { stats: command.stats } : {}),
						...(hasThinking ? { thinkingMillis: Math.round(command.thinkingMillis as number) } : {}),
					});
					written++;
				}
				for (const item of rowItems) {
					session.sessionManager.appendCustomEntry("runmyai-rows", { entryId: item.entryId, rows: item.rows });
					written++;
				}
				return success(id, "add_reply_records", { written });
			}

			case "rewind": {
				// Back to before a user message: it and everything after it leave the chat (they stay in the file,
				// off the shown path). The files are put back by restore_to, when the user chose that.
				const guard = replyGuard();
				if (guard) return error(id, "rewind", guard);
				const target = session.sessionManager.getEntry(command.entryId);
				if (!target) return error(id, "rewind", `Entry not found: ${command.entryId}`);
				if (target.type !== "message" || target.message.role !== "user") {
					return error(id, "rewind", "rewind needs a user message");
				}
				const byId = new Map(session.sessionManager.getEntries().map((e) => [e.id, e] as const));
				const place = nearestMessageAncestorId(byId, target) ?? null;
				if (place) session.sessionManager.branch(place);
				else session.sessionManager.resetLeaf();
				// "Nothing shown after this place" until the next message is written there (see rewound).
				session.sessionManager.appendCustomEntry("runmyai-shown", { parent: place, child: null });
				// (a chat gone back to its start remembers no file)
				if (command.filesKept && place) session.sessionManager.appendCustomEntry(filesKeptEntryType, {});
				rewound = {
					sessionId: session.sessionId,
					place,
					entriesBefore: session.sessionManager.getEntries().length,
				};
				session.refreshContext();
				return success(id, "rewind", { leafId: place });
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
				const beforeRetry = new Set(session.sessionManager.getEntries().map((e) => e.id));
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
					.then(() => recordShownVersion(beforeRetry, userEntryId, command.entryId))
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

			case "resume": {
				const guard = replyGuard();
				if (guard) return error(id, "resume", guard);
				const entries = session.sessionManager.getEntries();
				const paused = pausedReply(entries);
				const last = shownMessagePath(entries).at(-1);
				// A reply cut by a crash: its half (the runmyai-partial deltas after its user message) is the base.
				const half =
					!paused && last?.type === "message" && last.message.role === "user"
						? halfReplyAfter(entries, last.id)
						: undefined;
				if (!paused && !half) return error(id, "resume", "Nothing to resume");
				const note = paused ? pauseNoteFor(entries, paused.id) : undefined;
				const before = new Set(entries.map((e) => e.id));
				const byId = new Map(entries.map((e) => [e.id, e] as const));
				const place = paused ? nearestMessageAncestorId(byId, paused) : null;
				let base: AssistantMessage | undefined;
				if (paused?.type === "message" && paused.message.role === "assistant") {
					// The resumed reply is written where the paused one was: a new version at its place.
					if (paused.parentId) session.sessionManager.branch(paused.parentId);
					else session.sessionManager.resetLeaf();
					const written = paused.message.content.some(
						(c) => (c.type === "text" && c.text !== "") || (c.type === "thinking" && c.thinking !== ""),
					);
					if (written && !note) base = paused.message;
				} else if (half && last) {
					session.sessionManager.branch(last.id);
					const model = session.model;
					base = {
						role: "assistant",
						content: [
							...(half.thinking
								? [
										{
											type: "thinking" as const,
											thinking: half.thinking,
											thinkingSignature: "reasoning_content",
										},
									]
								: []),
							...(half.text ? [{ type: "text" as const, text: half.text }] : []),
						],
						api: model?.api ?? "openai-completions",
						provider: model?.provider ?? "tokenwing",
						model: model?.id ?? "unknown",
						usage: {
							input: 0,
							output: 0,
							cacheRead: 0,
							cacheWrite: 0,
							totalTokens: 0,
							cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 },
						},
						stopReason: "aborted",
						timestamp: Date.now(),
					};
				}
				session.refreshContext();
				// Cut in a step (something was stopped): the line saying what goes in, and the turn carries on from
				// there; the model decides what to do.
				if (note) {
					await session.sendCustomMessage({
						customType: "runmyai-pause-note",
						content: appNote(note),
						display: false,
					});
				}
				// A reply written afresh reads the news that waited for this Resume before it writes (a job that
				// finished meanwhile, a password entered): handed over as a steer, it would come after its words.
				if (!base) await jobRegistry.flushNotices(session.sessionId, "now");
				const hasText = base?.content.some((c) => c.type === "text" && c.text !== "") ?? false;
				let preflightSucceeded = false;
				activeCommands++;
				void session
					.continueTurn({
						preflightResult: (disposition) => {
							preflightSucceeded = true;
							output(success(id, "resume", { disposition }));
							// News that waited for this Resume reaches the model at the resumed reply's next step.
							void jobRegistry.flushNotices(session.sessionId, "steer");
						},
						...(base
							? { resume: { message: base, continueFinalMessage: hasText ? "content" : "reasoning_content" } }
							: {}),
					})
					.then(() => {
						if (!paused) return;
						if (recordShownVersion(before, place, paused.id)) {
							session.sessionManager.appendCustomEntry("runmyai-resumed", { entryId: paused.id });
						}
					})
					.catch((e) => {
						if (!preflightSucceeded) output(error(id, "resume", e instanceof Error ? e.message : String(e)));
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
					const replyId = replyGroupOf(command.at);
					const changes: RpcFileChange[] = [];
					const recs = snapshotRecs();
					for (const folder of snapshotFolders()) {
						const repo = repoForFolder(folder);
						const range =
							command.toolCallId !== undefined
								? stepCommitsById(recs, folder, at, command.toolCallId)
								: command.step !== undefined
									? stepCommits(recs, folder, at, command.step, replyId)
									: turnCommits(recs, folder, at, replyId);
						if (!range?.before || !range.after) continue;
						if (!repo.hasCommit(range.before) || !repo.hasCommit(range.after)) continue;
						const attributed =
							command.toolCallId !== undefined
								? attributedStepPaths(recs, folder, at, command.toolCallId, repo)
								: undefined;
						for (const change of repo.diffEntries(range.before, range.after)) {
							if (attributed && !attributed.has(change.path)) continue;
							const entry: RpcFileChange = {
								path: join(folder, ...change.path.split("/")),
								kind: change.kind,
							};
							const diff = repo.diffText(range.before, range.after, change.path);
							if (diff) entry.diff = truncateHead(diff).content;
							changes.push(entry);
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
						const recs = snapshotRecs();
						const atTurn = turnEntryIdOf(command.at);
						let range: { before?: string; after?: string };
						if (command.toolCallId !== undefined) {
							range = stepCommitsById(recs, folder, atTurn, command.toolCallId);
						} else if (command.step !== undefined) {
							range = stepCommits(recs, folder, atTurn, command.step, replyGroupOf(command.at));
						} else {
							return error(id, "undo_file", "undo_file needs a step or a toolCallId");
						}
						if (!range.before || !repo.hasCommit(range.before)) {
							return error(id, "undo_file", "no snapshot for this step (it may have been pruned)");
						}
						const changed =
							command.toolCallId !== undefined
								? [...(attributedStepPaths(recs, folder, atTurn, command.toolCallId, repo) ?? [])]
								: range.after && repo.hasCommit(range.after)
									? repo.diffEntries(range.before, range.after).map((c) => c.path)
									: [];
						if (!changed.includes(rel)) {
							return error(id, "undo_file", "this file was not changed in this step");
						}
						// Absent in the before-snapshot is only "created by this
						// step" when it was not excluded then (oversized, ignored,
						// skipped) and is still byte-identical to the step's after
						// state; otherwise deleting it could take the user's file.
						const beforeTree = repo.treeFiles(range.before);
						if (!beforeTree.has(rel)) {
							if (isKeptOut(excludedAtCommit(recs, folder, range.before), rel)) {
								return error(
									id,
									"undo_file",
									"undo_file refused: the file was excluded from the snapshot before this step",
								);
							}
							if (range.after && repo.hasCommit(range.after)) {
								const afterEntry = repo.treeFiles(range.after).get(rel);
								let untouched = false;
								try {
									untouched =
										afterEntry !== undefined &&
										repo.filteredBlobSha(rel, readFileSync(target)) === afterEntry.sha;
								} catch {}
								if (!untouched) {
									return error(
										id,
										"undo_file",
										"undo_file refused: the file cannot be verified as this step's creation",
									);
								}
							}
						}
						const status = restoreSnapshotPath(repo, range.before, rel);
						if (status === "refused") {
							return error(id, "undo_file", "undo_file refused: the file is over the 5 MB undo limit");
						}
						recordUndo([target]);
						return success(id, "undo_file");
					}
					return error(id, "undo_file", "this file is not in the chat's folders, so it has no undo copy");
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
					const targetUser = turnEntryIdOf(command.at);
					const targetGroup = replyGroupOf(command.at);
					const targets = new Map<string, string | undefined>();
					for (const folder of snapshotFolders()) {
						if (command.phase === "before-turn") {
							// (a turn with no copy of its own changed no files: the folder before it is the folder before
							// the next turn that has one)
							let before: string | undefined;
							for (let ti = atIdx; ti < turns.length && before === undefined; ti++) {
								const range = turnCommits(
									recsBefore,
									folder,
									turns[ti]!,
									ti === atIdx ? targetGroup : replyGroupOf(turns[ti]!),
								);
								if (range) before = range.before;
							}
							targets.set(folder, before);
						} else {
							targets.set(folder, turnCommits(recsBefore, folder, targetUser, targetGroup)?.after);
						}
					}
					if (![...targets.values()].some(Boolean)) {
						return error(id, "restore_to", "restore_to refused: no snapshot for this turn (nothing to restore)");
					}
					// A folder snapshotted at the target turn must resolve to a
					// usable target commit; silently skipping it would rewind
					// half the folders and report success. Folders with no
					// records at that turn were not tracked then (added later).
					const missingFolders: string[] = [];
					for (const folder of snapshotFolders()) {
						const trackedAtTarget = recsBefore.some(
							(r) => r.at === targetUser && r.folders.some((f) => f.path === folder),
						);
						if (!trackedAtTarget) continue;
						const target = targets.get(folder);
						if (!target || !repoForFolder(folder).hasCommit(target)) missingFolders.push(folder);
					}
					if (missingFolders.length > 0) {
						return error(
							id,
							"restore_to",
							`restore_to refused: no usable snapshot for this turn in ${missingFolders.join(", ")} (it may have been pruned); nothing was restored`,
						);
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
					const left: string[] = [];
					const recsNow = snapshotRecs();
					const startIdx = atIdx;
					for (const folder of snapshotFolders()) {
						const target = targets.get(folder);
						if (!target) continue;
						const repo = repoForFolder(folder);
						if (!repo.hasCommit(target)) continue;
						// Mine only: the union of this chat's own step diffs in the
						// range. Paths the user (or another chat) changed between
						// turns are in whole-folder snapshots but in no step diff,
						// so they are never restored or deleted here.
						const mine = new Set<string>();
						const createdSha = new Map<string, string>();
						for (let ti = startIdx; ti < turns.length; ti++) {
							const r = turnCommits(recsNow, folder, turns[ti]!, replyGroupOf(turns[ti]!));
							if (!r?.before || !r.after || !repo.hasCommit(r.before) || !repo.hasCommit(r.after)) continue;
							const exclBefore = excludedAtCommit(recsNow, folder, r.before);
							const afterTree = repo.treeFiles(r.after);
							for (const c of repo.diffEntries(r.before, r.after)) {
								mine.add(c.path);
								if (c.kind === "added" && !isKeptOut(exclBefore, c.path)) {
									const sha = afterTree.get(c.path)?.sha;
									if (sha) createdSha.set(c.path, sha);
								}
							}
						}
						const targetTree = repo.treeFiles(target);
						const targetExcluded = excludedAtCommit(recsNow, folder, target);
						for (const relPath of mine) {
							if (!targetTree.has(relPath)) {
								// Absent at the target: delete only a verified own
								// creation (not excluded then, still byte-identical
								// to the creating step's after-state).
								const sha = createdSha.get(relPath);
								if (!sha || isKeptOut(targetExcluded, relPath)) continue;
								let untouched = false;
								try {
									untouched =
										repo.filteredBlobSha(relPath, readFileSync(join(folder, ...relPath.split("/")))) === sha;
								} catch {}
								if (!untouched) {
									if (existsSync(join(folder, ...relPath.split("/")))) left.push(relPath);
									continue;
								}
							}
							const status = restoreSnapshotPath(repo, target, relPath);
							if (status === "restored" || status === "deleted") {
								restored.push(join(folder, ...relPath.split("/")));
							}
						}
						if (command.phase !== "before-turn") continue;
						const undone = turns.slice(startIdx).flatMap((turn) => madeInTurn(recsNow, folder, turn) ?? []);
						if (undone.length > 0) left.push(...removeMadeFolders(repo, undone[0]!.before, undone));
					}
					recordUndo([...new Set(restored)], false);
					return success(id, "restore_to", { left });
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
					// Deduped before/after records ride read-only turns too, sharing
					// the previous commit: changed means a later commit actually
					// differs from the last commit at-or-before the target.
					const recsNow = snapshotRecs();
					let changed = false;
					for (const folder of snapshotFolders()) {
						const timeline = folderTimeline(recsNow, folder);
						// Baseline is the folders before the target turn (going back drops that turn too): its first
						// record (the reply's start). A turn with no records changed no files: the first record of the
						// next turn that has one. Without any, the last commit at-or-before its user entry.
						const turnsNow = userTurnIds();
						const fromIdx = turnsNow.indexOf(turnEntryIdOf(command.at));
						let baseRec: (typeof timeline)[number] | undefined;
						for (let ti = Math.max(fromIdx, 0); ti < turnsNow.length && !baseRec; ti++) {
							baseRec = timeline.find((x) => x.at === turnsNow[ti]);
						}
						baseRec ??= [...timeline].reverse().find((x) => x.index <= atIndex);
						// (new folders with no copied file in them count too, a program's caches do not)
						const had = new Set([...(baseRec?.dirs ?? []), ...(baseRec?.excluded ?? [])]);
						const newFolder = (x: (typeof timeline)[number]) =>
							baseRec?.dirs !== undefined &&
							[...(x.dirs ?? []), ...x.excluded].some((e) => !had.has(e) && !/(__pycache__|_cache)\/$/.test(e));
						if (
							timeline.some(
								(x) => x.index > (baseRec?.index ?? atIndex) && (x.commit !== baseRec?.commit || newFolder(x)),
							)
						) {
							changed = true;
							break;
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
					await jobRegistry.forgetSession(command.chatId);
					rmSync(join(dirname(dirname(runtimeHost.services.agentDir)), "undo", command.chatId), {
						recursive: true,
						force: true,
					});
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
				// The app re-sends set_model with every send, and setModel appends a model-change entry to the chat file:
				// a re-selection only takes the model's current details (the engine may have restarted at another
				// context size since).
				if (session.model?.provider !== model.provider || session.model?.id !== model.id) {
					await session.setModel(model);
				} else {
					session.agent.state.model = model;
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
				if (command.atNextPause) {
					await session.compactAtNextPause();
					return success(id, "compact");
				}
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

			case "context_usage": {
				// The ring card's breakdown: segment counts from the session
				// projection with the fit's counter, and — when the engine answers —
				// the exact whole-prompt total from /apply-template + /tokenize
				// (the installed engine has no input_tokens route), with the template
				// remainder absorbed into Instructions so the rows sum to the total.
				try {
					const settings = getTokenWingEngine(session.sessionId) ?? getActiveTokenWingEngine();
					const counter = createContextCounter(settings?.baseUrl ?? null, session.sessionId);
					const projection = session.sessionManager.buildSessionProjection();
					// (counts are kept by id: a shortened message goes by the edit that shortened it)
					const editIds = new Map<string, string>();
					for (const { sourceEntry } of projection.entries) {
						if (sourceEntry.type === "context_edit") editIds.set(sourceEntry.targetId, sourceEntry.id);
					}
					let earlier: number | null = null;
					let chat = 0;
					let files = 0;
					const oaiMessages: Record<string, unknown>[] = [];
					const textOf = (content: unknown): string => {
						if (typeof content === "string") return content;
						if (!Array.isArray(content)) return "";
						return (content as { type?: unknown; text?: unknown }[])
							.filter((p) => p.type === "text" && typeof p.text === "string")
							.map((p) => p.text as string)
							.join("");
					};
					for (const entry of projection.entries) {
						const src = entry.sourceEntry;
						// Only the newest compaction (projected first, with messages) contributes
						// the earlier row; older retained compactions project to nothing.
						if (src.type === "compaction" && entry.messages.length > 0) {
							earlier = (earlier ?? 0) + (await counter.text(src.summary)) + CONTEXT_FIT_MESSAGE_OVERHEAD;
							oaiMessages.push({ role: "user", content: src.summary });
							continue;
						}
						for (let mi = 0; mi < entry.messages.length; mi++) {
							const msg = entry.messages[mi];
							const role = (msg as { role: string }).role;
							const content = (msg as { content?: unknown }).content;
							const countId = `${editIds.get(src.id) ?? src.id}#${mi}`;
							const n = (await counter.message(countId, msg)) + CONTEXT_FIT_MESSAGE_OVERHEAD;
							if (role === "toolResult" || role === "bashExecution") {
								files += n;
								oaiMessages.push(
									role === "toolResult"
										? {
												role: "tool",
												tool_call_id: (msg as { toolCallId?: string }).toolCallId ?? "",
												content: textOf(content),
											}
										: { role: "user", content: textOf(content) },
								);
							} else {
								chat += n;
								if (role === "assistant") {
									const parts = Array.isArray(content) ? (content as { type?: unknown }[]) : [];
									const toolCalls = parts
										.filter((p) => p.type === "toolCall")
										.map((p) => {
											const tc = p as { id?: string; name?: string; arguments?: unknown };
											return {
												id: tc.id ?? "",
												type: "function",
												function: { name: tc.name ?? "", arguments: JSON.stringify(tc.arguments ?? {}) },
											};
										});
									// Thinking rides along in the assembled content: the segment counter
									// counts it (it recounts through reasoning content), so the template
									// total must contain it too or the rows over-sum.
									const thinkingText = Array.isArray(content)
										? (content as { type?: unknown; thinking?: unknown }[])
												.filter((p) => p.type === "thinking" && typeof p.thinking === "string")
												.map((p) => p.thinking as string)
												.join("\n")
										: "";
									oaiMessages.push({
										role: "assistant",
										content: [thinkingText, textOf(content)].filter(Boolean).join("\n") || null,
										...(toolCalls.length > 0 ? { tool_calls: toolCalls } : {}),
									});
								} else {
									oaiMessages.push({ role: "user", content: textOf(content) });
								}
							}
						}
					}
					const tools = session.agent.state.tools.map((t) => ({
						type: "function",
						function: { name: t.name, description: t.description, parameters: t.parameters },
					}));
					const systemPrompt = session.systemPrompt;
					let exactTotal: number | undefined;
					if (settings && !counter.fellBack) {
						try {
							const res = await fetch(`${settings.baseUrl}/apply-template`, {
								method: "POST",
								headers: { "Content-Type": "application/json" },
								body: JSON.stringify({
									messages: [{ role: "system", content: systemPrompt }, ...oaiMessages],
									tools,
								}),
							});
							if (res.ok) {
								const data = (await res.json()) as { prompt?: unknown };
								if (typeof data.prompt === "string") {
									exactTotal = await tokenizeText(settings.baseUrl, data.prompt, fetch);
								}
							}
						} catch {
							exactTotal = undefined;
						}
					}
					// The rows always sum to the total: when the templated total
					// cannot cover the counted segments (template assembly diverged — images,
					// thinking the template drops), fall back to the segment sum and say so
					// with exact=false instead of clamping instructions at 0 and over-summing.
					const others = (earlier ?? 0) + chat + files;
					const sysTools = (await counter.text(systemPrompt)) + (await counter.text(JSON.stringify(tools)));
					let tokens = others + sysTools;
					let useExact = false;
					if (exactTotal !== undefined && exactTotal >= others) {
						tokens = exactTotal;
						useExact = true;
					}
					return success(id, "context_usage", {
						tokens,
						contextWindow: session.model?.contextWindow ?? 0,
						exact: useExact,
						rows: {
							instructions: tokens - others,
							earlier,
							chat,
							files,
						},
					});
				} catch (e) {
					return error(id, "context_usage", e instanceof Error ? e.message : String(e));
				}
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
				const includeDisabled = command.includeDisabled === true;
				if (command.folder !== undefined && command.folder !== "" && !isAbsolute(command.folder)) {
					return error(id, "get_commands", "get_commands folder must be an absolute path");
				}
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
				// list; switched-off and broken skills are hidden unless this is a Settings
				// read (includeDisabled), which also gets each entry's missing needs checked.
				// Loader duplicates of catalog names drop.
				const catalogNames = new Set<string>();
				const skillMeta = readChatMetaData();
				const catalog = getSkillCatalog({
					projectDir: command.folder === undefined ? skillMeta.mainFolder : command.folder || null,
					oursDir: join(dirname(dirname(runtimeHost.services.agentDir)), "skills"),
					sessionId: session.sessionId,
				});
				const installedSkillNames = [
					...new Set(
						catalog.filter((e) => !e.shadowed && !e.disabled && e.description.trim() !== "").map((e) => e.name),
					),
				];
				const nodeModulesDir = skillsNodeModulesFor(runtimeHost.services.agentDir) ?? null;
				for (const entry of catalog) {
					const broken = entry.description.trim() === "";
					// Every catalog name suppresses the loader's duplicate, even a
					// disabled/broken one hidden below.
					catalogNames.add(entry.name);
					if (!includeDisabled && (entry.disabled || broken)) continue;
					const needsMissing = includeDisabled
						? await checkSkillNeeds(entry.needs, {
								pythonPath: skillsPythonPathFor(runtimeHost.services.agentDir) ?? null,
								nodeModulesDir,
								installedSkillNames,
								baseDir: entry.baseDir,
							})
						: undefined;
					commands.push({
						name: `skill:${entry.name}`,
						description: entry.description,
						source: "skill",
						sourceInfo: entry.sourceInfo,
						skillSource: entry.sourceLabel,
						skillPath: entry.filePath,
						...(entry.shadowed ? { shadowed: true } : {}),
						skillNeeds: entry.needs,
						...(entry.savedPrompt ? { savedPrompt: true } : {}),
						...(entry.disableModelInvocation ? { disableModelInvocation: true } : {}),
						...(entry.argumentHint ? { argumentHint: entry.argumentHint } : {}),
						...(entry.storeOrigin ? { storeOrigin: entry.storeOrigin } : {}),
						...(entry.disabled ? { disabled: true } : {}),
						...(entry.diagnostics.length > 0 ? { diagnostics: entry.diagnostics } : {}),
						...(needsMissing
							? {
									needsMissing: {
										programs: needsMissing.missingPrograms,
										python: needsMissing.missingPython,
										node: needsMissing.missingNode,
										keys: needsMissing.missingKeys,
										references: needsMissing.missingReferences,
										files: needsMissing.missingFiles,
									},
								}
							: {}),
					});
				}

				for (const skill of session.resourceLoader.getSkills().skills) {
					if (catalogNames.has(skill.name)) continue;
					if (!skillFileCompatibilityAllows(skill.filePath)) continue;
					if (!includeDisabled && isSkillDisabled(skill.name, session.sessionId)) continue;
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
				const sampling: Record<string, number> = {};
				if (command.sampling !== undefined) {
					if (typeof command.sampling !== "object" || command.sampling === null) {
						return error(id, "set_engine", "set_engine sampling must be an object of numbers");
					}
					for (const [key, value] of Object.entries(command.sampling)) {
						if (!SAMPLING_KEYS.has(key) || typeof value !== "number" || !Number.isFinite(value)) {
							return error(id, "set_engine", `set_engine sampling: ${key} is not a sampling number`);
						}
						sampling[key] = value;
					}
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
					...(command.modelName?.trim() ? { modelName: command.modelName.trim() } : {}),
					...(Object.keys(sampling).length > 0 ? { sampling } : {}),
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
					...(j.noWake ? { noWake: true } : {}),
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
				if (command.chatId !== undefined) {
					const stopping = await jobRegistry.stopSession(command.chatId);
					return success(id, "stop_all_jobs", { stopping });
				}
				const stopping = await jobRegistry.stopAllJobs("user", command.appClosing === true);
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
				// Answered at once (a delivery when idle starts a reply, which is followed by its events); nothing
				// waiting means no reply starts: "handled".
				const sessionId = command.sessionId ?? session.sessionId;
				const delivered = jobRegistry.pendingNotices(sessionId).length;
				if (delivered === 0) return success(id, "deliver_notices", { delivered, disposition: "handled" });
				void jobRegistry.deliverNotices(sessionId);
				return success(id, "deliver_notices", { delivered });
			}

			case "end_waiting": {
				const jobIds = jobRegistry.endWaiting(command.sessionId ?? session.sessionId);
				return success(id, "end_waiting", { jobIds });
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
				const { jobId, created, spoolPath, historyB64, seq } = await jobRegistry.openTerminal(command.sessionId, {
					argv: [shell.shell],
					cwd: command.cwd || session.sessionManager.getCwd(),
					spoolPath: command.spoolPath,
				});
				return success(id, "terminal_open", { jobId, created, cols: 120, rows: 30, spoolPath, historyB64, seq });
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

			case "set_skill_keys": {
				if (!Array.isArray(command.keys) || command.keys.length > 200) {
					return error(id, "set_skill_keys", "set_skill_keys keys must be a list of at most 200 names");
				}
				for (const key of command.keys) {
					if (typeof key !== "string" || key.length > 128 || !/^[A-Za-z_][A-Za-z0-9_]*$/.test(key)) {
						return error(id, "set_skill_keys", "set_skill_keys entries must be environment variable names");
					}
				}
				setSavedSkillKeys(command.keys);
				return success(id, "set_skill_keys", {});
			}

			case "set_chat_settings": {
				const settings = chatSettingsOf(command);
				if (typeof settings === "string") return error(id, "set_chat_settings", settings);
				// No session named: this bind's chat (the app re-sends on every bind).
				const sessionId = command.sessionId ?? session.sessionId;
				// The undo limit and skip patterns are process-wide: only the current bind's own push sets them (a
				// value resets the limit, null back to the 2 GB default; absent keeps the last one). Disabled
				// skills are per-session, stored under their own session either way.
				if (sessionId === session.sessionId) {
					if (settings.undoLimitBytes !== undefined) undoLimitBytes = settings.undoLimitBytes ?? 2_000_000_000;
					if (settings.undoSkipPatterns !== undefined) setUndoSkipPatterns(settings.undoSkipPatterns);
				}
				if (settings.skillsDisabled !== undefined) setDisabledSkills(settings.skillsDisabled, sessionId);
				pruneUndoNow();
				return success(id, "set_chat_settings", { sessionId });
			}

			case "password_input": {
				const savedName =
					typeof command.savedName === "string" && command.savedName.length > 0 ? command.savedName : undefined;
				await jobRegistry.passwordInput(command.jobId, command.value, savedName);
				return success(id, "password_input", {});
			}

			case "password_cancel": {
				await jobRegistry.passwordCancel(command.jobId);
				return success(id, "password_cancel", {});
			}

			case "secret_pick": {
				const entries = Array.isArray(command.entries)
					? command.entries.filter(
							(e): e is { id: string; name: string; uses: Array<{ program: string; target: string }> } =>
								!!e &&
								typeof e === "object" &&
								typeof e.id === "string" &&
								typeof e.name === "string" &&
								Array.isArray(e.uses),
						)
					: [];
				try {
					const pickId = await jobRegistry.requestSecretPick({
						jobId: command.jobId,
						promptTail: command.promptTail ?? "",
						commandLabel: command.commandLabel ?? "",
						entries,
					});
					return success(id, "secret_pick", { pickId });
				} catch (err) {
					return error(id, "secret_pick", err instanceof Error ? err.message : String(err));
				}
			}

			case "secret_fill_response": {
				// The app's answer to one secret_fill_request (its id is the
				// request's). No command response goes back for it. The
				// value only transits in memory here: never logged.
				jobRegistry.answerSecretFill(command.id, command.value ?? null);
				return undefined;
			}

			case "secret_save_response": {
				jobRegistry.answerSecretSave(command.id, command.saved === true, command.name);
				return undefined;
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

			case "get_connectors": {
				const actions = getConnectorActions();
				if (!actions) return error(id, "get_connectors", "Connectors are not available in this session.");
				return success(id, "get_connectors", { connectors: await actions.statuses() });
			}

			case "sign_in_connector": {
				const actions = getConnectorActions();
				if (!actions) return error(id, "sign_in_connector", "Connectors are not available in this session.");
				const started = await actions.signIn(command.name);
				if (!started.startsWith("http://") && !started.startsWith("https://")) {
					return error(id, "sign_in_connector", started);
				}
				return success(id, "sign_in_connector", { authorizationUrl: started });
			}

			case "cancel_sign_in_connector": {
				const actions = getConnectorActions();
				if (!actions) return error(id, "cancel_sign_in_connector", "Connectors are not available in this session.");
				actions.cancelSignIn(command.name);
				return success(id, "cancel_sign_in_connector", { ok: true });
			}

			case "retry_connector": {
				const actions = getConnectorActions();
				if (!actions) return error(id, "retry_connector", "Connectors are not available in this session.");
				const failure = await actions.retry(command.name);
				return failure ? error(id, "retry_connector", failure) : success(id, "retry_connector", { ok: true });
			}

			case "sign_out_connector": {
				const actions = getConnectorActions();
				if (!actions) return error(id, "sign_out_connector", "Connectors are not available in this session.");
				return success(id, "sign_out_connector", { removed: await actions.signOut(command.name) });
			}

			case "acknowledge_tools_changed": {
				const actions = getConnectorActions();
				if (!actions)
					return error(id, "acknowledge_tools_changed", "Connectors are not available in this session.");
				actions.acknowledgeToolsChanged(command.name);
				return success(id, "acknowledge_tools_changed", { ok: true });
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
