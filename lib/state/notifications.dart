import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:window_manager/window_manager.dart';

import 'chats.dart';
import 'prefs.dart';

/// Why a chat needs the user (or just finished): the kind its sidebar dot carries.
enum NeedsYouKind { done, permission, password, stuck }

/// The OS side of background notifications: whether the window is in front,
/// a system pop-up, and a taskbar flash. Tests substitute their own.
abstract class NotificationsPlatform {
  bool isFocused();

  /// Shows the pop-up (Linux: notify-send, whose Open action calls [onOpen];
  /// Windows: a taskbar flash, activation is the Windows round's).
  Future<void> showPopup(String summary, String body, {required String chatId, required void Function() onOpen});

  /// Flashes the taskbar icon (Windows); a no-op elsewhere.
  Future<void> flash();
}

/// The real platform: window focus tracked with its own window listener
/// (starting assumed in front; the listener only registers on first use and
/// any failure just keeps that assumption, which also keeps unit tests —
/// where there is no window system — pop-up-free), pop-ups through the
/// desktop's `notify-send` on Linux.
class SystemNotificationsPlatform with WindowListener implements NotificationsPlatform {
  /// Under `flutter test` (which sets FLUTTER_TEST=true in the test process): pop-ups and flashes are
  /// silenced, so no test can ever reach a real desktop notification.
  static bool get inTest => Platform.environment['FLUTTER_TEST'] == 'true';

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

  @override
  Future<void> showPopup(String summary, String body, {required String chatId, required void Function() onOpen}) async {
    if (inTest) return;
    if (Platform.isWindows) {
      await flash();
      return;
    }
    if (!Platform.isLinux) return;
    try {
      final process = await Process.start('notify-send', [
        '-a',
        'Run My AI',
        '-A',
        'open=Open',
        summary,
        body,
      ]);
      unawaited(
        process.stdout.transform(utf8.decoder).first.then((first) {
          if (first.trim().split('\n').first.trim() == 'open') onOpen();
        }, onError: (Object _) {}),
      );
      unawaited(process.stderr.drain<void>());
    } on ProcessException {
      // No notify-send here: the chime and the dot still tell the user.
    }
  }

  @override
  Future<void> flash() async {
    if (inTest) return;
    if (!Platform.isWindows) return;
    try {
      final flashWindow = DynamicLibrary.open('user32.dll').lookupFunction<Int32 Function(IntPtr, Int32), int Function(int, int)>('FlashWindow');
      flashWindow(await windowManager.getId(), 1);
    } on Object {
      // Flashing is a courtesy; never let it break the notification path.
    }
  }
}

final notificationsPlatformProvider = Provider<NotificationsPlatform>(
  (ref) => SystemNotificationsPlatform(),
);

/// Background notifications: at the done and needs-you moments, a chime (the
/// bell, in chats.dart), a system pop-up while the app is not in front, and a
/// dot on the chat in the sidebar until it is opened. Gated by the
/// background-notifications switch; nothing fires for the open chat while the
/// window is focused on it.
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
  Future<void> done(String chatId, String title) =>
      _moment(chatId, NeedsYouKind.done, summary: 'Done: $title', body: '');

  /// [chatId] needs the user: a permission question, a password, or a stuck stop.
  Future<void> needsYou(String chatId, NeedsYouKind kind, {required String preview}) {
    final summary = switch (kind) {
      NeedsYouKind.permission => 'Needs your OK: $preview',
      NeedsYouKind.password => 'Needs a password: $preview',
      NeedsYouKind.stuck => preview,
      NeedsYouKind.done => preview,
    };
    return _moment(chatId, kind, summary: summary, body: '');
  }

  Future<void> _moment(String chatId, NeedsYouKind kind, {required String summary, required String body}) async {
    if (!ref.read(prefsProvider).backgroundNotifications) return;
    final platform = ref.read(notificationsPlatformProvider);
    final focused = platform.isFocused();
    final openHere = ref.read(chatsProvider).openId == chatId;
    if (openHere && focused) return;
    state = {...state, chatId: kind};
    if (!focused) {
      await platform.showPopup(
        summary,
        body,
        chatId: chatId,
        onOpen: () => unawaited(_openChat(chatId)),
      );
    }
  }

  Future<void> _openChat(String chatId) async {
    clearFor(chatId);
    try {
      await windowManager.show();
      await windowManager.focus();
    } on Object {
      // Showing is a courtesy on top of opening the chat.
    }
    await ref.read(chatsProvider.notifier).open(chatId);
  }
}

final notificationsProvider = NotifierProvider<NotificationsNotifier, Map<String, NeedsYouKind>>(
  NotificationsNotifier.new,
);
