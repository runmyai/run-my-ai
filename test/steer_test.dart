// Enter steers and Ctrl+Enter follows up while a reply is
// written (lib/state/chats.dart, lib/ui/pages/chat_page.dart wiring), unread
// steering above the box, Stop re-holding unread steering, the model-working
// keep-awake acquire, the runmyai-steer display entry and the interrupted
// mark in the reader, and the background dot.
// Run: flutter test test/steer_test.dart
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart' hide EnginePhase;
import 'package:runmyai/backend/backend.dart';
import 'package:runmyai/data/attachments.dart';
import 'package:runmyai/data/chat_file.dart';
import 'package:runmyai/data/chat_store.dart';
import 'package:runmyai/data/models.dart';
import 'package:runmyai/data/quote_row.dart';
import 'package:runmyai/data/storage.dart';
import 'package:runmyai/harness/harness_chat_client.dart';
import 'package:runmyai/state/chats.dart';
import 'package:runmyai/state/library.dart';
import 'package:runmyai/state/notifications.dart';
import 'package:runmyai/state/prefs.dart';
import 'package:runmyai/state/providers.dart';
import 'package:runmyai/state/queue.dart';
import 'package:runmyai/system/folders.dart';
import 'package:runmyai/system/keep_awake.dart';
import 'package:runmyai/system/watch.dart';

import 'fake_harness_client.dart';

class _Folders extends FoldersNotifier {
  _Folders(this.root);
  final String root;
  @override
  FolderSet build() => FolderSet(
        main: root,
        models: '$root/models',
        chats: '$root/chats',
        cache: '$root/cache',
      );
}

class _Backend implements Backend, EngineControl {
  final _state = Watch(const EngineState(EnginePhase.stopped));
  final _logChanged = Signal();

