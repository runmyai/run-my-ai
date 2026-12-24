import 'dart:math';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/reply_stats.dart';
import 'benchmark.dart';
import 'providers.dart';

/// How many lines there are under the message box, numbered from 1 (lib/ui/chat_lines.dart has their words).
const lineCount = 24;

/// How long one line stays before the next one comes.
const lineEvery = Duration(minutes: 10);

/// The lines whose link, clicked once, hides them for [hideAfterClick]; clicked a second time, for good.
const clickLines = {2, 11, 12, 13, 16};
const hideAfterClick = Duration(days: 3);

/// The line that asks for a sponsor waits for this much use, from the first day the app ran.
const sponsorAfter = Duration(days: 7);

/// The line that offers to unload the model waits until it has not been used for this long.
const unloadAfter = Duration(minutes: 15);

/// The lines that ask something of the user (join, follow, star, tell us): only once the app has been used a while,
/// [asksAfter] from the first day or [asksAfterReplies] replies, whichever comes first.
const askLines = {2, 3, 9, 10, 11, 12, 16};
const asksAfter = Duration(days: 2);
const asksAfterReplies = 20;

/// The lines that tell how to do something, and the feature each tells about: a line goes for good once the user has
/// used its feature.
const tipFeatures = {6: 'branch', 15: 'search', 17: 'shortcuts', 18: 'pin', 19: 'archive', 20: 'bookmark', 21: 'slash', 22: 'at', 23: 'pause', 24: 'quote'};

/// The benchmark line comes on its own, once per model, after this many replies with a model never benchmarked.
const benchmarkAfterReplies = 3;

/// The search line comes on its own, once, when there are this many chats.
const searchAfterChats = 10;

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
    this.used = const {},
    this.replies = 0,
    this.modelReplies = const {},
    this.moments = const {},
    this.speeds = const {},
    this.at = 0,
    this.round = const [],
    this.momentLine = 0,
    this.momentSeq = 0,
  });

  /// The first day the app ran (for an install older than these lines: the first start with them).
  final DateTime firstUse;

  /// When each line's link was clicked, by line.
  final Map<int, List<DateTime>> clicks;

  /// The features the user has used (the values of [tipFeatures]).
  final Set<String> used;

  /// The replies finished, in all and by model.
  final int replies;
  final Map<String, int> modelReplies;

  /// The moments that come once and have come (a model's benchmark line, the search line).
  final Set<String> moments;

  /// The last reply speeds (tokens/s) by "model|context length", the newest last.
  final Map<String, List<double>> speeds;

  /// The line shown last; 0: none yet.
  final int at;

  /// The rest of the round: the lines still to come, in their shuffled order.
  final List<int> round;

  /// The line whose moment came last, and how many moments have come (not saved): each one brings its line at once.
  final int momentLine;
  final int momentSeq;

  ChatLines copyWith({
    Map<int, List<DateTime>>? clicks,
    Set<String>? used,
    int? replies,
    Map<String, int>? modelReplies,
    Set<String>? moments,
    Map<String, List<double>>? speeds,
    int? at,
    List<int>? round,
    int? momentLine,
    int? momentSeq,
  }) => ChatLines(
    firstUse: firstUse,
    clicks: clicks ?? this.clicks,
    used: used ?? this.used,
    replies: replies ?? this.replies,
    modelReplies: modelReplies ?? this.modelReplies,
    moments: moments ?? this.moments,
    speeds: speeds ?? this.speeds,
    at: at ?? this.at,
    round: round ?? this.round,
    momentLine: momentLine ?? this.momentLine,
    momentSeq: momentSeq ?? this.momentSeq,
  );
}

/// Whether a line with the click rule may show: never clicked, or clicked once at least [hideAfterClick] ago.
bool clickAllowed(List<DateTime> clicks, DateTime now) =>
    clicks.isEmpty || clicks.length == 1 && now.difference(clicks.first) >= hideAfterClick;

/// Whether the app has been used long enough for the lines that ask something ([askLines]).
bool asking(ChatLines lines, DateTime now) =>
    now.difference(lines.firstUse) >= asksAfter || lines.replies >= asksAfterReplies;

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
  final asks = asking(lines, now);
  return {
    for (var n = 1; n <= lineCount; n++)
      if ((asks || !askLines.contains(n)) &&
          !lines.used.contains(tipFeatures[n]) &&
          switch (n) {
            4 => !benchmarked,
            5 => storeHasMore,
            13 => now.difference(lines.firstUse) >= sponsorAfter && clicked(n),
            14 => idle,
            _ => clicked(n),
          })
        n,
  };
}

