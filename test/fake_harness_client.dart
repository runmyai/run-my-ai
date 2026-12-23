// A fake HarnessChatClient for tests that drive the chats state: the turn streams are controllers the test
// feeds (like the old fake backends' reply controllers), and every command is recorded.
import 'dart:async';

import 'package:runmyai/backend/backend.dart';
import 'package:runmyai/data/attachments.dart';
import 'package:runmyai/data/models.dart';
import 'package:runmyai/harness/harness_chat_client.dart';
import 'package:runmyai/harness/harness_process.dart';
import 'package:runmyai/state/providers.dart';
import 'package:runmyai/system/folders.dart';

/// The app's folders inside a test's temp data folder.
class FakeFolders extends FoldersNotifier {
  FakeFolders(this.root);

  final String root;

  @override
  FolderSet build() => FolderSet(
    main: root,
    models: '$root/models',
    chats: '$root/chats',
    cache: '$root/cache',
  );
}

class FakeHarnessClient extends HarnessChatClient {
  FakeHarnessClient() : super(_makeManager());

  static HarnessManager _makeManager() => HarnessManager(
    bundleCli: 'unused-cli.js',
    nodePath: 'node',
    agentDir: '/nonexistent-agent',
    homeDir: '/nonexistent-home',
  );

  /// What each turn was asked: prompt texts, and the entry ids of retry turns.
  final asked = <String>[];
  final promptTexts = <String>[];
  final contents = <List<HarnessPromptPart>?>[];
  final retryEntryIds = <String>[];

  /// The entry ids rewound to before, in order.
  final rewinds = <String>[];

  /// Those of [rewinds] that told of files the user kept.
  final keptFiles = <String>[];

  /// The open turn streams, in order (the last is being written).
  final replies = <StreamController<ReplyEvent>>[];

  /// Every command name, in order.
  final commands = <String>[];
  final openedPaths = <String>[];
  final openedCwds = <String?>[];
  final newSessionPaths = <String>[];
  final newSessionCwds = <String?>[];
  final metas = <Map<String, Object?>>[];
  final otherMetas = <({String sessionPath, String chatId})?>[];
  /// The model ids passed to setModel, in order.
  final selectedModels = <String>[];

  final setEngineCalls =
      <
        ({
          String baseUrl,
          String conversationId,
          bool? thinking,
          String? effort,
          int? maxOutputTokens,
          bool? vision,
          bool? extractText,
          String? modelName,
          Map<String, num>? sampling,
        })
      >[];

  /// The folder-moved paths appended for the next call, in order.
  final folderMovedPaths = <String>[];

  /// The `!` commands handed to bash, in order, and how often bash was aborted.
  final bashCommands = <String>[];
  var bashAborts = 0;

  /// While set, `bash` waits on it (a running command the test finishes or aborts).
  Completer<BashResult>? bashGate;

  /// The extract_text answers given, in order.
  final extractResponses = <({String id, String? text, String? error})>[];

  /// What `setEngine` answers for undo availability (git present in the harness).
  bool undoAvailableResult = true;

  /// The undo calls made, in order, and what `filesChangedSince` answers.
  final undoFiles = <({String at, int? step, String? toolCallId, String path})>[];
  final restores = <({String at, String phase})>[];
  final snapshotChangeCalls = <({String at, int? step, String? toolCallId})>[];
  final filesChangedCalls = <String>[];
  final deletedChatFiles = <String>[];
  bool filesChangedResult = false;
  bool restoreFails = false;
  List<({String path, String kind, String? diff})> snapshotChangesResult = const [];

  /// Steering/follow-up texts in the order they were sent.
  final steers = <String>[];

  /// What each steer / followUp carried besides its text.
  final sentFiles = <({List<HarnessPromptPart>? content, List<ChatAttachment> attachments})>[];
  final followUps = <String>[];

  /// What clearQueue answers with (tests set these for the Stop requeue path).
  List<String> clearSteering = const [];
  List<String> clearFollowUp = const [];

  final _fakeEvents = StreamController<Map<String, Object?>>.broadcast();

  @override
  Stream<Map<String, Object?>> get events => _fakeEvents.stream;

  /// Feeds one harness event line to the client's event stream (queue_update,
  /// runmyai_stuck), as the real client would from a stdout line.
  void emitEvent(Map<String, Object?> event) => _fakeEvents.add(event);

