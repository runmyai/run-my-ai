import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import '../system/win32_routes.dart';

/// How long a door is asked for, in seconds; [RouterDoors.renew] asks again well before it ends. Short, so a door the
/// app could not close (it crashed) closes by itself within minutes.
const leaseSeconds = 600;

/// The name a door carries in the router's list, so people can tell what opened it.
const doorName = 'Run My AI';

/// The UDP port PCP and NAT-PMP routers listen on.
const natPmpPort = 5351;

/// Why a door to this PC could not be opened.
enum DoorProblem {
  /// The router's own outside address is one the internet provider shares among many homes (100.64.0.0/10, DS-Lite).
  sharedAddress,

  /// The router's own outside address is a private one (10/8, 172.16/12, 192.168/16): it sits behind another router.
  doubleNat,

  /// The router answered, but it has no internet connection itself (no outside address).
  noInternet,

  /// No router answered PCP, NAT-PMP or UPnP.
  noRouterAnswer,

  /// The router answered but would not open the door (UPnP or its port forwarding turned off, or not allowed).
  routerRefused,

  /// Another device in the home already holds that outside door.
  doorTaken,

  /// Traffic to the internet leaves through a VPN, so a door on the home router would not reach this PC's replies.
  vpnActive,

  /// This PC has no global IPv6 address (or no IPv6 route to the internet).
  noIpv6,

  /// The router answered but would not let IPv6 connections in to this PC.
  ipv6Blocked,
}

/// How a door was opened; [direct]: the PC has a public address itself (it dials the internet, e.g. PPPoE), so no
/// router is in between and the door is the PC's own port.
enum DoorProtocol { pcp, natPmp, upnp, direct }

/// What asking for a door gave: the [address] and [port] people connect to and the [protocol] the router took, or
/// the [problem] that stopped it.
class DoorResult {
  const DoorResult.open(InternetAddress this.address, int this.port, DoorProtocol this.protocol) : problem = null;
  const DoorResult.failed(DoorProblem this.problem) : address = null, port = null, protocol = null;

  /// The router's outside IPv4 address, or for an IPv6 door this PC's own global address.
  final InternetAddress? address;
  final int? port;
  final DoorProtocol? protocol;
  final DoorProblem? problem;

  bool get ok => problem == null;

  @override
  String toString() => ok ? 'open ${address!.address} $port ${protocol!.name}' : 'failed ${problem!.name}';
}

/// What the PC knows about its own network: the routers (IPv4 and IPv6), its IPv4 address towards the router, its
/// global IPv6 addresses (stable ones first), and whether internet traffic leaves through a VPN.
typedef HomeNetwork = ({
  InternetAddress? gateway,
  InternetAddress? gateway6,
  InternetAddress? address,
  List<InternetAddress> addresses6,
  bool vpn,
});

/// The way out the system takes to an address: the network device and the router on it (null when the device leads
/// straight there, as a VPN tunnel does).
typedef Route = ({String device, InternetAddress? gateway});

/// Whether [address] can be reached from the whole internet. IPv4: not private (10/8, 172.16/12, 192.168/16), not
/// shared by the internet provider (100.64/10), not DS-Lite's inside address (192.0.0/24) and not loopback, link-local,
/// benchmark, multicast or reserved. IPv6: a global unicast address (2000::/3).
bool isPublicAddress(InternetAddress address) {
  final b = address.rawAddress;
  if (address.type == InternetAddressType.IPv6) return (b[0] & 0xe0) == 0x20;
  if (b.length != 4) return false;
  return !(b[0] == 0 ||
      b[0] == 10 ||
      b[0] == 127 ||
      b[0] >= 224 ||
      (b[0] == 100 && (b[1] & 0xc0) == 64) ||
      (b[0] == 169 && b[1] == 254) ||
      (b[0] == 172 && (b[1] & 0xf0) == 16) ||
      (b[0] == 192 && b[1] == 0 && b[2] == 0) ||
      (b[0] == 192 && b[1] == 168) ||
      (b[0] == 198 && (b[1] & 0xfe) == 18));
}

/// What is wrong with a router's outside address [address], or null when it can be reached from the internet: none
/// (empty or 0.0.0.0, the router is not connected), a private one (a router behind another router), or another kind
/// that is not public (shared by the internet provider).
DoorProblem? outsideProblem(InternetAddress? address) {
  if (address == null || address.rawAddress.every((b) => b == 0)) return DoorProblem.noInternet;
  if (isPublicAddress(address)) return null;
  final b = address.rawAddress;
  final private = b.length == 4 && (b[0] == 10 || (b[0] == 172 && (b[1] & 0xf0) == 16) || (b[0] == 192 && b[1] == 168));
  return private ? DoorProblem.doubleNat : DoorProblem.sharedAddress;
}

/// Whether the network device [name] is a VPN or other tunnel (OpenVPN tun/tap, WireGuard, macOS utun, IPsec, and the
/// names VPN apps give their WireGuard devices). Not PPP: a PC dialling its own internet (PPPoE) uses ppp devices and has
/// a public address itself.
bool isVpnDevice(String name) =>
    RegExp(r'^(tun|tap|wg|utun|ipsec|vti|proton|nordlynx|mullvad|tailscale|zt|zerotier|openvpn)', caseSensitive: false)
        .hasMatch(name);

/// The way out Linux really takes to [target], asked with `ip -j route get` (iproute2): unlike /proc/net/route it
/// follows policy routing, which WireGuard tools, Mullvad and Tailscale exit nodes use. Null when `ip` is missing.
Future<({Route route, InternetAddress? source})?> _routeGet(String target) async {
  try {
    final r = await Process.run('ip', ['-j', 'route', 'get', target]).timeout(const Duration(seconds: 2));
    if (r.exitCode != 0) return null;
    final first = (jsonDecode(r.stdout as String) as List).first as Map;
    final device = first['dev'];
    if (device is! String) return null;
    final gateway = first['gateway'], source = first['prefsrc'];
    return (
      route: (device: device, gateway: gateway is String ? InternetAddress.tryParse(gateway.split('%').first) : null),
      source: source is String ? InternetAddress.tryParse(source) : null,
    );
  } on Object {
    return null;
  }
}

/// A network as an address and how many of its leading bits name the network.
typedef Network = ({List<int> net, int bits});

/// Between two columns of an IPv4 table (Windows' network names can have spaces).
final _tab = RegExp(r' *\t *');

