// The safety surface's state (design 9.1-9.3, spec A7): the 16 switches,
// the offline flag and the Always-allow list (one SafetyPrefs record,
// persisted in settings.json like the other preferences), the per-chat
// mode map (not in chat.jsonl: a copied chat starts at Ask when needed),
// the set_safety push (on bind and on every change, whole snapshot, from
// here alone), and the permission cards the harness sends (one at a time
// per chat, more queue behind it).
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/models.dart';
import '../data/storage.dart';
import '../harness/harness_chat_client.dart';
import '../serve_net/serve_session.dart';
import '../system/chime.dart';
import 'chats.dart';
import 'notifications.dart';
import 'prefs.dart' show prefsProvider, undoSafetyFields;
import 'providers.dart';

/// The three permission modes, picked under the message box (per chat).
enum SafetyMode {
  askEveryTime('ask_every_time'),
  askWhenNeeded('ask_when_needed'),
  full('full');

  const SafetyMode(this.wire);

  /// The word the harness's set_safety takes.
  final String wire;

  static SafetyMode fromWire(String? wire) => switch (wire) {
    'ask_every_time' => SafetyMode.askEveryTime,
    'full' => SafetyMode.full,
    _ => SafetyMode.askWhenNeeded,
  };
}

/// The sixteen switches' names, in order (the settled words).
const safetySwitchLabels = [
  'Change files in the chat\'s folder',
  'Run commands there',
  'Search and read websites',
  'Use installed packages',
  'Look things up in connectors',
  'Read files outside the folder',
  'Change files outside the folder',
  'Read saved passwords and private files',
  'Install, download or send files',
  'Use accounts like GitHub',
  'Change or send things in connectors',
  'Install programs and use admin rights',
  'Make something start by itself later',
  'Use other programs or Docker',
  'Clipboard, screenshots, camera, microphone, USB and Bluetooth',
  'Everything else',
];

/// The safety preferences: switches (true = Asks), the offline flag, the
/// Always-allow list and each chat's mode. Defaults are the Ask-when-needed
/// ones: switches 1-5 Free, 6-16 Asks.
class SafetyPrefs {
  const SafetyPrefs({
    required this.switches,
    this.offline = false,
    this.alwaysAllow = const [],
    this.modes = const {},
  });

  /// Sixteen values, index 0 is switch 1: true = Asks, false = Free.
  final List<bool> switches;
  final bool offline;

  /// The Always-allow entries: {kind, value} pairs, in all chats.
  final List<({String kind, String value})> alwaysAllow;

  /// Each chat's mode by chat id; a chat not listed takes Ask when needed.
  final Map<String, String> modes;

  static const _defaultSwitches = [false, false, false, false, false, true, true, true, true, true, true, true, true, true, true, true];

  factory SafetyPrefs.fromData(PrefsData data) {
    final saved = data.safetySwitches;
    return SafetyPrefs(
      switches: saved.length == 16 ? [for (final v in saved) v == 'asks'] : List.of(_defaultSwitches),
      offline: data.safetyOffline,
      alwaysAllow: List.of(data.safetyAlwaysAllow),
      modes: Map.of(data.safetyModes),
    );
  }

  /// [chatId]'s mode now (Ask when needed, unless picked otherwise).
  SafetyMode modeFor(String chatId) => SafetyMode.fromWire(modes[chatId]);

  List<String> get wireSwitches => [for (final asks in switches) asks ? 'asks' : 'free'];

  List<Map<String, Object?>> get wireAlwaysAllow => [
    for (final a in alwaysAllow) {'kind': a.kind, 'value': a.value},
  ];

  SafetyPrefs copyWith({
    List<bool>? switches,
    bool? offline,
    List<({String kind, String value})>? alwaysAllow,
    Map<String, String>? modes,
  }) => SafetyPrefs(
    switches: switches ?? this.switches,
    offline: offline ?? this.offline,
    alwaysAllow: alwaysAllow ?? this.alwaysAllow,
    modes: modes ?? this.modes,
  );
}

