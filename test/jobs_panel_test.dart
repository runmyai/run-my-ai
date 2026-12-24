// The Background tasks panel and the finished-notices bar, over a canned
// jobs state. GUI appearance checks are Harin's; these cover behaviour:
// rows, empty state, Stop, and the bar's continue button.
// Run: flutter test test/jobs_panel_test.dart
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:runmyai/state/chats.dart';
import 'package:runmyai/state/jobs.dart';
import 'package:runmyai/state/secrets.dart';
import 'package:runmyai/theme.dart';
import 'package:runmyai/ui/jobs_panel.dart';

class _FakeChats extends ChatsNotifier {
  @override
  ChatsState build() => const ChatsState(openId: 'sess-1');
}

class _FakeSecrets extends SecretsNotifier {
  _FakeSecrets(this._state);

  final SecretsState _state;

  @override
  SecretsState build() => _state;
}

class _FakeJobs extends JobsNotifier {
  _FakeJobs(this._state);
  final JobsState _state;
  final stopped = <String>[];
  final delivered = <String>[];

  @override
  JobsState build() => _state;

  @override
  Future<void> stopJob(String jobId) async => stopped.add(jobId);

  @override
  Future<void> deliverNotices(String sessionId, {bool auto = false}) async => delivered.add(sessionId);
}

Widget _host(JobsNotifier Function() make, {SecretsNotifier Function()? secrets}) {
  return ProviderScope(
    overrides: [
      jobsProvider.overrideWith(make),
      chatsProvider.overrideWith(() => _FakeChats()),
      if (secrets != null) secretsProvider.overrideWith(secrets),
    ],
    child: MaterialApp(
      theme: buildTheme(Brightness.dark),
      home: const Scaffold(
        body: Column(
          children: [
            JobsNoticeBar(),
            SizedBox(height: 400, child: JobsPanel()),
          ],
        ),
      ),
    ),
  );
}

void main() {
  testWidgets('an empty panel says "No background tasks" and the bar stays hidden', (tester) async {
    await tester.pumpWidget(_host(() => _FakeJobs(const JobsState())));
    await tester.pump();
    expect(find.text('No background tasks'), findsOneWidget);
    expect(find.byKey(const Key('jobs-notice-bar')), findsNothing);
  });

  testWidgets('rows show running jobs with Stop; the bar delivers notices', (tester) async {
    late _FakeJobs fake;
    final state = JobsState(
      jobs: {
        'j1': const JobRow(
          jobId: 'j1',
          kind: 'command',
          command: 'sleep 30',
          sessionId: 'sess-1',
          state: 'running',
          startedAt: 0,
          newestLine: 'booting',
          backgrounded: true,
        ),
      },
      noticesBySession: {
        'sess-1': [
          JobNotice(noticeId: 'n1', kind: 'finished', text: 'done one', createdAt: 1),
          JobNotice(noticeId: 'n2', kind: 'finished', text: 'done two', createdAt: 2),
        ],
      },
    );
    await tester.pumpWidget(_host(() => fake = _FakeJobs(state)));
    await tester.pump();

    expect(find.textContaining('sleep 30'), findsOneWidget);
    expect(find.textContaining('booting'), findsWidgets);
    expect(find.byKey(const Key('jobs-notice-bar')), findsOneWidget);
    expect(find.textContaining('2 background tasks finished'), findsOneWidget);

    await tester.tap(find.byKey(const Key('jobs-bar-continue')));
    expect(fake.delivered, ['sess-1']);

    await tester.tap(find.byKey(const Key('stop-j1')));
    expect(fake.stopped, ['j1']);
  });

  testWidgets('a job with a password ask (even unattributed) says so in its row', (tester) async {
    final state = JobsState(
      jobs: {
        'j1': const JobRow(
          jobId: 'j1',
          kind: 'command',
          command: 'git fetch',
          sessionId: 'sess-1',
          state: 'running',
          startedAt: 0,
          waiting: true,
          backgrounded: true,
        ),
      },
    );
    await tester.pumpWidget(
      _host(
        () => _FakeJobs(state),
        secrets: () => _FakeSecrets(
          const SecretsState(
            asksByJob: {
              'j1': PasswordAsk(jobId: 'j1', program: 'git', target: '', promptTail: 'Password:'),
            },
          ),
        ),
      ),
    );
    await tester.pump();
    expect(find.text('A command is waiting for a password.'), findsOneWidget,
        reason: 'an unattributed ask still surfaces on its job row');
  });
}
