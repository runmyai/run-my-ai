import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/reply_stats.dart';
import 'providers.dart';

/// How many lines there are under the message box, numbered from 1 (lib/ui/chat_lines.dart has their words).
const lineCount = 20;

/// How long one line stays before the next one comes.
const lineEvery = Duration(minutes: 10);

/// The lines whose link, clicked once, hides them for [hideAfterClick]; clicked a second time, for good.
const clickLines = {2, 11, 12, 13, 16};
const hideAfterClick = Duration(days: 3);

/// The line that asks for a sponsor waits for this much use, from the first day the app ran.
const sponsorAfter = Duration(days: 7);

/// The line that offers to unload the model waits until it has not been used for this long.
const unloadAfter = Duration(minutes: 15);

/// A reply speed counts only for a reply of at least this many tokens (a short one says little about the speed).
const speedMinTokens = 32;

/// The reply speeds kept for each model and context length, the newest last.
const speedsKept = 30;

/// Replies get slower when the last [slowCount] are each [slowShare] or less of the usual speed: the median of the ones
/// before them, once there are at least [usualMin] of those.
const slowCount = 3;
const slowShare = 0.75;
const usualMin = 5;

/// What the lines go by, saved to chat_lines.json.
class ChatLines {
  const ChatLines({
    required this.firstUse,
    this.clicks = const {},
    this.bookmarked = false,
    this.speeds = const {},
    this.at = 0,
    this.slow = 0,
  });

  /// The first day the app ran (for an install older than these lines: the first start with them).
  final DateTime firstUse;

  /// When each line's link was clicked, by line.
  final Map<int, List<DateTime>> clicks;

  /// A message was bookmarked once.
  final bool bookmarked;

  /// The last reply speeds (tokens/s) by "model|context length", the newest last.
  final Map<String, List<double>> speeds;

  /// The line shown last; 0: none yet.
  final int at;

  /// Counts the times replies were found slower than usual (not saved): each one brings the line about it at once.
  final int slow;

  ChatLines copyWith({Map<int, List<DateTime>>? clicks, bool? bookmarked, Map<String, List<double>>? speeds, int? at, int? slow}) =>
      ChatLines(
        firstUse: firstUse,
        clicks: clicks ?? this.clicks,
        bookmarked: bookmarked ?? this.bookmarked,
        speeds: speeds ?? this.speeds,
        at: at ?? this.at,
        slow: slow ?? this.slow,
      );
}

/// Whether a line with the click rule may show: never clicked, or clicked once at least [hideAfterClick] ago.
bool clickAllowed(List<DateTime> clicks, DateTime now) =>
    clicks.isEmpty || clicks.length == 1 && now.difference(clicks.first) >= hideAfterClick;

/// The lines that may show now. [benchmarked]: the model shown has a run in the Benchmark history (or there is no
/// model); [storeHasMore]: the Store has a model not downloaded; [idle]: a model is loaded and has not been used for
/// [unloadAfter].
Set<int> allowedLines(
  ChatLines lines, {
  required DateTime now,
  required bool benchmarked,
  required bool storeHasMore,
  required bool idle,
}) {
  bool clicked(int n) => !clickLines.contains(n) || clickAllowed(lines.clicks[n] ?? const [], now);
  return {
    for (var n = 1; n <= lineCount; n++)
      if (switch (n) {
        4 => !benchmarked,
        5 => storeHasMore,
        13 => now.difference(lines.firstUse) >= sponsorAfter && clicked(n),
        14 => idle,
        20 => !lines.bookmarked,
        _ => clicked(n),
      })
        n,
  };
}

/// The first allowed line after [after], going round from the last to the first; null when none is allowed.
int? nextLine(int after, Set<int> allowed) {
  for (var i = 1; i <= lineCount; i++) {
    final n = (after - 1 + i) % lineCount + 1;
    if (allowed.contains(n)) return n;
  }
  return null;
}

/// Whether the last [slowCount] of [speeds] (the newest last) are each [slowShare] or less of the median of the ones
/// before them. The median of a long window moves little in a slow streak, so the usual speed does not follow it down.
bool repliesSlow(List<double> speeds) {
  if (speeds.length < slowCount + usualMin) return false;
  final before = speeds.sublist(0, speeds.length - slowCount)..sort();
  final usual = before[before.length ~/ 2];
  return speeds.skip(speeds.length - slowCount).every((s) => s <= usual * slowShare);
}

class ChatLinesNotifier extends Notifier<ChatLines> {
  @override
  ChatLines build() {
    final saved = ref.read(storageProvider).readChatLines();
    final first = DateTime.tryParse('${saved['firstUse']}');
    final lines = ChatLines(
      firstUse: first ?? DateTime.now(),
      clicks: {
        if (saved['clicks'] case final Map clicks)
          for (final e in clicks.entries)
            if (int.tryParse('${e.key}') case final n? when e.value is List)
              n: [for (final t in e.value as List) ?DateTime.tryParse('$t')],
      },
      bookmarked: saved['bookmarked'] == true,
      speeds: {
        if (saved['speeds'] case final Map speeds)
          for (final e in speeds.entries)
            if (e.value is List) '${e.key}': [for (final v in e.value as List) if (v is num) v.toDouble()],
      },
      at: saved['at'] is int ? saved['at']! as int : 0,
    );
    if (first == null) _write(lines);
    return lines;
  }

  /// The link of line [n] was clicked.
  void clicked(int n) {
    if (!clickLines.contains(n)) return;
    _save(state.copyWith(clicks: {...state.clicks, n: [...?state.clicks[n], DateTime.now()]}));
  }

  void bookmarked() {
    if (!state.bookmarked) _save(state.copyWith(bookmarked: true));
  }

  /// Line [n] is shown.
  void shown(int n) {
    if (n != state.at) _save(state.copyWith(at: n));
  }

  /// A reply on [model] at [contextLength] finished with [stats]: its speed is kept, and when the replies have got
  /// slower than usual the line about it comes.
  void replied(String model, int contextLength, ReplyStats stats) {
    final speed = stats.wordsPerSecond;
    if (speed == null || (stats.replyTokens ?? 0) < speedMinTokens) return;
    final key = '$model|$contextLength';
    final kept = [...?state.speeds[key], speed];
    final speeds = kept.length > speedsKept ? kept.sublist(kept.length - speedsKept) : kept;
    _save(state.copyWith(speeds: {...state.speeds, key: speeds}, slow: repliesSlow(speeds) ? state.slow + 1 : null));
  }

  void _save(ChatLines lines) {
    state = lines;
    _write(lines);
  }

  void _write(ChatLines lines) => ref.read(storageProvider).writeChatLines({
    'firstUse': lines.firstUse.toIso8601String(),
    'clicks': {for (final e in lines.clicks.entries) '${e.key}': [for (final t in e.value) t.toIso8601String()]},
    'bookmarked': lines.bookmarked,
    'speeds': lines.speeds,
    'at': lines.at,
  });
}

final chatLinesProvider = NotifierProvider<ChatLinesNotifier, ChatLines>(ChatLinesNotifier.new);
