// The harness process owner: crash restarts with the 4-in-an-hour rule, the ready answer, and ending the
// whole process group (a long command the harness started dies with it).
// Run: flutter test test/harness_process_test.dart
import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:runmyai/harness/harness_process.dart';

Future<Process> _sh(String script, {Map<String, String>? environment}) =>
    Process.start('/bin/sh', ['-c', script], environment: environment);

void main() {
  test('the 4th crash within an hour stops restarting with an error state', () async {
    var spawns = 0;
    final fixedNow = DateTime(2026, 1, 1, 12);
    final tmp = await Directory.systemTemp.createTemp('runmyai-harness-crash-');
    addTearDown(() => tmp.deleteSync(recursive: true));
    final manager = HarnessManager(
      bundleCli: 'unused-cli.js',
      nodePath: 'node',
      agentDir: '${tmp.path}/agent',
      homeDir: '${tmp.path}/home',
      restartDelay: const Duration(milliseconds: 10),
      readyTimeout: const Duration(milliseconds: 200),
      clock: () => fixedNow,
      starter: (exe, args, {environment, workingDirectory}) async {
        spawns++;
        return _sh('exit 7', environment: environment);
      },
    );
    addTearDown(() async {
      await manager.stop();
      await manager.dispose();
    });
    final states = <HarnessPhase>[];
    final sub = manager.states.listen((s) => states.add(s.phase));
    addTearDown(sub.cancel);

    final errorState = manager.states.firstWhere((s) => s.phase == HarnessPhase.error);
    await manager.start();
    // Initial spawn + 3 restarts; the 4th exit within the hour is the error.
    await expectLater(errorState.timeout(const Duration(seconds: 20)), completes);
    expect(spawns, 4);
    expect(manager.state.message, contains('4 times'));
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(spawns, 4, reason: 'no fifth start after the error state');
  }, timeout: const Timeout(Duration(seconds: 60)));

  test('answers get_state and reports running, then stops', () async {
    final tmp = await Directory.systemTemp.createTemp('runmyai-harness-test-');
    addTearDown(() => tmp.deleteSync(recursive: true));
    final manager = HarnessManager(
      bundleCli: 'unused-cli.js',
      nodePath: 'node',
      agentDir: '${tmp.path}/agent',
      homeDir: '${tmp.path}/home',
      starter: (exe, args, {environment, workingDirectory}) => _sh(
        'printf "%s\\n" \'{"id":"harness-boot","type":"response","command":"get_state","success":true,"data":{}}\'; sleep 30',
        environment: environment,
      ),
    );
    addTearDown(() async {
      await manager.stop();
      await manager.dispose();
    });
    await manager.start();
    expect(manager.state.phase, HarnessPhase.running);
    expect(manager.running, isTrue);
    await manager.stop();
    expect(manager.state.phase, HarnessPhase.stopped);
  });

  test('the harness env keeps the user PATH and home, and names the runtime and helper', () async {
    if (Platform.isWindows) return;
    final tmp = await Directory.systemTemp.createTemp('runmyai-harness-env-');
    addTearDown(() => tmp.deleteSync(recursive: true));
    Map<String, String>? seenEnv;
    final manager = HarnessManager(
      bundleCli: 'unused-cli.js',
      nodePath: 'node',
      agentDir: '${tmp.path}/agent',
      homeDir: '${tmp.path}/home',
      pathEntries: const ['/rt/ripgrep', '/rt/node/bin', '/rt/uv'],
      starter: (exe, args, {environment, workingDirectory}) async {
        seenEnv = environment;
        return _sh(
          'printf "%s\\n" \'{"id":"harness-boot","type":"response","command":"get_state","success":true,"data":{}}\'; sleep 30',
          environment: environment,
        );
      },
    );
    addTearDown(() async {
      await manager.stop();
      await manager.dispose();
    });
    await manager.start();
    final env = seenEnv!;
    // Topic 2.2: the pinned runtime is for the harness itself, never
    // prepended onto PATH for its commands; the runtime folders still
    // reach the harness's own tools by name.
    expect(env['PATH'], Platform.environment['PATH']);
    expect(env['RUNMYAI_RUNTIME_BIN'], '/rt/ripgrep:/rt/node/bin:/rt/uv');
    expect(env['RUNMYAI_TERM_HELPER'], '${tmp.path}/agent/term-helper.sock');
    // Topic 3.1: real home like Claude Code / Codex, caches redirected.
    expect(env['HOME'], Platform.environment['HOME']);
    expect(env['XDG_CACHE_HOME'], '${tmp.path}/cache');
    expect(env['npm_config_cache'], '${tmp.path}/cache/npm');
    expect(env['PIP_CACHE_DIR'], '${tmp.path}/cache/pip');
    // CARGO_HOME is deliberately not redirected (it holds credentials and
    // config, not only cache): whatever the user's env has passes through.
    expect(env['CARGO_HOME'], Platform.environment['CARGO_HOME']);
  });

  test('harness.log keeps only stderr/lifecycle lines, never RPC content, and rotates', () async {
    final tmp = await Directory.systemTemp.createTemp('runmyai-harness-log-');
    addTearDown(() => tmp.deleteSync(recursive: true));
    final logFile = File('${tmp.path}/harness.log')
      ..writeAsStringSync([for (var i = 0; i < 3000; i++) 'old-line-$i ${'x' * 90}'].join('\n'));
    final manager = HarnessManager(
      bundleCli: 'unused-cli.js',
      nodePath: 'node',
      agentDir: '${tmp.path}/agent',
      homeDir: '${tmp.path}/home',
      logFile: logFile,
      starter: (exe, args, {environment, workingDirectory}) => _sh(
        'echo stderr-marker-line >&2; '
        'printf "%s\\n" \'{"id":"harness-boot","type":"response","command":"get_state","success":true,"data":{"note":"SECRETCHAT"}} \'; '
        'sleep 30',
        environment: environment,
      ),
    );
    addTearDown(() async {
      await manager.stop();
      await manager.dispose();
    });
    await manager.start();
    expect(manager.state.phase, HarnessPhase.running);
    // The stderr line lands in the log (flushed off the line path), the RPC
    // line with the chat content never does, in memory or on disk.
    var text = '';
    for (var i = 0; i < 50; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
      if (logFile.existsSync()) text = logFile.readAsStringSync();
      if (text.contains('stderr-marker-line')) break;
    }
    expect(text, contains('stderr-marker-line'));
    expect(text, isNot(contains('SECRETCHAT')));
    expect(manager.log.join('\n'), isNot(contains('SECRETCHAT')));
    // Rotation kept the file small: the pre-filled bulk is gone.
    expect(logFile.lengthSync(), lessThan(300000));
    expect(text, isNot(contains('old-line-0 ')));
    await manager.stop();
  });

  test('concurrent starts spawn one process; stop during spawn ends stopped', () async {
    if (!Platform.isLinux) return;
    final tmp = await Directory.systemTemp.createTemp('runmyai-harness-race-');
    addTearDown(() => tmp.deleteSync(recursive: true));
    var spawns = 0;
    final spawned = <Process>[];
    Future<Process> slowStarter(String exe, List<String> args, {Map<String, String>? environment, String? workingDirectory}) async {
      spawns++;
      await Future<void>.delayed(const Duration(milliseconds: 300));
      final p = await _sh(
        'printf "%s\\n" \'{"id":"harness-boot","type":"response","command":"get_state","success":true,"data":{}}\'; sleep 30',
        environment: environment,
      );
      spawned.add(p);
      return p;
    }

    final manager = HarnessManager(
      bundleCli: 'unused-cli.js',
      nodePath: 'node',
      agentDir: '${tmp.path}/agent',
      homeDir: '${tmp.path}/home',
      starter: slowStarter,
    );
    addTearDown(() async {
      for (final p in spawned) {
        p.kill(ProcessSignal.sigkill);
      }
      await manager.stop();
      await manager.dispose();
    });

    // Two starts while the spawn is still in flight: one process only.
    final first = manager.start();
    final second = manager.start();
    await Future<void>.delayed(const Duration(milliseconds: 100));
    // Stop lands during the spawn; a start after it (still spawning) must not
    // resurrect a second process either.
    final stopped = manager.stop();
    final third = manager.start();
    await Future.wait([first, second, third, stopped]);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(spawns, 1);
    expect(manager.state.phase, HarnessPhase.stopped);
    expect(manager.running, isFalse);
    for (final p in spawned) {
      var gone = false;
      for (var i = 0; i < 30 && !gone; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
        gone = (await Process.run('/bin/kill', ['-0', '${p.pid}'])).exitCode != 0;
      }
      expect(gone, isTrue, reason: 'the spawned process was ended, not left running');
    }
  }, timeout: const Timeout(Duration(seconds: 60)));

  test('stop force-kills when the process ignores TERM past the timeout', () async {
    if (!Platform.isLinux) return;
    final tmp = await Directory.systemTemp.createTemp('runmyai-harness-force-');
    addTearDown(() => tmp.deleteSync(recursive: true));
    late final Process proc;
    final manager = HarnessManager(
      bundleCli: 'unused-cli.js',
      nodePath: 'node',
      agentDir: '${tmp.path}/agent',
      homeDir: '${tmp.path}/home',
      // Shorter than the watchdog's own 3s grace, so only the manager's
      // timeout force-kill can end this process promptly after stop().
      stopTimeout: const Duration(seconds: 1),
      starter: (exe, args, {environment, workingDirectory}) async {
        proc = await startInOwnProcessGroup('/bin/sh', [
          '-c',
          'printf "%s\\n" \'{"id":"harness-boot","type":"response","command":"get_state","success":true,"data":{}}\'; '
              "trap '' TERM; while true; do sleep 0.05; done",
        ], environment: environment);
        return proc;
      },
    );
    addTearDown(() async {
      proc.kill(ProcessSignal.sigkill);
      await manager.stop();
      await manager.dispose();
    });
    await manager.start();
    expect(manager.state.phase, HarnessPhase.running);
    final watch = Stopwatch()..start();
    await manager.stop();
    watch.stop();
    expect(manager.state.phase, HarnessPhase.stopped);
    // Gone promptly after stop() returns — the manager's force-kill ran at
    // its 1s timeout (the watchdog would not KILL until ~3s).
    var gone = false;
    for (var i = 0; i < 5 && !gone; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
      gone = (await Process.run('/bin/kill', ['-0', '${proc.pid}'])).exitCode != 0;
    }
    expect(gone, isTrue, reason: 'force-kill after the timeout ended the TERM-ignoring process');
    expect(watch.elapsed, greaterThanOrEqualTo(const Duration(milliseconds: 800)), reason: 'stop waited out its timeout first');
  }, timeout: const Timeout(Duration(seconds: 90)));

  test('stopping the manager ends a long command it started (process group)', () async {
    if (!Platform.isLinux) return;
    final tmp = await Directory.systemTemp.createTemp('runmyai-harness-group-');
    addTearDown(() => tmp.deleteSync(recursive: true));
    final pidFile = File('${tmp.path}/sleep.pid');
    final manager = HarnessManager(
      bundleCli: 'unused-cli.js',
      nodePath: 'node',
      agentDir: '${tmp.path}/agent',
      homeDir: '${tmp.path}/home',
      restartDelay: const Duration(milliseconds: 10),
      readyTimeout: const Duration(seconds: 90),
      starter: (exe, args, {environment, workingDirectory}) => startInOwnProcessGroup(
        '/bin/sh',
        ['-c', "sleep 30 & echo \$! > '${pidFile.path}'; wait"],
        environment: environment,
      ),
    );
    addTearDown(() async {
      await manager.stop();
      await manager.dispose();
    });
    unawaited(manager.start());
    // The long command is running.
    String? sleepPid;
    for (var i = 0; i < 50 && sleepPid == null; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
      if (pidFile.existsSync()) sleepPid = pidFile.readAsStringSync().trim();
    }
    expect(sleepPid, isNotNull);
    Future<bool> alive(String pid) async => (await Process.run('/bin/kill', ['-0', pid])).exitCode == 0;
    expect(await alive(sleepPid!), isTrue);

    await manager.stop();
    var gone = false;
    for (var i = 0; i < 50 && !gone; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
      gone = !await alive(sleepPid);
    }
    expect(gone, isTrue, reason: 'the long-running command must die with the harness group');
  }, timeout: const Timeout(Duration(seconds: 60)));
}
