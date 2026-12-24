// Stand-ins for the router and Let's Encrypt in the hosting tests: nothing leaves this PC (loopback only).
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter_test/flutter_test.dart';
import 'package:runmyai/serve_net/acme.dart';
import 'package:runmyai/serve_net/hosting.dart';
import 'package:runmyai/serve_net/router_doors.dart';
import 'package:runmyai/system/serve_ports.dart';

bool _never() => false;

/// A router: every door opens unless [answers] says otherwise; the doors held are in [held] (outside door and kind ->
/// the port on this PC it leads to).
class FakeDoors implements RouterDoors {
  final answers = <(int, bool), DoorResult>{};
  final held = <(int, bool), int>{};
  final log = <String>[];
  var outside = InternetAddress('203.0.113.9');
  var address6 = InternetAddress('2001:db8::5');
  DoorResult? renewAnswer;
  List<Object?>? closedSaved;
  int free = 443;

  /// The port the last free-port search started from.
  int? searchedFrom;

  /// The time the router granted the doors for (PCP / NAT-PMP); null: none such held.
  Duration? lease;

  /// The router does not answer when the doors are closed: they stay held.
  var closeFails = false;

  @override
  Future<DoorResult> open({required int outsidePort, required int insidePort, required bool ipv6}) async {
    log.add('open $outsidePort${ipv6 ? ' v6' : ''}');
    final r =
        answers[(outsidePort, ipv6)] ??
        (ipv6
            ? DoorResult.open(address6, insidePort, DoorProtocol.pcp)
            : DoorResult.open(outside, outsidePort, DoorProtocol.upnp));
    if (r.ok && r.protocol != DoorProtocol.direct) held[(outsidePort, ipv6)] = insidePort;
    return r;
  }

  var refusing = false;

  @override
  void refuseMore() => refusing = true;

  @override
  Future<List<DoorResult>> renew() async {
    log.add('renew');
    return [
      for (final (port, ipv6) in held.keys)
        renewAnswer ??
            (ipv6
                ? DoorResult.open(address6, port, DoorProtocol.pcp)
                : DoorResult.open(outside, port, DoorProtocol.upnp)),
    ];
  }

  @override
  Future<void> close() async {
    log.add('close');
    if (!closeFails) held.clear();
  }

  @override
  Duration? get shortestLease => held.isEmpty ? null : lease;

  @override
  Future<void> closeOne({required int outsidePort, required bool ipv6}) async {
    log.add('close $outsidePort${ipv6 ? ' v6' : ''}');
    held.remove((outsidePort, ipv6));
  }

  @override
  List<Map<String, Object?>> get saved => [
    for (final MapEntry(key: (port, ipv6), value: inside) in held.entries)
      {'outsidePort': port, 'ipv6': ipv6, 'insidePort': inside, 'protocol': 'upnp'},
  ];

  @override
  Future<void> closeSaved(List<Object?> records) async => closedSaved = records;

  @override
  Future<InternetAddress?> outsideAddress() async => outside;

