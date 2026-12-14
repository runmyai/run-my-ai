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
import 'package:runmyai/state/library.dart';
import 'package:runmyai/state/providers.dart';
import 'package:runmyai/state/queue.dart';
import 'package:runmyai/system/folders.dart';
import 'package:runmyai/system/watch.dart';

import 'fake_harness_client.dart';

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

  test('a send opens the harness on the new chat, binds the engine, and streams the reply', () async {
    expect(await chats().send('hello', file), isTrue);
    await settle(100);
    final id = state().openId!;
    expect(client.newSessionPaths, ['${dir.path}/chats/Chat/$id/chat.jsonl']);
    // Its working folder is its own files/, created before the session (the harness refuses a missing one on reopen).
    expect(client.newSessionCwds, ['${dir.path}/chats/Chat/$id/files']);
    expect(Directory('${dir.path}/chats/Chat/$id/files').existsSync(), isTrue);
    expect(client.setEngineCalls.single.conversationId, id);
    // The engine's model is selected for the session (Pi refuses to send without a selected model).
    expect(client.selectedModels, ['standin-model']);
    expect(client.commands.indexOf('set_model'), greaterThan(client.commands.indexOf('set_engine')));
    // The design pins both queue modes to "all" at every bind (right after the model): without them Pi's
    // sentence-end steering cut never happens.
    expect(
      client.commands,
      containsAllInOrder(['set_engine', 'set_model', 'set_steering_mode', 'set_follow_up_mode']),
      reason: 'the queue modes are pinned at bind, after set_model',
    );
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

  test('regenerate and flips go through the harness by entry id', () async {
    await chats().send('question', file);
    await settle(100);
    await finishTurn('answer one');

    chats().regenerate(1, file);
    await settle(100);
    expect(client.regenEntryIds, ['e1']);
    await finishTurn('answer again');
    expect(state().open!.messages.map((m) => m.text), [
      'question',
      'answer again',
    ]);

    await chats().flip(1, -1);
    await settle(100);
    expect(client.selectedVersions, ['e1']);
    expect(state().open!.messages.map((m) => m.text), [
      'question',
      'answer one',
    ]);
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
      contains('${dir.path}/chats/Chat/$b/chat.jsonl'),
    );
    expect(container.read(queueProvider)[b], isNull);
  });

  test('stopping a reply frees another chat\'s waiting message but holds this chat\'s own', () async {
    await chats().send('for a', file);
    final a = state().openId!;
    await settle(100);
    container.read(queueProvider.notifier).add(a, 'own next');

    chats().newChat();
    expect(await chats().send('for b', file), isTrue);
    await settle(80);

    chats().stop();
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
}
