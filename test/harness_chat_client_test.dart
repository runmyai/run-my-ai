// The app's harness chat client (lib/harness/harness_chat_client.dart): request/response by id over
// HarnessManager, and a reply stream mapped to today's ReplyEvents. The harness is faked by a shell script
// speaking the RPC shapes (canned responses and a scripted turn), through HarnessManager's starter seam.
// Run: flutter test test/harness_chat_client_test.dart
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:runmyai/backend/backend.dart';
import 'package:runmyai/engine/engine_process.dart';
import 'package:runmyai/harness/harness_chat_client.dart';
import 'package:runmyai/harness/harness_process.dart';

import 'system_paths.dart';

/// The fake harness (test/fixtures/fake_harness.sh): answers the boot ping and the commands the tests send,
/// and plays scripted turns. Each request line is appended to $FAKE_LOG.
final _fakeScript = File('test/fixtures/fake_harness.sh').absolute.path;

Future<({HarnessManager manager, HarnessChatClient client, File log})>
_fake() async {
  final tmp = await Directory.systemTemp.createTemp('runmyai-harness-client-');
  addTearDown(() => tmp.deleteSync(recursive: true));
  final log = File('${tmp.path}/requests.log')..writeAsStringSync('');
  final manager = HarnessManager(
    bundleCli: 'unused-cli.js',
    nodePath: 'node',
    agentDir: '${tmp.path}/agent',
    homeDir: '${tmp.path}/home',
    starter: (exe, args, {environment, workingDirectory}) => startSh(
      [_fakeScript],
      environment: {...?environment, 'FAKE_LOG': log.path},
      workingDirectory: workingDirectory,
    ),
  );
  addTearDown(() async {
    await manager.stop();
    await manager.dispose();
  });
  await manager.start();
  return (manager: manager, client: HarnessChatClient(manager), log: log);
}

