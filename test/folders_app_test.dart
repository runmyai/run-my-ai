// Chat folders in the app (Projects): the folder button's state side — first pick sets the
// main folder (snapshot sync, sidebar group, empty AGENTS.md, harness cwd), extras add/remove,
// the main folder never re-picks, a missing main folder blocks sends with its dialog — and the
// widget side: the button only in Projects, folder drops split from files, the several-drop
// chooser, a Chat chat never gains a folder.
// Run: flutter test test/folders_app_test.dart
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart' hide EnginePhase;
import 'package:runmyai/backend/backend.dart';
import 'package:runmyai/backend/dummy_backend.dart';
import 'package:runmyai/data/attachments.dart';
import 'package:runmyai/data/chat_store.dart';
import 'package:runmyai/data/models.dart';
import 'package:runmyai/data/storage.dart';
import 'package:runmyai/harness/harness_chat_client.dart';
import 'package:runmyai/state/chats.dart';
import 'package:runmyai/state/drafts.dart';
import 'package:runmyai/state/library.dart';
import 'package:runmyai/state/providers.dart';
import 'package:runmyai/state/queue.dart';
import 'package:runmyai/state/section.dart';
import 'package:runmyai/state/today.dart';
import 'package:runmyai/system/watch.dart';
import 'package:runmyai/theme.dart';
import 'package:runmyai/ui/chat_list.dart';
import 'package:runmyai/ui/pages/chat_page.dart';
import 'package:runmyai/ui/shell.dart';
import 'package:runmyai/ui/welcome.dart';

import 'fake_harness_client.dart';

/// The engine side for the state tests: ready on start, no direct reply path.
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

/// The stand-in backend with an instant reply (widget tests, as in attachments_ui_test).
class _Dummy extends DummyBackend {
  @override
  Stream<ReplyEvent> reply({
    required String chatId,
    required ModelFile model,
    required List<ChatMessage> messages,
    required EngineRun run,
    bool thinking = false,
    String? effort,
    int? maxTokens,
  }) => Stream.value(const ReplyText('ok'));
}

class _Today extends TodayNotifier {
  @override
  DateTime build() => DateTime(2026, 12, 15);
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

