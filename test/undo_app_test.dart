// H14-T3 app side: undo preferences, going back with files (the dialog seam),
// flips restoring files, and chat deletion removing undo stores.
// Run: flutter test test/undo_app_test.dart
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
import 'package:runmyai/ui/pages/chat_page.dart' show putFilesBackFailedText;
import 'package:runmyai/state/prefs.dart';
import 'package:runmyai/state/providers.dart';
import 'package:runmyai/system/watch.dart';

import 'fake_harness_client.dart';

class _Backend implements Backend, EngineControl, BranchControl {
  final forks = <(String, String)>[];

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
  void forkBeforeFirstUse(String from, String to) => forks.add((from, to));

  @override
  Future<bool> readAhead({
    required String from,
    required String to,
    required ModelFile model,
    required EngineRun run,
    required List<ChatMessage> messages,
    bool thinking = false,
    String? effort,
  }) async =>
      true;

  @override
  Future<void> cancelReadAhead(String conversationId) async {}
  @override
  Future<void> eraseChatState(String chatId) async {}
  @override
  Future<void> setPinnedChats(List<String> chatIds) async {}
  @override
  Future<String?> reportedVersion() async => null;
  @override
  Future<void> startEngine(ModelFile file, EngineRun run, {bool restart = false}) async {}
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

class _Benchmark extends BenchmarkNotifier {
  @override
  BenchmarkState build() => const BenchmarkState();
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
  late FakeHarnessClient client;
  late ProviderContainer container;

  Future<void> settle([int ms = 25]) => Future<void>.delayed(Duration(milliseconds: ms));
  ChatsNotifier chats() => container.read(chatsProvider.notifier);
  ChatsState state() => container.read(chatsProvider);
  List<String> shown() => [for (final m in state().open!.messages) m.text];

  Future<void> finish([String text = 'reply']) async {
    await settle();
    final reply = client.replies.last;
    reply.add(ReplyText(text));
    await reply.close();
    await settle();
  }

  Future<void> exchange(String text, String answer) async {
    chats().send(text, file);
    await finish(answer);
  }

  Future<String> threeExchanges() async {
    await exchange('one', 'A1');
    await exchange('two', 'A2');
    await exchange('three', 'A3');
    return state().openId!;
  }

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('runmyai-undo-app-');
    store = await ChatStore.open(dir);
    client = FakeHarnessClient();
    container = ProviderContainer(
      overrides: [
        storageProvider.overrideWithValue(Storage(dir)),
        chatStoreProvider.overrideWithValue(store),
        backendProvider.overrideWithValue(_Backend()),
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
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });

  test('the put-files-back refusal line is the approved wording, for both cases', () {
    expect(
      putFilesBackFailedText,
      "Couldn't put the files back, so nothing was sent. Try again, or keep the files as they are.",
    );
  });

  test('undo prefs default to 2 GB and persist; undoSafetyFields carries them', () async {
    final prefs = container.read(prefsProvider);
    expect(prefs.undoLimitBytes, 2000000000);
    expect(prefs.undoSkipPatterns, isEmpty);
    expect(undoSafetyFields(prefs).undoLimitBytes, 2000000000);

    container.read(prefsProvider.notifier).setUndoLimitBytes(5000000000);
    container.read(prefsProvider.notifier).setUndoSkipPatterns(['build/', '*.tmp']);
    final saved = Storage(dir).readPrefs();
    expect(saved.undoLimitBytes, 5000000000);
    expect(saved.undoSkipPatterns, ['build/', '*.tmp']);
    final now = container.read(prefsProvider);
    expect(undoSafetyFields(now).undoSkipPatterns, ['build/', '*.tmp']);
  });

  test('dismissing the going-back dialog sends nothing and keeps the edit', () async {
    await threeExchanges();
    chats().beginEdit(2, file);
    client.filesChangedResult = true;
    var asked = 0;
    final sent = await chats().sendEdit(
      'two, edited',
      file,
      askGoBackFiles: () async {
        asked++;
        return null;
      },
    );
    expect(sent, isFalse);
    expect(asked, 1);
    expect(client.filesChangedCalls, ['e2']);
    expect(client.restores, isEmpty);
    expect(client.promptTexts, isNot(contains('two, edited')));
    expect(state().editing, isNotNull, reason: 'the edit is still open');
    expect(chats().editText, 'two');
  });

  test('putting files back restores before the edit is sent', () async {
    await threeExchanges();
    chats().beginEdit(2, file);
    client.filesChangedResult = true;
    final sent = await chats().sendEdit(
      'two, edited',
      file,
      askGoBackFiles: () async => GoBackChoice.putBack,
    );
    expect(sent, isTrue);
    expect(client.restores, [(at: 'e2', phase: 'before-turn')]);
    await finish('B2');
    expect(shown(), ['one', 'A1', 'two, edited', 'B2']);
  });

