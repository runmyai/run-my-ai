// The app's own state code with the REAL harness bundle, the real terminal helper and the real hosting code; only the
// engine program is a stand-in (test/fixtures/app_stack/llama-server.py). Runs only when RUNMYAI_TEST_NODE and
// RUNMYAI_TEST_HARNESS_CLI are set and the helper is built, with RUNMYAI_STORE_URL at an address that does not answer
// (http://127.0.0.1:1); skipped otherwise.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:runmyai/backend/engine_backend.dart';
import 'package:runmyai/data/chat_store.dart';
import 'package:runmyai/data/models.dart';
import 'package:runmyai/data/storage.dart';
import 'package:runmyai/harness/harness_chat_client.dart';
import 'package:runmyai/harness/harness_process.dart';
import 'package:runmyai/serve_net/hosting.dart';
import 'package:runmyai/state/chats.dart';
import 'package:runmyai/state/providers.dart';
import 'package:runmyai/state/section.dart';
import 'package:runmyai/state/serve.dart';
import 'package:runmyai/state/tuning_runs.dart';
import 'package:runmyai/system/folders.dart';

import 'serve_net/fake_net.dart';

final _node = Platform.environment['RUNMYAI_TEST_NODE'];
final _cli = Platform.environment['RUNMYAI_TEST_HARNESS_CLI'];
final _helperBin = File('${Directory.current.path}/native/term-helper/target/debug/term-helper');
final _skip =
    _node == null || _cli == null || Platform.environment['RUNMYAI_STORE_URL'] == null || !_helperBin.existsSync()
    ? 'set RUNMYAI_TEST_NODE, RUNMYAI_TEST_HARNESS_CLI and RUNMYAI_STORE_URL and build native/term-helper'
    : null;

/// (The real one listens to hosting, which in debug builds refuses to read it back.)
class _NoTune extends TuningRunsNotifier {
  @override
  TuningState build() => const TuningState();
}

Future<void> _wait(int ms) => Future<void>.delayed(Duration(milliseconds: ms));

class _Stack {
  // (A short path: Unix sockets are capped at about 108 bytes.)
  final dir = Directory('/tmp').createTempSync('app-stack-');
  late final data = Directory('${dir.path}/data')..createSync();
  late final engine = Directory('${dir.path}/engine')..createSync();
  late ChatStore store;
  late EngineBackend backend;
  late HarnessManager manager;
  late ProviderContainer container;
  late Process helper;
  late CatalogModel model;

  Future<void> make() async {
    HttpOverrides.global = null;
    File('test/fixtures/app_stack/llama-server.py').copySync('${engine.path}/llama-server');
    Process.runSync('chmod', ['+x', '${engine.path}/llama-server']);
    File('${engine.path}/build.json').writeAsStringSync(jsonEncode({'build': 'linux-x64-cpu', 'version': '99.0.0'}));
    final main = '${dir.path}/main';
    for (final f in ['models', 'chats', 'cache']) {
      Directory('$main/$f').createSync(recursive: true);
    }
    final record = File('test/fixtures/app_stack/model.json').copySync('$main/models/m.runmyai-model.json');
    final entry = jsonDecode((jsonDecode(record.readAsStringSync()) as Map)['e'] as String) as Map;
    for (final part in ((entry['files'] as List).first as Map)['parts'] as List) {
      File('$main/models/$part').writeAsStringSync('x');
    }
    FolderSet(main: main, models: '$main/models', chats: '$main/chats', cache: '$main/cache').save(data);
    Storage(data).writePrefs(PrefsData(engineFolder: engine.path));
    await open();
  }

