import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:window_manager/window_manager.dart';

import 'chats.dart';
import 'prefs.dart';

/// Why a chat needs the user (or just finished): the kind its sidebar dot carries.
enum NeedsYouKind { done, password, stuck, news, input }

/// Whether the window is in front, which decides if a chat that finished or needs the user gets its dot.
/// Tests substitute their own.
abstract class NotificationsPlatform {
  bool isFocused();
}

/// The real platform: window focus tracked with its own window listener (starting assumed in front; the listener
/// only registers on first use and any failure just keeps that assumption, as in unit tests, where there is no
/// window system).
class SystemNotificationsPlatform with WindowListener implements NotificationsPlatform {
  bool _focused = true;
  bool _listening = false;

  void _ensureListening() {
    if (_listening) return;
    _listening = true;
    try {
      windowManager.addListener(this);
      windowManager.isFocused().then((f) {
        _focused = f;
      }, onError: (Object _) {});
    } on Object {
      // No window system here (unit tests): stay assumed in front.
    }
  }

  @override
  bool isFocused() {
    _ensureListening();
    return _focused;
  }

  @override
  void onWindowFocus() => _focused = true;

  @override
  void onWindowBlur() => _focused = false;
}

final notificationsPlatformProvider = Provider<NotificationsPlatform>(
  (ref) => SystemNotificationsPlatform(),
);

/// The dot on a chat in the sidebar at the done and needs-you moments, until the chat is opened. Gated by the
/// background-notifications switch; nothing is marked for the open chat while the window is focused on it. (The sound
/// is the chime's, in chats.dart, safety.dart and secrets.dart.)
class NotificationsNotifier extends Notifier<Map<String, NeedsYouKind>> {
  @override
  Map<String, NeedsYouKind> build() {
    // No listens here: chats drives this notifier (its dots clear when a chat
    // opens or the window comes back), which keeps the provider graph acyclic.
    return const {};
  }

  /// Clears [chatId]'s dot (it was opened).
  void clearFor(String chatId) {
    if (!state.containsKey(chatId)) return;
    state = {...state}..remove(chatId);
  }

  /// A reply in [chatId] finished by itself.
  void done(String chatId) => _mark(chatId, NeedsYouKind.done);

  /// [chatId] needs the user: a password, a stuck stop, or news of a finished background task
  /// waiting for the model (its chat is not the active one).
  void needsYou(String chatId, NeedsYouKind kind) => _mark(chatId, kind);

  void _mark(String chatId, NeedsYouKind kind) {
    if (!ref.read(prefsProvider).backgroundNotifications) return;
    final openHere = ref.read(chatsProvider).openId == chatId;
    if (openHere && ref.read(notificationsPlatformProvider).isFocused()) return;
    state = {...state, chatId: kind};
  }
}

final notificationsProvider = NotifierProvider<NotificationsNotifier, Map<String, NeedsYouKind>>(
  NotificationsNotifier.new,
);
