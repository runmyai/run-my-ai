import 'dart:convert';
import 'dart:async';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/models.dart';
import '../state/motion.dart';
import '../state/thinking.dart';
import '../theme.dart';
import 'clicky.dart';
import 'command_output.dart';
import 'live_reply.dart';
import 'markdown/md_view.dart';

/// The clock the step block reads its times from; a test replaces it with a mutable fake
/// (DateTime.now is not faked by flutter_test, timers are).
final stepClockProvider = Provider<DateTime Function()>((ref) => DateTime.now);

/// One (state word, detail line) pair the closed block can show, with the phase it came from
/// (a phase change may take over sooner than the reading-time hold — see [StepPairTimer]).
class StepPair {
  const StepPair({required this.phase, required this.word, this.detail, this.percent, this.outputKind});

  /// `read` (prompt ingress), `think`, `step` (any tool), `write` (message text), `wait`, `compact`.
  final String phase;
  final String word;
  final String? detail;

  /// The colour class of a command-output detail line, when the detail is one.
  final OutputLineKind? outputKind;

  /// Prompt-reading percent, shown with the word and one decimal (`Reading… 40.5%`); null otherwise.
  final double? percent;

  String get key => '$phase|$word|$detail|$percent';

  /// The detail's subject (text before ` · `), for same-subject in-place updates.
  String? get subject {
    final d = detail;
    if (d == null) return null;
    final at = d.indexOf(' · ');
    return at < 0 ? null : d.substring(0, at);
  }
}

/// How long a pair stays before the next may replace it: a quarter second per word of the
/// detail line, at least 0.8 s and at most 3 s (settled timing rule).
Duration readingHold(String? detail) {
  final words = detail == null ? 0 : detail.split(RegExp(r'\s+')).where((w) => w.isNotEmpty).length;
  final secs = (words * 0.25).clamp(0.8, 3.0);
  return Duration(milliseconds: (secs * 1000).round());
}

/// Decides which pair the closed block shows: the current pair stays at least its reading
/// time, then moves to the newest ready pair; a new phase may take over after 0.6 s; a
/// same-subject detail update (a write's line count ticking) shows at once without
/// restarting the hold. With reduce motion the newest pair always shows at once.
class StepPairTimer {
  StepPair? _current;
  DateTime? _since;

  StepPair decide(StepPair candidate, DateTime now, {bool reduceMotion = false}) {
    final cur = _current;
    if (cur == null || reduceMotion) {
      _current = candidate;
      _since = now;
      return candidate;
    }
    if (candidate.key == cur.key) return cur;
    // A question that needs the user is shown at once, never held behind the word before it.
    if (candidate.phase == 'wait') {
      _current = candidate;
      _since = now;
      return candidate;
    }
    if (candidate.word == cur.word && candidate.subject != null && candidate.subject == cur.subject) {
      _current = candidate;
      return candidate;
    }
    final age = now.difference(_since!);
    final phaseChange = candidate.phase != cur.phase;
    // A new state is ready at once, with or without a detail line (Loading -> Reading, Reading -> Thinking before
    // the first sentence ends); only a tool step waits for its file or command to show.
    final ready = candidate.detail != null || candidate.percent != null || candidate.phase != 'step';
    if (ready && (age >= readingHold(cur.detail) || (phaseChange && age >= const Duration(milliseconds: 600)))) {
      _current = candidate;
      _since = now;
    }
    return _current!;
  }

  void reset() {
    _current = null;
    _since = null;
  }
}

/// The newest non-empty line of [text], trimmed; null when there is none.
String? newestLineOf(String text) {
  final lines = text.split('\n').map((l) => l.trim()).where((l) => l.isNotEmpty).toList();
  return lines.isEmpty ? null : lines.last;
}

/// The state word for a running tool [name] (its label otherwise).
String? _runningWord(String name) => switch (name) {
      'read' => 'Reading',
      'thinking' => 'Thinking',
      'write' => 'Writing',
      'edit' => 'Editing',
      'bash' => 'Running',
      _ => null,
    };

/// A running step's word: ours for the known tools, the tool's own label for any other, and
/// "Working" for one with neither.
String _stepWord(StepData s) => _runningWord(s.name) ?? (s.label.isEmpty ? 'Working' : s.label);

