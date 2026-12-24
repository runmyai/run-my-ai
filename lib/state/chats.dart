import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:math';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../attachments/file_extractor.dart';
import '../backend/backend.dart';
import '../backend/engine_backend.dart';
import '../data/attachments.dart';
import '../data/chat_file.dart';
import '../data/chat_store.dart';
import '../data/kept_files.dart';
import '../data/models.dart';
import '../data/quote_row.dart';
import '../data/reply_stats.dart';
import '../engine/engine_process.dart';
import '../harness/harness_chat_client.dart';
import '../system/open_files.dart';
import '../system/open_target.dart';
import '../harness/harness_process.dart' show HarnessPhase, HarnessState;
import '../system/install_id.dart';
import '../system/chime.dart';
import '../system/keep_awake.dart';
import 'benchmark.dart';
import 'engine_setup.dart';
import 'chat_lines.dart';
import 'prefs.dart';
import 'profiles.dart';
import 'library.dart';
import 'notifications.dart';
import 'providers.dart';
import 'queue.dart';
import 'chat_settings.dart';
import 'section.dart';
import 'serve.dart';
import 'sharing.dart';
import 'thinking.dart';

/// The speed shown under a chat's last reply: while it is written, or its average once [done].
class ShownSpeed {
  const ShownSpeed({
    required this.chatId,
    required this.tokensPerSecond,
    required this.done,
    this.node,
    this.predictedTokens,
  });

  final String chatId;
  final double tokensPerSecond;
  final bool done;

  /// Tokens written so far while live (the context ring's writing count); null when done/unknown.
  final int? predictedTokens;

  /// The reply it belongs to ([ChatMessage.node]), so it shows under that reply and no other version; null: the
  /// chat's last reply.
  final int? node;
}

/// Where a message of a reply's path sits among the versions of its place: its number ([ChatMessage.node]) and which
/// version it is ([ChatMessage.version]).
typedef ReplyPlace = ({int node, int version});

/// A reply the engine could not write, shown in its chat with Try again.
class ReplyFailure {
  const ReplyFailure({
    required this.chatId,
    required this.message,
    required this.log,
    required this.model,
    required this.thinking,
    this.effort,
    required this.run,
    this.paused = false,
  });

  final String chatId;
  final String message;

  /// The reply's words are kept as a paused reply's: Resume goes on from there (no writing it again).
  final bool paused;

  /// The engine's last lines of output.
  final List<String> log;

  /// What the reply was asked of, to write it again.
  final ModelFile model;
  final bool thinking;
  final String? effort;
  final EngineRun run;
}

class ChatsState {
  const ChatsState({
    this.kind = ChatKind.chat,
    this.chats = const [],
    this.pinned = const [],
    this.openId,
    this.open,
    this.replyingId,
    this.replyingPath = const [],
    this.loadingModel,
    this.loadingSince,
    this.failure,
    this.speed,
    this.pendingSteering = const [],
    this.takenSteering = 0,
    this.pendingFollowUps = const [],
    this.turnSteps = const [],
    this.earlierSteps = const {},
    this.answerStartedAt,
    this.promptProgress,
    this.contextAt,
    this.toolDraft,
    this.readPercent,
    this.replyStartedAt,
    this.wordsSince,
    this.draftSince,
    this.waitingQuestion,
    this.compacting = false,
    this.compactReading = false,
    this.idleCompacting,
    this.retrying,
    this.newChatFolders = const (main: null, extras: <String>[]),
  });

  /// Whose chats the sidebar shows: Chat's or Code's (the last of the two the user was in).
  final ChatKind kind;

  /// All chats of both sections, the most recently used first (titles and dates only; messages stay in the
  /// database).
  final List<ChatInfo> chats;

  /// The ids of the pinned chats of both sections, in the user's order (each newly pinned one at the bottom until
  /// the user drags it).
  final List<String> pinned;

  /// The chat on screen; null = a new, empty chat.
  final String? openId;

  /// The chat on screen with its messages; null for a new chat, and for a moment while an opened chat loads.
  final Chat? open;

  /// The chat whose reply is being written (one at a time).
  final String? replyingId;

  /// Where the reply being written sits in its chat (each message of its path), so the page can tell which version
  /// it is, whichever version of the chat is on screen; empty when none is written.
  final List<ReplyPlace> replyingPath;

  /// The model being loaded before the reply can start; null when none is.
  final String? loadingModel;

  /// Since when [loadingModel] loads: the reply's time stands still meanwhile (loading is not the reply's work).
  final DateTime? loadingSince;

  /// The last reply the engine could not write.
  final ReplyFailure? failure;

  /// The speed of the reply being written, or of the last one written.
  final ShownSpeed? speed;

  /// Steering texts sent during the reply being written and not yet read by
  /// the model (shown above the message box until delivered).
  final List<String> pendingSteering;

  /// How many of [pendingSteering] (the first ones) the model has taken already: read, not yet in the chat as a
  /// message (a message read into its thinking is placed when the reply ends).
  final int takenSteering;

  /// Follow-up texts queued during the reply being written and not yet read.
  final List<String> pendingFollowUps;

  /// The reply being written's accumulated steps (thinking segments and tool calls, in order);
  /// empty when no reply is being written (finished turns read theirs from the chat file).
  final List<StepData> turnSteps;

  /// The steps of the running reply's answers above a message sent into it, by the answer's number: each answer keeps
  /// its own ([StepData.textBefore] counts in its text).
  final Map<int, List<StepData>> earlierSteps;

  /// Since when the answer under the last message sent into the running reply is worked on; null for the reply's first.
  final DateTime? answerStartedAt;

  /// How far the engine is in reading the prompt of the reply being written (processed of
  /// total tokens); null when not reading.
  final ({int processed, int total})? promptProgress;

  /// The reply being written: the chat's last real size ([tokens], after an engine request ended, or the prompt of
  /// the request reading now) and how many words the reply had written then ([written]); the context ring adds what
  /// was written since. Kept after the reply ends (its last real size) until the next reply starts.
  final ({String chatId, int tokens, int written})? contextAt;

  /// The step the model is writing right now in the reply being written (before it runs): its tool and its
  /// arguments so far.
  final ({String name, String argsJson})? toolDraft;

  /// How far the reading of the reply being written is, in percent of the part not already in the engine's memory
  /// (one decimal; never lower within one read); null before the first number and when not reading.
  final double? readPercent;

  /// When the reply being written started counting: the moment its message was sent, moved back by the time it
  /// already worked before a Pause (a Resume goes on counting). Null when no reply is written.
  final DateTime? replyStartedAt;

  /// Since when the words after the reply's latest work are being written; null before any and once new work began.
  final DateTime? wordsSince;

  /// Since when the steps after the reply's latest words (or work) are being written; null once the first of them runs.
  final DateTime? draftSince;

  /// The question a waiting moment is asking right now (a password prompt's tail, a stuck
  /// note's text); null when nothing is waiting.
  final String? waitingQuestion;

  /// A compaction (automatic or manual) is running for the reply being written.
  final bool compacting;

  /// The compaction (in a reply or not) is at its last part: the model reads the shortened chat.
  final bool compactReading;

  /// The chat whose Compact now runs while nothing replies, and since when.
  final ({String chatId, DateTime since})? idleCompacting;

  /// The open chat is being compacted, in a reply or not.
  bool get compactingHere => compacting || (openId != null && idleCompacting?.chatId == openId);

  /// The reply failed and is being tried again by itself: which try of how many.
  final ({int attempt, int max})? retrying;

  /// (Projects) the folders picked for the new chat before its first message: they become the chat's own when that
  /// message creates it.
  final ({String? main, List<String> extras}) newChatFolders;

  ChatInfo? byId(String? id) => id == null ? null : chats.where((c) => c.id == id).firstOrNull;

  /// The open chat's last reply was paused (stopped by the user, nothing after it) and no reply is being written:
  /// Resume can continue it. (A reply cut for repeating itself shows its failure and Try again instead.)
  bool get openPaused {
    final last = open?.messages.lastOrNull;
    return last != null &&
        last.role == Role.assistant &&
        last.stopped &&
        replyingId == null &&
        (failure == null || failure!.chatId != openId || failure!.paused);
  }

  /// The chats of the section shown ([kind]), but the archived ones.
  List<ChatInfo> get shown => [for (final c in chats) if (c.kind == kind && !c.archived) c];

  /// The pinned chats of the section shown, in the user's order.
  List<ChatInfo> get shownPins =>
      [for (final id in pinned) if (byId(id) case final c? when c.kind == kind && !c.archived) c];

  /// The archived chats of the section shown, the last active first.
  List<ChatInfo> get shownArchived =>
      [for (final c in chats) if (c.kind == kind && c.archived) c]..sort((a, b) => b.lastActive.compareTo(a.lastActive));

  /// The Projects section's groups: its shown chats by main folder (the folder's name as the heading;
  /// "Default" for chats with none), each group in list order, the groups in the order their chats come.
  List<({String key, String heading, List<ChatInfo> chats})> get projectGroups {
    final byKey = <String, ({String key, String heading, List<ChatInfo> chats})>{};
    final groups = <({String key, String heading, List<ChatInfo> chats})>[];
    for (final c in shown) {
      final main = c.mainFolder;
      final key = main ?? 'Default';
      var group = byKey[key];
      if (group == null) {
        group = (key: key, heading: main == null ? 'Default' : folderNameOf(main), chats: <ChatInfo>[]);
        byKey[key] = group;
        groups.add(group);
      }
      group.chats.add(c);
    }
    return groups;
  }

  ChatsState copyWith({
    ChatKind? kind,
    List<ChatInfo>? chats,
    List<String>? pinned,
    String? Function()? openId,
    Chat? Function()? open,
    String? Function()? replyingId,
    List<ReplyPlace>? replyingPath,
    String? Function()? loadingModel,
    DateTime? Function()? loadingSince,
    ReplyFailure? Function()? failure,
    ShownSpeed? Function()? speed,
    List<String>? pendingSteering,
    int? takenSteering,
    List<String>? pendingFollowUps,
    List<StepData>? turnSteps,
    Map<int, List<StepData>>? earlierSteps,
    DateTime? Function()? answerStartedAt,
    ({int processed, int total})? Function()? promptProgress,
    ({String chatId, int tokens, int written})? Function()? contextAt,
    ({String name, String argsJson})? Function()? toolDraft,
    double? Function()? readPercent,
    DateTime? Function()? replyStartedAt,
    DateTime? Function()? wordsSince,
    DateTime? Function()? draftSince,
    String? Function()? waitingQuestion,
    bool? compacting,
    bool? compactReading,
    ({String chatId, DateTime since})? Function()? idleCompacting,
    ({int attempt, int max})? Function()? retrying,
    ({String? main, List<String> extras})? newChatFolders,
  }) =>
      ChatsState(
        kind: kind ?? this.kind,
        chats: chats ?? this.chats,
        pinned: pinned ?? this.pinned,
        openId: openId != null ? openId() : this.openId,
        open: open != null ? open() : this.open,
        replyingId: replyingId != null ? replyingId() : this.replyingId,
        replyingPath: replyingPath ?? this.replyingPath,
        loadingModel: loadingModel != null ? loadingModel() : this.loadingModel,
        loadingSince: loadingSince != null ? loadingSince() : this.loadingSince,
        failure: failure != null ? failure() : this.failure,
        speed: speed != null ? speed() : this.speed,
        pendingSteering: pendingSteering ?? this.pendingSteering,
        takenSteering: takenSteering ?? this.takenSteering,
        pendingFollowUps: pendingFollowUps ?? this.pendingFollowUps,
        turnSteps: turnSteps ?? this.turnSteps,
        earlierSteps: earlierSteps ?? this.earlierSteps,
        answerStartedAt: answerStartedAt != null ? answerStartedAt() : this.answerStartedAt,
        promptProgress: promptProgress != null ? promptProgress() : this.promptProgress,
        contextAt: contextAt != null ? contextAt() : this.contextAt,
        toolDraft: toolDraft != null ? toolDraft() : this.toolDraft,
        readPercent: readPercent != null ? readPercent() : this.readPercent,
        replyStartedAt: replyStartedAt != null ? replyStartedAt() : this.replyStartedAt,
        wordsSince: wordsSince != null ? wordsSince() : this.wordsSince,
        draftSince: draftSince != null ? draftSince() : this.draftSince,
        waitingQuestion: waitingQuestion != null ? waitingQuestion() : this.waitingQuestion,
        compacting: compacting ?? this.compacting,
        compactReading: compactReading ?? this.compactReading,
        idleCompacting: idleCompacting != null ? idleCompacting() : this.idleCompacting,
        retrying: retrying != null ? retrying() : this.retrying,
        newChatFolders: newChatFolders ?? this.newChatFolders,
      );
}

