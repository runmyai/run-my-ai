import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import '../engine/win32_job.dart';
import 'command_groups.dart';

// The terminal helper's lifecycle: the app starts it (in its own delegated
// systemd user scope on Linux when available, so jobs get per-job cgroups),
// restarts it when it crashes (at the 4th crash within an hour it stops and
// reports an error instead), and leaves it running when the harness stops —
// jobs survive harness restarts by design. The helper ends itself when the
// app dies (parent-pid watchdog inside the helper; the app's Job Object on
// Windows), so nothing outlives the app.

/// The helper's lifecycle phases a screen can show later.
enum TermHelperPhase { idle, starting, running, stopped, error }

/// The helper's state, with the plain message an error screen can show.
class TermHelperState {
  const TermHelperState(this.phase, [this.message]);

  const TermHelperState.idle() : phase = TermHelperPhase.idle, message = null;
  const TermHelperState.starting() : phase = TermHelperPhase.starting, message = null;
  const TermHelperState.running() : phase = TermHelperPhase.running, message = null;
  const TermHelperState.stopped() : phase = TermHelperPhase.stopped, message = null;
  const TermHelperState.error(this.message) : phase = TermHelperPhase.error;

  final TermHelperPhase phase;
  final String? message;
}

/// Starts the helper process (tests give their own). Same shape as the
/// harness starter.
typedef TermHelperStarter =
    Future<Process> Function(
      String exe,
      List<String> args, {
      Map<String, String>? environment,
      String? workingDirectory,
    });

/// The helper's address as the harness sees it (`RUNMYAI_TERM_HELPER`): the
/// socket next to the harness's agent folder on Linux, a pipe named after
/// that folder on Windows (another data folder's app has its own).
String termHelperAddress(String agentDir) {
  if (Platform.isWindows) {
    final folder = sha256.convert(utf8.encode(agentDir.toLowerCase())).toString().substring(0, 16);
    return '\\\\.\\pipe\\runmyai-term-helper-$folder';
  }
  return _join(agentDir, 'term-helper.sock');
}

/// Where program caches go (the user's real home is used, but caches are redirected
/// into our own folder): the `cache` folder beside the harness's agent folder.
String cacheDirOf(String agentDir) {
  final sep = Platform.pathSeparator;
  final parent = agentDir.contains(sep) ? agentDir.substring(0, agentDir.lastIndexOf(sep)) : agentDir;
  return '$parent${sep}cache';
}

String _join(String folder, String name) => '$folder${Platform.pathSeparator}$name';

/// Cache-only redirects shared by the harness and helper environments.
/// Deliberately NOT here: CARGO_HOME (it also holds credentials, config
/// and installed binaries, not only cache — redirecting it would hide the
/// user's cargo setup and force re-downloads; the registry cache inside
/// it is content-addressed and safe for commands to share).
Map<String, String> cacheRedirectEnvironment(String cacheDir) => {
  'XDG_CACHE_HOME': cacheDir,
  'npm_config_cache': _join(cacheDir, 'npm'),
  'PIP_CACHE_DIR': _join(cacheDir, 'pip'),
};

/// The user's real home folder, or [fallback] when the
/// environment does not name one.
String realHomeOf(String fallback) {
  final value = Platform.isWindows ? Platform.environment['USERPROFILE'] : Platform.environment['HOME'];
  return (value != null && value.isNotEmpty) ? value : fallback;
}

/// The helper start command: wrapped in a delegated systemd user scope when
/// [useScope] (Linux cgroup containment for jobs), direct otherwise.
({String exe, List<String> args}) termHelperCommand({
  required String helperPath,
  required String agentDir,
  required int parentPid,
  required bool useScope,
}) {
  final ownArgs = ['--agent-dir', agentDir, '--socket', termHelperAddress(agentDir), '--parent-pid', '$parentPid'];
  if (!useScope) return (exe: helperPath, args: ownArgs);
  return (
    exe: 'systemd-run',
    args: [
      '--user',
      '--scope',
      '-q',
      '-p',
      'Delegate=yes',
      '--',
      helperPath,
      ...ownArgs,
    ],
  );
}

/// Whether systemd-run plus a user manager look available (Linux start).
/// Injectable for tests.
bool defaultScopeAvailable() {
  if (Platform.isWindows || !Platform.isLinux) return false;
  if ((Platform.environment['XDG_RUNTIME_DIR'] ?? '').isEmpty) return false;
  try {
    return Process.runSync('systemd-run', ['--version']).exitCode == 0;
  } catch (_) {
    return false;
  }
}

