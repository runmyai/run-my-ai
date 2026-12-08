// Hosting on the internet from start to renewal with Let's Encrypt's own test server (Pebble) in place of Let's
// Encrypt: the real certificate steps, the real check listener and the real https front door, all on loopback. Runs
// when PEBBLE_BIN names the binary; RUNMYAI_ACME_DIRECTORY and RUNMYAI_ACME_CA must point hosting at it:
//   PEBBLE_BIN=.../pebble RUNMYAI_ACME_DIRECTORY=https://127.0.0.1:14000/dir \
//   RUNMYAI_ACME_CA=.../cfg/test_certs_pebble.minica.pem flutter test test/serve_net/hosting_pebble_test.dart
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:runmyai/serve_net/acme.dart';
import 'package:runmyai/serve_net/gate.dart';
import 'package:runmyai/serve_net/hosting.dart';
import 'package:runmyai/serve_net/router_doors.dart';
import 'package:runmyai/system/serve_ports.dart';

import 'fake_net.dart';

bool _no() => false;

void main() {
  final pebble = Platform.environment['PEBBLE_BIN'] ?? '';
  final directory = Platform.environment['RUNMYAI_ACME_DIRECTORY'] ?? '';

  test('host, serve over https with the issued certificate, then a changed address: a new certificate on the same '
      'door, with a connection left open across it', () async {
    HttpOverrides.global = null; // real connections (to Pebble, on loopback)
    final config = '${File(pebble).parent.path}/cfg/pebble-local.json';
    final process = await Process.start(
      pebble,
      ['-config', config],
      environment: {'PEBBLE_VA_NOSLEEP': '1', 'PEBBLE_WFE_NONCEREJECT': '0'},
    );
    final log = StringBuffer();
    process.stdout.transform(utf8.decoder).listen(log.write);
    process.stderr.transform(utf8.decoder).listen(log.write);
    final dir = Directory.systemTemp.createTempSync('runmyai-pebble-host-');
    final engine = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    engine.listen((r) {
      r.response.write('engine saw ${r.headers.value('authorization')}');
      r.response.close();
    });
    NetworkHosting? hosting;
    try {
      // Pebble is up when its directory answers.
      final probe = HttpClient(
        context: SecurityContext(withTrustedRoots: false)
          ..setTrustedCertificates(Platform.environment['RUNMYAI_ACME_CA']!),
      );
      for (var i = 0; ; i++) {
        try {
          await (await probe.getUrl(Uri.parse(directory))).close();
          break;
        } on Object {
          if (i > 100) fail('Pebble did not start: $log');
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
      }
      probe.close(force: true);

      final port = await _freePort();
      var address = InternetAddress('127.0.0.1');
      // The "router": the PC holds the address itself, so the door is its own port (no translation), and Pebble's
      // check comes in on 5002 (its http port) in place of door 80.
      final doors = FakeDoors();
      doors.answers[(port, false)] = DoorResult.open(address, port, DoorProtocol.direct);
      final statuses = <String?>[];
      late final NetworkHosting h;
      h = hosting = NetworkHosting(
        net: ServeNet(
          doors: () => doors,
          fetch: fetchCertificate,
          keepAwake: () async => () async {},
          readNetwork: () async =>
              (gateway: null, gateway6: null, address: address, addresses6: const <InternetAddress>[], vpn: false),
          localAddresses: () async => [address],
          checkDoor: 5002,
          ports: const ServePorts(linux: _no),
          outside: (_) async => null,
        ),
        reach: ServeReach.internet,
        connection: ServeConnection.ipv4,
        port: port,
        gate: ServeGate()..setKeys([const ServeKey(id: 'main', name: 'Main', key: 'user-key')]),
        enginePort: engine.port,
        engineKey: 'engine-key',
        certificateFolder: Directory('${dir.path}/serve-certificate'),
        saveDoors: (_) {},
        onChange: () => statuses.add(h.status),
      )..modelLoading = false;
      final steps = <String>[];
      await h.start(steps.add);
      expect(h.links, ['https://127.0.0.1${port == 443 ? '' : ':$port'}/v1']);
      expect(h.status, reachable);
      expect(steps.last, contains("Let's Encrypt"));

      // What the door serves: the certificate just issued, for this address; requests pass with the key.
      Future<(String, String)> served(String host) async {
        final socket = await SecureSocket.connect(host, port, onBadCertificate: (_) => true);
        final cert = socket.peerCertificate!;
        socket.write(
          'GET /v1/models HTTP/1.1\r\nhost: x\r\nauthorization: Bearer user-key\r\nconnection: close\r\n\r\n',
        );
        final answer = await utf8.decoder.bind(socket).join();
        socket.destroy();
        return (cert.pem, answer);
      }

      final (pem1, answer1) = await served('127.0.0.1');
      expect(answer1, contains('engine saw Bearer engine-key'));
      final saved1 = SavedCertificate.load(Directory('${dir.path}/serve-certificate'))!;
      expect(saved1.addresses, ['127.0.0.1']);
      expect(File(saved1.chainPath).readAsStringSync(), contains(pem1.trim().split('\n')[1]));

      // A connection opened now and kept open across the renewal.
      final kept = await SecureSocket.connect('127.0.0.1', port, onBadCertificate: (_) => true);
      final keptAnswer = StringBuffer();
      kept.listen((b) => keptAnswer.write(utf8.decode(b, allowMalformed: true)), onError: (_) {});

      // The internet address changes: the next check gets a new certificate for it and the same door serves it.
      address = InternetAddress('127.0.0.2');
      await h.check();
      expect(h.links, ['https://127.0.0.2${port == 443 ? '' : ':$port'}/v1'], reason: '${h.status}\n$log');
      expect(h.status, addressChanged(h.links.first));
      final (pem2, answer2) = await served('127.0.0.2');
      expect(pem2, isNot(pem1));
      expect(answer2, contains('engine saw Bearer engine-key'));
      final saved2 = SavedCertificate.load(Directory('${dir.path}/serve-certificate'))!;
      expect(saved2.addresses, ['127.0.0.2']);
      expect(saved2.needsRenewal(), isFalse);

      // The connection from before the renewal still works.
      kept.write('GET /v1/models HTTP/1.1\r\nhost: x\r\nauthorization: Bearer user-key\r\nconnection: close\r\n\r\n');
      await kept.flush();
      await Future<void>.delayed(const Duration(milliseconds: 500));
      expect('$keptAnswer', contains('engine saw Bearer engine-key'));
      kept.destroy();

      // Nothing more to fetch while the certificate is fresh and the address stays.
      final before = File(saved2.chainPath).readAsStringSync();
      await h.check();
      expect(File(saved2.chainPath).readAsStringSync(), before);

      await h.stop();
      hosting = null;
      // Stopped: nothing listens any more, on the door or on the check's port.
      await expectLater(Socket.connect('127.0.0.1', port), throwsA(isA<SocketException>()));
      await expectLater(Socket.connect('127.0.0.1', 5002), throwsA(isA<SocketException>()));
      // ignore: avoid_print
      print('Pebble: hosted on $port, renewed for the new address on the same door; statuses: ${statuses.toSet()}');
    } finally {
      await hosting?.stop();
      await engine.close(force: true);
      Process.killPid(process.pid);
      await process.exitCode;
      dir.deleteSync(recursive: true);
    }
  }, skip: pebble.isEmpty || directory.isEmpty ? 'PEBBLE_BIN / RUNMYAI_ACME_DIRECTORY not set' : false);
}

Future<int> _freePort() async {
  final socket = await ServerSocket.bind(InternetAddress.anyIPv4, 0);
  final port = socket.port;
  await socket.close();
  return port;
}
