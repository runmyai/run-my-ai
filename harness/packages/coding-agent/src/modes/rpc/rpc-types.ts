/**
 * RPC protocol types for headless operation.
 *
 * Commands are sent as JSON lines on stdin.
 * Responses and events are emitted as JSON lines on stdout.
 */

import type { AgentMessage, ThinkingLevel } from "@earendil-works/pi-agent-core";
import type { ImageContent, Model } from "@earendil-works/pi-ai";
import type { PromptDisposition, QueuedInputDisposition, SessionStats } from "../../core/agent-session.ts";
import type { BashResult } from "../../core/bash-executor.ts";
import type { CompactionResult } from "../../core/compaction/index.ts";
import type { SafetyAlwaysAllow, SafetyMode, SafetySwitchValue } from "../../core/jobs/safety-policy.ts";
import type { SessionEntry, SessionTreeNode } from "../../core/session-manager.ts";
import type { SourceInfo } from "../../core/source-info.ts";

// ============================================================================
// RPC Commands (stdin)
// ============================================================================

export type RpcCommand =
	// Prompting
	| {
			id?: string;
			type: "prompt";
			message: string;
			images?: ImageContent[];
			streamingBehavior?: "steer" | "followUp";
			/** Verbatim user content parts (order preserved); takes precedence over message/images. */
			content?: RpcPromptContentPart[];
			/** Send as a new version under this user message's place (edit-and-resend). */
			atEntryId?: string;
	  }
	| { id?: string; type: "steer"; message: string; images?: ImageContent[] }
	| { id?: string; type: "follow_up"; message: string; images?: ImageContent[] }
	| { id?: string; type: "abort" }
	| { id?: string; type: "clear_queue" }
	| {
			id?: string;
			type: "new_session";
			parentSession?: string;
			/** Session id for a session created at sessionPath (not the envelope id). */
			sessionId?: string;
			cwd?: string;
			sessionPath?: string;
			pcId?: string;
	  }
	| { id?: string; type: "open_session"; path: string; cwd?: string }
	| { id?: string; type: "set_chat_meta"; patch: RpcChatMetaPatch }
	| { id?: string; type: "folder_moved"; path: string }
	| { id?: string; type: "get_chat_meta" }
	| { id?: string; type: "register_branch"; entryId: string; conversationId: string; forkedFrom?: string }
	| { id?: string; type: "select_version"; entryId: string }
	| { id?: string; type: "regenerate"; entryId: string }
	| { id?: string; type: "retry"; entryId: string }
	| { id?: string; type: "snapshot_changes"; at: string; step?: number }
	| { id?: string; type: "undo_file"; at: string; step: number; path: string }
	| { id?: string; type: "restore_to"; at: string; phase: "before-turn" | "after-turn" }
	| { id?: string; type: "files_changed_since"; at: string }
	| { id?: string; type: "delete_chat_files"; chatId: string }

	// State
	| { id?: string; type: "get_state" }

	// Model
	| { id?: string; type: "set_model"; provider: string; modelId: string }
	| { id?: string; type: "cycle_model" }
	| { id?: string; type: "get_available_models" }

	// Thinking
	| { id?: string; type: "set_thinking_level"; level: ThinkingLevel }
	| { id?: string; type: "cycle_thinking_level" }
	| { id?: string; type: "get_available_thinking_levels" }

	// Queue modes
	| { id?: string; type: "set_steering_mode"; mode: "all" | "one-at-a-time" }
	| { id?: string; type: "set_follow_up_mode"; mode: "all" | "one-at-a-time" }

	// Compaction
	| { id?: string; type: "compact"; customInstructions?: string }
	| { id?: string; type: "set_auto_compaction"; enabled: boolean }

	// Retry
	| { id?: string; type: "set_auto_retry"; enabled: boolean }
	| { id?: string; type: "abort_retry" }

	// Bash
	| { id?: string; type: "bash"; command: string; excludeFromContext?: boolean }
	| { id?: string; type: "abort_bash" }

	// Session
	| { id?: string; type: "get_session_stats" }
	| { id?: string; type: "export_html"; outputPath?: string }
	| { id?: string; type: "switch_session"; sessionPath: string }
	| { id?: string; type: "fork"; entryId: string }
	| { id?: string; type: "clone" }
	| { id?: string; type: "get_fork_messages" }
	| { id?: string; type: "get_entries"; since?: string }
	| { id?: string; type: "get_tree" }
	| { id?: string; type: "get_last_assistant_text" }
	| { id?: string; type: "set_session_name"; name: string }

	// Messages
	| { id?: string; type: "get_messages" }

	// Commands (available for invocation via prompt)
	| { id?: string; type: "get_commands" }

	// Engine (TokenWing): bind the current session to the app's engine chat
	| {
			id?: string;
			type: "set_engine";
			baseUrl: string;
			conversationId: string;
			thinking?: { enabled: boolean; effort?: string };
			/** Reply-length cap in tokens; absent means no cap is sent to the engine. */
			maxOutputTokens?: number;
			/** Whether the engine takes images; absent leaves the decision to the engine's reported capabilities. */
			vision?: boolean;
			/** Whether the app answers `extract_text_request`s (PDF/Word conversion); absent/false means the tools fall back at once. */
			extractText?: boolean;
	  }
	// The app's answer to one `extract_text_request` (its `id` is the request's, not a command correlation id). No response comes back for it.
	| { id: string; type: "extract_text_response"; text?: string; error?: string }

	// Background jobs (the terminal helper): list/stop jobs, deliver their
	// notices, tell the harness which chat is on screen, drive the Terminal tab.
	| { id?: string; type: "get_jobs" }
	| { id?: string; type: "stop_job"; jobId: string; graceMs?: number }
	| { id?: string; type: "stop_all_jobs" }
	| { id?: string; type: "get_job_notices"; sessionId?: string }
	| { id?: string; type: "deliver_notices"; sessionId?: string }
	| { id?: string; type: "set_focused"; sessionId: string | null }
	| { id?: string; type: "set_hosting"; active: boolean }
	| { id?: string; type: "terminal_open"; sessionId: string; cwd: string; spoolPath?: string }
	| { id?: string; type: "terminal_write"; sessionId: string; dataB64: string }
	| { id?: string; type: "terminal_resize"; sessionId: string; cols: number; rows: number }

	// Safety policy (the safe workspace): the app pushes its snapshot (mode
	// per chat, the sixteen switches, offline, the Always-allow list) at
	// every bind and on every change.
	| {
			id?: string;
			type: "set_safety";
			sessionId?: string;
			/** Any field may be absent (a minimal push carrying only the undo fields); absent keeps its last value. */
			mode?: SafetyMode;
			switches?: SafetySwitchValue[];
			offline?: boolean;
			alwaysAllow?: SafetyAlwaysAllow[];
			/** Undo store limit in bytes; absent keeps the last value, null resets to the 2 GB default. */
			undoLimitBytes?: number | null;
			/** The user's extra undo skip patterns (one gitignore-style pattern each); absent keeps the last value. */
			undoSkipPatterns?: string[];
			/** Skill names switched off for this chat (the app's effective list); absent keeps the last value. */
			skillsDisabled?: string[];
	  };

