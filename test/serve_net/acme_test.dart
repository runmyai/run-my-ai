import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter_test/flutter_test.dart';
import 'package:pointycastle/export.dart';
import 'package:runmyai/serve_net/acme.dart';

final _hasOpenssl = () {
  try {
    return Process.runSync('openssl', ['version']).exitCode == 0;
  } on ProcessException {
    return false;
  }
}();

/// Runs openssl in [dir]; fails the test when it does.
Future<String> _openssl(Directory dir, List<String> args) async {
  final r = await Process.run('openssl', args, workingDirectory: dir.path);
  if (r.exitCode != 0) fail('openssl ${args.join(' ')}: ${r.stderr}');
  return '${r.stdout}${r.stderr}';
}

int _indexOf(List<int> haystack, List<int> needle) {
  for (var i = 0; i + needle.length <= haystack.length; i++) {
    var j = 0;
    while (j < needle.length && haystack[i + j] == needle[j]) {
      j++;
    }
    if (j == needle.length) return i;
  }
  return -1;
}

List<int> _unb64(String s) => base64Url.decode(base64Url.normalize(s));

BigInt _big(List<int> b) => b.fold(BigInt.zero, (v, x) => (v << 8) | BigInt.from(x));

String _thumbprint(Map jwk) => base64Url
    .encode(sha256.convert(utf8.encode('{"crv":"P-256","kty":"EC","x":"${jwk['x']}","y":"${jwk['y']}"}')).bytes)
    .replaceAll('=', '');

/// Just enough of an ACME server (RFC 8555) to drive the client, checking every request as Let's Encrypt would; what
/// it found wrong is in [problems]. Signs the CSR with a test CA through openssl.
class _FakeAcme {
  _FakeAcme(this.ca, this.served);

  final Directory ca;
  final Map<String, String> served;
  late HttpServer server;
  final problems = <String>[];
  final nonces = <String>{};
  var nonceCount = 0;
  Map<String, dynamic>? accountJwk;
  var accountsMade = 0;
  var badNoncesToSend = 0, badNoncesSent = 0;
  Map<String, dynamic>? challengeError;

  /// The kind of check that is answered; the other one is offered too, but must not be taken.
  String checkType = 'http-01';
  (int, Map<String, String>, Map<String, dynamic>)? orderRefusal;
  List<dynamic> identifiers = const [];
  final authzStatus = <String>[];
  final tokens = <String>[];
  var orderStatus = 'pending';
  String? chain;
  String? csrText;

  String get base => 'http://127.0.0.1:${server.port}';

