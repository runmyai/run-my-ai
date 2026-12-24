// The step block's thinking parts (lib/ui/step_block.dart) and what the thinking state remembers per message (lib/state/thinking.dart).
// Run: flutter test test/thinking_test.dart
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:runmyai/state/thinking.dart';
import 'package:runmyai/theme.dart';
import 'package:runmyai/data/models.dart';
import 'package:runmyai/ui/markdown/reveal_text.dart';
import 'package:runmyai/ui/step_block.dart';

typedef _Shown = ({bool show, bool thinking, String text, int? millis});

void main() {
  group('the length of a thought', () {
    test('is rounded to seconds, at least one', () {
      expect(thoughtLength(0), '1 s');
      expect(thoughtLength(1499), '1 s');
      expect(thoughtLength(1500), '2 s');
      expect(thoughtLength(11999), '12 s');
      expect(thoughtLength(59499), '59 s');
      expect(thoughtLength(59500), '1 min 0 s');
      expect(thoughtLength(125000), '2 min 5 s');
    });

    test('is the number the clock shows the moment before the thinking ends', () {
      // The delay to the next change lands exactly where the number changes, so a live title and a finished one
      // (both [thoughtLength]) never disagree.
      for (var ms = 0; ms < 200000; ms += 137) {
        final next = ms + millisToNextLength(ms);
        expect(millisToNextLength(ms), greaterThan(0));
        expect(thoughtLength(next - 1), thoughtLength(ms));
        expect(thoughtLength(next), isNot(thoughtLength(ms)));
      }
    });
  });

  group('ThinkingNotifier', () {
    late ProviderContainer container;
    late Duration now;
    setUp(() {
      now = Duration.zero;
      container = ProviderContainer(overrides: [thinkingClockProvider.overrideWithValue(() => now)]);
      addTearDown(container.dispose);
    });

    const a = (chatId: 'a', index: 1);
    const b = (chatId: 'b', index: 1);

    test('begin starts the clock and closes the block', () {
      final notifier = container.read(thinkingProvider.notifier);
      now = const Duration(seconds: 5);
      notifier.begin(a);
      now = const Duration(milliseconds: 7500);
      expect(notifier.elapsedMillis(a), 2500);
      expect(notifier.elapsedMillis(b), isNull);
      expect(container.read(thinkingProvider)[a]!.open, isFalse);
    });

    test('toggle opens and closes, and keeps the clock', () {
      final notifier = container.read(thinkingProvider.notifier);
      notifier.begin(a);
      notifier.toggle(a);
      expect(container.read(thinkingProvider)[a]!.open, isTrue);
      now = const Duration(seconds: 3);
      expect(notifier.elapsedMillis(a), 3000);
      notifier.toggle(a);
      expect(container.read(thinkingProvider)[a]!.open, isFalse);
      // A saved message has no clock, and can still be opened.
      notifier.toggle(b);
      expect(container.read(thinkingProvider)[b]!.open, isTrue);
      expect(notifier.elapsedMillis(b), isNull);
    });

    test('begin again (a reply written again) closes it and restarts the clock', () {
      final notifier = container.read(thinkingProvider.notifier);
      notifier.begin(a);
      notifier.toggle(a);
      now = const Duration(seconds: 4);
      notifier.begin(a);
      expect(container.read(thinkingProvider)[a]!.open, isFalse);
      expect(notifier.elapsedMillis(a), 0);
    });

    test('a later round of the same reply restarts the clock but keeps an opened block open', () {
      final notifier = container.read(thinkingProvider.notifier);
      notifier.begin(a);
      notifier.toggle(a);
      now = const Duration(seconds: 4);
      notifier.begin(a, keepOpen: true);
      expect(container.read(thinkingProvider)[a]!.open, isTrue);
      expect(notifier.elapsedMillis(a), 0);
    });

    test('forgetFrom drops the blocks of a chat from a place on', () {
      final notifier = container.read(thinkingProvider.notifier);
      notifier.begin((chatId: 'a', index: 1));
      notifier.begin((chatId: 'a', index: 3));
      notifier.begin(b);
      notifier.forgetFrom('a', 2);
      expect(container.read(thinkingProvider).keys, {(chatId: 'a', index: 1), b});
      notifier.forgetFrom('a');
      expect(container.read(thinkingProvider).keys, {b});
    });
  });

  group('StepBlock (thinking)', () {
    late ValueNotifier<_Shown> shown;
    late DateTime base;
    late DateTime fakeNow;

    Future<ProviderContainer> start(WidgetTester tester, {String text = 'First line', bool thinking = true, int? millis}) async {
      base = DateTime.utc(2026, 1, 1, 10);
      fakeNow = base;
      shown = ValueNotifier((show: true, thinking: thinking, text: text, millis: millis));
      addTearDown(shown.dispose);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [stepClockProvider.overrideWithValue(() => fakeNow)],
          child: MaterialApp(
            theme: buildTheme(Brightness.dark),
            home: Scaffold(
              body: Align(
                alignment: Alignment.topLeft,
                child: SizedBox(
                  width: 400,
                  child: ValueListenableBuilder<_Shown>(
                    valueListenable: shown,
                    builder: (context, s, _) {
                      if (!s.show) return const SizedBox();
                      return StepBlock(
                        chatId: 'chat',
                        index: 1,
                        steps: [
                          StepData(
                            callId: '',
                            name: 'thinking',
                            label: 'Thinking',
                            resultText: s.text,
                            startedAt: base,
                            endedAt: s.thinking ? null : base.add(Duration(milliseconds: s.millis ?? 0)),
                          ),
                        ],
                        live: s.thinking,
                        startedAt: base,
                      );
                    },
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      return ProviderScope.containerOf(tester.element(find.byType(Scaffold)));
    }

    void update({bool? show, bool? thinking, String? text, int? millis}) {
      final s = shown.value;
      shown.value = (
        show: show ?? s.show,
        thinking: thinking ?? s.thinking,
        text: text ?? s.text,
        millis: millis ?? s.millis,
      );
    }

    /// Lets the animations run (a ticker's first frame counts from zero, so one frame starts them).
    Future<void> settle(WidgetTester tester) async {
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump();
    }

    Future<void> end(WidgetTester tester) async {
      update(show: false);
      await tester.pump();
    }

    final title = find.byKey(const Key('step-title'));
    final preview = find.byKey(const Key('step-detail'));
    final window = find.byKey(const Key('step-open-window'));

    String titleText(WidgetTester tester) =>
        tester.widget<Text>(find.descendant(of: title, matching: find.byType(Text))).data!;

    testWidgets('counts while it thinks, and says how long it worked once done', (tester) async {
      await start(tester);
      expect(titleText(tester), 'Thinking… 1 s');
      fakeNow = fakeNow.add(const Duration(milliseconds: 11400));
      await tester.pump(const Duration(seconds: 2));
      expect(titleText(tester), 'Thinking… 11 s');

      update(thinking: false, millis: 11400);
      await tester.pump();
      expect(titleText(tester), 'Worked for 11 s');
      await end(tester);
    });

    testWidgets('new words of an open thinking block come in smoothly; what was there shows at once', (tester) async {
      await start(tester);
      await tester.tap(title);
      await settle(tester);
      double edge() => tester.widget<RevealText>(find.byType(RevealText).last).reveal.edge;
      expect(edge(), 'First line'.length, reason: 'opened after it was written: all of it at once');

      const more = 'First line and then a good many more words of thinking';
      update(text: more);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 16));
      expect(edge(), lessThan(more.length));
      await settle(tester);

      update(thinking: false, millis: 900);
      await settle(tester);
      await settle(tester);
      expect(find.byType(RevealText), findsNothing, reason: 'a finished block has no motion');

      // Closed and opened again, it is all there.
      await tester.tap(title);
      await settle(tester);
      await tester.tap(title);
      await settle(tester);
      expect(find.byType(RevealText), findsNothing);
      await end(tester);
    });

    testWidgets('the header is the same row before and after the thinking ends', (tester) async {
      await start(tester);
      fakeNow = fakeNow.add(const Duration(seconds: 12));
      await tester.pump(const Duration(seconds: 2));
      final topLeft = tester.getTopLeft(title);
      final height = tester.getSize(title).height;
      final arrow = tester.getTopLeft(find.byIcon(Icons.keyboard_arrow_down));

      update(thinking: false, millis: 12000);
      await tester.pump();
      expect(tester.getTopLeft(title), topLeft);
      expect(tester.getSize(title).height, height);
      expect(tester.getTopLeft(find.byIcon(Icons.keyboard_arrow_down)), arrow);
      await end(tester);
    });

    Text lineText(WidgetTester tester) => tester.widget<Text>(find.descendant(of: preview, matching: find.byType(Text)).last);

    testWidgets('shows no line before the first sentence ends, then that sentence after its reading time', (tester) async {
      await start(tester, text: 'Let me think about');
      expect(preview, findsNothing);
      expect(find.byType(SelectionArea), findsNothing);

      update(text: 'Let me think about this. Then');
      fakeNow = fakeNow.add(const Duration(seconds: 1));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(lineText(tester).data, 'Let me think about this.');
      await end(tester);
    });

    testWidgets('a newer sentence waits for the reading time, and nothing changes without one', (tester) async {
      await start(tester, text: 'One. ');
      expect(lineText(tester).data, 'One.');

      fakeNow = fakeNow.add(const Duration(milliseconds: 500));
      await tester.pump(const Duration(milliseconds: 500));
      update(text: 'One. Two? Thr');
      await tester.pump();
      expect(lineText(tester).data, 'One.');

      fakeNow = fakeNow.add(const Duration(milliseconds: 400));
      await tester.pump(const Duration(milliseconds: 400));
      await settle(tester);
      expect(lineText(tester).data, 'Two?');
      expect(find.descendant(of: preview, matching: find.text('One.')), findsNothing);

      // No newer finished sentence: the line stays as it is.
      update(text: 'One. Two? Three more words');
      fakeNow = fakeNow.add(const Duration(seconds: 3));
      await tester.pump(const Duration(seconds: 3));
      expect(find.descendant(of: preview, matching: find.byType(Text)), findsOneWidget);
      expect(lineText(tester).data, 'Two?');
      await end(tester);
    });

    testWidgets('a line break ends a sentence, and a long one is cut with an ellipsis', (tester) async {
      await start(tester, text: 'First line\n\nSecond');
      expect(lineText(tester).data, 'First line');

      fakeNow = fakeNow.add(const Duration(seconds: 2));
      await tester.pump(const Duration(seconds: 2));
      final long = 'word ' * 100;
      update(text: 'First line\n$long!\n');
      await settle(tester);
      await tester.pump(const Duration(seconds: 1));
      final line = lineText(tester);
      expect(line.data, '${long.trim()}!');
      expect(line.maxLines, 1);
      expect(line.overflow, TextOverflow.ellipsis);
      expect(tester.getSize(preview).width, lessThanOrEqualTo(400));
      await end(tester);
    });

    test('the latest finished sentence skips empty stretches and the unfinished end', () {
      expect(latestFinishedSentence(''), isNull);
      expect(latestFinishedSentence('no end yet'), isNull);
      expect(latestFinishedSentence('Done. ...\n\n  and more'), 'Done.');
      // markdown marks are left out; a list number alone is not a sentence
      expect(latestFinishedSentence('Plan:\n- Cover **what** to cache.\n2'), 'Cover what to cache.');
      expect(latestFinishedSentence('Give a `Map` example.\n2. Mention'), 'Give a Map example.');
      expect(latestFinishedSentence('## Caching\nmore'), 'Caching');
      expect(latestFinishedSentence('A! B?'), 'B?');
    });

    testWidgets('the preview goes when the thinking ends, and the block stays closed', (tester) async {
      await start(tester, text: 'One\nTwo');
      expect(preview, findsOneWidget);
      update(thinking: false, millis: 3000);
      await settle(tester);
      expect(preview, findsNothing);
      expect(titleText(tester), 'Worked for 3 s');
      expect(window, findsNothing);
      await end(tester);
    });

    testWidgets('a click opens it while it thinks and again after, and closes it', (tester) async {
      await start(tester, text: 'One\nTwo');
      await tester.tap(title);
      await settle(tester);
      expect(window, findsOneWidget);
      expect(preview, findsNothing);

      update(thinking: false, millis: 3000);
      await settle(tester);
      // It stays open as the user left it.
      expect(window, findsOneWidget);

      await tester.tap(title);
      await settle(tester);
      expect(window, findsNothing);
      await tester.tap(title);
      await settle(tester);
      expect(window, findsOneWidget);
      await end(tester);
    });

    testWidgets('opened, a long thought streams in the window and grows with it', (tester) async {
      final text = List.generate(20, (i) => i.isEven ? 'Line $i of the thought.' : '').join('\n');
      await start(tester, text: text);
      await tester.tap(title);
      await settle(tester);
      expect(find.textContaining('Line 0 of the thought.'), findsWidgets);

      final grown = '$text\nMore at the end.';
      update(text: grown);
      await settle(tester);
      await settle(tester);
      // The line being written is painted by the reveal, not a Text: its edge has reached the end.
      expect(tester.widget<RevealText>(find.byType(RevealText).last).reveal.edge, grown.length);
      final scroll = tester.state<ScrollableState>(find.descendant(of: window, matching: find.byType(Scrollable)).first);
      expect(scroll.position.extentAfter, 0, reason: 'the window stays at the last line as words appear');
      await end(tester);
    });

    testWidgets('the time and the open state belong to the message, not to the widget', (tester) async {
      await start(tester, text: 'One\nTwo');
      await tester.tap(title);
      await settle(tester);

      // Scrolled away for 7 s: the widget is gone. Back: the same count, still open.
      update(show: false);
      fakeNow = fakeNow.add(const Duration(seconds: 7));
      await tester.pump(const Duration(seconds: 7));
      expect(title, findsNothing);
      update(show: true);
      await settle(tester);
      expect(titleText(tester), 'Thinking… 7 s');
      expect(window, findsOneWidget);
      await end(tester);
    });

    testWidgets('the header shimmers while it thinks and is plain when it is done', (tester) async {
      await start(tester);
      final mask = find.descendant(of: title, matching: find.byType(ShaderMask));
      await tester.pump(const Duration(milliseconds: 750));
      expect(mask, findsOneWidget);
      update(thinking: false, millis: 3000);
      await settle(tester);
      expect(mask, findsNothing);
      expect(titleText(tester), 'Worked for 3 s');
      await end(tester);
    });

    testWidgets('open, the thought follows its end unless the user scrolled up', (tester) async {
      String lines(int n) => [for (var i = 1; i <= n; i++) 'Line $i of the thought, long enough to count.'].join('\n');
      await start(tester, text: lines(30));
      await tester.tap(title);
      await settle(tester);
      await tester.pump();
      ScrollPosition position() => tester
          .state<ScrollableState>(find.descendant(of: find.byType(SingleChildScrollView), matching: find.byType(Scrollable)).first)
          .position;
      expect(position().maxScrollExtent, greaterThan(0));
      expect(position().pixels, position().maxScrollExtent);

      // More comes in: it follows.
      update(text: lines(40));
      await tester.pump();
      await tester.pump();
      expect(position().pixels, position().maxScrollExtent);

      // The user scrolls up to read: it stays where they are.
      position().jumpTo(0);
      await tester.pump();
      update(text: lines(50));
      await tester.pump();
      await tester.pump();
      expect(position().pixels, 0);
      await end(tester);
    });
  });
}
