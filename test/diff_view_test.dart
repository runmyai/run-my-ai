// File changes inside the step block (lib/ui/diff_view.dart):
// the unified-patch and Pi display-diff parsers, gutter numbers, the 1-1 word inverse,
// big changes folded behind "Show all", the write previews (new lines with the settled
// "+N more lines", an overwrite as "Rewrote <file>" with its snapshot diff), the other
// steps' changed-files list with the non-text lines, and the per-file Undo/Open buttons
// (Undo hidden while its step runs).
// Run: flutter test test/diff_view_test.dart
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:runmyai/data/models.dart';
import 'package:runmyai/theme.dart';
import 'package:runmyai/ui/diff_view.dart';

StepData editStep({bool running = false, Map<String, Object?>? details, Map<String, Object?>? args}) => StepData(
      callId: 'c1',
      name: 'edit',
      label: 'Edit',
      argsText: 'date.py',
      args: args ?? {'path': 'date.py'},
      details: details,
      endedAt: running ? null : DateTime(2026, 1, 1, 10, 0, 1),
    );

StepData writeStep(String content, {bool running = false}) => StepData(
      callId: 'c2',
      name: 'write',
      label: 'Write',
      argsText: 'contact.html',
      args: {'path': 'contact.html', 'content': content},
      endedAt: running ? null : DateTime(2026, 1, 1, 10, 0, 1),
    );

StepData bashStep({String resultText = 'done\n'}) => StepData(
      callId: 'c3',
      name: 'bash',
      label: 'Run',
      argsText: 'make photos',
      resultText: resultText,
      endedAt: DateTime(2026, 1, 1, 10, 0, 1),
    );

