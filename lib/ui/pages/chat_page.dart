import 'dart:async';
import '../../state/notifications.dart';
import '../../window/app_window.dart';
import '../../dev/event_note.dart';
import 'dart:io';
import 'dart:math';

import 'package:desktop_drop/desktop_drop.dart';
import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../attachments/attachment_budget.dart';
import '../pdf_password_dialog.dart';
import '../../attachments/clipboard_and_drop.dart';
import '../../attachments/file_extractor.dart';
import '../../attachments/image_processor.dart';
import '../../attachments/supported_formats.dart';
import '../../backend/backend.dart';
import '../../data/attachments.dart';
import '../../data/models.dart';
import '../../data/quote_row.dart';
import '../../search/chat_search.dart';
import '../../system/open_target.dart';
import '../../state/benchmark.dart';
import '../../state/chats.dart';
import '../../state/engine_setup.dart';
import '../../state/drafts.dart';
import '../../state/first_run.dart';
import '../jobs_panel.dart';
import '../../state/library.dart';
import '../../state/motion.dart';
import '../../state/prefs.dart';
import '../../state/providers.dart';
import '../../state/queue.dart';
import '../../state/search.dart';
import '../../state/secrets.dart';
import '../../state/section.dart';
import '../../state/serve.dart';
import '../../theme.dart';
import '../../harness/harness_chat_client.dart';
import '../../state/chat_lines.dart';
import '../at_completion.dart';
import '../attachment_widgets.dart';
import '../buttons.dart';
import '../chat_lines.dart';
import '../folded_text.dart';
import '../folder_button.dart';
import '../follow.dart';
import '../live_reply.dart';
import '../look.dart';
import '../marked_text.dart';
import '../markdown/md_view.dart';
import '../corner_card.dart';
import '../password_box.dart';
import '../quote_rows.dart';
import '../command_output.dart';
import '../context_ring.dart';
import '../diff_view.dart';
import '../slash_completion.dart';
import '../step_block.dart';
import '../thinking_toggle.dart';

/// The Chat section: the conversation and the message box (the model picker sits in the window's top row).
/// A chat opened from the search results shows its matches highlighted and a bar to step through them.
class ChatPage extends ConsumerStatefulWidget {
  const ChatPage({super.key});

  static const contentWidth = 720.0;

  @override
  ConsumerState<ChatPage> createState() => _ChatPageState();
}

class _ChatPageState extends ConsumerState<ChatPage> with TickerProviderStateMixin {
  final _scroll = ScrollController();

  /// One key per message of the open chat (by its index), so a message can be found on screen.
  final _keys = <int, GlobalKey>{};
  String? _keysChat;

  /// Counts the moves, so an older move still in progress stops when a newer one starts.
  int _jump = 0;

  /// The slide to a match or to the end (the "↓" button), while it runs.
  Ticker? _slider;

  /// Keeps the page at the end of the reply being written while the user is at the bottom (lib/ui/follow.dart).
  late final _follow = ReplyFollower(scroll: _scroll, vsync: this, held: () => _slider?.isActive ?? false);

  /// Long sent messages opened to their full length (by index; they fold again when the chat is opened again), and
  /// the keys of their arrows.
  final _open = <int>{};
  final _arrows = <int, GlobalKey>{};

  /// Keeps an arrow where it was clicked while its message folds.
  Ticker? _holder;

  /// The conversation is scrolled away from its top (a very light shadow lies under the window's top row).
  final _scrolled = ValueNotifier(false);

  /// How far down from the top of the view to hide: to the bottom of a line that is partly under the top row, so
  /// only whole lines show (0 when no line is cut).
  final _cover = ValueNotifier(0.0);

  /// The page is moving (scrolled or following); still again a moment after the last move. Moving, the text goes
  /// under the top row with a soft edge; still, a line left cut there fades out, so only whole lines show.
  final _moving = ValueNotifier(false);
  Timer? _still;

  /// A chat just opened is hidden for the few frames it takes to put it at its end.
  bool _opening = false;

  /// The bookmark being read: the last one at or above a third of the way down the view (null: above the first).
  final _bookmarkHere = ValueNotifier<int?>(null);

  /// A bookmark just jumped to: it lights up for a moment.
  int? _flashing;
  Timer? _flashOff;

  /// The chat page on screen (one at most), for Alt+Shift+↑ / ↓.
  static _ChatPageState? _shown;

  /// Room above the first message, and below the last. (Each message has room under it for its buttons, which is
  /// also the gap between messages.)
  static const _room = 26.0;
  static const _bottomRoom = 30.0;

