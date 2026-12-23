import 'dart:async';
import 'dart:convert';

import '../dev/event_note.dart';
import '../backend/backend.dart';
import '../data/attachments.dart';
import '../data/models.dart';
import '../engine/engine_process.dart';
import '../engine/live_speed.dart';
import 'harness_process.dart';

/// Shown when a message does not fit in the context, compacted or not (the engine's own words are for programmers).
const contextTooSmallText =
    "This doesn't fit in the context, even after compacting. Send less at once, start a new chat or choose a longer "
    'context length.';

/// One skill as `get_commands` reports it (Settings -> Skills reads these; the `/` box will too).
/// Wrong-typed fields read as absent.
class SkillCommand {
  const SkillCommand({
    required this.name,
    required this.description,
    required this.sourceLabel,
    required this.skillPath,
    required this.shadowed,
    required this.disabled,
    required this.diagnostics,
    required this.needsPrograms,
    required this.needsPython,
    required this.needsMissingPrograms,
    required this.needsMissingPython,
    this.needsNode = const [],
    this.needsMissingNode = const [],
    this.needsKeys = const [],
    this.needsMissingKeys = const [],
    this.needsReferencedSkills = const [],
    this.needsMissingReferencedSkills = const [],
    this.needsFiles = const [],
    this.needsMissingFiles = const [],
    this.needsProgramLines = const [],
    this.savedPrompt = false,
    this.disableModelInvocation = false,
    this.argumentHint = '',
    this.storeOrigin = '',
  });

  /// The skill's name, without the `skill:` wire prefix.
  final String name;
  final String description;

  /// Which source directory supplied it: `.agents` | `.pi` | `.claude` | `ours`.
  final String sourceLabel;

  /// The SKILL.md path.
  final String skillPath;

  /// A working same-name skill in a higher-precedence source wins over this one.
  final bool shadowed;

  /// The name is on the switched-off list the harness holds now.
  final bool disabled;

  /// Load diagnostics ("Can't load" in Settings); a broken skill (no description
  /// the loader accepted) has an empty [description] and its reasons here.
  final List<String> diagnostics;

  /// Declared + detected needs.
  final List<String> needsPrograms;
  final List<({String module, String package})> needsPython;

  /// Needs the environment lacks right now (only on includeDisabled reads).
  final List<String> needsMissingPrograms;
  final List<({String module, String package})> needsMissingPython;
  final List<({String name, String package})> needsNode;
  final List<({String name, String package})> needsMissingNode;
  final List<String> needsKeys;
  final List<String> needsMissingKeys;
  final List<String> needsReferencedSkills;
  final List<String> needsMissingReferencedSkills;
  final List<({String from, String path})> needsFiles;
  final List<({String from, String path})> needsMissingFiles;

  /// Admin-only install lines from the skill text (shown as missing with the line; never run).
  final List<({String program, String line})> needsProgramLines;

  /// A saved prompt: user-only, opened by its `/skill:` label with arguments.
  final bool savedPrompt;

  /// Hidden from the model (no menu line); openable by name only.
  final bool disableModelInvocation;

  /// The declared argument hint, when the skill expects input.
  final String argumentHint;

  /// The store origin id (`metadata.runmyai.store`), when declared.
  final String storeOrigin;

  factory SkillCommand.fromMap(Map<String, Object?> m) {
    List<String> strings(Object? v) => [for (final e in (v as List? ?? const [])) if (e is String) e];
    List<({String module, String package})> needs(Object? v) => [
      for (final e in (v as List? ?? const []))
        if (e is Map && e['module'] is String && e['package'] is String)
          (module: e['module'] as String, package: e['package'] as String),
    ];
    List<({String name, String package})> nodeNeeds(Object? v) => [
      for (final e in (v as List? ?? const []))
        if (e is Map && e['name'] is String && e['package'] is String)
          (name: e['name'] as String, package: e['package'] as String),
    ];
    List<({String from, String path})> fileNeeds(Object? v) => [
      for (final e in (v as List? ?? const []))
        if (e is Map && e['from'] is String && e['path'] is String)
          (from: e['from'] as String, path: e['path'] as String),
    ];
    List<({String program, String line})> programLines(Object? v) => [
      for (final e in (v as List? ?? const []))
        if (e is Map && e['program'] is String && e['line'] is String)
          (program: e['program'] as String, line: e['line'] as String),
    ];
    final rawName = m['name'] is String ? m['name'] as String : '';
    final needsMap = m['skillNeeds'] is Map ? (m['skillNeeds'] as Map).cast<String, Object?>() : const <String, Object?>{};
    final missingMap = m['needsMissing'] is Map ? (m['needsMissing'] as Map).cast<String, Object?>() : const <String, Object?>{};
    return SkillCommand(
      name: rawName.startsWith('skill:') ? rawName.substring(6) : rawName,
      description: m['description'] is String ? m['description'] as String : '',
      sourceLabel: m['skillSource'] is String ? m['skillSource'] as String : '',
      skillPath: m['skillPath'] is String ? m['skillPath'] as String : '',
      shadowed: m['shadowed'] == true,
      disabled: m['disabled'] == true,
      diagnostics: strings(m['diagnostics']),
      needsPrograms: strings(needsMap['programs']),
      needsPython: needs(needsMap['python']),
      needsMissingPrograms: strings(missingMap['programs']),
      needsMissingPython: needs(missingMap['python']),
      needsNode: nodeNeeds(needsMap['node']),
      needsMissingNode: nodeNeeds(missingMap['node']),
      needsKeys: strings(needsMap['keys']),
      needsMissingKeys: strings(missingMap['keys']),
      needsReferencedSkills: strings(needsMap['references']),
      needsMissingReferencedSkills: strings(missingMap['references']),
      needsFiles: fileNeeds(needsMap['files']),
      needsMissingFiles: fileNeeds(missingMap['files']),
      needsProgramLines: programLines(needsMap['programLines']),
      savedPrompt: m['savedPrompt'] == true,
      disableModelInvocation: m['disableModelInvocation'] == true,
      argumentHint: m['argumentHint'] is String ? m['argumentHint'] as String : '',
      storeOrigin: m['storeOrigin'] is String ? m['storeOrigin'] as String : '',
    );
  }
}

/// A harness command answered with failure (`success: false`): [message] is the harness's own words.
class HarnessCommandException implements Exception {
  const HarnessCommandException(this.message, {this.command});

  final String message;
  final String? command;

  @override
  String toString() => message;
}

/// The chat metadata the harness keeps in the open chat's file (the `runmyai-chat` snapshot plus its derived
/// title and times), as `set_chat_meta`/`get_chat_meta` answer it. Wrong-typed fields read as absent.
class HarnessChatMeta {
  const HarnessChatMeta({
    this.title,
    required this.createdAt,
    required this.updatedAt,
    this.kind,
    this.pin,
    this.archivedAt,
    this.sort,
    this.modelFileId,
    this.contextLength,
  });