String? _writeDetail(StepData s) {
  final path = s.argsText.isEmpty ? null : s.argsText;
  final content = s.args?['content'];
  final n = content is String ? content.split('\n').length : 0;
  if (path == null) return null;
  return n > 0 ? '$path · $n line${n > 1 ? 's' : ''}' : path;
}

/// A step the model is writing now, before it runs (a whole file's content can take minutes): a file as it grows
/// ("Writing · game.html · 14 KB"), a command as it is written ("Preparing · npm install").
StepPair draftPair(({String name, String argsJson}) d) {
  String? field(String key) {
    final raw = RegExp('"$key"\\s*:\\s*"((?:[^"\\\\]|\\\\.)*)').firstMatch(d.argsJson)?.group(1);
    if (raw == null || raw.isEmpty) return null;
    try {
      return (jsonDecode('"$raw"') as String).replaceAll(RegExp(r'\s+'), ' ').trim();
    } on FormatException {
      return raw;
    }
  }

  final n = d.argsJson.length;
  final size = n < 1024 ? '$n B' : (n < 10 * 1024 ? '${(n / 1024).toStringAsFixed(1)} KB' : '${(n / 1024).round()} KB');
  return switch (d.name) {
    'write' || 'edit' => StepPair(
        phase: 'step',
        word: d.name == 'write' ? 'Writing' : 'Editing',
        detail: [?field('path'), size].join(' · '),
      ),
    'bash' => StepPair(phase: 'step', word: 'Preparing', detail: field('command') ?? 'a command'),
    _ => StepPair(phase: 'step', word: 'Preparing', detail: d.name),
  };
}

/// The (word, detail) the closed block wants to show for [steps] right now (design §2):
/// waiting and compacting first, then the running steps (reads grouped, a single command
/// tailing its newest output line), then thinking, then plain writing, then a bare fallback.
StepPair stepCandidate({
  required List<StepData> steps,
  required bool live,
  String? waitingQuestion,
  double? promptPercent,
  bool compacting = false,
  bool writing = false,
  String? loadingModel,
  bool readingImage = false,
  ({int attempt, int max})? retrying,
  ({String name, String argsJson})? drafting,
}) {
  if (waitingQuestion != null) return StepPair(phase: 'wait', word: 'Waiting', detail: waitingQuestion);
  if (compacting) return const StepPair(phase: 'compact', word: 'Compacting');
  if (loadingModel != null && live) return StepPair(phase: 'load', word: 'Loading', detail: loadingModel);
  if (retrying != null && live) {
    return StepPair(phase: 'retry', word: 'Trying again', detail: '${retrying.attempt} of ${retrying.max}');
  }
  final running = [for (final s in steps) if (s.endedAt == null && !s.isThinking) s];
  if (running.isEmpty) {
    StepData? openThinking;
    for (final s in steps.reversed) {
      if (s.isThinking) {
        openThinking = s.endedAt == null ? s : null;
        break;
      }
    }
    if (openThinking != null) {
      return StepPair(phase: 'think', word: 'Thinking', detail: latestFinishedSentence(openThinking.resultText));
    }
    if (drafting != null && live) return draftPair(drafting);
    if (writing) return const StepPair(phase: 'write', word: 'Answering');
    if (live) {
      if (readingImage && steps.isEmpty) return const StepPair(phase: 'read', word: 'Reading', detail: 'the image');
      if (promptPercent != null) return StepPair(phase: 'read', word: 'Reading', percent: promptPercent.clamp(0.0, 100.0));
      // Nothing written yet, or between two steps: the model reads (the chat, a long prompt, the first one after
      // loading, the chat again after a thinking change, or the last step's result). Never a blank.
      return const StepPair(phase: 'read', word: 'Reading');
    }
    return const StepPair(phase: 'work', word: 'Working');
  }
  bool all(String n) => running.every((s) => s.name == n);
  if (running.length == 1) {
    final s = running.single;
    final String? detail;
    OutputLineKind? outputKind;
    if (s.name == 'bash') {
      // The command, then its newest output line (a progress bar's percent rides along).
      final newest = newestOutputLine(s.resultText);
      detail = newest != null ? progressDetail(newest) : (s.argsText.isEmpty ? null : s.argsText);
      if (newest != null) outputKind = classifyOutputLine(newest);
    } else if (s.name == 'write') {
      detail = _writeDetail(s);
    } else {
      detail = s.argsText.isEmpty ? null : s.argsText;
    }
    return StepPair(phase: 'step', word: _stepWord(s), detail: detail, outputKind: outputKind);
  }
  if (all('bash')) {
    return StepPair(phase: 'step', word: 'Running', detail: '${running.length} commands');
  }
  if (all('read')) {
    final names = [for (final s in running) s.argsText];
    final detail = names.length == 1
        ? names.single
        : names.length == 2
            ? '${names[0]} and ${names[1]}'
            : '${names.length} files';
    return StepPair(phase: 'step', word: 'Reading', detail: detail.isEmpty ? null : detail);
  }
  final last = running.last;
  return StepPair(
    phase: 'step',
    word: _stepWord(last),
    detail: last.argsText.isEmpty ? null : last.argsText,
  );
}