  /// The app started on the saved folders.
  Future<void> open() async {
    final folders = FolderSet.load(data);
    final agent = '${data.path}/harness/agent';
    Directory(agent).createSync(recursive: true);
    final socket = '$agent/term-helper.sock';
    if (FileSystemEntity.typeSync(socket) != FileSystemEntityType.notFound) File(socket).deleteSync();
    helper = await Process.start(_helperBin.path, ['--agent-dir', agent]);
    while (FileSystemEntity.typeSync(socket) == FileSystemEntityType.notFound) {
      await _wait(25);
    }
    manager = HarnessManager(
      bundleCli: _cli!,
      nodePath: _node!,
      agentDir: agent,
      homeDir: '${dir.path}/home',
      starter: (exe, args, {environment, workingDirectory}) => Process.start(exe, args,
          environment: {...?environment, 'RUNMYAI_TERM_HELPER': socket}, workingDirectory: workingDirectory),
    );
    await manager.start();
    store = await ChatStore.open(data, folder: Directory(folders.chats));
    backend = EngineBackend(Storage(data));
    model = (await backend.loadCatalog()).single;
    container = ProviderContainer(
      overrides: [
        storageProvider.overrideWithValue(Storage(data)),
        chatStoreProvider.overrideWithValue(store),
        backendProvider.overrideWithValue(backend),
        harnessManagerProvider.overrideWithValue(manager),
        harnessChatClientProvider.overrideWithValue(HarnessChatClient(manager)),
        serveNetProvider.overrideWithValue(FakeNet(FakeDoors(), null).net),
        catalogProvider.overrideWith((ref) => [model]),
        tuningRunsProvider.overrideWith(_NoTune.new),
      ],
    );
    await container.read(catalogProvider.future);
    container.read(chatsProvider);
  }

  Future<void> shut() async {
    await container.read(serveProvider.notifier).stop();
    await backend.stopEngine();
    container.dispose();
    await store.close();
    await manager.stop();
    await manager.dispose();
    helper.kill();
    await helper.exitCode;
  }

  ChatsNotifier get chats => container.read(chatsProvider.notifier);
  ChatsState get state => container.read(chatsProvider);

  Future<void> until(String what, bool Function() done) async {
    for (final clock = Stopwatch()..start(); !done();) {
      if (clock.elapsed > const Duration(seconds: 30)) fail('never saw: $what');
      await _wait(50);
    }
  }

  Future<void> openChat(ChatKind kind, String id) async {
    container.read(sectionProvider.notifier).select(Section.of(kind));
    chats.open(id);
    await until('the chat open', () => state.open?.id == id);
  }

  /// Sends [text] in the open chat; its reply, or the failure's words.
  Future<String> say(String text) async {
    await chats.send(text, model.files.first);
    await _wait(100);
    await until('the reply to "$text"', () => state.replyingId == null);
    await _wait(200);
    return state.failure?.message ?? state.open!.messages.last.text;
  }

  Map<String, dynamic> get lastStart =>
      jsonDecode(File('${engine.path}/starts.jsonl').readAsLinesSync().last) as Map<String, dynamic>;
}

