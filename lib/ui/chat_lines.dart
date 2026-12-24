import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../backend/backend.dart';
import '../state/benchmark.dart';
import '../state/chat_lines.dart';
import '../state/chats.dart';
import '../state/library.dart';
import '../state/providers.dart';
import '../state/section.dart';
import '../state/serve.dart';
import '../theme.dart';
import 'community_links.dart';
import 'settings/feedback_section.dart';
import 'shortcuts.dart';

final bool _mac = Platform.isMacOS;

/// A line's words: the text before its link, the link (null: none), the text after it, and the picture beside the link
/// (in assets/social).
typedef LineWords = ({String before, String? link, String after, String? icon});

/// The lines under the message box, by number (the rules for when each may show are in lib/state/chat_lines.dart).
final Map<int, LineWords> lineWords = {
  1: (before: 'If performance doesn\'t seem right, tune the model again in the ', link: 'Store', after: '.', icon: null),
  2: (before: 'Join us on ', link: 'Discord', after: '', icon: 'discord'),
  3: (before: 'Have an idea, found a bug, or love the app? ', link: 'Tell us', after: '.', icon: null),
  4: (before: 'How fast does your PC run this model? Find out in ', link: 'Benchmark', after: '.', icon: null),
  5: (before: 'Find more models in the ', link: 'Store', after: '.', icon: null),
  6: (before: 'Edit any message to start a new branch of the chat; the old branch is kept.', link: null, after: '', icon: null),
  7: (before: 'Your chats are saved on your PC only.', link: null, after: '', icon: null),
  8: (before: 'Your privacy matters.', link: null, after: '', icon: null),
  9: (before: 'Watch us on ', link: 'YouTube', after: '', icon: 'youtube'),
  10: (before: 'Follow us on ', link: 'X', after: '', icon: 'x'),
  11: (before: 'Follow us on ', link: 'LinkedIn', after: '', icon: 'linkedin'),
  12: (before: 'Find us on ', link: 'Hugging Face', after: '', icon: 'huggingface'),
  13: (before: 'Like Run My AI? ', link: 'Sponsor us', after: '.', icon: null),
  14: (before: 'Done for now? ', link: 'Unload', after: ' the model to give its memory back.', icon: null),
  15: (before: 'Looking for an old chat? ', link: 'Search', after: ' your chats.', icon: null),
  16: (before: 'Star us on ', link: 'GitHub', after: '', icon: 'github'),
  17: (before: 'Press ', link: '${_mac ? '⌘' : 'Ctrl'}+/', after: ' to see all shortcuts.', icon: null),
  18: (before: 'Pin the chats you use most; they stay at the top.', link: null, after: '', icon: null),
  19: (before: 'Archive old chats to tidy the sidebar without deleting them.', link: null, after: '', icon: null),
  20: (
    before: 'Bookmark a message, then jump back to it with ${_mac ? '⌥' : 'Alt'}+Shift+↑ / ↓.',
    link: null,
    after: '',
    icon: null,
  ),
  21: (before: 'Type / to pick a skill or a command.', link: null, after: '', icon: null),
  22: (before: 'Type @ to add a file by name.', link: null, after: '', icon: null),
  23: (before: 'Pause a reply to stop the model for now; Resume continues it where it stopped.', link: null, after: '', icon: null),
  24: (before: 'Select words in a reply and click Ask about this to quote them in your message.', link: null, after: '', icon: null),
};

/// One small, quiet line under the message box at a time. A line comes in at once when its moment comes (slower
/// replies, the model unused for [unloadAfter], a few replies with a model never benchmarked, [searchAfterChats]
/// chats); otherwise the next one of a shuffled round of the lines that fit now rolls in every [lineEvery]. A line with
/// a link can be clicked anywhere on it.
class ChatLineStrip extends ConsumerStatefulWidget {
  const ChatLineStrip({super.key});

  /// Its height, the same with a line or without, so the message box above never moves.
  static const height = 24.0;

  @override
  ConsumerState<ChatLineStrip> createState() => _ChatLineStripState();
}

class _ChatLineStripState extends ConsumerState<ChatLineStrip> {
  late final Timer _timer;
  late final Timer _idleCheck;
  EngineControl? _control;
  final _random = Random();

  /// The model's unused-for-a-while moment came for this stretch of not using it.
  var _idleMoment = false;

  /// The line shown; 0: none yet.
  int _at = 0;

  /// No line has been picked since the strip came on screen.
  var _starting = true;

