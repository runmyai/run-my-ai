import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../attachments/file_extractor.dart';
import '../backend/backend.dart';
import '../backend/engine_backend.dart';
import '../data/attachments.dart';
import '../data/chat_store.dart';
import '../data/models.dart';
import '../data/reply_stats.dart';
import '../engine/engine_process.dart';
import '../harness/harness_chat_client.dart';
import '../system/install_id.dart';
import '../system/chime.dart';
import '../system/keep_awake.dart';
import 'benchmark.dart';
import 'chat_lines.dart';
import 'prefs.dart';
import 'profiles.dart';
import 'library.dart';
import 'notifications.dart';
import 'providers.dart';
import 'queue.dart';
import 'safety.dart';
import 'section.dart';
import 'serve.dart';
import 'thinking.dart';

/// The speed shown under a chat's last reply: while it is written, or its average once [done].
class ShownSpeed {
  const ShownSpeed({required this.chatId, required this.tokensPerSecond, required this.done, this.node});

  final String chatId;
  final double tokensPerSecond;
  final bool done;

  /// The reply it belongs to ([ChatMessage.node]), so it shows under that reply and no other version; null: the
  /// chat's last reply.
  final int? node;
}

/// Where a message of a reply's path sits among the versions of its place: its number ([ChatMessage.node]) and which
/// version it is ([ChatMessage.version]).
typedef ReplyPlace = ({int node, int version});

/// What the arrows of message [index] of [shown] say about the reply being written, whose path is [path]: null when
/// the reply is not under a version of this message; "writing" when the message is the reply itself; "2 writing" when
/// the reply (or what leads to it) is the other version of this place that has that number, the one to flip to.
String? writingLabel(List<ChatMessage> shown, List<ReplyPlace> path, int index) {
  if (index >= path.length || index >= shown.length) return null;
  if (index > 0 && shown[index - 1].node != path[index - 1].node) return null;
  if (shown[index].node != path[index].node) return '${path[index].version + 1} writing';
  return index == path.length - 1 ? 'writing' : null;
}

/// A sent message being edited in the message box: the new version is written in its own branch, whose
/// conversation id is made when the editing starts (the engine may be reading the chat up to the message already).
class Editing {
  const Editing({required this.chatId, required this.node, required this.branch});

  final String chatId;

  /// The message being edited ([ChatMessage.node]).
  final int node;

  /// The conversation id of the new version's branch.
  final String branch;
}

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
  });

  final String chatId;
  final String message;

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
    this.failure,
    this.speed,
    this.editing,
    this.pendingSteering = const [],
    this.pendingFollowUps = const [],
    this.runningBash,
    this.turnSteps = const [],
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

  /// The last reply the engine could not write.
  final ReplyFailure? failure;

  /// The speed of the reply being written, or of the last one written.
  final ShownSpeed? speed;

  /// The message being edited in the message box.
  final Editing? editing;

  /// Steering texts sent during the reply being written and not yet read by
  /// the model (shown above the message box until delivered).
  final List<String> pendingSteering;

  /// Follow-up texts queued during the reply being written and not yet read.
  final List<String> pendingFollowUps;

  /// The user's own `!` command running right now (its chat and text); null when none is.
  final ({String chatId, String command})? runningBash;

  /// The reply being written's accumulated steps (thinking segments and tool calls, in order);
  /// empty when no reply is being written (finished turns read theirs from the chat file).
  final List<StepData> turnSteps;

  ChatInfo? byId(String? id) => id == null ? null : chats.where((c) => c.id == id).firstOrNull;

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
    ReplyFailure? Function()? failure,
    ShownSpeed? Function()? speed,
    Editing? Function()? editing,
    List<String>? pendingSteering,
    List<String>? pendingFollowUps,
    ({String chatId, String command})? Function()? runningBash,
    List<StepData>? turnSteps,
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
        failure: failure != null ? failure() : this.failure,
        speed: speed != null ? speed() : this.speed,
        editing: editing != null ? editing() : this.editing,
        pendingSteering: pendingSteering ?? this.pendingSteering,
        pendingFollowUps: pendingFollowUps ?? this.pendingFollowUps,
        runningBash: runningBash != null ? runningBash() : this.runningBash,
        turnSteps: turnSteps ?? this.turnSteps,
      );
}

