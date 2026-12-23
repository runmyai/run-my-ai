import 'dart:convert';
import 'dart:typed_data';

import 'attachments.dart';
import 'models.dart';
import 'quote_row.dart';
import 'reply_stats.dart';

/// The part of a chat file the chat list needs: its [ChatInfo] and pin, without its messages (and without
/// decoding any image bytes) — what scanning many chat files for the index reads.
class ChatFileInfo {
  const ChatFileInfo(
    this.info, {
    this.pin,
    required this.formatVersion,
    this.pcId,
  });

  final ChatInfo info;
  final int? pin;
  final int formatVersion;
  final String? pcId;
}

/// A chat file made by a newer version of the app (its `runmyai-header` format version is higher than this reader
/// supports): the chat is reported as made by a newer version and is not parsed further.
class ChatFileTooNewException extends FormatException {
  ChatFileTooNewException(this.formatVersion)
    : super(
        'chat file format $formatVersion is newer than the supported ${ChatFile.supportedFormatVersion}',
      );

  final int formatVersion;
}

/// A chat as its `chat.jsonl` holds it, read into the shapes the chat list and chat screen use (see [ChatDb]'s
/// index): the file is Pi's header line plus entries, plus hidden `runmyai-*` custom entries for everything the
/// app keeps that Pi does not (the chat snapshot, reply stats, attachments, quoted rows, shown versions, branch conversation
/// ids, half replies, damaged notes).
///
/// Read-only: nothing here writes. Lines that are not JSON objects are skipped (the harness repairs damaged
/// files; the reader only ever reads). A value of the wrong type in a `runmyai-*` payload is treated as absent,
/// so a hand-edited file degrades instead of failing.
///
/// Places are computed over message entries only: hidden entries are links in Pi's parent chain, so a message's
/// place is its nearest `message` ancestor (walking `parentId` past every other entry), and the versions at a
/// place are the messages whose place it is, in file order. A message's node number is its index among the
/// file's message entries, in file order.
class ChatFile {
  const ChatFile._({
    required this.info,
    required this.pin,
    required this.formatVersion,
    required this.pcId,
    required this.messages,
    required this.path,
    required this.notes,
    required this.parents,
    required this.shownByPlace,
    required this.bashRuns,
    required this.turnSteps,
    this.resumedNodes = const {},
    this.contextTokens,
    this.ranThinking,
  });

  /// The chat's real size after its last engine request on the shown path (that request's prompt and what it
  /// wrote, as the engine counted it); null before any.
  final int? contextTokens;

  /// The thinking its last reply ran with: 'off', 'on' (a model without levels) or the level; null when not known.
  final String? ranThinking;

  /// The `runmyai-header` format version this reader supports.
  static const supportedFormatVersion = 1;

  /// The chat as the list shows it: title from the latest `session_info`, created from the header, updated the time
  /// of the newest message (or of a later unarchiving, which counts as a use; a rename, pin, archive or move in the
  /// list does not), and kind / archived / sort / model / context from the latest `runmyai-chat`
  /// snapshot (all of its fields absent in a file with no snapshot).
  final ChatInfo info;

  /// The chat's place among the pinned (from the `runmyai-chat` snapshot); null when it is not pinned.
  final int? pin;

  /// The file's own format version (the `runmyai-header` entry's; 1 when it has none).
  final int formatVersion;

  /// The id of the PC that made the file (from the `runmyai-header` entry); null when it has none.
  final String? pcId;

  /// Every message of every version, in file order, with its node number, its version among the ones at its
  /// place, its effective conversation id (null: the chat's own id), bookmark, thinking, stopped flag, stats,
  /// thinking time and attachments filled in.
  final List<ChatMessage> messages;

  /// The messages shown: the path through the versions (the last choice at each place, else the newest), with a
  /// half reply joined from `runmyai-partial` deltas as a stopped reply where a reply never reached the file.
  final ChatPath path;

  /// The damaged-message notes, in file order.
  final List<ChatFileNote> notes;

  /// The `!` commands run in this chat, in file order (their entries are not messages).
  final List<BashRun> bashRuns;

  /// Each finished turn's steps by its final assistant message's node (thinking segments and
  /// tool calls, in order — the same shapes the live accumulator builds).
  final Map<int, List<StepData>> turnSteps;

  /// Each message's place, parallel to [messages]: the node of the message it follows (null: it starts the
  /// chat). The tree the shown path walks, as numbers.
  final List<int?> parents;

  /// Paused replies a Resume continued (a `runmyai-resumed` entry names each): kept in [messages] for the node
  /// numbers, but never a version at their place (the continued reply stands for them, so no "1/2").
  final Set<int> resumedNodes;

  /// The version chosen at each place that has a choice, by place node (null key: the chat start) to the chosen
  /// version's node; a place with no choice here shows its newest version.
  final Map<int?, int> shownByPlace;

