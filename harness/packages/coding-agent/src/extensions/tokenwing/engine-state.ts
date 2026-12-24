/**
 * Per-session TokenWing engine settings and engine-event fan-out.
 *
 * The app sets its engine per chat over RPC (`set_engine`); the tokenwing
 * provider looks the settings up by Pi session id at stream time so two
 * chats never share a conversation id. RPC mode also saves the settings in
 * the chat's session file (custom entry) and restores them on switch/resume,
 * so a harness restart does not lose the binding; the app's re-send of
 * `set_engine` remains a safety net. Nothing secret is ever stored.
 */

export interface TokenWingThinking {
	enabled: boolean;
	effort?: string;
}

export interface TokenWingEngineSettings {
	baseUrl: string;
	conversationId: string;
	thinking?: TokenWingThinking;
	/** Reply-length cap in tokens, only when the app set one; absent means the engine decides (no cap sent). */
	maxOutputTokens?: number;
	/**
	 * Whether the engine takes images for this chat, decided by the app (it
	 * knows how it started the engine). Absent means the provider falls back
	 * to the `/v1/models` capability list.
	 */
	vision?: boolean;
	/** The model's human name (for the date / system / model line); a change of it is saved in the chat file. */
	modelName?: string;
	/** The model maker's sampling settings for the chat's thinking state (temperature, top_p, top_k, min_p, presence_penalty). */
	sampling?: Record<string, number>;
	/**
	 * Only make the engine save the opening of a new chat, for each of these thinking states: a request reads the
	 * opening and writes nothing, and the turn ends with a word of our own. (`{}`: a model without a thinking switch)
	 */
	openings?: Partial<TokenWingThinking>[];
}

export type TokenWingEngineEvent =
	| {
			type: "engine_progress";
			provider: string;
			model: string;
			sessionId: string;
			processed: number;
			total: number;
			cache: number;
			timeMs: number;
	  }
	| { type: "engine_timings"; provider: string; model: string; sessionId: string; timings: Record<string, unknown> }
	| {
			type: "engine_timings_partial";
			provider: string;
			model: string;
			sessionId: string;
			timings: Record<string, unknown>;
	  };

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
 * The session-file custom entry type holding a chat's engine settings.
 * Pi custom entries persist extension state across reloads and do not
 * participate in LLM context (unlike custom_message entries).
 */
export const tokenWingEngineEntryType = "tokenwing-engine";

/**
 * Validates settings read back from a session file (stored wire data):
 * only non-secret fields survive, and a damaged entry yields undefined.
 */
export function tokenWingEngineFromEntryData(data: unknown): TokenWingEngineSettings | undefined {
	if (typeof data !== "object" || data === null) return undefined;
	const { baseUrl, conversationId, thinking, maxOutputTokens, vision, modelName } = data as Record<string, unknown>;
	if (typeof baseUrl !== "string" || !baseUrl.trim()) return undefined;
	if (typeof conversationId !== "string" || !conversationId.trim()) return undefined;
	const settings: TokenWingEngineSettings = {
		baseUrl: baseUrl.trim().replace(/\/+$/, ""),
		conversationId: conversationId.trim(),
	};
	if (thinking !== undefined) {
		if (typeof thinking !== "object" || thinking === null) return undefined;
		const { enabled, effort } = thinking as Record<string, unknown>;
		if (typeof enabled !== "boolean") return undefined;
		if (effort !== undefined && typeof effort !== "string") return undefined;
		settings.thinking = { enabled, ...(effort ? { effort } : {}) };
	}
	if (maxOutputTokens !== undefined) {
		if (typeof maxOutputTokens !== "number" || !Number.isFinite(maxOutputTokens) || maxOutputTokens <= 0)
			return undefined;
		settings.maxOutputTokens = maxOutputTokens;
	}
	if (vision !== undefined) {
		if (typeof vision !== "boolean") return undefined;
		settings.vision = vision;
	}
	if (typeof modelName === "string" && modelName.trim()) settings.modelName = modelName.trim();
	return settings;
}

/** Field-wise equality of two engine settings (for deduping saved entries). */
export function tokenWingEngineSettingsEqual(a: TokenWingEngineSettings, b: TokenWingEngineSettings): boolean {
	return (
		a.baseUrl === b.baseUrl &&
		a.conversationId === b.conversationId &&
		a.maxOutputTokens === b.maxOutputTokens &&
		a.vision === b.vision &&
		a.modelName === b.modelName &&
		a.thinking?.enabled === b.thinking?.enabled &&
		a.thinking?.effort === b.thinking?.effort
	);
}

/**
 * Restores the latest saved engine settings for [sessionId] from [entries]
 * (the session file's custom entries). True when settings were restored.
 * A null-data entry is an explicit clear (appended on fork/clone): it wins
 * over older entries and restores nothing. Damaged non-null entries are
 * skipped in favour of older valid ones.
 */
export function restoreTokenWingEngine(
	sessionId: string,
	entries: readonly { type: string; customType?: string; data?: unknown }[],
): boolean {
	for (let i = entries.length - 1; i >= 0; i--) {
		const entry = entries[i];
		if (entry.type !== "custom" || entry.customType !== tokenWingEngineEntryType) continue;
		if (entry.data === null) return false;
		const settings = tokenWingEngineFromEntryData(entry.data);
		if (!settings) continue;
		setTokenWingEngine(sessionId, settings);
		return true;
	}
	return false;
}

/**
 * Settings for a stream's session id: exact binding only. A chat must never
 * silently use another chat's engine (conversation id, thinking, cap), so a
 * missing or unknown id yields undefined and the caller reports not-set.
 * Summarization/side requests pass the real session id (see AgentSession).
 */
export function getTokenWingEngine(sessionId: string | undefined): TokenWingEngineSettings | undefined {
	if (!sessionId) return undefined;
	return settingsBySession.get(sessionId);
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
 * The `chat_template_kwargs` value for a request, or undefined when nothing
 * should be sent. The app owns the thinking switch per model: it includes a
 * thinking object in `set_engine` only for models that have one (Qwen, Ling),
 * and leaves it out otherwise (e.g. Flint, which always thinks).
 */
export function tokenWingChatTemplateKwargs(
	settings: TokenWingEngineSettings,
): { enable_thinking: boolean; reasoning_effort?: string } | undefined {
	if (!settings.thinking) return undefined;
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
