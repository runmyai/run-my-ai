import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:runmyai/serve_net/router_doors.dart';

final _local = InternetAddress.loopbackIPv4;
const _wait = Duration(milliseconds: 20);

/// Where the doors' SSDP searches go in these tests: a loopback socket that never answers (never the real network).
late RawDatagramSocket _sink;

HomeNetwork _net({
  InternetAddress? gateway,
  InternetAddress? gateway6,
  InternetAddress? address,
  List<InternetAddress> addresses6 = const [],
  bool vpn = false,
}) => (gateway: gateway, gateway6: gateway6, address: address, addresses6: addresses6, vpn: vpn);

/// A UPnP router on loopback: an IGD 1 description (with URLBase, an unused PPP connection listed first) and an IGD 2
/// one (no URLBase, relative control addresses, the IPv6 firewall service), and the SOAP actions.
class FakeIgd {
  late final HttpServer _server;
  final calls = <({String action, Map<String, String> args})>[];
  String outside = '203.0.113.7';

  /// Doors held: outside port -> inside client.
  final held = <int, String>{};
  bool onlyPermanent = false;
  int? refuseWith;
  String firewallEnabled = '1', pinholeAllowed = '1';
  bool chunked = false;

  int get port => _server.port;
  Uri get v1 => Uri.parse('http://127.0.0.1:$port/desc1.xml');
  Uri get v2 => Uri.parse('http://127.0.0.1:$port/igd2/desc.xml');
  List<String> get actions => [for (final c in calls) c.action];

  static Future<FakeIgd> start() async {
    final f = FakeIgd();
    f._server = await HttpServer.bind(_local, 0);
    f._server.listen(f._handle);
    return f;
  }

  Future<void> stop() => _server.close(force: true);

  Future<void> _handle(HttpRequest request) async {
    final body = await utf8.decoder.bind(request).join();
    final response = request.response;
    if (request.method == 'GET') {
      response.headers.contentType = ContentType('text', 'xml');
      response.write(request.uri.path == '/desc1.xml' ? _description1() : _description2());
      return response.close();
    }
    if (request.headers.chunkedTransferEncoding || request.contentLength <= 0) chunked = true;
    final action = request.headers.value('soapaction')!.replaceAll('"', '').split('#').last;
    final args = {
      for (final m in RegExp(r'<(New\w+|\w+)>([^<]*)</\1>').allMatches(body.split('<u:$action').last)) m[1]!: m[2]!,
    };
    calls.add((action: action, args: args));
    String? fault;
    var out = '';
    switch (action) {
      case 'GetExternalIPAddress':
        out = '<NewExternalIPAddress>${request.uri.path.endsWith('ppp') ? '' : outside}</NewExternalIPAddress>';
      case 'GetSpecificPortMappingEntry':
        final client = held[int.parse(args['NewExternalPort']!)];
        if (client == null) {
          fault = '714';
        } else {
          out =
              '<NewInternalPort>8443</NewInternalPort><NewInternalClient>$client</NewInternalClient>'
              '<NewEnabled>1</NewEnabled><NewPortMappingDescription>x</NewPortMappingDescription>'
              '<NewLeaseDuration>0</NewLeaseDuration>';
        }
      case 'AddPortMapping':
        final port = int.parse(args['NewExternalPort']!);
        if (refuseWith != null) {
          fault = '$refuseWith';
        } else if (onlyPermanent && args['NewLeaseDuration'] != '0') {
          fault = '725';
        } else if (held[port] != null && held[port] != args['NewInternalClient']) {
          fault = '718';
        } else {
          held[port] = args['NewInternalClient']!;
        }
      case 'DeletePortMapping':
        held.remove(int.parse(args['NewExternalPort']!));
      case 'GetFirewallStatus':
        out =
            '<FirewallEnabled>$firewallEnabled</FirewallEnabled><InboundPinholeAllowed>$pinholeAllowed'
            '</InboundPinholeAllowed>';
      case 'AddPinhole':
        if (refuseWith != null) fault = '$refuseWith';
        out = '<UniqueID>42</UniqueID>';
      case 'UpdatePinhole' || 'DeletePinhole':
        break;
    }
    if (fault != null) {
      response.statusCode = 500;
      response.write(
        '<?xml version="1.0"?><s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" '
        's:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/"><s:Body><s:Fault><faultcode>s:Client'
        '</faultcode><faultstring>UPnPError</faultstring><detail><UPnPError xmlns="urn:schemas-upnp-org:control-1-0">'
        '<errorCode>$fault</errorCode><errorDescription>x</errorDescription></UPnPError></detail></s:Fault></s:Body>'
        '</s:Envelope>',
      );
    } else {
      final service = request.headers.value('soapaction')!.replaceAll('"', '').split('#').first;
      response.write(
        '<?xml version="1.0"?><s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" '
        's:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/"><s:Body><u:${action}Response xmlns:u="$service">'
        '$out</u:${action}Response></s:Body></s:Envelope>',
      );
    }
    await response.close();
  }