  /// Parses [source] (a whole `chat.jsonl`). With [decodeImages] false the image parts keep their records
  /// (size, tokens, detail) but carry no bytes: what the index needs when it reads a file to index it.
  ///
  /// Throws a [ChatFileTooNewException] when a `runmyai-header` entry says the file was made by a newer version,
  /// and a [FormatException] when the file has no session header at all.
  factory ChatFile.parse(String source, {bool decodeImages = true}) =>
      _parse(source, decodeImages: decodeImages, infoOnly: false);

  /// Reads only the [ChatFileInfo] of [source]: the same errors as [ChatFile.parse], without converting its
  /// messages or decoding any image bytes.
  static ChatFileInfo parseInfo(String source) {
    final chat = _parse(source, decodeImages: false, infoOnly: true);
    return ChatFileInfo(
      chat.info,
      pin: chat.pin,
      formatVersion: chat.formatVersion,
      pcId: chat.pcId,
    );
  }

  static ChatFile _parse(
    String source, {
    required bool decodeImages,
    required bool infoOnly,
  }) {
    final entries = <Map<String, Object?>>[];
    var formatVersion = supportedFormatVersion;
    String? pcId;
    var headerEntrySeen = false;
    for (final line in source.split('\n')) {
      if (line.trim().isEmpty) continue;
      final Object? decoded;
      try {
        decoded = jsonDecode(line);
      } on FormatException {
        continue; // A malformed line (a torn write): the harness repairs files, the reader skips what it cannot read.
      }
      if (decoded is! Map) continue;
      final entry = decoded.cast<String, Object?>();
      entries.add(entry);
      if (entry['type'] == 'custom' &&
          entry['customType'] == 'runmyai-header') {
        final data = entry['data'];
        final version = data is Map ? data['formatVersion'] : null;
        if (version is num && version > supportedFormatVersion) {
          throw ChatFileTooNewException(version.toInt());
        }
        if (!headerEntrySeen && data is Map) {
          headerEntrySeen = true;
          if (version is num) formatVersion = version.toInt();
          if (data['pcId'] case final String id) pcId = id;
        }
      }
    }

    String? idOf(Map<String, Object?> e) =>
        e['id'] is String ? e['id'] as String : null;
    String? parentOf(Map<String, Object?> e) =>
        e['parentId'] is String ? e['parentId'] as String : null;
    Map<String, Object?>? dataOf(Map<String, Object?> e) =>
        e['data'] is Map ? (e['data'] as Map).cast<String, Object?>() : null;
    bool isCustom(Map<String, Object?> e, String type) =>
        e['type'] == 'custom' && e['customType'] == type;

    // The session header: the first session entry.
    Map<String, Object?>? header;
    for (final e in entries) {
      if (e['type'] == 'session' && idOf(e) != null) {
        header = e;
        break;
      }
    }
    if (header == null) {
      throw const FormatException('no session header in chat file');
    }
    final chatId = idOf(header)!;

    int? timeOf(Map<String, Object?> e) => e['timestamp'] is String
        ? DateTime.tryParse(e['timestamp'] as String)?.millisecondsSinceEpoch
        : null;
    var created = timeOf(header);
    var updated = created ?? 0;
    var archived = false;
    // (A chat without a message, converted from an old one: its newest entry.)
    final empty = !entries.any((e) => e['type'] == 'message');
    for (final e in entries) {
      final t = timeOf(e);
      created ??= t;
      var used = empty || e['type'] == 'message';
      if (isCustom(e, 'runmyai-chat')) {
        final now = dataOf(e)?['archivedAt'] != null;
        used = empty || archived && !now;
        archived = now;
      }
      if (used && t != null && t > updated) updated = t;
    }
    created ??= 0;
    if (updated < created) updated = created;

    // Every entry by id (the first of an id wins), for walking parent chains.
    final byId = <String, Map<String, Object?>>{};
    for (final e in entries) {
      final id = idOf(e);
      if (id != null) byId.putIfAbsent(id, () => e);
    }

    bool isMessage(Map<String, Object?> e) {
      final m = e['message'];
      return e['type'] == 'message' &&
          m is Map &&
          (m['role'] == 'user' || m['role'] == 'assistant');
    }

    /// The nearest message ancestor of the entry [from] (the walk starts at its parent, or at [from] itself
    /// when [self] is set): null at the chat start, or where the chain is broken.
    String? nearestMessageAncestor(String from, {bool self = false}) {
      final seen = <String>{};
      var at = self ? from : parentOf(byId[from] ?? const <String, Object?>{});
      var steps = 0;
      while (at != null && steps++ <= entries.length + 1) {
        final e = byId[at];
        if (e == null || !seen.add(at)) return null;
        if (isMessage(e)) return at;
        at = parentOf(e);
      }
      return null;
    }

    bool isWakeNews(Map<String, Object?> e) {
      final details = e['details'];
      return e['type'] == 'custom_message' &&
          e['customType'] == 'runmyai-job-notice' &&
          details is Map &&
          details['wake'] == true;
    }

    /// Whether finished-job news that started a reply of its own lies between the entry [id] and the message
    /// before it (the reply it starts is apart from the one before).
    bool afterWakeNews(String id) {
      final seen = <String>{};
      var at = parentOf(byId[id] ?? const <String, Object?>{});
      while (at != null && seen.add(at)) {
        final e = byId[at];
        if (e == null || isMessage(e)) return false;
        if (isWakeNews(e)) return true;
        at = parentOf(e);
      }
      return false;
    }

    // Chat-level latest-wins entries, resolved over the whole file in file order: the title (the last name a
    // session_info carries) and the chat snapshot (the last one, whole, its wrong-typed fields absent).
    var title = '';
    Map<String, Object?>? snapshot;
    for (final e in entries) {
      if (e['type'] == 'session_info' && e['name'] is String) {
        title = e['name'] as String;
      }
      if (isCustom(e, 'runmyai-chat')) snapshot = dataOf(e);
    }
    DateTime? atTime(Object? v) => v is String ? DateTime.tryParse(v) : null;
    String? stringOf(Object? v) => v is String ? v : null;
    num? numberOf(Object? v) => v is num ? v : null;
    final allowedReads = <String>{
      for (final f in snapshot?['allowedReads'] as List? ?? const [])
        if (f is String) f,
    }.toList();
    final info = ChatInfo(
      id: chatId,
      title: title,
      createdAt: DateTime.fromMillisecondsSinceEpoch(created),
      updatedAt: DateTime.fromMillisecondsSinceEpoch(updated),
      kind: snapshot?['kind'] == 'code' ? ChatKind.code : ChatKind.chat,
      sort: numberOf(snapshot?['sort'])?.toDouble(),
      archivedAt: atTime(snapshot?['archivedAt']),
      modelId: stringOf(snapshot?['modelFileId']),
      contextLength: numberOf(snapshot?['contextLength'])?.toInt(),
      mainFolder: stringOf(snapshot?['mainFolder']),
      extraFolders: [
        for (final f in snapshot?['extraFolders'] as List? ?? const [])
          if (f is String) f,
      ],
      allowedReads: allowedReads,
    );
    final pin = numberOf(snapshot?['pin'])?.toInt();
    if (infoOnly) {
      return ChatFile._(
        info: info,
        pin: pin,
        formatVersion: formatVersion,
        pcId: pcId,
        messages: const [],
        path: const ChatPath([], 0),
        notes: const [],
        parents: const [],
        shownByPlace: const {},
        bashRuns: const [],
        turnSteps: const {},
      );
    }

    // Per-message satellites and chat-level choices, all keyed as their writers write them, latest per key wins.
    final statsOf = <String, (ReplyStats?, int?)>{};
    final attachmentsOf = <String, List<Map<String, Object?>>>{};
    final rowsOf = <String, List<QuoteRow>>{};
    final bookmarkOf = <String, bool>{};
    // (a null choice: a rewind, nothing written after that place before it is shown)
    final shownOf = <String?, String?>{};
    final rewoundAt = <String?, int>{};
    final convAt = <String, String>{};
    final partialOf = <String, (String, String)>{};
    final partialSeqOf = <String, int>{};
    final interruptedOf = <String>{};
    final resumedIds = <String>{};
    // What the user actually typed for a note-carrying steering entry, by that entry's id: the persisted
    // user entry keeps the model's steering note (replay stays byte-identical); the screen shows this.
    final steerTextOf = <String, String>{};
    // Thinking-case steering display entries, by the assistant entry they follow.
    final steerAfter = <String, List<String>>{};
    // Password-fill display entries, counted by the message entry they follow.
    final passwordEnteredAfter = <String, int>{};
    for (final (at, e) in entries.indexed) {
      final data = dataOf(e);
      if (e['type'] == 'custom' && data != null) {
        switch (e['customType']) {
          case 'runmyai-reply-stats':
            final target = data['entryId'];
            if (target is String) {
              ReplyStats? stats;
              final raw = data['stats'];
              if (raw is Map) {
                try {
                  stats = ReplyStats.fromJson(raw.cast<String, Object?>());
                } on TypeError {
                  stats = null;
                }
              }
              statsOf[target] = (
                stats,
                numberOf(data['thinkingMillis'])?.toInt(),
              );
            }
          case 'runmyai-attachments':
            final target = data['entryId'];
            final raw = data['attachments'];
            if (target is String && raw is List) {
              attachmentsOf[target] = [
                for (final a in raw)
                  if (a is Map) a.cast<String, Object?>(),
              ];
            }
          case 'runmyai-rows':
            final target = data['entryId'];
            if (target is String) rowsOf[target] = quoteRowsFromJson(data['rows']);
          case 'runmyai-shown':
            final child = data['child'];
            final parent = data['parent'];
            if ((child is String || (child == null && data.containsKey('child'))) && (parent == null || parent is String)) {
              shownOf[parent as String?] = child as String?;
              if (child == null) rewoundAt[parent] = at;
            }
          case 'runmyai-branch':
            final at = data['at'];
            final conv = data['convId'];
            if (at is String && conv is String) convAt[at] = conv;
          case 'runmyai-interrupted':
            final target = data['entryId'];
            if (target is String) interruptedOf.add(target);
          case 'runmyai-resumed':
            final target = data['entryId'];
            if (target is String) resumedIds.add(target);
          case 'runmyai-steer-text':
            final target = data['entryId'];
            final typed = data['text'];
            if (target is String && typed is String) steerTextOf[target] = typed;
          case 'runmyai-password-entered':
            final id = idOf(e);
            final after = id == null ? null : nearestMessageAncestor(id);
            if (after != null) passwordEnteredAfter[after] = (passwordEnteredAfter[after] ?? 0) + 1;
          case 'runmyai-partial':
            final place = idOf(e) == null
                ? null
                : nearestMessageAncestor(idOf(e)!);
            if (place != null) {
              // Only the latest run counts: a delta whose seq restarts (0, or not greater than the one before
              // it at this place) is a new attempt at the same reply after a crash, and the earlier attempt's
              // text is dropped rather than glued onto it.
              final seq = numberOf(data['seq'])?.toInt();
              final previous = partialSeqOf[place];
              final restart =
                  seq != null &&
                  (seq == 0 || (previous != null && seq <= previous));
              final (text, thinking) = restart
                  ? ('', '')
                  : partialOf[place] ?? ('', '');
              if (seq != null) partialSeqOf[place] = seq;
              partialOf[place] = (
                text + (stringOf(data['textDelta']) ?? ''),
                thinking + (stringOf(data['thinkingDelta']) ?? ''),
              );
            }
        }
      } else if (e['type'] == 'custom_message' && e['customType'] == 'runmyai-steer') {
        final id = idOf(e);
        final after = id == null ? null : nearestMessageAncestor(id);
        final content = e['content'];
        final text = switch (content) {
          String s => s,
          List list => [
            for (final p in list)
              if (p is Map && p['type'] == 'text' && p['text'] is String) p['text'] as String,
          ].join(),
          _ => '',
        };
        if (after != null && text.isNotEmpty) {
          (steerAfter[after] ??= []).add(text);
        }
      } else if (e['type'] == 'label') {
        final target = e['targetId'];
        if (target is String) {
          if (e['label'] == 'bookmark') {
            bookmarkOf[target] = true;
          } else if (e['label'] == null) {
            bookmarkOf[target] = false;
          }
        }
      }
    }

    // The messages, in file order, grouped by place.
    final messageEntries = <Map<String, Object?>>[
      for (final e in entries)
        if (isMessage(e)) e,
    ];
    final placeOfMessage = <String, String?>{};
    final nodeOf = <String, int>{};
    final followers = <String?, List<String>>{};
    for (var i = 0; i < messageEntries.length; i++) {
      final e = messageEntries[i];
      final id = idOf(e);
      if (id == null) continue; // a message entry with no usable id is skipped, never fatal
      nodeOf[id] = i;
      final place = nearestMessageAncestor(id);
      placeOfMessage[id] = place;
      if (!resumedIds.contains(id)) (followers[place] ??= []).add(id);
    }
    int versionOf(String id) => followers[placeOfMessage[id]]?.indexOf(id) ?? 0;

    // A message written there after a rewind is shown again.
    for (final (at, e) in entries.indexed) {
      final id = idOf(e);
      final place = placeOfMessage[id];
      if (id != null && nodeOf.containsKey(id) && !resumedIds.contains(id) && shownOf.containsKey(place) &&
          shownOf[place] == null && at > rewoundAt[place]!) {
        shownOf.remove(place);
      }
    }

    // The choices as node numbers, for whoever rebuilds the tree from this file (a choice naming no version
    // at its place is dropped here, as the shown walk falls back to the newest there).
    // (a rewind's "nothing after this place" as -1)
    final shownByPlace = <int?, int>{
      for (final MapEntry(key: placeId, value: childId) in shownOf.entries)
        if (childId == null && (placeId == null || nodeOf[placeId] != null))
          (placeId == null ? null : nodeOf[placeId]): -1
        else if (childId != null &&
            nodeOf[childId] != null &&
            placeOfMessage[childId] == placeId &&
            (placeId == null || nodeOf[placeId] != null))
          (placeId == null ? null : nodeOf[placeId]): nodeOf[childId]!,
    };

    String? effectiveConvOf(String id) {
      var at = id;
      final seen = <String>{};
      for (var steps = 0; steps <= messageEntries.length + 1; steps++) {
        if (!seen.add(at)) return null;
        final conv = convAt[at];
        if (conv != null) return conv == chatId ? null : conv;
        final place = placeOfMessage[at];
        if (place == null) return null;
        at = place;
      }
      return null;
    }

    List<ChatAttachment> attachmentsFor(
      String entryId,
      List<Map<String, Object?>> imageParts,
    ) {
      final saved = attachmentsOf[entryId];
      if (saved == null) return const [];
      var taken = 0;
      return [
        for (final raw in saved)
          if (_attachmentOrNull(raw) case final a?)
            a.copyWith(
              imageParts: [
                for (final part in a.imageParts)
                  _mergedPart(
                    part,
                    taken < imageParts.length ? imageParts[taken++] : null,
                    decodeImages: decodeImages,
                  ),
              ],
            ),
      ];
    }

    final converted = <String, ChatMessage>{};
    final messages = <ChatMessage>[];
    final parents = <int?>[];
    for (final e in messageEntries) {
      final id = idOf(e);
      if (id == null) continue;
      final m = (e['message'] as Map).cast<String, Object?>();
      final role = m['role'] == 'user' ? Role.user : Role.assistant;
      final content = m['content'];
      var text = '';
      var thinking = '';
      var stopped = false;
      var attachments = const <ChatAttachment>[];
      if (content is String) {
        text = content;
      } else if (content is List) {
        final parts = [
          for (final p in content)
            if (p is Map) p.cast<String, Object?>(),
        ];
        if (role == Role.user) {
          final imageParts = [
            for (final p in parts)
              if (p['type'] == 'image') p,
          ];
          attachments = attachmentsFor(id, imageParts);
          // The text an attachment contributed (its file block, its tall/PDF marker) is not the message's text:
          // what the user wrote is what is left, in the order it was sent (attachments first, the text last).
          text = [
            for (final p in parts)
              if (p['type'] == 'text' &&
                  p['text'] is String &&
                  !attachments.any((a) => a.contributed(p['text'] as String)))
                p['text'] as String,
          ].join();
        } else {
          text = [
            for (final p in parts)
              if (p['type'] == 'text' && p['text'] is String)
                p['text'] as String,
          ].join();
          thinking = [
            for (final p in parts)
              if (p['type'] == 'thinking' && p['thinking'] is String)
                p['thinking'] as String,
          ].join();
        }
      }
      if (role == Role.assistant) stopped = m['stopReason'] == 'aborted';
      // A steering entry carrying the model's note shows what the user typed instead (its file text
      // stays the note, for replay); attachments and node are untouched.
      if (role == Role.user && steerTextOf[id] != null) text = steerTextOf[id]!;
      // The quoted passages went to the model in front of the text: the message shows them as rows.
      final rows = role == Role.user ? rowsOf[id] ?? const <QuoteRow>[] : const <QuoteRow>[];
      text = withoutRows(rows, text);
      final (stats, thinkingMillis) = statsOf[id] ?? (null, null);
      final place = placeOfMessage[id];
      parents.add(place == null ? null : nodeOf[place]);
      final message = ChatMessage(
        role,
        text,
        bookmark: bookmarkOf[id] ?? false,
        thinking: thinking,
        thinkingMillis: thinkingMillis,
        stopped: stopped,
        interrupted: interruptedOf.contains(id),
        node: nodeOf[id],
        version: versionOf(id),
        versions: followers[place]?.length ?? 1,
        conv: effectiveConvOf(id),
        stats: stats,
        attachments: attachments,
        rows: rows,
        wake: role == Role.assistant && afterWakeNews(id),
      );
      converted[id] = message;
      messages.add(message);
    }

    // The shown path: at each place the last choice there, else the newest version. A half reply (partial
    // deltas at a shown user message no reply entry follows) is joined after it as a stopped reply.
    final shown = <ChatMessage>[];
    final shownIds = <String?>[];
    var halfReplyShown = false;
    String? place;
    for (var steps = 0; steps <= messages.length; steps++) {
      final versions = followers[place];
      if (versions == null || versions.isEmpty) break;
      if (shownOf.containsKey(place) && shownOf[place] == null) break;
      final chosen = shownOf[place];
      final pick = versions.contains(chosen) ? chosen! : versions.last;
      final message = converted[pick]!;
      shown.add(message);
      shownIds.add(pick);
      // Thinking-case steering displays as the user's message right after the
      // reply it interrupted (display-only entries, no node of their own).
      if (message.role == Role.assistant) {
        for (final text in steerAfter[pick] ?? const <String>[]) {
          shown.add(ChatMessage(Role.user, text, conv: message.conv));
          shownIds.add(null);
        }
      }
      // A password fill recorded here: a display-only line after the
      // message it followed (never sent to the model).
      for (var i = 0; i < (passwordEnteredAfter[pick] ?? 0); i++) {
        shown.add(ChatMessage(Role.user, 'Password entered', note: true, conv: message.conv));
        shownIds.add(null);
      }
      final hasFollower = followers[pick]?.isNotEmpty ?? false;
      final partial = !hasFollower && message.role == Role.user
          ? partialOf[pick]
          : null;
      if (partial != null) {
        halfReplyShown = true;
        shown.add(
          ChatMessage(
            Role.assistant,
            partial.$1,
            thinking: partial.$2,
            stopped: true,
            node: messages.length,
            conv: message.conv,
          ),
        );
        shownIds.add(null);
      }
      place = pick;
    }

    final notes = <ChatFileNote>[];
    // A compaction (shortened messages, a summary, or both in a row) shows as one line where it sits in the chat; a
    // failed or stopped one (our custom entries) says why instead.
    bool isCompaction(Map<String, Object?> e) =>
        e['type'] == 'compaction' || (e['type'] == 'context_edit' && e['replacement'] != null);
    Map<String, Object?>? before;
    for (final e in entries) {
      final previous = before;
      before = e;
      if (isCompaction(e)) {
        if (previous != null && (isCompaction(previous) || isCustom(previous, 'runmyai-compact-failed'))) continue;
        final id = idOf(e);
        final after = id == null ? null : nearestMessageAncestor(id);
        notes.add(ChatFileNote.compacted(afterNode: after == null ? null : nodeOf[after]));
        continue;
      }
      if (e['type'] == 'custom' &&
          (e['customType'] == 'runmyai-compact-failed' || e['customType'] == 'runmyai-compact-stop')) {
        final data = e['data'];
        final reason = data is Map && data['reason'] is String ? data['reason'] as String : '';
        if (reason.isEmpty) continue;
        final id = idOf(e);
        final after = id == null ? null : nearestMessageAncestor(id);
        final text = e['customType'] == 'runmyai-compact-stop'
            ? reason
            : "Couldn't compact: $reason";
        notes.add(ChatFileNote(text, afterNode: after == null ? null : nodeOf[after]));
        continue;
      }
      if (e['type'] != 'custom_message' ||
          e['customType'] != 'runmyai-damaged') {
        continue;
      }
      final content = e['content'];
      final text = switch (content) {
        String s => s,
        List list => [
          for (final p in list)
            if (p is Map && p['type'] == 'text' && p['text'] is String)
              p['text'] as String,
        ].join(),
        _ => '',
      };
      final id = idOf(e);
      final after = id == null ? null : nearestMessageAncestor(id);
      notes.add(
        ChatFileNote(text, afterNode: after == null ? null : nodeOf[after]),
      );
    }

    // The user's own `!` commands, in file order (their entries are not messages, so they never
    // took a node or a place above; the run's place is the message it follows).
    final bashRuns = <BashRun>[];
    for (final e in entries) {
      if (e['type'] != 'message' || e['message'] is! Map) continue;
      final mm = (e['message'] as Map).cast<String, Object?>();
      if (mm['role'] != 'bashExecution') continue;
      bashRuns.add(
        BashRun(
          command: stringOf(mm['command']) ?? '',
          output: stringOf(mm['output']) ?? '',
          exitCode: numberOf(mm['exitCode'])?.toInt(),
          cancelled: mm['cancelled'] == true,
          placeNode: idOf(e) == null ? null : nodeOf[nearestMessageAncestor(idOf(e)!)],
        ),
      );
    }

    // Each finished turn's steps, keyed by its final shown assistant message's node: walk that
    // entry's parent chain back to the turn's first user message (a steering segment's user
    // message does not end the walk while an assistant entry stands deeper), collecting
    // thinking parts and tool calls/results in chain order.
    final turnSteps = <int, List<StepData>>{};
    {
      bool isRole(Map<String, Object?> e, String role) {
        final m = e['message'];
        return e['type'] == 'message' && m is Map && m['role'] == role;
      }

      // A message of the user's that came while the model was working (steering): it does not start a turn of its
      // own. It follows a tool's result, or a reply its arrival cut (marked interrupted), or carries what the user
      // typed under the model's note, or follows another such message (sent together). After a reply that ended,
      // a message of the user's starts a new turn.
      bool steeredIn(String id) {
        if (steerTextOf.containsKey(id)) return true;
        final seen = <String>{};
        var probe = parentOf(byId[id] ?? const <String, Object?>{});
        while (probe != null && seen.add(probe)) {
          final pe = byId[probe];
          if (pe == null) return false;
          if (isRole(pe, 'toolResult')) return true;
          if (isRole(pe, 'assistant')) {
            final m = pe['message'] as Map;
            return interruptedOf.contains(probe) || m['stopReason'] == 'toolUse';
          }
          if (isRole(pe, 'user')) return steeredIn(probe);
          probe = parentOf(pe);
        }
        return false;
      }

      DateTime? tsOf(Map<String, Object?> e) {
        final t = e['timestamp'];
        return t is String ? DateTime.tryParse(t) : null;
      }

      for (var i = 0; i < shown.length; i++) {
        final shownId = shownIds[i];
        if (shown[i].role != Role.assistant || shownId == null) continue;
        // Display-only note lines (a password fill) sit between messages and never end or continue a turn.
        var next = i + 1;
        while (next < shown.length && shown[next].note) {
          next++;
        }
        // (a steering message does not end the turn: its work goes on after it)
        final turnEnds = next == shown.length ||
            (shown[next].role == Role.user &&
                shown[next].node != null &&
                !(shownIds[next] != null && steeredIn(shownIds[next]!))) ||
            shown[next].wake;
        if (!turnEnds) continue;
        final back = <Map<String, Object?>>[];
        final seenIds = <String>{};
        var at = shownIds[i];
        int? boundary;
        while (at != null && seenIds.add(at)) {
          final e = byId[at];
          if (e == null) break;
          back.add(e);
          // A reply finished-job news started begins at the news: the steps before it are the earlier reply's.
          if (isWakeNews(e)) {
            boundary = back.length - 1;
            break;
          }
          if (isRole(e, 'user') && !steeredIn(at)) {
            boundary = back.length - 1;
            break;
          }
          at = parentOf(e);
        }
        if (boundary == null || boundary == 0) continue;
        final chain = back.sublist(0, boundary).reversed.toList();
        final steps = <StepData>[];
        final byCall = <String, int>{};
        void closeThinking(DateTime? atTs) {
          if (steps.isNotEmpty && steps.last.isThinking && steps.last.endedAt == null) {
            steps[steps.length - 1] = steps.last.copyWith(endedAt: atTs);
          }
        }

        var cumText = 0;
        for (final e in chain) {
          final m = e['message'];
          if (e['type'] != 'message' || m is! Map) continue;
          final mm = m.cast<String, Object?>();
          if (mm['role'] == 'assistant') {
            final content = mm['content'];
            if (content is List) {
              // When each part began to be written; null in a chat file from before that was kept.
              final began = numberOf(mm['timestamp'])?.toInt();
              final partsMs = mm['partsMs'];
              DateTime? startOf(int at) => began != null && partsMs is List && at < partsMs.length && partsMs[at] is num
                  ? DateTime.fromMillisecondsSinceEpoch(began + (partsMs[at] as num).toInt())
                  : null;
              for (final (at, p) in content.indexed) {
                if (p is! Map) continue;
                final part = p.cast<String, Object?>();
                if (part['type'] == 'text' && part['text'] is String) {
                  // (an answer ends the thinking before it: thinking after it is a block of its own)
                  if ((part['text'] as String).isNotEmpty) closeThinking(startOf(at) ?? tsOf(e));
                  cumText += (part['text'] as String).length;
                } else if (part['type'] == 'thinking' && part['thinking'] is String) {
                  final text = part['thinking'] as String;
                  if (steps.isNotEmpty && steps.last.isThinking && steps.last.endedAt == null) {
                    steps[steps.length - 1] = steps[steps.length - 1].copyWith(resultText: steps.last.resultText + text);
                  } else {
                    // The entry's time is when the message ended, so the span starts the saved thinking time before it.
                    final endTs = tsOf(e);
                    final saved = statsOf[idOf(e)]?.$2;
                    steps.add(
                      StepData(
                        callId: '',
                        name: 'thinking',
                        label: 'Thinking',
                        resultText: text,
                        startedAt: startOf(at) ??
                            (endTs != null && saved != null ? endTs.subtract(Duration(milliseconds: saved)) : endTs),
                        textBefore: cumText,
                      ),
                    );
                  }
                } else if (part['type'] == 'toolCall') {
                  final start = startOf(at) ?? tsOf(e);
                  closeThinking(start);
                  final args = part['arguments'] is Map ? (part['arguments'] as Map).cast<String, Object?>() : null;
                  final callId = stringOf(part['id']) ?? '';
                  final name = stringOf(part['name']) ?? '';
                  byCall[callId] = steps.length;
                  steps.add(
                    StepData(
                      callId: callId,
                      name: name,
                      label: name,
                      argsText: stepArgsText(name, args),
                      args: args,
                      startedAt: start,
                      textBefore: cumText,
                    ),
                  );
                }
              }
            }
          } else if (mm['role'] == 'toolResult') {
            final atIndex = byCall[stringOf(mm['toolCallId']) ?? ''];
            if (atIndex == null) continue;
            final content = mm['content'];
            final text = content is List
                ? [
                    for (final p in content)
                      if (p is Map && p['type'] == 'text' && p['text'] is String) p['text'] as String,
                  ].join()
                : (content is String ? content : '');
            steps[atIndex] = steps[atIndex].copyWith(
              resultText: text,
              isError: mm['isError'] == true,
              details: mm['details'] is Map ? (mm['details'] as Map).cast<String, Object?>() : null,
              endedAt: tsOf(e),
            );
          }
        }
        closeThinking(tsOf(byId[shownId] ?? const <String, Object?>{}));
        // A reply breaks only where the model wrote an answer: each step goes in the block above the next text
        // written after it (a round with no text has no block of its own); steps after the last text in the block
        // of the turn's last message.
        final textStarts = <(int, int)>[];
        var written = 0;
        for (final e in chain) {
          final m = e['message'];
          if (e['type'] != 'message' || m is! Map || m['role'] != 'assistant') continue;
          final content = m['content'];
          final length = content is List
              ? [
                  for (final p in content)
                    if (p is Map && p['type'] == 'text' && p['text'] is String) (p['text'] as String).length,
                ].fold<int>(0, (a, b) => a + b)
              : 0;
          final node = nodeOf[idOf(e)];
          if (length > 0 && node != null) textStarts.add((written, node));
          written += length;
        }
        for (final s in steps) {
          final node = textStarts.where((t) => t.$1 >= s.textBefore).firstOrNull?.$2 ?? shown[i].node;
          if (node != null) (turnSteps[node] ??= []).add(s);
        }
      }
    }

    return ChatFile._(
      info: info,
      pin: pin,
      formatVersion: formatVersion,
      pcId: pcId,
      messages: messages,
      path: ChatPath(shown, messages.length + (halfReplyShown ? 1 : 0), bashRuns: bashRuns, turnSteps: turnSteps),
      notes: notes,
      parents: parents,
      shownByPlace: shownByPlace,
      bashRuns: bashRuns,
      turnSteps: turnSteps,
      resumedNodes: {for (final id in resumedIds) ?nodeOf[id]},
      contextTokens: () {
        for (final id in shownIds.reversed) {
          final m = id == null ? null : byId[id]?['message'];
          final usage = m is Map && m['role'] == 'assistant' ? m['usage'] : null;
          if (usage is! Map) continue;
          int n(String k) => (usage[k] as num?)?.toInt() ?? 0;
          final total = n('input') + n('output') + n('cacheRead') + n('cacheWrite');
          if (total > 0) return total;
        }
        return null;
      }(),
      ranThinking: () {
        String? set, ran;
        for (final e in entries) {
          if (isCustom(e, 'tokenwing-engine')) {
            final t = dataOf(e)?['thinking'];
            final effort = t is Map ? t['effort'] : null;
            set = t is! Map ? null : (t['enabled'] == true ? (effort is String ? effort : 'on') : 'off');
          }
          final m = e['message'];
          if (m is Map && m['role'] == 'assistant') ran = set;
        }
        return ran;
      }(),
    );
  }
}