  group('folder state (no widgets)', () {
    late Directory dir;
    late ChatStore store;
    late FakeHarnessClient client;
    late ProviderContainer container;

    Future<void> settle([int ms = 50]) => Future<void>.delayed(Duration(milliseconds: ms));
    ChatsNotifier chats() => container.read(chatsProvider.notifier);
    ChatsState state() => container.read(chatsProvider);

    Future<void> finishTurn([String text = 'reply']) async {
      final reply = client.replies.last;
      reply
        ..add(ReplyText(text))
        ..add(const ReplyDone({'predicted_n': 1, 'predicted_ms': 100}, finishReason: 'stop'));
      await reply.close();
      await settle(80);
    }

    Directory picked(String name) => Directory('${dir.path}/picked/$name')..createSync(recursive: true);

    /// A Code (Projects) chat with one finished exchange; the harness is on it and idle.
    Future<String> codeChat() async {
      chats();
      container.read(sectionProvider.notifier).select(Section.code);
      await settle();
      expect(await chats().send('hello', file), isTrue);
      await settle(100);
      await finishTurn();
      return state().openId!;
    }

    setUp(() async {
      dir = Directory.systemTemp.createTempSync('runmyai-folders-');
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

    test('first pick sets main: state, snapshot sync, sidebar group, AGENTS.md, reopened cwd', () async {
      final id = await codeChat();
      // A code chat without a main folder runs in the shared Default files (as before).
      expect(client.newSessionCwds, ['${dir.path}/chats/Projects/Default/files']);

      final proj = picked('myproj');
      await chats().setMainFolder(id, proj.path);
      await settle();

      final info = state().byId(id)!;
      expect(info.mainFolder, proj.path);
      expect(info.extraFolders, isEmpty);
      // The snapshot sync (set_chat_meta) carries the folders.
      expect(client.metas.last['mainFolder'], proj.path);
      expect(client.metas.last['extraFolders'], isEmpty);
      // The harness was reopened on the chat with the main folder as cwd.
      expect(client.openedCwds, [proj.path]);
      expect(client.openedPaths, ['${dir.path}/chats/Projects/Default/$id/chat.jsonl']);
      // An empty AGENTS.md was created in the picked folder (silently).
      final agents = File('${proj.path}/AGENTS.md');
      expect(agents.existsSync(), isTrue);
      expect(agents.readAsStringSync(), isEmpty);
      // The sidebar groups it under the folder's name now.
      final groups = chatGroups(state(), DateTime(2026, 12, 15), const {});
      expect([for (final g in groups) g.heading], contains('myproj'));
      expect(state().projectGroups.single.heading, 'myproj');
      expect(state().projectGroups.single.chats.map((c) => c.id), [id]);

      // Persisted: a fresh store reads the folders back from the index.
      await store.flush();
      await store.close();
      store = await ChatStore.open(dir);
      expect(store.chats.firstWhere((c) => c.id == id).mainFolder, proj.path);
    });

    test('no AGENTS.md is created when a notes file already exists in any casing', () async {
      final id = await codeChat();
      final proj = picked('hasnotes');
      File('${proj.path}/CLAUDE.MD').writeAsStringSync('# mine');
      await chats().setMainFolder(id, proj.path);
      await settle();
      expect(state().byId(id)!.mainFolder, proj.path);
      expect(File('${proj.path}/AGENTS.md').existsSync(), isFalse);
      expect(File('${proj.path}/CLAUDE.MD').readAsStringSync(), '# mine');
    });

    test('the main folder is never re-picked; only a missing one can be replaced', () async {
      final id = await codeChat();
      final a = picked('one');
      final b = picked('two');
      await chats().setMainFolder(id, a.path);
      await chats().setMainFolder(id, b.path);
      await settle();
      expect(state().byId(id)!.mainFolder, a.path);

      // The folder goes away: a plain pick still cannot replace it...
      a.deleteSync(recursive: true);
      await chats().setMainFolder(id, b.path);
      await settle();
      expect(state().byId(id)!.mainFolder, a.path);
      // ...but the find-it path (replaceMissing) can.
      expect(client.openedCwds, [a.path]);
      await chats().setMainFolder(id, b.path, replaceMissing: true);
      await settle();
      expect(state().byId(id)!.mainFolder, b.path);
      expect(client.openedCwds, [a.path, b.path]);
    });

    test('extras add (deduped, never the main) and remove; both ignored while a reply runs', () async {
      final id = await codeChat();
      final main = picked('mainproj');
      final x = picked('extra-x');
      final y = picked('extra-y');
      await chats().setMainFolder(id, main.path);
      await settle();

      chats().addExtraFolders(id, [x.path, y.path, x.path, main.path]);
      await settle();
      expect(state().byId(id)!.extraFolders, [x.path, y.path]);
      expect(client.metas.last['extraFolders'], [x.path, y.path]);

      // While a reply is being written in the chat, add/remove are ignored.
      expect(await chats().send('again', file), isTrue);
      await settle(100);
      final z = picked('extra-z');
      chats().addExtraFolders(id, [z.path]);
      chats().removeExtraFolder(id, x.path);
      await settle();
      expect(state().byId(id)!.extraFolders, [x.path, y.path]);

      await finishTurn();
      chats().removeExtraFolder(id, x.path);
      await settle();
      expect(state().byId(id)!.extraFolders, [y.path]);
      expect(client.metas.last['extraFolders'], [y.path]);
    });

    test('a missing extra is pruned silently; a missing main is not', () async {
      final id = await codeChat();
      final main = picked('keepmain');
      final gone = picked('gone-extra');
      final kept = picked('kept-extra');
      await chats().setMainFolder(id, main.path);
      chats().addExtraFolders(id, [gone.path, kept.path]);
      await settle();

      gone.deleteSync(recursive: true);
      chats().pruneMissingExtras(id);
      await settle();
      expect(state().byId(id)!.extraFolders, [kept.path]);
      expect(state().byId(id)!.mainFolder, main.path);

      main.deleteSync(recursive: true);
      chats().pruneMissingExtras(id);
      await settle();
      expect(state().byId(id)!.mainFolder, main.path, reason: 'the main folder is never pruned away');
    });

    test('useNewMainFolder creates <chatDir>/project, sets it main, and the next prompt carries the moved line', () async {
      final id = await codeChat();
      final old = picked('oldproj');
      await chats().setMainFolder(id, old.path);
      await settle();
      old.deleteSync(recursive: true);

      final created = await chats().useNewMainFolder(id);
      await settle();
      final expectedDir = '${dir.path}/chats/Projects/Default/$id/project';
      expect(created, expectedDir);
      expect(Directory(expectedDir).existsSync(), isTrue);
      expect(state().byId(id)!.mainFolder, expectedDir);
      expect(client.openedCwds.last, expectedDir);

      // The next message goes out with the folder-moved entry appended just before its prompt
      // (the harness folds it into that call); the prompt itself is only the user's text.
      expect(await chats().send('where am I now?', file), isTrue);
      await settle(100);
      expect(client.folderMovedPaths, [expectedDir]);
      expect(client.promptTexts.last, 'where am I now?');
      expect(client.contents.last, isNull, reason: 'a plain prompt: no note part rides in it');
      await finishTurn();
      final sent = state().open!.messages.firstWhere((m) => m.role == Role.user && m.text == 'where am I now?');
      expect(sent.text, 'where am I now?');
    });

    test('a main pick while a reply runs is applied (reopen) at the reply end', () async {
      final id = await codeChat();
      final proj = picked('laterproj');
      expect(await chats().send('again', file), isTrue);
      await settle(100);
      expect(state().replyingId, id);

      await chats().setMainFolder(id, proj.path);
      await settle();
      expect(state().byId(id)!.mainFolder, proj.path);
      expect(client.openedCwds, isEmpty, reason: 'not reopened mid-reply');

      await finishTurn();
      expect(client.openedCwds, [proj.path], reason: 'reopened when the reply ended');
    });

    test('Chat-kind chats gain no folders at all', () async {
      expect(await chats().send('hello', file), isTrue);
      await settle(100);
      await finishTurn();
      final id = state().openId!;
      expect(state().byId(id)!.kind, ChatKind.chat);

      final proj = picked('chatproj');
      await chats().setMainFolder(id, proj.path);
      chats().addExtraFolders(id, [picked('chatextra').path]);
      await settle();
      final info = state().byId(id)!;
      expect(info.mainFolder, isNull);
      expect(info.extraFolders, isEmpty);
      // Its session cwd stays its own files/.
      expect(client.newSessionCwds, ['${dir.path}/chats/Chat/$id/files']);
      expect(client.metas.every((m) => !m.containsKey('mainFolder')), isTrue);
    });

    test('a chat that already has a main folder opens its first session in it', () async {
      final proj = picked('seeded');
      final info = ChatInfo(
        id: 'seeded1',
        title: 'Seeded',
        createdAt: DateTime(2026, 12, 15),
        updatedAt: DateTime(2026, 12, 15),
        kind: ChatKind.code,
        mainFolder: proj.path,
      );
      store.createChat(info);
      await store.flush();
      await store.close();
      store = await ChatStore.open(dir);
      // Rebuild the container on the reopened store (its chat list is the new snapshot).
      container.dispose();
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
      container.read(sectionProvider.notifier).select(Section.code);
      await settle();
      chats().open('seeded1');
      for (var i = 0; i < 40 && state().open == null; i++) {
        await settle(25);
      }
      expect(await chats().send('hello', file), isTrue);
      await settle(100);
      // Its file exists by now (written by the store), so the harness opens it in the main folder.
      expect(client.openedCwds, [proj.path]);
      await finishTurn();
    });

    test('sendQueued passes the missing-folder gate and stays queued on hold when blocked', () async {
      final id = await codeChat();
      final proj = picked('queueproj');
      await chats().setMainFolder(id, proj.path);
      await settle();
      container.read(queueProvider.notifier).add(id, 'queued one');
      proj.deleteSync(recursive: true);

      // No page up to ask (gate null): it stays queued, on hold, and nothing is prompted.
      chats().sendQueued(file);
      await settle(150);
      expect([for (final m in container.read(queueProvider)[id]?.messages ?? const []) m.text], ['queued one']);
      expect(container.read(queueProvider)[id]?.hold, QueueHold.stopped);
      expect(client.promptTexts, isNot(contains('queued one')));

      // The gate refuses (the dialog was dismissed): still queued, still nothing sent.
      var allow = false;
      final gated = <String>[];
      chats().missingFolderGate = (chatId, main) async {
        gated.add('$chatId|$main');
        return allow;
      };
      chats().sendQueued(file);
      await settle(150);
      expect(gated, ['$id|${proj.path}']);
      expect(client.promptTexts, isNot(contains('queued one')));
      expect([for (final m in container.read(queueProvider)[id]?.messages ?? const []) m.text], ['queued one']);

      // The gate allows (a choice was made): the queued message goes out.
      allow = true;
      chats().sendQueued(file);
      await settle(150);
      expect(client.promptTexts, contains('queued one'));
      expect(container.read(queueProvider)[id]?.messages ?? const [], isEmpty);
      await finishTurn();
    });

    test('a queued auto-send in another chat passes the gate at drain time', () async {
      // A replies in a Chat chat; B (Projects) queues behind it.
      expect(await chats().send('for a', file), isTrue);
      await settle(100);
      final a = state().openId!;
      container.read(sectionProvider.notifier).select(Section.code);
      await settle();
      expect(await chats().send('for b', file), isTrue);
      await settle(100);
      final b = state().openId!;
      expect(b, isNot(a));
      expect(state().byId(b)!.kind, ChatKind.code);
      final proj = picked('drainproj');
      await chats().setMainFolder(b, proj.path);
      await settle();
      proj.deleteSync(recursive: true);

      final gated = <String>[];
      chats().missingFolderGate = (chatId, main) async {
        gated.add(chatId);
        return false;
      };
      await finishTurn();
      await settle(200);
      expect(gated, [b]);
      expect(client.promptTexts, ['for a'], reason: 'B was not sent into a failing open');
      expect([for (final m in container.read(queueProvider)[b]?.messages ?? const []) m.text], ['for b']);
      expect(container.read(queueProvider)[b]?.hold, QueueHold.stopped);

      // A choice exists now (the gate allows): Send next on the held queue sends it (the queue
      // stays on hold — no auto-drain retries it — until the user acts).
      chats().missingFolderGate = (chatId, main) async => true;
      chats().sendQueued(file);
      await settle(200);
      expect(client.promptTexts, containsAllInOrder(['for a', 'for b']));
      expect(container.read(queueProvider)[b]?.messages ?? const [], isEmpty);
      await finishTurn();
    });

    test('@ tokens at send become canonical allowedReads, synced and persisted', () async {
      final id = await codeChat();
      final proj = picked('readproj');
      await chats().setMainFolder(id, proj.path);
      await settle();
      File('${proj.path}/notes.txt').writeAsStringSync('n');
      final absFile = '${picked('absreads').path}/f.txt';
      File(absFile).writeAsStringSync('f');

      expect(await chats().send('read @notes.txt and @$absFile again @notes.txt see @../outside.txt', file), isTrue);
      await settle(150);
      final expected = ['${proj.path}/notes.txt', absFile, '${dir.path}/picked/outside.txt'];
      expect(state().byId(id)!.allowedReads, expected);
      expect(client.metas.last['allowedReads'], expected);
      await finishTurn();

      await store.flush();
      await store.close();
      store = await ChatStore.open(dir);
      expect(store.chats.firstWhere((c) => c.id == id).allowedReads, expected);
    });

    test('a ! command runs through the client, shows running, Stop aborts it, sends still work', () async {
      final id = await codeChat();
      final gate = Completer<BashResult>();
      client.bashGate = gate;
      final running = chats().runUserCommand('sleep 30');
      await settle(80);
      expect(client.bashCommands, ['sleep 30']);
      expect(state().runningBash?.chatId, id);
      expect(state().runningBash?.command, 'sleep 30');

      chats().stopUserCommand();
      expect(client.bashAborts, 1);
      expect(await running, isTrue);
      await settle(80);
      expect(state().runningBash, isNull);
      client.bashGate = null;

      expect(await chats().send('after', file), isTrue);
      await settle(80);
      await finishTurn();
    });

    test('a ! command is refused while a reply runs', () async {
      await codeChat();
      expect(await chats().send('again', file), isTrue);
      await settle(80);
      expect(await chats().runUserCommand('echo no'), isFalse);
      expect(client.bashCommands, isEmpty);
      await finishTurn();
    });

    test('a ! command in a legacy chat is refused like a send', () async {
      final dir2 = Directory.systemTemp.createTempSync('runmyai-bang-legacy-');
      addTearDown(() => dir2.deleteSync(recursive: true));
      final chatsDir = Directory('${dir2.path}/chats/Chat')..createSync(recursive: true);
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
          backendProvider.overrideWithValue(_Backend()),
          pickedModelProvider.overrideWithValue((model: model, file: file)),
          harnessChatClientProvider.overrideWithValue(client),
          foldersProvider.overrideWith(() => FakeFolders(dir2.path)),
        ],
      );
      addTearDown(container2.dispose);
      final chats2 = container2.read(chatsProvider.notifier);
      await chats2.open('3002');
      await settle(80);
      expect(await chats2.runUserCommand('echo no'), isFalse);
      expect(client.bashCommands, isEmpty);
    });
  });