  final String? title;
  final DateTime createdAt;
  final DateTime updatedAt;
  final ChatKind? kind;
  final int? pin;
  final DateTime? archivedAt;
  final double? sort;
  final String? modelFileId;
  final int? contextLength;

  factory HarnessChatMeta.fromJson(Map<String, Object?> json) {
    DateTime time(Object? v) => v is String
        ? DateTime.tryParse(v) ?? DateTime.fromMillisecondsSinceEpoch(0)
        : DateTime.fromMillisecondsSinceEpoch(0);
    return HarnessChatMeta(
      title: json['title'] is String ? json['title'] as String : null,
      createdAt: time(json['createdAt']),
      updatedAt: time(json['updatedAt']),
      kind: switch (json['kind']) {
        'code' => ChatKind.code,
        'chat' => ChatKind.chat,
        _ => null,
      },
      pin: (json['pin'] as num?)?.toInt(),
      archivedAt: json['archivedAt'] is String
          ? DateTime.tryParse(json['archivedAt'] as String)
          : null,
      sort: (json['sort'] as num?)?.toDouble(),
      modelFileId: json['modelFileId'] as String?,
      contextLength: (json['contextLength'] as num?)?.toInt(),
    );
  }
}

/// What a `bash` run (the user's own `!` command) came back with, as the harness reports it.
class BashResult {
  const BashResult({required this.output, this.exitCode, this.cancelled = false, this.truncated = false});

  final String output;
  final int? exitCode;
  final bool cancelled;
  final bool truncated;

  factory BashResult.fromJson(Map<String, Object?> json) => BashResult(
        output: json['output'] as String? ?? '',
        exitCode: (json['exitCode'] as num?)?.toInt(),
        cancelled: json['cancelled'] == true,
        truncated: json['truncated'] == true,
      );
}

/// One part of a verbatim prompt (order preserved, as the app sends it today): text, or an image.
sealed class HarnessPromptPart {
  const HarnessPromptPart();

  Map<String, Object?> toJson();
}

/// A text part of a prompt.
class HarnessTextPart extends HarnessPromptPart {
  const HarnessTextPart(this.text);

  final String text;

  @override
  Map<String, Object?> toJson() => {'type': 'text', 'text': text};
}

/// An image part of a prompt: [data] is base64, [detail] the OpenAI detail, [maxTokens] the token cap.
class HarnessImagePart extends HarnessPromptPart {
  const HarnessImagePart(
    this.data,
    this.mimeType, {
    this.detail,
    this.maxTokens,
  });

  final String data;
  final String mimeType;
  final String? detail;
  final int? maxTokens;

  @override
  Map<String, Object?> toJson() => {
    'type': 'image',
    'data': data,
    'mimeType': mimeType,
    'detail': ?detail,
    'maxTokens': ?maxTokens,
  };
}

/// Talks to the harness over [HarnessManager]: commands answered by id (one request, one response), and one
/// broadcast stream of every parsed line the harness sends (events). The reply stream ([sendPrompt],
/// [retry]) maps the harness's events onto today's [ReplyEvent] surface, with the live-speed
/// and word-time derivation of the direct engine stream fed by the harness's per-chunk timings events.
class HarnessChatClient {
  HarnessChatClient(this._manager) {
    _sub = _manager.stdoutLines.listen(_onLine);
    _stateSub = _manager.states.listen((s) {
      if (s.phase == HarnessPhase.running || s.phase == HarnessPhase.idle) return;
      // Stopped, crashed (restarting) or given up: nothing asked of the old process will be answered, a reply
      // being written is over, and the new process has no session open.
      _failPending('The harness is not running.');
      _turn?._fail(EngineFailure('The harness stopped while the reply was being written.', log: _logTail()));
      _sessionId = null;
    });
  }

  /// The harness process's states (a crash shows as starting again, then running).
  Stream<HarnessState> get harnessStates => _manager.states;

  /// Waits while the harness is starting (at app start, restarting after a crash: bounded by [limit]; the first
  /// setup installing what it needs: as long as that takes); true once it runs. After an error it is tried again
  /// first ([HarnessManager.retry]). A harness that is not starting is not waited for.
  Future<bool> waitUntilRunning({Duration limit = const Duration(seconds: 60)}) async {
    if (_manager.running) return true;
    if (_manager.state.phase == HarnessPhase.error) _manager.retry();
    while (_manager.state.phase == HarnessPhase.starting) {
      try {
        await _manager.states.firstWhere((s) => s.phase != HarnessPhase.starting).timeout(limit);
      } on TimeoutException {
        if (!_manager.settingUp) return false;
      }
    }
    return _manager.running;
  }

  /// Why the harness is not running, when it says (a setup that failed, too many crashes).
  String? get notRunningReason => _manager.state.message;

  final HarnessManager _manager;
  StreamSubscription<String>? _sub;
  StreamSubscription<HarnessState>? _stateSub;

  final _events = StreamController<Map<String, Object?>>.broadcast();
  final _pending = <String, Completer<Map<String, Object?>>>{};
  var _nextId = 0;
  var _disposed = false;
  _Turn? _turn;
  String? _sessionId;

  /// Every parsed line the harness sends, responses included.
  Stream<Map<String, Object?>> get events => _events.stream;

  /// The open session's id, once an [openSession] or [getState] has named it.
  String? get sessionId => _sessionId;

  /// The harness's last log lines (its stderr and lifecycle lines), for a failure message.
  List<String> get logTail {
    final log = _manager.log;
    return log.length <= 12 ? log : log.sublist(log.length - 12);
  }

  /// Stops listening and fails anything still waiting for an answer.
  Future<void> dispose() async {
    _disposed = true;
    await _sub?.cancel();
    await _stateSub?.cancel();
    _failPending('The harness client was closed.');
    _turn?.kill();
    await _events.close();
  }

  void _onLine(String line) {
    final Object? decoded;
    try {
      decoded = jsonDecode(line);
    } on FormatException {
      return;
    }
    if (decoded is! Map) return;
    final msg = decoded.cast<String, Object?>();
    if (!_events.isClosed) _events.add(msg);
    final id = msg['id'];
    if (msg['type'] == 'response' && id is String && _pending.containsKey(id)) {
      final completer = _pending.remove(id)!;
      if (msg['success'] == true) {
        if (!completer.isCompleted) completer.complete(msg);
      } else if (!completer.isCompleted) {
        completer.completeError(
          HarnessCommandException(
            msg['error'] is String
                ? msg['error'] as String
                : 'The harness refused the command.',
            command: msg['command'] is String ? msg['command'] as String : null,
          ),
        );
      }
      return;
    }
    final turn = _turn;
    if (turn != null) return turn.onEvent(msg);
    // (a compaction with nothing replying)
    final session = msg['sessionId'];
    if (_onCompactRead == null || (session != null && _sessionId != null && session != _sessionId)) return;
    if (msg['type'] == 'compaction_reading') _onCompactRead!(null);
    if (msg['type'] == 'engine_progress') _onCompactRead!(_progressOf(msg));
  }

