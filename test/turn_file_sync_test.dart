// Undo preferences, going back with files (the dialog seam),
// flips restoring files, and chat deletion removing undo stores.
// Run: flutter test test/undo_app_test.dart
import 'dart:async';
import 'dart:convert';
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

import 'fake_harness_client.dart';

class _Backend implements Backend, EngineControl {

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

// A reply that used a tool is several assistant entries in the chat file: after it ends the open chat, its
// numbers and its records come from the file (the file is the chat; the app keeps no numbering of its own).
// Run: flutter test test/turn_file_sync_test.dart
void main() {
  const file = ModelFile(id: 'm/f', quantization: 'q', sizeBytes: 1);
  const model = CatalogModel(
    id: 'm', name: 'M', lab: 'L', madeBy: '', country: '', released: '', type: '', input: '', output: '',
    maxContext: '', parameters: '1B', activeParameters: '1B', files: [file],
  );
  late Directory dir;
  late ChatStore store;
  late FakeHarnessClient client;
  late ProviderContainer container;
  Future<void> settle([int ms = 60]) => Future<void>.delayed(Duration(milliseconds: ms));

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('runmyai-turn-sync-');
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

  test('a tool reply: the open chat, its numbers and the speed record follow the chat file', () async {
    final chats = container.read(chatsProvider.notifier);
    chats.send('make a file', file);
    for (var i = 0; i < 50 && client.replies.isEmpty; i++) {
      await settle(20);
    }
    final id = container.read(chatsProvider).openId!;
    // What the harness wrote for this turn: the user message, the tool-call message, its result, the answer.
    final chatDir = Directory('${Storage(dir).chatsDir.path}/Chat/$id')..createSync(recursive: true);
    String line(Map<String, Object?> e) => jsonEncode(e);
    const t = '2026-12-16T10:00:00.000Z';
    File('${chatDir.path}/chat.jsonl').writeAsStringSync([
      line({'type': 'session', 'version': 3, 'id': id, 'timestamp': t, 'cwd': '${chatDir.path}/files'}),
      line({'type': 'custom', 'customType': 'runmyai-header', 'data': {'formatVersion': 1, 'pcId': 'pc'}, 'id': 'h', 'parentId': null, 'timestamp': t}),
      line({'type': 'message', 'id': 'u1', 'parentId': 'h', 'timestamp': t,
        'message': {'role': 'user', 'content': [{'type': 'text', 'text': 'make a file'}], 'timestamp': 1}}),
      line({'type': 'message', 'id': 'a1', 'parentId': 'u1', 'timestamp': t,
        'message': {'role': 'assistant', 'content': [{'type': 'toolCall', 'id': 'c1', 'name': 'write', 'arguments': {'path': 'x.txt', 'content': 'hi'}}],
          'stopReason': 'toolUse', 'timestamp': 2}}),
      line({'type': 'message', 'id': 't1', 'parentId': 'a1', 'timestamp': t,
        'message': {'role': 'toolResult', 'toolCallId': 'c1', 'toolName': 'write', 'content': [{'type': 'text', 'text': 'ok'}], 'isError': false, 'timestamp': 3}}),
      line({'type': 'message', 'id': 'a2', 'parentId': 't1', 'timestamp': t,
        'message': {'role': 'assistant', 'content': [{'type': 'text', 'text': 'Done.'}], 'stopReason': 'stop', 'timestamp': 4}}),
    ].join('\n'));
    client.entriesOverride = [
      (id: 'u1', type: 'message', role: 'user'),
      (id: 'a1', type: 'message', role: 'assistant'),
      (id: 't1', type: 'message', role: 'toolResult'),
      (id: 'a2', type: 'message', role: 'assistant'),
    ];
    final reply = client.replies.last;
    reply.add(const ReplyDone({'predicted_n': 3, 'predicted_ms': 100.0, 'prompt_n': 5, 'prompt_ms': 50.0}));
    reply.add(const ReplyText('Done.'));
    await reply.close();
    for (var i = 0; i < 50 && container.read(chatsProvider).open!.messages.length < 3; i++) {
      await settle(20);
    }

    final open = container.read(chatsProvider).open!;
    expect([for (final m in open.messages) m.role], [Role.user, Role.assistant, Role.assistant],
        reason: 'the tool-call message and the answer are each a message, as in the file');
    expect(open.messages.last.text, 'Done.');
    expect([for (final r in client.replyRecords) r.entryId], ['a2'], reason: 'the speed record goes on the answer');
  });
}
