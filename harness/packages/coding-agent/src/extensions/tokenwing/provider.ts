import {
	type Api,
	type AssistantMessage,
	type AssistantMessageEventStream,
	createAssistantMessageEventStream,
	type Model,
	type Provider,
	type SimpleStreamOptions,
	type StreamFunction,
	type StreamOptions,
} from "@earendil-works/pi-ai";
import { stream, streamSimple } from "@earendil-works/pi-ai/compat";
import {
	emitTokenWingEngineEvent,
	getActiveTokenWingEngine,
	getTokenWingEngine,
	isTokenWingSideRequest,
	type TokenWingEngineSettings,
	tokenWingChatTemplateKwargs,
} from "./engine-state.ts";
import { cleanInvisible } from "./invisible.ts";
import { sharedOpeningEnds } from "./opening.ts";

const PROVIDER_ID = "tokenwing";

/**
 * Per chat (conversation id): ends the repeated stop of that chat's aborted request. The chat's next request calls
 * it before it is sent, so a stop meant for the old request can never cancel the new one.
 */
const endStopOfChat = new Map<string, () => Promise<void>>();

/**
 * The engine's `/v1/models` shape (llama.cpp `get_res_model_info` in
 * server-context.cpp): each entry's running context size is `meta.n_ctx`
 * (per-slot context); `meta.n_ctx_train` is only the trained length.
 */
interface EngineModelsResponse {
	data?: Array<{
		id?: string;
		name?: string;
		meta?: { n_ctx?: number; n_ctx_train?: number };
		capabilities?: string[];
	}>;
}

/** The engine reported no usable context size: a clear caller-visible error, never a guessed window. */
export class TokenWingContextError extends Error {
	constructor(message: string) {
		super(message);
		this.name = "TokenWingContextError";
	}
}

function usableContextSize(value: unknown): number | undefined {
	return typeof value === "number" && Number.isFinite(value) && value > 0 ? value : undefined;
}

/** The running context from `/props` (`default_generation_settings.n_ctx`), or undefined. */
async function fetchPropsContextSize(
	settings: TokenWingEngineSettings,
	signal: AbortSignal,
): Promise<number | undefined> {
	try {
		const response = await globalThis.fetch(engineUrl(settings.baseUrl, "/props"), {
			signal,
			headers: { "X-Conversation-Id": settings.conversationId },
		});
		if (!response.ok) return undefined;
		const payload = (await response.json()) as { default_generation_settings?: { n_ctx?: unknown } };
		return usableContextSize(payload.default_generation_settings?.n_ctx);
	} catch {
		return undefined;
	}
}

function engineUrl(baseUrl: string, path: string): string {
	return `${baseUrl.replace(/\/+$/, "")}${path.startsWith("/") ? path : `/${path}`}`;
}

function toTokenWingModel(
	entry: NonNullable<EngineModelsResponse["data"]>[number],
	settings: TokenWingEngineSettings,
	propsContextWindow?: number,
): Model<"openai-completions"> {
	const id = entry.id ?? "model";
	// The running context the engine reports in meta.n_ctx; /props is the
	// fallback. Guessing (the old silent 32768) sizes compaction wrong.
	const contextWindow = usableContextSize(entry.meta?.n_ctx) ?? propsContextWindow;
	if (contextWindow === undefined) {
		throw new TokenWingContextError(
			`TokenWing engine did not report a context size for model "${id}" ` +
				`(/v1/models had no meta.n_ctx and /props had no n_ctx), so no context window was guessed. ` +
				`Start the engine and call set_engine again.`,
		);
	}
	return {
		id,
		name: entry.name ?? id,
		api: "openai-completions",
		provider: PROVIDER_ID,
		baseUrl: settings.baseUrl,
		reasoning: true,
		// Pi must never send its own reasoning fields to this engine: thinking
		// reaches it only through set_engine's chat_template_kwargs (see
		// createEngineFetch). A top-level reasoning_effort makes the engine pass
		// it into the chat template, where it conflicts with enable_thinking.
		compat: {
			supportsReasoningEffort: false,
			supportsThinkingTokenBudget: false,
		},
		// The app's set_engine vision decides when given (it knows how it
		// started the engine); otherwise the /v1/models capability list does.
		input: (settings.vision ?? entry.capabilities?.includes("vision")) ? ["text", "image"] : ["text"],
		cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
		contextWindow,
		// No fixed reply cap: the most this model can ever emit is its context
		// window. The wire cap is governed by set_engine's maxOutputTokens
		// (see createEngineFetch), not by this field.
		maxTokens: contextWindow,
	};
}