  void Function(ReplyProgress? progress)? _onCompactRead;

  static ReplyProgress _progressOf(Map<String, Object?> msg) => ReplyProgress(
    processed: (msg['processed'] as num?)?.toInt() ?? 0,
    total: (msg['total'] as num?)?.toInt() ?? 0,
    cached: (msg['cache'] as num?)?.toInt() ?? 0,
    millis: (msg['timeMs'] as num?)?.toInt() ?? 0,
  );

  void _failPending(String message) {
    for (final completer in _pending.values) {
      if (!completer.isCompleted) {
        completer.completeError(HarnessCommandException(message));
      }
    }
    _pending.clear();
  }

  /// Sends one command and waits for its answer by id; a `success: false` answer throws
  /// [HarnessCommandException] with the harness's words.
  Future<Map<String, Object?>> _command(
    String type,
    Map<String, Object?> fields,
  ) {
    if (_disposed || !_manager.running) {
      throw HarnessCommandException(
        'The harness is not running.',
        command: type,
      );
    }
    final id = 'c${_nextId++}';
    final completer = Completer<Map<String, Object?>>();
    _pending[id] = completer;
    _manager.send({'id': id, 'type': type, ...fields});
    return completer.future;
  }

  /// Sends one command and waits for its answer (the public form of the
  /// private request path above, for the jobs surfaces: they ride the same
  /// id-matched loop instead of running a second one over the manager).
  Future<Map<String, Object?>> request(String type, Map<String, Object?> fields) => _command(type, fields);

  /// Answers one `extract_text_request` (the harness sends no reply for it): the converted [text], or
  /// the [error] when conversion failed. [id] is the request's own id.
  void respondExtractText({required String id, String? text, String? error}) {
    if (_disposed || !_manager.running) return;
    _manager.send({
      'type': 'extract_text_response',
      'id': id,
      'text': ?text,
      'error': ?error,
    });
  }

  /// Pushes one session's chat settings: the undo limit and skip patterns (process-wide in the harness) and
  /// the chat's turned-off skills.
  Future<void> setChatSettings({
    String? sessionId,
    required int undoLimitBytes,
    required List<String> undoSkipPatterns,
    required List<String> skillsDisabled,
  }) async {
    _dataOf(
      await _command('set_chat_settings', {
        'sessionId': ?sessionId,
        'undoLimitBytes': undoLimitBytes,
        'undoSkipPatterns': undoSkipPatterns,
        'skillsDisabled': skillsDisabled,
      }),
    );
  }

  /// Pushes the saved skill-key names the harness should put into every model
  /// command's environment (values are fetched later by name only).
  Future<void> setSkillKeys(List<String> keys) async {
    await _command('set_skill_keys', {'keys': keys});
  }

  /// Fills a password prompt: the value goes only to the job's terminal
  /// (the harness writes it as a secret; nothing is logged).
  /// [savedName]: the saved password the value came from (its name only); null: the user typed it.
  Future<void> passwordInput(String jobId, String value, {String? savedName}) async {
    _dataOf(await _command('password_input', {'jobId': jobId, 'value': value, 'savedName': ?savedName}));
  }

  /// Cancels at the password box: the harness stops the job.
  Future<void> passwordCancel(String jobId) async {
    _dataOf(await _command('password_cancel', {'jobId': jobId}));
  }

  /// Asks the model to pick among [entries] (id, name and known uses only,
  /// never values) for the job waiting at its password prompt. Returns the
  /// pick id; the answer arrives later as a `secret_pick_done` event.
  Future<String> secretPick({
    required String jobId,
    required String promptTail,
    required String commandLabel,
    required List<({String id, String name, List<({String program, String target})> uses})> entries,
  }) async {
    final data = _dataOf(
      await _command('secret_pick', {
        'jobId': jobId,
        'promptTail': promptTail,
        'commandLabel': commandLabel,
        'entries': [
          for (final e in entries)
            {
              'id': e.id,
              'name': e.name,
              'uses': [
                for (final u in e.uses) {'program': u.program, 'target': u.target},
              ],
            },
        ],
      }),
    );
    return data['pickId'] as String? ?? '';
  }

  /// Answers one `secret_fill_request` (null: no saved secret by that name).
  /// The value travels in memory only, never logged.
  void respondSecretFill(String id, String? value) {
    if (_disposed || !_manager.running) return;
    _manager.send({'type': 'secret_fill_response', 'id': id, 'value': value});
  }

  /// Answers one `secret_save_request` with the pop-up's outcome.
  void respondSecretSave(String id, {required bool saved, String? name}) {
    if (_disposed || !_manager.running) return;
    _manager.send({'type': 'secret_save_response', 'id': id, 'saved': saved, 'name': ?name});
  }

  /// Every command `get_commands` reports (raw wire maps): skills, extension
  /// (package) commands and prompts, for [folder] (null: ours only — the
  /// wire's empty folder). With [includeDisabled], switched-off and broken
  /// skills come along too, each with its missing needs checked (Settings' read).
  Future<List<Map<String, Object?>>> getCommands({String? folder, bool includeDisabled = false}) async {
    final data = _dataOf(
      await _command('get_commands', {
        if (includeDisabled) 'includeDisabled': true,
        'folder': folder ?? '',
      }),
    );
    return [
      for (final e in data['commands'] as List? ?? const [])
        if (e is Map) e.cast<String, Object?>(),
    ];
  }

  Future<List<SkillCommand>> getSkills({String? folder, bool includeDisabled = false}) async =>
      [for (final c in await getCommands(folder: folder, includeDisabled: includeDisabled)) if (c['source'] == 'skill') SkillCommand.fromMap(c)];

  Map<String, Object?> _dataOf(Map<String, Object?> response) =>
      response['data'] is Map
      ? (response['data'] as Map).cast<String, Object?>()
      : const {};

  /// Creates a session at [sessionPath] (its id [id], in [cwd], stamped with this PC's [pcId]), or a plain new
  /// session. True when the harness cancelled.
  Future<bool> newSession({
    String? id,
    String? cwd,
    String? sessionPath,
    String? pcId,
    String? parentSession,
  }) async {
    final r = await _command('new_session', {
      'sessionId': ?id,
      'cwd': ?cwd,
      'sessionPath': ?sessionPath,
      'pcId': ?pcId,
      'parentSession': ?parentSession,
    });
    final cancelled = _dataOf(r)['cancelled'] == true;
    // The harness is on the new session now: its engine events carry this id (null id: Pi picked one - accept any).
    if (!cancelled) _sessionId = id;
    return cancelled;
  }