  test('a refused restore sends nothing and keeps the edit', () async {
    await threeExchanges();
    chats().beginEdit(2, file);
    client.filesChangedResult = true;
    client.restoreFails = true;
    final sent = await chats().sendEdit(
      'two, edited',
      file,
      askGoBackFiles: () async => GoBackChoice.putBack,
    );
    expect(sent, isFalse);
    expect(client.promptTexts, isNot(contains('two, edited')));
    expect(state().editing, isNotNull);
  });

  test('keeping files sends the edit without a restore', () async {
    await threeExchanges();
    chats().beginEdit(2, file);
    client.filesChangedResult = true;
    final sent = await chats().sendEdit(
      'two, edited',
      file,
      askGoBackFiles: () async => GoBackChoice.keepFiles,
    );
    expect(sent, isTrue);
    expect(client.restores, isEmpty);
    await finish('B2');
    expect(shown(), ['one', 'A1', 'two, edited', 'B2']);
  });

  test('no files changed after the message: no ask, straight to the edit', () async {
    await threeExchanges();
    chats().beginEdit(2, file);
    client.filesChangedResult = false;
    var asked = false;
    final sent = await chats().sendEdit(
      'two, edited',
      file,
      askGoBackFiles: () async {
        asked = true;
        return GoBackChoice.putBack;
      },
    );
    expect(sent, isTrue);
    expect(asked, isFalse);
    expect(client.restores, isEmpty);
    await finish('B2');
  });

  test('undo unavailable: no ask, flips switch the chat only', () async {
    client.undoAvailableResult = false;
    await threeExchanges();
    chats().beginEdit(2, file);
    var asked = false;
    final sent = await chats().sendEdit(
      'two, edited',
      file,
      askGoBackFiles: () async {
        asked = true;
        return GoBackChoice.putBack;
      },
    );
    expect(sent, isTrue);
    expect(asked, isFalse);
    await finish('B2');

    await chats().flip(2, -1);
    await settle(100);
    expect(client.restores, isEmpty);
    expect(client.filesChangedCalls, isEmpty);
  });

  test('flipping restores the after-turn files', () async {
    await threeExchanges();
    chats().beginEdit(2, file);
    chats().sendEdit('two, edited', file);
    await finish('B2');
    client.restores.clear();
    await chats().flip(2, -1);
    await settle(100);
    expect(client.restores, [(at: 'e2', phase: 'after-turn')]);
  });

  test('deleting a chat removes its undo repo and backups, another chat untouched', () async {
    final id = await threeExchanges();
    final undoDir = Directory('${dir.path}/undo/$id/f-x')..createSync(recursive: true);
    File('${undoDir.path}/objects').writeAsStringSync('x');
    final backups = Directory('${dir.path}/chats/Chat/$id/backups')..createSync(recursive: true);
    File('${backups.path}/bk').writeAsStringSync('y');
    final otherUndo = Directory('${dir.path}/undo/other/f-x')..createSync(recursive: true);
    File('${otherUndo.path}/objects').writeAsStringSync('z');
    final otherBackups = Directory('${dir.path}/chats/Chat/other/backups')..createSync(recursive: true);
    File('${otherBackups.path}/bk').writeAsStringSync('w');

    chats().delete(id);
    final deadline = DateTime.now().add(const Duration(seconds: 10));
    while (client.deletedChatFiles.isEmpty) {
      if (DateTime.now().isAfter(deadline)) fail('delete_chat_files was not called');
      await settle(20);
    }
    await settle(100);
    expect(client.deletedChatFiles, [id]);
    expect(Directory('${dir.path}/undo/$id').existsSync(), isFalse);
    expect(backups.existsSync(), isFalse);
    expect(Directory('${dir.path}/undo/other').existsSync(), isTrue);
    expect(otherBackups.existsSync(), isTrue);
  });

  test('the direct undo-store delete helper removes repos and backups', () async {
    final undoDir = Directory('${dir.path}/undo/chat-x/f-x')..createSync(recursive: true);
    File('${undoDir.path}/objects').writeAsStringSync('x');
    final backups = Directory('${dir.path}/chats/Code/chat-x/backups')..createSync(recursive: true);
    File('${backups.path}/bk').writeAsStringSync('y');
    await deleteChatUndoFiles(mainFolder: dir.path, chatsFolder: '${dir.path}/chats', chatId: 'chat-x');
    expect(Directory('${dir.path}/undo/chat-x').existsSync(), isFalse);
    expect(backups.existsSync(), isFalse);
  });
}