/** The error text of a reply cut because the engine's program is gone (the app knows it by this text). */
export const ENGINE_GONE = "The engine stopped.";

/**
 * Whether nothing listens at the engine's address any more: its program ended. Asked a few times, as a connection can
 * break a moment before the program is gone (Windows takes about 2 s to refuse); an engine that is only busy or answers
 * with an error is there.
 */
async function engineGone(settings: TokenWingEngineSettings, fetchFn: typeof globalThis.fetch): Promise<boolean> {
	for (let i = 0; i < 3; i++) {
		if (i > 0) await new Promise((resolve) => setTimeout(resolve, 150));
		try {
			const answer = await fetchFn(engineUrl(settings.baseUrl, "/health"), { signal: AbortSignal.timeout(5_000) });
			await answer.body?.cancel();
		} catch (error) {
			const cause = (error as { cause?: { code?: string } }).cause;
			if (cause?.code === "ECONNREFUSED") return true;
		}
	}
	return false;
}

/**
 * A reply of [stream] that failed because the engine is gone ends as a stopped one: its words stay, asking the same
 * address again is pointless, and Resume goes on from there once the engine runs again. Only the failure is held back
 * until that is known; everything before it passes as it comes.
 */
function stoppedWhenEngineGone(
	stream: AssistantMessageEventStream,
	settings: TokenWingEngineSettings,
	fetchFn: typeof globalThis.fetch,
): AssistantMessageEventStream {
	const push = stream.push.bind(stream);
	const end = stream.end.bind(stream);
	let failed: Promise<void> | undefined;
	stream.push = (event) => {
		if (event.type !== "error" || event.reason !== "error") return push(event);
		failed = engineGone(settings, fetchFn).then((gone) => {
			if (!gone) return push(event);
			event.error.stopReason = "aborted";
			event.error.errorMessage = ENGINE_GONE;
			push({ ...event, reason: "aborted" });
		});
	};
	stream.end = (result) => {
		if (failed) void failed.then(() => end(result));
		else end(result);
	};
	return stream;
}

/** A reply of [stream] that the engine ended because [signal] stopped it is a stopped one, not one at its end. */
function endedWhenStopped(
	stream: AssistantMessageEventStream,
	signal: AbortSignal | undefined,
	/** The reply as the model wrote it, once the engine ended it. */
	written: () => Promise<string | undefined> | undefined,
): AssistantMessageEventStream {
	const push = stream.push.bind(stream);
	const end = stream.end.bind(stream);
	let stopped: Promise<void> | undefined;
	stream.push = (event) => {
		if (event.type !== "done" || !signal?.aborted) return push(event);
		stopped = Promise.resolve(written()).then((text) => {
			const message = event.message;
			message.stopReason = "aborted";
			message.errorMessage = "Request was aborted";
			const cut =
				text && message.content.some((b) => b.type === "toolCall") ? afterThinking(message, text) : undefined;
			if (cut) message.cutText = cut;
			push({ type: "error", reason: "aborted", error: message });
		});
	};
	stream.end = (result) => {
		if (stopped) void stopped.then(() => end(result));
		else end(result);
	};
	return stream;
}