/// The IPv4 networks this PC is on itself (reached without a router), from /proc/net/route: the routes without a
/// gateway, the default route left out. Routes on VPN devices and routes wider than /8 are left out too: a VPN that
/// sends the whole internet through itself (WireGuard's 0.0.0.0/1 and 128.0.0.0/1) is not a network around this PC.
List<Network> directNetworksV4(String procNetRoute) => [
  for (final line in procNetRoute.split('\n').skip(1))
    if (line.trim().split(_tab) case final f when f.length >= 8 && !isVpnDevice(f[0]))
      if ((_word(f[1]), _word(f[7]), int.tryParse(f[3], radix: 16)) case (final dest?, final mask?, final flags?))
        if (mask.fold(0, (n, byte) => n + _ones(byte)) case final bits when bits >= 8)
          // Up, without a gateway, and not a reject route.
          if (flags & 0x1 != 0 && flags & 0x2 == 0 && flags & 0x200 == 0) (net: dest, bits: bits),
];

/// Whether [address] is in [network].
bool inNetwork(InternetAddress address, Network network) => _inPrefix(address.rawAddress, network.net, network.bits);

/// The IPv4 networks this PC is on itself: from the routing table on Linux and Windows; elsewhere the /24 around each of
/// its IPv4 addresses.
/// shortcut: macOS assumes a /24 (Dart does not give the prefix length); read it with getifaddrs in the macOS round.
Future<List<Network>> ownNetworksV4() async {
  if (Platform.isLinux) {
    try {
      return directNetworksV4(File('/proc/net/route').readAsStringSync());
    } on FileSystemException {
      // read below the way other systems do
    }
  }
  if (Platform.isWindows) {
    if (await windowsRoutes() case final table?) return directNetworksV4(table);
  }
  return [
    for (final i in await NetworkInterface.list(type: InternetAddressType.IPv4))
      for (final a in i.addresses) (net: [...a.rawAddress.take(3), 0], bits: 24),
  ];
}

/// The route Linux's main table takes to [target], from /proc/net/route: the longest matching prefix, then the lowest
/// metric. Its numbers are the kernel's raw words printed in hex, so they are read back in this CPU's byte order.
Route? routeV4(String procNetRoute, InternetAddress target) {
  Route? best;
  var bestBits = -1, bestMetric = 0;
  for (final line in procNetRoute.split('\n').skip(1)) {
    final f = line.trim().split(_tab);
    if (f.length < 8) continue;
    final dest = _word(f[1]), gateway = _word(f[2]), flags = int.tryParse(f[3], radix: 16);
    final metric = int.tryParse(f[6]), mask = _word(f[7]);
    if (dest == null || gateway == null || flags == null || metric == null || mask == null) continue;
    if (flags & 0x1 == 0 || flags & 0x200 != 0) continue; // not up, or a reject route
    final bits = mask.fold(0, (n, byte) => n + _ones(byte));
    if (!_inPrefix(target.rawAddress, dest, bits)) continue;
    if (bits > bestBits || (bits == bestBits && metric < bestMetric)) {
      best = (device: f[0], gateway: flags & 0x2 != 0 ? InternetAddress.fromRawAddress(gateway) : null);
      bestBits = bits;
      bestMetric = metric;
    }
  }
  return best;
}

/// The route Linux takes to [target], from /proc/net/ipv6_route (it lists every routing table). The router is
/// normally a link-local address, so it carries its device as the scope.
Route? routeV6(String procNetIpv6Route, InternetAddress target) {
  Route? best;
  var bestBits = -1, bestMetric = 0;
  for (final line in procNetIpv6Route.split('\n')) {
    final f = line.trim().split(RegExp(r'\s+'));
    if (f.length < 10) continue;
    final dest = _hex(f[0]), bits = int.tryParse(f[1], radix: 16), hop = _hex(f[4]);
    final metric = int.tryParse(f[5], radix: 16), flags = int.tryParse(f[8], radix: 16);
    if (dest == null || bits == null || hop == null || metric == null || flags == null) continue;
    if (flags & 0x1 == 0 || flags & 0x200 != 0) continue;
    if (!_inPrefix(target.rawAddress, dest, bits)) continue;
    if (bits > bestBits || (bits == bestBits && metric < bestMetric)) {
      // Null too when the device is gone (the system checks a scope's device).
      final scoped = flags & 0x2 != 0 && hop.any((b) => b != 0)
          ? InternetAddress.tryParse(
              '${InternetAddress.fromRawAddress(hop).address}${hop[0] == 0xfe ? '%${f[9]}' : ''}',
            )
          : null;
      best = (device: f[9], gateway: scoped);
      bestBits = bits;
      bestMetric = metric;
    }
  }
  return best;
}

/// This PC's global IPv6 addresses on [device] from /proc/net/if_inet6, stable ones first: temporary (privacy)
/// addresses change every day or so and would change the link with them. Deprecated, tentative and failed addresses
/// are left out.
List<InternetAddress> globalAddresses6(String procIfInet6, String device) {
  final stable = <InternetAddress>[], temporary = <InternetAddress>[];
  for (final line in procIfInet6.split('\n')) {
    final f = line.trim().split(RegExp(r'\s+'));
    if (f.length < 6 || f[5] != device) continue;
    final raw = _hex(f[0]), flags = int.tryParse(f[4], radix: 16);
    if (raw == null || flags == null || flags & 0x68 != 0) continue; // deprecated, tentative, failed the dup check
    final address = InternetAddress.fromRawAddress(raw);
    if (isPublicAddress(address)) (flags & 0x01 != 0 ? temporary : stable).add(address);
  }
  return [...stable, ...temporary];
}