  /// Opens the chat file at [path], repairing it first if needed; the answer names its session and what the
  /// repair dropped or synthesized.
  Future<
    ({
      bool cancelled,
      String sessionId,
      ({int droppedLines, bool synthesizedHeader})? repaired,
    })
  >
  openSession(String path, {String? cwd}) async {
    final r = await _command('open_session', {'path': path, 'cwd': ?cwd});
    final data = _dataOf(r);
    final sessionId = data['sessionId'] is String
        ? data['sessionId'] as String
        : '';
    if (sessionId.isNotEmpty) _sessionId = sessionId;
    final repaired = data['repaired'] is Map
        ? (data['repaired'] as Map).cast<String, Object?>()
        : null;
    return (
      cancelled: data['cancelled'] == true,
      sessionId: sessionId,
      repaired: repaired == null
          ? null
          : (
              droppedLines: (repaired['droppedLines'] as num?)?.toInt() ?? 0,
              synthesizedHeader: repaired['synthesizedHeader'] == true,
            ),
    );
  }

  /// The open session's state, as far as the app reads it.
  Future<({String sessionId, bool isStreaming, String? sessionFile})>
  getState() async {
    final data = _dataOf(await _command('get_state', {}));
    final sessionId = data['sessionId'] is String
        ? data['sessionId'] as String
        : '';
    if (sessionId.isNotEmpty) _sessionId = sessionId;
    return (
      sessionId: sessionId,
      isStreaming: data['isStreaming'] == true,
      sessionFile: data['sessionFile'] is String
          ? data['sessionFile'] as String
          : null,
    );
  }

  /// Patches the open chat's metadata (absent keys unchanged, null clears; a `bookmark` patch toggles one
  /// message's bookmark). Answers the full snapshot afterwards.
  /// With [otherChat] (its chat.jsonl and id) the patch goes to that chat's own file, not the open one's.
  Future<HarnessChatMeta> setChatMeta(Map<String, Object?> patch, {({String sessionPath, String chatId})? otherChat}) async {
    final data = _dataOf(await _command('set_chat_meta', {
      'patch': patch,
      if (otherChat != null) ...{'sessionPath': otherChat.sessionPath, 'chatId': otherChat.chatId},
    }));
    return HarnessChatMeta.fromJson(
      data['chat'] is Map
          ? (data['chat'] as Map).cast<String, Object?>()
          : const {},
    );
  }

  /// The open chat's metadata snapshot.
  Future<HarnessChatMeta> getChatMeta() async {
    final data = _dataOf(await _command('get_chat_meta', {}));
    return HarnessChatMeta.fromJson(
      data['chat'] is Map
          ? (data['chat'] as Map).cast<String, Object?>()
          : const {},
    );
  }

  /// Leaves the folder-moved line for the next model call in the open chat: appends a custom
  /// entry naming the chat's new main folder [path] (the harness folds the line into that call;
  /// it never becomes part of a user message).
  Future<void> appendFolderMoved(String path) => _command('folder_moved', {'path': path});

  /// Runs [command] as the user's own command in the open session (its cwd: the chat's main
  /// folder or `files/`), waits for it to end, and answers what it printed. The harness records
  /// the run in the chat file (a `bashExecution` entry the model reads with its next message).
  Future<BashResult> bash(String command) async =>
      BashResult.fromJson(_dataOf(await _command('bash', {'command': command})));

  /// Stops the `bash` run in progress in the open session, if any.
  Future<void> abortBash() => _command('abort_bash', {});

  /// Goes back to before the user message [entryId]: it and everything after it leave the chat (the files are put
  /// back separately, by [restoreTo]).
  Future<void> rewind(String entryId, {bool filesKept = false}) async {
    _dataOf(await _command('rewind', {'entryId': entryId, if (filesKept) 'filesKept': true}));
  }

  /// Binds the open session to the app's engine: where it answers, under which conversation id, thinking on or
  /// off (with its effort), the reply-length cap, whether it takes images and the model's name (for the date line). [undoAvailable] as the harness
  /// answers it: false when git is missing there, hiding every undo affordance here.
  Future<({String conversationId, List<String> models, bool undoAvailable})> setEngine({
    required String baseUrl,
    required String conversationId,
    bool? thinking,
    String? effort,
    int? maxOutputTokens,
    bool? vision,
    bool? extractText,
    String? modelName,
    Map<String, num>? sampling,
    List<({bool? on, String? effort})>? openings,
  }) async {
    final data = _dataOf(
      await _command('set_engine', {
        'baseUrl': baseUrl,
        'conversationId': conversationId,
        if (thinking != null)
          'thinking': {'enabled': thinking, 'effort': ?effort},
        'maxOutputTokens': ?maxOutputTokens,
        'vision': ?vision,
        'extractText': ?extractText,
        'modelName': ?modelName,
        if (sampling != null && sampling.isNotEmpty) 'sampling': sampling,
        if (openings != null)
          'openings': [for (final o in openings) {'enabled': ?o.on, 'effort': ?o.effort}],
      }),
    );
    return (
      conversationId: data['conversationId'] is String
          ? data['conversationId'] as String
          : conversationId,
      models: [
        for (final m in data['models'] as List? ?? const [])
          if (m is String) m,
      ],
      undoAvailable: data['undoAvailable'] == true,
    );
  }

  /// The files one step of one turn changed (see the harness's `snapshot_changes`): each with its kind
  /// (`added`, `modified` or `deleted`) and its text diff when it has one. Addressed by the step's
  /// [toolCallId] (parallel calls can end out of order, so an index can point at another call);
  /// [step] stays for entries recorded before calls carried ids.
  Future<List<({String path, String kind, String? diff})>> snapshotChanges(String at, {int? step, String? toolCallId}) async {
    final data = _dataOf(await _command('snapshot_changes', {'at': at, 'step': ?step, 'toolCallId': ?toolCallId}));
    return [
      for (final c in data['changes'] as List? ?? const [])
        if (c is Map && c['path'] is String)
          (
            path: c['path'] as String,
            kind: c['kind'] is String ? c['kind'] as String : 'modified',
            diff: c['diff'] is String ? c['diff'] as String : null,
          ),
    ];
  }

  /// Puts one file back to how it was before the step addressed by [toolCallId] (or [step], for
  /// entries recorded before calls carried ids) of the turn at [at] (deleting it when the step
  /// created it). Throws [HarnessCommandException] when the harness refuses (a reply in progress, over the
  /// size limit, no snapshot).
  Future<void> undoFile({required String at, int? step, String? toolCallId, required String path}) async {
    _dataOf(await _command('undo_file', {'at': at, 'step': ?step, 'toolCallId': ?toolCallId, 'path': path}));
  }

  /// Puts the chat's files back to one point of the turn at [at]: `before-turn` (going back) or
  /// `after-turn` (a version flip). Answers what the AI made that stays, as paths in the folder: there is no copy of
  /// it, or the user changed it since. Throws [HarnessCommandException] when refused.
  Future<List<String>> restoreTo({required String at, required String phase}) async {
    final left = _dataOf(await _command('restore_to', {'at': at, 'phase': phase}))['left'];
    return [for (final p in left is List ? left : const []) if (p is String) p];
  }