/** What [written] (the whole reply of [message], as the model wrote it) holds after its thinking. */
function afterThinking(message: AssistantMessage, written: string): string | undefined {
	const thinking = message.content.find((b) => b.type === "thinking")?.thinking.trim();
	if (!thinking) return written;
	const at = written.indexOf(thinking);
	return at < 0 ? undefined : written.slice(at + thinking.length).replace(/^\s*<\/\w+>/, "");
}

/** Tell the engine to stop its work on this chat at once (its stream DELETE). */
export async function stopTokenWingStream(
	settings: TokenWingEngineSettings,
	fetchFn: typeof globalThis.fetch = globalThis.fetch,
): Promise<void> {
	try {
		await fetchFn(engineUrl(settings.baseUrl, `/v1/stream?conv_id=${encodeURIComponent(settings.conversationId)}`), {
			method: "DELETE",
			signal: AbortSignal.timeout(5_000),
		});
	} catch {
		// The engine may already be gone; stopping is best-effort.
	}
}

/**
 * Ask the engine to end the reply it is writing now, with every word written so far: the reply as the model wrote it
 * ("" from an engine that does not say), or undefined when it does not end it.
 */
async function finishTokenWingReply(
	settings: TokenWingEngineSettings,
	id: string,
	fetchFn: typeof globalThis.fetch,
): Promise<string | undefined> {
	try {
		const answer = await fetchFn(engineUrl(settings.baseUrl, "/v1/chat/completions/control"), {
			method: "POST",
			headers: { "Content-Type": "application/json" },
			body: JSON.stringify({ id, action: "finish" }),
			signal: AbortSignal.timeout(1_000),
		});
		if (!answer.ok || !answer.headers.get("content-type")?.includes("json")) return undefined;
		const { success, text } = (await answer.json()) as { success?: unknown; text?: unknown };
		return success === true ? (typeof text === "string" ? text : "") : undefined;
	} catch {
		return undefined;
	}
}

/** How long a stopped reply's last words are waited for. */
const LAST_WORDS_MS = 1_500;

interface EngineChunkInfo {
	progress?: { processed?: number; total?: number; cache?: number; time_ms?: number };
	timings?: Record<string, unknown>;
}

function readEngineChunk(line: string): EngineChunkInfo | undefined {
	const trimmed = line.trim();
	if (!trimmed.startsWith("data:")) return undefined;
	const data = trimmed.slice(5).trim();
	if (!data || data === "[DONE]") return undefined;
	try {
		const json = JSON.parse(data) as { prompt_progress?: EngineChunkInfo["progress"]; timings?: unknown };
		const info: EngineChunkInfo = {};
		if (json.prompt_progress && typeof json.prompt_progress === "object") info.progress = json.prompt_progress;
		if (json.timings && typeof json.timings === "object") info.timings = json.timings as Record<string, unknown>;
		return info.progress || info.timings ? info : undefined;
	} catch {
		return undefined;
	}
}

/**
 * Wrap a fetch so engine fields are added to every chat-completions body and
 * the SSE response is teed for prompt progress / final timings.
 */
