/**
 * Per-session TokenWing engine settings and engine-event fan-out.
 *
 * The app sets its engine per chat over RPC (`set_engine`); the tokenwing
 * provider looks the settings up by Pi session id at stream time so two
 * chats never share a conversation id. Settings live only in memory.
 */

export interface TokenWingThinking {
	enabled: boolean;
	effort?: string;
}

export interface TokenWingEngineSettings {
	baseUrl: string;
	conversationId: string;
	thinking?: TokenWingThinking;
}

export type TokenWingEngineEvent =
	| {
			type: "engine_progress";
			provider: string;
			model: string;
			processed: number;
			total: number;
			cache: number;
			timeMs: number;
	  }
	| { type: "engine_timings"; provider: string; model: string; timings: Record<string, unknown> };

type EngineEventHandler = (event: TokenWingEngineEvent) => void;

const settingsBySession = new Map<string, TokenWingEngineSettings>();
const eventHandlers = new Set<EngineEventHandler>();
let lastSetSettings: TokenWingEngineSettings | undefined;

/** Record the engine settings for one Pi session (called by RPC `set_engine`). */
export function setTokenWingEngine(sessionId: string, settings: TokenWingEngineSettings): void {
	settingsBySession.set(sessionId, settings);
	lastSetSettings = settings;
}

/** Remove a session's engine settings. */
export function clearTokenWingEngine(sessionId: string): void {
	settingsBySession.delete(sessionId);
}

/**
 * Settings for a stream's session id. Falls back to the only configured
 * engine when the caller carries no session id (or an unknown one, e.g. a
 * summarization routing id) and exactly one engine is configured.
 */
export function getTokenWingEngine(sessionId: string | undefined): TokenWingEngineSettings | undefined {
	if (sessionId) {
		const exact = settingsBySession.get(sessionId);
		if (exact) return exact;
	}
	if (settingsBySession.size === 1) return [...settingsBySession.values()][0];
	return undefined;
}

/** The most recently set engine settings, regardless of session (auth/refresh have no session context). */
export function getActiveTokenWingEngine(): TokenWingEngineSettings | undefined {
	return lastSetSettings;
}

/** Subscribe to engine progress/timings events. Returns an unsubscribe function. */
export function onTokenWingEngineEvent(handler: EngineEventHandler): () => void {
	eventHandlers.add(handler);
	return () => {
		eventHandlers.delete(handler);
	};
}

export function emitTokenWingEngineEvent(event: TokenWingEngineEvent): void {
	for (const handler of eventHandlers) {
		try {
			handler(event);
		} catch {
			// A broken listener must not fail the model call.
		}
	}
}

/** Test helper: drop all settings and listeners. */
export function resetTokenWingEngineState(): void {
	settingsBySession.clear();
	eventHandlers.clear();
	lastSetSettings = undefined;
}

/**
 * Whether a model has a thinking switch the engine configures through
 * `chat_template_kwargs`, mirroring the app: Qwen (effort levels) and Ling
 * (on/off) do; Flint always thinks and gets nothing sent.
 */
export function tokenWingModelHasThinkingSwitch(modelId: string): boolean {
	const id = modelId.toLowerCase();
	return id.includes("qwen") || id.includes("ling");
}

/** The `chat_template_kwargs` value for a model, or undefined when nothing should be sent. */
export function tokenWingChatTemplateKwargs(
	settings: TokenWingEngineSettings,
	modelId: string,
): { enable_thinking: boolean; reasoning_effort?: string } | undefined {
	if (!settings.thinking || !tokenWingModelHasThinkingSwitch(modelId)) return undefined;
	const { enabled, effort } = settings.thinking;
	return {
		enable_thinking: enabled,
		...(enabled && effort ? { reasoning_effort: effort } : {}),
	};
}

const SIDE_REQUEST = Symbol("tokenwingSideRequest");

/**
 * Mark stream options as a side request whose engine state must not be
 * saved (`cache_disk_save: false`). Internal: compaction's fresh context
 * and the hidden password question will use this later.
 */
export function asTokenWingSideRequest<T extends object>(options: T): T {
	return Object.defineProperty({ ...options }, SIDE_REQUEST, { value: true, enumerable: true });
}

export function isTokenWingSideRequest(options: unknown): boolean {
	return (
		typeof options === "object" &&
		options !== null &&
		SIDE_REQUEST in options &&
		(options as Record<symbol, unknown>)[SIDE_REQUEST] === true
	);
}
