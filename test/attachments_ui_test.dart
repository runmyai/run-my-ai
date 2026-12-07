// Attachments in the running chat window: files dropped while a message is edited do not go into the hidden draft.
// Run: flutter test test/attachments_ui_test.dart
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:runmyai/backend/backend.dart';
import 'package:runmyai/backend/dummy_backend.dart';
import 'package:runmyai/data/attachments.dart';
import 'package:runmyai/data/chat_store.dart';
import 'package:runmyai/data/models.dart';
import 'package:runmyai/data/storage.dart';
import 'package:runmyai/state/chats.dart';
import 'package:runmyai/state/drafts.dart';
import 'package:runmyai/ui/welcome.dart';
import 'package:runmyai/state/providers.dart';
import 'package:runmyai/state/today.dart';
import 'package:runmyai/system/folders.dart';
import 'package:runmyai/theme.dart';
import 'package:runmyai/ui/pages/chat_page.dart';
import 'package:runmyai/ui/shell.dart';
import 'package:runmyai/ui/look.dart';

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
    dir = Directory.systemTemp.createTempSync('runmyai-att-ui-');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('window_manager'),
      (_) async => false,
    );
  });
  tearDown(() => dir.deleteSync(recursive: true));

  testWidgets('a file dropped while a message is edited is not added to the draft out of sight', (tester) async {
    tester.view.physicalSize = const Size(1600, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final storage = Storage(dir)
      ..writeFirstRun(const {'welcomeShown': true, 'storeHintClosed': true, 'firstMessageSent': true})
      ..writeLibrary(const LibraryData(downloaded: {'dummy/test'}, picked: 'dummy/test'));
    final store = (await tester.runAsync(() => ChatStore.open(dir)))!;
    addTearDown(() => tester.runAsync(store.close));
    final container = ProviderContainer(
      overrides: [
        storageProvider.overrideWithValue(storage),
        chatStoreProvider.overrideWithValue(store),
        backendProvider.overrideWithValue(_Backend()),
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
    await container.read(chatsProvider.notifier).send('hello', model);
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await tester.pump();
    final chatId = container.read(chatsProvider).openId!;
    final notes = File('${dir.path}/notes.txt')..writeAsStringSync('some notes');
    List<ChatAttachment> draft() => container.read(draftAttachmentsProvider)[chatId] ?? const [];

    Rect box() => tester.getRect(find.ancestor(of: find.byType(TextField), matching: find.byType(LookBox)).first);
    final before = box();
    container.read(chatsProvider.notifier).beginEdit(0, model);
    await tester.pump();
    expect(find.byKey(const Key('attach')), findsNothing, reason: 'no attach button while editing');
    expect(box(), before, reason: 'the box keeps its place and width');
    attachToMessageBox([notes.path]);
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 200)));
    await tester.pump();
    expect(draft(), isEmpty);
    expect(find.text('Files cannot be added while a message is edited.'), findsOneWidget);

    // Once the editing ends, a drop is attached as usual.
    container.read(chatsProvider.notifier).cancelEdit();
    await tester.pump();
    attachToMessageBox([notes.path]);
    for (var i = 0; i < 20 && draft().isEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    }
    await tester.pump();
    expect([for (final a in draft()) a.name], ['notes.txt']);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
  });
}