  @override
  Watchable<EngineState> get engineState => _state;
  @override
  List<String> get logLines => const [];
  @override
  Changes get logChanged => _logChanged;
  /// While set, the model is still loading: the start waits for it.
  Completer<void>? loading;
  @override
  Future<void> startEngine(ModelFile file, EngineRun run, {bool restart = false}) async {
    await loading?.future;
    _state.value = EngineState(EnginePhase.ready, modelId: file.id, run: run);
  }
  @override
  Future<void> stopEngine() async => _state.value = const EngineState(EnginePhase.stopped);
  @override
  Future<void> eraseChatState(String chatId) async {}
  @override
  Future<void> setPinnedChats(List<String> chatIds) async {}
  @override
  Future<String?> reportedVersion() async => null;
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
    thinking: ModelThinking.optional,
    thinkingLevels: ['low', 'xhigh'],
  );

  late Directory dir;
  late ChatStore store;
  late FakeHarnessClient client;
  late StreamController<ReplyEvent> held;
  late ProviderContainer container;
  late _Backend backend;

  Future<void> settle([int ms = 60]) => Future<void>.delayed(Duration(milliseconds: ms));
  ChatsNotifier chats() => container.read(chatsProvider.notifier);
  ChatsState state() => container.read(chatsProvider);

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('runmyai-h09-steer-');
    store = await ChatStore.open(dir);
    client = FakeHarnessClient();
    held = StreamController<ReplyEvent>();
    client.heldOf = () => held;
    container = ProviderContainer(
      overrides: [
        storageProvider.overrideWithValue(Storage(dir)),
        chatStoreProvider.overrideWithValue(store),
        backendProvider.overrideWithValue(backend = _Backend()),
        pickedModelProvider.overrideWithValue((model: model, file: file)),
        harnessChatClientProvider.overrideWithValue(client),
        catalogFilesProvider.overrideWithValue({file.id: (model: model, file: file)}),
        foldersProvider.overrideWith(() => _Folders(dir.path)),
      ],
    );
    await settle();
  });

  tearDown(() async {
    container.dispose();
    await client.dispose();
    await store.close();
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });

  Future<String> sendHeld() async {
    expect(await chats().send('hello', file), isTrue);
    await settle(100);
    return state().openId!;
  }

  test('Enter while replying steers: recorded, shown pending, delivered as a user message after the reply', () async {
    final id = await sendHeld();
    expect(state().replyingId, id);

    expect(await chats().steer('change course'), isTrue);
    expect(client.steers, ['change course']);
    expect(state().pendingSteering, ['change course']);

    // The harness still holds it queued, then delivers it (queue_update empties).
    client.emitEvent({'type': 'queue_update', 'steering': ['change course'], 'followUp': <String>[]});
    await settle();
    expect(state().pendingSteering, ['change course']);
    client.emitEvent({'type': 'queue_update', 'steering': <String>[], 'followUp': <String>[]});
    await settle();
    // Taken by the model: still shown (faded in the chat) until its message is in the chat.
    expect(state().pendingSteering, ['change course']);

    // Delivery comes with the run's own breaks: the user message, then the next reply.
    held
      ..add(const ReplyText('the answer'))
      ..add(const ReplyUserMessage('change course'))
      ..add(const ReplyNextMessage())
      ..add(const ReplyText(' and more'))
      ..add(const ReplyDone({'predicted_n': 1, 'predicted_ms': 100}, finishReason: 'stop'));
    await held.close();
    await settle(100);
    expect(state().open!.messages.map((m) => m.text), ['hello', 'the answer', 'change course', ' and more']);
    expect(state().open!.messages.map((m) => m.role), [Role.user, Role.assistant, Role.user, Role.assistant]);
    expect(state().pendingSteering, isEmpty, reason: 'in the chat now: no longer unread');
  });

  test('a steered run’s live bubbles equal the file read back (roles, texts, interrupted, nodes)', () async {
    expect(await chats().send('slow story', file), isTrue);
    await settle(100);
    const note = "The user sent a new message while you were working: 'please also add a line'.";
    held
      ..add(const ReplyText('Hello. '))
      ..add(const ReplyUserMessage(note))
      ..add(const ReplyNextMessage(interrupted: true))
      ..add(const ReplyText('and more'))
      ..add(const ReplyDone({'predicted_n': 2, 'predicted_ms': 200}, finishReason: 'stop'));
    await held.close();
    await settle(120);

    final shown = state().open!.messages;
    expect(shown.map((m) => m.role), [Role.user, Role.assistant, Role.user, Role.assistant]);
    expect(shown.map((m) => m.text), ['slow story', 'Hello. ', note, 'and more']);
    expect(shown[1].interrupted, isTrue, reason: 'the cut reply carries the Interrupted mark');
    expect(shown[3].interrupted, isFalse);

    final path = await store.path(state().openId!);
    final readBack = path.messages;
    expect(
      readBack.map((m) => (m.role, m.text, m.interrupted, m.node)).toList(),
      shown.map((m) => (m.role, m.text, m.interrupted, m.node)).toList(),
      reason: 'the open chat after the run equals the file read back',
    );
  });

  test('the work before a message sent mid-task stays with the answer above it', () async {
    expect(await chats().send('make it', file), isTrue);
    await settle(100);
    held
      ..add(const ReplyText('First the plan, which is a long sentence. '))
      ..add(const ReplyToolStart(callId: 'c1', name: 'write', label: 'Write', argsText: 'a.ts'))
      ..add(const ReplyToolStart(callId: 'c2', name: 'bash', label: 'Bash', argsText: 'npm test'))
      ..add(const ReplyToolEnd(callId: 'c1', name: 'write', label: 'Write', resultText: 'ok'))
      ..add(const ReplyUserMessage('which enemies?'))
      ..add(const ReplyNextMessage())
      ..add(const ReplyToolEnd(callId: 'c2', name: 'bash', label: 'Bash', resultText: 'late'))
      ..add(const ReplyText('A walker.'))
      ..add(const ReplyToolStart(callId: 'c3', name: 'edit', label: 'Edit', argsText: 'b.ts'));
    await settle(60);
    final shown = state().open!.messages;
    expect(shown.map((m) => m.text), ['make it', 'First the plan, which is a long sentence. ', 'which enemies?', 'A walker.']);
    expect([for (final s in state().turnSteps) (s.callId, s.textBefore)], [('c3', 9)]);
    final before = state().earlierSteps[shown[1].node]!;
    expect([for (final s in before) (s.callId, s.resultText)], [('c1', 'ok'), ('c2', 'late')]);
    expect(state().answerStartedAt, isNotNull);
    held.add(const ReplyDone({'predicted_n': 1, 'predicted_ms': 100}, finishReason: 'stop'));
    await held.close();
    await settle(100);
    expect(state().earlierSteps, isEmpty);
    expect(state().turnSteps, isEmpty);
    expect(state().answerStartedAt, isNull);
  });

  test('a second steer after the first one is delivered is still steered, not queued', () async {
    final id = await sendHeld();
    expect(await chats().steer('first change'), isTrue);
    held
      ..add(const ReplyUserMessage('first change'))
      ..add(const ReplyNextMessage());
    await settle();
    expect(replyShown(state()), isTrue, reason: 'the shown version follows the steered run');
    expect(await chats().steer('second change'), isTrue);
    expect(client.steers, ['first change', 'second change']);
    expect(container.read(queueProvider)[id], isNull, reason: 'not sent to the app queue');
    held
      ..add(const ReplyUserMessage('second change'))
      ..add(const ReplyNextMessage())
      ..add(const ReplyText('done'))
      ..add(const ReplyDone({'predicted_n': 1, 'predicted_ms': 100}, finishReason: 'stop'));
    await held.close();
    await settle(120);
    expect(state().replyingId, isNull);
  });

  test('Ctrl+Enter while replying follows up, not the app queue', () async {
    await sendHeld();
    expect(await chats().followUp('and then this'), isTrue);
    expect(client.followUps, ['and then this']);
    expect(state().pendingFollowUps, ['and then this']);
    expect(container.read(queueProvider)[state().openId], isNull);
    held
      ..add(const ReplyText('ok'))
      ..add(const ReplyDone({'predicted_n': 1, 'predicted_ms': 100}, finishReason: 'stop'));
    await held.close();
    await settle(100);
    expect(state().replyingId, isNull);
  });

  test('a message sent while the model loads waits for the turn to open, then goes to the harness', () async {
    backend.loading = Completer<void>();
    expect(await chats().send('hello', file), isTrue);
    await settle();
    expect(await chats().followUp('while loading'), isTrue);
    expect(client.followUps, isEmpty, reason: 'the harness is not on this chat yet');
    expect(state().pendingFollowUps, ['while loading'], reason: 'shown above the box meanwhile');
    backend.loading!.complete();
    await settle(100);
    expect(client.followUps, ['while loading']);
    expect(container.read(queueProvider)[state().openId], isNull);
  });

  test('a waiting message is listed once, also when the harness lists it before it answers', () async {
    client.queueUpdates = true;
    await sendHeld();
    expect(await chats().followUp('and then this'), isTrue);
    await settle();
    expect(state().pendingFollowUps, ['and then this']);
    held
      ..add(const ReplyText('ok'))
      ..add(const ReplyDone({'predicted_n': 1, 'predicted_ms': 100}, finishReason: 'stop'));
    await held.close();
    await settle(100);
  });

  test('steer and followUp refuse when this chat is not the replying one', () async {
    expect(await chats().steer('nowhere'), isFalse);
    await sendHeld();
    // Open a new chat view while the first replies: steering that chat refuses.
    chats().newChat();
    expect(await chats().steer('wrong chat'), isFalse);
    expect(client.steers, isEmpty);
  });

  test('Stop takes unread steering back into the on-hold queue, not sent by itself', () async {
    final id = await sendHeld();
    expect(await chats().steer('unsent steer'), isTrue);
    client.clearSteering = ['unsent steer'];
    chats().pause();
    await settle(120);
    final queue = container.read(queueProvider)[id];
    expect(queue?.hold, QueueHold.stopped);
    expect(queue?.messages.map((m) => m.text), ['unsent steer']);
    expect(state().pendingSteering, isEmpty);
    expect(state().replyingId, isNull);
  });

  const sheet = ChatAttachment(
    id: 'x',
    name: 'towns.csv',
    kind: AttachmentKind.text,
    mimeType: 'text/csv',
    sizeBytes: 9,
    extractedText: 'a,b',
  );

  test('a message sent into a reply takes its files along, and shows with them and its own text', () async {
    await sendHeld();
    expect(await chats().steer('read this', attachments: const [sheet]), isTrue);
    expect(await chats().followUp('and again', attachments: const [sheet]), isTrue);
    for (final s in client.sentFiles) {
      expect(s.attachments, [sheet]);
      expect(s.content!.map((p) => (p as HarnessTextPart).text).first, contains('towns.csv'));
    }
    held
      ..add(const ReplyText('ok'))
      ..add(const ReplyUserMessage('read this'))
      ..add(const ReplyNextMessage())
      ..add(const ReplyText('done'));
    await settle();
    final shown = state().open!.messages;
    expect(shown.map((m) => (m.text, m.attachments.length)), [('hello', 0), ('ok', 0), ('read this', 1), ('done', 0)]);
  });

  test('Stop keeps the files and quotes of a message the model never read', () async {
    final id = await sendHeld();
    const row = QuoteRow(quote: 'sky', source: 'from your earlier reply', comment: 'why?');
    await chats().steer('read this', attachments: const [sheet], rows: const [row]);
    client.clearSteering = [client.steers.single];
    chats().pause();
    await settle(120);
    final waiting = container.read(queueProvider)[id]!.messages.single;
    expect(waiting.text, 'read this');
    expect(waiting.attachments, [sheet]);
    expect(waiting.rows.single.quote, 'sky');
  });

  test('the model-working keep-awake acquire is held during the reply and released after', () async {
    final gate = KeepAwakeGate.instance;
    final baseline = gate.holds;
    await sendHeld();
    expect(gate.holds, greaterThan(baseline), reason: 'a reply is being written');
    held
      ..add(const ReplyText('ok'))
      ..add(const ReplyDone({'predicted_n': 1, 'predicted_ms': 100}, finishReason: 'stop'));
    await held.close();
    await settle(120);
    expect(gate.holds, baseline);
  });

  test('a waiting message taken back leaves the list with its files and quotes, and is not sent', () async {
    client.queueUpdates = true;
    await sendHeld();
    const row = QuoteRow(quote: 'a line', source: 's', comment: 'why?');
    expect(await chats().followUp('later', rows: const [row]), isTrue);
    await settle(20);
    final listed = state().pendingFollowUps.single;
    final back = await chats().takeBackFollowUp(listed);
    await settle(20);
    expect(back!.text, 'later');
    expect(back.rows.single.comment, 'why?');
    expect(state().pendingFollowUps, isEmpty);
    expect(client.followUps, isEmpty);
  });

  test('a compaction during a reply puts its line above the reply; one that made nothing shorter does not', () async {
    await sendHeld();
    held
      ..add(const ReplyCompacting(true))
      ..add(const ReplyCompacting(false));
    await settle();
    expect(state().open!.notes, isEmpty);
    held
      ..add(const ReplyCompacting(true))
      ..add(const ReplyCompacting(false, compacted: true));
    await settle();
    final note = state().open!.notes.single;
    expect([note.compacted, note.afterNode], [true, state().open!.messages.first.node]);
    // It stays while the reply goes on.
    held.add(const ReplyText('more words'));
    await settle(200);
    expect(state().open!.messages.last.text, contains('more words'));
    expect(state().open!.notes, hasLength(1));
  });

  test('a chat is read again for another thinking level than its last turn ran with, until the user agreed', () async {
    expect(chats().rereadsWith('low'), isFalse, reason: 'a new chat');
    await sendHeld();
    expect(chats().ranThinking, 'off');
    expect(chats().rereadsWith('off'), isFalse);
    expect(chats().rereadsWith('low'), isTrue, reason: 'after one message already');
    chats().agreeThinking('low');
    expect(chats().rereadsWith('low'), isFalse);
    expect(chats().rereadsWith('xhigh'), isTrue);
    held.add(const ReplyDone({}, finishReason: 'stop'));
    await held.close();
    await settle();
    // The next turn runs with it: from then on the old one is the one that costs.
    container.read(prefsProvider.notifier).setThinking('m', 'low');
    held = StreamController<ReplyEvent>();
    expect(await chats().send('two', file), isTrue);
    await settle(100);
    expect(chats().ranThinking, 'low');
    expect(chats().rereadsWith('off'), isTrue);
    chats().newChat();
    expect(chats().rereadsWith('xhigh'), isFalse);
  });

  test('the openings of a new chat are saved ahead for every thinking level, in a hidden chat that is gone after', () async {
    final run = chats().prepareOpenings(file);
    await settle(150);
    expect(client.openings.single, [(on: false, effort: null), (on: true, effort: 'low'), (on: true, effort: 'xhigh')]);
    expect(state().chats, isEmpty);
    expect(state().replyingId, isNull);
    held.add(const ReplyDone({}, finishReason: 'stop'));
    await held.close();
    await run;
    expect(Directory('${dir.path}/harness/openings').existsSync(), isFalse);
    // The next chat is opened in the harness as always.
    held = StreamController<ReplyEvent>();
    expect(await chats().send('one', file), isTrue);
    await settle(150);
    expect(client.replies, hasLength(2));
    expect(client.openings, hasLength(1), reason: 'an ordinary turn asks for none');
  });

  test('a message sent while the openings are saved ends that and goes first', () async {
    final run = chats().prepareOpenings(file);
    await settle(150);
    expect(client.replies, hasLength(1));
    held = StreamController<ReplyEvent>();
    expect(await chats().send('first', file), isTrue);
    await run;
    await settle(200);
    expect(client.replies, hasLength(2));
    expect(state().replyingId, isNotNull);
    expect(state().open!.messages.first.text, 'first');
  });

  test('a message sent while the chat is compacted waits for that, and goes out then', () async {
    expect(await chats().send('one', file), isTrue);
    await settle(100);
    held.add(const ReplyDone({'predicted_n': 1, 'predicted_ms': 100}, finishReason: 'stop'));
    await held.close();
    await settle(150);
    final chatId = state().openId!;
    client.compactGate = Completer<void>();
    unawaited(chats().compactIdle(chatId));
    await settle(30);
    expect(state().idleCompacting?.chatId, chatId);
    final before = client.replies.length;
    held = StreamController<ReplyEvent>();
    unawaited(chats().send('two', file));
    await settle(150);
    expect(client.replies, hasLength(before));
    expect(state().compactingHere, isTrue);
    client.compactGate!.complete();
    await settle(150);
    expect(client.replies, hasLength(before + 1));
    expect(state().compactingHere, isFalse);
    client.replies.last.add(const ReplyDone({'predicted_n': 1, 'predicted_ms': 100}, finishReason: 'stop'));
    await client.replies.last.close();
    await settle(100);
  });

  test('Compact with nothing replying: the model is loaded, then the chat is compacted and read, with how far it is', () async {
    await sendHeld();
    held.add(const ReplyDone({'predicted_n': 1, 'predicted_ms': 100}, finishReason: 'stop'));
    await held.close();
    await settle(150);
    final chatId = state().openId!;
    await backend.stopEngine();
    backend.loading = Completer<void>();
    client.compactGate = Completer<void>();
    unawaited(chats().compactIdle(chatId));
    await settle();
    expect([state().loadingModel, client.compactCalls], ['M', 0]);
    backend.loading!.complete();
    await settle();
    expect([state().loadingModel, client.compactCalls, state().compactReading], [null, 1, false]);
    client.onCompactRead!(const ReplyProgress(processed: 5, total: 100, cached: 0, millis: 1));
    expect(state().readPercent, isNull, reason: 'what is read for the notes is part of the compacting');
    client.onCompactRead!(null);
    client.onCompactRead!(const ReplyProgress(processed: 45, total: 100, cached: 0, millis: 1));
    expect([state().compactReading, state().readPercent], [true, 45]);
    client.compactGate!.complete();
    await settle();
    expect([state().compactReading, state().readPercent, state().idleCompacting], [false, null, null]);
  });

  test('a compaction inside a reply: compacting, then how far the reading is, then its line', () async {
    await sendHeld();
    held
      ..add(const ReplyCompacting(true))
      ..add(const ReplyProgress(processed: 30, total: 100, cached: 0, millis: 1));
    await settle();
    expect([state().compactingHere, state().compactReading, state().readPercent], [true, false, null]);
    held
      ..add(const ReplyCompacting(true, reading: true))
      ..add(const ReplyProgress(processed: 60, total: 100, cached: 0, millis: 1));
    await settle();
    expect([state().compactReading, state().readPercent, state().open!.notes.length], [true, 60, 0]);
    held.add(const ReplyCompacting(false, compacted: true));
    await settle();
    expect([state().compactingHere, state().compactReading, state().readPercent], [false, false, null]);
    expect(state().open!.notes, hasLength(1));
  });

  test('a waiting message the model already has is not taken back', () async {
    client.queueUpdates = true;
    await sendHeld();
    await chats().followUp('later');
    client.takesBack = false;
    expect(await chats().takeBackFollowUp('later'), isNull);
  });

  test('a waiting skill message is shown and comes back as it was typed', () {
    const wire = '<skill name="review" location="/s/SKILL.md">\nReferences are relative to /s.\n\nbody\n</skill>';
    expect(ChatsNotifier.typedText('$wire\n\nthis file'), '/skill:review this file');
    expect(ChatsNotifier.typedText(wire), '/skill:review');
    expect(ChatsNotifier.typedText('plain <skill>'), 'plain <skill>');
  });

  group('reader: steer display entries and the interrupted mark', () {
    String entry(Map<String, Object?> e) => jsonEncode(e);
    String line(String id, String? parent, Map<String, Object?> body) {
      final m = {'id': id, 'timestamp': '2026-01-01T10:00:00.000Z', ...body};
      if (parent != null) m['parentId'] = parent;
      return entry(m);
    }

    test('the shown path carries the synthetic user message and the interrupted flag', () {
      final usage = {
        'input': 0,
        'output': 0,
        'cacheRead': 0,
        'cacheWrite': 0,
        'totalTokens': 0,
        'cost': {'input': 0, 'output': 0, 'cacheRead': 0, 'cacheWrite': 0, 'total': 0},
      };
      final source = [
        entry({'type': 'session', 'version': 3, 'id': 'chat-1', 'timestamp': '2026-01-01T10:00:00.000Z', 'cwd': '/tmp/chat-1/files'}),
        line('m1', null, {
          'type': 'message',
          'message': {'role': 'user', 'content': [{'type': 'text', 'text': 'do it'}], 'timestamp': 0},
        }),
        line('m2', 'm1', {
          'type': 'message',
          'message': {
            'role': 'assistant',
            'content': [
              {'type': 'thinking', 'thinking': "thought\n\nThe user just said: 'change course'", 'thinkingSignature': 'reasoning_content'},
              {'type': 'text', 'text': 'cut off'},
            ],
            'api': 'openai-completions',
            'provider': 'tokenwing',
            'model': 'qwen3.8-flash-next',
            'usage': usage,
            'stopReason': 'aborted',
            'timestamp': 1,
          },
        }),
        line('x1', 'm2', {'type': 'custom', 'customType': 'runmyai-interrupted', 'data': {'entryId': 'm2'}}),
        line('s1', 'x1', {
          'type': 'custom_message',
          'customType': 'runmyai-steer',
          'content': 'change course',
          'display': true,
        }),
        line('m3', 's1', {
          'type': 'message',
          'message': {'role': 'user', 'content': [{'type': 'text', 'text': 'next question'}], 'timestamp': 2},
        }),
      ].join('\n');

      final chat = ChatFile.parse(source);
      final shownRoles = chat.path.messages.map((m) => m.role).toList();
      final shownTexts = chat.path.messages.map((m) => m.text).toList();
      expect(shownTexts, containsAllInOrder(['do it', 'cut off', 'change course', 'next question']));
      expect(shownRoles, [Role.user, Role.assistant, Role.user, Role.user]);
      final cut = chat.messages.firstWhere((m) => m.node == 1);
      expect(cut.interrupted, isTrue);
      final steerShown = chat.path.messages.firstWhere((m) => m.text == 'change course');
      expect(steerShown.node, isNull, reason: 'a display-only entry has no node of its own');
    });

    test('a note-carrying steering entry shows the user’s own words (runmyai-steer-text)', () {
      final usage = {
        'input': 0,
        'output': 0,
        'cacheRead': 0,
        'cacheWrite': 0,
        'totalTokens': 0,
        'cost': {'input': 0, 'output': 0, 'cacheRead': 0, 'cacheWrite': 0, 'total': 0},
      };
      const note =
          "The user sent a new message while you were working: 'please also add a line'. "
          'Read it and adjust your work to it.';
      final source = [
        entry({'type': 'session', 'version': 3, 'id': 'chat-1', 'timestamp': '2026-01-01T10:00:00.000Z', 'cwd': '/tmp/chat-1/files'}),
        line('m1', null, {
          'type': 'message',
          'message': {'role': 'user', 'content': [{'type': 'text', 'text': 'slow story'}], 'timestamp': 0},
        }),
        line('m2', 'm1', {
          'type': 'message',
          'message': {
            'role': 'assistant',
            'content': [{'type': 'text', 'text': 'Hello. '}],
            'api': 'openai-completions',
            'provider': 'tokenwing',
            'model': 'qwen3.8-flash-next',
            'usage': usage,
            'stopReason': 'aborted',
            'timestamp': 1,
          },
        }),
        line('x1', 'm2', {'type': 'custom', 'customType': 'runmyai-interrupted', 'data': {'entryId': 'm2'}}),
        line('m3', 'x1', {
          'type': 'message',
          'message': {'role': 'user', 'content': [{'type': 'text', 'text': note}], 'timestamp': 2},
        }),
        line('x2', 'm3', {
          'type': 'custom',
          'customType': 'runmyai-steer-text',
          'data': {'entryId': 'm3', 'text': 'please also add a line'},
        }),
        line('m4', 'x2', {
          'type': 'message',
          'message': {
            'role': 'assistant',
            'content': [{'type': 'text', 'text': 'and more'}],
            'api': 'openai-completions',
            'provider': 'tokenwing',
            'model': 'qwen3.8-flash-next',
            'usage': usage,
            'stopReason': 'stop',
            'timestamp': 3,
          },
        }),
      ].join('\n');

      final chat = ChatFile.parse(source);
      expect(chat.path.messages.map((m) => m.text), ['slow story', 'Hello. ', 'please also add a line', 'and more']);
      final steered = chat.messages.firstWhere((m) => m.node == 2);
      expect(steered.text, 'please also add a line', reason: 'the persisted note stays for the model; the screen shows what the user typed');
      expect(steered.node, 2);
    });
  });

  group('notifications', () {
    late _FakePlatform platform;

    ProviderContainer notificationContainer() {
      platform = _FakePlatform();
      return ProviderContainer(
        overrides: [
          storageProvider.overrideWithValue(Storage(dir)),
          chatStoreProvider.overrideWithValue(store),
          backendProvider.overrideWithValue(_Backend()),
          notificationsPlatformProvider.overrideWithValue(platform),
        ],
      );
    }

    test('focused: the dot still marks the unopened chat', () {
      final c = notificationContainer();
      addTearDown(c.dispose);
      platform.focused = true;
      c.read(notificationsProvider.notifier).done('chat-1');
      expect(c.read(notificationsProvider)['chat-1'], NeedsYouKind.done);
    });

    test('the dot clears when the chat opens', () {
      final c = notificationContainer();
      addTearDown(c.dispose);
      platform.focused = false;
      c.read(notificationsProvider.notifier).needsYou('chat-1', NeedsYouKind.stuck);
      expect(c.read(notificationsProvider)['chat-1'], NeedsYouKind.stuck);
      c.read(notificationsProvider.notifier).clearFor('chat-1');
      expect(c.read(notificationsProvider), isEmpty);
    });

    test('the switch off silences the dot', () {
      Storage(dir).writePrefs(PrefsData(backgroundNotifications: false));
      final c = notificationContainer();
      addTearDown(c.dispose);
      platform.focused = false;
      c.read(notificationsProvider.notifier).done('chat-1');
      expect(c.read(notificationsProvider), isEmpty);
    });
  });
}

class _FakePlatform implements NotificationsPlatform {
  bool focused = false;

  @override
  bool isFocused() => focused;
}