  /// The current session's context anchor (`get_session_stats`): tokens in context now
  /// (null right after a compaction, before the next reply's usage lands) and the window.
  Future<({int? tokens, int contextWindow})> getSessionStats() async {
    final data = _dataOf(await _command('get_session_stats', {}));
    final usage = data['contextUsage'];
    if (usage is! Map) return (tokens: null, contextWindow: 0);
    final m = usage.cast<String, Object?>();
    return (
      tokens: (m['tokens'] as num?)?.toInt(),
      contextWindow: (m['contextWindow'] as num?)?.toInt() ?? 0,
    );
  }

  /// The exact segment breakdown for the ring card (`context_usage`): rows sum
  /// to [tokens]; [earlier] is null until a compaction exists.
  Future<({int tokens, int contextWindow, bool exact, int instructions, int? earlier, int chat, int files})>
      contextUsage() async {
    final data = _dataOf(await _command('context_usage', {}));
    final rows = data['rows'] is Map ? (data['rows']! as Map).cast<String, Object?>() : const <String, Object?>{};
    return (
      tokens: (data['tokens'] as num?)?.toInt() ?? 0,
      contextWindow: (data['contextWindow'] as num?)?.toInt() ?? 0,
      exact: data['exact'] == true,
      instructions: (rows['instructions'] as num?)?.toInt() ?? 0,
      earlier: (rows['earlier'] as num?)?.toInt(),
      chat: (rows['chat'] as num?)?.toInt() ?? 0,
      files: (rows['files'] as num?)?.toInt() ?? 0,
    );
  }

  /// Compacts the current session's context: now, or at the next pause of its running reply, which then goes on.
  /// Returns when it is done, the model having read what it left. [onRead] (with nothing replying): that reading began
  /// (null), and how far it is. Throws [HarnessCommandException] when refused.
  Future<void> compact({void Function(ReplyProgress? progress)? onRead}) async {
    _onCompactRead = onRead;
    try {
      _dataOf(await _command('compact', {'atNextPause': true}));
    } finally {
      _onCompactRead = null;
    }
  }

  /// Whether any snapshot or outside backup changed after the message at [at] (the going-back ask).
  Future<bool> filesChangedSince(String at) async {
    final data = _dataOf(await _command('files_changed_since', {'at': at}));
    return data['changed'] == true;
  }

  /// Stops one chat's background tasks and its terminal; done once they have ended.
  Future<void> stopChatJobs(String chatId) async {
    _dataOf(await _command('stop_all_jobs', {'chatId': chatId}));
  }

  /// Deletes one (closed) chat's undo stores in the harness (its shadow repos and backups) and stops its background
  /// tasks and terminal; done once they have ended.
  Future<void> deleteChatFiles(String chatId) async {
    _dataOf(await _command('delete_chat_files', {'chatId': chatId}));
  }

  /// Selects the engine's model ([modelId], as `set_engine` listed it) for the session; the harness skips it when that
  /// model is already the session's.
  Future<void> setModel(String modelId) async {
    _dataOf(await _command('set_model', {'provider': 'tokenwing', 'modelId': modelId}));
  }

  /// The steering mode Pi delivers queued steering in (`all` delivers every queued message together,
  /// which the sentence-end cut needs; the default `one-at-a-time` only takes one per turn boundary).
  Future<void> setSteeringMode(String mode) async {
    _dataOf(await _command('set_steering_mode', {'mode': mode}));
  }

  /// The follow-up mode, as [setSteeringMode] for follow-ups.
  Future<void> setFollowUpMode(String mode) async {
    _dataOf(await _command('set_follow_up_mode', {'mode': mode}));
  }

  /// The session's entries, for finding a message's entry id by its place in the file (message entries in file
  /// order are the chat's messages in order, so an entry's index among them is its node number).
  Future<List<({String id, String type, String? role})>> getEntries() async {
    final data = _dataOf(await _command('get_entries', {}));
    final entries = data['entries'] as List? ?? const [];
    return [
      for (final e in entries)
        if (e is Map && e['id'] is String)
          (
            id: e['id'] as String,
            type: e['type'] is String ? e['type'] as String : '',
            role: e['message'] is Map && (e['message'] as Map)['role'] is String
                ? (e['message'] as Map)['role'] as String
                : null,
          ),
    ];
  }

  /// The words of each user message of the session, by its entry id: the text parts of its content (and what was
  /// typed, for a message the model got as a note about it).
  Future<Map<String, List<String>>> userTexts() async {
    final data = _dataOf(await _command('get_entries', {}));
    final entries = data['entries'] as List? ?? const [];
    final texts = <String, List<String>>{
      for (final e in entries)
        if (e is Map && e['id'] is String && e['message'] is Map && (e['message'] as Map)['role'] == 'user')
          e['id'] as String: switch ((e['message'] as Map)['content']) {
            final String text => [text],
            final List parts => [
                for (final p in parts)
                  if (p is Map && p['type'] == 'text' && p['text'] is String) p['text'] as String,
              ],
            _ => <String>[],
          },
    };
    for (final e in entries) {
      if (e case {'customType': 'runmyai-steer-text', 'data': {'entryId': final String id, 'text': final String text}}) {
        texts[id]?.add(text);
      }
    }
    return texts;
  }

  /// Keeps what the app knows of a finished reply in the chat file: its [stats] and [thinkingMillis] (on the
  /// assistant message [entryId]) and the quoted [rows] of user messages (each `{entryId, rows}`).
  Future<void> addReplyRecords({
    required String entryId,
    Map<String, Object?>? stats,
    int? thinkingMillis,
    List<Map<String, Object?>>? rows,
  }) async {
    _dataOf(await _command('add_reply_records', {
      'entryId': entryId,
      'stats': ?stats,
      'thinkingMillis': ?thinkingMillis,
      'rows': ?rows,
    }));
  }

  /// Stops the reply in progress.
  Future<void> abort() => _command('abort', {});

  /// What a message is sent as: its text, and with files its parts ([content]) and the files' records, which the
  /// harness keeps in the chat file with the message.
  static Map<String, Object?> _sentAs(
    String message,
    List<HarnessPromptPart>? content,
    List<ChatAttachment> attachments,
  ) => {
    'message': message,
    if (content != null) 'content': [for (final p in content) p.toJson()],
    if (attachments.isNotEmpty) 'attachments': [for (final a in attachments) a.toJson()],
  };

  /// Queues [message] to be read mid-reply (Enter while it works); answers its disposition.
  Future<String> steer(
    String message, {
    List<HarnessPromptPart>? content,
    List<ChatAttachment> attachments = const [],
  }) async {
    final data = _dataOf(await _command('steer', _sentAs(message, content, attachments)));
    return data['disposition'] is String ? data['disposition'] as String : 'queued';
  }

