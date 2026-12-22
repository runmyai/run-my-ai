// Which chat each harness session serves (recorded at bind), and the
// set_chat_settings push: the undo limit, the undo skip patterns and the
// chat's turned-off skills, sent on every bind and whenever one changes.
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'chats.dart';
import '../data/storage.dart' show PrefsData;
import 'prefs.dart' show prefsProvider, skillsDisabledField;

class ChatSettingsState {
  const ChatSettingsState({this.chatBySession = const {}});

  /// Which chat each harness session belongs to (recorded at bind).
  final Map<String, String> chatBySession;

  /// The sessions of [chatId] (usually one), from the bind records.
  List<String> sessionsForChat(String chatId) => [
    for (final e in chatBySession.entries)
      if (e.value == chatId) e.key,
  ];
}

class ChatSettingsNotifier extends Notifier<ChatSettingsState> {
  /// Session keys that are really chat ids (the harness session was not
  /// named yet): pushes for them omit sessionId and let the harness take
  /// its current session.
  final _fallbackSessions = <String>{};

  @override
  ChatSettingsState build() => const ChatSettingsState();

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
        state = ChatSettingsState(chatBySession: {
          for (final e in state.chatBySession.entries)
            if (!stale.contains(e.key)) e.key: e.value,
        });
      }
    }
    if (state.chatBySession[key] == chatId) return;
    state = ChatSettingsState(chatBySession: {...state.chatBySession, key: chatId});
  }

  /// The chat the harness session currently serves, as the chats state knows it.
  String? _harnessChatOf() {
    try {
      return ref.read(chatsProvider.notifier).harnessChatId;
    } catch (_) {
      return null;
    }
  }

  /// The main folder of [chatId]'s project (null for folderless chats, or
  /// while the chats state is not up in this context).
  String? _mainFolderForChat(String chatId) {
    try {
      return ref.read(chatsProvider).byId(chatId)?.mainFolder;
    } catch (_) {
      return null;
    }
  }

  /// Pushes [chatId]'s settings to its own session. Without a provable session the push waits for the next
  /// bind: a null session would land on the harness's current session, which may serve another chat.
  Future<void> _pushSession(String chatId, String? sessionId) async {
    final client = ref.read(harnessChatClientProvider);
    if (client == null) return;
    final String named;
    if (sessionId != null && !_fallbackSessions.contains(sessionId)) {
      final owner = state.chatBySession[sessionId];
      if (owner != null && owner != chatId) return;
      named = sessionId;
    } else {
      final current = client.sessionId;
      if (current == null) return;
      if ((state.chatBySession[current] ?? _harnessChatOf()) != chatId) return;
      named = current;
    }
    try {
      final prefs = ref.read(prefsProvider);
      await client.setChatSettings(
        sessionId: named,
        // The undo limit is fixed; the built-in skips are the harness's own.
        undoLimitBytes: PrefsData.defaultUndoLimitBytes,
        undoSkipPatterns: const [],
        skillsDisabled: skillsDisabledField(prefs, _mainFolderForChat(chatId)),
      );
    } catch (e) {
      // Not running: the next bind pushes again.
      debugPrint('Run My AI: the chat settings were not sent: $e');
    }
  }

  /// Pushes every bound session now (a surface changed a shared field, like
  /// a skill switch, and the new settings must reach the open chat at once).
  Future<void> pushAllNow() async {
    final pushed = <String>{};
    for (final e in state.chatBySession.entries) {
      if (!pushed.add(e.key)) continue;
      await _pushSession(e.value, _fallbackSessions.contains(e.key) ? null : e.key);
    }
    final current = ref.read(harnessChatClientProvider)?.sessionId;
    if (current != null && !pushed.contains(current)) {
      // Only the chat the current session provably serves; never a guess from the open chat.
      final chatId = state.chatBySession[current] ?? _harnessChatOf();
      if (chatId != null) await _pushSession(chatId, current);
    }
  }

  /// The bind-time push: called by the chats state every time it binds a chat's engine.
  Future<void> pushBound({required String chatId, String? sessionId}) async {
    noteSession(chatId, sessionId);
    await _pushSession(chatId, sessionId);
  }

  /// Forgets a deleted chat's session notes.
  void forgetChat(String chatId) {
    state = ChatSettingsState(chatBySession: {...state.chatBySession}..removeWhere((_, v) => v == chatId));
  }
}

final chatSettingsProvider = NotifierProvider<ChatSettingsNotifier, ChatSettingsState>(ChatSettingsNotifier.new);
