// The jobs state: rows from get_jobs + live events, spool tails, notices,
// stop, and the terminal data side — over a fake harness process.
// Run: flutter test test/jobs_test.dart
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:runmyai/data/models.dart';
import 'package:runmyai/harness/harness_process.dart';
import 'package:runmyai/state/chats.dart';
import 'package:runmyai/state/jobs.dart';
import 'package:runmyai/state/serve.dart';
import 'package:runmyai/state/providers.dart';

import 'fake_harness_client.dart' show FakeFolders;
import 'system_paths.dart';

class _FakeChats extends ChatsNotifier {
  @override
  ChatsState build() => ChatsState(
    openId: 'sess-1',
    chats: [
      ChatInfo(id: 'sess-1', title: 'Test chat', createdAt: DateTime(2026), updatedAt: DateTime(2026)),
    ],
  );

  /// (No model here: the news reply never starts.)
  @override
  Future<bool> continueWithNews(String chatId, {bool auto = false}) async => false;
}

class _ProjectChats extends ChatsNotifier {
  @override
  ChatsState build() => ChatsState(
    openId: 'p1',
    chats: [
      ChatInfo(id: 'p1', title: 'P', createdAt: DateTime(2026), updatedAt: DateTime(2026), kind: ChatKind.code, mainFolder: '/work/site'),
      ChatInfo(id: 'p2', title: 'D', createdAt: DateTime(2026), updatedAt: DateTime(2026), kind: ChatKind.code),
    ],
  );
}