function createEngineFetch(
	baseFetch: typeof globalThis.fetch,
	settings: TokenWingEngineSettings,
	model: Model<"openai-completions">,
	sessionId: string,
	sideRequest: boolean,
	onTimingsDone: (timings: Record<string, unknown>) => void,
	onTapDone: () => void,
	/** The reply's id, with its first word. */
	onWriting: (id: string) => void,
	continueFinalMessage?: "content" | "reasoning_content",
	readAhead?: boolean,
): typeof globalThis.fetch {
	return async (input, init) => {
		let body = init?.body;
		if (typeof body === "string") {
			try {
				const json = JSON.parse(body) as Record<string, unknown>;
				// Belt and braces: no Pi reasoning field ever reaches the engine,
				// even from a restored model or a caller-supplied compat.
				delete json.reasoning_effort;
				delete json.reasoning;
				delete json.thinking;
				json.timings_per_token = true;
				json.return_progress = true;
				// Reply-length cap: only the app's explicit maxOutputTokens is
				// sent. Pi's completions layer fills max_completion_tokens from
				// the model's maxTokens (openai-completions buildBaseOptions);
				// without an app cap the engine decides, so strip both fields.
				if (settings.maxOutputTokens === undefined) {
					delete json.max_completion_tokens;
					delete json.max_tokens;
				} else {
					json.max_completion_tokens = settings.maxOutputTokens;
					delete json.max_tokens;
				}
				const kwargs = tokenWingChatTemplateKwargs(settings);
				if (kwargs) json.chat_template_kwargs = kwargs;
				// The model maker's sampling for the thinking state, over anything Pi set.
				if (settings.sampling) Object.assign(json, settings.sampling);
				if (sideRequest) json.cache_disk_save = false;
				// (read and saved, nothing written; not the start of an answer either: a message can come before it)
				if (readAhead) Object.assign(json, { n_predict: 0, add_generation_prompt: false });
				const first = (json.messages as Array<{ role?: unknown; content?: unknown }> | undefined)?.[0];
				if (first?.role === "system" && typeof first.content === "string") {
					const ends = sharedOpeningEnds(first.content);
					if (ends.length > 0) json.cache_disk_opening = ends;
				}
				// Continuation of the trailing assistant message (steering cut into
				// thinking): the engine rejects both flags together, so the
				// generation prompt must be off explicitly.
				if (continueFinalMessage !== undefined) {
					json.continue_final_message = continueFinalMessage;
					json.add_generation_prompt = false;
				}
				body = JSON.stringify(json);
			} catch {
				// Leave non-JSON bodies untouched.
			}
		}
		const headers = new Headers(init?.headers);
		headers.set("X-Conversation-Id", settings.conversationId);
		if (settings.openings && typeof body === "string") {
			for (const { enabled, effort } of settings.openings) {
				const thinking = enabled === undefined ? undefined : { enabled, effort };
				const response = await baseFetch(input, {
					...init,
					headers,
					body: JSON.stringify({
						...JSON.parse(body),
						chat_template_kwargs: tokenWingChatTemplateKwargs({ ...settings, thinking }),
						cache_disk_save: false,
						stream: false,
						n_predict: 0,
					}),
				});
				if (!response.ok) return response;
				await response.arrayBuffer();
			}
			const chunk = (delta: object, finish: string | null) =>
				`data: ${JSON.stringify({ id: "openings", object: "chat.completion.chunk", created: 0, model: model.id, choices: [{ index: 0, delta, finish_reason: finish }] })}\n\n`;
			return new Response(
				`${chunk({ role: "assistant", content: "ok" }, null)}${chunk({}, "stop")}data: [DONE]\n\n`,
				{
					headers: { "Content-Type": "text/event-stream" },
				},
			);
		}
		const response = await baseFetch(input, { ...init, body, headers });
		if (response.ok && response.body && typeof response.body.tee === "function") {
			const [primary, tap] = response.body.tee();
			void tapEngineStream(tap, model, sessionId, onTimingsDone, onTapDone);
			const decoder = new TextDecoder();
			let writing = false;
			const watched = primary.pipeThrough(
				new TransformStream<Uint8Array, Uint8Array>({
					transform(bytes, controller) {
						if (!writing) {
							const text = decoder.decode(bytes, { stream: true });
							const id = /"id":"([^"]+)"/.exec(text)?.[1];
							if (id && /"(content|reasoning_content|arguments)":"[^"]/.test(text)) {
								writing = true;
								onWriting(id);
							}
						}
						controller.enqueue(bytes);
					},
				}),
			);
			return new Response(watched, {
				status: response.status,
				statusText: response.statusText,
				headers: response.headers,
			});
		}
		return response;
	};
}

