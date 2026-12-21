import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';

import 'attachments.dart';
import 'chat_file.dart';
import 'models.dart';
import 'reply_stats.dart';

/// A chat that could not be converted: its old file (and its stored images, if any) are left exactly as they
/// were, and the next start tries again. [path] is the old file's path, [reason] why it was left.
class ChatConversionFailure {
  const ChatConversionFailure(this.path, this.reason);

  final String path;
  final String reason;
}

/// What converting the old chats did: the ids converted, and the chats left behind.
class ChatConversionReport {
  const ChatConversionReport(this.convertedIds, this.failures);

  final List<String> convertedIds;
  final List<ChatConversionFailure> failures;
}

/// One old chat that cannot be converted, with the reason.
class _Problem implements Exception {
  _Problem(this.message);

  final String message;

  @override
  String toString() => message;
}

/// Converts every old-format chat in [chatsDir] (`Chat/<title>.json` and `Code/<title>.json`, the files
/// [ChatFile] replaces) to its `chat.jsonl`, stamping it with [pcId] (this PC's install id, written once and
/// never rewritten).
///
/// Per chat: the file is written to `chat.jsonl.tmp` in the new folder, flushed, renamed to `chat.jsonl`, read
/// back through [ChatFile.parse] and compared field by field with the old chat. Only when it matches is the
/// old JSON file deleted, with the chat's stored images (their bytes live in the new file now). A chat that
/// cannot be parsed, whose image bytes are missing, or whose read-back differs is left exactly as it was —
/// old file and stored images untouched, no new folder — and reported in the result's failures.
ChatConversionReport convertOldChats(
  Directory chatsDir, {
  required String pcId,
}) {
  final converted = <String>[];
  final failures = <ChatConversionFailure>[];
  for (final (folder, kind) in [
    ('Chat', ChatKind.chat),
    ('Code', ChatKind.code),
  ]) {
    final dir = Directory('${chatsDir.path}${Platform.pathSeparator}$folder');
    if (!dir.existsSync()) continue;
    final files =
        dir
            .listSync()
            .whereType<File>()
            .where((f) => f.path.endsWith('.json'))
            .toList()
          ..sort((a, b) => a.path.compareTo(b.path));
    for (final file in files) {
      try {
        converted.add(_convertChat(file, chatsDir, kind, pcId));
      } on _Problem catch (e) {
        failures.add(ChatConversionFailure(file.path, e.message));
      } catch (e) {
        failures.add(ChatConversionFailure(file.path, '$e'));
      }
    }
  }
  return ChatConversionReport(converted, failures);
}

