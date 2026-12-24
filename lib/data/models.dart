import 'attachments.dart';
import 'quote_row.dart';
import 'reply_stats.dart';

/// A model in the Store, with the files (quantizations) it can be downloaded as.
class CatalogModel {
  const CatalogModel({
    required this.id,
    required this.name,
    required this.lab,
    required this.parameters,
    required this.activeParameters,
    required this.madeBy,
    required this.country,
    required this.released,
    required this.type,
    required this.input,
    required this.output,
    required this.maxContext,
    required this.files,
    this.thinking = ModelThinking.none,
    this.thinkingLevels = const [],
    this.visionFile,
    this.minApp = '',
    this.minEngine = '',
    this.sampling,
    this.kvStore = false,
    this.record,
  });

  /// A model from the Store's list ([json] = its entry, whose seal was checked): [record] is that sealed entry, kept
  /// next to the model's files when it is downloaded so it starts offline too. Null when [json] is not a model entry.
  static CatalogModel? fromJson(Map<String, Object?> json, {({String e, String s})? record}) {
    String str(String k) => json[k] is String ? json[k] as String : '';
    final files = [
      if (json['files'] is List)
        for (final f in json['files'] as List)
          if (f is Map<String, Object?>) ?ModelFile.fromJson(f),
    ];
    if (str('id').isEmpty || str('name').isEmpty || files.isEmpty) return null;
    return CatalogModel(
      id: str('id'),
      name: str('name'),
      lab: str('lab'),
      parameters: str('parameters'),
      activeParameters: str('activeParameters'),
      madeBy: str('madeBy'),
      country: str('country'),
      released: str('released'),
      type: str('type'),
      input: str('input'),
      output: str('output'),
      maxContext: str('maxContext'),
      files: files,
      thinking: switch (json['thinking']) {
        'always' => ModelThinking.always,
        'optional' => ModelThinking.optional,
        _ => ModelThinking.none,
      },
      thinkingLevels: [if (json['thinkingLevels'] is List) ...(json['thinkingLevels'] as List).whereType<String>()],
      visionFile: json['visionFile'] is String && (json['visionFile'] as String).isNotEmpty ? json['visionFile'] as String : null,
      minApp: str('minApp'),
      minEngine: str('minEngine'),
      sampling: samplingSetsFrom(json['sampling']),
      kvStore: json['kvStore'] == true,
      record: record,
    );
  }

  final String id;
  final String name;
  final String lab;
  final String parameters;
  final String activeParameters;

  /// The details shown under the card: who made it, where, when, what it is for, what it reads and writes, and its
  /// longest context. Written as the Store shows them.
  final String madeBy;
  final String country;
  final String released;
  final String type;
  final String input;
  final String output;
  final String maxContext;
  final List<ModelFile> files;
  final ModelThinking thinking;

  /// The levels of thinking effort the model has, lowest first, by the names its chat template takes
  /// (`reasoning_effort`); empty when thinking is only on or off.
  final List<String> thinkingLevels;

  /// The file that lets the model see images (its vision projector), looked for by this name next to the model's files;
  /// null for a model that reads text only.
  final String? visionFile;

  /// The lowest app and engine versions that run this model (`0.4.0`); empty when any does.
  final String minApp;
  final String minEngine;

  /// The model maker's sampling settings with thinking on and with it off; null when the model has none of its own.
  final SamplingSets? sampling;

  /// Whether the model's KV cache can live partly on the drive (the engine's sparse-attention KV store: Qwen4-type
  /// models): the app then gives the engine a folder for it and the share kept on the card.
  final bool kvStore;

  /// The sealed Store entry this model came from (its exact JSON text and signature); null for one not from the Store.
  final ({String e, String s})? record;

  bool get supportsVision => visionFile != null;
}

/// A model's sampling settings with thinking on ([thinking]) and off ([off]), by their engine request names.
typedef SamplingSets = ({Map<String, num> thinking, Map<String, num> off});

