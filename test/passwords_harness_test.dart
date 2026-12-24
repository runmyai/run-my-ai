// The password box end to end on the REAL harness bundle, the fake
// engine and the real terminal helper binary: an echo-off stand-in
// program waits for a password; the box appears, the typed value
// reaches it masked ([hidden] in what the model reads), the Save tick
// stores it; the next run offers the saved match, and in Full access
// it fills without a box. Runs only with RUNMYAI_TEST_NODE /
// RUNMYAI_TEST_HARNESS_CLI set and the helper built; skipped otherwise.
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:runmyai/data/chat_file.dart';
import 'package:runmyai/data/models.dart';
import 'package:runmyai/data/storage.dart';
import 'package:runmyai/harness/harness_chat_client.dart';
import 'package:runmyai/harness/harness_process.dart';
import 'package:runmyai/state/chats.dart';
import 'package:runmyai/state/providers.dart';
import 'package:runmyai/state/chat_settings.dart';
import 'package:runmyai/state/secrets.dart';
import 'package:runmyai/system/folders.dart';
import 'package:runmyai/system/keyring.dart';
import 'system_paths.dart';

final _node = Platform.environment['RUNMYAI_TEST_NODE'];
final _cli = Platform.environment['RUNMYAI_TEST_HARNESS_CLI'];
final _skip = _node == null || _cli == null || !termHelperBin.existsSync()
    ? 'set RUNMYAI_TEST_NODE/RUNMYAI_TEST_HARNESS_CLI and build native/term-helper'
    : null;

const _secret = 's3cret-val-9f2';

final _standin = Platform.isWindows ? _standinWindows : _standinPosix;

const _standinWindows = '''
import getpass, sys
line = getpass.getpass("Password:")
print("pw:" + line)
sys.stdout.flush()
''';

const _standinPosix = '''
import sys, termios
sys.stdout.write("Password:")
sys.stdout.flush()
fd = sys.stdin.fileno()
old = termios.tcgetattr(fd)
new = termios.tcgetattr(fd)
new[3] = new[3] & ~termios.ECHO
termios.tcsetattr(fd, termios.TCSANOW, new)
try:
    line = sys.stdin.readline()
finally:
    termios.tcsetattr(fd, termios.TCSANOW, old)
sys.stdout.write("pw:" + line)
sys.stdout.flush()
''';

class _Chats extends ChatsNotifier {
  @override
  bool isActiveChat(String id) => false;

  @override
  ChatsState build() => ChatsState(
    openId: 'cA',
    chats: [
      ChatInfo(id: 'cA', title: 'A', createdAt: DateTime(2026), updatedAt: DateTime(2026)),
      ChatInfo(id: 'cB', title: 'B', createdAt: DateTime(2026), updatedAt: DateTime(2026)),
      ChatInfo(id: 'cC', title: 'C', createdAt: DateTime(2026), updatedAt: DateTime(2026)),
      ChatInfo(id: 'cD', title: 'D', createdAt: DateTime(2026), updatedAt: DateTime(2026)),
      ChatInfo(id: 'cE', title: 'E', createdAt: DateTime(2026), updatedAt: DateTime(2026)),
      ChatInfo(id: 'cF', title: 'F', createdAt: DateTime(2026), updatedAt: DateTime(2026)),
    ],
  );
}

class _Folders extends FoldersNotifier {
  _Folders(this._set);
  final FolderSet _set;
  @override
  FolderSet build() => _set;
}

class _FakeKeyring implements KeyringStore {
  String? stored;

  @override
  Future<({String? value, String? error})> lookupStoreKey() async => (value: stored, error: null);

  @override
  Future<void> storeStoreKey(String value) async => stored = value;

  @override
  Future<void> clearStoreKey() async => stored = null;
}

