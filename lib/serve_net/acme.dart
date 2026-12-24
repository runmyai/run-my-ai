import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:math';

import 'package:crypto/crypto.dart' show sha256;
import 'package:meta/meta.dart';
import 'package:pointycastle/export.dart';

/// Let's Encrypt's ACME directories (RFC 8555). Staging issues certificates no browser trusts, for trying the steps out
/// without using up the real limits.
const letsEncryptProduction = 'https://acme-v02.api.letsencrypt.org/directory';
const letsEncryptStaging = 'https://acme-staging-v02.api.letsencrypt.org/directory';

/// How Let's Encrypt checks that this PC answers on the address: http-01 fetches a token over plain http on door 80;
/// tls-alpn-01 (RFC 8737, for IP addresses RFC 8738) opens a TLS connection on door 443 that asks for `acme-tls/1`
/// and looks at the certificate it gets ([tlsAlpnCertificate]).
enum CertificateCheck { http01, tlsAlpn01 }

/// Why a certificate could not be had, for the message the app shows.
enum CertificateProblem {
  /// Let's Encrypt reached the address, but nothing took the connection on the check's door (the router door is not
  /// open, or nothing listens behind it).
  doorClosed,

  /// Let's Encrypt got no answer on the check's door in time (a firewall, or the internet provider drops incoming
  /// connections).
  doorNoAnswer,

  /// Something answered on the check's door, but not with our token or certificate (another device or program has
  /// that door).
  wrongAnswer,

  /// Let's Encrypt refuses for now: too many certificates or failed tries for this address (see
  /// [CertificateOutcome.retryAt]).
  rateLimited,

  /// Let's Encrypt does not issue for this address (not a public address, or not allowed).
  addressRejected,

  /// Let's Encrypt itself could not be reached from this PC.
  noConnection,

  /// The steps took longer than allowed.
  timedOut,

  /// Anything else; the message has Let's Encrypt's own words.
  other,
}

/// What [fetchCertificate] ended with: the saved certificate, or the problem with a message and, when Let's Encrypt
/// says so, when to try again.
class CertificateOutcome {
  const CertificateOutcome.ok(SavedCertificate this.certificate) : problem = null, message = '', retryAt = null;
  const CertificateOutcome.failed(CertificateProblem this.problem, this.message, {this.retryAt}) : certificate = null;

  final SavedCertificate? certificate;
  final CertificateProblem? problem;
  final String message;
  final DateTime? retryAt;
}

/// A certificate kept in a folder: the chain and its private key as PEM (file mode 0600 off Windows), and
/// `certificate.json` with its dates and addresses.
class SavedCertificate {
  const SavedCertificate(this.folder, this.notBefore, this.notAfter, this.addresses, {DateTime? checked})
    : checked = checked ?? notBefore;

  final String folder;
  final DateTime notBefore;
  final DateTime notAfter;

  /// When Let's Encrypt checked the address from the internet for it (its own start date is set an hour earlier).
  final DateTime checked;

  /// The IP addresses it is for, in their usual text form.
  final List<String> addresses;

  String get chainPath => '$folder${Platform.pathSeparator}certificate.pem';
  String get keyPath => '$folder${Platform.pathSeparator}certificate-key.pem';

  /// Whether to fetch a new one: less than half of its lifetime is left (Let's Encrypt's short-lived ones last about 6
  /// days, so about 3 days in).
  bool needsRenewal([DateTime? now]) =>
      !(now ?? DateTime.now()).isBefore(notBefore.add(notAfter.difference(notBefore) ~/ 2));

  /// A TLS setup serving this certificate. Throws [TlsException] when the files do not load (deleted or half
  /// written): fetch a new one then.
  SecurityContext securityContext() => SecurityContext()
    ..useCertificateChainBytes(File(chainPath).readAsBytesSync())
    ..usePrivateKeyBytes(File(keyPath).readAsBytesSync());

