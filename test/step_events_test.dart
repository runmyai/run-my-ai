// H15-T1 step data: live tool events accumulate as turn steps in the chats state (thinking
// interleaved, cleared at finish), and the chat reader rebuilds the same steps from the
// session file's entries on the shown path. No UI here (T2 renders).
// Run: flutter test test/step_events_test.dart
import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart' hide EnginePhase;
import 'package:runmyai/backend/backend.dart';
import 'package:runmyai/data/chat_file.dart';
import 'package:runmyai/data/chat_store.dart';
import 'package:runmyai/data/models.dart';
import 'package:runmyai/data/storage.dart';
import 'package:runmyai/state/chats.dart';
import 'package:runmyai/state/library.dart';
import 'package:runmyai/state/providers.dart';
import 'package:runmyai/system/watch.dart';

import 'fake_harness_client.dart';

class _Backend implements Backend, EngineControl, VisionControl {
  final _state = Watch(const EngineState(EnginePhase.stopped));
  final _logChanged = Signal();

  @override
  Watchable<EngineState> get engineState => _state;
  @override
  List<String> get logLines => const [];
  @override
  Changes get logChanged => _logChanged;
  @override
  Future<void> startEngine(ModelFile file, EngineRun run, {bool restart = false}) async =>
      _state.value = EngineState(EnginePhase.ready, modelId: file.id, run: run);
  @override
  Future<void> stopEngine() async => _state.value = const EngineState(EnginePhase.stopped);
  @override
  Future<void> eraseChatState(String chatId) async {}
  @override
  Future<void> setPinnedChats(List<String> chatIds) async {}
  @override
  Future<String?> reportedVersion() async => null;
  @override
  Watchable<VisionCapabilities> get visionCapabilities => Watch(const VisionCapabilities(visionReady: true));
  @override
  Future<ImageSupport> imageSupport(ModelFile file) async => ImageSupport.ready;
  @override
  Stream<ReplyEvent> reply({
    required String chatId,
    required ModelFile model,
    required List<ChatMessage> messages,
    required EngineRun run,
    bool thinking = false,
    String? effort,
    int? maxTokens,
  }) => throw StateError('the direct engine reply path must not be used');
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

  group('live accumulation', () {
    late Directory dir;
    late ChatStore store;
    late FakeHarnessClient client;
    late ProviderContainer container;

    Future<void> settle([int ms = 50]) => Future<void>.delayed(Duration(milliseconds: ms));
    ChatsNotifier chats() => container.read(chatsProvider.notifier);
    ChatsState state() => container.read(chatsProvider);

    setUp(() async {
      dir = Directory.systemTemp.createTempSync('runmyai-steps-');
      store = await ChatStore.open(dir);
      client = FakeHarnessClient();
      container = ProviderContainer(
        overrides: [
          storageProvider.overrideWithValue(Storage(dir)),
          chatStoreProvider.overrideWithValue(store),
          backendProvider.overrideWithValue(_Backend()),
          pickedModelProvider.overrideWithValue((model: model, file: file)),
          harnessChatClientProvider.overrideWithValue(client),
          foldersProvider.overrideWith(() => FakeFolders(dir.path)),
        ],
      );
      await settle();
    });

    tearDown(() async {
      container.dispose();
      await store.close();
      dir.deleteSync(recursive: true);
    });

    test('tool events accumulate as turn steps (thinking interleaved), cleared at finish', () async {
      expect(await chats().send('hi', file), isTrue);
      await settle(100);
      final reply = client.replies.last;

      reply.add(const ReplyThinking('plan '));
      await settle(40);
      reply.add(const ReplyToolStart(callId: 'c1', name: 'read', label: 'Read', argsText: 'notes.txt'));
      await settle(40);
      reply.add(const ReplyThinking('more '));
      await settle(40);
      reply.add(const ReplyToolUpdate(callId: 'c1', resultText: 'par'));
      reply.add(const ReplyToolEnd(callId: 'c1', name: 'read', label: 'Read', resultText: 'file body', durationMs: 120));
      await settle(40);

      final steps = state().turnSteps;
      expect(steps.map((s) => s.name), ['thinking', 'read', 'thinking']);
      expect(steps[0].resultText, 'plan ');
      expect(steps[0].endedAt, isNotNull, reason: 'thinking closes when a tool starts');
      expect(steps[1].argsText, 'notes.txt');
      expect(steps[1].resultText, 'file body');
      expect(steps[1].endedAt, isNotNull);
      expect(steps[1].durationMs, 120);
      expect(steps[2].resultText, 'more ');

      reply
        ..add(const ReplyText('done'))
        ..add(const ReplyDone({'predicted_n': 1, 'predicted_ms': 100}, finishReason: 'stop'));
      await reply.close();
      await settle(80);
      expect(state().turnSteps, isEmpty, reason: 'cleared at finish: the file grouping takes over');
      expect(state().replyingId, isNull);
    });
  });

