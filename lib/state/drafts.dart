import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/attachments.dart';
import '../data/models.dart';
import '../data/quote_row.dart';
import '../data/storage.dart';
import 'chats.dart';
import 'providers.dart';

/// The draft key of a chat: its id, or for a section's new chat "new:chat" / "new:code". Everything in the message
/// box (its text, attachments and quoted rows) belongs to the version of the chat that was shown when it was typed:
/// [branch] is the number of the last message shown on that version (a message or a reply; null: the chat is empty),
/// so each numbered version - of a message or of a reply - has its own draft.
String draftKey(String? chatId, ChatKind kind, {int? branch}) =>
    chatId == null ? 'new:${kind.name}' : (branch == null ? chatId : '$chatId@$branch');

/// The draft key of the version of the open chat that is shown.
String shownDraftKey(ChatsState s) => draftKey(s.openId, s.kind, branch: lastShownNode(s.open?.messages ?? const []));

/// The id of the chat a draft key (of any version, or of an edit) belongs to.
String chatOfDraftKey(String key) => key.replaceFirst(RegExp(r'@(edit)?\d+$'), '');

/// Whether a draft key belongs to a chat that is gone (the section drafts of new chats belong to none).
bool _gone(String key, Set<String> ids) => !key.startsWith('new:') && !ids.contains(chatOfDraftKey(key));

/// The unsent text in each chat's message box (and in each section's new chat), by [draftKey]. Saved to
/// drafts.json half a second after the typing stops (and when the app closes); a deleted chat's draft goes with it.
class DraftsNotifier extends Notifier<Map<String, String>> {
  Timer? _save;
  late Storage _storage;

  /// The drafts as last changed (what a save writes).
  Map<String, String> _latest = const {};

  @override
  Map<String, String> build() {
    // A chat deleted: its draft too.
    ref.listen(chatsProvider.select((s) => s.chats), (_, chats) {
      final ids = {for (final c in chats) c.id};
      final gone = [for (final k in state.keys) if (_gone(k, ids)) k];
      if (gone.isEmpty) return;
      _changed({...state}..removeWhere((k, _) => gone.contains(k)));
    });
    // The version shown grew or shrank (a message sent on it, a reply written or dropped, steering read back): its key
    // moves on and what is in the box goes along. Another version shown (neither branch holds the other's last message)
    // keeps each draft where it was typed.
    var shownBefore = shownNodes(ref.read(chatsProvider).open?.messages ?? const []);
    ref.listen(chatsProvider.select((s) => (chat: s.openId, kind: s.kind, last: lastShownNode(s.open?.messages ?? const []))),
        (prev, next) {
      final before = shownBefore;
      final now = shownNodes(ref.read(chatsProvider).open?.messages ?? const []);
      shownBefore = now;
      if (prev == null || next.chat == null || prev.chat != next.chat || prev.last == next.last) return;
      final sameLine = prev.last == null || now.contains(prev.last) || (next.last != null && before.contains(next.last));
      if (!sameLine) return;
      final from = draftKey(prev.chat, prev.kind, branch: prev.last);
      final to = draftKey(next.chat, next.kind, branch: next.last);
      move(from, to);
      ref.read(draftAttachmentsProvider.notifier).move(from, to);
      ref.read(draftRowsProvider.notifier).move(from, to);
    });
    ref.onDispose(() {
      if (_save?.isActive ?? false) _write();
      _save?.cancel();
    });
    _storage = ref.read(storageProvider);
    return _latest = _storage.readDrafts();
  }

  /// Sets the draft of [key] (empty: none).
  void set(String key, String text) {
    if ((state[key] ?? '') == text) return;
    _changed(text.isEmpty ? ({...state}..remove(key)) : {...state, key: text});
  }

  /// The draft of [from] becomes [to]'s, unless [to] has one of its own.
  void move(String from, String to) {
    final text = state[from];
    if (from == to || text == null || (state[to] ?? '').isNotEmpty) return;
    _changed({...state, to: text}..remove(from));
  }

  /// A draft saved before drafts were kept per version is under the chat's id alone: it becomes the draft of [key],
  /// the version shown (unless that one has a different draft of its own).
  void adopt(String key) {
    final old = chatOfDraftKey(key);
    final text = state[old];
    if (old == key || text == null || (state[key] != null && state[key] != text)) return;
    _changed({...state, key: text}..remove(old));
  }

  void _changed(Map<String, String> drafts) {
    state = _latest = drafts;
    _save?.cancel();
    _save = Timer(const Duration(milliseconds: 500), _write);
  }

  void _write() => _storage.writeDrafts(_latest);
}

final draftsProvider = NotifierProvider<DraftsNotifier, Map<String, String>>(DraftsNotifier.new);

/// Pending image/file attachments per draft key (`chatId` or `new:chat` / `new:code`).
class DraftAttachmentsNotifier extends Notifier<Map<String, List<ChatAttachment>>> {
  /// Original unsaved clipboard image bytes by attachment id so cycling `Compact <-> High Text` before send always
  /// re-encodes from the crisp original rather than an already-downscaled buffer. Never persisted to disk.
  final Map<String, Uint8List> _rawSourceBytes = {};