/// Converts one old chat file and returns its id. Throws [_Problem] (after removing anything it created) when
/// the chat cannot be converted whole: only the converter's own files (`chat.jsonl.tmp`, `chat.jsonl`) and
/// folders it created that are still empty are removed; anything else in the target folder stays.
String _convertChat(
  File oldFile,
  Directory chatsDir,
  ChatKind kind,
  String pcId,
) {
  _OldChat? old;
  Directory? targetDir;
  Directory? cwdDir;
  var createdCwd = false;
  // Whether the files in the target folder are this converter's to remove on a failure.
  var ownsTarget = false;
  try {
    old = _OldChat.parse(oldFile.readAsStringSync(), kind);
    if (old.format != 1) {
      throw _Problem('format ${old.format} is not the supported old format 1');
    }
    // 'files' is refused outright: a folder of that name sits beside the chats' own folders.
    if (old.id.isEmpty ||
        old.id.contains('/') ||
        old.id.contains('\\') ||
        old.id == '.' ||
        old.id == '..' ||
        old.id == 'files') {
      throw _Problem('the chat id "${old.id}" cannot name a folder');
    }
    final attachmentsDir = Directory(
      '${chatsDir.path}${Platform.pathSeparator}attachments',
    );
    targetDir = _targetDirOf(chatsDir, kind, old.id);
    cwdDir = _cwdDirOf(chatsDir, kind, targetDir);
    final entries = _entriesOf(old, chatsDir, attachmentsDir, pcId);
    final text = '${[for (final e in entries) jsonEncode(e)].join('\n')}\n';

    // A chat.jsonl already there is the harness's real chat unless it is exactly what this conversion writes
    // (an attempt that stopped after its rename): it is never deleted or overwritten, and the old file stays.
    final existing = File(
      '${targetDir.path}${Platform.pathSeparator}chat.jsonl',
    );
    if (existing.existsSync() && existing.readAsStringSync() != text) {
      throw _Problem('a chat file for this chat already exists');
    }
    ownsTarget = true;
    // A folder left by an attempt that stopped halfway is made again from the old file, which is still the
    // source of truth (it is deleted only after a conversion matches). Only the converter's own files are
    // removed from it; anything else there is not the converter's to delete.
    _removeOwnFiles(targetDir);
    targetDir.createSync(recursive: true);
    createdCwd = !cwdDir.existsSync();
    cwdDir.createSync(recursive: true);
    final tmp = File(
      '${targetDir.path}${Platform.pathSeparator}chat.jsonl.tmp',
    );
    final raf = tmp.openSync(mode: FileMode.write);
    raf.writeStringSync(text);
    raf.flushSync();
    raf.closeSync();
    tmp.renameSync('${targetDir.path}${Platform.pathSeparator}chat.jsonl');

    final written = ChatFile.parse(
      File('${targetDir.path}${Platform.pathSeparator}chat.jsonl')
          .readAsStringSync(),
    );
    final mismatches = _compare(old, written, entries, pcId, attachmentsDir);
    if (mismatches.isNotEmpty) {
      throw _Problem('read-back differs: ${mismatches.join('; ')}');
    }

    oldFile.deleteSync();
    // From here the new file is the chat: nothing below may remove it. The old stored images are only a
    // clean-up (a locked one stays behind).
    ownsTarget = false;
    final stored = Directory(
      '${attachmentsDir.path}${Platform.pathSeparator}${old.id}',
    );
    try {
      if (stored.existsSync()) stored.deleteSync(recursive: true);
    } on FileSystemException catch (e) {
      stderr.writeln(
        'Run My AI: the old images of chat ${old.id} could not all be removed: $e',
      );
    }
    return old.id;
  } catch (_) {
    // Nothing of the new chat stays behind: the old file and its stored images are the chat, untouched. Only
    // the converter's own files go, and a folder it created only when it is still empty (never recursively:
    // a folder with anything else in it is not the converter's to remove).
    try {
      if (targetDir != null && ownsTarget) _removeOwnFiles(targetDir);
      if (createdCwd) _removeIfEmpty(cwdDir);
      if (targetDir != null && ownsTarget) _removeIfEmpty(targetDir);
    } on FileSystemException {
      // Left for the next try.
    }
    rethrow;
  }
}

/// Removes the files this converter writes in [dir] (`chat.jsonl.tmp` and `chat.jsonl`), nothing else.
void _removeOwnFiles(Directory dir) {
  for (final name in ['chat.jsonl.tmp', 'chat.jsonl']) {
    final file = File('${dir.path}${Platform.pathSeparator}$name');
    if (file.existsSync()) file.deleteSync();
  }
}

/// Removes [dir] when it exists and is empty; leaves it (and anything in it) otherwise.
void _removeIfEmpty(Directory? dir) {
  if (dir != null && dir.existsSync() && dir.listSync().isEmpty) {
    dir.deleteSync();
  }
}

/// The folder a converted chat goes in: its own folder under its section (Projects chats under
/// Projects/Default, each in its own folder, until a project folder is chosen for them).
Directory _targetDirOf(Directory chatsDir, ChatKind kind, String id) {
  String join(String a, String b) => '$a${Platform.pathSeparator}$b';
  return Directory(
    kind == ChatKind.code
        ? join(join(join(chatsDir.path, 'Projects'), 'Default'), id)
        : join(join(chatsDir.path, 'Chat'), id),
  );
}

