// Pause and Resume, and the waiting state: Pause keeps the reply written so far and marks it paused; Resume continues
// it in the same bubble through the harness's `resume`; a new message while paused goes as usual; the chat file is
// read only after the harness answered the abort; the box shows Pause / Resume / Send, and next to Send a small Stop
// that ends the waiting on background tasks the model started; Esc pauses only while a reply is written.
// Run: flutter test test/pause_resume_test.dart
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart' hide EnginePhase;
import 'package:runmyai/backend/backend.dart';
import 'package:runmyai/backend/dummy_backend.dart';
import 'package:runmyai/data/chat_store.dart';
import 'package:runmyai/data/models.dart';
import 'package:runmyai/data/storage.dart';
import 'package:runmyai/state/chats.dart';
import 'package:runmyai/state/jobs.dart';
import 'package:runmyai/state/providers.dart';
import 'package:runmyai/state/today.dart';
import 'package:runmyai/theme.dart';
import 'package:runmyai/ui/shell.dart';
import 'package:runmyai/ui/welcome.dart';

import 'fake_harness_client.dart';

class _Dummy extends DummyBackend {
  @override
  Stream<ReplyEvent> reply({
    required String chatId,
    required ModelFile model,
    required List<ChatMessage> messages,
    required EngineRun run,
    bool thinking = false,
    String? effort,
    int? maxTokens,
  }) => throw StateError('the direct engine reply path must not be used');
}

class _Today extends TodayNotifier {
  @override
  DateTime build() => DateTime(2026, 12, 15);
}

