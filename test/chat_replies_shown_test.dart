// Every finished reply stays on screen once the next one is written (not only the newest).
// Run: flutter test test/chat_replies_shown_test.dart
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:runmyai/backend/backend.dart';
import 'package:runmyai/backend/dummy_backend.dart';
import 'package:runmyai/data/chat_store.dart';
import 'package:runmyai/data/models.dart';
import 'package:runmyai/data/storage.dart';
import 'package:runmyai/state/chats.dart';
import 'package:runmyai/ui/welcome.dart';
import 'package:runmyai/state/providers.dart';
import 'package:runmyai/state/today.dart';
import 'package:runmyai/system/folders.dart';
import 'package:runmyai/theme.dart';
import 'package:runmyai/ui/shell.dart';

import 'fake_harness_client.dart';

/// The stand-in backend with an instant reply (no timers).
class _Backend extends DummyBackend {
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

/// Today's date with no clock ticking behind it.
class _Today extends TodayNotifier {
  @override
  DateTime build() => DateTime(2026, 11, 30);
}

class _Folders extends FoldersNotifier {
  _Folders(this.main);
  final String main;

  @override
  FolderSet build() => FolderSet(main: main, models: '$main/models', chats: '$main/chats', cache: '$main/cache');
}

void main() {
  late Directory dir;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('runmyai-replies-');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('window_manager'),
      (_) async => false,
    );
  });
  tearDown(() => dir.deleteSync(recursive: true));

  testWidgets('earlier finished replies are drawn, not only the newest', (tester) async {
    tester.view.physicalSize = const Size(1600, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final storage = Storage(dir)
      ..writeFirstRun(const {'welcomeShown': true, 'sharingAsked': true, 'storeHintClosed': true, 'firstMessageSent': true})
      ..writeLibrary(const LibraryData(downloaded: {'dummy/test'}, picked: 'dummy/test'));
    final client = FakeHarnessClient();
    final store = (await tester.runAsync(() => ChatStore.open(dir)))!;
    addTearDown(() => tester.runAsync(store.close));
    final container = ProviderContainer(
      overrides: [
        storageProvider.overrideWithValue(storage),
        chatStoreProvider.overrideWithValue(store),
        backendProvider.overrideWithValue(_Backend()),
        harnessChatClientProvider.overrideWithValue(client),
        foldersProvider.overrideWith(() => _Folders('${dir.path}/main')),
        todayProvider.overrideWith(_Today.new),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(theme: buildTheme(Brightness.light), home: const FirstRunGate(child: Shell())),
      ),
    );
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await tester.pump();

    final model = container.read(catalogFilesProvider)['dummy/test']!.file;
    var n = 0;
    for (final text in ['one', 'two', 'three']) {
      await container.read(chatsProvider.notifier).send(text, model);
      for (var i = 0; i < 100 && client.replies.length < n + 1; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      }
      final reply = client.replies.last;
      reply.add(ReplyText('reply number ${++n}'));
      await tester.runAsync(reply.close);
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pump(const Duration(seconds: 2));
    }
    for (final n in [1, 2, 3]) {
      expect(find.textContaining('reply number $n', findRichText: true), findsWidgets, reason: 'reply $n is on screen');
    }
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('a reply that started but wrote nothing yet shows Reading, never a blank', (tester) async {
    tester.view.physicalSize = const Size(1600, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final client = FakeHarnessClient();
    final storage = Storage(dir)
      ..writeFirstRun(const {'welcomeShown': true, 'sharingAsked': true, 'storeHintClosed': true, 'firstMessageSent': true})
      ..writeLibrary(const LibraryData(downloaded: {'dummy/test'}, picked: 'dummy/test'));
    final store = (await tester.runAsync(() => ChatStore.open(dir)))!;
    addTearDown(() => tester.runAsync(store.close));
    final container = ProviderContainer(
      overrides: [
        storageProvider.overrideWithValue(storage),
        chatStoreProvider.overrideWithValue(store),
        backendProvider.overrideWithValue(_Backend()),
        harnessChatClientProvider.overrideWithValue(client),
        foldersProvider.overrideWith(() => _Folders('${dir.path}/main')),
        todayProvider.overrideWith(_Today.new),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(theme: buildTheme(Brightness.light), home: const FirstRunGate(child: Shell())),
      ),
    );
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await tester.pump();
    final model = container.read(catalogFilesProvider)['dummy/test']!.file;
    await container.read(chatsProvider.notifier).send('hi', model);
    for (var i = 0; i < 100 && client.replies.isEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    }
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.textContaining('Reading', findRichText: true), findsWidgets);
    final reply = client.replies.last;
    reply.add(const ReplyText('done'));
    await tester.runAsync(reply.close);
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
  });

}
