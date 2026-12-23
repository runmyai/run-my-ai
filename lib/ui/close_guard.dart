import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:window_manager/window_manager.dart';

import '../cli/lock.dart';
import '../harness/harness_process.dart';
import '../harness/term_helper.dart';
import '../state/benchmark.dart';
import '../state/chats.dart';
import '../state/library.dart';
import '../state/providers.dart';
import '../state/serve.dart';
import '../state/sharing.dart';
import '../theme.dart';
import 'buttons.dart';

/// What to ask before the window closes; null when nothing is running and it may close at once.
/// Running background jobs are asked about first (they outlive a reply and
/// are the easiest to lose by accident).
String? closeQuestion({required bool replying, required bool benchmarking, bool hosting = false, int runningJobs = 0}) {
  if (runningJobs > 0) {
    return runningJobs == 1 ? '1 background task is still running' : '$runningJobs background tasks are still running';
  }
  if (benchmarking) return 'A benchmark is still running. Close anyway?';
  if (replying) return 'A reply is still running. Close anyway?';
  if (hosting) return 'A model is being hosted. Closing stops it. Close anyway?';
  return null;
}

/// One RPC round-trip over the harness manager (id-matched against its
/// stdout lines); null when the harness does not answer in time.
Future<Map<String, Object?>?> _harnessRequest(
  HarnessManager? manager,
  Map<String, Object?> command, {
  Duration timeout = const Duration(seconds: 3),
}) async {
  if (manager == null) return null;
  final id = 'close-${DateTime.now().microsecondsSinceEpoch}';
  final completer = Completer<Map<String, Object?>?>();
  final sub = manager.stdoutLines.listen((line) {
    if (completer.isCompleted) return;
    Object? decoded;
    try {
      decoded = jsonDecode(line);
    } catch (_) {
      return;
    }
    if (decoded is Map && decoded['type'] == 'response' && decoded['id'] == id) {
      completer.complete(decoded.cast<String, Object?>());
    }
  });
  manager.send({...command, 'id': id});
  try {
    return await completer.future.timeout(timeout, onTimeout: () => null);
  } finally {
    await sub.cancel();
  }
}

/// How many background jobs the harness/helper still report as running.
Future<int> _runningJobCount(HarnessManager? manager) async {
  final reply = await _harnessRequest(manager, {'type': 'get_jobs'});
  if (reply == null || reply['success'] != true) return 0;
  final data = reply['data'] as Map?;
  final jobs = data?['jobs'] as List? ?? const [];
  return jobs.where((j) => j is Map && j['state'] == 'running').length;
}

/// Asks every job to stop politely, then polls until none run or [grace]
/// passes. True when all jobs ended inside the grace.
Future<bool> _stopJobsAndWait(HarnessManager? manager, {Duration grace = const Duration(seconds: 5)}) async {
  if (manager == null) return true;
  await _harnessRequest(manager, {'type': 'stop_all_jobs', 'appClosing': true});
  final deadline = DateTime.now().add(grace);
  while (DateTime.now().isBefore(deadline)) {
    if (await _runningJobCount(manager) == 0) return true;
    await Future<void>.delayed(const Duration(milliseconds: 250));
  }
  return await _runningJobCount(manager) == 0;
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
    final manager = ref.read(harnessManagerProvider);
    final runningJobs = await _runningJobCount(manager);
    if (!mounted) {
      _closing = false;
      return;
    }
    final question = closeQuestion(
      replying: ref.read(chatsProvider).replyingId != null,
      benchmarking: ref.read(benchmarkProvider).running,
      hosting: ref.exists(serveProvider) && ref.read(serveProvider).hosted != null,
      runningJobs: runningJobs,
    );
    var forceJobs = false;
    if (question != null) {
      final jobsFirst = runningJobs > 0;
      final close = await showDialog<bool>(
        context: context,
        builder: (_) => _CloseBox(question: question, confirmLabel: jobsFirst ? 'Stop them and close' : 'Close anyway'),
      );
      if (close != true || !mounted) {
        _closing = false;
        return;
      }
      if (jobsFirst) {
        // Polite stop first; jobs that survive the grace escalate to the
        // force choice while the window is still open.
        final cleared = await _stopJobsAndWait(manager);
        if (!mounted) {
          _closing = false;
          return;
        }
        if (!cleared) {
          final force = await showDialog<bool>(
            context: context,
            builder: (_) => _CloseBox(question: question, confirmLabel: 'Close anyway'),
          );
          if (force != true || !mounted) {
            _closing = false;
            return;
          }
          forceJobs = true;
        }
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
          if (ref.read(chatsProvider).replyingId != null) ref.read(chatsProvider.notifier).pause();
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
        // Forced jobs: the helper itself ends (its jobs die with their
        // PTYs), then anything still recorded is ended from the record.
        if (forceJobs)
          () async {
            await manager?.termHelper?.stop();
            if (manager != null) await forceEndRecordedJobs(manager.agentDir);
          },
        // The harness ends with the app (its whole process group).
        () async {
          await ref.read(harnessManagerProvider)?.stop();
        },
        // What the user shares of this session, if the internet is there; else it goes at the next start.
        () async {
          if (ref.exists(sharingWatchProvider)) await ref.read(sharingWatchProvider).close();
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

/// The close question with Cancel (chosen when it opens, so Enter keeps the app open) and the
/// confirm button ([confirmLabel]: "Close anyway", or "Stop them and close" for background jobs).
class _CloseBox extends StatelessWidget {
  const _CloseBox({required this.question, this.confirmLabel = 'Close anyway'});

  final String question;
  final String confirmLabel;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return AlertDialog(
      constraints: const BoxConstraints(maxWidth: 400),
      content: Text(question, style: TextStyle(fontSize: FontSizes.title, height: 1.5, color: c.text)),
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
          label: confirmLabel,
          danger: true,
          onTap: () => Navigator.pop(context, true),
        ),
      ],
    );
  }
}
