// Command output inside the step block (lib/ui/command_output.dart): the line classifier (error red, passed blue, warning brown,
// values violet, grey — never green), ANSI stripping, carriage-return progress redraws
// resolved to one line, newest-line/percent extraction for the closed detail line, long
// output folded behind "Show all" and built lazily, and the failed step line.
// Run: flutter test test/command_output_test.dart
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:runmyai/data/models.dart';
import 'package:runmyai/theme.dart';
import 'package:runmyai/ui/command_output.dart';
import 'package:runmyai/ui/step_block.dart';

Future<void> pump(WidgetTester tester, Widget child) async {
  await tester.pumpWidget(
    MaterialApp(
      theme: buildTheme(Brightness.light),
      home: Scaffold(body: child),
    ),
  );
  await tester.pump();
}

void main() {
  group('classifier', () {
    const cases = <String, OutputLineKind>{
      'error: something broke': OutputLineKind.error,
      'Error: bad thing': OutputLineKind.error,
      'ERROR in module': OutputLineKind.error,
      '2 failed tests': OutputLineKind.error,
      'FAIL src/a.test.ts': OutputLineKind.error,
      'thread panicked at src/main.rs': OutputLineKind.error,
      'Traceback (most recent call last):': OutputLineKind.error,
      'npm ERR! code ELIFECYCLE': OutputLineKind.error,
      '✗ login works': OutputLineKind.error,
      '✖ login works': OutputLineKind.error,
      'error: 3 passed, 0 failed above': OutputLineKind.error,
      '1 failed': OutputLineKind.error,
      '3 errors': OutputLineKind.error,
      'Tests: 1 failed, 4 passed': OutputLineKind.error,
      '--- FAIL: TestThing (0.00s)': OutputLineKind.error,
      'test result: ok. 4 passed; 0 failed': OutputLineKind.pass,
      '5 passed, 0 failed': OutputLineKind.pass,
      '0 errors': OutputLineKind.grey,
      '0 failed': OutputLineKind.grey,
      'Errors: 0': OutputLineKind.value,
      'failed: 0': OutputLineKind.value,
      'found 0 vulnerabilities': OutputLineKind.grey,
      'ok': OutputLineKind.pass,
      '3 passed in 0.4s': OutputLineKind.pass,
      'PASS src/a.test.ts (32 ms)': OutputLineKind.pass,
      '✓ all tests green': OutputLineKind.pass,
      'all checks ✔': OutputLineKind.pass,
      'warning: 3 passed here': OutputLineKind.pass,
      'warning: deprecated api used': OutputLineKind.warn,
      'DeprecationWarning: x is old': OutputLineKind.warn,
      'WARN slow query': OutputLineKind.warn,
      'port: 8080': OutputLineKind.value,
      'retries=3': OutputLineKind.value,
      '0x1F3A': OutputLineKind.value,
      '8080': OutputLineKind.value,
      '"quoted value"': OutputLineKind.value,
      'token bucket refilled': OutputLineKind.grey,
      'booked the meeting': OutputLineKind.grey,
      'hello world': OutputLineKind.grey,
      'time: now': OutputLineKind.grey,
      'running the tests': OutputLineKind.grey,
      '': OutputLineKind.grey,
    };
    for (final entry in cases.entries) {
      test('classifies "${entry.key}" as ${entry.value.name}', () {
        expect(classifyOutputLine(entry.key), entry.value);
      });
    }
  });

  test('output colours are the settled hexes, and never the diff green', () {
    void check(AppColors c, Color error, Color pass, Color warn, Color value, Color grey) {
      expect(c.outError, error);
      expect(c.outPass, pass);
      expect(c.outWarn, warn);
      expect(c.outValue, value);
      expect(c.outGrey, grey);
      for (final role in [c.outError, c.outPass, c.outWarn, c.outValue, c.outGrey]) {
        expect(role, isNot(c.diffAdd), reason: 'green is reserved for diff additions');
      }
    }

    check(AppColors.light, const Color(0xFFB3261E), const Color(0xFF2F62B5), const Color(0xFF8A5A2B),
        const Color(0xFF5B5FA8), const Color(0xFF6E7278));
    check(AppColors.silkLight, const Color(0xFFB3261E), const Color(0xFF2F62B5), const Color(0xFF8A5A2B),
        const Color(0xFF5B5FA8), const Color(0xFF6E7278));
    check(AppColors.dusk, const Color(0xFFB3261E), const Color(0xFF2F62B5), const Color(0xFF8A5A2B),
        const Color(0xFF5B5FA8), const Color(0xFF6E7278));
    check(AppColors.dark3, const Color(0xFFF2867C), const Color(0xFF8DB4F2), const Color(0xFFD2A070),
        const Color(0xFFA9ACE6), const Color(0xFF8A8D92));
    check(AppColors.dark, const Color(0xFFF2867C), const Color(0xFF8DB4F2), const Color(0xFFD2A070),
        const Color(0xFFA9ACE6), const Color(0xFF8A8D92));
    check(AppColors.dark2, const Color(0xFFF2867C), const Color(0xFF8DB4F2), const Color(0xFFD2A070),
        const Color(0xFFA9ACE6), const Color(0xFF8A8D92));
  });

  group('logical lines', () {
    test('ANSI escapes are stripped', () {
      expect(logicalOutputLines('\x1b[31mred\x1b[0m plain \x1b[2Kdone'), ['red plain done']);
      expect(logicalOutputLines('\x1b]8;;http://x\x07link\x1b]8;;\x07'), ['link']);
    });

    test('a carriage-return progress bar redraws as one line', () {
      expect(
        logicalOutputLines('Downloading vite 10%\rDownloading vite 45%\rDownloading vite 100%\ndone\n'),
        ['Downloading vite 100%', 'done'],
      );
    });

    test('a redraw overwrites from the line start and keeps what follows', () {
      expect(logicalOutputLines('abcdef\rxy\n'), ['xycdef']);
      expect(logicalOutputLines('a\r\nb'), ['a', 'b']);
    });
  });

  group('newest line and percent', () {
    test('the newest non-empty line wins', () {
      expect(newestOutputLine('first\nsecond\n\n'), 'second');
      expect(newestOutputLine(''), isNull);
      expect(newestOutputLine('\n\n'), isNull);
    });

    test('a trailing percent is the bar number', () {
      expect(trailingPercent('Downloading vite 45%'), 45);
      expect(trailingPercent('[####------] 45%'), 45);
      expect(trailingPercent('no percent here'), isNull);
      expect(trailingPercent('took 45% longer'), isNull);
      expect(progressDetail('Downloading vite 45%'), 'Downloading vite · 45%');
      expect(progressDetail('plain output'), 'plain output');
      expect(progressDetail('45%'), '45%');
    });

    test('the closed detail line carries the bar percent and its colour class', () {
      final steps = [
        StepData(
          callId: 'c1',
          name: 'bash',
          label: 'Run',
          argsText: 'npm install',
          resultText: 'added 3 packages\nDownloading vite 45%',
        ),
      ];
      final pair = stepCandidate(steps: steps, live: true);
      expect(pair.detail, 'Downloading vite · 45%');
    });
  });

  group('CommandOutput', () {
    testWidgets('lines are coloured by class', (tester) async {
      await pump(tester, const CommandOutput(text: 'error: broke\n3 passed\nport: 8080\nhello\n'));
      Color colorOf(String text) => tester.widget<Text>(find.text(text)).style!.color!;
      expect(colorOf('error: broke'), AppColors.light.outError);
      expect(colorOf('3 passed'), AppColors.light.outPass);
      expect(colorOf('port: 8080'), AppColors.light.outValue);
      expect(colorOf('hello'), AppColors.light.outGrey);
    });

    testWidgets('a redrawn progress bar renders as one line', (tester) async {
      await pump(
        tester,
        const CommandOutput(text: 'Downloading vite 10%\rDownloading vite 45%\rDownloading vite 100%\n'),
      );
      expect(find.textContaining('Downloading vite 100%'), findsOneWidget);
      expect(find.textContaining('10%'), findsNothing);
    });

    testWidgets('10k lines fold lazily behind Show all and stay lazy expanded', (tester) async {
      final text = [for (var i = 1; i <= 10000; i++) 'line $i'].join('\n');
      await pump(tester, CommandOutput(text: text));
      expect(find.text('Show all'), findsOneWidget);
      expect(find.textContaining('+9988 more lines'), findsOneWidget);
      expect(find.textContaining('line 10000'), findsNothing);
      final foldedBuilt = find.byType(Text).evaluate().length;
      expect(foldedBuilt, lessThan(30), reason: 'folded output builds only its preview');

      await tester.tap(find.text('Show all'));
      await tester.pump();
      expect(find.textContaining('line 10000'), findsNothing, reason: 'expanded output is a lazy list');
      final expandedBuilt = find.byType(Text).evaluate().length;
      expect(expandedBuilt, lessThan(200), reason: 'expanded output builds only the visible window');
      expect(find.textContaining('line 1'), findsWidgets);
    });
  });

  testWidgets('Show all loads the spilled full output once and swaps it in', (tester) async {
    var loads = 0;
    final stored = [for (var i = 1; i <= 20; i++) 'stored $i'].join('\n');
    final full = [for (var i = 1; i <= 30; i++) 'full $i'].join('\n');
    await pump(
      tester,
      CommandOutput(
        text: stored,
        onLoadFull: () async {
          loads++;
          return full;
        },
      ),
    );
    expect(find.textContaining('stored 20'), findsNothing, reason: 'folded preview only');
    await tester.tap(find.text('Show all'));
    await tester.pump();
    await tester.pump();
    expect(loads, 1);
    expect(find.textContaining('full 1'), findsWidgets);
    expect(find.textContaining('stored 1'), findsNothing, reason: 'the full text replaced the stored tail-keep');
  });

  testWidgets('a spill load finishing after the text changed is dropped', (tester) async {
    final gate = Completer<String?>();
    final stored = [for (var i = 1; i <= 20; i++) 'stored $i'].join('\n');
    final moved = [for (var i = 1; i <= 20; i++) 'moved $i'].join('\n');
    await pump(tester, CommandOutput(text: stored, onLoadFull: () => gate.future));
    await tester.tap(find.text('Show all'));
    await tester.pump();
    // The step's text moves on (a flip reusing this state) while the load is in flight.
    await pump(tester, CommandOutput(text: moved, onLoadFull: () => gate.future));
    gate.complete([for (var i = 1; i <= 30; i++) 'full $i'].join('\n'));
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('full 1'), findsNothing, reason: 'the stale load must not resurrect');
    expect(find.textContaining('moved 1'), findsWidgets);
    expect(find.text('Show all'), findsOneWidget, reason: 'loading cleared, folded again on the new text');
  });

  testWidgets('a failed command step line reads Ran <cmd> · failed', (tester) async {
    final steps = [
      StepData(
        callId: 'c1',
        name: 'bash',
        label: 'Run',
        argsText: 'make test',
        resultText: '1 failed\n',
        isError: true,
        endedAt: DateTime(2026, 1, 1, 10, 0, 1),
      ),
    ];
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          theme: buildTheme(Brightness.light),
          home: Scaffold(body: StepBlock(chatId: 'chat', index: 1, steps: steps)),
        ),
      ),
    );
    await tester.pump();
    await tester.tap(find.byKey(const Key('step-title')));
    await tester.pump();
    expect(find.textContaining('Ran make test · failed'), findsOneWidget);
  });
}