  /// How many message entries the fake harness file holds (entry `e<i>` is message number i).
  var entryCount = 0;

  /// Turns finish by themselves with an "ok" (for tests that never drive a reply).
  bool autoComplete = false;

  /// While set, turns stream from this controller instead (for tests that hold a reply open by hand).
  StreamController<ReplyEvent>? Function()? heldOf;

  /// Called with each prompt text as it goes out (for tests recording call order across seams).
  void Function(String text)? onPrompt;

  Stream<ReplyEvent> _turn(String askedText) {
    asked.add(askedText);
    final held = heldOf?.call();
    if (held != null) {
      replies.add(held);
      return held.stream;
    }
    final reply = StreamController<ReplyEvent>();
    replies.add(reply);
    if (autoComplete) {
      scheduleMicrotask(() {
        reply.add(const ReplyText('ok'));
        unawaited(reply.close());
      });
    }
    return reply.stream;
  }

  @override
  Stream<ReplyEvent> sendPrompt({
    required String message,
    List<HarnessPromptPart>? content,
    List<ChatAttachment> attachments = const [],
  }) {
    if (_openingsOnly && heldOf == null) return Stream.value(const ReplyDone({}, finishReason: 'stop'));
    onPrompt?.call(message);
    promptTexts.add(message);
    contents.add(content);
    entryCount += 2;
    return _turn(message);
  }

  @override
  Stream<ReplyEvent> retry(String entryId) {
    retryEntryIds.add(entryId);
    entryCount += 1;
    return _turn(entryId);
  }

  /// How many Resume turns were started.
  var resumes = 0;

  @override
  Stream<ReplyEvent> resume() {
    resumes++;
    entryCount += 1;
    return _turn('resume');
  }

  /// Plain requests (the jobs state's): each (type, fields) in order. A type with an entry in [requestAnswers]
  /// is answered with that data; others go the real way (no harness here: they fail).
  final requests = <({String type, Map<String, Object?> fields})>[];
  final requestAnswers = <String, Map<String, Object?>>{};

  @override
  Future<Map<String, Object?>> request(String type, Map<String, Object?> fields) {
    requests.add((type: type, fields: fields));
    final answer = requestAnswers[type];
    if (answer != null) return Future.value({'type': 'response', 'command': type, 'success': true, 'data': answer});
    return super.request(type, fields);
  }

  /// The session id the fake last opened (the real client's is private state).
  String? _fakeSessionId;

  @override
  String? get sessionId => _fakeSessionId;

  /// Sets the current session id (tests that never open a session through the fake).
  set fakeSessionId(String? value) => _fakeSessionId = value;

  /// Every set_chat_settings push, in order.
  final settingsCalls = <Map<String, Object?>>[];

  /// What `getSessionStats` answers (tests set these).
  ({int? tokens, int contextWindow}) sessionStatsResult = (tokens: null, contextWindow: 0);

  /// What `contextUsage` answers (tests set these).
  ({int tokens, int contextWindow, bool exact, int instructions, int? earlier, int chat, int files}) contextUsageResult =
      (tokens: 0, contextWindow: 0, exact: false, instructions: 0, earlier: null, chat: 0, files: 0);

  /// How many times `compact` was called.
  int compactCalls = 0;

  /// When set, [compact] answers once this completes.
  Completer<void>? compactGate;

  @override
  Future<({int? tokens, int contextWindow})> getSessionStats() async => sessionStatsResult;

  @override
  Future<({int tokens, int contextWindow, bool exact, int instructions, int? earlier, int chat, int files})>
      contextUsage() async => contextUsageResult;

  /// What the last compact was told to report its reading to.
  void Function(ReplyProgress? progress)? onCompactRead;

  @override
  Future<void> compact({void Function(ReplyProgress? progress)? onRead}) async {
    compactCalls++;
    onCompactRead = onRead;
    await compactGate?.future;
  }

  @override
  Future<void> setChatSettings({
    String? sessionId,
    required int undoLimitBytes,
    required List<String> undoSkipPatterns,
    required List<String> skillsDisabled,
  }) async {
    commands.add('set_chat_settings');
    settingsCalls.add({
      'sessionId': sessionId,
      'undoLimitBytes': undoLimitBytes,
      'undoSkipPatterns': undoSkipPatterns,
      'skillsDisabled': skillsDisabled,
    });
  }

  /// The saved skill-key name lists pushed, in order.
  final skillKeyPushes = <List<String>>[];

