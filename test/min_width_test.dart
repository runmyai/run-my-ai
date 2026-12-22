// The window's smallest width comes from rows that must show whole (lib/window/min_width.dart).
// Run: flutter test test/min_width_test.dart
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:runmyai/window/min_width.dart';

void main() {
  testWidgets('a row given less room than its parts need asks for the window to be that much wider', (tester) async {
    tester.view.physicalSize = const Size(1000, 600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    Widget row(double room) => Directionality(
      textDirection: TextDirection.ltr,
      child: Align(
        alignment: Alignment.topLeft,
        child: SizedBox(
          width: room,
          child: const NeedsFullWidth(
            id: 'test-row',
            child: Wrap(children: [SizedBox(width: 300, height: 10), SizedBox(width: 400, height: 10)]),
          ),
        ),
      ),
    );
    await tester.pumpWidget(row(500));
    expect(WindowMinWidth.needed, 1200, reason: 'the 700 of parts in 500 of room: 200 more than the 1000 window');
    await tester.pumpWidget(row(900));
    expect(WindowMinWidth.needed, 800, reason: 'room to spare: the window could be 200 narrower');
  });
}