  /// The certificate saved in [folder], or null when there is none (or its record does not read).
  static SavedCertificate? load(Directory folder) {
    try {
      final json = jsonDecode(File(_recordPath(folder.path)).readAsStringSync());
      return SavedCertificate(
        folder.path,
        DateTime.parse(json['notBefore'] as String),
        DateTime.parse(json['notAfter'] as String),
        [for (final a in json['addresses'] as List) a as String],
        checked: json['checked'] is String ? DateTime.tryParse(json['checked'] as String) : null,
      );
    } on Object {
      return null;
    }
  }

  static String _recordPath(String folder) => '$folder${Platform.pathSeparator}certificate.json';
}

/// Gets a Let's Encrypt certificate for the IP [addresses] (IPv4 and / or IPv6) and saves it in [folder], next to the
/// account key (made once, kept there). Let's Encrypt checks each address the [check] way: http-01 fetches
/// `http://<address>/.well-known/acme-challenge/<token>` on door 80, which must answer with the key authorization;
/// tls-alpn-01 connects on door 443 asking for `acme-tls/1`, which must be answered with [tlsAlpnCertificate] of the
/// key authorization. [present] is called before each check (serve it) and [cleanup] after. IP certificates come only
/// with the `shortlived` profile (about 6 days). [httpClient]: one of the caller's (it is not closed), e.g. one that
/// trusts a test directory's own certificate. Never throws: a failure comes back with its reason.
Future<CertificateOutcome> fetchCertificate({
  required Directory folder,
  required List<String> addresses,
  required Future<void> Function(String token, String keyAuthorization) present,
  required Future<void> Function(String token) cleanup,
  CertificateCheck check = CertificateCheck.http01,
  String directoryUrl = letsEncryptProduction,
  Duration timeout = const Duration(minutes: 5),
  @visibleForTesting Duration pollEvery = const Duration(seconds: 2),
  HttpClient? httpClient,
}) async {
  final client = httpClient ?? (HttpClient()..connectionTimeout = const Duration(seconds: 20));
  try {
    final ips = [
      for (final a in addresses)
        if (InternetAddress.tryParse(a.trim()) case final ip?)
          InternetAddress.fromRawAddress(ip.rawAddress) // the usual short form, e.g. 2001:db8::1
        else
          throw _Failure(CertificateProblem.addressRejected, '"$a" is not an IP address.'),
    ];
    if (ips.isEmpty) throw const _Failure(CertificateProblem.addressRejected, 'No address to get a certificate for.');
    final acme = _Acme(client, await _accountKey(folder), DateTime.now().add(timeout), pollEvery, check);
    await acme.start(Uri.parse(directoryUrl));
    final certificateKey = _newKey();
    final chain = await acme.issue(ips, certificateKey, present, cleanup);
    return CertificateOutcome.ok(await _save(folder, ips, chain, certificateKey));
  } on _Failure catch (f) {
    return CertificateOutcome.failed(f.problem, f.message, retryAt: f.retryAt);
  } on TimeoutException {
    return const CertificateOutcome.failed(CertificateProblem.timedOut, "Let's Encrypt's checks took too long.");
  } on IOException catch (e) {
    return CertificateOutcome.failed(CertificateProblem.noConnection, "Let's Encrypt could not be reached ($e).");
  } on Object catch (e) {
    return CertificateOutcome.failed(CertificateProblem.other, 'The certificate could not be fetched ($e).');
  } finally {
    if (httpClient == null) client.close(force: true);
  }
}

class _Failure implements Exception {
  const _Failure(this.problem, this.message, {this.retryAt});

  final CertificateProblem problem;
  final String message;
  final DateTime? retryAt;
}

/// The failure an ACME problem document ([json], RFC 8555 section 6.7) stands for.
_Failure _fromProblem(Object? json, HttpHeaders? headers, String fallback) {
  final type = json is Map && json['type'] is String
      ? (json['type'] as String).replaceFirst('urn:ietf:params:acme:error:', '')
      : '';
  final detail = json is Map && json['detail'] is String ? json['detail'] as String : '';
  final problem = switch (type) {
    'rateLimited' => CertificateProblem.rateLimited,
    'rejectedIdentifier' || 'unsupportedIdentifier' || 'caa' || 'invalidProfile' => CertificateProblem.addressRejected,
    // Let's Encrypt's words: "Connection refused", "Timeout during connect (likely firewall problem)".
    'connection' when detail.toLowerCase().contains('refused') => CertificateProblem.doorClosed,
    'connection' => CertificateProblem.doorNoAnswer,
    // 'tls': something answered on the door, but its TLS was not what the check expects.
    'unauthorized' || 'incorrectResponse' || 'tls' => CertificateProblem.wrongAnswer,
    _ => CertificateProblem.other,
  };
  final wait = _retryAfter(headers);
  return _Failure(
    problem,
    detail.isEmpty ? fallback : "Let's Encrypt: $detail",
    retryAt: wait == null ? null : DateTime.now().add(wait),
  );
}