/// Reads [HomeNetwork] from the system. Linux: the routing tables and addresses in /proc. Elsewhere the global IPv6
/// addresses (without the stable / temporary tell) and, on Windows, the IPv4 route; UPnP finds the router without them.
Future<HomeNetwork> readHomeNetwork() async {
  if (!Platform.isLinux) {
    final addresses6 = [
      for (final i in await NetworkInterface.list(type: InternetAddressType.IPv6))
        for (final a in i.addresses)
          if (isPublicAddress(a)) a,
    ];
    final route = routeV4(await windowsRoutes() ?? '', InternetAddress('1.1.1.1'));
    return (
      gateway: route?.gateway,
      gateway6: null,
      address: await _addressOn(route?.device),
      addresses6: addresses6,
      vpn: isVpnDevice(route?.device ?? ''),
    );
  }
  String read(String path) {
    try {
      return File(path).readAsStringSync();
    } on FileSystemException {
      return '';
    }
  }

  // Any public address will do: the route to it is the route to the internet. `ip route get` first (it sees policy
  // routing); /proc's main table when `ip` is not there.
  final asked = await _routeGet('1.1.1.1'), asked6 = await _routeGet('2606:4700:4700::1111');
  final route = asked?.route ?? routeV4(read('/proc/net/route'), InternetAddress('1.1.1.1'));
  final route6 = asked6?.route ?? routeV6(read('/proc/net/ipv6_route'), InternetAddress('2606:4700:4700::1111'));
  final address = asked?.source ?? await _addressOn(route?.device);
  return (
    gateway: route?.gateway,
    gateway6: route6?.gateway,
    address: address,
    addresses6: route6 == null ? <InternetAddress>[] : globalAddresses6(read('/proc/net/if_inet6'), route6.device),
    vpn: isVpnDevice(route?.device ?? '') || isVpnDevice(route6?.device ?? ''),
  );
}

/// This PC's IPv4 address on [device].
Future<InternetAddress?> _addressOn(String? device) async {
  for (final i in await NetworkInterface.list(type: InternetAddressType.IPv4)) {
    if (i.name == device && i.addresses.isNotEmpty) return i.addresses.first;
  }
  return null;
}

/// The services a UPnP device description lists, each with its control address resolved against the description's
/// URLBase (UPnP 1.0) or else the address it was read from.
List<({String type, Uri control})> upnpServices(String xml, Uri location) {
  final base = _xmlValue(xml, 'URLBase');
  final root = base == null || base.isEmpty ? location : Uri.parse(base);
  return [
    for (final m in RegExp(r'<service>(.*?)</service>', dotAll: true).allMatches(xml))
      if (_xmlValue(m[1]!, 'serviceType') case final type?)
        if (_xmlValue(m[1]!, 'controlURL') case final control?)
          // A router is controlled at its own address: one naming another host is left out.
          if (root.resolve(control) case final at when at.host == location.host) (type: type, control: at),
  ];
}

/// A UPnP router's answer with an error code (718: the door is taken, 725: only doors without an end, 606: not
/// allowed ...).
class UpnpError implements Exception {
  const UpnpError(this.code);
  final int? code;

  @override
  String toString() => 'UPnP error $code';
}

/// Asks the home router to open doors from the internet to this PC, keeps them open and closes them again. It tries
/// PCP first (the current standard, sent straight to the router, with IPv6 pinholes), then NAT-PMP (its older
/// cousin: Apple routers and some VPNs), then UPnP IGD, the one most home routers speak. UPnP's search runs alongside
/// the other two, so the whole try takes about two seconds when nothing answers.
class RouterDoors {
  /// Tests give a fixed [network], a known [description] address (no search), a [ssdpAddress] / [ssdpPort] for the
  /// search, the [natPort] PCP and NAT-PMP are sent to, and a shorter [wait] before the first resend.
  RouterDoors({
    this.network,
    this.description,
    InternetAddress? ssdpAddress,
    this.ssdpPort = 1900,
    this.natPort = natPmpPort,
    this.wait = const Duration(milliseconds: 250),
  }) : ssdpAddress = ssdpAddress ?? InternetAddress('239.255.255.250');

  /// The network as tests set it (it may change while doors are held); null: read from the system each time.
  HomeNetwork? network;
  final Uri? description;
  final InternetAddress ssdpAddress;
  final int ssdpPort;
  final int natPort;
  final Duration wait;

  final _doors = <_Door>[];
  Future<_Igd?>? _igd;

  /// Opens the outside door [outsidePort] to [insidePort] on this PC. With [ipv6] it lets IPv6 connections in to
  /// [insidePort] on this PC's own global address instead (IPv6 has no address sharing, so the door is [insidePort]
  /// and [outsidePort] is not used). Opening a door this object already holds asks for it again.
  Future<DoorResult> open({required int outsidePort, required int insidePort, required bool ipv6}) async {
    if (_refusing) return const DoorResult.failed(DoorProblem.noRouterAnswer);
    final result = await _open(network ?? await readHomeNetwork(), outsidePort, insidePort, ipv6);
    if (!_refusing) return result;
    await close(); // hosting stopped while the router was being asked: nothing stays open
    return const DoorResult.failed(DoorProblem.noRouterAnswer);
  }

  var _refusing = false;

  /// Hosting is stopping: from now on nothing is opened, and a door an [open] or [renew] still under way gets is
  /// closed again at once. [close] closes the ones held.
  void refuseMore() => _refusing = true;

  /// Asks again for every door opened: leases are refreshed, and doors a restarted router forgot come back. One result
  /// per door, in the order they were opened.
  Future<List<DoorResult>> renew() async {
    if (_refusing) return const [];
    final net = network ?? await readHomeNetwork();
    final doors = List.of(_doors);
    await _followLocalAddress(doors);
    // A PCP or NAT-PMP door leads to the address it was asked from. This PC has another one now: the old door is taken
    // down first, with the number it was opened with, so asking again from the new address is not refused as taken.
    // (The router takes a removal only from the old address; when this PC no longer has it, the old door ends with
    // its lease.)
    for (final door in doors) {
      if (door.protocol != DoorProtocol.pcp && door.protocol != DoorProtocol.natPmp) continue;
      final now = door.ipv6 ? net.addresses6.firstOrNull : net.address;
      if (now == null || now.address == door.internal.address) continue;
      _doors.remove(door);
      await _remove(door);
    }
    final results = [
      for (final door in doors)
        if (door.pinhole != null && await _updatePinhole(door))
          DoorResult.open(door.internal, door.insidePort, DoorProtocol.upnp)
        else
          await _open(net, door.outsidePort, door.insidePort, door.ipv6, only: door.protocol),
    ];
    if (_refusing) await close();
    return results;
  }

  /// This PC got another address on the home network (the router handed out a new one): its UPnP doors still lead to
  /// the old address, where nothing or another device answers. They are taken down, and the router is looked up
  /// afresh, so asking again opens them to the new address.
  Future<void> _followLocalAddress(List<_Door> doors) async {
    final igd = await _igd;
    if (igd == null) return;
    final InternetAddress local;
    try {
      final socket = await Socket.connect(igd.wan.host, igd.wan.port, timeout: _httpWait);
      local = socket.address;
      socket.destroy();
    } on Exception {
      return; // the router is away now: asking again will say so
    }
    if (local.address == igd.local.address) return;
    for (final door in doors.where((d) => d.protocol == DoorProtocol.upnp && d.pinhole == null)) {
      _doors.remove(door);
      await _remove(door);
    }
    _igd = null;
  }

