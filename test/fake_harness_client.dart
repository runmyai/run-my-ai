// A fake HarnessChatClient for tests that drive the chats state: the turn streams are controllers the test
// feeds (like the old fake backends' reply controllers), and every command is recorded.
import 'dart:async';

import 'package:runmyai/backend/backend.dart';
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

  /// What each turn was asked: prompt texts, and the entry ids of regenerate/retry turns.
  final asked = <String>[];
  final promptTexts = <String>[];
  final contents = <List<HarnessPromptPart>?>[];
  final atEntryIds = <String?>[];
  final regenEntryIds = <String>[];
  final retryEntryIds = <String>[];

  /// The open turn streams, in order (the last is being written).
  final replies = <StreamController<ReplyEvent>>[];

  /// Every command name, in order.
  final commands = <String>[];
  final openedPaths = <String>[];
  final openedCwds = <String?>[];
  final newSessionPaths = <String>[];
  final newSessionCwds = <String?>[];
  final metas = <Map<String, Object?>>[];
  final registeredBranches =
      <({String entryId, String conversationId, String? forkedFrom})>[];
  final selectedVersions = <String>[];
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
  final undoFiles = <({String at, int step, String path})>[];
  final restores = <({String at, String phase})>[];
  final snapshotChangeCalls = <({String at, int? step})>[];
  final filesChangedCalls = <String>[];
  final deletedChatFiles = <String>[];
  bool filesChangedResult = false;
  bool restoreFails = false;
  List<({String path, String kind, String? diff})> snapshotChangesResult = const [];

  /// Steering/follow-up texts in the order they were sent.
  final steers = <String>[];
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
    String? atEntryId,
  }) {
    onPrompt?.call(message);
    promptTexts.add(message);
    contents.add(content);
    atEntryIds.add(atEntryId);
    entryCount += 2;
    return _turn(message);
  }

  @override
  Stream<ReplyEvent> regenerate(String entryId) {
    regenEntryIds.add(entryId);
    entryCount += 1;
    return _turn(entryId);
  }

  @override
  Stream<ReplyEvent> retry(String entryId) {
    retryEntryIds.add(entryId);
    entryCount += 1;
    return _turn(entryId);
  }

  /// The session id the fake last opened (the real client's is private state).
  String? _fakeSessionId;

  @override
  String? get sessionId => _fakeSessionId;

  /// Every set_safety snapshot pushed, in order.
  final safetyCalls = <Map<String, Object?>>[];

  /// The pending cards the next setSafety answers with (tests set these).
  List<Map<String, Object?>> nextSafetyPending = const [];

  /// The permission answers given, in order.
  final permissionResponses = <({String id, String decision})>[];

  @override
  Future<List<Map<String, Object?>>> setSafety({
    String? sessionId,
    required String mode,
    required List<String> switches,
    required bool offline,
    required List<Map<String, Object?>> alwaysAllow,
    Map<String, Object?> extra = const {},
  }) async {
    commands.add('set_safety');
    safetyCalls.add({
      'sessionId': sessionId,
      'mode': mode,
      'switches': switches,
      'offline': offline,
      'alwaysAllow': alwaysAllow,
      ...extra,
    });
    return nextSafetyPending;
  }

  @override
  void respondPermission(String id, String decision) {
    permissionResponses.add((id: id, decision: decision));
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
  Future<HarnessChatMeta> setChatMeta(Map<String, Object?> patch) async {
    commands.add('set_chat_meta');
    metas.add(patch);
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
  Future<void> registerBranch(
    String entryId,
    String conversationId, {
    String? forkedFrom,
  }) async {
    commands.add('register_branch');
    registeredBranches.add((
      entryId: entryId,
      conversationId: conversationId,
      forkedFrom: forkedFrom,
    ));
  }

  @override
  Future<({String? leafId, List<String> pathEntryIds})> selectVersion(
    String entryId,
  ) async {
    commands.add('select_version');
    selectedVersions.add(entryId);
    return (leafId: entryId, pathEntryIds: [entryId]);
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
  }) async {
    commands.add('set_engine');
    setEngineCalls.add((
      baseUrl: baseUrl,
      conversationId: conversationId,
      thinking: thinking,
      effort: effort,
      maxOutputTokens: maxOutputTokens,
      vision: vision,
      extractText: extractText,
    ));
    return (conversationId: conversationId, models: const ['standin-model'], undoAvailable: undoAvailableResult);
  }

  @override
  Future<List<({String path, String kind, String? diff})>> snapshotChanges(String at, {int? step}) async {
    snapshotChangeCalls.add((at: at, step: step));
    return snapshotChangesResult;
  }

  @override
  Future<void> undoFile({required String at, required int step, required String path}) async {
    undoFiles.add((at: at, step: step, path: path));
  }

  @override
  Future<void> restoreTo({required String at, required String phase}) async {
    restores.add((at: at, phase: phase));
    if (restoreFails) throw HarnessCommandException('A reply is in progress');
  }

  @override
  Future<bool> filesChangedSince(String at) async {
    filesChangedCalls.add(at);
    return filesChangedResult;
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
  Future<String> steer(String message, {List<HarnessPromptPart>? content}) async {
    commands.add('steer');
    steers.add(message);
    return 'queued';
  }

  @override
  Future<String> followUp(String message, {List<HarnessPromptPart>? content}) async {
    commands.add('follow_up');
    followUps.add(message);
    return 'queued';
  }

  @override
  Future<({List<String> steering, List<String> followUp})> clearQueue() async {
    commands.add('clear_queue');
    return (steering: clearSteering, followUp: clearFollowUp);
  }

  @override
  Future<List<({String id, String type, String? role})>> getEntries() async {
    commands.add('get_entries');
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
