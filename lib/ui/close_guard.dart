import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:window_manager/window_manager.dart';

import '../cli/lock.dart';
import '../state/benchmark.dart';
import '../state/chats.dart';
import '../state/library.dart';
import '../state/providers.dart';
import '../state/serve.dart';
import '../theme.dart';
import 'buttons.dart';

/// What to ask before the window closes; null when nothing is running and it may close at once.
String? closeQuestion({required bool replying, required bool benchmarking, bool hosting = false}) {
  if (benchmarking) return 'A benchmark is still running. Close anyway?';
  if (replying) return 'A reply is still running. Close anyway?';
  if (hosting) return 'A model is being hosted. Closing stops it. Close anyway?';
  return null;
}

/// Closes the app in the background: [hide] first (the user sees the app closed at once), then every clean-up step in
/// turn, then [end]. A step that fails or hangs past [limit] is left behind, so the process always ends.
Future<void> closeInBackground({
  required Future<void> Function() hide,
  required List<Future<void> Function()> steps,
  required Future<void> Function() end,
  Duration limit = const Duration(seconds: 60),
}) async {
  await hide();
  for (final step in steps) {
    try {
      await step().timeout(limit);
    } on Object {
      // Whatever went wrong closing things down, the app still closes.
    }
  }
  await end();
}

/// Tells the window's native side the app is closing, so another start of the app during the clean-up waits for this
/// one to end and then opens afresh, instead of showing the closing window again (linux/runner, windows/runner).
Future<void> _markClosing() async {
  try {
    await const MethodChannel('runmyai/instance').invokeMethod<void>('closing');
  } on Object {
    // No native side for it (macOS): a start during the clean-up then simply brings nothing forward.
  }
}

/// Closing the window while a reply or a benchmark is running, or a model is hosted, asks first. The window's own close is held back
/// (setUpWindow); this closes it once the user agrees, or at once when nothing is running. The engine closes with
/// the app either way.
class CloseGuard extends ConsumerStatefulWidget {
  const CloseGuard({super.key, required this.child});

  final Widget child;

  @override
  ConsumerState<CloseGuard> createState() => _CloseGuardState();
}

class _CloseGuardState extends ConsumerState<CloseGuard> with WindowListener {
  var _closing = false;

  @override
  void initState() {
    super.initState();
    windowManager.addListener(this);
  }

  @override
  void dispose() {
    windowManager.removeListener(this);
    super.dispose();
  }

  @override
  void onWindowClose() => unawaited(_close());

  Future<void> _close() async {
    if (_closing) return;
    _closing = true;
    final question = closeQuestion(
      replying: ref.read(chatsProvider).replyingId != null,
      benchmarking: ref.read(benchmarkProvider).running,
      hosting: ref.exists(serveProvider) && ref.read(serveProvider).hosted != null,
    );
    if (question != null) {
      final close = await showDialog<bool>(
        context: context,
        builder: (_) => _CloseBox(question: question),
      );
      if (close != true || !mounted) {
        _closing = false;
        return;
      }
    }
    await closeInBackground(
      hide: () async {
        await _markClosing();
        await windowManager.hide();
      },
      steps: [
        // The reply so far is kept, and every save is done before the app ends.
        () async {
          if (ref.read(chatsProvider).replyingId != null) ref.read(chatsProvider.notifier).stop();
          await ref.read(chatStoreProvider).flush();
        },
        // a download writes what it has and records how far each part got, so Resume fetches nothing twice
        () async {
          if (ref.exists(libraryProvider)) await ref.read(libraryProvider.notifier).pauseAll();
        },
        // Hosting ends properly: the router's doors and the firewall's are closed again (they would stay open otherwise).
        () async {
          if (ref.exists(serveProvider)) await ref.read(serveProvider.notifier).stop();
        },
        // The harness ends with the app (its whole process group).
        () async {
          await ref.read(harnessManagerProvider)?.stop();
        },
      ],
      end: () async {
        DataLock.releaseApp();
        if (Platform.isWindows) {
          // On Windows destroy() only posts a quit message: the window is then torn down after the message loop has
          // ended, while the engine goes, and Flutter crashes in that teardown (Windows Error Reporting then holds the
          // process for about 15 seconds). Closing it lets the window go the normal way, with the engine still running.
          await windowManager.setPreventClose(false);
          await windowManager.close();
        } else {
          await windowManager.destroy();
        }
      },
    );
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

/// "Close anyway?" with Cancel (chosen when it opens, so Enter keeps the app open) and Close anyway.
class _CloseBox extends StatelessWidget {
  const _CloseBox({required this.question});

  final String question;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return AlertDialog(
      constraints: const BoxConstraints(maxWidth: 400),
      content: Text(question, style: TextStyle(fontSize: 15, height: 1.5, color: c.text)),
      actionsPadding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
      actions: [
        AppButton(
          key: const Key('close-cancel'),
          label: 'Cancel',
          autofocus: true,
          ringAlways: true,
          onTap: () => Navigator.pop(context, false),
        ),
        AppButton(
          key: const Key('close-confirm'),
          label: 'Close anyway',
          danger: true,
          onTap: () => Navigator.pop(context, true),
        ),
      ],
    );
  }
}