  @override
  Future<void> setSkillKeys(List<String> keys) async {
    commands.add('set_skill_keys');
    skillKeyPushes.add([...keys]);
  }

  /// The password fills and cancels given, in order.
  final passwordInputs = <({String jobId, String value})>[];
  final passwordCancels = <String>[];

  /// The secret picks asked, the fill answers and the save answers given.
  final secretPicks = <Map<String, Object?>>[];
  final secretFillResponses = <({String id, String? value})>[];
  final secretSaveResponses = <({String id, bool saved, String? name})>[];

  @override
  Future<String> secretPick({
    required String jobId,
    required String promptTail,
    required String commandLabel,
    required List<({String id, String name, List<({String program, String target})> uses})> entries,
  }) async {
    commands.add('secret_pick');
    secretPicks.add({'jobId': jobId, 'promptTail': promptTail, 'commandLabel': commandLabel, 'entries': entries});
    return 'pick-fake';
  }

  @override
  void respondSecretFill(String id, String? value) {
    secretFillResponses.add((id: id, value: value));
  }

  @override
  void respondSecretSave(String id, {required bool saved, String? name}) {
    secretSaveResponses.add((id: id, saved: saved, name: name));
  }

  /// The saved name each fill carried (null: typed), in order with [passwordInputs].
  final passwordInputNames = <String?>[];

  @override
  Future<void> passwordInput(String jobId, String value, {String? savedName}) async {
    commands.add('password_input');
    passwordInputs.add((jobId: jobId, value: value));
    passwordInputNames.add(savedName);
  }

  @override
  Future<void> passwordCancel(String jobId) async {
    commands.add('password_cancel');
    passwordCancels.add(jobId);
  }

  /// Every getSkills read, in order.
  final skillsCalls = <({String? folder, bool includeDisabled})>[];

  /// The catalog getSkills answers with, by folder (null: ours only).
  List<SkillCommand> Function({String? folder, bool includeDisabled})? skillsFixture;

  /// The raw commands getCommands answers with (the `/` list's read).
  List<Map<String, Object?>> Function({String? folder, bool includeDisabled})? commandsFixture;

  @override
  Future<List<Map<String, Object?>>> getCommands({String? folder, bool includeDisabled = false}) async {
    skillsCalls.add((folder: folder, includeDisabled: includeDisabled));
    if (commandsFixture != null) return commandsFixture!.call(folder: folder, includeDisabled: includeDisabled);
    return [
      for (final s in skillsFixture?.call(folder: folder, includeDisabled: includeDisabled) ?? const <SkillCommand>[])
        {
          'name': 'skill:${s.name}',
          'description': s.description,
          'source': 'skill',
          'sourceInfo': {'source': 'local', 'path': s.skillPath},
          'skillSource': s.sourceLabel,
          'skillPath': s.skillPath,
          if (s.shadowed) 'shadowed': true,
          if (s.savedPrompt) 'savedPrompt': true,
          if (s.disableModelInvocation) 'disableModelInvocation': true,
          if (s.argumentHint.isNotEmpty) 'argumentHint': s.argumentHint,
          'skillNeeds': {
            'programs': s.needsPrograms,
            'python': [for (final n in s.needsPython) {'module': n.module, 'package': n.package}],
            'node': [for (final n in s.needsNode) {'name': n.name, 'package': n.package}],
            'keys': s.needsKeys,
            'references': s.needsReferencedSkills,
            'files': [for (final f in s.needsFiles) {'from': f.from, 'path': f.path}],
            'programLines': [for (final l in s.needsProgramLines) {'program': l.program, 'line': l.line}],
          },
          'needsMissing': {
            'programs': s.needsMissingPrograms,
            'python': [for (final n in s.needsMissingPython) {'module': n.module, 'package': n.package}],
            'node': [for (final n in s.needsMissingNode) {'name': n.name, 'package': n.package}],
            'keys': s.needsMissingKeys,
            'references': s.needsMissingReferencedSkills,
            'files': [for (final f in s.needsMissingFiles) {'from': f.from, 'path': f.path}],
          },
        },
    ];
  }

  @override
  Future<List<SkillCommand>> getSkills({String? folder, bool includeDisabled = false}) async {
    skillsCalls.add((folder: folder, includeDisabled: includeDisabled));
    return skillsFixture?.call(folder: folder, includeDisabled: includeDisabled) ?? const [];
  }

