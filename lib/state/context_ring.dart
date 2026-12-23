import 'dart:async';

import 'library.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../harness/harness_chat_client.dart';
import 'chats.dart';

/// Compact now works once the chat fills this much of its context; below it the button is greyed out.
const compactFromShare = 0.1;

/// A chat that fills this much of its context is compacted by itself (the harness's own limit): a context length it
/// would fill this far cannot be picked.
const compactsAtShare = 0.85;

/// The breakdown rows as the card shows them (earlier null until a compaction exists).
typedef ContextRows = ({int instructions, int? earlier, int chat, int files});

/// What the ring and its card show right now: the token total, the window it fills, and
/// (once fetched on card open) the exact breakdown.
class ContextRingState {
  const ContextRingState({
    this.tokens,
    this.window,
    this.exact = false,
    this.rows,
    this.compactQueued = false,
    this.compacting = false,
    this.cardOpen = false,
    this.breakdownLoading = false,
  });

  final int? tokens;
  final int? window;

  /// A compaction is running right now (disables Compact now).
  final bool compacting;

  /// Whether [rows] are exact engine counts (vs the estimator fallback).
  final bool exact;

  final ContextRows? rows;

  /// A Compact-now tap is waiting: for the reply's next pause, or for another chat's reply to end.
  final bool compactQueued;
  final bool cardOpen;
  final bool breakdownLoading;

  bool sameAs(ContextRingState o) =>
      tokens == o.tokens &&
      window == o.window &&
      exact == o.exact &&
      rows == o.rows &&
      compactQueued == o.compactQueued &&
      compacting == o.compacting &&
      cardOpen == o.cardOpen &&
      breakdownLoading == o.breakdownLoading;
}

/// The ring's numbers (design section 7): the anchor is the harness session stats'
/// context usage; while reading the ring follows the prompt progress, while writing it
/// advances by the predicted count, and after a compaction the anchor is dropped until
/// the exact breakdown re-counts the new context. Compact now binds first, then runs:
/// at once when idle, at the next pause of this chat's reply, after another chat's.
class ContextRingNotifier extends Notifier<ContextRingState> {
  HarnessChatClient? _client;
  String? _openId;
  int? _anchorTokens;
  int? _anchorWindow;
  ({int tokens, int contextWindow, bool exact, ContextRows rows})? _breakdown;
  var _wasCompacting = false;
  var _identityStale = false;
  var _compactQueued = false;

  /// The waiting compaction is already with the harness (it runs it at the reply's next pause).
  var _compactSent = false;
  var _cardOpen = false;
  var _breakdownLoading = false;

  @override
  ContextRingState build() {
    _client = ref.read(harnessChatClientProvider);
    final chats = ref.read(chatsProvider);
    _openId = chats.openId;
    _wasCompacting = chats.compactingHere;
    ref.listen(chatsProvider, _onChats);

    unawaited(_refreshAnchor());
    return _derive(chats);
  }

  void _onChats(ChatsState? prev, ChatsState next) {
    final openId = next.openId;
    if (openId != _openId) {
      _openId = openId;
      _anchorTokens = null;
      _anchorWindow = null;
      _breakdown = null;
      _identityStale = false;
      _compactQueued = false;
      _compactSent = false;
      _cardOpen = false;
      _wasCompacting = next.compactingHere;
      unawaited(_refreshAnchor());
    } else {
      if (!next.compactingHere && _wasCompacting) {
        // A compaction just landed: the old anchor (and the last reply's identity) describe
        // the pre-compaction context — drop both and re-count exactly.
        _anchorTokens = null;
        _identityStale = true;
        unawaited(_refreshAnchor());
        unawaited(fetchBreakdown());
      }
      _wasCompacting = next.compactingHere;
      // A request begins: the engine may have been started again at another context size since the last count.
      if (next.replyingId == openId && prev?.promptProgress == null && next.promptProgress != null) {
        unawaited(_refreshAnchor());
      }
      // While the card is open its rows follow the reply too: counted again after each of its requests.
      if (_cardOpen && next.replyingId == openId && next.contextAt != prev?.contextAt) {
        final pp = next.promptProgress;
        if (pp == null || pp.processed >= pp.total) unawaited(fetchBreakdown());
      }
      if (prev != null && prev.replyingId != null && next.replyingId == null) {
        _identityStale = false;
        // The reply's last real size holds until the harness's own count comes (not the size before the reply).
        final at = next.contextAt;
        if (at != null && at.chatId == openId) _anchorTokens = at.tokens;
        unawaited(_refreshAnchor());
        if (_cardOpen) unawaited(fetchBreakdown());
        if (_compactQueued && !_compactSent) {
          _compactQueued = false;
          // (this chat's reply paused: the waiting compaction goes with it)
          final paused = prev.replyingId == openId && (next.open?.messages.lastOrNull?.stopped ?? false);
          if (!paused) unawaited(_runCompact());
        }
      }
    }
    _publish(next);
  }