  String _description1() =>
      '''<?xml version="1.0"?>
<root xmlns="urn:schemas-upnp-org:device-1-0">
<specVersion><major>1</major><minor>0</minor></specVersion>
<URLBase>http://127.0.0.1:$port/</URLBase>
<device>
<deviceType>urn:schemas-upnp-org:device:InternetGatewayDevice:1</deviceType>
<friendlyName>Home Router</friendlyName>
<serviceList><service>
<serviceType>urn:schemas-upnp-org:service:Layer3Forwarding:1</serviceType>
<serviceId>urn:upnp-org:serviceId:L3Forwarding1</serviceId>
<controlURL>/l3f</controlURL><eventSubURL>/l3f/ev</eventSubURL><SCPDURL>/l3f.xml</SCPDURL>
</service></serviceList>
<deviceList><device>
<deviceType>urn:schemas-upnp-org:device:WANDevice:1</deviceType>
<serviceList><service>
<serviceType>urn:schemas-upnp-org:service:WANCommonInterfaceConfig:1</serviceType>
<serviceId>urn:upnp-org:serviceId:WANCommonIFC1</serviceId>
<controlURL>/ctl/cic</controlURL><eventSubURL>/ev/cic</eventSubURL><SCPDURL>/cic.xml</SCPDURL>
</service></serviceList>
<deviceList><device>
<deviceType>urn:schemas-upnp-org:device:WANConnectionDevice:1</deviceType>
<serviceList>
<service>
<serviceType>urn:schemas-upnp-org:service:WANPPPConnection:1</serviceType>
<serviceId>urn:upnp-org:serviceId:WANPPPConn1</serviceId>
<controlURL>ctl/ppp</controlURL><eventSubURL>ev/ppp</eventSubURL><SCPDURL>ppp.xml</SCPDURL>
</service>
<service>
<serviceType>urn:schemas-upnp-org:service:WANIPConnection:1</serviceType>
<serviceId>urn:upnp-org:serviceId:WANIPConn1</serviceId>
<controlURL>ctl/ip?x=1&amp;y=2</controlURL><eventSubURL>ev/ip</eventSubURL><SCPDURL>ip.xml</SCPDURL>
</service>
</serviceList>
</device></deviceList>
</device></deviceList>
</device>
</root>''';

  String _description2() => '''<?xml version="1.0" encoding="utf-8"?>
<root xmlns="urn:schemas-upnp-org:device-1-0" configId="1">
<specVersion><major>2</major><minor>0</minor></specVersion>
<device>
<deviceType>urn:schemas-upnp-org:device:InternetGatewayDevice:2</deviceType>
<friendlyName>Home Router 2</friendlyName>
<deviceList><device>
<deviceType>urn:schemas-upnp-org:device:WANDevice:2</deviceType>
<deviceList><device>
<deviceType>urn:schemas-upnp-org:device:WANConnectionDevice:2</deviceType>
<serviceList>
<service>
<serviceType>urn:schemas-upnp-org:service:WANIPConnection:2</serviceType>
<serviceId>urn:upnp-org:serviceId:WANIPConn1</serviceId>
<controlURL>ctl/IPConn</controlURL><eventSubURL>evt/IPConn</eventSubURL><SCPDURL>WANIPCn.xml</SCPDURL>
</service>
<service>
<serviceType>urn:schemas-upnp-org:service:WANIPv6FirewallControl:1</serviceType>
<serviceId>urn:upnp-org:serviceId:WANIPv6Firewall1</serviceId>
<controlURL>ctl/IP6FCtl</controlURL><eventSubURL>evt/IP6FCtl</eventSubURL><SCPDURL>WANIP6FC.xml</SCPDURL>
</service>
</serviceList>
</device></deviceList>
</device></deviceList>
</device>
</root>''';
}

/// A PCP / NAT-PMP router on a loopback UDP port.
class FakeNat {
  FakeNat._(this._socket) {
    _socket.listen((event) {
      final d = event == RawSocketEvent.read ? _socket.receive() : null;
      if (d == null || silent) return;
      requests.add(d.data);
      final answer = _answer(d.data);
      if (answer != null) _socket.send(answer, d.address, d.port);
    });
  }

  static Future<FakeNat> start([InternetAddress? at]) async => FakeNat._(await RawDatagramSocket.bind(at ?? _local, 0));

  final RawDatagramSocket _socket;
  final requests = <Uint8List>[];
  bool silent = false, pcp = true;
  int result = 0;

  /// The lifetime the router grants; null: what was asked.
  int? grant;
  int? givePort;
  List<int> outside = [203, 0, 113, 9];