  @override
  void initState() {
    super.initState();
    _shown = this;
    // Opened from the results while another section was showing: jump once the chat is on screen.
    final find = ref.read(findProvider);
    if (find != null && find.chatId == ref.read(chatsProvider).openId) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _reveal(find.messageIndex, find.query));
    }
  }

  @override
  void dispose() {
    if (_shown == this) _shown = null;
    _bookmarkHere.dispose();
    _flashOff?.cancel();
    _slider?.dispose();
    _holder?.dispose();
    _scrolled.dispose();
    _cover.dispose();
    _still?.cancel();
    _moving.dispose();
    _follow.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _jumpTo(double offset) => _follow.jumpTo(offset);

  /// Finds a line of text cut by the top of the view (the top row's lower edge) and sets [_cover] to hide it to its
  /// bottom, so only whole lines show. Only the messages at the top edge are looked at, and in them only the text
  /// at that height, so it stays light while scrolling.
  void _updateCover() {
    if (!mounted) return;
    final view = _view();
    if (view == null) {
      _cover.value = 0;
      return;
    }
    final edge = view.localToGlobal(Offset.zero).dy;
    var cover = 0.0;
    bool across(RenderBox b) {
      if (!b.attached || !b.hasSize) return false;
      final top = b.localToGlobal(Offset.zero).dy;
      return top < edge && top + b.size.height > edge;
    }

    void visit(RenderObject o) {
      if (o is RenderParagraph || o is RenderEditable) {
        final r = o as RenderBox;
        if (!across(r)) return;
        final local = r.globalToLocal(Offset(r.localToGlobal(Offset.zero).dx + 1, edge));
        final List<TextBox> boxes;
        if (o is RenderEditable) {
          final at = o.getPositionForPoint(r.localToGlobal(local)).offset;
          final n = o.plainText.length;
          if (n == 0) return;
          final from = at.clamp(0, n - 1);
          boxes = o.getBoxesForSelection(TextSelection(baseOffset: from, extentOffset: from + 1));
        } else {
          final p = o as RenderParagraph;
          final at = p.getPositionForOffset(local).offset;
          final n = p.text.toPlainText(includeSemanticsLabels: false).length;
          if (n == 0) return;
          final from = at.clamp(0, n - 1);
          boxes = p.getBoxesForSelection(TextSelection(baseOffset: from, extentOffset: from + 1));
        }
        for (final b in boxes) {
          // The letters of this line are cut by the edge: hide down to their bottom.
          if (b.top < local.dy && b.bottom > local.dy) {
            cover = max(cover, r.localToGlobal(Offset(0, b.bottom)).dy - edge);
          }
        }
        return;
      }
      o.visitChildren(visit);
    }

    for (final key in _keys.values) {
      final box = key.currentContext?.findRenderObject();
      if (box is RenderBox && across(box)) visit(box);
    }
    // A bubble whose text is all hidden: its leftover lower edge is hidden too.
    void bubbles(RenderObject o) {
      if (o is RenderDecoratedBox && across(o)) {
        double? textBottom;
        void text(RenderObject t) {
          if (t is RenderParagraph || t is RenderEditable) {
            final r = t as RenderBox;
            if (r.attached && r.hasSize) {
              textBottom = max(textBottom ?? double.negativeInfinity, r.localToGlobal(Offset(0, r.size.height)).dy);
            }
            return;
          }
          t.visitChildren(text);
        }

        text(o);
        // (The text's box ends a few pixels below its last line's letters.)
        if (textBottom != null && textBottom! <= edge + cover + 8) {
          cover = max(cover, o.localToGlobal(Offset(0, o.size.height)).dy - edge);
        }
        return;
      }
      o.visitChildren(bubbles);
    }

    for (final key in _keys.values) {
      final box = key.currentContext?.findRenderObject();
      if (box is RenderBox && across(box)) bubbles(box);
    }
    _cover.value = cover;
  }

  /// The conversation's box on screen.
  RenderBox? _view() {
    final view = _scroll.hasClients ? _scroll.position.context.notificationContext?.findRenderObject() : null;
    return view is RenderBox && view.attached ? view : null;
  }

  /// Message [index]'s box, while it is built.
  RenderBox? _box(int index) {
    final box = _keys[index]?.currentContext?.findRenderObject();
    return box is RenderBox && box.attached ? box : null;
  }

  /// The open chat's bookmarks (the places of the messages marked as one), in order.
  List<int> _bookmarks() {
    final chat = ref.read(chatsProvider).open;
    if (chat == null) return const [];
    return [
      for (var i = 0; i < chat.messages.length; i++)
        if (chat.messages[i].bookmark) i,
    ];
  }

  /// Finds the bookmark being read (see [_bookmarkHere]).
  void _updateBookmark() {
    final view = _view();
    final bookmarks = _bookmarks();
    if (view == null || bookmarks.isEmpty) {
      _bookmarkHere.value = null;
      return;
    }
    final line = view.localToGlobal(Offset.zero).dy + view.size.height * 0.35;
    int? reached;
    for (final e in _keys.entries) {
      final box = _box(e.key);
      if (box != null && box.localToGlobal(Offset.zero).dy <= line && (reached == null || e.key > reached)) {
        reached = e.key;
      }
    }
    _bookmarkHere.value = reached == null ? null : bookmarks.where((c) => c <= reached!).lastOrNull;
  }

  /// The place of a quoted row in its reply, as the hover provider has it; null when the row does not know it.
  static ({int node, int from, int to})? _placeOf(QuoteRow? row) =>
      row?.node == null || row?.from == null || row?.to == null ? null : (node: row!.node!, from: row.from!, to: row.to!);

  /// Slides to the quoted passage of [row] in its reply (when that reply is shown).
  void _toQuote(QuoteRow row) {
    final messages = ref.read(chatsProvider).open?.messages ?? const <ChatMessage>[];
    final index = messages.indexWhere((m) => m.node != null && m.node == row.node);
    if (index >= 0) unawaited(_skid(index, SearchQuery.parse(''), at: row.from));
  }

  /// Slides to bookmark [index], and lights it up for a moment.
  Future<void> _toBookmark(int index) async {
    await _skid(index, SearchQuery.parse(''));
    if (!mounted) return;
    setState(() => _flashing = index);
    _flashOff?.cancel();
    _flashOff = Timer(const Duration(milliseconds: 900), () {
      if (mounted) setState(() => _flashing = null);
    });
  }

  /// Alt+Shift+↓ ([step] 1): the next bookmark below the one being read (the first, above it). Alt+Shift+↑ (-1): the
  /// start of the bookmark being read when it is above the view, else the one before.
  void _stepBookmark(int step) {
    final bookmarks = _bookmarks();
    if (bookmarks.isEmpty) return;
    _updateBookmark();
    final here = _bookmarkHere.value;
    int? to;
    if (step > 0) {
      to = bookmarks.where((c) => here == null || c > here).firstOrNull;
    } else if (here != null) {
      final box = _box(here);
      final view = _view();
      final above =
          box == null || view == null || box.localToGlobal(Offset.zero).dy < view.localToGlobal(Offset.zero).dy - 4;
      to = above ? here : bookmarks.where((c) => c < here).lastOrNull;
    }
    if (to != null) _toBookmark(to);
  }

  /// A chat just opened: to its end (the list knows its full length only once the last messages are built, so it
  /// jumps until it stays there), then shown.
  Future<void> _toEnd(String chatId) async {
    final jump = _jump;
    for (var frames = 0; frames < 20; frames++) {
      if (!mounted || _keysChat != chatId) return;
      // Something else moved the page (a search match): it decides where the chat shows.
      if (jump != _jump || ref.read(findProvider)?.chatId == chatId) break;
      if (_scroll.hasClients) {
        final p = _scroll.position;
        if (p.pixels == p.maxScrollExtent) break;
        _jumpTo(p.maxScrollExtent);
      }
      await WidgetsBinding.instance.endOfFrame;
    }
    if (mounted && _opening && _keysChat == chatId) setState(() => _opening = false);
  }

  /// The "↓" button: slides to the end and follows the reply again.
  void _toNewest() {
    _slide(++_jump, () => _scroll.position.maxScrollExtent);
    _follow.resume();
  }

  /// Slides the page to [target] (asked again every frame, as it can change while the page moves): it skips most
  /// of a long way at once, then slides the last stretch in and brakes to a stop, so the messages in between are
  /// never scrolled past. A wheel, touchpad or click on the conversation stops it.
  void _slide(int jump, double Function() target) {
    _slider?.dispose();
    _slider = null;
    if (!_scroll.hasClients) return;
    double place() {
      final p = _scroll.position;
      return target().clamp(p.minScrollExtent, p.maxScrollExtent).toDouble();
    }

    const stretch = 160.0;
    final from = _scroll.position.pixels;
    final to = place();
    final start = (from - to).abs() <= stretch ? from : to + (from > to ? stretch : -stretch);
    _jumpTo(start);
    const duration = 250;
    _slider = createTicker((elapsed) {
      if (!mounted || jump != _jump || !_scroll.hasClients) return _slider?.stop();
      final t = min(1.0, elapsed.inMilliseconds / duration);
      _jumpTo(start + (place() - start) * Curves.easeOutQuart.transform(t));
      if (t == 1) _slider?.stop();
    })..start();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final chat = ref.watch(chatsProvider.select((s) => s.open));
    // An opened chat whose messages are still on their way from the database (a moment): an empty page.
    final loading = ref.watch(chatsProvider.select((s) => s.openId != null && s.open == null));
    final messages = chat?.messages ?? const <ChatMessage>[];
    // Where the reply being written sits in this chat (empty when none is written here).
    final replyingPath = ref.watch(chatsProvider
        .select((s) => s.replyingId != null && s.replyingId == s.openId ? s.replyingPath : const <ReplyPlace>[]));
    // The reply is on screen when the chat shows its version; the user may have flipped to another meanwhile.
    final writingShown = replyingPath.isNotEmpty && messages.lastOrNull?.node == replyingPath.last.node;
    final loadingModel = ref.watch(chatsProvider.select((s) => s.loadingModel));
    // The live block's own values: they change while no word arrives (the reading percent, a step running, a question,
    // compacting, a try again), so the page is drawn again for them too.
    ref.watch(chatsProvider.select((s) => (
          s.turnSteps,
          s.earlierSteps,
          s.answerStartedAt,
          s.toolDraft,
          s.readPercent,
          s.waitingQuestion,
          s.compacting,
          s.compactReading,
          s.idleCompacting,
          s.retrying,
          s.replyStartedAt,
          s.wordsSince,
          s.draftSince,
          s.loadingSince,
        )));
    final model = ref.watch(shownModelProvider);
    final firstMessage = !ref.watch(firstRunProvider.select((f) => f.firstMessageSent));
    // Why Edit and Regenerate cannot be pressed now, in the words of the Send button's tooltip.
    final benchmarking = ref.watch(benchmarkProvider.select((s) => s.running));
    final hosting = ref.watch(serveProvider.select((s) => s.busy));
    final settingUp = ref.watch(settingUpProvider);
    final blocked =
        ref.watch(
          chatsProvider.select((s) => _sendBlock(s, benchmarking, hosting: hosting, settingUp: settingUp)),
        ) ??
        (model == null ? noModelText : null) ??
        (chat != null && ref.watch(chatStoreProvider).legacyChats.contains(chat.id)
            ? 'This chat is read-only until it can be converted.'
            : null);
    final latestReply = messages.lastIndexWhere((m) => m.role == Role.assistant);
    final motion = ref.watch(motionProvider);
    final found = ref.watch(findProvider);
    final find = found != null && found.chatId == chat?.id ? found : null;
    final matches = find == null ? const <int>[] : matchingMessages(chat!, find.query);
    // The passage of a reply that a row of the message box (or of a sent message) is pointed at.
    final hovered = ref.watch(quoteHoverProvider);

    if (chat?.id != _keysChat) {
      _keys.clear();
      _open.clear();
      _arrows.clear();
      _keysChat = chat?.id;
      _follow.reset();
      _slider?.stop();
      // A chat opened (not from the search results, which jump to the match): at its end.
      if (chat != null && find == null && messages.isNotEmpty) {
        _opening = true;
        final id = chat.id;
        WidgetsBinding.instance.addPostFrameCallback((_) => _toEnd(id));
      } else {
        _opening = false;
      }
    }

    // Back in the window with this chat on screen: its dot (a reply that ended while the window was away) is seen.
    ref.listen(windowFocusedProvider, (_, focused) {
      final openId = ref.read(chatsProvider).openId;
      if (focused && openId != null) ref.read(notificationsProvider.notifier).clearFor(openId);
    });
    // Jump to the match each time one is chosen (a result clicked, even the same one again, or the bar's arrows).
    ref.listen(findProvider, (before, now) {
      // Stepping to the next or previous match in the same chat skids in; a chat just opened jumps.
      final step = before != null && now != null && before.chatId == now.chatId;
      if (now != null) {
        WidgetsBinding.instance.addPostFrameCallback(
          (_) => step ? _skid(now.messageIndex, now.query) : _reveal(now.messageIndex, now.query),
        );
      }
    });
    // A message sent: followed if the user is at the bottom (asked before the page grows with it).
    ref.listen(chatsProvider.select((s) => s.replyingId), (_, id) {
      if (id != null && id == ref.read(chatsProvider).openId) _follow.sent();
    });
    // While a reply is written, the page follows its end if the user is at the bottom; otherwise it stays put.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _follow.replying = writingShown;
      _follow.changed();
      _updateCover();
      _updateBookmark();
    });

    // The model is sent the images of a message (only then does a reply first read them).
    final imagesSent = model != null && ref.watch(imageSupportProvider(model.file.id)).value == ImageSupport.ready;
    final mark = TextStyle(fontWeight: FontWeight.w600, backgroundColor: c.text.withValues(alpha: 0.12));
    final markHere = TextStyle(fontWeight: FontWeight.w600, backgroundColor: c.text.withValues(alpha: 0.28));

    final chatsNow = ref.read(chatsProvider);
    // Steering messages sent into the reply being written here and not read yet: shown in the chat after it, faded
    // until the model reads them (then they are messages of the chat like any other).
    final steeringHere = ref.watch(
      chatsProvider.select((s) => s.replyingId != null && s.replyingId == s.openId ? s.pendingSteering : const <String>[]),
    );
    // (the first ones the model has taken already: no longer faded)
    final steeringTaken = ref.watch(chatsProvider.select((s) => s.takenSteering));

    // Earlier segments of a finished turn that has steps sit above its done block, softer.
    final mutedNodes = <int>{};
    if (chat != null) {
      var groupStart = 0;
      for (var i = 0; i <= messages.length; i++) {
        if (i == messages.length || messages[i].role == Role.user) {
          final group = [
            for (final m in messages.sublist(groupStart, i))
              if (m.role == Role.assistant && m.node != null) m,
          ];
          if (group.isNotEmpty && chat.turnSteps.containsKey(group.last.node)) {
            for (final m in group.sublist(0, group.length - 1)) {
              mutedNodes.add(m.node!);
            }
          }
          groupStart = i;
        }
      }
    }
    // The step block's open window caps at 40% of the list height (at most 240, at least 80).
    final stepCap = (MediaQuery.of(context).size.height * 0.4).clamp(80.0, 240.0);

    // Where each `!` run's plain row goes: after the message it follows (before the first when
    // it follows none; after the shown message at or past its place otherwise).
    final bashRowsAt = <int, List<BashRun>>{};
    for (final run in chat?.bashRuns ?? const <BashRun>[]) {
      final at = run.placeNode == null
          ? -1
          : messages.indexWhere((m) => m.node != null && m.node! >= run.placeNode!);
      (bashRowsAt[at < 0 && run.placeNode != null ? messages.length - 1 : at] ??= []).add(run);
    }
    // Where each note line goes: after the message it follows (before the first when it
    // follows none), like the `!` rows.
    final notesAt = <int, List<ChatFileNote>>{};
    for (final note in chat?.notes ?? const <ChatFileNote>[]) {
      final at = note.afterNode == null
          ? -1
          : messages.indexWhere((m) => m.node != null && m.node! >= note.afterNode!);
      (notesAt[at < 0 && note.afterNode != null ? messages.length - 1 : at] ??= []).add(note);
    }

    Widget message(int index) {
      final message = messages[index];
      if (mutedNodes.contains(message.node) && isBlankSegment(message)) return const SizedBox.shrink();
      // An earlier round of a reply with no text: its thinking and steps are in the reply's one block below.
      if (message.text.isEmpty && midReply(messages, index)) return const SizedBox.shrink();
      final place = replyPlaceOf(messages, index);
      final last = index == messages.length - 1;
      final live = last && writingShown;
      // The turn's own user message (the snapshot/undo anchor) and the step-detail builder:
      // changes are addressed by each step's tool call id, never by order.
      int? turnUserNode;
      if (message.role == Role.assistant) {
        for (var j = index - 1; j >= 0; j--) {
          if (messages[j].role == Role.user) {
            turnUserNode = messages[j].node;
            break;
          }
        }
      }
      // An answer of the running reply above a message sent into it: its steps are not in the chat's file view yet.
      final earlier = !live && writingShown ? chatsNow.earlierSteps[message.node] : null;
      final turnList = live ? chatsNow.turnSteps : earlier ?? chat?.turnSteps[message.node];
      Widget Function(StepData)? stepDetailBuilder;
      if (chat != null && turnUserNode != null && turnList != null) {
        final userNode = turnUserNode;
        final chatIdOfTurn = chat.id;
        stepDetailBuilder = (s) {
          final notifier = ref.read(chatsProvider.notifier);
          return StepChangesView(
            key: ValueKey('step-changes-${s.callId}'),
            step: s,
            fetchChanges: s.running ? null : () => notifier.stepChanges(chatIdOfTurn, userNode, s.callId),
            onUndo: (path) => notifier.undoStepFile(chatIdOfTurn, userNode, s.callId, path),
            loadSpilled: notifier.readSpilledOutput,
          );
        };
      }
      final bubble = Center(
        key: _keys.putIfAbsent(index, GlobalKey.new),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 24),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: ChatPage.contentWidth),
            child: _MessageWithActions(
              message: message,
              index: index,
              // (The reply being written gets its buttons once it is done.)
              actions: !live,
              // The latest reply keeps its buttons on show; the others show them under the pointer.
              always: index == latestReply,
              // A reply's bookmark button bookmarks the message it answers (the one jumped to).
              bookmarked: _answers(messages, index)?.bookmark,
              onBookmark: () => ref.read(chatsProvider.notifier).toggleBookmark((place ?? index) - 1),
              blocked: blocked,
              onRewind: message.role == Role.user && message.node != null ? () => unawaited(_rewind(index)) : null,
              onSavePrompt: message.role == Role.user
                  ? () async {
                      final name = await ref.read(chatsProvider.notifier).saveAsPrompt(message.text);
                      if (name != null && context.mounted) {
                        ScaffoldMessenger.of(context).showSnackBar(
                          SnackBar(content: Text('Saved as prompt: /skill:$name')),
                        );
                      }
                    }
                  : null,
              child: _Message(
                message,
                chatId: chat!.id,
                index: index,
                dataDir: attachmentsDirIn(ref.read(foldersProvider).chats),
                marks: find != null && matches.contains(index)
                    ? highlightsIn(message, find.query)
                    : hovered != null && hovered.node == message.node
                    ? [(start: hovered.from, end: hovered.to)]
                    : const [],
                markStyle: find?.messageIndex == index ? markHere : mark,
                lastReply: last && message.role == Role.assistant,
                live: live,
                loading: live ? loadingModel : null,
                readingImage: live && imagesSent && index > 0 && messages[index - 1].attachments.any((a) => a.sendsImages),
                motion: motion,
                open: _open.contains(index),
                onToggle: () => _toggle(index),
                arrowKey: _arrows.putIfAbsent(index, GlobalKey.new),
                flash: _flashing == index,
                // An earlier round of a reply (the model went on after a step) has no block of its own: the reply's
                // one block, with all its thinking and steps, sits above its final answer.
                midReply: !live && midReply(messages, index),
                blockNode: blockKeyOf(messages, index, chat.turnSteps),
                firstBlock: blockOrdinalOf(messages, index, chat.turnSteps) == 0,
                // A reply breaks only where the model wrote an answer: each answer has the block of the work before it.
                steps: live
                    ? null
                    : (chat.turnSteps[message.node] ??
                        (message.role == Role.assistant && message.thinking.isNotEmpty
                            ? _thinkingOnlySteps(message)
                            : null)),
                liveSteps: live ? chatsNow.turnSteps : earlier,
                mutedUpdate: mutedNodes.contains(message.node),
                waitingQuestion: live ? chatsNow.waitingQuestion : null,
                toolDraft: live ? chatsNow.toolDraft : null,
                promptPercent: live && chatsNow.promptProgress != null ? chatsNow.readPercent : null,
                compacting: live && chatsNow.compactingHere && !chatsNow.compactReading,
                retrying: live ? chatsNow.retrying : null,
                startedAt: live ? chatsNow.answerStartedAt ?? chatsNow.replyStartedAt : null,
                wordsSince: live ? chatsNow.wordsSince : null,
                draftSince: live ? chatsNow.draftSince : null,
                heldAt: live ? chatsNow.loadingSince : null,
                stepMaxHeight: stepCap,
                stepDetailBuilder: stepDetailBuilder,
                linkBasePath: ref.read(chatsProvider.notifier).cwdOf(chat.id),
                onRowHover: (row) => ref.read(quoteHoverProvider.notifier).set(_placeOf(row)),
                onRowTap: _toQuote,
                onQuote: (selected, from, to) {
                  final key = shownDraftKey(ref.read(chatsProvider));
                  ref.read(chatLinesProvider.notifier).used('quote');
                  ref.read(draftRowsProvider.notifier).add(
                    key,
                    QuoteRow(
                      quote: selected.trimRight(),
                      source: quoteSource(
                        selected,
                        message.text,
                        index > 0 && messages[index - 1].role == Role.user ? messages[index - 1].text : null,
                        from: from,
                        to: to,
                      ),
                      node: message.node,
                      from: from,
                      to: to,
                    ),
                  );
                },
              ),
            ),
          ),
        ),
      );
      final rows = [
        if (index == 0) ...?bashRowsAt[-1],
        ...?bashRowsAt[index],
      ];
      final noteRows = [
        if (index == 0) ...?notesAt[-1],
        ...?notesAt[index],
      ];
      final unread = index == messages.length - 1 ? steeringHere : const <String>[];
      final compacting = index == messages.length - 1 && !writingShown && chatsNow.idleCompacting?.chatId == chat.id
          ? chatsNow.idleCompacting
          : null;
      if (rows.isEmpty && noteRows.isEmpty && unread.isEmpty && compacting == null) return bubble;
      return Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          bubble,
          for (var i = 0; i < unread.length; i++)
            Center(
              key: Key('unread-steering-$i'),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(24, 16, 24, 0),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: ChatPage.contentWidth),
                  child: Opacity(
                    opacity: i < steeringTaken ? 1 : 0.5,
                    child: _Message(
                      ChatMessage(Role.user, unread[i]),
                      chatId: chat.id,
                      index: -1,
                      dataDir: attachmentsDirIn(ref.read(foldersProvider).chats),
                    ),
                  ),
                ),
              ),
            ),
          for (final run in rows)
            Center(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(24, 8, 24, 0),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: ChatPage.contentWidth),
                  child: _BashRunRow(run: run),
                ),
              ),
            ),
          for (final note in noteRows)
            Center(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(24, 8, 24, 0),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: ChatPage.contentWidth),
                  child: note.compacted
                      ? Row(
                          key: const Key('compacted-line'),
                          children: [
                            Expanded(child: Divider(height: 1, color: c.border)),
                            Padding(
                              padding: const EdgeInsets.symmetric(horizontal: 12),
                              child: Text(note.text, style: TextStyle(fontSize: FontSizes.small, color: c.textMuted)),
                            ),
                            Expanded(child: Divider(height: 1, color: c.border)),
                          ],
                        )
                      : Text(
                          note.text,
                          key: const Key('chat-note'),
                          style: TextStyle(fontSize: FontSizes.ui, height: 1.5, color: c.textMuted),
                        ),
                ),
              ),
            ),
          // Compact now with nothing replying: the line a reply has at its end.
          if (compacting != null)
            Center(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(24, 8, 24, 0),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: ChatPage.contentWidth),
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: StepBlock(
                      key: const Key('idle-compacting'),
                      chatId: chat.id,
                      index: -1,
                      steps: const [],
                      live: true,
                      startedAt: compacting.since,
                      loadingModel: chatsNow.loadingModel,
                      compacting: chatsNow.loadingModel == null && !chatsNow.compactReading,
                      promptPercent: chatsNow.promptProgress == null ? null : chatsNow.readPercent,
                    ),
                  ),
                ),
              ),
            ),
        ],
      );
    }

    // A wheel, touchpad or click on the conversation stops a slide: the user takes over.
    void handsOn() => _slider?.stop();
    final page = Column(
      children: [
        Expanded(
          child: Stack(
            children: [
              Positioned.fill(
                child: Listener(
                  onPointerDown: (_) => handsOn(),
                  onPointerSignal: (_) => handsOn(),
                  onPointerPanZoomStart: (_) => handsOn(),
                  child: loading
                      ? const SizedBox.shrink()
                      : messages.isEmpty
                      ? Stack(
                          alignment: Alignment.center,
                          children: [
                            // Dark 3: the logo, large and barely there, behind it.
                            if (c.slashes)
                              IgnorePointer(
                                child: Opacity(
                                  opacity: c.isLight ? 0.05 : 0.035,
                                  child: Image.asset(
                                    c.isLight ? 'assets/logo/mark-light.png' : 'assets/logo/mark-dark.png',
                                    width: 420,
                                  ),
                                ),
                              ),
                            Text(
                              model == null ? noModelText : (firstMessage ? sendToLoad(model) : 'Start a new chat'),
                              style: TextStyle(fontSize: FontSizes.page, fontWeight: FontWeight.w500, color: c.text),
                            ),
                          ],
                        )
                      : Stack(
                          children: [
                            NotificationListener<Notification>(
                              onNotification: (n) {
                                final m = switch (n) {
                                  ScrollUpdateNotification(:final metrics, depth: 0) => metrics,
                                  ScrollMetricsNotification(:final metrics, depth: 0) => metrics,
                                  _ => null,
                                };
                                if (m != null) {
                                  _scrolled.value = m.pixels > m.minScrollExtent + 1;
                                  if (n is ScrollUpdateNotification && (n.scrollDelta ?? 0) != 0) {
                                    _moving.value = true;
                                    _still?.cancel();
                                    _still = Timer(const Duration(milliseconds: 150), () {
                                      if (!mounted) return;
                                      _updateCover();
                                      _moving.value = false;
                                    });
                                  }
                                  _updateCover();
                                  _updateBookmark();
                                }
                                return _follow.handle(n);
                              },
                              child: Opacity(
                                opacity: _opening ? 0 : 1,
                                child: _follow.scrollbar(
                                  context,
                                  // Keyed by chat, so every chat starts afresh.
                                  ListView.builder(
                                    key: ValueKey(chat!.id),
                                    controller: _scroll,
                                    physics: _follow.physics,
                                    // Below: room for the new line of a reply being written, where it shows until
                                    // the page has moved up by it.
                                    padding: const EdgeInsets.only(top: _room, bottom: _bottomRoom),
                                    itemCount: messages.length,
                                    itemBuilder: (context, i) => message(i),
                                  ),
                                ),
                              ),
                            ),
                            // At the top row: moving, a soft edge; still, a line left cut there is hidden whole.
                            Positioned(
                              left: 0,
                              right: 0,
                              top: 0,
                              child: IgnorePointer(
                                child: ListenableBuilder(
                                  listenable: Listenable.merge([_cover, _moving]),
                                  builder: (context, _) =>
                                      _TopCover(cover: _cover.value, moving: _moving.value, color: c.page),
                                ),
                              ),
                            ),
                            // Scrolled: a very light, short shadow just under the top row.
                            Positioned(
                              left: 0,
                              right: 0,
                              top: 0,
                              height: 4,
                              child: IgnorePointer(
                                child: ValueListenableBuilder<bool>(
                                  valueListenable: _scrolled,
                                  builder: (context, scrolled, _) => AnimatedOpacity(
                                    key: const Key('top-shadow'),
                                    opacity: scrolled ? 1 : 0,
                                    duration: const Duration(milliseconds: 150),
                                    child: DecoratedBox(
                                      decoration: BoxDecoration(
                                        gradient: LinearGradient(
                                          begin: Alignment.topCenter,
                                          end: Alignment.bottomCenter,
                                          colors: [
                                            c.shadow.withValues(alpha: c.shadow.a * 0.1),
                                            c.shadow.withValues(alpha: 0),
                                          ],
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                            // "↓": there is text below that the page is not following.
                            Positioned(
                              left: 0,
                              right: 0,
                              bottom: 8,
                              child: Center(
                                child: ValueListenableBuilder<bool>(
                                  valueListenable: _follow.below,
                                  builder: (context, below, _) => IgnorePointer(
                                    ignoring: !below,
                                    child: AnimatedOpacity(
                                      opacity: below ? 1 : 0,
                                      duration: const Duration(milliseconds: 150),
                                      child: AppIconButton(
                                        key: const Key('jump-newest'),
                                        tooltip: 'Jump to newest',
                                        icon: Icons.arrow_downward,
                                        look: IconButtonLook.outlined,
                                        round: true,
                                        onTap: _toNewest,
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                            // The bookmarks: dashes at the right edge, a card with their names on hover.
                            if (messages.any((m) => m.bookmark))
                              Positioned(
                                // (Clear of the scroll bar.)
                                right: 16,
                                top: 12,
                                bottom: 12,
                                child: Center(
                                  child: ValueListenableBuilder<int?>(
                                    valueListenable: _bookmarkHere,
                                    builder: (context, here, _) => _BookmarkRail(
                                      bookmarks: [
                                        for (var i = 0; i < messages.length; i++)
                                          if (messages[i].bookmark) (index: i, title: messages[i].text),
                                      ],
                                      here: here,
                                      onJump: _toBookmark,
                                    ),
                                  ),
                                ),
                              ),
                          ],
                        ),
                ),
              ),
              // Our message to everyone or the one-time star card, above the message box at the right.
              const Positioned(right: 24, bottom: 16, child: CornerCards(star: true)),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(24, 0, 24, 0),
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: ChatPage.contentWidth),
              // The lines take the room under the box that was empty, so the box stays where it was.
              child: const Column(mainAxisSize: MainAxisSize.min, children: [JobsNoticeBar(), _MessageBox(), ChatLineStrip()]),
            ),
          ),
        ),
      ],
    );
    // Files dropped anywhere on the page are attached to the message (Windows, Linux and macOS alike).
    return DropTarget(onDragDone: (drop) => attachToMessageBox([for (final f in drop.files) f.path]), child: page);
  }

  /// Opens a long sent message, or folds it. Folding a message whose top is above the view keeps its arrow where it
  /// was clicked (the page moves with the folding), so the reader stays at the same place.
  /// The open chat's Rewind on its sent message at [index]: asked first (with the files' checkbox when files changed
  /// after it), then the message goes back into the message box.
  Future<void> _rewind(int index) async {
    final notifier = ref.read(chatsProvider.notifier);
    final chat = ref.read(chatsProvider).open;
    final node = chat == null || index >= chat.messages.length ? null : chat.messages[index].node;
    if (chat == null || node == null) return;
    final changed = await notifier.filesChangedSinceNode(chat.id, node);
    if (!mounted) return;
    final undoFiles = await showRewindDialog(context, filesChanged: changed);
    if (undoFiles == null || !mounted) return;
    final outcome = await notifier.rewind(index, undoFiles: undoFiles, filesKept: changed && !undoFiles);
    if (!mounted) return;
    if (outcome.putBackFailed) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text(putFilesBackFailedText)));
      return;
    }
    if (outcome.left.isNotEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(leftInFolderText(outcome.left)),
        duration: const Duration(seconds: 8),
      ));
    }
    final message = outcome.message;
    // (after the frame: the box has switched to the rewound chat's draft by then)
    if (message != null) WidgetsBinding.instance.addPostFrameCallback((_) => putIntoMessageBox(message));
  }

  void _toggle(int index) {
    if (!_open.contains(index)) return setState(() => _open.add(index));
    double? arrowY() {
      final box = _arrows[index]?.currentContext?.findRenderObject();
      return box is RenderBox && box.attached ? box.localToGlobal(Offset.zero).dy : null;
    }

    final view = _view();
    final top = _box(index)?.localToGlobal(Offset.zero).dy;
    final at = arrowY();
    setState(() => _open.remove(index));
    if (view == null || top == null || at == null || top >= view.localToGlobal(Offset.zero).dy) return;
    _holder?.dispose();
    _holder = createTicker((elapsed) {
      final now = arrowY();
      if (!mounted || now == null || !_scroll.hasClients || elapsed > const Duration(milliseconds: 400)) {
        return _holder?.stop();
      }
      final p = _scroll.position;
      if ((now - at).abs() > 0.1) _jumpTo((p.pixels + now - at).clamp(p.minScrollExtent, p.maxScrollExtent));
    })..start();
  }

  /// Scrolls until message [index] is built, then puts the line with its match about a third of the way down.
  Future<void> _reveal(int index, SearchQuery query) async {
    final jump = ++_jump;
    _slider?.stop();
    _follow.stop();
    // A chat just opened from the results: wait (up to about 2 s) for its messages to arrive and show.
    for (var frames = 0; frames < 120 && _keys.isEmpty; frames++) {
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted || jump != _jump) return;
    }
    if (_opening) setState(() => _opening = false);
    for (var tries = 0; tries < 40; tries++) {
      if (!mounted || jump != _jump || !_scroll.hasClients) return;
      if (await _openFor(index, query)) continue;
      if (_exactOffset(index, query) case final to?) {
        _jumpTo(to);
        _follow.changed();
        return;
      }
      // Not built yet: jump to where it probably is, and look again.
      final to = _guessOffset(index);
      if (to == null || to == _scroll.position.pixels) return;
      _jumpTo(to);
      await WidgetsBinding.instance.endOfFrame;
    }
  }

  /// Skids to the line with match [index] (the bar's arrows), see [_slide]; a match nearby slides in from where
  /// the list is.
  Future<void> _skid(int index, SearchQuery query, {int? at}) async {
    final jump = ++_jump;
    _slider?.stop();
    _follow.stop();
    if (!_scroll.hasClients) return;
    final from = _scroll.position.pixels;
    // Its exact place, once the message is built: until then, jump to where it probably is and look again.
    var exact = _exactOffset(index, query, at: at);
    for (var tries = 0; exact == null && tries < 40; tries++) {
      final guess = _guessOffset(index);
      if (guess == null || guess == _scroll.position.pixels) return;
      _jumpTo(guess);
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted || jump != _jump || !_scroll.hasClients) return;
      exact = _exactOffset(index, query, at: at);
    }
    if (exact == null) return;
    if (await _openFor(index, query)) {
      if (!mounted || jump != _jump || !_scroll.hasClients) return;
      exact = _exactOffset(index, query, at: at) ?? exact;
    }
    // The slide starts from where the list was, not from the guesses on the way.
    _jumpTo(from);
    final last = exact;
    _slide(jump, () => _exactOffset(index, query, at: at) ?? last);
  }

  /// A match in the folded part of a long sent message: opens it, and waits until it has grown, so the match's
  /// place can be found. False when there was nothing to open (or the message is not built yet).
  Future<bool> _openFor(int index, SearchQuery query) async {
    final chat = ref.read(chatsProvider).open;
    final item = _box(index);
    if (item == null || chat == null || index >= chat.messages.length || _open.contains(index)) return false;
    if (chat.messages[index].role != Role.user) return false;
    final match = bestMatch(chat.messages[index], query);
    RenderEditable? text;
    void visit(RenderObject o) {
      if (text != null) return;
      if (o is RenderEditable) {
        text = o;
      } else {
        o.visitChildren(visit);
      }
    }

    visit(item);
    if (text == null || match == null) return false;
    final bottom = text!.getLocalRectForCaret(TextPosition(offset: match.end)).bottom;
    if (bottom <= text!.preferredLineHeight * FoldedText.lines + 0.5) return false;
    setState(() => _open.add(index));
    await Future<void>.delayed(const Duration(milliseconds: 250));
    return true;
  }

  /// Where the list must be scrolled to put message [index]'s match a third of the way down (the place [at] of its
  /// text when that is given, instead of the match); null while that message is not built.
  double? _exactOffset(int index, SearchQuery query, {int? at}) {
    final item = _box(index);
    final chat = ref.read(chatsProvider).open;
    if (item == null || chat == null || index >= chat.messages.length) return null;
    final match = bestMatch(chat.messages[index], query);
    // The message's text, to find where the matching line is inside a long message.
    RenderEditable? text;
    void visit(RenderObject o) {
      if (text != null) return;
      if (o is RenderEditable) {
        text = o;
      } else {
        o.visitChildren(visit);
      }
    }

    visit(item);
    final view = _view();
    if (view == null) return null;
    // Where the matching line is on screen now, and how far the page must move to put it a third of the way down.
    final start = at ?? match?.start;
    final line = (start == null ? null : markdownOffsetTop(item, start)) ??
        (text != null && start != null
            ? text!.localToGlobal(text!.getLocalRectForCaret(TextPosition(offset: start)).topLeft).dy
            : item.localToGlobal(Offset.zero).dy);
    final want = view.localToGlobal(Offset.zero).dy + view.size.height * 0.35;
    final position = _scroll.position;
    return (position.pixels + line - want).clamp(position.minScrollExtent, position.maxScrollExtent).toDouble();
  }

  /// Where message [index] probably is, from the heights of the messages that are built; null when none is.
  double? _guessOffset(int index) {
    final built = [
      for (final e in _keys.entries)
        if (e.value.currentContext?.findRenderObject() case final RenderBox box when box.attached)
          (e.key, box.size.height),
    ];
    if (built.isEmpty) return null;
    final lowest = built.map((b) => b.$1).reduce(min);
    final highest = built.map((b) => b.$1).reduce(max);
    final average = built.map((b) => b.$2).reduce((a, b) => a + b) / built.length;
    final position = _scroll.position;
    // A smaller offset shows older messages.
    final distance = index < lowest ? -(lowest - index) * average : (index > highest ? (index - highest) * average : 0);
    return (position.pixels + distance).clamp(position.minScrollExtent, position.maxScrollExtent).toDouble();
  }
}

/// The edge under the window's top row. While the page moves, the text goes under it naturally, softened by a
/// short fade so letters are not sharply cut. A moment after it stops, a line left partly under it (and a bubble
/// whose text is all under it) fades out over a tenth of a second ([cover] tall), so at rest only whole lines show.
class _TopCover extends StatelessWidget {
  const _TopCover({required this.cover, required this.moving, required this.color});

  final double cover;
  final bool moving;
  final Color color;

  static const _fade = Duration(milliseconds: 100);

  Widget _gradient(double height) => Container(
    height: height,
    decoration: BoxDecoration(
      gradient: LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [color, color.withValues(alpha: 0)],
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    return Stack(
      key: const Key('top-cover'),
      children: [
        const SizedBox(width: double.infinity),
        AnimatedOpacity(opacity: moving ? 1 : 0, duration: _fade, child: _gradient(10)),
        if (cover > 0)
          AnimatedOpacity(
            opacity: moving ? 0 : 1,
            duration: _fade,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(height: cover, color: color),
                _gradient(3),
              ],
            ),
          ),
      ],
    );
  }
}

/// "2 of 4" with buttons to step through the matches and one to take the highlights off; it sits in the window's
/// top row while the open chat came from the search results.
class FindBar extends ConsumerWidget {
  const FindBar({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = context.colors;
    final state = ref.watch(findProvider);
    // (The open chat, which changes with every piece of a reply, is watched only while a find is on.)
    if (state == null) return const SizedBox.shrink();
    final chat = ref.watch(chatsProvider.select((s) => s.open));
    if (chat == null || state.chatId != chat.id) return const SizedBox.shrink();
    final matches = matchingMessages(chat, state.query);
    if (matches.isEmpty) return const SizedBox.shrink();
    final at = matches.indexOf(state.messageIndex) + 1;
    final of = matches.length;
    final find = ref.read(findProvider.notifier);
    Widget button(String key, IconData icon, String tooltip, VoidCallback onTap) => AppIconButton(
      key: Key(key),
      icon: icon,
      tooltip: tooltip,
      onTap: onTap,
      size: 28,
      radius: 6,
    );

    return Material(
      color: c.inputFill,
      shape: RoundedRectangleBorder(
        side: BorderSide(color: c.inputBorder),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 2, 2, 2),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              '$at of $of',
              key: const Key('find-count'),
              style: TextStyle(fontSize: FontSizes.ui, color: c.textSecondary),
            ),
            const SizedBox(width: 8),
            button('find-previous', Icons.keyboard_arrow_up, 'Previous match', () => find.move(-1)),
            button('find-next', Icons.keyboard_arrow_down, 'Next match', () => find.move(1)),
            button('find-close', Icons.close, 'Hide matches', find.close),
          ],
        ),
      ),
    );
  }
}

