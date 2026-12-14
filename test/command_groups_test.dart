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

  test('parseCommandGroups folds append-only add/remove lines', () {
    final text = [
      '{"pid":12,"startTime":34}',
      '{"pid":13,"startTime":56}',
      '{"pid":12,"startTime":null}',
      'junk line',
      '{"pid":14,"startTime":78}',
    ].join('\n');
    expect(parseCommandGroups(text), [
      (pid: 13, startTime: 56),
      (pid: 14, startTime: 78),
    ]);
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
        {'pid': pid, 'startTime': 424242}, // stale start time (reused-pid guard)
        {'pid': 99999999, 'startTime': 1}, // long gone
      ]));
    final ended = await cleanupRecordedCommandGroups(tmp.path);
    expect(ended, 1);
    expect(
      parseCommandGroups(file.readAsStringSync()),
      isEmpty,
      reason: 'handled entries are removed from the record after cleanup',
    );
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
    expect(parseCommandGroups(commandGroupsFile(dir.path).readAsStringSync()), isEmpty);
  });

  test('cleanup asks politely (TERM) first and only KILLs after the grace', () async {
    if (!Platform.isLinux) return;
    final tmp = await Directory.systemTemp.createTemp('runmyai-cmdgroups-term-');
    addTearDown(() => tmp.deleteSync(recursive: true));
    final marker = File('${tmp.path}/termed.txt');
    // Cooperative: exits through its TERM trap, leaving a marker (a KILL
    // would leave none).
    final polite = await startInOwnProcessGroup('/bin/sh', [
      '-c',
      "trap 'echo termed > ${marker.path}; exit 0' TERM; while true; do sleep 0.05; done",
    ]);
    addTearDown(() => polite.kill(ProcessSignal.sigkill));
    // Stubborn: ignores TERM, only KILL ends it (after the grace).
    final stubborn = await startInOwnProcessGroup('/bin/sh', [
      '-c',
      "trap '' TERM; while true; do sleep 0.05; done",
    ]);
    addTearDown(() => stubborn.kill(ProcessSignal.sigkill));
    final file = commandGroupsFile(tmp.path)
      ..writeAsStringSync(
        [
          '{"pid":${polite.pid},"startTime":${readProcessStartTime(polite.pid)}}',
          '{"pid":${stubborn.pid},"startTime":${readProcessStartTime(stubborn.pid)}}',
        ].join('\n'),
      );
    final watch = Stopwatch()..start();
    final ended = await cleanupRecordedCommandGroups(tmp.path);
    watch.stop();
    expect(ended, 2);
    expect(marker.readAsStringSync(), contains('termed'), reason: 'the cooperative command got TERM, not KILL');
    expect(parseCommandGroups(file.readAsStringSync()), isEmpty);
    for (final p in [polite, stubborn]) {
      var gone = false;
      for (var i = 0; i < 50 && !gone; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
        gone = (await Process.run('/bin/kill', ['-0', '${p.pid}'])).exitCode != 0;
      }
      expect(gone, isTrue, reason: 'pid ${p.pid} ended');
    }
    expect(watch.elapsed, greaterThanOrEqualTo(const Duration(milliseconds: 400)), reason: 'KILL waited out the TERM grace');
  });

  test('cleanup keeps entries recorded while it runs', () async {
    if (!Platform.isLinux) return;
    final tmp = await Directory.systemTemp.createTemp('runmyai-cmdgroups-race-');
    addTearDown(() => tmp.deleteSync(recursive: true));
    final first = await startInOwnProcessGroup('/bin/sh', ['-c', 'sleep 30']);
    final second = await startInOwnProcessGroup('/bin/sh', ['-c', 'sleep 30']);
    addTearDown(() => second.kill(ProcessSignal.sigkill));
    final file = commandGroupsFile(tmp.path)
      ..writeAsStringSync(
        jsonEncode([
          {'pid': first.pid, 'startTime': readProcessStartTime(first.pid)},
        ]),
      );
    // Start cleanup, then (before it finishes) another writer records a new
    // command — the harness recording while the app cleans up after its exit.
    final cleaning = cleanupRecordedCommandGroups(tmp.path);
    file.writeAsStringSync(
      '\n${jsonEncode({'pid': second.pid, 'startTime': readProcessStartTime(second.pid)})}\n',
      mode: FileMode.append,
    );
    expect(await cleaning, 1);
    expect(parseCommandGroups(file.readAsStringSync()), [
      (pid: second.pid, startTime: readProcessStartTime(second.pid)),
    ]);
    expect((await Process.run('/bin/kill', ['-0', '${second.pid}'])).exitCode, 0, reason: 'second command untouched');
    // A later cleanup ends it.
    expect(await cleanupRecordedCommandGroups(tmp.path), 1);
    expect(parseCommandGroups(file.readAsStringSync()), isEmpty);
  });
}