  /// Closes every door this object opened. A door the router already forgot counts as closed. One the router did not
  /// confirm closing (it is away) stays held, so [saved] still lists it and the next start can close it.
  Future<void> close() async {
    final doors = List.of(_doors);
    _doors.clear();
    final closed = await Future.wait(doors.map(_remove));
    for (final (i, door) in doors.indexed) {
      if (!closed[i]) _doors.add(door);
    }
  }

  /// The shortest time a PCP or NAT-PMP router granted a door for (it may grant less than asked), or null when no
  /// such door is held: the doors must be asked for again well before it ends.
  Duration? get shortestLease {
    final leases = [
      for (final d in _doors)
        if (d.protocol != DoorProtocol.upnp && d.protocol != DoorProtocol.direct && d.lease > 0) d.lease,
    ];
    return leases.isEmpty ? null : Duration(seconds: leases.reduce(min));
  }

  /// Closes the door this object opened on outside door [outsidePort] (for an IPv6 door: its port), keeping the others.
  Future<void> closeOne({required int outsidePort, required bool ipv6}) async {
    final doors = _doors.where((d) => d.ipv6 == ipv6 && d.outsidePort == outsidePort).toList();
    _doors.removeWhere(doors.contains);
    await Future.wait(doors.map(_remove));
  }

  /// The doors held now as plain records to keep on disk, so [closeSaved] can close them after the app ended without
  /// closing them (a crash).
  List<Map<String, Object?>> get saved => [
    for (final d in _doors)
      {
        'ipv6': d.ipv6,
        'outsidePort': d.outsidePort,
        'insidePort': d.insidePort,
        'protocol': d.protocol.name,
        'internal': d.internal.address,
        'router': d.router?.address,
        'nonce': base64.encode(d.nonce),
        'pinhole': d.pinhole,
      },
  ];

  /// Closes doors an earlier run left open, from [saved]'s records. Records that do not read and errors are passed over.
  Future<void> closeSaved(List<Object?> records) async {
    final net = network ?? await readHomeNetwork();
    final doors = <_Door>[];
    for (final r in records.whereType<Map<String, Object?>>()) {
      try {
        final protocol = DoorProtocol.values.byName(r['protocol']! as String);
        final igd = protocol == DoorProtocol.upnp ? await _upnp(net) : null;
        if (protocol == DoorProtocol.upnp && igd == null) continue;
        doors.add(
          _Door(
            r['ipv6']! as bool,
            r['outsidePort']! as int,
            r['insidePort']! as int,
            protocol,
            InternetAddress(r['internal']! as String),
            router: r['router'] == null ? null : InternetAddress(r['router']! as String),
            nonce: base64.decode(r['nonce']! as String),
            igd: igd,
          )..pinhole = r['pinhole'] as String?,
        );
      } on Object {
        continue;
      }
    }
    await Future.wait(doors.map(_remove));
  }

  /// The router's outside IPv4 address as it reports it now (null when it does not say), to see when it changes. It
  /// may be one that cannot be reached, 0.0.0.0 when the router has none: check it with [outsideProblem].
  Future<InternetAddress?> outsideAddress() async {
    final net = network ?? await readHomeNetwork();
    final door = _doors.where((d) => !d.ipv6).firstOrNull;
    if (door?.protocol == DoorProtocol.pcp && door!.router != null) {
      final a = await _udp(door.internal, door.router!, _pcpRequest(door, leaseSeconds), _pcpAnswer(door.nonce));
      if (a == null || a[0] != 2) return null;
      // 3 NETWORK_FAILURE: the router has no outside address now.
      if (a[3] == 3) return InternetAddress.anyIPv4;
      return a[3] == 0 ? _address16(a, 44) : null;
    }
    if (door?.protocol != DoorProtocol.upnp && net.gateway != null && net.address != null) {
      final a = await _natPmpOutside(net.address!, net.gateway!);
      if (a != null) return a;
    }
    final igd = await _upnp(net);
    if (igd == null) return null;
    try {
      final text = _xmlValue(await _wanOutside(igd), 'NewExternalIPAddress') ?? '';
      // Empty: the router has no outside address now (it is not connected).
      return text.isEmpty ? InternetAddress.anyIPv4 : InternetAddress.tryParse(text);
    } on Exception {
      return null;
    }
  }

  /// A free outside door to ask for: [preferred] when no other device holds it, else the usual https stand-ins 8443
  /// and 4443, else the next ports up. Only UPnP routers can say which doors are held; with the others (or none)
  /// [preferred] comes back and [open] tells whether it was free.
  Future<int> freeOutsidePort({int preferred = 443}) async {
    final igd = await _upnp(network ?? await readHomeNetwork());
    if (igd == null) return preferred;
    final candidates = {preferred, 8443, 4443, for (var p = preferred + 1; p <= preferred + 20; p++) p};
    for (final port in candidates) {
      if (port <= 65535 && !await _takenByOther(igd, port)) return port;
    }
    return preferred;
  }

  Future<DoorResult> _open(HomeNetwork net, int outside, int inside, bool ipv6, {DoorProtocol? only}) async {
    if (net.vpn) return const DoorResult.failed(DoorProblem.vpnActive);
    if (ipv6 && net.addresses6.isEmpty) return const DoorResult.failed(DoorProblem.noIpv6);
    var old = _doors.where((d) => d.ipv6 == ipv6 && d.insidePort == inside).firstOrNull;
    if (old != null && old.outsidePort != outside && !ipv6) {
      _doors.remove(old);
      await _remove(old); // the same inside door asked on another outside door: the old one goes
      old = null;
    }
    // PCP renews and closes a door only with the number it was opened with.
    final nonce = old?.nonce ?? Uint8List.fromList([for (var i = 0; i < 12; i++) Random.secure().nextInt(256)]);
    final igd = only == null || only == DoorProtocol.upnp ? _upnp(net) : Future<_Igd?>.value();
    final result = await (ipv6
        ? _open6(net, inside, nonce, only, igd)
        : _open4(net, outside, inside, nonce, only, igd));
    // The new door replaces the old one; when asking again failed, the old one is kept so close still removes it.
    if (result.ok) _doors.remove(old);
    return result;
  }