  /// Queues [message] to run after the reply in progress ends (Ctrl+Enter); answers its disposition.
  Future<String> followUp(
    String message, {
    List<HarnessPromptPart>? content,
    List<ChatAttachment> attachments = const [],
  }) async {
    final data = _dataOf(await _command('follow_up', _sentAs(message, content, attachments)));
    return data['disposition'] is String ? data['disposition'] as String : 'queued';
  }

  /// Drops the queued steering/follow-up messages; answers what was dropped.
  Future<({List<String> steering, List<String> followUp})> clearQueue() async {
    final data = _dataOf(await _command('clear_queue', {}));
    List<String> textsOf(Object? v) => [
      for (final e in v as List? ?? const [])
        if (e is String) e,
    ];
    return (
      steering: textsOf(data['steering']),
      followUp: textsOf(data['followUp']),
    );
  }

  /// Takes the waiting message [text] (as queue_update lists it) back; false when the model already has it.
  Future<bool> takeBackFollowUp(String text) async =>
      _dataOf(await _command('take_back_follow_up', {'message': text}))['taken'] == true;

  /// Sends a message, as today's reply stream: its pieces (`content` parts verbatim when given, else the plain
  /// [message]), its thinking, prompt progress and speeds, ending with [ReplyDone] — or an [EngineFailure]
  /// stream error. Cancelling the subscription stops the reply. One turn at a time.
  Stream<ReplyEvent> sendPrompt({
    required String message,
    List<HarnessPromptPart>? content,
    List<ChatAttachment> attachments = const [],
  }) => _startTurn('prompt', _sentAs(message, content, attachments));

  /// Re-asks after a failed reply at [entryId], in its conversation; answers once the turn has started.
  Stream<ReplyEvent> retry(String entryId) =>
      _startTurn('retry', {'entryId': entryId});

  /// Continues the open chat's paused reply from where it stopped: its new words come as the reply's pieces,
  /// written on after the paused ones; answers once the turn has started.
  Stream<ReplyEvent> resume() => _startTurn('resume', {});

  /// Hands the open chat's finished-job news to the model as a reply of its own (no user message); a turn with
  /// nothing waiting any more ends at once with nothing written.
  Stream<ReplyEvent> deliverNews() => _startTurn('deliver_notices', {});

  /// The chat whose model is loaded (null: none): only there may finished-job news start a reply by itself.
  Future<void> setActiveChat(String? sessionId) async {
    await _command('set_focused', {'sessionId': sessionId});
  }

  Stream<ReplyEvent> _startTurn(String command, Map<String, Object?> fields) {
    if (_turn != null) throw StateError('A reply is already in progress.');
    final turn = _Turn(this, command, fields);
    _turn = turn;
    turn.start();
    return turn.stream;
  }

  /// The engine log tail for a failure message (the harness's own last lines).
  List<String> _logTail() {
    final log = _manager.log;
    return log.length <= 12 ? log : log.sublist(log.length - 12);
  }
}

/// One reply turn: the command is sent, then the harness's events become [ReplyEvent]s until the turn ends.
class _Turn {
  _Turn(this._client, this._command, this._fields) {
    _out = StreamController<ReplyEvent>(onCancel: _cancelled);
  }

  final HarnessChatClient _client;
  final String _command;
  final Map<String, Object?> _fields;
  late final StreamController<ReplyEvent> _out;

  Stream<ReplyEvent> get stream => _out.stream;

  final _speed = LiveSpeed();
  final _clock = Stopwatch()..start();
  Timer? _ticks;
  var _done = false;
  var _text = '';
  var _thinking = '';
  Map<String, Object?>? _lastAgentEnd;
  // The last extension error's text: the harness sends these for any handler failure and keeps writing the
  // reply, so it is shown only if the run ends without an answer.
  String? _lastExtensionError;

  // The breaks inside one run: the first user message is the prompt; a user message after it (steering
  // delivered / a follow-up) is buffered until the next assistant starts, then emitted with that start,
  // so a thinking-steer (no new assistant message) never breaks the bubble it continues.

  /// The reply's own message has passed: any later one was sent into it. A reply that goes on (Resume), is tried
  /// again or brings a task's news has no message of its own.
  late var _sawOwnMessage = _command != 'prompt';
  var _assistantStarts = 0;
  final _pendingUserTexts = <String>[];
  String? _lastAssistantStop;

  // The word-time derivation of the direct engine stream (ChatStreamReader), fed by the per-chunk timings.
  var _written = 0;
  var _lastWords = 0;

  // The step being written now (its tool, its arguments so far) and when the screen was last told.
  String? _draftName;
  var _draftJson = '';
  var _draftShown = DateTime.fromMillisecondsSinceEpoch(0);
  var _lastMillis = 0.0;
  final _wordMillis = <double>[];
  var _timings = <String, Object?>{};
  var _finalTimings = <String, Object?>{};
  double? _average;
  // The engine's counters start again at zero in each engine request of one reply (one per assistant message).
  // [_lastRaw] is the last value seen in the current request; [_requestBase] the sums of the finished ones.
  static const _summed = ['predicted_n', 'predicted_ms', 'prompt_n', 'prompt_ms', 'cache_n'];
  final _lastRaw = <String, num>{};
  final _requestBase = <String, num>{};

  Future<void> start() async {
    _ticks = Timer.periodic(LiveSpeed.every, (_) {
      final live = _speed.tick(_clock.elapsed);
      if (live != null && !_done) {
        _out.add(ReplySpeed(live: live, average: _average, predicted: _written));
      }
    });
    try {
      final response = await _client._command(_command, _fields);
      // The harness handled the prompt itself (a command it runs on its own): no run starts, so nothing
      // more will come and the reply is complete.
      if (_client._dataOf(response)['disposition'] == 'handled') _close();
    } catch (e) {
      _fail(
        EngineFailure(
          e is HarnessCommandException ? e.message : '$e',
          log: _client._logTail(),
        ),
      );
    }
  }

  /// The reply was cancelled (Stop): the harness is told to abort, and the cancel waits for its answer (bounded),
  /// so the next turn does not reach a harness that is still stopping this one.
  Future<void> _cancelled() async {
    if (_done) return;
    _finish();
    try {
      await _client._command('abort', {}).timeout(const Duration(seconds: 5));
    } catch (_) {
      // (Not running any more, or no answer in time: nothing more to wait for.)
    }
  }

  /// Ends the stream with an error (the client went away).
  void kill() =>
      _fail(EngineFailure('The harness ended.', log: _client._logTail()));

  void _finish() {
    _done = true;
    _ticks?.cancel();
    if (identical(_client._turn, this)) _client._turn = null;
  }

  void _fail(EngineFailure failure) {
    if (_done) return;
    _finish();
    _out.addError(failure);
    unawaited(_out.close());
  }

