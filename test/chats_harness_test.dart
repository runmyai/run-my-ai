// The chats state through the harness (lib/state/chats.dart): replies go through the harness client (never the
// direct engine reply), the engine is bound before each send and re-bound when it restarts, flips and edits use
// the harness commands, a message sent in another chat while one replies waits there and goes by itself, and a
// legacy (unconverted) chat takes no sends.
// Run: flutter test test/chats_harness_test.dart
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart' hide EnginePhase;
import 'package:runmyai/backend/backend.dart';
import 'package:runmyai/data/chat_store.dart';
import 'package:runmyai/data/models.dart';
import 'package:runmyai/data/storage.dart';
import 'package:runmyai/engine/engine_process.dart';
import 'package:runmyai/state/chats.dart';
import 'package:runmyai/state/jobs.dart';
import 'package:runmyai/state/library.dart';
import 'package:runmyai/state/providers.dart';
import 'package:runmyai/state/queue.dart';
import 'package:runmyai/system/folders.dart';
import 'package:runmyai/system/keep_awake.dart';
import 'package:runmyai/system/watch.dart';

import 'fake_harness_client.dart';
import 'system_paths.dart';

/// The app's folders inside the test's temp data folder.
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

/// The engine side: catalog/commands for the profiles, an engine that reports ready (its base address is the
/// fake's, since this is not the real engine backend), and a reply() that must never be used.
class _Backend implements Backend, EngineControl, VisionControl {
  final _state = Watch(const EngineState(EnginePhase.stopped));
  final _logChanged = Signal();
  final started = <String>[];

  @override
  Watchable<EngineState> get engineState => _state;
  @override
  List<String> get logLines => const [];
  @override
  Changes get logChanged => _logChanged;

  /// Marks the engine ready again (a restart): listeners are told.
  void readyAgain() =>
      _state.value = EngineState(EnginePhase.ready, modelId: 'm/f');

  @override
  Future<void> startEngine(
    ModelFile file,
    EngineRun run, {
    bool restart = false,
  }) async {
    started.add(file.id);
    _state.value = EngineState(EnginePhase.ready, modelId: file.id, run: run);
  }

  @override
  Future<void> stopEngine() async =>
      _state.value = const EngineState(EnginePhase.stopped);
  @override
  Future<void> eraseChatState(String chatId) async {}
  @override
  Future<void> setPinnedChats(List<String> chatIds) async {}
  @override
  Future<String?> reportedVersion() async => null;
  @override
  Watchable<VisionCapabilities> get visionCapabilities =>
      Watch(const VisionCapabilities(visionReady: true));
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
  Map<int, String> autoCommands(ModelFile file) => const {
    defaultContextLength: '-c $defaultContextLength',
  };
  @override
  int maxContext(ModelFile file) => defaultContextLength;
  /// The models the catalog lists (none by default).
  List<CatalogModel> catalog = const [];
  @override
  Future<List<CatalogModel>> loadCatalog() async => catalog;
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
  late Directory dir;
  late ChatStore store;
  late _Backend backend;
  late FakeHarnessClient client;
  late ProviderContainer container;

  Future<void> settle([int ms = 50]) =>
      Future<void>.delayed(Duration(milliseconds: ms));

  ChatsNotifier chats() => container.read(chatsProvider.notifier);
  ChatsState state() => container.read(chatsProvider);

