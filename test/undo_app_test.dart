// Undo preferences, going back with files (the dialog seam),
// flips restoring files, and chat deletion removing undo stores.
// Run: flutter test test/undo_app_test.dart
import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart' hide EnginePhase;
import 'package:runmyai/backend/backend.dart';
import 'package:runmyai/data/chat_store.dart';
import 'package:runmyai/data/models.dart';
import 'package:runmyai/data/quote_row.dart';
import 'package:runmyai/data/storage.dart';
import 'package:runmyai/state/benchmark.dart';
import 'package:runmyai/state/chats.dart';
import 'package:runmyai/state/library.dart';
import 'package:runmyai/ui/pages/chat_page.dart' show putFilesBackFailedText;
import 'package:runmyai/state/providers.dart';
import 'package:runmyai/system/watch.dart';

import 'fake_harness_client.dart';
import 'system_paths.dart';

class _Backend implements Backend, EngineControl {

  @override
  Stream<ReplyEvent> reply({
    required String chatId,
    required ModelFile model,
    required List<ChatMessage> messages,
    required EngineRun run,
    bool thinking = false,
    String? effort,
    int? maxTokens,
  }) =>
      throw StateError('the direct engine reply path must not be used');

  @override
  Future<void> eraseChatState(String chatId) async {}
  @override
  Future<void> setPinnedChats(List<String> chatIds) async {}
  @override
  Future<String?> reportedVersion() async => null;
  @override
  Future<void> startEngine(ModelFile file, EngineRun run, {bool restart = false}) async {}
  @override
  Future<void> stopEngine() async {}
  @override
  Watchable<EngineState> get engineState => Watch(const EngineState(EnginePhase.ready));
  @override
  List<String> get logLines => const [];
  @override
  Changes get logChanged => Signal();
  @override
  Map<int, String> autoCommands(ModelFile file) => const {defaultContextLength: '-c $defaultContextLength'};
  @override
  int maxContext(ModelFile file) => defaultContextLength;
  @override
  Future<List<CatalogModel>> loadCatalog() async => const [];
  @override
  Stream<double> download(ModelFile file) => const Stream.empty();
  @override
  Future<void> deleteDownload(ModelFile file) async {}
}

class _Benchmark extends BenchmarkNotifier {
  @override
  BenchmarkState build() => const BenchmarkState();
}