/// One permission question from the harness, as the card shows it.
class PermissionCard {
  const PermissionCard({
    required this.id,
    required this.jobId,
    required this.sessionId,
    required this.kind,
    required this.place,
    this.path,
    this.host,
    this.program,
    required this.commandLabel,
    this.text,
  });

  factory PermissionCard.fromEvent(Map<String, Object?> event) => PermissionCard(
    id: event['id'] is String ? event['id'] as String : '',
    jobId: event['jobId'] is String ? event['jobId'] as String : '',
    sessionId: event['sessionId'] is String ? event['sessionId'] as String : '',
    kind: event['kind'] is String ? event['kind'] as String : 'other',
    place: event['place'] is String ? event['place'] as String : '',
    path: event['path'] is String ? event['path'] as String : null,
    host: event['host'] is String ? event['host'] as String : null,
    program: event['program'] is String ? event['program'] as String : null,
    commandLabel: event['commandLabel'] is String ? event['commandLabel'] as String : '',
    text: event['text'] is String ? event['text'] as String : null,
  );

  final String id;
  final String jobId;
  final String sessionId;
  final String kind;
  final String place;
  final String? path;
  final String? host;
  final String? program;
  final String commandLabel;

  /// The card line for the unboxed prompt (kind `unboxed` only).
  final String? text;

  bool get isUnboxed => kind == 'unboxed';
}

class SafetyState {
  const SafetyState({
    required this.prefs,
    this.cardsBySession = const {},
    this.chatBySession = const {},
  });

  final SafetyPrefs prefs;

  /// Waiting cards per harness session, oldest first.
  final Map<String, List<PermissionCard>> cardsBySession;

  /// Which chat each harness session belongs to (recorded at bind).
  final Map<String, String> chatBySession;

  /// The sessions of [chatId] (usually one), from the bind records.
  List<String> sessionsForChat(String chatId) => [
    for (final e in chatBySession.entries)
      if (e.value == chatId) e.key,
  ];

  /// [chatId]'s waiting cards in arrival order (its sessions' queues merged
  /// by their own orders; one session in practice).
  List<PermissionCard> cardsForChat(String chatId) =>
      [for (final s in sessionsForChat(chatId)) ...?cardsBySession[s]];

  PermissionCard? headForChat(String chatId) {
    final cards = cardsForChat(chatId);
    return cards.isEmpty ? null : cards.first;
  }

  bool waitingForChat(String chatId) => headForChat(chatId) != null;

  SafetyState copyWith({
    SafetyPrefs? prefs,
    Map<String, List<PermissionCard>>? cardsBySession,
    Map<String, String>? chatBySession,
  }) => SafetyState(
    prefs: prefs ?? this.prefs,
    cardsBySession: cardsBySession ?? this.cardsBySession,
    chatBySession: chatBySession ?? this.chatBySession,
  );
}

/// The model's short name as the card titles speak of it (Qwen, Flint,
/// Ling): the app's one short-name source — the leading letters of the
/// model's serve alias (`serveAlias`, the same word the command-line
/// program matches by), capitalized. Unknown: "The model".
String shortModelName(CatalogModel? model) {
  if (model == null) return 'The model';
  final word = RegExp(r'^[a-z]+').firstMatch(serveAlias(model))?[0];
  if (word == null || word.isEmpty) return 'The model';
  return word[0].toUpperCase() + word.substring(1);
}

String _basename(String path) {
  final trimmed = path.replaceAll(RegExp(r'/+$'), '');
  final slash = trimmed.lastIndexOf('/');
  return slash < 0 ? trimmed : trimmed.substring(slash + 1);
}

String _dirname(String path) {
  final trimmed = path.replaceAll(RegExp(r'/+$'), '');
  final slash = trimmed.lastIndexOf('/');
  return slash <= 0 ? (slash == 0 ? '/' : trimmed) : trimmed.substring(0, slash);
}