  Future<void> start() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen(_handle);
  }

  String _nonce() {
    final n = 'nonce-${nonceCount++}';
    nonces.add(n);
    return n;
  }

  Future<void> _reply(HttpRequest req, int status, Object? json, {Map<String, String> headers = const {}}) async {
    req.response.statusCode = status;
    req.response.headers.set('Replay-Nonce', _nonce());
    headers.forEach(req.response.headers.set);
    if (json is String) {
      req.response.headers.contentType = ContentType('application', 'pem-certificate-chain');
      req.response.write(json);
    } else if (json != null) {
      req.response.headers.contentType = ContentType.json;
      req.response.write(jsonEncode(json));
    }
    await req.response.close();
  }

  Future<void> _handle(HttpRequest req) async {
    final path = req.uri.path;
    if (req.method == 'GET' && path == '/dir') {
      return _reply(req, 200, {
        'newNonce': '$base/nonce',
        'newAccount': '$base/account',
        'newOrder': '$base/order',
        'meta': {
          'profiles': {'classic': 'x', 'shortlived': 'y'},
        },
      });
    }
    if (req.method == 'HEAD' && path == '/nonce') return _reply(req, 200, null);
    if (req.method != 'POST') return _reply(req, 405, null);

    // The JWS: ES256, a nonce we gave out (used once), the request's own URL, jwk for newAccount else kid.
    final jws = jsonDecode(await utf8.decodeStream(req)) as Map<String, dynamic>;
    if (req.headers.contentType?.mimeType != 'application/jose+json') problems.add('content type of $path');
    final header = jsonDecode(utf8.decode(_unb64(jws['protected'] as String))) as Map<String, dynamic>;
    if (header['alg'] != 'ES256') problems.add('alg ${header['alg']}');
    if (header['url'] != '$base$path') problems.add('url ${header['url']} for $path');
    if (!nonces.remove(header['nonce'])) problems.add('nonce ${header['nonce']} not ours or used twice');
    final Map<String, dynamic>? jwk;
    if (path == '/account') {
      jwk = header['jwk'] as Map<String, dynamic>?;
      if (header.containsKey('kid')) problems.add('kid on newAccount');
    } else {
      jwk = accountJwk;
      if (header['kid'] != '$base/acct/1' || header.containsKey('jwk')) problems.add('kid ${header['kid']} on $path');
    }
    if (jwk == null || jwk['kty'] != 'EC' || jwk['crv'] != 'P-256') {
      problems.add('no P-256 key for $path');
      return _reply(req, 400, {'type': 'urn:ietf:params:acme:error:malformed'});
    }
    final sig = _unb64(jws['signature'] as String);
    final curve = ECCurve_secp256r1();
    final publicKey = ECPublicKey(curve.curve.createPoint(_big(_unb64(jwk['x'])), _big(_unb64(jwk['y']))), curve);
    final verifier = ECDSASigner(SHA256Digest())..init(false, PublicKeyParameter<ECPublicKey>(publicKey));
    if (sig.length != 64 ||
        !verifier.verifySignature(
          Uint8List.fromList(utf8.encode('${jws['protected']}.${jws['payload']}')),
          ECSignature(_big(sig.sublist(0, 32)), _big(sig.sublist(32))),
        )) {
      problems.add('signature on $path');
    }
    if (badNoncesSent < badNoncesToSend) {
      badNoncesSent++;
      return _reply(req, 400, {'type': 'urn:ietf:params:acme:error:badNonce', 'detail': 'stale nonce'});
    }
    final payloadText = jws['payload'] as String;
    final payload = payloadText.isEmpty ? null : jsonDecode(utf8.decode(_unb64(payloadText)));
    bool getOnly() {
      if (payload != null) problems.add('$path is not POST-as-GET');
      return true;
    }

    final parts = path.split('/');
    switch (parts[1]) {
      case 'account':
        if (payload is! Map || payload['termsOfServiceAgreed'] != true) problems.add('terms not agreed');
        if (payload is Map && payload.containsKey('contact')) problems.add('contact sent');
        final existing = accountJwk != null && _thumbprint(accountJwk!) == _thumbprint(jwk);
        if (!existing) accountsMade++;
        accountJwk = jwk;
        return _reply(req, existing ? 200 : 201, {'status': 'valid'}, headers: {'Location': '$base/acct/1'});
      case 'order' when parts.length == 2:
        if (orderRefusal case (final status, final headers, final body)?) {
          return _reply(req, status, body, headers: headers);
        }
        if (payload is! Map || payload['profile'] != 'shortlived') problems.add('profile ${payload?['profile']}');
        identifiers = (payload as Map)['identifiers'] as List;
        for (final _ in identifiers) {
          authzStatus.add('pending');
          tokens.add('token${tokens.length}-abc_DEF');
        }
        return _reply(req, 201, _order(), headers: {'Location': '$base/order/1'});
      case 'order':
        getOnly();
        if (orderStatus == 'processing') orderStatus = 'valid';
        return _reply(req, 200, _order());
      case 'authz':
        getOnly();
        return _reply(req, 200, _authz(int.parse(parts[2])));
      case 'chall':
        final i = int.parse(parts[2]);
        if (payload is! Map || payload.isNotEmpty) problems.add('challenge answer is not {}');
        final expected = '${tokens[i]}.${_thumbprint(jwk)}';
        if (served[tokens[i]] != expected) problems.add('key authorization ${served[tokens[i]]} != $expected');
        authzStatus[i] = challengeError == null ? 'valid' : 'invalid';
        return _reply(req, 200, _authz(i)['challenges'][0]);
      case 'finalize':
        if (authzStatus.any((s) => s != 'valid')) problems.add('finalized before the checks passed');
        final der = _unb64((payload as Map)['csr'] as String);
        final pem = '-----BEGIN CERTIFICATE REQUEST-----\n${base64.encode(der)}\n-----END CERTIFICATE REQUEST-----\n';
        File('${ca.path}/req.pem').writeAsStringSync(pem);
        csrText = await _openssl(ca, ['req', '-in', 'req.pem', '-noout', '-verify', '-text']);
        await _openssl(ca, [
          'x509', '-req', '-in', 'req.pem', '-CA', 'ca.pem', '-CAkey', 'ca.key', '-set_serial', '7', //
          '-days', '6', '-copy_extensions', 'copy', '-out', 'leaf.pem',
        ]);
        chain = File('${ca.path}/leaf.pem').readAsStringSync() + File('${ca.path}/ca.pem').readAsStringSync();
        orderStatus = 'processing';
        return _reply(req, 200, _order());
      case 'cert':
        getOnly();
        if (req.headers.value('accept') != 'application/pem-certificate-chain') problems.add('accept on cert');
        return _reply(req, 200, chain);
    }
    problems.add('unknown $path');
    return _reply(req, 404, null);
  }

  Map<String, dynamic> _order() => {
    'status': orderStatus,
    'identifiers': identifiers,
    'authorizations': [for (var i = 0; i < authzStatus.length; i++) '$base/authz/$i'],
    'finalize': '$base/finalize/1',
    if (orderStatus == 'valid') 'certificate': '$base/cert/1',
  };

  Map<String, dynamic> _authz(int i) => {
    'status': authzStatus[i],
    'identifier': identifiers[i],
    'challenges': [
      {
        'type': checkType,
        'url': '$base/chall/$i',
        'token': tokens[i],
        'status': authzStatus[i],
        if (authzStatus[i] == 'invalid') 'error': challengeError,
      },
      {
        'type': checkType == 'http-01' ? 'tls-alpn-01' : 'http-01',
        'url': '$base/other/$i',
        'token': 'x',
        'status': 'pending',
      },
      {'type': 'dns-01', 'url': '$base/other/$i', 'token': 'y', 'status': 'pending'},
    ],
  };
}