  ContextRingState _derive(ChatsState chats) {
    final openId = chats.openId;
    final info = openId == null ? null : chats.byId(openId);
    var window = _anchorWindow ?? _breakdown?.contextWindow ?? info?.contextLength;
    int? tokens;
    final nothingYet = openId == null ||
        ((chats.open?.messages.isEmpty ?? false) &&
            chats.replyingId != openId &&
            _anchorTokens == null &&
            _breakdown == null);
    if (nothingYet) {
      // A chat with no messages yet has used nothing: 0 of the context it will run with.
      tokens = 0;
      window ??= ref.read(shownContextProvider)?.value;
    } else {
      if (chats.replyingId == openId) {
        final pp = chats.promptProgress;
        final at = chats.contextAt?.chatId == openId ? chats.contextAt : null;
        final speed = chats.speed;
        final written = speed != null && speed.chatId == openId && !speed.done ? speed.predictedTokens ?? 0 : 0;
        if (pp != null && pp.total > 0 && pp.processed < pp.total) {
          tokens = pp.processed;
        } else if (at != null) {
          // The last real size (a request's prompt, or a request that ended) and what was written since.
          tokens = at.tokens + (written > at.written ? written - at.written : 0);
        } else {
          final base = (pp != null && pp.total > 0 ? pp.total : null) ?? _anchorTokens ?? _breakdown?.tokens;
          final predicted =
              (chats.speed?.chatId == openId && chats.speed?.done == false) ? chats.speed?.predictedTokens : null;
          tokens = base == null ? null : base + (predicted ?? 0);
        }
      } else {
        tokens = _anchorTokens ??
            _breakdown?.tokens ??
            (_identityStale ? null : ref.read(chatsProvider.notifier).savedContextTokens(openId));
      }
    }
    return ContextRingState(
      tokens: tokens,
      window: (window != null && window > 0) ? window : null,
      exact: _breakdown?.exact ?? false,
      rows: _breakdown?.rows,
      compactQueued: _compactQueued,
      // (another chat's too: the harness does one at a time)
      compacting: chats.compacting || chats.idleCompacting != null,
      cardOpen: _cardOpen,
      breakdownLoading: _breakdownLoading,
    );
  }

  void _publish([ChatsState? chats]) {
    final next = _derive(chats ?? ref.read(chatsProvider));
    if (!next.sameAs(state)) state = next;
  }

  /// Whether the harness provably serves the open chat right now (stats and compact act
  /// on its current session only).
  bool get _boundToOpen {
    final chats = ref.read(chatsProvider);
    return chats.openId != null && ref.read(chatsProvider.notifier).harnessChatId == chats.openId;
  }

  Future<void> _refreshAnchor() async {
    final client = _client;
    final openId = ref.read(chatsProvider).openId;
    if (client == null || openId == null || !_boundToOpen) return;
    try {
      final stats = await client.getSessionStats();
      if (!ref.mounted || ref.read(chatsProvider).openId != openId || !_boundToOpen) return;
      _anchorTokens = stats.tokens;
      _anchorWindow = stats.contextWindow > 0 ? stats.contextWindow : null;
    } catch (e) {
      debugPrint('Run My AI: the context anchor could not be read: $e');
      return;
    }
    _publish();
  }

  /// Fetches the exact breakdown (on card open, and after a compaction lands). A chat the harness has not open is
  /// opened in it first (it never starts the model; without the model the rows are estimates), unless another
  /// chat's reply holds the harness.
  Future<void> fetchBreakdown() async {
    final client = _client;
    if (client == null || _breakdownLoading) return;
    final chats = ref.read(chatsProvider);
    final openId = chats.openId;
    if (openId == null || (chats.open?.messages.isEmpty ?? true)) return;
    if (!_boundToOpen) {
      if (chats.replyingId != null && chats.replyingId != openId) return;
      _breakdownLoading = true;
      _publish();
      final bound = await ref.read(chatsProvider.notifier).ensureHarnessOnChat(openId);
      _breakdownLoading = false;
      if (!ref.mounted || !bound || ref.read(chatsProvider).openId != openId) {
        _publish();
        return;
      }
      unawaited(_refreshAnchor());
    }
    _breakdownLoading = true;
    _publish();
    try {
      final d = await client.contextUsage();
      if (!ref.mounted || ref.read(chatsProvider).openId != openId) return;
      _breakdown = (
        tokens: d.tokens,
        contextWindow: d.contextWindow,
        exact: d.exact,
        rows: (instructions: d.instructions, earlier: d.earlier, chat: d.chat, files: d.files),
      );
    } catch (e) {
      debugPrint('Run My AI: the context breakdown could not be read: $e');
    } finally {
      _breakdownLoading = false;
      _publish();
    }
  }

  /// Toggles the card; opening it fetches the exact breakdown.
  void toggleCard() {
    _cardOpen = !_cardOpen;
    _publish();
    if (_cardOpen) unawaited(fetchBreakdown());
  }

  /// Compact now: runs at once when idle and at the next pause of this chat's reply (the harness waits for it and
  /// the reply goes on); another chat's reply is waited for. Never acts on another chat's session.
  Future<void> requestCompact() async {
    final chats = ref.read(chatsProvider);
    final openId = chats.openId;
    if (openId == null || chats.compacting || chats.idleCompacting != null || _compactQueued) return;
    if (chats.replyingId == null) return _runCompact();
    _compactQueued = true;
    _publish();
    if (chats.replyingId != openId || !_boundToOpen) return;
    _compactSent = true;
    await _runCompact();
    if (!ref.mounted || ref.read(chatsProvider).openId != openId) return;
    _compactQueued = _compactSent = false;
    _publish();
  }

  Future<void> _runCompact() async {
    final client = _client;
    final chats = ref.read(chatsProvider);
    final openId = chats.openId;
    if (client == null || openId == null) return;
    try {
      if (chats.replyingId == null) {
        await ref.read(chatsProvider.notifier).compactIdle(openId);
      } else {
        await client.compact();
      }
    } catch (e) {
      debugPrint('Run My AI: the context could not be compacted: $e');
    }
  }
}

/// The ring's numbers for the open chat.
final contextRingProvider = NotifierProvider<ContextRingNotifier, ContextRingState>(ContextRingNotifier.new);
