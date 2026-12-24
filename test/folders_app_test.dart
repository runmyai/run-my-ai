// Chat folders in the app (Projects): the folder button's state side — first pick sets the
// main folder (snapshot sync, sidebar group, empty AGENTS.md, harness cwd), extras add/remove,
// the main folder never re-picks, a missing main folder blocks sends with its dialog — and the
// widget side: the button only in Projects, folder drops split from files, the several-drop
// chooser, a Chat chat never gains a folder.
// Run: flutter test test/folders_app_test.dart
import 'dart:async';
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
import 'package:runmyai/state/chats.dart';
import 'package:runmyai/state/jobs.dart';
import 'package:runmyai/state/drafts.dart';
import 'package:runmyai/state/library.dart';
import 'package:runmyai/state/providers.dart';
import 'package:runmyai/state/queue.dart';
import 'package:runmyai/state/section.dart';
import 'package:runmyai/state/today.dart';
import 'package:runmyai/system/watch.dart';
import 'package:runmyai/theme.dart';
import 'package:runmyai/ui/chat_list.dart';
import 'package:file_selector/file_selector.dart' show getDirectoryPath;
import 'package:runmyai/ui/model_picker.dart';
import 'package:runmyai/ui/pages/chat_page.dart';
import 'package:runmyai/ui/shell.dart';
import 'package:runmyai/ui/welcome.dart';
import 'package:runmyai/window/min_width.dart';

import 'fake_harness_client.dart';
import 'system_paths.dart';

/// The engine side for the state tests: ready on start, no direct reply path.
class _Backend implements Backend, EngineControl, VisionControl {
  final _state = Watch(const EngineState(EnginePhase.stopped));
  final _logChanged = Signal();

  /// Set: the model is loading until it completes.
  Completer<void>? loading;