class _Message extends StatelessWidget {
  const _Message(
    this.message, {
    required this.chatId,
    required this.index,
    this.dataDir,
    this.marks = const [],
    this.markStyle,
    this.lastReply = false,
    this.live = false,
    this.loading,
    this.readingImage = false,
    this.motion = smoothMotion,
    this.open = false,
    this.onToggle,
    this.arrowKey,
    this.flash = false,
    this.steps,
    this.liveSteps,
    this.mutedUpdate = false,
    this.waitingQuestion,
    this.toolDraft,
    this.promptPercent,
    this.startedAt,
    this.wordsSince,
    this.draftSince,
    this.heldAt,
    this.compacting = false,
    this.retrying,
    this.midReply = false,
    this.blockNode,
    this.firstBlock = true,
    this.stepMaxHeight = 240,
    this.stepDetailBuilder,
    this.linkBasePath,
    this.onQuote,
    this.onRowHover,
    this.onRowTap,
  });

  final ChatMessage message;
  final Directory? dataDir;

  /// The chat the message is in and its place there (what its thinking block is remembered by).
  final String chatId;
  final int index;

  /// A bookmark just jumped to: its bubble lights up.
  final bool flash;

  /// A long sent message: opened to its full length, the arrow's action and key (lib/ui/folded_text.dart).
  final bool open;
  final VoidCallback? onToggle;
  final Key? arrowKey;

  /// The chat's last message is the AI's reply: it is shown with [LiveReply] (which shows it as usual once done).
  final bool lastReply;

  /// That reply is still being written.
  final bool live;

  /// The model being loaded for it, if one is.
  final String? loading;

  /// The reply answers a message with images, which the engine reads first.
  final bool readingImage;

  /// How it moves while written.
  final Motion motion;

  /// Search matches to highlight.
  final List<Span> marks;
  final TextStyle? markStyle;

  /// This finished turn's steps (its done block), when the chat file grouped any.
  final List<StepData>? steps;

  /// The live turn's accumulated steps, when this is the bubble being written.
  final List<StepData>? liveSteps;

  /// An earlier segment of a finished turn: shown above its block (it cannot be quoted).
  final bool mutedUpdate;

  /// What a waiting moment is asking right now; null when nothing waits.
  final String? waitingQuestion;

  /// The step the model is writing now, before it runs (the live block shows it).
  final ({String name, String argsJson})? toolDraft;

  /// Prompt-reading percent (0-100) while the prompt is being read.
  final double? promptPercent;

  /// When the reply being written started counting (see ChatsState.replyStartedAt).
  final DateTime? startedAt;

  /// Since when the words after its latest work, or the step after them, are being written (see ChatsState).
  final DateTime? wordsSince;
  final DateTime? draftSince;

  /// While the model loads: since when (the time shown stands still).
  final DateTime? heldAt;

  /// A compaction is running for this reply.
  final bool compacting;

  /// The reply is being tried again by itself (which try of how many).
  final ({int attempt, int max})? retrying;

  /// An earlier round of a reply: no block of its own (see [midReply]).
  final bool midReply;

  /// The number the reply's block is kept under: its first message's (see [replyFirstNode]).
  final int? blockNode;

  /// No earlier part of this reply has a block: the reply's time is this block's (one block for the whole reply).
  final bool firstBlock;

  /// The step block open window's height cap (40% of the list height, at most 240).
  final double stepMaxHeight;

  /// A step's expanded file changes, mounted in the step block's detail slot.
  final Widget Function(StepData step)? stepDetailBuilder;

  /// The chat's folder: relative links in this message resolve against it.
  final String? linkBasePath;

  /// Quotes a selection of this final answer ("Ask about this"); null: no quoting.
  final void Function(String selected, int? from, int? to)? onQuote;

