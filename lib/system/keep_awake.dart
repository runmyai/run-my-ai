import 'dart:async';
import 'dart:ffi';
import 'dart:io';

import '../dev/event_note.dart';

// NOTE: this file must stay free of Flutter imports — the command-line
// program reaches it through hosting (test/cli_test.dart guards the graph).
// The job-events wiring that needs the harness manager lives in
// harness/harness_process.dart (attachJobsToKeepAwake there).

/// Keeps the PC from going to sleep until the returned function is called. Linux: a `systemd-inhibit` child that holds
/// a sleep lock while its `cat` reads the app's pipe: closing the pipe ends both, and so does the app ending (crashed or
/// not), so nothing is left behind.
/// Windows: SetThreadExecutionState on the app's main thread. Elsewhere, or when it is not possible: nothing.
Future<Future<void> Function()> keepPcAwake() async {
  if (Platform.isLinux) {
    try {
      eventNote('keep-awake: systemd-inhibit starts');
      final child = await Process.start('systemd-inhibit', [
        '--what=sleep:idle',
        '--who=Run My AI',
        '--why=Working on a reply, a task or hosting a model',
        '--mode=block',
        'cat',
      ]);
      return () async {
        try {
          unawaited(child.stdin.close().catchError((Object _) => null));
        } on Object {
          // It ended by itself already (the system would not hold the lock): nothing to let go.
        }
        // End it now rather than waiting on its exit: releasing the lock must not
        // block on the child, and no timer may be left pending (widget tests count those).
        try {
          child.kill();
        } on Object {
          // Already gone.
        }
        unawaited(child.exitCode.then((_) {}, onError: (Object _) {}));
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