  @override
  Watchable<EngineState> get engineState => _state;
  @override
  List<String> get logLines => const [];
  @override
  Changes get logChanged => _logChanged;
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
    late _Backend backend;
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
      // (by its long name: Windows can give the short one, C:\Users\SOMEBO~1)
      dir = Directory(Directory.systemTemp.createTempSync('runmyai-folders-').resolveSymbolicLinksSync());
      store = await ChatStore.open(dir);
      client = FakeHarnessClient();
      backend = _Backend();
      container = ProviderContainer(
        overrides: [
          storageProvider.overrideWithValue(Storage(dir)),
          chatStoreProvider.overrideWithValue(store),
          backendProvider.overrideWithValue(backend),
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
      // A code chat without a main folder works in its own folder in Default (never shared with another chat).
      expect(client.newSessionCwds, samePath(['${dir.path}/chats/Projects/Default/$id/files']));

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
      expect(client.openedPaths, samePath(['${dir.path}/chats/Projects/Default/$id/chat.jsonl']));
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

    test('stopped while the model loads, then rewound: the chat still works in its folder', () async {
      container.read(sectionProvider.notifier).select(Section.code);
      await settle();
      final proj = picked('myproj');
      chats().addNewChatFolders([proj.path]);
      backend.loading = Completer();
      expect(await chats().send('hello', file), isTrue);
      await settle();
      chats().pause();
      await settle();
      await chats().rewind(0, undoFiles: false);
      await settle();
      backend.loading!.complete();
      await settle();
      expect(await chats().send('hello again', file), isTrue);
      await settle(100);

      expect(client.newSessionCwds, isNotEmpty);
      expect({...client.newSessionCwds, ...client.openedCwds}, {proj.path});
      expect({for (final m in client.metas) m['mainFolder']}, {proj.path});
      await finishTurn();
    });

    test('a new Projects chat\'s folders, picked before its first message, become its own', () async {
      container.read(sectionProvider.notifier).select(Section.code);
      await settle();
      final proj = picked('myproj');
      final extra = picked('lib2');
      chats().addNewChatFolders([extra.path]);
      chats().addNewChatFolders([proj.path]);
      chats().addNewChatFolders(['${dir.path}/not-there']);
      expect(state().newChatFolders.main, proj.path, reason: 'a new pick replaces the old one; one that is not there is skipped');
      expect(state().newChatFolders.extras, isEmpty, reason: 'one folder per chat');

      expect(await chats().send('hello', file), isTrue);
      await settle(100);
      final id = state().openId!;
      final info = state().byId(id)!;
      expect(info.mainFolder, proj.path);
      expect(info.extraFolders, isEmpty);
      expect(File('${proj.path}/AGENTS.md').existsSync(), isTrue);
      expect(client.newSessionCwds, [proj.path], reason: 'the first reply already runs in the picked folder');
      // Taken: the next new chat starts empty.
      expect(state().newChatFolders.main, isNull);
      await finishTurn();
      // Persisted: a fresh store reads the folders back from the index.
      await store.flush();
      await store.close();
      store = await ChatStore.open(dir);
      expect(store.chats.firstWhere((c) => c.id == id).mainFolder, proj.path);
    });

    test('a Default chat works in its own folder, with its own empty AGENTS.md', () async {
      final id = await codeChat();
      final own = '${dir.path}/chats/Projects/Default/$id/files';
      expect(client.newSessionCwds, samePath([own]));
      expect(File('$own/AGENTS.md').existsSync(), isTrue);
      expect(File('$own/AGENTS.md').lengthSync(), 0);
    });

    test('a new chat keeps the id its terminal was opened under; its terminal starts in its picked folder', () async {
      container.read(sectionProvider.notifier).select(Section.code);
      await settle();
      final early = chats().upcomingChatId;
      final jobs = container.read(jobsProvider.notifier);
      expect(jobs.terminalPathsFor(early)!.cwd, samePath('${dir.path}/chats/Projects/Default/$early/files'));
      final proj = picked('early');
      chats().addNewChatFolders([proj.path]);
      expect(jobs.terminalPathsFor(early)!.cwd, proj.path);
      expect(await chats().send('hello', file), isTrue);
      await settle(100);
      expect(state().openId, early, reason: 'the chat is made with the id its terminal already has');
      expect(chats().upcomingChatIdIfMade, isNull);
      await finishTurn();
    });

    test('folders of new chats never sent go at start; anything with the user\'s files or a chat file stays', () {
      final chatsDir = '${dir.path}/chats';
      Directory dirOf(String section, String id) => Directory('$chatsDir/$section/$id')..createSync(recursive: true);
      final unsent = dirOf('Projects/Default', '1797000000000001');
      Directory('${unsent.path}/files').createSync();
      File('${unsent.path}/files/AGENTS.md').createSync();
      Directory('${unsent.path}/jobs').createSync();
      File('${unsent.path}/jobs/terminal.out').writeAsStringSync('ls\n');
      final used = dirOf('Projects/Default', '1797000000000002');
      Directory('${used.path}/files').createSync();
      File('${used.path}/files/notes.txt').writeAsStringSync('mine');
      final chat = dirOf('Chat', '1797000000000003');
      File('${chat.path}/chat.jsonl').writeAsStringSync('{}');
      final known = dirOf('Chat', '1797000000000004');
      final newer = dirOf('Projects/Default', '1797000000000009');
      removeUnsentChatFolders(chatsDir, {'1797000000000004'}, before: 1797000000000005);
      expect(newer.existsSync(), isTrue, reason: 'made in this run (after the start): never touched');
      expect(unsent.existsSync(), isFalse);
      expect(used.existsSync(), isTrue);
      expect(chat.existsSync(), isTrue);
      expect(known.existsSync(), isTrue);
    });

    test('a new chat\'s folder can be taken out before the first message', () {
      final a = picked('a');
      chats().addNewChatFolders([a.path]);
      chats().removeNewChatFolder(a.path);
      expect(state().newChatFolders.main, isNull);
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

    test('another folder the user picks becomes main, and the next prompt carries the moved line', () async {
      final id = await codeChat();
      final old = picked('oldproj');
      await chats().setMainFolder(id, old.path);
      await settle();
      old.deleteSync(recursive: true);

      final expectedDir = picked('otherproj').path;
      await chats().useOtherMainFolder(id, expectedDir);
      await settle();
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
      await settle();
      final info = state().byId(id)!;
      expect(info.mainFolder, isNull);
      expect(info.extraFolders, isEmpty);
      // Its session cwd stays its own files/.
      expect(client.newSessionCwds, samePath(['${dir.path}/chats/Chat/$id/files']));
      expect(client.metas.every((m) => !m.containsKey('mainFolder')), isTrue);
    });

    test('a chat that already has a main folder starts its first session in it', () async {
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
      // A new chat has no file until the harness writes it, so its first session is a new one, in the main folder.
      expect(client.newSessionCwds, samePath([proj.path]));
      expect(client.openedCwds, isEmpty);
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
      expect(state().byId(id)!.allowedReads, samePath(expected));
      expect(client.metas.last['allowedReads'], samePath(expected));
      await finishTurn();

      await store.flush();
      await store.close();
      store = await ChatStore.open(dir);
      expect(store.chats.firstWhere((c) => c.id == id).allowedReads, samePath(expected));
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
        ..writeFirstRun(const {'welcomeShown': true, 'sharingAsked': true, 'storeHintClosed': true, 'firstMessageSent': true})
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

    Directory picked(String name) => Directory('${dir.path}/picked/$name')..createSync(recursive: true);

    testWidgets('no folder button in a Chat chat; one in a new Projects chat, with the menu texts, gone once it started', (tester) async {
      await pumpApp(tester);
      final dummy = container.read(catalogFilesProvider)['dummy/test']!.file;
      await container.read(chatsProvider.notifier).send('hello chat', dummy);
      await finishTurn(tester);
      expect(find.byKey(const Key('folder-button')), findsNothing, reason: 'Chat chats have no folder button');

      container.read(sectionProvider.notifier).select(Section.code);
      await tester.pump();
      // A new Projects chat has its folder button before any message.
      expect(state().openId, isNull);
      expect(find.byKey(const Key('folder-button')), findsOneWidget);
      await tester.tap(find.byKey(const Key('folder-button')));
      await tester.pump();
      expect(find.text('No folder yet'), findsOneWidget);
      expect(find.text('Choose folder…'), findsOneWidget);
      await tester.tap(find.byKey(const Key('folder-button')));
      await tester.pump();
      // Once the chat has started, its folder is fixed: no folder button.
      await container.read(chatsProvider.notifier).send('hello code', dummy);
      await finishTurn(tester);
      expect(find.byKey(const Key('folder-button')), findsNothing);
      await closeApp(tester);
    });

    testWidgets("the top row names a Projects chat's folder at once and opens it; \"Default folder\" without one", (tester) async {
      final opened = <String>[];
      final real = openWorkFolder;
      openWorkFolder = (path) async {
        opened.add(path);
        return true;
      };
      addTearDown(() => openWorkFolder = real);
      final name = find.byKey(const Key('work-folder'));
      void shows(String text) => expect(find.descendant(of: name, matching: find.text(text)), findsOneWidget);
      Future<void> click() async {
        await tester.tap(name);
        await tester.pump();
      }

      await pumpApp(tester);
      final dummy = container.read(catalogFilesProvider)['dummy/test']!.file;
      await chats().send('hello chat', dummy);
      await finishTurn(tester);
      expect(name, findsNothing, reason: 'a Chat chat has no folder');

      container.read(sectionProvider.notifier).select(Section.code);
      await tester.pump();
      expect(name, findsNothing, reason: 'a new chat, nothing picked');
      final (one, two) = (picked('one'), picked('two'));
      chats().addNewChatFolders([one.path]);
      await tester.pump();
      shows('one');
      chats().addNewChatFolders([two.path]);
      await tester.pump();
      shows('two');
      await click();
      chats().removeNewChatFolder(two.path);
      await tester.pump();
      expect(name, findsNothing);
      chats().addNewChatFolders([two.path]);
      await chats().send('hello code', dummy);
      await tester.pump();
      shows('two');
      await finishTurn(tester);
      shows('two');
      await click();
      expect(opened, [two.path, two.path]);

      chats().newChat();
      await tester.pump();
      expect(name, findsNothing);
      await chats().send('hello again', dummy);
      await finishTurn(tester);
      shows('Default folder');
      await click();
      expect(opened.last, samePath('${dir.path}/main/chats/Projects/Default/${state().openId}/files'));
      expect(Directory(opened.last).existsSync(), isTrue);

      // A long name is cut: the window can be as narrow as without it.
      chats().newChat();
      await tester.pump();
      final needed = WindowMinWidth.needed;
      chats().addNewChatFolders([picked('a very long project folder name ' * 4).path]);
      await tester.pump();
      expect(name, findsOneWidget);
      expect(WindowMinWidth.needed, needed);
      tester.view.physicalSize = Size(needed, 800);
      await tester.pump();
      expect(tester.takeException(), isNull);
      await closeApp(tester);
    });

    testWidgets('the reply\'s title shows the reading percent while nothing is written yet', (tester) async {
      await pumpApp(tester);
      final dummy = container.read(catalogFilesProvider)['dummy/test']!.file;
      await container.read(chatsProvider.notifier).send('read this', dummy);
      for (var i = 0; i < 60 && client.replies.isEmpty; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
        await tester.pump();
      }
      final reply = client.replies.last;
      // Only the engine's progress arrives (no word yet): the page must draw the new percent by itself.
      // (The title holds each line a moment of real time before the next: the waits are real.)
      Future<void> wait() async {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 1000)));
        await tester.pump(const Duration(milliseconds: 250));
      }

      reply.add(const ReplyProgress(processed: 0, total: 1000));
      await wait();
      expect(find.textContaining('Reading…'), findsOneWidget);
      expect(find.textContaining('0.0%'), findsNothing, reason: 'nothing to tell yet: no number');
      reply.add(const ReplyProgress(processed: 500, total: 1000));
      await wait();
      expect(find.textContaining('Reading… 50.0%'), findsOneWidget);
      finishedTurns = client.replies.length - 1;
      await finishTurn(tester);
      await closeApp(tester);
    });

    testWidgets('a folder dropped on a new Projects chat becomes its folder; files dropped with it still attach', (tester) async {
      await pumpApp(tester);
      container.read(sectionProvider.notifier).select(Section.code);
      await tester.pump();

      final proj = picked('dropproj');
      final notes = File('${dir.path}/notes.txt')..writeAsStringSync('some notes');
      attachToMessageBox([proj.path, notes.path]);
      for (var i = 0; i < 40 && state().newChatFolders.main != proj.path; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
        await tester.pump();
      }
      expect(state().newChatFolders.main, proj.path);
      for (var i = 0; i < 60 && (container.read(draftAttachmentsProvider)[shownDraftKey(state())] ?? const <ChatAttachment>[]).isEmpty; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
        await tester.pump();
      }
      final draft = container.read(draftAttachmentsProvider)[shownDraftKey(state())] ?? const <ChatAttachment>[];
      expect([for (final a in draft) a.name], ['notes.txt'], reason: 'the file still attaches');
      await closeApp(tester);
    });

    testWidgets('a folder dropped on a started Projects chat changes nothing: its folder is fixed', (tester) async {
      await pumpApp(tester);
      final dummy = container.read(catalogFilesProvider)['dummy/test']!.file;
      container.read(sectionProvider.notifier).select(Section.code);
      await tester.pump();
      await container.read(chatsProvider.notifier).send('hello code', dummy);
      await finishTurn(tester);
      final id = state().openId!;

      attachToMessageBox([picked('latedrop').path]);
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 200)));
      await tester.pump();
      expect(state().byId(id)!.mainFolder, isNull);
      expect(state().byId(id)!.extraFolders, isEmpty);
      await closeApp(tester);
    });