/// The attachment [raw] as saved, or null for one that cannot be read (a wrong-typed field): it is left out,
/// as a payload of the wrong type is treated as absent.
ChatAttachment? _attachmentOrNull(Map<String, Object?> raw) {
  try {
    return ChatAttachment.fromJson(raw);
  } on TypeError {
    return null;
  }
}

/// One saved image part with its bytes (and detail / token cap when the message part carries them) from the
/// message's own `image` part [from], sitting at the same place in the order.
AttachmentImagePart _mergedPart(
  AttachmentImagePart part,
  Map<String, Object?>? from, {
  required bool decodeImages,
}) {
  if (from == null) return part;
  Uint8List? bytes;
  final data = from['data'];
  if (decodeImages && data is String) {
    try {
      bytes = Uint8List.fromList(base64Decode(data));
    } on FormatException {
      bytes = null;
    }
  }
  final tokens = from['maxTokens'] is num
      ? from['maxTokens'] as num
      : from['max_tokens'] is num
      ? from['max_tokens'] as num
      : null;
  return AttachmentImagePart(
    mimeType: from['mimeType'] is String
        ? from['mimeType'] as String
        : part.mimeType,
    width: part.width,
    height: part.height,
    estimatedTokens: part.estimatedTokens,
    storagePath: part.storagePath,
    data: bytes,
    detail: from['detail'] is String ? from['detail'] as String : part.detail,
    maxTokens: tokens?.toInt() ?? part.maxTokens,
  );
}
