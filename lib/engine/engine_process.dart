import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'win32_job.dart';

/// The engine could not start or stopped answering. [log]: its last lines of output.
class EngineFailure implements Exception {
  const EngineFailure(this.message, {this.log = const []});

  final String message;
  final List<String> log;

  @override
  String toString() => message;
}

/// The engine was stopped on purpose while it was still loading its model.
class EngineStopped extends EngineFailure {
  const EngineStopped() : super('The engine was stopped while it loaded the model.');
}

/// The engine ended while it wrote a reply: the reply's words stay, as in a paused one.
class EngineGone extends EngineFailure {
  const EngineGone() : super('The engine stopped unexpectedly.');
}

/// Why the engine ended by itself, in words for the user, from its exit code and its last lines of output: out of memory
/// when either says so, a crash, or [otherwise]. (Its last ordinary line is not the reason: it is only what came before.)
String engineStopReason(int? exitCode, List<String> log, {String otherwise = 'The engine stopped unexpectedly.'}) {
  final text = log.join('\n').toLowerCase();
  final status = Platform.isWindows ? exitCode?.toSigned(32) : null;   // an NTSTATUS, as Windows reports a crash
  if (text.contains('out of memory') || text.contains('bad_alloc') || status == _statusNoMemory || status == _statusCommitLimit) {
    return 'The engine ran out of memory and stopped.';
  }
  if (!Platform.isWindows && exitCode == 128 + 9) {
    // killed (the watcher reports 128 + the signal): with nobody asking for it, Linux's out-of-memory killer
    return 'The system stopped the engine, most likely because the computer ran out of memory.';
  }
  final crashed = Platform.isWindows
      // an NTSTATUS error code: an access violation, or abort() - which the MSVC runtime ends with 0xC0000409 (a fail-fast), not
      // the exit code 3 of older runtimes, kept for those
      ? exitCode == 3 || (status != null && status < 0)
      : exitCode == 128 + 6 || exitCode == 128 + 11 || exitCode == 128 + 7 || exitCode == 128 + 4;   // abort, segfault, bus, illegal
  return crashed ? 'The engine crashed and stopped.' : otherwise;
}

/// The engine's last line that reports an error, if any: shown with the reason, as it may say more.
String? engineErrorLine(List<String> log) {
  for (final line in log.reversed) {
    final l = line.trim();
    if (_errorWords.hasMatch(l)) return l;
  }
  return null;
}

// (not a bare "failed": the engine's counters at its end say "0 failed reads")
final _errorWords = RegExp(r'\berror\b|\bfailed to\b|ggml_assert|assertion|\babort|exception|out of memory', caseSensitive: false);
const _statusNoMemory = -1073741801;     // 0xC0000017, Windows
const _statusCommitLimit = -1073741523;  // 0xC000012D, Windows: the commit limit (RAM + page file) reached