    testWidgets('several folders dropped on a new Projects chat ask which one is its folder', (tester) async {
      await pumpApp(tester);
      container.read(sectionProvider.notifier).select(Section.code);
      await tester.pump();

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

      expect(state().newChatFolders.main, b.path);
      expect(state().newChatFolders.extras, isEmpty, reason: 'one folder per chat');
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
      expect(container.read(draftAttachmentsProvider)[shownDraftKey(state())] ?? const <ChatAttachment>[], isEmpty);
      await closeApp(tester);
    });

    testWidgets('a missing main folder blocks the send with its dialog; Pick a new folder unblocks it', (tester) async {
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
      expect(find.text('Find it'), findsNothing, reason: 'one choice: pick a new folder');
      expect(find.text('Pick a new folder'), findsOneWidget);
      expect(client.promptTexts, isNot(contains('still here?')), reason: 'the send is blocked');

      final newFolder = picked('otherproj').path;
      pickMissingFolder = () async => newFolder;
      addTearDown(() => pickMissingFolder = getDirectoryPath);
      await tester.tap(find.text('Pick a new folder'));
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

      pickMissingFolder = () async => picked('otherproj2').path;
      addTearDown(() => pickMissingFolder = getDirectoryPath);
      await tester.tap(find.text('Pick a new folder'));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 250)));
      await tester.pump();
      expect(client.promptTexts, contains('queued later'));
      expect(container.read(queueProvider)[id]?.messages ?? const [], isEmpty);
      await finishTurn(tester);
      await closeApp(tester);
    });
  });
}