/// The done line for a finished turn: `Worked for 10 s · read 2 files, edited 1, ran 3
/// commands` (settled format; failures appended to the commands, other tools by label). [workedMillis]: the reply's
/// own time from its sent message to its end (paused time left out); without it, the steps' span.
String? stepDoneLine(List<StepData> steps, {double? workedMillis, bool paused = false}) {
  int count(bool Function(StepData) f) => steps.where(f).length;
  final reads = count((s) => s.name == 'read');
  final edits = count((s) => s.name == 'edit');
  final writes = count((s) => s.name == 'write');
  final bashes = count((s) => s.name == 'bash');
  // `, N failed` counts failed commands only.
  final failed = count((s) => s.name == 'bash' && s.isError);
  final parts = <String>[];
  if (reads > 0) parts.add('read $reads file${reads > 1 ? 's' : ''}');
  if (edits > 0) parts.add('edited $edits');
  if (writes > 0) parts.add('wrote $writes');
  if (bashes > 0) {
    parts.add('ran $bashes command${bashes > 1 ? 's' : ''}${failed > 0 ? ', $failed failed' : ''}');
  }
  final others = <String, int>{};
  for (final s in steps) {
    if (const {'read', 'edit', 'write', 'bash', 'thinking'}.contains(s.name)) continue;
    final label = s.label.isEmpty ? s.name : s.label;
    others[label] = (others[label] ?? 0) + 1;
  }
  others.forEach((label, n) => parts.add(n > 1 ? 'used $label $n times' : 'used $label'));
  if (steps.isEmpty && workedMillis == null) return null;
  DateTime? first;
  DateTime? last;
  for (final s in steps) {
    if (s.startedAt != null && (first == null || s.startedAt!.isBefore(first))) first = s.startedAt;
    if (s.endedAt != null && (last == null || s.endedAt!.isAfter(last))) last = s.endedAt;
  }
  final span = workedMillis != null
      ? Duration(milliseconds: workedMillis.round())
      : (first != null && last != null && last.isAfter(first)) ? last.difference(first) : Duration.zero;
  return '${paused ? 'Paused after' : 'Worked for'} ${thoughtLength(span.inMilliseconds)}'
      '${parts.isEmpty ? '' : ' · ${parts.join(', ')}'}';
}

/// The last stretch of [text] ended by `.`, `!`, `?` or a line break, trimmed, without markdown's marks (bold,
/// code, a list or heading start), with its end mark (not a line break); an empty stretch or a list number alone
/// (`2.` of a list whose line is still being written) is skipped; null before any has ended.
String? latestFinishedSentence(String text) {
  bool isEnd(int c) => c == 0x2E || c == 0x21 || c == 0x3F || c == 0x0A;
  var end = text.length - 1;
  while (end >= 0) {
    while (end >= 0 && !isEnd(text.codeUnitAt(end))) {
      end--;
    }
    if (end < 0) return null;
    var start = end - 1;
    while (start >= 0 && !isEnd(text.codeUnitAt(start))) {
      start--;
    }
    final sentence = text
        .substring(start + 1, end)
        .replaceAll(RegExp(r'\*\*|__|`'), '')
        .replaceFirst(RegExp(r'^\s*(#+|[-*+]|\d+[.)])\s+'), '')
        .trim();
    if (sentence.isNotEmpty && !RegExp(r'^\d+$').hasMatch(sentence)) {
      return text[end] == '\n' ? sentence : '$sentence${text[end]}';
    }
    end = start;
  }
  return null;
}

