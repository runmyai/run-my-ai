// The rules of the lines under the message box (lib/state/chat_lines.dart): the click rule, the week rule, the asks
// after some use, the tips that go once their feature is used, the benchmarked model, the Store, the idle model, the
// shuffled round, the moments (slower replies, a model never benchmarked); and what is saved.
// Run: flutter test test/chat_lines_test.dart
import 'dart:io';
import 'dart:math';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:runmyai/data/reply_stats.dart';
import 'package:runmyai/data/storage.dart';
import 'package:runmyai/state/benchmark.dart';
import 'package:runmyai/state/chat_lines.dart';
import 'package:runmyai/state/providers.dart';

/// No benchmark runs.
class _NoBenchmarks extends BenchmarkNotifier {
  @override
  BenchmarkState build() => const BenchmarkState();
}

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

    final all = {for (var n = 1; n <= lineCount; n++) n};

    test('a fresh install: the how-to and privacy lines, no asks yet, no benchmark, Store, sponsor or unload line', () {
      expect(allowed(ChatLines(firstUse: now)), all.difference({4, 5, 13, 14, ...askLines}));
    });

    test('the asks come after 2 days or 20 replies, whichever comes first', () {
      expect(allowed(ChatLines(firstUse: ago(const Duration(days: 1, hours: 23)), replies: 19)).intersection(askLines), isEmpty);
      expect(allowed(ChatLines(firstUse: ago(const Duration(days: 2)))), containsAll(askLines));
      expect(allowed(ChatLines(firstUse: now, replies: 20)), containsAll(askLines));
    });

    test('a how-to line goes once its feature has been used', () {
      for (final MapEntry(key: n, value: feature) in tipFeatures.entries) {
        expect(allowed(ChatLines(firstUse: now)), contains(n));
        expect(allowed(ChatLines(firstUse: now, used: {feature})), isNot(contains(n)), reason: feature);
      }
    });

    test('each condition brings its line', () {
      final lines = ChatLines(firstUse: now);
      expect(allowed(lines, benchmarked: false), contains(4));
      expect(allowed(lines, store: true), contains(5));
      expect(allowed(lines, idle: true), contains(14));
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
      final lines = ChatLines(
        firstUse: ago(const Duration(days: 3)),
        clicks: {for (final n in [2, 3, 9, 10, 11, 12, 16]) n: clicked},
      );
      final shown = allowed(lines);
      expect([2, 11, 12, 16].where(shown.contains), isEmpty);
      expect([3, 9, 10].every(shown.contains), isTrue);
    });
  });

  group('the shuffled round', () {
    final all = {for (var n = 1; n <= lineCount; n++) n};

    test('the round in its order; a line that does not fit its turn is left out of this round', () {
      final first = nextInRound([7, 3, 9], all, 0, Random(1));
      expect(first.line, 7);
      expect(first.round, [3, 9]);
      final skipped = nextInRound([7, 3, 9], {9, 12}, 0, Random(1));
      expect(skipped.line, 9);
      expect(skipped.round, isEmpty);
    });

    test('every line once per round, in a random order; never the same line twice in a row, also across rounds', () {
      final random = Random(7);
      var round = <int>[], last = 0;
      final shown = <int>[];
      for (var i = 0; i < lineCount * 6; i++) {
        final next = nextInRound(round, all, last, random);
        expect(next.line, isNot(last));
        shown.add(next.line!);
        (round, last) = (next.round, next.line!);
      }
      for (var r = 0; r < 6; r++) {
        final one = shown.sublist(r * lineCount, (r + 1) * lineCount);
        expect(one.toSet(), all, reason: 'round $r: each line once');
      }
      expect(shown.sublist(0, lineCount), isNot(shown.sublist(lineCount, 2 * lineCount)), reason: 'not a fixed order');
    });

    test('only the line just shown fits: it stays; none fits: none', () {
      expect(nextInRound([], {5}, 5, Random(1)).line, 5);
      expect(nextInRound([3], {}, 5, Random(1)).line, isNull);
    });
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
      final container = ProviderContainer(
        overrides: [storageProvider.overrideWithValue(Storage(dir)), benchmarkProvider.overrideWith(_NoBenchmarks.new)],
      );
      addTearDown(container.dispose);
      return container;
    }

    test('the first day of use is kept from the first start; an older install starts counting now', () {
      final first = open().read(chatLinesProvider).firstUse;
      expect(DateTime.now().difference(first).inSeconds, lessThan(5));
      expect(Storage(dir).readChatLines()['firstUse'], first.toIso8601String());
      expect(open().read(chatLinesProvider).firstUse, first);
    });

    test('clicks (on a line with the click rule), the features used, the line shown and the round read back', () {
      open().read(chatLinesProvider.notifier)
        ..clicked(2)
        ..clicked(3)
        ..used('bookmark')
        ..used('pin')
        ..shown(9, round: [4, 1]);
      final again = open().read(chatLinesProvider);
      expect(again.clicks.keys, [2]);
      expect((again.clicks[2]!.length, again.at), (1, 9));
      expect(again.used, {'bookmark', 'pin'});
      expect(again.round, [4, 1]);
    });

    test('a file of the version before (a bookmark said apart) reads as the bookmark feature used', () {
      Storage(dir).writeChatLines({'firstUse': now.toIso8601String(), 'bookmarked': true, 'at': 3});
      final lines = open().read(chatLinesProvider);
      expect(lines.used, {'bookmark'});
      expect(lines.at, 3);
      expect(lines.round, isEmpty);
    });

    test('a reply\'s speed is kept by model and context length; a short reply is left out; slower replies are a moment', () {
      final container = open();
      final notifier = container.read(chatLinesProvider.notifier);
      ReplyStats reply(double speed, [int tokens = 200]) => ReplyStats(wordsPerSecond: speed, replyTokens: tokens);
      for (var i = 0; i < 6; i++) {
        notifier.replied('M', 32768, reply(40));
      }
      notifier.replied('M', 32768, reply(10, 31));
      notifier.replied('M', 65536, reply(10));
      expect(container.read(chatLinesProvider).speeds, {'M|32768': List.filled(6, 40.0), 'M|65536': [10.0]});
      final seq = container.read(chatLinesProvider).momentSeq;
      notifier
        ..replied('M', 32768, reply(29))
        ..replied('M', 32768, reply(29));
      expect(container.read(chatLinesProvider).momentSeq, seq);
      notifier.replied('M', 32768, reply(29));
      expect((container.read(chatLinesProvider).momentLine, container.read(chatLinesProvider).momentSeq), (1, seq + 1));
      for (var i = 0; i < 40; i++) {
        notifier.replied('N', 4096, reply(40));
      }
      expect(open().read(chatLinesProvider).speeds['N|4096'], hasLength(speedsKept));
    });

    test('replies are counted; the third with a model never benchmarked brings the benchmark line, once', () {
      final container = open();
      final notifier = container.read(chatLinesProvider.notifier);
      const stats = ReplyStats(wordsPerSecond: 40, replyTokens: 200);
      notifier
        ..replied('M', 4096, stats)
        ..replied('M', 4096, stats);
      expect(container.read(chatLinesProvider).momentSeq, 0);
      notifier.replied('M', 4096, stats);
      expect((container.read(chatLinesProvider).momentLine, container.read(chatLinesProvider).momentSeq), (4, 1));
      notifier.replied('M', 4096, stats);
      expect(container.read(chatLinesProvider).momentSeq, 1, reason: 'once per model');
      final again = open().read(chatLinesProvider);
      expect(again.replies, 4);
      expect(again.modelReplies, {'M': 4});
      expect(again.moments, {'benchmark:M'});
    });

    test('a moment that comes once comes once, also after a restart', () {
      open().read(chatLinesProvider.notifier).moment(15, once: 'search');
      final container = open();
      container.read(chatLinesProvider.notifier).moment(15, once: 'search');
      expect(container.read(chatLinesProvider).momentSeq, 0);
    });
  });
}