  group('folder button, drops and the missing-folder dialog (widgets)', () {
    late Directory dir;
    late ProviderContainer container;
    late FakeHarnessClient client;

    setUp(() {
      dir = Directory.systemTemp.createTempSync('runmyai-folders-ui-');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('window_manager'),
        (_) async => false,
      );
    });
    tearDown(() => dir.deleteSync(recursive: true));

    var finishedTurns = 0;

    Future<void> pumpApp(WidgetTester tester) async {
      finishedTurns = 0;
      tester.view.physicalSize = const Size(1600, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final storage = Storage(dir)
        ..writeFirstRun(const {'welcomeShown': true, 'storeHintClosed': true, 'firstMessageSent': true})
        ..writeLibrary(const LibraryData(downloaded: {'dummy/test'}, picked: 'dummy/test'));
      final store = (await tester.runAsync(() => ChatStore.open(dir)))!;
      addTearDown(() => tester.runAsync(store.close));
      client = FakeHarnessClient();
      container = ProviderContainer(
        overrides: [
          storageProvider.overrideWithValue(storage),
          chatStoreProvider.overrideWithValue(store),
          backendProvider.overrideWithValue(_Dummy()),
          foldersProvider.overrideWith(() => FakeFolders('${dir.path}/main')),
          todayProvider.overrideWith(_Today.new),
          harnessChatClientProvider.overrideWithValue(client),
        ],
      );
      addTearDown(container.dispose);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(theme: buildTheme(Brightness.light), home: const FirstRunGate(child: Shell())),
        ),
      );
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 80)));
      await tester.pump();
    }

    ChatsNotifier chats() => container.read(chatsProvider.notifier);
    ChatsState state() => container.read(chatsProvider);

    /// Unmounts the app so provider timers are cancelled before the framework checks for them.
    Future<void> closeApp(WidgetTester tester) async {
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 1));
    }

    Future<void> finishTurn(WidgetTester tester) async {
      for (var i = 0; i < 60 && client.replies.length <= finishedTurns; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
        await tester.pump();
      }
      final reply = client.replies[finishedTurns++];
      reply
        ..add(const ReplyText('ok'))
        ..add(const ReplyDone({'predicted_n': 1, 'predicted_ms': 100}, finishReason: 'stop'));
      await reply.close();
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 120)));
      await tester.pump();
    }

    Future<void> waitFor(WidgetTester tester, Finder finder) async {
      for (var i = 0; i < 60 && finder.evaluate().isEmpty; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
        await tester.pump();
      }
    }

    Future<void> sendViaBox(WidgetTester tester, String text) async {
      await waitFor(tester, find.byKey(const Key('message-box')));
      await tester.enterText(find.byKey(const Key('message-box')), text);
      await tester.pump();
      await tester.tap(find.byKey(const Key('send')));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 150)));
      await tester.pump();
      await finishTurn(tester);
    }

    Directory picked(String name) => Directory('${dir.path}/picked/$name')..createSync(recursive: true);

    testWidgets('no folder button in a Chat chat; one in a Projects chat, with the menu texts', (tester) async {
      await pumpApp(tester);
      final dummy = container.read(catalogFilesProvider)['dummy/test']!.file;
      await container.read(chatsProvider.notifier).send('hello chat', dummy);
      await finishTurn(tester);
      expect(find.byKey(const Key('folder-button')), findsNothing, reason: 'Chat chats have no folder button');

      container.read(sectionProvider.notifier).select(Section.code);
      await tester.pump();
      // (The first message goes through the notifier; the box is there for a new chat too.)
      await container.read(chatsProvider.notifier).send('hello code', dummy);
      await finishTurn(tester);
      expect(find.byKey(const Key('folder-button')), findsOneWidget);
      await sendViaBox(tester, 'hello again');

      await tester.tap(find.byKey(const Key('folder-button')));
      await tester.pump();
      expect(find.text('No folder yet'), findsOneWidget);
      expect(find.text('Add folder…'), findsOneWidget);
      await tester.tap(find.byKey(const Key('folder-button')));
      await tester.pump();
      await closeApp(tester);
    });

    testWidgets('a folder dropped on a Projects chat becomes its main; files dropped with it still attach', (tester) async {
      await pumpApp(tester);
      final dummy = container.read(catalogFilesProvider)['dummy/test']!.file;
      container.read(sectionProvider.notifier).select(Section.code);
      await tester.pump();
      await container.read(chatsProvider.notifier).send('hello code', dummy);
      await finishTurn(tester);
      final id = state().openId!;

      final proj = picked('dropproj');
      final notes = File('${dir.path}/notes.txt')..writeAsStringSync('some notes');
      attachToMessageBox([proj.path, notes.path]);
      for (var i = 0; i < 40 && state().byId(id)?.mainFolder != proj.path; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
        await tester.pump();
      }
      expect(state().byId(id)!.mainFolder, proj.path);
      for (var i = 0; i < 60 && (container.read(draftAttachmentsProvider)[id] ?? const <ChatAttachment>[]).isEmpty; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
        await tester.pump();
      }
      final draft = container.read(draftAttachmentsProvider)[id] ?? const <ChatAttachment>[];
      expect([for (final a in draft) a.name], ['notes.txt'], reason: 'the file still attaches');
      expect(find.byKey(const Key('heading-dropproj')), findsOneWidget, reason: 'the sidebar group moved');
      await closeApp(tester);
    });

    testWidgets('several folders dropped with no main yet ask which is the project folder', (tester) async {
      await pumpApp(tester);
      final dummy = container.read(catalogFilesProvider)['dummy/test']!.file;
      container.read(sectionProvider.notifier).select(Section.code);
      await tester.pump();
      await container.read(chatsProvider.notifier).send('hello code', dummy);
      await finishTurn(tester);
      final id = state().openId!;

      final a = picked('alpha');
      final b = picked('beta');
      attachToMessageBox([a.path, b.path]);
      for (var i = 0; i < 40 && find.text('Which one is the project folder?').evaluate().isEmpty; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
        await tester.pump();
      }
      expect(find.text('Which one is the project folder?'), findsOneWidget);
      await tester.tap(find.text('beta'));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 120)));
      await tester.pump();

      final info = state().byId(id)!;
      expect(info.mainFolder, b.path);
      expect(info.extraFolders, [a.path], reason: 'the rest become extras');
      await closeApp(tester);
    });

    testWidgets('a folder dropped on a Chat chat adds no folder (and attaches nothing)', (tester) async {
      await pumpApp(tester);
      final dummy = container.read(catalogFilesProvider)['dummy/test']!.file;
      await container.read(chatsProvider.notifier).send('hello chat', dummy);
      await finishTurn(tester);
      final id = state().openId!;

      attachToMessageBox([picked('chatdrop').path]);
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 200)));
      await tester.pump();
      final info = state().byId(id)!;
      expect(info.mainFolder, isNull);
      expect(info.extraFolders, isEmpty);
      expect(container.read(draftAttachmentsProvider)[id] ?? const <ChatAttachment>[], isEmpty);
      await closeApp(tester);
    });

    testWidgets('a missing main folder blocks the send with its dialog; Use a new folder unblocks it', (tester) async {
      await pumpApp(tester);
      final dummy = container.read(catalogFilesProvider)['dummy/test']!.file;
      container.read(sectionProvider.notifier).select(Section.code);
      await tester.pump();
      await container.read(chatsProvider.notifier).send('hello code', dummy);
      await finishTurn(tester);
      final id = state().openId!;

      final proj = picked('goneproj');
      await chats().setMainFolder(id, proj.path);
      await tester.pump();
      proj.deleteSync(recursive: true);

      await waitFor(tester, find.byKey(const Key('message-box')));
      await tester.enterText(find.byKey(const Key('message-box')), 'still here?');
      await tester.pump();
      await tester.tap(find.byKey(const Key('send')));
      for (var i = 0; i < 40 && find.text("Can't find the project folder").evaluate().isEmpty; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
        await tester.pump();
      }
      expect(find.text("Can't find the project folder"), findsOneWidget);
      expect(find.text('${proj.path} was moved or deleted.'), findsOneWidget);
      expect(find.text('Find it'), findsOneWidget);
      expect(find.text('Use a new folder'), findsOneWidget);
      expect(client.promptTexts, isNot(contains('still here?')), reason: 'the send is blocked');

      final newFolder = '${dir.path}/main/chats/Projects/Default/$id/project';
      await tester.tap(find.text('Use a new folder'));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 200)));
      await tester.pump();
      expect(find.text("Can't find the project folder"), findsNothing);
      expect(state().byId(id)!.mainFolder, newFolder);
      expect(Directory(newFolder).existsSync(), isTrue);
      // The blocked send went through after the choice, with the folder-moved entry appended
      // just before its prompt (folded into that call by the harness, never shown as user text).
      expect(client.promptTexts, contains('still here?'));
      expect(client.folderMovedPaths, [newFolder]);
      await finishTurn(tester);
      await closeApp(tester);
    });

    testWidgets('extras are listed in the folder menu and removable there', (tester) async {
      await pumpApp(tester);
      final dummy = container.read(catalogFilesProvider)['dummy/test']!.file;
      container.read(sectionProvider.notifier).select(Section.code);
      await tester.pump();
      await container.read(chatsProvider.notifier).send('hello code', dummy);
      await finishTurn(tester);
      final id = state().openId!;

      final main = picked('menuproj');
      final extra = picked('menuextra');
      await chats().setMainFolder(id, main.path);
      chats().addExtraFolders(id, [extra.path]);
      await tester.pump();

      await tester.tap(find.byKey(const Key('folder-button')));
      await tester.pump();
      expect(find.text(main.path), findsOneWidget);
      expect(find.text(extra.path), findsOneWidget);
      await tester.tap(find.byKey(const Key('folder-extra-remove-0')));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
      await tester.pump();
      expect(state().byId(id)!.extraFolders, isEmpty);
      await closeApp(tester);
    });

    testWidgets('the queue-row Send next passes the same missing-folder gate', (tester) async {
      await pumpApp(tester);
      final dummy = container.read(catalogFilesProvider)['dummy/test']!.file;
      container.read(sectionProvider.notifier).select(Section.code);
      await tester.pump();
      await container.read(chatsProvider.notifier).send('hello code', dummy);
      await finishTurn(tester);
      final id = state().openId!;

      final proj = picked('queueproj');
      await chats().setMainFolder(id, proj.path);
      await tester.pump();
      container.read(queueProvider.notifier).add(id, 'queued later');
      container.read(queueProvider.notifier).hold(id, QueueHold.stopped);
      await tester.pump();
      proj.deleteSync(recursive: true);

      await tester.tap(find.byKey(const Key('queue-send-next')));
      for (var i = 0; i < 40 && find.text("Can't find the project folder").evaluate().isEmpty; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
        await tester.pump();
      }
      expect(find.text("Can't find the project folder"), findsOneWidget);
      expect(client.promptTexts, isNot(contains('queued later')), reason: 'still queued until a choice');
      expect([for (final m in container.read(queueProvider)[id]?.messages ?? const []) m.text], ['queued later']);

      await tester.tap(find.text('Use a new folder'));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 250)));
      await tester.pump();
      expect(client.promptTexts, contains('queued later'));
      expect(container.read(queueProvider)[id]?.messages ?? const [], isEmpty);
      await finishTurn(tester);
      await closeApp(tester);
    });
  });
}