/** One user-content part of a verbatim prompt (order preserved). */
export type RpcPromptContentPart = { type: "text"; text: string } | ImageContent;

/** The app-kept chat metadata stored in the chat's session file. */
export interface RpcChatMeta {
	title?: string;
	createdAt: string;
	updatedAt: string;
	kind: "chat" | "code" | null;
	pin: number | null;
	archivedAt: string | null;
	sort: number | null;
	modelFileId: string | null;
	contextLength: number | null;
	mainFolder: string | null;
	extraFolders: string[];
	/** Canonical paths the user picked with `@` in this chat (read-only allowances), deduped. */
	allowedReads: string[];
}

/** A partial update for `set_chat_meta`; absent keys stay unchanged, null clears. */
export interface RpcChatMetaPatch {
	title?: string;
	pin?: number | null;
	archived?: boolean;
	sort?: number | null;
	kind?: "chat" | "code";
	modelFileId?: string | null;
	contextLength?: number | null;
	mainFolder?: string | null;
	extraFolders?: string[];
	allowedReads?: string[];
	bookmark?: { entryId: string; value: boolean };
}

/** A harness request for the app to convert one PDF/Word file to text (see `extract_text_response`). */
export interface RpcExtractTextRequest {
	type: "extract_text_request";
	id: string;
	path: string;
}

/** One file a step changed, with its text diff when it has one. */
export interface RpcFileChange {
	path: string;
	kind: "added" | "modified" | "deleted";
	diff?: string;
}

// ============================================================================
// RPC Slash Command (for get_commands response)
// ============================================================================

