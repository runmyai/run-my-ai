// Hosting on the home network and the internet: the steps, their messages, renewals and closing, with a stand-in
// router, Let's Encrypt and engine (loopback only).
// Run: flutter test test/serve_net/hosting_test.dart
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:runmyai/serve_net/acme.dart';
import 'package:runmyai/serve_net/gate.dart';
import 'package:runmyai/serve_net/hosting.dart';
import 'package:runmyai/serve_net/router_doors.dart';
import 'package:runmyai/system/serve_ports.dart';
import 'package:runmyai/system/win32_routes.dart';

import 'fake_net.dart';

void main() {
  late Directory dir;
  late HttpServer engine;
  late FakeDoors doors;
  ({String chain, String key})? certificate;
  final saves = <List<Map<String, Object?>>>[];
  var changes = 0;
  late ServeGate gate;
  var engineCalls = 0;

  setUpAll(() async {
    final certs = Directory.systemTemp.createTempSync('runmyai-hostcert-');
    certificate = await makeTestCertificate(certs);
    certs.deleteSync(recursive: true);
  });

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('runmyai-hosting-');
    // The engine: answers with the key it was sent.
    engine = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    engineCalls = 0;
    engine.listen((r) {
      engineCalls++;
      r.response.write('engine saw ${r.headers.value('authorization')}');
      r.response.close();
    });
    doors = FakeDoors();
    gate = ServeGate()..setKeys([const ServeKey(id: 'main', name: 'Main', key: 'user-key')]);
    saves.clear();
    changes = 0;
  });

  tearDown(() async {
    await engine.close(force: true);
    dir.deleteSync(recursive: true);
  });

  NetworkHosting hosting(
    FakeNet fake, {
    ServeReach reach = ServeReach.internet,
    ServeConnection connection = ServeConnection.ipv4,
    int port = 443,
    bool loaded = true,
  }) => NetworkHosting(
    net: fake.net,
    reach: reach,
    connection: connection,
    port: port,
    gate: gate,
    enginePort: engine.port,
    engineKey: 'engine-key',
    certificateFolder: Directory('${dir.path}/serve-certificate'),
    saveDoors: saves.add,
    onChange: () => changes++,
  )..modelLoading = !loaded; // the app marks the model loaded once the engine answers

  /// GET [path] on [uri]'s server with [key]: the status and the body.
  Future<(int, String)> get(Uri uri, String key, {String? trust}) async {
    final client = trust == null
        ? HttpClient()
        : HttpClient(
            context: SecurityContext(withTrustedRoots: false)..setTrustedCertificatesBytes(utf8.encode(trust)),
          );
    try {
      final req = await client.getUrl(uri);
      req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $key');
      final res = await req.close();
      return (res.statusCode, await res.transform(utf8.decoder).join());
    } finally {
      client.close(force: true);
    }
  }

  test('while the model loads, callers are told so (503 with when to retry); once loaded they pass', () async {
    final port = await freePort();
    final h = hosting(FakeNet(doors, null), reach: ServeReach.thisPc, port: port, loaded: false);
    await h.start((_) {});
    final at = Uri.parse('http://127.0.0.1:$port/v1/models');
    final (status, body) = await get(at, 'user-key');
    expect(status, HttpStatus.serviceUnavailable);
    expect(body, contains('still loading'));
    expect(engineCalls, 0, reason: 'nothing reaches the engine while it loads');
    h.modelLoading = false;
    expect(await get(at, 'user-key'), (200, 'engine saw Bearer engine-key'));
    await h.stop();
  });

  test('This PC: the front door on 127.0.0.1 only, plain http, nothing asked of the router or the system', () async {
    final port = await freePort();
    final fake = FakeNet(doors, null);
    final h = hosting(fake, reach: ServeReach.thisPc, port: port);
    final steps = <String>[];
    await h.start(steps.add);
    expect(steps, isEmpty);
    expect(h.links, ['http://127.0.0.1:$port/v1']);
    expect(doors.log, isEmpty);
    expect(fake.awake, 0);
    expect(await get(Uri.parse('http://127.0.0.1:$port/v1/models'), 'user-key'), (200, 'engine saw Bearer engine-key'));
    // Not on the PC's other addresses.
    final others = [
      for (final i in await NetworkInterface.list(type: InternetAddressType.IPv4))
        for (final a in i.addresses)
          if (!a.isLoopback) a,
    ];
    for (final a in others) {
      await expectLater(Socket.connect(a, port, timeout: const Duration(seconds: 2)), throwsA(isA<SocketException>()));
    }
    await h.stop();
    await (await ServerSocket.bind(InternetAddress.loopbackIPv4, port)).close();
  });

  group('Your network', () {
    test('the line under the links: what to check when a device cannot connect; with no link, why: no network, or '
        'only a VPN; it follows the network at each check', () async {
      final fake = FakeNet(doors, null)..home = [];
      final h = hosting(fake, reach: ServeReach.network, port: await freePort());
      await h.start((_) {});
      expect(h.links, isEmpty);
      expect((h.status, h.statusFine), (noNetwork, false));
      fake.vpnOnly = true;
      await h.check();
      expect((h.status, h.statusFine), (onlyVpnNetwork, false));
      // Connected to a Wi-Fi that hands out a public address inside it.
      fake
        ..vpnOnly = false
        ..home = [InternetAddress('49.205.113.9')];
      final before = changes;
      await h.check();
      expect(h.links, ['http://49.205.113.9:${h.port}/v1']);
      expect((h.status, h.statusFine), (networkHint, true));
      expect(changes, greaterThan(before), reason: 'the screen hears of it');
      // IPv6 only: the link has the address in brackets and says it needs IPv6.
      fake.home = [InternetAddress('2001:db8::5')];
      await h.check();
      expect(h.links, ['http://[2001:db8::5]:${h.port}/v1']);
      expect(h.ipv6Link, isTrue);
      await h.stop();
    });

    test('passes requests to the engine with its own key; a new key works at once; stop frees the port', () async {
      final port = await freePort();
      final fake = FakeNet(doors, null)..home = [InternetAddress('192.168.1.20'), InternetAddress('10.0.0.7')];
      final h = hosting(fake, reach: ServeReach.network, port: port);
      final steps = <String>[];
      await h.start(steps.add);
      expect(steps, ['Opening port $port on this PC…']);
      expect(h.links, ['http://192.168.1.20:$port/v1', 'http://10.0.0.7:$port/v1']);
      expect(doors.log, isEmpty, reason: 'the router is not asked');
      expect(fake.awake, 1, reason: 'a sleeping PC answers nobody on the network either');

      final at = Uri.parse('http://127.0.0.1:$port/v1/models');
      expect(await get(at, 'user-key'), (200, 'engine saw Bearer engine-key'));
      expect((await get(at, 'wrong')).$1, 401);
      gate.setKeys([const ServeKey(id: 'main', name: 'Main', key: 'new-key')]);
      // (The wrong key above makes this caller wait a second before it is checked again.)
      await Future<void>.delayed(const Duration(milliseconds: 1100));
      expect((await get(at, 'user-key')).$1, 401, reason: 'the old key stops at once');
      await Future<void>.delayed(const Duration(milliseconds: 2100));
      expect(await get(at, 'new-key'), (200, 'engine saw Bearer engine-key'));

      await h.stop();
      await (await ServerSocket.bind(InternetAddress.anyIPv4, port)).close();
    });

    test('a port another program uses is said plainly', () async {
      final taken = await ServerSocket.bind(InternetAddress.anyIPv4, 0);
      addTearDown(taken.close);
      final h = hosting(FakeNet(doors, null), reach: ServeReach.network, port: taken.port);
      await expectLater(
        h.start((_) {}),
        throwsA(
          isA<HostingFailure>().having(
            (f) => f.message,
            'message',
            'Another program on this PC already uses port ${taken.port}. Pick another port.',
          ),
        ),
      );
    });

    test('home addresses: any range on a real network device (hostel and campus Wi-Fi hand out public ones); no '
        'loopback, link-local, VPN or virtual devices', () {
      bool home(String device, String a) => isHomeAddress(device, InternetAddress(a));
      expect(home('wlp2s0', '192.168.1.20'), isTrue);
      expect(home('eth0', '10.1.2.3'), isTrue);
      expect(home('eth0', '172.20.0.5'), isTrue);
      expect(home('eth0', '172.32.0.5'), isTrue, reason: 'outside the private ranges, still the network it is on');
      expect(home('wlan0', '49.205.113.9'), isTrue, reason: 'a public address handed out inside a hostel Wi-Fi');
      expect(home('wlan0', '100.70.1.2'), isTrue);
      expect(home('eth0', '169.254.3.4'), isFalse, reason: 'no address from the network (no DHCP answer)');
      expect(home('lo', '127.0.0.1'), isFalse);
      expect(home('eth0', '0.0.0.0'), isFalse);
      expect(home('wg0', '10.2.0.2'), isFalse);
      expect(home('tun0', '10.8.0.2'), isFalse);
      expect(home('tailscale0', '100.101.1.2'), isFalse);
      expect(home('docker0', '172.17.0.1'), isFalse);
      expect(home('virbr0', '192.168.122.1'), isFalse);
      expect(home('eth0', 'fd00::1'), isTrue);
      expect(home('eth0', '2001:db8::5'), isTrue);
      expect(home('eth0', 'fe80::1'), isFalse);
      expect(home('lo', '::1'), isFalse);
    });

    test('the networks this PC is on itself, from the routing table: the routes without a gateway', () {
      // As Linux prints /proc/net/route: the numbers are the kernel's words in this CPU's byte order (little-endian
      // here), so 10.114.73.0/24 reads 00 49 72 0A and its mask 00 FF FF FF.
      const table =
          'Iface\tDestination\tGateway\tFlags\tRefCnt\tUse\tMetric\tMask\tMTU\tWindow\tIRTT\n'
          'wlan0\t00000000\t7149720A\t0003\t0\t0\t600\t00000000\t0\t0\t0\n' // default route: left out
          'wlan0\t0049720A\t00000000\t0001\t0\t0\t600\t00FFFFFF\t0\t0\t0\n' // 10.114.73.0/24
          'wlan0\t0070CD31\t00000000\t0001\t0\t0\t600\t00FCFFFF\t0\t0\t0\n' // 49.205.112.0/22
          'eth0\t000010AC\t00000000\t0000\t0\t0\t0\t0000FFFF\t0\t0\t0\n' // down: left out
          // A VPN that sends the whole internet through itself (WireGuard's two halves), and a route wider than /8.
          'wg0\t00000000\t00000000\t0001\t0\t0\t0\t00000080\t0\t0\t0\n'
          'wg0\t00000080\t00000000\t0001\t0\t0\t0\t00000080\t0\t0\t0\n'
          'eth1\t0000000A\t00000000\t0001\t0\t0\t0\t000000FE\t0\t0\t0\n'
          'tun0\t0000080A\t00000000\t0001\t0\t0\t0\t00FFFFFF\t0\t0\t0\n'; // 10.8.0.0/24 on a VPN
      final nets = directNetworksV4(table);
      expect(nets.length, 2);
      bool on(String a) => nets.any((n) => inNetwork(InternetAddress(a), n));
      expect(on('10.114.73.200'), isTrue);
      expect(on('10.114.74.1'), isFalse);
      expect(on('49.205.115.9'), isTrue, reason: 'a public-looking address in the hostel network');
      expect(on('49.205.116.1'), isFalse);
      expect(on('172.16.0.1'), isFalse, reason: 'that device is down');
      expect(on('8.8.8.8'), isFalse, reason: 'a VPN route is not a network around this PC');
      expect(on('203.0.113.5'), isFalse);
      expect(on('11.1.1.1'), isFalse, reason: 'wider than /8');
      expect(on('10.8.0.5'), isFalse, reason: "a VPN's own network is not around this PC either");
    });

    test('Windows: the routing table reads the same way, network names with spaces too', () async {
      const table =
          'Iface\tDestination\tGateway\tFlags\tRefCnt\tUse\tMetric\tMask\n'
          'Ethernet 2\t00000000\t0101A8C0\t3\t0\t0\t35\t00000000\n'
          'Ethernet 2\t0001A8C0\t0701A8C0\t1\t0\t0\t291\t00FFFFFF\n'
          'ProtonVPN\t0000020A\t0200020A\t1\t0\t0\t5\t0000FFFF';
      expect(routeV4(table, InternetAddress('1.1.1.1')), (device: 'Ethernet 2', gateway: InternetAddress('192.168.1.1')));
      final nets = directNetworksV4(table);
      expect(nets.single.bits, 24);
      expect(inNetwork(InternetAddress('192.168.1.9'), nets.single), isTrue);

      final real = await windowsRoutes();
      expect(real == null, !Platform.isWindows);
      if (real == null) return;
      final own = await ownNetworksV4(), home = await readHomeNetwork();
      if (home.gateway == null) return; // no network now
      expect(home.address, isNotNull);
      for (final a in [home.gateway!, home.address!]) {
        expect(own.any((n) => inNetwork(a, n)), isTrue, reason: 'the router and this PC are on the same network');
      }
    });
  });

  group('Internet', () {
    // (Decided when the tests are listed, before setUpAll makes the certificate.)
    String? noOpenssl() => _hasOpenssl ? null : 'openssl not found';

    test('router door, certificate checked behind door 80, https with the key; stop closes everything', () async {
      final acme = FakeAcme(doors, certificate!);
      final fake = FakeNet(doors, acme);
      final h = hosting(fake);
      final steps = <String>[];
      await h.start(steps.add);
      expect(steps, [
        'Asking your router to open port 443…',
        "Getting a certificate from Let's Encrypt (it checks this PC from the internet)…",
      ]);
      expect(acme.asked, [
        ['203.0.113.9'],
      ]);
      expect(doors.log, ['open 443', 'open 80', 'close 80'], reason: 'door 80 only for the check');
      expect(h.links, ['https://203.0.113.9/v1']);
      expect(h.ipv6Link, isFalse);
      expect(h.status, reachable);
      expect(h.statusFine, isTrue);
      expect(fake.awake, 1);
      expect(saves.last.single['outsidePort'], 443, reason: 'the open door is kept on disk');

      final inside = doors.held[(443, false)]!;
      expect(inside, greaterThanOrEqualTo(1024));
      final at = Uri.parse('https://127.0.0.1:$inside/v1/models');
      expect(await get(at, 'user-key', trust: certificate!.chain), (200, 'engine saw Bearer engine-key'));
      expect((await get(at, 'nope', trust: certificate!.chain)).$1, 401);

      await h.stop();
      expect(doors.held, isEmpty);
      expect(doors.log.last, 'close');
      expect(saves.last, isEmpty);
      expect(fake.awake, 0, reason: 'the PC may sleep again');
      await (await ServerSocket.bind(InternetAddress.anyIPv4, inside)).close();
    }, skip: noOpenssl());

    test('a saved certificate for the same address is used again without a check', () async {
      final acme = FakeAcme(doors, certificate!);
      final first = hosting(FakeNet(doors, acme));
      await first.start((_) {});
      await first.stop();
      doors.log.clear();
      final again = hosting(FakeNet(doors, acme));
      await again.start((_) {});
      expect(acme.asked, hasLength(1));
      expect(doors.log, ['open 443']);
      expect(again.status, startsWith('Ready. Last checked from the internet at '));
      expect(again.statusFine, isTrue);
      await again.stop();
    }, skip: noOpenssl());

    test('every router problem is said with its reason and tips; nothing is left open', () async {
      for (final problem in DoorProblem.values) {
        doors = FakeDoors()..answers[(8443, false)] = DoorResult.failed(problem);
        final fake = FakeNet(doors, FakeAcme(doors, certificate ?? (chain: '', key: '')));
        final h = hosting(fake, port: 8443);
        await expectLater(
          h.start((_) {}),
          throwsA(isA<HostingFailure>().having((f) => f.message, 'message', doorMessage(problem, 8443))),
        );
        expect(doors.held, isEmpty);
        expect(fake.awake, 0);
      }
      expect(
        doorMessage(DoorProblem.sharedAddress, 443),
        'Your internet provider shares one internet address among many homes, so nothing outside can reach this PC. '
        "Hosting on the internet isn't possible on this connection. You can ask your internet provider for a public "
        "IP address. 'Your network' still works.",
      );
      // A VPN's forwarded port cannot get a certificate (Let's Encrypt checks doors 80 and 443 only), so no message
      // suggests one.
      for (final p in DoorProblem.values) {
        expect(doorMessage(p, 443), isNot(contains('port forwarding')), reason: p.name);
      }
      expect(doorMessage(DoorProblem.vpnActive, 443), contains('Turn the VPN off'));
      expect(doorMessage(DoorProblem.doorTaken, 8443), contains('Port 8443 on your router is already taken'));
      expect(doorMessage(DoorProblem.doorTaken, 8443), contains('Pick another port'));
      expect(doorMessage(DoorProblem.noRouterAnswer, 443), contains("turn on 'UPnP'"));
      expect(
        doorMessage(DoorProblem.routerRefused, 443),
        "Your router didn't allow it. Forward ports 443 and 80 to this PC in your router's settings yourself and pick "
        "'Manual' under Connection, or turn on 'UPnP' in your router's settings.",
      );
      // Forwarding by hand (the safer way) is named before UPnP; lines the app retries itself never say "try again".
      for (final p in [DoorProblem.noRouterAnswer, DoorProblem.routerRefused, DoorProblem.ipv6Blocked]) {
        final m = doorMessage(p, 443);
        expect(m.indexOf('yourself'), allOf(isNonNegative, lessThan(m.indexOf("'UPnP'"))), reason: p.name);
      }
      for (final p in DoorProblem.values) {
        expect(doorMessage(p, 443).toLowerCase(), isNot(contains('try again')), reason: p.name);
      }
      expect(doorMessage(DoorProblem.routerRefused, 80), contains('Forward port 80 to this PC'));
      // A router without internet, behind another router, or behind the provider's shared address: each its own cause.
      expect(
        doorMessage(DoorProblem.noInternet, 443),
        "Your router answered, but it isn't connected to the internet itself right now, so nothing outside can reach "
        "this PC. Check the router's internet connection (its lights or its settings page).",
      );
      expect(
        doorMessage(DoorProblem.doubleNat, 8443),
        "Your router is behind another router (its own internet address is a private one), so nothing outside can "
        "reach this PC through it. Put the first box (often your internet provider's modem) in bridge mode, or forward "
        "ports 8443 and 80 on both routers yourself (the first to the second, the second to this PC) and pick 'Manual' "
        'under Connection.',
      );
      expect(doorMessage(DoorProblem.sharedAddress, 443), contains('shares one internet address'));
    });

    test(
      'door 80 held by another device: someone else hosts already (on a port other than 443, which is said)',
      () async {
        doors.answers[(80, false)] = const DoorResult.failed(DoorProblem.doorTaken);
        final h = hosting(FakeNet(doors, FakeAcme(doors, certificate ?? (chain: '', key: ''))), port: 8443);
        await expectLater(
          h.start((_) {}),
          throwsA(
            isA<HostingFailure>().having(
              (f) => f.message,
              'message',
              allOf(startsWith('Port 80 on your router is already taken'), endsWith(' $try443')),
            ),
          ),
        );
        expect(doors.held, isEmpty);
      },
    );

    test('every certificate problem is said in plain words', () async {
      final cases = {
        const CertificateOutcome.failed(CertificateProblem.doorClosed, 'x'): startsWith(
          "Let's Encrypt couldn't reach this PC from the internet, so it can't be reached by others either. Your "
          'internet provider, your router or the phone sharing its connection may block incoming connections. You can ask',
        ),
        const CertificateOutcome.failed(CertificateProblem.doorNoAnswer, 'x'): allOf(
          contains('may block incoming'),
          endsWith(" 'Your network' still works. $try443"),
        ),
        const CertificateOutcome.failed(CertificateProblem.wrongAnswer, 'x'): equals(
          "Another device or program in your home answers on port 80, so the certificate check can't pass. If you "
          "forward port 80 to something in your router, the check can't use it. If you pick port 443, Let's Encrypt "
          'can check this PC on that port instead.',
        ),
        CertificateOutcome.failed(
          CertificateProblem.rateLimited,
          'x',
          retryAt: DateTime.now().add(const Duration(days: 3)),
        ): matches(
          RegExp(
            r"^Let's Encrypt has made too many certificates for this address lately\. It allows a new one on \d+ \w+ at ",
          ),
        ),
        const CertificateOutcome.failed(CertificateProblem.rateLimited, 'x'): endsWith('It allows a new one later.'),
        const CertificateOutcome.failed(CertificateProblem.timedOut, 'x'): equals(
          "Let's Encrypt's check took too long.",
        ),
        const CertificateOutcome.failed(CertificateProblem.noConnection, 'x'): equals(
          "Let's Encrypt couldn't be reached. Check the internet connection.",
        ),
        const CertificateOutcome.failed(CertificateProblem.addressRejected, "Let's Encrypt: no."): equals(
          "The certificate couldn't be made. Let's Encrypt: no.",
        ),
      };
      for (final MapEntry(key: outcome, value: matcher) in cases.entries) {
        doors = FakeDoors();
        final acme = FakeAcme(doors, certificate ?? (chain: '', key: ''))..failWith = outcome;
        final fake = FakeNet(doors, acme);
        // A port other than 443: only port 80's check (the 443 one is in the tests of the second way).
        await expectLater(
          hosting(fake, port: 8443).start((_) {}),
          throwsA(isA<HostingFailure>().having((f) => f.message, 'message', matcher)),
        );
        expect(acme.checks, [CertificateCheck.http01]);
        expect(doors.held, isEmpty, reason: '${outcome.problem}: door 80 and the main door are closed again');
        expect(fake.awake, 0);
      }
      // What is not about reaching port 80 says nothing of 443.
      expect(
        certificateMessage(const CertificateOutcome.failed(CertificateProblem.timedOut, 'x')),
        isNot(contains('443')),
      );
    });

    test('Automatic tries IPv6 when IPv4 fails, on the same port inside and out', () async {
      final checkDoor = await freePort(), port = await freePort();
      doors.answers[(port, false)] = const DoorResult.failed(DoorProblem.sharedAddress);
      final acme = FakeAcme(doors, certificate!);
      final h = hosting(
        FakeNet(doors, acme, checkDoor: checkDoor),
        connection: ServeConnection.automatic,
        port: port,
      );
      await h.start((_) {});
      expect(doors.log, ['open $port', 'close', 'open $port v6', 'open 80 v6', 'close 80 v6']);
      expect(doors.held, {(port, true): port}, reason: 'IPv6: the outside door is the port on this PC');
      expect(acme.asked.single, ['2001:db8::5']);
      expect(h.links, ['https://[2001:db8::5]:$port/v1']);
      expect(h.ipv6Link, isTrue);
      expect(ipv6Only, 'Works only from devices that have IPv6');
      // Listening on IPv6 at the port itself.
      final at = Uri.parse('https://[::1]:$port/v1/models');
      expect(await get(at, 'user-key', trust: certificate!.chain), (200, 'engine saw Bearer engine-key'));
      await h.stop();
    }, skip: noOpenssl());

    test('Automatic with both failing says the IPv4 reason, then the IPv6 one', () async {
      final port = await freePort();
      doors.answers[(port, false)] = const DoorResult.failed(DoorProblem.sharedAddress);
      doors.answers[(port, true)] = const DoorResult.failed(DoorProblem.noIpv6);
      final h = hosting(
        FakeNet(doors, FakeAcme(doors, certificate ?? (chain: '', key: '')), checkDoor: await freePort()),
        connection: ServeConnection.automatic,
        port: port,
      );
      await expectLater(
        h.start((_) {}),
        throwsA(
          isA<HostingFailure>().having(
            (f) => f.message,
            'message',
            '${doorMessage(DoorProblem.sharedAddress, port)}\nIPv6 didn\'t work either: '
                '${doorMessage(DoorProblem.noIpv6, port)}',
          ),
        ),
      );
    });

    test('IPv6 that cannot work is said before this PC\'s ports are looked at (so no admin password is asked for '
        'nothing)', () async {
      final port = await freePort();
      // The port is taken on this PC: looking at the ports first would say so (or, for a low port, ask for the
      // admin password) although the PC has no IPv6 address at all.
      final taken = await ServerSocket.bind(InternetAddress.anyIPv6, port, v6Only: true);
      addTearDown(taken.close);
      doors.answers[(port, true)] = const DoorResult.failed(DoorProblem.noIpv6);
      final h = hosting(
        FakeNet(doors, null, checkDoor: await freePort()),
        connection: ServeConnection.ipv6,
        port: port,
      );
      await expectLater(
        h.start((_) {}),
        throwsA(isA<HostingFailure>().having((f) => f.message, 'message', doorMessage(DoorProblem.noIpv6, port))),
      );
    });

    test('a PC with its own public address listens on the port itself (no router asked)', () async {
      final checkDoor = await freePort(), port = await freePort();
      doors.answers[(port, false)] = DoorResult.open(InternetAddress('198.51.100.4'), 0, DoorProtocol.direct);
      final acme = FakeAcme(doors, certificate!);
      final h = hosting(FakeNet(doors, acme, checkDoor: checkDoor), port: port);
      await h.start((_) {});
      expect(doors.log, ['open $port'], reason: 'no door 80 asked of a router');
      expect(h.links, ['https://198.51.100.4:$port/v1']);
      expect(await get(Uri.parse('https://127.0.0.1:$port/v1/models'), 'user-key', trust: certificate!.chain), (
        200,
        'engine saw Bearer engine-key',
      ));
      await h.stop();
    }, skip: noOpenssl());

    test('door 80 kept for administrators: the system is asked once; declined says why', () async {
      final calls = <String>[];
      var allow = false;
      final ports = ServePorts(
        linux: () => true,
        run: (exe, args) async {
          calls.add(exe);
          return ProcessResult(0, exe == 'pkexec' && allow ? 0 : 1, '', '');
        },
      );
      // A port only administrators may listen on, as door 80 on Linux: one held by another user is refused the
      // same way, so a stand-in socket would not do; the real check only runs where low ports need admin.
      final lowPortsNeedAdmin =
          Platform.isLinux &&
          int.parse(File('/proc/sys/net/ipv4/ip_unprivileged_port_start').readAsStringSync().trim()) > 80;
      if (!lowPortsNeedAdmin) {
        markTestSkipped('ports below 1024 need no admin rights here');
        return;
      }
      doors.answers[(8443, false)] = DoorResult.open(InternetAddress('198.51.100.4'), 0, DoorProtocol.direct);
      final steps = <String>[];
      final h = hosting(FakeNet(doors, null, ports: ports), port: 8443);
      await expectLater(
        h.start(steps.add),
        throwsA(isA<HostingFailure>().having((f) => f.message, 'message', lowDoorsMessage(ipv6: false))),
      );
      expect(steps.last, lowDoorsAsk(ipv6: false));
      expect(calls, ['pkexec']);
      expect(
        lowDoorsAsk(ipv6: true),
        'Hosting over IPv6 needs port 80, which Linux keeps for administrators. Your system will ask for your '
        'password once: after that, programs on this PC may use ports from 80 up, and it stays that way.',
      );

      // Allowed, but the setting did not take (still refused): said once more, not asked again.
      allow = true;
      calls.clear();
      await expectLater(
        hosting(FakeNet(doors, null, ports: ports), port: 8443).start((_) {}),
        throwsA(isA<HostingFailure>().having((f) => f.message, 'message', lowDoorsMessage(ipv6: false))),
      );
      expect(calls, ['pkexec']);

      // Ended without asking (no password agent): said with what to do instead.
      final noAgent = ServePorts(linux: () => true, run: (exe, args) async => ProcessResult(0, 127, '', ''));
      await expectLater(
        hosting(FakeNet(doors, null, ports: noAgent), port: 8443).start((_) {}),
        throwsA(isA<HostingFailure>().having((f) => f.message, 'message', lowDoorsNotAsked(ipv6: false))),
      );
    });

    test('the doors are renewed; a changed address gets a new certificate and a new link', () async {
      final acme = FakeAcme(doors, certificate!);
      final h = hosting(FakeNet(doors, acme));
      await h.start((_) {});
      final inside = doors.held[(443, false)]!;
      doors.log.clear();

      await h.check();
      expect(doors.log, ['renew'], reason: 'nothing changed');
      expect(h.status, reachable);
      expect(acme.asked, hasLength(1));

      doors.outside = InternetAddress('203.0.113.77');
      await h.check();
      expect(acme.asked.last, ['203.0.113.77']);
      expect(doors.log, ['renew', 'renew', 'open 80', 'close 80']);
      expect(h.links, ['https://203.0.113.77/v1']);
      expect(h.status, 'Your internet address changed. New link: https://203.0.113.77/v1');
      expect(h.statusFine, isTrue);
      expect(changes, 2);
      expect(await get(Uri.parse('https://127.0.0.1:$inside/v1/models'), 'user-key', trust: certificate!.chain), (
        200,
        'engine saw Bearer engine-key',
      ), reason: 'served again on the same door');

      // The router forgets the door: said; once it is back, the good line returns.
      doors.renewAnswer = const DoorResult.failed(DoorProblem.routerRefused);
      await h.check();
      expect(h.status, doorMessage(DoorProblem.routerRefused, 443));
      expect(h.statusFine, isFalse);
      doors.renewAnswer = null;
      await h.check();
      expect(h.statusFine, isTrue);
      await h.stop();
    }, skip: noOpenssl());

    test('a certificate half used up is renewed', () async {
      final acme = FakeAcme(doors, certificate!);
      final fake = FakeNet(doors, acme);
      final h = hosting(fake);
      await h.start((_) {});
      // Four days on: the new one starts then.
      fake.ahead = const Duration(days: 4);
      acme.issuedAt = DateTime.now().toUtc().add(fake.ahead);
      await h.check();
      expect(acme.asked, hasLength(2));
      expect(h.status, reachable);
      await h.check();
      expect(acme.asked, hasLength(2), reason: 'the new one lasts');
      await h.stop();
    }, skip: noOpenssl());

    test('Stop while the certificate is fetched closes every door', () async {
      final acme = FakeAcme(doors, certificate!)..hold = Completer<void>();
      final fake = FakeNet(doors, acme);
      final h = hosting(fake);
      final starting = h.start((_) {});
      while (acme.asked.isEmpty) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      await h.stop();
      acme.hold!.complete();
      await expectLater(starting, throwsA(isA<HostingFailure>()));
      expect(doors.held, isEmpty);
      expect(fake.awake, 0);
    }, skip: noOpenssl());

    test('the status says when this PC itself cuts the link (no network, a VPN, no IPv6 address any more), in every '
        'internet mode, and is fine again once it is back', () async {
      Future<void> modes(ServeConnection connection, FakeNet fake, int port) async {
        final h = hosting(fake, connection: connection, port: port);
        await h.start((_) {});
        Future<(String?, bool)> after(void Function() change) async {
          change();
          await h.check();
          return (h.status, h.statusFine);
        }

        final fine = h.status;
        expect(h.statusFine, isTrue);
        expect(await after(() => fake.home = []), (linkOffline, false), reason: connection.name);
        expect(await after(() => fake.vpnOnly = true), (linkVpn, false), reason: connection.name);
        expect(
          await after(() {
            fake
              ..home = [InternetAddress('192.168.1.20')]
              ..vpnOnly = false
              ..vpn = true;
          }),
          (linkVpn, false),
          reason: connection.name,
        );
        if (connection == ServeConnection.ipv6) {
          expect(await after(() => fake.vpn = false), (fine, true), reason: connection.name);
          expect(await after(() => fake.has6 = false), (linkNoIpv6, false), reason: connection.name);
          fake.has6 = true;
        }
        fake.vpn = false;
        expect(await after(() {}), (fine, true), reason: connection.name);
        await h.stop();
      }

      // Through the router (IPv4), a PC with its own public address, IPv6 with a silent router, Manual.
      await modes(ServeConnection.ipv4, FakeNet(doors, FakeAcme(doors, certificate!)), 443);
      final direct = await freePort(), check = await freePort();
      doors.answers[(direct, false)] = DoorResult.open(doors.outside, 0, DoorProtocol.direct);
      await modes(ServeConnection.ipv4, FakeNet(doors, FakeAcme(doors, certificate!), checkDoor: check), direct);
      final six = await freePort();
      doors.answers[(six, true)] = DoorResult.open(InternetAddress('2001:db8::5'), six, DoorProtocol.direct);
      await modes(ServeConnection.ipv6, FakeNet(doors, FakeAcme(doors, certificate!), checkDoor: check), six);
      await modes(
        ServeConnection.manual,
        FakeNet(doors, FakeAcme(doors, certificate!)..direct = check, checkDoor: check),
        await freePort(),
      );
    }, skip: noOpenssl());

    test('the link is tried from outside at the start and then now and then: a link that does not answer is said, '
        'an answer that cannot tell changes nothing, and IPv6 is never tried', () async {
      final fake = FakeNet(doors, FakeAcme(doors, certificate!));
      OutsideTry answer(bool? ok, [String? reason, InternetAddress? at]) =>
          (address: at ?? doors.outside, reachable: ok, reason: reason);
      fake.outside = (_) => answer(false, 'timeout');
      final h = hosting(fake);
      await h.start((_) {});
      for (var i = 0; i < 100 && h.statusFine; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect((h.status, h.statusFine), (notReachable(443, 'timeout', manual: false), false));
      expect(h.status, contains('Your router or your internet provider may block it'));
      expect(fake.outsideTries, [443]);
      // While it does not answer, it is tried at every check; fine again once it does.
      fake.outside = (_) => answer(true);
      await h.check();
      expect((h.status, h.statusFine), (reachable, true));
      // Fine: not asked again before outsideEvery (30 minutes) is over.
      await h.check();
      expect(fake.outsideTries.length, 2);
      fake.ahead = const Duration(minutes: 31);
      fake.outside = (_) => answer(null, 'cannot-test-ipv6');
      await h.check();
      expect((fake.outsideTries.length, h.statusFine), (3, true), reason: 'could not tell: unchanged');
      fake.outside = (_) => answer(false, 'refused', InternetAddress('203.0.113.99'));
      await h.check();
      expect(h.statusFine, isTrue, reason: 'another address than the link was tried: unchanged');
      await h.stop();

      final six = await freePort(), check = await freePort();
      doors.answers[(six, true)] = DoorResult.open(InternetAddress('2001:db8::5'), six, DoorProtocol.direct);
      final fake6 = FakeNet(doors, FakeAcme(doors, certificate!), checkDoor: check)
        ..outside = (_) => answer(false, 'timeout');
      final h6 = hosting(fake6, connection: ServeConnection.ipv6, port: six);
      await h6.start((_) {});
      await h6.check();
      expect(fake6.outsideTries, isEmpty);
      expect(h6.statusFine, isTrue);
      await h6.stop();
    }, skip: noOpenssl());

    test('what the outside try found wrong is said in words', () {
      expect(notReachable(8443, 'timeout', manual: true), contains('Check that your router forwards port 8443'));
      expect(notReachable(443, 'refused', manual: false), contains("doesn't pass it on to this PC"));
      expect(notReachable(443, 'certificate', manual: false), contains('not this PC'));
      expect(notReachable(443, 'unreachable', manual: false), contains('port 443 could not be reached (unreachable)'));
    });

    test('Manual: an address lookup that fails several times in a row is said; fine again once it works', () async {
      final check = await freePort();
      final fake = FakeNet(doors, FakeAcme(doors, certificate!)..direct = check, checkDoor: check)
        ..lookUpEvery = Duration.zero;
      final h = hosting(fake, connection: ServeConnection.manual, port: await freePort());
      await h.start((_) {});
      fake.public = null;
      await h.check();
      await h.check();
      expect(h.statusFine, isTrue, reason: 'one or two misses are passed over');
      await h.check();
      expect((h.status, h.statusFine), (lookUpFailing(3), false));
      fake.public = InternetAddress('198.51.100.7');
      await h.check();
      expect((h.status, h.statusFine), (reachable, true));
      await h.stop();
    }, skip: noOpenssl());

    test('a certificate that ran out (the PC slept for days) is said, renewed at once, and fine again; a failed '
        'renewal says so with the reason', () async {
      final acme = FakeAcme(doors, certificate!);
      final fake = FakeNet(doors, acme);
      final h = hosting(fake);
      await h.start((_) {});
      fake.ahead = const Duration(days: 7);
      acme.hold = Completer<void>();
      final checking = h.check();
      while (acme.asked.length < 2) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect((h.status, h.statusFine), (certificateRanOut(), false), reason: 'said while the new one is fetched');
      expect(certificateRanOut(), "The link doesn't work right now: its certificate ran out. Getting a new one…");
      acme.hold!.complete();
      acme.hold = null;
      await checking;
      expect((h.status, h.statusFine), (reachable, true));

      fake.ahead = const Duration(days: 20);
      acme.failWith = const CertificateOutcome.failed(CertificateProblem.noConnection, 'x');
      await h.check();
      expect(acme.asked, hasLength(3));
      expect(h.status, certificateRanOut(certificateMessage(acme.failWith!)));
      expect(h.statusFine, isFalse);
      await h.check();
      expect(acme.asked, hasLength(3), reason: 'tried again after a wait, not at every check');
      expect(h.statusFine, isFalse);
      await h.stop();
    }, skip: noOpenssl());

    test('a wrong clock (a certificate that looks run out right after it was had) does not fetch one at every check; '
        'a new address still gets one', () async {
      final acme = FakeAcme(doors, certificate!)..issuedAt = DateTime.now().toUtc().subtract(const Duration(days: 7));
      final h = hosting(FakeNet(doors, acme));
      await h.start((_) {});
      await h.check();
      await h.check();
      expect(acme.asked, hasLength(1));
      expect((h.status, h.statusFine), (reachable, true));
      doors.outside = InternetAddress('203.0.113.77');
      await h.check();
      expect(acme.asked.last, ['203.0.113.77']);
      await h.stop();
    }, skip: noOpenssl());

    test('a failed try for a new address waits before the next; another new address is tried at once', () async {
      final acme = FakeAcme(doors, certificate!);
      final h = hosting(FakeNet(doors, acme));
      await h.start((_) {});
      acme.failWith = const CertificateOutcome.failed(CertificateProblem.noConnection, 'x');
      doors.outside = InternetAddress('203.0.113.77');
      await h.check();
      expect(acme.asked.last, ['203.0.113.77']);
      expect(h.statusFine, isFalse);
      await h.check();
      expect(acme.asked, hasLength(2), reason: 'the same address waits');
      acme.failWith = null;
      doors.outside = InternetAddress('203.0.113.78');
      await h.check();
      expect(acme.asked.last, ['203.0.113.78']);
      expect(h.links, ['https://203.0.113.78/v1']);
      expect(h.statusFine, isTrue);
      await h.stop();
    }, skip: noOpenssl());

    test('while hosting, a router that loses its internet, ends up behind another router or behind a shared address '
        'says which; fine again once its address is back', () async {
      final acme = FakeAcme(doors, certificate!);
      final h = hosting(FakeNet(doors, acme));
      await h.start((_) {});
      for (final (address, problem) in [
        ('0.0.0.0', DoorProblem.noInternet),
        ('192.168.0.5', DoorProblem.doubleNat),
        ('100.64.1.2', DoorProblem.sharedAddress),
      ]) {
        doors.outside = InternetAddress(address);
        await h.check();
        expect((h.status, h.statusFine), (doorMessage(problem, 443), false), reason: address);
      }
      expect(acme.asked, hasLength(1), reason: 'no certificate asked for an address nobody can reach');
      doors.outside = InternetAddress('203.0.113.9');
      await h.check();
      expect((h.status, h.statusFine), (reachable, true));
      await h.stop();
    }, skip: noOpenssl());

    test('port 80 used by another program on this PC (when this PC listens itself) is said as such', () async {
      final taken = await ServerSocket.bind(InternetAddress.anyIPv4, 0);
      addTearDown(taken.close);
      final port = await freePort();
      doors.answers[(port, false)] = DoorResult.open(InternetAddress('198.51.100.4'), 0, DoorProtocol.direct);
      await expectLater(
        hosting(FakeNet(doors, null, checkDoor: taken.port), port: port).start((_) {}),
        throwsA(isA<HostingFailure>().having((f) => f.message, 'message', '$checkDoorInUse $try443')),
      );
      expect(
        checkDoorInUse,
        'Another program on this PC already uses port 80, which the certificate check needs when this PC listens '
        'itself. Stop that program (often a web server) to host on the internet.',
      );
    });

    test('Stop while the certificate is being fetched gives the run up at once', () async {
      final acme = FakeAcme(doors, certificate ?? (chain: '', key: ''))..hold = Completer<void>();
      final fake = FakeNet(doors, acme);
      final h = hosting(fake);
      final starting = h.start((_) {});
      while (acme.asked.isEmpty) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(acme.client, isNotNull, reason: 'a connection of its own, which Stop closes');
      await h.stop();
      await expectLater(starting.timeout(const Duration(seconds: 5)), throwsA(isA<HostingFailure>()));
      expect(doors.held, isEmpty);
      expect(fake.awake, 0);
    });

    test('a router door that could not be closed at Stop stays in the records, so the next start closes it', () async {
      final h = hosting(FakeNet(doors, FakeAcme(doors, certificate!)));
      await h.start((_) {});
      doors.closeFails = true;
      await h.stop();
      expect(saves.last.single['outsidePort'], 443);
    }, skip: noOpenssl());

    test('a router that grants its doors for less than the regular check is asked again at half of that', () async {
      doors.lease = const Duration(milliseconds: 200);
      final h = hosting(FakeNet(doors, FakeAcme(doors, certificate!)));
      await h.start((_) {});
      doors.log.clear();
      await Future<void>.delayed(const Duration(milliseconds: 350));
      expect(doors.log.where((l) => l == 'renew').length, greaterThanOrEqualTo(2));
      await h.stop();
      final after = doors.log.length;
      await Future<void>.delayed(const Duration(milliseconds: 250));
      expect(doors.log, hasLength(after), reason: 'nothing more after Stop');
    }, skip: noOpenssl());

    test('doors left by a run that crashed are closed from their records', () async {
      final records = [
        {'outsidePort': 443, 'ipv6': false, 'protocol': 'upnp'},
      ];
      await NetworkHosting.closeLeftovers(FakeNet(doors, null).net, records);
      expect(doors.closedSaved, records);
    });
  });

  group("Let's Encrypt's second check, on port 443 (tls-alpn-01)", () {
    String? noOpenssl() => _hasOpenssl ? null : 'openssl not found';

    /// The certificate kept from a run before is not used again: each start asks for a new one.
    void forgetCertificate() {
      final saved = Directory('${dir.path}/serve-certificate');
      if (saved.existsSync()) saved.deleteSync(recursive: true);
    }

    test('the router refuses door 80: the check comes in on the link\'s own door 443 (no other door opened), and the '
        'link works', () async {
      doors.answers[(80, false)] = const DoorResult.failed(DoorProblem.routerRefused);
      final acme = FakeAcme(doors, certificate!);
      final h = hosting(FakeNet(doors, acme));
      await h.start((_) {});
      expect(acme.checks, [CertificateCheck.tlsAlpn01], reason: 'port 80 never reached Let\'s Encrypt');
      expect(doors.log, ['open 443', 'open 80']);
      expect(h.status, reachable);
      final inside = doors.held[(443, false)]!;
      expect(await get(Uri.parse('https://127.0.0.1:$inside/v1/models'), 'user-key', trust: certificate!.chain), (
        200,
        'engine saw Bearer engine-key',
      ));
      await h.stop();
      expect(doors.held, isEmpty);
    }, skip: noOpenssl());

    test('port 80 not reached or answered by something else: port 443 next; renewals try the way that worked first, '
        'through the running front door, and fall back to port 80 when 443 stops working', () async {
      for (final problem in [
        CertificateProblem.doorClosed,
        CertificateProblem.doorNoAnswer,
        CertificateProblem.wrongAnswer,
      ]) {
        doors = FakeDoors();
        forgetCertificate();
        final acme = FakeAcme(doors, certificate!)
          ..failFor[CertificateCheck.http01] = CertificateOutcome.failed(problem, 'x');
        final fake = FakeNet(doors, acme);
        final h = hosting(fake);
        await h.start((_) {});
        expect(acme.checks, [CertificateCheck.http01, CertificateCheck.tlsAlpn01], reason: problem.name);
        expect(h.status, reachable);
        if (problem != CertificateProblem.doorClosed) {
          await h.stop();
          continue;
        }
        final inside = doors.held[(443, false)]!;
        Future<void> works() async => expect(
          await get(Uri.parse('https://127.0.0.1:$inside/v1/models'), 'user-key', trust: certificate!.chain),
          (200, 'engine saw Bearer engine-key'),
        );
        await works();

        // A renewal: port 443 first, answered by the front door itself (the router is not asked for door 80).
        doors.log.clear();
        fake.ahead = const Duration(days: 4);
        acme.issuedAt = DateTime.now().toUtc().add(fake.ahead);
        await h.check();
        expect(acme.checks.skip(2).toList(), [CertificateCheck.tlsAlpn01]);
        expect(doors.log, ['renew']);
        expect(h.status, reachable);
        await works();

        // Port 443 stops getting through, port 80 works again: the next renewal falls back, and keeps to port 80.
        acme.failFor
          ..clear()
          ..[CertificateCheck.tlsAlpn01] = const CertificateOutcome.failed(CertificateProblem.doorNoAnswer, 'x');
        fake.ahead = const Duration(days: 8);
        acme.issuedAt = DateTime.now().toUtc().add(fake.ahead);
        await h.check();
        expect(acme.checks.skip(3).toList(), [CertificateCheck.tlsAlpn01, CertificateCheck.http01]);
        expect(h.status, reachable);
        fake.ahead = const Duration(days: 12);
        acme.issuedAt = DateTime.now().toUtc().add(fake.ahead);
        await h.check();
        expect(acme.checks.skip(5).toList(), [CertificateCheck.http01]);
        await works();
        await h.stop();
      }
    }, skip: noOpenssl());

    test('both blocked: one plain message, nothing left open; a problem that is not about reaching port 80 is said '
        'as it is (no second try)', () async {
      Future<(String, String)> failure({
        CertificateOutcome? both,
        Map<CertificateCheck, CertificateOutcome> per = const {},
        bool refuse80 = false,
      }) async {
        doors = FakeDoors();
        forgetCertificate();
        if (refuse80) doors.answers[(80, false)] = const DoorResult.failed(DoorProblem.doorTaken);
        final acme = FakeAcme(doors, certificate ?? (chain: '', key: ''))..failWith = both;
        acme.failFor.addAll(per);
        final fake = FakeNet(doors, acme);
        try {
          await hosting(fake).start((_) {});
        } on HostingFailure catch (f) {
          expect(doors.held, isEmpty);
          expect(fake.awake, 0);
          return (f.message, acme.checks.map((c) => c.name).join(' '));
        }
        fail('hosting started');
      }

      const noAnswer = CertificateOutcome.failed(CertificateProblem.doorNoAnswer, 'x');
      expect(await failure(both: noAnswer), (checksFailed(), 'http01 tlsAlpn01'));
      expect(await failure(both: noAnswer, refuse80: true), (checksFailed(), 'tlsAlpn01'));
      expect(
        checksFailed(),
        "Let's Encrypt could reach this PC neither on port 80 nor on port 443, so hosting on the internet straight "
        "from this connection isn't possible. Your internet provider, your router or the phone sharing its connection "
        "may block incoming connections. 'Your network' still works.",
      );
      // Port 443's own trouble after port 80's: said as it is.
      final limited = CertificateOutcome.failed(
        CertificateProblem.rateLimited,
        'x',
        retryAt: DateTime.now().add(const Duration(hours: 2)),
      );
      final (afterNoAnswer, _) = await failure(
        per: {CertificateCheck.http01: noAnswer, CertificateCheck.tlsAlpn01: limited},
      );
      expect(afterNoAnswer, certificateMessage(limited));
      // Not about reaching port 80: no second try.
      expect(await failure(both: limited), (certificateMessage(limited), 'http01'));
      expect(await failure(both: const CertificateOutcome.failed(CertificateProblem.timedOut, 'x')), (
        "Let's Encrypt's check took too long.",
        'http01',
      ));
      // Lines the app retries itself never say "try again".
      for (final m in [checksFailed(), checksFailed(local80: true), checksFailed(manual: true), try443]) {
        expect(m.toLowerCase(), isNot(contains('try again')));
      }
    });

    test('a PC that listens itself with port 80 held by another program: the check comes in on 443 instead; with '
        '443 not reached either, both are said', () async {
      final taken = await ServerSocket.bind(InternetAddress.anyIPv4, 0);
      addTearDown(taken.close);
      final port = await freePort();
      doors.answers[(port, false)] = DoorResult.open(InternetAddress('198.51.100.4'), 0, DoorProtocol.direct);
      final acme = FakeAcme(doors, certificate!)
        ..tlsDoor = port
        ..directTls = port;
      final h = hosting(
        FakeNet(doors, acme, checkDoor: taken.port, tlsDoor: port),
        port: port,
      );
      await h.start((_) {});
      expect(acme.checks, [CertificateCheck.tlsAlpn01], reason: 'port 80 never reached Let\'s Encrypt');
      expect(h.links, ['https://198.51.100.4:$port/v1']);
      expect(await get(Uri.parse('https://127.0.0.1:$port/v1/models'), 'user-key', trust: certificate!.chain), (
        200,
        'engine saw Bearer engine-key',
      ));
      await h.stop();

      forgetCertificate();
      acme.failWith = const CertificateOutcome.failed(CertificateProblem.doorClosed, 'x');
      await expectLater(
        hosting(
          FakeNet(doors, acme, checkDoor: taken.port, tlsDoor: port),
          port: port,
        ).start((_) {}),
        throwsA(isA<HostingFailure>().having((f) => f.message, 'message', checksFailed(local80: true))),
      );
      expect(
        checksFailed(local80: true),
        "Another program on this PC already uses port 80, and Let's Encrypt couldn't reach this PC on port 443 either, "
        "so the certificate check can't pass. Stop that program (often a web server) to host on the internet.",
      );
      await (await ServerSocket.bind(InternetAddress.anyIPv4, port)).close();
    }, skip: noOpenssl());

    test('IPv6: the router lets door 443 in but not door 80; the check comes in on 443', () async {
      final port = await freePort();
      doors.answers[(80, true)] = const DoorResult.failed(DoorProblem.ipv6Blocked);
      final acme = FakeAcme(doors, certificate!)..tlsDoor = port;
      final h = hosting(
        FakeNet(doors, acme, checkDoor: await freePort(), tlsDoor: port),
        connection: ServeConnection.ipv6,
        port: port,
      );
      await h.start((_) {});
      expect(acme.checks, [CertificateCheck.tlsAlpn01]);
      expect(acme.asked.single, ['2001:db8::5']);
      expect(await get(Uri.parse('https://[::1]:$port/v1/models'), 'user-key', trust: certificate!.chain), (
        200,
        'engine saw Bearer engine-key',
      ));
      await h.stop();
    }, skip: noOpenssl());

    test('Manual: both checks not getting through points at the forwards', () async {
      final port = await freePort();
      final acme = FakeAcme(doors, certificate ?? (chain: '', key: ''))
        ..failWith = const CertificateOutcome.failed(CertificateProblem.doorNoAnswer, 'x')
        ..tlsDoor = port
        ..directTls = port;
      final fake = FakeNet(doors, acme, checkDoor: await freePort(), tlsDoor: port);
      await expectLater(
        hosting(fake, connection: ServeConnection.manual, port: port).start((_) {}),
        throwsA(isA<HostingFailure>().having((f) => f.message, 'message', checksFailed(manual: true, home: fake.home))),
      );
      expect(acme.checks, [CertificateCheck.http01, CertificateCheck.tlsAlpn01]);
      expect(
        checksFailed(manual: true, home: fake.home),
        "Let's Encrypt could reach this PC neither on port 80 nor on port 443. Check that your router forwards ports "
        '443 and 80 to this PC (192.168.1.20).',
      );
      expect(doors.log, isEmpty);
    });

    test('a port other than 443: only port 80 is tried, and the message says what 443 would allow', () async {
      final acme = FakeAcme(doors, certificate ?? (chain: '', key: ''))
        ..failWith = const CertificateOutcome.failed(CertificateProblem.doorClosed, 'x');
      await expectLater(
        hosting(FakeNet(doors, acme), port: 8443).start((_) {}),
        throwsA(
          isA<HostingFailure>().having((f) => f.message, 'message', '${certificateMessage(acme.failWith!)} $try443'),
        ),
      );
      expect(acme.checks, [CertificateCheck.http01]);
      expect(try443, "If you pick port 443, Let's Encrypt can check this PC on that port instead.");
    });
  });

  group('Manual (ports forwarded in the router by hand)', () {
    String? noOpenssl() => _hasOpenssl ? null : 'openssl not found';

    /// A firewall that blocks every port; what it was asked is in [asked].
    ServePorts blocking(List<String> asked) => ServePorts(
      linux: () => true,
      run: (exe, args) async {
        final line = '$exe ${args.join(' ')}';
        asked.add(line);
        return ProcessResult(
          0,
          line.contains('--query-port') ? 1 : 0,
          line.contains('--get-default-zone') ? 'public\n' : '',
          '',
        );
      },
    );

    test('no router asked and nothing saved; this PC listens on the port and the check\'s door itself, the firewall '
        'is asked once for both, the link has the looked-up address', () async {
      final checkDoor = await freePort(), port = await freePort();
      final asked = <String>[];
      final acme = FakeAcme(doors, certificate!)..direct = checkDoor;
      final fake = FakeNet(doors, acme, checkDoor: checkDoor, ports: blocking(asked));
      final h = hosting(fake, connection: ServeConnection.manual, port: port);
      final steps = <String>[];
      await h.start(steps.add);
      expect(steps, [
        "Looking up this PC's internet address…",
        "Opening ports $port and $checkDoor in this PC's firewall: your system may ask for your password…",
        "Getting a certificate from Let's Encrypt (it checks this PC from the internet)…",
      ], reason: 'the password prompt that may come is said first');
      expect(fake.lookups, 1);
      expect(acme.asked.single, ['198.51.100.7'], reason: 'the check came in on the check\'s door on this PC');
      expect(h.links, ['https://198.51.100.7:$port/v1']);
      expect(h.ipv6Link, isFalse);
      expect(h.status, reachable);
      expect(asked.where((a) => a.contains('--add-port')), [
        'firewall-cmd --add-port=$port/tcp --add-port=$checkDoor/tcp',
      ]);
      expect(fake.awake, 1);
      expect(await get(Uri.parse('https://127.0.0.1:$port/v1/models'), 'user-key', trust: certificate!.chain), (
        200,
        'engine saw Bearer engine-key',
      ));
      await h.check();
      await h.stop();
      expect(doors.log, isEmpty, reason: 'the router is never asked');
      expect(saves, isEmpty, reason: 'no doors to keep on disk');
      expect(asked.where((a) => a.contains('--remove-port')), [
        'firewall-cmd --remove-port=$port/tcp --remove-port=$checkDoor/tcp',
      ]);
      expect(fake.awake, 0);
      await (await ServerSocket.bind(InternetAddress.anyIPv4, port)).close();
    }, skip: noOpenssl());

    test('a VPN, a lookup that fails or a private address is said before anything opens', () async {
      final cases = <String, void Function(FakeNet)>{
        doorMessage(DoorProblem.vpnActive, 8443): (f) => f.vpn = true,
        lookUpFailed: (f) => f.public = null,
        doorMessage(DoorProblem.sharedAddress, 8443): (f) => f.public = InternetAddress('100.64.3.4'),
      };
      for (final MapEntry(key: message, value: set) in cases.entries) {
        final asked = <String>[];
        final fake = FakeNet(doors, null, checkDoor: await freePort(), ports: blocking(asked));
        set(fake);
        await expectLater(
          hosting(fake, connection: ServeConnection.manual, port: 8443).start((_) {}),
          throwsA(isA<HostingFailure>().having((f) => f.message, 'message', message)),
        );
        expect(fake.lookups, fake.vpn ? 0 : 1, reason: 'the VPN is said first');
        expect(asked, isEmpty, reason: 'no firewall asked');
        expect(doors.log, isEmpty);
        expect(fake.awake, 0);
      }
      expect(
        lookUpFailed,
        "This PC's internet address couldn't be looked up. Check the internet connection and try again.",
      );
    });

    test('a certificate check that does not get through points at the forwards, with the ports and this PC\'s '
        'address', () async {
      final port = await freePort();
      Future<String> failure(CertificateProblem problem, {List<InternetAddress>? home}) async {
        final acme = FakeAcme(doors, certificate ?? (chain: '', key: ''))
          ..failWith = CertificateOutcome.failed(problem, 'x');
        final fake = FakeNet(doors, acme, checkDoor: await freePort());
        if (home != null) fake.home = home;
        try {
          await hosting(fake, connection: ServeConnection.manual, port: port).start((_) {});
        } on HostingFailure catch (f) {
          expect(fake.awake, 0);
          return f.message;
        }
        fail('hosting started');
      }

      expect(
        await failure(CertificateProblem.doorClosed),
        "Let's Encrypt couldn't reach this PC from the internet. Check that your router forwards ports $port and 80 to "
        'this PC (192.168.1.20). $try443',
      );
      expect(await failure(CertificateProblem.doorNoAnswer, home: const []), endsWith('and 80 to this PC. $try443'));
      expect(
        await failure(CertificateProblem.wrongAnswer),
        'Port 80 on your router leads to another device or program. Forward port 80 to this PC (192.168.1.20) for the '
        'certificate check. $try443',
      );
      expect(
        await failure(CertificateProblem.noConnection),
        "Let's Encrypt couldn't be reached. Check the internet connection.",
      );
      expect(doors.log, isEmpty);
    });

    test('while hosting the address is looked up only every interval; a changed one gets a new certificate and link; '
        'a failed lookup changes nothing and is tried again at the next check', () async {
      final checkDoor = await freePort(), port = await freePort();
      final acme = FakeAcme(doors, certificate!)..direct = checkDoor;
      final fake = FakeNet(doors, acme, checkDoor: checkDoor)..lookUpEvery = const Duration(milliseconds: 400);
      final h = hosting(fake, connection: ServeConnection.manual, port: port);
      await h.start((_) {});
      expect(h.notFetchable, [InternetAddress('198.51.100.7')], reason: "the home's own outside address");
      await h.check();
      await h.check();
      expect(fake.lookups, 1, reason: 'no lookup at the checks in between');
      expect(acme.asked, hasLength(1));

      fake.public = InternetAddress('198.51.100.8');
      await Future<void>.delayed(const Duration(milliseconds: 450));
      await h.check();
      expect(fake.lookups, 2);
      expect(acme.asked.last, ['198.51.100.8']);
      expect(h.links, ['https://198.51.100.8:$port/v1']);
      expect(h.status, addressChanged('https://198.51.100.8:$port/v1'));
      expect(h.statusFine, isTrue);
      expect(h.notFetchable, [InternetAddress('198.51.100.8')]);
      await h.check();
      expect(fake.lookups, 2);

      fake.public = null;
      await Future<void>.delayed(const Duration(milliseconds: 450));
      await h.check();
      await h.check();
      expect(fake.lookups, 4, reason: 'a failed lookup is tried again at the next check');
      expect(h.links, ['https://198.51.100.8:$port/v1']);
      expect(h.statusFine, isTrue);
      expect(acme.asked, hasLength(2));
      expect(await get(Uri.parse('https://127.0.0.1:$port/v1/models'), 'user-key', trust: certificate!.chain), (
        200,
        'engine saw Bearer engine-key',
      ));
      await h.stop();
      expect(doors.log, isEmpty);
    }, skip: noOpenssl());

    test('the setup\'s note names the ports and this PC\'s home address', () {
      final home = [InternetAddress('192.168.1.20'), InternetAddress('10.0.0.7')];
      expect(
        connectionNote(ServeConnection.manual, 8443, home).intro,
        "How it works: in your router's settings, you forward port 8443 and port 80 to this PC (192.168.1.20). The "
        "app doesn't ask the router anything.",
      );
      expect(connectionNote(ServeConnection.manual, 443, const []).intro, contains('port 80 to this PC. The app'));
      // Every choice says how it works and names its port; Automatic falls back to IPv6, IPv4 does not.
      for (final c in ServeConnection.values) {
        final note = connectionNote(c, 8443, home);
        expect(note.intro, allOf(startsWith('How it works: '), contains('8443')), reason: c.name);
        expect(note.points, isNotEmpty, reason: c.name);
      }
      expect(connectionNote(ServeConnection.automatic, 8443, home).intro, contains('it tries IPv6 instead'));
      expect(connectionNote(ServeConnection.ipv4, 8443, home).intro, contains('IPv4 only'));
      expect(
        lowDoorsAsk(ipv6: false, manual: true),
        'Hosting with ports forwarded in your router needs port 80, which Linux keeps for administrators. Your system '
        'will ask for your password once: after that, programs on this PC may use ports from 80 up, and it stays '
        'that way.',
      );
    });
  });

  group('the firewall', () {
    // [active]: what firewalld lists as the zones with a network connection in them (none: the default zone counts).
    ServePorts ports(
      Map<String, int> answers,
      List<String> asked, {
      String zone = 'FedoraWorkstation',
      String active = '',
      Map<String, String> files = const {},
    }) => ServePorts(
      linux: () => true,
      read: (path) => files[path],
      run: (exe, args) async {
        final line = '$exe ${args.join(' ')}';
        asked.add(line);
        if (answers['missing'] == 1) throw const ProcessException('firewall-cmd', []);
        final rc = answers.entries.where((e) => line.contains(e.key)).firstOrNull?.value ?? 0;
        final out = line.contains('--get-default-zone')
            ? '$zone\n'
            : line.contains('--get-active-zones')
            ? active
            : '';
        return ProcessResult(0, rc, out, '');
      },
    );

    test('blocked ports are opened in one go for the session and closed in one go (one admin prompt each)', () async {
      final asked = <String>[];
      final doors = await ports({'--query-port': 1}, asked).openFirewall([443, 80]);
      expect(asked, [
        'firewall-cmd --state',
        'firewall-cmd --get-active-zones',
        'firewall-cmd --get-default-zone',
        'firewall-cmd --query-port=443/tcp',
        'firewall-cmd --query-port=80/tcp',
        'firewall-cmd --add-port=443/tcp --add-port=80/tcp',
      ]);
      expect(doors.refused, isFalse);
      await doors.close!();
      expect(asked.last, 'firewall-cmd --remove-port=443/tcp --remove-port=80/tcp');
    });

    test("the ports are opened in the zone the PC's network connection is in, not in a zone of virtual networks or "
        'one that lets everything in', () async {
      final asked = <String>[];
      // As firewalld prints it: the zone, then what is in it.
      const active = 'home\n  interfaces: wlp99s0\ndocker\n  interfaces: docker0\ntrusted\n  interfaces: tailscale0\n';
      final doors = await ports({'--query-port': 1}, asked, active: active).openFirewall([8443, 80]);
      expect(asked, [
        'firewall-cmd --state',
        'firewall-cmd --get-active-zones',
        'firewall-cmd --zone=home --query-port=8443/tcp',
        'firewall-cmd --zone=home --query-port=80/tcp',
        'firewall-cmd --zone=home --add-port=8443/tcp --add-port=80/tcp',
      ]);
      await doors.close!();
      expect(asked.last, 'firewall-cmd --zone=home --remove-port=8443/tcp --remove-port=80/tcp');
      // The default zone, named as firewalld marks it; and connections only in zones that need nothing.
      asked.clear();
      await ports(
        {'--query-port': 1},
        asked,
        active: 'FedoraWorkstation (default)\n  interfaces: wlp99s0\n',
      ).openFirewall([80]);
      expect(asked.last, 'firewall-cmd --zone=FedoraWorkstation --add-port=80/tcp');
      expect(await ports({'--query-port': 1}, asked, active: 'trusted\n  interfaces: wlp99s0\n').openFirewall([80]), (
        close: null,
        refused: false,
        notAsked: false,
      ));
    });

    test('only the ports the firewall blocks are asked for', () async {
      final asked = <String>[];
      final doors = await ports({'--query-port=80/': 1}, asked).openFirewall([8443, 80]);
      expect(asked.last, 'firewall-cmd --add-port=80/tcp');
      await doors.close!();
      expect(asked.last, 'firewall-cmd --remove-port=80/tcp');
    });

    test('nothing is done when the ports are let in, firewalld is off or missing, or the zone lets all in; declined '
        'is said', () async {
      final asked = <String>[];
      const nothing = (close: null, refused: false, notAsked: false);
      expect(await ports({}, asked).openFirewall([8443]), nothing);
      expect(await ports({'--state': 252}, asked).openFirewall([8443]), nothing);
      expect(await ports({'missing': 1}, asked).openFirewall([8443]), nothing);
      expect(await ports({'--query-port': 1}, asked, zone: 'trusted').openFirewall([8443]), nothing);
      expect(await ports({'--query-port': 1, '--add-port': 1}, asked).openFirewall([8443]), (
        close: null,
        refused: true,
        notAsked: false,
      ));
      // Ended at once without a password prompt (no password agent in this session): said apart.
      expect(await ports({'--query-port': 1, '--add-port': 253}, asked).openFirewall([8443]), (
        close: null,
        refused: true,
        notAsked: true,
      ));
      expect(asked.where((a) => a.contains('--remove-port')), isEmpty);
      expect(await const ServePorts(linux: _no).openFirewall([8443]), nothing);
      expect(await const ServePorts(linux: _no).allowLowPorts(), AdminAnswer.declined);
    });

    test('ufw: a rule of ours left by a crash is closed at Stop, one for another port goes at once; the user\'s own stays', () async {
      final dir = Directory.systemTemp.createTempSync('runmyai-ufw-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final rules = File('${dir.path}/rules')
        ..writeAsStringSync(
          'Status: active\n\n'
          '8443/tcp                   ALLOW       Anywhere                   # Run My AI\n'
          '31337/tcp                  ALLOW       Anywhere                   # Run My AI\n'
          '22/tcp                     ALLOW       Anywhere\n'
          '8443/tcp (v6)              ALLOW       Anywhere (v6)              # Run My AI\n',
        );
      File('${dir.path}/ufw').writeAsStringSync(
        '#!/bin/sh\n'
        'case "\$1" in\n'
        '  status) cat "${rules.path}" ;;\n'
        '  delete) sed -i "\\#^\$3 #d" "${rules.path}" ;;\n'
        '  allow) echo "\$2                     ALLOW       Anywhere                   # Run My AI" >> "${rules.path}" ;;\n'
        'esac\n',
      );
      Process.runSync('chmod', ['755', '${dir.path}/ufw']);
      final ports = ServePorts(
        linux: () => true,
        read: (path) => path.contains('ufw.conf') ? 'ENABLED=yes' : null,
        run: (exe, args) => exe == 'firewall-cmd'
            ? throw const ProcessException('firewall-cmd', [])
            : Process.run(args.first, args.sublist(1), environment: {'PATH': '${dir.path}:${Platform.environment['PATH']}'}),
      );
      final doors = await ports.openFirewall([8443, 80, 22]);
      var now = rules.readAsStringSync();
      expect(now, contains('8443/tcp '));
      expect(now, contains('\n80/tcp '));
      expect(now, isNot(contains('31337')), reason: 'left by an earlier session');
      expect(doors.refused, isFalse);
      await doors.close!();
      now = rules.readAsStringSync();
      expect(now, isNot(contains(RegExp(r'^(8443|80)/tcp ', multiLine: true))));
      expect(now, contains('22/tcp'), reason: "the user's own rule");
    }, skip: Platform.isLinux ? null : 'ufw is Linux only');

    test('hosting asks the firewall once for the whole session (the front door and the check\'s door), a renewal '
        'asks nothing, Stop closes them once; declined says why', () async {
      final port = await freePort(), check = await freePort();
      final asked = <String>[];
      doors.answers[(port, true)] = DoorResult.open(InternetAddress('::1'), port, DoorProtocol.direct);
      final acme = FakeAcme(doors, certificate!);
      final fake = FakeNet(doors, acme, checkDoor: check, ports: ports({'--query-port': 1}, asked));
      final h = hosting(fake, connection: ServeConnection.ipv6, port: port);
      await h.start((_) {});
      final adds = asked.where((a) => a.contains('--add-port')).toList();
      expect(adds, ['firewall-cmd --add-port=$port/tcp --add-port=$check/tcp']);
      // A renewed certificate: the check comes in again, with nothing asked of the firewall (nobody may be there).
      acme.issuedAt = DateTime.now().toUtc().subtract(const Duration(days: 4));
      await h.check();
      acme.issuedAt = null;
      await h.check();
      expect(acme.asked.length, greaterThan(1));
      expect(asked.where((a) => a.contains('--add-port')), adds);
      expect(asked.where((a) => a.contains('--remove-port')), isEmpty);
      await h.stop();
      expect(asked.where((a) => a.contains('--remove-port')), [
        'firewall-cmd --remove-port=$port/tcp --remove-port=$check/tcp',
      ]);

      // Declined: hosting does not carry on behind a closed door.
      final declined = hosting(
        FakeNet(doors, acme, checkDoor: check, ports: ports({'--query-port': 1, '--add-port': 1}, [])),
        connection: ServeConnection.ipv6,
        port: port,
      );
      await expectLater(
        declined.start((_) {}),
        throwsA(isA<HostingFailure>().having((f) => f.message, 'message', firewallRefused)),
      );
    }, skip: _hasOpenssl ? null : 'openssl not found');

    test('the low-port permission is one pkexec call that keeps and applies the setting', () async {
      final asked = <List<String>>[];
      final ok = await ServePorts(
        linux: () => true,
        run: (exe, args) async {
          asked.add([exe, ...args]);
          return ProcessResult(0, 0, '', '');
        },
      ).allowLowPorts();
      expect(ok, AdminAnswer.allowed);
      expect(asked.single, [
        'pkexec',
        'sh',
        '-c',
        "echo 'net.ipv4.ip_unprivileged_port_start = 80' > /etc/sysctl.d/50-run-my-ai-ports.conf && "
            'sysctl -w net.ipv4.ip_unprivileged_port_start=80',
      ]);
      expect(
        await ServePorts(linux: () => true, run: (_, _) => throw const ProcessException('pkexec', [])).allowLowPorts(),
        AdminAnswer.notAsked,
      );
      // pkexec: 126 the prompt was dismissed, 127 it ended without asking (no password agent).
      for (final (code, answer) in [
        (126, AdminAnswer.declined),
        (127, AdminAnswer.notAsked),
        (1, AdminAnswer.declined),
      ]) {
        final ports = ServePorts(linux: () => true, run: (_, _) async => ProcessResult(0, code, '', ''));
        expect(await ports.allowLowPorts(), answer, reason: '$code');
      }
    });

    group('ufw (without firewalld)', () {
      const on = {'/etc/ufw/ufw.conf': 'ENABLED=yes\n', '/etc/default/ufw': 'DEFAULT_INPUT_POLICY="DROP"\n'};

      // pkexec's answer [rc], and the ports the script says it added.
      ServePorts ufw(List<String> asked, {int rc = 0, String added = '', Map<String, String> files = on}) => ServePorts(
        linux: () => true,
        read: (path) => files[path],
        run: (exe, args) async {
          if (exe == 'firewall-cmd') throw const ProcessException('firewall-cmd', []);
          asked.add('$exe ${args.first} ${args.skip(4).join(' ')}');
          final closing = args[2].startsWith('for p; do ufw delete');
          return ProcessResult(0, closing ? 0 : rc, closing ? '' : added, '');
        },
      );

      test('one admin request lets in only the ports no rule lets in yet; Stop removes only those', () async {
        final asked = <String>[];
        final shown = <List<int>>[];
        final doors = await ufw(asked, added: 'added 8443\n').openFirewall([8443, 80], asking: shown.add);
        expect(shown, [
          [8443, 80],
        ], reason: 'said before the password prompt');
        expect(asked, ['pkexec sh 8443 80']);
        expect(doors.refused, isFalse);
        await doors.close!();
        expect(asked.last, 'pkexec sh 8443');
      });

      test('nothing is asked when ufw is off or lets everything in; nothing to close when every port was let in '
          'already', () async {
        final asked = <String>[];
        const nothing = (close: null, refused: false, notAsked: false);
        expect(await ufw(asked, files: const {'/etc/ufw/ufw.conf': 'ENABLED=no\n'}).openFirewall([8443]), nothing);
        expect(await ufw(asked, files: const {}).openFirewall([8443]), nothing);
        expect(
          await ufw(
            asked,
            files: const {'/etc/ufw/ufw.conf': 'ENABLED=yes', '/etc/default/ufw': 'DEFAULT_INPUT_POLICY="ACCEPT"'},
          ).openFirewall([8443]),
          nothing,
        );
        expect(asked, isEmpty);
        expect(await ufw(asked).openFirewall([8443]), nothing);
        expect(asked, ['pkexec sh 8443']);
      });

      test('declined, ended without asking, and a rule that could not be added are said; what was added is taken '
          'out again', () async {
        final asked = <String>[];
        expect(await ufw(asked, rc: 126).openFirewall([8443]), (close: null, refused: true, notAsked: false));
        expect(await ufw(asked, rc: 127).openFirewall([8443]), (close: null, refused: true, notAsked: true));
        expect(await ufw(asked, rc: 3, added: 'added 8443\n').openFirewall([8443, 80]), (
          close: null,
          refused: true,
          notAsked: false,
        ));
        expect(asked.last, 'pkexec sh 8443');
      });

      test('the script finds a rule already there, adds the rest and leaves the rule as it was', () async {
        // The script itself, with a stand-in `ufw` on the PATH that answers `status` with a set of rules.
        final dir = Directory.systemTemp.createTempSync('runmyai-ufw-');
        addTearDown(() => dir.deleteSync(recursive: true));
        final log = File('${dir.path}/log');
        File('${dir.path}/ufw')
          ..writeAsStringSync(
            '#!/bin/sh\n'
            'if [ "\$1" = status ]; then printf "Status: active\\n\\nTo  Action  From\\n'
            '8080/tcp                   ALLOW       Anywhere                   # mine\\n'
            '9090/tcp                   ALLOW       192.168.1.0/24\\n'
            '8443/tcp (v6)              ALLOW       Anywhere (v6)\\n"; exit 0; fi\n'
            'echo "\$@" >> ${log.path}\n',
          )
          ..setLastModifiedSync(DateTime.now());
        await Process.run('chmod', ['+x', '${dir.path}/ufw']);
        String? script;
        await ServePorts(
          linux: () => true,
          read: (path) => on[path],
          run: (exe, args) async {
            if (exe == 'firewall-cmd') throw const ProcessException('firewall-cmd', []);
            script = args[2];
            return ProcessResult(0, 0, '', '');
          },
        ).openFirewall([8080]);
        final r = await Process.run(
          'sh',
          ['-c', script!, 'sh', '8080', '9090', '8443'],
          environment: {'PATH': '${dir.path}:/usr/bin:/bin'},
        );
        expect((r.exitCode, '${r.stdout}'), (0, 'added 9090\nadded 8443\n'));
        expect(log.readAsLinesSync(), ["allow 9090/tcp comment Run My AI", "allow 8443/tcp comment Run My AI"]);
      }, skip: Platform.isWindows);
    });

    test('a firewall request the system ended without asking for the password is said as such', () async {
      final port = await freePort();
      final h = hosting(
        FakeNet(doors, null, ports: ports({'--query-port': 1, '--add-port': 253}, [])),
        reach: ServeReach.network,
        port: port,
      );
      final steps = <String>[];
      await expectLater(
        h.start(steps.add),
        throwsA(isA<HostingFailure>().having((f) => f.message, 'message', firewallNotAsked([port]))),
      );
      expect(steps.last, "Opening port $port in this PC's firewall: your system may ask for your password…");
      expect(
        firewallNotAsked([8443, 80]),
        "This PC's firewall blocks ports 8443 and 80, and your system ended the request to open them without asking "
        'for your password (no password prompt can be shown here, or this account may not change the firewall). Open '
        'ports 8443 and 80 in your firewall settings yourself, then host again.',
      );
      expect(
        lowDoorsNotAsked(ipv6: true),
        'Hosting over IPv6 needs permission to use port 80 (and any port below 1024), and your system ended the request '
        'without asking for your password (no password prompt can be shown here, or this account may not do it). Allow '
        "it yourself in a terminal with 'sudo sysctl -w net.ipv4.ip_unprivileged_port_start=80', then host again.",
      );
    });

    test('hosting opens the ports it listens on and closes them on stop', () async {
      final asked = <String>[];
      final port = await freePort();
      final h = hosting(
        FakeNet(doors, null, ports: ports({'--query-port': 1}, asked)),
        reach: ServeReach.network,
        port: port,
      );
      await h.start((_) {});
      expect(asked.last, 'firewall-cmd --add-port=$port/tcp');
      await h.stop();
      expect(asked.last, 'firewall-cmd --remove-port=$port/tcp');
    });
  });
}

bool _no() => false;

final _hasOpenssl = () {
  try {
    return Process.runSync('openssl', ['version']).exitCode == 0;
  } on ProcessException {
    return false;
  }
}();