  Future<DoorResult> _open4(
    HomeNetwork net,
    int outside,
    int inside,
    Uint8List nonce,
    DoorProtocol? only,
    Future<_Igd?> igd,
  ) async {
    final gateway = net.gateway, address = net.address;
    // The PC dials the internet itself (no router on its way out, e.g. PPPoE) and holds a public address: nothing to
    // ask, the door is its own port. With a router in between, a public-looking address is not proof (some networks
    // use public ranges inside), so the router is asked as usual.
    if (address != null && gateway == null && isPublicAddress(address)) {
      return DoorResult.open(address, inside, DoorProtocol.direct);
    }
    final tried = <DoorResult>[];
    bool settled(DoorResult r) =>
        r.ok ||
        const {
          DoorProblem.sharedAddress,
          DoorProblem.doubleNat,
          DoorProblem.noInternet,
          DoorProblem.doorTaken,
        }.contains(r.problem);
    if (gateway != null && address != null && only != DoorProtocol.upnp) {
      final door = _Door(false, outside, inside, DoorProtocol.pcp, address, router: gateway, nonce: nonce);
      // Renewing a NAT-PMP door goes straight to NAT-PMP (a one-byte version 0 stands for the router's answer).
      final answer = only == DoorProtocol.natPmp
          ? Uint8List(1)
          : await _udp(address, gateway, _pcpRequest(door, leaseSeconds), _pcpAnswer(nonce));
      // A NAT-PMP router answers a PCP request with its own version 0 (RFC 6886 3.5), so silence means neither is
      // there and NAT-PMP is not tried.
      if (answer != null) {
        tried.add(answer[0] == 2 ? await _pcpResult(door, answer) : await _natPmpMap(door));
        if (settled(tried.last)) return tried.last;
      }
    }
    final device = await igd;
    if (device != null) {
      final r = await _upnpMap(device, outside, inside);
      if (settled(r)) return r;
      tried.add(r);
    }
    // No router answered, but this PC holds a public address itself (a modem in bridge mode, some campus networks): it
    // may be reachable as it is. It listens on its own port, and the certificate check proves whether it is.
    if (only == null &&
        address != null &&
        isPublicAddress(address) &&
        tried.every((r) => !r.ok && r.problem == DoorProblem.noRouterAnswer)) {
      return DoorResult.open(address, inside, DoorProtocol.direct);
    }
    return DoorResult.failed(
      tried.any((r) => r.problem != DoorProblem.noRouterAnswer)
          ? DoorProblem.routerRefused
          : DoorProblem.noRouterAnswer,
    );
  }

  Future<DoorResult> _open6(HomeNetwork net, int inside, Uint8List nonce, DoorProtocol? only, Future<_Igd?> igd) async {
    final address = net.addresses6.first, gateway = net.gateway6;
    var answered = false;
    if (gateway != null && (only == null || only == DoorProtocol.pcp)) {
      final door = _Door(true, inside, inside, DoorProtocol.pcp, address, router: gateway, nonce: nonce);
      final a = await _udp(address, gateway, _pcpRequest(door, leaseSeconds), _pcpAnswer(nonce));
      if (a != null && a[0] == 2 && a[3] == 0) {
        door.lease = _u32(a, 4);
        _doors.add(door);
        return DoorResult.open(address, inside, DoorProtocol.pcp);
      }
      answered = a != null;
    }
    final device = await igd;
    final firewall = device?.firewall;
    if (device != null && firewall != null) {
      try {
        final status = await _soap(firewall, _firewallType, 'GetFirewallStatus', {});
        // No IPv6 firewall on the router: everything already comes in, there is nothing to open.
        if (_xmlValue(status, 'FirewallEnabled') == '0') return DoorResult.open(address, inside, DoorProtocol.upnp);
        if (_xmlValue(status, 'InboundPinholeAllowed') == '0') return const DoorResult.failed(DoorProblem.ipv6Blocked);
        final door = _Door(true, inside, inside, DoorProtocol.upnp, address, igd: device);
        final added = await _soap(firewall, _firewallType, 'AddPinhole', {
          'RemoteHost': '',
          'RemotePort': 0,
          'InternalClient': address.address,
          'InternalPort': inside,
          'Protocol': 6,
          'LeaseTime': leaseSeconds,
        });
        door.pinhole = _xmlValue(added, 'UniqueID');
        _doors.add(door);
        return DoorResult.open(address, inside, DoorProtocol.upnp);
      } on UpnpError {
        answered = true;
      } on Exception {
        _igd = null;
      }
    }
    // A router that answered and would not open: blocked. One that never answered may simply not filter IPv6 at all (many
    // networks, often mobile ones, let incoming IPv6 through): nothing was opened and nothing needs closing, and the
    // certificate check that follows is the real proof that the internet reaches this PC.
    return answered
        ? const DoorResult.failed(DoorProblem.ipv6Blocked)
        : DoorResult.open(address, inside, DoorProtocol.direct);
  }

  Future<DoorResult> _pcpResult(_Door door, Uint8List answer) async {
    if (answer[3] != 0) {
      // 11 CANNOT_PROVIDE_EXTERNAL: the asked door is held by someone else. 3 NETWORK_FAILURE: no outside address.
      return DoorResult.failed(switch (answer[3]) {
        11 => DoorProblem.doorTaken,
        3 => DoorProblem.noInternet,
        _ => DoorProblem.routerRefused,
      });
    }
    final outside = _address16(answer, 44), port = ByteData.sublistView(answer).getUint16(42);
    // Without PCP's PREFER_FAILURE option a router hands out another door when the asked one is held.
    final problem = port != door.outsidePort ? DoorProblem.doorTaken : outsideProblem(outside);
    if (problem != null) {
      await _remove(
        _Door(false, port, door.insidePort, DoorProtocol.pcp, door.internal, router: door.router, nonce: door.nonce),
      );
      return DoorResult.failed(problem);
    }
    door.lease = _u32(answer, 4);
    _doors.add(door);
    return DoorResult.open(outside, port, DoorProtocol.pcp);
  }