const patch = '@@ -10,3 +10,3 @@\n'
    ' context one\n'
    '-old return same\n'
    '+new return same\n'
    ' context two\n';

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
  group('parsers', () {
    test('a unified patch becomes lines with old/new gutter numbers per hunk', () {
      final lines = parseUnifiedPatch(patch);
      expect(lines.map((l) => l.kind), [DiffLineKind.context, DiffLineKind.del, DiffLineKind.add, DiffLineKind.context]);
      expect(lines.map((l) => l.text), ['context one', 'old return same', 'new return same', 'context two']);
      expect((lines[0].oldLine, lines[0].newLine), (10, 10));
      expect((lines[1].oldLine, lines[1].newLine), (11, null));
      expect((lines[2].oldLine, lines[2].newLine), (null, 11));
      expect((lines[3].oldLine, lines[3].newLine), (12, 12));
    });

    test('git headers and the no-newline marker are skipped; a second hunk continues the numbers', () {
      final lines = parseUnifiedPatch(
        'diff --git a/a.txt b/a.txt\n--- a/a.txt\n+++ b/a.txt\n'
        '@@ -1 +1 @@\n-a\n+b\n\\ No newline at end of file\n'
        '@@ -5,2 +5,2 @@\n c\n-d\n+e\n',
      );
      expect(lines.map((l) => l.kind), [
        DiffLineKind.del,
        DiffLineKind.add,
        DiffLineKind.skip,
        DiffLineKind.context,
        DiffLineKind.del,
        DiffLineKind.add,
      ]);
      expect((lines[3].oldLine, lines[3].newLine), (5, 5));
      expect((lines[5].oldLine, lines[5].newLine), (null, 6));
      expect(lines[3].hunk, 1);
    });

    test("Pi's display diff (gutter numbers inside the lines) parses to the same lines", () {
      final lines = parseDisplayDiff(' 9 def f():\n-10     return 1\n+10     return 2\n    ...\n 40     pass');
      expect(lines.map((l) => l.kind), [
        DiffLineKind.context,
        DiffLineKind.del,
        DiffLineKind.add,
        DiffLineKind.skip,
        DiffLineKind.context,
      ]);
      expect((lines[0].oldLine, lines[0].newLine), (9, 9));
      expect((lines[1].oldLine, lines[1].newLine), (10, null));
      expect((lines[2].oldLine, lines[2].newLine), (null, 10));
      expect(lines[1].text, '    return 1');
      expect((lines[4].oldLine, lines[4].newLine), (40, 40));
    });

    test('the 1-1 word inverse marks only the changed middle of the pair', () {
      final r = changedSpanRanges('aa bb cc', 'aa dd cc');
      expect(r.del, (3, 5));
      expect(r.add, (3, 5));
      final same = changedSpanRanges('same', 'same');
      expect(same.del, (4, 4));
    });
  });

  group('DiffView', () {
    testWidgets('big changes fold to the first hunk behind Show all', (tester) async {
      final firstHunk = ['@@ -1,15 +1,15 @@', '-a', '+b', ' c', ...List.filled(13, ' ctx')];
      final secondHunk = ['@@ -30,2 +30,2 @@', '-x', '+y', ' z'];
      final lines = parseUnifiedPatch([...firstHunk, ...secondHunk].join('\n'));
      await pump(tester, DiffView(lines: lines));
      expect(find.text('Show all'), findsOneWidget);
      expect(find.textContaining('+y'), findsNothing, reason: 'the second hunk is folded away');
      await tester.tap(find.text('Show all'));
      await tester.pump();
      expect(find.textContaining('+y'), findsOneWidget);
      expect(find.text('Show all'), findsNothing);
    });

    testWidgets('a small diff shows in full with no button', (tester) async {
      await pump(tester, DiffView(lines: parseUnifiedPatch(patch)));
      expect(find.text('Show all'), findsNothing);
      expect(find.textContaining('new return same'), findsOneWidget);
    });
  });

  group('StepChangesView', () {
    testWidgets('an edit shows its details patch and its file buttons; no snapshot fetch', (tester) async {
      var fetched = false;
      final undone = <String>[];
      final opened = <String>[];
      await pump(
        tester,
        StepChangesView(
          step: editStep(details: {'patch': patch}),
          fetchChanges: () async {
            fetched = true;
            return const [];
          },
          onUndo: (path) async {
            undone.add(path);
            return true;
          },
          onOpen: opened.add,
        ),
      );
      expect(find.textContaining('new return same'), findsOneWidget);
      expect(fetched, isFalse, reason: 'the edit details already carry the diff');
      await tester.tap(find.text('Undo this file'));
      await tester.pump();
      expect(undone, ['date.py']);
      await tester.tap(find.text('Open'));
      await tester.pump();
      expect(opened, ['date.py']);
    });

    testWidgets('a failed undo shows the settled line by the file row and stays usable', (tester) async {
      var calls = 0;
      await pump(
        tester,
        StepChangesView(
          step: editStep(details: {'patch': patch}),
          onUndo: (path) async {
            calls++;
            return false;
          },
        ),
      );
      await tester.tap(find.text('Undo this file'));
      await tester.pump();
      expect(find.textContaining("Couldn't undo date.py."), findsOneWidget);
      expect(find.text('Undo this file'), findsOneWidget, reason: 'the button stays usable');
      await tester.tap(find.text('Undo this file'));
      await tester.pump();
      expect(calls, 2);
    });

    testWidgets('a running edit previews its args old/new lines and hides Undo', (tester) async {
      await pump(
        tester,
        StepChangesView(
          step: editStep(
            running: true,
            args: {
              'path': 'date.py',
              'edits': [
                {'oldText': 'return 1', 'newText': 'return 2'},
              ],
            },
          ),
          onUndo: (_) async => true,
        ),
      );
      expect(find.textContaining('return 1'), findsOneWidget);
      expect(find.textContaining('return 2'), findsOneWidget);
      expect(find.text('Undo this file'), findsNothing);
    });

    testWidgets('a new write shows its first lines then the settled more-lines count', (tester) async {
      final content = [for (var i = 1; i <= 20; i++) 'line $i'].join('\n');
      await pump(
        tester,
        StepChangesView(
          step: writeStep(content),
          fetchChanges: () async => [(path: '/proj/contact.html', kind: 'added', diff: null)],
          onUndo: (_) async => true,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('line 1'), findsOneWidget);
      expect(find.textContaining('line 20'), findsNothing);
      expect(find.textContaining('+12 more lines'), findsOneWidget);
      expect(find.textContaining('Rewrote'), findsNothing);
    });

    testWidgets('an overwrite write says Rewrote and shows the snapshot red/green diff', (tester) async {
      await pump(
        tester,
        StepChangesView(
          step: writeStep('new body'),
          fetchChanges: () async => [
            (path: '/proj/contact.html', kind: 'modified', diff: patch),
          ],
          onUndo: (_) async => true,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('Rewrote contact.html'), findsOneWidget);
      expect(find.textContaining('new return same'), findsOneWidget);
    });

    testWidgets('a command lists its changed files, each with its diff or its non-text line', (tester) async {
      await pump(
        tester,
        StepChangesView(
          step: bashStep(),
          fetchChanges: () async => [
            (path: '/proj/photo.png', kind: 'modified', diff: null),
            (path: '/proj/new.bin', kind: 'added', diff: null),
            (path: '/proj/gone.bin', kind: 'deleted', diff: null),
            (path: '/proj/a.txt', kind: 'modified', diff: patch),
          ],
          onUndo: (_) async => true,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('Changed 4 files'), findsOneWidget);
      expect(find.textContaining('photo.png was replaced'), findsOneWidget);
      expect(find.textContaining('new.bin was added'), findsOneWidget);
      expect(find.textContaining('gone.bin was deleted'), findsOneWidget);
      expect(find.textContaining('new return same'), findsOneWidget);
    });

    testWidgets('one changed file stands on its own line, with no heading', (tester) async {
      await pump(
        tester,
        StepChangesView(
          step: bashStep(),
          fetchChanges: () async => [
            (path: '/proj/photo.png', kind: 'modified', diff: null),
          ],
          onUndo: (_) async => true,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('Changed'), findsNothing);
      expect(find.textContaining('photo.png was replaced'), findsOneWidget);
    });

    testWidgets('a step that changed no files falls back to its result text', (tester) async {
      await pump(
        tester,
        StepChangesView(
          step: bashStep(resultText: 'hello output\n'),
          fetchChanges: () async => const [],
          onUndo: (_) async => true,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('hello output'), findsOneWidget);
      expect(find.textContaining('Changed'), findsNothing);
    });

    testWidgets('Undo is hidden while the step still runs', (tester) async {
      await pump(
        tester,
        StepChangesView(
          step: const StepData(callId: 'c3', name: 'bash', label: 'Run', argsText: 'make photos', resultText: 'done\n'),
          onUndo: (_) async => true,
        ),
      );
      expect(find.text('Undo this file'), findsNothing);
      expect(find.textContaining('done'), findsOneWidget);
    });
  });

  test('diff colours: the preview values in light, lighter variants in dark', () {
    expect(AppColors.light.diffAdd, const Color(0xFF1F7A3A));
    expect(AppColors.light.diffDel, const Color(0xFFB3261E));
    expect(AppColors.silkLight.diffAdd, const Color(0xFF1F7A3A));
    expect(AppColors.dusk.diffDel, const Color(0xFFB3261E));
    for (final dark in [AppColors.dark, AppColors.dark2, AppColors.dark3]) {
      expect(dark.diffAdd, const Color(0xFF62C17A), reason: 'lighter variant of the same hue');
      expect(dark.diffDel, const Color(0xFFF2867C), reason: 'lighter variant of the same hue');
    }
  });
}