String _folderOf(String place, String? path) {
  if (path != null && path != place) return place.replaceAll(RegExp(r'/+$'), '');
  return _basename(place).contains('.') ? _dirname(place) : place.replaceAll(RegExp(r'/+$'), '');
}

String _stripSuffix(String place, String suffix) =>
    place.endsWith(suffix) ? place.substring(0, place.length - suffix.length) : place;

/// The account service's name for [host] (GitHub, GitLab), else the host itself.
String accountServiceName(String host) {
  final lower = host.toLowerCase();
  if (lower == 'github.com' || lower.endsWith('.github.com')) return 'GitHub';
  if (lower == 'gitlab.com' || lower.endsWith('.gitlab.com')) return 'GitLab';
  return host;
}

String _deviceName(String place) {
  final lower = place.toLowerCase();
  if (lower.contains('camera') || lower.contains('video')) return 'camera';
  if (lower.contains('microphone') || lower.contains('audio') || lower.contains('snd')) return 'microphone';
  if (lower.contains('bluetooth') || lower.contains('rfkill')) return 'Bluetooth device';
  return 'USB device';
}

/// The name-or-port target for a this-PC place ("127.0.0.1:11434 (this PC)").
String _thisPcTarget(String place) {
  final target = _stripSuffix(place, ' (this PC)');
  final match = RegExp(r'^(.+):(\d+)$').firstMatch(target);
  if (match == null) return target;
  final host = match.group(1)!;
  final isIp = RegExp(r'^[\d.:a-fA-F\[\]]+$').hasMatch(host);
  if (isIp || host == 'localhost') return 'port ${match.group(2)}';
  return target;
}

/// The card's title, word for word from the settled texts, with [model] the
/// model's short name.
String permissionTitleFor(PermissionCard card, String model) => switch (card.kind) {
  'website' => 'Allow $model to visit ${card.host ?? card.place}?',
  'send' => 'Allow $model to send data to ${card.host ?? card.place}?',
  'this PC' => 'Allow $model to reach ${_thisPcTarget(card.place)} on this computer?',
  'local network' => 'Allow $model to reach ${card.host ?? _stripSuffix(card.place, ' (your local network)')} on your local network?',
  'read' => 'Allow $model to read files in ${_folderOf(card.place, card.path)}?',
  'private' => 'Allow $model to read ${_basename(card.path ?? card.place)}?',
  'write' => 'Allow $model to change files in ${_folderOf(card.place, card.path)}?',
  'run' => 'Allow $model to run ${card.program ?? _basename(card.place)}?',
  'package' => 'Allow $model to use ${card.program ?? _basename(card.place)}?',
  'admin' => 'Allow $model to run this as administrator?',
  'account' => 'Allow $model to use your ${accountServiceName(card.host ?? card.place)} sign-in?',
  'docker' => 'Allow $model to use Docker?',
  'window' => 'Allow $model to open a window?',
  'device' => 'Allow $model to use your ${_deviceName(card.place)}?',
  'autostart' => 'Allow $model to make ${_basename(card.place)} start by itself?',
  'connector-read' => 'Allow $model to look things up in ${card.place}?',
  'connector-write' => 'Allow $model to make changes in ${card.place}?',
  'unboxed' => card.text ?? 'The safe workspace can\'t run on this system. Run this command without it?',
  _ => 'Allow $model to ${card.place}?',
};

/// The card's extra line (only the kinds that have one), or null.
String? permissionExtraLineFor(PermissionCard card) => switch (card.kind) {
  'this PC' => 'Other programs on your computer listen there.',
  'local network' => 'This could be your road or another device at home.',
  'private' => 'This file may hold passwords or sign-ins.',
  'admin' => 'Administrator commands can change your whole computer.',
  'docker' => 'Docker can reach your whole computer, not only this chat\'s folders.',
  'window' => 'A program with a window can also see what you copied.',
  _ => null,
};