/// Deletes one chat's undo stores directly (when the harness is not up to do it): its shadow repos under
/// the main folder's undo/, and its backups folder under whichever chats section holds it.
Future<void> deleteChatUndoFiles({
  required String mainFolder,
  required String chatsFolder,
  required String chatId,
}) async {
  if (chatId.isEmpty || chatId.contains('/') || chatId.contains(r'\') || chatId == '.' || chatId == '..') return;
  final sep = Platform.pathSeparator;
  try {
    await Directory('$mainFolder${sep}undo$sep$chatId').delete(recursive: true);
  } catch (_) {
    // Already gone (or never there): deleting a chat's stores is best effort.
  }
  try {
    await for (final kind in Directory(chatsFolder).list()) {
      if (kind is! Directory) continue;
      try {
        await Directory('${kind.path}$sep$chatId${sep}backups').delete(recursive: true);
      } catch (_) {}
    }
  } catch (_) {}
}

/// Why a deleted chat's files can't be moved to the kept files: a file that is open, else the system's reason.
typedef KeepFilesProblem = ({OpenFile? open, String reason});

/// The chat list, the open chat and the reply being written; every change is saved to the chats database.
/// Only the open chat's messages (and those of the chat being replied to) are kept in memory.
/// Chat and Code each have their own chats, and each keeps its open chat while the user is in the other.
class ChatsNotifier extends Notifier<ChatsState> {
  StreamSubscription<ReplyEvent>? _reply;

  /// The thinking block of the reply being written, once the model has started to think (its clock is in
  /// [thinkingProvider]).
  ThinkingKey? _thinking;

  /// The engine's latest average speed for the reply being written.
  double? _averageSpeed;

  /// How the reply being written went (known when it ends), and what is written it: the model, the profile and the
  /// context length it runs with.
  ReplyStats? _stats;
  ReplyStats? _basis;
  ModelFile? _basisFile;

  /// The chat whose reply is being written, with its messages, kept here even while another chat is open.
  Chat? _replying;

  /// Saves the reply being written, a moment after it last grew (see [_saveSoon]).
  Timer? _saveTimer;

  /// Whether the reply being written has its message in the database: a flip may go to it or from it, so it is there
  /// by then (empty if need be).
  var _replySaved = false;

  /// The user flipped to a version of the open chat that is not the reply being written: it keeps being written in
  /// the background, and the page keeps what the user chose.
  var _away = false;

  /// A reply being written is saved this often at most, so a closed app or a crash loses little of it.
  static const _saveEvery = Duration(seconds: 1);

  /// The open chat of the section not shown (null = a new chat), opened again when the user comes back to it.
  final _openIn = <ChatKind, String?>{};

  /// The conversation ids of each chat's branches (every id but the chat's own), so pinning, archiving and
  /// deleting reach all of them.
  final _branches = <String, List<String>>{};

  /// Stamp of the latest open intent: an in-flight open whose stamp is stale never
  /// publishes its chat over a newer one (the extras read+parse is a wide
  /// async window between the openId guard and the publish).
  var _openSeq = 0;

  /// The harness client replies go through, made from the harness manager on first use (tests give their own).
  HarnessChatClient? _client;

  HarnessChatClient? get _harness {
    if (_client == null) {
      final client = ref.read(harnessChatClientProvider);
      _client = client;
      // A harness that stopped or restarted has no chat open any more: the next turn opens its chat again
      // (it would otherwise go to the new process's empty session and be lost).
      _harnessStatesSub = client?.harnessStates.listen((s) {
        if (s.phase != HarnessPhase.running) {
          _harnessChatId = null;
          _entryIds.clear();
          _activeSent = null;
        }
      });
    }
    return _client;
  }

  StreamSubscription<HarnessState>? _harnessStatesSub;

  /// The chat the harness session is open on (its chat.jsonl), once one has been opened there.
  String? get _harnessChatId => _harnessOn;
  set _harnessChatId(String? id) {
    _harnessOn = id;
    _syncActive();
  }

  String? _harnessOn;

  /// The active chat last told to the harness (finished-job news may start a reply only there).
  String? _activeSent;

  /// Tells the harness the active chat: the one it is on, while its model is loaded (else none).
  void _syncActive() {
    final backend = ref.read(backendProvider);
    final ready = backend is EngineControl && (backend as EngineControl).engineState.value.phase == EnginePhase.ready;
    final active = ready ? _harnessOn : null;
    final client = _client;
    if (active == _activeSent || client == null) return;
    _activeSent = active;
    unawaited(client.setActiveChat(active).catchError((Object _) {}));
  }

  /// The chat the harness session currently serves (the authority other surfaces attribute
  /// harness-session events by; null when no chat is open there).
  String? get harnessChatId => _harnessChatId;

  /// Whether the harness has git for undo (as `set_engine` answered at the last bind): false hides
  /// every undo affordance (no going-back ask, flips switch the chat only).
  bool _undoAvailable = false;

  /// Each chat's message entry ids by node number, as the harness file holds them (refreshed on demand).
  final _entryIds = <String, List<String>>{};

  /// The reply being written's steps so far (thinking segments and tool calls, in order);
  /// published into [ChatsState.turnSteps] as they change, cleared at the reply's end.
  var _turnSteps = <StepData>[];

  /// A main-folder change made while a reply held the harness: the new cwd, applied (the session
  /// reopened there) when the reply ends.
  final _pendingCwd = <String, String>{};

  /// A folder-moved line waiting for the next message sent in a chat: the new main folder's path,
  /// appended as a custom entry just before that prompt (the harness folds it into that model
  /// call; it never shows as part of the user's message).
  final _pendingFolderNote = <String, String>{};

  /// The missing-main-folder gate for queued sends (the message box gates its own sends): the page
  /// shows the dialog (find it / use a new folder) for [chatId] whose [missingMain] is gone and
  /// reports whether the send may go. Null when no page is up — queued sends then stay queued
  /// (on hold) instead of reaching a failing open.
  Future<bool> Function(String chatId, String missingMain)? missingFolderGate;

  /// The reply that just failed (its node/version/conversation), kept for Try again even when _finish dropped
  /// the empty reply from the screen: the harness file still holds it as an older version.
  ({String chatId, int node, int versions, String? conv})? _failedReply;

  /// The harness events subscription of the reply being written (queue updates and stuck stops).
  StreamSubscription<Map<String, Object?>>? _clientEventsSub;

  /// Steering/follow-up texts the harness still holds, as last reported by queue_update.
  List<String> _rawSteering = const [];

  /// Steering the harness took out of its queue (the model reads it) whose message is not in the chat yet: it
  /// stays shown, faded, until it is.
  List<String> _steerInFlight = const [];
  List<String> _rawFollowUps = const [];

  /// Messages sent into the reply before its turn was open in the harness (the model still loading): the harness
  /// is moved onto the chat only then, so they wait here and are handed over as soon as the turn opens.
  List<({String chatId, ChatMessage sent, List<HarnessPromptPart>? parts, bool followUp})> _heldQuiet = [];

  /// The messages of the turn being written that carry quoted rows: what was sent to the model (its rows and its
  /// text) and the rows, to be recorded in the chat file when the turn ends.
  var _turnRows = <({String text, List<QuoteRow> rows})>[];

  /// The messages sent into the reply being written that are not in the chat yet, as the user sent them: the harness
  /// names one only by the text it was given, and its files and quotes are found here.
  List<ChatMessage> _undelivered = [];

  /// Takes the message that was sent as [modelText] out of [from]; null when it is not there.
  static ChatMessage? _takeSent(List<ChatMessage> from, String modelText) {
    final at = from.indexWhere((m) => m.modelText == modelText);
    return at < 0 ? null : from.removeAt(at);
  }

  /// The reply being written has more than one assistant message (a steering cut or a follow-up inside
  /// the same run): its live bubbles are closed/opened at the run's breaks, saved segment by segment at
  /// [_finish], and the open chat is then re-read from the file so it equals it exactly.
  var _multiAssistantRun = false;

  /// Every chat's last failure (its card and Try again), kept while other chats work; the state's [ChatsState.failure]
  /// shows the open chat's.
  final _failures = <String, ReplyFailure>{};

  /// The current turn's number: a turn's awaits check it, so one that was stopped or replaced meanwhile sends,
  /// shows and finishes nothing.
  var _turnSeq = 0;

  /// The harness's answer to the last Stop's abort: the next turn waits for it.
  Future<void>? _abortDone;

  /// How many messages the chat file held when the running turn started: the turn's own messages are the ones
  /// after them (its user message, then each assistant message a tool turn writes).
  int? _turnEntryBase;

  /// Per chat, the end-of-turn sync with its file still running (records written, the index and the open chat
  /// rebuilt from the file); the chat's next turn waits for it.
  final _fileSync = <String, Future<void>>{};

  /// A [ReplyUserMessage] landed and its [ReplyNextMessage] has not yet: the last message is the empty
  /// placeholder opened for the continuation (a second user break goes before it, not after).
  var _awaitingNextAssistant = false;

  /// The index in the replying chat's messages of the run's first assistant bubble (the segments after
  /// it are this run's breaks).
  int? _runSegmentStart;

  /// The stuck stop line reported for the reply being written, if any.
  String? _pendingStuckText;

  /// The model-working keep-awake acquire of the reply being written.
  Future<Future<void> Function()>? _keepAwakeAcquire;

  /// What the reply being written was asked of (for a stuck stop's failure card).
  ModelFile? _turnModel;
  bool _turnThinking = false;
  String? _turnEffort;
  EngineRun? _turnRun;

  @override
  ChatsState build() {
    ref.onDispose(() {
      _reply?.cancel();
      _saveTimer?.cancel();
      _harnessStatesSub?.cancel();
      _client?.dispose();
    });
    // An engine (re)start re-binds the harness to it (a new address, the same conversation).
    final backend = ref.read(backendProvider);
    if (backend is EngineControl) {
      void onEngineState() {
        _syncActive();
        if ((backend as EngineControl).engineState.value.phase == EnginePhase.ready && _harnessChatId != null) {
          unawaited(_bindEngineForChat(_harnessChatId!));
        }
      }

      (backend as EngineControl).engineState.addListener(onEngineState);
      ref.onDispose(() => (backend as EngineControl).engineState.removeListener(onEngineState));
    }
    ref.listen(sectionProvider, (_, section) {
      if (section.kind case final kind?) _show(kind);
    });
    listenSelf((previous, next) {
      if (!identical(previous?.pinned, next.pinned)) _tellPinned(next.pinned);
      // Another chat on screen: its own failure (if it has one) is the one shown.
      if (previous?.openId != next.openId && next.failure?.chatId != next.openId) {
        state = state.copyWith(failure: () => _failures[next.openId]);
      }
    });
    // The keep-awake gate follows its Settings switch (initially and on change).
    unawaited(KeepAwakeGate.instance.setEnabled(ref.read(prefsProvider).keepAwake));
    ref.listen(prefsProvider.select((p) => p.keepAwake), (_, on) {
      unawaited(KeepAwakeGate.instance.setEnabled(on));
    });
    final store = ref.read(chatStoreProvider);
    _branches
      ..clear()
      ..addAll({for (final e in store.branches.entries) e.key: [...e.value]});
    _tellPinned(store.pins);
    return ChatsState(
        kind: ref.read(sectionProvider).kind ?? ChatKind.chat, chats: sortChats([...store.chats]), pinned: store.pins);
  }

  /// Shows the chats of [kind], and its open chat from before.
  void _show(ChatKind kind) {
    if (kind == state.kind) return;
    _openSeq++;
    _openIn[state.kind] = state.openId;
    final id = _openIn[kind];
    state = state.copyWith(kind: kind, openId: () => null, open: () => null);
    if (state.byId(id) != null) open(id!);
  }

  String? _upcomingId;

  /// The id the new chat will have, made at its first need: its terminal (opened before the first message), or the
  /// first message itself. The same until a chat is made with it.
  String get upcomingChatId => _upcomingId ??= '${DateTime.now().microsecondsSinceEpoch}';

  /// [upcomingChatId] if one was made, without making it.
  String? get upcomingChatIdIfMade => _upcomingId;

  /// Sets the new (Projects) chat's working folder before its first message: the first of [paths] that is there; a
  /// new pick replaces the old one (one folder per chat, fixed once the chat has started).
  void addNewChatFolders(List<String> paths) {
    final path = paths.where((p) => _isAbsolutePath(p) && Directory(p).existsSync()).firstOrNull;
    if (path == null) return;
    state = state.copyWith(newChatFolders: (main: path, extras: const []));
  }

  /// Takes the new chat's folder out again (nothing has run in it yet).
  void removeNewChatFolder(String path) {
    if (state.newChatFolders.main != path) return;
    state = state.copyWith(newChatFolders: (main: null, extras: const []));
  }

  /// The new chat's picks become [info]'s own as its first message creates it (called before it is saved): the
  /// Projects chat's folders (still there) with an AGENTS.md as when the folder is set later.
  ChatInfo _takeNewChatChoices(ChatInfo info) {
    _upcomingId = null;
    final folders = state.newChatFolders;
    state = state.copyWith(newChatFolders: (main: null, extras: const []));
    final main = folders.main;
    if (info.kind != ChatKind.code || main == null || !Directory(main).existsSync()) return info;
    _createAgentsMd(main);
    return info.withFolders(main, [for (final e in folders.extras) if (Directory(e).existsSync()) e]);
  }

  /// Saves a new chat's folders, picked before its first message, with its record.
  void _saveNewChatFolders(ChatInfo info) {
    if (info.mainFolder != null) ref.read(chatStoreProvider).setFolders(info.id, info.mainFolder, info.extraFolders);
  }

  /// Whether [chatId] is the active chat: the harness is on it and its model is loaded (finished-job news reaches the
  /// model there by itself).
  bool isActiveChat(String chatId) {
    final backend = ref.read(backendProvider);
    return _harnessOn == chatId &&
        backend is EngineControl &&
        (backend as EngineControl).engineState.value.phase == EnginePhase.ready;
  }

  final _savedContext = <String, int?>{};

  /// [chatId]'s real size after its last engine request, as its file says (read when it was opened).
  int? savedContextTokens(String chatId) => _savedContext[chatId];

  final _ranThinking = <String, String?>{};
  final _agreedThinking = <String, String>{};

  /// Whether [choice] of thinking makes the model read the open chat again: the level is at the very start of what it
  /// reads. False for a chat without messages, for the level the chat last ran with, and once the user agreed to it.
  bool rereadsWith(String choice, {bool whenUnknown = true}) {
    final id = state.openId;
    if (id == null || (state.open?.messages.isEmpty ?? false)) return false;
    final ran = _ranThinking[id];
    return ran == null ? whenUnknown && _agreedThinking[id] != choice : ran != choice && _agreedThinking[id] != choice;
  }

  /// The thinking the open chat last ran with; null when not known.
  String? get ranThinking => _ranThinking[state.openId];

  /// The user agreed that the open chat is read again for [choice].
  void agreeThinking(String choice) {
    if (state.openId case final id?) _agreedThinking[id] = choice;
  }

  /// A new Projects chat in [folder] (its main folder; null: a Default chat, which gets a folder of its own).
  void newChatIn(String? folder) {
    newChat();
    state = state.copyWith(newChatFolders: (main: null, extras: const []));
    if (folder != null) addNewChatFolders([folder]);
  }

  void newChat() {
    _openSeq++;
    state = state.copyWith(openId: () => null, open: () => null);
  }

  /// Opens the chat; its messages come from the database (at once for the chat being replied to).
  Future<void> open(String id) async {
    if (state.openId == id && state.open != null) return;
    ref.read(notificationsProvider.notifier).clearFor(id);
    final replying = _replying;
    // (The version the user flipped to meanwhile comes from the database, as for any chat.)
    if (replying != null && replying.id == id && !_away) {
      state = state.copyWith(openId: () => id, open: () => replying);
      return;
    }
    final seq = ++_openSeq;
    state = state.copyWith(openId: () => id, open: () => null);
    final path = await ref.read(chatStoreProvider).path(id);
    final info = state.byId(id);
    // Another chat may have been opened (or this one deleted) meanwhile.
    if (!ref.mounted || seq != _openSeq || state.openId != id || info == null) return;
    final enriched = await _withFileExtras(info, path);
    // Re-check after the extras read+parse: a newer open intent supersedes this one, and
    // publishing now would put this chat under the newer chat's id.
    if (!ref.mounted || seq != _openSeq || state.openId != id) return;
    state = state.copyWith(open: () => _pathChat(info, enriched));
  }

  /// Opens chat [id] for a search result on its message [node]; answers where the message is among the messages
  /// shown (null when it is not shown: a message a rewind took out of the chat).
  Future<int?> openAt(String id, int node) async {
    int? indexIn(Chat? chat) {
      final at = chat?.messages.indexWhere((m) => m.node == node) ?? -1;
      return at < 0 ? null : at;
    }

    if (state.openId != id || state.open == null) await open(id);
    return indexIn(state.open);
  }

  /// Puts [path] on screen as the open chat's messages, if that chat is still open.
  void _showPath(String id, ChatPath path) {
    final info = state.byId(id);
    if (info == null || state.openId != id) return;
    state = state.copyWith(open: () => _pathChat(info, path));
  }

  /// [path] with the file-carried extras (step blocks, `!` runs, note lines) read from the chat's
  /// own file: the index carries messages only, so a reopened chat would otherwise lose them.
  /// The file stays the single source for the extras; a missing or unreadable
  /// file leaves the path as it is.
  Future<ChatPath> _withFileExtras(ChatInfo info, ChatPath path) async {
    try {
      final file = File(_chatPathOf(info));
      if (!await file.exists()) return path;
      final parsed = ChatFile.parse(await file.readAsString(), decodeImages: false);
      _savedContext[info.id] = parsed.contextTokens;
      _ranThinking.putIfAbsent(info.id, () => parsed.ranThinking);
      // Keep only extras belonging to the version on screen: the file's shown choices can
      // lag the index's (a flip whose harness write is still pending), and a note/run for a
      // version not shown must not attach to the wrong message.
      final shown = {for (final m in path.messages) if (m.node != null) m.node!};
      // Replies finished-job news started (marked in the file only): each its own reply.
      final wake = {for (final m in parsed.messages) if (m.wake && m.node != null) m.node!};
      if (wake.isNotEmpty) {
        path = ChatPath([for (final m in path.messages) wake.contains(m.node) ? m.copyWith(wake: true) : m], path.nextNode,
            bashRuns: path.bashRuns, turnSteps: path.turnSteps, notes: path.notes);
      }
      return path.withExtras(
        bashRuns: [for (final r in parsed.bashRuns) if (r.placeNode == null || shown.contains(r.placeNode)) r],
        turnSteps: {
          for (final e in parsed.turnSteps.entries)
            if (shown.contains(e.key)) e.key: e.value,
        },
        notes: [for (final n in parsed.notes) if (n.afterNode == null || shown.contains(n.afterNode)) n],
      );
    } catch (e) {
      debugPrint('Run My AI: the chat file extras of ${info.id} could not be read: $e');
      return path;
    }
  }

  /// The chat with the messages of [path]. If the reply being written is among them it is the copy kept here (the
  /// database is a moment behind); if it is not, the user is looking at another version ([_away]).
  Chat _pathChat(ChatInfo info, ChatPath path) {
    final chat = Chat.of(info, path.messages,
        nextNode: path.nextNode, bashRuns: path.bashRuns, turnSteps: path.turnSteps, notes: path.notes);
    final writing = _replying;
    if (writing == null || writing.id != info.id) return chat;
    final reply = writing.messages.last;
    final at = chat.messages.indexWhere((m) => m.node == reply.node);
    _away = at < 0;
    if (at < 0) return chat;
    return chat.copyWith(
        messages: [...chat.messages.sublist(0, at), reply], nextNode: max(chat.nextNode, writing.nextNode));
  }

  /// Whether a benchmark is running or a model is loading or hosted for other programs: either owns the engine, so no
  /// reply may start or swap it.
  bool get _benchmarking =>
      ref.read(benchmarkProvider).running || ref.read(serveProvider).busy || ref.read(settingUpProvider);

  /// Sends [text] (and optional [attachments]) in the open chat (a new chat if none is open). Switching chats does not
  /// stop the reply. While a reply is being written in the open chat this refuses (the page's Ctrl+Enter queues
  /// there); while one is being written in *another* chat the message waits in this chat's queue and goes by
  /// itself when that reply ends or is stopped. A legacy chat (its conversion failed) takes no sends. Attached
  /// images are saved to the disk first; true once the message is taken (false: it was not, and nothing changed).
  Future<bool> send(String text, ModelFile model,
      {List<ChatAttachment> attachments = const [], List<QuoteRow> rows = const []}) async {
    text = text.trim();
    if (text.isEmpty && attachments.isEmpty && rows.isEmpty) return false;
    if (_benchmarking) return false;
    final openId = state.openId;
    // (An opened chat whose messages have not arrived yet (a moment) cannot take a message.)
    if (openId != null && state.open == null) return false;
    if (openId != null && _isLegacy(openId)) return false;
    final replyingHere = state.replyingId != null && state.replyingId == openId;
    if (replyingHere) return false;
    final now = DateTime.now();
    final newId = openId ?? _upcomingId ?? '${now.microsecondsSinceEpoch}';
    if (attachments.any((a) => a.imageParts.any((p) => p.data != null))) {
      final dir = attachmentsDirIn(ref.read(foldersProvider).chats);
      attachments = await saveAttachmentImages(attachments, dir, newId);
      // (Another chat opened, or this chat's reply started, while the images were saved: the message stays.)
      if (!ref.mounted || state.openId != openId) return false;
      if (state.replyingId != null && state.replyingId == newId) return false;
    }
    // Another chat is replying (the harness stays in that session): this message waits in its own chat's queue
    // instead of binding it away; also while another chat's waiting message is being handed over (it goes first).
    final handingOverElsewhere = _handingOver != null && _handingOver != openId;
    if (state.replyingId != null || handingOverElsewhere) {
      if (openId == null) {
        final info = _takeNewChatChoices(ChatInfo(
          id: newId,
          title: _titleFrom(_titleSource(text, rows, attachments)),
          createdAt: now,
          updatedAt: now,
          kind: state.kind,
        ));
        ref.read(chatStoreProvider).createChat(info);
        _saveNewChatFolders(info);
        state = state.copyWith(
          chats: sortChats([...state.chats, info]),
          openId: () => newId,
          open: () => Chat.of(info, const [], nextNode: 0),
        );
      }
      // It goes on the branch shown now.
      ref.read(queueProvider.notifier).add(newId, text,
          attachments: attachments, rows: rows, after: lastShownNode(state.open?.messages ?? const []));
      return true;
    }
    final base = state.open ??
        Chat(
          id: newId,
          title: _titleFrom(_titleSource(text, rows, attachments)),
          createdAt: now,
          updatedAt: now,
          messages: const [],
          kind: state.kind,
        );
    _post(base, text, model, attachments: attachments, rows: rows, isNew: state.open == null, now: now);
    return true;
  }

  /// What a new chat is named after when its first message is [text], [rows] and [attachments] (the words, else the
  /// first quoted passage, else the first file).
  static String _titleSource(String text, List<QuoteRow> rows, List<ChatAttachment> attachments) =>
      text.isNotEmpty ? text : (rows.isNotEmpty ? rows.first.quote : attachments.first.name);

  /// Whether chat [id] is still in its old file because its conversion failed (shown read-only).
  bool _isLegacy(String id) => ref.read(chatStoreProvider).legacyChats.contains(id);

  /// Sends [text] (and its already-saved [attachments]) into the reply being written in the open chat,
  /// to be read mid-reply. False when this chat is not the one replying (then the page queues instead).
  Future<bool> steer(String text, {List<ChatAttachment> attachments = const [], List<QuoteRow> rows = const []}) =>
      _quiet(text, attachments, rows, followUp: false);

  /// Sends [text] to run after the reply being written in the open chat ends (Ctrl+Enter).
  Future<bool> followUp(String text, {List<ChatAttachment> attachments = const [], List<QuoteRow> rows = const []}) =>
      _quiet(text, attachments, rows, followUp: true);

  Future<bool> _quiet(String text, List<ChatAttachment> attachments, List<QuoteRow> rows, {required bool followUp}) async {
    text = text.trim();
    if (text.isEmpty && attachments.isEmpty && rows.isEmpty) return false;
    if (state.replyingId == null || state.replyingId != state.openId || !replyShown(state)) return false;
    final client = _harness;
    if (client == null) return false;
    final sent = ChatMessage(Role.user, text, attachments: attachments, rows: rows);
    final parts = attachments.isEmpty ? null : _promptParts(sent);
    // Listed above the box before the harness is asked: its queue_update (sent before its answer) then replaces the
    // list with its own, which holds this message; listing it after the answer showed it twice.
    void list(List<String> Function(List<String>) change) {
      if (followUp) {
        _rawFollowUps = change(_rawFollowUps);
      } else {
        _rawSteering = change(_rawSteering);
      }
      _publishPending();
    }

    list((raw) => [...raw, sent.modelText]);
    // (Before the harness is asked: it may put the message in the chat before it answers.)
    _undelivered.add(sent);
    try {
      if (_reply == null) {
        _heldQuiet = [..._heldQuiet, (chatId: state.replyingId!, sent: sent, parts: parts, followUp: followUp)];
      } else if (followUp) {
        await client.followUp(sent.modelText, content: parts, attachments: attachments);
      } else {
        await client.steer(sent.modelText, content: parts, attachments: attachments);
      }
    } catch (_) {
      _undelivered.remove(sent);
      // Not taken: off the list again (one of it).
      if (ref.mounted) list((raw) => [...raw]..remove(sent.modelText));
      return false;
    }
    if (!ref.mounted) return false;
    // (The file's record of its rows is written when the turn ends.)
    if (rows.isNotEmpty) _turnRows.add((text: sent.modelText, rows: rows));
    return true;
  }

  /// The chat's chat.jsonl path on the disk: its section's folder for its id (Code chats under the shared
  /// Projects/Default, where converted ones landed).
  String _chatPathOf(ChatInfo info) {
    final chats = ref.read(foldersProvider).chats;
    String join(String a, String b) => '$a${Platform.pathSeparator}$b';
    return info.kind == ChatKind.chat
        ? join(join(join(chats, 'Chat'), info.id), 'chat.jsonl')
        : join(join(join(join(chats, 'Projects'), 'Default'), info.id), 'chat.jsonl');
  }

  /// The chat's own `files/` folder, next to its chat file: `Chat/<chat>/files`, and for a Projects chat without a
  /// folder of its own `Projects/Default/<chat>/files` (each Default chat works in its own, nothing shared).
  String _filesDirOf(ChatInfo info) => '${File(_chatPathOf(info)).parent.path}${Platform.pathSeparator}files';

  /// Where the chat's session works (and its relative `@` paths resolve): its main folder when
  /// it has one (Projects only), else its `files/`.
  String _cwdOf(ChatInfo info) =>
      info.kind == ChatKind.code && info.mainFolder != null ? info.mainFolder! : _filesDirOf(info);

  /// The folder [info]'s chat works in (its own folder in the chats folder when none was picked).
  String workFolderOf(ChatInfo info) => _cwdOf(info);

  /// Opens the harness on [chatId] if it is not there yet (the context ring's Compact now
  /// binds before compacting, never on another chat's session).
  Future<bool> ensureHarnessOnChat(String chatId) async {
    final info = state.byId(chatId);
    return info != null && await _ensureHarnessOnChat(info);
  }

  /// The Compact now that runs while nothing replies: a turn begun meanwhile waits for it.
  Future<void>? _idleCompact;

  /// Compacts [chatId]'s context while nothing replies, and has the model read what is left (loading it when it is not
  /// loaded), so the next message reads only itself. Throws when the harness could not do it.
  Future<void> compactIdle(String chatId) {
    state = state.copyWith(idleCompacting: () => (chatId: chatId, since: DateTime.now()));
    return _idleCompact = () async {
      bool here() => ref.mounted && state.openId == chatId;
      try {
        await endOpenings();
        // (the chat may have been switched while the harness opened it: only the chat still open is compacted)
        if (await ensureHarnessOnChat(chatId) && here()) {
          try {
            final info = state.byId(chatId);
            final model = info == null ? null : _modelOf(info);
            // (the engine busy with a benchmark or hosting: the next message reads the chat)
            if (model != null && !_benchmarking) {
              await _ensureEngine(model, ref.read(profilesProvider.notifier).runFor(model, _contextFor(info!, model)));
              await _bindEngineForChat(chatId);
              final thinking = _thinkingOf(model);
              _ranThinking[chatId] = thinking.on ? thinking.effort ?? 'on' : 'off';
            }
          } catch (e) {
            // (shortening the chat needs no model)
            debugPrint('Run My AI: the model was not loaded for a compaction: $e');
          }
          if (here()) await _harness?.compact(onRead: _onCompactRead);
        }
      } finally {
        _idleCompact = null;
        if (ref.mounted) {
          state = state.copyWith(
              idleCompacting: () => null, compactReading: false, promptProgress: () => null, readPercent: () => null);
          // (its line in the chat, or why there is none)
          unawaited(reloadFromFile(chatId));
        }
      }
    }();
  }

  void _onCompactRead(ReplyProgress? progress) {
    if (!ref.mounted || state.idleCompacting == null) return;
    if (progress == null) {
      state = state.copyWith(compactReading: true, promptProgress: () => null, readPercent: () => null);
    } else if (state.compactReading && progress.total > 0) {
      _readProgress(progress);
    }
  }

  ModelFile? _modelOf(ChatInfo info) =>
      ref.read(catalogFilesProvider)[info.modelId ?? '']?.file ?? ref.read(pickedModelProvider)?.file;

  /// Where [chatId]'s session works (its relative links and `@` paths resolve there);
  /// null for an unknown chat.
  String? cwdOf(String chatId) {
    final info = state.byId(chatId);
    return info == null ? null : _cwdOf(info);
  }

  /// Adds [text] to [base] and has it answered. The chat need not be the one on screen (a waiting message's turn can
  /// come while another chat is open).
  void _post(Chat base, String text, ModelFile model,
      {List<ChatAttachment> attachments = const [], List<QuoteRow> rows = const [], required bool isNew, DateTime? now}) {
    now ??= DateTime.now();
    final conv = base.conversationId;
    final stored = conv == base.id ? null : conv;
    final user = ChatMessage(Role.user, text, node: base.nextNode, conv: stored, attachments: attachments, rows: rows);
    final reply = ChatMessage(Role.assistant, '', node: base.nextNode + 1, conv: stored);
    final chat = base.copyWith(updatedAt: now, messages: [...base.messages, user, reply], nextNode: base.nextNode + 2);
    _begin(chat, model, isNew: isNew, now: now, sent: user);
  }

  /// Has the reply written, which is the last message of [chat] (empty), to the message before it. [sent]: that
  /// message is new and is saved first. [retryEntryId]: the turn writes a failed reply again (no new user message).
  void _begin(Chat chat, ModelFile model,
      {required bool isNew,
      required DateTime now,
      ChatMessage? sent,
      Future<String?>? retryEntryId,
      bool resume = false,
      bool news = false}) {
    final store = ref.read(chatStoreProvider);
    final history = chat.messages.sublist(0, chat.messages.length - 1);
    final thinking = _thinkingOf(model);
    var info = state.byId(chat.id) ?? chat.newInfo;
    if (isNew) info = _takeNewChatChoices(info);
    // `@` picks in this message become read allowances for the chat (canonical paths, deduped),
    // carried in its snapshot from here on.
    if (sent != null) {
      final picked = atTokenPaths(sent.text);
      if (picked.isNotEmpty) {
        final cwd = _cwdOf(info);
        final merged = [...info.allowedReads];
        for (final raw in picked) {
          final path = canonicalReadPath(raw, cwd);
          if (!merged.contains(path)) merged.add(path);
        }
        if (merged.length != info.allowedReads.length) {
          info = info.withAllowedReads(merged);
          store.setAllowedReads(info.id, merged);
        }
      }
    }
    final run = ref.read(profilesProvider.notifier).runFor(model, _contextFor(info, model));
    if (isNew) {
      store.createChat(info);
      _saveNewChatFolders(info);
    } else {
      store.setUpdated(chat.id, now);
    }
    store.setChoices(chat.id, model.id, run.contextLength);
    if (sent != null) store.addMessage(chat.id, sent.node!, sent, parent: _parentOf(history, history.length - 1));
    _replying = chat;
    _turnRows = [if (sent != null && sent.rows.isNotEmpty) (text: sent.modelText, rows: sent.rows)];
    _turnSteps = [];
    _draftStarts.clear();
    _failedReply = null;
    _turnModel = model;
    _turnThinking = thinking.on;
    _turnEffort = thinking.effort;
    _turnRun = run;
    _keepAwakeAcquire = KeepAwakeGate.instance.acquire();
    final onScreen = isNew || state.openId == chat.id;
    state = state.copyWith(
      // (An archived chat stays archived.)
      chats: sortChats([for (final c in state.chats) if (c.id != chat.id) c, info.withUpdated(now).withChoices(modelId: model.id, contextLength: run.contextLength)]),
      openId: onScreen ? () => chat.id : null,
      open: onScreen ? () => chat : null,
      replyingId: () => chat.id,
      replyingPath: _placesOf(chat.messages),
      // (Only this chat's failure goes: another chat's stays for when it is opened.)
      failure: () => (_failures..remove(chat.id))[onScreen ? chat.id : state.openId],
      speed: () => null,
      turnSteps: const [],
      earlierSteps: const {},
      answerStartedAt: () => null,
      promptProgress: () => null,
      contextAt: () => null,
      toolDraft: () => null,
      readPercent: () => null,
      retrying: () => null,
      // (A Resume goes on from the time the paused reply already worked.)
      replyStartedAt: () => now.subtract(Duration(
          milliseconds: resume ? (chat.messages.last.stats?.workedMillis ?? 0).round() : 0)),
      // (a reply paused in its words goes on under them)
      wordsSince: () => resume && chat.messages.last.text.isNotEmpty ? now : null,
      draftSince: () => null,
      waitingQuestion: () => null,
      compacting: false,
    );
    final promptContent = _promptParts(sent);
    unawaited(_startTurn(chat, model, thinking.on, thinking.effort, run, (client) async {
      if (resume) return client.resume();
      if (news) return client.deliverNews();
      if (retryEntryId != null) {
        final entryId = await retryEntryId;
        if (entryId == null) throw const EngineFailure('The failed reply could not be found in the harness.');
        return client.retry(entryId);
      }
      // A folder-moved line waiting for this send: leave it as a custom entry first (the harness
      // folds it into this call; it is never part of the user's message).
      if (sent != null) {
        final movedPath = _pendingFolderNote[chat.id];
        if (movedPath != null) {
          try {
            await client.appendFolderMoved(movedPath);
            _pendingFolderNote.remove(chat.id);
          } catch (e) {
            debugPrint('Run My AI: the folder-moved note of chat ${chat.id} was not saved: $e');
          }
        }
      }
      return client.sendPrompt(
          message: sent?.modelText ?? '', content: promptContent, attachments: sent?.attachments ?? const []);
    }));
  }

  /// The prompt parts for [sent] (its attachments first, its text last, as the direct engine was sent), or null
  /// for a plain text message (sent as the message itself). The bytes are read from their stored files.
  List<HarnessPromptPart>? _promptParts(ChatMessage? sent) {
    if (sent == null || sent.attachments.isEmpty) return null;
    final built = buildOpenAiMessageContent(sent.modelText, sent.attachments,
        dataDir: Directory(attachmentsDirIn(ref.read(foldersProvider).chats).path));
    if (built is! List) return null;
    return [
      for (final part in built)
        if (part is Map<String, Object?> && part['type'] == 'text' && part['text'] is String)
          HarnessTextPart(part['text'] as String)
        else if (part is Map<String, Object?> && part['type'] == 'image_url' && part['image_url'] is Map)
          _imagePartOf((part['image_url'] as Map).cast<String, Object?>()),
    ];
  }

  HarnessImagePart _imagePartOf(Map<String, Object?> imageUrl) {
    final url = imageUrl['url'] as String? ?? '';
    final comma = url.indexOf(',');
    final header = comma < 0 ? url : url.substring(0, comma);
    final mime = header.startsWith('data:') && header.endsWith(';base64') ? header.substring(5, header.length - 7) : 'image/png';
    return HarnessImagePart(
      comma < 0 ? url : url.substring(comma + 1),
      mime,
      detail: imageUrl['detail'] as String?,
      maxTokens: (imageUrl['max_tokens'] as num?)?.toInt(),
    );
  }

  /// What [model]'s next reply asks of its thinking, as picked for that model.
  ({bool on, String? effort}) _thinkingOf(ModelFile model) =>
      ref.read(prefsProvider).thinkingFor(ref.read(catalogFilesProvider)[model.id]?.model);

  /// Where each of [messages] sits among the versions of its place.
  static List<ReplyPlace> _placesOf(List<ChatMessage> messages) =>
      [for (final m in messages) (node: m.node ?? -1, version: m.version)];

  /// The number of the message that message [index] of [messages] follows, as the database takes it.
  static int _parentOf(List<ChatMessage> messages, int index) =>
      index <= 0 ? ChatStore.noParent : messages[index - 1].node ?? ChatStore.noParent;

  /// Whether the files changed after the message at [node] of [chatId] (the going-back ask), best effort:
  /// false when undo is unavailable or anything fails.
  Future<bool> filesChangedSinceNode(String chatId, int node) async {
    if (!_undoAvailable) return false;
    final client = _harness;
    if (client == null) return false;
    // Bind first, then ask: going back must prompt in any chat, not only the
    // one the harness happens to be open on.
    if (_harnessChatId != chatId) {
      final info = state.byId(chatId);
      if (info == null || !await _ensureHarnessOnChat(info)) return false;
    }
    final entryId = await _entryIdOf(chatId, node);
    if (entryId == null) return false;
    try {
      return await client.filesChangedSince(entryId);
    } catch (e) {
      debugPrint('Run My AI: whether the files changed could not be asked: $e');
      return false;
    }
  }

  /// Puts the files back to before the turn of the message at [node]; what of the AI's stays in the folder, or null when
  /// the harness refuses (nothing was sent then, and the caller keeps the user's message unsent).
  Future<List<String>?> _restoreFilesBeforeTurn(String chatId, int node) async {
    final client = _harness;
    if (client == null || _harnessChatId != chatId) return null;
    final entryId = await _entryIdOf(chatId, node);
    if (entryId == null) return null;
    try {
      return await client.restoreTo(at: entryId, phase: 'before-turn');
    } catch (e) {
      debugPrint('Run My AI: the files could not be put back: $e');
      return null;
    }
  }

  /// The files the tool call [toolCallId] of the turn answering the message at [userNode]
  /// changed (fetched lazily when the step opens in the step block; addressed by the
  /// call's own id, since parallel calls can end out of order). Empty when the harness is not
  /// on this chat or refuses.
  Future<List<({String path, String kind, String? diff})>> stepChanges(String chatId, int userNode, String toolCallId) async {
    final client = _harness;
    if (client == null || _harnessChatId != chatId) return const [];
    final entryId = await _entryIdOf(chatId, userNode);
    if (entryId == null) return const [];
    try {
      return await client.snapshotChanges(entryId, toolCallId: toolCallId);
    } catch (e) {
      debugPrint('Run My AI: the files of a step could not be read: $e');
      return const [];
    }
  }

  /// Reads a spilled command-output file (the bash details' `fullOutputPath`) for the step
  /// block's Show all: at most [spilledOutputCapBytes] in all — the head and the tail around
  /// a [spilledOmittedMarker] line when the file is larger — decoded leniently; null when it
  /// cannot be read (the stored tail-kept text then stays).
  ///
  /// Containment: only a regular file directly inside the OS temp directory —
  /// where the harness spills (0o600 `pi-bash-*.log` files) — is read. The path is
  /// canonicalised first, so a symlink escaping the temp dir, a path elsewhere, and
  /// non-regular files (a FIFO would block `open()` forever) are all refused.
  Future<String?> readSpilledOutput(String path) async {
    try {
      final file = File(path);
      final stat = await file.stat();
      if (stat.type != FileSystemEntityType.file) return null;
      final resolved = await file.resolveSymbolicLinks();
      final tempDir = await Directory.systemTemp.resolveSymbolicLinks();
      final sep = Platform.pathSeparator;
      final cut = resolved.lastIndexOf(sep);
      if (cut < 0 || resolved.substring(0, cut) != tempDir) return null;
      final raf = await file.open();
      try {
        final size = stat.size;
        if (size <= spilledOutputCapBytes) {
          return utf8.decode(await raf.read(size), allowMalformed: true);
        }
        final headBytes = spilledOutputCapBytes ~/ 2;
        final head = utf8.decode(await raf.read(headBytes), allowMalformed: true);
        await raf.setPosition(size - (spilledOutputCapBytes - headBytes));
        var tail =
            utf8.decode(await raf.read(spilledOutputCapBytes - headBytes), allowMalformed: true);
        // Drop the tail's partial first line so the cut lands on a line boundary.
        final nl = tail.indexOf('\n');
        if (nl >= 0) tail = tail.substring(nl + 1);
        final headText = head.endsWith('\n') || head.isEmpty ? head : '$head\n';
        return '$headText$spilledOmittedMarker\n$tail';
      } finally {
        await raf.close();
      }
    } catch (e) {
      debugPrint('Run My AI: the spilled output could not be read: $e');
      return null;
    }
  }

  /// Puts one file of the tool call [toolCallId] of the turn answering [userNode] back to how
  /// it was before that call. A relative [path] resolves against the chat's folder (the harness
  /// refuses relative paths). False when the harness refuses.
  Future<bool> undoStepFile(String chatId, int userNode, String toolCallId, String path) async {
    final client = _harness;
    if (client == null || _harnessChatId != chatId) return false;
    final entryId = await _entryIdOf(chatId, userNode);
    if (entryId == null) return false;
    final info = state.byId(chatId);
    final resolved = info == null || _isAbsolutePath(path)
        ? path
        : '${_cwdOf(info)}${Platform.pathSeparator}$path';
    try {
      await client.undoFile(at: entryId, toolCallId: toolCallId, path: resolved);
      return true;
    } catch (e) {
      debugPrint('Run My AI: the file could not be put back: $e');
      return false;
    }
  }

  /// Rewinds the open chat to before its user message at [index]: that message and everything after it leave the
  /// chat, and [undoFiles] puts the files back the way they were before it (a refused put-back rewinds nothing).
  /// Answers the message (for the message box) once done, and what of the AI's stays in the folder; null when refused. Not while a reply or a benchmark runs.
  /// [filesKept]: files changed since that message and the user kept them; the model is told.
  Future<({ChatMessage? message, bool putBackFailed, List<String> left})> rewind(int index,
      {required bool undoFiles, bool filesKept = false}) async {
    const refused = (message: null, putBackFailed: false, left: <String>[]);
    final chat = state.open;
    if (chat == null || state.replyingId != null || _benchmarking || index < 0 || index >= chat.messages.length) {
      return refused;
    }
    if (_isLegacy(chat.id)) return refused;
    final message = chat.messages[index];
    final node = message.node;
    final client = _harness;
    if (message.role != Role.user || node == null || client == null) return refused;
    final listed = state.byId(chat.id);
    if (listed == null || _harnessChatId != chat.id && !await _ensureHarnessOnChat(listed)) return refused;
    bool still() => ref.mounted && state.open?.id == chat.id && state.replyingId == null;
    final entryId = await _entryIdOf(chat.id, node);
    if (!still()) return refused;
    if (entryId == null) return await _takeBackUnsent(chat, index) ? (message: message, putBackFailed: false, left: <String>[]) : refused;
    final left = undoFiles && _undoAvailable ? await _restoreFilesBeforeTurn(chat.id, node) : const <String>[];
    if (left == null) return (message: null, putBackFailed: true, left: const <String>[]);
    if (!still()) return refused;
    try {
      await client.rewind(entryId, filesKept: filesKept);
    } catch (e) {
      debugPrint('Run My AI: the chat ${chat.id} could not be rewound: $e');
      return refused;
    }
    // The chat file now ends before the message: the index and the screen follow it.
    final path = await ref.read(chatStoreProvider).refreshFromFile(chat.id);
    _entryIds.remove(chat.id);
    final info = state.byId(chat.id);
    if (ref.mounted && path != null && info != null && state.openId == chat.id) {
      _showPath(chat.id, await _withFileExtras(info, path));
    }
    return (message: message, putBackFailed: false, left: left);
  }

  /// Takes the sent message at [index] back when the harness never got it (stopped while the model was loading): only
  /// the app has it, and nothing came after it but its own unwritten reply. False when the harness does have it, or
  /// can't say.
  Future<bool> _takeBackUnsent(Chat chat, int index) async {
    final node = chat.messages[index].node!;
    final int sent;
    try {
      final entries = await _harness!.getEntries();
      sent = entries.where((e) => e.type == 'message' && (e.role == 'user' || e.role == 'assistant')).length;
    } catch (e) {
      debugPrint('Run My AI: the entries of chat ${chat.id} could not be read: $e');
      return false;
    }
    if (node < sent || !ref.mounted || state.open?.id != chat.id || state.replyingId != null) return false;
    ref.read(chatStoreProvider).removeMessage(chat.id, node);
    _failures.remove(chat.id);
    state = state.copyWith(
      open: () => chat.copyWith(messages: chat.messages.sublist(0, index), nextNode: node),
      failure: () => null,
    );
    ref.read(queueProvider.notifier).release(chat.id, only: QueueHold.failed);
    return true;
  }

  /// Writes [chat]'s last reply through the harness: the engine is loaded and bound to it, the harness is
  /// opened on the chat (creating its file for a new chat) and its metadata synced, then the turn runs. There is
  /// no direct-engine path any more: without a harness (or without the chat opening there) the turn fails.
  Future<void> _startTurn(Chat chat, ModelFile model, bool thinking, String? effort, EngineRun run,
      Future<Stream<ReplyEvent>> Function(HarnessChatClient client) openTurn) async {
    _basisFile = model;
    _basis = ReplyStats(
      modelName: ref.read(catalogFilesProvider)[model.id]?.model.name,
      profileName: ref.read(profilesProvider.notifier).active(model).name,
      contextLength: run.contextLength,
    );
    final seq = _turnSeq;
    bool current() => ref.mounted && seq == _turnSeq && _replying?.id == chat.id;
    final client = _harness;
    if (client == null) {
      _onTurnError(const EngineFailure('The harness is not available.'), chat, model, thinking, effort, run);
      return;
    }
    try {
      // A stopped turn's abort is answered first; the previous turn's end is written to the file and read back:
      // this turn's numbers follow it.
      await _abortDone;
      await _fileSync[chat.id];
      await _idleCompact?.catchError((Object _) {});
      await endOpenings();
      if (!current()) return;
      await _ensureEngine(model, run);
      if (!current()) return;
      final info = state.byId(chat.id);
      if (info == null || !await _ensureHarnessOnChat(info)) {
        if (current()) {
          final cause = _openFailure;
          _onTurnError(
            EngineFailure(
              'The chat could not be opened in the harness.${cause == null ? '' : '\n$cause'}',
              log: _harnessLogTail(),
            ),
            chat,
            model,
            thinking,
            effort,
            run,
          );
        }
        return;
      }
      if (!current()) return;
      await _bindEngine(chat, model, run, chat.conversationId, thinking, effort);
      if (!current()) return;
      _ranThinking[chat.id] = thinking ? effort ?? 'on' : 'off';
      _agreedThinking.remove(chat.id);
      _turnEntryBase = _messageEntries(await client.getEntries()).length;
      if (!current()) return;
    } catch (e) {
      if (current()) _onTurnError(e is EngineFailure ? e : EngineFailure('$e'), chat, model, thinking, effort, run);
      return;
    }
    final Stream<ReplyEvent> stream;
    try {
      stream = await openTurn(client);
    } catch (e) {
      if (current()) _onTurnError(EngineFailure('$e'), chat, model, thinking, effort, run);
      return;
    }
    if (!current()) {
      // Stopped or replaced while the turn was being opened: this reply is not wanted (cancelling aborts it).
      unawaited(stream.listen(null).cancel());
      return;
    }
    var engineGone = false;
    _reply = stream.listen(
      (event) {
        if (!current()) return;
        _onReply(event);
      },
      onError: (Object error) {
        if (!current()) return;
        if (error is EngineGone) {
          engineGone = true;
          unawaited(_onEngineGone(current, chat, model, thinking, effort, run));
          return;
        }
        _onTurnError(
          error is EngineFailure ? error : EngineFailure('$error', log: _harnessLogTail()),
          chat,
          model,
          thinking,
          effort,
          run,
        );
      },
      onDone: () {
        if (current() && !engineGone) _finish(finished: true);
      },
    );
    unawaited(_handOverHeld(client));
    _clientEventsSub?.cancel();
    _clientEventsSub = client.events.listen((msg) {
      if (msg['type'] == 'extract_text_request') unawaited(_answerExtractRequest(msg));
      // The model's open tool: the app opens it on the desktop (the harness's own opener cannot reach it).
      if (msg['type'] == 'open_request' && msg['target'] is String) unawaited(openTargetForTap(msg['target'] as String));
      if (msg['type'] == 'queue_update') _onQueueUpdate(msg);
      if (msg['type'] == 'runmyai_stuck') _onStuckStop(msg);
      // job_password_wait is handled by the jobs state (it knows the job's session and,
      // through safety, its chat): it calls setWaitingQuestion on the job's own chat.
      // The secrets state shows the box and does the needs-you dot / sound for the same event.
    });
  }

  /// A harness queue_update: steering/follow-up texts still held there; the rest stay above the box.
  /// (Delivered ones arrive through the run's own [ReplyUserMessage] break, not through here.)
  void _onQueueUpdate(Map<String, Object?> msg) {
    List<String> textsOf(Object? v) => [for (final e in v as List? ?? const []) if (e is String) e];
    final steering = textsOf(msg['steering']);
    final taken = [..._rawSteering];
    for (final t in steering) {
      taken.remove(t);
    }
    _steerInFlight = [..._steerInFlight, ...taken];
    _rawSteering = steering;
    _rawFollowUps = textsOf(msg['followUp']);
    _publishPending();
  }

  /// Conversions in flight for extract requests (at most 4, like the harness side): a queue of
  /// waiters hands its slot straight to the next request.
  int _extractRunning = 0;
  final _extractWaiters = <Completer<void>>[];

  Future<void> _acquireExtractSlot() async {
    if (_extractRunning < 4) {
      _extractRunning++;
      return;
    }
    final waiter = Completer<void>();
    _extractWaiters.add(waiter);
    await waiter.future;
  }

  void _releaseExtractSlot() {
    if (_extractWaiters.isNotEmpty) {
      _extractWaiters.removeAt(0).complete();
      return;
    }
    _extractRunning--;
  }

  /// Answers one harness `extract_text_request`: the whole extracted text of the PDF/Word bytes
  /// it carries (never a path), from the extract cache by content hash when seen before, else converted now.
  /// Any failure answers with the error.
  Future<void> _answerExtractRequest(Map<String, Object?> msg) async {
    final id = msg['id'] as String?;
    final ext = msg['ext'] as String?;
    final dataB64 = msg['dataB64'] as String?;
    final client = _harness;
    if (client == null || id == null) return;
    if (ext == null || dataB64 == null) {
      client.respondExtractText(id: id, error: 'bad extract request');
      return;
    }
    final Uint8List bytes;
    try {
      bytes = base64Decode(dataB64);
    } catch (e) {
      client.respondExtractText(id: id, error: '$e');
      return;
    }
    await _acquireExtractSlot();
    try {
      final text = await _extractTextCached(bytes, ext);
      client.respondExtractText(id: id, text: text);
    } catch (e) {
      client.respondExtractText(id: id, error: '$e');
    } finally {
      _releaseExtractSlot();
    }
  }

  /// The whole text of the PDF/Word [bytes], cached under the main folder's extract cache by
  /// content hash (temp file + rename, so a reader never sees half a conversion).
  Future<String> _extractTextCached(Uint8List bytes, String ext) async {
    final cacheDir = FileAttachmentExtractor.extractCacheDirIn(ref.read(foldersProvider).main);
    final key = FileAttachmentExtractor.extractCacheKeyForBytes(bytes);
    final cached = File('${cacheDir.path}/$key.txt');
    if (await cached.exists()) return cached.readAsString();
    final text = await FileAttachmentExtractor.extractWholeTextBytes('document.$ext', bytes);
    await cacheDir.create(recursive: true);
    final tmp = File('${cacheDir.path}/$key.${DateTime.now().microsecondsSinceEpoch}.tmp');
    await tmp.writeAsString(text, flush: true);
    await tmp.rename(cached.path);
    unawaited(FileAttachmentExtractor.pruneExtractCache(cacheDir).catchError((Object _) {}));
    return text;
  }

  void _publishPending() {
    state = state.copyWith(
      pendingSteering: [..._steerInFlight, ..._rawSteering],
      takenSteering: _steerInFlight.length,
      pendingFollowUps: _rawFollowUps,
    );
  }

  /// A job of [chatId]'s own session is waiting for a password: the step block's Waiting
  /// question while that chat's reply is written (called by the jobs state, which knows the
  /// job's session; never another chat's question).
  void setWaitingQuestion(String chatId, String question) {
    if (state.replyingId != chatId) return;
    // Only the step block's Waiting detail here: the secrets state owns the
    // needs-you dot / sound for a password ask (it stays silent when a saved
    // password fills by itself).
    state = state.copyWith(waitingQuestion: () => question);
  }

  /// A waiting message's text as it was typed: the harness lists a skill's label as the skill's whole text.
  static String typedText(String text) {
    final skill = RegExp(r'^<skill name="([^"]+)"[^>]*>\n[\s\S]*?\n</skill>(?:\n\n)?').firstMatch(text);
    return skill == null ? text : '/skill:${skill[1]} ${text.substring(skill.end)}'.trim();
  }

  /// Takes the message waiting for the reply's end that is listed as [text] back, with its files and quotes: the
  /// model never gets it. Null when the model already has it.
  Future<ChatMessage?> takeBackFollowUp(String text) async {
    if (_reply == null) {
      // (The turn has not opened yet: the harness does not have it.)
      final at = _heldQuiet.indexWhere((h) => h.followUp && h.sent.modelText == text);
      if (at < 0) return null;
      _heldQuiet = [..._heldQuiet]..removeAt(at);
      _rawFollowUps = [..._rawFollowUps]..remove(text);
      _publishPending();
    } else {
      try {
        if (!await _harness!.takeBackFollowUp(text)) return null;
      } catch (_) {
        return null;
      }
    }
    final typed = typedText(text);
    final sent = _takeSent(_undelivered, typed) ?? ChatMessage(Role.user, typed);
    final rows = _turnRows.indexWhere((r) => r.text == typed);
    if (rows >= 0) _turnRows.removeAt(rows);
    return sent;
  }

  /// The harness stopped this reply for repeating itself (broken-reply stop):
  /// remember its line for the failure card at [_finish] and tell the user now.
  void _onStuckStop(Map<String, Object?> msg) {
    final text = msg['text'] is String ? msg['text'] as String : null;
    if (text == null) return;
    _pendingStuckText = text;
    state = state.copyWith(waitingQuestion: () => text);
    final chatId = state.replyingId;
    if (chatId != null) {
      ref.read(chimeProvider).needsYou();
      ref.read(notificationsProvider.notifier).needsYou(chatId, NeedsYouKind.stuck);
    }
  }

  /// A turn that could not start or ended in an error: its failure card, and the chat's queue on hold.
  void _onTurnError(EngineFailure failure, Chat chat, ModelFile model, bool thinking, String? effort, EngineRun run) {
    if (!ref.mounted) return;
    final failed = chat.messages.isNotEmpty && chat.messages.last.role == Role.assistant ? chat.messages.last : null;
    _failedReply = failed?.node == null
        ? null
        : (chatId: chat.id, node: failed!.node!, versions: failed.versions, conv: failed.conv);
    ref.read(queueProvider.notifier).hold(chat.id, QueueHold.failed);
    _finish(failed: true);
    ref.read(chimeProvider).replyDone();
    state = state.copyWith(
      failure: () => _failures[chat.id] = ReplyFailure(
        chatId: chat.id,
        message: failure.message,
        log: failure.log,
        model: model,
        thinking: thinking,
        effort: effort,
        run: run,
      ),
    );
  }

  /// The engine ended while it wrote the reply: what was written stays as a paused reply, with why it ended above the
  /// message box; Resume starts the engine and goes on.
  Future<void> _onEngineGone(
      bool Function() current, Chat chat, ModelFile model, bool thinking, String? effort, EngineRun run) async {
    final backend = ref.read(backendProvider);
    final why = backend is EngineBackend ? await backend.whyEnded() : const EngineGone();
    if (!current()) return;
    ref.read(queueProvider.notifier).hold(chat.id, QueueHold.failed);
    _finish(paused: true);
    ref.read(chimeProvider).replyDone();
    state = state.copyWith(
      failure: () => _failures[chat.id] = ReplyFailure(
        chatId: chat.id,
        message: why.message,
        log: why.log,
        model: model,
        thinking: thinking,
        effort: effort,
        run: run,
        paused: true,
      ),
    );
  }

  List<String> _harnessLogTail() => _harness?.logTail ?? const [];

  /// The model [name] starts loading, or (null) the loading ended: the reply's time stands still while it loads, so
  /// its start moves on by the loading's length.
  void _setLoading(String? name) {
    final now = DateTime.now();
    final since = state.loadingSince;
    if (name != null) {
      state = state.copyWith(loadingModel: () => name, loadingSince: () => since ?? now);
      return;
    }
    final start = state.replyStartedAt;
    final words = state.wordsSince;
    state = state.copyWith(
      loadingModel: () => null,
      loadingSince: () => null,
      replyStartedAt: since != null && start != null ? () => start.add(now.difference(since)) : null,
      wordsSince: since != null && words != null ? () => words.add(now.difference(since)) : null,
    );
  }

  /// Loads [model] the way [run] says (already loaded: no loading shown), as the direct reply did inside it.
  Future<void> _ensureEngine(ModelFile model, EngineRun run) async {
    final backend = ref.read(backendProvider);
    if (backend is! EngineControl) return;
    final control = backend as EngineControl;
    final es = control.engineState.value;
    final loaded = es.phase == EnginePhase.ready && es.modelId == model.id;
    if (!loaded) {
      _setLoading(ref.read(catalogFilesProvider)[model.id]?.model.name ?? model.id);
    }
    try {
      await control.startEngine(model, run);
    } finally {
      if (!loaded) _setLoading(null);
    }
  }

  /// Binds the harness session to the engine for [chat]'s conversation (re-sent for every send, so an engine
  /// restart or swap since the last send is picked up).
  /// (No [chat]: the making of the [openings].)
  Future<void> _bindEngine(Chat? chat, ModelFile model, EngineRun run, String conversationId, bool thinking, String? effort,
      {List<({bool? on, String? effort})>? openings}) async {
    final client = _harness;
    if (client == null) return;
    final backend = ref.read(backendProvider);
    final String? baseUrl;
    if (backend is EngineBackend) {
      baseUrl = backend.engineBaseUrl;
    } else if (backend is EngineControl) {
      baseUrl = 'http://127.0.0.1';
    } else {
      return;
    }
    if (baseUrl == null) return;
    bool? vision;
    if (backend is VisionControl) {
      try {
        vision = (await (backend as VisionControl).imageSupport(model)) == ImageSupport.ready;
      } catch (_) {
        vision = null;
      }
    }
    // Only a model with a thinking switch is told on / off (and how much); one that always thinks or never does
    // gets no switch at all, as its chat template expects none.
    final entry = ref.read(catalogFilesProvider)[model.id]?.model;
    final hasSwitch = entry?.thinking == ModelThinking.optional;
    // The model maker's sampling for the thinking state (thinking switched off: its own set).
    final sets = entry?.sampling;
    final bound = await client.setEngine(
      baseUrl: baseUrl,
      conversationId: conversationId,
      thinking: hasSwitch ? thinking : null,
      effort: hasSwitch ? effort : null,
      vision: vision,
      extractText: true,
      modelName: entry?.name,
      sampling: sets == null ? null : (hasSwitch && !thinking ? sets.off : sets.thinking),
      openings: openings,
    );
    _undoAvailable = bound.undoAvailable;
    // The engine serves one model: select it for the session (set_engine only refreshes the list).
    if (bound.models.isNotEmpty) await client.setModel(bound.models.first);
    // Queue modes pinned at every bind: steering "all" (without it Pi delivers one steering message per turn boundary
    // and the sentence-end cut never happens); follow-ups one at a time - each Ctrl+Enter message waits for the reply
    // before it and gets its own reply.
    await client.setSteeringMode('all');
    await client.setFollowUpMode('one-at-a-time');
    // The safety snapshot rides every bind too (whole snapshot, from the
    // safety state alone): its reply also brings back any card still
    // waiting for this chat (the restart case).
    if (chat != null) {
      unawaited(ref.read(chatSettingsProvider.notifier).pushBound(chatId: chat.id, sessionId: client.sessionId));
    }
  }

  Future<void>? _openings;
  StreamSubscription<ReplyEvent>? _openingsTurn;
  bool _openingsEnd = false;

  /// Has the engine save the opening of a new chat (its tools, rules, skills and the user's instructions) for every
  /// thinking level of [model], so the first message of a chat need not wait for it: a hidden chat asks for them and
  /// is gone after. It loads the model and unloads it again. A message sent meanwhile goes first; what is missing then
  /// is saved with the first chats.
  Future<void> prepareOpenings(ModelFile model) async {
    final backend = ref.read(backendProvider);
    final client = _harness;
    final entry = ref.read(catalogFilesProvider)[model.id]?.model;
    if (client == null || entry == null || backend is! EngineControl || _openings != null) return;
    final control = backend as EngineControl;
    bool free() => ref.mounted && !_openingsEnd && _replying == null && !_benchmarking;
    if (!free()) return;
    final dir = Directory('${ref.read(storageProvider).dir.path}/harness/openings');
    final done = Completer<void>();
    _openings = done.future;
    try {
      final lengths = ref.read(profilesProvider.notifier).active(model).lengths;
      final run = ref.read(profilesProvider.notifier)
          .runFor(model, closestContext(lengths, ref.read(libraryProvider).contextLength));
      await control.startEngine(model, run);
      if (!free() || !await client.waitUntilRunning()) return;
      if (dir.existsSync()) dir.deleteSync(recursive: true);   // (left by an app that was closed meanwhile)
      dir.createSync(recursive: true);
      await client.newSession(
          id: 'openings', cwd: dir.path, sessionPath: '${dir.path}/chat.jsonl', pcId: installIdIn(ref.read(storageProvider).dir));
      _harnessChatId = null;
      await _bindEngine(null, model, run, 'openings', true, null, openings: [
        if (entry.thinking != ModelThinking.optional)
          (on: null, effort: null)
        else ...[
          (on: false, effort: null),
          if (entry.thinkingLevels.isEmpty) (on: true, effort: null),
          for (final level in entry.thinkingLevels) (on: true, effort: level),
        ],
      ]);
      if (!free()) return;
      final ended = Completer<void>();
      void end() => ended.isCompleted ? null : ended.complete();
      _openingsTurn = client.sendPrompt(message: 'Hello').listen((_) {}, onDone: end, onError: (Object e) {
        debugPrint('Run My AI: the openings of ${model.id} could not be saved ahead: $e');
        end();
      });
      // (cancelled by a message: its stream says nothing more)
      while (!ended.isCompleted && !_openingsEnd) {
        await Future.any([ended.future, Future<void>.delayed(const Duration(milliseconds: 100))]);
      }
    } catch (e) {
      debugPrint('Run My AI: the openings of ${model.id} could not be saved ahead: $e');
    } finally {
      _openingsTurn = null;
      if (_harnessChatId == 'openings') _harnessChatId = null;
      try {
        if (dir.existsSync()) dir.deleteSync(recursive: true);
      } on FileSystemException {
        // (left for the next time)
      }
      if (free()) await control.stopEngine();
      _openings = null;
      _openingsEnd = false;
      done.complete();
    }
  }

  /// Something needs the engine (a turn, hosting, a benchmark): what is still being saved ahead stops; done once it has.
  Future<void> endOpenings() async {
    final running = _openings;
    if (running == null) return;
    _openingsEnd = true;
    await _openingsTurn?.cancel();
    await running;
  }

  /// Re-binds after an engine (re)start, for the chat the harness is on (its current conversation).
  Future<void> _bindEngineForChat(String chatId) async {
    final info = state.byId(chatId);
    if (info == null) return;
    final model = _modelOf(info);
    if (model == null) return;
    final run = ref.read(profilesProvider.notifier).runFor(model, _contextFor(info, model));
    final thinking = _thinkingOf(model);
    final Chat chat;
    if (state.open?.id == chatId) {
      chat = state.open!;
    } else if (_replying?.id == chatId) {
      chat = _replying!;
    } else {
      final path = await ref.read(chatStoreProvider).path(chatId);
      if (!ref.mounted) return;
      chat = _pathChat(info, await _withFileExtras(info, path));
    }
    try {
      await _bindEngine(chat, model, run, chat.conversationId, thinking.on, thinking.effort);
    } catch (e) {
      debugPrint('Run My AI: the harness was not bound to the engine again: $e');
    }
  }

  /// Serializes harness binds: concurrent ensures for two chats must not race the
  /// `_harnessChatId` belief to completion order.
  Future<void>? _ensureChain;

  Future<bool> _ensureHarnessOnChat(ChatInfo info) {
    final prev = _ensureChain ?? Future<void>.value();
    // Bounded: a hung bind must not wedge every later bind forever. On timeout
    // the caller sees failure; the inner bind may still land later and the next ensure's
    // already-bound fast path (meta sync) corrects the belief.
    final next = prev
        .then((_) => _ensureHarnessOnChatInner(info))
        .timeout(const Duration(seconds: 30), onTimeout: () => false);
    _ensureChain = next.then((_) {}, onError: (_) {});
    return next;
  }

  /// Opens the harness on [info]'s chat (creating its file when it has none yet), syncs its metadata snapshot
  /// and applies a flip waiting for this chat. False when the harness could not be opened there.
  Future<bool> _ensureHarnessOnChatInner(ChatInfo info) async {
    final client = _harness;
    if (client == null) return false;
    _openFailure = null;
    // A harness still starting (app start, or a restart after a crash) is waited for, not failed at once.
    if (!await client.waitUntilRunning()) {
      _openFailure = client.notRunningReason ?? 'The harness is not running.';
      return false;
    }
    if (_harnessChatId == info.id) {
      await _syncMeta(info);
      return true;
    }
    // (opening another chat would end the compaction)
    if ((state.idleCompacting?.chatId ?? info.id) != info.id) return false;
    try {
      final path = _chatPathOf(info);
      // A Projects chat with a main folder works in it; Chat chats and Default ones in their own files/ beside
      // their chat file (a Default chat made when they shared one folder moves to its own here).
      final main = info.kind == ChatKind.code ? info.mainFolder : null;
      if (File(path).existsSync()) {
        // Its files/ where the chat is now: the file names the place it was made in, gone once the chats folder moved.
        final own = main == null ? (Directory(_filesDirOf(info))..createSync(recursive: true)).path : null;
        if (own != null && info.kind == ChatKind.code) createProjectNotesFile(own);
        final opened = await client.openSession(path, cwd: main ?? own);
        if (opened.cancelled) return false;
      } else {
        final files = Directory(_filesDirOf(info))..createSync(recursive: true);
        // (a Default chat's own folder is its project: its notes file, as an opened folder gets)
        if (main == null && info.kind == ChatKind.code) createProjectNotesFile(files.path);
        await client.newSession(
          id: info.id,
          cwd: main ?? files.path,
          sessionPath: path,
          pcId: installIdIn(ref.read(storageProvider).dir),
        );
      }
      _harnessChatId = info.id;
      await _syncMeta(info);
      // A bind that is not an engine bind (a `!` command, a going-back ask) still puts this
      // chat's safety snapshot in force before anything runs on it. Awaited, so
      // the push lands by construction, not by same-socket ordering luck.
      await ref.read(chatSettingsProvider.notifier).pushBound(chatId: info.id, sessionId: client.sessionId);
      return true;
    } catch (e) {
      debugPrint('Run My AI: the chat ${info.id} could not be opened in the harness: $e');
      _openFailure = e is HarnessCommandException ? e.message : '$e';
      return false;
    }
  }

  /// Why the last [_ensureHarnessOnChatInner] failed, for the failure shown with Try again.
  String? _openFailure;

  /// Writes [info]'s snapshot to the harness: into the open chat's file, or, with [other], straight
  /// into that chat's own chat.jsonl (when it is there), so the change survives a restart.
  Future<void> _syncMeta(ChatInfo info, {bool other = false}) async {
    final client = _harness;
    if (client == null) return;
    final path = _chatPathOf(info);
    if (other ? (_harnessChatId == info.id || !File(path).existsSync()) : _harnessChatId != info.id) return;
    final pinnedIndex = state.pinned.indexOf(info.id);
    try {
      await client.setChatMeta({
        'title': info.title,
        'kind': info.kind.name,
        'pin': pinnedIndex < 0 ? null : pinnedIndex,
        'archived': info.archived,
        'sort': info.sort,
        'modelFileId': info.modelId,
        'contextLength': info.contextLength,
        'allowedReads': info.allowedReads,
        // Projects chats carry their folders in the snapshot (Chat chats never have any).
        if (info.kind == ChatKind.code) ...{'mainFolder': info.mainFolder, 'extraFolders': info.extraFolders},
      }, otherChat: other ? (sessionPath: path, chatId: info.id) : null);
    } catch (e) {
      debugPrint('Run My AI: the metadata of chat ${info.id} was not saved to the harness: $e');
    }
  }

  /// Syncs the harness-open chat's snapshot after a change (rename, pin, model, archive…), and
  /// the snapshots of [also] (chats the change touched that the harness has not open).
  void _syncHarnessMeta([Iterable<String> also = const []]) {
    final id = _harnessChatId;
    final info = id == null ? null : state.byId(id);
    if (info != null) unawaited(_syncMeta(info));
    for (final other in also.toSet()) {
      final changed = other == id ? null : state.byId(other);
      if (changed != null) unawaited(_syncMeta(changed, other: true));
    }
  }

  /// Sets [chatId]'s main folder (Projects chats only). It never changes once set — another project
  /// is a new chat — unless [replaceMissing] and the old folder is gone (the find-it path). The
  /// first pick silently creates an empty AGENTS.md in it when it has no notes file yet. While the
  /// harness is on the chat it reopens there (now, or at the reply's end while one is written).
  Future<void> setMainFolder(String chatId, String path, {bool replaceMissing = false}) async {
    final info = state.byId(chatId);
    if (info == null || info.kind != ChatKind.code) return;
    if (!_isAbsolutePath(path) || !Directory(path).existsSync()) return;
    final current = info.mainFolder;
    if (current == path) return;
    if (current != null && !(replaceMissing && !Directory(current).existsSync())) return;
    if (current == null) _createAgentsMd(path);
    _applyFolders(info, mainFolder: path, extraFolders: info.extraFolders);
    await _reopenForCwd(chatId, path);
  }

  /// Drops [chatId]'s extra folders that are no longer there (silently; the main folder stays).
  void pruneMissingExtras(String chatId) {
    final info = state.byId(chatId);
    if (info == null || info.kind != ChatKind.code) return;
    final kept = [for (final f in info.extraFolders) if (Directory(f).existsSync()) f];
    if (kept.length == info.extraFolders.length) return;
    _applyFolders(info, mainFolder: info.mainFolder, extraFolders: kept);
  }

  /// Makes [path], another folder the user picked, the main folder of [chatId] in place of its missing
  /// one, and leaves the folder-moved line for the next message sent there (files of the old folder
  /// may be missing).
  Future<void> useOtherMainFolder(String chatId, String path) async {
    if (state.byId(chatId) == null) return;
    _pendingFolderNote[chatId] = path;
    await setMainFolder(chatId, path, replaceMissing: true);
    // (not taken - not a folder, or the old one came back: no line about a move)
    if (state.byId(chatId)?.mainFolder != path) _pendingFolderNote.remove(chatId);
  }

  /// The chat's new folders everywhere they live: the index, the list on screen, the harness snapshot.
  void _applyFolders(ChatInfo info, {required String? mainFolder, required List<String> extraFolders}) {
    ref.read(chatStoreProvider).setFolders(info.id, mainFolder, extraFolders);
    state = state.copyWith(
      chats: [for (final c in state.chats) c.id == info.id ? c.withFolders(mainFolder, extraFolders) : c],
    );
    _syncHarnessMeta();
  }

  void _createAgentsMd(String folder) => createProjectNotesFile(folder);

  /// Reopens the harness session of [chatId] in [cwd] (its new main folder): now when idle, or at
  /// the reply's end while one is written there.
  Future<void> _reopenForCwd(String chatId, String cwd) async {
    if (_harnessChatId != chatId) return;
    if (state.replyingId != null) {
      _pendingCwd[chatId] = cwd;
      return;
    }
    await _reopenNow(chatId, cwd);
  }

  Future<void> _reopenNow(String chatId, String cwd) async {
    final client = _harness;
    final info = state.byId(chatId);
    if (client == null || info == null || _harnessChatId != chatId) return;
    try {
      final opened = await client.openSession(_chatPathOf(info), cwd: cwd);
      if (opened.cancelled) return;
      await _syncMeta(info);
    } catch (e) {
      debugPrint('Run My AI: the chat $chatId could not be reopened in its folder: $e');
    }
  }

  /// The gate every queued send passes before it goes out (the message box has its own, before
  /// the text is even taken): a Projects chat's missing extras are dropped silently, and a
  /// missing main folder asks through [missingFolderGate]. False — the message stays queued, on
  /// hold, until a choice lets it through — when no page is up to ask or the choice does not
  /// leave a folder in place. No queued path reaches the harness with a gone cwd.
  Future<bool> _queueFolderGate(String chatId) async {
    final info = state.byId(chatId);
    if (info == null || info.kind != ChatKind.code) return true;
    pruneMissingExtras(chatId);
    final main = state.byId(chatId)?.mainFolder;
    if (main == null || Directory(main).existsSync()) return true;
    final gate = missingFolderGate;
    var allowed = false;
    if (gate != null) {
      try {
        allowed = await gate(chatId, main);
      } catch (e) {
        debugPrint('Run My AI: the missing-folder choice for chat $chatId failed: $e');
      }
    }
    if (!allowed) ref.read(queueProvider.notifier).hold(chatId, QueueHold.stopped);
    return allowed;
  }

  /// Applies a main-folder reopen waiting for [chatId] (see [_pendingCwd]), at its reply's end.
  Future<void> _applyPendingCwd(String chatId) async {
    final cwd = _pendingCwd.remove(chatId);
    if (cwd == null || _harnessChatId != chatId || state.replyingId != null) return;
    await _reopenNow(chatId, cwd);
  }

  /// One metadata patch to the harness-open chat (or to [chatId]'s when it is the open one), best effort
  /// (logged, never blocking the change here).
  Future<void> _patchMeta(Map<String, Object?> patch, {String? chatId}) async {
    final client = _harness;
    if (client == null || _harnessChatId == null) return;
    if (chatId != null && _harnessChatId != chatId) return;
    try {
      await client.setChatMeta(patch);
    } catch (e) {
      debugPrint('Run My AI: the chat metadata was not saved to the harness: $e');
    }
  }

  /// The entry ids of [chatId]'s messages by node number (message entries in file order), looked up when needed.
  Future<String?> _entryIdOf(String chatId, int node) async {
    var ids = _entryIds[chatId] ?? await _fetchEntryIds(chatId);
    // (A cached list shorter than the node is from before a turn ended: read it again.)
    if (ids != null && node >= ids.length) ids = await _fetchEntryIds(chatId);
    return ids != null && node >= 0 && node < ids.length ? ids[node] : null;
  }

  Future<List<String>?> _fetchEntryIds(String chatId) async {
    final client = _harness;
    if (client == null || _harnessChatId != chatId) return _entryIds[chatId];
    try {
      final entries = await client.getEntries();
      // Node numbers count only the chat's own messages (as the chat-file reader does): Pi also writes a system
      // message entry, which is not one of them.
      final ids = [for (final e in entries) if (e.type == 'message' && (e.role == 'user' || e.role == 'assistant')) e.id];
      return _entryIds[chatId] = ids;
    } catch (e) {
      debugPrint('Run My AI: the entries of chat $chatId could not be read: $e');
      return _entryIds[chatId];
    }
  }

  /// After a reply ended (or was stopped), a `!` run ended, or the shown version of a chat changed: the next waiting
  /// message goes out by itself - [first]'s if it has one of its shown branch, else the first other chat's (the
  /// harness switches there, its queued flips apply, then it sends).
  void _drainOtherQueues({String? first}) {
    if (state.replyingId != null || _benchmarking) return;
    unawaited(_drainQueues(first));
  }

  Future<void> _drainQueues(String? first) async {
    final ids = [
      ?first,
      for (final MapEntry(key: chatId, value: queue) in ref.read(queueProvider).entries)
        if (chatId != first && queue.hold == null && queue.messages.isNotEmpty) chatId,
    ];
    for (final chatId in ids) {
      if (!ref.mounted || state.replyingId != null || _benchmarking) return;
      // Between a reply's end and the next waiting message's start no reply runs for a moment (the chat's file is
      // read back first): meanwhile the hand-over counts as busy, so a message sent in another chat waits its turn.
      _handingOver = chatId;
      try {
        if (await _sendQueuedIn(chatId)) return;
      } finally {
        if (_handingOver == chatId) _handingOver = null;
      }
    }
    // (a message another chat queued during the hand-over goes now, if none went)
    if (ref.mounted && state.replyingId == null && !_benchmarking && first != null) _drainOtherQueues();
  }

  /// The chat whose waiting message is being handed over right now (see [_drainQueues]).
  String? _handingOver;

  /// Whether a waiting message is being handed over right now (tests).
  bool get handingOver => _handingOver != null;

  /// Sends [chatId]'s next waiting message of the branch the chat shows, unless its queue is on hold; true when one
  /// went out. A message queued on another branch waits until that branch is shown again.
  Future<bool> _sendQueuedIn(String chatId) async {
    final waiting = ref.read(queueProvider)[chatId];
    if (waiting == null || waiting.hold != null || waiting.messages.isEmpty) return false;
    final info = state.byId(chatId);
    if (info == null || _isLegacy(chatId)) return false;
    final model =
        ref.read(catalogFilesProvider)[info.modelId ?? '']?.file ?? ref.read(pickedModelProvider)?.file;
    final queue = ref.read(queueProvider.notifier);
    if (model == null) {
      queue.hold(chatId, QueueHold.stopped);
      return false;
    }
    // The last reply's file read back and its version flips applied first: the branch shown is the one to send on.
    await _fileSync[chatId];
    if (!ref.mounted) return false;
    final path = await ref.read(chatStoreProvider).path(chatId);
    if (!ref.mounted || state.replyingId != null) return false;
    final extras = await _withFileExtras(info, path);
    // The folder is asked about only when a message of the shown branch is there to go.
    final sent = shownNodes(extras.messages);
    if (!ref.mounted || !(ref.read(queueProvider)[chatId]?.messages.any((m) => m.belongsTo(sent)) ?? false)) {
      return false;
    }
    if (!await _queueFolderGate(chatId)) return false;
    // Taking the message and starting its turn happen together, after the last await: a second drain running at
    // the same time sees this reply under way and leaves the queue alone (two takes could send out of order).
    if (!ref.mounted || state.replyingId != null || ref.read(queueProvider)[chatId]?.hold != null) return false;
    final next = queue.take(chatId, sent);
    if (next == null) return false;
    _post(_pathChat(info, extras), next.text, model, attachments: next.attachments, rows: next.rows, isNew: false);
    return true;
  }

  /// Writes the failed reply of [ReplyFailure] again, in its conversation (the harness keeps the failed entry as
  /// an older version; what it wrote before failing is replaced on screen); the new reply becomes the shown one.
  Future<void> retry() async {
    final failure = state.failure;
    final open = state.open;
    if (failure == null || state.replyingId != null || _benchmarking || open == null || open.id != failure.chatId) return;
    if (_isLegacy(open.id)) return;
    final failedInOpen =
        open.messages.isNotEmpty && open.messages.last.role == Role.assistant ? open.messages.last : null;
    final stored = _failedReply?.chatId == open.id ? _failedReply : null;
    final failedNode = failedInOpen?.node ?? stored?.node;
    final info = state.byId(open.id);
    if (info == null) return;
    // The failed reply's entry, read with the harness on this chat (a lookup from another chat finds nothing).
    final entryId = failedNode == null || !await _ensureHarnessOnChat(info) ? null : await _entryIdOf(open.id, failedNode);
    if (!ref.mounted || state.replyingId != null || state.failure != failure) return;
    if (entryId == null) {
      await _sendAgain(open, failedInOpen, failure);
      return;
    }
    if (failedNode == null) return; // (a found entry always has its node)
    final failedVersions = failedInOpen?.versions ?? stored?.versions ?? 1;
    final kept = failedInOpen == null ? open.messages : open.messages.sublist(0, open.messages.length - 1);
    ref.read(chatStoreProvider).removeMessage(open.id, failedNode);
    ref.read(thinkingProvider.notifier).forget((chatId: open.id, index: failedNode));
    _failedReply = null;
    // The failed entry stays in the file as an older version: the new reply is the next version at its place.
    final reply = ChatMessage(Role.assistant, '',
        node: open.nextNode,
        version: failedVersions,
        versions: failedVersions + 1,
        conv: failedInOpen?.conv ?? stored?.conv ?? kept.lastOrNull?.conv);
    final chat = open.copyWith(messages: [...kept, reply], nextNode: open.nextNode + 1);
    _replying = chat;
    _keepAwakeAcquire = KeepAwakeGate.instance.acquire();
    state = state.copyWith(
        open: () => chat,
        replyingId: () => chat.id,
        replyingPath: _placesOf(chat.messages),
        failure: () => (_failures..remove(chat.id))[chat.id],
        speed: () => null);
    ref.read(queueProvider.notifier).release(chat.id, only: QueueHold.failed);
    unawaited(_startTurn(chat, failure.model, failure.thinking, failure.effort, failure.run,
        (client) async => client.retry(entryId)));
  }

  /// Try again for a reply the harness has no entry of (it failed before the harness had the message, or before
  /// it wrote any reply): the user's message is sent again - when the file has it, after a rewind to before it, so
  /// the chat never shows it twice.
  Future<void> _sendAgain(Chat open, ChatMessage? failedInOpen, ReplyFailure failure) async {
    final messages = failedInOpen == null ? open.messages : open.messages.sublist(0, open.messages.length - 1);
    final user = messages.lastOrNull;
    if (user == null || user.role != Role.user || user.node == null) return;
    final index = messages.length - 1;
    final userEntry = await _entryIdOf(open.id, user.node!);
    if (!ref.mounted || state.replyingId != null) return;
    if (userEntry != null) {
      try {
        await _harness?.rewind(userEntry);
      } catch (e) {
        debugPrint('Run My AI: the failed message of chat ${open.id} could not be sent again: $e');
        return;
      }
      await ref.read(chatStoreProvider).refreshFromFile(open.id);
      _entryIds.remove(open.id);
      if (!ref.mounted || state.replyingId != null) return;
    } else {
      ref.read(chatStoreProvider).removeMessage(open.id, user.node!);
    }
    final base = open.copyWith(messages: messages.sublist(0, index));
    _failures.remove(open.id);
    state = state.copyWith(failure: () => null);
    ref.read(queueProvider.notifier).release(open.id, only: QueueHold.failed);
    _post(base, user.text, failure.model, attachments: user.attachments, rows: user.rows, isNew: false);
  }

  /// Pauses the reply being written: the words so far are kept and it is marked paused, so Resume can continue it
  /// (no sound: the user pressed it). The harness stops the model and the current step's command still in its
  /// first wait; background tasks keep running. This chat's waiting messages stay held (only Send next lets them
  /// out); another chat's waiting ones go out as this reply ends.
  void pause() {
    final id = state.replyingId;
    ref.read(chatLinesProvider.notifier).used('pause');
    if (id != null) ref.read(queueProvider.notifier).hold(id, QueueHold.stopped);
    // Unread steering goes back on the branch the paused reply is on.
    final branch = lastShownNode(_replying?.messages ?? const []);
    final undelivered = _undelivered;
    _abortDone = _reply?.cancel();
    _finish(paused: true);
    unawaited(_requeueUnreadSteering(id, branch, undelivered));
  }

  /// Continues the open chat's paused reply from where it stopped: the new words are written on in the same
  /// bubble, and the chat is rebuilt from its file when the reply ends.
  void resume(ModelFile model) {
    final open = state.open;
    if (open == null || !state.openPaused || _benchmarking || _isLegacy(open.id)) return;
    final paused = open.messages.last;
    final chat = open.copyWith(
      updatedAt: DateTime.now(),
      messages: [...open.messages.sublist(0, open.messages.length - 1), paused.copyWith(stopped: false)],
    );
    _begin(chat, model, isNew: false, now: DateTime.now(), resume: true);
  }

  /// The reply's chat is [tokens] big now (a request's prompt, or a request that ended): the ring counts from here.
  void _setContextAt(int tokens) {
    final chatId = _replying?.id;
    if (chatId == null) return;
    final speed = state.speed;
    final written = speed != null && speed.chatId == chatId && !speed.done ? speed.predictedTokens ?? 0 : 0;
    state = state.copyWith(contextAt: () => (chatId: chatId, tokens: tokens, written: written));
  }

  /// Finished-job news in [chatId] goes to its model as a reply of its own after the chat's last message (no
  /// message from the user). [auto]: only while the chat is the active one (the harness is on it and its model is
  /// loaded) and nothing else replies: news never starts the model; otherwise it waits for the bar or the next
  /// message. Returns whether the reply started.
  Future<bool> continueWithNews(String chatId, {bool auto = false}) async {
    bool free() => ref.mounted && _replying == null && !_benchmarking && !_isLegacy(chatId);
    if (!free()) return false;
    var info = state.byId(chatId);
    if (info == null) return false;
    ModelFile? model;
    if (auto) {
      final backend = ref.read(backendProvider);
      if (backend is! EngineControl || _harnessChatId != chatId) return false;
      final es = (backend as EngineControl).engineState.value;
      if (es.phase != EnginePhase.ready) return false;
      model = ref.read(catalogFilesProvider)[es.modelId ?? '']?.file;
    } else {
      model = ref.read(catalogFilesProvider)[info.modelId ?? '']?.file ?? ref.read(pickedModelProvider)?.file;
    }
    if (model == null) return false;
    var chat = state.open?.id == chatId ? state.open : null;
    if (chat == null) {
      final enriched = await _withFileExtras(info, await ref.read(chatStoreProvider).path(chatId));
      info = state.byId(chatId);
      if (!free() || info == null) return false;
      chat = _pathChat(info, enriched);
    }
    final now = DateTime.now();
    final conv = chat.conversationId;
    final reply = ChatMessage(Role.assistant, '', node: chat.nextNode, conv: conv == chat.id ? null : conv, wake: true);
    _begin(chat.copyWith(updatedAt: now, messages: [...chat.messages, reply], nextNode: chat.nextNode + 1), model,
        isNew: false, now: now, news: true);
    return true;
  }

  /// After Stop: the messages the harness never read go back into this chat's on-hold queue as they were [sent],
  /// with their files and quotes (not sent by itself; Send next lets them out).
  Future<void> _requeueUnreadSteering(String? id, int? branch, List<ChatMessage> sent) async {
    if (id == null) return;
    final client = _harness;
    if (client == null) return;
    try {
      final queued = await client.clearQueue();
      final queue = ref.read(queueProvider.notifier);
      for (final text in [...queued.steering, ...queued.followUp]) {
        final typed = typedText(text);
        final m = _takeSent(sent, typed);
        queue.add(id, m?.text ?? typed,
            attachments: m?.attachments ?? const [], rows: m?.rows ?? const [], after: branch);
      }
      // (The hold from stop() only sticks once the queue has messages.)
      if (queued.steering.isNotEmpty || queued.followUp.isNotEmpty) {
        queue.hold(id, QueueHold.stopped);
      }
    } catch (_) {
      // The harness is gone: nothing unread to take back.
    }
  }

  /// Tells the engine which chats' saved states to keep longest: every branch of a pinned chat.
  void _tellPinned(List<String> pinned) {
    final backend = ref.read(backendProvider);
    if (backend is! EngineControl) return;
    unawaited((backend as EngineControl).setPinnedChats([
      for (final id in pinned) ...[id, ...?_branches[id]],
    ]));
  }

  /// Deletes the chat's saved states and snapshots, those of every branch too.
  void _eraseState(String id) {
    final backend = ref.read(backendProvider);
    if (backend is! EngineControl) return;
    for (final conversation in [id, ...?_branches[id]]) {
      unawaited((backend as EngineControl).eraseChatState(conversation));
    }
  }

  /// The length [model] runs with for the chat [info]: its own, or the one last picked, as far as the model can.
  int _contextFor(ChatInfo info, ModelFile model) => closestContext(
    ref.read(profilesProvider.notifier).active(model).lengths,
    info.contextLength ?? ref.read(libraryProvider).contextLength,
  );

  /// The user picked a model: it is the one new chats start with, and from now on the open chat's. Nothing loads.
  void pickModel(String fileId) {
    ref.read(libraryProvider.notifier).pick(fileId);
    final info = state.byId(state.openId);
    if (info != null) _setChoices(info.withChoices(modelId: fileId, contextLength: info.contextLength));
  }

  /// The user picked a context length: the open chat's from now on, and what new chats start with.
  void pickContext(int contextLength) {
    ref.read(libraryProvider.notifier).pickContext(contextLength);
    final info = state.byId(state.openId);
    if (info != null) _setChoices(info.withChoices(modelId: info.modelId, contextLength: contextLength));
  }

  void _setChoices(ChatInfo info) {
    ref.read(chatStoreProvider).setChoices(info.id, info.modelId, info.contextLength);
    state = state.copyWith(chats: [for (final c in state.chats) c.id == info.id ? info : c]);
    _syncHarnessMeta();
  }

  /// Starts the open chat's waiting messages again: the first goes out now, the rest after it.
  /// Through the same missing-folder gate as every queued send (see [_queueFolderGate]): the
  /// message stays queued, on hold, until its folder is sorted out.
  void sendQueued(ModelFile model) {
    final open = state.open;
    if (open == null || state.replyingId != null || _benchmarking) return;
    unawaited(_sendQueuedNow(open.id, model));
  }

  Future<void> _sendQueuedNow(String chatId, ModelFile model) async {
    if (!await _queueFolderGate(chatId)) return;
    if (!ref.mounted || state.replyingId != null || _benchmarking || state.openId != chatId) return;
    final open = state.open;
    if (open == null || open.id != chatId) return;
    final queue = ref.read(queueProvider.notifier)..release(chatId);
    final next = queue.take(chatId, shownNodes(open.messages));
    if (next != null) _post(open, next.text, model, attachments: next.attachments, rows: next.rows, isNew: false);
  }

  /// Gives the chat a new title; an empty one keeps the old title. Its place in the list does not change.
  void rename(String id, String title) {
    title = title.trim();
    final info = state.byId(id);
    if (info == null || title.isEmpty || title == info.title) return;
    ref.read(chatStoreProvider).rename(id, title);
    if (_replying?.id == id) _replying = _replying!.copyWith(title: title);
    final open = state.open;
    state = state.copyWith(
      chats: [
        for (final c in state.chats)
          c.id == id ? c.withTitle(title) : c,
      ],
      open: open?.id == id ? () => open!.copyWith(title: title) : null,
    );
    _syncHarnessMeta([id]);
  }

  /// Saves [text] as a saved prompt: a skill in our folder (disable-model-invocation,
  /// `runmyai.saved-prompt`) named by a slug of its first line, with `-2`, `-3`… on a
  /// clash with any existing skill name. Returns the name, or null when nothing was saved.
  Future<String?> saveAsPrompt(String text) async {
    final trimmed = text.trim();
    if (trimmed.isEmpty) return null;
    final firstLine = trimmed.split('\n').first.trim();
    var slug = firstLine
        .toLowerCase()
        .split(RegExp(r'[^a-z0-9]+'))
        .where((s) => s.isNotEmpty)
        .join('-');
    if (slug.length > 40) slug = slug.substring(0, 40).replaceAll(RegExp(r'-+$'), '');
    if (slug.isEmpty) slug = 'prompt';

    final oursDir = Directory('${ref.read(storageProvider).dir.path}/skills');
    final taken = <String>{};
    try {
      taken.addAll([for (final s in await _harness?.getSkills(includeDisabled: true) ?? const []) s.name]);
    } catch (_) {
      // No catalog reachable: the folder scan below still avoids clashes there.
    }
    if (oursDir.existsSync()) {
      for (final e in oursDir.listSync()) {
        if (e is Directory) taken.add(e.path.split('/').last);
      }
    }
    var name = slug;
    var n = 2;
    while (taken.contains(name) || Directory('${oursDir.path}/$name').existsSync()) {
      name = '$slug-${n++}';
    }
    final dir = Directory('${oursDir.path}/$name')..createSync(recursive: true);
    String quoted(String v) => "'${v.replaceAll("'", "''")}'";
    final description = firstLine.isEmpty ? 'Saved prompt' : (firstLine.length > 200 ? firstLine.substring(0, 200) : firstLine);
    File('${dir.path}/SKILL.md').writeAsStringSync(
      '---\n'
      'name: $name\n'
      'description: ${quoted(description)}\n'
      'disable-model-invocation: true\n'
      'metadata:\n'
      '  runmyai.saved-prompt: "true"\n'
      '---\n'
      '$trimmed\n',
    );
    return name;
  }

  /// Marks the open chat's sent message at [index] as a bookmark, or (when it is one) not any more.
  void toggleBookmark(int index) {
    final chat = state.open;
    if (chat == null || index < 0 || index >= chat.messages.length || chat.messages[index].role != Role.user) return;
    final node = chat.messages[index].node;
    if (node == null) return;
    final bookmark = !chat.messages[index].bookmark;
    List<ChatMessage> marked(List<ChatMessage> messages) =>
        [for (var i = 0; i < messages.length; i++) messages[i].node == node ? messages[i].withBookmark(bookmark) : messages[i]];
    ref.read(chatStoreProvider).setBookmark(chat.id, node, bookmark);
    unawaited(() async {
      if (_harnessChatId != chat.id) {
        // Not the chat the harness has open: its own file takes the label, the message named by node number.
        final info = state.byId(chat.id);
        final client = _harness;
        if (info == null || client == null || !File(_chatPathOf(info)).existsSync()) return;
        try {
          await client.setChatMeta({
            'bookmark': {'node': node, 'value': bookmark},
          }, otherChat: (sessionPath: _chatPathOf(info), chatId: chat.id));
        } catch (e) {
          debugPrint('Run My AI: the bookmark of chat ${chat.id} was not saved to the harness: $e');
        }
        return;
      }
      final entryId = await _entryIdOf(chat.id, node);
      if (entryId != null) {
        await _patchMeta({
          'bookmark': {'entryId': entryId, 'value': bookmark},
        }, chatId: chat.id);
      }
    }());
    if (bookmark) ref.read(chatLinesProvider.notifier).used('bookmark');
    // The chat being replied to keeps its own copy of the messages: marked there too.
    if (_replying?.id == chat.id) _replying = _replying!.copyWith(messages: marked(_replying!.messages));
    state = state.copyWith(open: () => chat.copyWith(messages: marked(chat.messages)));
  }

  /// Archives the chat: it leaves the list (and Pinned) for Archived, and works as usual there.
  void archive(String id) {
    final info = state.byId(id);
    if (info == null || info.archived) return;
    final now = DateTime.now();
    ref.read(chatStoreProvider).setArchived(id, now, now);
    ref.read(chatLinesProvider.notifier).used('archive');
    _eraseState(id);
    state = state.copyWith(
      chats: [for (final c in state.chats) c.id == id ? c.withArchived(now, now: now) : c],
      pinned: [for (final p in state.pinned) if (p != id) p],
    );
    _syncHarnessMeta([id, ...state.pinned]);
  }

  /// Brings the chat back to the list, at the top of Today.
  void unarchive(String id) {
    final info = state.byId(id);
    if (info == null || !info.archived) return;
    final now = DateTime.now();
    ref.read(chatStoreProvider).setArchived(id, null, now);
    state = state.copyWith(
        chats: sortChats([for (final c in state.chats) c.id == id ? c.withArchived(null, now: now) : c]));
    _syncHarnessMeta([id]);
  }

  /// Pins the chat at the bottom of the pinned ones.
  void pin(String id) {
    if (state.pinned.contains(id)) return;
    ref.read(chatLinesProvider.notifier).used('pin');
    _setPins([...state.pinned, id]);
  }

  /// Unpins the chat; it goes back to its place by date.
  void unpin(String id) => _setPins([for (final p in state.pinned) if (p != id) p]);

  /// Moves the pinned chat at [from] so it ends up at [to] (both positions among the shown section's pinned chats).
  void movePin(int from, int to) {
    final pins = [for (final c in state.shownPins) c.id];
    if (from < 0 || from >= pins.length) return;
    final id = pins.removeAt(from);
    pins.insert(to.clamp(0, pins.length), id);
    final mine = state.shownPins.map((c) => c.id).toSet();
    _setPins([for (final p in state.pinned) if (!mine.contains(p)) p, ...pins]);
  }

  /// Moves the chat at [from] to [to] among [day], the chats under one date heading in the order shown. They get
  /// places one after another from the top one's down, so the order stays until one of them gets a new message.
  void moveInDay(List<String> day, int from, int to) {
    final ids = [...day];
    if (from < 0 || from >= ids.length || ids.length < 2) return;
    ids.insert(to.clamp(0, ids.length - 1), ids.removeAt(from));
    final byId = {for (final c in state.chats) c.id: c};
    final top = [for (final id in ids) ?byId[id]?.order].fold(double.negativeInfinity, (a, b) => a > b ? a : b);
    final sorts = {for (var i = 0; i < ids.length; i++) ids[i]: top - i};
    state = state.copyWith(
        chats: sortChats([for (final c in state.chats) sorts.containsKey(c.id) ? c.withSort(sorts[c.id]!) : c]));
    ref.read(chatStoreProvider).setSorts(sorts);
    _syncHarnessMeta(ids);
  }

  /// Before the chat [id] is deleted: moves the files in its own folder to the kept files. Null once that is done, or
  /// when there are none. Else why not, with nothing moved; the chat stays then. A program that has one of the files
  /// open is asked about first, before the chat's reply and tasks are stopped for the move.
  Future<KeepFilesProblem?> keepFilesOf(String id) async {
    final info = state.byId(id);
    if (info == null) return null;
    final files = Directory(_filesDirOf(info));
    try {
      if (!holdsFiles(files)) return null;
      final open = await openFileUnder(files.path);
      if (open != null) return (open: open, reason: '');
      if (state.replyingId == id) pause();
      await _abortDone;
      try {
        await _harness?.stopChatJobs(id);
      } catch (e) {
        // (A task that runs on and holds a file: the move says so.)
        debugPrint('Run My AI: the tasks of the chat $id could not be stopped: $e');
      }
      keepFiles(files, chatsFolder: ref.read(foldersProvider).chats, title: info.title);
      return null;
    } on FileSystemException catch (e) {
      debugPrint('Run My AI: the files of the chat $id could not be moved: $e');
      return (open: null, reason: e.osError?.message ?? e.message);
    }
  }

  /// Deletes the chat and its messages (its files are moved away first: [keepFilesOf]). A reply being written in it is stopped first, and so are its background
  /// tasks and its terminal; if it was open, a new chat opens.
  void delete(String id) {
    final info = state.byId(id);
    if (info == null) return;
    if (state.replyingId == id) {
      _abortDone = _reply?.cancel();
      _forgetReply();
    }
    final wasThere = _harnessChatId == id;
    if (wasThere) {
      _harnessChatId = null;
      _entryIds.remove(id);
      _pendingCwd.remove(id);
      _pendingFolderNote.remove(id);
    }
    ref.read(chatStoreProvider).delete(id);
    unawaited(_deleteInHarness(info, wasThere: wasThere));
    // The deleted chat's safety cards and mode entry go with it; the jobs
    // state watches the safety sessions and drops the deleted chat's job rows itself.
    ref.read(chatSettingsProvider.notifier).forgetChat(id);
    ref.read(thinkingProvider.notifier).forgetFrom(id);
    ref.read(queueProvider.notifier).forget(id);
    _eraseState(id);
    _branches.remove(id);
    _openIn.removeWhere((_, open) => open == id);
    final wasOpen = state.openId == id;
    state = state.copyWith(
      chats: [for (final c in state.chats) if (c.id != id) c],
      pinned: [for (final p in state.pinned) if (p != id) p],
      openId: wasOpen ? () => null : null,
      open: wasOpen ? () => null : null,
      replyingId: state.replyingId == id ? () => null : null,
      replyingPath: state.replyingId == id ? const [] : null,
      loadingModel: state.replyingId == id ? () => null : null,
      loadingSince: state.replyingId == id ? () => null : null,
      speed: state.speed?.chatId == id ? () => null : null,
    );
  }

  /// The harness's part of deleting a chat: it moves off the chat (once the chat's stopped reply has ended, and in turn
  /// with the chats being opened), stops the chat's tasks and removes its undo stores. Then what is left goes
  /// directly: the undo stores when the harness is down, and what a task wrote or still used in the chat's folder.
  Future<void> _deleteInHarness(ChatInfo info, {required bool wasThere}) async {
    final id = info.id;
    final folders = ref.read(foldersProvider);
    final folder = File(_chatPathOf(info)).parent;
    final client = _harness;
    if (client != null) {
      try {
        final left = (_ensureChain ?? Future<void>.value()).then((_) async {
          await _abortDone;
          // (Another chat opened meanwhile is not touched; this one may have opened only now.)
          final there = _harnessChatId == id || (wasThere && _harnessChatId == null);
          if (!there) return;
          _harnessChatId = null;
          await client.newSession();
        }).timeout(const Duration(seconds: 30));
        _ensureChain = left.then((_) {}, onError: (_) {});
        await left;
        await client.deleteChatFiles(id);
      } catch (e) {
        debugPrint('Run My AI: the harness could not clean up the deleted chat $id: $e');
      }
    }
    await deleteChatUndoFiles(mainFolder: folders.main, chatsFolder: folders.chats, chatId: id);
    try {
      removeChatFolder(folder);
    } on FileSystemException catch (e) {
      debugPrint('Run My AI: the folder of the deleted chat $id could not be removed: $e');
    }
  }

  void _setPins(List<String> pins) {
    final before = state.pinned;
    state = state.copyWith(pinned: pins);
    ref.read(chatStoreProvider).setPins(pins);
    // A pin is a place in the list: every chat whose place changed (or that came or left) is written.
    _syncHarnessMeta([
      for (final id in {...before, ...pins})
        if (before.indexOf(id) != pins.indexOf(id)) id,
    ]);
  }

  void _onReply(ReplyEvent event) {
    // The prompt has been read once the model writes (thinking, words or a tool step): the reading progress goes,
    // or the step block keeps saying "Reading 100%" over the thinking. (A tool step's next request reads again.)
    if ((event is ReplyThinking || event is ReplyText || event is ReplyToolStart) && state.promptProgress != null) {
      state = state.copyWith(promptProgress: () => null, readPercent: () => null);
    }
    // (a try again that writes is going: its line goes)
    if ((event is ReplyThinking || event is ReplyText || event is ReplyToolStart) && state.retrying != null) {
      state = state.copyWith(retrying: () => null);
    }
    switch (event) {
      case ReplyLoading(:final modelName):
        _setLoading(modelName);
      case ReplyLoaded():
        _setLoading(null);
      case ReplyDone(:final timings, :final wordMillis):
        final basis = _basis;
        _stats = ReplyStats.fromTimings(
          timings,
          wordMillis: wordMillis,
          modelName: basis?.modelName,
          profileName: basis?.profileName,
          contextLength: basis?.contextLength,
        );
        if (_basisFile case final file?) {
          unawaited(SharingWatch.current?.reply(file, basis?.contextLength, timings));
        }
      case final ReplyProgress progress:
        // (the reading behind a compaction's notes is part of the compacting)
        if (_replying != null && progress.total > 0 && (!state.compacting || state.compactReading)) {
          _setContextAt(progress.total);
          _readProgress(progress);
        }
      case ReplyCompacting(:final active, :final reading, :final compacted):
        state = state.copyWith(
            compacting: active, compactReading: reading, promptProgress: () => null, readPercent: () => null);
        // (above the reply being written; once it ends the chat's file says where it was)
        final writing = _replying;
        if (compacted && writing != null && writing.messages.length > 1) {
          final note = ChatFileNote.compacted(afterNode: writing.messages[writing.messages.length - 2].node);
          _replying = writing.copyWith(notes: [...writing.notes, note]);
          final open = state.open;
          if (open?.id == writing.id) state = state.copyWith(open: () => open!.copyWith(notes: [...open.notes, note]));
        }
      case ReplyRetry(:final attempt, :final maxAttempts, :final active):
        state = state.copyWith(retrying: () => active ? (attempt: attempt, max: maxAttempts) : null);
      case ReplySpeed(:final live, :final average, :final predicted):
        _averageSpeed = average ?? _averageSpeed;
        final chatId = _replying?.id;
        if (live != null && chatId != null) {
          state = state.copyWith(
              speed: () => ShownSpeed(
                  chatId: chatId,
                  tokensPerSecond: live,
                  done: false,
                  node: _replying?.messages.last.node,
                  predictedTokens: predicted));
        }
      case ReplyContext(:final tokens):
        _setContextAt(tokens);
      case ReplyToolDraft(:final callId, :final name, :final argsJson):
        if (name != null) {
          if (callId != null) _draftStarts.putIfAbsent(callId, DateTime.now);
          if (state.draftSince == null) {
            final since = DateTime.now();
            state = state.copyWith(draftSince: () => since);
          }
        }
        state = state.copyWith(toolDraft: () => name == null ? null : (name: name, argsJson: argsJson));
      case ReplyUserMessage(:final text):
        _onUserMessageInRun(text);
      case ReplyNextMessage(:final interrupted):
        _onNextMessageInRun(interrupted);
      case ReplyThinking(:final text):
        if (state.wordsSince != null || state.draftSince != null) {
          state = state.copyWith(wordsSince: () => null, draftSince: () => null);
        }
        _beginThinking();
        _growReply((m) => m.copyWith(thinking: m.thinking + text));
        _growThinkingStep(text);
      case ReplyText(:final text):
        if (state.wordsSince == null || state.draftSince != null) {
          final since = state.wordsSince ?? DateTime.now();
          state = state.copyWith(wordsSince: () => since, draftSince: () => null);
        }
        _closeThinkingStep();
        _growReply((m) => m.copyWith(text: m.text + text, thinkingMillis: m.thinkingMillis ?? _thinkingMillis()));
      case ReplyToolStart(:final callId, :final name, :final label, :final argsText, :final args):
        state = state.copyWith(toolDraft: () => null, draftSince: () => null, wordsSince: () => null);
        _closeThinkingStep();
        _turnSteps = [
          ..._turnSteps,
          StepData(
            callId: callId,
            name: name,
            label: label,
            argsText: argsText,
            args: args,
            // (from when the model began to write it: a file's content can take minutes)
            startedAt: _draftStarts.remove(callId) ?? DateTime.now(),
            textBefore: _replyTextLength,
          ),
        ];
        _publishTurnSteps();
      case ReplyToolUpdate(:final callId, :final resultText, :final details):
        _updateStep(callId, resultText: resultText, details: details);
      case ReplyToolEnd(:final callId, :final name, :final label, :final resultText, :final isError, :final details, :final durationMs):
        _closeThinkingStep();
        _endStep(
          callId,
          StepData(
            callId: callId,
            name: name,
            label: label,
            resultText: resultText,
            isError: isError,
            details: details,
            endedAt: DateTime.now(),
            durationMs: durationMs,
          ),
        );
    }
  }

  int get _replyTextLength => _replying == null ? 0 : _replying!.messages.last.text.length;

  void _publishTurnSteps() {
    if (!ref.mounted) return;
    state = state.copyWith(turnSteps: List.of(_turnSteps));
  }

  /// When the model began to write each step that does not run yet, by its call.
  final _draftStarts = <String, DateTime>{};

  /// The index of the still-open thinking segment, or -1.
  int get _openThinking => _turnSteps.isNotEmpty && _turnSteps.last.isThinking && _turnSteps.last.endedAt == null
      ? _turnSteps.length - 1
      : -1;

  void _growThinkingStep(String text) {
    final at = _openThinking;
    if (at >= 0) {
      _turnSteps[at] = _turnSteps[at].copyWith(resultText: _turnSteps[at].resultText + text);
    } else {
      _turnSteps = [
        ..._turnSteps,
        StepData(
          callId: '',
          name: 'thinking',
          label: 'Thinking',
          resultText: text,
          startedAt: DateTime.now(),
          textBefore: _replyTextLength,
        ),
      ];
    }
    _publishTurnSteps();
  }

  void _closeThinkingStep() {
    final at = _openThinking;
    if (at < 0) return;
    _turnSteps[at] = _turnSteps[at].copyWith(endedAt: DateTime.now());
    // Published, or the step block keeps saying "Thinking" while the answer is written.
    _publishTurnSteps();
  }

  void _updateStep(String callId, {String? resultText, Map<String, Object?>? details}) =>
      _changeStep(callId, (s) => s.copyWith(resultText: resultText, details: details));

  void _endStep(String callId, StepData ended) {
    final known = _changeStep(
      callId,
      (s) => s.copyWith(
        resultText: ended.resultText.isEmpty ? s.resultText : ended.resultText,
        isError: ended.isError,
        details: ended.details,
        endedAt: ended.endedAt,
        durationMs: ended.durationMs,
      ),
    );
    if (known) return;
    _turnSteps = [..._turnSteps, ended];
    _publishTurnSteps();
  }

  /// Changes the running reply's step [callId], in the answer it belongs to; false when there is none.
  bool _changeStep(String callId, StepData Function(StepData) change) {
    final at = _turnSteps.indexWhere((s) => s.callId == callId);
    if (at >= 0) {
      _turnSteps[at] = change(_turnSteps[at]);
      _publishTurnSteps();
      return true;
    }
    for (final MapEntry(:key, :value) in state.earlierSteps.entries) {
      if (!value.any((s) => s.callId == callId)) continue;
      state = state.copyWith(earlierSteps: {
        ...state.earlierSteps,
        key: [for (final s in value) s.callId == callId ? change(s) : s],
      });
      return true;
    }
    return false;
  }

  /// Publishes [grown] as the reply being written (and on screen, unless the user looks elsewhere).
  /// Keeps replyingPath in step with the run's messages: after a steering cut the last node is the
  /// new continuation placeholder, so an unchanged path would make replyShown false and send later
  /// steering messages to the queue instead of the harness.
  void _publishReplying(Chat grown) {
    _replying = grown;
    final path = _placesOf(grown.messages);
    if (state.openId == grown.id && !_away) {
      state = state.copyWith(open: () => grown, replyingPath: path);
    } else {
      state = state.copyWith(replyingPath: path);
    }
  }

  /// A user message arrived inside the run (steering delivered / a follow-up starting): the assistant
  /// bubble being written closes as it stands, the user's message follows, and an empty assistant
  /// placeholder opens for the continuation (its [ReplyNextMessage] marks a cut bubble interrupted).
  void _onUserMessageInRun(String text) {
    final chat = _replying;
    if (chat == null) return;
    final sent = _takeSent(_undelivered, text);
    ChatMessage shown(int node, String? conv) => ChatMessage(Role.user, sent?.text ?? text,
        node: node, conv: conv, attachments: sent?.attachments ?? const [], rows: sent?.rows ?? const []);
    // (A steering message now in the chat: no longer shown as unread.)
    if (_steerInFlight.contains(text)) {
      _steerInFlight = [..._steerInFlight]..remove(text);
      _publishPending();
    }
    if (!_multiAssistantRun) {
      _multiAssistantRun = true;
      _runSegmentStart = chat.messages.length - 1;
    }
    final msgs = [...chat.messages];
    // Close the bubble being written: its thinking time is fixed now.
    for (var i = msgs.length - 1; i >= 0; i--) {
      final m = msgs[i];
      if (m.role == Role.assistant && m.thinking.isNotEmpty && m.thinkingMillis == null) {
        msgs[i] = m.copyWith(thinkingMillis: _thinkingMillis());
        break;
      }
      if (m.role == Role.assistant) break;
    }
    if (!_awaitingNextAssistant) {
      final last = msgs.last;
      final base = last.node ?? msgs.length - 1;
      // The work so far stays with the answer above the message: the one under it begins with none.
      final now = DateTime.now();
      state = state.copyWith(
        turnSteps: const [],
        earlierSteps: _turnSteps.isEmpty ? null : {...state.earlierSteps, base: _turnSteps},
        answerStartedAt: () => now,
        wordsSince: () => null,
        draftSince: () => null,
      );
      _turnSteps = [];
      msgs.add(shown(base + 1, last.conv));
      msgs.add(ChatMessage(Role.assistant, '', node: base + 2, conv: last.conv));
    } else {
      // A second user break before the next reply starts: it goes before the empty placeholder.
      final placeholder = msgs.removeLast();
      final base = placeholder.node ?? msgs.length;
      msgs.add(shown(base, placeholder.conv));
      msgs.add(ChatMessage(Role.assistant, '', node: base + 1, conv: placeholder.conv));
    }
    _awaitingNextAssistant = true;
    _publishReplying(chat.copyWith(messages: msgs));
  }

  /// The continuation reply starts: the bubble before the user message is marked interrupted when
  /// steering cut it, and the continuation gets its own thinking clock.
  void _onNextMessageInRun(bool interrupted) {
    _awaitingNextAssistant = false;
    _thinking = null;
    _laterRound = true;
    if (!interrupted) return;
    final chat = _replying;
    if (chat == null) return;
    final msgs = [...chat.messages];
    for (var i = msgs.length - 1; i >= 0; i--) {
      final m = msgs[i];
      if (m.role != Role.assistant) continue;
      if (m.text.isEmpty && m.thinking.isEmpty) continue; // the just-opened placeholder
      msgs[i] = m.copyWith(interrupted: true);
      break;
    }
    _publishReplying(chat.copyWith(messages: msgs));
  }

  /// The run has gone on past its first assistant message (a step's result came back).
  bool _laterRound = false;

  /// The read going on: the tokens already in the engine's memory at its start, and how far the engine's current
  /// batch is through the model's layers (asked every half second while it reads).
  int _readCached = 0;
  ({int layer, int layers, int tokens})? _readPass;
  Timer? _readAsk;

  /// How far the engine has read, for "Reading 45 %".
  void _readProgress(ReplyProgress progress) {
    // (A finished batch is counted here: a layer count read before it would count that batch twice. A new
    // read, after a step's result, starts at its own 0: its percent was cleared with the last one.)
    _readPass = null;
    _readCached = progress.cached;
    state = state.copyWith(promptProgress: () => (processed: progress.processed, total: progress.total));
    _publishReadPercent();
    _askReadPass();
  }

  void _publishReadPercent() {
    final pp = state.promptProgress;
    if (pp == null) return;
    final next = readingPercent(processed: pp.processed, total: pp.total, cached: _readCached, pass: _readPass);
    final before = state.readPercent;
    // (A short read is one piece to the engine: with nothing to tell on the way, "Reading" has no number.)
    if (next == null || next <= (before ?? 0) || (before == null && next >= 100)) return;
    state = state.copyWith(readPercent: () => next);
  }

  /// While the engine reads, asks it every half second how far its batch is through the layers (a long prompt is
  /// one batch, whose own progress moves only at its end).
  void _askReadPass() {
    final backend = ref.read(backendProvider);
    if (_readAsk != null || backend is! EngineInsight) return;
    final insight = backend as EngineInsight;
    var asking = false;
    _readAsk = Timer.periodic(const Duration(milliseconds: 500), (t) async {
      if (!ref.mounted || state.promptProgress == null || (_replying == null && state.idleCompacting == null)) {
        t.cancel();
        if (identical(_readAsk, t)) _readAsk = null;
        return;
      }
      if (asking) return;
      asking = true;
      try {
        final pass = readPassOf(await insight.liveStats());
        if (!ref.mounted || state.promptProgress == null) return;
        _readPass = pass;
        _publishReadPercent();
      } finally {
        asking = false;
      }
    });
  }

  /// The model has started to think for the reply being written: its clock starts (once).
  void _beginThinking() {
    final chat = _replying;
    if (chat == null || _thinking != null) return;
    final key = (chatId: chat.id, index: chat.messages.last.node ?? chat.messages.length - 1);
    // (A later round of the reply, after a step: the block the user opened stays open.)
    ref.read(thinkingProvider.notifier).begin(key, keepOpen: _laterRound);
    _thinking = key;
  }

  /// How long the model has thought for the reply being written; null before it starts.
  int? _thinkingMillis() {
    final key = _thinking;
    return key == null ? null : ref.read(thinkingProvider.notifier).elapsedMillis(key);
  }

  void _growReply(ChatMessage Function(ChatMessage) grow) {
    final chat = _replying;
    if (chat == null) return;
    final grown = chat.copyWith(messages: [...chat.messages.sublist(0, chat.messages.length - 1), grow(chat.messages.last)]);
    _replying = grown;
    // (Not while the user looks at another version: the reply grows in the background.)
    if (state.openId == grown.id && !_away) state = state.copyWith(open: () => grown);
    _saveSoon();
  }

  /// Has the reply so far saved once [_saveEvery] has passed (if it has not been already).
  void _saveSoon() => _saveTimer ??= Timer(_saveEvery, () {
    _saveTimer = null;
    final chat = _replying;
    final last = chat?.messages.last;
    // A run with several assistant messages is saved segment by segment at [_finish] (the harness file
    // already holds each completed segment); nothing is saved mid-run for it.
    if (chat == null || last == null || _multiAssistantRun || (last.text.isEmpty && last.thinking.isEmpty)) return;
    _replySaved = true;
    // Until it ends it is saved as one that did not get to its end (the end saves it again as it is).
    _saveReply(chat, last.asStopped(thinkingMillis: _thinkingMillis()));
  });

  /// Saves [reply], the message at [at] in [chat] (by default the last), after the message before it.
  void _saveReply(Chat chat, ChatMessage reply, {int? at}) => ref
      .read(chatStoreProvider)
      .addMessage(
        chat.id,
        reply.node ?? at ?? chat.messages.length - 1,
        reply,
        parent: _parentOf(chat.messages, at ?? chat.messages.length - 1),
      );

  /// The chat's own messages among the harness's entries, in file order (node n = the n-th; Pi's system message
  /// entry is not one of them), as the chat-file reader numbers them.
  static List<({String id, String type, String? role})> _messageEntries(
          List<({String id, String type, String? role})> entries) =>
      [for (final e in entries) if (e.type == 'message' && (e.role == 'user' || e.role == 'assistant')) e];

  /// After a turn in [chatId]: writes what only the app knows (the reply's [stats] and [thinkingMillis], the
  /// quoted rows of [sentRows]) into the file through the harness, then rebuilds the index and the open
  /// chat from the file. [entryBase] is the file's message count when the turn started (null: the turn never
  /// reached the harness, nothing is written).
  Future<void> _syncFromFile(
    String chatId,
    int? entryBase, {
    ReplyStats? stats,
    int? thinkingMillis,
    List<({String text, List<QuoteRow> rows})> sentRows = const [],
  }) async {
    final client = _harness;
    if (entryBase == null) return;
    // A paused reply's last entries land when the harness has answered the abort: read the file after that.
    await _abortDone;
    if (client != null && _harnessChatId == chatId) {
      try {
        final turn = _messageEntries(await client.getEntries()).skip(entryBase).toList();
        // The harness wrote nothing for this turn (it failed before it had the message): the open chat, with the
        // user's message and the failure, is kept as it is; Try again sends the message again.
        if (turn.isEmpty) return;
        final reply = turn.where((e) => e.role == 'assistant').lastOrNull;
        // Each message of the turn that carried rows: found among the turn's user entries by the words the model
        // was sent (its rows and its text), each entry used once.
        final rowRecords = <Map<String, Object?>>[];
        if (sentRows.isNotEmpty) {
          final texts = await client.userTexts();
          final waiting = [...sentRows];
          for (final e in turn.where((e) => e.role == 'user')) {
            final at = waiting.indexWhere((w) => texts[e.id]?.contains(w.text) ?? false);
            if (at < 0) continue;
            rowRecords.add({'entryId': e.id, 'rows': [for (final r in waiting.removeAt(at).rows) r.toJson()]});
          }
        }
        if (reply != null && (stats != null || thinkingMillis != null || rowRecords.isNotEmpty)) {
          await client.addReplyRecords(
            entryId: reply.id,
            stats: stats?.toJson(),
            thinkingMillis: thinkingMillis,
            rows: rowRecords.isEmpty ? null : rowRecords,
          );
        }
      } catch (e) {
        debugPrint('Run My AI: the reply records of chat $chatId could not be written: $e');
      }
    }
    await reloadFromFile(chatId);
  }

  /// Reads [chatId]'s file again, for the screen too when the chat is open and no reply is written in it.
  Future<void> reloadFromFile(String chatId) async {
    final path = await ref.read(chatStoreProvider).refreshFromFile(chatId);
    if (!ref.mounted) return;
    _entryIds.remove(chatId);
    await _fetchEntryIds(chatId);
    // No chat file (yet): nothing truer than the open chat to rebuild it from.
    if (path == null) return;
    final info = state.byId(chatId);
    if (!ref.mounted || info == null || state.openId != chatId || state.replyingId == chatId) return;
    final enriched = await _withFileExtras(info, path);
    if (!ref.mounted || state.openId != chatId || state.replyingId == chatId) return;
    state = state.copyWith(open: () => _pathChat(info, enriched));
  }

  /// Lets go of the reply being written: its stream, its thinking time, its speed and its pending save.
  /// Hands the messages held while the turn opened to the harness, in the order they were sent.
  Future<void> _handOverHeld(HarnessChatClient client) async {
    while (_heldQuiet.isNotEmpty && _reply != null) {
      final h = _heldQuiet.first;
      try {
        if (h.followUp) {
          await client.followUp(h.sent.modelText, content: h.parts, attachments: h.sent.attachments);
        } else {
          await client.steer(h.sent.modelText, content: h.parts, attachments: h.sent.attachments);
        }
      } catch (_) {
        return; // not taken: _forgetReply puts the rest in the chat's queue
      }
      _heldQuiet = _heldQuiet.sublist(1);
    }
  }

  void _forgetReply() {
    _laterRound = false;
    _readAsk?.cancel();
    _readAsk = null;
    _readPass = null;
    // Messages the turn never took (it failed or was stopped before it opened) wait in the chat's queue instead.
    for (final h in _heldQuiet) {
      ref.read(queueProvider.notifier).add(h.chatId, h.sent.text, attachments: h.sent.attachments, rows: h.sent.rows);
    }
    _heldQuiet = [];
    _undelivered = [];
    _turnSeq++;
    // The PC may sleep again (also when the reply ends without _finish: a chat deleted while it replied).
    final keepAwakeAcquire = _keepAwakeAcquire;
    _keepAwakeAcquire = null;
    if (keepAwakeAcquire != null) {
      unawaited((() async {
        final release = await keepAwakeAcquire;
        await release();
      })());
    }
    _turnSteps = [];
    _draftStarts.clear();
    _reply = null;
    _clientEventsSub?.cancel();
    _clientEventsSub = null;
    _replying = null;
    _thinking = null;
    _averageSpeed = null;
    _stats = null;
    _basis = null;
    _replySaved = false;
    _away = false;
    _multiAssistantRun = false;
    _awaitingNextAssistant = false;
    _runSegmentStart = null;
    _saveTimer?.cancel();
    _saveTimer = null;
  }

  /// The reply is done (or stopped): it is saved, unless it is still empty. A reply with thinking but no words
  /// stays, marked stopped, so what the model thought can be read. [finished]: it ended by itself (not stopped, no
  /// error), which the bell rings for. The version on screen stays, wherever the user flipped to, unless the reply
  /// [failed]: its Retry is under the failed reply, so that is shown.
  void _finish({bool finished = false, bool failed = false, bool paused = false}) {
    final chat = _replying;
    final average = _averageSpeed;
    final started = state.replyStartedAt;
    // (a reply stopped while the model loads: the loading is not counted)
    final worked = started == null ? null : (state.loadingSince ?? DateTime.now()).difference(started).inMilliseconds.toDouble();
    final stats = worked == null ? _stats : (_stats ?? const ReplyStats()).withWorked(worked);
    final thoughtFor = _thinkingMillis();
    final away = _away && !failed;
    final saved = _replySaved;
    final stuckText = _pendingStuckText;
    _pendingStuckText = null;
    final multi = _multiAssistantRun;
    final segmentStart = _runSegmentStart;
    final entryBase = _turnEntryBase;
    _turnEntryBase = null;
    final sentRows = _turnRows;
    _turnRows = [];
    _rawSteering = const [];
    _steerInFlight = const [];
    _rawFollowUps = const [];
    _forgetReply();
    if (chat != null) {
      state = state.copyWith(
        speed: () => average == null
            ? null
            : ShownSpeed(chatId: chat.id, tokensPerSecond: average, done: true, node: chat.messages.last.node),
        turnSteps: const [],
        earlierSteps: const {},
        answerStartedAt: () => null,
      );
    }
    if (chat == null) {
      state = state.copyWith(
        replyingId: () => null,
        replyingPath: const [],
        loadingModel: () => null,
        loadingSince: () => null,
        pendingSteering: const [],
        takenSteering: 0,
        pendingFollowUps: const [],
        turnSteps: const [],
        earlierSteps: const {},
        answerStartedAt: () => null,
        promptProgress: () => null,
        toolDraft: () => null,
      readPercent: () => null,
      retrying: () => null,
        replyStartedAt: () => null,
        wordsSince: () => null,
        draftSince: () => null,
        waitingQuestion: () => null,
        compacting: false,
        compactReading: false,
      );
      return;
    }
    final last = chat.messages.last;
    // A reply stopped before its first word leaves no empty message behind, unless it thought - or it was paused
    // while the chat was read: it stays, paused, so Resume can start it (not a new version of an earlier reply: the
    // harness shows that earlier one again).
    final thought = last.text.isEmpty && last.thinking.isNotEmpty;
    final keep = last.text.isNotEmpty || thought || (paused && last.version == 0);
    final message = (thought || paused ? last.asStopped(thinkingMillis: thoughtFor) : last).copyWith(stats: stats);
    final done = chat.copyWith(messages: [
      ...chat.messages.sublist(0, chat.messages.length - 1),
      if (keep) message,
    ]);
    if (multi && segmentStart != null) {
      // This run's earlier segments (cut reply, the user's message, ...) are saved in order; the last
      // bubble follows below. In a harness-written file these saves write no entries back.
      for (var i = segmentStart; i < chat.messages.length - 1; i++) {
        final seg = chat.messages[i];
        if (seg.role == Role.assistant && seg.text.isEmpty && seg.thinking.isEmpty) continue;
        final segThought = seg.role == Role.assistant && seg.text.isEmpty && seg.thinking.isNotEmpty;
        _saveReply(chat, segThought ? seg.asStopped(thinkingMillis: seg.thinkingMillis) : seg, at: i);
      }
    }
    if (keep) {
      _saveReply(chat, message);
    } else if (saved && last.node != null) {
      // Saved empty when the user flipped while it was written: it goes again.
      ref.read(chatStoreProvider).removeMessage(chat.id, last.node!);
    }
    if (finished && stuckText == null) {
      ref.read(chimeProvider).replyDone();
      ref.read(prefsProvider.notifier).countReply();
      if ((stats?.modelName, stats?.contextLength) case (final model?, final length?)) {
        ref.read(chatLinesProvider.notifier).replied(model, length, stats!);
      }
      ref.read(notificationsProvider.notifier).done(chat.id);
    }
    state = state.copyWith(
      replyingId: () => null,
      replyingPath: const [],
      loadingModel: () => null,
      loadingSince: () => null,
      pendingSteering: const [],
      takenSteering: 0,
      pendingFollowUps: const [],
      turnSteps: const [],
      earlierSteps: const {},
      answerStartedAt: () => null,
      promptProgress: () => null,
      toolDraft: () => null,
      readPercent: () => null,
      retrying: () => null,
      replyStartedAt: () => null,
      wordsSince: () => null,
      draftSince: () => null,
      waitingQuestion: () => null,
      compacting: false,
      compactReading: false,
      open: state.openId == chat.id && !away ? () => done : null,
    );

    if (stuckText != null && _turnModel != null && _turnRun != null) {
      // The broken-reply stop: its line under the kept partial reply, queue held like a failure.
      ref.read(queueProvider.notifier).hold(chat.id, QueueHold.failed);
      state = state.copyWith(
        failure: () => _failures[chat.id] = ReplyFailure(
          chatId: chat.id,
          message: stuckText,
          log: const [],
          model: _turnModel!,
          thinking: _turnThinking,
          effort: _turnEffort,
          run: _turnRun!,
        ),
      );
    }
    if (!keep) _forgetDropped(chat);
    // Archived while its reply was written: the reply's state goes too.
    if (state.byId(chat.id)?.archived ?? false) _eraseState(chat.id);
    // The file is the chat: the turn's records go into it, then the index and the open chat are rebuilt from
    // it (a tool turn's assistant messages, their steps, the stopped mark, node numbers equal to the file's).
    // What needs entry ids runs after that.
    _fileSync[chat.id] = _syncFromFile(
      chat.id,
      entryBase,
      stats: keep ? stats : null,
      thinkingMillis: keep ? message.thinkingMillis : null,
      sentRows: sentRows,
    ).then((_) async {
      await _applyPendingCwd(chat.id);
    });
    _drainOtherQueues(first: finished ? chat.id : null);
  }

  /// The reply that was the last message of [chat] was dropped, empty. If it was a new version of a reply, the
  /// version shown before comes back, and the branch made for it goes (nothing is saved under it).
  void _forgetDropped(Chat chat) {
    final dropped = chat.messages.last;
    if (dropped.versions < 2) return;
    unawaited(ref.read(chatStoreProvider).path(chat.id).then((path) async {
      final info = state.byId(chat.id);
      final enriched = info == null ? path : await _withFileExtras(info, path);
      if (ref.mounted && state.replyingId == null) _showPath(chat.id, enriched);
    }));
    final branch = dropped.conv;
    if (branch == null || chat.messages.length < 2 || chat.messages[chat.messages.length - 2].conv == branch) return;
    _branches[chat.id]?.remove(branch);
    final backend = ref.read(backendProvider);
    if (backend is EngineControl) unawaited((backend as EngineControl).eraseChatState(branch));
  }

  static String _titleFrom(String text) {
    final line = text.split('\n').first.trim();
    return line.length <= 40 ? line : '${line.substring(0, 40).trimRight()}…';
  }
}

final chatsProvider = NotifierProvider<ChatsNotifier, ChatsState>(ChatsNotifier.new);

/// The harness chat client replies go through: made from the harness manager main() started (null without one).
/// Tests that drive replies override it with their fake.
final harnessChatClientProvider = Provider<HarnessChatClient?>((ref) {
  final manager = ref.read(harnessManagerProvider);
  return manager == null ? null : HarnessChatClient(manager);
});

/// The last segment of [path] (a folder's name), over either separator.
String folderNameOf(String path) {
  var p = path;
  while (p.length > 1 && (p.endsWith('/') || p.endsWith('\\'))) {
    p = p.substring(0, p.length - 1);
  }
  final at = max(p.lastIndexOf('/'), p.lastIndexOf('\\'));
  return at < 0 ? p : p.substring(at + 1);
}

/// How much of a spilled output file the step block loads when expanded: spill
/// files are unbounded (an endless-output command), so the read is capped at the head —
/// 1 MiB bounds the UI memory to a few MB while the lazy list carries the lines.
const spilledOutputCapBytes = 1 << 20;

/// The line standing where the middle of an over-cap spill was omitted.
const spilledOmittedMarker = '…';

/// The wording of a quote's source line, in one place: where the passage came from, and, when the
/// same text stands more than once in that reply, the words right before and after the quoted one.
const quoteFromReplyTo = 'from your reply to';
const quoteFromEarlierReply = 'from your earlier reply';
const quoteAfterWords = 'right after';
const quoteBeforeWords = 'right before';

/// Where a [selected] passage of [reply] is from, in words for the model: the reply named by the first words of the
/// message [asked] it answered and, when the passage appears more than once in the reply, the words around the
/// occurrence the user selected ([from] is the offset in [reply] where the selection starts), widened until that
/// occurrence is the only one with those words.
String quoteSource(String selected, String reply, String? asked, {int? from, int? to}) {
  final passage = selected.trim();
  // The selection's own place in the reply's text, when known: its source text is what repeats or not (drawn words
  // differ from the source where the passage has formatting, such as bold).
  final exact = from != null && to != null && from >= 0 && from < to && to <= reply.length;
  final needle = exact ? reply.substring(from, to) : passage;
  final words = (asked ?? '').trim().split(RegExp(r'\s+')).where((w) => w.isNotEmpty).toList();
  final source = words.isEmpty
      ? quoteFromEarlierReply
      : '$quoteFromReplyTo "${words.take(6).join(' ')}${words.length > 6 ? '...' : ''}"';
  final at = <int>[];
  for (var i = reply.indexOf(needle); needle.isNotEmpty && i >= 0; i = reply.indexOf(needle, i + 1)) {
    at.add(i);
  }
  var line = source;
  if (at.length > 1 && exact) {
    final mine = from;
    List<String> side(String text, bool before, int n) {
      final w = text.trim().split(RegExp(r'\s+')).where((x) => x.isNotEmpty).toList();
      return before ? w.sublist(w.length > n ? w.length - n : 0) : w.take(n).toList();
    }

    String around(int i, int n) {
      final b = side(reply.substring(0, i), true, n).join(' ');
      final a = side(reply.substring(i + needle.length), false, n).join(' ');
      return '$b|$a';
    }

    var n = 3;
    while (n < 12 && at.where((i) => i != mine).any((i) => around(i, n) == around(mine, n))) {
      n++;
    }
    final b = side(reply.substring(0, mine), true, n).join(' ');
    final a = side(reply.substring(mine + needle.length), false, n).join(' ');
    line = '$source; ${[if (b.isNotEmpty) '$quoteAfterWords "$b"', if (a.isNotEmpty) '$quoteBeforeWords "$a"'].join(' and ')}';
  }
  return line;
}

/// The `@` tokens in [text] (an `@` at the start or after whitespace, to the next whitespace;
/// a quoted `@"…"` token may itself contain spaces), as typed paths without the quotes, in order.
List<String> atTokenPaths(String text) => [
      for (final m in RegExp(r'(?:^|\s)@("(?:\\.|[^"\\])*"|\S+)').allMatches(text))
        (m.group(1)!.startsWith('"') && m.group(1)!.endsWith('"') && m.group(1)!.length >= 2)
            ? _unescapeQuoted(m.group(1)!.substring(1, m.group(1)!.length - 1))
            : m.group(1)!,
    ];

/// Reverses the quoting `@` inserts apply: a backslash quotes the next
/// character — the same grammar as the box's token parsing.
String _unescapeQuoted(String content) {
  final out = StringBuffer();
  for (var i = 0; i < content.length; i++) {
    // Only \" and \\ are escapes; other backslashes stay literal (hand-typed Windows
    // paths keep their separators, same grammar as the box).
    if (content[i] == '\\' && i + 1 < content.length && (content[i + 1] == '"' || content[i + 1] == '\\')) {
      out.write(content[++i]);
    } else {
      out.write(content[i]);
    }
  }
  return out.toString();
}

/// [raw] (an `@` token as typed) as a canonical absolute path: trailing sentence punctuation
/// dropped, `~/` expanded, relative paths resolved against [cwd], `.`/`..` folded, and symbolic
/// links resolved when the path is there.
String canonicalReadPath(String raw, String cwd) {
  var p = raw.trim();
  while (p.isNotEmpty && '.,;:!?'.contains(p[p.length - 1])) {
    p = p.substring(0, p.length - 1);
  }
  if (p.endsWith(')') && !p.contains('(')) p = p.substring(0, p.length - 1);
  if (p == '~' || p.startsWith('~/') || p.startsWith('~\\')) {
    final home = Platform.environment['HOME'] ?? Platform.environment['USERPROFILE'] ?? '';
    if (home.isNotEmpty) p = '$home${p.substring(1)}';
  }
  if (!_isAbsolutePath(p)) p = '$cwd${Platform.pathSeparator}$p';
  p = _normalizeAbsolutePath(p);
  try {
    if (FileSystemEntity.typeSync(p) != FileSystemEntityType.notFound) {
      return File(p).resolveSymbolicLinksSync();
    }
  } catch (_) {
    // Fall through to the lexical form.
  }
  return p;
}

/// Folds `.` and `..` segments of an absolute path (either separator kept as written).
String _normalizeAbsolutePath(String path) {
  final sep = path.contains('\\') && !path.contains('/') ? '\\' : '/';
  var rest = path.replaceAll('\\', '/');
  var drive = '';
  if (rest.length > 2 && rest[1] == ':') {
    drive = rest.substring(0, 2);
    rest = rest.substring(2);
  }
  final rooted = drive.isNotEmpty || rest.startsWith('/');
  final parts = <String>[];
  for (final seg in rest.split('/')) {
    if (seg.isEmpty || seg == '.') continue;
    if (seg == '..') {
      if (parts.isNotEmpty) parts.removeLast();
    } else {
      parts.add(seg);
    }
  }
  final joined = parts.join(sep);
  if (drive.isNotEmpty) return '$drive$sep$joined';
  return rooted ? '$sep$joined' : joined;
}

/// Whether [path] is absolute (POSIX or Windows form); the harness refuses relative folders.
bool _isAbsolutePath(String path) =>
    path.startsWith('/') ||
    path.startsWith('\\') ||
    (path.length > 2 && path[1] == ':' && (path[2] == '/' || path[2] == '\\'));

/// Sorts [chats] the way the list shows them: by the day each was last used, the newest day first; within a day
/// by [ChatInfo.order] (where the user dragged it, else when it was last used), the highest first.
List<ChatInfo> sortChats(List<ChatInfo> chats) {
  DateTime day(DateTime t) => DateTime(t.year, t.month, t.day);
  return chats
    ..sort((a, b) {
      final byDay = day(b.updatedAt).compareTo(day(a.updatedAt));
      if (byDay != 0) return byDay;
      final byOrder = b.order.compareTo(a.order);
      return byOrder != 0 ? byOrder : b.id.compareTo(a.id);
    });
}

/// The nodes of the messages in [messages] (a chat's shown branch). Every numbered version (of a message or of a
/// reply) is a message of its own, so a version shown or not is its node on this branch or not.
Set<int> shownNodes(Iterable<ChatMessage> messages) => {
  for (final m in messages)
    if (m.node != null) m.node!,
};

/// The node of the last message of [messages] (a chat's shown branch, its last version of anything); null when none.
/// What the message box holds and what waits to be sent belong to it: to the numbered version shown.
int? lastShownNode(List<ChatMessage> messages) => messages.lastWhere((m) => m.node != null,
    orElse: () => const ChatMessage(Role.user, '')).node;

/// Whether the reply being written is on the open chat's shown branch (the user may have switched to another
/// version meanwhile).
/// The reading percent of the part of the prompt not already in the engine's memory: the tokens done before the
/// current batch plus the share of it the engine's layers are through ([pass], when it is mid-batch), over the new
/// tokens; one decimal, 0 to 100. Null when there is nothing new to read.
double? readingPercent({required int processed, required int total, required int cached, ({int layer, int layers, int tokens})? pass}) {
  final fresh = total - cached;
  if (fresh <= 0) return null;
  var done = (processed - cached).toDouble();
  // (A pass at its last layer is a batch already done or about to be counted: it adds nothing.)
  if (pass != null && pass.layers > 0 && pass.layer < pass.layers && processed < total) {
    done += pass.tokens * pass.layer / pass.layers;
  }
  final percent = (done * 100 / fresh).clamp(0.0, 100.0);
  return (percent * 10).floorToDouble() / 10;
}

/// The engine's batch progress through the layers (`prompt_pass` of its live counters) while it is active.
({int layer, int layers, int tokens})? readPassOf(Map<String, Object?>? stats) {
  final p = stats?['prompt_pass'];
  if (p is! Map || p['active'] != true) return null;
  final (layer, layers, tokens) = (p['layer'], p['layers'], p['tokens']);
  if (layer is! num || layers is! num || tokens is! num || layers <= 0) return null;
  return (layer: layer.toInt().clamp(0, layers.toInt()), layers: layers.toInt(), tokens: tokens.toInt());
}

/// Whether the assistant message at [index] is an earlier round of a reply: the next message shown (note lines
/// skipped) is another assistant message, with no message from the user in between.
bool midReply(List<ChatMessage> messages, int index) {
  if (messages[index].role != Role.assistant) return false;
  var next = index + 1;
  while (next < messages.length && messages[next].note) {
    next++;
  }
  return next < messages.length && messages[next].role == Role.assistant && !messages[next].wake;
}

/// The number of the first message of the reply that ends at [index]: the reply's block is kept under it while the
/// reply is written (one message then) and after (one message per round), so opening it holds across the change.
int? replyFirstNode(List<ChatMessage> messages, int index) {
  var first = index;
  for (var j = index - 1; j >= 0; j--) {
    if (messages[j].note) continue;
    if (!midReply(messages, j)) break;
    first = j;
  }
  return messages[first].node;
}

/// How many blocks the reply holding message [index] has before that message's own (the messages of the reply
/// before it that have steps of their own).
int blockOrdinalOf(List<ChatMessage> messages, int index, Map<int, List<StepData>> turnSteps) {
  var count = 0;
  for (var j = index - 1; j >= 0; j--) {
    if (messages[j].note) continue;
    if (!midReply(messages, j)) break;
    if (turnSteps[messages[j].node]?.isNotEmpty ?? false) count++;
  }
  return count;
}

/// The key of message [index]'s block (its open or closed state): the reply's first block keeps the reply's first
/// message's number (as while the reply was written as one message); each later block a number of its own, the
/// same while written and read back.
int? blockKeyOf(List<ChatMessage> messages, int index, Map<int, List<StepData>> turnSteps) =>
    blockKey(replyFirstNode(messages, index), blockOrdinalOf(messages, index, turnSteps));

int? blockKey(int? firstNode, int ordinal) =>
    firstNode == null ? null : (ordinal == 0 ? firstNode : -(firstNode * 1000 + ordinal));

bool replyShown(ChatsState s) =>
    s.replyingPath.isNotEmpty && s.open?.id == s.replyingId && s.open?.messages.lastOrNull?.node == s.replyingPath.last.node;

/// Creates an empty AGENTS.md in [folder] (a project folder, or a Default chat's own) unless a notes file (AGENTS.md
/// or CLAUDE.md, any casing) is already there. Silent when it cannot.
void createProjectNotesFile(String folder) {
  try {
    final dir = Directory(folder);
    final hasNotes = dir.listSync(followLinks: false).whereType<File>().any((f) {
      final name = folderNameOf(f.path).toLowerCase();
      return name == 'agents.md' || name == 'claude.md';
    });
    if (!hasNotes) File('${dir.path}${Platform.pathSeparator}AGENTS.md').createSync();
  } catch (_) {
    // Best effort: the folder still works without it.
  }
}

/// Removes the folders new chats left without ever being sent (their terminal was opened before a first message):
/// a folder under `Chat/` or `Projects/Default/` named like a chat id from before [before] (an id is the time it was
/// made, in microseconds: a chat of this run is never touched) that no chat has and that holds no chat file, only an
/// empty `files/` (or one with just an empty AGENTS.md) and the terminal's own `jobs/`. Anything the user put there
/// keeps the folder.
void removeUnsentChatFolders(String chatsDir, Set<String> knownIds, {required int before}) {
  final sep = Platform.pathSeparator;
  bool emptyFiles(Directory files) {
    if (!files.existsSync()) return true;
    final items = files.listSync(followLinks: false);
    return items.every((e) => e is File && folderNameOf(e.path) == 'AGENTS.md' && e.lengthSync() == 0);
  }

  for (final section in ['Chat', 'Projects${sep}Default']) {
    final dir = Directory('$chatsDir$sep$section');
    if (!dir.existsSync()) continue;
    for (final folder in dir.listSync(followLinks: false).whereType<Directory>()) {
      final id = folderNameOf(folder.path);
      final made = RegExp(r'^\d{10,}$').hasMatch(id) ? int.tryParse(id) : null;
      if (made == null || made >= before || knownIds.contains(id)) continue;
      final items = folder.listSync(followLinks: false);
      final onlyOurs = items.every((e) {
        final name = folderNameOf(e.path);
        return (e is Directory && name == 'files' && emptyFiles(e)) || (e is Directory && name == 'jobs');
      });
      if (onlyOurs) {
        try {
          folder.deleteSync(recursive: true);
        } catch (_) {}
      }
    }
  }
}
