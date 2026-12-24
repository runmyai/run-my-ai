// The front door against input no honest program sends: broken and half requests, tricks with lengths and paths,
// floods, callers that leave at any moment. Whatever comes in, the engine must only ever see whole, allowed requests,
// and the door must keep answering afterwards.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:runmyai/serve_net/front_door.dart';
import 'package:runmyai/serve_net/gate.dart';

const engineKey = 'engine-key-123';
const userKey = 'user-key-456';
final loopback = InternetAddress.loopbackIPv4;

/// A stand-in engine that keeps every request exactly as it arrived (the raw bytes), so a request slipped in behind
/// another one would show. It answers each whole request it can read with a small JSON reply; `?as=slow` streams
/// until the caller leaves.
class RawEngine {
  late ServerSocket server;

  /// The head (request line and headers) and body of every request, in arrival order.
  final seen = <({String head, List<int> body})>[];
  var connections = 0, open = 0;

  /// Streamed replies still being written (their caller has not been seen leaving).
  var streams = 0;

  int get port => server.port;

  Future<void> start() async {
    server = await ServerSocket.bind(loopback, 0);
    server.listen((socket) {
      connections++;
      open++;
      unawaited(socket.done.catchError((_) {})); // a write after the door dropped the connection is no test failure
      final buffer = <int>[];
      var streaming = false;
      socket.listen(
        (bytes) {
          buffer.addAll(bytes);
          while (!streaming) {
            final end = _headEnd(buffer);
            if (end < 0) return;
            final head = latin1.decode(buffer.sublist(0, end));
            final length = int.parse(
              RegExp(r'^content-length:\s*(\d+)', caseSensitive: false, multiLine: true).firstMatch(head)?[1] ?? '0',
            );
            if (buffer.length < end + 4 + length) return;
            final body = buffer.sublist(end + 4, end + 4 + length);
            buffer.removeRange(0, end + 4 + length);
            seen.add((head: head, body: body));
            if (head.startsWith('POST /v1/completions?as=slow')) {
              streaming = true;
              streams++;
              socket.write('HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\ntransfer-encoding: chunked\r\n\r\n');
              Timer.periodic(const Duration(milliseconds: 20), (t) {
                try {
                  socket.write('9\r\ndata: x\n\n\r\n');
                } catch (_) {
                  t.cancel();
                }
              });
            } else if (head.startsWith('POST /v1/completions?as=flood')) {
              // A reply written faster than a caller that does not read can take.
              streaming = true;
              streams++;
              socket.write('HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\ntransfer-encoding: chunked\r\n\r\n');
              final piece = 'data: ${'x' * 65000}\n\n';
              Timer.periodic(const Duration(milliseconds: 5), (t) {
                if (!streaming) return t.cancel();
                try {
                  socket.write('${piece.length.toRadixString(16)}\r\n$piece\r\n');
                } catch (_) {
                  t.cancel();
                }
              });
            } else {
              const reply = '{"ok":true}';
              socket.write(
                'HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: ${reply.length}\r\n\r\n$reply',
              );
            }
          }
        },
        onDone: () {
          open--;
          if (streaming) streams--;
          streaming = false;
          socket.destroy();
        },
        onError: (_) {
          open--;
          if (streaming) streams--;
          streaming = false;
          socket.destroy();
        },
      );
    });
  }

  static int _headEnd(List<int> b) {
    for (var i = 0; i + 3 < b.length; i++) {
      if (b[i] == 13 && b[i + 1] == 10 && b[i + 2] == 13 && b[i + 3] == 10) return i;
    }
    return -1;
  }
}

/// Sends [text] as it is on a new connection and gives back everything the door answered until it closed the
/// connection or [wait] passed.
Future<String> raw(int port, String text, {Duration wait = const Duration(seconds: 2), List<int>? bytes}) async {
  final socket = await Socket.connect(loopback, port);
  final got = <int>[];
  final done = Completer<void>();
  socket.listen(got.addAll, onDone: done.complete, onError: (_) => done.isCompleted ? null : done.complete());
  socket.add(bytes ?? latin1.encode(text));
  await socket.flush().catchError((_) {});
  await done.future.timeout(wait, onTimeout: () {});
  socket.destroy();
  return latin1.decode(got);
}