  /// The pointer is over a quoted row of this sent message (the row), or left it (null); a row is clicked.
  final void Function(QuoteRow? row)? onRowHover;
  final void Function(QuoteRow row)? onRowTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    // A display-only line recorded in the chat file (a password fill):
    // muted, no bubble.
    if (message.note) {
      return Align(
        alignment: Alignment.centerLeft,
        child: Text(
          message.text,
          key: Key('password-entered-line-$index'),
          style: TextStyle(fontSize: FontSizes.ui, color: c.textMuted),
        ),
      );
    }
    // (A reply's earlier rounds read like its answer: same colour.)
    final style = TextStyle(fontSize: FontSizes.chat, height: 1.6, color: c.text);
    // The AI's replies are drawn from their markdown; the user's own messages stay plain text.
    // Only a finished, non-muted reply can be quoted (never thinking, steps or the live segments).
    final quoteEligible = message.role == Role.assistant && !live && !mutedUpdate && onQuote != null;
    final text = message.role == Role.assistant
        ? MarkdownView(
            onQuoteSelection: quoteEligible ? onQuote : null,
            text: message.text,
            style: style,
            marks: marks,
            markStyle: markStyle,
            linkBasePath: linkBasePath,
          )
        : marks.isEmpty
        ? SelectableText(message.text, style: style, contextMenuBuilder: _noMenu)
        : SelectableText.rich(
            TextSpan(style: style, children: markedSpans(message.text, marks, markStyle!)),
            contextMenuBuilder: _noMenu,
          );
    if (message.role == Role.assistant) {
      // A reply breaks only where the model wrote an answer: while it is written, each answer so far sits under
      // the closed block of the work before it, and the live block (what the model does now) is always the last
      // thing, under the answer being written too; finished, each answer is its own message with its block (see the
      // chat file's steps).
      final liveList = liveSteps;
      final segmented = liveList != null;
      final showLiveBlock = live && segmented;
      final closed = <({List<StepData> steps, String text})>[];
      var liveGroup = <StepData>[];
      var segAt = 0;
      if (segmented) {
        for (final s in liveList) {
          final at = s.textBefore.clamp(0, message.text.length);
          if (at > segAt) {
            closed.add((steps: liveGroup, text: message.text.substring(segAt, at)));
            liveGroup = [];
            segAt = at;
          }
          liveGroup.add(s);
        }
      }
      final currentSegment = message.text.substring(segAt);
      final firstKey = blockNode ?? message.node ?? index;
      final closedBlocks = closed.where((p) => p.steps.isNotEmpty).length;
      // Words are being written: the work before them is closed above them, and the live block is new, under them.
      final wordsLast = showLiveBlock && currentSegment.isNotEmpty;
      final liveOrdinal = closedBlocks + (wordsLast && liveGroup.isNotEmpty ? 1 : 0);
      Widget liveBlock() => StepBlock(
            key: ValueKey('block-$liveOrdinal'),
            chatId: chatId,
            // (By the message's number, so each version of a reply has its own block.)
            index: blockKey(firstKey, liveOrdinal)!,
            steps: wordsLast ? const [] : liveGroup,
            live: true,
            waitingQuestion: waitingQuestion,
            promptPercent: promptPercent,
            // (the reply's first block counts from Enter; one under words from those, or from the step being written
            // after them; any other from its own first step)
            startedAt: wordsLast
                ? (draftSince ?? wordsSince)
                : (closedBlocks == 0 ? startedAt : null),
            heldAt: heldAt,
            compacting: compacting,
            writing: wordsLast,
            drafting: toolDraft,
            loadingModel: loading,
            // (until the first token: the image is read, the vision file loaded with the first image)
            readingImage: readingImage && message.text.isEmpty && message.thinking.isEmpty,
            retrying: retrying,
            maxOpenHeight: stepMaxHeight,
            detailBuilder: stepDetailBuilder,
          );
      return Align(
        alignment: Alignment.centerLeft,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            if (segmented) ...[
              for (final (k, part) in closed.indexed) ...[
                if (part.steps.isNotEmpty)
                  StepBlock(
                    key: ValueKey('block-${closed.sublist(0, k).where((p) => p.steps.isNotEmpty).length}'),
                    chatId: chatId,
                    index: blockKey(firstKey, closed.sublist(0, k).where((p) => p.steps.isNotEmpty).length)!,
                    steps: part.steps,
                    live: false,
                    maxOpenHeight: stepMaxHeight,
                    detailBuilder: stepDetailBuilder,
                  ),
                if (part.text.isNotEmpty) MarkdownView(text: part.text, style: style, linkBasePath: linkBasePath),
              ],
              if (showLiveBlock && !wordsLast)
                liveBlock()
              else if (liveGroup.isNotEmpty)
                StepBlock(
                  key: ValueKey('block-$closedBlocks'),
                  chatId: chatId,
                  index: blockKey(firstKey, closedBlocks)!,
                  steps: liveGroup,
                  live: false,
                  maxOpenHeight: stepMaxHeight,
                  detailBuilder: stepDetailBuilder,
                )
              // (words with no work before them: the time until the first one, as the finished reply has its time there)
              else if (wordsLast && closed.isEmpty && wordsSince != null && startedAt != null)
                StepBlock(
                  key: const ValueKey('block-before-words'),
                  chatId: chatId,
                  index: blockKey(firstKey, 999)!,
                  steps: const [],
                  live: false,
                  workedMillis: max(0, wordsSince!.difference(startedAt!).inMilliseconds).toDouble(),
                  maxOpenHeight: stepMaxHeight,
                ),
            ] else if ((steps != null && steps!.isNotEmpty) ||
                (!midReply && firstBlock && message.stats?.workedMillis != null))
              // A done line for the work before each answer ("Worked for 3 s", or "Paused after" for a paused
              // reply): the whole reply's time when it is the reply's one block, else its own steps' time.
              StepBlock(
                chatId: chatId,
                index: blockNode ?? message.node ?? index,
                steps: steps ?? const [],
                live: false,
                paused: message.stopped && !midReply,
                workedMillis: !midReply && firstBlock ? message.stats?.workedMillis : null,
                maxOpenHeight: stepMaxHeight,
                detailBuilder: stepDetailBuilder,
              ),
            // A reply paused before its answer (while the chat was read, or while it thought) has none to show.
            if (message.stopped && message.text.isEmpty && !live)
              Text('Paused', key: const Key('reply-stopped'), style: TextStyle(fontSize: FontSizes.ui, color: c.textMuted))
            else if (lastReply)
              // (By the message's number: another version of the reply is another view, not a continuation.)
              LiveReply(
                  key: ValueKey(message.node),
                  text: showLiveBlock ? currentSegment : message.text,
                  live: live,
                  style: style,
                  done: showLiveBlock
                      ? MarkdownView(text: currentSegment, style: style, linkBasePath: linkBasePath)
                      : text,
                  motion: motion)
            // (The inner `if` is spread in its own list: a bare nested `if` would take the `else` below and
            // draw nothing for every finished reply but the newest.)
            else if (segmented) ...[
              if (currentSegment.isNotEmpty) MarkdownView(text: currentSegment, style: style, linkBasePath: linkBasePath),
            ] else
              text,
            if (wordsLast) liveBlock(),
            if (message.interrupted && !live)
              Text('Interrupted', key: Key('reply-interrupted-${message.node}'), style: TextStyle(fontSize: FontSizes.ui, color: c.textMuted)),
            if (lastReply) _ReplySpeedLine(node: message.node),
          ],
        ),
      );
    }
    final bubble = ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: ChatPage.contentWidth * 0.75),
      // A bookmark just jumped to lights up for a moment.
      child: TweenAnimationBuilder<Color?>(
        tween: ColorTween(
            end: flash ? Color.alphaBlend(c.text.withValues(alpha: 0.10), c.selected) : c.selected),
        duration: const Duration(milliseconds: 250),
        builder: (context, fill, child) => LookBox(
          fill: fill!,
          radius: 16,
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
          child: child!,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            for (var i = 0; i < message.rows.length; i++)
              QuoteRowLine(
                key: Key('sent-quote-$i'),
                row: message.rows[i],
                onHover: (inside) => onRowHover?.call(inside ? message.rows[i] : null),
                onTap: () => onRowTap?.call(message.rows[i]),
              ),
            if (message.attachments.isNotEmpty)
              Padding(
                padding: EdgeInsets.only(bottom: message.text.isNotEmpty ? 8 : 0),
                child: MessageAttachmentsView(attachments: message.attachments, dataDir: dataDir),
              ),
            if (message.text.isNotEmpty || (message.attachments.isEmpty && message.rows.isEmpty))
              FoldedText(
                text: text,
                plain: message.text,
                style: style,
                open: open,
                onToggle: onToggle ?? () {},
                arrowKey: arrowKey,
              ),
          ],
        ),
      ),
    );
    return Align(
      alignment: Alignment.centerRight,
      // Bookmarked: a small bookmark just right of it, in the margin, so the message stays where it is.
      child: !message.bookmark
          ? bubble
          : Stack(
              clipBehavior: Clip.none,
              children: [
                bubble,
                Positioned(
                  key: const Key('bookmark-mark'),
                  right: -20,
                  top: 12,
                  child: Icon(Icons.bookmark_rounded, size: 14, color: c.textMuted),
                ),
              ],
            ),
    );
  }
}

/// Under the chat's last reply: its speed right now while it is written, then its average.
class _ReplySpeedLine extends ConsumerWidget {
  const _ReplySpeedLine({this.node});

  /// The reply it is under: the speed shows only there, not under another version of the reply.
  final int? node;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final speed = ref.watch(chatsProvider.select((s) {
      final shown = s.speed;
      return shown != null && shown.chatId == s.openId && (shown.node == null || shown.node == node) ? shown : null;
    }));
    if (speed == null || !ref.watch(prefsProvider.select((p) => p.showSpeed))) return const SizedBox.shrink();
    final highlighted = ref.watch(prefsProvider.select((p) => p.speedHighlighted));
    final c = context.colors;
    final color = !highlighted
        ? c.text
        : Theme.of(context).brightness == Brightness.dark
        ? const Color(0xFF5AA9FF)
        : const Color(0xFF1F6FEB);
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      // The number counts quickly to each new value instead of jumping.
      child: TweenAnimationBuilder<double>(
        tween: Tween(end: speed.tokensPerSecond),
        duration: const Duration(milliseconds: 150),
        curve: Curves.easeOut,
        builder: (context, value, _) => Text(
          speed.done ? 'Avg ${value.toStringAsFixed(1)} tokens/s' : '${value.round()} tokens/s',
          key: const Key('reply-speed'),
          style: TextStyle(
            fontSize: FontSizes.ui,
            fontWeight: highlighted ? FontWeight.w700 : FontWeight.w400,
            color: color,
            fontFeatures: const [FontFeature.tabularFigures()],
          ),
        ),
      ),
    );
  }
}

/// For the last assistant message of a turn (a reply whose next message is not another assistant one), the index of
/// the turn's first assistant message: the reply place that Bookmark acts on, since
/// the segments before the last one are tool calls on the same reply. Null for any other message.
int? replyPlaceOf(List<ChatMessage> messages, int index) {
  if (messages[index].role != Role.assistant) return null;
  if (index + 1 < messages.length && messages[index + 1].role == Role.assistant) return null;
  var first = index;
  while (first > 0 && messages[first - 1].role == Role.assistant) {
    first--;
  }
  return first > 0 && messages[first - 1].role == Role.user ? first : null;
}

/// The sent message that the reply ending at [index] answers; null when [index] is not the last message of a reply.
ChatMessage? _answers(List<ChatMessage> messages, int index) {
  final place = replyPlaceOf(messages, index);
  return place == null ? null : messages[place - 1];
}

/// An assistant message that holds nothing to show (a bare tool-call message): its steps are in the turn's step block.
bool isBlankSegment(ChatMessage m) => m.role == Role.assistant && m.text.isEmpty && m.thinking.isEmpty;

/// Moves to the next bookmark of the open chat ([step] 1) or back (-1), when a chat page is on screen.
void stepBookmark(int step) => _ChatPageState._shown?._stepBookmark(step);

/// What the chat says while no model has been downloaded.
const noModelText = 'Download a model from the Store to start';

/// What the chat says before the very first message: sending it loads the model.
String sendToLoad(CatalogEntry model) => 'Send a message to load ${model.model.name}';

const _hostingHint = 'Stop hosting to chat here';

/// Why nothing is sent while the setup goes on in the background.
const settingUpHint = 'You can send once the setup is finished';

/// Why nothing can be sent now: a benchmark is running, or a reply is being written (in any chat); null when
/// something can. The words of the Send button's tooltip ([hereToo] false: not for the reply of the open chat, whose
/// Send button is the Stop button).
String? _sendBlock(
  ChatsState chats,
  bool benchmarking, {
  bool hereToo = true,
  bool hosting = false,
  bool settingUp = false,
}) {
  if (settingUp) return settingUpHint;
  if (hosting) return _hostingHint;
  if (benchmarking) return 'A benchmark is running.';
  final id = chats.replyingId;
  if (id == null || (!hereToo && id == chats.openId)) return null;
  return '"${chats.byId(id)?.title}" is generating a response. Stop it to send.';
}

/// A message with the room under it (the gap before the next one) where its buttons show: Copy (the icon turns into
/// a tick for a moment), Rewind on a sent message, and for a reply Bookmark (bookmarks the message it answers, or
/// takes the bookmark off). They show while the pointer is on the message, and always under the latest reply
/// ([always]).
class _MessageWithActions extends StatefulWidget {
  const _MessageWithActions({
    required this.message,
    required this.index,
    required this.actions,
    required this.bookmarked,
    required this.onBookmark,
    required this.child,
    this.always = false,
    this.blocked,
    this.onRewind,
    this.onSavePrompt,
  });

  final ChatMessage message;
  final int index;
  final bool actions;
  final bool always;

  /// A reply: whether the message it answers is bookmarked (null: no bookmark button, as for a sent message).
  final bool? bookmarked;
  final VoidCallback onBookmark;

  /// Why Rewind cannot be pressed now (shown as its tooltip); null when it can.
  final String? blocked;

  /// Rewind, for a sent message; null: no such button.
  final VoidCallback? onRewind;

  /// Save as prompt, for a sent message; null: no such button.
  final VoidCallback? onSavePrompt;
  final Widget child;

  /// The room under each message.
  static const room = 20.0;

  @override
  State<_MessageWithActions> createState() => _MessageWithActionsState();
}

/// No right-click menu on messages.
Widget _noMenu(BuildContext context, EditableTextState state) => const SizedBox.shrink();

class _MessageWithActionsState extends State<_MessageWithActions> {
  bool _hovered = false;
  bool _copied = false;

  Timer? _copiedOff;

  @override
  void dispose() {
    _copiedOff?.cancel();
    super.dispose();
  }

  void _copy() {
    Clipboard.setData(ClipboardData(text: widget.message.text));
    setState(() => _copied = true);
    _copiedOff?.cancel();
    _copiedOff = Timer(const Duration(milliseconds: 1200), () {
      if (mounted) setState(() => _copied = false);
    });
  }

  Widget _button(
    BuildContext context, {
    required Key key,
    required IconData icon,
    required String tooltip,
    required VoidCallback? onTap,
    double size = 26,
  }) {
    return AppIconButton(
      key: key,
      icon: icon,
      tooltip: tooltip,
      onTap: onTap,
      size: size,
      height: _MessageWithActions.room,
      iconSize: 15,
      radius: 5,
      muted: true,
      tooltipWait: const Duration(milliseconds: 500),
    );
  }

  @override
  Widget build(BuildContext context) {
    final mine = widget.message.role == Role.user;
    final shown = widget.actions && (_hovered || _copied || widget.always);
    final i = widget.index;
    final blocked = widget.blocked;
    final buttons = [
      _button(
        context,
        key: Key('copy-$i'),
        icon: _copied ? Icons.check_rounded : Icons.copy_rounded,
        tooltip: _copied ? 'Copied' : 'Copy',
        onTap: _copy,
      ),
      if (widget.onSavePrompt != null)
        _button(
          context,
          key: Key('save-prompt-$i'),
          icon: Icons.bookmark_add_outlined,
          tooltip: saveAsPromptLabel,
          onTap: widget.onSavePrompt,
        ),
      if (widget.onRewind != null)
        _button(
          context,
          key: Key('rewind-$i'),
          icon: Icons.history_rounded,
          tooltip: blocked ?? rewindLabel,
          onTap: blocked == null ? widget.onRewind : null,
        ),
      if (widget.bookmarked case final on?)
        _button(
          context,
          key: Key('bookmark-$i'),
          icon: on ? Icons.bookmark_rounded : Icons.bookmark_border_rounded,
          tooltip: on ? 'Remove bookmark' : 'Bookmark',
          onTap: widget.onBookmark,
        ),
    ];
    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: Column(
        crossAxisAlignment: mine ? CrossAxisAlignment.end : CrossAxisAlignment.start,
        children: [
          widget.child,
          SizedBox(
            height: _MessageWithActions.room,
            child: shown ? Row(mainAxisSize: MainAxisSize.min, children: buttons) : null,
          ),
        ],
      ),
    );
  }
}

/// The open chat's bookmarks at the right edge: a dash for each (the one being read darker and longer). With the
/// pointer on them, a card opens beside them with each bookmark's name (its message's first line); a click slides
/// to it.
class _BookmarkRail extends StatefulWidget {
  const _BookmarkRail({required this.bookmarks, required this.here, required this.onJump});

  final List<({int index, String title})> bookmarks;
  final int? here;
  final void Function(int index) onJump;

  @override
  State<_BookmarkRail> createState() => _BookmarkRailState();
}

class _BookmarkRailState extends State<_BookmarkRail> {
  bool _open = false;
  Timer? _close;

  @override
  void dispose() {
    _close?.cancel();
    super.dispose();
  }

  void _show(bool open) {
    _close?.cancel();
    if (open) {
      setState(() => _open = true);
    } else {
      // A moment's grace, so the pointer can cross between the dashes and the card.
      _close = Timer(const Duration(milliseconds: 150), () {
        if (mounted) setState(() => _open = false);
      });
    }
  }