/// The chat's files folder named in its header: its own, in its folder (also for a Projects chat in Default).
Directory _cwdDirOf(Directory chatsDir, ChatKind kind, Directory targetDir) =>
    Directory('${targetDir.path}${Platform.pathSeparator}files');

/// The picked folder's path string for the header's `cwd` (the same folder [_cwdDirOf] creates).
String _cwdOf(Directory chatsDir, ChatKind kind, String id) =>
    _cwdDirOf(chatsDir, kind, _targetDirOf(chatsDir, kind, id)).path;

/// The `chat.jsonl` entries for [old], in file order: the session header, the runmyai-header and chat
/// snapshot, the title, then each message with its satellites right after it, then the shown choices.
///
/// Messages keep their tree: a message's `parentId` is its parent message's entry id (null when it starts the
/// chat, so its nearest message ancestor is the start). Satellites (attachments, stats, label, branch) are
/// parented to the previous written entry, chain links the readers skip. Entry times are synthesized as
/// created + node seconds; the last entry carries the larger of the old updated time and that span, so the
/// file's derived updated time is the old one whenever it is the later.
List<Map<String, Object?>> _entriesOf(
  _OldChat old,
  Directory chatsDir,
  Directory attachmentsDir,
  String pcId,
) {
  String iso(int ms) =>
      DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true).toIso8601String();
  int synthesizedMs(int node) => old.createdMs + node * 1000;
  final lastNodeMs = old.messages.isEmpty
      ? old.createdMs
      : synthesizedMs(old.messages.last.node);
  final updatedMs = max(old.updatedMs, lastNodeMs);

  final entries = <Map<String, Object?>>[
    {
      'type': 'session',
      'version': 3,
      'id': old.id,
      'timestamp': iso(old.createdMs),
      'cwd': _cwdOf(chatsDir, old.kind, old.id),
    },
  ];
  var counter = 0;
  String? previousId;
  void add(Map<String, Object?> entry) {
    entries.add(entry);
    previousId = entry['id'] as String?;
  }

  String satelliteId() => 'x${counter++}';
  add({
    'type': 'custom',
    'id': satelliteId(),
    'parentId': null,
    'timestamp': iso(old.createdMs),
    'customType': 'runmyai-header',
    'data': {'formatVersion': 1, 'pcId': pcId},
  });
  add({
    'type': 'custom',
    'id': satelliteId(),
    'parentId': previousId,
    'timestamp': iso(old.createdMs),
    'customType': 'runmyai-chat',
    'data': {
      'kind': old.kind.name,
      'pin': old.pin,
      'archivedAt': old.archivedMs == null ? null : iso(old.archivedMs!),
      'sort': old.sort,
      'modelFileId': old.model,
      'contextLength': old.context,
      'mainFolder': old.mainFolder,
      'extraFolders': old.extraFolders,
      'allowedReads': old.allowedReads,
    },
  });
  add({
    'type': 'session_info',
    'id': satelliteId(),
    'parentId': previousId,
    'timestamp': iso(old.createdMs),
    'name': old.title,
  });

  final byNode = {for (final m in old.messages) m.node: m};
  final conversed = <String>{};
  for (final m in old.messages) {
    final id = 'm${m.node}';
    final at = iso(synthesizedMs(m.node));
    add({
      'type': 'message',
      'id': id,
      'parentId': m.parent == null ? null : 'm${m.parent}',
      'timestamp': at,
      'message': {
        'role': m.role.name,
        'content': m.role == Role.user
            ? _userContent(m, attachmentsDir)
            : _assistantContent(m),
        // A converted reply carries the fields Pi expects on every assistant message (it reads usage.totalTokens
        // when the chat goes on); the old file never recorded token usage, so it is zero.
        if (m.role == Role.assistant) ...{
          'api': 'openai-completions',
          'provider': 'tokenwing',
          'model': old.model ?? '',
          'usage': {
            'input': 0,
            'output': 0,
            'cacheRead': 0,
            'cacheWrite': 0,
            'totalTokens': 0,
            'cost': {
              'input': 0,
              'output': 0,
              'cacheRead': 0,
              'cacheWrite': 0,
              'total': 0,
            },
          },
          'stopReason': m.stopped ? 'aborted' : 'stop',
        },
        'timestamp': synthesizedMs(m.node),
      },
    });
    if (m.attachments.isNotEmpty) {
      add({
        'type': 'custom',
        'id': satelliteId(),
        'parentId': previousId,
        'timestamp': at,
        'customType': 'runmyai-attachments',
        'data': {
          'entryId': id,
          'attachments': [for (final a in m.attachments) a.toJson()],
        },
      });
    }
    if (m.stats != null || m.thinkingMillis != null) {
      add({
        'type': 'custom',
        'id': satelliteId(),
        'parentId': previousId,
        'timestamp': at,
        'customType': 'runmyai-reply-stats',
        'data': {
          'entryId': id,
          if (m.stats != null) 'stats': m.stats,
          if (m.thinkingMillis != null) 'thinkingMillis': m.thinkingMillis,
        },
      });
    }
    if (m.interrupted) {
      add({
        'type': 'custom',
        'id': satelliteId(),
        'parentId': previousId,
        'timestamp': at,
        'customType': 'runmyai-interrupted',
        'data': {'entryId': id},
      });
    }
    if (m.bookmark) {
      add({
        'type': 'label',
        'id': satelliteId(),
        'parentId': previousId,
        'timestamp': at,
        'targetId': id,
        'label': 'bookmark',
      });
    }
    final conv = m.conv;
    if (conv != null && conv != old.id && conversed.add(conv)) {
      add({
        'type': 'custom',
        'id': satelliteId(),
        'parentId': previousId,
        'timestamp': at,
        'customType': 'runmyai-branch',
        'data': {
          'at': id,
          'convId': conv,
          'forkedFrom':
              (m.parent == null ? null : byNode[m.parent]?.conv) ?? old.id,
        },
      });
    }
  }
  for (final m in old.messages) {
    if (m.shown != null) {
      add({
        'type': 'custom',
        'id': satelliteId(),
        'parentId': previousId,
        'timestamp': iso(lastNodeMs),
        'customType': 'runmyai-shown',
        'data': {'parent': 'm${m.node}', 'child': 'm${m.shown}'},
      });
    }
  }
  if (old.shown != null) {
    add({
      'type': 'custom',
      'id': satelliteId(),
      'parentId': previousId,
      'timestamp': iso(lastNodeMs),
      'customType': 'runmyai-shown',
      'data': {'parent': null, 'child': 'm${old.shown}'},
    });
  }
  entries.last['timestamp'] = iso(updatedMs);
  return entries;
}