void main() {
  late Directory dir;
  late Directory certs;
  late _FakeAcme acme;
  final served = <String, String>{};
  final cleaned = <String>[];

  Future<CertificateOutcome> fetch(List<String> addresses, {CertificateCheck check = CertificateCheck.http01}) =>
      fetchCertificate(
        folder: certs,
        addresses: addresses,
        check: check,
        directoryUrl: '${acme.base}/dir',
        pollEvery: Duration.zero,
        present: (token, keyAuthorization) async => served[token] = keyAuthorization,
        cleanup: (token) async => cleaned.add(token),
      );

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('acme_test');
    certs = Directory('${dir.path}/certs');
    served.clear();
    cleaned.clear();
    acme = _FakeAcme(dir, served);
    await acme.start();
    if (_hasOpenssl) {
      await _openssl(dir, [
        'req', '-x509', '-newkey', 'ec', '-pkeyopt', 'ec_paramgen_curve:P-256', '-nodes', //
        '-keyout', 'ca.key', '-out', 'ca.pem', '-subj', '/CN=Test CA', '-days', '30',
      ]);
    }
  });

  tearDown(() async {
    await acme.server.close(force: true);
    await dir.delete(recursive: true);
  });

  test('gets a certificate for IPv4 and IPv6 addresses, saves it and serves https with it', () async {
    final outcome = await fetch(['127.0.0.1', '2001:DB8:0:0:0:0:0:1']);
    expect(outcome.message, '');
    expect(acme.problems, isEmpty);
    expect(acme.identifiers, [
      {'type': 'ip', 'value': '127.0.0.1'},
      {'type': 'ip', 'value': '2001:db8::1'},
    ]);
    expect(cleaned, acme.tokens);
    expect(acme.csrText, contains('self-signature verify OK'));
    expect(acme.csrText, contains('IP Address:127.0.0.1, IP Address:2001:DB8:0:0:0:0:0:1'));

    final cert = outcome.certificate!;
    expect(cert.addresses, ['127.0.0.1', '2001:db8::1']);
    expect(cert.notAfter.difference(cert.notBefore), const Duration(days: 6));
    expect(cert.needsRenewal(), isFalse);
    final loaded = SavedCertificate.load(certs)!;
    expect((loaded.notBefore, loaded.notAfter), (cert.notBefore, cert.notAfter));
    // The time of the check is the time it was fetched (now), kept with it; not the certificate's own start date.
    expect(DateTime.now().toUtc().difference(cert.checked).inSeconds.abs(), lessThan(60));
    expect(loaded.checked, cert.checked);
    // A record from before the time was kept falls back to the start date.
    expect(SavedCertificate(dir.path, cert.notBefore, cert.notAfter, const []).checked, cert.notBefore);
    expect(loaded.addresses, cert.addresses);
    if (!Platform.isWindows) {
      for (final name in ['account-key.json', 'certificate.pem', 'certificate-key.pem', 'certificate.json']) {
        expect(File('${certs.path}/$name').statSync().mode & 0x1ff, 0x180, reason: name); // 0600
      }
    }

    // The saved chain and key serve https for 127.0.0.1, checked against the test CA (and its IP name).
    final https = await HttpServer.bindSecure(InternetAddress.loopbackIPv4, 0, loaded.securityContext());
    https.listen(
      (r) => r.response
        ..write('hello')
        ..close(),
    );
    final client = HttpClient(
      context: SecurityContext(withTrustedRoots: false)..setTrustedCertificates('${dir.path}/ca.pem'),
    );
    final response = await (await client.getUrl(Uri.parse('https://127.0.0.1:${https.port}/'))).close();
    expect(await utf8.decodeStream(response), 'hello');
    client.close(force: true);
    await https.close(force: true);

    // A second run uses the same account key and finds the same account.
    final key = File('${certs.path}/account-key.json').readAsStringSync();
    acme.authzStatus.clear();
    acme.tokens.clear();
    acme.orderStatus = 'pending';
    expect((await fetch(['127.0.0.1'])).certificate, isNotNull);
    expect(File('${certs.path}/account-key.json').readAsStringSync(), key);
    expect(acme.accountsMade, 1);
    expect(acme.problems, isEmpty);
  }, skip: _hasOpenssl ? false : 'openssl not found');

  test('tls-alpn-01: that check is the one taken and answered, with the same key authorization', () async {
    acme.checkType = 'tls-alpn-01';
    final outcome = await fetch(['127.0.0.1'], check: CertificateCheck.tlsAlpn01);
    expect(outcome.message, '');
    expect(outcome.certificate, isNotNull);
    expect(served.keys, acme.tokens);
    expect(cleaned, acme.tokens);
    expect(acme.problems, isEmpty);
  }, skip: _hasOpenssl ? false : 'no openssl');

  test('the tls-alpn-01 certificate: self-signed P-256, the address as its iPAddress name, and the critical '
      'acmeIdentifier extension holding the SHA-256 of the key authorization', () async {
    for (final address in ['203.0.113.9', '2001:db8::5']) {
      final c = tlsAlpnCertificate(InternetAddress(address), 'tok.thumb');
      File('${dir.path}/alpn.pem').writeAsStringSync(c.chain);
      final text = await _openssl(dir, ['x509', '-in', 'alpn.pem', '-noout', '-text']);
      expect(text, contains('IP Address:${address == '203.0.113.9' ? address : '2001:DB8:0:0:0:0:0:5'}'));
      expect(text, contains('1.3.6.1.5.5.7.1.31: critical'));
      expect(text, contains('ASN1 OID: prime256v1'));
      expect(text, contains('ecdsa-with-SHA256'));
      // Self-signed: it verifies against itself (openssl knows no acmeIdentifier, so it is told to let it be).
      expect(
        await _openssl(dir, ['verify', '-ignore_critical', '-check_ss_sig', '-CAfile', 'alpn.pem', 'alpn.pem']),
        contains('OK'),
      );
      // The extension's value byte by byte: OID, critical, OCTET STRING holding an OCTET STRING of the 32-byte hash.
      final der = base64.decode(c.chain.split('\n').where((l) => !l.startsWith('-----')).join());
      final want = [
        ...[0x06, 0x08, 0x2b, 0x06, 0x01, 0x05, 0x05, 0x07, 0x01, 0x1f, 0x01, 0x01, 0xff, 0x04, 0x22, 0x04, 0x20],
        ...sha256.convert(utf8.encode('tok.thumb')).bytes,
      ];
      expect(_indexOf(der, want), isNonNegative);
      // Short-lived: a day at most.
      final dates = await _openssl(dir, ['x509', '-in', 'alpn.pem', '-noout', '-startdate', '-enddate']);
      DateTime at(String name) {
        final m = RegExp('$name=(.*)').firstMatch(dates)![1]!.trim().split(RegExp(r'\s+'));
        const months = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
        final hms = m[2].split(':').map(int.parse).toList();
        return DateTime.utc(int.parse(m[3]), months.indexOf(m[0]) + 1, int.parse(m[1]), hms[0], hms[1], hms[2]);
      }

      final now = DateTime.now().toUtc();
      expect(at('notBefore').isBefore(now), isTrue);
      expect(at('notAfter').difference(now), lessThanOrEqualTo(const Duration(days: 1)));
      expect(at('notAfter').isAfter(now), isTrue);
      // Its private key loads with it.
      tlsAlpnContext(InternetAddress(address), 'tok.thumb');
    }
  }, skip: _hasOpenssl ? false : 'no openssl');

  test('a rejected nonce is retried once with the fresh one', () async {
    acme.badNoncesToSend = 1;
    final outcome = await fetch(['127.0.0.1']);
    expect(outcome.certificate, isNotNull, reason: outcome.message);
    expect(acme.badNoncesSent, 1);
    expect(acme.problems, isEmpty);

    acme.badNoncesToSend = 3; // twice in a row: given up, with the reason
    acme.badNoncesSent = 0;
    expect((await fetch(['127.0.0.1'])).problem, CertificateProblem.other);
  }, skip: _hasOpenssl ? false : 'openssl not found');

  test('a failed check says whether door 80 was closed, silent or answered by something else', () async {
    for (final (detail, type, problem) in [
      (
        '127.0.0.1: Fetching http://127.0.0.1/.well-known/acme-challenge/x: Connection refused', 'connection', //
        CertificateProblem.doorClosed,
      ),
      (
        '127.0.0.1: Fetching http://127.0.0.1/.well-known/acme-challenge/x: Timeout during connect (likely firewall problem)',
        'connection',
        CertificateProblem.doorNoAnswer,
      ),
      (
        '127.0.0.1: Invalid response from http://127.0.0.1/.well-known/acme-challenge/x: 404',
        'unauthorized',
        CertificateProblem.wrongAnswer,
      ),
    ]) {
      acme.authzStatus.clear();
      acme.tokens.clear();
      cleaned.clear();
      acme.challengeError = {'type': 'urn:ietf:params:acme:error:$type', 'detail': detail, 'status': 400};
      final outcome = await fetch(['127.0.0.1']);
      expect(outcome.problem, problem, reason: detail);
      expect(outcome.message, "Let's Encrypt: $detail");
      expect(cleaned, acme.tokens, reason: 'the token is taken down after a failed check too');
    }
    expect(acme.problems, isEmpty);
  });

  test('rate limits and refused addresses have their own reasons', () async {
    acme.orderRefusal = (
      429,
      {'Retry-After': '3600'},
      {'type': 'urn:ietf:params:acme:error:rateLimited', 'detail': 'too many certificates'},
    );
    var outcome = await fetch(['127.0.0.1']);
    expect(outcome.problem, CertificateProblem.rateLimited);
    expect(outcome.retryAt!.difference(DateTime.now()).inMinutes, inInclusiveRange(58, 60));

    acme.orderRefusal = (400, {}, {'type': 'urn:ietf:params:acme:error:rejectedIdentifier', 'detail': 'private'});
    outcome = await fetch(['127.0.0.1']);
    expect(outcome.problem, CertificateProblem.addressRejected);
    expect(outcome.message, "Let's Encrypt: private");

    expect((await fetch(['example.com'])).problem, CertificateProblem.addressRejected);
    expect(acme.problems, isEmpty);
  });

  test('Let\'s Encrypt out of reach and steps that take too long', () async {
    var outcome = await fetchCertificate(
      folder: certs,
      addresses: ['127.0.0.1'],
      directoryUrl: 'http://127.0.0.1:1/dir',
      present: (_, _) async {},
      cleanup: (_) async {},
    );
    expect(outcome.problem, CertificateProblem.noConnection);

    acme.challengeError = null;
    outcome = await fetchCertificate(
      folder: certs,
      addresses: ['127.0.0.1'],
      directoryUrl: '${acme.base}/dir',
      timeout: const Duration(seconds: 1),
      pollEvery: const Duration(seconds: 5),
      present: (_, _) async {},
      cleanup: (_) async {},
    );
    expect(outcome.problem, CertificateProblem.timedOut);
  });

  test('renews when less than half of the lifetime is left', () {
    final start = DateTime.utc(2026, 12, 1);
    final cert = SavedCertificate('x', start, start.add(const Duration(days: 6)), const []);
    expect(cert.needsRenewal(start.add(const Duration(days: 2, hours: 23))), isFalse);
    expect(cert.needsRenewal(start.add(const Duration(days: 3))), isTrue);
    expect(cert.needsRenewal(start.add(const Duration(days: 7))), isTrue);
    expect(SavedCertificate.load(Directory('${dir.path}/none')), isNull);
  });

  // Let's Encrypt's own test server, when PEBBLE_BIN names it (config: PEBBLE_CONFIG, else cfg/pebble-local.json next
  // to the binary; its http-01 checks connect to 127.0.0.1:5002).
  final pebble = Platform.environment['PEBBLE_BIN'] ?? '';
  test('the whole flow against Pebble', () async {
    final config = Platform.environment['PEBBLE_CONFIG'] ?? '${File(pebble).parent.path}/cfg/pebble-local.json';
    final minica = '${File(config).parent.path}/test_certs_pebble.minica.pem';
    final process = await Process.start(
      pebble,
      ['-config', config],
      environment: {'PEBBLE_VA_NOSLEEP': '1', 'PEBBLE_WFE_NONCEREJECT': '0'},
    );
    final log = StringBuffer();
    process.stdout.transform(utf8.decoder).listen(log.write);
    process.stderr.transform(utf8.decoder).listen(log.write);
    final tokens = await HttpServer.bind(InternetAddress.loopbackIPv4, 5002);
    tokens.listen((r) {
      final token = r.uri.pathSegments.last;
      r.response.statusCode = served.containsKey(token) ? 200 : 404;
      r.response.write(served[token] ?? '');
      r.response.close();
    });
    final client = HttpClient(context: SecurityContext(withTrustedRoots: false)..setTrustedCertificates(minica));
    try {
      for (var i = 0; !log.toString().contains('Listening on'); i++) {
        if (i > 100) fail('Pebble did not start: $log');
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      final outcome = await fetchCertificate(
        folder: certs,
        addresses: ['127.0.0.1'],
        directoryUrl: 'https://127.0.0.1:14000/dir',
        httpClient: client,
        timeout: const Duration(minutes: 1),
        present: (token, keyAuthorization) async => served[token] = keyAuthorization,
        cleanup: (token) async => served.remove(token),
      );
      expect(outcome.message, '', reason: '$log');
      final cert = outcome.certificate!;
      // The shortlived profile: 6 days (Pebble's last second is inclusive).
      expect(cert.notAfter.difference(cert.notBefore).inMinutes, inInclusiveRange(6 * 24 * 60 - 1, 6 * 24 * 60));
      expect(served, isEmpty);
      final text = await _openssl(dir, ['x509', '-in', cert.chainPath, '-noout', '-ext', 'subjectAltName']);
      expect(text, contains('IP Address:127.0.0.1'));
      cert.securityContext();
      // ignore: avoid_print
      print('Pebble issued: ${text.trim().replaceAll('\n', ' ')}, ${cert.notBefore} .. ${cert.notAfter}');
    } finally {
      client.close(force: true);
      await tokens.close(force: true);
      Process.killPid(process.pid);
      await process.exitCode;
    }
  }, skip: pebble.isEmpty || !File(pebble).existsSync() ? 'PEBBLE_BIN not set' : (_hasOpenssl ? false : 'no openssl'));
}
