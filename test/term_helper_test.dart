// The terminal helper owner: scope-wrapped start on Linux with a direct
// fallback, crash restarts with the 4-in-an-hour rule, and stop.
// Run: flutter test test/term_helper_test.dart
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:runmyai/harness/term_helper.dart';

Future<Process> _sh(String script, {Map<String, String>? environment}) =>
    Process.start('/bin/sh', ['-c', script], environment: environment);

void main() {
  test('scope command wraps the helper in a delegated systemd user scope', () {
    if (Platform.isWindows) return;
    final cmd = termHelperCommand(
      helperPath: '/rt/term-helper',
      agentDir: '/data/harness/agent',
      parentPid: 4242,
      useScope: true,
    );
    expect(cmd.exe, 'systemd-run');
    expect(cmd.args, [
      '--user',
      '--scope',
      '-q',
      '-p',
      'Delegate=yes',
      '--',
      '/rt/term-helper',
      '--agent-dir',
      '/data/harness/agent',
      '--socket',
      termHelperAddress('/data/harness/agent'),
      '--parent-pid',
      '4242',
    ]);
    final direct = termHelperCommand(
      helperPath: '/rt/term-helper',
      agentDir: '/data/harness/agent',
      parentPid: 4242,
      useScope: false,
    );
    expect(direct.exe, '/rt/term-helper');
    expect(direct.args, [
      '--agent-dir',
      '/data/harness/agent',
      '--socket',
      termHelperAddress('/data/harness/agent'),
      '--parent-pid',
      '4242',
    ]);
  });

  test('starts through the scope when available, with cache redirects in the env', () async {
    if (Platform.isWindows) return;
    final tmp = await Directory.systemTemp.createTemp('runmyai-term-helper-');
    addTearDown(() => tmp.deleteSync(recursive: true));
    String? seenExe;
    List<String>? seenArgs;
    Map<String, String>? seenEnv;
    final manager = TermHelperManager(
      helperPath: '/rt/term-helper',
      agentDir: '${tmp.path}/agent',
      cacheDir: '${tmp.path}/cache',
      scopeAvailable: () => true,
      readyProbe: () async => true,
      starter: (exe, args, {environment, workingDirectory}) async {
        seenExe = exe;
        seenArgs = args;
        seenEnv = environment;
        return _sh('sleep 30', environment: environment);
      },
    );
    addTearDown(() async {
      await manager.stop();
      await manager.dispose();
    });
    await manager.start();
    expect(manager.state.phase, TermHelperPhase.running);
    expect(seenExe, 'systemd-run');
    expect(seenArgs, contains('Delegate=yes'));
    expect(seenEnv?['XDG_CACHE_HOME'], '${tmp.path}/cache');
    expect(seenEnv?['npm_config_cache'], '${tmp.path}/cache/npm');
    expect(seenEnv?['PIP_CACHE_DIR'], '${tmp.path}/cache/pip');
    // PATH is the user's own, untouched (the pinned runtime is for
    // the harness itself, never prepended for commands).
    expect(seenEnv?['PATH'], Platform.environment['PATH']);
    expect(manager.address, '${tmp.path}/agent/term-helper.sock');
  });

  test('falls back to a direct start when the scoped spawn fails', () async {
    if (Platform.isWindows) return;
    final tmp = await Directory.systemTemp.createTemp('runmyai-term-helper-fallback-');
    addTearDown(() => tmp.deleteSync(recursive: true));
    final exes = <String>[];
    final manager = TermHelperManager(
      helperPath: '/rt/term-helper',
      agentDir: '${tmp.path}/agent',
      scopeAvailable: () => true,
      readyProbe: () async => true,
      starter: (exe, args, {environment, workingDirectory}) async {
        exes.add(exe);
        if (exe == 'systemd-run') throw const ProcessException('systemd-run', ['no user manager']);
        return _sh('sleep 30', environment: environment);
      },
    );
    addTearDown(() async {
      await manager.stop();
      await manager.dispose();
    });
    await manager.start();
    expect(manager.state.phase, TermHelperPhase.running);
    expect(exes, ['systemd-run', '/rt/term-helper']);
  });

  test('starts direct when no systemd-run is available', () async {
    if (Platform.isWindows) return;
    final tmp = await Directory.systemTemp.createTemp('runmyai-term-helper-direct-');
    addTearDown(() => tmp.deleteSync(recursive: true));
    String? seenExe;
    final manager = TermHelperManager(
      helperPath: '/rt/term-helper',
      agentDir: '${tmp.path}/agent',
      scopeAvailable: () => false,
      readyProbe: () async => true,
      starter: (exe, args, {environment, workingDirectory}) async {
        seenExe = exe;
        return _sh('sleep 30', environment: environment);
      },
    );
    addTearDown(() async {
      await manager.stop();
      await manager.dispose();
    });
    await manager.start();
    expect(seenExe, '/rt/term-helper');
    expect(manager.state.phase, TermHelperPhase.running);
    await manager.stop();
    expect(manager.state.phase, TermHelperPhase.stopped);
  });

  test('forceEndRecordedJobs kills recorded cgroups and skips ended or stale entries', () async {
    // (on Windows the helper's Job Objects end everything with the helper itself)
    if (Platform.isWindows) return;
    final tmp = await Directory.systemTemp.createTemp('runmyai-term-force-');
    addTearDown(() => tmp.deleteSync(recursive: true));
    final agentDir = Directory('${tmp.path}/agent')..createSync(recursive: true);
    final cg = Directory('${tmp.path}/cg1')..createSync();
    File('${tmp.path}/cg1/cgroup.kill').writeAsStringSync('');
    File('${agentDir.path}/term-jobs.json').writeAsStringSync(
      [
        '{"jobId":"j1","pid":111,"startTime":5,"cgroupPath":"${cg.path}"}',
        '{"jobId":"j2","ended":true}',
        '{"jobId":"j3","pid":999999,"startTime":5,"sessionId":999999}',
        '',
      ].join('\n'),
    );
    final ended = await forceEndRecordedJobs(agentDir.path);
    expect(ended, 1);
    expect(File('${cg.path}/cgroup.kill').readAsStringSync().trim(), '1');
  });

  test('the 4th crash within an hour stops restarting with an error state', () async {
    final tmp = await Directory.systemTemp.createTemp('runmyai-term-helper-crash-');
    addTearDown(() => tmp.deleteSync(recursive: true));
    var spawns = 0;
    final fixedNow = DateTime(2026, 1, 1, 12);
    final manager = TermHelperManager(
      helperPath: '/rt/term-helper',
      agentDir: '${tmp.path}/agent',
      scopeAvailable: () => false,
      readyProbe: () async => true,
      restartDelay: const Duration(milliseconds: 10),
      clock: () => fixedNow,
      starter: (exe, args, {environment, workingDirectory}) async {
        spawns++;
        return Platform.isWindows ? Process.start('cmd', ['/c', 'exit 7']) : _sh('exit 7', environment: environment);
      },
    );
    addTearDown(() async {
      await manager.stop();
      await manager.dispose();
    });
    final errorState = manager.states.firstWhere((s) => s.phase == TermHelperPhase.error);
    await manager.start();
    await expectLater(errorState.timeout(const Duration(seconds: 20)), completes);
    expect(spawns, 4);
    expect(manager.state.message, contains('4 times'));
  });
}