/** A command available for invocation via prompt */
export interface RpcSlashCommand {
	/** Command name (without leading slash) */
	name: string;
	/** Human-readable description */
	description?: string;
	/** What kind of command this is */
	source: "extension" | "prompt" | "skill";
	/** Source metadata for the owning resource */
	sourceInfo: SourceInfo;
	/** Skills only: which source directory supplied it (".agents" | ".pi" | ".claude" | "ours"). */
	skillSource?: string;
	/** Skills only: the SKILL.md path. */
	skillPath?: string;
	/** Skills only: an enabled-on-this-machine shadowed duplicate exists (a higher-precedence same-name skill wins). */
	shadowed?: boolean;
	/** Skills only: declared needs (programs and python libraries). */
	skillNeeds?: { programs: string[]; python: Array<{ module: string; package: string }> };
}

// ============================================================================
// RPC State
// ============================================================================

export interface RpcSessionState {
	model?: Model<any>;
	thinkingLevel: ThinkingLevel;
	isStreaming: boolean;
	isCompacting: boolean;
	steeringMode: "all" | "one-at-a-time";
	followUpMode: "all" | "one-at-a-time";
	sessionFile?: string;
	sessionId: string;
	sessionName?: string;
	autoCompactionEnabled: boolean;
	messageCount: number;
	pendingMessageCount: number;
}

// ============================================================================
// RPC Responses (stdout)
// ============================================================================

// Success responses with data
export type RpcResponse =
	// Prompting
	| { id?: string; type: "response"; command: "prompt"; success: true; data: { disposition: PromptDisposition } }
	| { id?: string; type: "response"; command: "steer"; success: true; data: { disposition: QueuedInputDisposition } }
	| {
			id?: string;
			type: "response";
			command: "follow_up";
			success: true;
			data: { disposition: QueuedInputDisposition };
	  }
	| { id?: string; type: "response"; command: "abort"; success: true }
	| {
			id?: string;
			type: "response";
			command: "clear_queue";
			success: true;
			data: { steering: string[]; followUp: string[] };
	  }
	| { id?: string; type: "response"; command: "new_session"; success: true; data: { cancelled: boolean } }
	| {
			id?: string;
			type: "response";
			command: "open_session";
			success: true;
			data: {
				cancelled: boolean;
				sessionId: string;
				repaired: { droppedLines: number; synthesizedHeader: boolean };
			};
	  }
	| { id?: string; type: "response"; command: "set_chat_meta"; success: true; data: { chat: RpcChatMeta } }
	| { id?: string; type: "response"; command: "folder_moved"; success: true; data: { entryId: string } }
	| { id?: string; type: "response"; command: "get_chat_meta"; success: true; data: { chat: RpcChatMeta } }
	| { id?: string; type: "response"; command: "register_branch"; success: true }
	| {
			id?: string;
			type: "response";
			command: "select_version";
			success: true;
			data: { leafId: string | null; pathEntryIds: string[] };
	  }
	| { id?: string; type: "response"; command: "regenerate"; success: true }
	| { id?: string; type: "response"; command: "retry"; success: true }
	| {
			id?: string;
			type: "response";
			command: "snapshot_changes";
			success: true;
			data: { changes: RpcFileChange[] };
	  }
	| { id?: string; type: "response"; command: "undo_file"; success: true }
	| { id?: string; type: "response"; command: "restore_to"; success: true }
	| {
			id?: string;
			type: "response";
			command: "files_changed_since";
			success: true;
			data: { changed: boolean };
	  }
	| { id?: string; type: "response"; command: "delete_chat_files"; success: true }

	// State
	| { id?: string; type: "response"; command: "get_state"; success: true; data: RpcSessionState }

	// Model
	| {
			id?: string;
			type: "response";
			command: "set_model";
			success: true;
			data: Model<any>;
	  }
	| {
			id?: string;
			type: "response";
			command: "cycle_model";
			success: true;
			data: { model: Model<any>; thinkingLevel: ThinkingLevel; isScoped: boolean } | null;
	  }
	| {
			id?: string;
			type: "response";
			command: "get_available_models";
			success: true;
			data: { models: Model<any>[] };
	  }

	// Thinking
	| { id?: string; type: "response"; command: "set_thinking_level"; success: true }
	| {
			id?: string;
			type: "response";
			command: "cycle_thinking_level";
			success: true;
			data: { level: ThinkingLevel } | null;
	  }
	| {
			id?: string;
			type: "response";
			command: "get_available_thinking_levels";
			success: true;
			data: { levels: ThinkingLevel[] };
	  }

	// Queue modes
	| { id?: string; type: "response"; command: "set_steering_mode"; success: true }
	| { id?: string; type: "response"; command: "set_follow_up_mode"; success: true }

	// Compaction
	| { id?: string; type: "response"; command: "compact"; success: true; data: CompactionResult }
	| { id?: string; type: "response"; command: "set_auto_compaction"; success: true }

	// Retry
	| { id?: string; type: "response"; command: "set_auto_retry"; success: true }
	| { id?: string; type: "response"; command: "abort_retry"; success: true }

	// Bash
	| { id?: string; type: "response"; command: "bash"; success: true; data: BashResult }
	| { id?: string; type: "response"; command: "abort_bash"; success: true }

	// Session
	| { id?: string; type: "response"; command: "get_session_stats"; success: true; data: SessionStats }
	| { id?: string; type: "response"; command: "export_html"; success: true; data: { path: string } }
	| { id?: string; type: "response"; command: "switch_session"; success: true; data: { cancelled: boolean } }
	| { id?: string; type: "response"; command: "fork"; success: true; data: { text: string; cancelled: boolean } }
	| { id?: string; type: "response"; command: "clone"; success: true; data: { cancelled: boolean } }
	| {
			id?: string;
			type: "response";
			command: "get_fork_messages";
			success: true;
			data: { messages: Array<{ entryId: string; text: string }> };
	  }
	| {
			id?: string;
			type: "response";
			command: "get_entries";
			success: true;
			data: { entries: SessionEntry[]; leafId: string | null };
	  }
	| {
			id?: string;
			type: "response";
			command: "get_tree";
			success: true;
			data: { tree: SessionTreeNode[]; leafId: string | null };
	  }
	| {
			id?: string;
			type: "response";
			command: "get_last_assistant_text";
			success: true;
			data: { text: string | null };
	  }
	| { id?: string; type: "response"; command: "set_session_name"; success: true }

	// Messages
	| { id?: string; type: "response"; command: "get_messages"; success: true; data: { messages: AgentMessage[] } }

	// Commands
	| {
			id?: string;
			type: "response";
			command: "get_commands";
			success: true;
			data: { commands: RpcSlashCommand[] };
	  }

	// Engine (TokenWing)
	| {
			id?: string;
			type: "response";
			command: "set_engine";
			success: true;
			data: { conversationId: string; models: string[]; undoAvailable: boolean };
	  }

	// Safety policy (the safe workspace)
	| {
			id?: string;
			type: "response";
			command: "set_safety";
			success: true;
			data: { sessionId: string; mode: SafetyMode; pending?: RpcPermissionRequestEvent[] };
	  }

	// Error response (any command can fail)
	| { id?: string; type: "response"; command: string; success: false; error: string };