  static String _name(String text) {
    final line = text.trim().split('\n').first.trim();
    return line.isEmpty ? '…' : line;
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final n = widget.bookmarks.length;
    return LayoutBuilder(
      builder: (context, box) {
        // Each dash's room: less when there are many, so they all fit.
        final slot = (box.maxHeight * 0.6 / n).clamp(4.0, 12.0);
        final dashes = Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 8),
          child: Column(
            key: const Key('bookmark-rail'),
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              for (final ch in widget.bookmarks)
                SizedBox(
                  height: slot,
                  child: Center(
                    child: AnimatedContainer(
                      duration: const Duration(milliseconds: 150),
                      width: ch.index == widget.here ? 16 : 10,
                      height: 2.5,
                      decoration: BoxDecoration(
                        color: ch.index == widget.here ? c.text : c.textMuted.withValues(alpha: 0.6),
                        borderRadius: BorderRadius.circular(2),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        );
        final card = Material(
          key: const Key('bookmark-card'),
          color: c.inputFill,
          elevation: 2,
          shadowColor: c.shadow,
          shape: RoundedRectangleBorder(
            side: BorderSide(color: c.inputBorder),
            borderRadius: BorderRadius.circular(10),
          ),
          child: ConstrainedBox(
            constraints: BoxConstraints(maxWidth: 280, maxHeight: box.maxHeight),
            child: SingleChildScrollView(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: IntrinsicWidth(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (final ch in widget.bookmarks)
                      InkWell(
                        key: Key('bookmark-row-${ch.index}'),
                        hoverColor: c.rowHover,
                        onTap: () {
                          setState(() => _open = false);
                          widget.onJump(ch.index);
                        },
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
                          child: Text(
                            _name(ch.title),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: FontSizes.body,
                              color: ch.index == widget.here ? c.text : c.textSecondary,
                              fontWeight: ch.index == widget.here ? FontWeight.w600 : FontWeight.normal,
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
        );
        return MouseRegion(
          onEnter: (_) => _show(true),
          onExit: (_) => _show(false),
          child: Row(mainAxisSize: MainAxisSize.min, children: [if (_open) card, dashes]),
        );
      },
    );
  }
}

class _MessageBox extends ConsumerStatefulWidget {
  const _MessageBox();

  @override
  ConsumerState<_MessageBox> createState() => _MessageBoxState();
}

/// Puts the cursor in the message box (if it is on screen).
void focusMessageBox() => _MessageBoxState._shown?._focusBox();

/// Attaches the files at [paths] (dropped on the window) to the message in the box (if it is on screen).
void attachToMessageBox(List<String> paths) {
  final box = _MessageBoxState._shown;
  if (box != null && box.mounted && paths.isNotEmpty) unawaited(box._attachPaths(paths));
}

/// Puts a rewound [message] back into the message box: its text (after anything typed there), its attachments and
/// its quoted rows; false when the box is not on screen.
bool putIntoMessageBox(ChatMessage message) {
  final box = _MessageBoxState._shown;
  if (box == null || !box.mounted) return false;
  box._putBack(message);
  return true;
}

/// Types [text] into the message box where its cursor is (replacing any chosen text) and puts the cursor there;
/// false when the box is not on screen.
bool typeIntoMessageBox(String text) {
  final box = _MessageBoxState._shown;
  // (not into a box a waiting card or password ask has disabled: Flutter takes the focus off a disabled field)
  if (box == null || !box.mounted || !box._focus.canRequestFocus) return false;
  final value = box._text.value;
  final at = value.selection.isValid ? value.selection : TextSelection.collapsed(offset: value.text.length);
  box._text.value = TextEditingValue(
    text: value.text.replaceRange(at.start, at.end, text),
    selection: TextSelection.collapsed(offset: at.start + text.length),
  );
  box._focusBox();
  return true;
}

/// A finished turn's only step, for chats whose file holds no grouped steps (legacy chats):
/// its thinking as one segment, so the block still shows the thought.
List<StepData> _thinkingOnlySteps(ChatMessage m) => [
      StepData(
        callId: '',
        name: 'thinking',
        label: 'Thinking',
        resultText: m.thinking,
        startedAt: DateTime.fromMillisecondsSinceEpoch(0),
        endedAt: DateTime.fromMillisecondsSinceEpoch(m.thinkingMillis ?? 0),
      ),
    ];

/// One `!` run as a plain row (its command and what it printed); the step-block rendering is
/// a later chunk's.
class _BashRunRow extends StatelessWidget {
  const _BashRunRow({required this.run});

  final BashRun run;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: c.inputFill,
        border: Border.all(color: c.inputBorder),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SelectableText(
            '!${run.command}',
            style: TextStyle(fontSize: FontSizes.ui, fontWeight: FontWeight.w700, color: c.text),
          ),
          if (run.output.trim().isNotEmpty) ...[
            const SizedBox(height: 4),
            // The same colours-C classifier as tool output (decided: one classifier).
            CommandOutput(text: run.output.trimRight()),
          ],
        ],
      ),
    );
  }
}

/// Which one is the project folder, when several folders were dropped on a chat with none yet:
/// one button per folder (its name); the picked folder's path, or null when dismissed.
class _FolderChooserDialog extends StatelessWidget {
  const _FolderChooserDialog({required this.folders});

  final List<String> folders;

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      constraints: const BoxConstraints(maxWidth: 400),
      title: const Text('Which one is the project folder?'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (var i = 0; i < folders.length; i++)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: AppButton(
                key: Key('folder-choice-$i'),
                label: folderNameOf(folders[i]),
                onTap: () => Navigator.pop(context, folders[i]),
              ),
            ),
        ],
      ),
    );
  }
}

/// Asks before a rewind; [filesChanged]: files were added, changed or deleted after the message, so the box offers
/// to undo them too (ticked at first). Answers whether to undo the files, or null when not rewinding.
Future<bool?> showRewindDialog(BuildContext context, {required bool filesChanged}) {
  var undoFiles = filesChanged;
  return showDialog<bool>(
    context: context,
    builder: (_) => StatefulBuilder(
      builder: (context, setState) => AlertDialog(
        constraints: const BoxConstraints(maxWidth: 400),
        title: const Text('Rewind to here?'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              'This message and everything after it leave the chat. Your message goes back into the message box. The '
              'model has to read the chat again up to this point, so the next reply will take longer to start.',
            ),
            if (filesChanged) ...[const SizedBox(height: 12), CheckboxListTile(
              key: const Key('rewind-undo-files'),
              value: undoFiles,
              onChanged: (v) => setState(() => undoFiles = v ?? false),
              title: const Text('Also undo the file changes'),
              controlAffinity: ListTileControlAffinity.leading,
              contentPadding: EdgeInsets.zero,
              dense: true,
            )],
          ],
        ),
        actions: [
          TextButton(key: const Key('rewind-cancel'), onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
          TextButton(
            key: const Key('rewind-confirm'),
            onPressed: () => Navigator.pop(context, undoFiles),
            child: const Text('Rewind'),
          ),
        ],
      ),
    ),
  );
}

/// The save-as-prompt button's label.
const saveAsPromptLabel = 'Save as prompt';

/// The rewind button's tooltip.
const rewindLabel = 'Rewind to here';

/// Said after a Rewind that left something the AI made: [left], as paths in the folder.
String leftInFolderText(List<String> left) =>
    'Still in the folder, as Rewind has no copy of it or you changed it since: '
    '${left.take(3).join(', ')}${left.length > 3 ? ' and ${left.length - 3} more' : ''}';

/// A rewind whose file put-back failed: nothing was rewound.
const putFilesBackFailedText = "Couldn't put the files back, so nothing was rewound. Try again, or keep the files as they are.";


/// The folder picker the missing-folder dialog opens (tests give their own).
@visibleForTesting
Future<String?> Function() pickMissingFolder = getDirectoryPath;

/// The project folder was moved or deleted: pick a folder for the chat to work in.
class _MissingFolderDialog extends StatelessWidget {
  const _MissingFolderDialog({required this.path});

  final String path;

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      constraints: const BoxConstraints(maxWidth: 400),
      title: const Text("Can't find the project folder"),
      content: Text('$path was moved or deleted.'),
      actions: [
        TextButton(
          key: const Key('missing-folder-pick'),
          onPressed: () => Navigator.pop(context, true),
          child: const Text('Pick a new folder'),
        ),
      ],
    );
  }
}

class _MessageBoxState extends ConsumerState<_MessageBox> {
  final _text = AtTokenController();
  final _focus = FocusNode(debugLabel: 'message box');

  /// Puts the cursor in the box the way a click does: focused AND linked to the keyboard's text input. Asking only
  /// for focus does nothing when the box already has it, so a box that kept the focus but lost its keyboard link (the
  /// window went inactive meanwhile) would show no cursor and take no letters.
  void _focusBox() {
    final field = _focus.context?.findAncestorStateOfType<EditableTextState>();
    if (field != null && field.mounted) {
      field.requestKeyboard();
    } else {
      _focus.requestFocus();
    }
  }

  /// The message box on screen (one at most).
  static _MessageBoxState? _shown;

  /// The chats notifier as first read (for the gate registration's bookkeeping in [dispose],
  /// where ref is no longer usable).
  late final ChatsNotifier _chatsNotifier;

  /// Whose draft the box holds (see [draftKey]), and where the cursor was in each draft (while the app runs).
  late String _draft;
  static final _cursors = <String, TextSelection>{};

  var _attaching = false;
  String? _attachError;

  /// The `@` completion: the streamed file list for the open chat's folders, the token being
  /// typed and whether its list is open (dismissed with Esc for that token's start).
  final _atFiles = <String>[];
  StreamSubscription<String>? _atSub;
  String _atListKey = '';
  ({int start, String query})? _atToken;
  var _atOpen = false;
  var _atIndex = 0;
  var _atDismissedStart = -1;
  var _atSinceNotify = 0;

  /// The `/` completion: the items for the open chat, the token being typed and
  /// whether its list is open (dismissed with Esc for that token's start).
  List<SlashItem> _slashItems = const [];
  ({int start, String query, bool skillOnly})? _slashToken;
  var _slashOpen = false;
  var _slashIndex = 0;
  var _slashDismissedStart = -1;
  String _slashLoadKey = '';
  var _slashLoading = false;

  static const _largePasteThreshold = 20000;
  // The attach button, left of the box: level with Send (the box's bottom padding). Its room stays while a message is
  // edited (the button hides then), so the box does not change width.
  static const _attachSize = 34.0;
  static const _attachGap = 8.0;
  static const _attachLift = 6.0;
  static const _attachRoom = _attachSize + _attachGap;

  /// The box's inner padding at its right and its Send button's size: the context ring above the box sits centred
  /// over the Send button.
  static const _boxPadRight = 8.0, _sendSize = 34.0;
  static const _ringRight = _boxPadRight + (_sendSize - ContextRing.size) / 2;

  /// The password ask whose box is already on screen (so it opens once).
  String? _shownPasswordAsk;
  DialogRoute<void>? _passwordRoute;