/// The request fields a model's sampling sets may set.
const samplingKeys = ['temperature', 'top_p', 'top_k', 'min_p', 'presence_penalty'];

/// A Store entry's `sampling` (`{"thinking": {...}, "noThinking": {...}}`, only [samplingKeys] with numbers); null
/// when it names none.
SamplingSets? samplingSetsFrom(Object? raw) {
  Map<String, num> set(Object? m) => {
    if (m is Map)
      for (final k in samplingKeys)
        if (m[k] is num) k: m[k] as num,
  };
  if (raw is! Map) return null;
  final sets = (thinking: set(raw['thinking']), off: set(raw['noThinking']));
  return sets.thinking.isEmpty && sets.off.isEmpty ? null : sets;
}

/// Whether a model thinks before it answers: never, always, or as the user chooses.
enum ModelThinking { none, always, optional }

/// One downloadable file of a model: one quantization.
class ModelFile {
  const ModelFile({
    required this.id,
    required this.quantization,
    required this.sizeBytes,
    this.repo,
    this.parts = const [],
    this.extraParts = const [],
  });

  final String id;
  final String quantization;
  final int sizeBytes;

  /// The Hugging Face repo it is downloaded from ("owner/name"); null for a model that is not downloaded (the
  /// stand-in).
  final String? repo;

  /// The files it is made of in [repo], used together from one folder: the weights first (the file the engine loads),
  /// then its data files.
  final List<String> parts;

  /// Files downloaded with [parts] into the same folder but not needed to run the model (Qwen's vision file: a model
  /// downloaded before it existed still counts as downloaded).
  final List<String> extraParts;

  /// Every file a download fetches and a delete removes.
  List<String> get allParts => [...parts, ...extraParts];

  static ModelFile? fromJson(Map<String, Object?> json) {
    final id = json['id'];
    final parts = [if (json['parts'] is List) ...(json['parts'] as List).whereType<String>()];
    if (id is! String || id.isEmpty || parts.isEmpty || json['sizeBytes'] is! num) return null;
    return ModelFile(
      id: id,
      quantization: json['quantization'] is String ? json['quantization'] as String : '',
      sizeBytes: (json['sizeBytes'] as num).toInt(),
      repo: json['repo'] is String ? json['repo'] as String : null,
      parts: parts,
      extraParts: [if (json['extraParts'] is List) ...(json['extraParts'] as List).whereType<String>()],
    );
  }

  // Files from the Store are matched by id: the same file read twice is one file.
  @override
  bool operator ==(Object other) => other is ModelFile && other.id == id;

  @override
  int get hashCode => id.hashCode;
}

enum Role { user, assistant }

class ChatMessage {
  const ChatMessage(
    this.role,
    this.text, {
    this.bookmark = false,
    this.thinking = '',
    this.thinkingMillis,
    this.stopped = false,
    this.interrupted = false,
    this.node,
    this.version = 0,
    this.versions = 1,
    this.conv,
    this.stats,
    this.attachments = const [],
    this.rows = const [],
    this.note = false,
    this.wake = false,
  });

  final Role role;

  /// A reply finished-job news started on its own (no message from the user before it): its own reply, never part
  /// of the reply before it.
  final bool wake;
  final String text;

  /// The passages of replies quoted with this message (shown above its text; the model reads them before it).
  final List<QuoteRow> rows;

  /// Images or files sent with this message (empty for plain text messages).
  final List<ChatAttachment> attachments;

  /// The user marked it as a bookmark of the chat (a place to jump back to).
  final bool bookmark;

  /// What the model thought before this reply; empty when it did not.
  final String thinking;

  /// How long it thought; null while it still is (or when it did not).
  final int? thinkingMillis;

  /// The reply did not get to its end (it was stopped, failed, or the app was closed): with no words it shows a
  /// "Stopped" note where the answer would be.
  final bool stopped;

