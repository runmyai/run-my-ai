// The keys, the queue, the limits, new devices and the list behind the front door, with a clock of the test's own.
// Run: flutter test test/serve_net/gate_test.dart
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:runmyai/serve_net/gate.dart';

ServeKey key(String id, {KeyPriority priority = KeyPriority.normal}) =>
    ServeKey(id: id, name: id, key: 'secret-$id', priority: priority);

Future<void> microtasks() => Future<void>.delayed(Duration.zero);

void main() {
  var now = DateTime(2026, 12, 6, 10);
  late ServeGate gate;

  setUp(() {
    now = DateTime(2026, 12, 6, 10);
    gate = ServeGate(now: () => now, approvalWait: const Duration(milliseconds: 200));
  });

  ServeKey keyOf(String id) => gate.keys.firstWhere((k) => k.id == id);

  /// The host's Allow, as the app does it: the device is kept with the key.
  void allow(String id, String address) {
    gate.setKeys([
      for (final k in gate.keys) k.id == id ? k.copyWith(allowed: [...k.allowed, address]) : k,
    ]);
    gate.decide(id, address, ApprovalChoice.allow);
  }

  group('the queue', () {
    test("High before Normal before Low; keys of one level take turns; a key's own requests in order", () async {
      gate.setKeys([key('a', priority: KeyPriority.high), key('b'), key('c'), key('d', priority: KeyPriority.low)]);
      final order = <String>[];
      final tickets = <String, Ticket>{};
      void enter(String name) {
        final t = tickets[name] = gate.enter(keyOf(name[0]), '10.0.0.${name.codeUnitAt(0)}');
        t.turn.then((refused) {
          if (refused == null) order.add(name);
        });
      }

      enter('b0'); // nothing runs: it goes at once
      for (final name in ['d1', 'c1', 'c2', 'b1', 'b2', 'a1', 'a2']) {
        enter(name);
      }
      await microtasks();
      expect(order, ['b0'], reason: 'one request at a time');
      for (var i = 0; i < 7; i++) {
        gate.finish(tickets[order.last]!);
        await microtasks();
      }
      expect(order, ['b0', 'a1', 'a2', 'c1', 'b1', 'c2', 'b2', 'd1']);
    });

    test('a caller that leaves while waiting is taken out; one that leaves while running lets the next go', () async {
      gate.setKeys([key('a'), key('b')]);
      final running = gate.enter(keyOf('a'), '10.0.0.1');
      final left = gate.enter(keyOf('a'), '10.0.0.1');
      final next = gate.enter(keyOf('b'), '10.0.0.2');
      gate.seen('10.0.0.1', keyOf('a'));
      expect(gate.callers.single.waiting, 1);
      gate.finish(left);
      expect(await left.turn, isNull);
      expect(gate.callers.single.waiting, 0);
      var started = false;
      next.turn.then((_) => started = true);
      await microtasks();
      expect(started, isFalse);
      gate.finish(running); // the running caller left
      await microtasks();
      expect(started, isTrue);
      gate.finish(left); // twice is nothing
    });

    test('a priority changed while requests wait counts at once', () async {
      gate.setKeys([key('a'), key('b')]);
      final first = gate.enter(keyOf('a'), 'x');
      gate.enter(keyOf('a'), 'x');
      final b = gate.enter(keyOf('b'), 'y');
      gate.setKeys([key('a'), key('b', priority: KeyPriority.high)]);
      var bStarted = false;
      b.turn.then((_) => bStarted = true);
      gate.finish(first);
      await microtasks();
      expect(bStarted, isTrue);
    });

    test('a key switched off, replaced or deleted: its waiting requests are turned away at once, a running one '
        'finishes', () async {
      gate.setKeys([key('a'), key('b'), key('c')]);
      final running = gate.enter(keyOf('a'), 'x');
      final a = gate.enter(keyOf('a'), 'x');
      final b = gate.enter(keyOf('b'), 'y');
      final c = gate.enter(keyOf('c'), 'z');
      gate.setKeys([keyOf('a').copyWith(on: false), keyOf('b').copyWith(key: generateApiKey())]);
      expect((await a.turn)!.message, 'This key is switched off by the host.');
      expect(((await b.turn)!.status, (await b.turn)!.message), (401, 'Invalid API key'));
      expect((await c.turn)!.status, 401);
      expect(await running.turn, isNull, reason: 'it was running already');
      expect(gate.enter(keyOf('b'), 'y').turn, completion(isNull), reason: 'the new key works');
      gate.finish(running);
    });

    test('Stop hosting turns away what waits and empties the list', () async {
      gate.setKeys([key('a')]);
      gate.seen('x', keyOf('a'));
      gate.enter(keyOf('a'), 'x');
      final waiting = gate.enter(keyOf('a'), 'x');
      gate.endSession();
      expect((await waiting.turn)!.status, 503);
      expect(gate.callers, isEmpty);
      expect(gate.enter(keyOf('a'), 'x').turn, completion(isNull), reason: 'the next hosting starts empty');
    });
  });

  group('limits', () {
    test('none by default', () async {
      gate.setKeys([key('a')]);
      for (var i = 0; i < 50; i++) {
        final t = gate.enter(keyOf('a'), 'x');
        expect(await t.turn, isNull);
        gate.finish(t, 1000000);
      }
    });

    test('requests per hour: a 429 that says when one fits again', () async {
      gate.setKeys([key('a').copyWith(perHour: () => 2)]);
      for (var i = 0; i < 2; i++) {
        final t = gate.enter(keyOf('a'), 'x');
        expect(await t.turn, isNull);
        gate.finish(t);
        now = now.add(const Duration(minutes: 10));
      }
      final refused = (await gate.enter(keyOf('a'), 'x').turn)!;
      expect((refused.status, refused.code, refused.type), (429, 'rate_limit_exceeded', 'rate_limit_error'));
      expect(refused.retryAfter, const Duration(minutes: 40), reason: 'the first one leaves the hour then');
      expect(refused.message, 'Limit reached: this key may send 2 requests per hour. Try again in 40 minutes.');
      now = now.add(const Duration(minutes: 40));
      expect(await gate.enter(keyOf('a'), 'x').turn, isNull);
    });

    test('tokens per day: counted from finished replies, checked again at its turn, free again at midnight', () async {
      gate.setKeys([key('a').copyWith(tokensPerDay: () => 100)]);
      final first = gate.enter(keyOf('a'), 'x');
      final second = gate.enter(keyOf('a'), 'x'); // waits while the first runs
      expect(await first.turn, isNull);
      gate.finish(first, 120);
      expect(gate.tokensToday('a'), 120);
      final refused = (await second.turn)!;
      expect(refused.status, 429);
      expect(refused.retryAfter, const Duration(hours: 14), reason: 'until midnight');
      expect(refused.message, 'Limit reached: this key may use 100 tokens per day. Try again in 14 hours.');
      expect((await gate.enter(keyOf('a'), 'x').turn)!.status, 429);
      now = DateTime(2026, 12, 7, 0, 0, 1);
      expect(gate.tokensToday('a'), 0);
      expect(await gate.enter(keyOf('a'), 'x').turn, isNull);
    });

    test('waiting requests at once', () async {
      gate.setKeys([key('a').copyWith(waiting: () => 1), key('b')]);
      final running = gate.enter(keyOf('b'), 'y');
      gate.enter(keyOf('a'), 'x');
      final refused = (await gate.enter(keyOf('a'), 'x').turn)!;
      expect((refused.status, refused.retryAfter), (429, const Duration(seconds: 5)));
      expect(
        refused.message,
        'Limit reached: this key may have 1 request waiting at once. Try again when one has started.',
      );
      gate.finish(running);
      await microtasks();
      expect(gate.enter(keyOf('a'), 'x').turn, doesNotComplete, reason: 'its first one runs now, so this one may wait');
    });

    test('a limit set while hosting counts at once, and counts what came before', () async {
      gate.setKeys([key('a')]);
      for (var i = 0; i < 3; i++) {
        final t = gate.enter(keyOf('a'), 'x');
        await t.turn;
        gate.finish(t);
      }
      gate.setKeys([key('a').copyWith(perHour: () => 3)]);
      expect((await gate.enter(keyOf('a'), 'x').turn)!.status, 429);
    });
  });

  group('new devices', () {
    test('Allow: nothing is asked', () async {
      gate.setKeys([key('a')]);
      expect(await gate.approve(keyOf('a'), '1.2.3.4'), isNull);
      expect(gate.approvals, isEmpty);
    });

    test(
      'Ask me: held until Allow; requests from the same address share one card; Allow is kept with the key',
      () async {
        gate.setKeys([key('a').copyWith(newDevices: NewDevices.ask)]);
        final first = gate.approve(keyOf('a'), '1.2.3.4');
        final second = gate.approve(keyOf('a'), '1.2.3.4');
        expect(gate.approvals, [(keyId: 'a', address: '1.2.3.4', since: now)]);
        allow('a', '1.2.3.4');
        expect(await first, isNull);
        expect(await second, isNull);
        expect(gate.approvals, isEmpty);
        expect(await gate.approve(keyOf('a'), '1.2.3.4'), isNull, reason: 'not asked again');
        gate.endSession();
        expect(await gate.approve(keyOf('a'), '1.2.3.4'), isNull, reason: 'nor after hosting stopped');
        expect(gate.approvals, isEmpty);
      },
    );

    test("Don't allow: a 403 that says so, asked again the next time; the third within ten minutes blocks the device "
        'for an hour, which the host sees and can undo', () async {
      gate.setKeys([key('a').copyWith(newDevices: NewDevices.ask)]);
      Future<Refusal?> refuse(String address) {
        final asked = gate.approve(keyOf('a'), address);
        expect(gate.approvals.map((a) => a.address), contains(address), reason: 'the host is asked');
        gate.decide('a', address, ApprovalChoice.refuse);
        return asked;
      }

      final r = (await refuse('1.2.3.4'))!;
      expect((r.status, r.message, r.type), (403, 'Not approved by the host. Try again.', 'permission_error'));
      now = now.add(const Duration(minutes: 4));
      await refuse('1.2.3.4');
      expect(gate.blocked, isEmpty);
      // The third within ten minutes of the first: blocked for an hour, turned away without a question.
      now = now.add(const Duration(minutes: 4));
      await refuse('1.2.3.4');
      final until = now.add(const Duration(hours: 1));
      expect(gate.blocked, {'a|1.2.3.4': until});
      now = now.add(const Duration(minutes: 59));
      final b = (await gate.approve(keyOf('a'), '1.2.3.4'))!;
      expect((b.status, b.message, b.code), (403, 'Blocked by the host. Try again later.', 'blocked'));
      expect(gate.approvals, isEmpty);
      // Another device with the same key is asked about as usual.
      await refuse('5.6.7.8');
      // The hour is over: no longer blocked, the host is asked again.
      now = now.add(const Duration(minutes: 2));
      expect(gate.blocked, isEmpty);
      final again = gate.approve(keyOf('a'), '1.2.3.4');
      expect(gate.approvals.map((a) => a.address), ['1.2.3.4']);
      allow('a', '1.2.3.4');
      expect(await again, isNull);
      // Refusals more than ten minutes apart never add up.
      for (var i = 0; i < 6; i++) {
        await refuse('7.7.7.7');
        now = now.add(const Duration(minutes: 6));
      }
      expect(gate.blocked, isEmpty);
      // Unblock: the device may ask again at once, with a clean count.
      for (var i = 0; i < 3; i++) {
        await refuse('8.8.8.8');
      }
      expect(gate.blocked.keys, ['a|8.8.8.8']);
      gate.unblock('a', '8.8.8.8');
      expect(gate.blocked, isEmpty);
      await refuse('8.8.8.8');
      expect(gate.blocked, isEmpty, reason: 'one refusal after Unblock does not block again');
      // Stop hosting forgets who was blocked.
      for (var i = 0; i < 3; i++) {
        await refuse('9.9.9.9');
      }
      expect((await gate.approve(keyOf('a'), '9.9.9.9'))!.code, 'blocked');
      gate.endSession();
      gate.approve(keyOf('a'), '9.9.9.9');
      expect(gate.approvals.map((a) => a.address), ['9.9.9.9']);
    });

    test('no answer in time: a 403, and the host is asked again the next time', () async {
      gate.setKeys([key('a').copyWith(newDevices: NewDevices.ask)]);
      final clock = Stopwatch()..start();
      expect((await gate.approve(keyOf('a'), '1.2.3.4'))!.status, 403);
      expect(clock.elapsedMilliseconds, greaterThanOrEqualTo(190), reason: 'it waited for an answer');
      expect(gate.approvals, isEmpty);
      gate.approve(keyOf('a'), '1.2.3.4');
      expect(gate.approvals, hasLength(1));
    });

    test('any number of new devices wait for their answer', () async {
      gate.setKeys([key('a').copyWith(newDevices: NewDevices.ask)]);
      final waiting = [for (var i = 0; i < 10; i++) gate.approve(keyOf('a'), '10.0.0.$i')];
      expect(gate.approvals, hasLength(10));
      for (var i = 0; i < 10; i++) {
        allow('a', '10.0.0.$i');
      }
      expect(await Future.wait(waiting), everyElement(isNull));
    });

    test('a device kept in the key is let in; switching the key to Allow lets waiting devices in; a key switched off '
        'meanwhile is said', () async {
      gate.setKeys([key('a').copyWith(newDevices: NewDevices.ask), key('b').copyWith(newDevices: NewDevices.ask)]);
      final always = gate.approve(keyOf('a'), '1.1.1.1');
      final byMode = gate.approve(keyOf('a'), '2.2.2.2');
      final off = gate.approve(keyOf('b'), '3.3.3.3');
      gate.setKeys([
        keyOf('a').copyWith(allowed: ['1.1.1.1']),
        keyOf('b'),
      ]);
      expect(await always, isNull);
      expect(gate.approvals.map((a) => a.address), ['2.2.2.2', '3.3.3.3']);
      gate.setKeys([keyOf('a').copyWith(newDevices: NewDevices.allow), keyOf('b').copyWith(on: false)]);
      expect(await byMode, isNull);
      expect((await off)!.message, 'This key is switched off by the host.');
      expect(await gate.approve(keyOf('a'), '1.1.1.1'), isNull);
    });
  });

  test(
    "the list: address, key, last seen, today's requests, running or waiting; bounded; a new day starts at 0",
    () async {
      gate = ServeGate(now: () => now, maxCallers: 3);
      gate.setKeys([key('a'), key('b')]);
      gate.seen('10.0.0.1', keyOf('a'));
      final running = gate.enter(keyOf('a'), '10.0.0.1');
      now = now.add(const Duration(minutes: 1));
      gate.seen('10.0.0.2', keyOf('b'));
      gate.enter(keyOf('b'), '10.0.0.2');
      gate.enter(keyOf('b'), '10.0.0.2');
      expect(gate.callers, [
        (address: '10.0.0.2', keyId: 'b', lastSeen: now, requestsToday: 2, running: false, waiting: 2),
        (
          address: '10.0.0.1',
          keyId: 'a',
          lastSeen: now.subtract(const Duration(minutes: 1)),
          requestsToday: 1,
          running: true,
          waiting: 0,
        ),
      ]);
      gate.finish(running);
      for (final a in ['10.0.0.3', '10.0.0.4']) {
        gate.seen(a, keyOf('a'));
      }
      expect(gate.callers.map((c) => c.address), ['10.0.0.4', '10.0.0.3', '10.0.0.2'], reason: 'the oldest goes');
      now = DateTime(2026, 12, 7, 9);
      expect(gate.callers.firstWhere((c) => c.address == '10.0.0.2').requestsToday, 0);
    },
  );

  test('keys are saved and read back; a broken one is left out', () {
    final k = ServeKey.create('Ana').copyWith(
      priority: KeyPriority.low,
      newDevices: NewDevices.ask,
      perHour: () => 10,
      tokensPerDay: () => 500000,
      waiting: () => 2,
      longestReply: () => 800,
      on: false,
      allowed: ['10.0.0.2', '2001:db8:1:2::/64'],
    );
    expect(ServeKey.fromJson(jsonDecode(jsonEncode(k.toJson())))!.toJson(), k.toJson());
    expect(ServeKey.fromJson({'id': 'x', 'name': 'n', 'key': 'a b'}), isNull);
    expect(ServeKey.fromJson('nope'), isNull);
    final plain = ServeKey.fromJson({'id': 'x', 'name': 'n', 'key': 'abc'})!;
    expect(
      (plain.on, plain.priority, plain.newDevices, plain.hasLimits),
      (true, KeyPriority.normal, NewDevices.allow, false),
    );
  });

  group('the reply tokens counted from what the engine reports', () {
    const timings =
        '"timings":{"cache_n":20,"prompt_n":10,"prompt_ms":50.1,"prompt_per_token_ms":5.01,"prompt_per_second":199.6,'
        '"predicted_n":12,"predicted_ms":300.2,"predicted_per_token_ms":27.29,"predicted_per_second":36.6}';
    String chunk(String delta, {String finish = 'null', String extra = ''}) =>
        'data: {"choices":[{"finish_reason":$finish,"index":0,"delta":$delta}],"created":1765000000,'
        '"id":"chatcmpl-abc","model":"ling-3.0-flash","system_fingerprint":"b7300-0ac1a7f",'
        '"object":"chat.completion.chunk"$extra}\n\n';

    int count(String contentType, String reply, {int piece = 7, int promptBytes = 0}) {
      final bytes = utf8.encode(reply);
      final tokens = ReplyTokens(contentType, promptBytes: promptBytes);
      for (var i = 0; i < bytes.length; i += piece) {
        tokens.add(bytes.sublist(i, i + piece > bytes.length ? bytes.length : i + piece));
      }
      return tokens.total;
    }

    test('a JSON reply: prompt (cached ones too) and reply tokens', () {
      const reply =
          '{"choices":[{"finish_reason":"stop","index":0,"message":{"role":"assistant","content":"Hello!"}}],'
          '"created":1765000000,"model":"ling-3.0-flash","system_fingerprint":"b7300-0ac1a7f",'
          '"object":"chat.completion","usage":{"completion_tokens":12,"prompt_tokens":30,"total_tokens":42,'
          '"prompt_tokens_details":{"cached_tokens":20}},"id":"chatcmpl-abc",$timings}';
      expect(count('application/json; charset=utf-8', reply), 42);
      expect(count('application/json', reply.replaceAll(',$timings', '')), 42, reason: 'usage alone');
    });

    test('nothing reported: counted by size, about four bytes a token, so a limit cannot be got around', () {
      const list = '{"object":"list","data":[{"id":"ling-3.0-flash"}]}';
      expect(count('application/json', list), list.length ~/ 4);
      expect(count('application/json', 'not json', promptBytes: 4000), 1000 + 2);
      // A JSON reply too long to read for its report.
      final long = '{"content":"${'x' * (ReplyTokens.maxRead + 100)}","timings":{"prompt_n":1,"predicted_n":1}}';
      expect(count('application/json', long, piece: 1 << 20), long.length ~/ 4);
    });

    test('several prompts in one request: each reports its own, they are added up', () {
      const two =
          '[{"index":0,"content":"a","timings":{"cache_n":0,"prompt_n":10,"predicted_n":5}},'
          '{"index":1,"content":"b","timings":{"cache_n":2,"prompt_n":20,"predicted_n":7}}]';
      expect(count('application/json', two), 15 + 29);
      final stream = StringBuffer()
        ..write('data: {"index":0,"content":"a","timings":{"prompt_n":10,"predicted_n":1}}\n\n')
        ..write('data: {"index":1,"content":"b","timings":{"prompt_n":20,"predicted_n":1}}\n\n')
        ..write('data: {"index":0,"content":"","stop":true,"timings":{"prompt_n":10,"predicted_n":5}}\n\n')
        ..write('data: {"index":1,"content":"","stop":true,"timings":{"prompt_n":20,"predicted_n":7}}\n\n');
      expect(count('text/event-stream', '$stream'), 15 + 27);
    });

    test('a streamed reply: the totals of its last event, in pieces of any size', () {
      final reply = StringBuffer()
        ..write(chunk('{"role":"assistant","content":null}'))
        ..write(chunk('{"content":"Hel"}'))
        ..write(chunk('{"content":"lo"}'))
        ..write(chunk('{}', finish: '"stop"', extra: ',$timings'))
        ..write('data: [DONE]\n\n');
      for (final piece in [1, 7, 100, 100000]) {
        expect(count('text/event-stream', '$reply', piece: piece), 42, reason: 'pieces of $piece');
      }
      final withUsage = StringBuffer()
        ..write(chunk('{"content":"Hi"}'))
        ..write(chunk('{}', finish: '"stop"'))
        ..write(
          'data: {"choices":[],"created":1765000000,"id":"chatcmpl-abc","model":"ling-3.0-flash",'
          '"object":"chat.completion.chunk","usage":{"completion_tokens":2,"prompt_tokens":9,"total_tokens":11,'
          '"prompt_tokens_details":{"cached_tokens":0}},'
          '"timings":{"cache_n":0,"prompt_n":9,"predicted_n":2}}\r\n\r\n',
        )
        ..write('data: [DONE]\r\n\r\n');
      expect(count('text/event-stream', '$withUsage'), 11);
    });

    test('the Messages and Responses APIs', () {
      const messages =
          'event: message_start\ndata: {"type":"message_start","message":{"id":"msg_1","type":"message",'
          '"role":"assistant","content":[],"model":"ling","usage":{"cache_read_input_tokens":4,"input_tokens":16,'
          '"output_tokens":0}}}\n\n'
          'event: content_block_delta\ndata: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta",'
          '"text":"Hi"}}\n\n'
          'event: message_delta\ndata: {"type":"message_delta","delta":{"stop_reason":"end_turn"},'
          '"usage":{"output_tokens":5}}\n\n'
          'event: message_stop\ndata: {"type":"message_stop"}\n\n';
      expect(count('text/event-stream', messages), 25);
      const responses =
          'event: response.completed\ndata: {"type":"response.completed","response":{"id":"resp_1",'
          '"status":"completed","usage":{"input_tokens":30,"output_tokens":7,"total_tokens":37}}}\n\n';
      expect(count('text/event-stream', responses), 37);
    });

    test('a stream cut short before its totals counts its reply pieces', () {
      final cut = '${chunk('{"content":"a"}')}${chunk('{"content":"b"}')}${chunk('{"content":"c"}')}data: {"choi';
      expect(count('text/event-stream', cut), 3);
      expect(count('text/event-stream', cut, promptBytes: 400), 103, reason: 'and its prompt by size');
    });
  });

  group('the longest reply', () {
    Map<String, dynamic>? capped(Map<String, Object?> body, [String path = '/v1/chat/completions']) {
      final out = capReply(utf8.encode(jsonEncode(body)), 100, path);
      return out == null ? null : jsonDecode(utf8.decode(out)) as Map<String, dynamic>;
    }

    test('more than the limit, none, or no limit asked: brought down to it', () {
      expect(capped({'max_tokens': 5000, 'messages': []}), {'max_tokens': 100, 'messages': []});
      expect(capped({'max_completion_tokens': 101}), {'max_completion_tokens': 100});
      expect(capped({'n_predict': -1}), {'n_predict': 100});
      expect(capped({'max_tokens': null}), {'max_tokens': 100});
      expect(capped({'max_output_tokens': 4096}, '/v1/responses'), {'max_output_tokens': 100});
      expect(capped({'n_predict': 50, 'max_tokens': 9000}), {'n_predict': 50, 'max_tokens': 100});
    });

    test('nothing asked: the limit is added where the reply is written', () {
      expect(capped({'messages': []}), {'messages': [], 'max_tokens': 100});
      expect(capped({'prompt': 'a'}, '/v1/completions'), {'prompt': 'a', 'max_tokens': 100});
      expect(capped({'messages': []}, '/v1/messages'), {'messages': [], 'max_tokens': 100});
      expect(capped({'input': 'a'}, '/v1/responses'), {'input': 'a', 'max_output_tokens': 100});
      expect(capped({'input': 'a'}, '/v1/embeddings'), isNull);
    });

    test('within the limit, or not a JSON object: unchanged', () {
      expect(capped({'max_tokens': 100}), isNull);
      expect(capped({'max_tokens': 0}), isNull);
      expect(capReply(utf8.encode('[1,2]'), 100, '/v1/chat/completions'), isNull);
      expect(capReply(utf8.encode('{"max_tokens": 9'), 100, '/v1/chat/completions'), isNull);
    });
  });
}
