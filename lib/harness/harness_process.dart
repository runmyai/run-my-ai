import 'dart:async';
import 'setup_progress.dart';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/foundation.dart' show kDebugMode;

import '../engine/win32_job.dart';
import '../system/keep_awake.dart';
import 'command_groups.dart';
import 'term_helper.dart';

/// The harness lifecycle phases a screen can show later.
enum HarnessPhase { idle, starting, running, stopped, error }

/// The harness's state, with the plain message an error screen can show.
class HarnessState {
  const HarnessState(this.phase, [this.message]);

  const HarnessState.idle() : phase = HarnessPhase.idle, message = null;
  const HarnessState.starting() : phase = HarnessPhase.starting, message = null;
  const HarnessState.running() : phase = HarnessPhase.running, message = null;
  const HarnessState.stopped() : phase = HarnessPhase.stopped, message = null;
  const HarnessState.error(this.message) : phase = HarnessPhase.error;

  final HarnessPhase phase;
  final String? message;
}

/// Starts the harness process (tests give their own).
typedef HarnessStarter =
    Future<Process> Function(
      String exe,
      List<String> args, {
      Map<String, String>? environment,
      String? workingDirectory,
    });

/// Starts [exe] in its own process group on Linux (`setsid`: the pid stays the
/// group id, so the whole group can be ended at once); on Windows a plain
/// start (the manager ties it to a Job Object instead).
Future<Process> startInOwnProcessGroup(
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

/// Ends the whole process group [pid] leads (Linux): TERM first, KILL when
/// [force]. On Windows the Job Object does this; a plain kill is the fallback.
Future<void> killProcessGroup(int pid, {bool force = false}) async {
  if (Platform.isWindows) return;
  try {
    // (`--`: without it the kill of Ubuntu 22.04 and Debian 11 ends our own group instead)
    await Process.run('/bin/kill', [force ? '-KILL' : '-TERM', '--', '-$pid']);
  } on ProcessException {
    // The group is already gone.
  }
}

/// The watchdog that ends the harness's process group when the app itself ends:
/// it waits on a pipe from the app (closed however the app ends), then stops
/// the group, forcibly after a grace. Mirrors the engine's watcher.
Future<Process?> _startWatchdog(int pgid) async {
  if (Platform.isWindows) return null;
  try {
    return await Process.start('/bin/sh', [
      '-c',
      r'''
read -r _ <&0
kill -TERM -"$1" 2>/dev/null
n=0
while [ "$n" -lt 3 ] && kill -0 -"$1" 2>/dev/null; do sleep 1; n=$((n+1)); done
kill -KILL -"$1" 2>/dev/null
''',
      'sh',
      '$pgid',
    ]);
  } on ProcessException {
    return null;
  }
}

/// Owns the harness process: starts it with our Node (never the PC's own),
/// restarts it when it crashes (at the 4th crash within an hour it stops and
/// reports an error state instead), and ends its whole process group on stop.
/// The harness's start flags, the same for every chat: the tools and Pi's instructions are on (with our opening
/// line); Pi's own loaders for project notes, skills and prompt templates stay off, because ours replace them:
/// the TokenWing extension assembles the notes per call (Pi's loader would also take the global and ancestor
/// files) and builds the short skills menu.
///
/// `--no-approve`: no project folder is trusted, so nothing in a project's own `.pi` folder (Pi's `SYSTEM.md` /
/// `APPEND_SYSTEM.md`, extensions, settings) is loaded; the app's own notes, skills and tools are not affected.
///
/// `--no-mcp`: connectors are off; the app has no connectors yet.
const harnessArgs = ['--no-context-files', '--no-skills', '--no-prompt-templates', '--no-approve', '--no-mcp'];

class HarnessManager {
  HarnessManager({
    required this.bundleCli,
    required this.nodePath,
    required this.agentDir,
    required this.homeDir,
    this.pathEntries = const [],
    this.gitCmd,
    this.gitBash,
    this.termHelper,
    this.uvEnvironment,
    this.skillsPython,
    this.skillsNode,
    this.workingDirectory,
    HarnessStarter? starter,
    DateTime Function()? clock,
    this.restartDelay = const Duration(seconds: 1),
    this.readyTimeout = const Duration(seconds: 30),
    this.stopTimeout = const Duration(seconds: 5),
    this.logFile,
    String? bridgeDir,
  }) : _starter = starter ?? startInOwnProcessGroup,
       _clock = clock ?? DateTime.now,
       // The bridge is a dev/test aid: a release build ignores it entirely,
       // so the environment variable can never open a FIFO there.
       bridgeDir = kDebugMode ? bridgeDir : null;

  /// The built harness bundle's CLI (`<bundle>/cli.js`).
  final String bundleCli;

  /// Our pinned Node from the runtime folder.
  final String nodePath;

  /// The harness's own agent directory (`<data>/harness`): never `~/.pi`.
  final String agentDir;

  /// The HOME the harness process sees (inside the app's data folder).
  final String homeDir;

  /// The runtime's program folders (ripgrep, node, uv), handed to the
  /// harness by name as `RUNMYAI_RUNTIME_BIN` for its own tools — never
  /// prepended to PATH: commands the model runs see the user's normal
  /// PATH.
  final List<String> pathEntries;

  /// Where the app's own Git and its shell are on Windows (they may come later): last on PATH, so the PC's own is used
  /// first.
  final String? gitCmd, gitBash;

  /// The terminal helper's owner, when setup created one. The harness
  /// process is told its address; stopping the harness does not stop the
  /// helper (jobs survive harness restarts by design).
  final TermHelperManager? termHelper;

  /// uv environment confined to our folders (cache/config/tools/Python), or null.
  final Map<String, String>? uvEnvironment;

  /// The shared skills env's python, when it is there at spawn: handed to the
  /// harness as `RUNMYAI_SKILLS_PYTHON` for skills' needs checks.
  final String? skillsPython;

  /// The shared Node environment folder, handed to the harness as
  /// `RUNMYAI_SKILLS_NODE` (its bin on PATH, NODE_PATH, package checks).
  final String? skillsNode;

  final String? workingDirectory;
  final Duration restartDelay;
  final Duration readyTimeout;

  /// How long [stop] waits for a graceful exit before force-killing.
  final Duration stopTimeout;
  final File? logFile;

  /// Dev/test bridge (debug builds only; the constructor drops it in
  /// release): when set, RPC lines are also read from `<bridgeDir>/in`
  /// (a FIFO) forwarded to the harness stdin, and every stdout line is
  /// appended to `<bridgeDir>/out`. Null in normal runs.
  final String? bridgeDir;

  final HarnessStarter _starter;
  final DateTime Function() _clock;

  final _states = StreamController<HarnessState>.broadcast();
  final _stdoutLines = StreamController<String>.broadcast();
  final _crashes = <DateTime>[];

  Process? _process;
  Process? _watchdog;
  StreamSubscription<String>? _bridgeSub;
  IOSink? _bridgeSink;
  var _bridgeStarted = false;
  Win32Job? _job;
  Completer<void>? _ready;
  Future<void>? _startFuture;
  var _stopping = false;
  var _state = const HarnessState.idle();
  final _log = <String>[];

  /// The current state; [states] speaks each change.
  HarnessState get state => _state;
  Stream<HarnessState> get states => _states.stream;

  /// Every stdout line (RPC JSON lines), for the screens that will consume them.
  Stream<String> get stdoutLines => _stdoutLines.stream;

  /// The process's last stderr/lifecycle lines, for an error message. RPC
  /// stdout lines (chat content) are never logged here or to [logFile].
  List<String> get log => List.unmodifiable(_log);

  bool get running => _process != null && _state.phase == HarnessPhase.running;

  /// Told when the process ended without being asked to.
  void Function(int code, List<String> log)? onCrash;

  void _setState(HarnessState next) {
    _state = next;
    if (!_states.isClosed) _states.add(next);
  }

  // Log file writes are batched and done in an isolate (never synchronously
  // on the line path), one rotation: past 256 KiB only the last 200 lines stay.
  final _pendingLogLines = <String>[];
  Timer? _logFlushTimer;
  Future<void> _logWriteChain = Future<void>.value();

  void _addLog(String line) {
    _log.add(line);
    if (_log.length > 400) _log.removeAt(0);
    if (logFile == null) return;
    _pendingLogLines.add(line);
    _logFlushTimer ??= Timer(const Duration(milliseconds: 250), () {
      unawaited(_flushLogLines());
    });
  }

  Future<void> _flushLogLines() async {
    _logFlushTimer?.cancel();
    _logFlushTimer = null;
    if (_pendingLogLines.isEmpty) return;
    final batch = List<String>.unmodifiable(_pendingLogLines);
    _pendingLogLines.clear();
    final path = logFile?.path;
    if (path == null) return;
    _logWriteChain = _logWriteChain.then((_) async {
      try {
        await Isolate.run(() {
          final file = File(path);
          file.parent.createSync(recursive: true);
          file.writeAsStringSync(batch.map((line) => '$line\n').join(), mode: FileMode.append);
          if (file.lengthSync() > 256 * 1024) {
            final lines = file.readAsLinesSync();
            final kept = lines.length > 200 ? lines.sublist(lines.length - 200) : lines;
            final tmp = File('$path.tmp');
            tmp.writeAsStringSync('${kept.join('\n')}\n');
            tmp.renameSync(path);
          }
        });
      } catch (_) {
        // The log is a courtesy; never let it break the harness.
      }
    });
    await _logWriteChain;
  }

  /// Reports an error state without a process (first setup uses this when the
  /// runtime cannot be installed, so the harness is never started). [retry]
  /// runs that work again ([retry] below).
  void reportError(String message, {Future<void> Function()? retry}) {
    if (_stopping) return;
    _settingUp = false;
    _gaveUp = false;
    _retrySetup = retry;
    _setState(HarnessState.error(message));
  }

  /// What the harness needs besides the engine (the assistant's tools, Python,
  /// Git) and how far the setup of each is, for the setup step.
  final setup = SetupProgress();

  /// The first setup is installing what the harness needs: it counts as
  /// starting, so a message sent meanwhile waits for it ([settingUp]).
  void markSettingUp() {
    if (_stopping) return;
    _settingUp = true;
    _setState(const HarnessState.starting());
  }

  /// Whether the first setup is still installing (it may take minutes: what
  /// waits for it is not cut off after a minute).
  bool get settingUp => _settingUp && _state.phase == HarnessPhase.starting;
  var _settingUp = false;
  Future<void> Function()? _retrySetup;

  /// It stopped too often and was not started again.
  var _gaveUp = false;

  /// After an error ("Try again", or a message sent while it shows): runs the
  /// failed setup again, or starts the harness again after it stopped too
  /// often. Nothing while it runs or starts.
  void retry() {
    if (_stopping || _state.phase != HarnessPhase.error) return;
    _crashes.clear();
    final setup = _retrySetup;
    _retrySetup = null;
    if (setup != null) {
      unawaited(setup());
    } else if (_gaveUp) {
      _gaveUp = false;
      _setState(const HarnessState.starting());
      unawaited(start().catchError((Object e) => reportError('The harness could not be started: $e')));
    }
  }

  /// Starts the harness (when it is not already running) and waits until its
  /// RPC answers `get_state`. Crashes are restarted by [_onExit]; start itself
  /// only throws when the process cannot be spawned at all.
  Future<void> start() {
    // A spawn still in flight counts as started: never spawn a second one.
    if (_process != null || _startFuture != null) return _startFuture ?? Future<void>.value();
    late final Future<void> future;
    future = _start().whenComplete(() {
      if (identical(_startFuture, future)) _startFuture = null;
    });
    _startFuture = future;
    return future;
  }

  /// Number of starts so far: a late exit from an older incarnation carries
  /// its generation and must not touch the current process/watchdog/Job.
  int _generation = 0;

  Future<void> _start() async {
    final generation = ++_generation;
    _stopping = false;
    _setState(const HarnessState.starting());
    final environment = <String, String>{
      ...Platform.environment,
      'PI_CODING_AGENT_DIR': agentDir,
      // The user's real home: the model's commands use it and
      // its logins, like Claude Code / Codex. Only cache-type folders are
      // redirected into our own folder (cacheRedirectEnvironment).
      'HOME': realHomeOf(homeDir),
      // PATH stays exactly the user's (only a PC without Git gets the app's): the pinned runtime is
      // for the harness itself and reaches its own tools by name.
      'PATH': [Platform.environment['PATH'] ?? '', ?gitCmd].join(Platform.isWindows ? ';' : ':'),
      'RUNMYAI_GIT_BASH': ?gitBash,
      if (pathEntries.isNotEmpty)
        'RUNMYAI_RUNTIME_BIN': pathEntries.join(Platform.isWindows ? ';' : ':'),
      'RUNMYAI_TERM_HELPER': termHelperAddress(agentDir),
      ...cacheRedirectEnvironment(cacheDirOf(agentDir)),
      // uv (run later by skills/the harness) keeps its cache and config in our folders.
      ...?uvEnvironment,
      if (skillsPython != null && File(skillsPython!).existsSync()) 'RUNMYAI_SKILLS_PYTHON': skillsPython!,
      if (skillsNode != null && skillsNode!.isNotEmpty) 'RUNMYAI_SKILLS_NODE': skillsNode!,
    };
    Directory(agentDir).createSync(recursive: true);
    Directory(homeDir).createSync(recursive: true);
    final process = await _starter(nodePath, [bundleCli, '--mode', 'rpc', ...harnessArgs],
        environment: environment, workingDirectory: workingDirectory);
    _process = process;
    // Stop during the spawn: end what was just started and stay stopped.
    Future<bool> abortedByStop() async {
      if (!_stopping) return false;
      await _endGroup(process);
      if (identical(_process, process)) _process = null;
      _setState(const HarnessState.stopped());
      return true;
    }

    if (await abortedByStop()) return;
    // Writing to a dead harness's stdin surfaces here; it is not an error worth failing on.
    unawaited(process.stdin.done.catchError((_) => null));
    if (Platform.isWindows) {
      _job = Win32Job.attach(process.pid);
    } else {
      _watchdog = await _startWatchdog(process.pid);
    }
    if (await abortedByStop()) return;
    _ready = Completer<void>();
    process.stdout
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter())
        .listen((line) {
          // RPC lines carry chat content: never logged (stderr/lifecycle only).
          if (!_stdoutLines.isClosed) _stdoutLines.add(line);
          final bridge = bridgeDir;
          if (bridge != null) {
            try {
              File('$bridge${Platform.pathSeparator}out').writeAsStringSync('$line\n', mode: FileMode.append);
            } on FileSystemException {
              // Bridge is a dev aid; never let it break the harness.
            }
          }
          if (_ready != null && !_ready!.isCompleted && line.contains('"harness-boot"')) {
            _ready!.complete();
          }
        }, onError: (Object _) {});
    final bridge = bridgeDir;
    if (bridge != null && !Platform.isWindows && !_bridgeStarted) {
      _bridgeStarted = true;
      unawaited(_startBridge(bridge));
    }
    process.stderr
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter())
        .listen(_addLog, onError: (Object _) {});
    process.exitCode.then((code) => _onExit(code, generation, process));
    _sendBootPing(process);
    try {
      await _ready!.future.timeout(readyTimeout);
      _setState(const HarnessState.running());
    } on TimeoutException {
      // The process may still come up slowly; a later exit decides. Treat a
      // silent process as crashed once, through the same path.
      if (_process == process && !_stopping) {
        _addLog('[harness did not answer get_state in time]');
        await _endGroup(process);
      }
    }
  }

  void _sendBootPing(Process process) {
    try {
      process.stdin.writeln(jsonEncode({'id': 'harness-boot', 'type': 'get_state'}));
    } on IOException {
      // The process is already gone; its exit handles the restart.
    }
  }

  Future<void> _startBridge(String bridge) async {
    final dir = Directory(bridge)..createSync(recursive: true);
    final fifo = File('$bridge${Platform.pathSeparator}in');
    try {
      if (!fifo.existsSync()) {
        await Process.run('mkfifo', [fifo.path]);
      }
      final sub = fifo.openRead().transform(const Utf8Decoder(allowMalformed: true)).transform(const LineSplitter()).listen((line) {
        final process = _process;
        if (line.trim().isEmpty || process == null) return;
        try {
          process.stdin.writeln(line);
        } on IOException {
          // Harness gone; its exit path handles the rest.
        }
      }, onError: (Object _) {});
      _bridgeSub = sub;
      // Hold a dummy writer open so the FIFO never hits EOF between bridge
      // writers (one-shot appenders would otherwise block forever).
      _bridgeSink = fifo.openWrite(mode: FileMode.write);
      _addLog('[harness bridge listening on ${dir.path}]');
    } on ProcessException {
      // No mkfifo: the bridge is optional.
    } on FileSystemException {
      // Optional dev aid.
    }
  }

  /// Sends one RPC command object as a JSON line.
  void send(Map<String, Object?> command) {
    final process = _process;
    if (process == null) return;
    try {
      process.stdin.writeln(jsonEncode(command));
    } on IOException {
      // Gone; the exit path restarts or reports.
    }
  }

  Future<void> _onExit(int code, int generation, Process process) async {
    // A late exit of a previous incarnation must not touch the current one:
    // not its process reference, watchdog or Job Object, and not the command
    // record the new incarnation may already have written to.
    if (generation != _generation || !identical(_process, process)) return;
    // Commands the harness started detached (its bash tool, MCP servers) are
    // in their own groups: end the recorded ones whatever the exit reason.
    await cleanupRecordedCommandGroups(agentDir);
    // The bridge subscription survives restarts: it forwards to _process.
    final wasWatchdog = _watchdog;
    _watchdog = null;
    _job?.close();
    _job = null;
    _process = null;
    // This incarnation's start may still be waiting for its ready answer
    // (the process died before answering): detach it so the restart below
    // can spawn the next incarnation instead of joining the dead wait. Its
    // whenComplete clears _startFuture only if it is still that future.
    _startFuture = null;
    try {
      await wasWatchdog?.stdin.close();
    } on IOException {
      // Already gone.
    }
    if (_stopping) {
      _setState(const HarnessState.stopped());
      return;
    }
    _addLog('[the harness ended with exit code $code]');
    onCrash?.call(code, log);
    final now = _clock();
    _crashes.add(now);
    _crashes.removeWhere((c) => now.difference(c) > const Duration(hours: 1));
    if (_crashes.length >= 4) {
      _gaveUp = true;
      _setState(
        const HarnessState.error(
          'The harness stopped 4 times within an hour, so it was not started again.',
        ),
      );
      return;
    }
    _setState(const HarnessState.starting());
    await Future<void>.delayed(restartDelay);
    if (!_stopping) unawaited(start());
  }

  /// Ends the harness and everything it started (its whole process group on
  /// Linux, its Job Object on Windows), then waits briefly for it to end.
  Future<void> stop() async {
    _stopping = true;
    final process = _process;
    final watchdog = _watchdog;
    if (process == null) {
      _setState(const HarnessState.stopped());
      return;
    }
    try {
      await watchdog?.stdin.close();
    } on IOException {
      // Already gone.
    }
    await _endGroup(process);
    try {
      await process.exitCode.timeout(stopTimeout);
    } on TimeoutException {
      // Still alive after the graceful wait: force-kill its group for real
      // (an onTimeout callback would swallow the timeout and never get here).
      await killProcessGroup(process.pid, force: true);
      try {
        await process.exitCode.timeout(const Duration(seconds: 1));
      } catch (_) {
        // Still not gone; the watchdog/reporting paths take it from here.
      }
    }
    await cleanupRecordedCommandGroups(agentDir);
    _setState(const HarnessState.stopped());
  }

  Future<void> _endGroup(Process process) async {
    if (Platform.isWindows) {
      _job?.close();
      _job = null;
      process.kill();
      return;
    }
    await killProcessGroup(process.pid);
    process.kill();
    // closing stdin ends an RPC harness politely when the group kill raced it
    try {
      await process.stdin.close();
    } on IOException {
      // Already gone.
    }
  }

  /// Releases stream controllers (tests and app shutdown after [stop]).
  Future<void> dispose() async {
    await _flushLogLines();
    await _bridgeSub?.cancel();
    try {
      await _bridgeSink?.close();
    } on IOException {
      // Already gone.
    }
    await _states.close();
    await _stdoutLines.close();
  }
}

/// Keeps the PC awake while any background job runs (servers included), driven by the harness's job events: one gate hold per
/// running job, released when it finishes or is stopped. Also syncs once
/// at attach for jobs already running (harness restart takeover).
/// Lives here, not in keep_awake.dart, so the gate file stays free of
/// Flutter imports (the CLI program reaches it through hosting).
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
