// The app's harness client against the REAL harness bundle and a scripted engine (test/fixtures/fake_engine.py):
// the seam the hand-written fake harness cannot prove. Runs only when RUNMYAI_TEST_NODE and
// RUNMYAI_TEST_HARNESS_CLI are set (a built bundle's cli.js); skipped otherwise (CI builds no bundle).
import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:runmyai/backend/backend.dart';
import 'package:runmyai/data/attachments.dart';
import 'package:runmyai/data/chat_conversion.dart';
import 'package:runmyai/data/chat_file.dart';
import 'package:runmyai/data/models.dart';
import 'package:runmyai/engine/engine_process.dart';
import 'package:runmyai/harness/harness_chat_client.dart';
import 'package:runmyai/harness/harness_process.dart';

final _helperBin = File('${Directory.current.path}/native/term-helper/target/debug/term-helper');
final _node = Platform.environment['RUNMYAI_TEST_NODE'];
final _cli = Platform.environment['RUNMYAI_TEST_HARNESS_CLI'];
final _skip = _node == null || _cli == null ? 'set RUNMYAI_TEST_NODE and RUNMYAI_TEST_HARNESS_CLI' : null;

Future<({String text, String thinking, Object? error})> _drain(Stream<ReplyEvent> s) async {
  final text = StringBuffer();
  final thinking = StringBuffer();
  Object? error;
  try {
    await for (final e in s) {
      if (e is ReplyText) text.write(e.text);
      if (e is ReplyThinking) thinking.write(e.text);
    }
  } catch (e) {
    error = e;
  }
  return (text: text.toString(), thinking: thinking.toString(), error: error);
}