// ============================================================================
// Extension UI Events (stdout)
// ============================================================================

/** Emitted when an extension needs user input */
export type RpcExtensionUIRequest =
	| { type: "extension_ui_request"; id: string; method: "select"; title: string; options: string[]; timeout?: number }
	| { type: "extension_ui_request"; id: string; method: "confirm"; title: string; message: string; timeout?: number }
	| {
			type: "extension_ui_request";
			id: string;
			method: "input";
			title: string;
			placeholder?: string;
			timeout?: number;
	  }
	| { type: "extension_ui_request"; id: string; method: "editor"; title: string; prefill?: string }
	| {
			type: "extension_ui_request";
			id: string;
			method: "notify";
			message: string;
			notifyType?: "info" | "warning" | "error";
	  }
	| {
			type: "extension_ui_request";
			id: string;
			method: "setStatus";
			statusKey: string;
			statusText: string | undefined;
	  }
	| {
			type: "extension_ui_request";
			id: string;
			method: "setWidget";
			widgetKey: string;
			widgetLines: string[] | undefined;
			widgetPlacement?: "aboveEditor" | "belowEditor";
	  }
	| { type: "extension_ui_request"; id: string; method: "setTitle"; title: string }
	| { type: "extension_ui_request"; id: string; method: "set_editor_text"; text: string }
	| {
			type: "extension_ui_request";
			id: string;
			method: "setWorkingMessage";
			message: string | undefined;
	  }
	| { type: "extension_ui_request"; id: string; method: "setWorkingVisible"; visible: boolean }
	| {
			type: "extension_ui_request";
			id: string;
			method: "setWorkingIndicator";
			options: { frames?: string[]; intervalMs?: number } | undefined;
	  }
	| {
			type: "extension_ui_request";
			id: string;
			method: "setHiddenThinkingLabel";
			label: string | undefined;
	  }
	| {
			type: "extension_ui_request";
			id: string;
			method: "setFooter";
			footerLines: string[] | undefined;
	  }
	| {
			type: "extension_ui_request";
			id: string;
			method: "setHeader";
			headerLines: string[] | undefined;
	  }
	| {
			type: "extension_ui_request";
			id: string;
			method: "custom";
			lines: string[];
	  }
	| { type: "extension_ui_request"; id: string; method: "customClosed" };

