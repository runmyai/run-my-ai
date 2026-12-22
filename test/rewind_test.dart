// Rewind (ChatsNotifier): back to before a sent message - the harness is told the message's entry, the files go back
// first when asked (a refused put-back rewinds nothing), and the message comes back for the message box. Not while a
// reply or a benchmark runs. Pins, archiving and deleting reach the engine's saved state.
// Run: flutter test test/rewind_test.dart
import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart' hide EnginePhase;
import 'package:runmyai/backend/backend.dart';
import 'package:runmyai/data/chat_store.dart';
import 'package:runmyai/data/models.dart';
import 'package:runmyai/data/storage.dart';
import 'package:runmyai/state/benchmark.dart';
import 'package:runmyai/state/chats.dart';
import 'package:runmyai/state/library.dart';
import 'package:runmyai/state/providers.dart';
import 'package:runmyai/system/watch.dart';
import 'package:runmyai/ui/pages/chat_page.dart' show leftInFolderText;

import 'fake_harness_client.dart';

/// The engine side (erases, pins); replies go through the fake harness client instead.
class _Backend implements Backend, EngineControl {
  final erased = <String>[];
  List<String>? pinned;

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
  Future<void> eraseChatState(String chatId) async => erased.add(chatId);
  @override
  Future<void> setPinnedChats(List<String> chatIds) async => pinned = chatIds;
  @override
  Future<String?> reportedVersion() async => null;
  @override
  Future<void> startEngine(ModelFile file, EngineRun run, {bool restart = false}) => loading?.future ?? Future.value();

  /// While set, the model is still loading.
  Completer<void>? loading;
  @override
  Future<void> stopEngine() async {}
  @override
  Watchable<EngineState> get engineState => Watch(const EngineState(EnginePhase.ready));
  @override
  List<String> get logLines => const [];
  @override
  Changes get logChanged => Signal();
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

/// A benchmark that is on or off as the test says.
class _Benchmark extends BenchmarkNotifier {
  @override
  BenchmarkState build() => const BenchmarkState();