void main() {
  const file = ModelFile(id: 'm/f', quantization: 'q', sizeBytes: 1);
  const model = CatalogModel(
    id: 'm',
    name: 'M',
    lab: 'L',
    madeBy: '',
    country: '',
    released: '',
    type: '',
    input: '',
    output: '',
    maxContext: '',
    parameters: '1B',
    activeParameters: '1B',
    files: [file],
  );
  late Directory dir;
  late ChatStore store;
  late FakeHarnessClient client;
  late ProviderContainer container;

  Future<void> settle([int ms = 25]) => Future<void>.delayed(Duration(milliseconds: ms));
  ChatsNotifier chats() => container.read(chatsProvider.notifier);
  ChatsState state() => container.read(chatsProvider);

  Future<void> finish([String text = 'reply']) async {
    await settle();
    final reply = client.replies.last;
    reply.add(ReplyText(text));
    await reply.close();
    await settle();
  }

  Future<void> exchange(String text, String answer) async {
    chats().send(text, file);
    await finish(answer);
  }

  Future<String> threeExchanges() async {
    await exchange('one', 'A1');
    await exchange('two', 'A2');
    await exchange('three', 'A3');
    return state().openId!;
  }

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('runmyai-undo-app-');
    store = await ChatStore.open(dir);
    client = FakeHarnessClient();
    container = ProviderContainer(
      overrides: [
        storageProvider.overrideWithValue(Storage(dir)),
        chatStoreProvider.overrideWithValue(store),
        backendProvider.overrideWithValue(_Backend()),
        harnessChatClientProvider.overrideWithValue(client),
        foldersProvider.overrideWith(() => FakeFolders(dir.path)),
        pickedModelProvider.overrideWithValue((model: model, file: file)),
        benchmarkProvider.overrideWith(_Benchmark.new),
      ],
    );
    await settle();
  });

  tearDown(() async {
    container.dispose();
    await store.close();
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });

  test('the put-files-back refusal line is the wording file\'s', () {
    expect(
      putFilesBackFailedText,
      "Couldn't put the files back, so nothing was rewound. Try again, or keep the files as they are.",
    );
  });

  test('deleting a chat removes its undo repo and backups, another chat untouched', () async {
    final id = await threeExchanges();
    final undoDir = Directory('${dir.path}/undo/$id/f-x')..createSync(recursive: true);
    File('${undoDir.path}/objects').writeAsStringSync('x');
    final backups = Directory('${dir.path}/chats/Chat/$id/backups')..createSync(recursive: true);
    File('${backups.path}/bk').writeAsStringSync('y');
    final otherUndo = Directory('${dir.path}/undo/other/f-x')..createSync(recursive: true);
    File('${otherUndo.path}/objects').writeAsStringSync('z');
    final otherBackups = Directory('${dir.path}/chats/Chat/other/backups')..createSync(recursive: true);
    File('${otherBackups.path}/bk').writeAsStringSync('w');

    chats().delete(id);
    final deadline = DateTime.now().add(const Duration(seconds: 10));
    while (client.deletedChatFiles.isEmpty) {
      if (DateTime.now().isAfter(deadline)) fail('delete_chat_files was not called');
      await settle(20);
    }
    await settle(100);
    expect(client.deletedChatFiles, [id]);
    expect(Directory('${dir.path}/undo/$id').existsSync(), isFalse);
    expect(backups.existsSync(), isFalse);
    expect(Directory('${dir.path}/undo/other').existsSync(), isTrue);
    expect(otherBackups.existsSync(), isTrue);
  });

  test('deleting a chat whose reply is written: the harness leaves it, then stops its tasks, then the rest goes', () async {
    await exchange('one', 'A1');
    final id = state().openId!;
    chats().send('two', file);
    await settle();
    // What a task still running wrote after the chat's files went.
    final late = Directory('${dir.path}/chats/Chat/$id/files')..createSync(recursive: true);
    client.commands.clear();
    chats().delete(id);
    chats().send('next chat', file);
    await settle(200);
    expect(client.deletedChatFiles, [id]);
    expect(late.parent.existsSync(), isFalse);
    expect(client.newSessionPaths.last, contains(state().openId!), reason: 'the next chat stays the open one');
    expect(client.commands.lastWhere((c) => c == 'new_session' || c == 'open_session'), 'new_session');
    expect(state().openId, isNot(id));
    await finish();
  });

  test("a deleted chat's files are kept: moved first, then the chat goes with the rest of its folder", () async {
    final id = await threeExchanges();
    final folder = Directory('${dir.path}/chats/Chat/$id');
    File('${folder.path}/files/web/a.txt')
      ..createSync(recursive: true)
      ..writeAsStringSync('a');
    final title = state().byId(id)!.title;
    client.commands.clear();
    expect(await chats().keepFilesOf(id), isNull);
    expect(client.commands, contains('stop_all_jobs'), reason: 'a task may still write there');
    expect(state().byId(id), isNotNull);
    chats().delete(id);
    await settle(200);
    expect(folder.existsSync(), isFalse);
    expect(File('${dir.path}/chats/Kept files/$title/web/a.txt').readAsStringSync(), 'a');
  });

  test("a chat's files that can't be moved stay, and so does the chat", () async {
    final id = await threeExchanges();
    final file = File('${dir.path}/chats/Chat/$id/files/a.txt')
      ..createSync(recursive: true)
      ..writeAsStringSync('a');
    // (A file where the kept files' folder would go.)
    File('${dir.path}/chats/Kept files').createSync();
    final problem = await chats().keepFilesOf(id);
    expect(problem?.open, isNull);
    expect(problem?.reason, isNotEmpty);
    expect(file.existsSync(), isTrue);
    // Deleted all the same: the files are never deleted with it.
    chats().delete(id);
    await settle(200);
    expect(file.existsSync(), isTrue);
  });

  test('the direct undo-store delete helper removes repos and backups', () async {
    final undoDir = Directory('${dir.path}/undo/chat-x/f-x')..createSync(recursive: true);
    File('${undoDir.path}/objects').writeAsStringSync('x');
    final backups = Directory('${dir.path}/chats/Code/chat-x/backups')..createSync(recursive: true);
    File('${backups.path}/bk').writeAsStringSync('y');
    await deleteChatUndoFiles(mainFolder: dir.path, chatsFolder: '${dir.path}/chats', chatId: 'chat-x');
    expect(Directory('${dir.path}/undo/chat-x').existsSync(), isFalse);
    expect(backups.existsSync(), isFalse);
  });

  test('a step\'s changes fetch resolves the turn\'s user entry and the tool call id', () async {
    final id = await threeExchanges();
    client.snapshotChangesResult = [(path: '/proj/a.txt', kind: 'modified', diff: '@@ -1 +1 @@\n-a\n+b')];
    final got = await chats().stepChanges(id, 2, 'call_1');
    expect(client.snapshotChangeCalls, [(at: 'e2', step: null, toolCallId: 'call_1')]);
    expect(got, [(path: '/proj/a.txt', kind: 'modified', diff: '@@ -1 +1 @@\n-a\n+b')]);
  });

  test('undoing a step file resolves a relative path against the chat folder', () async {
    final id = await threeExchanges();
    final ok = await chats().undoStepFile(id, 2, 'call_1', 'notes/a.txt');
    expect(ok, isTrue);
    expect(client.undoFiles.length, 1);
    expect(client.undoFiles.single.at, 'e2');
    expect(client.undoFiles.single.step, isNull);
    expect(client.undoFiles.single.toolCallId, 'call_1');
    expect(
      client.undoFiles.single.path,
      samePath('${dir.path}/chats/Chat/$id/files/notes/a.txt'),
    );
  });

  test('reopening a chat through the index carries its step blocks, ! runs and notes from the file', () async {
    final id = await threeExchanges();
    // The harness session file for this chat, as the harness itself would have written it:
    // one tool turn, one ! run, one damaged-message note.
    final file = File('${dir.path}/chats/Chat/$id/chat.jsonl');
    String entry(String id, String parent, String ts, String message) =>
        '{"type":"message","id":"$id","parentId":"$parent","timestamp":"$ts","message":$message}';
    file.writeAsStringSync(
      [
        '{"type":"session","version":3,"id":"$id","timestamp":"2026-01-01T10:00:00.000Z","cwd":"/x"}',
        '{"type":"custom","id":"s1","parentId":null,"timestamp":"2026-01-01T10:00:01.000Z","customType":"runmyai-chat","data":{"kind":"chat"}}',
        entry('u1', 's1', '2026-01-01T10:00:02.000Z', '{"role":"user","content":"question","timestamp":1767266402000}'),
        entry(
          'a1',
          'u1',
          '2026-01-01T10:00:03.000Z',
          '{"role":"assistant","content":[{"type":"toolCall","id":"c1","name":"read","arguments":{"path":"notes.txt"}}],'
              '"api":"openai-completions","provider":"tokenwing","model":"m","stopReason":"toolUse","timestamp":1767266403000}',
        ),
        entry(
          'r1',
          'a1',
          '2026-01-01T10:00:04.000Z',
          '{"role":"toolResult","toolCallId":"c1","toolName":"read","content":[{"type":"text","text":"file body"}],"isError":false,"timestamp":1767266404000}',
        ),
        entry(
          'a2',
          'r1',
          '2026-01-01T10:00:05.000Z',
          '{"role":"assistant","content":[{"type":"text","text":"done"}],"api":"openai-completions","provider":"tokenwing","model":"m","stopReason":"stop","timestamp":1767266405000}',
        ),
        entry(
          'b1',
          'a2',
          '2026-01-01T10:00:06.000Z',
          '{"role":"bashExecution","command":"echo hi","output":"hi\\n","exitCode":0,"timestamp":1767266406000}',
        ),
        '{"type":"custom_message","id":"n1","parentId":"b1","timestamp":"2026-01-01T10:00:07.000Z","customType":"runmyai-damaged","content":"A message was damaged and skipped."}',
      ].join('\n'),
    );

    chats().newChat();
    await chats().open(id);
    await settle(80);
    final reopened = state().open!;
    expect(reopened.bashRuns.map((r) => r.command), ['echo hi']);
    expect(reopened.turnSteps[2]?.map((s) => s.name), ['read']);
    expect(reopened.notes.map((n) => n.text), ['A message was damaged and skipped.']);
    expect(reopened.messages, isNotEmpty, reason: 'messages still come from the index');
  });

  test('opening a big chat then switching away never publishes the big chat under the new id', () async {
    final idA = await threeExchanges();
    chats().newChat();
    await exchange('in b', 'B1');
    final idB = state().openId!;
    // Chat A's file, large enough that its extras parse outlasts chat B's whole open:
    // 30k shallow entries (all parented to the header custom entry).
    final buf = StringBuffer()
      ..writeln('{"type":"session","version":3,"id":"$idA","timestamp":"2026-01-01T10:00:00.000Z","cwd":"/x"}')
      ..writeln(
        '{"type":"custom","id":"s1","parentId":null,"timestamp":"2026-01-01T10:00:01.000Z","customType":"runmyai-chat","data":{"kind":"chat"}}',
      );
    for (var i = 0; i < 30000; i++) {
      buf.writeln(
        '{"type":"message","id":"m$i","parentId":"s1","timestamp":"2026-01-01T10:00:02.000Z","message":{"role":"user","content":"x","timestamp":1}}',
      );
    }
    File('${dir.path}/chats/Chat/$idA/chat.jsonl').writeAsStringSync(buf.toString());

    final openingA = chats().open(idA);
    // Let A pass its post-path guard and get into the long extras parse, then switch away:
    // the publish after that parse is the race window.
    await Future<void>.delayed(const Duration(milliseconds: 80));
    await chats().open(idB);
    await openingA;
    await settle(80);
    expect(state().openId, idB);
    expect(state().open!.id, idB, reason: 'A\'s late parse must not publish over B');
  });

  test('spilled output reads are capped: head and tail around a visible cut', () async {
    await threeExchanges();
    final f = File('${Directory.systemTemp.path}/pi-bash-0123456789abcdef.log')
      ..writeAsStringSync('HEAD${'x' * spilledOutputCapBytes}TAIL');
    addTearDown(() => f.deleteSync());
    final text = await chats().readSpilledOutput(f.path);
    expect(text, startsWith('HEAD'));
    expect(text, contains('\n$spilledOmittedMarker\n'), reason: 'the cut is marked, not silent');
    expect(text, endsWith('TAIL'));
    expect(text!.length, lessThanOrEqualTo(spilledOutputCapBytes + spilledOmittedMarker.length + 2));
    expect(await chats().readSpilledOutput('${Directory.systemTemp.path}/pi-bash-missing00.log'), isNull);
  });

  test('spilled output reads are contained to the temp spill dir', () async {
    await threeExchanges();
    final outside = File('${dir.path}/outside.txt')..writeAsStringSync('secret');
    expect(await chats().readSpilledOutput(outside.path), isNull, reason: 'not a spill location');
    final link = Link('${Directory.systemTemp.path}/pi-bash-fedcba9876543210.log');
    link.createSync(outside.path);
    addTearDown(() => link.deleteSync());
    expect(await chats().readSpilledOutput(link.path), isNull, reason: 'a symlink escaping containment');
    if (Platform.isLinux || Platform.isMacOS) {
      final fifo = File('${Directory.systemTemp.path}/pi-bash-aaaaaaaabbbbbbbb.log');
      await Process.run('mkfifo', [fifo.path]);
      addTearDown(() => fifo.deleteSync());
      expect(
        await chats().readSpilledOutput(fifo.path).timeout(const Duration(seconds: 5)),
        isNull,
        reason: 'a FIFO is not a regular file and must never block the read',
      );
    }
  });

  test('rows go to the model as labelled blocks before the user words, one each', () async {
    await threeExchanges();
    final sent = await chats().send('what about this?', file, rows: const [
      QuoteRow(quote: 'quoted line\nsecond line', source: 'from your earlier reply', comment: 'is this right?'),
      QuoteRow(quote: 'another', source: 'from your reply to "make a file"'),
    ]);
    expect(sent, isTrue);
    await settle(80);
    expect(
      client.promptTexts.last,
      'Quoted passage, from your earlier reply:\n> quoted line\n> second line\nMy comment: is this right?\n\n'
      'Quoted passage, from your reply to "make a file":\n> another\n\n'
      'what about this?',
    );
    await finish('quoted reply');
  });

  test('a rows-only send goes through, rows without a comment too', () async {
    await threeExchanges();
    final sent = await chats().send('', file, rows: const [QuoteRow(quote: 'lonely quote', source: 'from your earlier reply')]);
    expect(sent, isTrue);
    await settle(80);
    expect(client.promptTexts.last, 'Quoted passage, from your earlier reply:\n> lonely quote');
    await finish('quote reply');
  });

  test('going back binds the chat before asking whether files changed', () async {
    await threeExchanges();
    final idA = state().openId!;
    chats().newChat();
    await exchange('in b', 'B1');
    expect(state().openId, isNot(idA));
    client.commands.clear();
    client.filesChangedResult = true;

    expect(await chats().filesChangedSinceNode(idA, 2), isTrue);
    expect(client.commands, contains(anyOf('new_session', 'open_session')));
    expect(client.filesChangedCalls, ['e2']);
  });

}