void main() {
  const file = ModelFile(id: 'dummy/test', quantization: 'q', sizeBytes: 1);

  group('the chats state', () {
    late Directory dir;
    late ChatStore store;
    late FakeHarnessClient client;
    late ProviderContainer container;
    Future<void> settle([int ms = 60]) => Future<void>.delayed(Duration(milliseconds: ms));
    ChatsNotifier chats() => container.read(chatsProvider.notifier);
    ChatsState state() => container.read(chatsProvider);

    setUp(() async {
      dir = Directory.systemTemp.createTempSync('runmyai-pause-');
      store = await ChatStore.open(dir);
      client = FakeHarnessClient();
      final storage = Storage(dir)..writeLibrary(const LibraryData(downloaded: {'dummy/test'}, picked: 'dummy/test'));
      container = ProviderContainer(
        overrides: [
          storageProvider.overrideWithValue(storage),
          chatStoreProvider.overrideWithValue(store),
          backendProvider.overrideWithValue(_Dummy()),
          harnessChatClientProvider.overrideWithValue(client),
          foldersProvider.overrideWith(() => FakeFolders(dir.path)),
        ],
      );
      await settle();
    });

    tearDown(() async {
      container.dispose();
      await store.close();
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    });

    Future<StreamController<ReplyEvent>> nextReply(int count) async {
      for (var i = 0; i < 100 && client.replies.length < count; i++) {
        await settle(20);
      }
      expect(client.replies, hasLength(count));
      return client.replies.last;
    }

    Future<void> pausedAfter(String text) async {
      expect(await chats().send('tell me a story', file), isTrue);
      final reply = await nextReply(1);
      reply.add(ReplyText(text));
      await settle();
      chats().pause();
      await settle();
    }

    test('Pause keeps the words written so far, marks the reply paused and offers Resume', () async {
      await pausedAfter('Once upon a time');
      expect(state().replyingId, isNull);
      final last = state().open!.messages.last;
      expect(last.text, 'Once upon a time');
      expect(last.stopped, isTrue);
      expect(state().openPaused, isTrue);
    });

    test('a Pause while the chat is read (no word yet) keeps the reply, paused, and Resume starts it', () async {
      expect(await chats().send('tell me a story', file), isTrue);
      await nextReply(1);
      chats().pause();
      await settle();
      final last = state().open!.messages.last;
      expect(last.role, Role.assistant);
      expect(last.text, isEmpty);
      expect(last.stopped, isTrue);
      expect(state().openPaused, isTrue, reason: 'Resume is offered');

      chats().resume(file);
      final reply = await nextReply(2);
      expect(client.resumes, 1);
      reply.add(const ReplyText('Once upon a time.'));
      await settle();
      expect(state().open!.messages.last.text, 'Once upon a time.');
    });

    test('Resume asks the harness to resume and writes the new words on in the same bubble', () async {
      await pausedAfter('Once upon a time');
      final count = state().open!.messages.length;
      chats().resume(file);
      final reply = await nextReply(2);
      expect(client.resumes, 1);
      expect(client.promptTexts, ['tell me a story'], reason: 'Resume sends no new message');
      expect(state().openPaused, isFalse);
      reply.add(const ReplyText(' there was a fox.'));
      await settle();
      final open = state().open!;
      expect(open.messages, hasLength(count));
      expect(open.messages.last.text, 'Once upon a time there was a fox.');
      expect(open.messages.last.stopped, isFalse);
    });

    test('the reply\'s time counts from its sent message, stops at the Pause and goes on from there on Resume',
        () async {
      expect(await chats().send('tell me a story', file), isTrue);
      final sentAt = state().replyStartedAt;
      expect(sentAt, isNotNull, reason: 'the time starts with the sent message');
      final reply = await nextReply(1);
      reply.add(const ReplyText('Once upon a time'));
      await Future<void>.delayed(const Duration(milliseconds: 300));
      chats().pause();
      await settle();
      expect(state().replyStartedAt, isNull);
      final worked = state().open!.messages.last.stats?.workedMillis;
      expect(worked, isNotNull);
      expect(worked!, greaterThanOrEqualTo(300));

      await Future<void>.delayed(const Duration(milliseconds: 400));   // paused: not counted
      chats().resume(file);
      final resumedAt = state().replyStartedAt!;
      final counted = DateTime.now().difference(resumedAt).inMilliseconds;
      expect(counted, greaterThanOrEqualTo(worked.round()), reason: 'Resume goes on from the time worked');
      expect(counted, lessThan(worked + 300), reason: 'the paused time is not counted');
      await nextReply(2);
    });

    test('loading the model is not counted: the time stands still while it loads', () async {
      expect(await chats().send('tell me a story', file), isTrue);
      final reply = await nextReply(1);
      reply.add(const ReplyLoading('Test model'));
      await settle();
      expect(state().loadingSince, isNotNull);
      await Future<void>.delayed(const Duration(milliseconds: 600)); // loading: not counted
      reply.add(const ReplyLoaded());
      await settle();
      expect(state().loadingSince, isNull);
      reply.add(const ReplyText('Once upon a time'));
      await Future<void>.delayed(const Duration(milliseconds: 200));
      chats().pause();
      await settle();
      final worked = state().open!.messages.last.stats!.workedMillis!;
      expect(worked, greaterThanOrEqualTo(200));
      expect(worked, lessThan(550), reason: 'the 600 ms of loading are left out');
    });

    test('a Pause while the model loads counts nothing of the loading', () async {
      expect(await chats().send('tell me a story', file), isTrue);
      final reply = await nextReply(1);
      reply.add(const ReplyLoading('Test model'));
      await settle();
      await Future<void>.delayed(const Duration(milliseconds: 600));
      chats().pause();
      await settle();
      final worked = state().open!.messages.last.stats?.workedMillis ?? 0;
      expect(worked, lessThan(400), reason: 'only the moment before the loading began');
    });

    test('a new message while paused goes as a normal prompt; the paused reply stays cut where it paused', () async {
      await pausedAfter('Once upon a time');
      expect(await chats().send('something else', file), isTrue);
      await nextReply(2);
      expect(client.resumes, 0);
      expect(client.promptTexts, ['tell me a story', 'something else']);
      final messages = state().open!.messages;
      final paused = messages[messages.length - 3];
      expect(paused.text, 'Once upon a time');
      expect(paused.stopped, isTrue);
      expect(state().openPaused, isFalse);
    });

    test('a reply that ended by itself is not paused', () async {
      expect(await chats().send('hi', file), isTrue);
      final reply = await nextReply(1);
      reply.add(const ReplyText('hello'));
      await reply.close();
      await settle();
      expect(state().open!.messages.last.text, 'hello');
      expect(state().openPaused, isFalse);
    });

    test('after a Pause the chat file is read only once the harness answered the abort', () async {
      final abortAnswer = Completer<void>();
      client.heldOf = () => StreamController<ReplyEvent>(onCancel: () => abortAnswer.future);
      expect(await chats().send('tell me a story', file), isTrue);
      final reply = await nextReply(1);
      reply.add(const ReplyText('Once'));
      await settle();
      final before = client.commands.where((c) => c == 'get_entries').length;
      chats().pause();
      await settle(120);
      expect(client.commands.where((c) => c == 'get_entries').length, before,
          reason: 'the paused message lands in the file when the abort is answered');
      abortAnswer.complete();
      await settle(120);
      expect(client.commands.where((c) => c == 'get_entries').length, greaterThan(before));
    });
  });

  group('the waiting state (jobs)', () {
    late Directory dir;
    late FakeHarnessClient client;
    late ProviderContainer container;
    Future<void> settle([int ms = 40]) => Future<void>.delayed(Duration(milliseconds: ms));

    setUp(() async {
      dir = Directory.systemTemp.createTempSync('runmyai-waiting-');
      client = FakeHarnessClient()
        ..requestAnswers['get_jobs'] = {'jobs': <Object?>[]}
        ..requestAnswers['get_job_notices'] = {'notices': <Object?>[]};
      container = ProviderContainer(
        overrides: [
          storageProvider.overrideWithValue(Storage(dir)),
          harnessChatClientProvider.overrideWithValue(client),
          foldersProvider.overrideWith(() => FakeFolders(dir.path)),
        ],
      );
      container.read(jobsProvider);
      await settle();
    });

    tearDown(() async {
      container.dispose();
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    });

    void startBackgroundJob(String jobId, {String sessionId = 'chat-1', String kind = 'command'}) {
      client.emitEvent({'type': 'job_started', 'jobId': jobId, 'sessionId': sessionId, 'kind': kind, 'command': 'npm run build'});
      client.emitEvent({'type': 'job_backgrounded', 'jobId': jobId, 'sessionId': sessionId});
    }

    test('a running background command the model started wakes it later; Stop ends that, the job keeps running', () async {
      startBackgroundJob('j1');
      await settle();
      expect(container.read(jobsProvider).wakesLater('chat-1'), isTrue);
      expect(container.read(jobsProvider).wakesLater('chat-2'), isFalse);

      client.requestAnswers['end_waiting'] = {
        'jobIds': ['j1'],
      };
      await container.read(jobsProvider.notifier).endWaiting('chat-1');
      expect(client.requests.where((r) => r.type == 'end_waiting').single.fields, {'sessionId': 'chat-1'});
      final state = container.read(jobsProvider);
      expect(state.wakesLater('chat-1'), isFalse);
      expect(state.jobs['j1']!.running, isTrue);
      expect(state.jobs['j1']!.noWake, isTrue);
    });

    test('a finished job, a user terminal or a quick foreground command does not wake', () async {
      client.emitEvent({'type': 'job_started', 'jobId': 'quick', 'sessionId': 'chat-1', 'kind': 'command'});
      startBackgroundJob('term', kind: 'terminal');
      startBackgroundJob('done');
      client.emitEvent({'type': 'job_finished', 'jobId': 'done', 'exitCode': 0});
      await settle();
      expect(container.read(jobsProvider).wakesLater('chat-1'), isFalse);
    });

    test('the noWake mark comes back from get_jobs', () {
      expect(JobRow.fromJson({'jobId': 'j', 'noWake': true})!.noWake, isTrue);
      expect(JobRow.fromJson({'jobId': 'j'})!.noWake, isFalse);
    });
  });

  group('in the app', () {
    late Directory dir;
    late FakeHarnessClient client;
    late ProviderContainer container;

    Future<void> pumpApp(WidgetTester tester) async {
      tester.view.physicalSize = const Size(1600, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final storage = Storage(dir)
        ..writeFirstRun(const {'welcomeShown': true, 'sharingAsked': true, 'storeHintClosed': true, 'firstMessageSent': true})
        ..writeLibrary(const LibraryData(downloaded: {'dummy/test'}, picked: 'dummy/test'));
      final store = (await tester.runAsync(() => ChatStore.open(dir)))!;
      addTearDown(() => tester.runAsync(store.close));
      client = FakeHarnessClient()
        ..requestAnswers['get_jobs'] = {'jobs': <Object?>[]}
        ..requestAnswers['get_job_notices'] = {'notices': <Object?>[]};
      container = ProviderContainer(
        overrides: [
          storageProvider.overrideWithValue(storage),
          chatStoreProvider.overrideWithValue(store),
          backendProvider.overrideWithValue(_Dummy()),
          foldersProvider.overrideWith(() => FakeFolders('${dir.path}/main')),
          todayProvider.overrideWith(_Today.new),
          harnessChatClientProvider.overrideWithValue(client),
        ],
      );
      addTearDown(container.dispose);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(theme: buildTheme(Brightness.light), home: const FirstRunGate(child: Shell())),
        ),
      );
      await wait(tester, 80);
    }

    Future<void> closeApp(WidgetTester tester) async {
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 1));
    }

    setUp(() {
      dir = Directory.systemTemp.createTempSync('runmyai-pause-ui-');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('window_manager'),
        (_) async => false,
      );
    });

    tearDown(() => dir.deleteSync(recursive: true));

    /// Sends one message and has the fake write [text] of its reply, which stays open.
    Future<void> replying(WidgetTester tester, String text) async {
      await tester.runAsync(() async {
        expect(await container.read(chatsProvider.notifier).send('tell me a story', file), isTrue);
      });
      await wait(tester, 150);
      client.replies.last.add(ReplyText(text));
      await wait(tester, 60);
    }

    testWidgets('Pause while replying, then Resume when the box is empty; typing turns it back into Send', (tester) async {
      await pumpApp(tester);
      await replying(tester, 'Once upon a time');
      expect(find.byKey(const Key('pause')), findsOneWidget);
      expect(find.byKey(const Key('send')), findsNothing);

      await tester.tap(find.byKey(const Key('pause')));
      await wait(tester, 120);
      expect(find.byKey(const Key('pause')), findsNothing);
      expect(find.byKey(const Key('resume')), findsOneWidget);
      expect(find.byKey(const Key('send')), findsNothing);

      await tester.enterText(find.byKey(const Key('message-box')), 'something else');
      await tester.pump();
      expect(find.byKey(const Key('resume')), findsNothing);
      expect(find.byKey(const Key('send')), findsOneWidget);
      await tester.enterText(find.byKey(const Key('message-box')), '');
      await tester.pump();
      expect(find.byKey(const Key('resume')), findsOneWidget);

      await tester.tap(find.byKey(const Key('resume')));
      for (var i = 0; i < 40 && client.resumes == 0; i++) {
        await wait(tester, 50);
      }
      expect(client.resumes, 1);
      expect(find.byKey(const Key('pause')), findsOneWidget);
      await closeApp(tester);
    });

    testWidgets('Esc pauses only while a reply is written', (tester) async {
      await pumpApp(tester);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await wait(tester, 60);
      expect(client.replies, isEmpty);

      await replying(tester, 'Once');
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await wait(tester, 120);
      expect(container.read(chatsProvider).replyingId, isNull);
      expect(container.read(chatsProvider).openPaused, isTrue);
      await closeApp(tester);
    });
  });
}

Future<void> wait(WidgetTester tester, int ms) async {
  await tester.runAsync(() => Future<void>.delayed(Duration(milliseconds: ms)));
  await tester.pump();
}