  @override
  Future<int> freeOutsidePort({int preferred = 443}) async {
    searchedFrom = preferred;
    return free;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A self-signed certificate for 127.0.0.1 and ::1 made with openssl (null when openssl is missing).
Future<({String chain, String key})?> makeTestCertificate(Directory dir) async {
  try {
    final r = await Process.run('openssl', [
      'req', '-x509', '-newkey', 'ec', '-pkeyopt', 'ec_paramgen_curve:P-256', '-nodes', '-days', '7', //
      '-subj', '/CN=test', '-addext', 'subjectAltName=IP:127.0.0.1,IP:::1',
      '-keyout', '${dir.path}/key.pem', '-out', '${dir.path}/cert.pem',
    ]);
    if (r.exitCode != 0) return null;
  } on ProcessException {
    return null;
  }
  return (chain: File('${dir.path}/cert.pem').readAsStringSync(), key: File('${dir.path}/key.pem').readAsStringSync());
}

/// Let's Encrypt: checks that the token is served behind the router's door 80 (when one is open), or for tls-alpn-01
/// that the certificate with the token's hash is served behind door [tlsDoor] (when a router door or [directTls] leads
/// there), then "issues" [certificate] for the addresses asked, or ends with [failFor] the check, else [failWith].
class FakeAcme {
  FakeAcme(this.doors, this.certificate);

  final FakeDoors doors;
  final ({String chain, String key}) certificate;
  final asked = <List<String>>[];

  /// The way each run was asked to check.
  final checks = <CertificateCheck>[];
  CertificateOutcome? failWith;
  final failFor = <CertificateCheck, CertificateOutcome>{};

  /// The outside door the tls-alpn-01 check comes in on (443 in real life), and the port on this PC it reaches when no
  /// router door leads there (the PC listens on it itself).
  int tlsDoor = 443;
  int? directTls;
  Completer<void>? hold;

  /// The connection to Let's Encrypt hosting gave the last run.
  HttpClient? client;

  /// When the next certificate starts (an old one: it needs renewing at once).
  DateTime? issuedAt;

  /// The check's port on this PC when no router door 80 is open (the PC listens on door 80 itself).
  int? direct;

  Future<CertificateOutcome> call({
    required Directory folder,
    required List<String> addresses,
    required Future<void> Function(String token, String keyAuthorization) present,
    required Future<void> Function(String token) cleanup,
    CertificateCheck check = CertificateCheck.http01,
    String directoryUrl = letsEncryptProduction,
    HttpClient? httpClient,
  }) async {
    asked.add(addresses);
    checks.add(check);
    client = httpClient;
    expect(directoryUrl, letsEncryptProduction);
    if (hold case final Completer<void> h) await h.future;
    final door80 = doors.held[(80, false)] ?? doors.held[(80, true)] ?? direct;
    final ipv6 = addresses.first.contains(':');
    final door443 = doors.held[(tlsDoor, ipv6)] ?? directTls;
    if (check == CertificateCheck.tlsAlpn01 && door443 != null) {
      await present('tok', 'tok.answer');
      try {
        X509Certificate? seen;
        final socket = await SecureSocket.connect(
          ipv6 ? '::1' : '127.0.0.1',
          door443,
          supportedProtocols: ['acme-tls/1'],
          onBadCertificate: (c) {
            seen = c;
            return true;
          },
        );
        expect(socket.selectedProtocol, 'acme-tls/1');
        socket.destroy();
        expect(
          _containsBytes(seen!.der, [
            ...[0x06, 0x08, 0x2b, 0x06, 0x01, 0x05, 0x05, 0x07, 0x01, 0x1f, 0x01, 0x01, 0xff, 0x04, 0x22, 0x04, 0x20],
            ...sha256.convert(utf8.encode('tok.answer')).bytes,
          ]),
          isTrue,
          reason: 'the tls-alpn-01 certificate carries the hash of the key authorization',
        );
      } finally {
        await cleanup('tok');
      }
    } else if (check == CertificateCheck.http01 && door80 != null) {
      await present('tok', 'tok.answer');
      final client = HttpClient();
      try {
        // The check comes over the kind of address the certificate is for.
        final host = addresses.first.contains(':') ? '[::1]' : '127.0.0.1';
        final res = await (await client.getUrl(Uri.parse('http://$host:$door80/.well-known/acme-challenge/tok')))
            .close();
        expect(await res.transform(utf8.decoder).join(), 'tok.answer', reason: 'the check is served behind door 80');
      } finally {
        client.close(force: true);
      }
      await cleanup('tok');
    }
    if ((failFor[check] ?? failWith) case final CertificateOutcome f) return f;
    folder.createSync(recursive: true);
    final from = issuedAt ?? DateTime.now().toUtc();
    final cert = SavedCertificate(folder.path, from, from.add(const Duration(days: 6)), addresses);
    File(cert.chainPath).writeAsStringSync(certificate.chain);
    File(cert.keyPath).writeAsStringSync(certificate.key);
    File('${folder.path}/certificate.json').writeAsStringSync(
      jsonEncode({
        'notBefore': cert.notBefore.toIso8601String(),
        'notAfter': cert.notAfter.toIso8601String(),
        'addresses': addresses,
      }),
    );
    return CertificateOutcome.ok(cert);
  }
}

bool _containsBytes(List<int> haystack, List<int> needle) {
  for (var i = 0; i + needle.length <= haystack.length; i++) {
    var j = 0;
    while (j < needle.length && haystack[i + j] == needle[j]) {
      j++;
    }
    if (j == needle.length) return true;
  }
  return false;
}

/// A free port on this PC.
Future<int> freePort() async {
  final s = await ServerSocket.bind(InternetAddress.anyIPv4, 0);
  final port = s.port;
  await s.close();
  return port;
}

/// Everything hosting reaches the system through, as stand-ins; [awake] counts the PC kept awake (+1) and let sleep
/// (-1).
class FakeNet {
  FakeNet(
    this.doors,
    this.acme, {
    this.checkDoor = 80,
    this.tlsDoor = 443,
    this.ports = const ServePorts(linux: _never),
  });

  final FakeDoors doors;
  final FakeAcme? acme;
  final int checkDoor, tlsDoor;
  final ServePorts ports;
  var awake = 0;
  var home = <InternetAddress>[InternetAddress('192.168.1.20')];
  var vpn = false;

  /// This PC has an IPv6 internet address.
  var has6 = true;

  /// Your network: the PC's only connections are VPNs.
  var vpnOnly = false;

  /// Manual: what the address lookup answers, how often it was asked, and how often it is asked while hosting.
  InternetAddress? public = InternetAddress('198.51.100.7');
  var lookups = 0;
  var lookUpEvery = const Duration(minutes: 30);

  /// How far this PC's clock is ahead of the real time (a PC that slept for days, or a wrong clock).
  var ahead = Duration.zero;

  /// What the outside try answers (null: the site can't be asked), and the ports it was asked for.
  OutsideTry? Function(int port) outside = (_) => null;
  final outsideTries = <int>[];

  ServeNet get net => ServeNet(
    doors: () => doors,
    fetch:
        acme?.call ??
        (({
          required folder,
          required addresses,
          required present,
          required cleanup,
          check = CertificateCheck.http01,
          directoryUrl = '',
          httpClient,
        }) => throw StateError('no certificate here')),
    keepAwake: () async {
      awake++;
      return () async => awake--;
    },
    readNetwork: () async =>
        (gateway: null, gateway6: null, address: doors.outside, addresses6: [if (has6) doors.address6], vpn: vpn),
    localAddresses: () async => home,
    vpnOnly: () async => vpnOnly,
    checkEvery: const Duration(hours: 1),
    checkDoor: checkDoor,
    tlsDoor: tlsDoor,
    ports: ports,
    publicAddress: () async {
      lookups++;
      return public;
    },
    lookUpEvery: lookUpEvery,
    clock: () => DateTime.now().add(ahead),
    outside: (port) async {
      outsideTries.add(port);
      return outside(port);
    },
  );
}
