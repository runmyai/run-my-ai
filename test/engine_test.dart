// The engine connection without a model: reading its flags and its reply stream, the watcher that closes the engine
// with the app, and a failed reply written again.
// Run: flutter test test/engine_test.dart
import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart' hide EnginePhase;
import 'package:runmyai/backend/backend.dart';
import 'package:runmyai/backend/engine_backend.dart';
import 'package:runmyai/data/attachments.dart';
import 'package:runmyai/data/chat_store.dart';
import 'package:runmyai/data/models.dart';
import 'package:runmyai/data/storage.dart';
import 'package:runmyai/engine/chat_stream.dart';
import 'package:runmyai/engine/commands.dart';
import 'package:runmyai/engine/context_fit.dart';
import 'package:runmyai/engine/engine_flags.dart';
import 'package:runmyai/engine/engine_process.dart';
import 'package:runmyai/engine/live_speed.dart';
import 'package:runmyai/state/chats.dart';
import 'package:runmyai/state/profiles.dart';
import 'package:runmyai/harness/harness_chat_client.dart';
import 'package:runmyai/state/providers.dart';

import 'fake_harness_client.dart';
import 'store_models.dart';

/// A stand-in engine that runs until it is stopped. Windows has no /bin/sh, so there it is PowerShell sleeping.
const _sleeper = ['/bin/sh', '-c', 'exec sleep 300'];
const _sleeperWindows = ['powershell', '-NoProfile', '-Command', 'Start-Sleep -Seconds 300'];
List<String> get _longRunning => Platform.isWindows ? _sleeperWindows : _sleeper;

/// Catalog/profile answers for the failed-reply test (its replies go through _FlakyClient).
class _Backend implements Backend {
  @override
  Stream<ReplyEvent> reply({
    required String chatId,
    required ModelFile model,
    required List<ChatMessage> messages,
    required EngineRun run,
    bool thinking = false,
    String? effort,
    int? maxTokens,
  }) =>
      throw StateError('the direct engine reply path must not be used');

  @override
  Map<int, String> autoCommands(ModelFile file) => const {defaultContextLength: '-c $defaultContextLength'};
  @override
  int maxContext(ModelFile file) => defaultContextLength;
  @override
  Future<List<CatalogModel>> loadCatalog() async => const [];
  @override
  Stream<double> download(ModelFile file) => const Stream.empty();
  @override
  Future<void> deleteDownload(ModelFile file) async {}
}

/// First a reply that fails partway, then one that works.
class _FlakyClient extends FakeHarnessClient {
  var calls = 0;

  @override
  Stream<ReplyEvent> retry(String entryId) {
    retryEntryIds.add(entryId);
    entryCount += 1;
    final reply = StreamController<ReplyEvent>();
    replies.add(reply);
    reply
      ..add(const ReplyText('all of it'))
      ..add(const ReplySpeed(live: 40, average: 30))
      ..add(const ReplySpeed(average: 31.5));
    unawaited(reply.close());
    return reply.stream;
  }

  @override
  Stream<ReplyEvent> sendPrompt({required String message, List<HarnessPromptPart>? content, List<ChatAttachment> attachments = const [], String? atEntryId}) {
    promptTexts.add(message);
    entryCount += 2;
    final reply = StreamController<ReplyEvent>();
    replies.add(reply);
    if (calls++ == 0) {
      reply
        ..add(const ReplyThinking('hmm'))
        ..add(const ReplyText('part of it'));
      scheduleMicrotask(
          () => reply.addError(const EngineFailure('The engine stopped unexpectedly.', log: ['last line'])));
    } else {
      reply.add(const ReplyText('all of it'));
      unawaited(reply.close());
    }
    return reply.stream;
  }
}