/// A user message's content as it was sent (see `buildOpenAiMessageContent` in attachments.dart: attachments
/// first — file text blocks and image parts — the user's text last; a plain string with no attachments), with
/// the image bytes inlined as base64 in Pi `image` parts.
Object _userContent(_OldMessage m, Directory attachmentsDir) {
  if (m.attachments.isEmpty) return m.text;
  final parts = <Map<String, Object?>>[];
  for (final a in m.attachments) {
    if (a.sendsImages) {
      if (a.kind == AttachmentKind.pdf && a.imageParts.isNotEmpty) {
        parts.add({
          'type': 'text',
          'text':
              '[Attached PDF "${a.name}" rendered as ${a.imageParts.length} page image(s)]',
        });
      } else if (a.imageParts.length > 1) {
        parts.add({
          'type': 'text',
          'text':
              '[Attached tall image "${a.name}" split into ${a.imageParts.length} overlapping slices top-to-bottom]',
        });
      }
      for (final part in a.imageParts) {
        parts.add({
          'type': 'image',
          'data': base64Encode(_partBytes(part, attachmentsDir)),
          'mimeType': part.mimeType,
          'detail': part.detail,
          if (part.maxTokens != null && part.maxTokens! > 0)
            'maxTokens': part.maxTokens,
        });
      }
    } else if (a.formattedTextBlock() case final block?) {
      parts.add({'type': 'text', 'text': block});
    }
  }
  if (m.text.isNotEmpty) parts.add({'type': 'text', 'text': m.text});
  return parts;
}

