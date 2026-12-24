// The app's side of what is shared (lib/state/sharing.dart): a model that is loaded, a reply, a crash and a choice that
// is turned off reach the records, and nothing of the user's words or folders is in them.
// Run: flutter test test/sharing_watch_test.dart
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart' hide EnginePhase;
import 'package:runmyai/backend/backend.dart';
import 'package:runmyai/backend/dummy_backend.dart';
import 'package:runmyai/benchmark/hardware.dart';
import 'package:runmyai/data/models.dart';
import 'package:runmyai/data/storage.dart';
import 'package:runmyai/sharing/clean.dart';
import 'package:runmyai/state/about.dart';
import 'package:runmyai/state/prefs.dart';
import 'package:runmyai/state/providers.dart';
import 'package:runmyai/state/sharing.dart';
import 'package:runmyai/system/watch.dart';

class _Engine extends DummyBackend implements EngineControl, EngineInsight {
  final state = Watch(const EngineState(EnginePhase.stopped));
  @override
  Watchable<EngineState> get engineState => state;
  @override
  Future<Map<String, Object?>?> liveStats({bool experts = false}) async => {'layers': 40, 'experts': experts};
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late ProviderContainer container;
  late _Engine engine;
  final model = DummyBackend.catalog.first, file = model.files.first;

  Future<void> settle() => Future<void>.delayed(const Duration(milliseconds: 60));
  List<Map<String, dynamic>> waiting() {
    final folder = Directory('${dir.path}/sharing/waiting');
    return [
      if (folder.existsSync())
        for (final f in folder.listSync().whereType<File>()) jsonDecode(f.readAsStringSync()) as Map<String, dynamic>,
    ];
  }

  Iterable<Map<String, dynamic>> of(String kind) => waiting().where((r) => r['kind'] == kind).map((r) => r['fields'] as Map<String, dynamic>);

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('runmyai-watch-');
    engine = _Engine();
    Storage(dir).writePrefs(PrefsData(sharing: ShareChoice.values.toSet()));
    container = ProviderContainer(
      overrides: [
        storageProvider.overrideWithValue(Storage(dir)),
        backendProvider.overrideWithValue(engine),
        catalogProvider.overrideWith((ref) => [model]),
        engineVersionProvider.overrideWith((ref) async => '0.4.0'),
        sharedHardwareProvider.overrideWithValue(
          () async => const HardwareInfo(cpu: 'Ryzen', threads: 24, gpus: ['RTX'], ramGiB: 30.6, os: 'Fedora 44'),
        ),
      ],
    );
    await container.read(catalogProvider.future);
    container.listen(sharingWatchProvider, (_, _) {});
    await settle();
  });
  tearDown(() {
    container.dispose();
    dir.deleteSync(recursive: true);
  });

  test('the start tells the day and the PC', () {
    expect(of('daily_check').single['opened'], 'window');
    expect(of('machine').single['cpu'], 'Ryzen');
  });

  test('a load, a reply and the close become the day\'s records', () async {
    final watch = container.read(sharingWatchProvider);
    engine.state.value = EngineState(EnginePhase.loading, modelId: file.id);
    engine.state.value = EngineState(
      EnginePhase.ready,
      modelId: file.id,
      run: const EngineRun(flags: '-c 65536 -ctk q8_0 -ctv q8_0', contextLength: 65536),
    );
    await watch.reply(file, 65536, const {'prompt_n': 10, 'prompt_ms': 5.0, 'predicted_n': 100, 'predicted_ms': 2000.0});
    await watch.close();
    expect(of('usage').single, containsPair('event', 'model_loaded'));
    final speed = of('performance').single;
    expect((speed['model'], speed['kv_cache'], speed['tokens_per_second'], speed['engine_version']), (model.name, 'q8_0', 50.0, '0.4.0'));
    expect(speed['details'], {'loads': [{'layers': 40, 'experts': true}]});
  });

  test('a model that is not from the Store is never named', () async {
    final watch = container.read(sharingWatchProvider);
    const own = ModelFile(id: '/home/me/secret.gguf', quantization: 'q', sizeBytes: 1);
    engine.state.value = EngineState(EnginePhase.ready, modelId: own.id);
    await watch.reply(own, 1, const {'predicted_n': 100, 'predicted_ms': 2000.0});
    await watch.close();
    expect(jsonEncode(waiting()), isNot(contains('secret')));
    expect(of('performance'), isEmpty);
  });

  test('a crash is told without words or folders of the user; off means off at once', () async {
    final watch = container.read(sharingWatchProvider);
    watch.crash('app', 'FormatException: bad "my private words" in /home/me/diary.txt\nmore of the text', log: [
      '#0      ChatFile.read (package:runmyai/data/chat_file.dart:12:3)\n#1      main (file:///home/me/x/main.dart:1:1)\nthe user wrote this',
    ]);
    await settle();
    final crash = of('crash').single;
    expect(crash['error'], 'FormatException: bad "…" in …');
    expect(crash['log'], '#0      ChatFile.read (chat_file.dart:12:3)\n#1      main (main.dart:1:1)');
    container.read(prefsProvider.notifier).setSharing(ShareChoice.crashes, false);
    await settle();
    expect(of('crash'), isEmpty);
    watch.crash('app', 'again');
    await settle();
    expect(of('crash'), isEmpty);
  });

  test('error texts keep what helps and lose what is the user\'s', () {
    expect(cleanText(r'Cannot open C:\Users\Me\Desktop\plan.docx now'), 'Cannot open … now');
    expect(cleanText("Bad state: No element"), 'Bad state: No element');
    expect(cleanText('x' * 900), hasLength(300));
    expect(cleanLog('harness', ['TypeError: hello user', '    at run (/home/me/app/harness/cli.js:1:2)', 'user text']), '    at run (cli.js:1:2)');
  });
}