  int get port => _socket.port;
  void stop() => _socket.close();

  Uint8List? _answer(Uint8List q) {
    final out = ByteData(q[0] == 2 ? 60 : 16);
    if (q[0] == 2) {
      if (!pcp) return Uint8List.fromList([0, 0x81, 0, 1, 0, 0, 0, 0]); // NAT-PMP only: unsupported version
      final req = ByteData.sublistView(q);
      out
        ..setUint8(0, 2)
        ..setUint8(1, 0x81)
        ..setUint8(3, result)
        ..setUint32(4, grant ?? req.getUint32(4))
        ..setUint16(40, req.getUint16(40))
        ..setUint16(42, givePort ?? req.getUint16(42));
      final bytes = out.buffer.asUint8List()
        ..setAll(24, q.sublist(24, 40))
        ..setAll(44, q[54] == 0xff ? [...List.filled(10, 0), 0xff, 0xff, ...outside] : q.sublist(8, 24));
      return bytes;
    }
    if (q[1] == 0) {
      return Uint8List.fromList([0, 128, 0, result, 0, 0, 0, 1, ...outside]);
    }
    final req = ByteData.sublistView(q);
    out
      ..setUint8(1, 130)
      ..setUint16(2, result)
      ..setUint16(8, req.getUint16(4))
      ..setUint16(10, givePort ?? req.getUint16(6))
      ..setUint32(12, grant ?? req.getUint32(8));
    return out.buffer.asUint8List();
  }
}

int _u16(Uint8List d, int at) => ByteData.sublistView(d).getUint16(at);
int _u32(Uint8List d, int at) => ByteData.sublistView(d).getUint32(at);

