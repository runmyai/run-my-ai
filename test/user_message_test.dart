// Our message to everyone (lib/state/user_message.dart), asked from a real server: only what our key signed is shown, only
// the newest, until it is closed or taken back.
// Run: flutter test test/user_message_test.dart
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:ed25519_edwards/ed25519_edwards.dart' as ed;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:runmyai/data/storage.dart';
import 'package:runmyai/sharing/address.dart';
import 'package:runmyai/state/providers.dart';
import 'package:runmyai/state/user_message.dart';

void main() {
  final keys = ed.generateKey(), other = ed.generateKey();
  late Directory dir;
  late HttpServer server;
  late Uri url;
  String? body;

  String signed(Map<String, Object?> what, {ed.KeyPair? by}) {
    final message = jsonEncode({'format': 1, 'title': '', 'button': '', 'link': '', ...what});
    final signature = ed.sign((by ?? keys).privateKey, Uint8List.fromList(utf8.encode(message)));
    return jsonEncode({'message': message, 'signature': base64.encode(signature)});
  }

  setUp(() async {
    messageCheckKey = base64.encode(keys.publicKey.bytes);
    dir = Directory.systemTemp.createTempSync('runmyai-message-');
    body = null;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) {
      request.response.statusCode = body == null ? 204 : 200;
      if (body != null) request.response.write(body);
      request.response.close();
    });
    url = Uri.parse('http://127.0.0.1:${server.port}/v1/message');
  });
  tearDown(() async {
    await server.close(force: true);
    dir.deleteSync(recursive: true);
  });

  /// The app started once more on the same PC.
  ProviderContainer start() {
    final c = ProviderContainer(overrides: [storageProvider.overrideWithValue(Storage(dir))]);
    addTearDown(c.dispose);
    return c;
  }

  Future<String?> look(ProviderContainer c, {DateTime? now}) async {
    await c.read(userMessageProvider.notifier).look(url, now: now);
    return c.read(userMessageProvider)?.text;
  }

  String ago(Duration d) => DateTime.now().toUtc().subtract(d).toIso8601String();

  test('it shows until it is closed, then never again; a newer one shows', () async {
    var c = start();
    expect(await look(c), isNull);
    body = signed({'sent': ago(const Duration(hours: 2)), 'title': 'Hi', 'text': 'Ünë\ntwo', 'button': 'Open', 'link': 'https://runmyai.org'});
    expect(await look(c), 'Ünë\ntwo');
    final m = c.read(userMessageProvider)!;
    expect((m.title, m.button, m.link), ('Hi', 'Open', 'https://runmyai.org'));
    c = start();
    expect(await look(c), isNotNull, reason: 'not closed: there again at the next start');
    c.read(userMessageProvider.notifier).close();
    expect(await look(c), isNull);
    c = start();
    expect(await look(c), isNull);
    body = signed({'sent': ago(const Duration(hours: 1)), 'text': 'newer'});
    expect(await look(c), 'newer');
    body = signed({'sent': ago(const Duration(hours: 2)), 'text': 'an old one again'});
    expect(await look(c), 'newer');
    body = signed({'sent': ago(Duration.zero), 'text': 'newest'});
    expect(await look(c), 'newest', reason: 'only the newest is there');
    body = null;
    expect(await look(c), isNull, reason: 'taken back');
  });

  test('what our key did not sign, or cannot be read, is not shown', () async {
    final c = start(), sent = ago(const Duration(minutes: 1));
    for (final bad in [
      signed({'sent': sent, 'text': 'x'}, by: other),
      signed({'sent': sent, 'text': 'x'}).replaceFirst('x', 'y'),
      signed({'sent': sent, 'text': 'x', 'format': 2}),
      signed({'sent': 'soon', 'text': 'x'}),
      signed({'sent': sent, 'text': 'x', 'button': 'Open', 'link': 'http://runmyai.org'}),
      signed({'sent': sent, 'text': 'x', 'button': 'Open', 'link': 'file:///etc/passwd'}),
      signed({'sent': sent, 'text': 'x', 'button': 'Open'}),
      signed({'sent': sent, 'text': 'x' * 30000}),
      '{"message": 1}',
      '[]',
      'hello',
      '',
    ]) {
      body = bad;
      expect(await look(c), isNull, reason: bad.length > 200 ? 'too long' : bad);
    }
    body = signed({'sent': sent, 'text': 'x'});
    expect(await look(c), 'x');
    await server.close(force: true);
    expect(await look(c), 'x', reason: 'without a connection what shows stays');
  });

  test('on a new PC an old message is not news; on one that asked before, it is', () async {
    body = signed({'sent': ago(const Duration(days: 20)), 'text': 'old'});
    final c = start();
    expect(await look(c), isNull);
    // This PC asked before the message was sent, and its owner comes back later.
    Storage(dir).writeUserMessage({'closed': ago(const Duration(days: 90))});
    expect(await look(start()), 'old');
  });

  test('it is asked where the app sends to, and nowhere in tests', () {
    expect(messageUrl({}), Uri.parse('https://data.runmyai.org/v1/message'));
    expect(messageUrl({'RUNMYAI_DATA_URL': 'http://127.0.0.1:8/v1/send'}), Uri.parse('http://127.0.0.1:8/v1/message'));
    expect(messageUrl({'RUNMYAI_DATA_URL': ''}), isNull);
    expect(messageUrl(Platform.environment), isNull);
  });
}