  void _close() {
    if (_done) return;
    _finish();
    unawaited(_out.close());
  }

  bool _forThisSession(Map<String, Object?> msg) {
    final session = msg['sessionId'];
    final mine = _client._sessionId;
    return session == null || mine == null || session == mine;
  }

  void onEvent(Map<String, Object?> msg) {
    if (_done) return;
    switch (msg['type']) {
      case 'agent_start':
        _text = '';
        _thinking = '';
        _assistantStarts = 0;
        _lastAssistantStop = null;
      case 'message_start':
        final m = msg['message'];
        if (m is Map && m['role'] == 'assistant') {
          _assistantStarts++;
          if (_assistantStarts > 1 || _pendingUserTexts.isNotEmpty) {
            for (final text in _pendingUserTexts) {
              _out.add(ReplyUserMessage(text));
            }
            _pendingUserTexts.clear();
            _out.add(ReplyNextMessage(interrupted: _lastAssistantStop == 'aborted'));
          }
          _lastAssistantStop = null;
          _text = '';
          _thinking = '';
        } else if (m is Map && m['role'] == 'user') {
          if (_sawOwnMessage) {
            // (a steering message's own words: the model reads them inside a note the screen never shows)
            final typed = msg['userText'];
            _pendingUserTexts.add(typed is String ? typed : _messageText(m));
          } else {
            _sawOwnMessage = true;
          }
        }
      case 'message_end':
        final m = msg['message'];
        if (m is Map && m['role'] == 'assistant') {
          _lastAssistantStop = m['stopReason'] is String ? m['stopReason'] as String : null;
          // (the request's own count: its prompt, what was already in the engine's memory, and what it wrote)
          final usage = m['usage'];
          if (usage is Map) {
            int n(String k) => (usage[k] as num?)?.toInt() ?? 0;
            final total = n('input') + n('output') + n('cacheRead') + n('cacheWrite');
            if (total > 0) _out.add(ReplyContext(total));
          }
        }
      case 'message_update':
        // Pi's RPC mode sends each piece as a delta in assistantMessageEvent (no message content on the line).
        final delta = msg['assistantMessageEvent'];
        if (delta is Map) {
          // A step being written (a file's whole content can take minutes): shown as it grows, a few times a second.
          switch (delta['type']) {
            case 'toolcall_start':
              _draftName = delta['toolName'] is String ? delta['toolName'] as String : 'tool';
              _draftJson = '';
              _draftShown = DateTime.now();
              _out.add(ReplyToolDraft(callId: delta['id'] is String ? delta['id'] as String : null, name: _draftName));
              return;
            case 'toolcall_delta':
              final name = _draftName;
              final piece = delta['delta'];
              if (name != null && piece is String) {
                _draftJson += piece;
                final now = DateTime.now();
                if (now.difference(_draftShown).inMilliseconds >= 250) {
                  _draftShown = now;
                  _out.add(ReplyToolDraft(name: name, argsJson: _draftJson));
                }
              }
              return;
            case 'toolcall_end':
              _draftName = null;
              _draftJson = '';
              _out.add(const ReplyToolDraft());
              return;
          }
          final piece = delta['delta'];
          if (piece is String && piece.isNotEmpty) {
            if (delta['type'] == 'text_delta') {
              _text += piece;
              _out.add(ReplyText(piece));
            } else if (delta['type'] == 'thinking_delta') {
              _thinking += piece;
              _out.add(ReplyThinking(piece));
            }
          }
          return;
        }
        final m = msg['message'];
        if (m is Map) {
          final content = m.cast<String, Object?>()['content'];
          if (content is List) {
            final parts = [
              for (final p in content)
                if (p is Map) p.cast<String, Object?>(),
            ];
            _thinking = _emitSuffix(
              _thinking,
              [
                for (final p in parts)
                  if (p['type'] == 'thinking' && p['thinking'] is String)
                    p['thinking'] as String,
              ].join(),
              ReplyThinking.new,
            );
            _text = _emitSuffix(
              _text,
              [
                for (final p in parts)
                  if (p['type'] == 'text' && p['text'] is String)
                    p['text'] as String,
              ].join(),
              ReplyText.new,
            );
          }
        }
      case 'tool_execution_start':
        if (!_forThisSession(msg)) return;
        final startArgs = _asMapOf(msg['args']);
        final startName = msg['toolName'] as String? ?? '';
        _out.add(
          ReplyToolStart(
            callId: msg['toolCallId'] as String? ?? '',
            name: startName,
            label: msg['toolLabel'] as String? ?? startName,
            argsText: stepArgsText(startName, startArgs),
            args: startArgs,
          ),
        );
      case 'tool_execution_update':
        if (!_forThisSession(msg)) return;
        _out.add(
          ReplyToolUpdate(
            callId: msg['toolCallId'] as String? ?? '',
            resultText: _toolTextOf(msg['partialResult']),
            details: _toolDetailsOf(msg['partialResult']),
          ),
        );
      case 'tool_execution_end':
        if (!_forThisSession(msg)) return;
        final endName = msg['toolName'] as String? ?? '';
        _out.add(
          ReplyToolEnd(
            callId: msg['toolCallId'] as String? ?? '',
            name: endName,
            label: msg['toolLabel'] as String? ?? endName,
            resultText: _toolTextOf(msg['result']),
            isError: msg['isError'] == true,
            details: _toolDetailsOf(msg['result']),
            durationMs: (msg['durationMs'] as num?)?.toInt(),
          ),
        );
      case 'auto_retry_start':
        if (!_forThisSession(msg)) return;
        _out.add(ReplyRetry((msg['attempt'] as num?)?.toInt() ?? 1, (msg['maxAttempts'] as num?)?.toInt() ?? 1));
      case 'auto_retry_end':
        if (!_forThisSession(msg)) return;
        _out.add(const ReplyRetry(0, 0, active: false));
      case 'compaction_start':
        if (!_forThisSession(msg)) return;
        _out.add(const ReplyCompacting(true));
      case 'compaction_reading':
        if (!_forThisSession(msg)) return;
        _out.add(const ReplyCompacting(true, reading: true));
      case 'compaction_end':
        if (!_forThisSession(msg)) return;
        _out.add(ReplyCompacting(false, compacted: msg['compacted'] == true));
      case 'engine_progress':
        if (!_forThisSession(msg)) return;
        _out.add(HarnessChatClient._progressOf(msg));
      case 'engine_timings_partial':
        if (!_forThisSession(msg)) return;
        final timings = msg['timings'];
        if (timings is Map) {
          _readTimings(timings.cast<String, Object?>());
          _speed.add(_clock.elapsed, _written);
        }
      case 'engine_timings':
        if (!_forThisSession(msg)) return;
        final timings = msg['timings'];
        if (timings is Map) {
          _finalTimings = _readTimings(timings.cast<String, Object?>());
          _speed.add(_clock.elapsed, _written);
        }
      case 'extension_error':
        if (!_forThisSession(msg)) return;
        _lastExtensionError = _errorTextOf(msg);
      case 'agent_end':
        // Not the end yet: Pi may retry a failed reply by itself (auto_retry_start ... another agent_end). The
        // run is over at agent_settled; its outcome is the last agent_end's.
        _lastAgentEnd = msg;
      case 'agent_settled':
        final end = _lastAgentEnd;
        if (end != null) {
          _agentEnd(end);
        } else {
          _noAnswer();
        }
      default:
        // (test copies: an event the reply has no name for, so the step block can be taught it)
        final type = msg['type'];
        if (type is String && _unnamed.add(type)) eventNote('reply: unnamed harness event "$type"');
    }
  }