  group('reader grouping', () {
    test('a turn\'s steps come back from the file entries, keyed by its final assistant node', () {
      String entry(String id, String parent, String ts, String message) =>
          '{"type":"message","id":"$id","parentId":"$parent","timestamp":"$ts","message":$message}';
      final source = [
        '{"type":"session","version":3,"id":"chat-steps","timestamp":"2026-01-01T10:00:00.000Z","cwd":"/chats/chat-steps/files"}',
        '{"type":"custom","id":"s1","parentId":null,"timestamp":"2026-01-01T10:00:01.000Z","customType":"runmyai-chat","data":{"kind":"chat"}}',
        entry('u1', 's1', '2026-01-01T10:00:02.000Z', '{"role":"user","content":"question","timestamp":1767266402000}'),
        entry(
          'a1',
          'u1',
          '2026-01-01T10:00:03.000Z',
          '{"role":"assistant","content":[{"type":"thinking","thinking":"plan "},'
              '{"type":"toolCall","id":"c1","name":"read","arguments":{"path":"notes.txt"}}],'
              '"api":"openai-completions","provider":"tokenwing","model":"m","stopReason":"toolUse","timestamp":1767266403000}',
        ),
        entry(
          'r1',
          'a1',
          '2026-01-01T10:00:04.000Z',
          '{"role":"toolResult","toolCallId":"c1","toolName":"read","content":[{"type":"text","text":"file body"}],"isError":false,"timestamp":1767266404000}',
        ),
        entry(
          'a2',
          'r1',
          '2026-01-01T10:00:05.000Z',
          '{"role":"assistant","content":[{"type":"thinking","thinking":"now run "},'
              '{"type":"toolCall","id":"c2","name":"bash","arguments":{"command":"echo hi"}}],'
              '"api":"openai-completions","provider":"tokenwing","model":"m","stopReason":"toolUse","timestamp":1767266405000}',
        ),
        entry(
          'r2',
          'a2',
          '2026-01-01T10:00:06.000Z',
          '{"role":"toolResult","toolCallId":"c2","toolName":"bash","content":[{"type":"text","text":"boom"}],"details":{"exitCode":1},"isError":true,"timestamp":1767266406000}',
        ),
        entry(
          'a3',
          'r2',
          '2026-01-01T10:00:07.000Z',
          '{"role":"assistant","content":[{"type":"text","text":"done"}],"api":"openai-completions","provider":"tokenwing","model":"m","stopReason":"stop","timestamp":1767266407000}',
        ),
      ].join('\n');

      final chat = ChatFile.parse(source);
      // The toolCall-only assistant entries are shown messages with no text (as today); the
      // turn's steps key on its final assistant message (node 3).
      expect(chat.path.messages.map((m) => m.text), ['question', '', '', 'done']);
      expect(chat.path.messages.map((m) => m.node), [0, 1, 2, 3]);

      final steps = chat.path.turnSteps[3];
      expect(steps, isNotNull, reason: 'keyed by the turn\'s final assistant node');
      expect(steps!.map((s) => s.name), ['thinking', 'read', 'thinking', 'bash']);
      expect(steps[0].resultText, 'plan ');
      expect(steps[0].startedAt, isNotNull);
      expect(steps[1].callId, 'c1');
      expect(steps[1].argsText, 'notes.txt');
      expect(steps[1].resultText, 'file body');
      expect(steps[1].isError, isFalse);
      expect(steps[1].endedAt, isNotNull);
      expect(steps[2].resultText, 'now run ');
      expect(steps[3].callId, 'c2');
      expect(steps[3].argsText, 'echo hi');
      expect(steps[3].resultText, 'boom');
      expect(steps[3].isError, isTrue);
      expect(steps[3].details?['exitCode'], 1);
      expect(chat.turnSteps[3], steps);
    });
  });
}