  /// The reply was cut short by a steering message (its text stands, marked "Interrupted").
  final bool interrupted;

  /// Its number in its chat: each message, and each version of one, has its own, in the order they were made. Null
  /// for a message outside a saved chat.
  final int? node;

  /// Which version of this message it is (0 is the first) among [versions], the ones made at this place of the
  /// chat: an edited message or a reply written again is a new version, and each keeps its own later messages.
  final int version;
  final int versions;

  /// The conversation the engine keeps this message's saved state under; null: the chat's own id (every message
  /// before the first edit or new reply). A new version starts a new conversation, and the messages after it stay
  /// in it.
  final String? conv;

  /// How the reply went (what the card under it shows); null for a sent message and for a reply written without the
  /// engine's numbers.
  final ReplyStats? stats;

  /// A display-only line the harness recorded in the chat (a password
  /// fill's "Password entered"): shown muted, never sent to the model
  /// and carrying no node of its own.
  final bool note;

  ChatMessage copyWith({
    String? text,
    bool? bookmark,
    String? thinking,
    int? thinkingMillis,
    bool? stopped,
    bool? interrupted,
    ReplyStats? stats,
    List<ChatAttachment>? attachments,
    List<QuoteRow>? rows,
    bool? wake,
  }) => ChatMessage(
    role,
    text ?? this.text,
    bookmark: bookmark ?? this.bookmark,
    thinking: thinking ?? this.thinking,
    thinkingMillis: thinkingMillis ?? this.thinkingMillis,
    stopped: stopped ?? this.stopped,
    interrupted: interrupted ?? this.interrupted,
    node: node,
    version: version,
    versions: versions,
    conv: conv,
    stats: stats ?? this.stats,
    attachments: attachments ?? this.attachments,
    rows: rows ?? this.rows,
    note: note,
    wake: wake ?? this.wake,
  );

  /// The words the model is sent for this message: its rows, then its text.
  String get modelText => withRows(rows, text);

  ChatMessage withBookmark(bool bookmark) => copyWith(bookmark: bookmark);

  /// This reply as one that did not get to its end, having thought for [thinkingMillis] if that is not known yet.
  ChatMessage asStopped({int? thinkingMillis}) =>
      copyWith(stopped: true, thinkingMillis: this.thinkingMillis ?? (thinking.isEmpty ? null : thinkingMillis));

  Map<String, Object?> toJson() => {
    'role': role.name,
    'text': text,
    if (attachments.isNotEmpty) 'attachments': [for (final a in attachments) a.toJson()],
  };

  factory ChatMessage.fromJson(Map<String, Object?> json) => ChatMessage(
    Role.values.byName(json['role']! as String),
    json['text']! as String,
    attachments: [
      for (final raw in json['attachments'] as List? ?? const [])
        if (raw is Map) ChatAttachment.fromJson(raw.cast<String, Object?>()),
    ],
  );
}

/// The part of the app a chat belongs to: each has its own chats.
enum ChatKind { chat, code }

/// A chat as the list shows it: everything but its messages (those are loaded when the chat is opened).
class ChatInfo {
  const ChatInfo({
    required this.id,
    required this.title,
    required this.createdAt,
    required this.updatedAt,
    this.kind = ChatKind.chat,
    this.sort,
    this.archivedAt,
    this.modelId,
    this.contextLength,
    this.mainFolder,
    this.extraFolders = const [],
    this.allowedReads = const [],
  });

  final String id;
  final String title;
  final DateTime createdAt;
  final DateTime updatedAt;
  final ChatKind kind;

  /// Its place among the chats of its day, set when the user drags it; null = by when it was last used. A new
  /// message clears it, so the chat goes to the top of Today.
  final double? sort;

  /// When it was archived; null = not archived. An archived chat is out of the list (in Archived) but works as
  /// usual; it stays archived until the user unarchives it.
  final DateTime? archivedAt;

  /// The model file this chat uses, and its context length in tokens; null until one is chosen for it.
  final String? modelId;
  final int? contextLength;

