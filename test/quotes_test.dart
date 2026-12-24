// Quoted rows: what the model reads, the draft rows' state and their consumption, and that a reply has no selection menu.
// Run: flutter test test/quotes_test.dart
import 'dart:async';
import 'dart:io';

import 'package:flutter/gestures.dart' show PointerDeviceKind, PointerHoverEvent;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart' hide EnginePhase;
import 'package:runmyai/backend/backend.dart';
import 'package:runmyai/backend/dummy_backend.dart';
import 'package:runmyai/data/chat_store.dart';
import 'package:runmyai/data/models.dart';
import 'package:runmyai/data/quote_row.dart';
import 'package:runmyai/data/storage.dart';
import 'package:runmyai/state/chats.dart';
import 'package:runmyai/state/drafts.dart';
import 'package:runmyai/state/providers.dart';
import 'package:runmyai/state/queue.dart';
import 'package:runmyai/state/section.dart';
import 'package:runmyai/state/today.dart';
import 'package:runmyai/system/watch.dart';
import 'package:runmyai/theme.dart';
import 'package:runmyai/ui/buttons.dart';
import 'package:runmyai/ui/live_reply.dart';
import 'package:runmyai/ui/markdown/md_view.dart';
import 'package:runmyai/ui/pages/chat_page.dart' show quoteNeedsCommentText;
import 'package:runmyai/ui/shell.dart';
import 'package:runmyai/ui/step_block.dart';
import 'package:runmyai/ui/welcome.dart';

import 'fake_harness_client.dart';

class _StubChats extends ChatsNotifier {
  _StubChats(this._initial);

  final ChatsState _initial;

  @override
  ChatsState build() => _initial;

  void set(ChatsState s) => state = s;
}

