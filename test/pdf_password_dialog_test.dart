// The PDF password box: prompt wording, wrong-password retry wording, and
// Unlock/Cancel results. The entered password comes back to the caller only.
// Run: flutter test test/pdf_password_dialog_test.dart
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:runmyai/theme.dart';
import 'package:runmyai/ui/buttons.dart';
import 'package:runmyai/ui/pdf_password_dialog.dart';

void main() {
  Future<void> pumpOpener(WidgetTester tester, {required bool wrongPassword, required void Function(String?) onResult}) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.light),
        home: Scaffold(
          body: Builder(
            builder: (context) => Center(
              child: ElevatedButton(
                onPressed: () async {
                  onResult(await showPdfPasswordDialog(context, wrongPassword: wrongPassword, fileName: 'report.pdf'));
                },
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
  }

  testWidgets('shows the locked prompt and returns the entered password on Unlock', (tester) async {
    String? result = 'unset';
    await pumpOpener(tester, wrongPassword: false, onResult: (v) => result = v);
    expect(find.text('"report.pdf" is locked. Enter its password.'), findsOneWidget);
    expect(tester.widget(find.byKey(const Key('pdf-password-unlock'))), isA<MainButton>());
    await tester.enterText(find.byKey(const Key('pdf-password-field')), 's3cret');
    await tester.pump();
    expect(tester.widget<MainButton>(find.byKey(const Key('pdf-password-unlock'))).onTap, isNotNull);
    await tester.tap(find.byKey(const Key('pdf-password-unlock')));
    await tester.pumpAndSettle();
    expect(result, 's3cret');
  });

  testWidgets('a wrong attempt says so and asks again; Cancel returns null', (tester) async {
    String? result = 'unset';
    await pumpOpener(tester, wrongPassword: true, onResult: (v) => result = v);
    expect(find.text("That password didn't work."), findsOneWidget);
    expect(find.text('"report.pdf" is locked. Enter its password.'), findsOneWidget);
    await tester.tap(find.byKey(const Key('pdf-password-cancel')));
    await tester.pumpAndSettle();
    expect(result, isNull);
  });
}
