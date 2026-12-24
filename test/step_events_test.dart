// Step data: live tool events accumulate as turn steps in the chats state (thinking
// interleaved, cleared at finish), and the chat reader rebuilds the same steps from the
// session file's entries on the shown path. No UI here.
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

    test('steps count from when the model began to write them, and the time does not start again between two', () async {
      expect(await chats().send('hi', file), isTrue);
      await settle(100);
      final reply = client.replies.last;
      reply.add(const ReplyText('Now two files:'));
      await settle(40);
      reply.add(const ReplyToolDraft(callId: 'c1', name: 'write'));
      await settle(60);
      final since = state().draftSince;
      expect(since, isNotNull);
      reply.add(const ReplyToolDraft());
      await settle(20);
      expect(state().draftSince, since, reason: 'between two steps');
      reply.add(const ReplyToolDraft(callId: 'c2', name: 'write'));
      await settle(60);
      expect(state().draftSince, since);
      reply.add(const ReplyToolDraft());
      reply.add(const ReplyToolStart(callId: 'c1', name: 'write', label: 'Write', argsText: 'a'));
      reply.add(const ReplyToolStart(callId: 'c2', name: 'write', label: 'Write', argsText: 'b'));
      await settle(20);
      expect(state().draftSince, isNull);
      final [first, second] = state().turnSteps;
      expect(first.startedAt!.difference(since!).inMilliseconds.abs(), lessThan(15));
      expect(second.startedAt!.difference(first.startedAt!).inMilliseconds, greaterThan(50));
      expect(DateTime.now().difference(second.startedAt!).inMilliseconds, greaterThan(50));
      reply.add(const ReplyDone({'predicted_n': 1, 'predicted_ms': 100}, finishReason: 'stop'));
      await reply.close();
      await settle(80);
    });

    test('tool events accumulate as turn steps (thinking interleaved), cleared at finish', () async {
      expect(await chats().send('hi', file), isTrue);
      await settle(100);
      final reply = client.replies.last;

      reply.add(const ReplyThinking('plan '));
      await settle(40);
      reply.add(const ReplyText('intro '));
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
      expect(steps[1].textBefore, 6, reason: 'the reply text written before the tool call');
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
    test('a reply breaks only at its answers: each answer has the block of the work before it', () {
      String entry(String id, String parent, String ts, String message) =>
          '{"type":"message","id":"$id","parentId":"$parent","timestamp":"$ts","message":$message}';
      const tail = '"api":"openai-completions","provider":"tokenwing","model":"m"';
      final chat = ChatFile.parse([
        '{"type":"session","version":3,"id":"chat-blocks","timestamp":"2026-01-01T10:00:00.000Z","cwd":"/c"}',
        '{"type":"custom","id":"s1","parentId":null,"timestamp":"2026-01-01T10:00:01.000Z","customType":"runmyai-chat","data":{"kind":"chat"}}',
        entry('u1', 's1', '2026-01-01T10:00:02.000Z', '{"role":"user","content":"question","timestamp":1767266402000}'),
        // think, then a first answer, then a command in the same round
        entry('a1', 'u1', '2026-01-01T10:00:04.000Z',
            '{"role":"assistant","content":[{"type":"thinking","thinking":"plan "},{"type":"text","text":"Let me look."},'
            '{"type":"toolCall","id":"c1","name":"bash","arguments":{"command":"ls"}}],$tail,"stopReason":"toolUse","timestamp":1767266404000}'),
        entry('r1', 'a1', '2026-01-01T10:00:05.000Z',
            '{"role":"toolResult","toolCallId":"c1","toolName":"bash","content":[{"type":"text","text":"a b"}],"isError":false,"timestamp":1767266405000}'),
        // a round with no text: its work joins the next answer's block
        entry('a2', 'r1', '2026-01-01T10:00:07.000Z',
            '{"role":"assistant","content":[{"type":"thinking","thinking":"more "},'
            '{"type":"toolCall","id":"c2","name":"read","arguments":{"path":"a"}}],$tail,"stopReason":"toolUse","timestamp":1767266407000}'),
        entry('r2', 'a2', '2026-01-01T10:00:08.000Z',
            '{"role":"toolResult","toolCallId":"c2","toolName":"read","content":[{"type":"text","text":"body"}],"isError":false,"timestamp":1767266408000}'),
        entry('a3', 'r2', '2026-01-01T10:00:09.000Z',
            '{"role":"assistant","content":[{"type":"text","text":"Done."}],$tail,"stopReason":"stop",'
            '"usage":{"input":10,"output":5,"cacheRead":100,"cacheWrite":0},"timestamp":1767266409000}'),
      ].join('\n'));
      final messages = chat.path.messages;
      expect(messages.map((m) => m.text), ['question', 'Let me look.', '', 'Done.']);
      expect(chat.turnSteps[1]?.map((s) => s.name), ['thinking'], reason: 'the first answer: the thinking before it');
      expect(chat.turnSteps[2], isNull, reason: 'a round with no text has no block');
      expect(chat.turnSteps[3]?.map((s) => s.name), ['bash', 'thinking', 'read'], reason: 'the work after the first answer');
      expect(blockOrdinalOf(messages, 1, chat.turnSteps), 0);
      expect(blockOrdinalOf(messages, 3, chat.turnSteps), 1);
      expect(blockKeyOf(messages, 1, chat.turnSteps), 1, reason: 'the first block keeps the reply\'s first number');
      expect(blockKeyOf(messages, 3, chat.turnSteps), isNot(1));
      expect(chat.contextTokens, 115, reason: 'the last request\'s own count: what the context ring shows for it');
    });

    test('a message sent after a reply ended starts a new turn: its steps stay its own', () {
      String entry(String id, String parent, String ts, String message) =>
          '{"type":"message","id":"$id","parentId":"$parent","timestamp":"$ts","message":$message}';
      const tail = '"api":"openai-completions","provider":"tokenwing","model":"m"';
      final chat = ChatFile.parse([
        '{"type":"session","version":3,"id":"chat-turns","timestamp":"2026-01-01T10:00:00.000Z","cwd":"/c"}',
        '{"type":"custom","id":"s1","parentId":null,"timestamp":"2026-01-01T10:00:01.000Z","customType":"runmyai-chat","data":{"kind":"chat"}}',
        entry('u1', 's1', '2026-01-01T10:00:02.000Z', '{"role":"user","content":"first","timestamp":1767266402000}'),
        entry('a1', 'u1', '2026-01-01T10:00:04.000Z',
            '{"role":"assistant","content":[{"type":"thinking","thinking":"one "},{"type":"toolCall","id":"c1","name":"bash","arguments":{"command":"ls"}}],$tail,"stopReason":"toolUse","timestamp":1767266404000}'),
        entry('r1', 'a1', '2026-01-01T10:00:05.000Z',
            '{"role":"toolResult","toolCallId":"c1","toolName":"bash","content":[{"type":"text","text":"x"}],"isError":false,"timestamp":1767266405000}'),
        entry('a2', 'r1', '2026-01-01T10:00:06.000Z',
            '{"role":"assistant","content":[{"type":"text","text":"Answer one."}],$tail,"stopReason":"stop","timestamp":1767266406000}'),
        entry('u2', 'a2', '2026-01-01T10:00:10.000Z', '{"role":"user","content":"second","timestamp":1767266410000}'),
        entry('a3', 'u2', '2026-01-01T10:00:12.000Z',
            '{"role":"assistant","content":[{"type":"thinking","thinking":"two "},{"type":"text","text":"Answer two."}],$tail,"stopReason":"stop","timestamp":1767266412000}'),
      ].join('\n'));
      expect(chat.path.messages.map((m) => m.text), ['first', '', 'Answer one.', 'second', 'Answer two.']);
      expect(chat.turnSteps[2]?.map((s) => s.name), ['thinking', 'bash']);
      expect(chat.turnSteps[4]?.map((s) => s.name), ['thinking'], reason: 'nothing of the first turn');
    });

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
      // One block per reply: the earlier rounds (1, 2) are mid-reply and draw none; the final one (3) has it.
      expect([for (var i = 0; i < 4; i++) midReply(chat.path.messages, i)], [false, true, true, false]);
      // The block is kept under the reply's first message (node 1): the number the live reply had (its question's + 1).
      expect(replyFirstNode(chat.path.messages, 3), 1);

      // A display-only "Password entered" line after the turn's final message is not a turn
      // boundary: the steps stay keyed by the final assistant node.
      final withNote = ChatFile.parse(
        '$source\n{"type":"custom","id":"p1","parentId":"a3","timestamp":"2026-01-01T10:00:08.000Z",'
        '"customType":"runmyai-password-entered","data":{"jobId":"j1"}}',
      );
      expect(withNote.path.messages.map((m) => m.text), ['question', '', '', 'done', 'Password entered']);
      expect(withNote.path.turnSteps[3]?.map((s) => s.name), ['thinking', 'read', 'thinking', 'bash']);
      expect(midReply(withNote.path.messages, 3), isFalse, reason: 'a note line after the reply does not continue it');

      // A reply finished-job news started is a reply of its own, with its own steps.
      final wake = ChatFile.parse(
        '$source\n'
        '{"type":"custom_message","id":"n1","parentId":"a3","timestamp":"2026-01-01T10:01:00.000Z",'
        '"customType":"runmyai-job-notice","content":"Background job finished: sleep 5","display":false,'
        '"details":{"noticeIds":["x"],"wake":true}}\n'
        '{"type":"message","id":"a4","parentId":"n1","timestamp":"2026-01-01T10:01:02.000Z","message":'
        '{"role":"assistant","content":[{"type":"thinking","thinking":"it ended "},{"type":"text","text":"all good"}],'
        '"api":"openai-completions","provider":"tokenwing","model":"m","stopReason":"stop","timestamp":1767266462000}}',
      );
      final messages = wake.path.messages;
      expect(messages.map((m) => m.text), ['question', '', '', 'done', 'all good']);
      expect(messages.map((m) => m.wake), [false, false, false, false, true]);
      expect(midReply(messages, 3), isFalse, reason: 'the earlier reply ends before the news');
      expect(wake.path.turnSteps[3]?.map((s) => s.name), ['thinking', 'read', 'thinking', 'bash']);
      expect(wake.path.turnSteps[4]?.map((s) => s.name), ['thinking'], reason: 'only the news reply\'s own steps');
    });
  });
}