/// The wait a Retry-After header asks for (seconds or a date), if any.
Duration? _retryAfter(HttpHeaders? headers) {
  final value = headers?.value('retry-after');
  if (value == null) return null;
  if (int.tryParse(value.trim()) case final seconds?) return Duration(seconds: seconds);
  try {
    return HttpDate.parse(value).difference(DateTime.now());
  } on HttpException {
    return null;
  }
}

class _Reply {
  _Reply(this.status, this.headers, this.body);

  final int status;
  final HttpHeaders headers;
  final String body;

  Map<String, dynamic> get map => jsonDecode(body) as Map<String, dynamic>;

  Object? get jsonOrNull {
    try {
      return jsonDecode(body);
    } on FormatException {
      return null;
    }
  }
}

/// One run of the ACME steps with one account key.
class _Acme {
  _Acme(this.client, this.key, this.deadline, this.pollEvery, this.check);

  final HttpClient client;
  final ECPrivateKey key;
  final DateTime deadline;
  final Duration pollEvery;
  final CertificateCheck check;
  Map<String, dynamic> directory = const {};
  String? nonce;
  String? account;

  String _url(String name) =>
      directory[name] as String? ??
      (throw _Failure(CertificateProblem.other, "Let's Encrypt's directory has no $name."));

  /// Reads the directory and finds (or makes) the account of [key]: newAccount with a key that already has one answers
  /// with that account (RFC 8555 section 7.3.1), so no account address needs keeping.
  Future<void> start(Uri url) async {
    final reply = await _send('GET', url);
    if (reply.status != 200) {
      throw _fromProblem(reply.jsonOrNull, reply.headers, "Let's Encrypt answered with error ${reply.status}.");
    }
    directory = reply.map;
    final profiles = directory['meta'] is Map ? (directory['meta'] as Map)['profiles'] : null;
    if (profiles is Map && !profiles.containsKey('shortlived')) {
      throw const _Failure(CertificateProblem.other, "Let's Encrypt does not offer short-lived certificates here.");
    }
    final created = await _post(_url('newAccount'), {'termsOfServiceAgreed': true}, withKey: true);
    account =
        created.headers.value('location') ??
        (throw const _Failure(CertificateProblem.other, "Let's Encrypt did not name the account."));
  }

  /// Orders a certificate for [ips], passes every address's check and returns the PEM chain for [certificateKey].
  Future<String> issue(
    List<InternetAddress> ips,
    ECPrivateKey certificateKey,
    Future<void> Function(String token, String keyAuthorization) present,
    Future<void> Function(String token) cleanup,
  ) async {
    final created = await _post(_url('newOrder'), {
      'identifiers': [
        for (final ip in ips) {'type': 'ip', 'value': ip.address},
      ],
      'profile': 'shortlived',
    });
    final orderUrl =
        created.headers.value('location') ??
        (throw const _Failure(CertificateProblem.other, "Let's Encrypt did not name the order."));
    final order = created.map;
    for (final url in order['authorizations'] as List) {
      await _authorize(url as String, present, cleanup);
    }
    var reply = await _post(order['finalize'] as String, {'csr': _b64(_csr(ips, certificateKey))});
    while (reply.map['status'] != 'valid') {
      if (reply.map['status'] == 'invalid') {
        throw _fromProblem(reply.map['error'], null, "Let's Encrypt did not issue the certificate.");
      }
      reply = await _poll(orderUrl, reply);
    }
    final chain = await _post(reply.map['certificate'] as String, null, accept: 'application/pem-certificate-chain');
    if (!chain.body.contains('-----BEGIN CERTIFICATE-----')) {
      throw const _Failure(CertificateProblem.other, "Let's Encrypt's answer was not a certificate.");
    }
    return chain.body;
  }