  Future<DoorResult> _natPmpMap(_Door pcpDoor) async {
    final router = pcpDoor.router!;
    final door = _Door(
      false,
      pcpDoor.outsidePort,
      pcpDoor.insidePort,
      DoorProtocol.natPmp,
      pcpDoor.internal,
      router: router,
    );
    final outside = await _natPmpOutside(door.internal, router);
    if (outside == null) return const DoorResult.failed(DoorProblem.routerRefused);
    if (outsideProblem(outside) case final problem?) return DoorResult.failed(problem);
    final a = await _udp(
      door.internal,
      router,
      _natPmpRequest(door, leaseSeconds),
      (d) => d.length >= 16 && d[0] == 0 && d[1] == 130 && _u16(d, 8) == door.insidePort,
    );
    if (a == null) return const DoorResult.failed(DoorProblem.noRouterAnswer);
    if (_u16(a, 2) != 0) return const DoorResult.failed(DoorProblem.routerRefused);
    if (_u16(a, 10) != door.outsidePort) {
      await _remove(door);
      return const DoorResult.failed(DoorProblem.doorTaken);
    }
    door.lease = _u32(a, 12);
    _doors.add(door);
    return DoorResult.open(outside, door.outsidePort, DoorProtocol.natPmp);
  }

  /// The router's outside address by NAT-PMP; 0.0.0.0 when it has none now (3 Network Failure).
  Future<InternetAddress?> _natPmpOutside(InternetAddress from, InternetAddress router) async {
    final a = await _udp(from, router, [0, 0], (d) => d.length >= 12 && d[0] == 0 && d[1] == 128);
    if (a == null) return null;
    if (_u16(a, 2) == 3) return InternetAddress.anyIPv4;
    return _u16(a, 2) != 0 ? null : InternetAddress.fromRawAddress(a.sublist(8, 12));
  }

  Future<DoorResult> _upnpMap(_Igd igd, int outside, int inside) async {
    try {
      final address = InternetAddress.tryParse(_xmlValue(await _wanOutside(igd), 'NewExternalIPAddress') ?? '');
      if (outsideProblem(address) case final problem?) {
        // Not connected: the router is looked up afresh next time (it may list another connection once it is).
        if (problem == DoorProblem.noInternet) _igd = null;
        return DoorResult.failed(problem);
      }
      if (await _takenByOther(igd, outside)) return const DoorResult.failed(DoorProblem.doorTaken);
      final door = _Door(false, outside, inside, DoorProtocol.upnp, igd.local, igd: igd);
      await _addMapping(door);
      _doors.add(door);
      return DoorResult.open(address!, outside, DoorProtocol.upnp);
    } on UpnpError catch (e) {
      // 718 ConflictInMappingEntry, 729 ConflictWithOtherMechanisms.
      return DoorResult.failed(e.code == 718 || e.code == 729 ? DoorProblem.doorTaken : DoorProblem.routerRefused);
    } on Exception {
      _igd = null;
      return const DoorResult.failed(DoorProblem.noRouterAnswer);
    }
  }

  Future<void> _addMapping(_Door door) async {
    final igd = door.igd!;
    Future<String> add() => _soap(igd.wan, igd.wanType, 'AddPortMapping', {
      'NewRemoteHost': '',
      'NewExternalPort': door.outsidePort,
      'NewProtocol': 'TCP',
      'NewInternalPort': door.insidePort,
      'NewInternalClient': door.internal.address,
      'NewEnabled': 1,
      'NewPortMappingDescription': doorName,
      'NewLeaseDuration': door.lease,
    });
    try {
      await add();
    } on UpnpError catch (e) {
      if (e.code != 725 || door.lease == 0) rethrow;
      // OnlyPermanentLeasesSupported: the door then stays until it is closed (or the router restarts).
      door.lease = 0;
      await add();
    }
  }

  /// Whether another device holds outside door [port] on a UPnP router. A door held by this PC (left from an
  /// earlier run) counts as free: asking for it again takes it over.
  Future<bool> _takenByOther(_Igd igd, int port) async {
    try {
      final entry = await _soap(igd.wan, igd.wanType, 'GetSpecificPortMappingEntry', {
        'NewRemoteHost': '',
        'NewExternalPort': port,
        'NewProtocol': 'TCP',
      });
      final client = _xmlValue(entry, 'NewInternalClient');
      return client != null && client.isNotEmpty && client != igd.local.address;
    } on Exception {
      return false; // 714 NoSuchEntryInArray: free; anything else: AddPortMapping will tell
    }
  }

  Future<bool> _updatePinhole(_Door door) async {
    try {
      await _soap(door.igd!.firewall!, _firewallType, 'UpdatePinhole', {
        'UniqueID': door.pinhole!,
        'NewLeaseTime': leaseSeconds,
      });
      return true;
    } on Exception {
      return false;
    }
  }

  /// Takes [door] down; false when the router did not answer (it may still hold the door).
  Future<bool> _remove(_Door door) async {
    try {
      switch (door.protocol) {
        case DoorProtocol.pcp:
          return await _udp(door.internal, door.router!, _pcpRequest(door, 0), _pcpAnswer(door.nonce)) != null;
        case DoorProtocol.natPmp:
          final a = _udp(door.internal, door.router!, _natPmpRequest(door, 0), (d) => d.length >= 16 && d[1] == 130);
          return await a != null;
        case DoorProtocol.upnp when door.pinhole != null:
          await _soap(door.igd!.firewall!, _firewallType, 'DeletePinhole', {'UniqueID': door.pinhole!});
        case DoorProtocol.upnp:
          await _soap(door.igd!.wan, door.igd!.wanType, 'DeletePortMapping', {
            'NewRemoteHost': '',
            'NewExternalPort': door.outsidePort,
            'NewProtocol': 'TCP',
          });
        case DoorProtocol.direct:
          break; // nothing was asked of a router
      }
      return true;
    } on UpnpError {
      return true; // the router answered: it does not hold that door (any more)
    } on Exception {
      return false; // the router is away
    }
  }

  Future<String> _wanOutside(_Igd igd) => _soap(igd.wan, igd.wanType, 'GetExternalIPAddress', {});

  /// The UPnP router, searched once and kept; a search that found nothing is repeated next time.
  Future<_Igd?> _upnp(HomeNetwork net) {
    final search = _igd ??= _findIgd(net);
    search.then((igd) {
      if (igd == null && identical(_igd, search)) _igd = null;
    });
    return search;
  }