/// The Always-allow value for [card], as the harness derives it (the host
/// for the host kinds, else the place).
String alwaysValueForCard(PermissionCard card) =>
    (card.kind == 'website' || card.kind == 'send' || card.kind == 'account') ? (card.host ?? card.place) : card.place;

class SafetyNotifier extends Notifier<SafetyState> {
  HarnessChatClient? _client;
  StreamSubscription<Map<String, Object?>>? _sub;

  /// Extra set_safety fields another surface contributes; null: none.
  /// (The undo fields always ride the push from `undoSafetyFields`; a
  /// field set here wins over them.)
  Map<String, Object?> Function()? extraFields;

  @override
  SafetyState build() {
    final prefs = SafetyPrefs.fromData(ref.read(storageProvider).readPrefs());
    final client = ref.read(harnessChatClientProvider);
    _client = client;
    if (client != null) {
      _sub = client.events.listen(_onEvent);
      ref.onDispose(() => _sub?.cancel());
    }
    return SafetyState(prefs: prefs);
  }

  // -- persistence ----------------------------------------------------------

  void _apply(SafetyPrefs prefs) {
    state = state.copyWith(prefs: prefs);
    final storage = ref.read(storageProvider);
    storage.writePrefs(
      storage.readPrefs().copyWithSafety(
        switches: prefs.wireSwitches,
        offline: prefs.offline,
        alwaysAllow: prefs.alwaysAllow,
        modes: prefs.modes,
      ),
    );
  }

  // -- the set_safety push (one place) ---------------------------------------

  /// Session keys that are really chat ids (the harness session was not
  /// named yet): pushes for them omit sessionId and let the harness take
  /// its current session.
  final _fallbackSessions = <String>{};

  /// Records that harness session [sessionId] belongs to [chatId] (at bind).
  void noteSession(String chatId, String? sessionId) {
    final key = sessionId ?? chatId;
    if (sessionId == null) {
      _fallbackSessions.add(key);
    } else {
      _fallbackSessions.remove(key);
      // A real session id replaces any fallback key recorded for this chat.
      final stale = [
        for (final e in state.chatBySession.entries)
          if (e.value == chatId && _fallbackSessions.contains(e.key)) e.key,
      ];
      if (stale.isNotEmpty) {
        _fallbackSessions.removeWhere(stale.contains);
        state = state.copyWith(
          chatBySession: {
            for (final e in state.chatBySession.entries)
              if (!stale.contains(e.key)) e.key: e.value,
          },
        );
      }
    }
    if (state.chatBySession[key] == chatId) return;
    state = state.copyWith(chatBySession: {...state.chatBySession, key: chatId});
  }

  String? _sessionForChat(String chatId) {
    final sessions = state.sessionsForChat(chatId);
    return sessions.isEmpty ? null : sessions.first;
  }

  /// Pushes the whole snapshot for [sessionId] (its chat's mode) and ingests
  /// any cards the harness still waits on for it (the rebind after a restart).
  Future<void> _pushSession(String chatId, String? sessionId) async {
    final client = _client;
    if (client == null) return;
    try {
      final undo = undoSafetyFields(ref.read(prefsProvider));
      final pending = await client.setSafety(
        sessionId: sessionId,
        mode: state.prefs.modeFor(chatId).wire,
        switches: state.prefs.wireSwitches,
        offline: state.prefs.offline,
        alwaysAllow: state.prefs.wireAlwaysAllow,
        extra: {
          'undoLimitBytes': undo.undoLimitBytes,
          'undoSkipPatterns': undo.undoSkipPatterns,
          ...?extraFields?.call(),
        },
      );
      _ingestPending(pending, sessionId ?? client.sessionId ?? chatId);
    } catch (e) {
      // Not running: the next bind pushes again.
      debugPrint('Run My AI: the safety settings were not sent: $e');
    }
  }