void main() {
  late _Stack app;
  setUp(() async {
    if (_skip != null) return;
    app = _Stack();
    await app.make();
  });
  tearDown(() async {
    if (_skip != null) return;
    await app.shut();
    app.dir.deleteSync(recursive: true);
  });

  const reply = 'word word word ';

  for (final moved in ['chats', 'main']) {
    test('after the $moved folder moved, old chats of both sections go on, and Rewind still puts files back', () async {
      final ids = <String>[];
      for (final kind in ChatKind.values) {
        app.container.read(sectionProvider.notifier).select(Section.of(kind));
        app.chats.newChat();
        expect(await app.say('hello'), reply);
        ids.add(app.state.openId!);
      }
      await app.openChat(ChatKind.chat, ids.first);
      expect(await app.say('runjob: mkdir -p game/docs game/node_modules/x && echo x > game/node_modules/x/i.js && echo made > game/note.txt'), reply);
      await app.shut();

      final before = FolderSet.load(app.data);
      final to = '${app.dir.path}/other/${moved == 'main' ? 'Run My AI' : 'chats'}';
      await moveFolder(moved == 'main' ? before.main : before.chats, to);
      (moved == 'main'
              ? FolderSet(main: to, models: '$to/models', chats: '$to/chats', cache: '$to/cache')
              : before.copyWith(chats: to))
          .save(app.data);
      await app.open();

      for (final (i, id) in ids.indexed) {
        await app.openChat(ChatKind.values[i], id);
        expect(await app.say('hello again'), reply, reason: '${ChatKind.values[i]}');
      }
      final note = File('${FolderSet.load(app.data).chats}/Chat/${ids.first}/files/game/note.txt');
      expect(note.existsSync(), isTrue);
      await app.openChat(ChatKind.chat, ids.first);
      final at = app.state.open!.messages.indexWhere((m) => m.text.startsWith('runjob'));
      final rewound = await app.chats.rewind(at, undoFiles: true);
      expect(rewound.putBackFailed, isFalse);
      expect(rewound.message?.text, startsWith('runjob'));
      expect(rewound.left, isEmpty);
      expect(note.parent.existsSync(), isFalse, reason: 'the folder the AI made after that message is gone, installs and all');
      expect(note.parent.parent.existsSync(), isTrue);
    }, skip: _skip, timeout: const Timeout(Duration(minutes: 2)));
  }

  test('the instructions from Settings reach the model in every chat; a change comes at the end of an open one', () async {
    Storage(app.data).writeInstructions('Always say please.');
    List<Map<String, dynamic>> asked() => [
      for (final l in File('${app.engine.path}/requests.jsonl').readAsLinesSync())
        if (l.contains('chat/completions')) (jsonDecode(l) as Map<String, dynamic>)['body'] as Map<String, dynamic>,
    ];
    expect(await app.say('hello'), reply);
    final first = asked().last;
    final system = ((first['messages'] as List).first as Map)['content'] as String;
    expect(system, contains('<user_instructions>'));
    expect(system, contains('Always say please.'));
    expect((first['cache_disk_opening'] as List).last, endsWith('Always say please.\n</user_instructions>'));

    Storage(app.data).writeInstructions('Never say please.');
    expect(await app.say('again'), reply);
    final messages = asked().last['messages'] as List;
    expect((messages.first as Map)['content'], system, reason: 'nothing before is read again');
    expect(jsonEncode(messages.skip(1).toList()), contains('Never say please.'));
  }, skip: _skip, timeout: const Timeout(Duration(minutes: 2)));

  test('an engine that crashes while hosting leaves nothing of the guests\' context cache on the drive', () async {
    app.container.read(serveProvider.notifier)
      ..setReach(ServeReach.network)
      ..setPort(await freePort());
    await app.container.read(serveProvider.notifier).host((model: app.model, file: app.model.files.first), 65536);
    expect(app.container.read(serveProvider).phase, ServePhase.hosting);
    final args = app.lastStart['args'] as List;
    expect(args, isNot(contains('--cache-disk')), reason: "guests' chats are not saved");
    final kv = Directory(args[args.indexOf('--kv-store-dir') + 1] as String);
    expect(kv.listSync(), isNotEmpty);
    Process.killPid(app.lastStart['pid'] as int, ProcessSignal.sigkill);
    await app.until('hosting ended', () => app.container.read(serveProvider).phase == ServePhase.idle);
    await app.until('the leftovers gone', () => kv.listSync().isEmpty);
    // What a crash of the whole PC left goes at the next start; another running engine's folder and other files stay.
    Directory('${kv.path}/999999999-0').createSync();
    Directory('${kv.path}/$pid-0').createSync();
    File('${kv.path}/mine.txt').createSync();
    await app.backend.removeKvLeftovers();
    expect({for (final e in kv.listSync()) e.path.split(RegExp(r'[/\\]')).last}, {'$pid-0', 'mine.txt'});
  }, skip: _skip, timeout: const Timeout(Duration(minutes: 1)));
}
