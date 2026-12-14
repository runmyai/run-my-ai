import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/attachments.dart';
import '../data/models.dart';
import '../data/storage.dart';
import 'chats.dart';
import 'providers.dart';

/// The draft key of a chat: its id, or for a section's new chat "new:chat" / "new:code".
String draftKey(String? chatId, ChatKind kind) => chatId ?? 'new:${kind.name}';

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
      final gone = [for (final k in state.keys) if (!k.startsWith('new:') && !ids.contains(k)) k];
      if (gone.isEmpty) return;
      _changed({...state}..removeWhere((k, _) => gone.contains(k)));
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
      final gone = [for (final k in state.keys) if (!k.startsWith('new:') && !ids.contains(k)) k];
      if (gone.isEmpty) return;
      for (final k in gone) {
        _evictRawBytes(state[k]);
      }
      state = {...state}..removeWhere((k, _) => gone.contains(k));
    });
    return const {};
  }

  List<ChatAttachment> of(String key) => state[key] ?? const [];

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