  /// The chat's main folder (Projects only; the folder commands start in and notes/skills come from); null in
  /// Chat and in the Default project, whose folder is the chat's own `files/`.
  final String? mainFolder;

  /// Extra folders this chat may also work in (access only, removable); empty until some are added. Known in
  /// Chat chats too (extras only there — the main folder is always its `files/`).
  final List<String> extraFolders;

  /// Canonical paths the user picked with `@` in this chat (read-only allowances for the model);
  /// appended at send, deduped. Empty until a message picks a file.
  final List<String> allowedReads;

  bool get archived => archivedAt != null;

  ChatInfo withChoices({required String? modelId, required int? contextLength}) => ChatInfo(
      id: id, title: title, createdAt: createdAt, updatedAt: updatedAt, kind: kind, sort: sort, archivedAt: archivedAt,
      modelId: modelId, contextLength: contextLength, mainFolder: mainFolder, extraFolders: extraFolders, allowedReads: allowedReads);

  /// When it was last active: its last message, or its archiving if later (the order of the archived chats).
  DateTime get lastActive => archivedAt != null && archivedAt!.isAfter(updatedAt) ? archivedAt! : updatedAt;

  /// What orders the chats of one day: the higher, the higher in the list.
  double get order => sort ?? updatedAt.millisecondsSinceEpoch.toDouble();

  ChatInfo withTitle(String title) => ChatInfo(
      id: id, title: title, createdAt: createdAt, updatedAt: updatedAt, kind: kind, modelId: modelId, contextLength: contextLength, sort: sort, archivedAt: archivedAt, mainFolder: mainFolder, extraFolders: extraFolders, allowedReads: allowedReads);

  /// The chat's folders (Projects only): its main folder and its extras.
  ChatInfo withFolders(String? mainFolder, List<String> extraFolders) => ChatInfo(
      id: id, title: title, createdAt: createdAt, updatedAt: updatedAt, kind: kind, sort: sort, archivedAt: archivedAt, modelId: modelId, contextLength: contextLength, mainFolder: mainFolder, extraFolders: extraFolders, allowedReads: allowedReads);

  /// The chat's `@` read allowances (canonical paths, appended at send).
  ChatInfo withAllowedReads(List<String> allowedReads) => ChatInfo(
      id: id, title: title, createdAt: createdAt, updatedAt: updatedAt, kind: kind, sort: sort, archivedAt: archivedAt, modelId: modelId, contextLength: contextLength, mainFolder: mainFolder, extraFolders: extraFolders, allowedReads: allowedReads);

  ChatInfo withSort(double sort) => ChatInfo(
      id: id, title: title, createdAt: createdAt, updatedAt: updatedAt, kind: kind, modelId: modelId, contextLength: contextLength, sort: sort, archivedAt: archivedAt, mainFolder: mainFolder, extraFolders: extraFolders, allowedReads: allowedReads);

  /// A new message at [time]: it leaves any place it was dragged to; archived or not, it stays so.
  ChatInfo withUpdated(DateTime time) =>
      ChatInfo(id: id, title: title, createdAt: createdAt, updatedAt: time, kind: kind, modelId: modelId, contextLength: contextLength, archivedAt: archivedAt, mainFolder: mainFolder, extraFolders: extraFolders, allowedReads: allowedReads);

  /// Archived at [time], or (null) unarchived at [now]: it comes back as last used now, at the top of Today.
  ChatInfo withArchived(DateTime? time, {required DateTime now}) => time != null
      ? ChatInfo(id: id, title: title, createdAt: createdAt, updatedAt: updatedAt, kind: kind, modelId: modelId, contextLength: contextLength, sort: sort, archivedAt: time, mainFolder: mainFolder, extraFolders: extraFolders, allowedReads: allowedReads)
      : ChatInfo(id: id, title: title, createdAt: createdAt, updatedAt: now, kind: kind, mainFolder: mainFolder, extraFolders: extraFolders, allowedReads: allowedReads);
}