// ============================================================================
// Engine Events (stdout)
// ============================================================================

/** Prompt-read progress from the TokenWing engine (`return_progress`). */
export interface RpcEngineProgressEvent {
	type: "engine_progress";
	provider: string;
	model: string;
	sessionId: string;
	processed: number;
	total: number;
	cache: number;
	timeMs: number;
}

/** One streamed chunk's `timings` object from the TokenWing engine, unchanged. */
export interface RpcEngineTimingsPartialEvent {
	type: "engine_timings_partial";
	provider: string;
	model: string;
	sessionId: string;
	timings: Record<string, unknown>;
}

/** The engine's last `timings` object for a finished model call, unchanged. */
export interface RpcEngineTimingsEvent {
	type: "engine_timings";
	provider: string;
	model: string;
	sessionId: string;
	timings: Record<string, unknown>;
}

// ============================================================================
// Background Job Events (stdout)
// ============================================================================

/** One background job as the app's Background tasks tab shows it. */
export interface RpcJobInfo {
	jobId: string;
	kind: "command" | "user" | "terminal";
	command: string;
	sessionId: string;
	state: "running" | "exited";
	startedAt: number;
	durationMs?: number;
	exitCode?: number;
	signal?: string;
	pid?: number;
	/** Spool file with the job's full output (newest 5 MB); read directly. */
	spoolPath: string;
	newestLine?: string;
	/** True only once the job carried on past its wait (a background job). */
	backgrounded: boolean;
	/** Waiting for input or a password right now. */
	waiting: boolean;
}

/** A job notice waiting for the model (the "Let the model continue" bar). */
export interface RpcJobNotice {
	noticeId: string;
	kind: string;
	text: string;
	jobId?: string;
	createdAt: number;
}

export interface RpcJobStartedEvent {
	type: "job_started";
	jobId: string;
	sessionId: string;
	kind: string;
	command: string;
	spoolPath: string;
	startedAt: number;
	backgrounded: boolean;
}

export interface RpcJobBackgroundedEvent {
	type: "job_backgrounded";
	jobId: string;
	sessionId: string;
}

export interface RpcJobUpdatedEvent {
	type: "job_updated";
	jobId: string;
	state: "running";
	newestLine: string;
}

export interface RpcJobFinishedEvent {
	type: "job_finished";
	jobId: string;
	exitCode?: number;
	signal?: string;
}

export interface RpcJobStoppedEvent {
	type: "job_stopped";
	jobId: string;
}

export interface RpcJobWaitingInputEvent {
	type: "job_waiting_input";
	jobId: string;
	tailText: string;
}

export interface RpcJobPasswordWaitEvent {
	type: "job_password_wait";
	jobId: string;
	promptTail: string;
}

// ============================================================================
// Safety Events (stdout) and answers (stdin)
// ============================================================================

/** A permission card the app shows; answered with `permission_response`. */
export interface RpcPermissionRequestEvent {
	type: "permission_request";
	id: string;
	jobId: string;
	sessionId: string;
	kind: string;
	place: string;
	program?: string;
	host?: string;
	path?: string;
	commandLabel: string;
	/** Card line for the unboxed prompt (kind `unboxed` only). */
	text?: string;
}

/**
 * A permission card is gone without an answer: the turn was stopped,
 * the job ended or was stopped, or the session closed or switched.
 * The app removes the card by id; a late answer for it is ignored.
 */
export interface RpcPermissionWithdrawnEvent {
	type: "permission_withdrawn";
	id: string;
	sessionId: string;
}

/** Informational: a judged access was refused (the model also gets the line). */
export interface RpcSafetyDeniedEvent {
	type: "safety_denied";
	jobId: string;
	kind: string;
	place: string;
}

/** The app's answer to a permission card (`id` is the card's, not a command id). */
export interface RpcPermissionResponse {
	type: "permission_response";
	id: string;
	decision: "allow_once" | "always" | "deny";
}

// ============================================================================
// Extension UI Commands (stdin)
// ============================================================================

/** Response to an extension UI request */
export type RpcExtensionUIResponse =
	| { type: "extension_ui_response"; id: string; value: string }
	| { type: "extension_ui_response"; id: string; confirmed: boolean }
	| { type: "extension_ui_response"; id: string; key: string; width?: number }
	| { type: "extension_ui_response"; id: string; cancelled: true }
	// ui.custom resize: the app's current width in characters for this screen
	// (no key). The screen re-renders at the new width and keeps waiting.
	| { type: "extension_ui_response"; id: string; width: number };

// ============================================================================
// Helper type for extracting command types
// ============================================================================

export type RpcCommandType = RpcCommand["type"];
