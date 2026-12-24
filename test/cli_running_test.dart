@TestOn('linux || windows')
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:runmyai/cli/lock.dart';
import 'package:runmyai/data/storage.dart';
import 'package:runmyai/ui/cli_running.dart';

void main() {
  testWidgets('opens the app by itself once the command line has let the data folder go', (tester) async {
    final dir = Directory.systemTemp.createTempSync('clirun');
    addTearDown(() => dir.deleteSync(recursive: true));
    DataLock? got;
    await tester.pumpWidget(CliRunning(storage: Storage(dir), onFree: (lock) => got = lock));
    expect(got, isNull);
    await tester.pump(const Duration(seconds: 1));
    expect(got, isNotNull);
    got!.release();
  });
}