void main() {
  late Directory tmp;
  late Process engine;
  // One keyring for the file: a real keyring persists across containers,
  // unlike a fresh fake per stack (which would lose test 1's store key).
  final sharedKeyring = _FakeKeyring();
  late Process helper;
  late int port;

  setUpAll(() async {
    if (_skip != null) return;
    tmp = Directory('${!Platform.isWindows && Directory.systemTemp.path.length > 60 ? '/tmp' : Directory.systemTemp.path}/th-pw-$pid')
      ..createSync(recursive: true);
    Directory('${tmp.path}/home').createSync(recursive: true);
    final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    port = probe.port;
    await probe.close();
    engine = await Process.start(pythonProgram, [File('test/fixtures/fake_engine.py').absolute.path, '$port'],
        workingDirectory: tmp.path);
    helper = await startTermHelper('${tmp.path}/agent', environment: {...Platform.environment, 'HOME': '${tmp.path}/home'});
  });

  tearDownAll(() async {
    if (_skip != null) return;
    helper.kill();
    engine.kill();
    await deleteTestFolder(tmp);
  });

  Future<(HarnessManager, HarnessChatClient, ProviderContainer)> startStack() async {
    final manager = HarnessManager(
      bundleCli: _cli!,
      nodePath: _node!,
      agentDir: '${tmp.path}/agent',
      homeDir: '${tmp.path}/home',
      starter: (exe, args, {environment, workingDirectory}) => Process.start(
        exe,
        args,
        environment: environment,
        workingDirectory: workingDirectory,
      ),
    );
    await manager.start();
    final client = HarnessChatClient(manager);
    final container = ProviderContainer(
      overrides: [
        storageProvider.overrideWithValue(Storage(tmp.createTempSync('data-'))),
        harnessManagerProvider.overrideWithValue(manager),
        harnessChatClientProvider.overrideWithValue(client),
        chatsProvider.overrideWith(_Chats.new),
        keyringStoreProvider.overrideWithValue(sharedKeyring),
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

  HarnessChatClient? stackClient;
  ProviderContainer? stackContainer;

  Future<void> openChat(String chatId) async {
    final c = stackClient!;
    final container = stackContainer!;
    final files = Directory('${tmp.path}/chats/Chat/$chatId/files')..createSync(recursive: true);
    File('${files.path}/pwstandin.py').writeAsStringSync(_standin);
    await c.newSession(id: chatId, cwd: files.path, sessionPath: '${tmp.path}/chats/Chat/$chatId/chat.jsonl');
    await bind(c, chatId);
    container.read(secretsProvider); // subscribe before any wait can fire
    await container.read(chatSettingsProvider.notifier).pushBound(chatId: chatId, sessionId: c.sessionId);
  }

  Future<void> runStandin(String chatId) async {
    final c = stackClient!;
    final cmd = 'runbash: $pythonProgram pwstandin.py';
    final turn = c.sendPrompt(message: cmd, content: [HarnessTextPart(cmd)]).toList();
    await until('a password ask for $chatId', () => stackContainer!.read(secretsProvider).askForChat(chatId) != null);
    final ask = stackContainer!.read(secretsProvider).askForChat(chatId)!;
    await stackContainer!.read(secretsProvider.notifier).continueTyped(ask.jobId, _secret, save: true);
    await turn;
  }

  /// What [chatId]'s command printed: its output file while it is there (a finished command's is cleaned up), and the
  /// chat, whose tool result is what the model reads.
  String outputOf(String chatId) {
    final chat = Directory('${tmp.path}/chats/Chat/$chatId'), jobs = Directory('${chat.path}/jobs');
    return [
      if (jobs.existsSync())
        for (final f in jobs.listSync().whereType<File>())
          if (f.path.endsWith('.out')) f,
      File('${chat.path}/chat.jsonl'),
    ].map((f) => f.existsSync() ? f.readAsStringSync() : '').join('\n');
  }

  /// A quiet follow-up prompt: the background-finished notice (with the
  /// job's tail) rides it to the model.
  Future<void> followUp() async {
    await stackClient!.sendPrompt(message: 'thanks', content: const [HarnessTextPart('thanks')]).toList();
  }

  test('the box appears, the typed value reaches the program masked, the tick saves it', () async {
    final (_, c, container) = await startStack();
    stackClient = c;
    stackContainer = container;
    await openChat('cA');
    await runStandin('cA');

    // ignore: avoid_print
    await until("the stand-in's output is there, masked", () => outputOf('cA').contains('pw:[hidden]'));
    expect(outputOf('cA'), isNot(contains(_secret)), reason: 'the value itself is never written down');
    // (the news that it has finished can come a moment after its last words)
    for (var i = 0; i < 20 && !engineRequests().contains('pw:[hidden]'); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 250));
      await followUp();
    }
    await until('the model saw the masked output', () => engineRequests().contains('pw:[hidden]'));
    expect(engineRequests(), isNot(contains(_secret)), reason: 'the value itself never reaches the model');
    final entries = container.read(secretsProvider).entries;
    expect(entries, hasLength(1), reason: 'the tick stored it');
    expect(entries.single.uses.single.program, pythonProgram);
    // The fill is a display-only entry in the chat file: reopening the
    // chat from the file shows the line, and it never reaches the model.
    final chatFile = ChatFile.parse(File('${tmp.path}/chats/Chat/cA/chat.jsonl').readAsStringSync());
    expect(
      chatFile.path.messages.where((m) => m.note && m.text == 'Password entered'),
      hasLength(1),
      reason: 'the reader shows the entered line from the file',
    );
    expect(engineRequests(), isNot(contains('Password entered')), reason: 'display-only: never sent to the model');
  }, skip: _skip, timeout: const Timeout(Duration(minutes: 3)));

  test('a saved password that matches fills without asking', () async {
    final (_, c, container) = await startStack();
    stackClient = c;
    stackContainer = container;
    // Save through the notifier's store (the tick path's write).
    await openChat('cD');
    await runStandin('cD');
    await until('saved', () => container.read(secretsProvider).entries.isNotEmpty);

    // Next run: the saved password fills at once, no ask stands.
    await openChat('cF');
    final turnC = c.sendPrompt(message: 'runbash: $pythonProgram pwstandin.py', content: [HarnessTextPart('runbash: $pythonProgram pwstandin.py')]).toList();
    await turnC;
    expect(container.read(secretsProvider).askForChat('cF'), isNull);
    await until('cF output masked', () => outputOf('cF').contains('pw:[hidden]'));
    expect(outputOf('cF'), isNot(contains(_secret)));
    await followUp();
    expect(engineRequests(), isNot(contains(_secret)));
  }, skip: _skip, timeout: const Timeout(Duration(minutes: 3)));
}