/// One step of a turn: a tool call (or a stretch of thinking, named `thinking`), as the chat
/// screen's step block shows it. Live steps accumulate in the chats state; finished turns'
/// steps are rebuilt from the chat file with the same shapes.
class StepData {
  const StepData({
    required this.callId,
    required this.name,
    required this.label,
    this.argsText = '',
    this.args,
    this.resultText = '',
    this.isError = false,
    this.details,
    this.startedAt,
    this.endedAt,
    this.durationMs,
    this.textBefore = 0,
  });

  /// The tool call's id (empty for thinking segments).
  final String callId;

  /// The tool's name as called (`read`, `bash`, …); `thinking` for a thinking segment.
  final String name;

  /// The display label (the harness's tool label; the name itself after a reload, `Thinking`
  /// for thinking segments).
  final String label;

  /// The call's main input as one line (path, command, pattern…), for detail lines.
  final String argsText;
  final Map<String, Object?>? args;

  /// What the call came back with (its result text, or the thinking so far).
  final String resultText;
  final bool isError;

  /// Tool-specific details as sent (a diff for edit/write, an exit code for bash…).
  final Map<String, Object?>? details;
  final DateTime? startedAt;
  final DateTime? endedAt;
  final int? durationMs;

  /// Length of the reply's text before this step began (live segment boundary).
  final int textBefore;

  bool get running => endedAt == null;
  bool get isThinking => name == 'thinking';

  StepData copyWith({String? resultText, bool? isError, Map<String, Object?>? details, DateTime? endedAt, int? durationMs}) =>
      StepData(
        callId: callId,
        name: name,
        label: label,
        argsText: argsText,
        args: args,
        resultText: resultText ?? this.resultText,
        isError: isError ?? this.isError,
        details: details ?? this.details,
        startedAt: startedAt,
        endedAt: endedAt ?? this.endedAt,
        durationMs: durationMs ?? this.durationMs,
        textBefore: textBefore,
      );
}

/// The main input of a tool call as one line, from its [args] (the first of path, command,
/// pattern, query, url that is a non-empty string; else the first string value).
String stepArgsText(String name, Map<String, Object?>? args) {
  if (args == null) return '';
  for (final key in const ['path', 'command', 'pattern', 'query', 'url']) {
    final v = args[key];
    if (v is String && v.isNotEmpty) return v;
  }
  for (final v in args.values) {
    if (v is String && v.isNotEmpty) return v;
  }
  return '';
}

/// A note line in a chat (a damaged-message note), shown after the message it follows
/// ([afterNode]; null: before the first).
class ChatFileNote {
  const ChatFileNote(this.text, {this.afterNode}) : compacted = false;

  /// The line where the chat was compacted.
  const ChatFileNote.compacted({this.afterNode}) : text = 'Compacted', compacted = true;

  final String text;
  final bool compacted;
  final int? afterNode;
}

/// One `!` command the user ran in a chat, as the chat file holds it (its command, what it
/// printed, and how it ended); [placeNode] is the message it follows (null: before the first).
class BashRun {
  const BashRun({required this.command, required this.output, this.exitCode, this.cancelled = false, this.placeNode});

  final String command;
  final String output;
  final int? exitCode;
  final bool cancelled;
  final int? placeNode;
}

class Chat {
  const Chat({
    required this.id,
    required this.title,
    required this.createdAt,
    required this.updatedAt,
    required this.messages,
    this.kind = ChatKind.chat,
    this.nextNode = 0,
    this.bashRuns = const [],
    this.turnSteps = const {},
    this.notes = const [],
  });

  final String id;
  final String title;
  final DateTime createdAt;
  final DateTime updatedAt;

  /// The messages shown: one path through the chat's versions (see [ChatMessage.versions]).
  final List<ChatMessage> messages;
  final ChatKind kind;