void main() {
  late Directory tmp;
  late Process engine;
  late int port;

  setUpAll(() async {
    if (_skip != null) return;
    tmp = await Directory.systemTemp.createTemp('runmyai-real-stack-');
    final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    port = probe.port;
    await probe.close();
    engine = await Process.start('python3', [File('test/fixtures/fake_engine.py').absolute.path, '$port'],
        workingDirectory: tmp.path);
    await Future<void>.delayed(const Duration(milliseconds: 600));
  });

  tearDownAll(() async {
    if (_skip != null) return;
    engine.kill();
    tmp.deleteSync(recursive: true);
  });

  Future<(HarnessManager, HarnessChatClient)> start() async {
    final manager = HarnessManager(
      bundleCli: _cli!,
      nodePath: _node!,
      agentDir: '${tmp.path}/agent',
      homeDir: '${tmp.path}/home',
    );
    await manager.start();
    addTearDown(() async {
      await manager.stop();
      await manager.dispose();
    });
    return (manager, HarnessChatClient(manager));
  }

  Future<void> bind(HarnessChatClient c, String conv) async {
    final bound = await c.setEngine(baseUrl: 'http://127.0.0.1:$port', conversationId: conv, thinking: true);
    await c.setModel(bound.models.first);
  }

  List<String> chatIds(List<({String id, String type, String? role})> entries) => [
    for (final e in entries)
      if (e.type == 'message' && (e.role == 'user' || e.role == 'assistant')) e.id,
  ];

  test('send, thinking, stop, rewind, retry, reopen - through the real harness', () async {
    final (_, c) = await start();
    final path = '${tmp.path}/chats/Chat/c1/chat.jsonl';
    Directory('${tmp.path}/chats/Chat/c1/files').createSync(recursive: true); // as the app does before new_session
    await c.newSession(id: 'c1', cwd: '${tmp.path}/chats/Chat/c1/files', sessionPath: path, pcId: 'pc');
    expect(c.sessionId, 'c1', reason: 'the client must track the session it just created (engine events carry it)');
    await bind(c, 'c1');

    // 1. A reply streams its thinking and its text.
    var r = await _drain(c.sendPrompt(message: 'hi', content: [const HarnessTextPart('hi')]));
    expect(r.error, isNull);
    expect(r.thinking, 'Let me think.');
    expect(r.text, 'Hello from the fake engine.');

    // 2. Stop mid-reply keeps what was written; the next reply works.
    final slow = c.sendPrompt(message: 'slow please', content: [const HarnessTextPart('slow please')]);
    final drained = _drain(slow);
    await Future<void>.delayed(const Duration(milliseconds: 1500));
    await c.abort();
    r = await drained;
    expect(r.text, isNotEmpty);
    r = await _drain(c.sendPrompt(message: 'again', content: [const HarnessTextPart('again')]));
    expect(r.text, 'Hello from the fake engine.');

    // 3. Rewind to before the first message, and start over.
    var ids = chatIds(await c.getEntries());
    await c.rewind(ids[0]);
    r = await _drain(c.sendPrompt(message: 'hi again', content: [const HarnessTextPart('hi again')]));
    expect(r.error, isNull);

    // 4. A failing reply, then retry.
    r = await _drain(c.sendPrompt(message: 'fail now', content: [const HarnessTextPart('fail now')]));
    expect(r.error, isNotNull);
    ids = chatIds(await c.getEntries());
    r = await _drain(c.retry(ids.last));
    expect(r.error, isNotNull, reason: 'the engine fails this text again');

    // 5. The chat file, read the way the app reads it: it starts with the message sent after the rewind.
    final file = ChatFile.parse(File(path).readAsStringSync());
    expect(file.path.messages.first.text, 'hi again');
    expect(file.path.messages.where((m) => m.text == 'again'), isEmpty, reason: 'rewound away');

    // 6. Reopen in a fresh harness: the same session, nothing dropped.
    ids = chatIds(await c.getEntries());
    final (_, c2) = await start();
    final opened = await c2.openSession(path);
    expect(opened.sessionId, 'c1');
    expect(c2.sessionId, 'c1');
    expect(chatIds(await c2.getEntries()), ids);
  }, skip: _skip, timeout: const Timeout(Duration(minutes: 3)));

  test('a request carries no reasoning_effort', () async {
    final (_, c) = await start();
    await c.newSession(id: 'c2', cwd: '${tmp.path}/chats/Chat/c2/files', sessionPath: '${tmp.path}/chats/Chat/c2/chat.jsonl');
    await bind(c, 'c2');
    final before = File('${tmp.path}/requests.jsonl').existsSync() ? File('${tmp.path}/requests.jsonl').readAsLinesSync().length : 0;
    final plain = await _drain(c.sendPrompt(message: 'plain', content: [const HarnessTextPart('plain')]));
    expect(plain.error, isNull);
    expect(plain.text, 'Hello from the fake engine.');
    final lines = File('${tmp.path}/requests.jsonl').readAsLinesSync().skip(before).where((l) => l.contains('chat/completions'));
    expect(lines, isNotEmpty);
    for (final l in lines) {
      expect(l, isNot(contains('reasoning_effort')));
    }
  }, skip: _skip, timeout: const Timeout(Duration(minutes: 2)));

  test('an image part reaches the engine as image_url with its detail', () async {
    final (_, c) = await start();
    Directory('${tmp.path}/chats/Chat/c3/files').createSync(recursive: true);
    await c.newSession(id: 'c3', cwd: '${tmp.path}/chats/Chat/c3/files', sessionPath: '${tmp.path}/chats/Chat/c3/chat.jsonl');
    final bound = await c.setEngine(baseUrl: 'http://127.0.0.1:$port', conversationId: 'c3', vision: true);
    await c.setModel(bound.models.first);
    const png = 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==';
    final r = await _drain(c.sendPrompt(message: 'what is this', content: [
      const HarnessImagePart(png, 'image/png', detail: 'high', maxTokens: 280),
      const HarnessTextPart('what is this'),
    ]));
    expect(r.error, isNull);
    final last = File('${tmp.path}/requests.jsonl').readAsLinesSync().lastWhere((l) => l.contains('chat/completions'));
    expect(last, contains('image_url'));
    expect(last, contains('data:image/png;base64,'));
    expect(last, contains('"detail": "high"'));
    expect(last, contains('"max_tokens": 280'));
  }, skip: _skip, timeout: const Timeout(Duration(minutes: 2)));

  test('a chat that gets too long is summarized, and goes on without its oldest words', () async {
    final (_, c) = await start();
    Directory('${tmp.path}/chats/Chat/c4/files').createSync(recursive: true);
    await c.newSession(id: 'c4', cwd: '${tmp.path}/chats/Chat/c4/files', sessionPath: '${tmp.path}/chats/Chat/c4/chat.jsonl');
    await bind(c, 'c4');
    // The fake engine's context is 8192 tokens and its /tokenize counts ~1 token per 4 characters of the request.
    final long = List.filled(1000, 'word').join(' '); // ~1.2k tokens
    for (var i = 1; i <= 8; i++) {
      final r = await _drain(c.sendPrompt(message: 'NUMBER$i $long', content: [HarnessTextPart('NUMBER$i $long')]));
      expect(r.error, isNull);
      expect(r.text, 'Hello from the fake engine.');
    }
    final asked = File('${tmp.path}/requests.jsonl').readAsLinesSync().where((l) => l.contains('chat/completions'));
    expect(asked.where((l) => l.contains('You are writing your own notes about your chat')), isNotEmpty);
    final last = asked.lastWhere((l) => l.contains('NUMBER8 ') && !l.contains('You are writing your own notes about your chat'));
    expect(last, isNot(contains('NUMBER1 word')), reason: 'the oldest message is in the summary by then');
  }, skip: _skip, timeout: const Timeout(Duration(minutes: 2)));

  test('an engine that ends mid-reply: the reply ends at once with its words kept, and Resume goes on', () async {
    final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final own = probe.port;
    await probe.close();
    Future<Process> boot() async {
      final p = await Process.start('python3', [File('test/fixtures/fake_engine.py').absolute.path, '$own'], workingDirectory: tmp.path);
      await Future<void>.delayed(const Duration(milliseconds: 600));
      return p;
    }

    var mine = await boot();
    addTearDown(() => mine.kill());
    final (_, c) = await start();
    final path = '${tmp.path}/chats/Chat/c6/chat.jsonl';
    Directory('${tmp.path}/chats/Chat/c6/files').createSync(recursive: true);
    await c.newSession(id: 'c6', cwd: '${tmp.path}/chats/Chat/c6/files', sessionPath: path);
    Future<void> bindOwn() async =>
        c.setModel((await c.setEngine(baseUrl: 'http://127.0.0.1:$own', conversationId: 'c6')).models.first);
    await bindOwn();
    final going = _drain(c.sendPrompt(message: 'slow story', content: [const HarnessTextPart('slow story')]));
    await Future<void>.delayed(const Duration(milliseconds: 2000));
    final clock = Stopwatch()..start();
    mine.kill(ProcessSignal.sigkill);
    var r = await going;
    expect(r.error, isA<EngineGone>());
    expect(clock.elapsedMilliseconds, lessThan(3000), reason: 'no trying again at an address where nothing listens');
    expect(r.text, startsWith('Hello from'));
    final shown = ChatFile.parse(File(path).readAsStringSync()).path.messages;
    expect((shown.last.stopped, shown.last.text), (true, r.text));
    mine = await boot();
    await bindOwn();
    r = await _drain(c.resume());
    expect(r.error, isNull);
    expect(r.text, isNotEmpty);
    // An engine that is there and answers with an error stays an ordinary failure.
    r = await _drain(c.sendPrompt(message: 'fail now', content: [const HarnessTextPart('fail now')]));
    expect(r.error, allOf(isNotNull, isNot(isA<EngineGone>())));
  }, skip: _skip, timeout: const Timeout(Duration(minutes: 2)));

  test('closing the app mid-reply keeps the half reply, shown as stopped after reopening', () async {
    final (m, c) = await start();
    final path = '${tmp.path}/chats/Chat/c5/chat.jsonl';
    Directory('${tmp.path}/chats/Chat/c5/files').createSync(recursive: true);
    await c.newSession(id: 'c5', cwd: '${tmp.path}/chats/Chat/c5/files', sessionPath: path);
    await bind(c, 'c5');
    unawaited(_drain(c.sendPrompt(message: 'slow story', content: [const HarnessTextPart('slow story')])));
    await Future<void>.delayed(const Duration(milliseconds: 3000));
    await m.stop(); // the app closing: the harness is asked to end mid-reply
    final file = ChatFile.parse(File(path).readAsStringSync());
    final shown = file.path.messages;
    expect(shown.last.text, startsWith('Hello from the'));
    expect(shown.last.stopped, isTrue);
  }, skip: _skip, timeout: const Timeout(Duration(minutes: 2)));

  test('an old chat, converted at start, opens in the harness and goes on', () async {
    final chats = Directory('${tmp.path}/old/chats')..createSync(recursive: true);
    await Process.run('cp', ['-a', 'test/fixtures/old_chats/.', chats.path]);
    final report = convertOldChats(chats, pcId: 'pc');
    expect(report.failures, isEmpty);
    final path = '${chats.path}/Chat/1001/chat.jsonl';
    final before = ChatFile.parse(File(path).readAsStringSync());
    final (_, c) = await start();
    final opened = await c.openSession(path);
    expect(opened.sessionId, '1001');
    await bind(c, '1001');
    final r = await _drain(c.sendPrompt(message: 'and now?', content: [const HarnessTextPart('and now?')]));
    expect(r.error, isNull);
    expect(r.text, 'Hello from the fake engine.');
    // The request carried the converted history (the shown path), then the new message.
    final last = File('${tmp.path}/requests.jsonl').readAsLinesSync().lastWhere((l) => l.contains('chat/completions'));
    expect(last, contains(before.path.messages.first.text));
    expect(last, contains('and now?'));
    final after = ChatFile.parse(File(path).readAsStringSync());
    expect(after.path.messages.length, before.path.messages.length + 2);
    expect(after.path.messages.last.text, 'Hello from the fake engine.');
  }, skip: _skip, timeout: const Timeout(Duration(minutes: 2)));

  test('every converted fixture chat (plain, PDF, images, code) goes on in the harness', () async {
    final chats = Directory('${tmp.path}/old2/chats')..createSync(recursive: true);
    await Process.run('cp', ['-a', 'test/fixtures/old_chats/.', chats.path]);
    final report = convertOldChats(chats, pcId: 'pc');
    expect(report.failures, isEmpty);
    final files = chats.listSync(recursive: true).whereType<File>().where((f) => f.path.endsWith('chat.jsonl')).toList();
    expect(files.length, report.convertedIds.length);
    for (final f in files) {
      final (_, c) = await start();
      final opened = await c.openSession(f.path);
      final bound = await c.setEngine(baseUrl: 'http://127.0.0.1:$port', conversationId: opened.sessionId, vision: true);
      await c.setModel(bound.models.first);
      final r = await _drain(c.sendPrompt(message: 'go on', content: [const HarnessTextPart('go on')]));
      expect(r.error, isNull, reason: f.path);
      expect(r.text, 'Hello from the fake engine.', reason: f.path);
      final last = File('${tmp.path}/requests.jsonl').readAsLinesSync().lastWhere((l) => l.contains('chat/completions'));
      if (f.readAsStringSync().contains('"type":"image"')) expect(last, contains('image_url'), reason: f.path);
    }
  }, skip: _skip, timeout: const Timeout(Duration(minutes: 4)));

  // Real harness: with both queue modes pinned to "all", a mid-reply steer cuts the
  // reply at the sentence end and a follow-up queues behind it; the app's stream breaks at the user
  // message and the next reply, and the file's shown steering text is the user's own words.
  for (final followUp in [false, true]) {
    test('review: ${followUp ? 'follow-up' : 'steer'} mid-reply breaks the stream and the file in order', () async {
      final (_, c) = await start();
      final id = followUp ? 'p2' : 'p1';
      final path = '${tmp.path}/chats/Chat/$id/chat.jsonl';
      Directory('${tmp.path}/chats/Chat/$id/files').createSync(recursive: true);
      await c.newSession(id: id, cwd: '${tmp.path}/chats/Chat/$id/files', sessionPath: path);
      await bind(c, id);
      await c.setSteeringMode('all');
      await c.setFollowUpMode('all');

      final events = <ReplyEvent>[];
      Object? error;
      final drained = () async {
        try {
          await for (final e in c.sendPrompt(
            message: 'slow spaced story',
            content: [const HarnessTextPart('slow spaced story')],
          )) {
            events.add(e);
          }
        } catch (e) {
          error = e;
        }
      }();
      await Future<void>.delayed(const Duration(milliseconds: 2500));
      final disp = followUp ? await c.followUp('and then a second one') : await c.steer('please also add a line');
      await drained;
      expect(error, isNull);
      expect(disp, 'queued');

      // The stream: one user break and one next-reply break, texts kept apart (never joined).
      final userBreaks = events.whereType<ReplyUserMessage>().toList();
      final nextBreaks = events.whereType<ReplyNextMessage>().toList();
      expect(userBreaks, hasLength(1));
      expect(nextBreaks, hasLength(1));
      expect(nextBreaks.single.interrupted, !followUp, reason: 'only the steered (cut) reply is interrupted');
      final segments = <String>[];
      var current = '';
      for (final e in events) {
        if (e is ReplyText) current += e.text;
        if (e is ReplyUserMessage || e is ReplyNextMessage) {
          segments.add(current);
          current = '';
        }
      }
      segments.add(current);
      final texts = segments.where((s) => s.isNotEmpty).toList();
      expect(texts, hasLength(2), reason: 'the two replies are separate segments, not one joined text');

      // The file: user / assistant / user (the user's own words) / assistant, in that order.
      final shown = ChatFile.parse(File(path).readAsStringSync()).path.messages;
      expect(shown.map((m) => m.role), [Role.user, Role.assistant, Role.user, Role.assistant]);
      expect(shown[0].text, 'slow spaced story');
      expect(shown[1].interrupted, !followUp);
      expect(shown[2].text, followUp ? 'and then a second one' : 'please also add a line');
      expect(shown[3].text, isNotEmpty);
      expect(shown[3].interrupted, isFalse);
    }, skip: _skip, timeout: const Timeout(Duration(minutes: 2)));
  }

  test('a waiting message taken back never reaches the model', () async {
    final (_, c) = await start();
    final path = '${tmp.path}/chats/Chat/p3/chat.jsonl';
    Directory('${tmp.path}/chats/Chat/p3/files').createSync(recursive: true);
    await c.newSession(id: 'p3', cwd: '${tmp.path}/chats/Chat/p3/files', sessionPath: path);
    await bind(c, 'p3');
    await c.setFollowUpMode('one-at-a-time');
    final drained = c.sendPrompt(message: 'slow spaced story', content: [const HarnessTextPart('slow spaced story')]).drain<void>();
    await Future<void>.delayed(const Duration(milliseconds: 2500));
    await c.followUp('taken back');
    await c.followUp('kept');
    expect(await c.takeBackFollowUp('taken back'), isTrue);
    expect(await c.takeBackFollowUp('taken back'), isFalse);
    await drained;
    final shown = ChatFile.parse(File(path).readAsStringSync()).path.messages;
    expect([for (final m in shown) if (m.role == Role.user) m.text], ['slow spaced story', 'kept']);
  }, skip: _skip, timeout: const Timeout(Duration(minutes: 2)));

  test('files on messages sent into a reply reach the model, and each message keeps its own', () async {
    final (_, c) = await start();
    final path = '${tmp.path}/chats/Chat/files1/chat.jsonl';
    Directory('${tmp.path}/chats/Chat/files1/files').createSync(recursive: true);
    await c.newSession(id: 'files1', cwd: '${tmp.path}/chats/Chat/files1/files', sessionPath: path);
    await bind(c, 'files1');
    await c.setSteeringMode('all');
    await c.setFollowUpMode('all');
    ChatAttachment file(String name) => ChatAttachment(
        id: name, name: name, kind: AttachmentKind.text, mimeType: 'text/plain', sizeBytes: 1, extractedText: 'inside $name');
    List<HarnessPromptPart> parts(String text, ChatAttachment a) =>
        [HarnessTextPart(a.formattedTextBlock()!), HarnessTextPart(text)];

    final (a, b, d) = (file('a.txt'), file('b.txt'), file('d.txt'));
    final events = <ReplyEvent>[];
    final drained = c
        .sendPrompt(message: 'slow spaced story', content: parts('slow spaced story', a), attachments: [a])
        .forEach(events.add);
    await Future<void>.delayed(const Duration(milliseconds: 2500));
    await c.steer('read b', content: parts('read b', b), attachments: [b]);
    await c.followUp('read d', content: parts('read d', d), attachments: [d]);
    await drained;

    expect(events.whereType<ReplyUserMessage>().map((e) => e.text), ['read b', 'read d']);
    final last = File('${tmp.path}/requests.jsonl').readAsLinesSync().lastWhere((l) => l.contains('chat/completions'));
    for (final f in [a, b, d]) {
      expect(last, contains('inside ${f.name}'));
    }
    final users = ChatFile.parse(File(path).readAsStringSync()).path.messages.where((m) => m.role == Role.user);
    expect(users.map((m) => (m.text, m.attachments.single.name)),
        [('slow spaced story', 'a.txt'), ('read b', 'b.txt'), ('read d', 'd.txt')]);
  }, skip: _skip, timeout: const Timeout(Duration(minutes: 2)));

  test('the folder-moved entry folds into the next call and never shows as the user text', () async {
    final (_, c) = await start();
    final path = '${tmp.path}/chats/Chat/cfolder/chat.jsonl';
    Directory('${tmp.path}/chats/Chat/cfolder/files').createSync(recursive: true);
    await c.newSession(id: 'cfolder', cwd: '${tmp.path}/chats/Chat/cfolder/files', sessionPath: path, pcId: 'pc');
    await bind(c, 'cfolder');

    // As the app sends it after Use-a-new-folder: the custom entry first, then the plain prompt.
    await c.appendFolderMoved('/tmp/x/project');
    var r = await _drain(c.sendPrompt(message: 'where am I now?', content: const [HarnessTextPart('where am I now?')]));
    expect(r.error, isNull);

    // The model was sent the line folded in (the fake engine logged the request body it received).
    String lastRequest() =>
        File('${tmp.path}/requests.jsonl').readAsLinesSync().lastWhere((l) => l.contains('chat/completions'));
    expect(lastRequest(), contains('/tmp/x/project. Files from the old folder may be missing.'));

    // The chat file, read the way the app reads it, shows only what the user typed.
    var shown = ChatFile.parse(File(path).readAsStringSync()).path.messages;
    expect(shown.where((m) => m.role == Role.user).single.text, 'where am I now?');

    // The next call has it at the same place, once: what the engine has read stays valid.
    final told = lastRequest().split('"where am I now?"').first;
    r = await _drain(c.sendPrompt(message: 'and now?', content: const [HarnessTextPart('and now?')]));
    expect(r.error, isNull);
    expect(lastRequest(), startsWith(told));
    expect('Files from the old folder may be missing.'.allMatches(lastRequest()), hasLength(1));
    shown = ChatFile.parse(File(path).readAsStringSync()).path.messages;
    expect(shown.where((m) => m.role == Role.user).map((m) => m.text), ['where am I now?', 'and now?']);
  }, skip: _skip, timeout: const Timeout(Duration(minutes: 2)));

  test('a ! command runs in the session and abort stops a long one', () async {
    // `bash` runs through the terminal helper (kind "user"), so this one starts the real
    // helper binary beside its own manager, under a short root (socket paths are capped).
    final root = Directory(
      '${Directory.systemTemp.path.length > 60 ? '/tmp' : Directory.systemTemp.path}/th-bang-$pid',
    )..createSync(recursive: true);
    final helper = await Process.start(_helperBin.path, ['--agent-dir', '${root.path}/agent']);
    addTearDown(() {
      helper.kill();
      root.deleteSync(recursive: true);
    });
    final helperDeadline = DateTime.now().add(const Duration(seconds: 10));
    while (!File('${root.path}/agent/term-helper.sock').existsSync()) {
      if (DateTime.now().isAfter(helperDeadline)) fail('helper socket never appeared');
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
    final manager = HarnessManager(
      bundleCli: _cli!,
      nodePath: _node!,
      agentDir: '${root.path}/agent',
      homeDir: '${root.path}/home',
    );
    await manager.start();
    addTearDown(() async {
      await manager.stop();
      await manager.dispose();
    });
    final c = HarnessChatClient(manager);

    final path = '${root.path}/chats/Chat/cbash/chat.jsonl';
    Directory('${root.path}/chats/Chat/cbash/files').createSync(recursive: true);
    await c.newSession(id: 'cbash', cwd: '${root.path}/chats/Chat/cbash/files', sessionPath: path, pcId: 'pc');
    await bind(c, 'cbash');

    final done = await c.bash('echo bang-out');
    expect(done.output, contains('bang-out'));
    expect(done.exitCode, 0);
    expect(done.cancelled, isFalse);

    final sleeping = c.bash('sleep 30');
    await Future<void>.delayed(const Duration(milliseconds: 800));
    await c.abortBash();
    final stopped = await sleeping;
    expect(stopped.cancelled, isTrue);

    // The runs are in the chat file as bashExecution entries the reader surfaces (the file is
    // flushed by the prompt after them, as in the app where the next send follows).
    final r = await _drain(c.sendPrompt(message: 'hi', content: const [HarnessTextPart('hi')]));
    expect(r.error, isNull);
    final shown = ChatFile.parse(File(path).readAsStringSync());
    expect(shown.bashRuns.map((r) => r.command), ['echo bang-out', 'sleep 30']);
    expect(shown.bashRuns.last.cancelled, isTrue);
    expect(shown.path.messages.first.text, 'hi');
  }, skip: _skip ?? (_helperBin.existsSync() ? null : 'build native/term-helper'), timeout: const Timeout(Duration(minutes: 2)));
}