  @override
  Future<bool> newSession({
    String? id,
    String? cwd,
    String? sessionPath,
    String? pcId,
    String? parentSession,
  }) async {
    commands.add('new_session');
    if (sessionPath != null) newSessionPaths.add(sessionPath);
    newSessionCwds.add(cwd);
    _fakeSessionId = id;
    return false;
  }

  @override
  Future<
    ({
      bool cancelled,
      String sessionId,
      ({int droppedLines, bool synthesizedHeader})? repaired,
    })
  >
  openSession(String path, {String? cwd}) async {
    commands.add('open_session');
    openedPaths.add(path);
    openedCwds.add(cwd);
    _fakeSessionId = 'sess-fake';
    return (cancelled: false, sessionId: 'sess-fake', repaired: null);
  }

  @override
  Future<({String sessionId, bool isStreaming, String? sessionFile})>
  getState() async =>
      (sessionId: 'sess-fake', isStreaming: false, sessionFile: null);

  @override
  Future<HarnessChatMeta> setChatMeta(Map<String, Object?> patch, {({String sessionPath, String chatId})? otherChat}) async {
    commands.add('set_chat_meta');
    metas.add(patch);
    otherMetas.add(otherChat);
    return _meta(patch);
  }

  @override
  Future<HarnessChatMeta> getChatMeta() async => _meta(const {});

  @override
  Future<void> appendFolderMoved(String path) async {
    commands.add('folder_moved');
    folderMovedPaths.add(path);
  }

  @override
  Future<BashResult> bash(String command) async {
    commands.add('bash');
    bashCommands.add(command);
    final gate = bashGate;
    if (gate != null) return gate.future;
    return const BashResult(output: 'ran\n', exitCode: 0);
  }

  @override
  Future<void> abortBash() async {
    commands.add('abort_bash');
    bashAborts++;
    final gate = bashGate;
    if (gate != null && !gate.isCompleted) gate.complete(const BashResult(output: '', cancelled: true));
  }

  HarnessChatMeta _meta(Map<String, Object?> patch) => HarnessChatMeta(
    title: patch['title'] as String?,
    createdAt: DateTime.utc(2026),
    updatedAt: DateTime.utc(2026),
    kind: patch['kind'] == 'code'
        ? ChatKind.code
        : patch['kind'] == 'chat'
        ? ChatKind.chat
        : null,
    pin: (patch['pin'] as num?)?.toInt(),
    sort: (patch['sort'] as num?)?.toDouble(),
    modelFileId: patch['modelFileId'] as String?,
    contextLength: (patch['contextLength'] as num?)?.toInt(),
  );

  @override
  Future<void> rewind(String entryId, {bool filesKept = false}) async {
    commands.add('rewind');
    rewinds.add(entryId);
    if (filesKept) keptFiles.add(entryId);
  }

