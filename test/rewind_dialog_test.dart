// The question before a rewind. Run: flutter test test/rewind_dialog_test.dart
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:runmyai/theme.dart';
import 'package:runmyai/ui/pages/chat_page.dart';

void main() {
  late bool? answer;
  Future<void> ask(WidgetTester tester, {required bool filesChanged}) async {
    answer = null;
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.light),
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () async => answer = await showRewindDialog(context, filesChanged: filesChanged),
            child: const Text('go'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('go'));
    await tester.pumpAndSettle();
    expect(find.textContaining('has to read the chat again up to this point'), findsOneWidget);
    expect(find.byKey(const Key('rewind-undo-files')), filesChanged ? findsOneWidget : findsNothing);
  }

  testWidgets('asks before every rewind; the files only when some changed', (tester) async {
    await ask(tester, filesChanged: false);
    await tester.tap(find.byKey(const Key('rewind-confirm')));
    await tester.pumpAndSettle();
    expect(answer, isFalse);
    await ask(tester, filesChanged: true);
    await tester.tap(find.byKey(const Key('rewind-confirm')));
    await tester.pumpAndSettle();
    expect(answer, isTrue);
    await ask(tester, filesChanged: false);
    await tester.tap(find.byKey(const Key('rewind-cancel')));
    await tester.pumpAndSettle();
    expect(answer, isNull);
  });
}