  Future<_Igd?> _findIgd(HomeNetwork net) async {
    final known = description;
    // A router whose connections all answer without an address is not connected to the internet: it is still the
    // router (so the problem said is that one, not "no router").
    _Igd? unconnected;
    for (final location in known != null ? [known] : await _search(net.gateway)) {
      try {
        final services = upnpServices(await _get(location), location);
        // This PC's address as the router sees it: the one a connection to it leaves from.
        final socket = await Socket.connect(location.host, location.port, timeout: _httpWait);
        final local = socket.address;
        socket.destroy();
        final firewall = services.where((s) => s.type == _firewallType).firstOrNull?.control;
        // A router can list several WAN connections (one of them unused): take the first that has an address.
        for (final type in _wanTypes) {
          for (final s in services.where((s) => s.type == type)) {
            final igd = _Igd(s.control, type, firewall, local);
            try {
              final outside = _xmlValue(await _wanOutside(igd), 'NewExternalIPAddress') ?? '';
              if (outside.isNotEmpty && outside != '0.0.0.0') return igd;
              unconnected ??= igd;
            } on Exception {
              continue;
            }
          }
        }
      } on Exception {
        continue;
      }
    }
    return unconnected;
  }

  /// SSDP search: the description addresses of the gateway devices that answer, the router's own first. Stops as soon
  /// as the router answers.
  Future<List<Uri>> _search(InternetAddress? gateway) async {
    final RawDatagramSocket socket;
    try {
      socket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
      socket.multicastHops = 2; // as UPnP asks
    } on SocketException {
      return [];
    }
    final found = <Uri>[];
    final done = Completer<void>();
    socket.listen((event) {
      final d = event == RawSocketEvent.read ? socket.receive() : null;
      if (d == null) return;
      final m = RegExp(
        r'^location:\s*(\S+)',
        caseSensitive: false,
        multiLine: true,
      ).firstMatch(utf8.decode(d.data, allowMalformed: true));
      final location = m == null ? null : Uri.tryParse(m[1]!);
      if (location == null || !location.isScheme('http') || found.contains(location)) return;
      // A router's description is on the home network; an answer pointing anywhere else is not followed.
      final host = InternetAddress.tryParse(location.host);
      if (host == null || (host.address != gateway?.address && (host.isLoopback || isPublicAddress(host)))) return;
      // Anyone on the network can answer the search: only a few answers are looked at.
      if (found.length >= 8) return;
      final fromRouter = gateway != null && (location.host == gateway.address || _same(d.address, gateway));
      fromRouter ? found.insert(0, location) : found.add(location);
      if (fromRouter && !done.isCompleted) done.complete();
    });
    try {
      for (var round = 0; round < 2 && !done.isCompleted; round++) {
        for (final target in _searchTargets) {
          socket.send(
            utf8.encode(
              'M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\nMAN: "ssdp:discover"\r\n'
              'MX: 1\r\nST: $target\r\n\r\n',
            ),
            ssdpAddress,
            ssdpPort,
          );
          // Also asked of the router itself: its answer to that comes from where the question went, so a firewall on
          // this PC that drops answers to the group's question (ufw, firewalld's public zone) lets this one in.
          if (gateway != null) {
            socket.send(
              utf8.encode(
                'M-SEARCH * HTTP/1.1\r\nHOST: ${gateway.address}:$ssdpPort\r\nMAN: "ssdp:discover"\r\n'
                'ST: $target\r\n\r\n',
              ),
              gateway,
              ssdpPort,
            );
          }
        }
        await Future.any([done.future, Future<void>.delayed(round == 0 ? wait : wait * 5)]);
      }
    } on SocketException {
      // no network to search on
    } finally {
      socket.close();
    }
    return found;
  }

  /// Sends [packet] to [to] from [from] and waits for an answer that [fits], sending it again after [wait], twice
  /// that and four times that (RFC 6886 / 6887 resend from 250 ms, doubling; cut short here so the try stays short).
  Future<Uint8List?> _udp(
    InternetAddress from,
    InternetAddress to,
    List<int> packet,
    bool Function(Uint8List) fits,
  ) async {
    final RawDatagramSocket socket;
    try {
      socket = await RawDatagramSocket.bind(from, 0);
    } on SocketException {
      return null;
    }
    final answer = Completer<Uint8List>();
    socket.listen((event) {
      final d = event == RawSocketEvent.read ? socket.receive() : null;
      // Only the router's own answers count: anyone else on the network could send one.
      if (d != null && d.port == natPort && _same(d.address, to) && fits(d.data) && !answer.isCompleted) {
        answer.complete(d.data);
      }
    });
    try {
      for (var i = 0, w = wait; i < 3 && !answer.isCompleted; i++, w *= 2) {
        socket.send(packet, to, natPort);
        await Future.any([answer.future, Future<void>.delayed(w)]);
      }
      return answer.isCompleted ? await answer.future : null;
    } on SocketException {
      return null;
    } finally {
      socket.close();
    }
  }
}

/// A door this PC holds on the router: kept to renew and close it.
class _Door {
  _Door(
    this.ipv6,
    this.outsidePort,
    this.insidePort,
    this.protocol,
    this.internal, {
    this.router,
    Uint8List? nonce,
    this.igd,
  }) : nonce = nonce ?? Uint8List(12);
  final bool ipv6;
  final int outsidePort, insidePort;
  final DoorProtocol protocol;

  /// This PC's address the door leads to.
  final InternetAddress internal;

  /// PCP / NAT-PMP: the router asked. PCP: the number that proves a later renewal or close comes from the same asker.
  final InternetAddress? router;
  final Uint8List nonce;

  /// UPnP: the router, and the id of an IPv6 pinhole.
  final _Igd? igd;
  String? pinhole;

  /// Seconds the door was asked for (UPnP; 0: no end), or granted for (PCP, NAT-PMP).
  int lease = leaseSeconds;
}

/// A UPnP router: its WAN connection service (address and type), its IPv6 firewall service if it has one, and this
/// PC's address as the router sees it.
class _Igd {
  _Igd(this.wan, this.wanType, this.firewall, this.local);
  final Uri wan;
  final String wanType;
  final Uri? firewall;
  final InternetAddress local;
}

const _httpWait = Duration(seconds: 3);
const _firewallType = 'urn:schemas-upnp-org:service:WANIPv6FirewallControl:1';
const _wanTypes = [
  'urn:schemas-upnp-org:service:WANIPConnection:2',
  'urn:schemas-upnp-org:service:WANIPConnection:1',
  'urn:schemas-upnp-org:service:WANPPPConnection:1',
];
// Some IGD 2 routers answer only a search for version 2, some old ones only for the service.
const _searchTargets = [
  'urn:schemas-upnp-org:device:InternetGatewayDevice:1',
  'urn:schemas-upnp-org:device:InternetGatewayDevice:2',
  ..._wanTypes,
];