  @override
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
    commands.add('set_engine');
    if (openings != null) this.openings.add(openings);
    _openingsOnly = openings != null;
    setEngineCalls.add((
      baseUrl: baseUrl,
      conversationId: conversationId,
      thinking: thinking,
      effort: effort,
      maxOutputTokens: maxOutputTokens,
      vision: vision,
      extractText: extractText,
      modelName: modelName,
      sampling: sampling,
    ));
    return (conversationId: conversationId, models: const ['standin-model'], undoAvailable: undoAvailableResult);
  }

  @override
  Future<List<({String path, String kind, String? diff})>> snapshotChanges(String at, {int? step, String? toolCallId}) async {
    snapshotChangeCalls.add((at: at, step: step, toolCallId: toolCallId));
    return snapshotChangesResult;
  }

  @override
  Future<void> undoFile({required String at, int? step, String? toolCallId, required String path}) async {
    undoFiles.add((at: at, step: step, toolCallId: toolCallId, path: path));
  }

  @override
  Future<List<String>> restoreTo({required String at, required String phase}) async {
    restores.add((at: at, phase: phase));
    if (restoreFails) throw HarnessCommandException('A reply is in progress');
    return restoreLeft;
  }

  /// What the next put-back leaves in the folder.
  var restoreLeft = <String>[];

  @override
  Future<bool> filesChangedSince(String at) async {
    filesChangedCalls.add(at);
    return filesChangedResult;
  }

  @override
  Future<void> stopChatJobs(String chatId) async {
    commands.add('stop_all_jobs');
  }

  @override
  Future<void> deleteChatFiles(String chatId) async {
    deletedChatFiles.add(chatId);
  }

  @override
  void respondExtractText({required String id, String? text, String? error}) {
    extractResponses.add((id: id, text: text, error: error));
  }

  @override
  Future<void> setModel(String modelId) async {
    commands.add('set_model');
    selectedModels.add(modelId);
  }

  /// The queue modes passed to setSteeringMode / setFollowUpMode, in order.
  final steeringModes = <String>[];
  final followUpModes = <String>[];

  @override
  Future<void> setSteeringMode(String mode) async {
    commands.add('set_steering_mode');
    steeringModes.add(mode);
  }

  @override
  Future<void> setFollowUpMode(String mode) async {
    commands.add('set_follow_up_mode');
    followUpModes.add(mode);
  }

  @override
  Future<void> abort() async {
    commands.add('abort');
  }

  @override
  Future<String> steer(String message, {List<HarnessPromptPart>? content, List<ChatAttachment> attachments = const []}) async {
    sentFiles.add((content: content, attachments: attachments));
    commands.add('steer');
    steers.add(message);
    return 'queued';
  }

  @override
  Future<String> followUp(String message, {List<HarnessPromptPart>? content, List<ChatAttachment> attachments = const []}) async {
    sentFiles.add((content: content, attachments: attachments));
    commands.add('follow_up');
    followUps.add(message);
    if (queueUpdates) {
      // As Pi does: the queue_update with the new list goes out before the command's answer.
      emitEvent({'type': 'queue_update', 'steering': <String>[], 'followUp': [...followUps]});
      await Future<void>.delayed(Duration.zero);
    }
    return 'queued';
  }

  /// The thinking levels the openings of a new chat were asked for, per request.
  final openings = <List<({bool? on, String? effort})>>[];

  /// The next turn only saves openings (it ends by itself, unless [heldOf] holds it).
  var _openingsOnly = false;

  /// What takeBackFollowUp answers: false when the model already has the message.
  bool takesBack = true;

  @override
  Future<bool> takeBackFollowUp(String text) async {
    commands.add('take_back_follow_up');
    if (!takesBack) return false;
    followUps.remove(text);
    emitEvent({'type': 'queue_update', 'steering': <String>[], 'followUp': [...followUps]});
    return true;
  }

  /// When set, steer / followUp send Pi's queue_update before answering (the real order).
  bool queueUpdates = false;

  @override
  Future<({List<String> steering, List<String> followUp})> clearQueue() async {
    commands.add('clear_queue');
    return (steering: clearSteering, followUp: clearFollowUp);
  }

  /// The add_reply_records calls.
  final replyRecords = <({String entryId, Map<String, Object?>? stats, int? thinkingMillis, List<Map<String, Object?>>? rows})>[];

  @override
  Future<void> addReplyRecords({
    required String entryId,
    Map<String, Object?>? stats,
    int? thinkingMillis,
    List<Map<String, Object?>>? rows,
  }) async {
    commands.add('add_reply_records');
    replyRecords.add((entryId: entryId, stats: stats, thinkingMillis: thinkingMillis, rows: rows));
    if (rows != null) await onRows?.call(rows);
  }

  /// Called with the rows of an add_reply_records call (a test that writes the chat file itself, as the harness does).
  Future<void> Function(List<Map<String, Object?>> rows)? onRows;

  /// What userTexts answers: the words of each user entry by id (empty unless a test sets it).
  Map<String, List<String>> entryTexts = {};

  @override
  Future<Map<String, List<String>>> userTexts() async => entryTexts;

  /// Whether the fake harness counts as running (false: a send fails as with a harness that never started).
  var running = true;

  @override
  Future<bool> waitUntilRunning({Duration limit = const Duration(seconds: 60)}) async => running;

  /// When set, what get_entries answers (a test that writes the chat file itself, as the harness does).
  List<({String id, String type, String? role})>? entriesOverride;

  @override
  Future<List<({String id, String type, String? role})>> getEntries() async {
    commands.add('get_entries');
    if (entriesOverride case final entries?) return entries;
    return [
      for (var i = 0; i < entryCount; i++)
        (id: 'e$i', type: 'message', role: i.isEven ? 'user' : 'assistant'),
    ];
  }

  @override
  Future<void> dispose() async {
    await _fakeEvents.close();
    await super.dispose();
  }
}