/// The next line of the round: the first of [round] that may show now and is not [last] (the lines before it did not
/// fit their turn and are left out of this round). When the round has none, a new one starts: every line in a random
/// order, not beginning with [last]. Null when no line may show; [last] again only when it is the only one.
({int? line, List<int> round}) nextInRound(List<int> round, Set<int> allowed, int last, Random random) {
  var rest = [...round];
  for (var fresh = false; ; fresh = true) {
    while (rest.isNotEmpty) {
      final n = rest.removeAt(0);
      if (n != last && allowed.contains(n)) return (line: n, round: rest);
    }
    if (fresh) break;
    rest = [for (var n = 1; n <= lineCount; n++) n]..shuffle(random);
    if (rest.first == last) rest.add(rest.removeAt(0));
  }
  return (line: allowed.contains(last) ? last : null, round: rest);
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
      used: {
        if (saved['used'] case final List used) ...used.whereType<String>(),
        // (A version before the features were kept said only whether a message was bookmarked.)
        if (saved['bookmarked'] == true) 'bookmark',
      },
      replies: saved['replies'] is int ? saved['replies']! as int : 0,
      modelReplies: {
        if (saved['modelReplies'] case final Map counts)
          for (final e in counts.entries)
            if (e.value is int) '${e.key}': e.value as int,
      },
      moments: {if (saved['moments'] case final List moments) ...moments.whereType<String>()},
      speeds: {
        if (saved['speeds'] case final Map speeds)
          for (final e in speeds.entries)
            if (e.value is List) '${e.key}': [for (final v in e.value as List) if (v is num) v.toDouble()],
      },
      at: saved['at'] is int ? saved['at']! as int : 0,
      round: [
        if (saved['round'] case final List round)
          for (final n in round)
            if (n is int && n >= 1 && n <= lineCount) n,
      ],
    );
    if (first == null) _write(lines);
    return lines;
  }

  /// The link of line [n] was clicked.
  void clicked(int n) {
    if (!clickLines.contains(n)) return;
    _save(state.copyWith(clicks: {...state.clicks, n: [...?state.clicks[n], DateTime.now()]}));
  }

  /// The user used [feature] (a value of [tipFeatures]): its line does not come again.
  void used(String feature) {
    if (!state.used.contains(feature)) _save(state.copyWith(used: {...state.used, feature}));
  }

  /// Line [n] is shown, and [round] is what is left of the round.
  void shown(int n, {List<int>? round}) {
    if (n != state.at || (round != null && round != state.round)) _save(state.copyWith(at: n, round: round));
  }

  /// The moment of line [n] came: it is shown at once. [once]: a moment that comes only once (by this name).
  void moment(int n, {String? once}) {
    if (once != null && state.moments.contains(once)) return;
    final moments = once == null ? state.moments : {...state.moments, once};
    _save(state.copyWith(moments: moments, momentLine: n, momentSeq: state.momentSeq + 1));
  }

  /// A reply on [model] at [contextLength] finished with [stats]: it is counted, its speed is kept, and the lines whose
  /// moment it is come (slower replies than usual; a few replies with a model never benchmarked).
  void replied(String model, int contextLength, ReplyStats stats) {
    final count = (state.modelReplies[model] ?? 0) + 1;
    var lines = state.copyWith(replies: state.replies + 1, modelReplies: {...state.modelReplies, model: count});
    final speed = stats.wordsPerSecond;
    var slow = false;
    if (speed != null && (stats.replyTokens ?? 0) >= speedMinTokens) {
      final key = '$model|$contextLength';
      final kept = [...?lines.speeds[key], speed];
      final speeds = kept.length > speedsKept ? kept.sublist(kept.length - speedsKept) : kept;
      lines = lines.copyWith(speeds: {...lines.speeds, key: speeds});
      slow = repliesSlow(speeds);
    }
    _save(lines);
    if (slow) moment(1);
    if (count == benchmarkAfterReplies && !ref.read(benchmarkProvider).history.any((r) => r.modelName == model)) {
      moment(4, once: 'benchmark:$model');
    }
  }

  void _save(ChatLines lines) {
    state = lines;
    _write(lines);
  }

  void _write(ChatLines lines) => ref.read(storageProvider).writeChatLines({
    'firstUse': lines.firstUse.toIso8601String(),
    'clicks': {for (final e in lines.clicks.entries) '${e.key}': [for (final t in e.value) t.toIso8601String()]},
    'used': [...lines.used],
    'replies': lines.replies,
    'modelReplies': lines.modelReplies,
    'moments': [...lines.moments],
    'speeds': lines.speeds,
    'at': lines.at,
    'round': lines.round,
  });
}

final chatLinesProvider = NotifierProvider<ChatLinesNotifier, ChatLines>(ChatLinesNotifier.new);