/// A PCP MAP request (RFC 6887 11.1) for TCP: lifetime 0 removes the door. Addresses go in 16 bytes, IPv4 ones as
/// ::ffff:a.b.c.d; the suggested outside address is "any" of the same kind.
Uint8List _pcpRequest(_Door door, int lifetime) {
  final b = ByteData(60)
    ..setUint8(0, 2)
    ..setUint8(1, 1)
    ..setUint32(4, lifetime)
    ..setUint8(36, 6)
    ..setUint16(40, door.insidePort)
    ..setUint16(42, door.outsidePort);
  final bytes = b.buffer.asUint8List()
    ..setAll(8, _bytes16(door.internal))
    ..setAll(24, door.nonce);
  if (!door.ipv6) bytes.setAll(54, [0xff, 0xff]);
  return bytes;
}

/// A PCP MAP answer carrying our [nonce], or any answer in NAT-PMP's version 0 (a NAT-PMP-only router), or a short
/// PCP error answer from a router on another PCP version.
bool Function(Uint8List) _pcpAnswer(Uint8List nonce) =>
    (d) =>
        (d.length >= 4 && d[0] == 0) ||
        (d.length >= 24 && d[1] == 0x81 && (d[0] != 2 || (d.length >= 60 && _sameBytes(d.sublist(24, 36), nonce))));

/// A NAT-PMP TCP map request (RFC 6886 3.3); lifetime 0 with outside port 0 removes it.
Uint8List _natPmpRequest(_Door door, int lifetime) =>
    (ByteData(12)
          ..setUint8(1, 2)
          ..setUint16(4, door.insidePort)
          ..setUint16(6, lifetime == 0 ? 0 : door.outsidePort)
          ..setUint32(8, lifetime))
        .buffer
        .asUint8List();

List<int> _bytes16(InternetAddress a) =>
    a.type == InternetAddressType.IPv6 ? a.rawAddress : [...List.filled(10, 0), 0xff, 0xff, ...a.rawAddress];

InternetAddress _address16(Uint8List d, int at) {
  final raw = d.sublist(at, at + 16);
  final mapped = raw.take(10).every((b) => b == 0) && raw[10] == 0xff && raw[11] == 0xff;
  return InternetAddress.fromRawAddress(mapped ? raw.sublist(12) : raw);
}

int _u16(Uint8List d, int at) => ByteData.sublistView(d).getUint16(at);
int _u32(Uint8List d, int at) => ByteData.sublistView(d).getUint32(at);

bool _same(InternetAddress a, InternetAddress b) => _sameBytes(a.rawAddress, b.rawAddress);

bool _sameBytes(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// A 32-bit word from /proc/net/route as the 4 address bytes it holds.
Uint8List? _word(String hex) {
  final v = int.tryParse(hex, radix: 16);
  return v == null ? null : (ByteData(4)..setUint32(0, v, Endian.host)).buffer.asUint8List();
}

/// A 32-digit hex address from /proc/net/ipv6_route or if_inet6 as its 16 bytes.
Uint8List? _hex(String hex) {
  if (hex.length != 32) return null;
  final out = Uint8List(16);
  for (var i = 0; i < 16; i++) {
    final v = int.tryParse(hex.substring(2 * i, 2 * i + 2), radix: 16);
    if (v == null) return null;
    out[i] = v;
  }
  return out;
}

int _ones(int byte) => byte == 0 ? 0 : (byte & 1) + _ones(byte >> 1);

bool _inPrefix(List<int> address, List<int> network, int bits) {
  if (address.length != network.length) return false;
  for (var i = 0; i < bits ~/ 8; i++) {
    if (address[i] != network[i]) return false;
  }
  final rest = bits % 8;
  if (rest == 0) return true;
  final mask = (0xff << (8 - rest)) & 0xff;
  return address[bits ~/ 8] & mask == network[bits ~/ 8] & mask;
}

/// The text of the first <[name]> element (any namespace prefix), with XML's escapes undone.
String? _xmlValue(String xml, String name) {
  final m = RegExp('<(?:[\\w-]+:)?$name(?:\\s[^>]*)?>([^<]*)</(?:[\\w-]+:)?$name>').firstMatch(xml);
  return m?[1]!
      .trim()
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&quot;', '"')
      .replaceAll('&apos;', "'")
      .replaceAll('&amp;', '&');
}

String _escape(String s) =>
    s.replaceAll('&', '&amp;').replaceAll('<', '&lt;').replaceAll('>', '&gt;').replaceAll('"', '&quot;');

Future<String> _get(Uri uri) async {
  final client = HttpClient()..connectionTimeout = _httpWait;
  try {
    final response = await (await client.getUrl(uri).timeout(_httpWait)).close().timeout(_httpWait);
    if (response.statusCode != 200) throw HttpException('status ${response.statusCode}', uri: uri);
    return await _text(response).timeout(_httpWait);
  } finally {
    client.close(force: true);
  }
}

/// Calls a UPnP SOAP [action] and gives back the answer's text; an error answer throws [UpnpError]. The headers keep
/// their case and the body goes with a length (not in chunks): small router web servers often handle nothing else.
Future<String> _soap(Uri control, String service, String action, Map<String, Object> args) async {
  final body = utf8.encode(
    '<?xml version="1.0"?>\r\n'
    '<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" '
    's:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/"><s:Body><u:$action xmlns:u="$service">'
    '${args.entries.map((e) => '<${e.key}>${_escape('${e.value}')}</${e.key}>').join()}'
    '</u:$action></s:Body></s:Envelope>\r\n',
  );
  final client = HttpClient()..connectionTimeout = _httpWait;
  try {
    final request = await client.postUrl(control).timeout(_httpWait);
    request
      ..persistentConnection = false
      ..contentLength = body.length;
    request.headers
      ..set('Content-Type', 'text/xml; charset="utf-8"', preserveHeaderCase: true)
      ..set('SOAPAction', '"$service#$action"', preserveHeaderCase: true);
    request.add(body);
    final response = await request.close().timeout(_httpWait);
    final text = await _text(response).timeout(_httpWait);
    if (response.statusCode == 200) return text;
    throw UpnpError(int.tryParse(_xmlValue(text, 'errorCode') ?? ''));
  } finally {
    client.close(force: true);
  }
}

/// A response body as text, at most 1 MiB of it (a router's description is a few kB).
Future<String> _text(Stream<List<int>> body) async {
  final bytes = BytesBuilder(copy: false);
  await for (final chunk in body) {
    bytes.add(chunk);
    if (bytes.length > 1 << 20) break;
  }
  return utf8.decode(bytes.takeBytes(), allowMalformed: true);
}