  /// Passes the [check] of the authorization at [url] (nothing to do when it is valid already).
  Future<void> _authorize(
    String url,
    Future<void> Function(String token, String keyAuthorization) present,
    Future<void> Function(String token) cleanup,
  ) async {
    var reply = await _post(url, null);
    if (reply.map['status'] == 'valid') return;
    final type = check == CertificateCheck.http01 ? 'http-01' : 'tls-alpn-01';
    Map<String, dynamic>? ours(_Reply r) => [
      for (final c in r.map['challenges'] as List)
        if (c is Map<String, dynamic> && c['type'] == type) c,
    ].firstOrNull;
    final challenge =
        ours(reply) ??
        (throw _Failure(CertificateProblem.other, "Let's Encrypt offered no $type check for this address."));
    final token = challenge['token'] as String;
    try {
      try {
        await present(token, '$token.${_thumbprint(key)}');
      } on Object catch (e) {
        throw _Failure(CertificateProblem.other, 'The check could not be served on this PC ($e).');
      }
      await _post(challenge['url'] as String, <String, dynamic>{});
      while (true) {
        switch (reply.map['status']) {
          case 'valid':
            return;
          case 'invalid' || 'deactivated' || 'expired' || 'revoked':
            throw _fromProblem(ours(reply)?['error'], null, "Let's Encrypt could not check this address.");
        }
        reply = await _poll(url, reply);
      }
    } finally {
      try {
        await cleanup(token);
      } on Object {
        // The check is over either way; a token left served does no harm.
      }
    }
  }

  /// Waits as [last] asks (Retry-After, else [pollEvery]) and reads [url] again.
  Future<_Reply> _poll(String url, _Reply last) async {
    final wait = _retryAfter(last.headers) ?? pollEvery;
    if (DateTime.now().add(wait).isAfter(deadline)) throw TimeoutException(null);
    await Future<void>.delayed(wait);
    return _post(url, null);
  }

  /// A signed request (JWS, ES256) with [payload]; null [payload] = POST-as-GET. [withKey] sends the public key instead
  /// of the account address (newAccount). A rejected nonce is retried once with the fresh one that came with it.
  Future<_Reply> _post(
    String url,
    Object? payload, {
    bool withKey = false,
    String? accept,
    bool retried = false,
  }) async {
    if (nonce == null) await _send('HEAD', Uri.parse(_url('newNonce')));
    final header = {
      'alg': 'ES256',
      'nonce': nonce ?? (throw const _Failure(CertificateProblem.other, "Let's Encrypt gave no nonce.")),
      'url': url,
      if (withKey) 'jwk': _jwk(key) else 'kid': account,
    };
    nonce = null;
    final protected = _b64(utf8.encode(jsonEncode(header)));
    final body = payload == null ? '' : _b64(utf8.encode(jsonEncode(payload)));
    final signature = _sign(key, utf8.encode('$protected.$body'));
    final jws = jsonEncode({
      'protected': protected,
      'payload': body,
      'signature': _b64([..._unsigned(signature.r, 32), ..._unsigned(signature.s, 32)]),
    });
    final reply = await _send('POST', Uri.parse(url), body: utf8.encode(jws), accept: accept);
    if (reply.status < 400) return reply;
    final problem = reply.jsonOrNull;
    if (!retried && problem is Map && problem['type'] == 'urn:ietf:params:acme:error:badNonce') {
      return _post(url, payload, withKey: withKey, accept: accept, retried: true);
    }
    throw _fromProblem(problem, reply.headers, "Let's Encrypt answered with error ${reply.status}.");
  }