Future<int> get(int port, {String path = '/v1/models', String key = userKey}) async {
  final client = HttpClient();
  try {
    final req = await client.getUrl(Uri.parse('http://127.0.0.1:$port$path'));
    req.headers.set('authorization', 'Bearer $key');
    final res = await req.close();
    await res.drain<void>();
    return res.statusCode;
  } finally {
    client.close(force: true);
  }
}

void main() {
  late RawEngine engine;
  late ServeGate gate;
  late FrontDoor door;
  int port() => door.ports.first;

  setUp(() async {
    engine = RawEngine();
    await engine.start();
    gate = ServeGate()..setKeys([const ServeKey(id: 'main', name: 'Main', key: userKey)]);
    door = await FrontDoor.start(
      enginePort: engine.port,
      engineKey: engineKey,
      gate: gate,
      listen: [(address: loopback, port: 0)],
      idle: const Duration(milliseconds: 300),
      writeLimit: const Duration(milliseconds: 600),
      bodyLimit: const Duration(milliseconds: 400),
    );
  });

  tearDown(() async {
    await door.stop();
    await engine.server.close();
  });

  /// Every request the engine got was a whole one for an allowed path, with the engine's key and never the user's.
  void expectOnlyAllowed() {
    for (final r in engine.seen) {
      final line = r.head.split('\r\n').first;
      expect(line, matches(RegExp(r'^(GET|POST|DELETE|HEAD) /v1/\S* HTTP/1\.1$')), reason: line);
      expect(line, isNot(contains('..')), reason: line);
      expect(r.head.toLowerCase(), contains('authorization: bearer $engineKey'));
      expect(r.head, isNot(contains(userKey)));
    }
  }

  test('paths that try to leave /v1 never reach the engine', () async {
    const tricks = [
      '/props',
      '/slots',
      '//v1/../slots',
      '/v1/../slots',
      '/v1/./../slots',
      '/v1/%2e%2e/slots',
      '/v1/%2E%2E/slots',
      '/v1/..%2fslots',
      '/v1/..%5cslots',
      '/v1/..;/slots',
      '/v1/models/../../slots',
      '/V1/models',
      '/v1',
      '/v1%2fmodels',
      '/%76%31/../slots',
      '/v1/a%00/../slots',
      '/cors-proxy?url=http://example.com',
      '/tools',
      '/cache-disk/clear',
      '/metrics',
      'http://127.0.0.1/slots',
      'http://evil.example/v1/../slots',
      '*',
    ];
    for (final t in tricks) {
      await raw(port(), 'GET $t HTTP/1.1\r\nhost: x\r\nauthorization: Bearer $userKey\r\nconnection: close\r\n\r\n');
    }
    for (final r in engine.seen) {
      final line = r.head.split('\r\n').first;
      // Nothing but the API's own pages gets through.
      expect(line, 'GET /v1/models HTTP/1.1', reason: line);
    }
    expect(await get(port()), 200, reason: 'the door still answers');
  });

  test('length tricks: the engine gets one whole request or none, never a second one hidden in a body', () async {
    const smuggled = 'GET /slots HTTP/1.1\r\nhost: x\r\n\r\n';
    final auth = 'authorization: Bearer $userKey\r\n';
    final tricks = [
      // a body longer than its declared length (the rest would be a second request)
      'POST /v1/embeddings HTTP/1.1\r\nhost: x\r\n${auth}content-length: 4\r\n\r\nabcd$smuggled',
      // both a length and chunked
      'POST /v1/embeddings HTTP/1.1\r\nhost: x\r\n${auth}content-length: 4\r\ntransfer-encoding: chunked\r\n\r\n'
          '0\r\n\r\n$smuggled',
      // chunked hidden behind odd spelling
      'POST /v1/embeddings HTTP/1.1\r\nhost: x\r\n${auth}transfer-encoding: xchunked\r\ncontent-length: 4\r\n\r\nabcd$smuggled',
      'POST /v1/embeddings HTTP/1.1\r\nhost: x\r\n${auth}transfer-encoding:\tchunked\r\n\r\n4\r\nabcd\r\n0\r\n\r\n$smuggled',
      // two different lengths
      'POST /v1/embeddings HTTP/1.1\r\nhost: x\r\n${auth}content-length: 4\r\ncontent-length: 40\r\n\r\nabcd$smuggled',
      // a negative and a nonsense length
      'POST /v1/embeddings HTTP/1.1\r\nhost: x\r\n${auth}content-length: -1\r\n\r\n$smuggled',
      'POST /v1/embeddings HTTP/1.1\r\nhost: x\r\n${auth}content-length: 4abc\r\n\r\nabcd$smuggled',
      // a bare line feed head, and a header with a space before the colon
      'POST /v1/embeddings HTTP/1.1\nhost: x\n${auth.trim()}\ncontent-length: 4\n\nabcd$smuggled',
      'POST /v1/embeddings HTTP/1.1\r\nhost: x\r\n${auth}content-length : 4\r\n\r\nabcd$smuggled',
      // headers that would end the engine's own request early
      'POST /v1/embeddings HTTP/1.1\r\nhost: x\r\n${auth}x-a: b\rGET /slots HTTP/1.1\r\ncontent-length: 0\r\n\r\n',
    ];
    for (final t in tricks) {
      await raw(port(), t, wait: const Duration(milliseconds: 700));
    }
    expectOnlyAllowed();
    for (final r in engine.seen) {
      expect(utf8.decode(r.body, allowMalformed: true), isNot(contains('/slots')), reason: r.head.split('\r\n').first);
      expect(r.head, isNot(contains('/slots')));
    }
    expect(await get(port()), 200, reason: 'the door still answers');
  });

  test('garbage, half requests and oversized heads do no harm', () async {
    final random = Random(7);
    await raw(port(), '', bytes: [for (var i = 0; i < 4000; i++) random.nextInt(256)]);
    await raw(port(), '\x16\x03\x01\x02\x00\x01\x00\x01\xfc\x03\x03'); // the start of a TLS handshake on the plain door
    await raw(port(), 'GET /v1/models HTTP/1.1\r\nhost: x\r\nauthorization: Bearer $userKey\r\n'); // never finished
    await raw(port(), 'GET /v1/models HTTP/9.9\r\n\r\n');
    await raw(port(), 'GET /v1/models\r\n\r\n');
    await raw(port(), 'BREW /v1/models HTTP/1.1\r\nhost: x\r\nauthorization: Bearer $userKey\r\n\r\n');
    await raw(port(), 'GET /v1/${'a' * 200000} HTTP/1.1\r\nhost: x\r\n\r\n');
    await raw(port(), 'GET /v1/models HTTP/1.1\r\nhost: x\r\nx-big: ${'b' * 2000000}\r\n\r\n');
    await raw(port(), 'GET /v1/models HTTP/1.1\r\n${[for (var i = 0; i < 5000; i++) 'x-$i: 1\r\n'].join()}\r\n');
    await raw(port(), 'GET /v1/models HTTP/1.1\r\nhost: x\r\nauthorization: Bearer ${'k' * 300000}\r\n\r\n');
    expectOnlyAllowed();
    expect(await get(port()), 200, reason: 'the door still answers');
  });

  test('keys: only the exact key passes, however it is dressed up', () async {
    Future<String> status(String headers) async => (await raw(
      port(),
      'GET /v1/models HTTP/1.1\r\nhost: x\r\n${headers}connection: close\r\n\r\n',
    )).split('\r\n').first;
    final wrong = [
      '',
      'authorization: Bearer\r\n',
      'authorization: Bearer \r\n',
      'authorization: Basic $userKey\r\n',
      'authorization: $userKey\r\n',
      'authorization: Bearer ${userKey}x\r\n',
      'authorization: Bearer ${userKey.substring(1)}\r\n',
      'authorization: Bearer ${userKey.toUpperCase()}\r\n',
      'authorization: Bearer $userKey$userKey\r\n',
      'authorization: Bearer $userKey,other\r\n',
      'authorization: Bearer wrong\r\nauthorization: Bearer $userKey\r\n',
      'x-api-key: wrong\r\nx-api-key: $userKey\r\n',
      'authorization: Bearer wrong\r\nx-api-key: $userKey\r\n', // the named header decides, a second way does not rescue it
      'proxy-authorization: Bearer $userKey\r\n',
      'cookie: authorization=Bearer $userKey\r\n',
    ];
    for (final h in wrong) {
      final s = await status(h);
      expect(s, anyOf(contains(' 401 '), contains(' 429 '), contains(' 400 ')), reason: h);
    }
    expect(engine.seen, isEmpty, reason: 'nothing with a wrong key reached the engine');
    // The right key, in the forms programs really send, passes even now (wrong ones from the same address wait).
    expect(await status('authorization: Bearer $userKey\r\n'), contains(' 200 '));
    expect(await status('authorization: bearer $userKey\r\n'), contains(' 200 '));
    expect(await status('Authorization:   Bearer   $userKey  \r\n'), contains(' 200 '));
    expect(await status('x-api-key: $userKey\r\n'), contains(' 200 '));
    expectOnlyAllowed();
  });

  test('a flood from one address is turned away at once and leaves nothing behind', () async {
    // Far more at once than one caller may have: each is answered or dropped quickly, none hangs.
    final results = await Future.wait([
      for (var i = 0; i < 120; i++)
        get(port(), path: '/v1/models').then((s) => s, onError: (_) => -1).timeout(const Duration(seconds: 15)),
    ]);
    expect(results.where((s) => s == 200), isNotEmpty);
    expect(results.every((s) => s == 200 || s == 503 || s == -1), isTrue, reason: '$results');
    // Afterwards everything has been given back: a full round of requests passes again, one after another.
    await Future<void>.delayed(const Duration(milliseconds: 800));
    for (var i = 0; i < FrontDoor.maxOpenPerCaller + 4; i++) {
      expect(await get(port()), 200, reason: 'request $i after the flood');
    }
    expectOnlyAllowed();
  });

  test('the https door: wrong and half handshakes are dropped and give their place back', () async {
    final dir = await Directory.systemTemp.createTemp('front_door_hostile');
    addTearDown(() => dir.delete(recursive: true));
    final made = await Process.run('openssl', [
      'req', '-x509', '-newkey', 'ec', '-pkeyopt', 'ec_paramgen_curve:P-256', '-nodes', '-days', '1', //
      '-subj', '/CN=127.0.0.1', '-addext', 'subjectAltName=IP:127.0.0.1',
      '-keyout', '${dir.path}/key.pem', '-out', '${dir.path}/cert.pem',
    ]);
    expect(made.exitCode, 0, reason: '${made.stderr}');
    final secure = await FrontDoor.start(
      enginePort: engine.port,
      engineKey: engineKey,
      gate: gate,
      listen: [(address: loopback, port: 0)],
      tls: SecurityContext()
        ..useCertificateChain('${dir.path}/cert.pem')
        ..usePrivateKey('${dir.path}/key.pem'),
      // (long enough to open every connection below on a busy PC)
      handshake: const Duration(milliseconds: 1500),
      idle: const Duration(milliseconds: 300),
      writeLimit: const Duration(milliseconds: 600),
      linger: const Duration(milliseconds: 500),
    );
    addTearDown(secure.stop);
    final p = secure.ports.first;
    Future<int> https() async {
      final client = HttpClient(context: SecurityContext()..setTrustedCertificates('${dir.path}/cert.pem'));
      try {
        final req = await client.getUrl(Uri.parse('https://127.0.0.1:$p/v1/models'));
        req.headers.set('authorization', 'Bearer $userKey');
        final res = await req.close().timeout(const Duration(seconds: 5));
        await res.drain<void>();
        return res.statusCode;
      } finally {
        client.close(force: true);
      }
    }

    expect(await https(), 200);
    // Plain http, garbage and a cut-off handshake sent to the https door, more often than one caller may have
    // connections open: each is dropped and its place comes back.
    final random = Random(3);
    for (var i = 0; i < FrontDoor.maxOpenPerCaller + 8; i++) {
      final answer = await raw(
        p,
        '',
        bytes: switch (i % 3) {
          0 => latin1.encode('GET /v1/models HTTP/1.1\r\nhost: x\r\n\r\n'),
          1 => [for (var n = 0; n < 600; n++) random.nextInt(256)],
          _ => [0x16, 0x03, 0x01, 0x02, 0x00, 0x01, 0x00, 0x01, 0xfc, 0x03, 0x03], // a handshake that stops early
        },
        wait: const Duration(milliseconds: 150),
      );
      expect(answer, isNot(contains('"ok"')), reason: 'nothing is served without a finished handshake');
    }
    expect(await https(), 200, reason: 'the places came back');
    // Handshakes begun and then left unfinished: each is closed by the door when its time is up (1.5 s here), however
    // long its caller holds on, so they cannot pile up and the places are free again.
    final held = <Socket>[];
    var closedByDoor = 0;
    for (var i = 0; i < FrontDoor.maxOpenPerCaller; i++) {
      final socket = await Socket.connect(loopback, p);
      socket.listen((_) {}, onDone: () => closedByDoor++, onError: (_) => closedByDoor++);
      socket.add([0x16, 0x03, 0x01, 0x02, 0x00, 0x01, 0x00, 0x01, 0xfc, 0x03, 0x03]);
      await socket.flush().catchError((_) {});
      held.add(socket);
    }
    await expectLater(https(), throwsA(anything), reason: 'every place is taken while they are within their time');
    await Future<void>.delayed(const Duration(milliseconds: 2000));
    expect(closedByDoor, held.length, reason: 'the door closed every unfinished handshake itself');
    expect(await https(), 200, reason: 'and the places are free');
    for (final socket in held) {
      socket.destroy();
    }
    // A connection that says nothing at all gets the same.
    final silent = await Socket.connect(loopback, p);
    final gone = Completer<void>();
    silent.listen((_) {}, onDone: gone.complete, onError: (_) => gone.isCompleted ? null : gone.complete());
    await gone.future.timeout(const Duration(seconds: 4));
    silent.destroy();
    // Over https too, a caller that takes nothing of its reply is dropped: the engine's request ends, and the
    // connection itself is closed for good a moment later although its last bytes could never be sent.
    for (var i = 0; secure.openConnections != 0; i++) {
      if (i > 100) fail('connections from before are still open');
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    final deaf = await SecureSocket.connect(loopback, p, onBadCertificate: (_) => true);
    const body = '{"stream":true}';
    deaf.write(
      'POST /v1/completions?as=flood HTTP/1.1\r\nhost: x\r\nauthorization: Bearer $userKey\r\n'
      'content-length: ${body.length}\r\n\r\n$body',
    );
    await deaf.flush();
    for (var i = 0; engine.streams == 0; i++) {
      if (i > 100) fail('the reply never started');
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    for (var i = 0; engine.streams != 0 || secure.openConnections != 0; i++) {
      if (i > 300) fail('still held: engine streams ${engine.streams}, connections ${secure.openConnections}');
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(await https(), 200);
    deaf.destroy();
    expectOnlyAllowed();
  }, skip: Process.runSync('which', ['openssl']).exitCode == 0 ? false : 'openssl is not installed');

  test('callers leaving at any moment never leave the queue stuck', () async {
    final random = Random(11);
    // Requests that use the model (one at a time), each dropped by its caller at a random moment: before the head is
    // complete, while waiting its turn, or in the middle of a streamed reply.
    final sockets = <Socket>[];
    for (var i = 0; i < 40; i++) {
      final socket = await Socket.connect(loopback, port()).then<Socket?>((s) => s, onError: (_) => null);
      if (socket == null) continue; // over the open-connections cap: dropped at once, as meant
      socket.listen((_) {}, onError: (_) {});
      const body = '{"stream":true}';
      final whole =
          'POST /v1/completions?as=slow HTTP/1.1\r\nhost: x\r\nauthorization: Bearer $userKey\r\n'
          'content-type: application/json\r\ncontent-length: ${body.length}\r\n\r\n$body';
      socket.write(i % 5 == 0 ? whole.substring(0, 20 + random.nextInt(whole.length - 20)) : whole);
      await socket.flush().catchError((_) {});
      sockets.add(socket);
      Timer(Duration(milliseconds: random.nextInt(400)), socket.destroy);
    }
    await Future<void>.delayed(const Duration(milliseconds: 1500));
    // Everyone is gone: the next request that uses the model gets its turn at once and the engine holds nothing open.
    final client = HttpClient();
    try {
      final req = await client.postUrl(Uri.parse('http://127.0.0.1:${port()}/v1/embeddings'));
      req.headers.set('authorization', 'Bearer $userKey');
      req.write('{}');
      final res = await req.close().timeout(const Duration(seconds: 5));
      await res.drain<void>();
      expect(res.statusCode, 200);
    } finally {
      client.close(force: true);
    }
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(engine.streams, 0, reason: 'no engine request is left running for a caller that left');
    expect(gate.callers.every((c) => !c.running && c.waiting == 0), isTrue);
    expectOnlyAllowed();
  });

  test('a caller that stops reading its reply is dropped, and the model is free for the next one', () async {
    // It asks for a reply and never reads a byte of it (an app that was closed, a phone gone to sleep).
    final deaf = await Socket.connect(loopback, port());
    const body = '{"stream":true}';
    deaf.write(
      'POST /v1/completions?as=flood HTTP/1.1\r\nhost: x\r\nauthorization: Bearer $userKey\r\n'
      'content-length: ${body.length}\r\n\r\n$body',
    );
    await deaf.flush();
    for (var i = 0; engine.streams == 0; i++) {
      if (i > 100) fail('the reply never started');
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    // The door gives it its time limit (600 ms here) and then ends the engine's request.
    for (var i = 0; engine.streams != 0; i++) {
      if (i > 300) fail('the engine is still writing for a caller that reads nothing');
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    final client = HttpClient();
    try {
      final req = await client.postUrl(Uri.parse('http://127.0.0.1:${port()}/v1/embeddings'));
      req.headers.set('authorization', 'Bearer $userKey');
      req.write('{}');
      final res = await req.close().timeout(const Duration(seconds: 5));
      await res.drain<void>();
      expect(res.statusCode, 200, reason: 'the next request gets its turn');
    } finally {
      client.close(force: true);
      deaf.destroy();
    }
    expect(gate.callers.every((c) => !c.running && c.waiting == 0), isTrue);
  });

  test('a request whose body trickles in is given up on, and one that never reads its refusal holds nothing', () async {
    final answer = await raw(
      port(),
      'POST /v1/embeddings HTTP/1.1\r\nhost: x\r\nauthorization: Bearer $userKey\r\ncontent-length: 1000\r\n\r\n{"a":',
      wait: const Duration(seconds: 3),
    );
    expect(answer, startsWith('HTTP/1.1 408 '));
    expect(answer, contains('took too long'));
    expect(engine.seen, isEmpty);
    // Refusals nobody reads: the door closes each connection itself.
    final sockets = <Socket>[];
    for (var i = 0; i < FrontDoor.maxOpenPerCaller; i++) {
      final socket = await Socket.connect(loopback, port());
      socket.write('GET /v1/models HTTP/1.1\r\nhost: x\r\nauthorization: Bearer wrong\r\n\r\n');
      await socket.flush();
      sockets.add(socket); // never read
    }
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(await get(port()), 200, reason: 'their places are free again');
    for (final socket in sockets) {
      socket.destroy();
    }
  });
}
