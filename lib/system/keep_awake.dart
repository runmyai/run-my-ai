import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import '../harness/harness_process.dart';

/// Keeps the PC from going to sleep until the returned function is called. Linux: a `systemd-inhibit` child that holds
/// a sleep lock while its `cat` reads the app's pipe: closing the pipe ends both, and so does the app ending (crashed or
/// not), so nothing is left behind.
/// Windows: SetThreadExecutionState on the app's main thread. Elsewhere, or when it is not possible: nothing.
Future<Future<void> Function()> keepPcAwake() async {
  if (Platform.isLinux) {
    try {
      final child = await Process.start('systemd-inhibit', [
        '--what=sleep:idle',
        '--who=Run My AI',
        '--why=Hosting a model',
        '--mode=block',
        'cat',
      ]);
      return () async {
        try {
          await child.stdin.close();
        } on Object {
          // It ended by itself already (the system would not hold the lock): nothing to let go.
        }
        await child.exitCode.timeout(const Duration(seconds: 2), onTimeout: () => child.kill() ? -1 : -1);
      };
    } on ProcessException {
      return () async {};
    }
  }
  if (Platform.isWindows) {
    try {
      final set = DynamicLibrary.open('kernel32.dll')
          .lookupFunction<Uint32 Function(Uint32), int Function(int)>('SetThreadExecutionState');
      const continuous = 0x80000000, systemRequired = 0x00000001;
      set(continuous | systemRequired);
      return () async => set(continuous);
    } on ArgumentError {
      return () async {};
    }
  }
  return () async {};
}

/// Refcounted gate over [keepPcAwake]: the underlying lock is taken on the
/// first acquire and released at the last release, shared by every holder
/// (background jobs, hosting, and later the model's own working state —
/// same contract: `acquire()` returns an idempotent release function).
/// An enabled predicate (the Settings switch, once it lands) releases the
/// underlying lock immediately and blocks new ones while off; holders
/// keep counting and re-acquire on re-enable.
class KeepAwakeGate {
  KeepAwakeGate({
    Future<Future<void> Function()> Function()? acquireImpl,
    bool Function()? enabled,
  }) : _acquireImpl = acquireImpl ?? keepPcAwake,
       _enabledPredicate = enabled;

  /// The process-wide gate (hosting's default keep-awake goes through it).
  static final KeepAwakeGate instance = KeepAwakeGate();

  /// Static tear-off for const constructors (hosting's default).
  static Future<Future<void> Function()> acquireForHosting() => instance.acquire();

  final Future<Future<void> Function()> Function() _acquireImpl;
  final bool Function()? _enabledPredicate;

  int _holds = 0;
  Future<void> Function()? _release;
  bool _enabledFlag = true;
  Future<void> _syncChain = Future<void>.value();

  int get holds => _holds;
  bool get isHeld => _release != null;

  bool _isEnabled() => _enabledPredicate?.call() ?? _enabledFlag;

  Future<Future<void> Function()> acquire() async {
    _holds++;
    await _sync();
    var released = false;
    return () async {
      if (released) return;
      released = true;
      _holds--;
      if (_holds <= 0) {
        _holds = 0;
        await _sync();
      }
    };
  }

  /// Turns the gate on/off (the Settings switch). Off releases the lock
  /// now; on re-acquires it if anything is still held.
  Future<void> setEnabled(bool enabled) async {
    _enabledFlag = enabled;
    await _sync();
  }

  /// Serializes lock take/release transitions so concurrent acquires
  /// cannot take the underlying lock twice.
  Future<void> _sync() {
    final run = _syncChain.then((_) async {
      final want = _holds > 0 && _isEnabled();
      if (want && _release == null) {
        _release = await _acquireImpl();
      } else if (!want && _release != null) {
        final release = _release;
        _release = null;
        await release?.call();
      }
    });
    _syncChain = run.catchError((Object _) {});
    return run;
  }
}

/// Keeps the PC awake while any background job runs (Topic 2.3: servers
/// included), driven by the harness's job events: one gate hold per
/// running job, released when it finishes or is stopped. Also syncs once
/// at attach for jobs already running (harness restart takeover).
void attachJobsToKeepAwake(HarnessManager manager, KeepAwakeGate gate) {
  final releases = <String, Future<void> Function()>{};
  Future<void> acquireFor(String jobId) async {
    if (releases.containsKey(jobId)) return;
    releases[jobId] = await gate.acquire();
  }

  Future<void> releaseFor(String jobId) async {
    final release = releases.remove(jobId);
    await release?.call();
  }

  unawaited(
    manager.stdoutLines.listen((line) async {
      Object? decoded;
      try {
        decoded = jsonDecode(line);
      } catch (_) {
        return;
      }
      if (decoded is! Map) return;
      final type = decoded['type'];
      final jobId = decoded['jobId'] as String?;
      if ((type == 'job_started' || type == 'job_finished' || type == 'job_stopped') && jobId != null) {
        if (type == 'job_started') {
          await acquireFor(jobId);
        } else {
          await releaseFor(jobId);
        }
        return;
      }
      if (type == 'response' && decoded['id'] == 'keepawake-sync' && decoded['success'] == true) {
        final data = decoded['data'] as Map?;
        final jobs = data?['jobs'] as List? ?? const [];
        for (final job in jobs) {
          if (job is Map && job['state'] == 'running' && job['jobId'] is String) {
            await acquireFor(job['jobId'] as String);
          }
        }
      }
    }).asFuture<void>().catchError((Object _) {}),
  );
  manager.send({'id': 'keepawake-sync', 'type': 'get_jobs'});
}
