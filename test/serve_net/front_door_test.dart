import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter_test/flutter_test.dart';
import 'package:runmyai/data/models.dart';
import 'package:runmyai/serve_net/acme.dart' show tlsAlpnContext;
import 'package:runmyai/serve_net/front_door.dart';
import 'package:runmyai/serve_net/gate.dart';
import 'package:runmyai/serve_net/router_doors.dart' show Network;

import 'fake_net.dart' show makeTestCertificate;

const engineKey = 'engine-key-123';
const userKey = 'user-key-456';
final loopback = InternetAddress.loopbackIPv4;

/// A stand-in for llama-server: it refuses calls without the engine's key, echoes what it was sent, and streams.
class FakeEngine {
  late HttpServer server;
  final seen = <Map<String, Object?>>[];
  final headers = <HttpHeaders>[];

  /// Completes when the front door closed the connection of a request with `?as=silent`.
  final engineDropped = Completer<void>();

  Future<void> start() async {
    server = await HttpServer.bind(loopback, 0);
    server.listen((req) async {
      final res = req.response;
      final body = await utf8.decoder.bind(req).join();
      headers.add(req.headers);
      seen.add({
        'auth': req.headers.value('authorization'),
        'x-api-key': req.headers.value('x-api-key'),
        'host': req.headers.value('host'),
        'method': req.method,
        'uri': req.uri.toString(),
        'body': body,
      });
      if (req.headers.value('authorization') != 'Bearer $engineKey') {
        res.statusCode = 401;
        return res.close();
      }
      // What the stand-in does is asked with ?as=..., on a real page of the API (the door passes no others).
      switch (req.uri.queryParameters['as'] ?? req.uri.path) {
        case 'stream':
          res.bufferOutput = false;
          res.headers.contentType = ContentType('text', 'event-stream');
          for (var i = 0; i < 3; i++) {
            res.write('data: $i\n\n');
            await res.flush();
            await Future<void>.delayed(const Duration(milliseconds: 400));
          }
          res.write('data: [DONE]\n\n');
          return res.close();
        case '/v1/chat/completions':
          // As llama-server answers: the totals in `usage` and `timings`, or in a stream's last event.
          if (body.contains('"stream":true')) {
            res.headers.contentType = ContentType('text', 'event-stream');
            res.write(streamReply);
          } else {
            res.headers.contentType = ContentType.json;
            res.write(jsonReply);
          }
          return res.close();
        case 'big':
          // A reply larger than the connection holds: written at once, taken only as fast as the door reads.
          res.headers.contentType = ContentType('application', 'octet-stream');
          res.add(Uint8List(int.parse(req.uri.queryParameters['mb']!) << 20));
          return res.close();
        case 'die':
          // The engine ends before it answers anything.
          (await res.detachSocket(writeHeaders: false)).destroy();
          return;
        case 'fail':
          res.statusCode = 400;
          res.headers.contentType = ContentType.json;
          res.write('{"error":{"code":400,"message":"bad request here","type":"invalid_request_error"}}');
          return res.close();
        case 'silent':
          // Takes the connection over (as a real server notices a closed connection), sends one piece if asked, then
          // stays silent until the front door drops it.
          final socket = await res.detachSocket(writeHeaders: false);
          socket.listen(
            (_) {},
            onDone: () {
              if (!engineDropped.isCompleted) engineDropped.complete();
            },
          );
          if (req.uri.queryParameters['first'] == '1') {
            socket.write('HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\ntransfer-encoding: chunked\r\n\r\n');
            socket.write('9\r\ndata: x\n\n\r\n');
          }
        default:
          res.headers.contentType = ContentType.json;
          res.write(jsonEncode({'ok': true, 'body': body}));
          return res.close();
      }
    });
  }
}

const jsonReply =
    '{"choices":[{"finish_reason":"stop","index":0,"message":{"role":"assistant","content":"Hello!"}}],'
    '"created":1765000000,"model":"ling-3.0-flash","object":"chat.completion","usage":{"completion_tokens":12,'
    '"prompt_tokens":30,"total_tokens":42,"prompt_tokens_details":{"cached_tokens":20}},"id":"chatcmpl-abc",'
    '"timings":{"cache_n":20,"prompt_n":10,"prompt_ms":50.1,"predicted_n":12,"predicted_ms":300.2}}';
const streamReply =
    'data: {"choices":[{"finish_reason":null,"index":0,"delta":{"content":"Hi"}}],"object":"chat.completion.chunk"}\n\n'
    'data: {"choices":[{"finish_reason":"stop","index":0,"delta":{}}],"object":"chat.completion.chunk",'
    '"timings":{"cache_n":0,"prompt_n":25,"predicted_n":3}}\n\n'
    'data: [DONE]\n\n';

/// One call through the front door: the status, the body and the headers.
Future<(int, String, HttpHeaders)> call(
  int port, {
  String path = '/v1/embeddings',
  String method = 'POST',
  String? bearer = userKey,
  Map<String, String> headers = const {},
  String body = '{"a":1}',
  HttpClient? client,
  String scheme = 'http',
}) async {
  final c = client ?? HttpClient();
  try {
    final req = await c.openUrl(method, Uri.parse('$scheme://127.0.0.1:$port$path'));
    if (bearer != null) req.headers.set('authorization', 'Bearer $bearer');
    headers.forEach(req.headers.set);
    if (method != 'GET') req.write(body);
    final res = await req.close();
    return (res.statusCode, await utf8.decoder.bind(res).join(), res.headers);
  } finally {
    if (client == null) c.close(force: true);
  }
}

/// A gate with one key, [key].
ServeGate oneKey([String key = userKey]) => ServeGate()..setKeys([ServeKey(id: 'main', name: 'Main', key: key)]);