/// The step block: one per reply, at the bottom of the list while it works and above its
/// final answer when done. Closed it shows the state word (sweeping light band) and one
/// detail line, timed by [StepPairTimer]; tapped it opens the 240px window (capped by
/// [maxOpenHeight]) with thinking and steps in order, each step opening to [detailBuilder]
/// (file diffs and command output mount there). It opens only when tapped; open state is remembered by message (the
/// thinking provider, as the thinking block's was). In the open window a running command shows its output.
class StepBlock extends ConsumerStatefulWidget {
  const StepBlock({
    super.key,
    required this.chatId,
    required this.index,
    required this.steps,
    this.live = false,
    this.startedAt,
    this.heldAt,
    this.workedMillis,
    this.waitingQuestion,
    this.promptPercent,
    this.compacting = false,
    this.writing = false,
    this.drafting,
    this.loadingModel,
    this.readingImage = false,
    this.retrying,
    this.paused = false,
    this.maxOpenHeight = 240,
    this.detailBuilder,
  });

  final String chatId;

  /// The message's node (its thinking/open key), as the thinking block keyed it.
  final int index;
  final List<StepData> steps;

  /// The turn is still being written (title sweeps, elapsed ticks).
  final bool live;

  /// When the turn began (elapsed for the title when no step has a start yet).
  final DateTime? startedAt;

  /// While the model loads: since when. The time shown stands still at that moment.
  final DateTime? heldAt;

  /// A finished reply's own time (see [stepDoneLine]); null for one saved before it was kept.
  final double? workedMillis;
  final String? waitingQuestion;
  final double? promptPercent;
  final bool compacting;

  /// Message text is streaming right now (the `Answering` pair when nothing else is on).
  final bool writing;

  /// The step the model is writing now, before it runs (see [draftPair]).
  final ({String name, String argsJson})? drafting;

  /// The model being loaded (its name), an attached image being read, the reply being tried again.
  final String? loadingModel;
  final bool readingImage;
  final ({int attempt, int max})? retrying;

  /// A finished reply that was paused: its done line says "Paused after".
  final bool paused;

  /// The open window's height cap (the page passes 40% of the list height, at most 240).
  final double maxOpenHeight;

  /// A step's expanded details (file diffs, command output mount here).
  final Widget Function(StepData step)? detailBuilder;

  @override
  ConsumerState<StepBlock> createState() => _StepBlockState();
}

class _StepBlockState extends ConsumerState<StepBlock> with TickerProviderStateMixin {
  static const _motion = Duration(milliseconds: 180);
  static const _pulse = Duration(milliseconds: 260);
  static const _followWithin = 24.0;

  final _timer = StepPairTimer();
  final _scroll = ScrollController();
  late final _shimmer = AnimationController(vsync: this, duration: const Duration(milliseconds: 1600));
  Timer? _tick;
  StepPair? _shown;
  late DateTime _now;
  final _closedBash = <String>{};
  final _openSteps = <String>{};
  var _wasOpen = false;

  /// A long block's open window builds only the steps in view: up from this one and down from it. The newest step
  /// when the window opened, so it shows the end without building all before it, and stays put as steps come.
  int? _from;
  final _fromKey = GlobalKey();

  /// Whether the steps surely fill more than the window (then its height is known without building them).
  bool get _long =>
      widget.steps.length > 16 || widget.steps.fold(0, (n, s) => n + (s.isThinking ? s.resultText.length : 0)) > 6000;

  /// The open window is at its last line, so it stays there as words appear (a scroll up lets go).
  var _atEnd = true;
  double? _end;

  DateTime get _clock => ref.read(stepClockProvider)();

  ThinkingKey get _key => (chatId: widget.chatId, index: widget.index);
  bool get _open => ref.read(thinkingProvider)[_key]?.open ?? false;

  StepPair get _candidate => stepCandidate(
        steps: widget.steps,
        live: widget.live,
        waitingQuestion: widget.waitingQuestion,
        promptPercent: widget.promptPercent,
        compacting: widget.compacting,
        loadingModel: widget.loadingModel,
        readingImage: widget.readingImage,
        retrying: widget.retrying,
        writing: widget.writing,
        drafting: widget.drafting,
      );

