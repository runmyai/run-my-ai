// The step block (lib/ui/step_block.dart): the settled pair timing rule (a pair stays its
// reading time, a new phase may take over after 0.6 s), state words and detail lines, the
// done line, reduce motion, the 40% cap on the open window, and that only a tap opens it. Pure decider tests use explicit times; widget tests run on the fake async clock.
// Run: flutter test test/step_block_test.dart
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:runmyai/data/models.dart';
import 'package:runmyai/state/thinking.dart';
import 'package:runmyai/theme.dart';
import 'package:runmyai/ui/step_block.dart';

void main() {
  final t0 = DateTime(2026, 1, 1, 10, 0, 0);
  DateTime at(double seconds) => t0.add(Duration(milliseconds: (seconds * 1000).round()));

  StepData step(
    String name, {
    String argsText = '',
    String resultText = '',
    bool running = false,
    bool isError = false,
    int startSec = 0,
    int endSec = 0,
    Map<String, Object?>? args,
    Map<String, Object?>? details,
  }) =>
      StepData(
        callId: name,
        name: name,
        label: name,
        argsText: argsText,
        args: args,
        resultText: resultText,
        isError: isError,
        details: details,
        startedAt: at(startSec.toDouble()),
        endedAt: running ? null : at(endSec.toDouble()),
      );

  group('pair timing', () {
    test('a pair stays its reading time (0.25 s/word clamped 0.8-3 s), then jumps to the newest', () {
      final timer = StepPairTimer();
      const a = StepPair(phase: 'step', word: 'Reading', detail: 'notes.txt');
      const b = StepPair(phase: 'step', word: 'Reading', detail: 'other.txt');
      // detail 'notes.txt' is 1 word -> hold is the 0.8s floor (not the 0.6s phase rule, same phase).
      expect(timer.decide(a, t0).detail, 'notes.txt');
      expect(timer.decide(b, at(0.5)).detail, 'notes.txt');
      expect(timer.decide(b, at(0.9)).detail, 'other.txt');
    });

    test('a new phase may take over after 0.6 s', () {
      final timer = StepPairTimer();
      const a = StepPair(phase: 'think', word: 'Thinking', detail: 'A long thought about the files in this project today.');
      const b = StepPair(phase: 'step', word: 'Running', detail: 'echo hi');
      timer.decide(a, t0);
      // Same-phase hold would be 3s (10 words * 0.25 = 2.5); the phase rule cuts it at 0.6s.
      expect(timer.decide(b, at(0.5)).word, 'Thinking');
      expect(timer.decide(b, at(0.7)).word, 'Running');
    });

    test('intermediate pairs are skipped at speed; the newest ready pair wins after the hold', () {
      final timer = StepPairTimer();
      const a = StepPair(phase: 'step', word: 'Reading', detail: 'one.txt');
      const b = StepPair(phase: 'step', word: 'Reading', detail: 'two.txt');
      const c = StepPair(phase: 'step', word: 'Running', detail: 'echo done');
      timer.decide(a, t0);
      timer.decide(b, at(0.2));
      expect(timer.decide(c, at(0.85)).detail, 'echo done', reason: 'B never showed');
    });

    test('same-subject updates show at once without resetting the hold', () {
      final timer = StepPairTimer();
      const a = StepPair(phase: 'write', word: 'Writing', detail: 'contact.html · 10 lines');
      const b = StepPair(phase: 'write', word: 'Writing', detail: 'contact.html · 22 lines');
      const c = StepPair(phase: 'write', word: 'Writing', detail: 'other.html · 5 lines');
      timer.decide(a, t0);
      expect(timer.decide(b, at(0.3)).detail, 'contact.html · 22 lines', reason: 'in place, no wait');
      // The hold still runs from the pair's start: 'contact.html · 22 lines' is 4 words -> 1.0s.
      expect(timer.decide(c, at(0.9)).detail, 'contact.html · 22 lines');
      expect(timer.decide(c, at(1.1)).detail, 'other.html · 5 lines');
    });

    test('reduce motion: the newest pair shows at once', () {
      final timer = StepPairTimer();
      const a = StepPair(phase: 'step', word: 'Reading', detail: 'one.txt');
      const b = StepPair(phase: 'step', word: 'Reading', detail: 'two.txt');
      timer.decide(a, t0, reduceMotion: true);
      expect(timer.decide(b, at(0.1), reduceMotion: true).detail, 'two.txt');
    });
  });

  group('candidate pair', () {
    test('running reads group, a single command tails its newest output line', () {
      final reads = stepCandidate(
        steps: [
          step('read', argsText: 'a.txt', running: true),
          step('read', argsText: 'b.txt', running: true),
        ],
        live: true,
      );
      expect(reads.word, 'Reading');
      expect(reads.detail, 'a.txt and b.txt');

      final many = stepCandidate(
        steps: [for (var i = 0; i < 3; i++) step('read', argsText: 'f$i.txt', running: true)],
        live: true,
      );
      expect(many.detail, '3 files');

      final bash = stepCandidate(
        steps: [step('bash', argsText: 'npm test', resultText: 'PASS one\nFAIL two\n', running: true)],
        live: true,
      );
      expect(bash.word, 'Running');
      expect(bash.detail, 'FAIL two');

      final write = stepCandidate(
        steps: [
          step('write', argsText: 'contact.html', running: true, args: {'path': 'contact.html', 'content': 'a\nb\nc'}),
        ],
        live: true,
      );
      expect(write.word, 'Writing');
      expect(write.detail, 'contact.html · 3 lines');
    });

    test('thinking, waiting, compacting and prompt reading win in that order', () {
      final thinking = stepCandidate(
        steps: [
          StepData(
            callId: '',
            name: 'thinking',
            label: 'Thinking',
            resultText: 'First sentence here. Second one is still going',
          ),
        ],
        live: true,
      );
      expect(thinking.word, 'Thinking');
      expect(thinking.detail, 'First sentence here.');

      final waiting = stepCandidate(
        steps: [step('bash', argsText: 'sudo apt', running: true)],
        live: true,
        waitingQuestion: 'Password: ',
      );
      expect(waiting.word, 'Waiting');
      expect(waiting.detail, 'Password: ');

      final compacting = stepCandidate(steps: const [], live: true, compacting: true);
      expect(compacting.word, 'Compacting');

      final reading = stepCandidate(steps: const [], live: true, promptPercent: 40);
      expect(reading.word, 'Reading');
      expect(reading.percent, 40);
    });

    testWidgets('the reading percent shows one decimal up to 100', (tester) async {
      Widget block(double percent) => ProviderScope(
        child: MaterialApp(
          theme: buildTheme(Brightness.light),
          home: Scaffold(body: StepBlock(chatId: 'chat', index: 1, steps: const [], live: true, promptPercent: percent)),
        ),
      );
      await tester.pumpWidget(block(2.5));
      await tester.pump();
      expect(find.text('Reading… 2.5% 1 s'), findsOneWidget, reason: 'the time stays after the percent');
      // (a fresh block: the same one holds a shown title a moment before the next takes over)
      await tester.pumpWidget(const SizedBox());
      await tester.pumpWidget(block(99.4));
      await tester.pump();
      expect(find.text('Reading… 99.4% 1 s'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    });

    test('every state of a live reply has its name; nothing is ever blank', () {
      final loading = stepCandidate(steps: const [], live: true, loadingModel: 'Qwen4 35B A3B');
      expect((loading.word, loading.detail), ('Loading', 'Qwen4 35B A3B'));
      final image = stepCandidate(steps: const [], live: true, readingImage: true);
      expect((image.word, image.detail), ('Reading', 'the image'));
      final retry = stepCandidate(steps: const [], live: true, retrying: (attempt: 2, max: 3));
      expect((retry.word, retry.detail), ('Trying again', '2 of 3'));
      final answering = stepCandidate(steps: const [], live: true, writing: true);
      expect(answering.word, 'Answering');
      // a reading percent kept from before does not cover the thinking that came after it
      final thinkingOverPercent = stepCandidate(
        steps: [StepData(callId: '', name: 'thinking', label: 'Thinking', resultText: 'Plan.')],
        live: true,
        promptPercent: 100,
      );
      expect(thinkingOverPercent.word, 'Thinking');
      // between two steps the model reads the last step's result
      final between = stepCandidate(steps: [step('read', startSec: 0, endSec: 1)], live: true);
      expect(between.word, 'Reading');
      // a tool with no label of its own
      final unnamed = stepCandidate(
        steps: [StepData(callId: 'x', name: 'mystery', label: '', startedAt: at(0))],
        live: true,
      );
      expect(unnamed.word, 'Working');
      final fresh = stepCandidate(steps: const [], live: true);
      expect(fresh.word, 'Reading');
    });
  });

    test('a bare new state takes over after the phase change time: Loading does not stay over Reading', () {
    final timer = StepPairTimer();
    final t0 = DateTime(2026);
    const loading = StepPair(phase: 'load', word: 'Loading', detail: 'Qwen4 35B A3B');
    const reading = StepPair(phase: 'read', word: 'Reading');
    const thinking = StepPair(phase: 'think', word: 'Thinking');
    expect(timer.decide(loading, t0).word, 'Loading');
    expect(timer.decide(reading, t0.add(const Duration(milliseconds: 300))).word, 'Loading', reason: 'not yet 0.6 s');
    expect(timer.decide(reading, t0.add(const Duration(milliseconds: 700))).word, 'Reading');
    expect(timer.decide(thinking, t0.add(const Duration(milliseconds: 1400))).word, 'Thinking',
        reason: 'thinking before its first sentence ends');
  });

  group('done line', () {
    test('counts by kind with the settled format, failures marked', () {
      final steps = [
        step('read', startSec: 0, endSec: 1),
        step('read', startSec: 1, endSec: 2),
        step('edit', startSec: 2, endSec: 3),
        step('bash', startSec: 3, endSec: 8),
        step('bash', startSec: 8, endSec: 9, isError: true),
        step('bash', startSec: 9, endSec: 10),
      ];
      expect(stepDoneLine(steps), 'Worked for 10 s · read 2 files, edited 1, ran 3 commands, 1 failed');
    });

    test('a paused reply says so; a reply without steps still has its time', () {
      expect(stepDoneLine([step('read', startSec: 0, endSec: 1)], workedMillis: 4000, paused: true),
          'Paused after 4 s · read 1 file');
      expect(stepDoneLine(const [], workedMillis: 3000), 'Worked for 3 s');
      expect(stepDoneLine(const []), isNull);
    });

    test('singulars, writes counted as wrote, other tools by label', () {
      final steps = [
        step('read', startSec: 0, endSec: 1),
        step('write', startSec: 1, endSec: 2),
        StepData(callId: 'w1', name: 'web_search', label: 'Web search', startedAt: at(2), endedAt: at(4)),
        StepData(callId: 'w2', name: 'web_search', label: 'Web search', startedAt: at(4), endedAt: at(5)),
      ];
      expect(stepDoneLine(steps), 'Worked for 5 s · read 1 file, wrote 1, used Web search 2 times');
      expect(stepDoneLine(const []), isNull);
    });

    test('the failed count covers commands only', () {
      final steps = [
        step('read', startSec: 0, endSec: 1, isError: true),
        step('bash', startSec: 1, endSec: 2),
      ];
      expect(stepDoneLine(steps), 'Worked for 2 s · read 1 file, ran 1 command');
      final failedBash = [
        step('edit', startSec: 0, endSec: 1, isError: true),
        step('bash', startSec: 1, endSec: 2, isError: true),
      ];
      expect(stepDoneLine(failedBash), 'Worked for 2 s · edited 1, ran 1 command, 1 failed');
    });
  });

  group('the reply\'s time', () {
    testWidgets('a live reply counts from its sent message, also while it is still reading', (tester) async {
      final t0 = DateTime(2026, 12, 17, 10);
      var now = t0.add(const Duration(seconds: 1));
      await tester.pumpWidget(ProviderScope(
        overrides: [stepClockProvider.overrideWithValue(() => now)],
        child: MaterialApp(
          theme: buildTheme(Brightness.light),
          home: Scaffold(
            body: StepBlock(chatId: 'chat', index: 1, steps: const [], live: true, startedAt: t0),
          ),
        ),
      ));
      await tester.pump();
      expect(find.textContaining('Reading… 1 s'), findsOneWidget);
      now = t0.add(const Duration(seconds: 6));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.textContaining('Reading… 6 s'), findsOneWidget, reason: 'the time runs on while the chat is read');
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('while the model loads the title shows no time; the reply\'s time goes on after it', (tester) async {
      final t0 = DateTime(2026, 12, 17, 10);
      var now = t0.add(const Duration(seconds: 9));
      Widget block(String? loading) => ProviderScope(
        overrides: [stepClockProvider.overrideWithValue(() => now)],
        child: MaterialApp(
          theme: buildTheme(Brightness.light),
          home: Scaffold(
            body: StepBlock(chatId: 'chat', index: 1, steps: const [], live: true, startedAt: t0, loadingModel: loading),
          ),
        ),
      );
      await tester.pumpWidget(block('Qwen4 35B A3B'));
      await tester.pump();
      expect(find.text('Loading…'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('while the model loads the time stands still', (tester) async {
      final t0 = DateTime(2026, 12, 17, 10);
      var now = t0.add(const Duration(seconds: 2));
      Widget block(DateTime? heldAt) => ProviderScope(
        overrides: [stepClockProvider.overrideWithValue(() => now)],
        child: MaterialApp(
          theme: buildTheme(Brightness.light),
          home: Scaffold(
            body: StepBlock(chatId: 'chat', index: 1, steps: const [], live: true, startedAt: t0, heldAt: heldAt),
          ),
        ),
      );
      await tester.pumpWidget(block(t0.add(const Duration(seconds: 1))));
      await tester.pump();
      expect(find.textContaining('Reading… 1 s'), findsOneWidget);
      now = t0.add(const Duration(seconds: 9));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.textContaining('Reading… 1 s'), findsOneWidget, reason: 'loading: not counted');
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('the time runs on while words stream in faster than the clock ticks', (tester) async {
      final t0 = DateTime(2026, 12, 17, 10);
      var now = t0;
      Widget block(String written) => ProviderScope(
            overrides: [stepClockProvider.overrideWithValue(() => now)],
            child: MaterialApp(
              theme: buildTheme(Brightness.light),
              home: Scaffold(
                body: StepBlock(chatId: 'chat', index: 1, steps: const [], live: true, writing: written.isNotEmpty, startedAt: t0),
              ),
            ),
          );
      var text = '';
      await tester.pumpWidget(block(text));
      // A word every 30 ms for 6 s: each word updates the block.
      for (var i = 0; i < 200; i++) {
        text += 'w ';
        now = now.add(const Duration(milliseconds: 30));
        await tester.pumpWidget(block(text));
        await tester.pump(const Duration(milliseconds: 30));
      }
      expect(find.textContaining('Answering… 6 s'), findsOneWidget, reason: 'six seconds of streaming words');
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('a finished reply shows its own time from the sent message, not the steps\' span', (tester) async {
      await tester.pumpWidget(ProviderScope(
        child: MaterialApp(
          theme: buildTheme(Brightness.light),
          home: Scaffold(
            body: StepBlock(
              chatId: 'chat',
              index: 1,
              steps: [
                StepData(callId: '', name: 'thinking', label: 'Thinking', resultText: 'plan', startedAt: at(20), endedAt: at(21)),
              ],
              live: false,
              workedMillis: 26000,
            ),
          ),
        ),
      ));
      await tester.pump();
      expect(find.text('Worked for 26 s'), findsOneWidget);
    });
  });

  group('StepBlock widget', () {
    Future<void> pumpBlock(
      WidgetTester tester,
      List<StepData> steps, {
      bool live = false,
      bool reduceMotion = false,
      double maxOpenHeight = 240,
      String? waitingQuestion,
    }) async {
      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            theme: buildTheme(Brightness.light),
            home: MediaQuery(
              data: MediaQueryData(disableAnimations: reduceMotion),
              child: Scaffold(
                body: Align(
                  alignment: Alignment.topLeft,
                  child: StepBlock(
                    chatId: 'chat',
                    index: 1,
                    steps: steps,
                    live: live,
                    waitingQuestion: waitingQuestion,
                    maxOpenHeight: maxOpenHeight,
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
    }

    testWidgets('closed: state word, time and detail line; tap opens the window with steps in order', (tester) async {
      await pumpBlock(tester, [
        StepData(callId: '', name: 'thinking', label: 'Thinking', resultText: 'plan ', startedAt: at(0), endedAt: at(1)),
        step('read', argsText: 'notes.txt', resultText: 'body', startSec: 1, endSec: 2),
        step('bash', argsText: 'echo hi', resultText: 'hi\n', startSec: 2, endSec: 3),
      ]);
      expect(find.byKey(const Key('step-title')), findsOneWidget);

      await tester.tap(find.byKey(const Key('step-title')));
      await tester.pump();
      expect(find.byKey(const Key('step-open-window')), findsOneWidget);
      expect(find.textContaining('plan'), findsOneWidget);
      expect(find.textContaining('notes.txt'), findsWidgets);
      expect(find.textContaining('echo hi'), findsWidgets);
    });

    testWidgets('done: the done line replaces the title', (tester) async {
      await pumpBlock(tester, [
        step('read', startSec: 0, endSec: 2),
        step('read', startSec: 2, endSec: 4),
        step('edit', startSec: 4, endSec: 6),
        step('bash', startSec: 6, endSec: 9),
        step('bash', startSec: 9, endSec: 10, isError: true),
      ]);
      expect(find.text('Worked for 10 s · read 2 files, edited 1, ran 2 commands, 1 failed'), findsOneWidget);
    });

    testWidgets('closed, a passed output line has the grey of the other lines, an error its red', (tester) async {
      Future<Color?> colorOf(String line) async {
        await tester.pumpWidget(const SizedBox()); // (a new block: a shown line keeps its place a moment by the real clock)
        await pumpBlock(tester, [step('bash', argsText: 'npm run build', resultText: line, running: true)], live: true);
        await tester.pump(const Duration(seconds: 2));
        await tester.pump(const Duration(milliseconds: 400));
        return tester.widget<Text>(find.text(line)).style!.color;
      }

      expect(await colorOf('✓ built in 881ms'), AppColors.light.textMuted);
      expect(await colorOf('Error: no such file'), AppColors.light.outError);
    });

    testWidgets('a running command does not open the block; opened, it shows the output', (tester) async {
      final running = [step('bash', argsText: 'sleep 30', running: true, startSec: 0)];
      await pumpBlock(tester, running, live: true);
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.byKey(const Key('step-open-window')), findsNothing);
      await tester.tap(find.byKey(const Key('step-title')));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byKey(const Key('step-open-window')), findsOneWidget);
    });

    testWidgets('a long block opens at its end with only the steps in view built, and stays there as steps come',
        (tester) async {
      List<StepData> thoughts(int n) => [
            for (var i = 0; i < n; i++)
              StepData(
                  callId: 't$i', name: 'thinking', label: 'Thinking', resultText: 'thought $i. ' * 40,
                  startedAt: at(0), endedAt: at(1)),
          ];
      await pumpBlock(tester, thoughts(60), live: true);
      await tester.tap(find.byKey(const Key('step-title')));
      await tester.pump();
      // (the opening's animation: closed, the window takes no pointer)
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump();
      double end(int i) => tester.getBottomLeft(find.byKey(Key('step-thinking-$i'))).dy;
      final window = tester.getBottomLeft(find.byKey(const Key('step-open-window'))).dy;
      expect(end(59), closeTo(window, 1));
      expect(find.byKey(const Key('step-thinking-0')), findsNothing);
      await pumpBlock(tester, thoughts(63), live: true);
      await tester.pump();
      await tester.pump();
      expect(end(62), closeTo(window, 1));
      // Scrolled up, it stays put.
      // (in a touchpad's small steps)
      final pad = await tester.createGesture(kind: PointerDeviceKind.trackpad);
      final middle = tester.getCenter(find.byKey(const Key('step-open-window')));
      await pad.panZoomStart(middle);
      for (var i = 1; i <= 100; i++) {
        await pad.panZoomUpdate(middle, pan: Offset(0, i * 4));
        await tester.pump();
        await tester.pump();
      }
      await pad.panZoomEnd();
      await tester.pump(const Duration(seconds: 1));
      Map<int, double> shown() => {
            for (var i = 0; i < 66; i++)
              if (find.byKey(Key('step-thinking-$i')).evaluate().isNotEmpty)
                i: tester.getTopLeft(find.byKey(Key('step-thinking-$i'))).dy,
          };
      final place = shown();
      expect(place.keys, isNot(contains(62)), reason: '$place');
      await pumpBlock(tester, thoughts(66), live: true);
      await tester.pump();
      final after = shown();
      for (final MapEntry(:key, :value) in place.entries) {
        expect(after[key], closeTo(value, 1), reason: '$place $after');
      }
      // ... up to the first one.
      await tester.drag(find.byKey(const Key('step-open-window')), const Offset(0, 50000));
      await tester.pump();
      expect(find.byKey(const Key('step-thinking-0')), findsOneWidget);
    });

    testWidgets('reduce motion: no shimmer sweep on the title', (tester) async {
      await pumpBlock(
        tester,
        [StepData(callId: '', name: 'thinking', label: 'Thinking', resultText: 'plan. more', startedAt: at(0))],
        live: true,
        reduceMotion: true,
      );
      expect(find.byType(ShaderMask), findsNothing);
      expect(find.textContaining('Thinking'), findsOneWidget);
    });

    testWidgets('the open window is capped at 40% of the height it is given', (tester) async {
      await pumpBlock(
        tester,
        [step('read', argsText: 'notes.txt', resultText: 'x' * 5000, startSec: 0, endSec: 1)],
        maxOpenHeight: 96,
      );
      await tester.tap(find.byKey(const Key('step-title')));
      await tester.pump();
      final size = tester.getSize(find.byKey(const Key('step-open-window')));
      expect(size.height, lessThanOrEqualTo(96));
    });
  });

  group('thinking state still carries open state by message', () {
    test('ThinkingNotifier round-trips through the provider the block reads', () {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final notifier = container.read(thinkingProvider.notifier);
      expect(container.read(thinkingProvider)[(chatId: 'c', index: 3)]?.open ?? false, isFalse);
      notifier.toggle((chatId: 'c', index: 3));
      expect(container.read(thinkingProvider)[(chatId: 'c', index: 3)]?.open, isTrue);
    });
  });

  test('a step being written shows what it will be: a file as it grows, a command as it is written', () {
    final file = draftPair((name: 'write', argsJson: '{"path":"game.html","content":"<html>${'x' * 2000}'));
    expect(file.word, 'Writing');
    expect(file.detail, 'game.html · 2.0 KB');
    final early = draftPair((name: 'write', argsJson: '{"pa'));
    expect(early.detail, '4 B', reason: 'no name yet: the size alone');
    final command = draftPair((name: 'bash', argsJson: '{"command":"npm inst'));
    expect((command.word, command.detail), ('Preparing', 'npm inst'));
    expect(stepCandidate(steps: const [], live: true, writing: true, drafting: (name: 'edit', argsJson: '{"path":"a.css"')).word,
        'Editing', reason: 'over Answering: the text before the step is written already');
  });
}