  void run(bool on) => state = BenchmarkState(phase: on ? BenchmarkPhase.measuring : BenchmarkPhase.idle);
}

void main() {
  const file = ModelFile(id: 'm/f', quantization: 'q', sizeBytes: 1);
  const model = CatalogModel(
    id: 'm',
    name: 'M',
    lab: 'L',
    madeBy: '',
    country: '',
    released: '',
    type: '',
    input: '',
    output: '',
    maxContext: '',
    parameters: '1B',
    activeParameters: '1B',
    files: [file],
  );
  late Directory dir;
  late ChatStore store;
  late _Backend backend;
  late FakeHarnessClient client;
  late ProviderContainer container;
  Future<void> settle() => Future<void>.delayed(const Duration(milliseconds: 25));

  ChatsNotifier chats() => container.read(chatsProvider.notifier);
  ChatsState state() => container.read(chatsProvider);

  /// Ends the reply being written, after [text].
  Future<void> finish([String text = 'reply']) async {
    await settle();
    final reply = client.replies.last;
    reply.add(ReplyText(text));
    await reply.close();
    await settle();
  }

  /// Sends [text] and has it answered with "A" plus its number.
  Future<void> exchange(String text, String answer) async {
    chats().send(text, file);
    await finish(answer);
  }

  /// A chat of three exchanges: one / A1, two / A2, three / A3.
  Future<String> threeExchanges() async {
    await exchange('one', 'A1');
    await exchange('two', 'A2');
    await exchange('three', 'A3');
    return state().openId!;
  }

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('runmyai-rewind-');
    store = await ChatStore.open(dir);
    backend = _Backend();
    client = FakeHarnessClient();
    container = ProviderContainer(
      overrides: [
        storageProvider.overrideWithValue(Storage(dir)),
        chatStoreProvider.overrideWithValue(store),
        backendProvider.overrideWithValue(backend),
        harnessChatClientProvider.overrideWithValue(client),
        foldersProvider.overrideWith(() => FakeFolders(dir.path)),
        pickedModelProvider.overrideWithValue((model: model, file: file)),
        benchmarkProvider.overrideWith(_Benchmark.new),
      ],
    );
    await settle();
  });

  tearDown(() async {
    container.dispose();
    await store.close();
    dir.deleteSync(recursive: true);
  });

  group('rewind', () {
    test('goes back to before a sent message: the harness is told, the message comes back for the box', () async {
      await threeExchanges();
      final outcome = await chats().rewind(2, undoFiles: false);
      expect(outcome.putBackFailed, isFalse);
      expect(outcome.message?.text, 'two');
      expect(client.rewinds, ['e2'], reason: "the sent message's own entry");
      expect(client.restores, isEmpty, reason: 'the files were not asked to go back');
    });

    test('with the files: put back to before the message first; a refused put-back rewinds nothing', () async {
      await threeExchanges();
      final ok = await chats().rewind(2, undoFiles: true);
      expect(ok.message?.text, 'two');
      expect(client.restores, [(at: 'e2', phase: 'before-turn')]);
      expect(ok.left, isEmpty);
      client.restoreFails = true;
      final refused = await chats().rewind(0, undoFiles: true);
      expect(refused.putBackFailed, isTrue);
      expect(refused.message, isNull);
      expect(client.rewinds, ['e2'], reason: 'the refused one was not rewound');
    });

    test('files the user kept are told to the harness', () async {
      await threeExchanges();
      await chats().rewind(2, undoFiles: false, filesKept: true);
      expect(client.keptFiles, ['e2']);
    });

    test('a message stopped while the model was loading (the harness never got it) comes back too', () async {
      await exchange('one', 'A1');
      final loading = backend.loading = Completer<void>();
      chats().send('two', file);
      await settle();
      chats().pause();
      await settle();
      final at = state().open!.messages.indexWhere((m) => m.text == 'two');
      expect(at, 2);
      final outcome = await chats().rewind(at, undoFiles: false);
      expect(outcome.message?.text, 'two');
      expect(client.rewinds, isEmpty, reason: 'the harness has nothing to go back from');
      expect([for (final m in state().open!.messages) m.text], ['one', 'A1']);
      backend.loading = null;
      loading.complete();
      await settle();
      await exchange('three', 'A3');
      expect([for (final m in state().open!.messages) m.text], ['one', 'A1', 'three', 'A3']);
    });

    test('what stays in the folder is handed on, to be said', () async {
      await threeExchanges();
      client.restoreLeft = ['a/dist', 'a/.env', 'b', 'c'];
      final ok = await chats().rewind(2, undoFiles: true);
      expect(ok.left, client.restoreLeft);
      expect(leftInFolderText(ok.left), endsWith('since: a/dist, a/.env, b and 1 more'));
    });

    test('only a sent message, and not while a reply or a benchmark runs', () async {
      await threeExchanges();
      expect((await chats().rewind(1, undoFiles: false)).message, isNull, reason: 'a reply');
      (container.read(benchmarkProvider.notifier) as _Benchmark).run(true);
      expect((await chats().rewind(2, undoFiles: false)).message, isNull, reason: 'a benchmark runs');
      (container.read(benchmarkProvider.notifier) as _Benchmark).run(false);
      chats().send('four', file);
      await settle();
      expect((await chats().rewind(2, undoFiles: false)).message, isNull, reason: 'a reply is being written');
      await finish('A4');
      expect(client.rewinds, isEmpty);
    });
  });

  group("the engine's states", () {
    test('pinning tells the engine; archiving and deleting erase the chat', () async {
      final id = await threeExchanges();
      chats().pin(id);
      await settle();
      expect(backend.pinned, [id]);
      chats().unpin(id);
      await settle();
      expect(backend.pinned, isEmpty);
      chats().archive(id);
      expect(backend.erased, [id]);
      backend.erased.clear();
      chats().delete(id);
      expect(backend.erased, [id]);
    });
  });
}