  /// The number the next new message gets ([ChatMessage.node]): one more than any message of the chat has, in any
  /// version.
  final int nextNode;

  /// The `!` commands run in this chat, in file order (shown as plain rows for now).
  final List<BashRun> bashRuns;

  /// Each finished turn's steps by its final assistant message's node (the step block's data).
  final Map<int, List<StepData>> turnSteps;

  /// The chat's note lines in file order (damaged-message notes).
  final List<ChatFileNote> notes;

  Chat copyWith({
    String? title,
    DateTime? updatedAt,
    List<ChatMessage>? messages,
    int? nextNode,
    List<BashRun>? bashRuns,
    Map<int, List<StepData>>? turnSteps,
    List<ChatFileNote>? notes,
  }) => Chat(
        id: id,
        title: title ?? this.title,
        createdAt: createdAt,
        updatedAt: updatedAt ?? this.updatedAt,
        messages: messages ?? this.messages,
        kind: kind,
        nextNode: nextNode ?? this.nextNode,
        bashRuns: bashRuns ?? this.bashRuns,
        turnSteps: turnSteps ?? this.turnSteps,
        notes: notes ?? this.notes,
      );

  /// The conversation the engine answers the next message in: that of the last message shown ([ChatMessage.conv]),
  /// the chat's own id before any new version was made.
  String get conversationId => messages.isEmpty ? id : messages.last.conv ?? id;

  /// The list's record of a chat that is not in the list yet: no folder, model or pin. A chat already there has its
  /// own ([ChatsState.byId]).
  ChatInfo get newInfo => ChatInfo(id: id, title: title, createdAt: createdAt, updatedAt: updatedAt, kind: kind);

  factory Chat.of(
    ChatInfo info,
    List<ChatMessage> messages, {
    int nextNode = 0,
    List<BashRun> bashRuns = const [],
    Map<int, List<StepData>> turnSteps = const {},
    List<ChatFileNote> notes = const [],
  }) => Chat(
      id: info.id,
      title: info.title,
      createdAt: info.createdAt,
      updatedAt: info.updatedAt,
      messages: messages,
      kind: info.kind,
      nextNode: nextNode,
      bashRuns: bashRuns,
      turnSteps: turnSteps,
      notes: notes);

  Map<String, Object?> toJson() => {
        'id': id,
        'title': title,
        'createdAt': createdAt.toIso8601String(),
        'updatedAt': updatedAt.toIso8601String(),
        'messages': [for (final m in messages) m.toJson()],
      };

  factory Chat.fromJson(Map<String, Object?> json) => Chat(
        id: json['id']! as String,
        title: json['title']! as String,
        createdAt: DateTime.parse(json['createdAt']! as String),
        updatedAt: DateTime.parse(json['updatedAt']! as String),
        messages: [
          for (final m in json['messages']! as List) ChatMessage.fromJson((m as Map).cast<String, Object?>()),
        ],
      );
}

/// A chat's messages as shown (one path through its versions) and the number its next new message gets.
class ChatPath {
  const ChatPath(this.messages, this.nextNode, {this.bashRuns = const [], this.turnSteps = const {}, this.notes = const []});

  final List<ChatMessage> messages;
  final int nextNode;

  /// The `!` commands run in this chat, in file order.
  final List<BashRun> bashRuns;

  /// Each finished turn's steps by its final assistant message's node.
  final Map<int, List<StepData>> turnSteps;

  /// The chat's note lines in file order.
  final List<ChatFileNote> notes;

  /// This path with the file-carried extras (steps, `!` runs, notes) replaced.
  ChatPath withExtras({List<BashRun>? bashRuns, Map<int, List<StepData>>? turnSteps, List<ChatFileNote>? notes}) =>
      ChatPath(messages, nextNode, bashRuns: bashRuns ?? this.bashRuns, turnSteps: turnSteps ?? this.turnSteps, notes: notes ?? this.notes);
}