void main() {
  test('a Projects chat\'s terminal starts in its main folder; without one in its own Default folder', () {
    final container = ProviderContainer(overrides: [
      chatsProvider.overrideWith(_ProjectChats.new),
      foldersProvider.overrideWith(() => FakeFolders('/data')),
    ]);
    addTearDown(container.dispose);
    final jobs = container.read(jobsProvider.notifier);
    expect(jobs.terminalPathsFor('p1')!.cwd, '/work/site');
    expect(jobs.terminalPathsFor('p2')!.cwd, endsWith('${Platform.pathSeparator}Projects${Platform.pathSeparator}Default${Platform.pathSeparator}p2${Platform.pathSeparator}files'));
  });

  test('a terminal prompt shown on screen loses its title, colour and other control codes', () {
    const raw = '\x1b]0;user@pc:~\x07\x1b]3008;start=1;type=shell\x1b\\\x1b[?2004h\x1b[32muser@pc\x1b[0m:\x1b[32m~\x1b[0m\$ ';
    expect(cleanTerminalText(raw), 'user@pc:~\$ ');
  });

  group('JobsNotifier', () {
    late Directory tmp;
    late File spool;
    late File sentLog;
    late HarnessManager manager;
    late ProviderContainer container;

    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('runmyai-jobs-state-');
      // (it stands in JSON and in a shell script below: no backslashes)
      spool = File('${tmp.path}/j1.out'.replaceAll(r'\', '/'))
        ..writeAsStringSync('first line\n\x1b[31msecond \x1b[0mline\nthird line\n');
      sentLog = File('${tmp.path}/sent.log')..writeAsStringSync('');
      final jobsJson =
          '{"jobId":"j1","kind":"command","command":"sleep 30","sessionId":"sess-1","state":"running","startedAt":1000,"spoolPath":"${spool.path}","newestLine":"booting","backgrounded":true}';
      final userJson =
          '{"jobId":"u1","kind":"user","command":"sudo apt update","sessionId":"user","state":"running","startedAt":1000,"spoolPath":"${spool.path}","backgrounded":false,"waiting":true}';
      final noticesJson =
          '[{"noticeId":"n1","kind":"finished","text":"done one","jobId":"j0","createdAt":1},'
          '{"noticeId":"n2","kind":"finished","text":"done two","jobId":"j9","createdAt":2}]';
      // The terminal's history holds outputs 1-2; output 2 also comes live (dropped), output 3 is new.
      final historyB64 = base64Encode(utf8.encode('user@pc:~\$ '));
      final repeatB64 = base64Encode(utf8.encode('user@pc:~\$ '));
      final liveB64 = base64Encode(utf8.encode('ls\r\nfile.txt\r\n'));
      final script =
          '''
printf "%s\\n" '{"id":"harness-boot","type":"response","command":"get_state","success":true,"data":{}}'
printf "%s\\n" '{"type":"job_started","jobId":"j1","sessionId":"sess-1","kind":"command","command":"sleep 30","spoolPath":"${spool.path}","startedAt":1000}'
printf "%s\\n" '{"type":"job_updated","jobId":"j1","state":"running","newestLine":"booting"}'
printf "%s\\n" '{"type":"job_backgrounded","jobId":"j1","sessionId":"sess-1"}'
printf "%s\\n" '{"type":"job_started","jobId":"u1","sessionId":"user","kind":"user","command":"sudo apt update","spoolPath":"${spool.path}","startedAt":1000,"backgrounded":false}'
printf "%s\\n" '{"type":"job_password_wait","jobId":"u1","promptTail":"Password: "}'
while IFS= read -r line; do
  printf "%s\\n" "\$line" >> "${sentLog.path}"
  id=\$(printf %s "\$line" | sed -n 's/.*"id":"\\([^"]*\\)".*/\\1/p')
  case "\$line" in
    *get_job_notices*) printf '{"id":"%s","type":"response","command":"get_job_notices","success":true,"data":{"notices":$noticesJson}}\\n' "\$id";;
    *set_hosting*) printf '{"id":"%s","type":"response","command":"set_hosting","success":true,"data":{}}\\n' "\$id"
      printf "%s\\n" '{"type":"job_started","jobId":"j2","sessionId":"sess-1","kind":"command","command":"ls","cwd":"/work/site","spoolPath":"${spool.path}","startedAt":2000}';;
    *deliver_notices*) printf '{"id":"%s","type":"response","command":"deliver_notices","success":true,"data":{"delivered":2}}\\n' "\$id";;
    *terminal_open*) printf '{"id":"%s","type":"response","command":"terminal_open","success":true,"data":{"jobId":"term1","created":true,"cols":120,"rows":30,"spoolPath":"${spool.path}","historyB64":"$historyB64","seq":2}}\\n' "\$id"
      printf "%s\\n" '{"type":"terminal_output","sessionId":"sess-1","jobId":"term1","seq":2,"dataB64":"$repeatB64"}'
      printf "%s\\n" '{"type":"terminal_output","sessionId":"sess-1","jobId":"term1","seq":3,"dataB64":"$liveB64"}';;
    *terminal_write*) printf '{"id":"%s","type":"response","command":"terminal_write","success":true,"data":{}}\\n' "\$id";;
    *terminal_resize*) printf '{"id":"%s","type":"response","command":"terminal_resize","success":true,"data":{}}\\n' "\$id";;
    *get_jobs*) printf '{"id":"%s","type":"response","command":"get_jobs","success":true,"data":{"jobs":[$jobsJson,$userJson]}}\\n' "\$id";;
    *) printf '{"id":"%s","type":"response","success":true,"data":{}}\\n' "\$id";;
  esac
done
''';
      manager = HarnessManager(
        bundleCli: 'unused-cli.js',
        nodePath: 'node',
        agentDir: '${tmp.path}/agent',
        homeDir: '${tmp.path}/home',
        starter: (exe, args, {environment, workingDirectory}) =>
            startSh(['-c', script], environment: environment, workingDirectory: workingDirectory),
      );
      container = ProviderContainer(
        overrides: [
          harnessManagerProvider.overrideWithValue(manager),
          chatsProvider.overrideWith(() => _FakeChats()),
          serveProvider.overrideWith(_IdleServe.new),
          foldersProvider.overrideWith(() => FakeFolders(tmp.path)),
        ],
      );
      addTearDown(() async {
        container.dispose();
        await manager.stop();
        await manager.dispose();
        tmp.deleteSync(recursive: true);
      });
      await manager.start();
    });

    Future<void> until(bool Function() done) async {
      final deadline = DateTime.now().add(const Duration(seconds: 10));
      while (!done()) {
        if (DateTime.now().isAfter(deadline)) fail('condition never became true');
        await Future<void>.delayed(const Duration(milliseconds: 25));
      }
    }

    test('rows come from events, then refresh replaces them from get_jobs', () async {
      final notifier = container.read(jobsProvider.notifier);
      await until(() => container.read(jobsProvider).jobs.containsKey('j1'));
      final fromEvent = container.read(jobsProvider).jobs['j1']!;
      expect(fromEvent.newestLine, 'booting');
      // job_started carries the spool path and the harness's start time.
      expect(fromEvent.spoolPath, spool.path);
      expect(fromEvent.startedAt, 1000);
      await until(() => container.read(jobsProvider).jobs['j1']!.backgrounded);
      expect(container.read(jobsProvider).rows.map((j) => j.jobId), ['j1']);

      await notifier.refresh();
      final row = container.read(jobsProvider).jobs['j1']!;
      expect(row.command, 'sleep 30');
      expect(row.spoolPath, spool.path);
    });

    test('a user ! command at a password prompt is marked waiting but never a row', () async {
      // The harness sends job_password_wait for the user's own foreground
      // `!` commands too; today the app records the waiting flag on the row
      // (surviving refresh via get_jobs) but shows no row/box for it — the
      // `!` input UI is a later chunk's.
      await until(() => container.read(jobsProvider).jobs['u1']?.waiting == true);
      final row = container.read(jobsProvider).jobs['u1']!;
      expect(row.kind, 'user');
      expect(row.backgrounded, isFalse);
      expect(container.read(jobsProvider).rows.map((j) => j.jobId), isNot(contains('u1')));
    });

    test('notices load per chat and mark it pending; a news reply that does not start leaves them waiting', () async {
      final notifier = container.read(jobsProvider.notifier);
      await notifier.fetchNotices('sess-1');
      expect(container.read(jobsProvider).pendingCountFor('sess-1'), 2);

      // The news reply is a chat turn (the chats state starts it); when it does not start, nothing goes.
      await notifier.deliverNotices('sess-1');
      expect(container.read(jobsProvider).pendingCountFor('sess-1'), 2);
      expect(sentLog.readAsStringSync(), isNot(contains('"deliver_notices"')));
    });

    test('output tail is read from the spool with ANSI stripped', () async {
      final notifier = container.read(jobsProvider.notifier);
      await notifier.refresh();
      await notifier.selectJob('j1');
      final text = container.read(jobsProvider).outputFor('j1');
      expect(text, contains('third line'));
      expect(text, contains('second line'));
      expect(text, isNot(contains('\x1b')));
    });

    test('stop sends stop_job for the job', () async {
      final notifier = container.read(jobsProvider.notifier);
      await notifier.refresh();
      await notifier.stopJob('j1');
      expect(sentLog.readAsStringSync(), contains('"stop_job"'));
      expect(sentLog.readAsStringSync(), contains('"j1"'));
    });

    test('terminal: history then live output once each; keys typed go to the chat\'s shell as they are', () async {
      final notifier = container.read(jobsProvider.notifier);
      await notifier.openTerminalForChat('sess-1');
      final term = container.read(jobsProvider).terminalFor('sess-1')!;
      expect(term.jobId, 'term1');
      await until(() => term.terminal.buffer.getText().contains('file.txt'));
      final text = term.terminal.buffer.getText();
      expect('user@pc:~\$ '.allMatches(text).length, 1, reason: 'the output in the history is not added again');
      expect(text, contains('file.txt'));
      // A typed key goes as it is (Enter is the terminal's carriage return), no line of our own around it.
      term.terminal.textInput('l');
      await until(() => sentLog.readAsStringSync().contains('terminal_write'));
      final log = sentLog.readAsStringSync();
      expect(log, contains('"sessionId":"sess-1"'));
      final match = RegExp(r'"dataB64":"([^"]+)"').firstMatch(log);
      expect(utf8.decode(base64Decode(match!.group(1)!)), 'l');
    });

    test('only backgrounded jobs show as rows or marks', () {
      const quick = JobRow(
        jobId: 'q1',
        kind: 'command',
        command: 'ls',
        sessionId: 'sess-1',
        state: 'running',
        startedAt: 1,
      );
      const bg = JobRow(
        jobId: 'b1',
        kind: 'command',
        command: 'sleep 30',
        sessionId: 'sess-1',
        state: 'running',
        startedAt: 2,
        backgrounded: true,
      );
      const quickOnly = JobsState(jobs: {'q1': quick});
      expect(quickOnly.rows, isEmpty);

      const both = JobsState(jobs: {'q1': quick, 'b1': bg});
      expect(both.rows.map((j) => j.jobId), ['b1']);
    });

    test('readTailText reads only the last 64 KB of a 5 MB spool', () async {
      final big = File('${tmp.path}/big.out');
      final sink = big.openWrite();
      var written = 0;
      var line = 0;
      while (written < 5 * 1024 * 1024) {
        final text = 'line-${line.toString().padLeft(6, '0')}-${'x' * 1010}\n';
        sink.write(text);
        written += text.length;
        line++;
      }
      await sink.flush();
      await sink.close();
      final totalLines = line;
      final (text: tail, bytesRead: read) = await readTailText(big.path);
      expect(read, 65536);
      expect(tail.length, lessThanOrEqualTo(65536));
      expect(tail, contains('line-${(totalLines - 1).toString().padLeft(6, '0')}-'));
      expect(tail, isNot(contains('line-000000-')));
    });
  });
}

/// Serve that is not hosting (its real build needs the app's storage).
class _IdleServe extends ServeNotifier {
  @override
  ServeState build() => const ServeState();
}