  /// One plain HTTP request; keeps the Replay-Nonce that comes with any answer.
  Future<_Reply> _send(String method, Uri url, {List<int>? body, String? accept}) {
    final left = deadline.difference(DateTime.now());
    if (left.isNegative) throw TimeoutException(null);
    return Future(() async {
      final request = await client.openUrl(method, url);
      if (accept != null) request.headers.set(HttpHeaders.acceptHeader, accept);
      if (body != null) {
        request.headers.contentType = ContentType('application', 'jose+json');
        request.contentLength = body.length;
        request.add(body);
      }
      final response = await request.close();
      final text = await response.transform(utf8.decoder).join();
      nonce = response.headers.value('replay-nonce') ?? nonce;
      return _Reply(response.statusCode, response.headers, text);
    }).timeout(left);
  }
}

/// The account key kept in [folder] (`account-key.json`, the private number as base64url), made on first use; a file
/// that does not read is replaced (a new key is just a new account).
Future<ECPrivateKey> _accountKey(Directory folder) async {
  final file = File('${folder.path}${Platform.pathSeparator}account-key.json');
  try {
    final d = (jsonDecode(await file.readAsString()) as Map)['d'] as String;
    return ECPrivateKey(_bigInt(base64Url.decode(base64Url.normalize(d))), _curve);
  } on Object {
    final key = _newKey();
    await _writePrivate(file, utf8.encode(jsonEncode({'d': _b64(_unsigned(key.d!, 32))})));
    return key;
  }
}

Future<SavedCertificate> _save(Directory folder, List<InternetAddress> ips, String chain, ECPrivateKey key) async {
  final leaf = RegExp(r'-----BEGIN CERTIFICATE-----([^-]+)-----END CERTIFICATE-----').firstMatch(chain)!;
  final (notBefore, notAfter) = _validity(base64.decode(leaf[1]!.replaceAll(RegExp(r'\s'), '')));
  final saved = SavedCertificate(folder.path, notBefore, notAfter, [
    for (final ip in ips) ip.address,
  ], checked: DateTime.now().toUtc());
  // The record goes first and last: removed before the pair is replaced and written after, so a save stopped half way
  // leaves no record, and [SavedCertificate.load] then answers null (fetch again) instead of a mismatched pair.
  try {
    await File(SavedCertificate._recordPath(folder.path)).delete();
  } on FileSystemException {
    // none yet
  }
  await _writePrivate(File(saved.chainPath), utf8.encode(chain));
  await _writePrivate(File(saved.keyPath), utf8.encode(_pem('EC PRIVATE KEY', _sec1(key))));
  await _writePrivate(
    File(SavedCertificate._recordPath(folder.path)),
    utf8.encode(
      jsonEncode({
        'notBefore': notBefore.toIso8601String(),
        'notAfter': notAfter.toIso8601String(),
        'addresses': saved.addresses,
        'checked': saved.checked.toIso8601String(),
      }),
    ),
  );
  return saved;
}

/// Writes [bytes] to [file], readable by this user only off Windows (made empty and 0600 before the secret goes in).
/// Written next to it first and then renamed over it, so a stopped save leaves the old file whole, never half of one.
Future<void> _writePrivate(File file, List<int> bytes) async {
  await file.parent.create(recursive: true);
  final part = File('${file.path}.part');
  if (!Platform.isWindows) {
    await part.writeAsBytes(const []);
    await Process.run('chmod', ['600', part.path]);
  }
  await part.writeAsBytes(bytes, flush: true);
  await part.rename(file.path);
}

// --- Keys, signatures and the little DER the CSR and the key file need ---

final _curve = ECCurve_secp256r1();
final _random = Random.secure();

ECPrivateKey _newKey() {
  final seed = FortunaRandom()
    ..seed(KeyParameter(Uint8List.fromList([for (var i = 0; i < 32; i++) _random.nextInt(256)])));
  final generator = ECKeyGenerator()..init(ParametersWithRandom(ECKeyGeneratorParameters(_curve), seed));
  return generator.generateKeyPair().privateKey;
}

/// ECDSA P-256 with SHA-256, k from the key and the data (RFC 6979), so signing needs no random numbers.
ECSignature _sign(ECPrivateKey key, List<int> data) => (ECDSASigner(
  SHA256Digest(),
  HMac(SHA256Digest(), 64),
)..init(true, PrivateKeyParameter<ECPrivateKey>(key))).generateSignature(Uint8List.fromList(data)) as ECSignature;