  @override
  void initState() {
    super.initState();
    _scroll.addListener(() => _atEnd = _scroll.position.extentAfter < _followWithin);
    _now = _clock;
    _shown = _timer.decide(_candidate, _now);
  }

  bool _reduceMotion() => MediaQuery.maybeDisableAnimationsOf(context) ?? false;

  @override
  void didUpdateWidget(StepBlock old) {
    super.didUpdateWidget(old);
    if (old.chatId != widget.chatId || old.index != widget.index) {
      _timer.reset();
      _closedBash.clear();
      _openSteps.clear();
      _from = null;
    }
    _now = _clock;
    _shown = _timer.decide(_candidate, _now, reduceMotion: _reduceMotion());
    _syncTick();
    _follow();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncTick();
  }

  void _syncTick() {
    if (!widget.live) {
      _tick?.cancel();
      _tick = null;
      _shimmer.stop();
      return;
    }
    if (!_reduceMotion() && !_shimmer.isAnimating) _shimmer.repeat();
    // One clock for the whole live reply, started once: an update (a word every few tens of milliseconds while it
    // writes) must not restart it, or it never ticks and the time stands still.
    _tick ??= Timer.periodic(const Duration(milliseconds: 200), (_) {
      if (!mounted) return;
      setState(() {
        _now = _clock;
        _shown = _timer.decide(_candidate, _now, reduceMotion: _reduceMotion());
      });
    });
  }