/// Force-end every job in the helper's liveness record (`term-jobs.json`)
/// that is still marked running: `cgroup.kill` writes in cgroup mode, the
/// census group kill (start-time guarded) otherwise. This is the app-close
/// fallback for when the helper itself is already gone or unresponsive;
/// returns how many recorded jobs were ended. On Windows the per-job Job
/// Objects handle this, so recorded entries without a cgroup path or
/// session are skipped.
Future<int> forceEndRecordedJobs(String agentDir) async {
  final file = File('$agentDir${Platform.pathSeparator}term-jobs.json');
  if (!file.existsSync()) return 0;
  final live = <String, Map<String, Object?>>{};
  for (final line in file.readAsStringSync().split('\n')) {
    if (line.trim().isEmpty) continue;
    Object? decoded;
    try {
      decoded = jsonDecode(line);
    } catch (_) {
      continue;
    }
    if (decoded is! Map) continue;
    final jobId = decoded['jobId'] as String?;
    if (jobId == null) continue;
    if (decoded['ended'] == true) {
      live.remove(jobId);
    } else {
      live[jobId] = decoded.cast<String, Object?>();
    }
  }
  var ended = 0;
  final censusSurvivors = <int>[];
  for (final entry in live.values) {
    final cgroupPath = entry['cgroupPath'] as String?;
    if (cgroupPath != null) {
      try {
        File('$cgroupPath${Platform.pathSeparator}cgroup.kill').writeAsStringSync('1');
        ended++;
        continue;
      } catch (_) {
        // Cgroup gone already; fall through to the census path below.
      }
    }
    final sessionId = entry['sessionId'] as int?;
    if (sessionId == null || Platform.isWindows) continue;
    final startTime = entry['startTime'] as int? ?? 0;
    if (startTime != 0 && readProcessStartTime(sessionId) != startTime) continue;
    censusSurvivors.add(sessionId);
    await _killProcessGroup(sessionId);
    ended++;
  }
  if (censusSurvivors.isNotEmpty) {
    await Future<void>.delayed(const Duration(milliseconds: 500));
    for (final sessionId in censusSurvivors) {
      if (readProcessStartTime(sessionId) != null) {
        await _killProcessGroup(sessionId, force: true);
      }
    }
  }
  return ended;
}

/// Starts the helper in its own process group on Linux (`setsid`, like the
/// harness starter); a plain start on Windows (the Job Object ties it down).
Future<Process> _startInOwnProcessGroup(
  String exe,
  List<String> args, {
  Map<String, String>? environment,
  String? workingDirectory,
}) async {
  if (Platform.isWindows) {
    return Process.start(exe, args, environment: environment, workingDirectory: workingDirectory);
  }
  try {
    return await Process.start('setsid', [exe, ...args], environment: environment, workingDirectory: workingDirectory);
  } on ProcessException {
    return Process.start(exe, args, environment: environment, workingDirectory: workingDirectory);
  }
}

/// Ends the whole process group [pid] leads (Linux), TERM first. Windows:
/// the Job Object does this; a plain kill is the fallback (see [stop]).
Future<void> _killProcessGroup(int pid, {bool force = false}) async {
  if (Platform.isWindows) return;
  try {
    // (`--`: without it the kill of Ubuntu 22.04 and Debian 11 ends our own group instead)
    await Process.run('/bin/kill', [force ? '-KILL' : '-TERM', '--', '-$pid']);
  } on ProcessException {
    // The group is already gone.
  }
}

/// Owns the terminal helper process (see the file header).
class TermHelperManager {
  TermHelperManager({
    required this.helperPath,
    required this.agentDir,
    this.cacheDir,
    this.scopeAvailable,
    this.readyProbe,
    TermHelperStarter? starter,
    DateTime Function()? clock,
    this.restartDelay = const Duration(seconds: 1),
    this.readyTimeout = const Duration(seconds: 10),
    this.stopTimeout = const Duration(seconds: 5),
  }) : _starter = starter ?? _startInOwnProcessGroup,
       _clock = clock ?? DateTime.now;

  /// The installed helper binary (from the runtime folder).
  final String helperPath;

  /// The harness's agent directory (the socket lives in it on Linux).
  final String agentDir;

  /// Where program caches go (defaults beside [agentDir]).
  final String? cacheDir;

  /// Probe for the systemd scope wrap (defaults to [defaultScopeAvailable]).
  final bool Function()? scopeAvailable;

  /// Readiness test after spawn (defaults to connecting to the socket on
  /// Linux, alive-after-a-beat on Windows). Injectable for tests.
  final Future<bool> Function()? readyProbe;

  final Duration restartDelay;
  final Duration readyTimeout;
  final Duration stopTimeout;

  final TermHelperStarter _starter;
  final DateTime Function() _clock;

  final _states = StreamController<TermHelperState>.broadcast();
  final _crashes = <DateTime>[];

  Process? _process;
  Win32Job? _job;
  Future<void>? _startFuture;
  bool _stopping = false;
  bool _wantRunning = false;
  int _generation = 0;
  var _state = const TermHelperState.idle();

  TermHelperState get state => _state;
  Stream<TermHelperState> get states => _states.stream;

  /// The address handed to the harness as `RUNMYAI_TERM_HELPER`.
  String get address => termHelperAddress(agentDir);

  bool get running => _process != null && _state.phase == TermHelperPhase.running;

  void _setState(TermHelperState next) {
    _state = next;
    if (!_states.isClosed) _states.add(next);
  }