function tapEngineStream(
	tap: ReadableStream<Uint8Array>,
	model: Model<"openai-completions">,
	sessionId: string,
	onTimingsDone: (timings: Record<string, unknown>) => void,
	onTapDone: () => void,
): void {
	void (async () => {
		const reader = tap.getReader();
		const decoder = new TextDecoder();
		let buffer = "";
		let lastTimings: Record<string, unknown> | undefined;
		try {
			for (;;) {
				const { done, value } = await reader.read();
				if (done) break;
				buffer += decoder.decode(value, { stream: true });
				let idx = buffer.indexOf("\n");
				while (idx >= 0) {
					const line = buffer.slice(0, idx);
					buffer = buffer.slice(idx + 1);
					const info = readEngineChunk(line);
					if (info?.progress) {
						emitTokenWingEngineEvent({
							type: "engine_progress",
							provider: PROVIDER_ID,
							model: model.id,
							sessionId,
							processed: info.progress.processed ?? 0,
							total: info.progress.total ?? 0,
							cache: info.progress.cache ?? 0,
							timeMs: info.progress.time_ms ?? 0,
						});
					}
					if (info?.timings) {
						lastTimings = info.timings;
						// Live speed needs each chunk's timings as it arrives; the
						// final engine_timings below still carries the last one.
						emitTokenWingEngineEvent({
							type: "engine_timings_partial",
							provider: PROVIDER_ID,
							model: model.id,
							sessionId,
							timings: info.timings,
						});
					}
					idx = buffer.indexOf("\n");
				}
			}
		} catch {
			// The tap is observational only; the primary stream carries the reply.
		} finally {
			if (lastTimings) onTimingsDone(lastTimings);
			onTapDone();
		}
	})();
}

function errorStream(model: Model<"openai-completions">, message: string) {
	const stream = createAssistantMessageEventStream();
	stream.push({
		type: "error",
		reason: "error",
		error: {
			role: "assistant",
			content: [],
			api: model.api,
			provider: model.provider,
			model: model.id,
			usage: {
				input: 0,
				output: 0,
				cacheRead: 0,
				cacheWrite: 0,
				totalTokens: 0,
				cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 },
			},
			stopReason: "error",
			errorMessage: message,
			timestamp: Date.now(),
		},
	});
	stream.end();
	return stream;
}