  void _follow({bool force = false}) {
    final following = force || !_scroll.hasClients || _scroll.position.extentAfter < _followWithin;
    if (!following) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _scroll.hasClients) _scroll.jumpTo(_scroll.position.maxScrollExtent);
    });
  }

  void _toggle() {
    _from = null;
    ref.read(thinkingProvider.notifier).toggle(_key);
  }

  DateTime? get _turnStart {
    if (widget.startedAt != null) return widget.startedAt;
    for (final s in widget.steps) {
      if (s.startedAt != null) return s.startedAt;
    }
    return null;
  }

  String get _title {
    if (!widget.live) {
      return stepDoneLine(widget.steps, workedMillis: widget.workedMillis, paused: widget.paused) ??
          '${widget.paused ? 'Paused after' : 'Worked for'} ${thoughtLength((widget.workedMillis ?? 0).round())}';
    }
    final pair = _shown ?? _candidate;
    final word = pair.word;
    // (No time while the model loads: the reply's own time stands still meanwhile and goes on after it.)
    if (pair.phase == 'load') return '$word…';
    final start = _turnStart;
    final elapsed = start == null ? 0 : (widget.heldAt ?? _now).difference(start).inMilliseconds;
    final time = thoughtLength(elapsed < 0 ? 0 : elapsed);
    // (The reading percent goes before the time, which stays.)
    if (pair.percent != null) return '$word… ${pair.percent!.toStringAsFixed(1)}% $time';
    return '$word… $time';
  }

  Widget _shimmering(String title, TextStyle style, AppColors c) {
    if (!widget.live || _reduceMotion()) return Text(title, style: style);
    return AnimatedBuilder(
      animation: _shimmer,
      builder: (context, _) => ShaderMask(
        blendMode: BlendMode.srcIn,
        shaderCallback: (rect) => LinearGradient(
          colors: [c.textMuted, c.text, c.textMuted],
          stops: const [0.35, 0.5, 0.65],
          transform: _Slide(_shimmer.value * 2 - 1),
        ).createShader(rect),
        child: Text(title, style: style.copyWith(color: Colors.white)),
      ),
    );
  }

  /// A step row's words: its action bold and white, its file or command in normal weight and lighter grey, and a
  /// failed command's "failed" in red (rows are told apart by weight and shade, no symbols).
  TextSpan _rowLabel(StepData s, AppColors c) {
    final verb = _rowVerb(s);
    final failed = s.name == 'bash' && !s.running && s.isError;
    return TextSpan(
      children: [
        TextSpan(text: verb, style: TextStyle(fontWeight: FontWeight.w600, color: c.text)),
        if (s.argsText.isNotEmpty) TextSpan(text: ' ${s.argsText}', style: TextStyle(color: c.textSecondary)),
        if (failed) TextSpan(text: ' · failed', style: TextStyle(color: c.danger)),
      ],
    );
  }

  String _rowVerb(StepData s) {
    if (s.isThinking) return 'Thinking';
    return switch ((s.name, s.running)) {
      ('read', true) => 'Reading',
      ('read', false) => 'Read',
      ('edit', true) => 'Editing',
      ('edit', false) => 'Edited',
      ('write', true) => 'Writing',
      ('write', false) => 'Wrote',
      ('bash', true) => 'Running',
      ('bash', false) => 'Ran',
      _ => s.label.isEmpty ? s.name : s.label,
    };
  }

  @override
  Widget build(BuildContext context) {
    ref.watch(thinkingProvider.select((m) => m[_key]?.open ?? false));
    if (_open && !_wasOpen) _follow();
    _wasOpen = _open;
    final c = context.colors;
    final reduce = _reduceMotion();
    final open = _open;
    final style = TextStyle(fontSize: FontSizes.ui, height: 1.5, color: c.textMuted, fontFeatures: const [FontFeature.tabularFigures()]);
    final pair = _shown ?? _candidate;
    final done = !widget.live;

    final header = Transform.translate(
      offset: const Offset(-6, 0),
      child: Clicky.builder(
        key: const Key('step-title'),
        radius: 6,
        label: _title,
        onTap: _toggle,
        builder: (context, s) {
          final lit = s.hovered || s.pressed;
          return Semantics(
            expanded: open,
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 90),
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
              decoration: BoxDecoration(
                color: s.pressed ? c.rowPressed : (s.hovered ? c.rowHover : Colors.transparent),
                borderRadius: BorderRadius.circular(6),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  AnimatedRotation(
                    turns: open ? 0 : -0.25,
                    duration: reduce ? Duration.zero : _motion,
                    child: Icon(Icons.keyboard_arrow_down, size: 16, color: lit ? c.text : c.textMuted),
                  ),
                  const SizedBox(width: 2),
                  Flexible(
                    child: _shimmering(
                      _title,
                      style.copyWith(color: lit ? c.text : c.textMuted),
                      c,
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );

    final detail = done || open ? null : pair.detail;
    final detailRow = detail == null
        ? const SizedBox.shrink()
        : Padding(
            key: const Key('step-detail'),
            padding: const EdgeInsets.only(left: 18, top: 1),
            child: SizedBox(
              height: 20,
              width: double.infinity,
              child: AnimatedSwitcher(
                duration: reduce ? Duration.zero : _pulse,
                layoutBuilder: (current, previous) =>
                    Stack(alignment: Alignment.centerLeft, children: [...previous, ?current]),
                child: Text(
                  detail,
                  key: ValueKey(detail),
                  maxLines: 1,
                  softWrap: false,
                  overflow: TextOverflow.ellipsis,
                  style: style.copyWith(
                    fontSize: FontSizes.ui,
                    // (a passed line keeps the line's own grey here; the open window has its colour)
                    color: pair.outputKind == null || pair.outputKind == OutputLineKind.pass
                        ? null
                        : outputLineColor(pair.outputKind!, c),
                  ),
                ),
              ),
            ),
          );

    final window = !open
        ? const SizedBox.shrink()
        : Container(
            key: const Key('step-open-window'),
            width: double.infinity,
            margin: const EdgeInsets.only(top: 4, left: 2),
            padding: const EdgeInsets.only(left: 12),
            decoration: BoxDecoration(border: Border(left: BorderSide(color: c.buttonBorder, width: 1.5))),
            child: ConstrainedBox(
              constraints: BoxConstraints(maxHeight: min(240.0, widget.maxOpenHeight)),
              child: AnimatedBuilder(
                animation: _scroll,
                builder: (context, child) {
                  final scrolled = _scroll.hasClients && _scroll.position.extentBefore > 4;
                  return ShaderMask(
                    shaderCallback: (rect) => LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: [scrolled ? Colors.transparent : Colors.black, Colors.black],
                      stops: const [0, 0.2],
                    ).createShader(rect),
                    blendMode: BlendMode.dstIn,
                    child: child,
                  );
                },
                // Words appear between updates, so the content can grow without one.
                child: NotificationListener<ScrollMetricsNotification>(
                  onNotification: (n) {
                    // (only when the end itself moved: a long list also reports steps built further up)
                    final moved = n.metrics.maxScrollExtent != _end;
                    _end = n.metrics.maxScrollExtent;
                    if (moved && widget.live && _atEnd) _follow(force: true);
                    return false;
                  },
                  child: _long
                      ? _longList(c, reduce)
                      : SingleChildScrollView(
                          controller: _scroll,
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              for (var i = 0; i < widget.steps.length; i++) _stepRow(widget.steps[i], i, c, reduce),
                            ],
                          ),
                        ),
                ),
              ),
            ),
          );

    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          header,
          AnimatedSize(
            duration: reduce ? Duration.zero : _pulse,
            curve: Curves.easeOut,
            alignment: Alignment.topLeft,
            child: detailRow,
          ),
          AnimatedSize(
            duration: reduce ? Duration.zero : _motion,
            curve: Curves.easeOut,
            alignment: Alignment.topLeft,
            child: window,
          ),
        ],
      ),
    );
  }

  Widget _longList(AppColors c, bool reduce) {
    final from = (_from ??= widget.steps.length - 1).clamp(0, widget.steps.length - 1);
    Widget row(int i) => Align(alignment: Alignment.topLeft, child: _stepRow(widget.steps[i], i, c, reduce));
    return SizedBox(
      height: min(240.0, widget.maxOpenHeight),
      child: CustomScrollView(
        controller: _scroll,
        anchor: 1,
        center: _fromKey,
        slivers: [
          SliverList.builder(itemCount: from, itemBuilder: (_, i) => row(from - 1 - i)),
          SliverList.builder(key: _fromKey, itemCount: widget.steps.length - from, itemBuilder: (_, i) => row(from + i)),
        ],
      ),
    );
  }

  Widget _stepRow(StepData s, int i, AppColors c, bool reduce) {
    final style = TextStyle(fontSize: FontSizes.ui, height: 1.5, color: c.textMuted);
    if (s.isThinking) {
      final text = s.resultText.trim();
      return Padding(
        key: Key('step-thinking-$i'),
        padding: const EdgeInsets.symmetric(vertical: 3),
        // The model's thinking is written in markdown like its reply: shown formatted (lists, bold, code), muted,
        // and while it is being written its words come in like the reply's. What is already there when the block
        // opens shows at once.
        child: LiveReply(
          text: text,
          live: widget.live && s.running,
          style: style,
          motion: reduce ? rawMotion : ref.watch(motionProvider),
          done: MarkdownView(text: text, style: style),
        ),
      );
    }
    final expanded = _openSteps.contains(s.callId) ||
        (s.name == 'bash' && s.running && !_closedBash.contains(s.callId));
    final canExpand = widget.detailBuilder != null || s.resultText.isNotEmpty;
    final detail = expanded
        ? (widget.detailBuilder?.call(s) ??
            (s.resultText.trim().isEmpty
                ? const SizedBox.shrink()
                : Padding(
                    padding: const EdgeInsets.only(left: 22, top: 2, bottom: 4),
                    child: Text(s.resultText.trimRight(), style: style.copyWith(fontFamily: codeFont)),
                  )))
        : const SizedBox.shrink();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        InkWell(
          key: Key('step-${s.callId}'),
          onTap: canExpand
              ? () => setState(() {
                  if (expanded) {
                    _openSteps.remove(s.callId);
                    if (s.running) _closedBash.add(s.callId);
                  } else {
                    _openSteps.add(s.callId);
                    _closedBash.remove(s.callId);
                  }
                })
              : null,
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 3),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Flexible(
                  child: Text.rich(
                    _rowLabel(s, c),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: style,
                  ),
                ),
                if (canExpand) ...[
                  const SizedBox(width: 4),
                  AnimatedRotation(
                    turns: expanded ? 0 : -0.25,
                    duration: reduce ? Duration.zero : _motion,
                    child: Icon(Icons.keyboard_arrow_down, size: 14, color: c.textMuted),
                  ),
                ],
              ],
            ),
          ),
        ),
        detail,
      ],
    );
  }

  @override
  void dispose() {
    _tick?.cancel();
    _shimmer.dispose();
    _scroll.dispose();
    super.dispose();
  }
}

/// Moves a gradient sideways by [t] times its own width.
class _Slide extends GradientTransform {
  const _Slide(this.t);
  final double t;
  @override
  Matrix4? transform(Rect bounds, {TextDirection? textDirection}) => Matrix4.translationValues(bounds.width * t, 0, 0);
}
