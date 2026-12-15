// The `@` completion in the message box: token detection, whole-token backspace, the streamed
// (capped) file listing, typed absolute paths, Enter-to-accept. The listing is faked with a
// controllable stream, so the 50k case proves incremental delivery without a real rg run.
// Run: flutter test test/at_completion_test.dart
import 'dart:async';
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
import 'package:runmyai/state/providers.dart';
import 'package:runmyai/state/section.dart';
import 'package:runmyai/state/today.dart';
import 'package:runmyai/system/at_files.dart';
import 'package:runmyai/theme.dart';
import 'package:runmyai/ui/at_completion.dart';
import 'package:runmyai/ui/shell.dart';
import 'package:runmyai/ui/welcome.dart';

import 'fake_harness_client.dart';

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

class _Today extends TodayNotifier {
  @override
  DateTime build() => DateTime(2026, 12, 15);
}

void main() {
  group('token helpers', () {
    test('atTokenAt finds the token being typed, and only there', () {
      expect(atTokenAt('@alp', 4), (start: 0, query: 'alp'));
      expect(atTokenAt('hi @alp', 7), (start: 3, query: 'alp'));
      expect(atTokenAt('hi @alp', 3), isNull, reason: 'caret before the @');
      expect(atTokenAt('mail a@b.com', 12), isNull, reason: '@ not at a word start');
      expect(atTokenAt('two @a b', 8), isNull, reason: 'caret past the whitespace after the token');
      expect(atTokenAt('@a b', 2), (start: 0, query: 'a'));
      expect(atTokenAt('no token', 8), isNull);
      expect(atTokenAt('', 0), isNull);
    });

    test('spans cover the tokens as typed', () {
      expect(atTokenSpans('hi @a/b.txt and @c.txt ok'), [(start: 3, end: 11), (start: 16, end: 22)]);
      expect(atTokenSpans('none'), isEmpty);
      expect(atTokenSpans('mail a@b.com'), isEmpty);
    });

    TextEditingValue value(String text, int caret) =>
        TextEditingValue(text: text, selection: TextSelection.collapsed(offset: caret));

    test('backspace over a token deletes the whole token (and its trailing space)', () {
      // One char deleted inside the token.
      expect(
        expandAtTokenDeletion(value('hi @notes.txt ok', 8), value('hi @nots.txt ok', 7)),
        value('hi ok', 3),
      );
      // Caret after the token's trailing space: the space goes with the token.
      expect(
        expandAtTokenDeletion(value('hi @notes.txt ok', 14), value('hi @notes.txtok', 13)),
        value('hi ok', 3),
      );
      // Deleting ordinary text, inserting, or deleting the space before a token: untouched.
      expect(expandAtTokenDeletion(value('hello world', 8), value('hello wrld', 7)), isNull);
      expect(expandAtTokenDeletion(value('@a.txt', 2), value('@ab.txt', 3)), isNull);
      // The whole token selected and deleted stays the whole token.
      expect(
        expandAtTokenDeletion(
          const TextEditingValue(text: 'x @a.txt y', selection: TextSelection(baseOffset: 2, extentOffset: 8)),
          value('x  y', 2),
        ),
        value('x y', 2),
      );
    });

  });

  group('completion list (widgets)', () {
    late Directory dir;
    late ProviderContainer container;
    late FakeHarnessClient client;
    late AtFileLister lister;

    setUp(() {
      dir = Directory.systemTemp.createTempSync('runmyai-at-');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('window_manager'),
        (_) async => false,
      );
    });
    tearDown(() => dir.deleteSync(recursive: true));

    Future<void> pumpApp(WidgetTester tester) async {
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
          backendProvider.overrideWithValue(_Backend()),
          foldersProvider.overrideWith(() => FakeFolders('${dir.path}/main')),
          todayProvider.overrideWith(_Today.new),
          harnessChatClientProvider.overrideWithValue(client),
          atFileListerProvider.overrideWithValue((folders) => lister(folders)),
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

    Future<void> closeApp(WidgetTester tester) async {
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 1));
    }

    Future<void> finishTurn(WidgetTester tester) async {
      for (var i = 0; i < 60 && client.replies.isEmpty; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
        await tester.pump();
      }
      final reply = client.replies.last;
      reply
        ..add(const ReplyText('ok'))
        ..add(const ReplyDone({'predicted_n': 1, 'predicted_ms': 100}, finishReason: 'stop'));
      await reply.close();
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 120)));
      await tester.pump();
    }

    testWidgets('the streamed listing appears incrementally; Enter accepts instead of sending', (tester) async {
      final controller = StreamController<String>.broadcast();
      lister = (folders) => controller.stream;
      await pumpApp(tester);
      final dummy = container.read(catalogFilesProvider)['dummy/test']!.file;
      container.read(sectionProvider.notifier).select(Section.code);
      await tester.pump();
      await container.read(chatsProvider.notifier).send('hello code', dummy);
      await finishTurn(tester);
      final proj = Directory('${dir.path}/proj')..createSync(recursive: true);
      await container.read(chatsProvider.notifier).setMainFolder(container.read(chatsProvider).openId!, proj.path);
      await tester.pump();
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pump();

      await tester.enterText(find.byKey(const Key('message-box')), '@alp');
      await tester.pump();
      expect(find.byKey(const Key('at-item-0')), findsNothing, reason: 'nothing streamed yet');

      // One frame after the first path arrives, it is already selectable (no waiting for the
      // whole listing): the stream is consumed as it comes.
      controller.add('alpha.txt');
      controller.add('beta.txt');
      await tester.pump();
      expect(find.text('alpha.txt'), findsOneWidget);
      expect(find.text('beta.txt'), findsNothing, reason: 'filtered as typed');

      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      final field = tester.widget<TextField>(find.byKey(const Key('message-box')));
      expect(field.controller!.text, '@alpha.txt ');
      expect(client.promptTexts, ['hello code'], reason: 'Enter accepted the completion, nothing new sent');
      await controller.close();
      await closeApp(tester);
    });

    testWidgets('a 25k listing is capped at 20,000 without blocking the box', (tester) async {
      lister = (folders) async* {
        for (var i = 0; i < 25000; i++) {
          yield 'dir/file$i.txt';
        }
        yield 'dir/needle25000.txt';
      };
      await pumpApp(tester);
      final dummy = container.read(catalogFilesProvider)['dummy/test']!.file;
      container.read(sectionProvider.notifier).select(Section.code);
      await tester.pump();
      await container.read(chatsProvider.notifier).send('hello code', dummy);
      await finishTurn(tester);
      final proj = Directory('${dir.path}/proj')..createSync(recursive: true);
      await container.read(chatsProvider.notifier).setMainFolder(container.read(chatsProvider).openId!, proj.path);
      await tester.pump();
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 300)));
      await tester.pump();

      await tester.enterText(find.byKey(const Key('message-box')), '@needle25000');
      await tester.pump();
      expect(find.text('dir/needle25000.txt'), findsNothing, reason: 'past the 20,000 cap');
      await tester.enterText(find.byKey(const Key('message-box')), '@file19999');
      await tester.pump();
      expect(find.text('dir/file19999.txt'), findsOneWidget, reason: 'within the cap');
      await closeApp(tester);
    });

    testWidgets('a typed absolute path that exists is offered as itself', (tester) async {
      lister = (folders) => const Stream.empty();
      await pumpApp(tester);
      final target = File('${dir.path}/abs.txt')..writeAsStringSync('x');
      await tester.enterText(find.byKey(const Key('message-box')), '@${target.path}');
      await tester.pump();
      expect(find.text(target.path), findsOneWidget);
      await tester.tap(find.byKey(const Key('at-item-0')));
      await tester.pump();
      final field = tester.widget<TextField>(find.byKey(const Key('message-box')));
      expect(field.controller!.text, '@${target.path} ');
      await closeApp(tester);
    });

    testWidgets('one backspace deletes the whole token', (tester) async {
      lister = (folders) => const Stream.empty();
      await pumpApp(tester);
      await tester.enterText(find.byKey(const Key('message-box')), '@notes.txt ');
      await tester.pump();
      // The token is drawn bold and underlined.
      final field = tester.widget<TextField>(find.byKey(const Key('message-box')));
      final span = (field.controller! as AtTokenController).buildTextSpan(
        context: tester.element(find.byKey(const Key('message-box'))),
        style: const TextStyle(fontSize: 14),
        withComposing: false,
      );
      final tokenSpan = span.children!.whereType<TextSpan>().firstWhere((s) => s.text == '@notes.txt');
      expect(tokenSpan.style!.fontWeight, FontWeight.w700);
      expect(tokenSpan.style!.decoration, TextDecoration.underline);
      await tester.sendKeyEvent(LogicalKeyboardKey.backspace);
      await tester.pump();
      expect(field.controller!.text, '', reason: 'the token and its trailing space went together');
      await closeApp(tester);
    });
  });
}