  @override
  Map<String, List<ChatAttachment>> build() {
    ref.listen(chatsProvider.select((s) => s.chats), (_, chats) {
      final ids = {for (final c in chats) c.id};
      final gone = [for (final k in state.keys) if (_gone(k, ids)) k];
      if (gone.isEmpty) return;
      for (final k in gone) {
        _evictRawBytes(state[k]);
      }
      state = {...state}..removeWhere((k, _) => gone.contains(k));
    });
    return const {};
  }

  List<ChatAttachment> of(String key) => state[key] ?? const [];

  /// The attachments of [from] become [to]'s, unless [to] has some of its own.
  void move(String from, String to) {
    final list = state[from];
    if (from == to || list == null || (state[to] ?? const []).isNotEmpty) return;
    state = {...state, to: list}..remove(from);
  }

  void rememberRawBytes(String attachmentId, Uint8List bytes) {
    _rawSourceBytes[attachmentId] = bytes;
  }

  Uint8List? rawBytesOf(String attachmentId) => _rawSourceBytes[attachmentId];

  void _evictRawBytes(List<ChatAttachment>? items) {
    if (items == null) return;
    for (final a in items) {
      _rawSourceBytes.remove(a.id);
    }
  }

  void addAll(String key, List<ChatAttachment> items) {
    if (items.isEmpty) return;
    state = {...state, key: [...?state[key], ...items]};
  }

  void replace(String key, String attachmentId, ChatAttachment updated) {
    final list = state[key];
    if (list == null) return;
    state = {
      ...state,
      key: [for (final a in list) a.id == attachmentId ? updated : a],
    };
  }

  void remove(String key, String attachmentId) {
    _rawSourceBytes.remove(attachmentId);
    final list = state[key];
    if (list == null) return;
    final next = [for (final a in list) if (a.id != attachmentId) a];
    if (next.isEmpty) {
      state = {...state}..remove(key);
    } else {
      state = {...state, key: next};
    }
  }

  void clear(String key) {
    _evictRawBytes(state[key]);
    if (!state.containsKey(key)) return;
    state = {...state}..remove(key);
  }
}

final draftAttachmentsProvider =
    NotifierProvider<DraftAttachmentsNotifier, Map<String, List<ChatAttachment>>>(DraftAttachmentsNotifier.new);

/// The passages of replies quoted in the message box ("Ask about this"), as rows, per draft key. In memory only,
/// like the attachments (drafts.json holds the text draft). A row is added with its comment field open; saving it
/// shows it compact, and Edit opens it again.
class DraftRowsNotifier extends Notifier<Map<String, List<QuoteRow>>> {
  @override
  Map<String, List<QuoteRow>> build() {
    ref.listen(chatsProvider.select((s) => s.chats), (_, chats) {
      final ids = {for (final c in chats) c.id};
      final gone = [for (final k in state.keys) if (_gone(k, ids)) k];
      if (gone.isEmpty) return;
      state = {...state}..removeWhere((k, _) => gone.contains(k));
    });
    return const {};
  }

  List<QuoteRow> of(String key) => state[key] ?? const [];

  void add(String key, QuoteRow row) {
    if (row.quote.trim().isEmpty) return;
    fresh = row;
    set(key, [...of(key), row]);
  }

  /// The row added last ("Ask about this"): its comment field takes the cursor when it is first drawn.
  QuoteRow? fresh;

  /// Changes the row at [index] (nothing when there is none).
  void change(String key, int index, QuoteRow Function(QuoteRow) update) {
    final list = of(key);
    if (index < 0 || index >= list.length) return;
    set(key, [for (var i = 0; i < list.length; i++) i == index ? update(list[i]) : list[i]]);
  }

  void removeAt(String key, int index) {
    final list = of(key);
    if (index < 0 || index >= list.length) return;
    set(key, [for (var i = 0; i < list.length; i++) if (i != index) list[i]]);
  }

  /// Sets the rows of [key] (none: they are gone).
  void set(String key, List<QuoteRow> rows) {
    state = rows.isEmpty ? ({...state}..remove(key)) : {...state, key: rows};
  }

  void clear(String key) => set(key, const []);

  /// The rows of [from] become [to]'s, unless [to] has some of its own.
  void move(String from, String to) {
    final list = state[from];
    if (from == to || list == null || of(to).isNotEmpty) return;
    state = {...state, to: list}..remove(from);
  }
}

final draftRowsProvider = NotifierProvider<DraftRowsNotifier, Map<String, List<QuoteRow>>>(DraftRowsNotifier.new);

/// The quoted passage the pointer is over in a row (in the message box or in a sent message): the reply [node] it is
/// from and where in that reply's text, so the reply can draw it highlighted. Null: none.
class QuoteHoverNotifier extends Notifier<({int node, int from, int to})?> {
  @override
  ({int node, int from, int to})? build() => null;

  void set(({int node, int from, int to})? place) => state = place;
}

final quoteHoverProvider = NotifierProvider<QuoteHoverNotifier, ({int node, int from, int to})?>(QuoteHoverNotifier.new);
