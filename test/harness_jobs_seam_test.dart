// The jobs seams against the REAL harness bundle, the fake engine and the
// real terminal helper binary: per-chat terminals stay with their chat
// even when the harness's current session is another chat, and a job
// started after the app state exists shows its output. Runs only when
// RUNMYAI_TEST_NODE and RUNMYAI_TEST_HARNESS_CLI are set and the helper
// binary has been built (cargo build in native/term-helper at the repo
// root); skipped otherwise.
import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:runmyai/data/models.dart';
import 'package:runmyai/harness/harness_chat_client.dart';
import 'package:runmyai/harness/harness_process.dart';
import 'package:runmyai/state/chats.dart';
import 'package:runmyai/state/jobs.dart';
import 'package:runmyai/state/providers.dart';
import 'package:runmyai/system/folders.dart';

final _node = Platform.environment['RUNMYAI_TEST_NODE'];
final _cli = Platform.environment['RUNMYAI_TEST_HARNESS_CLI'];
final _helperBin = File('${Directory.current.path}/native/term-helper/target/debug/term-helper');
final _skip = _node == null || _cli == null || !_helperBin.existsSync()
    ? 'set RUNMYAI_TEST_NODE/RUNMYAI_TEST_HARNESS_CLI and build native/term-helper'
    : null;

class _FakeChats extends ChatsNotifier {
  @override
  ChatsState build() => ChatsState(
    openId: 'cA',
    chats: [
      ChatInfo(id: 'cA', title: 'A', createdAt: DateTime(2026), updatedAt: DateTime(2026)),
      ChatInfo(id: 'cB', title: 'B', createdAt: DateTime(2026), updatedAt: DateTime(2026)),
    ],
  );
}

class _FakeFolders extends FoldersNotifier {
  _FakeFolders(this._set);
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
    // Short root: Unix socket paths are capped (~108 bytes).
    tmp = Directory('${Directory.systemTemp.path.length > 60 ? '/tmp' : Directory.systemTemp.path}/th-seam-$pid')
      ..createSync(recursive: true);
    final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    port = probe.port;
    await probe.close();
    engine = await Process.start('python3', [File('test/fixtures/fake_engine.py').absolute.path, '$port'],
        workingDirectory: tmp.path);
    helper = await Process.start(_helperBin.path, [
      '--agent-dir',
      '${tmp.path}/agent',
    ]);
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
      // The app pins M1 plain-chat mode (--no-tools … in plainChatArgs);
      // this seam test proves the tool path, so it strips those flags and
      // starts the same real bundle with tools enabled, as the jobs
      // chunk will when the pin is dropped.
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
        harnessManagerProvider.overrideWithValue(manager),
        harnessChatClientProvider.overrideWithValue(client),
        chatsProvider.overrideWith(() => _FakeChats()),
        foldersProvider.overrideWith(
          () => _FakeFolders(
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
    final deadline = DateTime.now().add(const Duration(seconds: 15));
    while (!done()) {
      if (DateTime.now().isAfter(deadline)) fail('never saw: $what');
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }

  test('terminals stay with their chat even when the harness is on the other chat', () async {
    final (_, c, container) = await startStack();
    final jobs = container.read(jobsProvider.notifier);
    for (final id in ['cA', 'cB']) {
      Directory('${tmp.path}/chats/Chat/$id/files').createSync(recursive: true);
      await c.newSession(id: id, cwd: '${tmp.path}/chats/Chat/$id/files', sessionPath: '${tmp.path}/chats/Chat/$id/chat.jsonl');
    }
    await jobs.openTerminalForChat('cA');
    await jobs.openTerminalForChat('cB');
    expect(container.read(jobsProvider).terminalFor('cA'), isNotNull);
    expect(container.read(jobsProvider).terminalFor('cB'), isNotNull);
    expect(container.read(jobsProvider).terminalFor('cA')!.jobId, isNot(container.read(jobsProvider).terminalFor('cB')!.jobId));

    // Make the harness's current session chat B (a reply there), then type
    // into chat A's terminal: it must land in A's shell, not B's.
    await bind(c, 'cB');
    await c.sendPrompt(message: 'hi', content: const [HarnessTextPart('hi')]).toList();
    final aOut = File('${tmp.path}/chats/Chat/cA/jobs/terminal.out');
    final bOut = File('${tmp.path}/chats/Chat/cB/jobs/terminal.out');
    await jobs.writeTerminal('cA', 'echo A-ONLY');
    await until('A-ONLY in A terminal', () => aOut.existsSync() && aOut.readAsStringSync().contains('A-ONLY'));
    expect(bOut.existsSync() ? bOut.readAsStringSync() : '', isNot(contains('A-ONLY')));

    // Each terminal's working directory is its own chat folder.
    await jobs.writeTerminal('cA', 'pwd');
    await jobs.writeTerminal('cB', 'pwd');
    await until('pwd outputs', () {
      final a = aOut.existsSync() ? aOut.readAsStringSync() : '';
      final b = bOut.existsSync() ? bOut.readAsStringSync() : '';
      return a.contains('Chat/cA/files') && b.contains('Chat/cB/files');
    });
  }, skip: _skip, timeout: const Timeout(Duration(minutes: 3)));

  test('a job that backgrounds shows output; a quick command leaves no row or spool', () async {
    final (_, c, container) = await startStack();
    final jobs = container.read(jobsProvider.notifier);
    Directory('${tmp.path}/chats/Chat/cS/files').createSync(recursive: true);
    await c.newSession(
      id: 'cS',
      cwd: '${tmp.path}/chats/Chat/cS/files',
      sessionPath: '${tmp.path}/chats/Chat/cS/chat.jsonl',
    );
    await bind(c, 'cS');

    // The model runs a command that outlives its 1 s wait (fake engine
    // tool call): it backgrounds, and its output shows in the panel state.
    await c.sendPrompt(message: 'runbash: echo seam-out; sleep 2', content: const [
      HarnessTextPart('runbash: echo seam-out; sleep 2'),
    ]).toList();
    await until('backgrounded row', () =>
        container.read(jobsProvider).rows.any((j) => j.command.contains('seam-out')));
    final bgRow = container
        .read(jobsProvider)
        .rows
        .firstWhere((j) => j.command.contains('seam-out'));
    expect(bgRow.spoolPath, isNotEmpty, reason: 'job_started carried the spool path');
    expect(bgRow.startedAt, greaterThan(0), reason: 'job_started carried the harness start time');
    await until('seam-out in output', () {
      unawaited(jobs.loadTail(bgRow.jobId));
      return container.read(jobsProvider).outputFor(bgRow.jobId).contains('seam-out');
    });

    // A quick foreground command: never a row, and its spool is gone.
    final reply = await c.request('bash', {'command': 'echo quick-one'});
    expect(reply['success'], isTrue, reason: '$reply');
    await Future<void>.delayed(const Duration(milliseconds: 400));
    final state = container.read(jobsProvider);
    expect(state.rows.any((j) => j.command.contains('quick-one')), isFalse);
    final quickRow = state.jobs.values.where((j) => j.command.contains('quick-one')).firstOrNull;
    if (quickRow != null) {
      expect(File(quickRow.spoolPath).existsSync(), isFalse, reason: 'quick spool deleted: ${quickRow.spoolPath}');
    }
  }, skip: _skip, timeout: const Timeout(Duration(minutes: 3)));
}