/// An assistant message's content: its thinking block, then its text.
List<Map<String, Object?>> _assistantContent(_OldMessage m) => [
  if (m.thinking != null && m.thinking!.isNotEmpty)
    // The signature names the field the thinking is sent back in (as the engine's own replies carry it): without
    // it Pi leaves earlier thinking out of what the model sees.
    {
      'type': 'thinking',
      'thinking': m.thinking,
      'thinkingSignature': 'reasoning_content',
    },
  if (m.text.isNotEmpty) {'type': 'text', 'text': m.text},
];

/// An image part's bytes: in memory, or read from its stored file under [attachmentsDir]. Missing bytes are
/// a conversion failure (the chat would lose the image).
List<int> _partBytes(AttachmentImagePart part, Directory attachmentsDir) {
  final inMemory = part.data;
  if (inMemory != null && inMemory.isNotEmpty) return inMemory;
  final stored = part.storagePath;
  final file = stored == null ? null : attachmentFile(attachmentsDir, stored);
  if (file != null && file.existsSync()) return file.readAsBytesSync();
  throw _Problem('the stored image ${stored ?? part.mimeType} is missing');
}

/// Field-by-field comparison of the written file (read back as [written]) with the old chat: everything
/// the reader reports is checked, plus the places the written entries themselves give (the reader's messages
/// carry no parent, as today's do — the shown path comparison pins the shown chain, and the written parent
/// chain pins the rest). Returns the mismatches (empty: the conversion matches).
List<String> _compare(
  _OldChat old,
  ChatFile written,
  List<Map<String, Object?>> entries,
  String pcId,
  Directory attachmentsDir,
) {
  final problems = <String>[];
  void check(bool ok, String what) {
    if (!ok) problems.add(what);
  }

  final info = written.info;
  check(written.formatVersion == 1, 'formatVersion');
  check(written.pcId == pcId, 'pcId');
  check(info.id == old.id, 'id');
  check(info.title == old.title, 'title');
  check(info.kind == old.kind, 'kind');
  check(info.createdAt.millisecondsSinceEpoch == old.createdMs, 'created');
  final lastNodeMs = old.messages.isEmpty
      ? old.createdMs
      : old.createdMs + old.messages.last.node * 1000;
  check(
    info.updatedAt.millisecondsSinceEpoch == max(old.updatedMs, lastNodeMs),
    'updated',
  );
  check(written.pin == old.pin, 'pin');
  check(info.archivedAt?.millisecondsSinceEpoch == old.archivedMs, 'archived');
  check(info.sort == old.sort, 'sort');
  check(info.modelId == old.model, 'model');
  check(info.contextLength == old.context, 'context');
  check(info.mainFolder == old.mainFolder, 'mainFolder');
  check(_deepEq(info.extraFolders, old.extraFolders), 'extraFolders');
  check(_deepEq(info.allowedReads, old.allowedReads), 'allowedReads');

  final indexByNode = {
    for (var i = 0; i < old.messages.length; i++) old.messages[i].node: i,
  };
  check(written.messages.length == old.messages.length, 'message count');
  final n = min(written.messages.length, old.messages.length);
  for (var i = 0; i < n; i++) {
    final o = old.messages[i];
    final r = written.messages[i];
    final at = 'message $i';
    check(r.role == o.role, '$at role');
    check(r.text == o.text, '$at text');
    check(r.thinking == (o.thinking ?? ''), '$at thinking');
    check(r.thinkingMillis == o.thinkingMillis, '$at thinkingMillis');
    check(r.bookmark == o.bookmark, '$at bookmark');
    check(r.stopped == o.stopped, '$at stopped');
    check(r.interrupted == o.interrupted, '$at interrupted');
    check(
      r.conv == (o.conv == null || o.conv == old.id ? null : o.conv),
      '$at conv',
    );
    final oldStats = o.stats == null ? null : ReplyStats.fromJson(o.stats!);
    check(_deepEq(oldStats?.toJson(), r.stats?.toJson()), '$at stats');
    check(
      r.attachments.length == o.attachments.length,
      '$at attachments count',
    );
    final parts = min(r.attachments.length, o.attachments.length);
    for (var j = 0; j < parts; j++) {
      check(
        _deepEq(o.attachments[j].toJson(), r.attachments[j].toJson()),
        '$at attachment $j',
      );
      final oldParts = o.attachments[j].imageParts;
      final readParts = r.attachments[j].imageParts;
      if (oldParts.length != readParts.length) {
        problems.add('$at attachment $j image parts count');
        continue;
      }
      for (var k = 0; k < oldParts.length; k++) {
        final before = _partBytes(oldParts[k], attachmentsDir);
        final after = readParts[k].data;
        check(
          after != null &&
              after.length == before.length &&
              sha256.convert(after).toString() ==
                  sha256.convert(before).toString(),
          '$at attachment $j part $k bytes',
        );
      }
    }
  }

  // Parents, from the written entries' own chain (nearest message ancestor, as the readers compute places).
  final writtenParents = _writtenParentIndexes(entries, indexByNode);
  for (var i = 0; i < n; i++) {
    final expected = old.messages[i].parent == null
        ? null
        : indexByNode[old.messages[i].parent];
    check(writtenParents[i] == expected, 'message $i parent');
  }

  // The shown path the reader computes is the old chat's shown path.
  check(
    _deepEq([
      for (final m in written.path.messages) m.node,
    ], _oldShownPath(old, indexByNode)),
    'shown path',
  );
  return problems;
}

