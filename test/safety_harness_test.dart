// The safety card against the REAL harness bundle, the fake engine and
// the real terminal helper binary: a boxed `cat ~/.bashrc` (outside the
// chat's folder) in Ask when needed waits as a card; Allow once returns
// the file to the model, Don't allow returns the decline line. Runs only
// when RUNMYAI_TEST_NODE and RUNMYAI_TEST_HARNESS_CLI are set and the
// helper binary has been built; skipped otherwise (like the jobs seam).
import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:runmyai/data/models.dart';
import 'package:runmyai/data/storage.dart';
import 'package:runmyai/harness/harness_chat_client.dart';
import 'package:runmyai/harness/harness_process.dart';
import 'package:runmyai/state/chats.dart';
import 'package:runmyai/state/providers.dart';
import 'package:runmyai/state/safety.dart';
import 'package:runmyai/system/folders.dart';

final _node = Platform.environment['RUNMYAI_TEST_NODE'];
final _cli = Platform.environment['RUNMYAI_TEST_HARNESS_CLI'];
final _helperBin = File('${Directory.current.path}/native/term-helper/target/debug/term-helper');
final _skip = _node == null || _cli == null || !_helperBin.existsSync()
    ? 'set RUNMYAI_TEST_NODE/RUNMYAI_TEST_HARNESS_CLI and build native/term-helper'
    : null;

const _marker = 'runmyai-safety-marker-7f3a';

class _Chats extends ChatsNotifier {
  @override
  ChatsState build() => ChatsState(
    openId: 'cA',
    chats: [
      ChatInfo(id: 'cA', title: 'A', createdAt: DateTime(2026), updatedAt: DateTime(2026)),
      ChatInfo(id: 'cB', title: 'B', createdAt: DateTime(2026), updatedAt: DateTime(2026)),
    ],
  );
}

class _Folders extends FoldersNotifier {
  _Folders(this._set);
  final FolderSet _set;
  @override
  FolderSet build() => _set;
}

void main() {
  late Directory tmp;
  late Process engine;
  late Process helper;
  late int port;

  setUpAll(() async {
    if (_skip != null) return;
    tmp = Directory('${Directory.systemTemp.path.length > 60 ? '/tmp' : Directory.systemTemp.path}/th-safety-$pid')
      ..createSync(recursive: true);
    Directory('${tmp.path}/home').createSync(recursive: true);
    File('${tmp.path}/home/.bashrc').writeAsStringSync('# $_marker\n');
    final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    port = probe.port;
    await probe.close();
    engine = await Process.start('python3', [File('test/fixtures/fake_engine.py').absolute.path, '$port'],
        workingDirectory: tmp.path);
    helper = await Process.start(_helperBin.path, [
      '--agent-dir',
      '${tmp.path}/agent',
    ], environment: {...Platform.environment, 'HOME': '${tmp.path}/home'});
    final deadline = DateTime.now().add(const Duration(seconds: 10));
    while (!File('${tmp.path}/agent/term-helper.sock').existsSync()) {
      if (DateTime.now().isAfter(deadline)) fail('helper socket never appeared');
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
    await Future<void>.delayed(const Duration(milliseconds: 600));
  });

  tearDownAll(() async {
    if (_skip != null) return;
    helper.kill();
    engine.kill();
    tmp.deleteSync(recursive: true);
  });

  Future<(HarnessManager, HarnessChatClient, ProviderContainer)> startStack() async {
    final manager = HarnessManager(
      bundleCli: _cli!,
      nodePath: _node!,
      agentDir: '${tmp.path}/agent',
      homeDir: '${tmp.path}/home',
      starter: (exe, args, {environment, workingDirectory}) => Process.start(
        exe,
        args.where((a) => !{'--no-tools', '--no-context-files', '--no-skills', '--no-prompt-templates', '--system-prompt', ''}.contains(a)).toList(),
        environment: environment,
        workingDirectory: workingDirectory,
      ),
    );
    await manager.start();
    final client = HarnessChatClient(manager);
    final container = ProviderContainer(
      overrides: [
        storageProvider.overrideWithValue(Storage(Directory('${tmp.path}/data'))),
        harnessManagerProvider.overrideWithValue(manager),
        harnessChatClientProvider.overrideWithValue(client),
        chatsProvider.overrideWith(_Chats.new),
        foldersProvider.overrideWith(
          () => _Folders(
            FolderSet(main: tmp.path, models: tmp.path, chats: '${tmp.path}/chats', cache: '${tmp.path}/cache'),
          ),
        ),
      ],
    );
    addTearDown(() async {
      container.dispose();
      await client.dispose();
      await manager.stop();
      await manager.dispose();
    });
    return (manager, client, container);
  }

  Future<void> bind(HarnessChatClient c, String conv) async {
    final bound = await c.setEngine(baseUrl: 'http://127.0.0.1:$port', conversationId: conv, thinking: true);
    await c.setModel(bound.models.first);
  }

  Future<void> until(String what, bool Function() done) async {
    final deadline = DateTime.now().add(const Duration(seconds: 30));
    while (!done()) {
      if (DateTime.now().isAfter(deadline)) fail('never saw: $what');
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }

  String engineRequests() {
    final f = File('${tmp.path}/requests.jsonl');
    return f.existsSync() ? f.readAsStringSync() : '';
  }

  Future<void> scenario(String chatId, String decision, String expectInRequests) async {
    final (_, c, container) = await startStack();
    final safety = container.read(safetyProvider.notifier);
    Directory('${tmp.path}/chats/Chat/$chatId/files').createSync(recursive: true);
    await c.newSession(
      id: chatId,
      cwd: '${tmp.path}/chats/Chat/$chatId/files',
      sessionPath: '${tmp.path}/chats/Chat/$chatId/chat.jsonl',
    );
    await bind(c, chatId);
    await safety.pushBound(chatId: chatId, sessionId: c.sessionId);

    // Inside the box ~ is the stand-in home; an absolute outside path is
    // the same class of read and is deterministic here.
    final cmd = 'cat ${tmp.path}/home/.bashrc';
    final turn = c.sendPrompt(message: 'runbash: $cmd', content: [HarnessTextPart('runbash: $cmd')]).toList();
    await until('a waiting card for $chatId', () => container.read(safetyProvider).waitingForChat(chatId));
    final card = container.read(safetyProvider).headForChat(chatId)!;
    expect(card.kind, 'read');
    safety.answer(card.id, decision);
    await turn;
    await until('the model saw the outcome', () => engineRequests().contains(expectInRequests));
  }

  test('Allow once: the boxed cat waits as a card, then the file reaches the model', () async {
    await scenario('cA', 'allow_once', _marker);
    final requests = engineRequests();
    expect(requests, contains(_marker), reason: 'the file content came back as the tool result');
  }, skip: _skip, timeout: const Timeout(Duration(minutes: 3)));

  test("Don't allow: the decline line reaches the model, the file does not", () async {
    final before = engineRequests().length;
    await scenario('cB', 'deny', 'The user declined: reading');
    final requests = engineRequests().substring(before);
    expect(requests, contains('The user declined: reading'));
    expect(requests, isNot(contains(_marker)));
  }, skip: _skip, timeout: const Timeout(Duration(minutes: 3)));
}