  /// The harness events met during this client's replies that the app has no case for (each logged once).
  final _unnamed = <String>{};

  /// Ends the reply with a failure: the run settled without an answer. The last extension error, if any,
  /// is the likely cause, so its text goes on a new line.
  void _noAnswer() {
    final extension = _lastExtensionError;
    _fail(
      EngineFailure(
        'The reply ended without an answer.${extension == null ? '' : '\n$extension'}',
        log: _client._logTail(),
      ),
    );
  }

  /// The text of a user [message] (its string content, or its text parts joined).
  static String _messageText(Map m) {
    final content = m['content'];
    if (content is String) return content;
    if (content is List) {
      return [
        for (final p in content)
          if (p is Map && p['type'] == 'text' && p['text'] is String) p['text'] as String,
      ].join();
    }
    return '';
  }

  static Map<String, Object?>? _asMapOf(Object? v) => v is Map ? v.cast<String, Object?>() : null;

  /// The text of a tool [result] (its content parts joined, or its output/text field).
  static String _toolTextOf(Object? result) {
    if (result is String) return result;
    if (result is Map) {
      final m = result.cast<String, Object?>();
      final content = m['content'];
      if (content is List) {
        final joined = [
          for (final p in content)
            if (p is Map && p['type'] == 'text' && p['text'] is String) p['text'] as String,
        ].join();
        if (joined.isNotEmpty) return joined;
      }
      final output = m['output'];
      if (output is String) return output;
      final text = m['text'];
      if (text is String) return text;
    }
    return '';
  }

  static Map<String, Object?>? _toolDetailsOf(Object? result) =>
      result is Map ? _asMapOf(result['details']) : null;

  /// Emits what [now] adds over [before] (the partial message only grows) and returns [now] as the new total.
  String _emitSuffix(
    String before,
    String now,
    ReplyEvent Function(String) make,
  ) {
    if (now.startsWith(before) && now.length > before.length) {
      _out.add(make(now.substring(before.length)));
    }
    return now;
  }

  void _agentEnd(Map<String, Object?> msg) {
    Map<String, Object?>? lastAssistant;
    final messages = msg['messages'];
    if (messages is List) {
      for (final raw in messages.reversed) {
        if (raw is Map && raw['role'] == 'assistant') {
          lastAssistant = raw.cast<String, Object?>();
          break;
        }
      }
    }
    if (lastAssistant == null) {
      _noAnswer();
      return;
    }
    switch (lastAssistant['stopReason']) {
      case 'error':
        final text = lastAssistant['errorMessage'];
        _fail(
          EngineFailure(
            text is String && text.isNotEmpty
                ? (text.contains('exceeds the available context size') ? contextTooSmallText : text)
                : 'The engine could not answer.',
            log: _client._logTail(),
          ),
        );
      case 'aborted':
        // (The harness names a reply cut by the engine's end with this text.)
        if (lastAssistant['errorMessage'] == 'The engine stopped.') return _fail(const EngineGone());
        // Stopped on purpose (see abort): the stream simply ends, with no done (as a cancelled direct reply).
        _close();
      case 'stop' || 'length':
        if (_average != null) _out.add(ReplySpeed(average: _average));
        _out.add(
          ReplyDone(
            _finalTimings.isNotEmpty ? _finalTimings : _timings,
            wordMillis: List.of(_wordMillis),
            finishReason: lastAssistant['stopReason'] as String,
          ),
        );
        _close();
      default:
        // Tool turns and the like do not end the app's reply here (no tools in a chat).
        _close();
    }
  }

  String _errorTextOf(Map<String, Object?> msg) {
    final error = msg['error'] ?? msg['message'];
    if (error is String && error.isNotEmpty) return error;
    if (error is Map && error['message'] is String) {
      return error['message'] as String;
    }
    return 'The harness reported an error.';
  }

  /// The timings of the reply so far: [raw] with its summed counters (see [_summed]) over all engine requests
  /// of the reply. A counter that drops below its last value means a new request started.
  Map<String, Object?> _totalsOf(Map<String, Object?> raw) {
    final restarted = _summed.any(
      (key) => raw[key] is num && (_lastRaw[key] ?? double.negativeInfinity) > (raw[key] as num),
    );
    final totals = Map<String, Object?>.of(raw);
    for (final key in _summed) {
      final last = _lastRaw[key];
      if (restarted && last != null) {
        _requestBase[key] = (_requestBase[key] ?? 0) + last;
        _lastRaw.remove(key);
      }
      final value = raw[key];
      final base = _requestBase[key];
      if (value is num) {
        _lastRaw[key] = value;
        totals[key] = (base ?? 0) + value;
      } else if (base != null) {
        totals[key] = base;
      }
    }
    // The engine's per-second figures are per request: recompute them from the totals.
    for (final (rate, count, millis) in [
      ('predicted_per_second', 'predicted_n', 'predicted_ms'),
      ('prompt_per_second', 'prompt_n', 'prompt_ms'),
    ]) {
      final n = totals[count];
      final ms = totals[millis];
      if (n is num && ms is num && ms > 0) {
        totals[rate] = n * 1000 / ms;
      } else {
        totals.remove(rate);
      }
    }
    return totals;
  }

  /// The timings derivation of the direct engine stream: tokens written, the average speed, and each word's
  /// share of the time since the one before (a chunk bringing several words shares its time evenly).
  /// Returns the reply's timings so far (see [_totalsOf]).
  Map<String, Object?> _readTimings(Map<String, Object?> raw) {
    final timings = _totalsOf(raw);
    _timings = timings;
    if (timings['predicted_n'] case final int written) {
      _written = written;
      if (timings['predicted_ms'] case final num millis
          when written > _lastWords) {
        final each = (millis - _lastMillis) / (written - _lastWords);
        for (var i = _lastWords; i < written; i++) {
          _wordMillis.add(each < 0 ? 0 : each);
        }
        _lastWords = written;
        _lastMillis = millis.toDouble();
      }
    }
    if (timings['predicted_per_second'] case final num speed
        when speed.isFinite && speed > 0) {
      _average = speed.toDouble();
    }
    return timings;
  }
}
