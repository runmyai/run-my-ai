// The detached command-group record: the app ends recorded groups when the harness exits for any reason
// and again at startup (leftovers from an app crash), guarding against reused pids by start time.
// Run: flutter test test/command_groups_test.dart
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:runmyai/harness/command_groups.dart';
import 'package:runmyai/harness/harness_process.dart';

void main() {
  test('parseCommandGroups reads valid records and ignores junk', () {
    expect(
      parseCommandGroups('[{"pid":12,"startTime":34},{"pid":"x"}]'),
      [(pid: 12, startTime: 34)],
    );
    expect(parseCommandGroups('not json'), isEmpty);
    expect(parseCommandGroups('{"pid":1}'), isEmpty);
  });

  test('readProcessStartTime and isSameProcess against the real /proc', () {
    if (!Platform.isLinux) return;
    final mine = readProcessStartTime(pid);
    expect(mine, isNotNull);
    expect(isSameProcess(pid, mine!), isTrue);
    expect(isSameProcess(pid, mine + 1), isFalse);
    expect(readProcessStartTime(99999999), isNull);
  });

  test('cleanup ends only groups that are still the recorded process', () async {
    if (!Platform.isLinux) return;
    final tmp = await Directory.systemTemp.createTemp('runmyai-cmdgroups-');
    addTearDown(() => tmp.deleteSync(recursive: true));
    final sleeper = await startInOwnProcessGroup('/bin/sh', ['-c', 'sleep 30']);
    addTearDown(() => sleeper.kill(ProcessSignal.sigkill));
    final file = commandGroupsFile(tmp.path)
      ..writeAsStringSync(jsonEncode([
        {'pid': sleeper.pid, 'startTime': readProcessStartTime(sleeper.pid)},
        {'pid': sleeper.pid, 'startTime': 424242}, // stale start time (reused-pid guard)
        {'pid': 99999999, 'startTime': 1}, // long gone
      ]));
    final ended = await cleanupRecordedCommandGroups(tmp.path);
    expect(ended, 1);
    expect(file.existsSync(), isFalse, reason: 'the record is cleared after cleanup');
    var gone = false;
    for (var i = 0; i < 50 && !gone; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
      gone = (await Process.run('/bin/kill', ['-0', '${sleeper.pid}'])).exitCode != 0;
    }
    expect(gone, isTrue);
  });

  test('the manager ends recorded groups when the harness process exits', () async {
    if (!Platform.isLinux) return;
    final tmp = await Directory.systemTemp.createTemp('runmyai-cmdgroups-mgr-');
    addTearDown(() => tmp.deleteSync(recursive: true));
    final sleeper = await startInOwnProcessGroup('/bin/sh', ['-c', 'sleep 30']);
    addTearDown(() => sleeper.kill(ProcessSignal.sigkill));
    final agentDir = '${tmp.path}/agent'..replaceAll('', '');
    final dir = Directory(agentDir)..createSync(recursive: true);
    commandGroupsFile(dir.path).writeAsStringSync(
      jsonEncode([
        {'pid': sleeper.pid, 'startTime': readProcessStartTime(sleeper.pid)},
      ]),
    );
    final manager = HarnessManager(
      bundleCli: 'unused-cli.js',
      nodePath: 'node',
      agentDir: dir.path,
      homeDir: '${tmp.path}/home',
      restartDelay: const Duration(milliseconds: 10),
      readyTimeout: const Duration(milliseconds: 200),
      starter: (exe, args, {environment, workingDirectory}) =>
          Process.start('/bin/sh', ['-c', 'exit 3'], environment: environment),
    );
    addTearDown(() async {
      await manager.stop();
      await manager.dispose();
    });
    await manager.start();
    // The harness exits at once; the recorded sleeper must be cleaned up.
    var gone = false;
    for (var i = 0; i < 100 && !gone; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
      gone = (await Process.run('/bin/kill', ['-0', '${sleeper.pid}'])).exitCode != 0;
    }
    expect(gone, isTrue, reason: 'recorded group ended on harness exit');
    expect(commandGroupsFile(dir.path).existsSync(), isFalse);
  });
}