/// One running engine (llama-server) with its model, closed with the app even if the app crashes.
///
/// The engine runs under a small watcher that waits on a pipe from the app. The operating system closes that pipe
/// however the app ends, so the watcher then stops the engine: politely first, and by force if it has not stopped
/// within [_graceSeconds] seconds.
class EngineProcess {
  EngineProcess._(
    this._process, {
    required this.modelId,
    required this.contextLength,
    required this.port,
    required this.startedWith,
    this.onOutput,
    this._win32Job,
    this._endsWithInput = false,
  }) {
    void read(Stream<List<int>> output) => output
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter())
        .listen(_addLine, onError: (Object _) {});
    read(_process.stdout);
    read(_process.stderr);
    exited = _process.exitCode.then((code) {
      _running = false;
      _win32Job?.close();
      exitCode = code;
      _addLine('[the engine ended with exit code $code]');   // (in the log a bug report carries)
      return code;
    });
  }

  /// Starts [command] (the program and its arguments) under the watcher (POSIX) or Job Object (Windows).
  static Future<EngineProcess> start({
    required List<String> command,
    required String modelId,
    int contextLength = 0,
    required int port,
    String startedWith = '',
    Map<String, String> environment = const {},
    String? workingDirectory,
    void Function()? onOutput,
  }) async {
    if (Platform.isWindows) {
      final process = await Process.start(
        command.first,
        command.sublist(1),
        environment: environment,
        workingDirectory: workingDirectory,
      );
      final job = Win32Job.attach(process.pid);
      return EngineProcess._(
        process,
        modelId: modelId,
        contextLength: contextLength,
        port: port,
        startedWith: startedWith,
        onOutput: onOutput,
        win32Job: job,
        endsWithInput: command.contains(exitWithInputFlag),
      );
    }
    final process = await Process.start(
      '/bin/sh',
      ['-c', _watcher, 'run-my-ai-engine', ...command],
      environment: environment,
      workingDirectory: workingDirectory,
    );
    return EngineProcess._(
      process,
      modelId: modelId,
      contextLength: contextLength,
      port: port,
      startedWith: startedWith,
      onOutput: onOutput,
    );
  }

  /// The engine option that makes it end properly when the app closes its input. Used on Windows; elsewhere the watcher
  /// asks it with a signal.
  static const exitWithInputFlag = '--exit-with-stdin';

  static const _graceSeconds = 5;
  static const _keptLines = 400;

  // The app's pipe is standard input. The engine must not hold it, or the pipe would never close.
  static const _watcher = '''
exec 3<&0
"\$@" 3<&- </dev/null &
engine=\$!
{
  read -r _ <&3
  kill -TERM "\$engine" 2>/dev/null
  n=0
  while [ "\$n" -lt $_graceSeconds ] && kill -0 "\$engine" 2>/dev/null; do sleep 1; n=\$((n+1)); done
  kill -KILL "\$engine" 2>/dev/null
} >/dev/null 2>&1 &
watcher=\$!
exec 3<&-
wait "\$engine"
code=\$?
kill "\$watcher" 2>/dev/null
exit "\$code"
''';

  final Process _process;
  final Win32Job? _win32Job;
  final bool _endsWithInput;

  /// Called after each new line of output.
  final void Function()? onOutput;
  final _lines = <String>[];
  var _running = true;

  /// The model file it runs.
  final String modelId;

  /// The context length it runs with.
  final int contextLength;
  final int port;

  /// How it was started (its flags and memory cap, in whatever form the caller compares them): an engine started
  /// another way is not the one asked for.
  final String startedWith;

  /// Completes with its exit code when it has ended.
  late final Future<int> exited;

  /// Its exit code once it has ended.
  int? exitCode;

  bool get running => _running;

  /// Somebody asked for its end ([stop]); without that, an end is a failure.
  bool stopAsked = false;

  /// Its output so far, the most recent lines only.
  List<String> get log => List.unmodifiable(_lines);

  /// Its last [count] lines of output.
  List<String> lastLines(int count) => _lines.sublist(_lines.length > count ? _lines.length - count : 0);

  Uri uri(String path, [Map<String, String>? query]) =>
      Uri(scheme: 'http', host: '127.0.0.1', port: port, path: path, queryParameters: query);

  void _addLine(String line) {
    _lines.add(line);
    if (_lines.length > _keptLines) _lines.removeAt(0);
    onOutput?.call();
  }

  /// Returns when the model is loaded and the engine answers; throws [EngineFailure] if it ends first.
  Future<void> waitUntilReady() async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 1);
    try {
      while (true) {
        if (!_running) {
          final code = await exited;
          final log = lastLines(_failureLines);
          throw EngineFailure(engineStopReason(code, log, otherwise: 'The engine stopped while loading the model.'), log: log);
        }
        if (await _healthy(client)) return;
        await Future<void>.delayed(const Duration(milliseconds: 250));
      }
    } finally {
      client.close(force: true);
    }
  }

  static const _failureLines = 12;

  Future<bool> _healthy(HttpClient client) async {
    try {
      final response = await (await client.getUrl(uri('/health'))).close();
      await response.drain<void>();
      return response.statusCode == 200; // 503 while the model loads.
    } on IOException {
      return false;
    }
  }

  /// Stops the engine and returns when it has ended, or soon after it was forced to.
  Future<void> stop() async {
    stopAsked = true;
    if (Platform.isWindows) {
      if (_endsWithInput) {
        // Windows has no polite kill: the engine ends itself, after it has saved the chat it is saving.
        unawaited(_process.stdin.close().catchError((Object _) {}));
      } else {
        _process.kill();
      }
      try {
        await exited.timeout(const Duration(seconds: _graceSeconds));
      } on TimeoutException {
        _process.kill();
        _win32Job?.close();
        // as on Linux: stop waiting for an engine that does not end even then, so no later start waits forever
        await exited.timeout(const Duration(seconds: 2), onTimeout: () => -1);
      }
      return;
    }
    try {
      await _process.stdin.close();
    } on IOException {
      // The watcher is already gone.
    }
    // The watcher forces the engine after its grace; past that, the app forces it (and the watcher) itself, and stops
    // waiting for an engine that does not end even then.
    try {
      await exited.timeout(const Duration(seconds: _graceSeconds + 2));
    } on TimeoutException {
      try {
        await Process.run('pkill', ['-KILL', '-P', '${_process.pid}']);
      } on ProcessException {
        // No pkill: the watcher alone is stopped.
      }
      _process.kill(ProcessSignal.sigkill);
      await exited.timeout(const Duration(seconds: 2), onTimeout: () => -1);
    }
  }

  /// A port nothing is using now.
  static Future<int> freePort() async {
    final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = socket.port;
    await socket.close();
    return port;
  }
}