  /// Ends the current fake turn with [text] written.
  Future<void> finishTurn([String text = 'reply']) async {
    final reply = client.replies.last;
    reply
      ..add(ReplyText(text))
      ..add(
        const ReplyDone({
          'predicted_n': 1,
          'predicted_ms': 100,
        }, finishReason: 'stop'),
      );
    await reply.close();
    await settle(80);
  }

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('runmyai-chats-harness-');
    store = await ChatStore.open(dir);
    backend = _Backend();
    client = FakeHarnessClient();
    container = ProviderContainer(
      overrides: [
        storageProvider.overrideWithValue(Storage(dir)),
        chatStoreProvider.overrideWithValue(store),
        backendProvider.overrideWithValue(backend),
        pickedModelProvider.overrideWithValue((model: model, file: file)),
        harnessChatClientProvider.overrideWithValue(client),
        foldersProvider.overrideWith(() => _Folders(dir.path)),
      ],
    );
    await settle();
  });

  tearDown(() async {
    container.dispose();
    await store.close();
    dir.deleteSync(recursive: true);
  });

  test('the engine ends mid-reply: the words stay as a paused reply with the reason, and Resume goes on', () async {
    await chats().send('hello', file);
    await settle(100);
    client.replies.last
      ..add(const ReplyText('Half an ans'))
      ..addError(const EngineGone());
    await client.replies.last.close();
    await settle(100);
    expect(state().replyingId, isNull);
    expect((state().open!.messages.last.text, state().open!.messages.last.stopped), ('Half an ans', true));
    expect((state().failure?.message, state().failure?.paused), ('The engine stopped unexpectedly.', true));
    expect(state().openPaused, isTrue, reason: 'Resume is offered beside the reason');
    chats().resume(file);
    await settle(100);
    expect(client.resumes, 1);
    expect(state().failure, isNull);
  });

  test('a send opens the harness on the new chat, binds the engine, and streams the reply', () async {
    expect(await chats().send('hello', file), isTrue);
    await settle(100);
    final id = state().openId!;
    expect(client.newSessionPaths, samePath(['${dir.path}/chats/Chat/$id/chat.jsonl']));
    // Its working folder is its own files/, created before the session (the harness refuses a missing one on reopen).
    expect(client.newSessionCwds, samePath(['${dir.path}/chats/Chat/$id/files']));
    expect(Directory('${dir.path}/chats/Chat/$id/files').existsSync(), isTrue);
    expect(client.setEngineCalls.single.conversationId, id);
    // The engine's model is selected for the session (Pi refuses to send without a selected model).
    expect(client.selectedModels, ['standin-model']);
    expect(client.commands.indexOf('set_model'), greaterThan(client.commands.indexOf('set_engine')));
    // The queue modes are pinned at every bind (right after the model): steering "all" (Pi's sentence-end
    // steering cut needs it), follow-ups one at a time (each Ctrl+Enter message gets its own reply).
    expect(
      client.commands,
      containsAllInOrder(['set_engine', 'set_model', 'set_steering_mode', 'set_follow_up_mode']),
      reason: 'the queue modes are pinned at bind, after set_model',
    );
    expect(client.steeringModes.last, 'all');
    expect(client.followUpModes.last, 'one-at-a-time', reason: 'waiting messages go one after the other, not together');
    expect(client.promptTexts, ['hello']);
    expect(backend.started, ['m/f']);
    expect(
      client.commands,
      contains('set_chat_meta'),
      reason: 'the snapshot is synced for the new chat',
    );

    await finishTurn('hi there');
    expect(state().open!.messages.map((m) => m.text), ['hello', 'hi there']);
    expect(state().failure, isNull);
    expect(state().replyingId, isNull);
  });

  test('the thinking switch is sent only for a model that has one', () async {
    for (final (kind, expected) in [(ModelThinking.always, null), (ModelThinking.none, null), (ModelThinking.optional, false)]) {
      final listed = CatalogModel(
        id: 'm', name: 'M', lab: 'L', madeBy: '', country: '', released: '', type: '', input: '', output: '',
        maxContext: '', parameters: '1B', activeParameters: '1B', files: const [file], thinking: kind,
      );
      backend.catalog = [listed];
      container.invalidate(catalogProvider);
      await container.read(catalogProvider.future);
      chats().newChat();
      chats().send('hi', file);
      await settle(120);
      expect(client.setEngineCalls.last.thinking, expected, reason: '$kind');
      await finishTurn();
    }
  });

  test('the model maker\'s sampling for the thinking state goes with the binding; none without its own', () async {
    final sets = samplingSetsFrom({
      'thinking': {'temperature': 1.0, 'top_p': 0.95, 'top_k': 20, 'min_p': 0},
      'noThinking': {'temperature': 0.7, 'top_p': 0.8, 'top_k': 20, 'min_p': 0, 'presence_penalty': 1.5},
    });
    for (final (sampling, expected) in [(sets, sets!.off), (null, null)]) {
      final listed = CatalogModel(
        id: 'm', name: 'M', lab: 'L', madeBy: '', country: '', released: '', type: '', input: '', output: '',
        maxContext: '', parameters: '1B', activeParameters: '1B', files: const [file],
        thinking: ModelThinking.optional, sampling: sampling,
      );
      backend.catalog = [listed];
      container.invalidate(catalogProvider);
      await container.read(catalogProvider.future);
      chats().newChat();
      chats().send('hi', file);
      await settle(120);
      // (thinking starts off for a model with a switch: its thinking-off set)
      expect(client.setEngineCalls.last.sampling, expected);
      await finishTurn();
    }
  });

  test('the thinking step shows as finished once the answer is being written', () async {
    chats().send('hi', file);
    await settle(120);
    final reply = client.replies.last;
    reply.add(const ReplyThinking('let me think'));
    await settle();
    expect(state().turnSteps.single.endedAt, isNull, reason: 'still thinking');
    reply.add(const ReplyText('The answer'));
    await settle();
    expect(state().turnSteps.single.endedAt, isNotNull, reason: 'the answer is being written: the header says so');
    await finishTurn();
  });

  test('Stop right after Send and a new message: only the new one is sent, once', () async {
    chats().send('hi', file);
    chats().pause();
    chats().send('hello', file);
    await settle(200);
    expect(client.promptTexts, ['hello']);
    await finishTurn();
    expect(state().replyingId, isNull);
  });

  test('a chat that cannot be opened in the harness says why, with Try again', () async {
    client.running = false;
    chats().send('hi', file);
    await settle(150);
    final failure = state().failure;
    expect(failure, isNotNull);
    expect(failure!.message, contains('The harness is not running.'));
    expect(client.promptTexts, isEmpty);
  });

  test('Try again after a failure before the harness had the message sends it, once', () async {
    client.running = false;
    chats().send('hi', file);
    await settle(150);
    expect(state().failure, isNotNull);
    expect([for (final m in state().open!.messages) m.text], contains('hi'), reason: 'the message stays on screen');
    client.running = true;
    await chats().retry();
    await settle(150);
    expect(client.promptTexts, ['hi']);
    expect(state().failure, isNull);
    await finishTurn();
    expect([for (final m in state().open!.messages) m.text].where((t) => t == 'hi'), hasLength(1));
  });

  test('a failed chat keeps its failure while another chat works, and shows it when opened again', () async {
    client.running = false;
    chats().send('in chat A', file);
    await settle(150);
    final a = state().openId!;
    expect(state().failure?.chatId, a);
    client.running = true;
    chats().newChat();
    chats().send('in chat B', file);
    await settle(150);
    await finishTurn();
    expect(state().failure, isNull, reason: 'chat B has no failure');
    await chats().open(a);
    await settle();
    expect(state().failure?.chatId, a, reason: 'chat A still has its failure and Try again');
  });

  test('Try again keeps the PC awake while it writes, and lets it sleep after', () async {
    final gate = KeepAwakeGate.instance;
    final baseline = gate.holds;
    chats().send('hi', file);
    await settle(150);
    client.replies.last.addError(const EngineFailure('engine broke'));
    await settle(150);
    expect(gate.holds, baseline);
    await chats().retry();
    await settle(150);
    expect(gate.holds, greaterThan(baseline), reason: 'the retried reply is being written');
    await finishTurn();
    expect(gate.holds, baseline);
  });

  test('the reading progress goes once the model starts thinking', () async {
    chats().send('hi', file);
    await settle(150);
    final reply = client.replies.last;
    reply.add(const ReplyProgress(processed: 100, total: 100));
    await settle();
    expect(state().promptProgress, isNotNull, reason: 'reading the prompt');
    reply.add(const ReplyThinking('hmm'));
    await settle();
    expect(state().promptProgress, isNull, reason: 'thinking now: the header must not say Reading');
    await finishTurn();
  });

  test('the reading percent counts the new part only and never goes back within one read', () async {
    chats().send('hi', file);
    await settle(150);
    final reply = client.replies.last;
    reply.add(const ReplyProgress(processed: 900, total: 1000, cached: 900));
    await settle();
    expect(state().readPercent, isNull, reason: 'the cached 90 % is not read again, and nothing new is read yet');
    reply.add(const ReplyProgress(processed: 950, total: 1000, cached: 900));
    await settle();
    expect(state().readPercent, 50.0);
    reply.add(const ReplyProgress(processed: 920, total: 1000, cached: 900));
    await settle();
    expect(state().readPercent, 50.0, reason: 'a late, lower number does not lower it');
    reply.add(const ReplyThinking('hmm'));
    await settle();
    expect(state().readPercent, isNull, reason: 'thinking now');
    await finishTurn();
  });

  test(
    'retry asks the harness to retry the failed entry in its conversation',
    () async {
      await chats().send('question', file);
      await settle(100);
      client.replies.last
        ..add(const ReplyText('par'))
        ..addError(const EngineFailure('engine died', log: ['tail']));
      await settle(80);
      expect(state().failure?.message, 'engine died');

      await chats().retry();
      await settle(100);
      expect(client.retryEntryIds, ['e1']);
      await finishTurn('recovered');
      expect(state().failure, isNull);
      expect(state().open!.messages.map((m) => m.text), [
        'question',
        'recovered',
      ]);
    },
  );

  test('a message sent in another chat waits there and goes by itself when the reply ends', () async {
    await chats().send('for a', file);
    final a = state().openId!;
    await settle(100);

    // A new chat while A replies; sending there queues instead of refusing.
    chats().newChat();
    expect(await chats().send('for b', file), isTrue);
    final b = state().openId!;
    expect(b, isNot(a));
    await settle(80);
    expect(client.promptTexts, ['for a'], reason: 'B has not been sent yet');
    expect(
      [
        for (final m
            in container.read(queueProvider)[b]?.messages ??
                const <QueuedMessage>[])
          m.text,
      ],
      ['for b'],
    );

    await finishTurn('a done');
    await settle(150);
    expect(client.promptTexts, ['for a', 'for b']);
    expect(
      client.newSessionPaths,
      contains(samePath('${dir.path}/chats/Chat/$b/chat.jsonl')),
    );
    expect(container.read(queueProvider)[b], isNull);
  });

  test('renaming and pinning a chat the harness has not open writes its own file', () async {
    await chats().send('for a', file);
    final a = state().openId!;
    await settle(100);
    await finishTurn('a done');
    chats().newChat();
    expect(await chats().send('for b', file), isTrue);
    final b = state().openId!;
    await settle(100);
    // The fake harness writes no file: a's chat.jsonl is made here, as the real one would be.
    final aPath = '${dir.path}/chats/Chat/$a/chat.jsonl';
    File(aPath).createSync(recursive: true);
    client.otherMetas.clear();
    client.metas.clear();

    chats().rename(a, 'Renamed A');
    chats().pin(a);
    await settle(80);
    final forA = [
      for (var i = 0; i < client.metas.length; i++)
        if (client.otherMetas[i] != null) (client.metas[i], client.otherMetas[i]!),
    ];
    expect(forA, isNotEmpty);
    expect([for (final e in forA) e.$2.sessionPath], everyElement(samePath(aPath)));
    expect(forA.every((e) => e.$2.chatId == a), isTrue);
    expect(forA.any((e) => e.$1['title'] == 'Renamed A'), isTrue);
    expect(forA.last.$1['pin'], 0);
    expect(client.otherMetas.where((o) => o?.chatId == b), isEmpty, reason: 'the open chat is written the usual way');
  });

  test('stopping a reply frees another chat\'s waiting message but holds this chat\'s own', () async {
    await chats().send('for a', file);
    final a = state().openId!;
    await settle(100);
    container.read(queueProvider.notifier).add(a, 'own next');

    chats().newChat();
    expect(await chats().send('for b', file), isTrue);
    await settle(80);

    chats().pause();
    await settle(150);
    expect(client.promptTexts, ['for a', 'for b']);
    final own = container.read(queueProvider)[a];
    expect(
      [for (final m in own?.messages ?? const <QueuedMessage>[]) m.text],
      ['own next'],
    );
    expect(
      own?.hold,
      QueueHold.stopped,
      reason: 'the stopped chat\'s own queue stays held',
    );
  });

  test(
    'an engine restart re-sends set_engine for the chat the harness is on',
    () async {
      await chats().send('hello', file);
      await settle(100);
      await finishTurn();
      final before = client.setEngineCalls.length;
      expect(before, 1);

      backend.readyAgain();
      await settle(100);
      expect(client.setEngineCalls.length, greaterThan(before));
    },
  );

  test('a legacy chat (conversion failed) takes no send', () async {
    // A fresh store over a folder holding an unconvertable old chat: shown through its legacy file.
    final dir2 = Directory.systemTemp.createTempSync('runmyai-chats-legacy-');
    addTearDown(() => dir2.deleteSync(recursive: true));
    final chatsDir = Directory('${dir2.path}/chats/Chat')
      ..createSync(recursive: true);
    File('${chatsDir.path}/Legacy.json').writeAsStringSync(
      jsonEncode({
        'format': 1,
        'id': '3002',
        'title': 'Legacy',
        'kind': 'chat',
        'created': '2026-01-01T10:00:00.000Z',
        'updated': '2026-01-01T10:00:00.000Z',
        'messages': [
          {
            'node': 0,
            'role': 'user',
            'text': 'see',
            'attachments': [
              {
                'id': 'a',
                'name': 'gone.png',
                'kind': 'image',
                'mimeType': 'image/png',
                'sizeBytes': 3,
                'imageParts': [
                  {
                    'mimeType': 'image/png',
                    'width': 1,
                    'height': 1,
                    'estimatedTokens': 1,
                    'storagePath': '3002/gone.png',
                  },
                ],
              },
            ],
          },
          {'node': 1, 'parent': 0, 'role': 'assistant', 'text': 'sad'},
        ],
      }),
    );
    final store2 = await ChatStore.open(dir2);
    addTearDown(store2.close);
    expect(store2.legacyChats, ['3002']);

    final container2 = ProviderContainer(
      overrides: [
        storageProvider.overrideWithValue(Storage(dir2)),
        chatStoreProvider.overrideWithValue(store2),
        backendProvider.overrideWithValue(backend),
        pickedModelProvider.overrideWithValue((model: model, file: file)),
        harnessChatClientProvider.overrideWithValue(client),
        foldersProvider.overrideWith(() => _Folders(dir2.path)),
      ],
    );
    addTearDown(container2.dispose);
    final chats2 = container2.read(chatsProvider.notifier);
    await chats2.open('3002');
    await settle(80);
    expect(await chats2.send('anyone there?', file), isFalse);
    expect(client.promptTexts, isEmpty);
  });

  test('a password wait sets the waiting question only for the replying chat\'s own session', () async {
    expect(await chats().send('hello', file), isTrue);
    await settle(100);
    container.read(jobsProvider);
    final chatId = state().openId!;
    // A job on another session waits for a password: not this reply's question.
    client.emitEvent({
      'type': 'job_started',
      'jobId': 'job-other',
      'sessionId': 'sess-elsewhere',
      'command': 'ssh elsewhere',
    });
    await settle();
    client.emitEvent({'type': 'job_password_wait', 'jobId': 'job-other', 'promptTail': 'Password: '});
    await settle();
    expect(state().waitingQuestion, isNull);

    // The replying session's own job: the question is set.
    client.emitEvent({
      'type': 'job_started',
      'jobId': 'job-own',
      'sessionId': client.sessionId,
      'command': 'ssh own',
    });
    await settle();
    client.emitEvent({'type': 'job_password_wait', 'jobId': 'job-own', 'promptTail': 'Password: '});
    await settle();
    expect(state().waitingQuestion, 'Password: ');
    expect(chatId, isNotEmpty);
    await finishTurn();
  });
}