  /// The last time the model was used (a reply, a benchmark, hosting), or this line strip came on screen.
  DateTime _used = DateTime.now();
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    // (The line shown last, so the first one now is the next of the round, not that one again.)
    _at = ref.read(chatLinesProvider).at;
    final backend = ref.read(backendProvider);
    _control = backend is EngineControl ? backend as EngineControl : null;
    _control?.engineState.addListener(_changed);
    _timer = Timer.periodic(lineEvery, (_) => setState(() => _at = _next(_allowed())));
    ref.listenManual(chatsProvider.select((s) => s.chats.length >= searchAfterChats), (_, many) {
      if (!many) return;
      void search() {
        if (mounted) ref.read(chatLinesProvider.notifier).moment(15, once: 'search');
      }

      // (At the start this is called while the page is being built: then at the end of that frame.)
      SchedulerBinding.instance.schedulerPhase == SchedulerPhase.idle
          ? search()
          : WidgetsBinding.instance.addPostFrameCallback((_) => search());
    }, fireImmediately: true);
    // (The unload line's moment comes by time passing alone: looked for every half minute.)
    _idleCheck = Timer.periodic(const Duration(seconds: 30), (_) {
      if (!_idleMoment && _allowed().contains(14)) {
        _idleMoment = true;
        ref.read(chatLinesProvider.notifier).moment(14);
      }
    });
  }

  /// The next line of the round among [allowed] (kept with the round once it is on screen); 0 when none fits.
  int _next(Set<int> allowed) {
    final next = nextInRound(_round ?? ref.read(chatLinesProvider).round, allowed, _at, _random);
    _round = next.round;
    return next.line ?? 0;
  }

  /// What is left of the round since the line shown came from it (null: as saved).
  List<int>? _round;

  @override
  void dispose() {
    _timer.cancel();
    _idleCheck.cancel();
    _control?.engineState.removeListener(_changed);
    super.dispose();
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  Set<int> _allowed() {
    final model = ref.read(shownModelProvider)?.model.name;
    final library = ref.read(libraryProvider);
    final busy = ref.read(chatsProvider).replyingId != null || ref.read(benchmarkProvider).running || ref.read(serveProvider).busy;
    final now = DateTime.now();
    // (Also as it ends: a reply's end is its last use.)
    if (busy || _busy) {
      _used = now;
      _idleMoment = false;
    }
    _busy = busy;
    return allowedLines(
      ref.read(chatLinesProvider),
      now: now,
      benchmarked: model == null || ref.read(benchmarkProvider).history.any((r) => r.modelName == model),
      storeHasMore: ref.read(catalogFilesProvider).keys.any((id) => !library.downloaded.contains(id)),
      idle: _control?.engineState.value.phase == EnginePhase.ready && !busy && now.difference(_used) >= unloadAfter,
    );
  }

  void _open(int n) {
    ref.read(chatLinesProvider.notifier).clicked(n);
    final url = switch (n) {
      2 || 9 || 10 || 11 || 12 => {for (final (name, url) in communityLinks) name: url}[lineWords[n]!.link],
      13 => sponsorUrl,
      16 => starUsUrl,
      _ => null,
    };
    if (url != null) {
      ref.read(linkOpenerProvider)(url);
      return;
    }
    switch (n) {
      case 1 || 5:
        ref.read(sectionProvider.notifier).select(Section.store);
      case 3:
        showDialog<void>(context: context, builder: (_) => const FeedbackForm());
      case 4:
        ref.read(sectionProvider.notifier).select(Section.engine);
      case 14:
        unawaited(_control?.stopEngine());
      case 15:
        unawaited(openSearch(ref));
      case 17:
        ref.read(chatLinesProvider.notifier).used('shortcuts');
        showDialog<void>(context: context, builder: (_) => const ShortcutsSheet());
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    // What the allowed lines go by: a change brings the next line when the one shown may no longer show.
    ref.watch(chatLinesProvider);
    ref.watch(chatsProvider.select((s) => s.replyingId));
    ref.watch(benchmarkProvider.select((s) => (s.running, s.history)));
    ref.watch(serveProvider.select((s) => s.busy));
    ref.watch(shownModelProvider);
    ref.watch(libraryProvider.select((s) => s.downloaded));
    ref.watch(catalogFilesProvider);
    ref.listen(chatLinesProvider.select((s) => s.momentSeq), (_, _) {
      final n = ref.read(chatLinesProvider).momentLine;
      if (_allowed().contains(n)) setState(() => _at = n);
    });
    final allowed = _allowed();
    if (_starting || !allowed.contains(_at)) _at = _next(allowed);
    _starting = false;
    if (_at != 0) {
      final n = _at, round = _round;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) ref.read(chatLinesProvider.notifier).shown(n, round: round);
      });
    }

    final words = lineWords[_at];
    Widget? line;
    if (words != null) {
      final n = _at;
      final text = Text.rich(
        key: Key('chat-line-$n'),
        TextSpan(
          children: [
            TextSpan(text: words.before),
            if (words.icon case final icon?)
              WidgetSpan(
                alignment: PlaceholderAlignment.middle,
                child: Padding(
                  padding: const EdgeInsets.only(right: 4),
                  child: SocialIcon(icon, color: c.textSecondary, size: 12),
                ),
              ),
            if (words.link case final link?)
              TextSpan(
                text: link,
                style: TextStyle(fontWeight: FontWeight.w600, color: c.textSecondary),
              ),
            TextSpan(text: words.after),
          ],
        ),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        textAlign: TextAlign.center,
        style: TextStyle(fontSize: FontSizes.small, color: c.textMuted),
      );
      line = words.link == null
          ? text
          : MouseRegion(
              key: Key('chat-line-tap-$n'),
              cursor: SystemMouseCursors.click,
              child: GestureDetector(onTap: () => _open(n), child: text),
            );
    }

    return SizedBox(
      height: ChatLineStrip.height,
      child: ClipRect(
        child: AnimatedSwitcher(
          duration: const Duration(milliseconds: 450),
          switchInCurve: Curves.easeOutCubic,
          switchOutCurve: Curves.easeInCubic,
          // The new line rolls up from below while the old one rolls up and out of sight.
          transitionBuilder: (child, animation) {
            final incoming = child.key == line?.key;
            return SlideTransition(
              position: Tween(begin: Offset(0, incoming ? 1 : -1), end: Offset.zero).animate(animation),
              child: FadeTransition(opacity: animation, child: child),
            );
          },
          child: line ?? const SizedBox.shrink(key: Key('chat-line-none')),
        ),
      ),
    );
  }
}
