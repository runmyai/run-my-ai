@TestOn('linux || windows')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:runmyai/cli/channel.dart';
import 'package:runmyai/cli/client.dart';
import 'package:runmyai/cli/lock.dart';
import 'package:runmyai/cli/service.dart';
import 'package:runmyai/data/storage.dart';
import 'package:runmyai/serve_net/serve_session.dart';
import 'store_models.dart';

void main() {
  test('a folder named from the terminal is sent whole; other words stay as typed', () {
    final here = Directory.current.path, sep = Platform.pathSeparator;
    expect(absoluteFolders('settings', ['models-folder', 'my', 'models']), ['models-folder', '$here${sep}my models']);
    expect(absoluteFolders('settings', ['models-folder', '..${sep}m$sep']), ['models-folder', '${Directory.current.parent.path}${sep}m']);
    expect(absoluteFolders('settings', ['read-models-from', 'add', 'm']), ['read-models-from', 'add', '$here${sep}m']);
    expect(absoluteFolders('settings', ['models-folder', '$here${sep}x']), ['models-folder', '$here${sep}x']);
    for (final same in [['engine-folder', 'default'], ['share-usage-data', 'off'], ['models-folder'], <String>[]]) {
      expect(absoluteFolders('settings', same), same);
    }
    expect(absoluteFolders('download', ['qwen']), ['qwen']);
  });

  setUp(useTestStoreModels);
  test('the command-line program never needs the window kit: nothing it imports reaches Flutter', () {
    final seen = <String>{};
    final bad = <String>[];
    void walk(String file, List<String> chain) {
      final path = file.replaceAll(r'\', '/');
      if (!seen.add(path)) return;
      for (final m in RegExp(
        r"^(?:import|export) '([^']+)'",
        multiLine: true,
      ).allMatches(File(path).readAsStringSync())) {
        final target = m[1]!;
        if (RegExp(r'^package:(flutter|flutter_riverpod|path_provider|window_manager)/|^dart:ui').hasMatch(target)) {
          bad.add('${[...chain, path].join(' -> ')} :: $target');
        } else if (target.startsWith('package:runmyai/')) {
          walk('lib/${target.substring('package:runmyai/'.length)}', [...chain, path]);
        } else if (!target.startsWith('dart:') && !target.startsWith('package:')) {
          walk(File(path).parent.uri.resolve(target).toFilePath(), [...chain, path]);
        }
      }
    }

    walk('bin/runmyai.dart', []);
    expect(bad, isEmpty);
    expect(seen, contains('lib/serve_net/serve_session.dart'), reason: 'the hosting code is the shared one');
  });

  test("the data folder's claim: taken by one at a time, seen by the other with who holds it, and let go when the "
      'holder ends however it ends', () async {
    final dir = Directory.systemTemp.createTempSync('runmyai-lock-');
    addTearDown(() => dir.deleteSync(recursive: true));
    expect(DataLock.holder(dir), isNull);
    // Another process holds it (the same kind of lock Dart takes), as the command line's background part would.
    final holder = File('${dir.path}/holder.dart')
      ..writeAsStringSync("""
import 'dart:io';
void main(List<String> files) {
  final file = File(files[0]).openSync(mode: FileMode.append)..lockSync(FileLock.exclusive);
  File(files[1]).writeAsStringSync('{"holder":"cli","pid":1}');
  print('held');
  sleep(const Duration(minutes: 1));
  file.closeSync();
}
""");
    final other = await Process.start(_dart, [holder.path, '${dir.path}/running.lock', '${dir.path}/running.json']);
    await other.stdout.transform(utf8.decoder).firstWhere((l) => l.contains('held'));
    expect(DataLock.holder(dir), Holder.cli);
    expect(DataLock.take(dir, Holder.app), isNull);
    other.kill(ProcessSignal.sigkill); // ended without letting go
    await other.exitCode;
    expect(DataLock.holder(dir), isNull);
    final mine = DataLock.take(dir, Holder.app);
    expect(mine, isNotNull);
    mine!.release();
  });

  test('the socket file is in the data folder, or, for a path too long for a socket, in the runtime folder', () {
    expect(
      socketPath(Directory('/home/u/.local/share/com.runmyai.runmyai'), const {}),
      '/home/u/.local/share/com.runmyai.runmyai/cli.sock',
    );
    final long = Directory('/${'x' * 120}');
    final path = socketPath(long, const {'XDG_RUNTIME_DIR': '/run/user/1000'});
    expect(path, startsWith('/run/user/1000/runmyai-'));
    expect(path, endsWith('.sock'));
    expect(socketPath(long, const {}), startsWith('/tmp/runmyai-'));
  }, skip: Platform.isWindows);

  test('on Windows it is a pipe named after the data folder, however its path is written', () {
    final path = socketPath(Directory(r'C:\Data'), const {});
    expect(path, matches(RegExp(r'^\\\\\.\\pipe\\runmyai-cli-[0-9a-f]{16}$')));
    expect(socketPath(Directory('c:/data'), const {}), path);
    expect(socketPath(Directory(r'C:\other'), const {}), isNot(path));
  }, skip: !Platform.isWindows);

  test('the words a command is given: who can connect, connection, port and context as options; unknown ones said', () {
    final full = parseCliArgs(['host', 'qwen', '--internet', '--connection', 'manual', '--port', '8443']);
    expect(full.args, ['host', 'qwen']);
    expect(full.options, {'reach': 'internet', 'connection': 'manual', 'port': '8443'});
    expect(full.bad, isNull);
    expect(parseCliArgs(['host', '--network']).options, {'reach': 'network'});
    expect(parseCliArgs(['setup', '--yes']).options, {'yes': 'true'});
    expect(parseCliArgs(['host', '--port']).bad, '--port needs a value.');
    expect(parseCliArgs(['host', '--connection', 'wifi']).bad, '--connection is automatic, ipv4, ipv6 or manual.');
    expect(parseCliArgs(['host', '--fast']).bad, 'Unknown option: --fast');
  });

  test("admin steps: pkexec's command and firewalld's changes run with sudo at the terminal; what comes back reads as "
      'pkexec and firewall-cmd say it', () {
    expect(CliService.adminCommand('pkexec', ['sh', '-c', 'x']), ['sh', '-c', 'x']);
    expect(CliService.adminCommand('firewall-cmd', ['--zone=public', '--add-port=8080/tcp']), [
      'firewall-cmd',
      '--zone=public',
      '--add-port=8080/tcp',
    ]);
    expect(
      CliService.adminCommand('firewall-cmd', ['--query-port=8080/tcp']),
      isNull,
      reason: 'reading needs no admin',
    );
    expect(CliService.adminCommand('firewall-cmd', ['--state']), isNull);
    expect(CliService.adminCommand('nvidia-smi', []), isNull);
    expect(
      [
        for (final c in [0, 126, 127, 1]) CliService.adminExit('pkexec', c),
      ],
      [0, 126, 127, 1],
    );
    expect(
      [
        for (final c in [0, 126, 127, 1]) CliService.adminExit('firewall-cmd', c),
      ],
      [0, 253, 253, 1],
    );
  });

  group('the background part', () {
    late Directory dir;
    late CliService service;
    late Future<void> running;
    late String socket;

    setUp(() async {
      dir = Directory.systemTemp.createTempSync('runmyai-cli-');
      final models = Directory('${dir.path}/main/models')..createSync(recursive: true);
      File('${dir.path}/folders.json').writeAsStringSync(
        jsonEncode({
          'main': '${dir.path}/main',
          'models': models.path,
          'readFrom': [],
          'chats': '${dir.path}/main/chats',
          'cache': '${dir.path}/main/cache',
        }),
      );
      socket = socketPath(dir, const {});
      service = CliService(Storage(dir), idleAfter: const Duration(milliseconds: 300));
      running = service.run(socket);
      Channel? up;
      while ((up = await Channel.connect(socket)) == null) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      await up!.close();
    });

    tearDown(() async {
      await service.stop();
      await running;
      dir.deleteSync(recursive: true);
    });

    /// What [command] answers: its lines, its error lines and its exit code.
    Future<({List<String> lines, List<String> errors, int code})> ask(
      String command, [
      List<String> args = const [],
      Map<String, String> options = const {},
    ]) async {
      final channel = (await Channel.connect(socket))!;
      final lines = <String>[], errors = <String>[];
      final ended = Completer<int>();
      final sub = channel.messages.listen((m) {
        switch (m['t']) {
          case 'line':
            lines.add('${m['text']}');
          case 'error':
            errors.add('${m['text']}');
          case 'end':
            ended.complete((m['code'] as num).toInt());
        }
      });
      channel.send({'t': 'do', 'cmd': command, 'args': args, 'options': options});
      final code = await ended.future.timeout(const Duration(seconds: 10));
      await sub.cancel();
      await channel.close();
      return (lines: lines, errors: errors, code: code);
    }

    test('lists the models, keys, devices and settings; keys are made, limited, renamed and deleted, and saved where '
        'the app reads them', () async {
      final models = await ask('models');
      expect(models.lines.map((l) => l.split(' ').first), ['ling', 'flint', 'qwen']);
      expect(models.lines.every((l) => l.endsWith('not downloaded')), isTrue);

      final made = await ask('keys', ['new', 'Phone']);
      expect(made.lines.single, startsWith('Phone: '));
      final key = made.lines.single.substring('Phone: '.length);
      expect((await ask('keys', ['show', 'phone'])).lines, [key], reason: 'names are matched without case');
      expect((await ask('keys', ['limit', 'Phone', 'max-output', '4000'])).lines, ['Phone: max-output 4000.']);
      expect((await ask('keys', ['new-devices', 'Phone', 'ask'])).code, 0);
      final saved = ServeSetup.load(Storage(dir)).setup.keys.firstWhere((k) => k.name == 'Phone');
      expect((saved.key, saved.longestReply, saved.newDevices.name), (key, 4000, 'ask'));
      final list = await ask('keys');
      expect(list.lines.join('\n'), contains('Phone: on, ${key.substring(0, 8)}…'));
      expect(list.lines.join('\n'), isNot(contains(key)), reason: 'a whole key is shown only when asked for');

      expect((await ask('keys', ['rename', 'Phone', 'Tablet'])).code, 0);
      expect((await ask('keys', ['delete', 'Tablet'])).code, 0);
      final last = await ask('keys', ['delete', 'Main']);
      expect(
        (last.code, last.errors.single),
        (1, 'The last key cannot be deleted. Make another first: runmyai keys new'),
      );
      expect(
        (await ask('keys', ['limit', 'Main', 'per-hour', '0'])).errors.single,
        'A limit is a whole number from 1, or none.',
      );

      expect((await ask('devices')).lines, ['Nobody is using it now.']);
      expect((await ask('devices', ['allow', '1'])).code, 1);

      final settings = await ask('settings');
      expect(settings.lines.first, 'context-length    65,536 tokens');
      expect(
        (await ask('settings', ['context-length', '32k'])).lines.single,
        startsWith('Context length: 32,768 tokens'),
      );
      expect(Storage(dir).readLibrary().contextLength, 32768);
      expect(
        (await ask('settings', ['context-length', '4096'])).lines.single,
        startsWith('Context length: 32,768 tokens'),
        reason: 'a saved length below 32k reads as 32k',
      );
      expect(Storage(dir).readLibrary().contextLength, 32768);
      expect((await ask('settings', ['share-usage-data', 'maybe'])).code, 1);
      expect(settings.lines, contains('share-crash-reports    off'), reason: 'off until switched on');
      expect((await ask('settings', ['share-crash-reports', 'on'])).lines.single, 'share-crash-reports is on.');
      expect(Storage(dir).readPrefs().sharing.single.name, 'crashes');
      expect((await ask('settings', ['share-crash-reports', 'off'])).code, 0);
      expect(Storage(dir).readPrefs().sharing, isEmpty);
      final told = Directory('${dir.path}/sharing/waiting').listSync().single as File;
      final check = (jsonDecode(told.readAsStringSync()) as Map)['fields'] as Map;
      expect((check['opened'], check['used7'], check.containsKey('id')), ('terminal', 1, false), reason: 'counted without anything on');
      expect(
        (await ask('settings', ['nope'])).errors.single,
        'Unknown setting: nope. See them with: runmyai settings help',
      );
    });

    test('names a model it does not have, a model not downloaded, and an unknown command', () async {
      expect(
        (await ask('download', ['nosuch'])).errors.single,
        'No model is called "nosuch". Models: ling, flint, qwen.',
      );
      final host = await ask('host', ['qwen']);
      expect(host.errors.single, "Qwen3.8 Flash Next isn't downloaded. Download it with: runmyai download qwen");
      expect((await ask('frob')).errors.single, 'Unknown command: frob');
      expect((await ask('stop')).lines, ['Not hosting.']);
    });

    test('a command that goes away in the middle of its answer (a closed terminal, a reader that stopped) never ends '
        'the background part', () async {
      for (var i = 0; i < 5; i++) {
        final gone = (await Channel.connect(socket))!;
        gone.send({'t': 'do', 'cmd': 'models'});
        await gone.close();
      }
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect((await ask('models')).lines, hasLength(3));
    });

    test('ends by itself when nobody is connected and it has nothing to do', () async {
      await ask('status');
      await running.timeout(const Duration(seconds: 5));
      expect(await Channel.connect(socket), isNull, reason: 'nobody answers there any more');
      expect(File('${dir.path}/cli.sock').existsSync(), isFalse, reason: 'its socket file is removed');
    });
  });
}

/// The Dart program of the Flutter that runs the tests.
final _dart = () {
  final root = Platform.environment['FLUTTER_ROOT'];
  return root == null ? 'dart' : '$root/bin/cache/dart-sdk/bin/dart${Platform.isWindows ? '.exe' : ''}';
}();