  @override
  void initState() {
    super.initState();
    _shown = this;
    // Queued sends gate on a missing main folder through this page's dialog (see the notifier).
    _chatsNotifier = ref.read(chatsProvider.notifier);
    _chatsNotifier.missingFolderGate = _askMissingFolder;
    // The master-password dialog (the no-keyring fallback) is shown from
    // this page, which owns a context.
    ref.read(secretsProvider.notifier).masterPrompt = (setting, wrong) async {
      if (!mounted) return null;
      return showMasterPasswordDialog(context, setting: setting, wrong: wrong);
    };
    // The save-secret pop-up: the toggle reads the open chat's last
    // message (the value itself is never shown unmasked).
    ref.read(secretsProvider.notifier).saveSecretPrompt = (description) async {
      if (!mounted) return null;
      final messages = ref.read(chatsProvider).open?.messages ?? const <ChatMessage>[];
      String? lastUser;
      for (var i = messages.length - 1; i >= 0; i--) {
        if (messages[i].role == Role.user && !messages[i].note) {
          lastUser = messages[i].text;
          break;
        }
      }
      return showSaveSecretDialog(context, description: description, lastUserText: lastUser);
    };
    final chats = ref.read(chatsProvider);
    _load(shownDraftKey(chats));
    _text.addListener(_typed);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        _restartAtListing();
        unawaited(_loadSlash());
      }
    });
  }

  @override
  void dispose() {
    if (_shown == this) _shown = null;
    if (_chatsNotifier.missingFolderGate == _askMissingFolder) _chatsNotifier.missingFolderGate = null;
    _atSub?.cancel();
    _text.removeListener(_typed);
    _text.dispose();
    _focus.dispose();
    super.dispose();
  }

  /// Whether images can be sent with [model] now (worked out ahead by imageSupportProvider), and the engine's limits for
  /// them.
  Future<({ImageSupport support, int patchAlign, int maxTokens})> _vision(CatalogEntry? model) async {
    final support = model == null ? ImageSupport.none : await ref.read(imageSupportProvider(model.file.id).future);
    final backend = ref.read(backendProvider);
    final live = backend is VisionControl ? (backend as VisionControl).visionCapabilities.value : null;
    return (
      support: support,
      patchAlign: live?.patchAlign ?? SmartImageProcessor.defaultPatchAlign,
      maxTokens: live?.imageMaxTokens ?? SmartImageProcessor.defaultModelMaxTokens,
    );
  }

  Future<void> _pickFiles() async {
    final model = ref.read(shownModelProvider);
    final vision = await _vision(model);
    final files = await openFiles(
      acceptedTypeGroups: SupportedFormats.pickerTypeGroups(images: vision.support == ImageSupport.ready),
    );
    if (files.isEmpty || !mounted) return;
    await _attachPaths([for (final f in files) f.path]);
  }

  /// While a message is edited the box holds its text, not the draft: nothing is added to the draft out of sight.

  /// Asks for a locked PDF's password in a small box; null (cancel) attaches nothing.
  Future<String?> _askPdfPassword(bool wrongPassword, String fileName) {
    if (!mounted) return Future<String?>.value(null);
    return showPdfPasswordDialog(context, wrongPassword: wrongPassword, fileName: fileName);
  }

  /// Computes context-aware budgets for incoming attachments in the current draft.
  AttachmentBudget _attachmentBudget({
    int modelMaxTokens = SmartImageProcessor.defaultModelMaxTokens,
    String? excludeAttachmentId,
    int incomingCount = 1,
    ImageQualityMode imageMode = ImageQualityMode.auto,
    int extraTokens = 0,
    int extraImageTokens = 0,
  }) {
    final contextLength = ref.read(shownContextProvider)?.value ?? ref.read(libraryProvider).contextLength;
    var existingTokens = extraTokens;
    var existingImageTokens = extraImageTokens;
    for (final a in ref.read(draftAttachmentsProvider.notifier).of(_draft)) {
      if (a.id == excludeAttachmentId) continue;
      existingTokens += a.estimatedTokens;
      if (a.sendsImages) existingImageTokens += a.estimatedTokens;
    }
    return AttachmentBudget.compute(
      contextLength: contextLength,
      modelMaxTokens: modelMaxTokens,
      existingDraftTokens: existingTokens,
      existingDraftImageTokens: existingImageTokens,
      draftText: _text.text,
      incomingCount: incomingCount,
      imageMode: imageMode,
    );
  }

  /// Folders dropped on the page, in a new Projects chat (before its first message): one becomes its folder; several
  /// ask which one. Once a chat has started its folder is fixed, so drops there (and in Chat chats) set nothing.
  Future<void> _handleDroppedFolders(List<String> folders) async {
    final chats = ref.read(chatsProvider);
    if (chats.openId != null || chats.kind != ChatKind.code || folders.isEmpty) return;
    final notifier = ref.read(chatsProvider.notifier);
    if (folders.length == 1) return notifier.addNewChatFolders(folders);
    if (!mounted) return;
    final picked = await showDialog<String>(context: context, builder: (_) => _FolderChooserDialog(folders: folders));
    if (picked == null || !mounted) return;
    notifier.addNewChatFolders([picked]);
  }

  Future<void> _attachPaths(List<String> paths) async {
    if (paths.isEmpty || !mounted) return;
    // Folders dropped on a Projects chat are its folders, not attachments (files dropped with
    // them still attach, as before; elsewhere a dropped folder attaches nothing, as before).
    final folderPaths = <String>[];
    final filePaths = <String>[];
    for (final p in paths) {
      (Directory(p).existsSync() ? folderPaths : filePaths).add(p);
    }
    if (folderPaths.isNotEmpty) await _handleDroppedFolders(folderPaths);
    if (filePaths.isEmpty) return;
    paths = filePaths;
    final model = ref.read(shownModelProvider);
    final key = _draft;
    setState(() {
      _attaching = true;
      _attachError = null;
    });
    final vision = await _vision(model);
    final images = vision.support == ImageSupport.ready;
    final added = <ChatAttachment>[];
    final errors = <String>[];
    final leftOut = <String>[];
    final validFiles = <(File, String)>[];
    for (final p in paths) {
      final name = SupportedFormats.baseNameOf(p);
      if (!images && SupportedFormats.classify(name) == SupportedFileCategory.image) {
        leftOut.add(name);
        continue;
      }
      final f = File(p);
      if (f.existsSync()) validFiles.add((f, name));
    }
    var batchTokens = 0;
    var batchImageTokens = 0;
    for (var i = 0; i < validFiles.length; i++) {
      final (f, name) = validFiles[i];
      try {
        final budget = _attachmentBudget(
          modelMaxTokens: vision.maxTokens,
          incomingCount: validFiles.length - i,
          extraTokens: batchTokens,
          extraImageTokens: batchImageTokens,
        );
        final att = await FileAttachmentExtractor.fromFile(
          f,
          modelSupportsVision: images,
          patchAlign: vision.patchAlign,
          modelMaxTokens: budget.maxImageTokens,
          maxTextChars: budget.maxTextChars,
          maxPdfImagePages: budget.maxPdfImagePages,
          pdfPageMaxTokens: budget.pdfPageMaxTokens,
          maxTotalImageTokens: budget.maxTotalImageTokens,
          maxTiles: budget.maxTiles,
          maxTextTokens: budget.maxTextTokens,
          passwordAsker: _askPdfPassword,
        );
        added.add(att);
        batchTokens += att.estimatedTokens;
        if (att.sendsImages) batchImageTokens += att.estimatedTokens;
      } catch (e) {
        if (e is PdfPasswordCancelled) continue; // Cancelled at the prompt: not attached, nothing else changes.
        errors.add(e is FormatException ? e.message : 'Could not attach "$name": $e');
      }
    }
    if (leftOut.isNotEmpty) errors.insert(0, '${imageNote(vision.support, model)} Not attached: ${leftOut.join(', ')}.');
    if (!mounted) return;
    if (added.isNotEmpty) {
      ref.read(draftAttachmentsProvider.notifier).addAll(key, added);
    }
    setState(() {
      _attaching = false;
      _attachError = errors.isEmpty ? null : errors.join('\n');
    });
    _focusBox();
  }

  Future<void> _handlePaste() async {
    // Plain text goes in at once. Only a paste without text, or with text that names files, looks for copied images
    // and files on the clipboard (on Linux that starts a program).
    final pasted = (await Clipboard.getData(Clipboard.kTextPlain))?.text;
    if (!mounted) return;
    if (pasted == null || pasted.isEmpty || DesktopClipboardAndDrop.namesFiles(pasted)) {
      final ClipboardAttachmentPayload? media;
      try {
        media = await DesktopClipboardAndDrop.readClipboardMedia();
      } on FormatException catch (e) {
        if (mounted) setState(() => _attachError = 'Could not read the clipboard: ${e.message}');
        return;
      }
      if (!mounted) return;
      if (media != null && media.filePaths.isNotEmpty) {
        await _attachPaths(media.filePaths);
        return;
      }
      if (media?.imageBytes case final image? when image.isNotEmpty) {
        final model = ref.read(shownModelProvider);
        final key = _draft;
        setState(() {
          _attaching = true;
          _attachError = null;
        });
        try {
          final vision = await _vision(model);
          if (vision.support != ImageSupport.ready) throw FormatException('${imageNote(vision.support, model)} The image was not attached.');
          final budget = _attachmentBudget(modelMaxTokens: vision.maxTokens);
          final att = await FileAttachmentExtractor.fromBytes(
            name: media!.imageName,
            bytes: image,
            modelSupportsVision: true,
            patchAlign: vision.patchAlign,
            modelMaxTokens: budget.maxImageTokens,
            maxTextChars: budget.maxTextChars,
            maxPdfImagePages: budget.maxPdfImagePages,
            pdfPageMaxTokens: budget.pdfPageMaxTokens,
            maxTotalImageTokens: budget.maxTotalImageTokens,
            maxTiles: budget.maxTiles,
            maxTextTokens: budget.maxTextTokens,
            passwordAsker: _askPdfPassword,
          );
          if (mounted) {
            final drafts = ref.read(draftAttachmentsProvider.notifier);
            drafts.rememberRawBytes(att.id, image);
            drafts.addAll(key, [att]);
          }
        } catch (e) {
          if (mounted && e is! PdfPasswordCancelled) {
            setState(() => _attachError = e is FormatException ? e.message : 'Could not paste image: $e');
          }
        } finally {
          if (mounted) setState(() => _attaching = false);
        }
        _focusBox();
        return;
      }
    }

    // Text: a huge paste (>= 20k chars) becomes an attached text chip, head+tail capped to the active context budget.
    if (pasted == null || pasted.isEmpty) return;
    if (pasted.length >= _largePasteThreshold) {
      final key = _draft;
      final budget = _attachmentBudget();
      final (body, truncated) = FileAttachmentExtractor.truncateHeadTailByTokens(pasted, budget.maxTextTokens);
      final att = ChatAttachment(
        id: 'att_${DateTime.now().microsecondsSinceEpoch}',
        name: 'pasted-text.txt',
        kind: AttachmentKind.text,
        mimeType: 'text/plain',
        sizeBytes: pasted.length,
        formatLabel: 'TXT',
        estimatedTokens: FileAttachmentExtractor.estimateTextTokens(body),
        extractedText: body,
        truncated: truncated,
      );
      ref.read(draftAttachmentsProvider.notifier).addAll(key, [att]);
      return;
    }
    final value = _text.value;
    final sel = value.selection.isValid ? value.selection : TextSelection.collapsed(offset: value.text.length);
    _text.value = TextEditingValue(
      text: value.text.replaceRange(sel.start, sel.end, pasted),
      selection: TextSelection.collapsed(offset: sel.start + pasted.length),
    );
  }

  Future<void> _cycleImageMode(ChatAttachment attachment) async {
    final key = _draft;
    setState(() {
      _attaching = true;
      _attachError = null;
    });
    try {
      final vision = await _vision(ref.read(shownModelProvider));
      final nextMode = attachment.qualityMode.next;
      final budget = _attachmentBudget(
        modelMaxTokens: vision.maxTokens,
        excludeAttachmentId: attachment.id,
        imageMode: nextMode,
      );
      final rawSource = ref.read(draftAttachmentsProvider.notifier).rawBytesOf(attachment.id);
      final updated = await FileAttachmentExtractor.changeImageQuality(
        attachment,
        mode: nextMode,
        patchAlign: vision.patchAlign,
        modelMaxTokens: budget.maxImageTokens,
        maxTiles: budget.maxTiles,
        maxTotalImageTokens: budget.maxTotalImageTokens,
        rawSourceBytes: rawSource,
      );
      if (mounted) ref.read(draftAttachmentsProvider.notifier).replace(key, attachment.id, updated);
    } catch (e) {
      if (mounted) setState(() => _attachError = 'Could not resize "${attachment.name}": $e');
    } finally {
      if (mounted) setState(() => _attaching = false);
    }
  }

  Future<void> _togglePdfMode(ChatAttachment attachment) async {
    final key = _draft;
    setState(() {
      _attaching = true;
      _attachError = null;
    });
    try {
      final vision = await _vision(ref.read(shownModelProvider));
      final budget = _attachmentBudget(
        modelMaxTokens: vision.maxTokens,
        excludeAttachmentId: attachment.id,
        imageMode: attachment.qualityMode,
      );
      final updated = await FileAttachmentExtractor.togglePdfMode(
        attachment,
        asImages: !attachment.pdfAsImages,
        modelSupportsVision: vision.support == ImageSupport.ready,
        patchAlign: vision.patchAlign,
        modelMaxTokens: budget.maxImageTokens,
        maxTextChars: budget.maxTextChars,
        maxPdfImagePages: budget.maxPdfImagePages,
        pdfPageMaxTokens: budget.pdfPageMaxTokens,
        maxTotalImageTokens: budget.maxTotalImageTokens,
        maxTextTokens: budget.maxTextTokens,
        passwordAsker: _askPdfPassword,
      );
      if (mounted) ref.read(draftAttachmentsProvider.notifier).replace(key, attachment.id, updated);
    } catch (e) {
      if (mounted && e is! PdfPasswordCancelled) {
        setState(() => _attachError = e is FormatException ? e.message : 'Could not re-process PDF: $e');
      }
    } finally {
      if (mounted) setState(() => _attaching = false);
    }
  }

  /// Every change of the text (or the cursor) is kept as the draft.
  void _typed() {
    ref.read(draftsProvider.notifier).set(_draft, _text.text);
    _cursors[_draft] = _text.selection;
    _refreshAt();
    _refreshSlash();
  }

  /// The folders `@` completion lists for the open chat: a Projects chat's main folder and its
  /// extras, or without a main folder the shared Default `files/` it works in (a new Projects chat:
  /// the folders picked for it); a Chat chat's own `files/` (none yet for a new one).
  List<String> _atFolders() {
    final chats = ref.read(chatsProvider);
    final sep = Platform.pathSeparator;
    if (chats.openId == null) {
      if (chats.kind != ChatKind.code) return const [];
      // (a new Default chat has no folder of its own yet)
      final f = chats.newChatFolders;
      return [?f.main, ...f.extras];
    }
    final info = chats.byId(chats.openId);
    if (info == null) return const [];
    if (info.kind == ChatKind.chat) return ['${ref.read(foldersProvider).chats}${sep}Chat$sep${info.id}${sep}files'];
    final ownFiles = '${ref.read(foldersProvider).chats}${sep}Projects${sep}Default$sep${info.id}${sep}files';
    return [info.mainFolder ?? ownFiles, ...info.extraFolders];
  }

  /// (Re)starts the streamed `@` listing when the open chat's folders change, or ([fresh]) each time
  /// the list opens: files the model or the user made since then are listed too. Arrivals beyond the
  /// cap stop the stream (the lister stops at 20,000 itself).
  void _restartAtListing({bool fresh = false}) {
    final folders = _atFolders();
    final key = folders.join('|');
    if (key == _atListKey && !fresh) return;
    _atListKey = key;
    _atSub?.cancel();
    _atFiles.clear();
    _atSinceNotify = 0;
    if (folders.isEmpty) return;
    _atSub = ref.read(atFileListerProvider)(folders).listen(
      (path) {
        if (_atFiles.length >= 20000) {
          _atSub?.cancel();
          return;
        }
        _atFiles.add(path);
        if (_atOpen && mounted) {
          // Repaint at once for the first arrival after opening, then batched.
          if (++_atSinceNotify == 1 || _atSinceNotify >= 200) {
            _atSinceNotify = 0;
            setState(() {});
          }
        }
      },
      onError: (Object _) {},
      onDone: () {
        if (mounted) setState(() {});
      },
    );
  }

  /// Recomputes the `@` token at the caret (open unless Esc dismissed that token's start).
  void _refreshAt() {
    final sel = _text.selection;
    final caret = sel.isValid ? sel.baseOffset.clamp(0, _text.text.length) : _text.text.length;
    final token = atTokenAt(_text.text, caret);
    final open = token != null && token.start != _atDismissedStart;
    if (open == _atOpen && token?.query == _atToken?.query && token?.start == _atToken?.start) return;
    if (!mounted) return;
    // A typed absolute path is checked off the build path (see _atItems); when the answer
    // lands true the list rebuilds and offers it.
    final abs = token == null ? null : _typedAbsolute(token.query);
    if (abs != null && openPathCache.peek(abs) == null) {
      unawaited(
        openPathCache.resolve(abs).then((ok) {
          if (ok && mounted) setState(() {});
        }),
      );
    }
    // (A list that opens now lists the folders again: a file made a moment ago is offered.)
    if (open && !_atOpen) _restartAtListing(fresh: true);
    setState(() {
      _atToken = token;
      _atOpen = open;
      _atIndex = 0;
    });
  }

  /// The completion items for the token being typed: a typed absolute path that is there comes
  /// first (as typed), then the listed files containing the query (case-insensitive), at most 8.
  List<String> get _atItems {
    final token = _atToken;
    if (token == null) return const [];
    final q = token.query.toLowerCase();
    final out = <String>[];
    final abs = _typedAbsolute(token.query);
    // Build only peeks the cache (no sync disk call in build); the check itself
    // is kicked off from _refreshAt and lands here once finished.
    if (abs != null && openPathCache.peek(abs) == true) out.add(token.query);
    for (final f in _atFiles) {
      if (out.length >= 8) break;
      if (!out.contains(f) && f.toLowerCase().contains(q)) out.add(f);
    }
    return out;
  }

  String? _atSelected() {
    final items = _atItems;
    return items.isEmpty ? null : items[_atIndex.clamp(0, items.length - 1)];
  }

  String? _typedAbsolute(String query) {
    var q = query;
    if (q == '~' || q.startsWith('~/') || q.startsWith('~\\')) {
      final home = Platform.environment['HOME'] ?? Platform.environment['USERPROFILE'];
      if (home == null) return null;
      q = '$home${q.substring(1)}';
    }
    final absolute =
        q.startsWith('/') || q.startsWith('\\') || (q.length > 2 && q[1] == ':' && (q[2] == '/' || q[2] == '\\'));
    return absolute ? q : null;
  }

  /// Accepts [path] for the token being typed: the inserted token (relative under the chat's
  /// folder, absolute elsewhere, quoted for spaces — see [atInsertText]) plus a space
  /// replaces it, cursor behind the space.
  void _acceptAt(String path) {
    ref.read(chatLinesProvider.notifier).used('at');
    final token = _atToken;
    if (token == null) return;
    final text = _text.text;
    final sel = _text.selection;
    final caret = sel.isValid ? sel.end.clamp(0, text.length) : text.length;
    final openId = ref.read(chatsProvider).openId;
    final insert = atInsertText(path, openId == null ? null : ref.read(chatsProvider.notifier).cwdOf(openId));
    _text.value = TextEditingValue(
      text: text.substring(0, token.start) + insert + text.substring(caret),
      selection: TextSelection.collapsed(offset: token.start + insert.length),
    );
    _focusBox();
  }

  void _moveAt(int delta) {
    final items = _atItems;
    if (items.isEmpty) return;
    setState(() => _atIndex = (_atIndex + delta).clamp(0, items.length - 1));
  }

  void _dismissAt() {
    setState(() {
      _atDismissedStart = _atToken?.start ?? -1;
      _atOpen = false;
    });
  }

  /// The key the loaded `/` items were built for (open chat + its folder).
  String _slashKey() {
    final chats = ref.read(chatsProvider);
    final info = chats.openId == null ? null : chats.byId(chats.openId);
    final folder = info?.kind == ChatKind.code ? info?.mainFolder : null;
    return '${chats.openId}|$folder';
  }

  /// (Re)loads the `/` list's items for the open chat from the harness catalog.
  Future<void> _loadSlash() async {
    if (_slashLoading) return;
    final client = ref.read(harnessChatClientProvider);
    if (client == null) return;
    _slashLoading = true;
    final key = _slashKey();
    var stale = false;
    try {
      final chats = ref.read(chatsProvider);
      final info = chats.openId == null ? null : chats.byId(chats.openId);
      final folder = info?.kind == ChatKind.code ? info?.mainFolder : null;
      final commands = await client.getCommands(folder: folder);
      if (!mounted) return;
      // The open chat (or recents) changed while the read was in flight:
      // publishing would show the other chat's catalog here. Discard; the
      // finally below reloads for the current chat.
      if (_slashKey() != key) {
        stale = true;
        return;
      }
      setState(() {
        _slashLoadKey = key;
        _slashItems = buildSlashItems(
          skills: [for (final c in commands) if (c['source'] == 'skill') SkillCommand.fromMap(c)],
          commands: commands,
          projectName: folder == null ? null : folderNameOf(folder),
        );
      });
    } catch (_) {
      // No catalog (engine down): the list simply stays empty.
    } finally {
      _slashLoading = false;
      // A load requested (by switching chats) while this one was in flight
      // was dropped by the guard above; run it for the current key now.
      if (stale && mounted) unawaited(_loadSlash());
    }
  }

  /// Recomputes the `/` token at the caret (open unless Esc dismissed that token's start).
  void _refreshSlash() {
    final sel = _text.selection;
    final caret = sel.isValid ? sel.baseOffset.clamp(0, _text.text.length) : _text.text.length;
    final token = slashTokenAt(_text.text, caret);
    final open = token != null && token.start != _slashDismissedStart;
    if (open == _slashOpen && token?.query == _slashToken?.query && token?.start == _slashToken?.start && token?.skillOnly == _slashToken?.skillOnly) return;
    if (!mounted) return;
    final wasOpen = _slashOpen;
    setState(() {
      _slashToken = token;
      _slashOpen = open;
      _slashIndex = 0;
    });
    // Load on first open for this chat/key, and retry on a fresh open when the
    // last load came back empty (the engine may not have been up yet).
    if (open && (!_slashLoading) && (_slashKey() != _slashLoadKey || (_slashItems.isEmpty && !wasOpen))) {
      unawaited(_loadSlash());
    }
  }

  /// The `/` rows to show for the token being typed (grouped, filtered, capped).
  List<SlashItem> get _slashShown {
    final token = _slashToken;
    if (!_slashOpen || token == null) return const [];
    return filterSlashItems(_slashItems, token.query, skillOnly: token.skillOnly);
  }

  SlashItem? _slashSelected() {
    final items = _slashShown;
    return items.isEmpty ? null : items[_slashIndex.clamp(0, items.length - 1)];
  }

  /// Accepts [item] for the token being typed: its label/command text replaces the
  /// token, the pick is recorded as a recent, and the `/` tip is spent.
  void _acceptSlash(SlashItem item) {
    final token = _slashToken;
    if (token == null) return;
    final text = _text.text;
    final sel = _text.selection;
    final caret = sel.isValid ? sel.end.clamp(0, text.length) : text.length;
    _text.value = TextEditingValue(
      text: text.substring(0, token.start) + item.insertText + text.substring(caret),
      selection: TextSelection.collapsed(offset: token.start + item.insertText.length),
    );
    ref.read(prefsProvider.notifier).recordSlashPick(item.key);
    ref.read(chatLinesProvider.notifier).used('slash');
    _focusBox();
  }

  void _moveSlash(int delta) {
    final items = _slashShown;
    if (items.isEmpty) return;
    setState(() => _slashIndex = (_slashIndex + delta).clamp(0, items.length - 1));
  }

  void _dismissSlash() {
    setState(() {
      _slashDismissedStart = _slashToken?.start ?? -1;
      _slashOpen = false;
    });
  }

  /// Puts draft [key] in the box, the cursor where it was left (else at the end).
  void _load(String key) {
    _draft = key;
    // (A draft saved before drafts were kept per version is this version's: it moves to its key, a moment later,
    // since a box that is just being built may not change a provider.)
    final drafts = ref.read(draftsProvider);
    final text = drafts[key] ?? drafts[chatOfDraftKey(key)] ?? '';
    Future.microtask(() {
      if (mounted) ref.read(draftsProvider.notifier).adopt(key);
    });
    // The same text already in the box (it went along to the version's new key, as when the reply being written
    // ends while the user types): the box stays as it is, the cursor where the user has it.
    if (text == _text.text) {
      _cursors[key] = _text.selection;
      return;
    }
    final cursor = _cursors[key];
    _text.value = TextEditingValue(
      text: text,
      selection: cursor != null && cursor.end <= text.length ? cursor : TextSelection.collapsed(offset: text.length),
    );
  }

  /// The message is being taken (its images saved): Send does nothing meanwhile.
  var _sending = false;

  Future<void> _send() async {
    eventNote('message box: send');
    // Enter accepts an open `/` pick instead of sending.
    if (_slashOpen) {
      final picked = _slashSelected();
      if (picked != null) {
        _acceptSlash(picked);
        return;
      }
    }
    // Enter accepts an open `@` completion instead of sending.
    if (_atOpen) {
      final selected = _atSelected();
      if (selected != null) {
        _acceptAt(selected);
        return;
      }
    }
    final model = ref.read(shownModelProvider);
    final chats = ref.read(chatsProvider);
    final text = _text.text;
    final key = _draft;
    final attachments = ref.read(draftAttachmentsProvider.notifier).of(key);
    final rows = ref.read(draftRowsProvider.notifier).of(_draft);
    if (_sending || model == null || ref.read(benchmarkProvider).running) return;
    // Every quote needs its comment (the main box may be empty).
    if (rows.any((r) => r.comment.trim().isEmpty)) {
      setState(() => _attachError = quoteNeedsCommentText);
      return;
    }
    if (ref.read(serveProvider).busy || ref.read(settingUpProvider)) return;
    // While a password ask waits here its box answers first (Stop still works).
    if (chats.openId != null && ref.read(secretsProvider).askForChat(chats.openId!) != null) return;
    // (In the chat being replied to, Enter steers it; a reply elsewhere does not block: the message waits
    // in this chat's queue. A legacy chat takes no sends.)
    if (chats.replyingId != null && chats.replyingId == chats.openId) {
      {
        if (text.trim().isEmpty && attachments.isEmpty && rows.isEmpty) {
          if (ref.read(queueProvider)[chats.openId]?.hold != null) {
            ref.read(chatsProvider.notifier).sendQueued(model.file);
          }
          return;
        }
        if (chats.open == null) return;
        // Another version is shown than the one being written: the message waits for this version's turn.
        if (!replyShown(chats)) return _sendOrQueue();
        _text.clear();
        setState(() => _attachError = null);
        _sending = true;
        var savedSteer = attachments;
        var steerTaken = false;
        try {
          if (savedSteer.any((a) => a.imageParts.any((p) => p.data != null))) {
            savedSteer = await saveAttachmentImages(
              savedSteer,
              attachmentsDirIn(ref.read(foldersProvider).chats),
              chats.openId!,
            );
          }
          steerTaken = await ref.read(chatsProvider.notifier).steer(text.trim(), attachments: savedSteer, rows: rows);
        } on FileSystemException catch (e) {
          if (mounted) setState(() => _attachError = 'Could not save the attached images: ${e.message}');
        } finally {
          _sending = false;
        }
        if (!mounted) return;
        if (!steerTaken) return _restoreDraft(key, text);
        if (savedSteer.isNotEmpty) ref.read(draftAttachmentsProvider.notifier).clear(key);
        // The rows went with it.
        ref.read(draftRowsProvider.notifier).clear(key);
        _focusBox();
      }
      return;
    }
    if (chats.openId != null && ref.read(chatStoreProvider).legacyChats.contains(chats.openId)) return;
    if (!await _folderChosenForSend()) return;
    if (text.trim().isEmpty && attachments.isEmpty && rows.isEmpty) {
      // An empty box and a queue on hold: Enter starts the queue again.
      if (ref.read(queueProvider)[chats.openId]?.hold != null && await _thinkingAgreed()) {
        ref.read(chatsProvider.notifier).sendQueued(model.file);
      }
      return;
    }
    // (An opened chat whose messages are still on their way cannot take a message yet: the text stays.)
    if (chats.openId != null && chats.open == null) return;
    if (!await _thinkingAgreed()) return;
    // Emptied first, so the draft it came from (a new chat's, which becomes this chat) is gone too; it comes back if
    // the message is not taken. The attachments stay until it is.
    _text.clear();
    setState(() => _attachError = null);
    _sending = true;
    var taken = false;
    try {
      taken = await ref.read(chatsProvider.notifier).send(text, model.file, attachments: attachments, rows: rows);
    } on FileSystemException catch (e) {
      if (mounted) setState(() => _attachError = 'Could not save the attached images: ${e.message}');
    } finally {
      _sending = false;
    }
    if (!mounted) return;
    if (!taken) return _restoreDraft(key, text);
    // (Sending moved the version's key on, and what the box held with it: cleared under both.)
    final sentKey = shownDraftKey(ref.read(chatsProvider));
    for (final k in {key, sentKey}) {
      if (attachments.isNotEmpty) ref.read(draftAttachmentsProvider.notifier).clear(k);
      if (rows.isNotEmpty) ref.read(draftRowsProvider.notifier).clear(k);
    }
    ref.read(firstRunProvider.notifier).firstMessageDone();
    _focusBox();
  }

  /// Whether a turn of the open chat may begin with the model's thinking as it is now (see [confirmThinking]). Nothing
  /// goes when another chat was opened while it asked.
  Future<bool> _thinkingAgreed() async {
    final model = ref.read(shownModelProvider)?.model;
    if (model == null || model.thinking != ModelThinking.optional) return true;
    final id = ref.read(chatsProvider).openId;
    final ok = await confirmThinking(context, ref, ref.read(prefsProvider).thinkingChoice(model), sending: true);
    if (!mounted) return false;
    if (!ok) _focusBox();
    return ok && ref.read(chatsProvider).openId == id;
  }

  /// Whether the open Projects chat can be sent in: extras that are gone were just dropped
  /// silently; a gone main folder asks (find it, or use a new folder beside the chat's files —
  /// the next message then carries the folder-moved line). Until chosen, the send does not go
  /// and the text stays in the box. Chat chats and chats with no main folder pass at once.
  Future<bool> _folderChosenForSend() async {
    final chats = ref.read(chatsProvider);
    final info = chats.openId == null ? null : chats.byId(chats.openId);
    if (info == null || info.kind != ChatKind.code) return true;
    final notifier = ref.read(chatsProvider.notifier);
    notifier.pruneMissingExtras(info.id);
    final main = ref.read(chatsProvider).byId(info.id)?.mainFolder;
    if (main == null || Directory(main).existsSync()) return true;
    return _askMissingFolder(info.id, main);
  }

  /// The missing-folder dialog itself (shared by the box's gate above and the notifier's gate for
  /// queued sends): the user picks a folder for the chat (the model is then told files of the old
  /// one may be missing). True only when the chat has a main folder afterwards.
  Future<bool> _askMissingFolder(String chatId, String main) async {
    if (!mounted) return false;
    final notifier = ref.read(chatsProvider.notifier);
    final pick = await showDialog<bool>(context: context, builder: (_) => _MissingFolderDialog(path: main));
    if (pick != true) return false;
    String? picked;
    try {
      picked = await pickMissingFolder();
    } catch (e) {
      debugPrint('Run My AI: picking the project folder failed: $e');
    }
    if (picked == null || !mounted) return false;
    await notifier.useOtherMainFolder(chatId, picked);
    return ref.read(chatsProvider).byId(chatId)?.mainFolder == picked;
  }

  /// A message that was not taken: its text is the draft of [key] again (and in the box, if the box still shows it).
  void _restoreDraft(String key, String text) {
    ref.read(draftsProvider.notifier).set(key, text);
    if (_draft == key && _text.text.isEmpty) {
      _text.value = TextEditingValue(text: text, selection: TextSelection.collapsed(offset: text.length));
    }
  }

  /// Ctrl+Enter: during this chat's reply, the message waits for its turn; otherwise it is sent as with Enter.
  Future<void> _sendOrQueue() async {
    final chats = ref.read(chatsProvider);
    final id = chats.openId;
    if (id == null || chats.replyingId != id) return _send();
    final text = _text.text.trim();
    final key = _draft;
    final attachments = ref.read(draftAttachmentsProvider.notifier).of(key);
    final rows = ref.read(draftRowsProvider.notifier).of(key);
    if ((text.isEmpty && attachments.isEmpty && rows.isEmpty) || _sending) return;
    if (rows.any((r) => r.comment.trim().isEmpty)) {
      setState(() => _attachError = quoteNeedsCommentText);
      return;
    }
    _text.clear();
    // Its images are saved now (the chat's folder), so it keeps them while it waits, also over a restart.
    var saved = attachments;
    if (attachments.isNotEmpty) {
      _sending = true;
      try {
        saved = await saveAttachmentImages(attachments, attachmentsDirIn(ref.read(foldersProvider).chats), id);
      } on FileSystemException catch (e) {
        if (mounted) {
          setState(() => _attachError = 'Could not save the attached images: ${e.message}');
          _restoreDraft(key, text);
        }
        return;
      } finally {
        _sending = false;
      }
      if (!mounted) return;
      ref.read(draftAttachmentsProvider.notifier).clear(key);
    }
    ref.read(draftRowsProvider.notifier).clear(key);
    // Ctrl+Enter during this chat's reply follows it up in the harness; only if that is refused
    // (no harness) does the message wait in the app queue as before.
    final taken = await ref.read(chatsProvider.notifier).followUp(text, attachments: saved, rows: rows);
    // Not taken (the reply being written is on another version than the one shown, or no harness): it waits in the
    // app's queue, on the branch shown now.
    if (!taken) {
      ref
          .read(queueProvider.notifier)
          .add(id, text,
              attachments: saved, rows: rows, after: lastShownNode(ref.read(chatsProvider).open?.messages ?? const []));
    }
    _focusBox();
  }

  /// Shows the empty password box for the open chat's waiting ask, once.
  /// Called when the asks change and when the open chat changes, so the
  /// box follows the open chat (an ask for another chat gets no box).
  void _showPasswordBoxForOpenChat() {
    if (!mounted) return;
    // The shown box's command ended or stopped (no answer in time, or the job ended): the box goes with it.
    final shownRoute = _passwordRoute;
    final shown = _shownPasswordAsk;
    if (shownRoute != null && shown != null && !ref.read(secretsProvider).asksByJob.containsKey(shown)) {
      if (shownRoute.isActive) shownRoute.navigator?.removeRoute(shownRoute);
      _passwordRoute = null;
      _shownPasswordAsk = null;
    }
    final openId = ref.read(chatsProvider).openId;
    final ask = openId == null ? null : ref.read(secretsProvider).askForChat(openId);
    if (ask == null) {
      _shownPasswordAsk = null;
      return;
    }
    if (ask.jobId == _shownPasswordAsk) return;
    _shownPasswordAsk = ask.jobId;
    final notifier = ref.read(secretsProvider.notifier);
    final route = _passwordRoute = showPasswordBox(
      context,
      ask,
      onContinue: (value, save) => unawaited(notifier.continueTyped(ask.jobId, value, save: save)),
      onCancel: () => unawaited(notifier.cancelAsk(ask.jobId)),
    );
    unawaited(route.popped.whenComplete(() {
      if (_shownPasswordAsk == ask.jobId) _shownPasswordAsk = null;
      if (identical(_passwordRoute, route)) _passwordRoute = null;
    }));
  }

  /// A waiting message clicked: it comes back to the box to be changed (after anything already typed there).
  void _editQueued(String chatId, QueuedMessage message) {
    ref.read(queueProvider.notifier).remove(chatId, message.id);
    _putBack(ChatMessage(Role.user, message.text, attachments: message.attachments, rows: message.rows));
  }

  /// The same for one the harness holds until the reply's end ([text] as listed).
  Future<void> _editFollowUp(String text) async {
    final chatId = ref.read(chatsProvider).openId;
    final message = await ref.read(chatsProvider.notifier).takeBackFollowUp(text);
    if (message == null || chatId == null || !mounted) return;
    if (ref.read(chatsProvider).openId == chatId) return _putBack(message);
    // (Another chat was opened meanwhile: it waits in its own.)
    ref.read(queueProvider.notifier).add(chatId, message.text, attachments: message.attachments, rows: message.rows);
  }

  /// A rewound message comes back into the box, as a waiting message clicked does.
  void _putBack(ChatMessage message) {
    ref.read(draftAttachmentsProvider.notifier).addAll(_draft, message.attachments);
    final rowsNotifier = ref.read(draftRowsProvider.notifier);
    rowsNotifier.set(_draft, [...rowsNotifier.of(_draft), for (final r in message.rows) r.copyWith(saved: true)]);
    final typed = _text.text;
    _text.text = typed.trim().isEmpty ? message.text : '$typed\n${message.text}';
    _text.selection = TextSelection.collapsed(offset: _text.text.length);
    _focusBox();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    // Opening another chat (or a new one) puts the cursor back in the box, with that chat's draft;
    // a password ask waiting in the newly open chat gets its box, and the `/` list reloads for it.
    ref.listen(chatsProvider.select((s) => s.openId), (_, _) {
      _focusBox();
      _showPasswordBoxForOpenChat();
      unawaited(_loadSlash());
    });
    // A password ask wanting the empty box in this chat opens it (once).
    ref.listen(secretsProvider.select((s) => s.asksByJob), (_, _) => _showPasswordBoxForOpenChat());
    // (setState: the box's rows are drawn for the version now shown at once, not at its next rebuild)
    ref.listen(chatsProvider.select(shownDraftKey), (_, key) {
      _load(key);
      if (!mounted) return;
      // (not while a frame is being built: then right after it)
      if (SchedulerBinding.instance.schedulerPhase == SchedulerPhase.persistentCallbacks) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) setState(() {});
        });
      } else {
        setState(() {});
      }
    });
    ref.listen(
      chatsProvider.select((s) {
        final info = s.openId == null ? null : s.byId(s.openId);
        // (a new chat: its section and the folders picked for it)
        return (s.openId, info?.kind, info?.mainFolder, info?.extraFolders, s.kind, s.newChatFolders);
      }),
      (_, _) => _restartAtListing(),
    );
    final model = ref.watch(shownModelProvider);
    final firstMessage = !ref.watch(firstRunProvider.select((f) => f.firstMessageSent));
    // Only what the box shows: not the open chat's messages, which change with every piece of a reply.
    ref.watch(
      chatsProvider.select(
        (s) => (
          s.chats,
          s.openId,
          shownDraftKey(s),
          s.replyingId,
          s.failure,
          s.pendingSteering,
          s.pendingFollowUps,
          s.turnSteps,
          s.promptProgress,
          s.waitingQuestion,
          s.compacting,
        ),
      ),
    );
    final chats = ref.read(chatsProvider);
    final replyingHere = chats.replyingId != null && chats.replyingId == chats.openId;
    final replyingElsewhere = chats.replyingId != null && !replyingHere;

    final benchmarking = ref.watch(benchmarkProvider.select((s) => s.running));
    // Why Send cannot be pressed now: the engine is busy with something else.
    final hosting = ref.watch(serveProvider.select((s) => s.busy));
    final settingUp = ref.watch(settingUpProvider);
    final String? busy = _sendBlock(chats, benchmarking, hereToo: false, hosting: hosting, settingUp: settingUp);
    final legacyOpen = chats.openId != null && ref.watch(chatStoreProvider).legacyChats.contains(chats.openId);
    final String? hint = model == null
        ? noModelText
        : settingUp
        ? settingUpHint
        : hosting
        ? _hostingHint
        : benchmarking
        ? 'A benchmark is running.'
        : legacyOpen
        ? 'This chat is read-only until it can be converted.'
        : replyingElsewhere
        ? 'A message sent here waits until the reply in "${chats.byId(chats.replyingId)?.title}" finishes.'
        : null;

    final failure = chats.replyingId == null && chats.failure?.chatId == chats.openId ? chats.failure : null;
    // The open chat's reply was paused: Resume continues it.
    final paused = ref.watch(chatsProvider.select((s) => s.openPaused));
    final canThink = model != null && model.model.thinking != ModelThinking.none;
    // (A new Projects chat has its folder button too: its folders are picked before the first message.)
    final showFolder = chats.openId == null && chats.kind == ChatKind.code;
    // The waiting messages of the branch shown (one queued on another version shows there).
    final queued = ref.watch(queueProvider)[chats.openId];
    final shownSent = shownNodes(chats.open?.messages ?? const []);
    final shownQueue = queued?.messages.where((m) => m.belongsTo(shownSent)).toList() ?? const <QueuedMessage>[];
    final queue = shownQueue.isEmpty ? null : ChatQueue(shownQueue, hold: queued!.hold);
    // The password ask waiting in this chat (its box is a dialog, opened by the listen above).
    final pwAsk = chats.openId == null ? null : ref.watch(secretsProvider.select((s) => s.askForChat(chats.openId!)));
    final attachments = ref.watch(draftAttachmentsProvider)[_draft] ?? const <ChatAttachment>[];
    final rows = ref.watch(draftRowsProvider)[_draft] ?? const <QuoteRow>[];
    final rowWithoutComment = rows.any((r) => r.comment.trim().isEmpty);
    final atShown = _atOpen ? _atItems : const <String>[];
    final images = model == null ? ImageSupport.none : ref.watch(imageSupportProvider(model.file.id)).value ?? ImageSupport.none;

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (failure != null) _EngineFailureCard(failure),
        // (Unread steering shows in the chat, faded; only messages waiting for the reply's end stay here.)
        if (chats.pendingFollowUps.isNotEmpty)
          _PendingFollowUpRows(followUps: chats.pendingFollowUps, onEdit: (text) => unawaited(_editFollowUp(text))),
        if (chats.openId != null && queue != null)
          _QueueRows(
            chatId: chats.openId!,
            queue: queue,
            canSend: model != null && chats.replyingId == null && !benchmarking && !hosting && !settingUp,
            onSendNext: () async {
              if (await _thinkingAgreed()) ref.read(chatsProvider.notifier).sendQueued(model!.file);
            },
            onEdit: (message) => _editQueued(chats.openId!, message),
          ),
        Padding(
          // Above the box's left edge, not above the attach button: the folder button (Projects
          // chats only, it hides itself elsewhere), then the thinking toggle; at the right, over
          // the Send button, the context ring.
          padding: const EdgeInsets.only(left: _attachRoom),
          child: Row(
            children: [
              const FolderButton(),
              if (canThink && showFolder) const SizedBox(width: 6),
              if (canThink) ThinkingToggle(model: model.model),
              const Spacer(),
              // (its card's right edge on the box's)
              const Padding(padding: EdgeInsets.only(right: _ringRight), child: ContextRing(cardShift: _ringRight)),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.only(left: _attachRoom),
          child: DraftAttachmentsStrip(
            attachments: attachments,
            dataDir: attachmentsDirIn(ref.read(foldersProvider).chats),
            imagesReady: images == ImageSupport.ready,
            imagesNote: imageNote(images, model),
            busy: _attaching,
            error: _attachError,
            onRemove: (a) => ref.read(draftAttachmentsProvider.notifier).remove(_draft, a.id),
            onCycleImageMode: (a) => unawaited(_cycleImageMode(a)),
            onTogglePdfMode: (a) => unawaited(_togglePdfMode(a)),
            onDismissError: () => setState(() => _attachError = null),
          ),
        ),
        if (hint != null)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Flexible(
                  child: Text(
                    hint,
                    key: const Key('box-hint'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: FontSizes.ui, color: c.textMuted),
                  ),
                ),
                if (benchmarking) ...[
                  const SizedBox(width: 6),
                  AppButton(
                    key: const Key('to-benchmark'),
                    label: 'Open it',
                    dense: true,
                    onTap: () {
                      ref.read(engineTabProvider.notifier).show(benchmark: true);
                      ref.read(sectionProvider.notifier).select(Section.engine);
                    },
                  ),
                ],
              ],
            ),
          ),
        if (atShown.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(left: _attachRoom, bottom: 6),
            child: Align(
              alignment: Alignment.centerLeft,
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 520),
                child: LookBox(
                  padding: const EdgeInsets.all(4),
                  fill: c.inputFill,
                  edge: c.inputBorder,
                  radius: 12,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      for (var i = 0; i < atShown.length; i++)
                        InkWell(
                          key: Key('at-item-$i'),
                          onTap: () => _acceptAt(atShown[i]),
                          child: Container(
                            color: i == _atIndex.clamp(0, atShown.length - 1)
                                ? c.inputBorder.withValues(alpha: 0.5)
                                : null,
                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                            child: Text(
                              atShown[i],
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: FontSizes.ui, color: c.text),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        if (_slashShown.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(left: _attachRoom, bottom: 6),
            child: Align(
              alignment: Alignment.centerLeft,
              child: LookBox(
                padding: const EdgeInsets.all(4),
                fill: c.inputFill,
                edge: c.inputBorder,
                radius: 12,
                child: SlashListView(
                  items: _slashShown,
                  selectedIndex: _slashIndex,
                  onPick: _acceptSlash,
                ),
              ),
            ),
          ),
        Row(
          // (keyed: the cards and lists above come and go with the open chat; unkeyed, Flutter would build the text
          // field again each time, and a new field holding the old focus is never linked to the system's text input)
          key: const ValueKey('message-box-row'),
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            // Attach sits outside the box, on its left; it stays level with the box's last line as the box grows.
            ...[
              Padding(
                padding: const EdgeInsets.only(bottom: _attachLift),
                child: AppIconButton(
                  key: const Key('attach'),
                  tooltip: 'Attach images or files (or paste / drop)',
                  icon: Icons.attach_file_rounded,
                  look: IconButtonLook.outlined,
                  round: true,
                  size: _attachSize,
                  onTap: _attaching ? null : () => unawaited(_pickFiles()),
                ),
              ),
              const SizedBox(width: _attachGap),
            ],
            Expanded(
              child: LookBox(
                padding: const EdgeInsets.fromLTRB(8, 6, 8, 6),
                fill: c.inputFill,
                edge: c.inputBorder,
                radius: 16,
                // It floats a little above the page.
                shadows: [
                  BoxShadow(
                    color: c.shadow.withValues(alpha: c.shadow.a * 0.6),
                    blurRadius: 18,
                    offset: const Offset(0, 6),
                  ),
                  BoxShadow(
                    color: c.shadow.withValues(alpha: c.shadow.a * 0.35),
                    blurRadius: 3,
                    offset: const Offset(0, 1),
                  ),
                ],
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    // The passages of replies quoted in this message, above its text.
                    for (var i = 0; i < rows.length; i++)
                      QuoteRowLine(
                        key: Key('quote-row-$i'),
                        row: rows[i],
                        focus: identical(rows[i], ref.read(draftRowsProvider.notifier).fresh),
                        onHover: (inside) => ref.read(quoteHoverProvider.notifier).set(inside ? _ChatPageState._placeOf(rows[i]) : null),
                        onTap: () => _ChatPageState._shown?._toQuote(rows[i]),
                        onComment: (comment) {
                          ref.read(draftRowsProvider.notifier).change(_draft, i, (r) => r.copyWith(comment: comment));
                          if (_attachError == quoteNeedsCommentText) setState(() => _attachError = null);
                        },
                        onSave: () {
                          ref.read(draftRowsProvider.notifier).change(_draft, i, (r) => r.copyWith(saved: true));
                          _focusBox();
                        },
                        onEdit: () => ref.read(draftRowsProvider.notifier).change(_draft, i, (r) => r.copyWith(saved: false)),
                        onRemove: () {
                          ref.read(quoteHoverProvider.notifier).set(null);
                          ref.read(draftRowsProvider.notifier).removeAt(_draft, i);
                        },
                      ),
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: [
                        const SizedBox(width: 8),
                        Expanded(
                          // Enter sends; Shift+Enter starts a new line; Ctrl/Cmd+V attaches clipboard images/files if
                          // present.
                          child: Actions(
                            actions: <Type, Action<Intent>>{
                              PasteTextIntent: CallbackAction<PasteTextIntent>(
                                onInvoke: (_) {
                                  unawaited(_handlePaste());
                                  return null;
                                },
                              ),
                            },
                            child: CallbackShortcuts(
                              bindings: {
                                const SingleActivator(LogicalKeyboardKey.enter): _send,
                                const SingleActivator(LogicalKeyboardKey.enter, control: true): _sendOrQueue,
                                if (_atOpen) ...{
                                  const SingleActivator(LogicalKeyboardKey.arrowDown): () => _moveAt(1),
                                  const SingleActivator(LogicalKeyboardKey.arrowUp): () => _moveAt(-1),
                                  const SingleActivator(LogicalKeyboardKey.tab): () {
                                    final selected = _atSelected();
                                    if (selected != null) _acceptAt(selected);
                                  },
                                  const SingleActivator(LogicalKeyboardKey.escape): _dismissAt,
                                },
                                if (_slashOpen) ...{
                                  const SingleActivator(LogicalKeyboardKey.arrowDown): () => _moveSlash(1),
                                  const SingleActivator(LogicalKeyboardKey.arrowUp): () => _moveSlash(-1),
                                  const SingleActivator(LogicalKeyboardKey.tab): () {
                                    final selected = _slashSelected();
                                    if (selected != null) _acceptSlash(selected);
                                  },
                                  const SingleActivator(LogicalKeyboardKey.escape): _dismissSlash,
                                },
                              },
                              child: TextField(
                                key: const Key('message-box'),
                                controller: _text,
                                focusNode: _focus,
                                // A waiting password ask disables the box (Stop stays usable) — only while its
                                // dialog is actually shown, never without a visible box.
                                enabled: pwAsk == null || _shownPasswordAsk != pwAsk.jobId,
                                autofocus: true,
                                // A click elsewhere (a chat in the sidebar, New chat, the chat area) leaves the cursor
                                // here; Flutter's desktop default drops it, and the drop + the take-back a moment later
                                // can leave the box unlinked from the system's text input (Linux / Wayland: typing goes
                                // nowhere until clicked). Whatever takes the keyboard itself (another text field, a
                                // reply being selected, a dialog) still takes the cursor.
                                onTapOutside: (_) {},
                                minLines: 1,
                                maxLines: 8,
                                style: TextStyle(fontSize: FontSizes.chat, color: c.text),
                                cursorColor: c.text,
                                decoration: InputDecoration(
                                  hintText: model != null && firstMessage ? sendToLoad(model) : 'Type a message',
                                  hintStyle: TextStyle(color: c.textMuted),
                                  border: InputBorder.none,
                                  isDense: true,
                                  contentPadding: const EdgeInsets.symmetric(vertical: 12),
                                ),
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        if (replyingHere)
                          AppIconButton(
                            key: const Key('pause'),
                            tooltip: 'Pause',
                            icon: Icons.pause_rounded,
                            look: IconButtonLook.outlined,
                            round: true,
                            onTap: () => ref.read(chatsProvider.notifier).pause(),
                          )
                        else
                          // Resume stands in for Send while the open chat's reply is paused and the box is empty;
                          // typing turns it back into Send (a new message goes as usual).
                          ValueListenableBuilder<TextEditingValue>(
                            valueListenable: _text,
                            builder: (context, value, _) {
                              final resumeHere =
                                  paused && value.text.isEmpty && attachments.isEmpty && rows.isEmpty;
                              if (resumeHere) {
                                return AppIconButton(
                                  key: const Key('resume'),
                                  tooltip: busy ?? 'Resume',
                                  icon: Icons.play_arrow_rounded,
                                  look: IconButtonLook.main,
                                  round: true,
                                  onTap: !legacyOpen && busy == null && hint == null
                                      ? () async {
                                          if (await _thinkingAgreed()) ref.read(chatsProvider.notifier).resume(model!.file);
                                        }
                                      : null,
                                );
                              }
                              return AppIconButton(
                                key: const Key('send'),
                                tooltip: rowWithoutComment
                                    ? quoteNeedsCommentText
                                    : replyingElsewhere && !legacyOpen && !benchmarking && !hosting
                                    ? 'Send (waits for the other reply)'
                                    : busy ?? 'Send',
                                icon: Icons.arrow_upward,
                                look: IconButtonLook.main,
                                round: true,
                                onTap:
                                    !legacyOpen &&
                                        !rowWithoutComment &&
                                        (busy == null && hint == null || replyingElsewhere && !benchmarking && !hosting)
                                    ? _send
                                    : null,
                              );
                            },
                          ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ],
    );
  }
}

/// Messages the harness holds until the reply's end, one line each above the box: a click or its X brings one back
/// to the box, and the model never gets it; delivery itself removes the line.
class _PendingFollowUpRows extends StatelessWidget {
  const _PendingFollowUpRows({required this.followUps, required this.onEdit});

  final List<String> followUps;
  final ValueChanged<String> onEdit;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    Widget row(String text, int index) => Padding(
      key: Key('pending-followup-$index'),
      padding: const EdgeInsets.only(bottom: 4),
      child: Row(
        children: [
          Expanded(
            child: MouseRegion(
              cursor: SystemMouseCursors.click,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () => onEdit(text),
                child: Text(
                  ChatsNotifier.typedText(text),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: FontSizes.ui, color: c.textSecondary),
                ),
              ),
            ),
          ),
          IconButton(
            key: Key('pending-followup-edit-$index'),
            icon: const Icon(Icons.close, size: 14),
            color: c.textMuted,
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(minWidth: 24, minHeight: 24),
            onPressed: () => onEdit(text),
          ),
        ],
      ),
    );
    return Column(
      key: const Key('pending-followups'),
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [for (var i = 0; i < followUps.length; i++) row(followUps[i], i)],
    );
  }
}

/// The messages waiting for their turn, one line each: a click or its X brings one back to the box, dragging
/// changes the order. On hold, a small line says so and offers Send next.
class _QueueRows extends ConsumerWidget {
  const _QueueRows({
    required this.chatId,
    required this.queue,
    required this.canSend,
    required this.onSendNext,
    required this.onEdit,
  });

  final String chatId;
  final ChatQueue queue;
  final bool canSend;
  final VoidCallback onSendNext;
  final void Function(QueuedMessage) onEdit;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = context.colors;
    final notifier = ref.read(queueProvider.notifier);
    final messages = queue.messages;
    final replyingId = ref.watch(chatsProvider.select((s) => s.replyingId));
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          // (another chat is replying: these go once its reply ends)
          if (queue.hold == null && replyingId != null && replyingId != chatId)
            Padding(
              key: const Key('queue-waits-other'),
              padding: const EdgeInsets.only(left: 4, bottom: 2),
              child: Text(
                "Waiting for the other chat's reply",
                style: TextStyle(fontSize: FontSizes.ui, color: c.textMuted),
              ),
            ),
          if (queue.hold != null)
            Row(
              children: [
                Padding(
                  padding: const EdgeInsets.only(left: 4),
                  child: Text('On hold', style: TextStyle(fontSize: FontSizes.ui, color: c.textMuted)),
                ),
                const Spacer(),
                AppButton(
                  key: const Key('queue-send-next'),
                  label: 'Send next',
                  dense: true,
                  onTap: canSend ? onSendNext : null,
                ),
              ],
            ),
          ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 172),
            child: ReorderableList(
              shrinkWrap: true,
              itemCount: messages.length,
              onReorderItem: (from, to) => notifier.move(chatId, [for (final m in messages) m.id], from, to),
              proxyDecorator: (child, _, _) => Material(type: MaterialType.transparency, child: child),
              itemBuilder: (context, i) => ReorderableDragStartListener(
                key: ValueKey(messages[i].id),
                index: i,
                enabled: messages.length > 1,
                child: _QueueRow(
                  message: messages[i],
                  onTap: () => onEdit(messages[i]),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _QueueRow extends StatelessWidget {
  const _QueueRow({required this.message, required this.onTap});

  final QueuedMessage message;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        key: Key('queued-${message.id}'),
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Container(
          margin: const EdgeInsets.only(bottom: 4),
          padding: const EdgeInsets.fromLTRB(12, 4, 4, 4),
          decoration: BoxDecoration(
            color: c.inputFill,
            border: Border.all(color: c.inputBorder),
            borderRadius: BorderRadius.circular(10),
          ),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  [
                    if (message.rows.isNotEmpty)
                      message.rows.length == 1 ? '“${quoteLabel(message.rows.single)}”' : '${message.rows.length} quotes',
                    if (message.text.isNotEmpty) message.text.replaceAll('\n', ' '),
                    if (message.attachments.isNotEmpty)
                      message.attachments.length == 1 ? message.attachments.single.name : '${message.attachments.length} files',
                  ].join(' · '),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: FontSizes.body, color: c.textSecondary),
                ),
              ),
              const SizedBox(width: 6),
              AppIconButton(
                key: Key('queued-edit-${message.id}'),
                tooltip: 'Edit',
                icon: Icons.close,
                round: true,
                muted: true,
                size: 24,
                iconSize: 14,
                tooltipWait: const Duration(milliseconds: 1500),
                onTap: onTap,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// The engine could not write the reply: what happened, its last lines of output, and Try again.
class _EngineFailureCard extends ConsumerWidget {
  const _EngineFailureCard(this.failure);

  final ReplyFailure failure;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = context.colors;
    // (Writing the reply again starts the engine, which a benchmark has.)
    final benchmarking = ref.watch(benchmarkProvider.select((s) => s.running)) ||
        ref.watch(serveProvider.select((s) => s.busy));
    return Container(
      key: const Key('engine-failure'),
      width: double.infinity,
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.fromLTRB(14, 10, 8, 8),
      decoration: BoxDecoration(
        color: c.inputFill,
        border: Border.all(color: c.inputBorder),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(child: SelectableText(failure.message, style: TextStyle(fontSize: FontSizes.body, height: 1.4, color: c.text))),
              // (A paused reply goes on with the message box's own Resume.)
              if (!failure.paused)
                AppButton(
                  key: const Key('engine-try-again'),
                  label: 'Try again',
                  onTap: benchmarking ? null : () => unawaited(ref.read(chatsProvider.notifier).retry()),
                ),
            ],
          ),
          if (failure.log.isNotEmpty)
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 130),
              child: SingleChildScrollView(
                reverse: true,
                child: SelectableText(
                  failure.log.join('\n'),
                  style: TextStyle(fontSize: FontSizes.small, height: 1.4, color: c.textMuted, fontFamily: codeFont),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// Why a message with a quote that has no comment does not go out.
const quoteNeedsCommentText = 'Each quote needs your comment';