/// The public point of [key], uncompressed (04 || x || y).
List<int> _point(ECPrivateKey key) {
  final q = (_curve.G * key.d)!;
  return [4, ..._unsigned(q.x!.toBigInteger()!, 32), ..._unsigned(q.y!.toBigInteger()!, 32)];
}

/// The public key as a JWK, its members in the order RFC 7638 hashes them.
Map<String, String> _jwk(ECPrivateKey key) {
  final p = _point(key);
  return {'crv': 'P-256', 'kty': 'EC', 'x': _b64(p.sublist(1, 33)), 'y': _b64(p.sublist(33))};
}

/// The JWK thumbprint (RFC 7638): SHA-256 of the JWK's members in order without spaces, base64url.
String _thumbprint(ECPrivateKey key) => _b64(sha256.convert(utf8.encode(jsonEncode(_jwk(key)))).bytes);

String _b64(List<int> bytes) => base64Url.encode(bytes).replaceAll('=', '');

Uint8List _unsigned(BigInt v, int length) =>
    Uint8List.fromList([for (var i = length - 1; i >= 0; i--) ((v >> (8 * i)) & BigInt.from(0xff)).toInt()]);

BigInt _bigInt(List<int> bytes) => bytes.fold(BigInt.zero, (v, b) => (v << 8) | BigInt.from(b));

List<int> _der(int tag, List<int> value) {
  final n = value.length;
  return [
    tag,
    if (n < 0x80) n else if (n < 0x100) ...[0x81, n] else ...[0x82, n >> 8, n & 0xff],
    ...value,
  ];
}

List<int> _seq(List<List<int>> parts) => _der(0x30, [for (final p in parts) ...p]);

List<int> _int(BigInt v) => _der(0x02, _unsigned(v, (v.bitLength + 8) ~/ 8));

const _oidEcPublicKey = [0x06, 0x07, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01];
const _oidP256 = [0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07];
const _oidEcdsaSha256 = [0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x04, 0x03, 0x02];
const _oidExtensionRequest = [0x06, 0x09, 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x09, 0x0e];
const _oidSubjectAltName = [0x06, 0x03, 0x55, 0x1d, 0x11];

/// A PKCS#10 request for [ips] signed by [key]: no subject, the addresses as iPAddress alternative names (Let's Encrypt
/// takes the names from there).
List<int> _csr(List<InternetAddress> ips, ECPrivateKey key) {
  final names = _seq([for (final ip in ips) _der(0x87, ip.rawAddress)]);
  final info = _seq([
    _der(0x02, [0]),
    _seq([]),
    _seq([
      _seq([_oidEcPublicKey, _oidP256]),
      _der(0x03, [0, ..._point(key)]),
    ]),
    _der(0xa0, [
      ..._seq([
        _oidExtensionRequest,
        _der(0x31, [
          ..._seq([
            _seq([_oidSubjectAltName, _der(0x04, names)]),
          ]),
        ]),
      ]),
    ]),
  ]);
  final s = _sign(key, info);
  return _seq([
    info,
    _seq([_oidEcdsaSha256]),
    _der(0x03, [
      0,
      ..._seq([_int(s.r), _int(s.s)]),
    ]),
  ]);
}

const _oidCommonName = [0x06, 0x03, 0x55, 0x04, 0x03];
const _oidAcmeIdentifier = [0x06, 0x08, 0x2b, 0x06, 0x01, 0x05, 0x05, 0x07, 0x01, 0x1f];