void main() {
  group('commands', () {
    test('open_session answers with its session and repaired counts, and is tracked', () async {
      final f = await _fake();
      final result = await f.client.openSession('/chats/Chat/a/chat.jsonl');
      expect(result.sessionId, 'sess-1');
      expect(result.repaired?.droppedLines, 2);
      expect(result.repaired?.synthesizedHeader, isFalse);
      expect(f.client.sessionId, 'sess-1');
      expect(f.log.readAsStringSync(), contains('"type":"open_session"'));
      expect(f.log.readAsStringSync(), contains('/chats/Chat/a/chat.jsonl'));
    });

    test('a failed command throws with the harness error', () async {
      final f = await _fake();
      await expectLater(
        f.client.openSession('badpath'),
        throwsA(
          isA<HarnessCommandException>().having(
            (e) => e.message,
            'message',
            'no such file',
          ),
        ),
      );
    });

  });

  group('a reply turn', () {
    test(
      'pieces, progress, live average and done timings map to ReplyEvents',
      () async {
        final f = await _fake();
        await f.client.openSession('/chats/Chat/a/chat.jsonl');
        final events = await f.client.sendPrompt(message: 'hi').toList();
        expect(
          [for (final e in events.whereType<ReplyThinking>()) e.text].join(),
          'think ',
        );
        expect(
          [for (final e in events.whereType<ReplyText>()) e.text].join(),
          'Hello world',
        );
        // a try again by itself, then its end
        expect([for (final r in events.whereType<ReplyRetry>()) (r.attempt, r.maxAttempts, r.active)], [
          (1, 3, true),
          (0, 0, false),
        ]);
        expect(events.whereType<ReplyProgress>().single.processed, 5);
        expect(events.whereType<ReplyProgress>().single.total, 10);
        expect(events.whereType<ReplyProgress>().single.cached, 2);
        expect(events.whereType<ReplyProgress>().single.millis, 40);
        final speeds = events.whereType<ReplySpeed>().toList();
        expect(speeds.last.average, 20);
        final done = events.whereType<ReplyDone>().single;
        expect(done.timings['predicted_n'], 6);
        expect(done.timings['prompt_n'], 10);
        expect(done.wordMillis, [50.0, 50.0, 50.0, 50.0, 50.0, 50.0]);
        expect(done.finishReason, 'stop');
        expect(events.last, isA<ReplyDone>());
      },
    );

    test('new_session at a path, set/get chat meta, rewind, set_engine', () async {
      final f = await _fake();
      await f.client.newSession(id: 'chat-9', sessionPath: '/chats/Chat/chat-9/chat.jsonl', pcId: 'pc-1');
      final meta = await f.client.setChatMeta({
        'title': 'A chat',
        'pin': 3,
        'bookmark': {'entryId': 'm1', 'value': true},
      });
      expect(meta.title, 'A chat');
      expect(meta.kind.toString(), contains('code'));
      expect(meta.pin, 3);
      expect(meta.sort, 1.5);
      expect(meta.modelFileId, 'model-y');
      expect(meta.contextLength, 64000);
      expect((await f.client.getChatMeta()).pin, 3);
      await f.client.rewind('m4');
      final engine = await f.client.setEngine(
        baseUrl: 'http://127.0.0.1:9',
        conversationId: 'conv-1',
        thinking: true,
        maxOutputTokens: 100,
        vision: true,
      );
      expect(engine.conversationId, 'conv-1');
      expect(engine.models, ['standin-model']);
      final sent = f.log.readAsStringSync();
      expect(sent, contains('"sessionId":"chat-9"'));
      expect(sent, contains('"pcId":"pc-1"'));
      expect(sent, contains('"bookmark":{"entryId":"m1","value":true}'));
      expect(sent, contains('"type":"rewind","entryId":"m4"'));
      expect(sent, contains('"thinking":{"enabled":true}'));
      expect(sent, contains('"maxOutputTokens":100'));
      expect(sent, contains('"vision":true'));
    });

    test('content parts go out verbatim; retry runs a turn like prompt', () async {
      final f = await _fake();
      final events = await f.client
          .sendPrompt(
            message: 'unused when content is given',
            content: [HarnessTextPart('look'), HarnessImagePart('AQID', 'image/png', detail: 'high', maxTokens: 1024)],
          )
          .toList();
      expect(events.whereType<ReplyDone>(), hasLength(1));
      expect([for (final e in await f.client.retry('m9').toList()) e.runtimeType.toString()], contains('ReplyDone'));
      final sent = f.log.readAsStringSync();
      expect(sent, contains('"detail":"high"'));
      expect(sent, contains('"maxTokens":1024'));
      expect(sent, contains('"type":"retry","entryId":"m9"'));
    });

    test('a failed prompt answer is a stream EngineFailure with the harness log tail', () async {
      final f = await _fake();
      await expectLater(
        f.client.sendPrompt(message: 'boom').toList(),
        throwsA(
          isA<EngineFailure>()
              .having((e) => e.message, 'message', contains('engine exploded'))
              .having(
                (e) => e.log.join('\n'),
                'log',
                contains('fake-stderr-marker'),
              ),
        ),
      );
    });

    test('an error reply ends the stream with its error message', () async {
      final f = await _fake();
      await expectLater(
        f.client.sendPrompt(message: 'failturn').toList(),
        throwsA(
          isA<EngineFailure>().having(
            (e) => e.message,
            'message',
            'engine died',
          ),
        ),
      );
    });

    test("a chat that does not fit any more says so in plain words, not the engine's", () async {
      final f = await _fake();
      await expectLater(
        f.client.sendPrompt(message: 'toolongturn').toList(),
        throwsA(isA<EngineFailure>().having((e) => e.message, 'message', contextTooSmallText)),
      );
    });

    test('steer and follow_up send their commands and answer queued', () async {
      final f = await _fake();
      expect(await f.client.steer('change course'), 'queued');
      expect(await f.client.followUp('after this', content: [HarnessTextPart('after this')]), 'queued');
      final sent = f.log.readAsStringSync();
      expect(sent, contains('"type":"steer"'));
      expect(sent, contains('change course'));
      expect(sent, contains('"type":"follow_up"'));
    });

    test('a steered run breaks the stream at the user message and the next reply (cut = interrupted)', () async {
      final f = await _fake();
      final events = await f.client.sendPrompt(message: 'steerturn').toList();
      final breaks = [
        for (final e in events)
          if (e is ReplyUserMessage)
            'user:${e.text}'
          else if (e is ReplyNextMessage)
            'next:${e.interrupted}',
      ];
      expect(breaks, [
        'user:The user sent a new message while you were working: please also add a line.',
        'next:true',
      ]);
      // The two replies' texts stay separate (before / after the break), never joined.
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
      expect(segments, ['Hello. ', '', 'and more']);
      expect(events.last, isA<ReplyDone>());
    });

    test('cancelling the reply subscription sends abort', () async {
      final f = await _fake();
      final seen = <ReplyEvent>[];
      final sub = f.client.sendPrompt(message: 'slowturn').listen(seen.add);
      // The first text piece arrives before the fake pauses.
      while (!seen.any((e) => e is ReplyText)) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      await sub.cancel();
      // The fake is asleep mid-turn and reads the abort only when it wakes.
      var sent = '';
      for (var i = 0; i < 40 && !sent.contains('"type":"abort"'); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
        sent = f.log.readAsStringSync();
      }
      expect(sent, contains('"type":"abort"'));
    });

    test('a slow turn reports a live speed while it grows', () async {
      final f = await _fake();
      final events = await f.client.sendPrompt(message: 'slowturn').toList();
      expect(
        events.whereType<ReplySpeed>().any((s) => s.live != null),
        isTrue,
        reason: 'the per-chunk timings feed LiveSpeed as they arrive',
      );
      expect(events.whereType<ReplyDone>(), hasLength(1));
    });

    test('tool execution events map to ReplyToolStart/Update/End', () async {
      final f = await _fake();
      final events = await f.client.sendPrompt(message: 'toolturn').toList();

      final starts = events.whereType<ReplyToolStart>().toList();
      expect(starts.map((e) => e.callId), ['c1', 'c2']);
      expect(starts.map((e) => e.name), ['read', 'bash']);
      expect(starts.map((e) => e.label), ['Read', 'Run']);
      expect(starts.map((e) => e.argsText), ['notes.txt', 'echo hi']);

      final updates = events.whereType<ReplyToolUpdate>().toList();
      expect(updates.map((e) => e.callId), ['c2', 'c2']);
      expect(updates.map((e) => e.resultText), ['h', 'hi\n']);

      final ends = events.whereType<ReplyToolEnd>().toList();
      expect(ends.map((e) => e.callId), ['c1', 'c2']);
      expect(ends[0].resultText, 'file body');
      expect(ends[0].isError, isFalse);
      expect(ends[0].durationMs, 120);
      expect(ends[1].isError, isTrue);
      expect(ends[1].details?['exitCode'], 1);
      expect([for (final e in events.whereType<ReplyText>()) e.text].join(), 'done');
    });

    test('a message sent into a reply that goes on after a pause reaches the chat', () async {
      final f = await _fake();
      final events = await f.client.resume().toList();
      expect(events.whereType<ReplyUserMessage>().map((e) => e.text), ['mouse and keyboard']);
      expect(events.whereType<ReplyNextMessage>(), hasLength(1));
      expect([for (final e in events.whereType<ReplyText>()) e.text], ['more work. ', 'Got it']);
    });

    test('the parsed event stream carries the turns lines', () async {
      final f = await _fake();
      final seen = <String>[];
      final sub = f.client.events.listen(
        (e) => seen.add(e['type'] as String? ?? ''),
      );
      await f.client.sendPrompt(message: 'hi').toList();
      await sub.cancel();
      expect(
        seen,
        containsAll(<String>['agent_start', 'message_update', 'agent_end']),
      );
    });
  });
}
