// The rules of the lines under the message box (lib/state/chat_lines.dart): the click rule, the week rule, the
// benchmarked model, the Store, the idle model, the bookmark, the rotation and the slower replies; and what is saved.
// Run: flutter test test/chat_lines_test.dart
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:runmyai/data/reply_stats.dart';
import 'package:runmyai/data/storage.dart';
import 'package:runmyai/state/chat_lines.dart';
import 'package:runmyai/state/providers.dart';

void main() {
  final now = DateTime(2026, 12, 1, 12);
  DateTime ago(Duration d) => now.subtract(d);

  group('the click rule', () {
    test('never clicked: shown; clicked once: back after 3 days; clicked twice: never again', () {
      expect(clickAllowed(const [], now), isTrue);
      expect(clickAllowed([ago(const Duration(days: 2, hours: 23))], now), isFalse);
      expect(clickAllowed([ago(const Duration(days: 3))], now), isTrue);
      expect(clickAllowed([ago(const Duration(days: 30)), ago(const Duration(days: 20))], now), isFalse);
    });
  });

  group('the allowed lines', () {
    Set<int> allowed(ChatLines lines, {bool benchmarked = true, bool store = false, bool idle = false}) =>
        allowedLines(lines, now: now, benchmarked: benchmarked, storeHasMore: store, idle: idle);

    test('a fresh install: every line but the benchmark, Store, sponsor and unload ones', () {
      expect(allowed(ChatLines(firstUse: now)), {for (var n = 1; n <= lineCount; n++) n}.difference({4, 5, 13, 14}));
    });

    test('each condition brings its line', () {
      final lines = ChatLines(firstUse: now);
      expect(allowed(lines, benchmarked: false), contains(4));
      expect(allowed(lines, store: true), contains(5));
      expect(allowed(lines, idle: true), contains(14));
      expect(allowed(lines.copyWith(bookmarked: true)), isNot(contains(20)));
    });

    test('the sponsor line after a week of use, then the click rule', () {
      expect(allowed(ChatLines(firstUse: ago(const Duration(days: 6, hours: 23)))), isNot(contains(13)));
      final week = ChatLines(firstUse: ago(const Duration(days: 7)));
      expect(allowed(week), contains(13));
      expect(allowed(week.copyWith(clicks: {13: [ago(const Duration(days: 1))]})), isNot(contains(13)));
      expect(allowed(week.copyWith(clicks: {13: [ago(const Duration(days: 4))]})), contains(13));
    });

    test('the click rule holds for the Discord, LinkedIn, Hugging Face and GitHub lines only', () {
      final clicked = [ago(const Duration(days: 1))];
      final lines = ChatLines(firstUse: now, clicks: {for (final n in [2, 3, 9, 10, 11, 12, 16]) n: clicked});
      final shown = allowed(lines);
      expect([2, 11, 12, 16].where(shown.contains), isEmpty);
      expect([3, 9, 10].every(shown.contains), isTrue);
    });
  });

  test('the rotation takes the next allowed line, going round; none allowed: none', () {
    expect(nextLine(0, {1, 2}), 1);
    expect(nextLine(3, {2, 7, 9}), 7);
    expect(nextLine(9, {2, 7, 9}), 2);
    expect(nextLine(20, {20}), 20);
    expect(nextLine(5, {}), isNull);
  });

  group('slower replies', () {
    test('the last 3 each 25 % or more below the usual speed', () {
      final usual = List.filled(10, 40.0);
      expect(repliesSlow([...usual, 30, 30, 30]), isTrue);
      expect(repliesSlow([...usual, 30, 30, 31]), isFalse, reason: 'one less than 25 % below');
      expect(repliesSlow([...usual, 20, 40, 20]), isFalse);
      expect(repliesSlow([40, 40, 40, 40, 30, 30, 30]), isFalse, reason: 'too few replies to know the usual');
    });

    test('a slow streak does not teach the usual speed down', () {
      expect(repliesSlow([...List.filled(20, 40.0), ...List.filled(7, 25.0)]), isTrue);
    });
  });

  group('what is saved', () {
    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('runmyai-lines-'));
    tearDown(() => dir.deleteSync(recursive: true));

    ProviderContainer open() {
      final container = ProviderContainer(overrides: [storageProvider.overrideWithValue(Storage(dir))]);
      addTearDown(container.dispose);
      return container;
    }

    test('the first day of use is kept from the first start; an older install starts counting now', () {
      final first = open().read(chatLinesProvider).firstUse;
      expect(DateTime.now().difference(first).inSeconds, lessThan(5));
      expect(Storage(dir).readChatLines()['firstUse'], first.toIso8601String());
      expect(open().read(chatLinesProvider).firstUse, first);
    });

    test('clicks (on a line with the click rule), the bookmark and the line shown read back after a restart', () {
      open().read(chatLinesProvider.notifier)
        ..clicked(2)
        ..clicked(3)
        ..bookmarked()
        ..shown(9);
      final again = open().read(chatLinesProvider);
      expect(again.clicks.keys, [2]);
      expect((again.clicks[2]!.length, again.bookmarked, again.at), (1, true, 9));
    });

    test('a reply\'s speed is kept by model and context length; a short reply is left out; slower replies count', () {
      final container = open();
      final notifier = container.read(chatLinesProvider.notifier);
      ReplyStats reply(double speed, [int tokens = 200]) => ReplyStats(wordsPerSecond: speed, replyTokens: tokens);
      for (var i = 0; i < 6; i++) {
        notifier.replied('M', 32768, reply(40));
      }
      notifier.replied('M', 32768, reply(10, 31));
      notifier.replied('M', 65536, reply(10));
      expect(container.read(chatLinesProvider).speeds, {'M|32768': List.filled(6, 40.0), 'M|65536': [10.0]});
      notifier
        ..replied('M', 32768, reply(29))
        ..replied('M', 32768, reply(29));
      expect(container.read(chatLinesProvider).slow, 0);
      notifier.replied('M', 32768, reply(29));
      expect(container.read(chatLinesProvider).slow, 1);
      for (var i = 0; i < 40; i++) {
        notifier.replied('N', 4096, reply(40));
      }
      expect(open().read(chatLinesProvider).speeds['N|4096'], hasLength(speedsKept));
    });
  });
}
