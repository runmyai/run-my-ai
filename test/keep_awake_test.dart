// The keep-awake gate: refcounted, switchable, and driven by job events.
// Run: flutter test test/keep_awake_test.dart
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:runmyai/harness/harness_process.dart';
import 'package:runmyai/system/keep_awake.dart';

void main() {
  group('KeepAwakeGate', () {
    test('holds the underlying lock from the first acquire to the last release', () async {
      var acquires = 0;
      var releases = 0;
      final gate = KeepAwakeGate(
        acquireImpl: () async {
          acquires++;
          return () async => releases++;
        },
      );
      final release1 = await gate.acquire();
      final release2 = await gate.acquire();
      expect(gate.holds, 2);
      expect(acquires, 1);
      expect(gate.isHeld, isTrue);
      await release1();
      expect(gate.isHeld, isTrue);
      expect(releases, 0);
      await release1(); // idempotent: a second call changes nothing
      expect(gate.holds, 1);
      await release2();
      expect(gate.holds, 0);
      expect(gate.isHeld, isFalse);
      expect(releases, 1);
    });

    test('the switch releases a held lock and blocks new ones until re-enabled', () async {
      var acquires = 0;
      var releases = 0;
      final gate = KeepAwakeGate(
        acquireImpl: () async {
          acquires++;
          return () async => releases++;
        },
      );
      final release = await gate.acquire();
      expect(acquires, 1);
      await gate.setEnabled(false);
      expect(releases, 1);
      expect(gate.isHeld, isFalse);
      expect(gate.holds, 1); // the holder still counts; it just holds nothing
      final release2 = await gate.acquire();
      expect(acquires, 1); // disabled: no underlying lock taken
      await gate.setEnabled(true);
      expect(acquires, 2);
      expect(gate.isHeld, isTrue);
      await release();
      await release2();
      expect(releases, 2);
    });
  });

  test('job started/finished events acquire and release the gate', () async {
    if (Platform.isWindows) return;
    var acquires = 0;
    var releases = 0;
    final gate = KeepAwakeGate(
      acquireImpl: () async {
        acquires++;
        return () async => releases++;
      },
    );
    final tmp = await Directory.systemTemp.createTemp('runmyai-keepawake-');
    addTearDown(() => tmp.deleteSync(recursive: true));
    final manager = HarnessManager(
      bundleCli: 'unused-cli.js',
      nodePath: 'node',
      agentDir: '${tmp.path}/agent',
      homeDir: '${tmp.path}/home',
      starter: (exe, args, {environment, workingDirectory}) => Process.start('/bin/sh', [
        '-c',
        'printf "%s\\n" \'{"id":"harness-boot","type":"response","command":"get_state","success":true,"data":{}}\'; '
            'printf "%s\\n" \'{"type":"job_started","jobId":"j1"}\'; sleep 1; '
            'printf "%s\\n" \'{"type":"job_finished","jobId":"j1"}\'; sleep 30',
      ], environment: environment, workingDirectory: workingDirectory),
    );
    addTearDown(() async {
      await manager.stop();
      await manager.dispose();
    });
    attachJobsToKeepAwake(manager, gate);
    await manager.start();
    // The job starts (gate taken) then finishes (gate released).
    final deadline = DateTime.now().add(const Duration(seconds: 10));
    while (DateTime.now().isBefore(deadline) && releases == 0) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(acquires, 1);
    expect(releases, 1);
    expect(gate.holds, 0);
  });
}