/// For each written message entry (in order), the index of its nearest message ancestor in the written file,
/// or null at the start. The written entry ids are `m<node>`; the header line carries no parent.
List<int?> _writtenParentIndexes(
  List<Map<String, Object?>> entries,
  Map<int, int> indexByNode,
) {
  final byId = <String, Map<String, Object?>>{};
  for (final e in entries) {
    if (e['id'] is String) byId.putIfAbsent(e['id'] as String, () => e);
  }
  bool isMessage(Map<String, Object?> e) => e['type'] == 'message';
  int? indexOfEntry(String id) =>
      id.startsWith('m') ? indexByNode[int.tryParse(id.substring(1))] : null;
  final parents = <int?>[];
  for (final e in entries) {
    if (!isMessage(e)) continue;
    var at = e['parentId'] is String ? e['parentId'] as String : null;
    int? place;
    final seen = <String>{};
    while (at != null && seen.add(at)) {
      final parent = byId[at];
      if (parent == null) break;
      if (isMessage(parent)) {
        place = indexOfEntry(at);
        break;
      }
      at = parent['parentId'] is String ? parent['parentId'] as String : null;
    }
    parents.add(place);
  }
  return parents;
}

/// The old chat's shown path as indexes into its messages in node order: at each place the follower last
/// chosen there (`shown` on the parent message, `shown` on the chat for the start), else the newest.
List<int> _oldShownPath(_OldChat old, Map<int, int> indexByNode) {
  final followers = <int?, List<_OldMessage>>{};
  final chosen = <int?, int>{};
  for (final m in old.messages) {
    (followers[m.parent] ??= []).add(m);
    if (m.shown != null) chosen[m.node] = m.shown!;
  }
  if (old.shown != null) chosen[null] = old.shown!;
  final path = <int>[];
  int? at;
  for (var steps = 0; steps <= old.messages.length; steps++) {
    final versions = followers[at];
    if (versions == null || versions.isEmpty) break;
    final pick =
        versions.where((m) => m.node == chosen[at]).firstOrNull ??
        versions.last;
    path.add(indexByNode[pick.node]!);
    at = pick.node;
  }
  return path;
}