  /// Pushes every session this chat/save has bound (switches and the Always
  /// list are global; each session still takes its own chat's mode).
  Future<void> _pushAll() async {
    final pushed = <String>{};
    for (final e in state.chatBySession.entries) {
      if (!pushed.add(e.key)) continue;
      await _pushSession(e.value, _fallbackSessions.contains(e.key) ? null : e.key);
    }
    final client = _client;
    final current = client?.sessionId;
    if (current != null && !pushed.contains(current)) {
      final chatId = state.chatBySession[current] ?? ref.read(chatsProvider).openId;
      if (chatId != null) await _pushSession(chatId, current);
    }
  }

  /// The bind-time push: called by the chats state every time it binds a
  /// chat's engine (the design's "on bind", like set_engine's neighbours).
  Future<void> pushBound({required String chatId, String? sessionId}) async {
    noteSession(chatId, sessionId);
    await _pushSession(chatId, sessionId);
  }

  // -- changes ----------------------------------------------------------------

  /// [chatId]'s mode from now on. Switching to Full access answers its
  /// waiting cards (the harness resolves its side with the same snapshot).
  void setMode(String chatId, SafetyMode mode) {
    _apply(state.prefs.copyWith(modes: {...state.prefs.modes, chatId: mode.wire}));
    if (mode == SafetyMode.full) dropCardsForChat(chatId);
    unawaited(_pushSession(chatId, _sessionForChat(chatId)));
  }

  void setSwitch(int index, {required bool asks}) {
    if (index < 0 || index >= 16) return;
    final switches = List<bool>.of(state.prefs.switches)..[index] = asks;
    _apply(state.prefs.copyWith(switches: switches));
    unawaited(_pushAll());
  }

  void setOffline(bool offline) {
    _apply(state.prefs.copyWith(offline: offline));
    unawaited(_pushAll());
  }

  void addAlways(({String kind, String value}) entry) {
    if (state.prefs.alwaysAllow.contains(entry)) return;
    _apply(state.prefs.copyWith(alwaysAllow: [...state.prefs.alwaysAllow, entry]));
  }

  void removeAlways(({String kind, String value}) entry) {
    _apply(state.prefs.copyWith(alwaysAllow: [for (final a in state.prefs.alwaysAllow) if (a != entry) a]));
    unawaited(_pushAll());
  }

  /// Clears the whole Always list (Settings -> Always allowed -> Remove all).
  void removeAllAlways() {
    if (state.prefs.alwaysAllow.isEmpty) return;
    _apply(state.prefs.copyWith(alwaysAllow: const []));
    unawaited(_pushAll());
  }

  // -- cards ------------------------------------------------------------------

  String? _chatForSession(String sessionId) {
    final noted = state.chatBySession[sessionId];
    if (noted != null) return noted;
    final client = _client;
    if (client != null && sessionId == client.sessionId) {
      return ref.read(chatsProvider).openId;
    }
    // Sessions created for a chat carry the chat's id (new_session's id).
    try {
      if (ref.read(chatsProvider).byId(sessionId) != null) return sessionId;
    } catch (_) {
      // The chats state is not up in this context; the note at bind resolves it later.
    }
    return null;
  }

  String _modelNameFor(String? chatId) {
    try {
      final info = chatId == null ? null : ref.read(chatsProvider).byId(chatId);
      final modelId = info?.modelId;
      if (modelId == null) return 'The model';
      return shortModelName(ref.read(catalogFilesProvider)[modelId]?.model);
    } catch (_) {
      return 'The model';
    }
  }

  void _onEvent(Map<String, Object?> msg) {
    switch (msg['type']) {
      case 'permission_request':
        _enqueue(PermissionCard.fromEvent(msg));
      case 'permission_withdrawn':
        final id = msg['id'] as String?;
        if (id != null) _removeById(id);
      case 'safety_denied':
        _removeDenied(msg);
    }
  }