void main() {
  setUp(useTestStoreModels);
  group('flags', () {
    test('leading NAME=value words are the environment, the rest are arguments; quotes keep spaces', () {
      final flags = EngineFlags.parse('A=1 B="two words"  -c 65536 --name "x y" --empty \'\'');
      expect(flags.environment, {'A': '1', 'B': 'two words'});
      expect(flags.arguments, ['-c', '65536', '--name', 'x y', '--empty', '']);
    });

    test('a NAME=value after the first argument stays an argument', () {
      expect(EngineFlags.parse('-c 1 A=1').environment, isEmpty);
    });

    test('the commands the models start with leave out what the app supplies', () {
      expect(autoContextLengths, [32768, 65536, 100000, 131072, 200000, 262144, 350000, 524288, 750000, 1048576]);
      for (final length in autoContextLengths) {
        final flags = EngineFlags.parse(autoCommand(length, vramFree: '512MiB', elastic: true));
        expect(flags.environment, isEmpty);
        expect(flags.arguments[flags.arguments.indexOf('-c') + 1], '$length');
        expect(flags.arguments[flags.arguments.indexOf('--moe-stream') + 1], 'model');
        for (final supplied in ['-m', '--host', '--port', 'systemd-run']) {
          expect(flags.arguments, isNot(contains(supplied)));
        }
      }
    });

    test('the Auto command: short, the engine and the autotuner fill in the rest', () {
      expect(
        autoCommand(8192, vramFree: 'CUDA0=512MiB', elastic: true),
        '-c 8192 -ctk q8_0 -ctv q8_0 --moe-stream model --moe-stream-vram-free CUDA0=512MiB --moe-stream-elastic 1',
      );
      // a built-in GPU's memory is the RAM: fixed memory
      expect(autoCommand(8192, vramFree: 'CUDA0=512MiB'), isNot(contains('elastic')));
      // no card: the CPU, no graphics memory flags; elastic RAM there too
      expect(autoCommand(8192, elastic: true), '-c 8192 -ctk q8_0 -ctv q8_0 --moe-stream model --device none --moe-stream-elastic 1');
      expect(autoCommand(8192), '-c 8192 -ctk q8_0 -ctv q8_0 --moe-stream model --device none');
      expect(autoCommand(4096, vramFree: '1GiB', modelFlags: ['--x {models}/a.bin']), contains('--moe-stream model --x {models}/a.bin '));
    });

    test('the model\'s data files next to it are named to the engine, with a graphics card in use', () {
      bool there(String p) => p == '/m/a.gguf.correction' || p == '/m/a.gguf.vram-experts.json';
      const base = ['-c', '4096', '--moe-stream', 'model'];
      expect(withModelData(base, '/m/a.gguf', exists: there), [
        ...base, '--moe-stream-correction', '/m/a.gguf.correction', '--moe-stream-vram-experts-file', '/m/a.gguf.vram-experts.json',
      ]);
      // only the files that are there (a model without a correction file)
      expect(withModelData(base, '/m/a.gguf', exists: (p) => p.endsWith('.json')), [
        ...base, '--moe-stream-vram-experts-file', '/m/a.gguf.vram-experts.json',
      ]);
      // on the CPU the engine keeps its own default; a flag the command has keeps its file
      expect(withModelData([...base, '--device', 'none'], '/m/a.gguf', exists: there), [...base, '--device', 'none']);
      expect(
        withModelData([...base, '--moe-stream-correction', '/m/other.correction'], '/m/a.gguf', exists: there),
        [...base, '--moe-stream-correction', '/m/other.correction', '--moe-stream-vram-experts-file', '/m/a.gguf.vram-experts.json'],
      );
      // the word `model` still gets the file; a command that does not stream is left alone
      expect(withModelData(['--moe-stream', 'model', '--moe-stream-correction', 'model', '--device', 'none'], '/m/a.gguf', exists: there),
          ['--moe-stream', 'model', '--moe-stream-correction', '/m/a.gguf.correction', '--device', 'none']);
      expect(withModelData(['-c', '4096'], '/m/a.gguf', exists: there), ['-c', '4096']);
    });
  });

  group('context', () {
    ChatMessage user(String t) => ChatMessage(Role.user, t);
    ChatMessage bot(String t) => ChatMessage(Role.assistant, t);

    test('the closest length the model can run with', () {
      const options = [4096, 65536, 131072];
      expect(closestContext(options, 65536), 65536);
      expect(closestContext(options, 262144), 131072, reason: 'drops to what the model supports');
      expect(closestContext(options, 16384), 4096);
      expect(closestContext(const [65536, 131072], 4096), 65536, reason: 'nothing below: the smallest');
    });

    test('messages that fit are all sent', () {
      final messages = [user('a'), bot('b'), user('c')];
      expect(ContextFit.toDrop(messages, [10, 10, 10], 1000), 0);
      expect(ContextFit.surelyFits(messages, 1000), isTrue);
    });

    test('short of room: the oldest go, down to the target, and it starts with a user message', () {
      final messages = [user('1'), bot('2'), user('3'), bot('4'), user('5')];
      // 5 x 300 tokens + the marks = 1540; room for 875; target 750.
      expect(ContextFit.toDrop(messages, [300, 300, 300, 300, 300], 1000), 4);
      // A cost that fits after two messages: starts on the user message at place 2.
      expect(ContextFit.toDrop(messages, [500, 500, 100, 100, 100], 1000), 2);
      // After dropping one reaches the target, but place 1 is a reply: the next user message.
      expect(ContextFit.toDrop(messages, [900, 100, 100, 100, 100], 1000), 2);
    });

    test('the last message always stays', () {
      expect(ContextFit.toDrop([user('a'), bot('b'), user('c')], [10, 10, 5000], 1000), 2);
    });

    test('a long text is not sure to fit', () {
      expect(ContextFit.surelyFits([user('x' * 400)], 1000), isFalse);
    });
  });

  group('reply stream', () {
    List<String> names(List<ReplyEvent> events) => [
      for (final e in events)
        switch (e) {
          ReplyText(:final text) => 'text:$text',
          ReplyThinking(:final text) => 'think:$text',
          _ => '?',
        },
    ];

    test('thinking and text are told apart; the end is seen', () {
      final reader = ChatStreamReader();
      expect(names(reader.read('data: {"choices":[{"delta":{"reasoning_content":"a"}}]}')), ['think:a']);
      expect(names(reader.read('data: {"choices":[{"delta":{"content":"b"}}]}')), ['text:b']);
      expect(reader.finished, isFalse);
      expect(reader.read('data: [DONE]'), isEmpty);
      expect(reader.finished, isTrue);
    });

    test('other lines say nothing; a finish reason is the end too', () {
      final reader = ChatStreamReader();
      expect(reader.read(''), isEmpty);
      expect(reader.read(': keep-alive'), isEmpty);
      expect(reader.read('data: {"choices":[{"delta":{},"finish_reason":"stop"}]}'), isEmpty);
      expect(reader.finished, isTrue);
    });

    test('the engine\'s count and average are kept from its timings', () {
      final reader = ChatStreamReader();
      reader.read('data: {"choices":[{"delta":{"content":"a"}}],"timings":{"predicted_n":7,"predicted_per_second":41.5}}');
      expect((reader.written, reader.average), (7, 41.5));
    });

    test("the engine's own error message comes through", () {
      final reader = ChatStreamReader();
      expect(
        () => reader.read('data: {"error":{"message":"too long"}}'),
        throwsA(isA<FormatException>().having((e) => e.message, 'message', 'too long')),
      );
      expect(
        () => reader.read('error: {"message":"also bad"}'),
        throwsA(isA<FormatException>().having((e) => e.message, 'message', 'also bad')),
      );
    });
  });

  group('live speed', () {
    Duration ms(int n) => Duration(milliseconds: n);

    test('the tokens of the last half second; nothing to show before two arrivals', () {
      final speed = LiveSpeed();
      expect(speed.tick(ms(100)), isNull);
      speed.add(ms(100), 1);
      expect(speed.tick(ms(200)), isNull);
      for (var i = 2; i <= 21; i++) {
        speed.add(ms(i * 100), i * 5);
      }
      expect(speed.tick(ms(2100)), closeTo(50, 0.01));
    });

    test('a new high shows at once and is held; then a dip shows', () {
      final speed = LiveSpeed();
      for (var i = 1; i <= 20; i++) {
        speed.add(ms(i * 100), i * 5);
      }
      expect(speed.tick(ms(2000)), closeTo(50, 0.01));
      expect(speed.tick(ms(2100)), isNull, reason: 'slower, but the high is held');
      expect(speed.tick(ms(3000)), closeTo(0, 0.01), reason: 'the hold is over: nothing arrived in the last half second');
    });

    test('a count that does not grow is not an arrival', () {
      final speed = LiveSpeed()
        ..add(ms(100), 10)
        ..add(ms(200), 10);
      expect(speed.tick(ms(300)), isNull);
    });
  });

  group('the engine closes with the app', () {
    // [script] for /bin/sh; [windows] the same behaviour as a command line for Windows, which has no /bin/sh.
    Future<EngineProcess> start(String script, List<String> windows) => EngineProcess.start(
      command: Platform.isWindows ? windows : ['/bin/sh', '-c', script],
      modelId: 'm',
      port: 1,
    );

    test('its pipe closing stops it (what happens when the app ends in any way)', () async {
      final engine = await start('exec sleep 300', _sleeperWindows);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(engine.running, isTrue);
      await engine.stop().timeout(const Duration(seconds: 4));
      expect(engine.running, isFalse);
    });

    // Windows has no polite stop to ignore (stop ends the process there), so the stand-in only has to run until stopped.
    test('one that ignores the polite stop is stopped by force', () async {
      final engine = await start("trap '' TERM; while :; do sleep 1; done", _sleeperWindows);
      await Future<void>.delayed(const Duration(milliseconds: 300));
      await engine.stop().timeout(const Duration(seconds: 9));
      expect(engine.running, isFalse);
    }, timeout: const Timeout(Duration(seconds: 15)));

    test('Windows: an engine that ends with its input is not killed; one that does not end is', () async {
      const readAll = r'[Console]::In.ReadToEnd() > $null; exit 7';
      final polite = await start('', ['powershell', '-NoProfile', '-Command', readAll, '#', EngineProcess.exitWithInputFlag]);
      await polite.stop();
      expect(await polite.exited, 7, reason: 'its own end');
      final deaf = await start('', [..._sleeperWindows, '&', 'rem', EngineProcess.exitWithInputFlag]);
      await deaf.stop().timeout(const Duration(seconds: 9));
      expect(deaf.running, isFalse);
    }, timeout: const Timeout(Duration(seconds: 25)), skip: !Platform.isWindows);

    // A stand-in that freezes the watcher beside it (so nothing stops it from there) and ignores the polite stop.
    test('one the watcher cannot stop is stopped by the app after the grace', () async {
      final engine = await start(
        r"trap '' TERM; for p in $(pgrep -P $PPID); do [ $p != $$ ] && kill -STOP $p; done; echo $$; while :; do sleep 1; done",
        _sleeperWindows,
      );
      while (engine.log.isEmpty) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      final pid = engine.log.first;
      await engine.stop().timeout(const Duration(seconds: 12));
      expect(engine.running, isFalse);
      // (It may stay a moment as an ended process until it is collected.)
      var alive = true;
      for (var i = 0; i < 40 && alive; i++) {
        alive = (await Process.run('kill', ['-0', pid])).exitCode == 0 &&
            !(await File('/proc/$pid/stat').readAsString().then((s) => s.contains(') Z '), onError: (Object _) => true));
        if (alive) await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(alive, isFalse, reason: 'the stand-in engine was forced');
    }, timeout: const Timeout(Duration(seconds: 20)), skip: !Platform.isLinux);

    test('its exit code and output come through', () async {
      final engine = await start('echo hello; echo oops >&2; exit 7', ['cmd', '/c', 'echo hello& (echo oops)1>&2& exit /b 7']);
      expect(await engine.exited, 7);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(engine.log, containsAll(['hello', 'oops']));
      expect(engine.lastLines(1), hasLength(1));
    });

    test('one the system kills is named as running out of memory; its own out-of-memory line too', () async {
      if (!Platform.isWindows) {
        final killed = await start(r'kill -KILL $$', const []);
        expect(await killed.exited, 128 + 9);
        expect(engineStopReason(killed.exitCode, killed.log), contains('ran out of memory'));
      }
      final oom = await start('echo "CUDA error: out of memory"; exit 1', ['cmd', '/c', 'echo CUDA error: out of memory& exit /b 1']);
      await expectLater(
        oom.waitUntilReady(),
        throwsA(isA<EngineFailure>().having((e) => e.message, 'message', 'The engine ran out of memory and stopped.')),
      );
      // (its last words may come out of the pipe after its end)
      expect(oom.log, contains('[the engine ended with exit code 1]'), reason: 'the exit code goes into the log a bug report carries');
    });

    test('the reason: out of memory, a crash, or the plain words; the last error line, never an ordinary one', () {
      const ordinary = ['llama_moe_stream: elastic RAM keep-free short by 531 MiB at 259.830 s: covered'];
      expect(engineStopReason(1, ordinary), 'The engine stopped unexpectedly.');
      expect(engineStopReason(1, ordinary, otherwise: 'Stopped while loading.'), 'Stopped while loading.');
      expect(engineStopReason(1, const ['terminate called after throwing an instance of std::bad_alloc']), contains('ran out of memory'));
      if (Platform.isWindows) {
        expect(engineStopReason(0xC0000017, const []), contains('ran out of memory'));
        expect(engineStopReason(-1073741819, const []), 'The engine crashed and stopped.');   // an access violation
        // abort() (a failed assert) as Dart reports it on Windows 10+: 0xC0000409, signed - measured with a real abort()
        expect(engineStopReason(-1073740791, const []), 'The engine crashed and stopped.');
        // the out-of-memory line wins over the abort that follows it
        expect(engineStopReason(-1073740791, const ['moe-stream: out of memory: the computer\'s memory (RAM + page file) is used up']),
            contains('ran out of memory'));
      } else {
        expect(engineStopReason(128 + 11, const []), 'The engine crashed and stopped.');
        expect(engineStopReason(128 + 15, const []), 'The engine stopped unexpectedly.', reason: 'a polite stop is no crash');
      }
      expect(engineErrorLine(ordinary), isNull);
      expect(engineErrorLine(const ['llama_moe_stream: reads 4211, 0 failed reads']), isNull);
      expect(engineErrorLine(const ['GGML_ASSERT(x) failed', 'loading', 'done']), 'GGML_ASSERT(x) failed');
      expect(engineErrorLine(const ['error: model not found', 'Assertion failed']), 'Assertion failed');
    });

    test('waiting for one that ends says it stopped, with its last lines', () async {
      final engine = await start('echo bad flag; exit 1', ['cmd', '/c', 'echo bad flag& exit /b 1']);
      await expectLater(
        engine.waitUntilReady(),
        throwsA(isA<EngineFailure>().having((e) => e.log, 'log', contains('bad flag'))),
      );
    });
  });

  group('which engine a chat may use', () {
    Future<EngineProcess> start(EngineRun run) => EngineProcess.start(
      command: _longRunning,
      modelId: 'm',
      contextLength: run.contextLength,
      port: 1,
      startedWith: EngineBackend.startedWith(run),
    );

    test('only one started with the same model, length, flags and memory cap', () async {
      const run = EngineRun(flags: '-c 4096 --a', contextLength: 4096, memoryCapGiB: 20);
      final engine = await start(run);
      addTearDown(engine.stop);
      expect(EngineBackend.isRunning(engine, 'm', run), isTrue);
      // Another KV cache share restarts only a model that keeps its cache partly on the drive.
      const shared = EngineRun(flags: '-c 4096 --a', contextLength: 4096, memoryCapGiB: 20, kvCardShare: 50);
      expect(EngineBackend.isRunning(engine, 'm', shared), isTrue);
      expect(EngineBackend.isRunning(engine, 'm', shared, kvStore: true), isFalse);
      expect(EngineBackend.isRunning(null, 'm', run), isFalse);
      expect(EngineBackend.isRunning(engine, 'other', run), isFalse);
      // A benchmark's test flags left running are not a chat's profile.
      expect(EngineBackend.isRunning(engine, 'm', const EngineRun(flags: '-c 4096 --b', contextLength: 4096, memoryCapGiB: 20)), isFalse);
      expect(EngineBackend.isRunning(engine, 'm', const EngineRun(flags: '-c 4096 --a', contextLength: 4096, memoryCapGiB: 12)), isFalse);
      expect(EngineBackend.isRunning(engine, 'm', const EngineRun(flags: '-c 4096 --a', contextLength: 4096)), isFalse);
      expect(EngineBackend.isRunning(engine, 'm', const EngineRun(flags: '-c 8192 --a', contextLength: 8192, memoryCapGiB: 20)), isFalse);
    });

    test('one that has ended is not running', () async {
      const run = EngineRun(flags: '-c 4096', contextLength: 4096);
      final engine = await start(run);
      await engine.stop();
      expect(EngineBackend.isRunning(engine, 'm', run), isFalse);
    });
  });

  test('Stop while the engine loads ends the load, and says nothing went wrong', () async {
    final dir = Directory.systemTemp.createTempSync('runmyai-load-');
    addTearDown(() => dir.deleteSync(recursive: true));
    // An engine that never becomes ready.
    final folder = Directory('${dir.path}/engine')..createSync();
    if (Platform.isWindows) {
      // Windows runs llama-server.exe: a copy of cmd.exe, which ignores the engine's arguments and waits on its open input.
      File('${Platform.environment['SystemRoot']}\\System32\\cmd.exe').copySync('${folder.path}\\llama-server.exe');
    } else {
      final program = File('${folder.path}/llama-server')..writeAsStringSync('#!/bin/sh\nexec sleep 300\n');
      await Process.run('chmod', ['+x', program.path]);
    }
    final storage = Storage(dir)..writePrefs(PrefsData(engineFolder: folder.path));
    final backend = EngineBackend(storage);
    final file = (await backend.loadCatalog()).first.files.first;
    if (!await backend.download(file).first.then((_) => true, onError: (Object _) => false)) {
      markTestSkipped('the model file is not on this computer');
      return;
    }
    const run = EngineRun(flags: '-c 4096', contextLength: 4096);
    final started = backend.startEngine(file, run);
    while (backend.engineState.value.phase != EnginePhase.loading) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    await Future<void>.delayed(const Duration(milliseconds: 500));
    await backend.stopEngine().timeout(const Duration(seconds: 10));
    await started.timeout(const Duration(seconds: 10));
    expect(backend.engineState.value.phase, EnginePhase.stopped);
  });

  test('Stop counts at once while a slow engine still ends; a new start waits for it; Stop calls a waiting start off', () async {
    final dir = Directory.systemTemp.createTempSync('runmyai-slowstop-');
    addTearDown(() => dir.deleteSync(recursive: true));
    // An engine that never becomes ready and ignores the polite stop, so it ends only when forced, seconds later. Each
    // start leaves a line in a file.
    final folder = Directory('${dir.path}/engine')..createSync();
    final program = File('${folder.path}/llama-server')
      ..writeAsStringSync("#!/bin/sh\necho started >> '${dir.path}/starts'\ntrap '' TERM\nwhile :; do sleep 1; done\n");
    await Process.run('chmod', ['+x', program.path]);
    int starts() => File('${dir.path}/starts').existsSync() ? File('${dir.path}/starts').readAsLinesSync().length : 0;
    final storage = Storage(dir)..writePrefs(PrefsData(engineFolder: folder.path));
    final backend = EngineBackend(storage);
    final file = (await backend.loadCatalog()).first.files.first;
    if (!await backend.download(file).first.then((_) => true, onError: (Object _) => false)) {
      markTestSkipped('the model file is not on this computer');
      return;
    }
    const run = EngineRun(flags: '-c 4096', contextLength: 4096);
    Future<void> waitFor(int n) async {
      while (starts() < n) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      await Future<void>.delayed(const Duration(milliseconds: 300));
    }

    unawaited(backend.startEngine(file, run));
    await waitFor(1);
    final clock = Stopwatch()..start();
    var ended = false;
    final ending = backend.stopEngine().then((_) => ended = true);
    expect(backend.engineState.value.phase, EnginePhase.stopped, reason: 'at once, not when the process has ended');

    // A start right away: no new process before the old one has gone.
    final second = backend.startEngine(file, run);
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(starts(), ended ? 2 : 1, reason: 'the second engine starts only once the first has ended');
    await ending.timeout(const Duration(seconds: 15));
    expect(clock.elapsedMilliseconds, greaterThan(1000), reason: 'the stand-in really took its time to end');
    await waitFor(2);

    // Stop the second, start a third while the second still ends, then Stop again: the third is called off.
    final secondEnding = backend.stopEngine();
    final third = backend.startEngine(file, run);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    final lastEnding = backend.stopEngine();
    await Future.wait([second, third, secondEnding, lastEnding]).timeout(const Duration(seconds: 20));
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(starts(), 2, reason: 'no third engine');
    expect(backend.engineState.value.phase, EnginePhase.stopped);

    // Hosting right after a stop waits for the old engine (it may hold the port); Stop hosting meanwhile calls it off.
    unawaited(backend.startEngine(file, run));
    await waitFor(3);
    final hosting = backend.startServing(file, run, port: await EngineProcess.freePort(), alias: 'm', apiKey: 'key-123456');
    await Future<void>.delayed(const Duration(milliseconds: 100));
    unawaited(backend.stopServing());
    await expectLater(hosting.timeout(const Duration(seconds: 20)), throwsA(isA<EngineStopped>()));
    await backend.stopEngine().timeout(const Duration(seconds: 20));
    expect(starts(), 3, reason: 'no engine started for the hosting');
  }, timeout: const Timeout(Duration(seconds: 90)), skip: !Platform.isLinux);

  test('a failed reply keeps what it wrote, and Try again replaces it', () async {
    final dir = Directory.systemTemp.createTempSync('runmyai-engine-');
    final store = await ChatStore.open(dir);
    final client = _FlakyClient();
    final container = ProviderContainer(
      overrides: [
        storageProvider.overrideWithValue(Storage(dir)),
        chatStoreProvider.overrideWithValue(store),
        backendProvider.overrideWithValue(_Backend()),
        harnessChatClientProvider.overrideWithValue(client),
        foldersProvider.overrideWith(() => FakeFolders(dir.path)),
      ],
    );
    addTearDown(() async {
      container.dispose();
      await store.close();
      dir.deleteSync(recursive: true);
    });
    const file = ModelFile(id: 'm/f', quantization: 'q', sizeBytes: 1);
    final chats = container.read(chatsProvider.notifier);
    await Future<void>.delayed(const Duration(milliseconds: 50));

    chats.send('hi', file);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    var state = container.read(chatsProvider);
    expect(state.failure?.message, 'The engine stopped unexpectedly.');
    expect(state.failure?.log, ['last line']);
    expect(state.replyingId, isNull);
    expect(state.open!.messages.last.text, 'part of it');
    expect(state.open!.messages.last.thinking, 'hmm');
    final id = state.openId!;
    expect((await store.messages(id)).last.thinking, 'hmm', reason: 'saved with the message');

    chats.retry();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    state = container.read(chatsProvider);
    expect(state.failure, isNull);
    expect(client.retryEntryIds, ['e1'], reason: 'the part written before is not asked again: the harness retries its entry');
    expect(state.open!.messages.map((m) => m.text), ['hi', 'all of it']);
    expect((await store.messages(id)).map((m) => m.text), ['hi', 'all of it']);
    expect((state.speed?.tokensPerSecond, state.speed?.done, state.speed?.chatId), (31.5, true, id), reason: 'the average');
  });
}