  Future<void> start() {
    if (_process != null || _startFuture != null) return _startFuture ?? Future<void>.value();
    late final Future<void> future;
    future = _start().whenComplete(() {
      if (identical(_startFuture, future)) _startFuture = null;
    });
    _startFuture = future;
    return future;
  }

  Future<void> _start() async {
    final generation = ++_generation;
    _stopping = false;
    _wantRunning = true;
    _setState(const TermHelperState.starting());
    final environment = <String, String>{
      ...Platform.environment,
      ...cacheRedirectEnvironment(cacheDir ?? cacheDirOf(agentDir)),
    };
    final useScope = !Platform.isWindows && (scopeAvailable ?? defaultScopeAvailable)();
    Process? process;
    Object? lastError;
    for (final scoped in useScope ? const [true, false] : const [false]) {
      if (generation != _generation || _stopping) return;
      try {
        process = await _spawnOnce(scoped, environment, generation);
        if (process != null) break;
      } catch (e) {
        lastError = e;
      }
    }
    if (process == null) {
      _wantRunning = false;
      _setState(TermHelperState.error('The terminal helper could not be started: $lastError'));
      return;
    }
    if (Platform.isWindows) {
      _job = Win32Job.attach(process.pid);
    }
    final spawned = process;
    unawaited(spawned.exitCode.then((code) => _onExit(code, generation, spawned)));
    final ready = await _waitReady(process);
    if (generation != _generation || _stopping) return;
    if (!ready) {
      // Silent process: treat as a crash through the same path.
      await _endGroup(process);
      return;
    }
    _setState(const TermHelperState.running());
  }

  Future<Process?> _spawnOnce(bool useScope, Map<String, String> environment, int generation) async {
    final cmd = termHelperCommand(
      helperPath: helperPath,
      agentDir: agentDir,
      parentPid: pid,
      useScope: useScope,
    );
    final process = await _starter(cmd.exe, cmd.args, environment: environment);
    if (generation != _generation || _stopping) {
      await _endGroup(process);
      return null;
    }
    _process = process;
    return process;
  }

  Future<bool> _waitReady(Process process) async {
    final probe = readyProbe;
    if (probe != null) {
      try {
        return await probe().timeout(readyTimeout);
      } catch (_) {
        return false;
      }
    }
    if (Platform.isWindows) {
      await Future<void>.delayed(const Duration(milliseconds: 300));
      return _process == process;
    }
    // Linux: the socket accepts a connection once the helper is listening.
    // (Probing with a connect is safe: the helper serves one client at a
    // time and an immediate disconnect is its normal reconnect path.)
    final deadline = DateTime.now().add(readyTimeout);
    while (DateTime.now().isBefore(deadline)) {
      if (_process != process) return false;
      try {
        final socket = await Socket.connect(
          InternetAddress(address, type: InternetAddressType.unix),
          0,
          timeout: const Duration(milliseconds: 250),
        );
        await socket.close();
        return true;
      } catch (_) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }
    return false;
  }

  Future<void> _onExit(int code, int generation, Process process) async {
    if (generation != _generation || !identical(_process, process)) return;
    _job?.close();
    _job = null;
    _process = null;
    _startFuture = null;
    if (_stopping || !_wantRunning) {
      _setState(const TermHelperState.stopped());
      return;
    }
    final now = _clock();
    _crashes.add(now);
    _crashes.removeWhere((c) => now.difference(c) > const Duration(hours: 1));
    if (_crashes.length >= 4) {
      _wantRunning = false;
      _setState(
        const TermHelperState.error(
          'The terminal helper stopped 4 times within an hour, so it was not started again. '
          'Close and reopen the app to try again.',
        ),
      );
      return;
    }
    _setState(const TermHelperState.starting());
    await Future<void>.delayed(restartDelay);
    if (!_stopping && _wantRunning) unawaited(start());
  }

  /// Ends the helper (its process group on Linux; the Job Object on
  /// Windows). Jobs it owns end with it; the harness is told via its own
  /// reconnect path (later chunk), not here.
  Future<void> stop() async {
    _stopping = true;
    _wantRunning = false;
    final process = _process;
    if (process == null) {
      _setState(const TermHelperState.stopped());
      return;
    }
    await _endGroup(process);
    try {
      await process.exitCode.timeout(stopTimeout);
    } on TimeoutException {
      await _killProcessGroup(process.pid, force: true);
      try {
        await process.exitCode.timeout(const Duration(seconds: 1));
      } catch (_) {
        // Still not gone; the exit path reports from here.
      }
    }
    _setState(const TermHelperState.stopped());
  }

  Future<void> _endGroup(Process process) async {
    if (Platform.isWindows) {
      _job?.close();
      _job = null;
      process.kill();
      return;
    }
    await _killProcessGroup(process.pid);
    process.kill();
  }

  /// Releases stream controllers (tests and app shutdown after [stop]).
  Future<void> dispose() async {
    await _states.close();
  }
}