/// What going back does with the files: put them back too, or keep the files as they are. (The page's
/// ask returning null means dismissed: nothing is sent and the edit stays.)
enum GoBackChoice { putBack, keepFiles }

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

  /// The text of the message being edited, kept for the message box to show again if it is rebuilt.
  String? editText;

  /// A version flip is on its way from the database.
  var _flipping = false;

  /// The harness client replies go through, made from the harness manager on first use (tests give their own).
  HarnessChatClient? _client;

  HarnessChatClient? get _harness => _client ??= ref.read(harnessChatClientProvider);

  /// The chat the harness session is open on (its chat.jsonl), once one has been opened there.
  String? _harnessChatId;

  /// Whether the harness has git for undo (as `set_engine` answered at the last bind): false hides
  /// every undo affordance (no going-back ask, flips switch the chat only).
  bool _undoAvailable = false;

  /// Each chat's message entry ids by node number, as the harness file holds them (refreshed on demand).
  final _entryIds = <String, List<String>>{};

  /// A flip made while another chat (or a reply) held the harness: the node to show there, applied when the
  /// harness is next opened on that chat (or the reply ends).
  final _pendingFlip = <String, int>{};

  /// The reply being written's steps so far (thinking segments and tool calls, in order);
  /// published into [ChatsState.turnSteps] as they change, cleared at the reply's end.
  var _turnSteps = <StepData>[];

  /// A main-folder change made while a reply held the harness: the new cwd, applied (the session
  /// reopened there) when the reply ends, like a pending flip.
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

  /// A branch whose conversation id the harness has not been told yet, with the node of its first message.
  ({String chatId, String branch, String forkFrom, int node})? _pendingRegistration;
  final _registeredBranches = <String>{};

  /// The reply that just failed (its node/version/conversation), kept for Try again even when _finish dropped
  /// the empty reply from the screen: the harness file still holds it as an older version.
  ({String chatId, int node, int versions, String? conv})? _failedReply;

  /// The harness events subscription of the reply being written (queue updates and stuck stops).
  StreamSubscription<Map<String, Object?>>? _clientEventsSub;

  /// Steering/follow-up texts the harness still holds, as last reported by queue_update.
  List<String> _rawSteering = const [];
  List<String> _rawFollowUps = const [];

  /// Texts dismissed from the above-the-box list with their ✕ (local only).
  final _dismissedPending = <String>{};

  /// The reply being written has more than one assistant message (a steering cut or a follow-up inside
  /// the same run): its live bubbles are closed/opened at the run's breaks, saved segment by segment at
  /// [_finish], and the open chat is then re-read from the file so it equals it exactly.
  var _multiAssistantRun = false;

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
      _client?.dispose();
    });
    // An engine (re)start re-binds the harness to it (a new address, the same conversation).
    final backend = ref.read(backendProvider);
    if (backend is EngineControl) {
      void onEngineState() {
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
    cancelEdit();
    _openIn[state.kind] = state.openId;
    final id = _openIn[kind];
    state = state.copyWith(kind: kind, openId: () => null, open: () => null);
    if (state.byId(id) != null) open(id!);
  }

  void newChat() {
    cancelEdit();
    state = state.copyWith(openId: () => null, open: () => null);
  }

  /// Opens the chat; its messages come from the database (at once for the chat being replied to).
  Future<void> open(String id) async {
    if (state.openId == id && state.open != null) return;
    ref.read(notificationsProvider.notifier).clearFor(id);
    cancelEdit();
    final replying = _replying;
    // (The version the user flipped to meanwhile comes from the database, as for any chat.)
    if (replying != null && replying.id == id && !_away) {
      state = state.copyWith(openId: () => id, open: () => replying);
      return;
    }
    state = state.copyWith(openId: () => id, open: () => null);
    final path = await ref.read(chatStoreProvider).path(id);
    final info = state.byId(id);
    // Another chat may have been opened (or this one deleted) meanwhile.
    if (!ref.mounted || state.openId != id || state.open != null || info == null) return;
    state = state.copyWith(open: () => _pathChat(info, path));
  }

  /// Opens the chat on the version that holds message [node] (a search result in another version of the chat shows
  /// that version, and the chat opens on it from now on). Returns where the message is among the messages shown;
  /// null if it is not shown (the chat's reply being written stays as it is).
  Future<int?> openAt(String id, int node) async {
    int? indexIn(Chat? chat) {
      final at = chat?.messages.indexWhere((m) => m.node == node) ?? -1;
      return at < 0 ? null : at;
    }

    if (state.openId == id && state.open != null) {
      final at = indexIn(state.open);
      if (at != null || _replying?.id == id) return at;
    }
    final replying = _replying;
    if (replying != null && replying.id == id) {
      await open(id);
      return indexIn(state.open);
    }
    cancelEdit();
    if (state.openId != id) state = state.copyWith(openId: () => id, open: () => null);
    final path = await ref.read(chatStoreProvider).pathTo(id, node);
    final info = state.byId(id);
    if (!ref.mounted || state.openId != id || info == null || path == null || _replying?.id == id) return null;
    final chat = Chat.of(info, path.messages, nextNode: path.nextNode, bashRuns: path.bashRuns, turnSteps: path.turnSteps);
    state = state.copyWith(open: () => chat);
    _pendingFlip[id] = node;
    unawaited(_applyPendingFlip(id));
    return indexIn(chat);
  }

  /// Shows the version of the open chat's message at [index] that is [step] places after it (before it, for a
  /// negative step), and the messages after that version. Also while a reply is being written in the chat: that
  /// only changes what is shown, the reply goes on in its own version.
  Future<void> flip(int index, int step) async {
    final chat = state.open;
    if (chat == null || _flipping || index < 0 || index >= chat.messages.length) return;
    final node = chat.messages[index].node;
    if (node == null || chat.messages[index].versions < 2) return;
    cancelEdit();
    _saveWritten(chat.id);
    _flipping = true;
    final ChatPath? path;
    try {
      path = await ref.read(chatStoreProvider).flip(chat.id, node, step);
    } finally {
      _flipping = false;
    }
    if (ref.mounted && path != null) {
      _showPath(chat.id, path);
      // The choice is the file's too: told to the harness now, or when it is next opened on this chat (or the
      // reply being written ends, whose version the flip does not touch).
      final shownNode = index >= 0 && index < path.messages.length ? path.messages[index].node : null;
      if (shownNode != null) {
        _pendingFlip[chat.id] = shownNode;
        await _applyPendingFlip(chat.id);
      }
    }
  }

  /// Puts [path] on screen as the open chat's messages, if that chat is still open.
  void _showPath(String id, ChatPath path) {
    final info = state.byId(id);
    if (info == null || state.openId != id) return;
    state = state.copyWith(open: () => _pathChat(info, path));
  }

  /// The chat with the messages of [path]. If the reply being written is among them it is the copy kept here (the
  /// database is a moment behind); if it is not, the user is looking at another version ([_away]).
  Chat _pathChat(ChatInfo info, ChatPath path) {
    final chat = Chat.of(info, path.messages, nextNode: path.nextNode, bashRuns: path.bashRuns, turnSteps: path.turnSteps);
    final writing = _replying;
    if (writing == null || writing.id != info.id) return chat;
    final reply = writing.messages.last;
    final at = chat.messages.indexWhere((m) => m.node == reply.node);
    _away = at < 0;
    if (at < 0) return chat;
    return chat.copyWith(
        messages: [...chat.messages.sublist(0, at), reply], nextNode: max(chat.nextNode, writing.nextNode));
  }

  /// Has the reply being written of chat [id] saved if it is not yet, so the database knows it as one of the
  /// versions of its place. It is saved as one that did not get to its end, like every save until it ends.
  void _saveWritten(String id) {
    final chat = _replying;
    if (chat == null || chat.id != id || _replySaved) return;
    _replySaved = true;
    _saveReply(chat, chat.messages.last.asStopped(thinkingMillis: _thinkingMillis()));
  }

  /// Whether a benchmark is running or a model is loading or hosted for other programs: either owns the engine, so no
  /// reply may start or swap it.
  bool get _benchmarking => ref.read(benchmarkProvider).running || ref.read(serveProvider).busy;

  /// Sends [text] (and optional [attachments]) in the open chat (a new chat if none is open). Switching chats does not
  /// stop the reply. While a reply is being written in the open chat this refuses (the page's Ctrl+Enter queues
  /// there); while one is being written in *another* chat the message waits in this chat's queue and goes by
  /// itself when that reply ends or is stopped. A legacy chat (its conversion failed) takes no sends. Attached
  /// images are saved to the disk first; true once the message is taken (false: it was not, and nothing changed).
  Future<bool> send(String text, ModelFile model, {List<ChatAttachment> attachments = const []}) async {
    text = text.trim();
    if (text.isEmpty && attachments.isEmpty) return false;
    if (_benchmarking) return false;
    final openId = state.openId;
    // (An opened chat whose messages have not arrived yet (a moment) cannot take a message.)
    if (openId != null && state.open == null) return false;
    if (openId != null && _isLegacy(openId)) return false;
    final replyingHere = state.replyingId != null && state.replyingId == openId;
    if (replyingHere) return false;
    final now = DateTime.now();
    final newId = openId ?? '${now.microsecondsSinceEpoch}';
    if (attachments.any((a) => a.imageParts.any((p) => p.data != null))) {
      final dir = attachmentsDirIn(ref.read(foldersProvider).chats);
      attachments = await saveAttachmentImages(attachments, dir, newId);
      // (Another chat opened, or this chat's reply started, while the images were saved: the message stays.)
      if (!ref.mounted || state.openId != openId) return false;
      if (state.replyingId != null && state.replyingId == newId) return false;
    }
    if (state.replyingId != null) {
      // Another chat is replying (the harness stays there): this message waits in its own chat's queue.
      if (openId == null) {
        final info = ChatInfo(
          id: newId,
          title: _titleFrom(text.isNotEmpty ? text : attachments.first.name),
          createdAt: now,
          updatedAt: now,
          kind: state.kind,
        );
        ref.read(chatStoreProvider).createChat(info);
        state = state.copyWith(
          chats: sortChats([...state.chats, info]),
          openId: () => newId,
          open: () => Chat.of(info, const [], nextNode: 0),
        );
      }
      ref.read(queueProvider.notifier).add(newId, text, attachments: attachments);
      return true;
    }
    final base = state.open ??
        Chat(
          id: newId,
          title: _titleFrom(text.isNotEmpty ? text : attachments.first.name),
          createdAt: now,
          updatedAt: now,
          messages: const [],
          kind: state.kind,
        );
    _post(base, text, model, attachments: attachments, isNew: state.open == null, now: now);
    return true;
  }

  /// Whether chat [id] is still in its old file because its conversion failed (shown read-only).
  bool _isLegacy(String id) => ref.read(chatStoreProvider).legacyChats.contains(id);

  /// Sends [text] (and its already-saved [attachments]) into the reply being written in the open chat,
  /// to be read mid-reply. False when this chat is not the one replying (then the page queues instead).
  Future<bool> steer(String text, {List<ChatAttachment> attachments = const []}) =>
      _quiet(text, attachments, followUp: false);

  /// Sends [text] to run after the reply being written in the open chat ends (Ctrl+Enter).
  Future<bool> followUp(String text, {List<ChatAttachment> attachments = const []}) =>
      _quiet(text, attachments, followUp: true);

  /// Runs [command] as the open chat's `!` command: the user's own command in the chat's folder,
  /// waited to its end (Stop via [stopUserCommand]); the next message is not blocked by it, and
  /// its output reaches the model with that message through the harness's context. Refused —
  /// like a send — in a legacy chat, while any reply is being written, and without a harness.
  /// True once the command was handed to the harness (its run is then in the chat file).
  Future<bool> runUserCommand(String command) async {
    final openId = state.openId;
    if (openId == null || command.trim().isEmpty || _benchmarking) return false;
    if (_isLegacy(openId) || state.replyingId != null || state.runningBash != null) return false;
    final client = _harness;
    if (client == null) return false;
    state = state.copyWith(runningBash: () => (chatId: openId, command: command));
    try {
      await client.bash(command);
    } catch (e) {
      debugPrint('Run My AI: the command could not run in the harness: $e');
    } finally {
      if (state.runningBash?.command == command) state = state.copyWith(runningBash: () => null);
    }
    // The run is in the chat file now: refresh the open chat's plain rows from it.
    final path = await ref.read(chatStoreProvider).path(openId);
    if (ref.mounted && state.openId == openId && state.open != null) {
      state = state.copyWith(open: () => state.open!.copyWith(bashRuns: path.bashRuns));
    }
    return true;
  }

  /// Stops the `!` command running in the open chat, if any.
  void stopUserCommand() {
    if (state.runningBash == null || state.runningBash!.chatId != state.openId) return;
    unawaited(_harness?.abortBash().catchError((Object _) {}));
  }

  Future<bool> _quiet(String text, List<ChatAttachment> attachments, {required bool followUp}) async {
    text = text.trim();
    if (text.isEmpty && attachments.isEmpty) return false;
    if (state.replyingId == null || state.replyingId != state.openId) return false;
    final client = _harness;
    if (client == null) return false;
    final parts = attachments.isEmpty
        ? null
        : _promptParts(ChatMessage(Role.user, text, attachments: attachments));
    try {
      if (followUp) {
        await client.followUp(text, content: parts);
      } else {
        await client.steer(text, content: parts);
      }
    } catch (_) {
      return false;
    }
    if (!ref.mounted) return false;
    if (followUp) {
      _rawFollowUps = [..._rawFollowUps, text];
    } else {
      _rawSteering = [..._rawSteering, text];
    }
    _publishPending();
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

  /// The chat's own `files/` folder as the converter lays it out: its own in Chat, the shared
  /// Projects/Default/files for Code.
  String _filesDirOf(ChatInfo info) {
    final chats = ref.read(foldersProvider).chats;
    String join(String a, String b) => '$a${Platform.pathSeparator}$b';
    return info.kind == ChatKind.chat
        ? join(join(join(chats, 'Chat'), info.id), 'files')
        : join(join(join(chats, 'Projects'), 'Default'), 'files');
  }

  /// Where the chat's session works (and its relative `@` paths resolve): its main folder when
  /// it has one (Projects only), else its `files/`.
  String _cwdOf(ChatInfo info) =>
      info.kind == ChatKind.code && info.mainFolder != null ? info.mainFolder! : _filesDirOf(info);

  /// Adds [text] to [base] and has it answered. The chat need not be the one on screen (a waiting message's turn can
  /// come while another chat is open). [branch]: the message is a new version of one in [base]'s place, written in
  /// that conversation, which starts as a copy of [forkFrom]'s (null: it goes on in [base]'s own conversation).
  void _post(Chat base, String text, ModelFile model,
      {List<ChatAttachment> attachments = const [],
      required bool isNew,
      DateTime? now,
      String? branch,
      String? forkFrom,
      int versions = 0,
      Future<String?>? atEntryId}) {
    now ??= DateTime.now();
    final conv = branch ?? base.conversationId;
    final stored = conv == base.id ? null : conv;
    final user = ChatMessage(Role.user, text,
        node: base.nextNode, version: versions, versions: versions + 1, conv: stored, attachments: attachments);
    final reply = ChatMessage(Role.assistant, '', node: base.nextNode + 1, conv: stored);
    final chat = base.copyWith(updatedAt: now, messages: [...base.messages, user, reply], nextNode: base.nextNode + 2);
    // (A new version of the chat's first message shares nothing with the old one: no state to copy.)
    _begin(chat, model,
        isNew: isNew, now: now, sent: user, forkFrom: forkFrom, copyState: base.messages.isNotEmpty, atEntryId: atEntryId);
  }

  /// Has the reply written, which is the last message of [chat] (empty), to the message before it. [sent]: that
  /// message is new and is saved first. [forkFrom]: the reply's conversation is a new branch, a copy of [forkFrom]'s
  /// ([copyState] false: the branch shares nothing with it, so nothing is copied). [atEntryId]: [sent] is a new
  /// version under that user message's place. [regenerateEntryId]/[retryEntryId]: the turn writes a reply the
  /// harness writes again (no new user message).
  void _begin(Chat chat, ModelFile model,
      {required bool isNew,
      required DateTime now,
      ChatMessage? sent,
      String? forkFrom,
      bool copyState = true,
      Future<String?>? atEntryId,
      Future<String?>? regenerateEntryId,
      Future<String?>? retryEntryId}) {
    final store = ref.read(chatStoreProvider);
    final history = chat.messages.sublist(0, chat.messages.length - 1);
    final thinking = _thinkingOf(model);
    var info = state.byId(chat.id) ?? chat.info;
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
    } else {
      store.setUpdated(chat.id, now);
    }
    store.setChoices(chat.id, model.id, run.contextLength);
    if (sent != null) store.addMessage(chat.id, sent.node!, sent, parent: _parentOf(history, history.length - 1));
    if (forkFrom != null) {
      _startBranch(chat, forkFrom, copyState: copyState);
      _pendingRegistration = (
        chatId: chat.id,
        branch: chat.conversationId,
        forkFrom: forkFrom,
        node: sent?.node ?? chat.messages.last.node ?? -1,
      );
    }
    _replying = chat;
    _turnSteps = [];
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
      failure: () => null,
      speed: () => null,
      turnSteps: const [],
    );
    final promptContent = _promptParts(sent);
    unawaited(_startTurn(chat, model, thinking.on, thinking.effort, run, (client) async {
      if (regenerateEntryId != null) {
        final entryId = await regenerateEntryId;
        if (entryId == null) throw const EngineFailure('The reply to write again could not be found in the harness.');
        return client.regenerate(entryId);
      }
      if (retryEntryId != null) {
        final entryId = await retryEntryId;
        if (entryId == null) throw const EngineFailure('The failed reply could not be found in the harness.');
        return client.retry(entryId);
      }
      final atId = atEntryId == null ? null : await atEntryId;
      if (atEntryId != null && atId == null) {
        throw const EngineFailure('The message being edited could not be found in the harness.');
      }
      // A folder-moved line waiting for this send: leave it as a custom entry first (the harness
      // folds it into this call; it is never part of the user's message). Plain sends only — an
      // edit-send branches the file, so the note waits for the next plain send instead.
      if (sent != null && atEntryId == null) {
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
      return client.sendPrompt(message: sent?.text ?? '', content: promptContent, atEntryId: atId);
    }));
  }

  /// The prompt parts for [sent] (its attachments first, its text last, as the direct engine was sent), or null
  /// for a plain text message (sent as the message itself). The bytes are read from their stored files.
  List<HarnessPromptPart>? _promptParts(ChatMessage? sent) {
    if (sent == null || sent.attachments.isEmpty) return null;
    final built = buildOpenAiMessageContent(sent.text, sent.attachments,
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

  /// [chat]'s last message starts a branch: its conversation is noted for pinning and erasing, and the engine is
  /// told to copy [from]'s saved state to it before its first request.
  void _startBranch(Chat chat, String from, {required bool copyState}) {
    final branch = chat.conversationId;
    final branches = _branches.putIfAbsent(chat.id, () => []);
    if (!branches.contains(branch)) {
      branches.add(branch);
      if (state.pinned.contains(chat.id)) _tellPinned(state.pinned);
    }
    final backend = ref.read(backendProvider);
    if (copyState && backend is BranchControl) (backend as BranchControl).forkBeforeFirstUse(from, branch);
  }

  /// A conversation id for a new branch of chat [chatId].
  String _newBranch(String chatId) {
    var micros = DateTime.now().microsecondsSinceEpoch;
    while (_branches[chatId]?.contains('$chatId-b$micros') ?? false) {
      micros++;
    }
    return '$chatId-b$micros';
  }

  // ---- Editing a message and writing a reply again ------------------------------------------------------------

  /// Starts editing the open chat's sent message at [index]: its text goes to the message box (the message box
  /// shows [editText]) and the new version will be written in a branch of its own. When the message is older than
  /// the chat's latest exchange and the engine already has [model] loaded the way the chat runs it, the engine reads
  /// the chat up to the message now, so the new version's reply starts at once. Not while a reply or a benchmark
  /// runs.
  void beginEdit(int index, ModelFile? model) {
    final chat = state.open;
    if (chat == null || state.replyingId != null || _benchmarking || index < 0 || index >= chat.messages.length) return;
    if (_isLegacy(chat.id)) return;
    final message = chat.messages[index];
    final node = message.node;
    if (message.role != Role.user || node == null) return;
    if (state.editing != null) {
      if (state.editing!.chatId == chat.id && state.editing!.node == node) return;
      cancelEdit();
    }
    final edit = Editing(chatId: chat.id, node: node, branch: _newBranch(chat.id));
    ref.read(chatLinesProvider.notifier).used('branch');
    editText = message.text;
    state = state.copyWith(editing: () => edit);
    final backend = ref.read(backendProvider);
    final latest = chat.messages.lastIndexWhere((m) => m.role == Role.user);
    if (model == null || index == 0 || index >= latest || backend is! BranchControl) return;
    final run = ref.read(profilesProvider.notifier).runFor(model, _contextFor(state.byId(chat.id) ?? chat.info, model));
    unawaited((backend as BranchControl).readAhead(
      from: chat.conversationId,
      to: edit.branch,
      model: model,
      run: run,
      messages: _forModel(chat.messages.sublist(0, index)),
      thinking: _thinkingOf(model).on,
      effort: _thinkingOf(model).effort,
    ));
  }

  /// Ends the editing without a new version: any read ahead stops and its saved state is erased.
  void cancelEdit() {
    final edit = state.editing;
    if (edit == null) return;
    editText = null;
    state = state.copyWith(editing: () => null);
    final backend = ref.read(backendProvider);
    if (backend is BranchControl) unawaited((backend as BranchControl).cancelReadAhead(edit.branch));
  }

  /// Whether the files changed after the message at [node] of [chatId] (the going-back ask), best effort:
  /// false when undo is unavailable or anything fails.
  Future<bool> filesChangedSinceNode(String chatId, int node) async {
    if (!_undoAvailable) return false;
    final client = _harness;
    if (client == null || _harnessChatId != chatId) return false;
    final entryId = await _entryIdOf(chatId, node);
    if (entryId == null) return false;
    try {
      return await client.filesChangedSince(entryId);
    } catch (e) {
      debugPrint('Run My AI: whether the files changed could not be asked: $e');
      return false;
    }
  }

  /// Puts the files back to before the turn of the message at [node]; false when the harness refuses
  /// (nothing was sent then, and the caller keeps the user's message unsent).
  Future<bool> _restoreFilesBeforeTurn(String chatId, int node) async {
    final client = _harness;
    if (client == null || _harnessChatId != chatId) return false;
    final entryId = await _entryIdOf(chatId, node);
    if (entryId == null) return false;
    try {
      await client.restoreTo(at: entryId, phase: 'before-turn');
      return true;
    } catch (e) {
      debugPrint('Run My AI: the files could not be put back: $e');
      return false;
    }
  }

  /// Sends [text] as the new version of the message being edited, with a reply to it in the branch made for it. What
  /// came after the old version stays with it. When the files changed after the edited message and
  /// [askGoBackFiles] is given (the page's dialog), the choice decides: dismissed or a refused restore
  /// sends nothing and the edit stays; true once the turn is taken.
  Future<bool> sendEdit(
    String text,
    ModelFile model, {
    Future<GoBackChoice?> Function()? askGoBackFiles,
  }) async {
    text = text.trim();
    final edit = state.editing;
    final chat = state.open;
    if (edit == null || chat == null || chat.id != edit.chatId) return false;
    if (state.replyingId != null || _benchmarking || _isLegacy(chat.id)) return false;
    final index = chat.messages.indexWhere((m) => m.node == edit.node);
    if (index < 0) {
      cancelEdit();
      return false;
    }
    final keptAttachments = chat.messages[index].attachments;
    if (text.isEmpty && keptAttachments.isEmpty) return false;
    if (_undoAvailable && askGoBackFiles != null && await filesChangedSinceNode(chat.id, edit.node)) {
      final choice = await askGoBackFiles();
      if (choice == null) return false;
      if (choice == GoBackChoice.putBack && !await _restoreFilesBeforeTurn(chat.id, edit.node)) return false;
    }
    // The entry id lookup runs while the new version is already on screen (the turn awaits it in _startTurn).
    final atEntryId = _entryIdOf(chat.id, edit.node);
    editText = null;
    state = state.copyWith(editing: () => null);
    _post(chat.copyWith(messages: chat.messages.sublist(0, index)), text, model,
        attachments: keptAttachments,
        isNew: false,
        branch: edit.branch,
        forkFrom: chat.conversationId,
        versions: chat.messages[index].versions,
        atEntryId: atEntryId);
    return true;
  }

  /// Writes the reply at [index] of the open chat again, from the same messages before it, as a new version of it
  /// in a branch of its own (on an older reply too: the messages after the old version stay with it).
  /// Going back with files works as in [sendEdit]; false when nothing was started (dismissed or refused).
  Future<bool> regenerate(
    int index,
    ModelFile model, {
    Future<GoBackChoice?> Function()? askGoBackFiles,
  }) async {
    final chat = state.open;
    if (chat == null || state.replyingId != null || _benchmarking || index < 1 || index >= chat.messages.length) {
      return false;
    }
    if (_isLegacy(chat.id)) return false;
    final old = chat.messages[index];
    if (old.role != Role.assistant || chat.messages[index - 1].role != Role.user || old.node == null) return false;
    if (_undoAvailable && askGoBackFiles != null) {
      final userNode = chat.messages[index - 1].node;
      if (userNode != null && await filesChangedSinceNode(chat.id, userNode)) {
        final choice = await askGoBackFiles();
        if (choice == null) return false;
        if (choice == GoBackChoice.putBack && !await _restoreFilesBeforeTurn(chat.id, userNode)) return false;
      }
    }
    // The entry id lookup runs while the new version is already on screen (the turn awaits it in _startTurn).
    final entryId = _entryIdOf(chat.id, old.node!);
    if (!ref.mounted || state.open?.id != chat.id || state.replyingId != null) return false;
    cancelEdit();
    final now = DateTime.now();
    final branch = _newBranch(chat.id);
    final reply = ChatMessage(Role.assistant, '',
        node: chat.nextNode, version: old.versions, versions: old.versions + 1, conv: branch);
    final next = chat.copyWith(
        updatedAt: now, messages: [...chat.messages.sublist(0, index), reply], nextNode: chat.nextNode + 1);
    _begin(next, model, isNew: false, now: now, forkFrom: chat.conversationId, regenerateEntryId: entryId);
    return true;
  }

  /// Writes [chat]'s last reply through the harness: the engine is loaded and bound to it, the harness is
  /// opened on the chat (creating its file for a new chat) and its metadata synced, then the turn runs. There is
  /// no direct-engine path any more: without a harness (or without the chat opening there) the turn fails.
  Future<void> _startTurn(Chat chat, ModelFile model, bool thinking, String? effort, EngineRun run,
      Future<Stream<ReplyEvent>> Function(HarnessChatClient client) openTurn) async {
    _basis = ReplyStats(
      modelName: ref.read(catalogFilesProvider)[model.id]?.model.name,
      profileName: ref.read(profilesProvider.notifier).active(model).name,
      contextLength: run.contextLength,
    );
    final client = _harness;
    if (client == null) {
      _onTurnError(const EngineFailure('The harness is not available.'), chat, model, thinking, effort, run);
      return;
    }
    try {
      await _ensureEngine(model, run);
      if (!ref.mounted || _replying?.id != chat.id) return;
      final info = state.byId(chat.id) ?? chat.info;
      if (!await _ensureHarnessOnChat(info)) {
        _onTurnError(EngineFailure('The chat could not be opened in the harness.'), chat, model, thinking, effort, run);
        return;
      }
      if (!ref.mounted || _replying?.id != chat.id) return;
      await _bindEngine(chat, model, run, chat.conversationId, thinking, effort);
      if (!ref.mounted || _replying?.id != chat.id) return;
    } catch (e) {
      _onTurnError(e is EngineFailure ? e : EngineFailure('$e'), chat, model, thinking, effort, run);
      return;
    }
    final Stream<ReplyEvent> stream;
    try {
      stream = await openTurn(client);
    } catch (e) {
      _onTurnError(EngineFailure('$e'), chat, model, thinking, effort, run);
      return;
    }
    _reply = stream.listen(
      (event) {
        unawaited(_maybeRegisterBranch());
        _onReply(event);
      },
      onError: (Object error) => _onTurnError(
        error is EngineFailure ? error : EngineFailure('$error', log: _harnessLogTail()),
        chat,
        model,
        thinking,
        effort,
        run,
      ),
      onDone: () => _finish(finished: true),
    );
    _clientEventsSub?.cancel();
    _clientEventsSub = client.events.listen((msg) {
      if (msg['type'] == 'extract_text_request') unawaited(_answerExtractRequest(msg));
      if (msg['type'] == 'queue_update') _onQueueUpdate(msg);
      if (msg['type'] == 'runmyai_stuck') _onStuckStop(msg);
      if (msg['type'] == 'job_password_wait') {
        final chatId = state.replyingId;
        if (chatId != null) {
          ref.read(chimeProvider).needsYou();
          unawaited(
            ref.read(notificationsProvider.notifier).needsYou(
                  chatId,
                  NeedsYouKind.password,
                  preview: msg['promptTail'] is String ? msg['promptTail'] as String : 'A command is waiting for a password.',
                ),
          );
        }
      }
    });
  }

  /// A harness queue_update: steering/follow-up texts still held there; the rest stay above the box.
  /// (Delivered ones arrive through the run's own [ReplyUserMessage] break, not through here.)
  void _onQueueUpdate(Map<String, Object?> msg) {
    List<String> textsOf(Object? v) => [for (final e in v as List? ?? const []) if (e is String) e];
    _rawSteering = textsOf(msg['steering']);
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

  /// Answers one harness `extract_text_request`: the file's whole extracted text, from the extract
  /// cache when the file is unchanged, else converted now. Any failure answers with the error.
  Future<void> _answerExtractRequest(Map<String, Object?> msg) async {
    final id = msg['id'] as String?;
    final path = msg['path'] as String?;
    final client = _harness;
    if (client == null || id == null || path == null) return;
    await _acquireExtractSlot();
    try {
      final text = await _extractTextCached(path);
      client.respondExtractText(id: id, text: text);
    } catch (e) {
      client.respondExtractText(id: id, error: '$e');
    } finally {
      _releaseExtractSlot();
    }
  }

  /// The whole text of the PDF/Word file at [path], cached under the main folder's extract cache
  /// by path + mtime + size (temp file + rename, so a reader never sees half a conversion).
  Future<String> _extractTextCached(String path) async {
    final file = File(path);
    final stat = await file.stat();
    final cacheDir = FileAttachmentExtractor.extractCacheDirIn(ref.read(foldersProvider).main);
    final key = FileAttachmentExtractor.extractCacheKey(path, stat.modified.millisecondsSinceEpoch, stat.size);
    final cached = File('${cacheDir.path}/$key.txt');
    if (await cached.exists()) return cached.readAsString();
    final text = await FileAttachmentExtractor.extractWholeText(file);
    await cacheDir.create(recursive: true);
    final tmp = File('${cacheDir.path}/$key.${DateTime.now().microsecondsSinceEpoch}.tmp');
    await tmp.writeAsString(text, flush: true);
    await tmp.rename(cached.path);
    unawaited(FileAttachmentExtractor.pruneExtractCache(cacheDir).catchError((Object _) {}));
    return text;
  }

  void _publishPending() {
    List<String> visible(List<String> raw) => [for (final t in raw) if (!_dismissedPending.contains(t)) t];
    state = state.copyWith(
      pendingSteering: visible(_rawSteering),
      pendingFollowUps: visible(_rawFollowUps),
    );
  }

  /// Hides one pending steering/follow-up text from the above-the-box list (it still delivers).
  void dismissPending(String text) {
    _dismissedPending.add(text);
    _publishPending();
  }

  /// The harness stopped this reply for repeating itself (broken-reply stop):
  /// remember its line for the failure card at [_finish] and tell the user now.
  void _onStuckStop(Map<String, Object?> msg) {
    final text = msg['text'] is String ? msg['text'] as String : null;
    if (text == null) return;
    _pendingStuckText = text;
    final chatId = state.replyingId;
    if (chatId != null) {
      ref.read(chimeProvider).needsYou();
      unawaited(ref.read(notificationsProvider.notifier).needsYou(chatId, NeedsYouKind.stuck, preview: text));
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
    state = state.copyWith(
      failure: () => ReplyFailure(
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

  List<String> _harnessLogTail() => _harness?.logTail ?? const [];

  /// Loads [model] the way [run] says (already loaded: no loading shown), as the direct reply did inside it.
  Future<void> _ensureEngine(ModelFile model, EngineRun run) async {
    final backend = ref.read(backendProvider);
    if (backend is! EngineControl) return;
    final control = backend as EngineControl;
    final es = control.engineState.value;
    final loaded = es.phase == EnginePhase.ready && es.modelId == model.id;
    if (!loaded) {
      state = state.copyWith(loadingModel: () => ref.read(catalogFilesProvider)[model.id]?.model.name ?? model.id);
    }
    try {
      await control.startEngine(model, run);
    } finally {
      if (!loaded) state = state.copyWith(loadingModel: () => null);
    }
  }

  /// Binds the harness session to the engine for [chat]'s conversation (re-sent for every send, so an engine
  /// restart or swap since the last send is picked up).
  Future<void> _bindEngine(Chat chat, ModelFile model, EngineRun run, String conversationId, bool thinking, String? effort) async {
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
    final bound = await client.setEngine(
      baseUrl: baseUrl,
      conversationId: conversationId,
      thinking: thinking,
      effort: effort,
      vision: vision,
      extractText: true,
    );
    _undoAvailable = bound.undoAvailable;
    // The engine serves one model: select it for the session (set_engine only refreshes the list).
    if (bound.models.isNotEmpty) await client.setModel(bound.models.first);
    // Both queue modes pinned to "all" at every bind (the design): without them Pi delivers one queued
    // message per turn boundary and the sentence-end steering cut never happens.
    await client.setSteeringMode('all');
    await client.setFollowUpMode('all');
    // The safety snapshot rides every bind too (whole snapshot, from the
    // safety state alone): its reply also brings back any card still
    // waiting for this chat (the restart case).
    unawaited(ref.read(safetyProvider.notifier).pushBound(chatId: chat.id, sessionId: client.sessionId));
  }

  /// Re-binds after an engine (re)start, for the chat the harness is on (its current conversation).
  Future<void> _bindEngineForChat(String chatId) async {
    final info = state.byId(chatId);
    if (info == null) return;
    final model = ref.read(catalogFilesProvider)[info.modelId ?? '']?.file ?? ref.read(pickedModelProvider)?.file;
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
      chat = _pathChat(info, path);
    }
    try {
      await _bindEngine(chat, model, run, chat.conversationId, thinking.on, thinking.effort);
    } catch (e) {
      debugPrint('Run My AI: the harness was not bound to the engine again: $e');
    }
  }

  /// Opens the harness on [info]'s chat (creating its file when it has none yet), syncs its metadata snapshot
  /// and applies a flip waiting for this chat. False when the harness could not be opened there.
  Future<bool> _ensureHarnessOnChat(ChatInfo info) async {
    final client = _harness;
    if (client == null) return false;
    if (_harnessChatId == info.id) {
      await _syncMeta(info);
      return true;
    }
    try {
      final path = _chatPathOf(info);
      // A Projects chat with a main folder works in it; Chat chats and Default ones in the files/
      // the converter lays out (their own in Chat, the shared Projects/Default/files in Code).
      final main = info.kind == ChatKind.code ? info.mainFolder : null;
      if (File(path).existsSync()) {
        final opened = await client.openSession(path, cwd: main);
        if (opened.cancelled) return false;
      } else {
        final files = Directory(_filesDirOf(info))..createSync(recursive: true);
        await client.newSession(
          id: info.id,
          cwd: main ?? files.path,
          sessionPath: path,
          pcId: installIdIn(ref.read(storageProvider).dir),
        );
      }
      _harnessChatId = info.id;
      await _syncMeta(info);
      await _applyPendingFlip(info.id);
      return true;
    } catch (e) {
      debugPrint('Run My AI: the chat ${info.id} could not be opened in the harness: $e');
      return false;
    }
  }

  /// Writes [info]'s snapshot to the harness (the chat it is open on only).
  Future<void> _syncMeta(ChatInfo info) async {
    final client = _harness;
    if (client == null || _harnessChatId != info.id) return;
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
      });
    } catch (e) {
      debugPrint('Run My AI: the metadata of chat ${info.id} was not saved to the harness: $e');
    }
  }

  /// Syncs the harness-open chat's snapshot after a change (rename, pin, model, archive…).
  void _syncHarnessMeta() {
    final id = _harnessChatId;
    final info = id == null ? null : state.byId(id);
    if (info != null) unawaited(_syncMeta(info));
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

  /// Adds extra folders (access only) to a Projects chat, skipping duplicates, its main folder and
  /// folders that are not there; ignored while a reply is being written.
  void addExtraFolders(String chatId, List<String> paths) {
    final info = state.byId(chatId);
    if (info == null || info.kind != ChatKind.code || state.replyingId != null) return;
    final extras = [...info.extraFolders];
    for (final path in paths) {
      if (_isAbsolutePath(path) && path != info.mainFolder && !extras.contains(path) && Directory(path).existsSync()) {
        extras.add(path);
      }
    }
    if (extras.length == info.extraFolders.length) return;
    _applyFolders(info, mainFolder: info.mainFolder, extraFolders: extras);
  }

  /// Stops using one extra folder of a Projects chat; ignored while a reply is being written.
  void removeExtraFolder(String chatId, String path) {
    final info = state.byId(chatId);
    if (info == null || info.kind != ChatKind.code || state.replyingId != null) return;
    if (!info.extraFolders.contains(path)) return;
    _applyFolders(info, mainFolder: info.mainFolder, extraFolders: [for (final f in info.extraFolders) if (f != path) f]);
  }

  /// Drops [chatId]'s extra folders that are no longer there (silently; the main folder stays).
  void pruneMissingExtras(String chatId) {
    final info = state.byId(chatId);
    if (info == null || info.kind != ChatKind.code) return;
    final kept = [for (final f in info.extraFolders) if (Directory(f).existsSync()) f];
    if (kept.length == info.extraFolders.length) return;
    _applyFolders(info, mainFolder: info.mainFolder, extraFolders: kept);
  }

  /// Creates a fresh empty folder beside the chat's files (`<chatDir>/project`), makes it the main
  /// folder (the old one is gone) and leaves the folder-moved line for the next message sent there.
  /// Its path is returned.
  Future<String> useNewMainFolder(String chatId) async {
    final info = state.byId(chatId);
    if (info == null) return '';
    final dir = Directory('${File(_chatPathOf(info)).parent.path}${Platform.pathSeparator}project')..createSync(recursive: true);
    _pendingFolderNote[chatId] = dir.path;
    await setMainFolder(chatId, dir.path, replaceMissing: true);
    return dir.path;
  }

  /// The chat's new folders everywhere they live: the index, the list on screen, the harness snapshot.
  void _applyFolders(ChatInfo info, {required String? mainFolder, required List<String> extraFolders}) {
    ref.read(chatStoreProvider).setFolders(info.id, mainFolder, extraFolders);
    state = state.copyWith(
      chats: [for (final c in state.chats) c.id == info.id ? c.withFolders(mainFolder, extraFolders) : c],
    );
    _syncHarnessMeta();
  }

  /// Creates an empty AGENTS.md in [folder] unless a notes file (AGENTS.md or CLAUDE.md, any casing)
  /// is already there. Silent when it cannot.
  void _createAgentsMd(String folder) {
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
      await _applyPendingFlip(chatId);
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
    final ids = _entryIds[chatId] ?? await _fetchEntryIds(chatId);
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

  /// Applies a flip waiting for [chatId] in the harness (its shown choice), when the harness is on that chat
  /// and no reply is running there (the harness refuses a version choice mid-reply; it is applied at the end).
  Future<void> _applyPendingFlip(String chatId) async {
    final node = _pendingFlip[chatId];
    final client = _harness;
    if (node == null || client == null || _harnessChatId != chatId || state.replyingId != null) return;
    final entryId = await _entryIdOf(chatId, node);
    if (entryId == null) return;
    try {
      await client.selectVersion(entryId);
      _pendingFlip.remove(chatId);
    } catch (e) {
      debugPrint('Run My AI: the version choice of chat $chatId was not saved to the harness: $e');
      return;
    }
    // The flip switches the files with the version (no ask): the harness snapshots the current
    // tree as the current version's turn-end first, so the user's own edits stay with it.
    if (_undoAvailable) {
      try {
        await client.restoreTo(at: entryId, phase: 'after-turn');
      } catch (e) {
        debugPrint('Run My AI: the files of chat $chatId were not put back with the version flip: $e');
      }
    }
  }

  /// Tells the harness a pending branch's conversation id, once its first message's entry can be named.
  Future<void> _maybeRegisterBranch() async {
    final pending = _pendingRegistration;
    final client = _harness;
    if (pending == null || client == null || _harnessChatId != pending.chatId) return;
    final key = '${pending.chatId}|${pending.branch}';
    if (_registeredBranches.contains(key)) {
      _pendingRegistration = null;
      return;
    }
    final entryId = await _entryIdOf(pending.chatId, pending.node);
    if (entryId == null) return;
    try {
      await client.registerBranch(entryId, pending.branch, forkedFrom: pending.forkFrom);
      _registeredBranches.add(key);
      _pendingRegistration = null;
    } catch (e) {
      debugPrint('Run My AI: the branch of chat ${pending.chatId} was not registered: $e');
    }
  }

  /// After a reply ended (or was stopped) with nothing of its own to send: the first other chat with a waiting
  /// message goes out by itself (the harness switches there, its queued flips apply, then it sends).
  void _drainOtherQueues() {
    if (state.replyingId != null || _benchmarking) return;
    for (final MapEntry(key: chatId, value: queue) in ref.read(queueProvider).entries) {
      if (queue.hold == null && queue.messages.isNotEmpty) {
        unawaited(_sendQueuedIn(chatId));
        return;
      }
    }
  }

  Future<void> _sendQueuedIn(String chatId) async {
    final info = state.byId(chatId);
    if (info == null || _isLegacy(chatId)) return;
    final model =
        ref.read(catalogFilesProvider)[info.modelId ?? '']?.file ?? ref.read(pickedModelProvider)?.file;
    final queue = ref.read(queueProvider.notifier);
    if (model == null) {
      queue.hold(chatId, QueueHold.stopped);
      return;
    }
    final path = await ref.read(chatStoreProvider).path(chatId);
    if (!ref.mounted || state.replyingId != null) return;
    if (!await _queueFolderGate(chatId)) return;
    if (!ref.mounted || state.replyingId != null) return;
    final next = queue.take(chatId);
    if (next == null) return;
    _post(_pathChat(info, path), next.text, model, attachments: next.attachments, isNew: false);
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
    if (failedNode == null) return;
    final entryId = await _entryIdOf(open.id, failedNode);
    if (!ref.mounted || entryId == null) return;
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
    _pendingRegistration = null;
    state = state.copyWith(
        open: () => chat,
        replyingId: () => chat.id,
        replyingPath: _placesOf(chat.messages),
        failure: () => null,
        speed: () => null);
    ref.read(queueProvider.notifier).release(chat.id, only: QueueHold.failed);
    unawaited(_startTurn(chat, failure.model, failure.thinking, failure.effort, failure.run,
        (client) async => client.retry(entryId)));
  }

  /// Stops the reply being written; the words so far are kept. This chat's waiting messages stay held (only
  /// Send next lets them out); another chat's waiting ones go out as this reply ends.
  void stop() {
    final id = state.replyingId;
    // A permission card waiting on this chat goes with the Stop: no
    // decision is sent for it (the abort below stops the command).
    if (id != null) ref.read(safetyProvider.notifier).dropCardsForChat(id);
    if (id != null) ref.read(queueProvider.notifier).hold(id, QueueHold.stopped);
    _reply?.cancel();
    _finish();
    unawaited(_requeueUnreadSteering(id));
  }

  /// After Stop: steering/follow-up texts the harness never read go back into
  /// this chat's on-hold queue (not sent by itself; Send next lets them out).
  Future<void> _requeueUnreadSteering(String? id) async {
    if (id == null) return;
    final client = _harness;
    if (client == null) return;
    try {
      final queued = await client.clearQueue();
      final queue = ref.read(queueProvider.notifier);
      for (final text in [...queued.steering, ...queued.followUp]) {
        queue.add(id, text);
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
    final next = queue.take(chatId);
    if (next != null) _post(open, next.text, model, attachments: next.attachments, isNew: false);
  }

  /// After a reply in [chat] ended by itself: the next waiting message, unless the queue is on hold
  /// (or its main folder is gone and no choice lets it through yet — see [_queueFolderGate]).
  Future<void> _sendNextQueued(Chat chat) async {
    final queue = ref.read(queueProvider.notifier);
    if (ref.read(queueProvider)[chat.id]?.hold != null) return;
    final model = ref.read(catalogFilesProvider)[state.byId(chat.id)?.modelId]?.file ?? ref.read(pickedModelProvider)?.file;
    if (model == null) return queue.hold(chat.id, QueueHold.stopped);
    if (!await _queueFolderGate(chat.id)) return;
    if (!ref.mounted || state.replyingId != null) return;
    final next = queue.take(chat.id);
    if (next != null) _post(chat, next.text, model, attachments: next.attachments, isNew: false);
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
    _syncHarnessMeta();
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
    _syncHarnessMeta();
  }

  /// Brings the chat back to the list, at the top of Today.
  void unarchive(String id) {
    final info = state.byId(id);
    if (info == null || !info.archived) return;
    final now = DateTime.now();
    ref.read(chatStoreProvider).setArchived(id, null, now);
    state = state.copyWith(
        chats: sortChats([for (final c in state.chats) c.id == id ? c.withArchived(null, now: now) : c]));
    _syncHarnessMeta();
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
    _syncHarnessMeta();
  }

  /// Deletes the chat and its messages. A reply being written in it is stopped first; if it was open, a new chat
  /// opens.
  void delete(String id) {
    if (state.byId(id) == null) return;
    if (state.editing?.chatId == id) cancelEdit();
    if (state.replyingId == id) {
      _reply?.cancel();
      _forgetReply();
    }
    if (_harnessChatId == id) {
      // The harness moves off the deleted chat's file before it goes.
      _harnessChatId = null;
      _entryIds.remove(id);
      _pendingFlip.remove(id);
      _pendingCwd.remove(id);
      _pendingFolderNote.remove(id);
      if (_pendingRegistration?.chatId == id) _pendingRegistration = null;
      final client = _harness;
      if (client != null) unawaited(client.newSession().catchError((_) => true));
    }
    ref.read(chatStoreProvider).delete(id);
    unawaited(_deleteUndoFiles(id));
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
      speed: state.speed?.chatId == id ? () => null : null,
    );
  }

  /// Removes a deleted chat's undo stores: through the harness when it is up (it refuses the open
  /// chat, and [delete] has already moved the harness off this chat's file), else directly.
  Future<void> _deleteUndoFiles(String id) async {
    final folders = ref.read(foldersProvider);
    final client = _harness;
    if (client != null) {
      try {
        await client.deleteChatFiles(id);
      } catch (_) {
        // The harness is down or refused: delete the same folders directly below.
      }
    }
    await deleteChatUndoFiles(mainFolder: folders.main, chatsFolder: folders.chats, chatId: id);
  }

  void _setPins(List<String> pins) {
    state = state.copyWith(pinned: pins);
    ref.read(chatStoreProvider).setPins(pins);
    _syncHarnessMeta();
  }

  void _onReply(ReplyEvent event) {
    switch (event) {
      case ReplyLoading(:final modelName):
        state = state.copyWith(loadingModel: () => modelName);
      case ReplyLoaded():
        state = state.copyWith(loadingModel: () => null);
      case ReplyDone(:final timings, :final wordMillis):
        final basis = _basis;
        _stats = ReplyStats.fromTimings(
          timings,
          wordMillis: wordMillis,
          modelName: basis?.modelName,
          profileName: basis?.profileName,
          contextLength: basis?.contextLength,
        );
      case ReplyProgress():
        break;
      case ReplySpeed(:final live, :final average):
        _averageSpeed = average ?? _averageSpeed;
        final chatId = _replying?.id;
        if (live != null && chatId != null) {
          state = state.copyWith(
              speed: () => ShownSpeed(
                  chatId: chatId, tokensPerSecond: live, done: false, node: _replying?.messages.last.node));
        }
      case ReplyUserMessage(:final text):
        _onUserMessageInRun(text);
      case ReplyNextMessage(:final interrupted):
        _onNextMessageInRun(interrupted);
      case ReplyThinking(:final text):
        _beginThinking();
        _growReply((m) => m.copyWith(thinking: m.thinking + text));
        _growThinkingStep(text);
      case ReplyText(:final text):
        _closeThinkingStep();
        _growReply((m) => m.copyWith(text: m.text + text, thinkingMillis: m.thinkingMillis ?? _thinkingMillis()));
      case ReplyToolStart(:final callId, :final name, :final label, :final argsText, :final args):
        _closeThinkingStep();
        _turnSteps = [
          ..._turnSteps,
          StepData(callId: callId, name: name, label: label, argsText: argsText, args: args, startedAt: DateTime.now()),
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

  void _publishTurnSteps() {
    if (!ref.mounted) return;
    state = state.copyWith(turnSteps: List.of(_turnSteps));
  }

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
        StepData(callId: '', name: 'thinking', label: 'Thinking', resultText: text, startedAt: DateTime.now()),
      ];
    }
    _publishTurnSteps();
  }

  void _closeThinkingStep() {
    final at = _openThinking;
    if (at < 0) return;
    _turnSteps[at] = _turnSteps[at].copyWith(endedAt: DateTime.now());
  }

  void _updateStep(String callId, {String? resultText, Map<String, Object?>? details}) {
    final at = _turnSteps.indexWhere((s) => s.callId == callId);
    if (at < 0) return;
    _turnSteps[at] = _turnSteps[at].copyWith(resultText: resultText, details: details);
    _publishTurnSteps();
  }

  void _endStep(String callId, StepData ended) {
    final at = _turnSteps.indexWhere((s) => s.callId == callId);
    if (at < 0) {
      _turnSteps = [..._turnSteps, ended];
    } else {
      final current = _turnSteps[at];
      _turnSteps[at] = current.copyWith(
        resultText: ended.resultText.isEmpty ? current.resultText : ended.resultText,
        isError: ended.isError,
        details: ended.details,
        endedAt: ended.endedAt,
        durationMs: ended.durationMs,
      );
    }
    _publishTurnSteps();
  }

  /// Publishes [grown] as the reply being written (and on screen, unless the user looks elsewhere).
  void _publishReplying(Chat grown) {
    _replying = grown;
    if (state.openId == grown.id && !_away) state = state.copyWith(open: () => grown);
  }

  /// A user message arrived inside the run (steering delivered / a follow-up starting): the assistant
  /// bubble being written closes as it stands, the user's message follows, and an empty assistant
  /// placeholder opens for the continuation (its [ReplyNextMessage] marks a cut bubble interrupted).
  void _onUserMessageInRun(String text) {
    final chat = _replying;
    if (chat == null) return;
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
      msgs.add(ChatMessage(Role.user, text, node: base + 1, conv: last.conv));
      msgs.add(ChatMessage(Role.assistant, '', node: base + 2, conv: last.conv));
    } else {
      // A second user break before the next reply starts: it goes before the empty placeholder.
      final placeholder = msgs.removeLast();
      final base = placeholder.node ?? msgs.length;
      msgs.add(ChatMessage(Role.user, text, node: base, conv: placeholder.conv));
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

  /// The model has started to think for the reply being written: its clock starts (once).
  void _beginThinking() {
    final chat = _replying;
    if (chat == null || _thinking != null) return;
    final key = (chatId: chat.id, index: chat.messages.last.node ?? chat.messages.length - 1);
    ref.read(thinkingProvider.notifier).begin(key);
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

  /// Lets go of the reply being written: its stream, its thinking time, its speed and its pending save.
  void _forgetReply() {
    _turnSteps = [];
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

  /// What the model is sent of [messages]: a reply with no words (a stopped thought) is left out, as a reply
  /// stopped before its first word always was.
  static List<ChatMessage> _forModel(List<ChatMessage> messages) => [
    for (final m in messages)
      if (m.role != Role.assistant || m.text.isNotEmpty) m,
  ];

  /// The reply is done (or stopped): it is saved, unless it is still empty. A reply with thinking but no words
  /// stays, marked stopped, so what the model thought can be read. [finished]: it ended by itself (not stopped, no
  /// error), which the bell rings for. The version on screen stays, wherever the user flipped to, unless the reply
  /// [failed]: its Retry is under the failed reply, so that is shown.
  void _finish({bool finished = false, bool failed = false}) {
    final chat = _replying;
    final average = _averageSpeed;
    final stats = _stats;
    final thoughtFor = _thinkingMillis();
    final away = _away && !failed;
    final saved = _replySaved;
    final stuckText = _pendingStuckText;
    _pendingStuckText = null;
    final multi = _multiAssistantRun;
    final segmentStart = _runSegmentStart;
    _rawSteering = const [];
    _rawFollowUps = const [];
    _dismissedPending.clear();
    final keepAwakeAcquire = _keepAwakeAcquire;
    _keepAwakeAcquire = null;
    if (keepAwakeAcquire != null) {
      unawaited((() async {
        final release = await keepAwakeAcquire;
        await release();
      })());
    }
    _forgetReply();
    if (chat != null) {
      state = state.copyWith(
        speed: () => average == null
            ? null
            : ShownSpeed(chatId: chat.id, tokensPerSecond: average, done: true, node: chat.messages.last.node),
        turnSteps: const [],
      );
    }
    if (chat == null) {
      state = state.copyWith(
        replyingId: () => null,
        replyingPath: const [],
        loadingModel: () => null,
        pendingSteering: const [],
        pendingFollowUps: const [],
        turnSteps: const [],
      );
      return;
    }
    final last = chat.messages.last;
    // A reply stopped before its first word leaves no empty message behind, unless it thought.
    final thought = last.text.isEmpty && last.thinking.isNotEmpty;
    final keep = last.text.isNotEmpty || thought;
    final message = (thought ? last.asStopped(thinkingMillis: thoughtFor) : last).copyWith(stats: stats);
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
      unawaited(ref.read(notificationsProvider.notifier).done(chat.id, chat.title));
    }
    state = state.copyWith(
      replyingId: () => null,
      replyingPath: const [],
      loadingModel: () => null,
      pendingSteering: const [],
      pendingFollowUps: const [],
      turnSteps: const [],
      open: state.openId == chat.id && !away ? () => done : null,
    );
    if (multi && !away && state.openId == chat.id) {
      // The run held several assistant messages: re-read the chat from its file so the open chat equals
      // it exactly (roles, texts, interrupted marks, node numbers — edit/regenerate work on every bubble).
      final store = ref.read(chatStoreProvider);
      unawaited((() async {
        final path = await store.path(chat.id);
        final info = state.byId(chat.id);
        if (!ref.mounted || info == null || state.openId != chat.id) return;
        state = state.copyWith(open: () => _pathChat(info, path));
      })());
    }
    if (stuckText != null && _turnModel != null && _turnRun != null) {
      // The broken-reply stop: its line under the kept partial reply, queue held like a failure.
      ref.read(queueProvider.notifier).hold(chat.id, QueueHold.failed);
      state = state.copyWith(
        failure: () => ReplyFailure(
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
    unawaited(_maybeRegisterBranch());
    unawaited(_fetchEntryIds(chat.id));
    unawaited(_applyPendingFlip(chat.id));
    unawaited(_applyPendingCwd(chat.id));
    if (finished) unawaited(_sendNextQueued(done));
    _drainOtherQueues();
  }

  /// The reply that was the last message of [chat] was dropped, empty. If it was a new version of a reply, the
  /// version shown before comes back, and the branch made for it goes (nothing is saved under it).
  void _forgetDropped(Chat chat) {
    final dropped = chat.messages.last;
    if (dropped.versions < 2) return;
    unawaited(ref.read(chatStoreProvider).path(chat.id).then((path) {
      if (ref.mounted && state.replyingId == null) _showPath(chat.id, path);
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

/// The `@` tokens in [text] (an `@` at the start or after whitespace, to the next whitespace),
/// as typed paths, in order.
List<String> atTokenPaths(String text) => [
      for (final m in RegExp(r'(?:^|\s)@(\S+)').allMatches(text)) m.group(1)!,
    ];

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