bool _deepEq(Object? a, Object? b) {
  if (a is Map && b is Map) {
    if (a.length != b.length) return false;
    for (final key in a.keys) {
      if (!b.containsKey(key) || !_deepEq(a[key], b[key])) return false;
    }
    return true;
  }
  if (a is List && b is List) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (!_deepEq(a[i], b[i])) return false;
    }
    return true;
  }
  return a == b;
}

/// An old chat file as it is read (the same validation the index applies when it reads the file: a value of
/// the wrong type makes the file unreadable rather than half read), with its section ([kind], from the folder
/// it was found in, as the index takes it) and its messages in node order.
class _OldChat {
  _OldChat._(Map<String, Object?> json, this.kind)
    : format = json['format'] as int,
      id = json['id'] as String,
      title = json['title'] as String,
      createdMs = _timeMs(json['created'])!,
      updatedMs = _timeMs(json['updated'])!,
      archivedMs = _timeMs(json['archived']),
      pin = json['pin'] as int?,
      sort = (json['sort'] as num?)?.toDouble(),
      model = json['model'] as String?,
      context = json['context'] as int?,
      mainFolder = json['mainFolder'] as String?,
      extraFolders = [
        for (final f in json['extraFolders'] as List? ?? const []) f as String,
      ],
      allowedReads = [
        for (final f in json['allowedReads'] as List? ?? const []) f as String,
      ],
      shown = _node(json['shown']),
      messages = ([
        for (final m in json['messages'] as List)
          _OldMessage((m as Map).cast<String, Object?>()),
      ]..sort((a, b) => a.node.compareTo(b.node))) {
    final seen = <int>{};
    for (final m in messages) {
      if (!seen.add(m.node)) {
        throw _Problem('two messages have the number ${m.node}');
      }
    }
  }

  factory _OldChat.parse(String text, ChatKind kind) =>
      _OldChat._((jsonDecode(text) as Map).cast<String, Object?>(), kind);

  final int format;
  final String id;
  final String title;
  final ChatKind kind;
  final int createdMs;
  final int updatedMs;
  final int? archivedMs;
  final int? pin;
  final double? sort;
  final String? model;
  final int? context;
  final String? mainFolder;
  final List<String> extraFolders;
  final List<String> allowedReads;
  final int? shown;
  final List<_OldMessage> messages;

  static int? _timeMs(Object? t) =>
      t == null ? null : DateTime.parse(t as String).millisecondsSinceEpoch;

  static int? _node(Object? n) {
    if (n == null) return null;
    if (n is! int || n < 0 || n > 0xfffff) {
      throw _Problem('not a message number: $n');
    }
    return n;
  }
}

class _OldMessage {
  _OldMessage(Map<String, Object?> m)
    : node = _OldChat._node(m['node'])!,
      parent = _OldChat._node(m['parent']),
      shown = _OldChat._node(m['shown']),
      role = Role.values.byName(m['role'] as String),
      text = m['text'] as String,
      thinking = m['thinking'] as String?,
      thinkingMillis = m['thinkingMillis'] as int?,
      bookmark = m['bookmark'] as bool? ?? false,
      stopped = m['stopped'] as bool? ?? false,
      interrupted = m['interrupted'] as bool? ?? false,
      conv = m['conv'] as String?,
      stats = m['stats'] is Map
          ? (m['stats'] as Map).cast<String, Object?>()
          : null,
      attachments = [
        if (m['attachments'] is List)
          for (final raw in m['attachments'] as List)
            if (raw is Map)
              ChatAttachment.fromJson(raw.cast<String, Object?>()),
      ];

  final int node;
  final int? parent;
  final int? shown;
  final Role role;
  final String text;
  final String? thinking;
  final int? thinkingMillis;
  final bool bookmark;
  final bool stopped;
  final bool interrupted;
  final String? conv;
  final Map<String, Object?>? stats;
  final List<ChatAttachment> attachments;
}