void main() {
  group('what the model reads', () {
    const sky = QuoteRow(quote: 'blue sky', source: 'from your earlier reply', comment: 'why blue?');

    test('each row is its own block, with the comment when there is one, then the message', () {
      expect(
        withRows([sky, const QuoteRow(quote: 'line one\nline two', source: 'from your earlier reply')], 'what about this?'),
        'Quoted passage, from your earlier reply:\n> blue sky\nMy comment: why blue?\n\n'
        'Quoted passage, from your earlier reply:\n> line one\n> line two\n\n'
        'what about this?',
      );
      expect(withRows([sky], ''), 'Quoted passage, from your earlier reply:\n> blue sky\nMy comment: why blue?');
      expect(withRows(const [], 'plain'), 'plain');
    });

    test('the typed message is what is left when the blocks are taken off again', () {
      final sent = withRows([sky], 'and green?');
      expect(withoutRows([sky], sent), 'and green?');
      expect(withoutRows([sky], withRows([sky], '')), '');
      expect(withoutRows([sky], 'something else'), 'something else', reason: 'text without the blocks stays');
    });

    test('a row is kept in json and read back saved', () {
      const row = QuoteRow(quote: 'q', source: 's', comment: 'c', node: 3, from: 4, to: 5);
      final back = QuoteRow.fromJson(row.toJson())!;
      expect((back.quote, back.source, back.comment, back.node, back.from, back.to, back.saved), ('q', 's', 'c', 3, 4, 5, true));
      expect(QuoteRow.fromJson({'quote': 1}), isNull);
    });
  });

  group('quote source', () {
    const asked = 'make a file called notes.txt with my plan in it please';
    test('a unique passage names the reply and carries no surrounding words', () {
      final q = quoteSource('blue sky', 'The blue sky is wide. Grass is green.', asked);
      expect(q, '$quoteFromReplyTo "make a file called notes.txt with..."');
      expect(quoteSource('x', 'a x b', null), quoteFromEarlierReply);
    });

    test('a repeated passage carries the words around the occurrence the selection starts at', () {
      const reply = 'First, run the tests now. Then edit the file. Later, run the tests now. Finally ship it.';
      final first = quoteSource('run the tests now', reply, asked,
          from: reply.indexOf('run'), to: reply.indexOf('run') + 'run the tests now'.length);
      final second = quoteSource('run the tests now', reply, asked,
          from: reply.lastIndexOf('run the'), to: reply.lastIndexOf('run the') + 'run the tests now'.length);
      expect(first, contains('$quoteAfterWords "First,"'));
      expect(first, contains('$quoteBeforeWords ". Then edit"'));
      expect(second, contains('$quoteAfterWords "the file. Later,"'));
      expect(second, contains('$quoteBeforeWords ". Finally ship"'));
      expect(first, startsWith('$quoteFromReplyTo "make'));
      expect(quoteSource('run the tests now', reply, asked), '$quoteFromReplyTo "make a file called notes.txt with..."',
          reason: 'no place known: no guess');
    });
  });

  group('draft rows', () {
    QuoteRow row(String quote) => QuoteRow(quote: quote, source: 'from your earlier reply');

    test('add, change, list, remove and clear per draft key; a deleted chat takes its rows, in every version', () async {
      final stub = _StubChats(const ChatsState(chats: []));
      final container = ProviderContainer(
        overrides: [chatsProvider.overrideWith(() => stub)],
      );
      addTearDown(container.dispose);
      final rows = container.read(draftRowsProvider.notifier);

      rows.add('cA', row('first'));
      rows.add('cA', row('second'));
      rows.add('cA@4', row('other version'));
      rows.add('new:chat', row('fresh'));
      rows.add('cA', row('  '));
      expect([for (final r in rows.of('cA')) r.quote], ['first', 'second'], reason: 'empty quotes are not rows');
      rows.change('cA', 1, (r) => r.copyWith(comment: 'a comment', saved: true));
      expect(rows.of('cA')[1].comment, 'a comment');
      expect(rows.of('cA')[1].saved, isTrue);
      rows.removeAt('cA', 0);
      expect([for (final r in rows.of('cA')) r.quote], ['second']);
      rows.clear('cA');
      expect(rows.of('cA'), isEmpty);
      expect(rows.of('cA@4'), isNotEmpty, reason: 'another version keeps its own');

      rows.add('cA', row('again'));
      stub.set(ChatsState(chats: [ChatInfo(id: 'cA', title: 'A', createdAt: DateTime(2026), updatedAt: DateTime(2026))]));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      stub.set(const ChatsState(chats: []));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(rows.of('cA'), isEmpty, reason: 'the chat went away, its rows with it');
      expect(rows.of('cA@4'), isEmpty, reason: 'also the rows of its other versions');
      expect(rows.of('new:chat'), isNotEmpty, reason: 'section drafts stay');
    });
  });

  group('selection menu', () {
    testWidgets('a reply has no right-click menu: the selection area draws an empty one', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(Brightness.light),
          home: const Scaffold(body: MarkdownView(text: 'hello **world**', style: TextStyle(fontSize: 14))),
        ),
      );
      final area = tester.widget<SelectionArea>(find.byType(SelectionArea));
      final region = tester.state<SelectionAreaState>(find.byType(SelectionArea)).selectableRegion;
      expect(area.contextMenuBuilder!(tester.element(find.byType(SelectionArea)), region), isA<SizedBox>());
    });
  });

  group('ask about this button', () {
    testWidgets('selecting text shows it above the selection; pressing it quotes and clears', (tester) async {
      final quoted = <String>[];
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(Brightness.light),
          home: Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: Padding(
                padding: const EdgeInsets.all(60),
                child: MarkdownView(
                  text: 'hello world and more words',
                  style: const TextStyle(fontSize: 14),
                  onQuoteSelection: (selected, from, to) => quoted.add(selected),
                ),
              ),
            ),
          ),
        ),
      );
      expect(find.text('Ask about this'), findsNothing);
      final box = tester.getRect(find.byType(RichText).first);
      final g = await tester.startGesture(box.centerLeft + const Offset(2, 0), kind: PointerDeviceKind.mouse);
      await g.moveTo(box.centerLeft + const Offset(80, 0));
      await g.up();
      await tester.pump();
      await tester.pump();
      final button = find.byKey(const Key('ask-about-this'));
      expect(button, findsOneWidget);
      expect(tester.getBottomRight(button).dy, lessThanOrEqualTo(box.top + 1), reason: 'above the first line');
      expect(tester.getTopRight(button).dx, greaterThan(box.left + 40), reason: 'at the selection\'s right end');
      await tester.tap(button);
      await tester.pump();
      await tester.pump();
      expect(quoted, hasLength(1));
      expect(quoted.single, isNotEmpty);
      expect(button, findsNothing, reason: 'the selection is cleared');
    });

    testWidgets('a selection at the top of the visible chat gets the button under it', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(Brightness.light),
          home: Scaffold(
            body: ListView(
              children: [
                MarkdownView(
                  text: 'hello world and more words',
                  style: const TextStyle(fontSize: 14),
                  onQuoteSelection: (selected, from, to) {},
                ),
              ],
            ),
          ),
        ),
      );
      final box = tester.getRect(find.byType(RichText).first);
      final g = await tester.startGesture(box.centerLeft + const Offset(2, 0), kind: PointerDeviceKind.mouse);
      await g.moveTo(box.centerLeft + const Offset(80, 0));
      await g.up();
      await tester.pump();
      await tester.pump();
      final button = find.byKey(const Key('ask-about-this'));
      expect(button, findsOneWidget);
      expect(tester.getTopRight(button).dy, greaterThanOrEqualTo(box.top + 1),
          reason: 'no room above the first line at the top of the chat: under the selection');
    });

    Future<List<(String, int?, int?)>> quoteFrom(WidgetTester tester, String text, Finder Function() where, int a, int b) async {
      final quoted = <(String, int?, int?)>[];
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(Brightness.light),
          home: Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: Padding(
                padding: const EdgeInsets.all(60),
                child: MarkdownView(
                  text: text,
                  style: const TextStyle(fontSize: 14),
                  onQuoteSelection: (selected, from, to) => quoted.add((selected, from, to)),
                ),
              ),
            ),
          ),
        ),
      );
      await select(tester, where(), a, b);
      await tester.tap(find.byKey(const Key('ask-about-this')));
      await tester.pump();
      return quoted;
    }

    for (final text in [
      '### **The Town That Reversed on Tuesdays**\n\nOn the cliff edge of an island no map bothered to name.\n',
      'Some words, then **bold words** and more words after them on a long line.\n',
    ]) {
      testWidgets('the button sits at the top-right of the selected text itself: ${text.substring(0, 12)}', (tester) async {
        tester.view.physicalSize = const Size(1400, 600);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        await tester.pumpWidget(
          MaterialApp(
            theme: buildTheme(Brightness.light),
            home: Scaffold(
              body: Align(
                alignment: Alignment.topLeft,
                child: Padding(
                  padding: const EdgeInsets.all(60),
                  child: MarkdownView(text: text, style: const TextStyle(fontSize: 14), onQuoteSelection: (_, _, _) {}),
                ),
              ),
            ),
          ),
        );
        final word = text.contains('Town') ? 'The Town That Reversed on Tuesdays' : 'bold words';
        final finder = find.byWidgetPredicate((w) => w is RichText && w.text.toPlainText().contains(word)).first;
        final p = tester.renderObject<RenderParagraph>(finder);
        final plain = (tester.widget<RichText>(finder)).text.toPlainText();
        final a = plain.indexOf(word);
        await select(tester, finder, a, a + word.length);
        final boxes = p.getBoxesForSelection(TextSelection(baseOffset: a, extentOffset: a + word.length));
        final right = p.localToGlobal(boxes.last.toRect().topRight).dx;
        final button = find.byKey(const Key('ask-about-this'));
        expect(button, findsOneWidget);
        expect((tester.getBottomRight(button).dx - right).abs(), lessThan(4), reason: 'its right edge at the selection\'s');
        await tester.pumpWidget(const SizedBox());
      });
    }

    testWidgets('the second of two equal sentences is quoted with its own surrounding words', (tester) async {
      const reply = 'First, run the tests now. Then edit the file. Later, run the tests now. Finally ship it.';
      final at = reply.lastIndexOf('run the tests now');
      final q = await quoteFrom(tester, reply, () => find.byType(RichText).first, at, at + 'run the tests now'.length);
      expect(q.single, ('run the tests now', at, at + 'run the tests now'.length));
      final quote = quoteSource(q.single.$1, reply, null, from: q.single.$2, to: q.single.$3);
      expect(quote, contains('$quoteAfterWords "the file. Later,"'));
      expect(quote, contains('$quoteBeforeWords ". Finally ship"'));
    });

    testWidgets('a unique selection is quoted as text only', (tester) async {
      const reply = 'First, run the tests now. Then edit the file.';
      final q = await quoteFrom(tester, reply, () => find.byType(RichText).first, 7, 10);
      expect(q.single.$1, 'run');
      expect(q.single.$2, 7);
      expect(quoteSource('run', reply, null, from: q.single.$2, to: q.single.$3), quoteFromEarlierReply);
    });

    testWidgets('a repeated passage that crosses formatting still names its own occurrence', (tester) async {
      const reply = 'First, **the tests** now. Then edit the file. Later, **the tests** now. Finally ship it.';
      const drawn = 'First, the tests now. Then edit the file. Later, the tests now. Finally ship it.';
      final a = drawn.lastIndexOf('the tests now');
      final q = await quoteFrom(tester, reply, () => find.byType(RichText).first, a, a + 'the tests now'.length);
      expect(q.single.$1, 'the tests now');
      final quote = quoteSource(q.single.$1, reply, null, from: q.single.$2, to: q.single.$3);
      expect(quote, contains('$quoteBeforeWords ". Finally ship"'), reason: 'the second occurrence, not the first');
      expect(quote, contains('Later,'));
    });

    testWidgets('bold markers in the text do not move the place', (tester) async {
      const reply = 'See **the tests** now. Also the tests again.';
      final q = await quoteFrom(tester, reply, () => find.byType(RichText).first, 4, 13);
      expect(q.single.$1, 'the tests');
      expect(q.single.$2, reply.indexOf('the tests'));
      expect(q.single.$3, reply.indexOf('the tests') + 'the tests'.length);
    });

    testWidgets('a selection inside a code block maps to its place', (tester) async {
      const reply = 'Text\n\n```\nalpha beta\nalpha beta\n```\n';
      final second = reply.lastIndexOf('alpha');
      final code = find.byWidgetPredicate((w) => w is RichText && w.text.toPlainText() == 'alpha beta\nalpha beta');
      final q = await quoteFrom(tester, reply, () => code, 11, 16);
      expect(q.single, ('alpha', second, second + 5));
    });

    testWidgets('a selection inside a table cell maps to its place', (tester) async {
      const reply = '| a | b |\n|---|---|\n| one | two |\n| three | two |\n';
      final second = reply.lastIndexOf('two');
      final cell = find.byWidgetPredicate((w) => w is RichText && w.text.toPlainText() == 'two');
      final q = await quoteFrom(tester, reply, () => cell.last, 0, 3);
      expect(q.single, ('two', second, second + 3));
    });

    for (final word in ['Title', 'second', 'quoted']) {
      testWidgets('a selection in a heading, list item or block quote maps to its place: $word', (tester) async {
        const reply = '# Title here\n\n- first item\n- second item\n\n> quoted words\n';
        final at = reply.indexOf(word);
        final finder = find.byWidgetPredicate((w) => w is RichText && w.text.toPlainText().contains(word));
        final inner = word == 'second' ? 'second item'.indexOf(word) : 0;
        final q = await quoteFrom(tester, reply, () => finder.first, inner, inner + word.length);
        expect(q.single, (word, at, at + word.length));
      });
    }

    for (final reply in [
      '### **The Town That Reversed on Tuesdays**\n\nOn the cliff edge.\n',
      '## The Town That Reversed on Tuesdays\n\nOn the cliff edge.\n',
      '**The Town That Reversed on Tuesdays**\n\nOn the cliff edge.\n',
    ]) {
      testWidgets('a whole formatted title selected is quoted whole and maps to its place: ${reply.split('The').first}', (tester) async {
        const title = 'The Town That Reversed on Tuesdays';
        final finder = find.byWidgetPredicate((w) => w is RichText && w.text.toPlainText().contains(title));
        final q = await quoteFrom(tester, reply, () => finder.first, 0, title.length);
        final at = reply.indexOf(title);
        expect(q.single, (title, at, at + title.length));
      });
      testWidgets('part of a formatted title maps to its place: ${reply.split('The').first}', (tester) async {
        const title = 'The Town That Reversed on Tuesdays';
        const part = 'wn That Reversed';
        final finder = find.byWidgetPredicate((w) => w is RichText && w.text.toPlainText().contains(title));
        final inner = title.indexOf(part);
        final q = await quoteFrom(tester, reply, () => finder.first, inner, inner + part.length);
        final at = reply.indexOf(part);
        expect(q.single, (part, at, at + part.length));
      });
    }

    testWidgets('no button without onQuoteSelection', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(Brightness.light),
          home: const Scaffold(body: MarkdownView(text: 'hello world', style: TextStyle(fontSize: 14))),
        ),
      );
      final box = tester.getRect(find.byType(RichText).first);
      final g = await tester.startGesture(box.centerLeft + const Offset(2, 0), kind: PointerDeviceKind.mouse);
      await g.moveTo(box.centerLeft + const Offset(40, 0));
      await g.up();
      await tester.pump();
      await tester.pump();
      expect(find.text('Ask about this'), findsNothing);
    });
  });

  group('box consumption (widgets)', () {
    late Directory dir;
    late ProviderContainer container;
    late FakeHarnessClient client;

    setUp(() {
      dir = Directory.systemTemp.createTempSync('runmyai-quotes-');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('window_manager'),
        (_) async => false,
      );
    });
    tearDown(() => dir.deleteSync(recursive: true));

    Future<void> pumpApp(WidgetTester tester, {Backend? backend}) async {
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
          backendProvider.overrideWithValue(backend ?? _Backend()),
          foldersProvider.overrideWith(() => FakeFolders('${dir.path}/main')),
          todayProvider.overrideWith(_Today.new),
          harnessChatClientProvider.overrideWithValue(client),
          atFileListerProvider.overrideWithValue((_) => const Stream<String>.empty()),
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

    const sky = QuoteRow(quote: 'quoted passage', source: 'from your earlier reply', comment: 'why?');

    testWidgets('a steer carries the rows to the model and consumes them', (tester) async {
      await pumpApp(tester);
      final dummy = container.read(catalogFilesProvider)['dummy/test']!.file;
      container.read(sectionProvider.notifier).select(Section.code);
      await tester.pump();
      // A reply is being written (the fake holds it open).
      unawaited(container.read(chatsProvider.notifier).send('hello code', dummy));
      for (var i = 0; i < 60 && client.replies.isEmpty; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
        await tester.pump();
      }
      final key = shownDraftKey(container.read(chatsProvider));
      container.read(draftRowsProvider.notifier).add(key, sky);
      await tester.pump();
      expect(find.byKey(const Key('quote-row-0')), findsOneWidget);

      await tester.enterText(find.byKey(const Key('message-box')), 'steer this');
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 80)));
      await tester.pump();
      expect(client.steers, [withRows(const [sky], 'steer this')]);
      expect(container.read(draftRowsProvider)[key] ?? const <QuoteRow>[], isEmpty, reason: 'the steer took the rows');
      await finishTurn(tester);
      await tester.pump(const Duration(milliseconds: 600)); // flush the draft-save debounce
    });

    testWidgets('while a reply is written its live block is the last thing, under the words before a step too', (tester) async {
      await pumpApp(tester);
      final dummy = container.read(catalogFilesProvider)['dummy/test']!.file;
      unawaited(container.read(chatsProvider.notifier).send('hello', dummy));
      for (var i = 0; i < 60 && client.replies.isEmpty; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
        await tester.pump();
      }
      final reply = client.replies.single;
      Future<void> add(ReplyEvent e) async {
        reply.add(e);
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 60)));
        for (var i = 0; i < 12; i++) {
          await tester.pump(const Duration(milliseconds: 100));
        }
      }

      Finder words(String part) => find.byWidgetPredicate((w) => w is RichText && w.text.toPlainText().contains(part));
      List<StepBlock> blocks() => tester.widgetList<StepBlock>(find.byType(StepBlock)).toList();
      double top(StepBlock b) => tester.getTopLeft(find.byWidget(b)).dy;
      void liveIsLast(String part, {required int closed}) {
        final all = blocks();
        expect([for (final b in all) b.live], [for (var i = 0; i < closed; i++) false, true], reason: part);
        final live = find.byType(LiveReply);
        final end = live.evaluate().isNotEmpty && tester.widget<LiveReply>(live.last).text.contains(part)
            ? tester.getRect(live.last)
            : tester.getRect(words(part).last);
        expect(top(all.last), greaterThanOrEqualTo(end.bottom - 1), reason: part);
        expect(top(all.first), lessThan(end.top + 1), reason: part);
      }

      await add(const ReplyThinking('First a plan.'));
      expect(blocks().single.live, isTrue);
      await add(const ReplyText('Now the fix:'));
      liveIsLast('Now the fix', closed: 1);
      await add(const ReplyToolDraft(name: 'edit', argsJson: '{"path":"a.ts"'));
      // (a state word stays at least 0.6 s, by the real clock)
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 700)));
      await tester.pump(const Duration(milliseconds: 250));
      liveIsLast('Now the fix', closed: 1);
      expect(find.textContaining('Editing'), findsOneWidget);
      final before = top(blocks().last);
      await add(const ReplyToolStart(callId: 'c1', name: 'edit', label: 'Edit', argsText: 'a.ts'));
      liveIsLast('Now the fix', closed: 1);
      expect(top(blocks().last), closeTo(before, 1), reason: 'it does not move when the step starts');
      await add(const ReplyToolEnd(callId: 'c1', name: 'edit', label: 'Edit', resultText: 'ok'));
      await add(const ReplyText('All done.'));
      liveIsLast('All done', closed: 2);
      reply.add(const ReplyDone({'predicted_n': 1, 'predicted_ms': 100}, finishReason: 'stop'));
      await reply.close();
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 120)));
      await tester.pump(const Duration(milliseconds: 600));
      expect(blocks().any((b) => b.live), isFalse);
    });

    for (final (how, key) in [('its X', 'pending-followup-edit-0'), ('a click', 'pending-followup-0')]) {
      testWidgets('$how puts a waiting message back into the box', (tester) async {
        await pumpApp(tester);
        client.queueUpdates = true;
        final dummy = container.read(catalogFilesProvider)['dummy/test']!.file;
        final notifier = container.read(chatsProvider.notifier);
        unawaited(notifier.send('make a game', dummy));
        Future<void> wait() async {
          await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 60)));
          await tester.pump(const Duration(milliseconds: 100));
        }

        for (var i = 0; i < 30 && client.replies.isEmpty; i++) {
          await wait();
        }
        await wait();
        await tester.runAsync(() => notifier.followUp('host it somewhere'));
        await wait();
        expect(find.byKey(const Key('pending-followups')), findsOneWidget);
        final at = tester.getRect(find.byKey(Key(key)));
        await tester.tapAt(key.contains('edit') ? at.center : at.centerLeft + const Offset(20, 0));
        await wait();
        await wait();
        expect(find.byKey(const Key('pending-followups')), findsNothing);
        expect(client.followUps, isEmpty);
        expect(tester.widgetList<EditableText>(find.byType(EditableText)).map((e) => e.controller.text), contains('host it somewhere'));
        client.replies.single.add(const ReplyDone({'predicted_n': 1, 'predicted_ms': 100}, finishReason: 'stop'));
        await client.replies.single.close();
        await wait();
        await tester.pump(const Duration(milliseconds: 600));
      });
    }

    testWidgets('Compact now with nothing replying has its line at the end of the chat while it runs', (tester) async {
      await pumpApp(tester);
      Future<void> wait() async {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 60)));
        await tester.pump(const Duration(milliseconds: 100));
      }

      final notifier = container.read(chatsProvider.notifier);
      unawaited(notifier.send('make a game', container.read(catalogFilesProvider)['dummy/test']!.file));
      for (var i = 0; i < 30 && client.replies.isEmpty; i++) {
        await wait();
      }
      client.replies.single
        ..add(const ReplyText('Done.'))
        ..add(const ReplyDone({'predicted_n': 1, 'predicted_ms': 100}, finishReason: 'stop'));
      await client.replies.single.close();
      for (var i = 0; i < 6; i++) {
        await wait();
      }
      client.compactGate = Completer<void>();
      unawaited(notifier.compactIdle(container.read(chatsProvider).openId!));
      await wait();
      await wait();
      expect(find.byKey(const Key('idle-compacting')), findsOneWidget);
      expect(find.textContaining('Compacting', findRichText: true), findsWidgets);
      client.compactGate!.complete();
      await wait();
      await wait();
      expect(find.byKey(const Key('idle-compacting')), findsNothing);
      await tester.pump(const Duration(milliseconds: 600));
    });

    testWidgets('the work before a message sent mid-task is drawn above it, never inside the answer under it', (tester) async {
      await pumpApp(tester);
      final dummy = container.read(catalogFilesProvider)['dummy/test']!.file;
      unawaited(container.read(chatsProvider.notifier).send('make a game', dummy));
      for (var i = 0; i < 60 && client.replies.isEmpty; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
        await tester.pump();
      }
      const table = 'Here:\n\n| Type | Wave |\n|---|---|\n| Walker | 1 |\n| Runner | 3 |\n| Brute | 5 |\n';
      client.replies.single
        ..add(ReplyText('A long plan. ' * 4))
        ..add(const ReplyToolStart(callId: 'c1', name: 'write', label: 'Write', argsText: 'a.ts'))
        ..add(const ReplyToolEnd(callId: 'c1', name: 'write', label: 'Write', resultText: 'ok'))
        ..add(const ReplyUserMessage('which enemies?'))
        ..add(const ReplyNextMessage())
        ..add(const ReplyText(table));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 80)));
      for (var i = 0; i < 30; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      final blocks = tester.widgetList<StepBlock>(find.byType(StepBlock)).toList();
      final asked = tester.getTopLeft(find.text('which enemies?')).dy;
      final placed = [for (final b in blocks) (b.steps.length, b.live, tester.getTopLeft(find.byWidget(b)).dy < asked)];
      expect(placed.first, (1, false, true), reason: 'the work above the message');
      expect(placed.last, (0, true, false), reason: 'the live line under the new answer');
      expect([for (final p in placed) if (p.$1 > 0) p], hasLength(1));
      expect(tester.widget<LiveReply>(find.byType(LiveReply)).text, table, reason: 'in one piece');
      client.replies.single.add(const ReplyDone({'predicted_n': 1, 'predicted_ms': 100}, finishReason: 'stop'));
      await client.replies.single.close();
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 150)));
      await tester.pump(const Duration(milliseconds: 600));
    });

    /// Ends the turn that is the [count]th reply the fake held open, with [text].
    Future<void> answer(WidgetTester tester, int count, String text) async {
      for (var i = 0; i < 60 && client.replies.length < count; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
        await tester.pump();
      }
      client.replies[count - 1]
        ..add(ReplyText(text))
        ..add(const ReplyDone({'predicted_n': 1, 'predicted_ms': 100}, finishReason: 'stop'));
      await client.replies[count - 1].close();
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 150)));
      await tester.pump(const Duration(milliseconds: 600)); // the reply sound's timer and the draft-save debounce
    }

    String boxText(WidgetTester tester) => tester.widget<TextField>(find.byKey(const Key('message-box'))).controller!.text;

    testWidgets('the model starts only when a message is sent: not at start, on opening a chat or typing', (tester) async {
      final backend = _CountingBackend();
      await pumpApp(tester, backend: backend);
      final chats = container.read(chatsProvider.notifier);
      expect(backend.starts, 0, reason: 'the app started');
      await tester.enterText(find.byKey(const Key('message-box')), 'half typed');
      await tester.pump(const Duration(milliseconds: 600));
      expect(backend.starts, 0, reason: 'typing');
      await tester.tap(find.byKey(const Key('send')));
      await tester.pump();
      await answer(tester, 1, 'an answer');
      expect(backend.starts, 1, reason: 'Send');
      // (also: the sent message has no right-click menu, like the reply)
      final sent = tester.widget<SelectableText>(find.widgetWithText(SelectableText, 'half typed'));
      final editable = find.descendant(of: find.widgetWithText(SelectableText, 'half typed'), matching: find.byType(EditableText));
      expect(sent.contextMenuBuilder!(tester.element(editable), tester.state<EditableTextState>(editable)), isA<SizedBox>());
      final id = container.read(chatsProvider).openId!;
      chats.newChat();
      await tester.pump();
      await tester.runAsync(() => chats.open(id));
      await tester.pump(const Duration(milliseconds: 600));
      expect(backend.starts, 1, reason: 'opening a chat');
    });

    testWidgets('typing while the reply is written: a waiting message going out keeps the box\'s text and cursor', (tester) async {
      await pumpApp(tester);
      final dummy = container.read(catalogFilesProvider)['dummy/test']!.file;
      final chats = container.read(chatsProvider.notifier);
      unawaited(chats.send('one', dummy));
      await answer(tester, 1, 'first answer');
      unawaited(chats.send('two', dummy));
      for (var i = 0; i < 60 && client.replies.length < 2; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
        await tester.pump();
      }
      final state = container.read(chatsProvider);
      container.read(queueProvider.notifier).add(state.openId!, 'waiting one', after: lastShownNode(state.open!.messages));
      final before = shownDraftKey(state);
      await tester.enterText(find.byKey(const Key('message-box')), 'hello world');
      final box = tester.widget<TextField>(find.byKey(const Key('message-box'))).controller!;
      box.selection = const TextSelection.collapsed(offset: 5);
      await tester.pump();

      await answer(tester, 2, 'second answer'); // the waiting message goes out by itself
      for (var i = 0; i < 60 && client.replies.length < 3; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
        await tester.pump();
      }
      expect(client.promptTexts.last, 'waiting one');
      expect(shownDraftKey(container.read(chatsProvider)), isNot(before));
      expect(box.text, 'hello world');
      expect(box.selection, const TextSelection.collapsed(offset: 5), reason: 'the cursor stays where it was');
      await answer(tester, 3, 'third answer');
      expect(box.text, 'hello world');
    });

    testWidgets('the cursor stays in the message box: the first message sent, its reply, a new chat', (tester) async {
      await pumpApp(tester);
      bool boxHasCursor() =>
          tester.widget<EditableText>(find.descendant(of: find.byKey(const Key('message-box')), matching: find.byType(EditableText))).focusNode.hasFocus;
      expect(boxHasCursor(), isTrue, reason: 'at start');
      await tester.enterText(find.byKey(const Key('message-box')), 'first message');
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(boxHasCursor(), isTrue, reason: 'right after sending the first message');
      for (var i = 0; i < 60 && client.replies.isEmpty; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
        await tester.pump();
      }
      Future<void> step(ReplyEvent e, String when) async {
        client.replies.single.add(e);
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 60)));
        for (var i = 0; i < 5; i++) {
          await tester.pump(const Duration(milliseconds: 100));
        }
        expect(boxHasCursor(), isTrue, reason: when);
      }
      await step(const ReplyLoading('Test model'), 'while the model loads');
      await step(const ReplyLoaded(), 'the model loaded');
      await step(const ReplyProgress(processed: 10, total: 20), 'while the chat is read');
      await step(const ReplyThinking('hmm'), 'while it thinks');
      await step(const ReplyText('an'), 'while it writes');
      await answer(tester, 1, ' answer');
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(boxHasCursor(), isTrue, reason: 'after its reply');
      await tester.tap(find.byKey(const Key('new-chat')));
      for (var i = 0; i < 5; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(boxHasCursor(), isTrue, reason: 'a new chat opened');
    });

    testWidgets('the cursor comes back to the box after a click on Send, and after New chat on a new chat', (tester) async {
      await pumpApp(tester);
      bool boxHasCursor() =>
          tester.widget<EditableText>(find.descendant(of: find.byKey(const Key('message-box')), matching: find.byType(EditableText))).focusNode.hasFocus;
      await tester.tap(find.byKey(const Key('new-chat')));
      await tester.pump(const Duration(milliseconds: 100));
      expect(boxHasCursor(), isTrue, reason: 'New chat clicked while a new chat is open');
      await tester.enterText(find.byKey(const Key('message-box')), 'first message');
      await tester.tap(find.byKey(const Key('send')));
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(boxHasCursor(), isTrue, reason: 'Send clicked');
      await answer(tester, 1, 'an answer');
      await tester.pump(const Duration(milliseconds: 300));
      expect(boxHasCursor(), isTrue, reason: 'after its reply');
    });

    testWidgets('typing with no cursor in the box (the window counted as inactive) puts the letters and the cursor there',
        (tester) async {
      await pumpApp(tester);
      final dummy = container.read(catalogFilesProvider)['dummy/test']!.file;
      bool boxHasCursor() =>
          tester.widget<EditableText>(find.descendant(of: find.byKey(const Key('message-box')), matching: find.byType(EditableText))).focusNode.hasFocus;
      unawaited(container.read(chatsProvider.notifier).send('hello', dummy));
      await answer(tester, 1, 'an answer');
      // The state Flutter leaves on a desktop when the window counts as inactive: the keys with the window itself,
      // nowhere inside it. (Tests run as a phone, where Flutter does not do this: set directly.)
      FocusManager.instance.primaryFocus!.unfocus(disposition: UnfocusDisposition.scope);
      await tester.pump();
      expect(boxHasCursor(), isFalse, reason: 'the state the app was left in');

      expect(boxHasCursor(), isFalse, reason: 'the window itself has the keys, not the box');
      await tester.sendKeyEvent(LogicalKeyboardKey.keyH);
      await tester.pump();
      expect(boxHasCursor(), isTrue, reason: 'typing brought the cursor');
      expect(boxText(tester), 'h', reason: 'and the letter');
      await tester.pump(const Duration(milliseconds: 600));
    });

    testWidgets('the box is linked to the keyboard again after a send and on opening a chat, not only focused',
        (tester) async {
      await pumpApp(tester);
      final dummy = container.read(catalogFilesProvider)['dummy/test']!.file;
      unawaited(container.read(chatsProvider.notifier).send('hello', dummy));
      await answer(tester, 1, 'an answer');
      final id = container.read(chatsProvider).openId!;
      bool shown() => tester.testTextInput.log.any((c) => c.method == 'TextInput.show');

      tester.testTextInput.log.clear();
      await tester.enterText(find.byKey(const Key('message-box')), 'second');
      tester.testTextInput.log.clear();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(shown(), isTrue, reason: 'after a send: the keyboard link is made again');
      await answer(tester, 2, 'another answer');

      container.read(chatsProvider.notifier).newChat();
      await tester.pump();
      tester.testTextInput.log.clear();
      await tester.runAsync(() => container.read(chatsProvider.notifier).open(id));
      await tester.pump();
      await tester.pump();
      expect(shown(), isTrue, reason: 'on opening a chat');
    });

    testWidgets('when the window becomes active again, the box that has the keys is linked to the keyboard again',
        (tester) async {
      await pumpApp(tester);
      final box = tester.widget<EditableText>(find.descendant(of: find.byKey(const Key('message-box')), matching: find.byType(EditableText))).focusNode;
      expect(box.hasFocus, isTrue);
      tester.testTextInput.log.clear();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pump();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      await tester.pump();
      expect(box.hasFocus, isTrue);
      expect(tester.testTextInput.log.any((c) => c.method == 'TextInput.show'), isTrue,
          reason: 'linked again, as a click would (Linux: the engine does not on its own)');
    }, skip: !Platform.isLinux);

    testWidgets('Tab onto a menu button (menu closed), then typing: the letters and the cursor go to the box', (tester) async {
      await pumpApp(tester);
      final box = tester.widget<EditableText>(find.descendant(of: find.byKey(const Key('message-box')), matching: find.byType(EditableText))).focusNode;
      expect(box.hasFocus, isTrue);
      bool onMenuButton() {
        final at = FocusManager.instance.primaryFocus?.context;
        return at != null && MenuController.maybeOf(at) != null;
      }
      for (var i = 0; i < 30 && !onMenuButton(); i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pump();
      }
      expect(onMenuButton(), isTrue, reason: 'Tab reached a menu button');
      expect(MenuController.maybeOf(FocusManager.instance.primaryFocus!.context!)!.isOpen, isFalse);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyH);
      await tester.pump();
      expect(box.hasFocus, isTrue, reason: 'typing brought the cursor back');
      expect(boxText(tester), 'h');
      await tester.pump(const Duration(milliseconds: 600));
    });

    testWidgets('a mouse click on the chat area or New chat, and opening a chat again, never take the cursor off the box', (tester) async {
      await pumpApp(tester);
      final dummy = container.read(catalogFilesProvider)['dummy/test']!.file;
      unawaited(container.read(chatsProvider.notifier).send('hello', dummy));
      await answer(tester, 1, 'an answer');
      final id = container.read(chatsProvider).openId!;
      final box = tester.widget<EditableText>(find.descendant(of: find.byKey(const Key('message-box')), matching: find.byType(EditableText))).focusNode;
      expect(box.hasFocus, isTrue);
      var lost = 0;
      void watch() {
        if (!box.hasFocus) lost++;
      }
      box.addListener(watch);
      tester.testTextInput.log.clear();
      // the chat area (no control there), then New chat - clicked with the mouse, as on a desktop
      await tester.tapAt(tester.getCenter(find.byType(ListView).first), kind: PointerDeviceKind.mouse);
      await tester.pump();
      await tester.tap(find.byKey(const Key('new-chat')), kind: PointerDeviceKind.mouse);
      for (var i = 0; i < 5; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      // and back into the chat: the cards that come with an open chat appear above the box again
      final field = find.descendant(of: find.byKey(const Key('message-box')), matching: find.byType(EditableText));
      final before = tester.state(field);
      await tester.runAsync(() => container.read(chatsProvider.notifier).open(id));
      for (var i = 0; i < 5; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(identical(tester.state(field), before), isTrue, reason: 'the same text field, not one built again');
      box.removeListener(watch);
      expect(lost, 0, reason: 'the box kept the keys the whole time');
      expect(tester.testTextInput.log.where((c) => c.method == 'TextInput.clearClient' || c.method == 'TextInput.hide'), isEmpty,
          reason: 'never unlinked from the keyboard');
      expect(box.hasFocus, isTrue);
    });

    testWidgets('a row: its comment field, Save, Edit, Remove; a comment is needed; rows alone are sent', (tester) async {
      await pumpApp(tester);
      final dummy = container.read(catalogFilesProvider)['dummy/test']!.file;
      container.read(sectionProvider.notifier).select(Section.code);
      await tester.pump();
      unawaited(container.read(chatsProvider.notifier).send('hello', dummy));
      await answer(tester, 1, 'blue sky above');
      final key = shownDraftKey(container.read(chatsProvider));
      final rows = container.read(draftRowsProvider.notifier);
      rows.add(key, const QuoteRow(quote: 'quoted passage', source: 'from your earlier reply'));
      rows.add(key, QuoteRow(quote: 'a very long quoted passage ' * 8, source: 'from your earlier reply'));
      await tester.pump();
      expect(find.byKey(const Key('quote-comment')), findsNWidgets(2), reason: 'a new row has its field open');

      final first = find.byKey(const Key('quote-row-0'));
      for (final r in [first, find.byKey(const Key('quote-row-1'))]) {
        final whole = tester.getRect(r);
        final remove = tester.getRect(find.descendant(of: r, matching: find.byKey(const Key('quote-remove'))));
        final place = tester.getRect(find.descendant(of: r, matching: find.byKey(const Key('quote-place'))));
        expect(whole.right - remove.right, lessThan(16), reason: 'the buttons at the row\'s right end');
        expect(place.width, lessThanOrEqualTo(whole.width * 0.4 + 1), reason: 'the quoted bit takes at most 40 %');
      }
      expect(find.descendant(of: first, matching: find.text(':')), findsOneWidget, reason: 'a colon after the quoted bit');
      expect(tester.widget<AppIconButton>(find.descendant(of: first, matching: find.byKey(const Key('quote-save')))).onTap, isNull,
          reason: 'no Save without a comment');
      final field = tester.widget<TextField>(find.descendant(of: first, matching: find.byType(TextField)));
      expect(field.decoration!.hintText, 'Your comment on this');
      await tester.enterText(find.descendant(of: first, matching: find.byKey(const Key('quote-comment'))), 'why blue?');
      expect(container.read(draftRowsProvider)[key]![0].comment, 'why blue?');
      await tester.pump();
      await tester.tap(find.descendant(of: first, matching: find.byKey(const Key('quote-save'))));
      await tester.pump();
      expect(find.descendant(of: first, matching: find.byKey(const Key('quote-comment'))), findsNothing);
      expect(find.descendant(of: first, matching: find.text('why blue?')), findsOneWidget, reason: 'saved: compact, with the comment');
      expect(find.descendant(of: first, matching: find.byKey(const Key('quote-edit'))), findsOneWidget);
      expect(find.textContaining('…'), findsOneWidget, reason: 'a long quote is shortened');

      await tester.tap(find.descendant(of: first, matching: find.byKey(const Key('quote-edit'))));
      await tester.pump();
      expect(find.descendant(of: first, matching: find.byKey(const Key('quote-comment'))), findsOneWidget);
      await tester.tap(find.descendant(of: first, matching: find.byKey(const Key('quote-remove'))));
      await tester.pump();
      expect(container.read(draftRowsProvider)[key]!.length, 1);
      expect(find.byKey(const Key('quote-row-1')), findsNothing);

      // The long one has no comment: nothing goes out, Enter included.
      expect(tester.widget<AppIconButton>(find.byKey(const Key('send'))).onTap, isNull);
      final sentBefore = client.promptTexts.length;
      await tester.showKeyboard(find.byKey(const Key('message-box')));
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(client.promptTexts.length, sentBefore);
      expect(find.text(quoteNeedsCommentText), findsOneWidget);

      // With its comment it is sent with the empty message box.
      await tester.enterText(find.descendant(of: find.byKey(const Key('quote-row-0')), matching: find.byKey(const Key('quote-comment'))), 'and this?');
      await tester.pump();
      expect(find.text(quoteNeedsCommentText), findsNothing);
      await tester.tap(find.byKey(const Key('send')));
      await tester.pump();
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 80)));
      await tester.pump();
      expect(client.promptTexts.last, startsWith('Quoted passage, from your earlier reply:\n> a very long quoted passage'));
      expect(client.promptTexts.last, contains('My comment: and this?'));
      expect(container.read(draftRowsProvider)[key] ?? const <QuoteRow>[], isEmpty);
      expect(find.byKey(const Key('sent-quote-0')), findsOneWidget, reason: 'the sent message shows its row above its text');
      await answer(tester, 2, 'done');
    });

    testWidgets('Ask about this puts the cursor in the new row\'s comment field', (tester) async {
      await pumpApp(tester);
      final dummy = container.read(catalogFilesProvider)['dummy/test']!.file;
      unawaited(container.read(chatsProvider.notifier).send('hello', dummy));
      await answer(tester, 1, 'The blue sky is wide over the hills.');
      for (var i = 0; i < 20; i++) {
        await tester.pump(const Duration(milliseconds: 100)); // the reply's words finish appearing
      }
      // The message box has the keyboard first, as when the user just typed.
      await tester.showKeyboard(find.byKey(const Key('message-box')));
      await tester.pump();
      final finder = find.byWidgetPredicate((w) => w is RichText && w.text.toPlainText().contains('blue sky')).first;
      await select(tester, finder, 4, 12);
      await tester.tap(find.byKey(const Key('ask-about-this')));
      await tester.pump();
      await tester.pump();
      final comment = find.descendant(of: find.byKey(const Key('quote-row-0')), matching: find.byType(EditableText));
      expect(tester.widget<EditableText>(comment).focusNode.hasFocus, isTrue);
      await tester.pump(const Duration(milliseconds: 600));
    });

    testWidgets('pointing at a row lights its passage up in the reply; clicking it goes there', (tester) async {
      await pumpApp(tester);
      final dummy = container.read(catalogFilesProvider)['dummy/test']!.file;
      container.read(sectionProvider.notifier).select(Section.code);
      await tester.pump();
      final lines = [for (var i = 0; i < 80; i++) 'Line number $i of the answer.\n'].join('\n');
      unawaited(container.read(chatsProvider.notifier).send('hello', dummy));
      await answer(tester, 1, lines);
      for (var i = 0; i < 40; i++) {
        await tester.pump(const Duration(milliseconds: 100)); // the reply's words finish appearing
      }
      final reply = container.read(chatsProvider).open!.messages[1];
      final from = lines.indexOf('Line number 2 ');
      final row = QuoteRow(quote: 'Line number 2 of the answer.', source: 'from your earlier reply', node: reply.node, from: from, to: from + 27);
      container.read(draftRowsProvider.notifier).add(shownDraftKey(container.read(chatsProvider)), row);
      await tester.pump();

      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      final place = find.descendant(of: find.byKey(const Key('quote-row-0')), matching: find.byKey(const Key('quote-place')));
      await mouse.moveTo(tester.getCenter(place));
      await tester.pump();
      expect(container.read(quoteHoverProvider), (node: reply.node!, from: from, to: from + 27));
      final marked = tester.widgetList<MarkdownView>(find.byType(MarkdownView)).where((m) => m.marks.isNotEmpty);
      expect(marked.single.marks.single, (start: from, end: from + 27), reason: 'the reply draws that passage marked');
      await mouse.moveTo(Offset.zero);
      await tester.pump();
      expect(container.read(quoteHoverProvider), isNull);
      expect(tester.widgetList<MarkdownView>(find.byType(MarkdownView)).where((m) => m.marks.isNotEmpty), isEmpty);

      // The chat is at its end; clicking the row scrolls up to the passage.
      final scroll = tester.widget<ListView>(find.byType(ListView).first).controller!.position;
      final before = scroll.pixels;
      expect(before, greaterThan(100), reason: 'the long reply left the chat scrolled down');
      await tester.tap(place);
      await tester.pump();
      for (var i = 0; i < 30; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(scroll.pixels, lessThan(before - 50));
      await mouse.removePointer();
      await tester.pump(const Duration(milliseconds: 600));
    });

    testWidgets('the sent message shows its rows above its text; pointing at one lights the passage up', (tester) async {
      await pumpApp(tester);
      final dummy = container.read(catalogFilesProvider)['dummy/test']!.file;
      container.read(sectionProvider.notifier).select(Section.code);
      await tester.pump();
      unawaited(container.read(chatsProvider.notifier).send('hello', dummy));
      await answer(tester, 1, 'blue sky above');
      final reply = container.read(chatsProvider).open!.messages[1];
      final long = 'why? ${'and what about the colour of the sea at night, ' * 6}'.trim();
      final row = QuoteRow(quote: 'blue sky', source: 'from your earlier reply', comment: long, node: reply.node, from: 0, to: 8);
      unawaited(container.read(chatsProvider.notifier).send('and then?', dummy, rows: [row]));
      await tester.pump();
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 60)));
      await tester.pump();
      final sent = find.byKey(const Key('sent-quote-0'));
      expect(sent, findsOneWidget);
      final said = find.descendant(of: sent, matching: find.byKey(const Key('quote-comment-text')));
      expect(tester.widget<Text>(said).overflow, TextOverflow.ellipsis, reason: 'one line, shortened');
      final tip = tester.widget<Tooltip>(find.ancestor(of: said, matching: find.byType(Tooltip)).first);
      expect(tip.message, long, reason: 'the whole comment on pointing at it');
      expect(find.ancestor(of: find.descendant(of: sent, matching: find.byKey(const Key('quote-text'))), matching: find.byType(Tooltip)),
          findsNothing, reason: 'only the user\'s comment');
      expect(find.text('and then?'), findsOneWidget, reason: 'the message text, without the blocks');
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      await mouse.moveTo(tester.getCenter(find.descendant(of: sent, matching: find.byKey(const Key('quote-place')))));
      await tester.pump();
      expect(container.read(quoteHoverProvider), (node: reply.node!, from: 0, to: 8));
      await mouse.removePointer();
      await answer(tester, 2, 'done');

      // A comment that fits has no tooltip.
      unawaited(container.read(chatsProvider.notifier).send('more', dummy, rows: [row.copyWith(comment: 'short one')]));
      await answer(tester, 3, 'ok');
      final second = find.byKey(const Key('sent-quote-0')).last;
      final shortSaid = find.descendant(of: second, matching: find.byKey(const Key('quote-comment-text')));
      expect(tester.widget<Text>(shortSaid).data, 'short one');
      expect(find.ancestor(of: shortSaid, matching: find.byType(Tooltip)), findsNothing, reason: 'not shortened: no tooltip');
    });

  });
}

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

