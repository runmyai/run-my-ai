// Links to images, sound and video in a request from another device: fetched by the app from the public internet only
// and put into the request. Run: flutter test test/serve_net/media_links_test.dart
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:runmyai/serve_net/media_links.dart';

InternetAddress ip(String a) => InternetAddress(a);

void main() {
  test('only the public internet may be fetched from: nothing private, local, or of this PC or its own IPv6 block', () {
    final own = [ip('192.168.1.20'), ip('203.0.113.50'), ip('2a00:1:2:3:aaaa:bbbb:cccc:dddd'), ip('fe80::1')];
    bool ok(String a) => isFetchable(ip(a), own);
    expect(ok('93.184.216.34'), isTrue);
    expect(ok('2606:2800:220:1:248:1893:25c8:1946'), isTrue);
    for (final private in [
      '127.0.0.1', '10.0.0.5', '172.16.9.9', '192.168.1.1', '169.254.169.254', '100.64.0.1', '0.0.0.0', '224.0.0.1', //
      '::1', 'fe80::1234', 'fd00::1', '::ffff:192.168.1.1', '::',
    ]) {
      expect(ok(private), isFalse, reason: private);
    }
    expect(ok('203.0.113.50'), isFalse, reason: "this PC's own public address");
    expect(ok('2a00:1:2:3:aaaa:bbbb:cccc:dddd'), isFalse, reason: "this PC's own IPv6 address");
    expect(ok('2a00:1:2:3::99'), isFalse, reason: "a device at home, in this PC's IPv6 block");
    expect(ok('2a00:1:2:4::99'), isTrue, reason: 'another block');
    // An IPv4 address behind the provider's translator counts as that address; tunnels are passed over.
    expect(ok('64:ff9b::5db8:d822'), isTrue, reason: '93.184.216.34');
    expect(ok('64:ff9b::c0a8:101'), isFalse, reason: '192.168.1.1');
    expect(ok('2002:c0a8:101::1'), isFalse, reason: '6to4');
    expect(ok('2001:0:4136:e378:8000:63bf:3fff:fdd2'), isFalse, reason: 'Teredo');
    // Addresses named as never to fetch from (the home's own outside address), also through the translator.
    final home = [ip('198.51.100.7')];
    expect(isFetchable(ip('198.51.100.7'), own, home), isFalse);
    expect(isFetchable(ip('64:ff9b::c633:6407'), own, home), isFalse, reason: '198.51.100.7');
    expect(isFetchable(ip('198.51.100.8'), own, home), isTrue);
  });

  group('links in a request', () {
    final png = Uint8List.fromList([137, 80, 78, 71, 1, 2, 3]);
    final b64 = base64.encode(png);
    final asked = <String>[];
    Future<Media> fake(Uri link, {bool Function(int bytes)? hold}) async {
      asked.add('$link');
      if (link.host == 'private.example') {
        throw const MediaProblem('This host fetches files from the public internet only.');
      }
      return (bytes: png, type: link.path.endsWith('.bin') ? 'application/octet-stream' : 'image/png');
    }

    setUp(asked.clear);

    Future<(Object?, String?)> inlined(Object request, {bool Function(int)? hold}) async {
      final json = jsonDecode(jsonEncode(request));
      final r = await inlineMediaLinks(json, fetch: fake, hold: hold);
      if (r.refusal != null) expect(r.changed, isFalse);
      return (json, r.refusal?.message);
    }

    Map<String, Object?> chat(List<Object?> content) => {
      'messages': [
        {'role': 'user', 'content': content},
      ],
    };

    test('a type beside the content hides no link: the engine reads the content whatever stands there', () async {
      final link = {
        'type': 'image_url',
        'image_url': {'url': 'http://example.com/a.png'},
      };
      for (final type in ['document', 'tool_use', 'image_url', 'image', 'input_audio']) {
        asked.clear();
        await inlined({'type': type, ...chat([link])});
        expect(asked, hasLength(1), reason: 'on the request: $type');
        asked.clear();
        await inlined({
          'messages': [
            {'role': 'user', 'type': type, 'content': [link]},
          ],
        });
        expect(asked, hasLength(1), reason: 'on the message: $type');
        asked.clear();
        await inlined({'type': type, 'input': [chat([link])['messages']]});
        expect(asked, hasLength(1), reason: 'in the input of a request: $type');
      }
    });

    test('every form the engine reads a link from gets the file itself', () async {
      final (out, refusal) = await inlined({
        ...chat([
          {'type': 'text', 'text': 'see http://example.com/not-fetched.png'},
          {
            'type': 'image_url',
            'image_url': {'url': 'https://example.com/a.png', 'detail': 'low'},
          },
          {
            'type': 'image_url',
            'image_url': {'url': ' HTTP://example.com/a.bin'},
          },
          {
            'type': 'input_audio',
            'input_audio': {'url': 'http://example.com/a.wav', 'format': 'wav'},
          },
          {
            'type': 'input_video',
            'input_video': {'data': 'http://example.com/a.mp4'},
          },
          {
            'type': 'video_url',
            'video_url': {'url': 'http://example.com/b.mp4'},
          },
          {
            'type': 'image',
            'source': {'type': 'url', 'url': 'http://example.com/c.png'},
          },
        ]),
        'input': [
          {'type': 'input_image', 'image_url': 'http://example.com/d.png'},
        ],
      });
      expect(refusal, isNull);
      expect(out, {
        ...chat([
          {'type': 'text', 'text': 'see http://example.com/not-fetched.png'},
          {
            'type': 'image_url',
            'image_url': {'url': 'data:image/png;base64,$b64', 'detail': 'low'},
          },
          {
            'type': 'image_url',
            'image_url': {'url': 'data:image/*;base64,$b64'},
          },
          {
            'type': 'input_audio',
            'input_audio': {'format': 'wav', 'data': b64},
          },
          {
            'type': 'input_video',
            'input_video': {'data': b64},
          },
          {
            'type': 'video_url',
            'video_url': {'data': b64},
          },
          {
            'type': 'image',
            'source': {'type': 'base64', 'media_type': 'image/png', 'data': b64},
          },
        ]),
        'input': [
          {'type': 'input_image', 'image_url': 'data:image/png;base64,$b64'},
        ],
      });
      expect(asked, hasLength(7));
      expect(asked, isNot(contains(contains('not-fetched'))));
    });

    test('a request without links, or with the file itself, stays as it is', () async {
      for (final text in [
        jsonEncode(
          chat([
            {
              'type': 'image_url',
              'image_url': {'url': 'data:image/png;base64,$b64'},
            },
          ]),
        ),
        jsonEncode(
          chat([
            {
              'type': 'input_audio',
              'input_audio': {'data': b64, 'format': 'wav'},
            },
          ]),
        ),
        '{"messages":[{"role":"user","content":"hi http://example.com"}],  "source": {"type":"base64","data":"x"}}',
      ]) {
        final json = jsonDecode(text);
        final r = await inlineMediaLinks(json, fetch: fake);
        expect(r.changed, isFalse, reason: text);
        expect(r.refusal, isNull);
        expect(jsonEncode(json), jsonEncode(jsonDecode(text)), reason: text);
      }
      expect(asked, isEmpty);
    });

    test('what cannot or may not be fetched is refused with its reason, and nothing is passed on changed', () async {
      Future<String?> why(Object url) async => (await inlined(
        chat([
          {
            'type': 'image_url',
            'image_url': {'url': url},
          },
        ]),
      )).$2;
      expect(await why('file:///etc/passwd'), contains("doesn't open files on its own disk"));
      expect(await why('httpx://example.com/a.png'), contains("isn't a web address"));
      expect(await why('http:///a.png'), contains("isn't a web address"));
      expect(asked, isEmpty);
      expect(await why('http://private.example/a.png'), 'This host fetches files from the public internet only.');
      final many = chat([
        for (var i = 0; i <= maxMediaLinks; i++)
          {
            'type': 'image_url',
            'image_url': {'url': 'http://example.com/$i.png'},
          },
      ]);
      asked.clear();
      expect((await inlined(many)).$2, contains('at most $maxMediaLinks linked files'));
      expect(asked, isEmpty);
      // Too much held in memory already: said as busy, to try again.
      final r = await inlineMediaLinks(
        jsonDecode(
          jsonEncode(
            chat([
              {
                'type': 'image_url',
                'image_url': {'url': 'http://example.com/a.png'},
              },
            ]),
          ),
        ),
        fetch: fake,
        hold: (_) => false,
      );
      expect(r.refusal!.status, 503);
    });

    test('only the parts the engine loads a file for are fetched: not a tool call\'s input, not a document, not a '
        'link next to the file itself', () async {
      final request = {
        'messages': [
          {
            'role': 'assistant',
            'content': [
              {
                'type': 'tool_use',
                'id': 't',
                'name': 'look',
                'input': {
                  'type': 'image_url',
                  'image_url': {'url': 'http://example.com/tool.png'},
                },
              },
            ],
          },
          {
            'role': 'user',
            'content': [
              {
                'type': 'document',
                'source': {'type': 'url', 'url': 'http://example.com/doc.pdf'},
              },
              {
                'type': 'image',
                'source': {'type': 'base64', 'media_type': 'image/png', 'data': b64, 'url': 'http://example.com/x.png'},
              },
              {
                'type': 'input_audio',
                'input_audio': {'data': b64, 'url': 'http://example.com/a.wav'},
              },
              {
                'type': 'text',
                'text': 'x',
                'image_url': {'url': 'http://example.com/t.png'},
              },
            ],
          },
        ],
        'metadata': {
          'image_url': 'http://example.com/m.png',
          'source': {'url': 'http://example.com/s.png'},
        },
      };
      final (out, refusal) = await inlined(request);
      expect(refusal, isNull);
      expect(asked, isEmpty);
      expect(out, request);
      // An image a tool gave back is loaded by the engine: fetched.
      final (withResult, _) = await inlined(
        chat([
          {
            'type': 'tool_result',
            'tool_use_id': 't',
            'content': [
              {
                'type': 'image',
                'source': {'type': 'url', 'url': 'http://example.com/r.png'},
              },
            ],
          },
        ]),
      );
      expect(asked, ['http://example.com/r.png']);
      expect('$withResult', contains(b64));
    });

    test('a fetched file counts as it arrives: when it is too much the download stops there', () async {
      var pieces = 0;
      Future<Media> trickle(Uri link, {bool Function(int bytes)? hold}) async {
        for (var i = 0; i < 100; i++) {
          if (!hold!(1000)) throw const MediaProblem('stopped');
          pieces++;
        }
        return (bytes: Uint8List(100000), type: 'image/png');
      }

      var held = 0;
      final r = await inlineMediaLinks(
        jsonDecode(
          jsonEncode(
            chat([
              {
                'type': 'image_url',
                'image_url': {'url': 'http://example.com/a.png'},
              },
            ]),
          ),
        ),
        fetch: trickle,
        hold: (bytes) => (held += bytes) <= 5000,
      );
      expect(r.refusal!.status, 503);
      expect(pieces, 5);
    });

    test('a large request gets its link fetched all the same', () async {
      final big = 'A' * (300 << 10);
      final (out, refusal) = await inlined({
        ...chat([
          {
            'type': 'image_url',
            'image_url': {'url': 'http://example.com/a.png'},
          },
        ]),
        'pad': big,
      });
      expect(refusal, isNull);
      expect((out as Map)['pad'], big);
      expect('$out', contains('data:image/png;base64,$b64'));
    });
  });

  group('the fetch itself', () {
    late HttpServer site, other;
    final hits = <String>[];

    setUp(() async {
      hits.clear();
      site = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      other = await HttpServer.bind(InternetAddress('127.0.0.2'), 0);
      other.listen((req) {
        hits.add('other ${req.uri.path}');
        req.response
          ..write('secret')
          ..close();
      });
      site.listen((req) async {
        hits.add(req.uri.path);
        final res = req.response;
        switch (req.uri.path) {
          case '/a.png':
            res.headers.contentType = ContentType('image', 'png');
            res.add([1, 2, 3]);
          case '/moved':
            res.statusCode = HttpStatus.found;
            res.headers.set('location', 'http://127.0.0.2:${other.port}/inside');
          case '/big':
            res.add(List.filled(5000, 0));
          case '/endless':
            res.bufferOutput = false;
            for (var i = 0; i < 100; i++) {
              res.add([0]);
              await res.flush();
              await Future<void>.delayed(const Duration(milliseconds: 50));
            }
          default:
            res.statusCode = HttpStatus.notFound;
        }
        await res.close().catchError((_) {});
      });
    });

    tearDown(() async {
      await site.close(force: true);
      await other.close(force: true);
    });

    Uri at(String path) => Uri.parse('http://127.0.0.1:${site.port}$path');
    // The stand-in for "the public internet" here: 127.0.0.1 only.
    bool onlySite(InternetAddress a) => a.address == '127.0.0.1';
    Matcher refusedWith(String part) =>
        throwsA(isA<MediaProblem>().having((p) => p.message, 'message', contains(part)));

    test('a file is fetched with its kind', () async {
      final file = await fetchPublicMedia(at('/a.png'), allowed: onlySite);
      expect(file.bytes, [1, 2, 3]);
      expect(file.type, 'image/png');
    });

    test(
      'an address that is not on the public internet is never connected to: asked directly, or by a redirect',
      () async {
        // The real rule: loopback is not the public internet.
        await expectLater(fetchPublicMedia(at('/a.png')), refusedWith('public internet only'));
        expect(hits, isEmpty, reason: 'not even connected');
        await expectLater(fetchPublicMedia(at('/moved'), allowed: onlySite), refusedWith('public internet only'));
        expect(hits, ['/moved'], reason: 'the redirect was not followed inside');
      },
    );

    test('more than may be held stops the download at once', () async {
      var got = 0;
      final clock = Stopwatch()..start();
      await expectLater(
        fetchPublicMedia(at('/endless'), allowed: onlySite, hold: (bytes) => (got += bytes) < 3),
        refusedWith('Too many requests'),
      );
      expect(clock.elapsed, lessThan(const Duration(seconds: 2)), reason: 'the whole file takes 5 s');
    });

    test('too large, too slow, not there: each says so', () async {
      await expectLater(fetchPublicMedia(at('/big'), allowed: onlySite, maxBytes: 4000), refusedWith('larger than'));
      await expectLater(
        fetchPublicMedia(at('/endless'), allowed: onlySite, wait: const Duration(milliseconds: 300)),
        refusedWith('took longer than'),
      );
      await expectLater(fetchPublicMedia(at('/nothing'), allowed: onlySite), refusedWith('it answered 404'));
      final closed = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final port = closed.port;
      await closed.close();
      await expectLater(
        fetchPublicMedia(Uri.parse('http://127.0.0.1:$port/a.png'), allowed: onlySite),
        refusedWith("couldn't be downloaded"),
      );
    });
  });
}
