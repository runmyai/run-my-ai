import 'dart:async';
import 'dart:convert';

import '../backend/backend.dart';
import '../data/models.dart';
import '../engine/engine_process.dart';
import '../engine/live_speed.dart';
import 'harness_process.dart';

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
/// [regenerate], [retry]) maps the harness's events onto today's [ReplyEvent] surface, with the live-speed
/// and word-time derivation of the direct engine stream fed by the harness's per-chunk timings events.
class HarnessChatClient {
  HarnessChatClient(this._manager) {
    _sub = _manager.stdoutLines.listen(_onLine);
    _stateSub = _manager.states.listen((s) {
      if (s.phase == HarnessPhase.stopped || s.phase == HarnessPhase.error) {
        _failPending('The harness is not running.');
      }
    });
  }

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
    _turn?.onEvent(msg);
  }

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

  /// Pushes the safety snapshot for one session (the whole snapshot, every
  /// time) and answers with the session's still-waiting permission cards, so
  /// a card that waited through an app restart comes back on the rebind.
  Future<List<Map<String, Object?>>> setSafety({
    String? sessionId,
    required String mode,
    required List<String> switches,
    required bool offline,
    required List<Map<String, Object?>> alwaysAllow,
    Map<String, Object?> extra = const {},
  }) async {
    final data = _dataOf(
      await _command('set_safety', {
        'sessionId': ?sessionId,
        'mode': mode,
        'switches': switches,
        'offline': offline,
        'alwaysAllow': alwaysAllow,
        ...extra,
      }),
    );
    return [
      for (final e in data['pending'] as List? ?? const [])
        if (e is Map) e.cast<String, Object?>(),
    ];
  }

  /// Answers one permission card (the harness sends no reply for it).
  void respondPermission(String id, String decision) {
    if (_disposed || !_manager.running) return;
    _manager.send({'type': 'permission_response', 'id': id, 'decision': decision});
  }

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
  Future<HarnessChatMeta> setChatMeta(Map<String, Object?> patch) async {
    final data = _dataOf(await _command('set_chat_meta', {'patch': patch}));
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

  /// Records a branch's conversation id at its first message [entryId].
  Future<void> registerBranch(
    String entryId,
    String conversationId, {
    String? forkedFrom,
  }) => _command('register_branch', {
    'entryId': entryId,
    'conversationId': conversationId,
    'forkedFrom': ?forkedFrom,
  });

  /// Shows [entryId]'s version at its place; answers the new leaf and the shown path's entry ids.
  Future<({String? leafId, List<String> pathEntryIds})> selectVersion(
    String entryId,
  ) async {
    final data = _dataOf(
      await _command('select_version', {'entryId': entryId}),
    );
    return (
      leafId: data['leafId'] is String ? data['leafId'] as String : null,
      pathEntryIds: [
        for (final e in data['pathEntryIds'] as List? ?? const [])
          if (e is String) e,
      ],
    );
  }

  /// Binds the open session to the app's engine: where it answers, under which conversation id, thinking on or
  /// off (with its effort), the reply-length cap and whether it takes images. [undoAvailable] as the harness
  /// answers it: false when git is missing there, hiding every undo affordance here.
  Future<({String conversationId, List<String> models, bool undoAvailable})> setEngine({
    required String baseUrl,
    required String conversationId,
    bool? thinking,
    String? effort,
    int? maxOutputTokens,
    bool? vision,
    bool? extractText,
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
  /// (`added`, `modified` or `deleted`) and its text diff when it has one.
  Future<List<({String path, String kind, String? diff})>> snapshotChanges(String at, {int? step}) async {
    final data = _dataOf(await _command('snapshot_changes', {'at': at, 'step': ?step}));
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

  /// Puts one file back to how it was before step [step] of the turn at [at] (deleting it when the step
  /// created it). Throws [HarnessCommandException] when the harness refuses (a reply in progress, over the
  /// size limit, no snapshot).
  Future<void> undoFile({required String at, required int step, required String path}) async {
    _dataOf(await _command('undo_file', {'at': at, 'step': step, 'path': path}));
  }

  /// Puts the chat's files back to one point of the turn at [at]: `before-turn` (going back) or
  /// `after-turn` (a version flip). Throws [HarnessCommandException] when refused.
  Future<void> restoreTo({required String at, required String phase}) async {
    _dataOf(await _command('restore_to', {'at': at, 'phase': phase}));
  }

  /// Whether any snapshot or outside backup changed after the message at [at] (the going-back ask).
  Future<bool> filesChangedSince(String at) async {
    final data = _dataOf(await _command('files_changed_since', {'at': at}));
    return data['changed'] == true;
  }

  /// Deletes one (closed) chat's undo stores in the harness (its shadow repos and backups).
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

  /// Stops the reply in progress.
  Future<void> abort() => _command('abort', {});

  /// Queues [message] to be read mid-reply (Enter while it works); answers its disposition.
  Future<String> steer(String message, {List<HarnessPromptPart>? content}) async {
    final data = _dataOf(
      await _command('steer', {'message': message, if (content != null) 'content': [for (final p in content) p.toJson()]}),
    );
    return data['disposition'] is String ? data['disposition'] as String : 'queued';
  }

  /// Queues [message] to run after the reply in progress ends (Ctrl+Enter); answers its disposition.
  Future<String> followUp(String message, {List<HarnessPromptPart>? content}) async {
    final data = _dataOf(
      await _command('follow_up', {'message': message, if (content != null) 'content': [for (final p in content) p.toJson()]}),
    );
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

  /// Sends a message, as today's reply stream: its pieces (`content` parts verbatim when given, else the plain
  /// [message]), its thinking, prompt progress and speeds, ending with [ReplyDone] — or an [EngineFailure]
  /// stream error. [atEntryId] sends it as a new version under that user message's place (edit-and-resend).
  /// Cancelling the subscription stops the reply. One turn at a time.
  Stream<ReplyEvent> sendPrompt({
    required String message,
    List<HarnessPromptPart>? content,
    String? atEntryId,
  }) => _startTurn('prompt', {
    'message': message,
    if (content != null) 'content': [for (final p in content) p.toJson()],
    'atEntryId': ?atEntryId,
  });

  /// Writes the reply at [entryId] again, as a new version; the answer comes once the turn has started.
  Stream<ReplyEvent> regenerate(String entryId) =>
      _startTurn('regenerate', {'entryId': entryId});

  /// Re-asks after a failed reply at [entryId], in its conversation; answers once the turn has started.
  Stream<ReplyEvent> retry(String entryId) =>
      _startTurn('retry', {'entryId': entryId});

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

  // The breaks inside one run: the first user message is the prompt; a user message after it (steering
  // delivered / a follow-up) is buffered until the next assistant starts, then emitted with that start,
  // so a thinking-steer (no new assistant message) never breaks the bubble it continues.
  var _sawUserInRun = false;
  var _assistantStarts = 0;
  final _pendingUserTexts = <String>[];
  String? _lastAssistantStop;

  // The word-time derivation of the direct engine stream (ChatStreamReader), fed by the per-chunk timings.
  var _written = 0;
  var _lastWords = 0;
  var _lastMillis = 0.0;
  final _wordMillis = <double>[];
  var _timings = <String, Object?>{};
  var _finalTimings = <String, Object?>{};
  double? _average;

  Future<void> start() async {
    _ticks = Timer.periodic(LiveSpeed.every, (_) {
      final live = _speed.tick(_clock.elapsed);
      if (live != null && !_done) {
        _out.add(ReplySpeed(live: live, average: _average));
      }
    });
    try {
      await _client._command(_command, _fields);
    } catch (e) {
      _fail(
        EngineFailure(
          e is HarnessCommandException ? e.message : '$e',
          log: _client._logTail(),
        ),
      );
    }
  }

  void _cancelled() {
    if (_done) return;
    _finish();
    try {
      _client._command('abort', {}).ignore();
    } catch (_) {
      // (Not running any more: nothing to stop.)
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
        _sawUserInRun = false;
        _assistantStarts = 0;
        _pendingUserTexts.clear();
        _lastAssistantStop = null;
      case 'message_start':
        final m = msg['message'];
        if (m is Map && m['role'] == 'assistant') {
          _assistantStarts++;
          if (_assistantStarts > 1) {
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
          if (_sawUserInRun) {
            _pendingUserTexts.add(_messageText(m));
          } else {
            _sawUserInRun = true;
          }
        }
      case 'message_end':
        final m = msg['message'];
        if (m is Map && m['role'] == 'assistant') {
          _lastAssistantStop = m['stopReason'] is String ? m['stopReason'] as String : null;
        }
      case 'message_update':
        // Pi's RPC mode sends each piece as a delta in assistantMessageEvent (no message content on the line).
        final delta = msg['assistantMessageEvent'];
        if (delta is Map) {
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
      case 'engine_progress':
        if (!_forThisSession(msg)) return;
        _out.add(
          ReplyProgress(
            processed: (msg['processed'] as num?)?.toInt() ?? 0,
            total: (msg['total'] as num?)?.toInt() ?? 0,
            cached: (msg['cache'] as num?)?.toInt() ?? 0,
            millis: (msg['timeMs'] as num?)?.toInt() ?? 0,
          ),
        );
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
          _finalTimings = timings.cast<String, Object?>();
          _readTimings(_finalTimings);
          _speed.add(_clock.elapsed, _written);
        }
      case 'extension_error':
        _fail(EngineFailure(_errorTextOf(msg), log: _client._logTail()));
      case 'agent_end':
        // Not the end yet: Pi may retry a failed reply by itself (auto_retry_start ... another agent_end). The
        // run is over at agent_settled; its outcome is the last agent_end's.
        _lastAgentEnd = msg;
      case 'agent_settled':
        final end = _lastAgentEnd;
        if (end != null) _agentEnd(end);
    }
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
      _fail(
        EngineFailure(
          'The harness ended the reply without an answer.',
          log: _client._logTail(),
        ),
      );
      return;
    }
    switch (lastAssistant['stopReason']) {
      case 'error':
        final text = lastAssistant['errorMessage'];
        _fail(
          EngineFailure(
            text is String && text.isNotEmpty
                ? text
                : 'The engine could not answer.',
            log: _client._logTail(),
          ),
        );
      case 'aborted':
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

  /// The timings derivation of the direct engine stream: tokens written, the average speed, and each word's
  /// share of the time since the one before (a chunk bringing several words shares its time evenly).
  void _readTimings(Map<String, Object?> timings) {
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
  }
}