/** The tokenwing provider: our engine over the kept openai-completions API. */
export function createTokenWingProvider(): Provider {
	let models: Model<"openai-completions">[] = [];

	const wrap = <TApi extends Api>(kind: "stream" | "streamSimple"): StreamFunction<TApi> => {
		return ((model: Model<TApi>, context: Parameters<StreamFunction<TApi>>[1], options?: StreamOptions) => {
			const tokenwingModel = model as Model<"openai-completions">;
			const sessionId = options?.sessionId;
			const settings = getTokenWingEngine(sessionId);
			if (!settings) {
				return errorStream(
					tokenwingModel,
					"TokenWing engine is not set for this session. Call set_engine with { baseUrl, conversationId, thinking } first; Pi has no other provider configured.",
				);
			}
			const baseFetch = options?.fetch ?? globalThis.fetch;
			const readAhead = (options as SimpleStreamOptions | undefined)?.readAhead;
			let timingsEmitted = false;
			const emitTimings = (timings: Record<string, unknown>) => {
				// (reading ahead is no reply: its numbers are nobody's)
				if (timingsEmitted || readAhead) return;
				timingsEmitted = true;
				emitTokenWingEngineEvent({
					type: "engine_timings",
					provider: PROVIDER_ID,
					model: tokenwingModel.id,
					sessionId: sessionId ?? "",
					timings,
				});
			};
			let resolveTapDone!: () => void;
			const tapDone = new Promise<void>((resolve) => {
				resolveTapDone = resolve;
			});
			// An earlier request of this chat that was aborted (a Pause, a Stop) keeps sending the stop for a while; it
			// ends here and this request waits for its last stop to land, so that stop cannot cancel this request.
			const previousStopEnded = endStopOfChat.get(settings.conversationId)?.();
			// one-off calls (compaction's summaries, ours too, mark themselves cacheRetention "none")
			const sideRequest = isTokenWingSideRequest(options) || options?.cacheRetention === "none";
			const engineFetch = createEngineFetch(
				baseFetch,
				settings,
				tokenwingModel,
				sessionId ?? "",
				// (it never saves its state over the chat's own)
				sideRequest,
				emitTimings,
				resolveTapDone,
				(id) => {
					replyId = id;
				},
				options?.continueFinalMessage,
				readAhead,
			);
			const signal = options?.signal;
			// The request's own signal: a reply that is stopped while it is written still gets its last words (see onAbort).
			const cut = new AbortController();
			let replyId: string | undefined;
			// Stop must land: with X-Conversation-Id the engine ignores a closed
			// connection, and a DELETE arriving before the engine registered the
			// request cancels nothing (with no reply cap it would run to the end
			// of the context). The client fetch settles as soon as the abort
			// closes it — possibly before the engine registers the request — so
			// keep repeating the DELETE for a bounded window after the abort
			// (and through settle), not just until the fetch ends.
			let stopTimer: ReturnType<typeof setInterval> | undefined;
			let deleteInFlight: Promise<void> | undefined;
			let fetchSettled = false;
			let stopDeadline = 0;
			const sendStopDelete = () => {
				if (deleteInFlight) return;
				deleteInFlight = stopTokenWingStream(settings, baseFetch).finally(() => {
					deleteInFlight = undefined;
				});
			};
			let finishing: Promise<string | undefined> | undefined;
			const endStop = async (): Promise<void> => {
				if ((await finishing) !== undefined) return;
				if (stopTimer) clearInterval(stopTimer);
				stopTimer = undefined;
				if (endStopOfChat.get(settings.conversationId) === endStop) endStopOfChat.delete(settings.conversationId);
				// One last stop after the repeats, waited for with any still on its way: the aborted request is cancelled
				// even if the engine registered it late, and nothing of this stop reaches the engine afterwards.
				await Promise.all([deleteInFlight, stopTokenWingStream(settings, baseFetch)]);
			};
			const stopTick = () => {
				sendStopDelete();
				if (fetchSettled && Date.now() >= stopDeadline && stopTimer) {
					clearInterval(stopTimer);
					stopTimer = undefined;
					if (endStopOfChat.get(settings.conversationId) === endStop)
						endStopOfChat.delete(settings.conversationId);
				}
			};
			// The engine ends a reply it is writing with all its words: what the chat keeps is then what the engine's memory
			// holds, and nothing is read again by the next request. Anything else (still reading, an older engine) is cut.
			const onAbort = async () => {
				if (replyId) {
					finishing = finishTokenWingReply(settings, replyId, baseFetch);
					endStopOfChat.set(settings.conversationId, endStop);
					if ((await finishing) !== undefined) {
						if (endStopOfChat.get(settings.conversationId) === endStop)
							endStopOfChat.delete(settings.conversationId);
						setTimeout(() => cut.abort(), LAST_WORDS_MS).unref?.();
						return;
					}
				}
				cut.abort();
				stopDeadline = Date.now() + 5000;
				sendStopDelete();
				if (!stopTimer) {
					stopTimer = setInterval(stopTick, 250);
					(stopTimer as { unref?: () => void }).unref?.();
					endStopOfChat.set(settings.conversationId, endStop);
				}
			};
			if (signal?.aborted) cut.abort();
			signal?.addEventListener("abort", onAbort, { once: true });
			const requestOptions = {
				...options,
				...(signal ? { signal: cut.signal } : {}),
				// The app's cap (if any) replaces whatever the caller carried;
				// createEngineFetch enforces it exactly on the wire.
				maxTokens: settings.maxOutputTokens,
				fetch: previousStopEnded
					? async (input: Parameters<typeof fetch>[0], init?: Parameters<typeof fetch>[1]) => {
							await previousStopEnded;
							return engineFetch(input, init);
						}
					: engineFetch,
				headers: { ...options?.headers, "X-Conversation-Id": settings.conversationId },
			};
			const result =
				kind === "stream"
					? stream(model, cleanInvisible(context), requestOptions as Parameters<typeof stream>[2])
					: streamSimple(model, cleanInvisible(context), requestOptions as SimpleStreamOptions);
			// The final timings ride the tap branch, which races the primary
			// stream: hold result() until the tap has emitted them (bounded
			// grace for an aborted stream whose tap never ends), so
			// engine_timings reaches listeners before the turn settles.
			const originalResult = result.result.bind(result);
			result.result = async () => {
				const message = await originalResult();
				await Promise.race([tapDone, new Promise<void>((resolve) => setTimeout(resolve, 250))]);
				return message;
			};
			void result
				.result()
				.catch(() => undefined)
				.finally(() => {
					signal?.removeEventListener("abort", onAbort);
					fetchSettled = true;
					if (stopTimer && Date.now() >= stopDeadline) {
						clearInterval(stopTimer);
						stopTimer = undefined;
						if (endStopOfChat.get(settings.conversationId) === endStop)
							endStopOfChat.delete(settings.conversationId);
						sendStopDelete();
					}
				});
			const ended = endedWhenStopped(result, signal, () => finishing);
			return sideRequest ? ended : stoppedWhenEngineGone(ended, settings, baseFetch);
		}) as StreamFunction<TApi>;
	};

	const provider: Provider = {
		id: PROVIDER_ID,
		name: "TokenWing engine",
		auth: {
			apiKey: {
				name: "TokenWing engine",
				check: async () => (getActiveTokenWingEngine() ? { type: "api_key", source: "set_engine" } : undefined),
				resolve: async () => {
					const settings = getActiveTokenWingEngine();
					if (!settings) return undefined;
					return { auth: { apiKey: "tokenwing", baseUrl: settings.baseUrl }, source: "set_engine" };
				},
			},
		},
		getModels: () => models,
		refreshModels: async (context) => {
			const settings = getActiveTokenWingEngine();
			if (!settings) return;
			if (context.stored) {
				const restored = context.stored.models.filter(
					(model): model is Model<"openai-completions"> =>
						model.provider === PROVIDER_ID && model.api === "openai-completions",
				);
				if (
					!(await context.publish({
						update: () => {
							models = restored;
						},
					}))
				) {
					return;
				}
			}
			if (!context.allowNetwork || context.signal.aborted) return;
			try {
				const response = await globalThis.fetch(engineUrl(settings.baseUrl, "/v1/models"), {
					signal: context.signal,
					headers: { "X-Conversation-Id": settings.conversationId },
				});
				if (!response.ok) return;
				const payload = (await response.json()) as EngineModelsResponse;
				const listed = (payload.data ?? []).filter((entry) => typeof entry.id === "string" && entry.id.length > 0);
				// /props is asked only when an entry carries no usable meta.n_ctx.
				const propsContextWindow = listed.every((entry) => usableContextSize(entry.meta?.n_ctx) !== undefined)
					? undefined
					: await fetchPropsContextSize(settings, context.signal);
				const fresh = listed.map((entry) => toTokenWingModel(entry, settings, propsContextWindow));
				await context.publish({
					persist: { models: fresh, checkedAt: Date.now() },
					update: () => {
						models = fresh;
					},
				});
			} catch (error) {
				// A missing context size is a clear error for the caller, not a silent guess.
				if (error instanceof TokenWingContextError) throw error;
				// Keep the last-known list; availability re-checks will retry.
			}
		},
		stream: wrap("stream"),
		streamSimple: wrap("streamSimple"),
	};

	return provider;
}