  void _enqueue(PermissionCard card) {
    if (card.id.isEmpty) return;
    final known = state.cardsBySession.values.any((q) => q.any((c) => c.id == card.id));
    if (known) return;
    var key = card.sessionId;
    String? chatId = key.isEmpty ? null : _chatForSession(key);
    if (key.isEmpty) {
      chatId = ref.read(chatsProvider).openId;
      key = chatId ?? 'unknown';
    }
    if (chatId != null && !state.chatBySession.containsKey(key)) {
      noteSession(chatId, key == chatId ? null : key);
    }
    final queue = [...?state.cardsBySession[key], card];
    state = state.copyWith(cardsBySession: {...state.cardsBySession, key: queue});

    if (chatId == null) return;
    bool focused;
    try {
      focused = ref.read(notificationsPlatformProvider).isFocused();
    } catch (_) {
      focused = true;
    }
    if (!focused) ref.read(chimeProvider).needsYou();
    unawaited(
      ref
          .read(notificationsProvider.notifier)
          .needsYou(chatId, NeedsYouKind.permission, preview: permissionTitleFor(card, _modelNameFor(chatId))),
    );
  }

  void _ingestPending(List<Map<String, Object?>> pending, String sessionKey) {
    for (final event in pending) {
      final card = PermissionCard.fromEvent(event);
      if (card.id.isEmpty) continue;
      final known = state.cardsBySession.values.any((q) => q.any((c) => c.id == card.id));
      if (known) continue;
      final key = card.sessionId.isNotEmpty ? card.sessionId : sessionKey;
      final chatId = _chatForSession(key);
      if (chatId != null && !state.chatBySession.containsKey(key)) {
        noteSession(chatId, key == chatId ? null : key);
      }
      state = state.copyWith(
        cardsBySession: {...state.cardsBySession, key: [...?state.cardsBySession[key], card]},
      );
    }
  }

  void _removeById(String id) {
    final next = <String, List<PermissionCard>>{};
    var changed = false;
    for (final e in state.cardsBySession.entries) {
      final queue = [for (final c in e.value) if (c.id != id) c];
      if (queue.length != e.value.length) changed = true;
      if (queue.isNotEmpty) next[e.key] = queue;
    }
    if (changed) state = state.copyWith(cardsBySession: next);
  }

  void _removeDenied(Map<String, Object?> msg) {
    final jobId = msg['jobId'] as String?;
    final kind = msg['kind'] as String?;
    final place = msg['place'] as String?;
    if (jobId == null) return;
    final next = <String, List<PermissionCard>>{};
    var changed = false;
    for (final e in state.cardsBySession.entries) {
      final queue = [
        for (final c in e.value)
          if (!(c.jobId == jobId && (kind == null || c.kind == kind) && (place == null || c.place == place))) c,
      ];
      if (queue.length != e.value.length) changed = true;
      if (queue.isNotEmpty) next[e.key] = queue;
    }
    if (changed) state = state.copyWith(cardsBySession: next);
  }

  /// Answers one card: `allow_once`, `always` or `deny`. Always also lands
  /// on the Always list (admin never does: every admin run asks).
  void answer(String id, String decision) {
    PermissionCard? card;
    for (final queue in state.cardsBySession.values) {
      for (final c in queue) {
        if (c.id == id) card = c;
      }
    }
    if (card == null) return;
    _removeById(id);
    if (decision == 'always' && card.kind != 'admin') {
      addAlways((kind: card.kind, value: alwaysValueForCard(card)));
      unawaited(_pushAll());
    }
    _client?.respondPermission(id, decision);
  }

  /// Drops a chat's waiting cards with no decision (Stop): the command is
  /// stopped by the abort that follows, nothing is recorded as allowed.
  void dropCardsForChat(String chatId) {
    final sessions = state.sessionsForChat(chatId).toSet();
    if (sessions.isEmpty) return;
    state = state.copyWith(
      cardsBySession: {
        for (final e in state.cardsBySession.entries)
          if (!sessions.contains(e.key)) e.key: e.value,
      },
    );
  }
}

/// The safety preferences, the chat modes and the waiting permission cards.
final safetyProvider = NotifierProvider<SafetyNotifier, SafetyState>(SafetyNotifier.new);