/// Counts the engine starts a chat asks for.
class _CountingBackend extends _Backend implements EngineControl {
  var starts = 0;

  @override
  Watchable<EngineState> get engineState => Watch(const EngineState(EnginePhase.stopped));
  @override
  List<String> get logLines => const [];
  @override
  Changes get logChanged => Signal();
  @override
  Future<void> startEngine(ModelFile file, EngineRun run, {bool restart = false}) async => starts++;
  @override
  Future<void> stopEngine() async {}
  @override
  Future<void> eraseChatState(String chatId) async {}
  @override
  Future<void> setPinnedChats(List<String> chatIds) async {}
  @override
  Future<String?> reportedVersion() async => null;
}

class _Today extends TodayNotifier {
  @override
  DateTime build() => DateTime(2026, 12, 15);
}

// Selects drawn characters [a, b) of the paragraph found by [finder] with the mouse.
Future<void> select(WidgetTester tester, Finder finder, int a, int b) async {
  final boxes = tester.renderObject<RenderParagraph>(finder).getBoxesForSelection(TextSelection(baseOffset: a, extentOffset: b));
  final p = tester.renderObject<RenderParagraph>(finder);
  final from = p.localToGlobal(boxes.first.toRect().centerLeft) + const Offset(2, 0);
  final to = p.localToGlobal(boxes.last.toRect().centerRight) - const Offset(2, 0);
  final g = await tester.startGesture(from, kind: PointerDeviceKind.mouse);
  await tester.sendEventToBinding(PointerHoverEvent(position: from, kind: PointerDeviceKind.mouse));
  await tester.pump();
  for (var i = 1; i <= 4; i++) {
    await g.moveTo(Offset.lerp(from, to, i / 4)! + const Offset(0, 1));
    await tester.pump(const Duration(milliseconds: 50));
  }
  await g.up();
  await tester.pump(const Duration(milliseconds: 300));
  await tester.pump();
}