/// The certificate tls-alpn-01's check must get (RFC 8737 section 3, RFC 8738 section 6): self-signed with a new P-256
/// key, [ip] as its iPAddress alternative name, and the critical acmeIdentifier extension holding the SHA-256 of
/// [keyAuthorization]. Valid from an hour ago for a day: it is shown only while one check runs. The chain and key as
/// PEM.
({String chain, String key}) tlsAlpnCertificate(InternetAddress ip, String keyAuthorization) {
  final key = _newKey();
  final now = DateTime.now().toUtc();
  String utc(DateTime t) =>
      [t.year % 100, t.month, t.day, t.hour, t.minute, t.second].map((v) => '$v'.padLeft(2, '0')).join();
  final name = _seq([
    _der(0x31, [
      ..._seq([_oidCommonName, _der(0x0c, utf8.encode('acme-tls/1'))]),
    ]),
  ]);
  final serial = _bigInt([for (var i = 0; i < 16; i++) _random.nextInt(256)]) >> 1; // positive, at most 127 bits
  final tbs = _seq([
    _der(0xa0, _der(0x02, [2])), // version 3
    _int(serial),
    _seq([_oidEcdsaSha256]),
    name,
    _seq([
      _der(0x17, ascii.encode('${utc(now.subtract(const Duration(hours: 1)))}Z')),
      _der(0x17, ascii.encode('${utc(now.add(const Duration(days: 1)))}Z')),
    ]),
    name,
    _seq([
      _seq([_oidEcPublicKey, _oidP256]),
      _der(0x03, [0, ..._point(key)]),
    ]),
    _der(
      0xa3,
      _seq([
        _seq([
          _oidSubjectAltName,
          _der(0x04, _seq([_der(0x87, ip.rawAddress)])),
        ]),
        _seq([
          _oidAcmeIdentifier,
          _der(0x01, [0xff]), // critical
          _der(0x04, _der(0x04, sha256.convert(utf8.encode(keyAuthorization)).bytes)),
        ]),
      ]),
    ),
  ]);
  final s = _sign(key, tbs);
  final certificate = _seq([
    tbs,
    _seq([_oidEcdsaSha256]),
    _der(0x03, [
      0,
      ..._seq([_int(s.r), _int(s.s)]),
    ]),
  ]);
  return (chain: _pem('CERTIFICATE', certificate), key: _pem('EC PRIVATE KEY', _sec1(key)));
}

/// A TLS setup serving [tlsAlpnCertificate] that agrees to `acme-tls/1` (the check fails without it).
SecurityContext tlsAlpnContext(InternetAddress ip, String keyAuthorization) {
  final c = tlsAlpnCertificate(ip, keyAuthorization);
  return SecurityContext(withTrustedRoots: false)
    ..useCertificateChainBytes(utf8.encode(c.chain))
    ..usePrivateKeyBytes(utf8.encode(c.key))
    ..setAlpnProtocols(const ['acme-tls/1'], true);
}

/// [key] as an SEC 1 ECPrivateKey (PEM "EC PRIVATE KEY", which BoringSSL and OpenSSL read).
List<int> _sec1(ECPrivateKey key) => _seq([
  _der(0x02, [1]),
  _der(0x04, _unsigned(key.d!, 32)),
  _der(0xa0, _oidP256),
  _der(0xa1, _der(0x03, [0, ..._point(key)])),
]);

String _pem(String label, List<int> der) {
  final text = base64.encode(der);
  return '-----BEGIN $label-----\n'
      '${[for (var i = 0; i < text.length; i += 64) text.substring(i, min(i + 64, text.length))].join('\n')}\n'
      '-----END $label-----\n';
}

/// The validity dates of a DER certificate (tbsCertificate: [version], serial, signature, issuer, validity).
(DateTime, DateTime) _validity(List<int> der) {
  (int tag, int start, int end) tlv(int at) {
    var length = der[at + 1], start = at + 2;
    if (length >= 0x80) {
      final count = length & 0x7f;
      length = 0;
      for (var i = 0; i < count; i++) {
        length = length << 8 | der[start++];
      }
    }
    return (der[at], start, start + length);
  }

  DateTime time(int at) {
    final (tag, start, end) = tlv(at);
    var text = ascii.decode(der.sublist(start, end));
    if (tag == 0x17) text = '${int.parse(text.substring(0, 2)) < 50 ? '20' : '19'}$text'; // UTCTime: two-digit year
    return DateTime.parse('${text.substring(0, 8)}T${text.substring(8)}');
  }

  final tbs = tlv(tlv(0).$2);
  var at = tbs.$2;
  if (der[at] == 0xa0) at = tlv(at).$3;
  for (var i = 0; i < 3; i++) {
    at = tlv(at).$3;
  }
  final validity = tlv(at);
  return (time(validity.$2), time(tlv(validity.$2).$3));
}