void main() {
  late FakeEngine engine;
  late ServeGate gate;
  late FrontDoor door;
  int port() => door.ports.first;

  setUp(() async {
    engine = FakeEngine();
    await engine.start();
    gate = oneKey();
    door = await FrontDoor.start(
      enginePort: engine.server.port,
      engineKey: engineKey,
      gate: gate,
      listen: [(address: loopback, port: 0)],
    );
  });

  tearDown(() async {
    await door.stop();
    await engine.server.close(force: true);
  });

  test('the right key passes; the engine sees its own key, never the user key', () async {
    final (status, body, _) = await call(port(), path: '/v1/embeddings?x=1&y=%2F', headers: {'x-api-key': userKey});
    expect(status, 200);
    expect(jsonDecode(body), {'ok': true, 'body': '{"a":1}'});
    final seen = engine.seen.single;
    expect(seen['auth'], 'Bearer $engineKey');
    expect(seen['x-api-key'], isNull);
    expect(seen['host'], '127.0.0.1:${engine.server.port}');
    expect(seen['uri'], '/v1/embeddings?x=1&y=%2F');
    expect(door.passed, 1);
  });

  test('a key sent twice counts as no key', () async {
    final c = HttpClient();
    final req = await c.getUrl(Uri.parse('http://127.0.0.1:${port()}/v1/models'));
    req.headers.add('authorization', 'Bearer $userKey');
    req.headers.add('authorization', 'Bearer $userKey');
    final res = await req.close();
    await res.drain<void>();
    c.close(force: true);
    expect(res.statusCode, 401);
  });

  test(
    'x-api-key or api-key alone is accepted, and never reaches the engine; sent twice it counts as no key',
    () async {
      for (final name in ['x-api-key', 'api-key']) {
        final (status, _, _) = await call(port(), bearer: null, headers: {name: userKey});
        expect(status, 200, reason: name);
        expect(engine.headers.last.value(name), isNull, reason: name);
      }
      final c = HttpClient();
      final req = await c.getUrl(Uri.parse('http://127.0.0.1:${port()}/v1/models'));
      req.headers.add('api-key', userKey);
      req.headers.add('api-key', userKey);
      final res = await req.close();
      await res.drain<void>();
      c.close(force: true);
      expect(res.statusCode, 401);
    },
  );

  test('a wrong or missing key gets 401, then 429 while it waits, then is checked again; the right key always '
      'passes', () async {
    final (s1, b1, _) = await call(port(), bearer: 'nope');
    expect(s1, 401);
    expect(jsonDecode(b1), {
      'error': {'message': 'Invalid API key', 'type': 'invalid_request_error'},
    });
    final (s2, _, h2) = await call(port(), bearer: null);
    expect(s2, 429);
    expect(h2.value('retry-after'), '1');
    // The right key from the same address is not held up by someone else's wrong ones, and does not end their wait.
    final (s3, _, _) = await call(port());
    expect(s3, 200);
    final (s3b, _, _) = await call(port(), bearer: 'nope');
    expect(s3b, 429);
    await Future<void>.delayed(const Duration(milliseconds: 1100));
    final (s4, _, _) = await call(port(), bearer: null);
    expect(s4, 401);
    expect(engine.seen, hasLength(1));
    expect(door.wrongKeys, 2);
  });

  test('on this PC every path of the engine passes (with the key), as programs on this PC always reached it', () async {
    final local = await FrontDoor.start(
      enginePort: engine.server.port,
      engineKey: engineKey,
      gate: gate,
      listen: [(address: loopback, port: 0)],
      local: true,
    );
    try {
      expect((await call(local.ports.first, path: '/props', method: 'GET')).$1, 200);
      expect((await call(local.ports.first, path: '/completion')).$1, 200);
      expect((await call(local.ports.first, path: '/completion', bearer: 'nope')).$1, 401);
      expect(engine.seen.map((s) => s['uri']), ['/props', '/completion']);
    } finally {
      await local.stop();
    }
  });

  test('health is answered by the door itself, without a key and without the engine', () async {
    for (final path in ['/health', '/v1/health']) {
      final (status, body, _) = await call(port(), path: path, method: 'GET', bearer: null);
      expect(status, 200, reason: path);
      expect(jsonDecode(body), {'status': 'ok'});
    }
    door.loading = true;
    final (status, body, _) = await call(port(), path: '/v1/health', method: 'GET', bearer: null);
    expect(status, 503);
    expect(body, contains('Loading model'));
    expect(engine.seen, isEmpty);
    expect(door.wrongKeys, 0);
  });

  test('a browser\'s question before a call from a web page is answered by the door: the key\'s header is allowed by '
      'name, and a page may call this PC', () async {
    final (status, _, h) = await call(
      port(),
      path: '/v1/chat/completions',
      method: 'OPTIONS',
      bearer: null,
      headers: {
        'origin': 'https://app.example',
        'access-control-request-method': 'POST',
        'access-control-request-headers': 'authorization,content-type',
        'access-control-request-private-network': 'true',
      },
    );
    expect(status, 204);
    expect(h.value('access-control-allow-origin'), 'https://app.example');
    expect(h.value('access-control-allow-headers'), 'authorization,content-type');
    expect(h.value('access-control-allow-methods'), contains('POST'));
    expect(h.value('access-control-allow-private-network'), 'true');
    // Without the browser naming its headers, the key's header is still named (never a bare *).
    final (_, _, plain) = await call(port(), method: 'OPTIONS', bearer: null, headers: {'origin': 'https://a.example'});
    expect(plain.value('access-control-allow-headers'), contains('Authorization'));
    expect(plain.value('access-control-allow-headers'), contains(', api-key'));
    expect(plain.value('access-control-allow-private-network'), isNull);
    expect(engine.seen, isEmpty, reason: 'nothing without a key reaches the engine');
    // The door's own refusals can be read by the page too.
    final (s401, _, h401) = await call(port(), bearer: 'nope', headers: {'origin': 'https://app.example'});
    expect(s401, 401);
    expect(h401.value('access-control-allow-origin'), 'https://app.example');
    gate.setKeys([const ServeKey(id: 'main', name: 'Main', key: userKey, on: true, perHour: 1)]);
    expect((await call(port(), headers: {'origin': 'https://app.example'})).$1, 200);
    final (s429, _, h429) = await call(port(), headers: {'origin': 'https://app.example'});
    expect(s429, 429);
    expect(h429.value('access-control-allow-origin'), 'https://app.example');
  });

  test('connections are counted until they close: many in a row pass, too many at once are dropped, and an idle '
      'one gives its place back', () async {
    final quick = await FrontDoor.start(
      enginePort: engine.server.port,
      engineKey: engineKey,
      gate: gate,
      listen: [(address: loopback, port: 0)],
      idle: const Duration(milliseconds: 300),
    );
    try {
      final p = quick.ports.first;
      // Far more in a row than may be open at once: each one's place comes back.
      for (var i = 0; i < FrontDoor.maxOpenPerCaller * 2; i++) {
        expect(
          (await call(p, path: '/v1/models', method: 'GET')).$1,
          200,
          reason: 'request $i',
        );
      }
      // All places taken by connections that say nothing: the next one is dropped at once.
      final silent = [for (var i = 0; i < FrontDoor.maxOpenPerCaller; i++) await Socket.connect(loopback, p)];
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await expectLater(call(p, path: '/v1/models', method: 'GET'), throwsA(anything));
      // Left idle they are closed by the door, and their places are free again.
      await Future<void>.delayed(const Duration(milliseconds: 1200));
      expect((await call(p, path: '/v1/models', method: 'GET')).$1, 200);
      for (final s in silent) {
        s.destroy();
      }
    } finally {
      await quick.stop();
    }
  });

  test("only the API's own pages are passed on", () async {
    for (final path in [
      '/props',
      '/v1',
      '/v1/../props',
      '/v1/%2e%2e/props',
      '/v1/a%2F..%2Fprops',
      '/',
      // under /v1, yet not for other devices: a reply followed or steered by its conversation's name, and anything
      // the list does not name (a page a newer engine might add)
      '/v1/stream',
      '/v1/streams/lookup',
      '/v1/chat/completions/control',
      '/v1/slots',
      '/v1/models/x',
      '/v1/models//',
    ]) {
      for (final method in ['GET', 'POST', 'DELETE']) {
        final (status, body, _) = await call(port(), path: path, method: method);
        expect(status, 404, reason: '$method $path');
        expect(jsonDecode(body)['error']['message'], 'Not found');
      }
    }
    expect(engine.seen, isEmpty);
  });

  test('other ways of asking than the API uses are turned away', () async {
    for (final method in ['PUT', 'PATCH', 'TRACE', 'CONNECT', 'PROPFIND']) {
      final (status, _, _) = await call(port(), path: '/v1/models', method: method);
      expect(status, 405, reason: method);
    }
    expect(engine.seen, isEmpty);
  });

  test("a conversation's name is not passed on from other devices", () async {
    await call(port(), headers: {'x-conversation-id': 'someone-elses', 'x-other': 'kept'});
    expect(engine.headers.last.value('x-conversation-id'), isNull);
    expect(engine.headers.last.value('x-other'), 'kept');
  });

  test('a linked image is fetched by the door and reaches the engine inside the request; a link into this PC or the '
      'home network is refused and never opened', () async {
    String chat(String url) => jsonEncode({
      'messages': [
        {
          'role': 'user',
          'content': [
            {
              'type': 'image_url',
              'image_url': {'url': url},
            },
          ],
        },
      ],
    });
    // Something only this PC can reach.
    final inside = await HttpServer.bind(loopback, 0);
    var opened = 0;
    inside.listen((req) {
      opened++;
      req.response.close();
    });
    addTearDown(() => inside.close(force: true));
    // The door as it runs: only the public internet is fetched from.
    for (final url in ['http://127.0.0.1:${inside.port}/admin', 'http://[::1]:${inside.port}/', 'file:///etc/passwd']) {
      final (status, answer, _) = await call(port(), path: '/v1/chat/completions', body: chat(url));
      expect(status, 400, reason: url);
      expect(jsonDecode(answer)['error']['code'], 'media_link_refused');
    }
    expect(opened, 0);
    expect(engine.seen, isEmpty);

    // With a stand-in for the internet: the file is put into the request.
    final fetching = await FrontDoor.start(
      enginePort: engine.server.port,
      engineKey: engineKey,
      gate: gate,
      listen: [(address: loopback, port: 0)],
      fetchMedia: (link, {hold}) async => (bytes: Uint8List.fromList([1, 2, 3]), type: 'image/png'),
    );
    addTearDown(fetching.stop);
    expect(
      (await call(fetching.ports.first, path: '/v1/chat/completions', body: chat('https://example.com/a.png'))).$1,
      200,
    );
    expect(engine.seen.single['body'], chat('data:image/png;base64,AQID'));
    // Sent in the request itself: passed on as it came.
    final own = chat('data:image/png;base64,iVBORw0KGgo=');
    expect((await call(fetching.ports.first, path: '/v1/chat/completions', body: own)).$1, 200);
    expect(engine.seen.last['body'], own);
  });

  test('a streamed reply arrives piece by piece', () async {
    final c = HttpClient();
    final req = await c.postUrl(Uri.parse('http://127.0.0.1:${port()}/v1/completions?as=stream'));
    req.headers.set('authorization', 'Bearer $userKey');
    req.write('{}');
    final res = await req.close();
    expect(res.headers.contentType?.mimeType, 'text/event-stream');
    final clock = Stopwatch()..start();
    final arrived = <(String, int)>[];
    await for (final piece in utf8.decoder.bind(res)) {
      arrived.add((piece, clock.elapsedMilliseconds));
    }
    c.close();
    expect(arrived.map((a) => a.$1).join(), 'data: 0\n\ndata: 1\n\ndata: 2\n\ndata: [DONE]\n\n');
    // The engine waits 400 ms between pieces: the first ones must not wait for the end.
    final firstData = arrived.firstWhere((a) => a.$1.contains('data: 1'));
    expect(arrived.last.$2 - firstData.$2, greaterThan(300));
  });

  for (final first in [true, false]) {
    test('a caller that leaves ends the engine request (${first ? 'after the first piece' : 'before any reply'})', () async {
      final socket = await Socket.connect(loopback, port());
      socket.write(
        'POST /v1/completions?as=silent&first=${first ? 1 : 0} HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer $userKey\r\n',
      );
      socket.write('Content-Length: 2\r\n\r\n{}');
      final got = StringBuffer();
      final sub = socket.listen((bytes) => got.write(utf8.decode(bytes)));
      if (first) {
        while (!got.toString().contains('data: x')) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
      } else {
        while (engine.seen.isEmpty) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
      }
      expect(engine.engineDropped.isCompleted, isFalse);
      await sub.cancel();
      socket.destroy();
      await engine.engineDropped.future.timeout(const Duration(seconds: 5));
    });
  }

  test('a new user key works at once and the old one stops', () async {
    gate.setKeys([const ServeKey(id: 'main', name: 'Main', key: 'new-key')]);
    expect((await call(port(), bearer: 'new-key')).$1, 200);
    expect((await call(port())).$1, 401);
  });

  test('a body larger than the limit is refused before it reaches the engine', () async {
    final c = HttpClient();
    try {
      final req = await c.postUrl(Uri.parse('http://127.0.0.1:${port()}/v1/embeddings'));
      req.headers.set('authorization', 'Bearer $userKey');
      req.contentLength = FrontDoor.maxBody + 1; // only the length is declared; the door answers before reading it
      final res = await req.close().timeout(const Duration(seconds: 5), onTimeout: () => throw 'no answer');
      expect(res.statusCode, HttpStatus.requestEntityTooLarge);
    } on Object catch (e) {
      // the door may close the connection while the client still writes: that is a refusal too
      expect(e is HttpException || e is SocketException || e == 'no answer', isTrue, reason: '$e');
    } finally {
      c.close(force: true);
    }
    expect(engine.seen, isEmpty);
  });

  test('one caller gets at most maxPerCaller requests at once; the next is turned away at once', () async {
    final clients = [for (var i = 0; i < FrontDoor.maxPerCaller; i++) HttpClient()];
    try {
      // maxPerCaller requests held open by the engine (silent until dropped)
      final held = <Future<void>>[];
      for (final c in clients) {
        final req = await c.postUrl(Uri.parse('http://127.0.0.1:${port()}/v1/completions?as=silent'));
        req.headers.set('authorization', 'Bearer $userKey');
        req.write('{}');
        held.add(req.close().then((_) {}, onError: (_) {}));
      }
      await Future<void>.delayed(const Duration(milliseconds: 300));
      final (status, _, _) = await call(port(), path: '/v1/embeddings');
      expect(status, HttpStatus.serviceUnavailable);
    } finally {
      for (final c in clients) {
        c.close(force: true);
      }
    }
  });

  test('the engine not running gives 502', () async {
    await engine.server.close(force: true);
    final (status, body, _) = await call(port());
    expect(status, 502);
    expect(jsonDecode(body)['error']['type'], 'server_error');
  });

  test('stop frees the port', () async {
    final p = port();
    await door.stop();
    final again = await HttpServer.bind(loopback, p);
    await again.close(force: true);
  });

  test('https with a certificate', () async {
    final dir = await Directory.systemTemp.createTemp('front_door_test');
    try {
      final made = await Process.run('openssl', [
        'req', '-x509', '-newkey', 'ec', '-pkeyopt', 'ec_paramgen_curve:P-256', '-nodes', '-days', '1', //
        '-subj', '/CN=127.0.0.1', '-addext', 'subjectAltName=IP:127.0.0.1',
        '-keyout', '${dir.path}/key.pem', '-out', '${dir.path}/cert.pem',
      ]);
      expect(made.exitCode, 0, reason: made.stderr.toString());
      final tls = SecurityContext()
        ..useCertificateChain('${dir.path}/cert.pem')
        ..usePrivateKey('${dir.path}/key.pem');
      final secure = await FrontDoor.start(
        enginePort: engine.server.port,
        engineKey: engineKey,
        gate: oneKey(),
        listen: [(address: loopback, port: 0)],
        tls: tls,
        handshake: const Duration(milliseconds: 300),
      );
      try {
        Future<int> get(String trusted) async {
          final client = HttpClient(context: SecurityContext()..setTrustedCertificates(trusted));
          try {
            return (await call(secure.ports.first, scheme: 'https', client: client)).$1;
          } finally {
            client.close(force: true);
          }
        }

        expect(await get('${dir.path}/cert.pem'), 200);
        expect(engine.seen.single['auth'], 'Bearer $engineKey');
        // More in a row than may be open at once: each connection's place comes back.
        for (var i = 0; i < FrontDoor.maxOpenPerCaller + 4; i++) {
          expect(await get('${dir.path}/cert.pem'), 200, reason: 'request $i');
        }
        // A connection that never starts its handshake is dropped by the door.
        final silent = await Socket.connect(loopback, secure.ports.first);
        final dropped = Completer<void>();
        silent.listen((_) {}, onDone: dropped.complete, onError: (_) {});
        await dropped.future.timeout(const Duration(seconds: 3));
        silent.destroy();
        // A renewed certificate: new connections get it at once, with no restart.
        final made2 = await Process.run('openssl', [
          'req', '-x509', '-newkey', 'ec', '-pkeyopt', 'ec_paramgen_curve:P-256', '-nodes', '-days', '1', //
          '-subj', '/CN=127.0.0.1', '-addext', 'subjectAltName=IP:127.0.0.1',
          '-keyout', '${dir.path}/key2.pem', '-out', '${dir.path}/cert2.pem',
        ]);
        expect(made2.exitCode, 0, reason: made2.stderr.toString());
        secure.tls = SecurityContext()
          ..useCertificateChain('${dir.path}/cert2.pem')
          ..usePrivateKey('${dir.path}/key2.pem');
        expect(await get('${dir.path}/cert2.pem'), 200);
        await expectLater(get('${dir.path}/cert.pem'), throwsA(isA<HandshakeException>()));
      } finally {
        await secure.stop();
      }
    } finally {
      await dir.delete(recursive: true);
    }
  }, skip: _hasOpenssl() ? false : 'openssl is not installed');

  test('IPv4 and IPv6 can share a port', () async {
    final both = await FrontDoor.start(
      enginePort: engine.server.port,
      engineKey: engineKey,
      gate: oneKey(),
      listen: [(address: loopback, port: 0)],
    );
    final p = both.ports.first;
    await both.stop();
    try {
      final again = await FrontDoor.start(
        enginePort: engine.server.port,
        engineKey: engineKey,
        gate: oneKey(),
        listen: [(address: loopback, port: p), (address: InternetAddress.loopbackIPv6, port: p)],
      );
      expect(again.ports, [p, p]);
      await again.stop();
    } on SocketException catch (e) {
      markTestSkipped('no IPv6 loopback here: $e');
    }
  });

  Future<void> until(bool Function() done) async {
    for (var i = 0; !done(); i++) {
      if (i > 250) throw StateError('timed out');
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  }

  /// A raw request kept open: the engine holds `?as=silent` until this caller leaves.
  Future<Socket> hold(String path, {String body = '{}'}) async {
    final socket = await Socket.connect(loopback, port());
    socket.write('POST $path HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer $userKey\r\n');
    socket.write('Content-Length: ${body.length}\r\n\r\n$body');
    socket.listen((_) {}, onError: (_) {});
    return socket;
  }

  test('requests that use the model go one at a time; a quick GET passes meanwhile; a waiting caller that leaves is '
      'taken out', () async {
    final first = await hold('/v1/completions?as=silent');
    await until(() => engine.seen.length == 1);
    final leaving = await hold('/v1/embeddings', body: '{"leaves":1}');
    await until(() => gate.callers.single.waiting == 1);
    expect(gate.callers.single.running, isTrue);
    expect(
      (await call(port(), path: '/v1/models', method: 'GET')).$1,
      200,
      reason: 'no turn needed',
    );
    leaving.destroy();
    await until(() => gate.callers.single.waiting == 0);
    final third = call(port(), body: '{"third":1}');
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(engine.seen.map((e) => e['uri']), ['/v1/completions?as=silent', '/v1/models'], reason: 'it waits its turn');
    first.destroy();
    expect((await third).$1, 200);
    expect(engine.seen.map((e) => e['body']), ['{}', '', '{"third":1}'], reason: 'the one that left never ran');
    expect(gate.callers.single.requestsToday, 3);
  });

  test('over a limit: 429 with Retry-After and an OpenAI-style error', () async {
    gate.setKeys([const ServeKey(id: 'main', name: 'Main', key: userKey, perHour: 1)]);
    expect((await call(port())).$1, 200);
    final (status, body, headers) = await call(port());
    expect(status, 429);
    expect(headers.value('retry-after'), '3600');
    expect(jsonDecode(body), {
      'error': {
        'message': 'Limit reached: this key may send 1 request per hour. Try again in 1 hour.',
        'type': 'rate_limit_error',
        'code': 'rate_limit_exceeded',
      },
    });
    expect(
      (await call(port(), path: '/v1/models', method: 'GET')).$1,
      200,
      reason: 'a call that does not use the model',
    );
  });

  test('the longest reply reaches the engine capped', () async {
    gate.setKeys([const ServeKey(id: 'main', name: 'Main', key: userKey, longestReply: 100)]);
    await call(port(), path: '/v1/completions', body: '{"prompt":"a","max_tokens":5000}');
    await call(port(), path: '/v1/completions', body: '{"prompt":"a"}');
    expect(engine.seen.map((e) => jsonDecode(e['body']! as String)), [
      {'prompt': 'a', 'max_tokens': 100},
      {'prompt': 'a', 'max_tokens': 100},
    ]);
  });

  test("the engine's reply passes unchanged and its tokens count for the key", () async {
    final (_, body, _) = await call(port(), path: '/v1/chat/completions', body: '{"messages":[]}');
    expect(body, jsonReply);
    expect(gate.tokensToday('main'), 42);
    final (_, streamed, _) = await call(port(), path: '/v1/chat/completions', body: '{"stream":true}');
    expect(streamed, streamReply);
    expect(gate.tokensToday('main'), 42 + 28);
  });

  test('a new device waits for the host: no answer in time is a 403, Allow lets it in', () async {
    final asking = ServeGate(approvalWait: const Duration(milliseconds: 300))
      ..setKeys([const ServeKey(id: 'main', name: 'Main', key: userKey, newDevices: NewDevices.ask)]);
    final strict = await FrontDoor.start(
      enginePort: engine.server.port,
      engineKey: engineKey,
      gate: asking,
      listen: [(address: loopback, port: 0)],
    );
    try {
      final (status, body, _) = await call(strict.ports.first);
      expect(status, 403);
      expect(jsonDecode(body)['error']['message'], 'Not approved by the host. Try again.');
      expect(engine.seen, isEmpty);
      final allowed = call(strict.ports.first);
      await until(() => asking.approvals.isNotEmpty);
      expect(asking.approvals.single.address, '127.0.0.1');
      // Allow, as the app does it: the device is kept with the key.
      asking.setKeys([
        asking.keys.single.copyWith(allowed: ['127.0.0.1']),
      ]);
      asking.decide('main', '127.0.0.1', ApprovalChoice.allow);
      expect((await allowed).$1, 200);
      expect(
        (await call(strict.ports.first, path: '/v1/models', method: 'GET')).$1,
        200,
        reason: 'not asked again',
      );
    } finally {
      await strict.stop();
    }
  });

  test("the caller's choice of thinking reaches the engine the way the model takes it", () async {
    door.thinking = (kind: ModelThinking.optional, levels: ['low', 'medium', 'xhigh']);
    expect((await call(port(), body: '{"reasoning_effort":"high"}')).$1, 200);
    expect(jsonDecode(engine.seen.last['body']! as String), {
      'chat_template_kwargs': {'reasoning_effort': 'xhigh'},
    });
    final (status, answer, _) = await call(port(), body: '{"reasoning_effort":"extreme"}');
    expect(status, 400);
    expect(jsonDecode(answer)['error']['code'], 'invalid_reasoning_effort');
  });

  test('a switched-off key says so', () async {
    gate.setKeys([const ServeKey(id: 'main', name: 'Main', key: userKey, on: false)]);
    final (status, body, _) = await call(port());
    expect(status, 401);
    expect(jsonDecode(body)['error']['message'], 'This key is switched off by the host.');
    expect(engine.seen, isEmpty);
  });

  test('the home-network door answers private networks only, never the internet', () {
    final own = {FrontDoor.callerOf(InternetAddress('2409:40f2:124:3c5:a58e:42c6:4e5:5eaf'))};
    bool ok(String a) => FrontDoor.onPrivateNetwork(InternetAddress(a), own);
    // home networks, this PC, link-local, a VPN's private network (Tailscale: 100.64/10 and fd7a::/48)
    for (final a in [
      '192.168.1.7',
      '10.0.0.4',
      '172.16.5.5',
      '127.0.0.1',
      '::1',
      'fe80::1',
      '100.101.102.103',
      'fd7a:115c:a1e0::1',
    ]) {
      expect(ok(a), isTrue, reason: a);
    }
    // another device in this PC's own IPv6 block (same network, although the address looks public)
    expect(ok('2409:40f2:124:3c5::99'), isTrue);
    // the internet
    for (final a in ['8.8.8.8', '203.0.113.9', '2409:40f2:124:3c6::1', '2606:4700::1111']) {
      expect(ok(a), isFalse, reason: a);
    }
    // A Wi-Fi that hands out public addresses inside it (a hostel's 49.205.112.0/22): its devices are let in, the
    // internet still is not.
    final hostel = <Network>[
      (net: [49, 205, 112, 0], bits: 22),
    ];
    expect(FrontDoor.onPrivateNetwork(InternetAddress('49.205.115.9'), own, hostel), isTrue);
    expect(FrontDoor.onPrivateNetwork(InternetAddress('49.205.116.1'), own, hostel), isFalse);
    expect(FrontDoor.onPrivateNetwork(InternetAddress('8.8.8.8'), own, hostel), isFalse);
  });

  test('a caller is its IPv4 address, or its IPv6 /64 block', () {
    expect(FrontDoor.callerOf(InternetAddress('192.168.1.7')), '192.168.1.7');
    expect(FrontDoor.callerOf(InternetAddress('2001:db8:1:2:aaaa:bbbb:cccc:dddd')), '2001:db8:1:2::/64');
  });

  /// Everything the door sends on [socket] until it closes the connection (a write the door no longer took aside).
  Future<String> answerOn(Socket socket, {Duration wait = const Duration(seconds: 5)}) async {
    final got = <int>[];
    final done = Completer<void>();
    socket.listen(
      got.addAll,
      onDone: () => done.isCompleted ? null : done.complete(),
      onError: (_) => done.isCompleted ? null : done.complete(),
    );
    await done.future.timeout(wait);
    return latin1.decode(got);
  }

  test("the API's pages are found also without /v1, with it twice, or with one slash at the end", () async {
    final asked = [
      ('/chat/completions', 'POST'),
      ('/v1/v1/chat/completions', 'POST'),
      ('/v1/chat/completions/', 'POST'),
      ('/models', 'GET'),
      ('/v1/models/', 'GET'),
      ('/embeddings/', 'POST'),
    ];
    for (final (path, method) in asked) {
      expect(
        (await call(port(), path: path, method: method, body: '{"messages":[]}')).$1,
        200,
        reason: path,
      );
    }
    expect(engine.seen.map((s) => s['uri']), [
      for (var i = 0; i < 3; i++) '/v1/chat/completions',
      '/v1/models',
      '/v1/models',
      '/v1/embeddings',
    ]);
    for (final path in ['/props', '/v1/v1/v1/models', '/v1/models//', '/slots/', '/v1/v1/../props', '/v1/']) {
      expect(
        (await call(port(), path: path, method: 'GET')).$1,
        404,
        reason: path,
      );
    }
    expect(engine.seen, hasLength(asked.length));
  });

  test("Anthropic's pages get errors in its form; answers that cannot succeed soon tell SDKs not to retry", () async {
    final (s1, b1, h1) = await call(port(), path: '/v1/messages', bearer: 'nope');
    expect(s1, 401);
    expect(jsonDecode(b1), {
      'type': 'error',
      'error': {'type': 'authentication_error', 'message': 'Invalid API key'},
    });
    expect(h1.value('x-should-retry'), 'false');
    // A short wait: retrying soon helps.
    final (s2, b2, h2) = await call(port(), path: '/v1/messages/count_tokens', bearer: null);
    expect(s2, 429);
    expect(jsonDecode(b2)['error']['type'], 'rate_limit_error');
    expect(h2.value('x-should-retry'), isNull);
    // Elsewhere the OpenAI form.
    final (s3, b3, h3) = await call(port(), path: '/v1/chat/completions', body: '[1]');
    expect(s3, 400);
    expect(jsonDecode(b3)['error']['type'], 'invalid_request_error');
    expect(h3.value('x-should-retry'), 'false');
    // Busy: SDKs may retry.
    door.loading = true;
    final (s4, b4, h4) = await call(port(), path: '/v1/messages', body: '{}');
    expect(s4, 503);
    expect(jsonDecode(b4)['error']['type'], 'overloaded_error');
    expect(h4.value('x-should-retry'), isNull);
    door.loading = false;
    // A limit per hour: not soon.
    gate.setKeys([const ServeKey(id: 'main', name: 'Main', key: userKey, perHour: 1)]);
    expect((await call(port(), path: '/v1/messages', body: '{}')).$1, 200);
    final (s5, b5, h5) = await call(port(), path: '/v1/messages', body: '{}');
    expect(s5, 429);
    expect(jsonDecode(b5)['error']['type'], 'rate_limit_error');
    expect(h5.value('x-should-retry'), 'false');
  });

  test('from other devices a body is JSON: a form, plain text or an array is refused; a transcript upload passes as '
      'a form', () async {
    const form = '--b\r\nContent-Disposition: form-data; name="prompt"\r\n\r\nhi\r\n--b--\r\n';
    for (final (type, body) in [
      ('multipart/form-data; boundary=b', form),
      ('text/plain', 'hello'),
      ('application/json', '[1,2]'),
      ('application/json', ''),
    ]) {
      final (status, answer, _) = await call(
        port(),
        path: '/v1/chat/completions',
        headers: {'content-type': type},
        body: body,
      );
      expect(status, 400, reason: type);
      expect(jsonDecode(answer)['error']['message'], 'The request body must be JSON.');
    }
    expect(engine.seen, isEmpty);
    final (status, _, _) = await call(
      port(),
      path: '/v1/audio/transcriptions',
      headers: {'content-type': 'multipart/form-data; boundary=b'},
      body: form,
    );
    expect(status, 200);
    expect(engine.seen.last['body'], form);
    expect(engine.headers.last.contentType?.mimeType, 'multipart/form-data');
    // A JSON body reaches the engine said to be JSON, whatever the caller called it.
    expect((await call(port(), path: '/v1/embeddings', headers: {'content-type': 'text/plain'})).$1, 200);
    expect(engine.headers.last.contentType?.mimeType, 'application/json');
  });

  test('a number too large to write back is a 400 when the request had to be changed; unchanged it passes', () async {
    const body = '{"prompt":"a","temperature":1e999}';
    gate.setKeys([const ServeKey(id: 'main', name: 'Main', key: userKey, longestReply: 100)]);
    final (status, answer, _) = await call(port(), path: '/v1/completions', body: body);
    expect(status, 400);
    expect(jsonDecode(answer)['error']['message'], 'The request contains a number too large to read.');
    expect(engine.seen, isEmpty);
    gate.setKeys([const ServeKey(id: 'main', name: 'Main', key: userKey)]);
    expect(
      (await call(port(), path: '/v1/completions', body: body)).$1,
      200,
      reason: 'the model is free again',
    );
    expect(engine.seen.single['body'], body);
  });

  test('a request that needs no change reaches the engine byte for byte', () async {
    door.thinking = (kind: ModelThinking.optional, levels: ['low', 'medium', 'xhigh']);
    gate.setKeys([const ServeKey(id: 'main', name: 'Main', key: userKey, longestReply: 100)]);
    const body = '{ "max_tokens" : 50,"messages":[],  "temperature": 1.0 }';
    expect((await call(port(), path: '/v1/chat/completions', body: body)).$1, 200);
    expect(engine.seen.single['body'], body);
  });

  test('the engine ending before it answers is a 502; a caller that leaves while the engine reads its prompt is '
      'charged for the prompt', () async {
    final (status, body, _) = await call(port(), path: '/v1/completions?as=die', body: '{}');
    expect(status, 502);
    expect(jsonDecode(body)['error'], {'message': 'The model stopped before it answered', 'type': 'server_error'});
    expect(gate.tokensToday('main'), 0);
    final prompt = '{"prompt":"${'a' * 400}"}';
    final leaving = await hold('/v1/completions?as=silent', body: prompt);
    await until(() => engine.seen.length == 2);
    leaving.destroy();
    await engine.engineDropped.future.timeout(const Duration(seconds: 5));
    await until(() => gate.tokensToday('main') == prompt.length ~/ 4);
  });

  test('the model is free for the next request as soon as it has written; a slow reader still gets all of it, and '
      'past what is kept for it the engine waits for the reader', () async {
    for (final (mb, freeAtOnce) in [(32, true), (128, false)]) {
      engine.seen.clear();
      final slow = await Socket.connect(loopback, port());
      slow.write(
        'POST /v1/completions?as=big&mb=$mb HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer $userKey\r\n'
        'Content-Length: 2\r\n\r\n{}',
      );
      await slow.flush();
      await until(() => engine.seen.isNotEmpty);
      // It reads nothing yet.
      final next = call(port(), body: '{"next":1}');
      if (freeAtOnce) {
        expect((await next.timeout(const Duration(seconds: 5))).$1, 200);
      } else {
        await Future<void>.delayed(const Duration(seconds: 1));
        expect(engine.seen, hasLength(1), reason: 'the reply is larger than what is kept: the model is not free yet');
        // What is kept: up to the limit, and what was already on its way from the engine when its reading paused.
        expect(door.replyBytesHeld, lessThan(FrontDoor.maxReplyBuffer + (8 << 20)));
      }
      final got = await answerOn(slow, wait: const Duration(seconds: 30));
      expect(got.length, greaterThan(mb << 20), reason: 'the whole reply arrived');
      expect(got, endsWith('0\r\n\r\n'));
      expect((await next).$1, 200);
      slow.destroy();
      await until(() => door.replyBytesHeld == 0);
    }
  });

  test('one device holds at most half the memory for bodies; a blocked device is turned away before its body is '
      'read', () async {
    Future<Socket> upload(int bytes) async {
      final socket = await Socket.connect(loopback, port());
      socket.write(
        'POST /v1/embeddings HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer $userKey\r\nContent-Length: ${100 << 20}\r\n\r\n',
      );
      socket.done.ignore(); // the door may refuse and close while this still writes
      for (var sent = 0; sent < bytes; sent += 1 << 20) {
        socket.add(Uint8List(min(1 << 20, bytes - sent)));
      }
      await socket.flush().catchError((_) => socket);
      return socket;
    }

    // Two large uploads still coming in, from one device: 198 MiB held for it.
    final held = [await upload(99 << 20), await upload(99 << 20)];
    await Future<void>.delayed(const Duration(milliseconds: 800));
    // A third one just past half of what may be held (and nothing more sent, so the answer is not lost).
    final third = await upload(FrontDoor.maxHeld ~/ 2 - (198 << 20) + 100);
    expect(await answerOn(third), startsWith('HTTP/1.1 503 '));
    third.destroy();
    // Another device is not held up by it.
    final other = await Socket.connect(loopback, port(), sourceAddress: InternetAddress('127.0.0.2'));
    other.write(
      'POST /v1/embeddings HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer $userKey\r\nContent-Length: 7\r\n\r\n{"a":2}',
    );
    expect(await answerOn(other), startsWith('HTTP/1.1 200 '));
    for (final socket in held) {
      socket.destroy();
    }

    final asking = ServeGate()
      ..setKeys([const ServeKey(id: 'main', name: 'Main', key: userKey, newDevices: NewDevices.ask)]);
    for (var i = 0; i < ServeGate.refusalsToBlock; i++) {
      asking.decide('main', '127.0.0.1', ApprovalChoice.refuse);
    }
    final strict = await FrontDoor.start(
      enginePort: engine.server.port,
      engineKey: engineKey,
      gate: asking,
      listen: [(address: loopback, port: 0)],
    );
    addTearDown(strict.stop);
    final blocked = await Socket.connect(loopback, strict.ports.first);
    // The body is announced and never sent: the answer comes all the same.
    blocked.write(
      'POST /v1/embeddings HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer $userKey\r\nContent-Length: 1000\r\n\r\n',
    );
    final answer = await answerOn(blocked, wait: const Duration(seconds: 3));
    expect(answer, startsWith('HTTP/1.1 403 '));
    expect(answer, contains('Blocked by the host'));
  });

  test("an HTTP/1.0 caller gets its reply without chunks, ended by the connection's end", () async {
    final socket = await Socket.connect(loopback, port());
    socket.write(
      'POST /v1/completions?as=stream HTTP/1.0\r\nHost: x\r\nAuthorization: Bearer $userKey\r\n'
      'Content-Length: 2\r\n\r\n{}',
    );
    final got = await answerOn(socket);
    expect(got, startsWith('HTTP/1.1 200 '));
    expect(got.toLowerCase(), isNot(contains('transfer-encoding')));
    expect(got, endsWith('\r\n\r\ndata: 0\n\ndata: 1\n\ndata: 2\n\ndata: [DONE]\n\n'));
  });

  group('a streamed request that waits its turn', () {
    late FrontDoor waiting;
    int at() => waiting.ports.first;
    const line = ': waiting for its turn\n\n';

    setUp(() async {
      waiting = await FrontDoor.start(
        enginePort: engine.server.port,
        engineKey: engineKey,
        gate: gate,
        listen: [(address: loopback, port: 0)],
        noteAfter: const Duration(milliseconds: 200),
        noteEvery: const Duration(milliseconds: 300),
      );
    });

    tearDown(() => waiting.stop());

    /// The model held by a request whose caller stays until it leaves.
    Future<Socket> busy() async {
      final socket = await Socket.connect(loopback, at());
      socket.write(
        'POST /v1/completions?as=silent HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer $userKey\r\n'
        'Content-Length: 2\r\n\r\n{}',
      );
      socket.listen((_) {}, onError: (_) {});
      await until(() => gate.callers.any((c) => c.running));
      return socket;
    }

    /// A streamed request: its reply's start, and what arrives in it.
    Future<(HttpClientResponse, StringBuffer, Future<void>)> streamed(String path) async {
      final c = HttpClient();
      addTearDown(() => c.close(force: true));
      final req = await c.postUrl(Uri.parse('http://127.0.0.1:${at()}$path'));
      req.headers.set('authorization', 'Bearer $userKey');
      req.write('{"stream":true}');
      final res = await req.close().timeout(const Duration(seconds: 3));
      final text = StringBuffer();
      return (res, text, utf8.decoder.bind(res).forEach(text.write));
    }

    Future<void> idle() => until(() => gate.callers.every((c) => !c.running && c.waiting == 0));

    test('gets its reply started and a line now and then while it waits, then the reply in the same stream', () async {
      final first = await busy();
      final (res, text, ended) = await streamed('/v1/chat/completions');
      expect(res.statusCode, 200);
      expect(res.headers.contentType?.mimeType, 'text/event-stream');
      expect(res.headers.value('cache-control'), 'no-cache');
      await until(() => line.allMatches(text.toString()).length >= 2);
      expect(engine.seen, hasLength(1), reason: 'still waiting');
      first.destroy();
      await ended.timeout(const Duration(seconds: 5));
      expect(text.toString(), startsWith(line));
      expect(text.toString().replaceAll(line, ''), streamReply);
      expect(gate.tokensToday('main'), 28);
    });

    test("what goes wrong after its start is said inside the stream, in its API's own form", () async {
      const off = 'This key is switched off by the host.';
      for (final (path, want) in [
        ('/v1/chat/completions', 'data: {"error":{"message":"$off","type":"invalid_request_error"}}\n\n'),
        (
          '/v1/messages',
          'event: error\ndata: {"type":"error","error":{"type":"authentication_error","message":"$off"}}\n\n',
        ),
        ('/v1/responses', 'event: error\ndata: {"type":"error","code":"invalid_request_error","message":"$off"}\n\n'),
      ]) {
        gate.setKeys([const ServeKey(id: 'main', name: 'Main', key: userKey)]);
        final first = await busy();
        final (res, text, ended) = await streamed(path);
        await until(() => text.toString().contains(line));
        gate.setKeys([const ServeKey(id: 'main', name: 'Main', key: userKey, on: false)]);
        await ended.timeout(const Duration(seconds: 5));
        expect(res.statusCode, 200);
        expect(text.toString().replaceAll(line, ''), want, reason: path);
        first.destroy();
        await idle();
      }
      // The engine's own refusal, once it is the request's turn.
      gate.setKeys([const ServeKey(id: 'main', name: 'Main', key: userKey)]);
      final first = await busy();
      final (_, text, ended) = await streamed('/v1/chat/completions?as=fail');
      await until(() => text.toString().contains(line));
      first.destroy();
      await ended.timeout(const Duration(seconds: 5));
      expect(
        text.toString().replaceAll(line, ''),
        'data: {"error":{"message":"bad request here","type":"invalid_request_error"}}\n\n',
      );
    });
  });

  group('the wait after wrong keys', () {
    final t0 = DateTime(2026);
    test('doubles up to a minute', () {
      final w = KeyWaits();
      final seen = <int>[];
      var now = t0;
      for (var i = 0; i < 9; i++) {
        w.failed('a', now);
        seen.add(w.waitLeft('a', now)!.inSeconds);
        now = now.add(w.waitLeft('a', now)!);
        expect(w.waitLeft('a', now), isNull);
      }
      expect(seen, [1, 2, 4, 8, 16, 32, 60, 60, 60]);
    });

    test('is forgotten after 15 minutes', () {
      final w = KeyWaits();
      w.failed('a', t0);
      w.failed('a', t0.add(const Duration(seconds: 5)));
      final later = t0.add(const Duration(seconds: 5, minutes: 15));
      expect(w.waitLeft('a', later), isNull);
      expect(w.length, 0);
      w.failed('a', later);
      expect(w.waitLeft('a', later), const Duration(seconds: 1));
    });

    test('remembers at most maxCallers, dropping the oldest', () {
      final w = KeyWaits(maxCallers: 3);
      for (final who in ['a', 'b', 'c', 'd']) {
        w.failed(who, t0);
      }
      expect(w.length, 3);
      expect(w.waitLeft('a', t0), isNull);
      expect(w.waitLeft('d', t0), isNotNull);
    });
  });

  group('the challenge listener', () {
    test('serves a set token and 404 for anything else', () async {
      final l = await ChallengeListener.start(0);
      final p = l.port;
      try {
        l.setChallenge('tok', 'tok.thumb');
        final c = HttpClient();
        Future<(int, String, String?)> get(String path) async {
          final res = await (await c.getUrl(Uri.parse('http://127.0.0.1:${l.port}$path'))).close();
          return (res.statusCode, await utf8.decoder.bind(res).join(), res.headers.contentType?.mimeType);
        }

        expect(await get('/.well-known/acme-challenge/tok'), (200, 'tok.thumb', 'text/plain'));
        expect((await get('/.well-known/acme-challenge/other')).$1, 404);
        expect((await get('/v1/models')).$1, 404);
        l.clearChallenge('tok');
        expect((await get('/.well-known/acme-challenge/tok')).$1, 404);
        c.close(force: true);
      } finally {
        await l.stop();
      }
      final again = await HttpServer.bind(InternetAddress.anyIPv4, p);
      await again.close(force: true);
    });
  });

  group("Let's Encrypt's tls-alpn-01 check", () {
    test('the start of a ClientHello says whether it offers acme-tls/1: offered, not offered, cut short, garbage, too '
        'long', () async {
      final acme = await _clientHello(['h2', 'acme-tls/1']);
      expect(offersAcmeTls(acme), isTrue);
      expect(offersAcmeTls(await _clientHello(['h2', 'http/1.1'])), isFalse);
      expect(offersAcmeTls(await _clientHello(null)), isFalse, reason: 'no ALPN at all');
      // Cut short: more is needed, never a guess.
      for (var n = 0; n < acme.length; n++) {
        expect(offersAcmeTls(acme.sublist(0, n)), isNull, reason: '$n bytes');
      }
      // Not TLS: an ordinary connection (the TLS layer turns it down).
      expect(offersAcmeTls(utf8.encode('GET / HTTP/1.1\r\n\r\n')), isFalse);
      expect(offersAcmeTls([22, 3, 1, 0, 2, 1, 0]), isFalse, reason: 'a record too short for a ClientHello');
      // Too long: a record over 16 KiB, a ClientHello longer than its record (split over records).
      expect(offersAcmeTls([22, 3, 1, 0x50, 0x00]), isFalse);
      final split = Uint8List.fromList(acme);
      split[7]++;
      expect(offersAcmeTls(split), isFalse);
      // Lengths that point past the end, anywhere: never a crash, and never acme-tls/1 unless it is really there.
      final random = Random(7);
      for (var i = 0; i < 5000; i++) {
        final bad = Uint8List.fromList(acme);
        for (var k = 1 + random.nextInt(4); k > 0; k--) {
          bad[5 + random.nextInt(bad.length - 5)] = random.nextInt(256);
        }
        expect(offersAcmeTls(bad), anyOf(isTrue, isFalse));
      }
      for (var i = 0; i < 2000; i++) {
        final junk = [22, 3, 1, ...List.generate(2 + random.nextInt(300), (_) => random.nextInt(256))];
        expect(() => offersAcmeTls(junk), returnsNormally);
      }
    });

    test('while a check runs, the door answers an acme-tls/1 connection with the check\'s certificate and closes it; '
        'ordinary https requests on the same door carry on as before', () async {
      final dir = await Directory.systemTemp.createTemp('front_door_alpn');
      final certificate = (await makeTestCertificate(dir))!;
      await dir.delete(recursive: true);
      final secure = await FrontDoor.start(
        enginePort: engine.server.port,
        engineKey: engineKey,
        gate: oneKey(),
        listen: [(address: loopback, port: 0)],
        tls: SecurityContext()
          ..useCertificateChainBytes(utf8.encode(certificate.chain))
          ..usePrivateKeyBytes(utf8.encode(certificate.key)),
        handshake: const Duration(milliseconds: 500),
      );
      final p = secure.ports.first;
      final trusting = HttpClient(
        context: SecurityContext(withTrustedRoots: false)..setTrustedCertificatesBytes(utf8.encode(certificate.chain)),
      );
      try {
        Future<int> ordinary() async => (await call(p, scheme: 'https', client: trusting)).$1;
        Future<(String?, List<int>)> asLetsEncrypt() async {
          late X509Certificate seen;
          final s = await SecureSocket.connect(
            loopback,
            p,
            supportedProtocols: ['acme-tls/1'],
            onBadCertificate: (c) {
              seen = c;
              return true;
            },
          );
          final protocol = s.selectedProtocol;
          // The door closes it after the handshake: nothing else is served on it.
          await s.drain<void>().timeout(const Duration(seconds: 3));
          s.destroy();
          return (protocol, seen.der);
        }

        expect(await ordinary(), 200);
        secure.acmeTls = tlsAlpnContext(loopback, 'tok.answer');
        final (protocol, der) = await asLetsEncrypt();
        expect(protocol, 'acme-tls/1');
        expect(_has(der, sha256.convert(utf8.encode('tok.answer')).bytes), isTrue);
        // Ordinary requests in between and at the same time.
        expect(await ordinary(), 200);
        final both = await Future.wait([ordinary(), asLetsEncrypt().then((r) => r.$1 == 'acme-tls/1' ? 200 : 0)]);
        expect(both, [200, 200]);
        // A connection that says nothing, and one that sends a stream of junk, are dropped; the door answers on.
        final silent = await Socket.connect(loopback, p);
        final dropped = Completer<void>();
        silent.listen((_) {}, onDone: dropped.complete, onError: (_) {});
        await dropped.future.timeout(const Duration(seconds: 3));
        silent.destroy();
        final junk = await Socket.connect(loopback, p);
        final junkDropped = Completer<void>();
        void junkGone([Object? _]) => junkDropped.isCompleted ? null : junkDropped.complete();
        junk.listen((_) {}, onDone: junkGone, onError: junkGone);
        junk.add([22, 3, 1, 0x40, 0x00, 1, 0xff, 0xff, 0xff]);
        try {
          for (var i = 0; i < 64 && !junkDropped.isCompleted; i++) {
            junk.add(Uint8List(1024));
            await junk.flush();
          }
        } on Object {
          // dropped while writing
        }
        await junkDropped.future.timeout(const Duration(seconds: 3));
        junk.destroy();
        expect(await ordinary(), 200);
        // The check is over: an acme-tls/1 caller gets the ordinary certificate (no acme-tls/1).
        secure.acmeTls = null;
        expect(
          (await SecureSocket.connect(
            loopback,
            p,
            supportedProtocols: ['acme-tls/1'],
            onBadCertificate: (_) => true,
          ).then((s) {
            final protocol = s.selectedProtocol;
            s.destroy();
            return protocol;
          })),
          isNull,
        );
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(secure.openConnections, 0, reason: 'every place given back');
      } finally {
        trusting.close(force: true);
        await secure.stop();
      }
    }, skip: _hasOpenssl() ? false : 'openssl is not installed');

    test('the listener before the door runs answers acme-tls/1 only while a check is set; anything else is closed; '
        'stop frees the port', () async {
      final l = await ChallengeListener.startTls(0);
      final p = l.port;
      Future<String?> connect(List<String> protocols) async {
        try {
          final s = await SecureSocket.connect(
            loopback,
            p,
            supportedProtocols: protocols,
            onBadCertificate: (_) => true,
          ).timeout(const Duration(seconds: 3));
          final protocol = s.selectedProtocol;
          s.destroy();
          return protocol ?? 'none';
        } on Object {
          return null;
        }
      }

      try {
        expect(await connect(['acme-tls/1']), isNull, reason: 'no check set: closed');
        l.acmeTls = tlsAlpnContext(loopback, 'tok.answer');
        expect(await connect(['acme-tls/1']), 'acme-tls/1');
        expect(await connect(['h2', 'http/1.1']), isNull, reason: 'not the check: closed');
      } finally {
        await l.stop();
      }
      await (await ServerSocket.bind(InternetAddress.anyIPv4, p)).close();
    });
  });
}

/// The ClientHello this platform's TLS sends when it offers [protocols]: its first record, as the door reads it.
Future<Uint8List> _clientHello(List<String>? protocols) async {
  final server = await ServerSocket.bind(loopback, 0);
  final got = Completer<Uint8List>();
  server.listen((s) {
    final read = BytesBuilder();
    s.listen((piece) {
      read.add(piece);
      final b = read.toBytes();
      if (!got.isCompleted && b.length >= 5 && b.length >= 5 + (b[3] << 8 | b[4])) {
        got.complete(Uint8List.fromList(b.sublist(0, 5 + (b[3] << 8 | b[4]))));
        s.destroy();
      }
    }, onError: (_) {});
  });
  unawaited(
    SecureSocket.connect(
      loopback,
      server.port,
      supportedProtocols: protocols,
    ).then((s) => s.destroy(), onError: (_) {}),
  );
  try {
    return await got.future.timeout(const Duration(seconds: 5));
  } finally {
    await server.close();
  }
}

/// Whether [der] holds the acmeIdentifier extension (critical) with [hash].
bool _has(List<int> der, List<int> hash) {
  final want = [
    0x06,
    0x08,
    0x2b,
    0x06,
    0x01,
    0x05,
    0x05,
    0x07,
    0x01,
    0x1f,
    0x01,
    0x01,
    0xff,
    0x04,
    0x22,
    0x04,
    0x20,
    ...hash,
  ];
  for (var i = 0; i + want.length <= der.length; i++) {
    var j = 0;
    while (j < want.length && der[i + j] == want[j]) {
      j++;
    }
    if (j == want.length) return true;
  }
  return false;
}

bool _hasOpenssl() {
  try {
    return Process.runSync('openssl', ['version']).exitCode == 0;
  } on ProcessException {
    return false;
  }
}