void main() {
  setUpAll(() async => _sink = await RawDatagramSocket.bind(_local, 0));
  tearDownAll(() => _sink.close());

  test('public, private and shared addresses', () {
    for (final a in ['203.0.113.7', '8.8.8.8', '100.63.255.255', '100.128.0.1', '172.32.0.1', '2001:db8::1']) {
      expect(isPublicAddress(InternetAddress(a)), isTrue, reason: a);
    }
    for (final a in [
      '10.1.2.3',
      '192.168.1.1',
      '172.16.0.1',
      '172.31.255.255',
      '100.64.0.1',
      '100.127.255.255',
      '127.0.0.1',
      '169.254.1.1',
      '192.0.0.2',
      '0.0.0.0',
      '198.18.0.1',
      '224.0.0.1',
      'fe80::1',
      'fd00::1',
      '::1',
      'ff02::c',
    ]) {
      expect(isPublicAddress(InternetAddress(a)), isFalse, reason: a);
    }
  });

  test('a PC holding a public address itself: open at once on its own port, nothing asked', () async {
    final doors = RouterDoors(
      network: (
        gateway: null,
        gateway6: null,
        address: InternetAddress('203.0.113.7'),
        addresses6: const [],
        vpn: false,
      ),
      description: Uri.parse('http://127.0.0.1:9/nothing.xml'),
    );
    final r = await doors.open(outsidePort: 443, insidePort: 47443, ipv6: false);
    expect(r.ok, isTrue);
    expect(r.protocol, DoorProtocol.direct);
    expect(r.address!.address, '203.0.113.7');
    expect(r.port, 47443);
    await doors.close();
  });

  test('a public address behind a gateway that answers nothing (a modem in bridge mode, a campus network) is tried as '
      'direct: the router is asked first, and the certificate check proves it', () async {
    final doors = RouterDoors(
      network: (
        // a public-looking address that is on no machine (so no packet can leave) and a loopback router
        gateway: InternetAddress.loopbackIPv4,
        gateway6: null,
        address: InternetAddress('100.200.0.5'),
        addresses6: const [],
        vpn: false,
      ),
      description: Uri.parse('http://127.0.0.1:9/nothing.xml'),
      natPort: 9,
      wait: const Duration(milliseconds: 20),
    );
    final r = await doors.open(outsidePort: 443, insidePort: 47443, ipv6: false);
    expect(r.protocol, DoorProtocol.direct);
    expect((r.address!.address, r.port), ('100.200.0.5', 47443));
    await doors.close();
    // A private address behind a silent router is not.
    final private = RouterDoors(
      network: _net(gateway: InternetAddress.loopbackIPv4, address: InternetAddress('192.168.1.20')),
      description: Uri.parse('http://127.0.0.1:9/nothing.xml'),
      natPort: 9,
      wait: const Duration(milliseconds: 20),
    );
    expect((await private.open(outsidePort: 443, insidePort: 47443, ipv6: false)).problem, DoorProblem.noRouterAnswer);
  });

  test('VPN devices', () {
    for (final n in ['tun0', 'wg0', 'wg0-mullvad', 'utun3', 'proton0', 'nordlynx', 'tap1', 'tailscale0']) {
      expect(isVpnDevice(n), isTrue, reason: n);
    }
    // ppp0: a PC dialling its own internet (PPPoE), not a VPN
    for (final n in ['eth0', 'wlp99s0', 'enp3s0', 'wlan0', 'br0', 'ppp0']) {
      expect(isVpnDevice(n), isFalse, reason: n);
    }
  });

  group('/proc/net/route', () {
    const header = 'Iface\tDestination\tGateway \tFlags\tRefCnt\tUse\tMetric\tMask\t\tMTU\tWindow\tIRTT\n';
    // Written in this CPU's order, as the kernel does: 192.168.1.1 on a little-endian PC is 0101A8C0.
    String hex(String a) =>
        ByteData.sublistView(InternetAddress(a).rawAddress)
            .getUint32(0, Endian.host)
            .toRadixString(16)
            .padLeft(8, '0')
            .toUpperCase();
    String row(String dev, String dest, String gw, int flags, int metric, String mask) =>
        '$dev\t${hex(dest)}\t${hex(gw)}\t${flags.toRadixString(16).padLeft(4, '0')}\t0\t0\t$metric\t${hex(mask)}\t0\t0\t0\n';

    test('the default route and its router; the lowest metric wins', () {
      final table =
          header +
          row('wlan0', '0.0.0.0', '192.168.1.1', 3, 600, '0.0.0.0') +
          row('eth0', '0.0.0.0', '192.168.0.1', 3, 100, '0.0.0.0') +
          row('eth0', '192.168.0.0', '0.0.0.0', 1, 100, '255.255.255.0');
      final r = routeV4(table, InternetAddress('1.1.1.1'))!;
      expect(r.device, 'eth0');
      expect(r.gateway, InternetAddress('192.168.0.1'));
      expect(routeV4(table, InternetAddress('192.168.0.9'))!.gateway, isNull);
    });

    test("OpenVPN's two half routes beat the default", () {
      final table =
          header +
          row('eth0', '0.0.0.0', '192.168.0.1', 3, 100, '0.0.0.0') +
          row('tun0', '0.0.0.0', '10.8.0.1', 3, 0, '128.0.0.0') +
          row('tun0', '128.0.0.0', '10.8.0.1', 3, 0, '128.0.0.0');
      expect(routeV4(table, InternetAddress('1.1.1.1'))!.device, 'tun0');
      expect(routeV4(table, InternetAddress('203.0.113.1'))!.device, 'tun0');
    });

    test('routes that are down or reject are passed over', () {
      final table = header + row('eth0', '0.0.0.0', '192.168.0.1', 0x0202, 0, '0.0.0.0');
      expect(routeV4(table, InternetAddress('1.1.1.1')), isNull);
    });
  });

  test('/proc/net/ipv6_route: the default router with its device', () {
    // The device is lo here: the system only takes a link-local address scoped to a device that exists.
    const table = '''
fe800000000000000000000000000000 40 00000000000000000000000000000000 00 00000000000000000000000000000000 00000100 00000001 00000000 00000001     eth0
20010db8000100000000000000000000 40 00000000000000000000000000000000 00 00000000000000000000000000000000 00000100 00000001 00000000 00000001     eth0
00000000000000000000000000000000 00 00000000000000000000000000000000 00 fe800000000000000000000000000001 00000400 00000001 00000000 00000003       lo
00000000000000000000000000000000 00 00000000000000000000000000000000 00 00000000000000000000000000000000 ffffffff 00000001 00000000 00200200       lo
''';
    final r = routeV6(table, InternetAddress('2606:4700:4700::1111'))!;
    expect(r.device, 'lo');
    expect(r.gateway!.address, 'fe80::1%lo');
    expect(routeV6(table, InternetAddress('2001:db8:1::5'))!.gateway, isNull);
    expect(routeV6('', InternetAddress('2606:4700:4700::1111')), isNull);
  }, skip: !Platform.isLinux);

  test('/proc/net/if_inet6: global addresses, stable first', () {
    const table = '''
20010db8000100000123456789abcdef 02 40 00 01     eth0
20010db800010000021122fffe334455 02 40 00 00     eth0
20010db8000100000000000000000bad 02 40 00 20     eth0
fe80000000000000021122fffe334455 02 40 20 80     eth0
fd000000000000000000000000000001 02 40 00 00     eth0
20010db8000200000000000000000001 03 40 00 00    wlan0
00000000000000000000000000000001 01 80 10 80       lo
''';
    expect(globalAddresses6(table, 'eth0'), [
      InternetAddress('2001:db8:1:0:211:22ff:fe33:4455'),
      InternetAddress('2001:db8:1:0:123:4567:89ab:cdef'),
    ]);
    expect(globalAddresses6(table, 'wlan0'), [InternetAddress('2001:db8:2::1')]);
  });

  test('UPnP descriptions: URLBase, relative control addresses and escapes', () async {
    final igd = await FakeIgd.start();
    addTearDown(igd.stop);
    // URLBase names the router's own address with another port, as real routers do.
    final one = upnpServices(igd._description1(), Uri.parse('http://127.0.0.1:5000/desc1.xml'));
    expect(
      one.firstWhere((s) => s.type.contains('WANIPConnection:1')).control.toString(),
      'http://127.0.0.1:${igd.port}/ctl/ip?x=1&y=2',
    );
    // A description that sends the control to another host is not followed.
    expect(upnpServices(igd._description1(), Uri.parse('http://10.0.0.1:5000/desc1.xml')), isEmpty);
    final two = upnpServices(igd._description2(), Uri.parse('http://10.0.0.1:5000/igd2/desc.xml'));
    expect(two.map((s) => s.control.toString()), [
      'http://10.0.0.1:5000/igd2/ctl/IPConn',
      'http://10.0.0.1:5000/igd2/ctl/IP6FCtl',
    ]);
  });

  group('UPnP', () {
    late FakeIgd igd;
    setUp(() async => igd = await FakeIgd.start());
    tearDown(() => igd.stop());

    RouterDoors doors({bool v2 = false, List<InternetAddress> addresses6 = const []}) => RouterDoors(
      network: _net(addresses6: addresses6),
      description: v2 ? igd.v2 : igd.v1,
      wait: _wait,
    );

    test('opens a door, renews it and closes it; an unused PPP connection is skipped', () async {
      final d = doors();
      final r = await d.open(outsidePort: 443, insidePort: 8443, ipv6: false);
      expect(r.ok, isTrue);
      expect(r.address, InternetAddress('203.0.113.7'));
      expect(r.port, 443);
      expect(r.protocol, DoorProtocol.upnp);
      final add = igd.calls.firstWhere((c) => c.action == 'AddPortMapping').args;
      expect(add, {
        'NewRemoteHost': '',
        'NewExternalPort': '443',
        'NewProtocol': 'TCP',
        'NewInternalPort': '8443',
        'NewInternalClient': '127.0.0.1',
        'NewEnabled': '1',
        'NewPortMappingDescription': 'Run My AI',
        'NewLeaseDuration': '600',
      });
      expect(igd.chunked, isFalse);
      expect(igd.held, {443: '127.0.0.1'});
      expect((await d.renew()).single.ok, isTrue);
      expect(igd.actions.where((a) => a == 'AddPortMapping'), hasLength(2));
      expect(await d.outsideAddress(), InternetAddress('203.0.113.7'));
      await d.close();
      expect(igd.held, isEmpty);
      expect(igd.actions.last, 'DeletePortMapping');
    });

    test('one door closes alone; doors left by a run that ended are closed from their records', () async {
      final d = doors();
      await d.open(outsidePort: 443, insidePort: 8443, ipv6: false);
      await d.open(outsidePort: 80, insidePort: 8080, ipv6: false);
      expect(igd.held, {443: '127.0.0.1', 80: '127.0.0.1'});
      await d.closeOne(outsidePort: 80, ipv6: false);
      expect(igd.held, {443: '127.0.0.1'});

      final records = jsonDecode(jsonEncode(d.saved)) as List; // as kept on disk
      expect(records.single, containsPair('outsidePort', 443));
      await doors().closeSaved([
        ...records,
        'not a record',
        <String, Object?>{'protocol': 'carrier pigeon'},
      ]);
      expect(igd.held, isEmpty);
    });

    test('a router that only keeps doors without an end gets lease 0', () async {
      igd.onlyPermanent = true;
      expect((await doors().open(outsidePort: 443, insidePort: 8443, ipv6: false)).ok, isTrue);
      expect(
        [
          for (final c in igd.calls)
            if (c.action == 'AddPortMapping') c.args['NewLeaseDuration'],
        ],
        ['600', '0'],
      );
    });

    test('a door held by another device is taken; a free one is found', () async {
      igd.held[443] = '192.168.1.77';
      final d = doors();
      expect((await d.open(outsidePort: 443, insidePort: 8443, ipv6: false)).problem, DoorProblem.doorTaken);
      expect(igd.actions, isNot(contains('AddPortMapping')));
      expect(await d.freeOutsidePort(), 8443);
      igd.held[8443] = '192.168.1.78';
      expect(await d.freeOutsidePort(), 4443);
    });

    test("this PC's own door from an earlier run counts as free", () async {
      igd.held[443] = '127.0.0.1';
      final d = doors();
      expect(await d.freeOutsidePort(), 443);
      expect((await d.open(outsidePort: 443, insidePort: 8443, ipv6: false)).ok, isTrue);
    });

    test('a shared outside address, a router behind another router, a router without internet: each opens nothing '
        'and is said as what it is', () async {
      igd.outside = '100.64.12.34';
      expect((await doors().open(outsidePort: 443, insidePort: 8443, ipv6: false)).problem, DoorProblem.sharedAddress);
      igd.outside = '192.168.178.20'; // a second router in front
      expect((await doors().open(outsidePort: 443, insidePort: 8443, ipv6: false)).problem, DoorProblem.doubleNat);
      // Not connected: every connection answers without an address (not "no router").
      igd.outside = '';
      expect((await doors().open(outsidePort: 443, insidePort: 8443, ipv6: false)).problem, DoorProblem.noInternet);
      igd.outside = '0.0.0.0';
      final d = doors();
      expect((await d.open(outsidePort: 443, insidePort: 8443, ipv6: false)).problem, DoorProblem.noInternet);
      expect(igd.actions, isNot(contains('AddPortMapping')));
      // Connected again: the same object finds the connection that has the address.
      igd.outside = '203.0.113.7';
      expect((await d.open(outsidePort: 443, insidePort: 8443, ipv6: false)).ok, isTrue);
      expect(await d.outsideAddress(), InternetAddress('203.0.113.7'));
      await d.close();
    });

    test('a door the router does not confirm closing (it is away) stays in the records', () async {
      final d = doors();
      await d.open(outsidePort: 443, insidePort: 8443, ipv6: false);
      await igd.stop();
      await d.close();
      expect(d.saved.single, containsPair('outsidePort', 443));
    });

    test('refused and conflicting answers', () async {
      igd.refuseWith = 606;
      expect((await doors().open(outsidePort: 443, insidePort: 8443, ipv6: false)).problem, DoorProblem.routerRefused);
      igd.refuseWith = 718;
      expect((await doors().open(outsidePort: 443, insidePort: 8443, ipv6: false)).problem, DoorProblem.doorTaken);
    });

    test('IPv6 pinhole: opened, renewed and closed', () async {
      final mine = InternetAddress('2001:db8:1::5');
      final d = doors(v2: true, addresses6: [mine]);
      final r = await d.open(outsidePort: 443, insidePort: 8443, ipv6: true);
      expect(r.ok, isTrue);
      expect(r.address, mine);
      expect(r.port, 8443);
      expect(igd.calls.firstWhere((c) => c.action == 'AddPinhole').args, {
        'RemoteHost': '',
        'RemotePort': '0',
        'InternalClient': '2001:db8:1::5',
        'InternalPort': '8443',
        'Protocol': '6',
        'LeaseTime': '600',
      });
      expect((await d.renew()).single.ok, isTrue);
      expect(igd.calls.last.args, {'UniqueID': '42', 'NewLeaseTime': '600'});
      await d.close();
      expect(
        [igd.calls.last.action, igd.calls.last.args],
        [
          'DeletePinhole',
          {'UniqueID': '42'},
        ],
      );
    });

    test('IPv6: no firewall, pinholes not allowed, refused, no address', () async {
      final mine = [InternetAddress('2001:db8:1::5')];
      igd.firewallEnabled = '0';
      expect((await doors(v2: true, addresses6: mine).open(outsidePort: 443, insidePort: 8443, ipv6: true)).ok, isTrue);
      expect(igd.actions, isNot(contains('AddPinhole')));
      igd.firewallEnabled = '1';
      igd.pinholeAllowed = '0';
      expect(
        (await doors(v2: true, addresses6: mine).open(outsidePort: 443, insidePort: 8443, ipv6: true)).problem,
        DoorProblem.ipv6Blocked,
      );
      igd.pinholeAllowed = '1';
      igd.refuseWith = 606;
      expect(
        (await doors(v2: true, addresses6: mine).open(outsidePort: 443, insidePort: 8443, ipv6: true)).problem,
        DoorProblem.ipv6Blocked,
      );
      expect((await doors(v2: true).open(outsidePort: 443, insidePort: 8443, ipv6: true)).problem, DoorProblem.noIpv6);
      // IGD 1 has no IPv6 firewall service, and nothing else answers: no refusal, so it goes on (nothing opened) and the
      // certificate check decides.
      final silent = await doors(addresses6: mine).open(outsidePort: 443, insidePort: 8443, ipv6: true);
      expect(silent.ok, isTrue);
      expect(silent.protocol, DoorProtocol.direct);
    });

    test('found by an SSDP search', () async {
      final responder = await RawDatagramSocket.bind(_local, 0);
      addTearDown(responder.close);
      final searches = <String>[];
      responder.listen((e) {
        final d = e == RawSocketEvent.read ? responder.receive() : null;
        if (d == null) return;
        final text = utf8.decode(d.data);
        searches.add(text);
        if (!text.contains('InternetGatewayDevice:1')) return;
        responder.send(
          utf8.encode(
            'HTTP/1.1 200 OK\r\nCACHE-CONTROL: max-age=120\r\nST: urn:schemas-upnp-org:device:'
            'InternetGatewayDevice:1\r\nUSN: uuid:1::urn:schemas-upnp-org:device:InternetGatewayDevice:1\r\n'
            'EXT:\r\nSERVER: Linux UPnP/1.1 MiniUPnPd/2.3\r\nLocation: ${igd.v1}\r\n\r\n',
          ),
          d.address,
          d.port,
        );
      });
      final silentNat = await FakeNat.start();
      silentNat.silent = true;
      addTearDown(silentNat.stop);
      final d = RouterDoors(
        network: _net(gateway: _local, address: _local),
        ssdpAddress: _local,
        ssdpPort: responder.port,
        natPort: silentNat.port,
        wait: _wait,
      );
      expect((await d.open(outsidePort: 443, insidePort: 8443, ipv6: false)).protocol, DoorProtocol.upnp);
      expect(searches.first, startsWith('M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\nMAN: "ssdp:discover"'));
      await d.close();
    });
  });

  test('the SSDP search is also sent to the router itself, whose answer to that a firewall lets in', () async {
    final gateway = InternetAddress('127.0.0.2');
    final router = await RawDatagramSocket.bind(gateway, 0);
    addTearDown(router.close);
    final searches = <String>[];
    router.listen((e) {
      final d = e == RawSocketEvent.read ? router.receive() : null;
      if (d != null) searches.add(utf8.decode(d.data));
    });
    final d = RouterDoors(
      network: _net(gateway: gateway, address: _local),
      ssdpAddress: _local,
      ssdpPort: router.port,
      natPort: _sink.port,
      wait: _wait,
    );
    await d.open(outsidePort: 443, insidePort: 8443, ipv6: false);
    expect(searches, isNotEmpty);
    expect(searches.first, startsWith('M-SEARCH * HTTP/1.1\r\nHOST: 127.0.0.2:${router.port}\r\n'));
  });

  group('PCP and NAT-PMP', () {
    late FakeNat nat;
    setUp(() async => nat = await FakeNat.start());
    tearDown(() => nat.stop());

    RouterDoors doors() => RouterDoors(
      network: _net(gateway: _local, address: _local),
      natPort: nat.port,
      ssdpAddress: _local,
      ssdpPort: _sink.port,
      wait: _wait,
    );

    test('PCP: opens, renews and closes with the same nonce', () async {
      final d = doors();
      final r = await d.open(outsidePort: 443, insidePort: 8443, ipv6: false);
      expect(r.toString(), 'open 203.0.113.9 443 pcp');
      final q = nat.requests.single;
      expect(q.length, 60);
      expect([q[0], q[1], _u32(q, 4), q[36], _u16(q, 40), _u16(q, 42)], [2, 1, 600, 6, 8443, 443]);
      expect(q.sublist(8, 24), [...List.filled(10, 0), 0xff, 0xff, 127, 0, 0, 1]);
      expect(q.sublist(44, 60), [...List.filled(10, 0), 0xff, 0xff, 0, 0, 0, 0]);
      expect((await d.renew()).single.ok, isTrue);
      expect(await d.outsideAddress(), InternetAddress('203.0.113.9'));
      await d.close();
      expect(_u32(nat.requests.last, 4), 0);
      for (final later in nat.requests.skip(1)) {
        expect(later.sublist(24, 36), q.sublist(24, 36));
      }
    });

    test('PCP: another door handed out means taken (and it is given back); a shared address', () async {
      nat.givePort = 1025;
      expect((await doors().open(outsidePort: 443, insidePort: 8443, ipv6: false)).problem, DoorProblem.doorTaken);
      expect([_u32(nat.requests.last, 4), _u16(nat.requests.last, 42)], [0, 1025]);
      nat.givePort = null;
      nat.outside = [100, 72, 1, 2];
      expect((await doors().open(outsidePort: 443, insidePort: 8443, ipv6: false)).problem, DoorProblem.sharedAddress);
      expect(_u32(nat.requests.last, 4), 0);
    });

    test(
      'PCP refused, nothing else there; no outside address (NETWORK_FAILURE) is a router without internet',
      () async {
        nat.result = 2;
        expect(
          (await doors().open(outsidePort: 443, insidePort: 8443, ipv6: false)).problem,
          DoorProblem.routerRefused,
        );
        nat.result = 3;
        expect((await doors().open(outsidePort: 443, insidePort: 8443, ipv6: false)).problem, DoorProblem.noInternet);
      },
    );

    test('the time the router grants is kept: renewals come at half of the shortest', () async {
      nat.grant = 120;
      final d = doors();
      await d.open(outsidePort: 443, insidePort: 8443, ipv6: false);
      expect(d.shortestLease, const Duration(seconds: 120));
      await d.close();
      expect(d.shortestLease, isNull);
      nat.pcp = false;
      nat.grant = 90;
      final n = doors();
      await n.open(outsidePort: 443, insidePort: 8443, ipv6: false);
      expect(n.shortestLease, const Duration(seconds: 90));
      await n.close();
    });

    test("this PC's home address changed: the door asked from the old one is taken down with its own number, then "
        'asked again from the new one', () async {
      final d = doors();
      await d.open(outsidePort: 443, insidePort: 8443, ipv6: false);
      final first = nat.requests.single;
      final moved = InternetAddress('127.0.0.2');
      d.network = _net(gateway: _local, address: moved);
      expect((await d.renew()).single.ok, isTrue);
      final removal = nat.requests[1];
      expect(_u32(removal, 4), 0, reason: 'lifetime 0 takes it down');
      expect(removal.sublist(8, 24), first.sublist(8, 24), reason: 'for the old address');
      expect(removal.sublist(24, 36), first.sublist(24, 36), reason: 'with the number it was opened with');
      expect(nat.requests.last.sublist(8, 24), [...List.filled(10, 0), 0xff, 0xff, 127, 0, 0, 2]);
      expect(_u32(nat.requests.last, 4), 600);
      await d.close();
    });

    test('a NAT-PMP-only router: PCP answered with version 0, then NAT-PMP', () async {
      nat.pcp = false;
      final d = doors();
      expect((await d.open(outsidePort: 443, insidePort: 8443, ipv6: false)).toString(), 'open 203.0.113.9 443 natPmp');
      final map = nat.requests.last;
      expect([map[0], map[1], _u16(map, 4), _u16(map, 6), _u32(map, 8)], [0, 2, 8443, 443, 600]);
      expect((await d.renew()).single.protocol, DoorProtocol.natPmp);
      await d.close();
      final last = nat.requests.last;
      expect([last[1], _u16(last, 4), _u16(last, 6), _u32(last, 8)], [2, 8443, 0, 0]);
    });

    test('NAT-PMP: a router behind another router, a shared address, no internet, a refusal', () async {
      nat.pcp = false;
      nat.outside = [10, 0, 0, 2];
      expect((await doors().open(outsidePort: 443, insidePort: 8443, ipv6: false)).problem, DoorProblem.doubleNat);
      nat.outside = [100, 64, 0, 2];
      expect((await doors().open(outsidePort: 443, insidePort: 8443, ipv6: false)).problem, DoorProblem.sharedAddress);
      nat.result = 3; // Network Failure: no outside address
      expect((await doors().open(outsidePort: 443, insidePort: 8443, ipv6: false)).problem, DoorProblem.noInternet);
      nat.result = 0;
      nat.outside = [203, 0, 113, 9];
      nat.result = 2;
      expect((await doors().open(outsidePort: 443, insidePort: 8443, ipv6: false)).problem, DoorProblem.routerRefused);
    });

    test('nothing answers: no router, quickly', () async {
      nat.silent = true;
      final clock = Stopwatch()..start();
      expect((await doors().open(outsidePort: 443, insidePort: 8443, ipv6: false)).problem, DoorProblem.noRouterAnswer);
      expect(clock.elapsed, lessThan(const Duration(seconds: 2)));
    });

    test('PCP IPv6 pinhole', () async {
      final nat6 = await FakeNat.start(InternetAddress.loopbackIPv6);
      addTearDown(nat6.stop);
      final mine = InternetAddress.loopbackIPv6;
      final d = RouterDoors(
        network: _net(gateway6: mine, addresses6: [mine]),
        natPort: nat6.port,
        ssdpAddress: _local,
        ssdpPort: _sink.port,
        wait: _wait,
      );
      final r = await d.open(outsidePort: 443, insidePort: 8443, ipv6: true);
      expect(r.toString(), 'open ::1 8443 pcp');
      final q = nat6.requests.first;
      expect(
        [q.sublist(8, 24), _u16(q, 40), _u16(q, 42), q.sublist(44, 60)],
        [mine.rawAddress, 8443, 8443, List.filled(16, 0)],
      );
      await d.close();
      expect(_u32(nat6.requests.last, 4), 0);
    });
  });

  test('a VPN carrying the traffic: nothing is asked', () async {
    final d = RouterDoors(
      network: _net(gateway: _local, address: _local, vpn: true),
      ssdpAddress: _local,
      ssdpPort: _sink.port,
      wait: _wait,
    );
    expect((await d.open(outsidePort: 443, insidePort: 8443, ipv6: false)).problem, DoorProblem.vpnActive);
  });
}
