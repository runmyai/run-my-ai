import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../data/models.dart' show ModelThinking, SamplingSets;
import '../system/keep_awake.dart';
import '../system/serve_ports.dart';
import 'acme.dart';
import 'front_door.dart';
import 'gate.dart';
import 'router_doors.dart';
import 'thinking.dart';

/// Who can reach a hosted model: programs on this PC only, devices on the home network, or anyone on the internet who
/// has the link and the key.
enum ServeReach { thisPc, network, internet }

/// Which kind of internet address hosting uses: IPv4 first and IPv6 when that fails, or only one of them. Manual:
/// the user forwards the ports in the router by hand, and the router is not asked at all.
enum ServeConnection { automatic, ipv4, ipv6, manual }

/// [fetchCertificate]'s shape, as hosting calls it.
typedef FetchCertificate = Future<CertificateOutcome> Function({
  required Directory folder,
  required List<String> addresses,
  required Future<void> Function(String token, String keyAuthorization) present,
  required Future<void> Function(String token) cleanup,
  CertificateCheck check,
  String directoryUrl,
  HttpClient? httpClient,
});

/// What hosting on the network reaches the system through; tests put stand-ins in.
class ServeNet {
  const ServeNet({
    this.doors = RouterDoors.new,
    this.fetch = fetchCertificate,
    this.keepAwake = KeepAwakeGate.acquireForHosting,
    this.readNetwork = readHomeNetwork,
    this.localAddresses = homeAddresses,
    this.vpnOnly = onlyVpnConnected,
    this.checkEvery = const Duration(minutes: 4),
    this.checkDoor = 80,
    this.tlsDoor = 443,
    this.ports = const ServePorts(),
    this.publicAddress = lookUpPublicAddress,
    this.lookUpEvery = const Duration(minutes: 30),
    this.clock = DateTime.now,
    this.outside = tryFromOutside,
    this.outsideEvery = const Duration(minutes: 30),
  });

  final RouterDoors Function() doors;
  final FetchCertificate fetch;

  /// Keeps the PC awake; the function it gives back lets it sleep again.
  final Future<Future<void> Function()> Function() keepAwake;
  final Future<HomeNetwork> Function() readNetwork;
  final Future<List<InternetAddress>> Function() localAddresses;

  /// Whether the PC's only network connections now are VPNs.
  final Future<bool> Function() vpnOnly;

  /// How often the doors are asked for again and the internet address is looked at while hosting on the internet.
  final Duration checkEvery;

  /// The door Let's Encrypt's check comes in on (http-01: always 80); listened on on the PC itself when no router
  /// translates. Tests use a free high one.
  final int checkDoor;

  /// The outside door Let's Encrypt's other check (tls-alpn-01) comes in on: always 443. It is used only when the
  /// link's own outside port is this one, and only when the check on [checkDoor] cannot reach this PC. Tests use a
  /// free high one.
  final int tlsDoor;

  /// Admin-level permissions: ports below 1024, the firewall.
  final ServePorts ports;

  /// Manual: this PC's internet address as the internet sees it (no router tells it); null when it can't be had.
  final Future<InternetAddress?> Function() publicAddress;

  /// Manual: how often [publicAddress] is asked again while hosting (each time is a request to a server).
  final Duration lookUpEvery;

  /// The time now (tests move it on, as a PC that slept for days).
  final DateTime Function() clock;

  /// Internet over IPv4: a server outside tries the link at its port ([tryFromOutside]); null when it can't be asked.
  final Future<OutsideTry?> Function(int port) outside;

  /// How often [outside] is asked while the link works (each time is a request to a server); while it does not, at
  /// every check.
  final Duration outsideEvery;
}

/// What a server outside saw when it tried this PC's link: the address it tried (the one the request came from),
/// whether it answered (null: it could not tell), and why not.
typedef OutsideTry = ({InternetAddress address, bool? reachable, String? reason});

/// This PC's IPv4 internet address as a server on the internet sees it, or null when it can't be had: runmyai.org
/// answers one small request with the address it came from (nothing is kept there). A PC behind a router that does not
/// answer cannot know that address itself.
Future<InternetAddress?> lookUpPublicAddress() async {
  final text = await _askSite('/api/ip', limit: 64);
  return text == null ? null : InternetAddress.tryParse(text.trim());
}

/// runmyai.org tries this PC's link from the internet: it connects to the address the request came from (asked over
/// IPv4, so that is the IPv4 address the router's forwards belong to) at [port] over https and asks for /health.
/// Nothing is kept there. Null when the site couldn't be asked or answered something else.
Future<OutsideTry?> tryFromOutside(int port) async {
  final text = await _askSite('/api/reach?port=$port', limit: 1024, wait: const Duration(seconds: 15));
  try {
    final json = jsonDecode(text ?? '') as Map<String, dynamic>;
    final address = InternetAddress.tryParse(json['address'] as String? ?? '');
    if (address == null) return null;
    return (address: address, reachable: json['reachable'] as bool?, reason: json['reason'] as String?);
  } on Object {
    return null;
  }
}

/// The answer of runmyai.org at [path], asked over IPv4 (a PC with IPv6 would otherwise be seen by that); null when
/// it can't be had, is not 200, or is longer than [limit] bytes.
Future<String?> _askSite(String path, {required int limit, Duration wait = const Duration(seconds: 8)}) async {
  const host = 'runmyai.org';
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 8);
  try {
    try {
      final v4 = await InternetAddress.lookup(host, type: InternetAddressType.IPv4);
      // (The looked-up address keeps the site's name, which the https connection is checked against.)
      if (v4.isNotEmpty) client.connectionFactory = (uri, _, _) => SecureSocket.startConnect(v4.first, uri.port);
    } on SocketException {
      // no IPv4 name answer: asked the usual way
    }
    final request = await client.getUrl(Uri.parse('https://$host$path'));
    final response = await request.close().timeout(wait);
    if (response.statusCode != 200) return null;
    final bytes = <int>[];
    await for (final piece in response.timeout(wait)) {
      bytes.addAll(piece);
      if (bytes.length > limit) return null;
    }
    return utf8.decode(bytes, allowMalformed: true);
  } on Object {
    return null;
  } finally {
    client.close(force: true);
  }
}

// ---- The words the Serve page shows; every message about the network is here. ----

/// The note shown with Your network.
const networkNote =
    "Devices on your network can use your model with the link and the key while it's hosted. On shared Wi-Fi "
    '(cafés, offices), others on the same network could read what\'s sent: use it on your own network, or use '
    'Internet for encryption.';

/// The note shown with Internet, one point per line.
const internetNote = [
  "Anyone with both the link and the key can use your model while it's hosted. Share them only with people you trust. "
      'New key makes the old one stop working at once.',
  'Connections go straight from their device to this PC. Nothing passes through Run My AI or anyone else. Encrypted '
      '(https).',
  "Only the model can be reached. Your files, chats and the rest of this PC can't.",
  "The link contains your home's internet address: anyone with it can see roughly your city and internet provider, "
      'as any website you visit can.',
  'Your internet address becomes publicly listed as having a secure server (all certificates are published in public '
      'logs). Strangers can knock, but nothing works without the key.',
  'Your internet address can change (for example after your router restarts). If it does, the link changes too: the '
      "app shows the new one here, and you'll need to share it again.",
  "While hosting, this PC stays awake, and the model answers one request at a time, so others' requests and yours "
      'take turns.',
  'Stop hosting closes the connection at once.',
];

/// The hosted screen's Thinking row: how callers choose the model's thinking.
String? thinkingNote(ThinkingSupport model) => switch (model) {
  (kind: ModelThinking.none, levels: _) => null,
  (kind: ModelThinking.always, levels: _) => 'Always on (this model has no setting for it).',
  (kind: ModelThinking.optional, levels: []) => 'On unless a request turns it off (reasoning_effort "none").',
  (kind: ModelThinking.optional, :final levels) =>
    'Requests pick it with reasoning_effort: none (off), ${levels.join(', ')}. Without it: ${levels.last}. Other '
        'names are matched to the nearest: minimal to ${levels.first}, high and max to ${levels.last}.',
};

/// The kinds of API the hosted model answers, as the hosted screen names them.
const apiTypes = 'OpenAI-compatible (Chat Completions, Responses) and Anthropic-compatible (Messages)';

/// What "Copy all" on the hosted screen puts on the clipboard: everything another app needs to connect.
String connectionText({
  required List<String> links,
  required String? key,
  required String model,
  required int contextLength,
}) => [
  'API type: OpenAI-compatible',
  for (final (i, link) in links.indexed)
    i == 0 ? 'Base URL: $link' : 'Base URL (another of this PC\'s networks): $link',
  if (key != null) 'API key: $key',
  'Model: $model',
  'Max context length: ${contextTokens(contextLength)}',
].join('\n');

/// A context length as the hosted screen and Copy all write it: 65536 as "65,536 tokens".
String contextTokens(int n) => '${n.toString().replaceAllMapped(RegExp(r'\B(?=(\d{3})+$)'), (_) => ',')} tokens';

/// Shown under an IPv6 link.
const ipv6Only = 'Works only from devices that have IPv6';

const reachable = 'Reachable from the internet';

const _tips = "You can ask your internet provider for a public IP address. 'Your network' still works.";

/// "port 80", or "ports 443 and 80": the outside port [door] and the certificate check's.
String _withCheckPort(int door) => door == 80 ? 'port 80' : 'ports $door and 80';

/// The two ways to get the ports to this PC when the router is not asked, the safer one first.
String _forwardOrUpnp(int door) =>
    "Forward ${_withCheckPort(door)} to this PC in your router's settings yourself and pick 'Manual' under "
    "Connection, or turn on 'UPnP' in your router's settings.";

/// Why a door on the router could not be opened. [door]: the outside door asked for; door 80 is the certificate
/// check's.
String doorMessage(DoorProblem problem, int door) => switch (problem) {
  DoorProblem.sharedAddress =>
    'Your internet provider shares one internet address among many homes, so nothing outside can reach this PC. '
        "Hosting on the internet isn't possible on this connection. $_tips",
  DoorProblem.doubleNat =>
    "Your router is behind another router (its own internet address is a private one), so nothing outside can reach "
        "this PC through it. Put the first box (often your internet provider's modem) in bridge mode, or forward "
        "${_withCheckPort(door)} on both routers yourself (the first to the second, the second to this PC) and pick "
        "'Manual' under Connection.",
  DoorProblem.noInternet =>
    "Your router answered, but it isn't connected to the internet itself right now, so nothing outside can reach this "
        "PC. Check the router's internet connection (its lights or its settings page).",
  DoorProblem.noRouterAnswer =>
    "Your router didn't answer when the app asked it to open a port to this PC. ${_forwardOrUpnp(door)} 'Your "
        "network' still works.",
  DoorProblem.routerRefused => "Your router didn't allow it. ${_forwardOrUpnp(door)}",
  // A door forwarded by hand in the router's settings shows here too: the router says it is taken.
  DoorProblem.doorTaken when door == 80 =>
    'Port 80 on your router is already taken, and the certificate check needs it. Another device in your home holds '
        "it, or it is forwarded by hand in your router's settings. If you forwarded it to this PC yourself, pick "
        "'Manual' under Connection.",
  DoorProblem.doorTaken =>
    'Port $door on your router is already taken: another device in your home holds it, or it is forwarded by hand '
        "in your router's settings. Pick another port.",
  DoorProblem.vpnActive =>
    "Connections from outside can't reach this PC through your VPN. Turn the VPN off to host on the internet.",
  DoorProblem.noIpv6 => "This PC has no IPv6 internet address, so hosting over IPv6 isn't possible on this connection.",
  DoorProblem.ipv6Blocked =>
    "Your router doesn't let connections from the internet reach this PC over IPv6. Allow incoming IPv6 connections "
        "to this PC on ${_withCheckPort(door)} in your router's settings yourself, or turn on 'UPnP' there.",
};

/// Why the certificate could not be had.
String certificateMessage(CertificateOutcome outcome) => switch (outcome.problem) {
  CertificateProblem.doorClosed || CertificateProblem.doorNoAnswer =>
    "Let's Encrypt couldn't reach this PC from the internet, so it can't be reached by others either. Your internet "
        'provider, your router or the phone sharing its connection may block incoming connections. $_tips',
  CertificateProblem.wrongAnswer =>
    "Another device or program in your home answers on port 80, so the certificate check can't pass. If you forward "
        "port 80 to something in your router, the check can't use it.",
  CertificateProblem.rateLimited =>
    "Let's Encrypt has made too many certificates for this address lately. It allows a new one "
        '${outcome.retryAt == null ? 'later' : _when(outcome.retryAt!)}.',
  CertificateProblem.noConnection => "Let's Encrypt couldn't be reached. Check the internet connection.",
  CertificateProblem.timedOut => "Let's Encrypt's check took too long.",
  _ => "The certificate couldn't be made. ${outcome.message}",
};

/// Added where the certificate check could not use port 80 and the link's port is not 443: with 443, Let's Encrypt
/// has a second way to check.
const try443 = "If you pick port 443, Let's Encrypt can check this PC on that port instead.";

/// Neither of Let's Encrypt's checks got through: port 80 could not be used and port 443 was not reached either.
/// [local80]: another program on this PC holds port 80; [manual]: the ports are forwarded by hand ([home] names this
/// PC).
String checksFailed({bool local80 = false, bool manual = false, List<InternetAddress> home = const []}) {
  const portsSay = "Let's Encrypt could reach this PC neither on port 80 nor on port 443";
  const held = "Another program on this PC already uses port 80, and Let's Encrypt couldn't reach this PC on port 443";
  if (manual) {
    return local80
        ? '$held. Check that your router forwards port 443 to ${_thisPc(home)}, or stop that program (often a web '
              'server).'
        : '$portsSay. Check that your router forwards ports 443 and 80 to ${_thisPc(home)}.';
  }
  return local80
      ? "$held either, so the certificate check can't pass. Stop that program (often a web server) to host on the "
            'internet.'
      : "$portsSay, so hosting on the internet straight from this connection isn't possible. Your internet provider, "
            "your router or the phone sharing its connection may block incoming connections. 'Your network' still "
            'works.';
}

/// Manual: this PC as the router's settings know it, by its home-network address when it has one.
String _thisPc(List<InternetAddress> home) => home.isEmpty ? 'this PC' : 'this PC (${home.first.address})';

/// How the chosen Connection works and what can get in its way, shown under it: a first line, then the points.
/// [port]: the port in the box; [home]: this PC's home-network addresses (Manual names the first).
({String intro, List<String> points}) connectionNote(ServeConnection connection, int port, List<InternetAddress> home) {
  const linuxPassword =
      'Linux password: ports below 1024 (like 443) and port 80 need permission once. Your system asks for your '
      'password, and after that every program on this PC may use ports from 80 up.';
  return switch (connection) {
    ServeConnection.automatic || ServeConnection.ipv4 => (
      intro:
          'How it works: when you click Host, the app asks your router to forward port $port to this PC, using UPnP, '
          'NAT-PMP or PCP (most home routers have one of them).'
          '${connection == ServeConnection.automatic ? " If that doesn't work, it tries IPv6 instead." : " IPv4 only: if the router doesn't open it, hosting stops and says why."}',
      points: [
        'The port: $port on the outside. The app fills in a port no other device in your home uses; you can type '
            'another one.',
        "The certificate: Let's Encrypt checks your address on port 80. The router opens port 80 for those few "
            'seconds and closes it again. This repeats every few days, when the certificate is renewed. If port 80 '
            "can't be used and your port is 443, Let's Encrypt checks on port 443 instead.",
        'While hosting: the app asks the router again every 4 minutes, so it notices a new internet address, or a '
            'router that restarted and forgot the forward.',
        'When you stop: the forward is closed. If the app crashes, the router drops it by itself within 10 minutes '
            '(a few routers keep it until they restart).',
        "When it can't work: your router has UPnP switched off (use Manual), your internet provider shares one "
            'address among many homes, or a VPN is on. The app tells you which.',
      ],
    ),
    ServeConnection.ipv6 => (
      intro:
          "How it works: over IPv6 there's no address sharing, so this PC has its own internet address and listens on "
          'port $port itself. The app asks your router to let incoming connections in on that port (many routers '
          'block them by default).',
      points: [
        "Who can open the link: only devices that have IPv6. Most phones on mobile data do; many home Wi-Fi networks "
            "don't.",
        linuxPassword,
        'Address changes: a PC changes its IPv6 address now and then. When it does, the link changes, and the app '
            'shows the new one.',
      ],
    ),
    ServeConnection.manual => (
      intro:
          "How it works: in your router's settings, you forward port $port and port 80 to ${_thisPc(home)}. The app "
          "doesn't ask the router anything.",
      points: [
        'Keep both forwards for as long as you host. Port 80 is used every few days to renew the certificate. '
            "With port 443, Let's Encrypt can check on that port instead, so the port 80 forward may be left out.",
        'Give this PC a fixed address in the router (often called "DHCP reservation"). Otherwise the router may give '
            'this address to another device one day, and the forwards would lead there.',
        'Your address in the link: the app asks runmyai.org for your internet address when hosting starts, and every '
            '30 minutes after. runmyai.org only answers with the address and keeps nothing. So if your address '
            'changes, the new link can take up to 30 minutes to show.',
        linuxPassword,
        "After Stop: the forwards stay in your router until you remove them. Nothing on this PC answers on them "
            "while you're not hosting.",
      ],
    ),
  };
}

/// Why the certificate could not be had when the ports are forwarded by hand: a check that does not get through
/// points at the forwards.
String forwardedCertificateMessage(CertificateOutcome outcome, int port, List<InternetAddress> home) =>
    switch (outcome.problem) {
      CertificateProblem.doorClosed || CertificateProblem.doorNoAnswer =>
        "Let's Encrypt couldn't reach this PC from the internet. Check that your router forwards ports $port and 80 "
            'to ${_thisPc(home)}.',
      CertificateProblem.wrongAnswer =>
        'Port 80 on your router leads to another device or program. Forward port 80 to ${_thisPc(home)} for the '
            'certificate check.',
      _ => certificateMessage(outcome),
    };

const lookUpFailed = "This PC's internet address couldn't be looked up. Check the internet connection and try again.";

/// The PC's own firewall blocks the door and the user did not let the app open it.
const firewallRefused =
    "This PC's firewall blocks the port, and opening it wasn't allowed. Host again and allow it when your system asks.";

/// "port 8443", "ports 8443 and 80", "ports 1, 2 and 3".
String _portWords(List<int> ports) =>
    ports.length == 1 ? 'port ${ports.single}' : 'ports ${ports.take(ports.length - 1).join(', ')} and ${ports.last}';

/// Said just before the firewall is asked to let [ports] in (the system may show its password prompt).
String firewallAsk(List<int> ports) =>
    "Opening ${_portWords(ports)} in this PC's firewall: your system may ask for your password…";

/// The firewall blocks [ports], and the system ended the request to open them without asking for the password.
String firewallNotAsked(List<int> ports) =>
    "This PC's firewall blocks ${_portWords(ports)}, and your system ended the request to open "
    "${ports.length == 1 ? 'it' : 'them'} without asking for your password (no password prompt can be shown here, or "
    'this account may not change the firewall). Open ${_portWords(ports)} in your firewall settings yourself, then '
    'host again.';

String portInUse(int port) => 'Another program on this PC already uses port $port. Pick another port.';

/// Port 80 on this PC is held by another program, and the certificate check needs it when this PC listens itself.
const checkDoorInUse =
    'Another program on this PC already uses port 80, which the certificate check needs when this PC listens itself. '
    'Stop that program (often a web server) to host on the internet.';

/// Linux lets only administrators listen on doors below 1024, and hosting without a router in between needs door 80
/// (and the chosen port) on the PC itself: said before the system asks for the permission, and when it was not given.
String lowDoorsAsk({required bool ipv6, bool manual = false}) =>
    '${_withoutRouter(ipv6, manual)} needs port 80, which Linux keeps for administrators. Your system will ask for '
    'your password once: after that, programs on this PC may use ports from 80 up, and it stays that way.';

String lowDoorsMessage({required bool ipv6, bool manual = false}) =>
    "${_withoutRouter(ipv6, manual)} needs permission to use port 80 (and any port below 1024), and it wasn't given. Host "
    'again and allow it when your system asks.';

/// The system ended the request for port 80 without asking for the password.
String lowDoorsNotAsked({required bool ipv6, bool manual = false}) =>
    '${_withoutRouter(ipv6, manual)} needs permission to use port 80 (and any port below 1024), and your system ended '
    'the request without asking for your password (no password prompt can be shown here, or this account may not do '
    "it). Allow it yourself in a terminal with 'sudo sysctl -w net.ipv4.ip_unprivileged_port_start=80', then host "
    'again.';

String _withoutRouter(bool ipv6, bool manual) => manual
    ? 'Hosting with ports forwarded in your router'
    : ipv6
    ? 'Hosting over IPv6'
    : 'Hosting on a PC with its own internet address';

String addressChanged(String link) => 'Your internet address changed. New link: $link';

/// The address changed and the new link is not ready: the one shown no longer works.
String addressChangedNotReady(String why) =>
    "Your internet address changed, so the link above doesn't work right now. The new one couldn't be set up yet: "
    '$why The app keeps trying by itself.';

/// The certificate's end date has passed (the PC slept for days, say): a new one is being had, or could not be had
/// yet ([why]).
String certificateRanOut([String? why]) => why == null
    ? "The link doesn't work right now: its certificate ran out. Getting a new one…"
    : "The link doesn't work right now: its certificate ran out, and a new one couldn't be had yet: $why The app "
          'keeps trying by itself.';

/// Internet: why the link does not work now on this PC's side (the app checks again by itself).
const linkOffline =
    "The link doesn't work right now: this PC isn't connected to a network. It works again once the PC is back on "
    'Wi-Fi or a cable; the app checks by itself every few minutes.';
const linkVpn =
    "The link doesn't work right now: a VPN carries this PC's internet traffic, so connections from outside can't "
    'reach it. Turn the VPN off; the app checks again by itself every few minutes.';
const linkNoIpv6 =
    "The link doesn't work right now: this PC has no IPv6 internet address any more. The app checks again by itself "
    'every few minutes.';

/// Internet over IPv4: runmyai.org tried the link at [port] from outside and got no proper answer ([reason], as its
/// page names it).
String notReachable(int port, String? reason, {required bool manual}) {
  final why = switch (reason) {
    'timeout' =>
      manual
          ? 'nothing answered on port $port. Check that your router forwards port $port to this PC.'
          : 'nothing answered on port $port. Your router or your internet provider may block it.',
    'refused' => "the connection on port $port was refused: your router doesn't pass it on to this PC.",
    'certificate' ||
    'tls' ||
    'not-http' ||
    'closed' => 'something answered on port $port, but not this PC (another device or program may be answering there).',
    _ => 'port $port could not be reached${reason == null ? '' : ' ($reason)'}.',
  };
  return "The link can't be reached from the internet right now: Run My AI's site tried it from outside and $why "
      'The app checks again by itself every few minutes.';
}

/// Manual: the address lookup failed [times] times in a row.
String lookUpFailing(int times) =>
    "This PC's internet address couldn't be looked up $times times in a row, so the app can't tell whether the link "
    'still works. Check the internet connection; the app keeps trying by itself.';

/// The certificate is due for a new one and it could not be had yet (the old one still works for now).
String renewalNotReady(String why) =>
    "The certificate couldn't be renewed yet: $why The app keeps trying by itself; the link works until the old one "
    'runs out.';

const _months = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];

/// "at 14:05" today, else "on 7 Dec at 14:05" (local time).
String _when(DateTime t, [DateTime? now]) {
  final local = t.toLocal(), today = (now ?? DateTime.now()).toLocal();
  final time = 'at ${local.hour}:${local.minute.toString().padLeft(2, '0')}';
  final sameDay = local.year == today.year && local.month == today.month && local.day == today.day;
  return sameDay ? time : 'on ${local.day} ${_months[local.month - 1]} $time';
}

// ---- Home-network addresses ----

/// Whether [address] on network device [device] is one other devices at home reach this PC on: a private IPv4 address
/// (10/8, 172.16/12, 192.168/16), not on a VPN or a virtual device (containers, virtual machines).
bool isHomeAddress(String device, InternetAddress address) {
  if (isVpnDevice(device) || _virtualDevice.hasMatch(device)) return false;
  final b = address.rawAddress;
  if (address.type == InternetAddressType.IPv6) {
    // Global and unique-local addresses; not loopback, not link-local (they need the device in the link).
    return !address.isLoopback && !address.isLinkLocal && !address.isMulticast && b.any((x) => x != 0);
  }
  // Any range: besides 10 / 172.16 / 192.168, some Wi-Fi (hostels, campuses, some providers) hands out 100.64 or
  // public addresses inside the network. Not "no address", loopback, link-local (no DHCP answer) or multicast.
  return !(b[0] == 0 || b[0] == 127 || (b[0] == 169 && b[1] == 254) || b[0] >= 224);
}

final _virtualDevice = RegExp(r'^(lo|docker|br-|virbr|veth|vmnet|vboxnet|vEthernet)');

/// This PC's addresses on the networks it is connected to: IPv4 ones; IPv6 ones only when it has no IPv4 address
/// (the IPv4 link is the one every device can use).
Future<List<InternetAddress>> homeAddresses() async {
  final found = [
    for (final i in await NetworkInterface.list())
      for (final a in i.addresses)
        if (isHomeAddress(i.name, a)) a,
  ];
  final v4 = found.where((a) => a.type == InternetAddressType.IPv4).toList();
  return v4.isNotEmpty ? v4 : found;
}

/// Whether the PC's only network connections now are VPNs (a VPN device has an address, a real network device has
/// none).
Future<bool> onlyVpnConnected() async {
  var vpn = false;
  for (final i in await NetworkInterface.list()) {
    if (isVpnDevice(i.name) && i.addresses.isNotEmpty) vpn = true;
    if (i.addresses.any((a) => isHomeAddress(i.name, a))) return false;
  }
  return vpn;
}

/// Your network: how the hosted screen explains the link, and what it says when there is none.
const networkHint =
    "If another device can't connect: it has to be on the same Wi-Fi or network as this PC. Guest, hostel, office "
    'and café Wi-Fi often stop devices from reaching each other; only whoever runs that Wi-Fi can allow it. A VPN on '
    'either device can block it too.';
const noNetwork =
    "This PC isn't connected to a network right now, so other devices can't reach it. Connect it to Wi-Fi or a "
    'cable: the address shows here within a few minutes.';
const onlyVpnNetwork =
    "This PC is connected only through a VPN, so devices around it can't reach it. Connect it to Wi-Fi or a cable "
    '(or turn the VPN off): the address shows here within a few minutes.';

/// Why the hosting steps ended, in words for the Serve page.
class HostingFailure implements Exception {
  const HostingFailure(this.message, {this.retryAt});

  final String message;

  /// When Let's Encrypt said it may be tried again, if it did.
  final DateTime? retryAt;

  @override
  String toString() => message;
}

/// The way in to a hosted model: the front door other programs connect to (the engine stays on 127.0.0.1 behind it),
/// on this PC only, on the home network, or on the internet with the router's doors, the certificate and keeping the
/// PC awake. [gate] holds the keys, the queue and who is using it. [onChange] is called whenever [links] or [status]
/// change while hosting.
class NetworkHosting {
  NetworkHosting({
    required this.net,
    required this.reach,
    required this.connection,
    required this.port,
    required this.gate,
    required this._enginePort,
    required this.engineKey,
    required this.certificateFolder,
    required this.saveDoors,
    this.onChange,
  });

  final ServeNet net;
  final ServeReach reach;
  final ServeConnection connection;

  /// The port other devices connect to: on the home network this PC's port, on the internet the router's outside door.
  final int port;
  final String engineKey;
  final ServeGate gate;
  final Directory certificateFolder;

  /// Keeps the doors held on the router (records of [RouterDoors.saved]) while hosting, so a run that crashed can
  /// close them at the next start.
  final void Function(List<Map<String, Object?>> doors) saveDoors;
  final void Function()? onChange;

  int _enginePort;

  /// The addresses to connect to (the first is the main one).
  List<String> links = const [];

  /// The link is an IPv6 one: only devices with IPv6 reach it.
  bool ipv6Link = false;

  /// Internet: how it is going ([reachable], or the reason it may not be).
  String? status;

  /// What [status] says while nothing is wrong (shown again once a problem is gone).
  String? _fine;

  /// [status] says nothing is wrong.
  bool get statusFine => status != null && status == _fine;

  FrontDoor? _door;
  ChallengeListener? _listener;
  RouterDoors? _doors;
  Future<void> Function()? _letSleep;
  Timer? _timer;

  /// Asks the router again sooner than [ServeNet.checkEvery] when it granted its doors for less than that.
  Timer? _leaseTimer;
  var _stopped = false;

  /// Completed by [stop]: a certificate run still waiting is given up.
  final _stopping = Completer<void>();

  /// The connection to Let's Encrypt of a certificate run under way: [stop] closes it.
  HttpClient? _acmeHttp;

  /// [stop] has finished: whatever a late step of this session still closes must leave the next session's records
  /// alone.
  var _done = false;

  /// The check that is running, if one is.
  Future<void>? _checkRun;

  /// The internet address as last seen (it may be newer than the one the link and the certificate are for).
  InternetAddress? _seen;

  /// A new certificate could not be had: what was wrong, and when it is tried again (longer after each failure, so
  /// Let's Encrypt is not asked over and over; it limits failed tries per address).
  String? _pending;
  DateTime? _retryAt;
  var _retryWait = _firstRetry;
  static const _firstRetry = Duration(minutes: 10), _longestRetry = Duration(hours: 6);

  /// The address the last failed try was for: a try for another one starts the waits again.
  String? _triedFor;

  /// The certificate's end date has passed and a new one is not there yet.
  var _ranOut = false;

  /// When this session last got a new certificate, by this PC's clock. A certificate that looks used up within
  /// [_fetchGap] of that means the clock is wrong (not the certificate): no new one then, unless the address changed,
  /// so a wrong clock does not fetch one at every check.
  DateTime? _fetchedAt;
  static const _fetchGap = Duration(hours: 12);

  /// Manual: address lookups that failed in a row, and how many say so on the page.
  var _lookUpFails = 0;
  static const _lookUpFailsShown = 3;

  /// IPv4: when runmyai.org last tried the link from outside and could tell, and what it found wrong (null: fine).
  DateTime? _outsideAt;
  String? _outsideProblem;

  /// The ports let in through the PC's firewall for this session, and what closes them again.
  final _firewallOpen = <int>{};
  final _firewallClose = <Future<void> Function()>[];

  /// Internet: the port on this PC Let's Encrypt's check comes in on, the same for the whole session, so the firewall
  /// is asked for it once (with the front door's) and a later renewal needs nothing from the user.
  int _checkPort = 0;

  // Internet: the address in the link, whether it is IPv6, whether the inside port is the outside one (IPv6, or a PC
  // with a public address of its own: no router translates), whether a router is involved at all, and whether the
  // user forwards the ports by hand (Manual).
  InternetAddress? _linkAddress;
  InternetAddress? get _address => _linkAddress;

  /// The addresses linked files are never fetched from besides the usual ones (tests).
  List<InternetAddress> get notFetchable => _door?.notFetchable ?? const [];

  // A linked file is never fetched from the home's own outside address: that would reach the router from inside.
  set _address(InternetAddress? address) {
    _linkAddress = address;
    _door?.notFetchable = [?address];
  }

  var _ipv6 = false, _same = false, _direct = false, _manual = false;

  /// Manual: this PC's home-network addresses (for the messages), and the time since the address was last looked up.
  List<InternetAddress> _home = const [];
  final _sinceLookUp = Stopwatch();
  int _inside = 0;
  SavedCertificate? _certificate;

  /// The way Let's Encrypt's check got through last in this session: tried first at the next certificate.
  var _worked = CertificateCheck.http01;

  /// The model is loading (true) or answers now (false); every front door started meanwhile takes it over.
  set modelLoading(bool loading) {
    _loading = loading;
    _door?.loading = loading;
  }

  var _loading = true;

  /// What the hosted model can do with its thinking; every front door started meanwhile takes it over.
  set modelThinking(ThinkingSupport? thinking) {
    _thinking = thinking;
    _door?.thinking = thinking;
  }

  ThinkingSupport? _thinking;

  /// The hosted model's own sampling settings by thinking state; every front door started meanwhile takes them over.
  set modelSampling(SamplingSets? sampling) {
    _sampling = sampling;
    _door?.sampling = sampling;
  }

  SamplingSets? _sampling;

  /// The engine moved to [port] (its first port was taken).
  set enginePort(int port) {
    _enginePort = port;
    _door?.enginePort = port;
  }

  /// Opens the way in; [step] says in words what it is doing. Throws [HostingFailure], with everything closed again.
  Future<void> start(void Function(String step) step) async {
    try {
      if (reach == ServeReach.thisPc) {
        await _startDoor([(address: InternetAddress.loopbackIPv4, port: port)], local: true);
        _alive();
        links = ['http://127.0.0.1:$port/v1'];
        return;
      }
      if (reach == ServeReach.network) {
        step('Opening port $port on this PC…');
        await _startDoor([
          (address: InternetAddress.anyIPv4, port: port),
          (address: InternetAddress.anyIPv6, port: port),
        ], privateOnly: true);
        _alive();
        await _openFirewall([port], step);
        await _setNetworkLinks();
        _letSleep = await net.keepAwake(); // a sleeping PC answers nobody on the network either
        _alive();
        _timer = Timer.periodic(net.checkEvery, (_) => check());
        return;
      }
      final tries = switch (connection) {
        ServeConnection.automatic => [() => _internet(false, step), () => _internet(true, step)],
        ServeConnection.ipv4 => [() => _internet(false, step)],
        ServeConnection.ipv6 => [() => _internet(true, step)],
        ServeConnection.manual => [() => _forwarded(step)],
      };
      final failures = <HostingFailure>[];
      for (final attempt in tries) {
        try {
          await attempt();
          failures.clear();
          break;
        } on HostingFailure catch (f) {
          failures.add(f);
          await _closeAll();
          _alive();
        }
      }
      if (failures.isNotEmpty) {
        throw failures.length == 1 || failures[1].message == failures[0].message
            ? failures.first
            : HostingFailure('${failures[0].message}\nIPv6 didn\'t work either: ${failures[1].message}');
      }
      _letSleep = await net.keepAwake();
      _alive();
      _timer = Timer.periodic(net.checkEvery, (_) => check());
      _armLease();
      // The certificate check proved port 80 only: the link's own port is tried from outside now.
      unawaited(_firstTry());
    } on Object catch (e) {
      await stop();
      if (e is HostingFailure) rethrow;
      throw HostingFailure('Hosting could not start ($e).');
    }
  }

  /// Asks the router for the doors again (none on a PC without a router or with ports forwarded by hand), and gets a new certificate when the internet address changed or the
  /// certificate is half used up (the link and [status] say so).
  Future<void> check() => _checkRun ??= _check().whenComplete(() => _checkRun = null);

  Future<void> _check() async {
    if (_stopped) return;
    try {
      if (reach == ServeReach.network) {
        // The home network may have given this PC another address meanwhile, or it joined another network.
        await _setNetworkLinks();
        if (_stopped) return;
        await _door?.readOwnBlocks();
        return;
      }
      if (reach != ServeReach.internet) return;
      // This PC's own side first: no router door or certificate helps while it has no network.
      final down = await _networkProblem();
      _alive();
      if (down != null) {
        status = down;
        return;
      }
      String? problem;
      if (!_direct) {
        final failed = (await _doors!.renew()).where((r) => !r.ok).firstOrNull;
        _alive();
        _saveDoors();
        if (failed != null) problem = doorMessage(failed.problem!, port);
      }
      final now = await _currentAddress();
      _alive();
      if (now != null) _seen = now;
      if (_manual && _lookUpFails >= _lookUpFailsShown) problem = lookUpFailing(_lookUpFails);
      final current = _seen ?? _address!;
      final moved = current.address != _address!.address;
      final at = net.clock();
      final recent = _fetchedAt != null && at.difference(_fetchedAt!) < _fetchGap;
      final ranOut = !recent && !at.isBefore(_certificate!.notAfter);
      final unreachable = moved && !_ipv6 && !_direct ? outsideProblem(current) : null;
      if (unreachable != null) {
        problem = doorMessage(unreachable, port);
      } else if (moved || ranOut || (!recent && _certificate!.needsRenewal(at))) {
        // Another address than the last failed try's starts the waits again; a certificate found run out is renewed
        // at once.
        if (current.address != _triedFor || (ranOut && !_ranOut)) {
          _retryAt = null;
          _retryWait = _firstRetry;
        }
        _ranOut = ranOut;
        // The link and the certificate stay those of the address that works until the new ones are really there: a
        // try that fails is tried again later, and the page never calls a dead link fine.
        if (_retryAt == null || !at.isBefore(_retryAt!)) {
          if (ranOut && !moved) {
            status = certificateRanOut();
            onChange?.call();
          }
          try {
            if (moved && _ipv6) {
              // The router's IPv6 door leads to the old address: it is asked again for the new one.
              await _doors!.close();
              final r = await _doors!.open(outsidePort: port, insidePort: port, ipv6: true);
              _alive();
              _saveDoors();
              if (!r.ok) throw HostingFailure(doorMessage(r.problem!, port));
            }
            final certificate = await _fetchCertificate(current);
            _alive();
            _certificate = certificate;
            _address = current;
            _door?.tls = certificate.securityContext();
            _setLinks();
            _fine = moved ? addressChanged(links.first) : reachable;
            _pending = null;
            _retryAt = null;
            _retryWait = _firstRetry;
            _triedFor = null;
            _ranOut = false;
          } on HostingFailure catch (f) {
            _alive();
            final wait = net.clock().add(_retryWait);
            _retryAt = f.retryAt != null && f.retryAt!.isAfter(wait) ? f.retryAt : wait;
            _retryWait = _retryWait * 2 > _longestRetry ? _longestRetry : _retryWait * 2;
            _triedFor = current.address;
            _pending = moved
                ? addressChangedNotReady(f.message)
                : ranOut
                ? certificateRanOut(f.message)
                : renewalNotReady(f.message);
          }
        }
        problem = _pending ?? problem;
      }
      if (moved) _outsideAt = null;
      if (problem == null) {
        final due = _outsideAt == null || _outsideProblem != null || !at.isBefore(_outsideAt!.add(net.outsideEvery));
        if (due) await _tryFromOutside(current);
        _alive();
        problem = _outsideProblem;
      }
      status = problem ?? _fine;
    } on HostingFailure catch (f) {
      if (!_stopped) status = f.message;
    } on Object catch (e) {
      if (!_stopped) status = 'Checking the connection failed ($e).';
    } finally {
      if (!_stopped) {
        _armLease();
        onChange?.call();
      }
    }
  }

  /// IPv4: asks runmyai.org to try the link from outside. An answer about another address than the link's, or one that
  /// cannot tell, changes nothing. (Over IPv6 the site cannot be asked from the link's address.)
  Future<void> _tryFromOutside(InternetAddress current) async {
    if (_ipv6) return;
    final seen = await net.outside(port);
    if (_stopped) return;
    if (seen == null || seen.reachable == null || seen.address.address != current.address) return;
    _outsideAt = net.clock();
    _outsideProblem = seen.reachable! ? null : notReachable(port, seen.reason, manual: _manual);
  }

  Future<void> _firstTry() async {
    await _tryFromOutside(_address!);
    if (_stopped || _outsideProblem == null || !statusFine) return;
    status = _outsideProblem;
    onChange?.call();
  }

  /// Internet: what keeps the link from working on this PC's own side now, or null: no network at all, a VPN carrying
  /// the traffic, or (IPv6) no IPv6 internet address any more.
  Future<String?> _networkProblem() async {
    if ((await net.localAddresses()).isEmpty) return await net.vpnOnly() ? linkVpn : linkOffline;
    final network = await net.readNetwork();
    if (network.vpn) return linkVpn;
    if (_ipv6 && network.addresses6.isEmpty) return linkNoIpv6;
    return null;
  }

  /// A router that granted its doors for less than the regular check is asked again at half of what it granted.
  void _armLease() {
    _leaseTimer?.cancel();
    final lease = _doors?.shortestLease;
    if (_stopped || lease == null || lease ~/ 2 >= net.checkEvery) return;
    _leaseTimer = Timer(lease ~/ 2, () => check());
  }

  /// Closes every door, stops listening and lets the PC sleep again.
  Future<void> stop() async {
    _stopped = true;
    _timer?.cancel();
    _leaseTimer?.cancel();
    if (!_stopping.isCompleted) _stopping.complete();
    _acmeHttp?.close(force: true);
    _doors?.refuseMore();
    // A check that is running sees the stop at its next step; it is waited for (not for long), so nothing it had
    // started lands after the close.
    await _checkRun?.timeout(const Duration(seconds: 5), onTimeout: () {}).catchError((_) {});
    await _closeAll();
    try {
      await _letSleep?.call();
    } on Object {
      // The keep-awake helper is gone already.
    }
    _letSleep = null;
    _done = true;
  }

  /// Closes doors an earlier run left on the router ([saveDoors]' records).
  static Future<void> closeLeftovers(ServeNet net, List<Object?> records) => net.doors().closeSaved(records);

  Future<void> _closeAll() async {
    final door = _door, listener = _listener;
    _door = null;
    _listener = null;
    final firewall = _firewallClose.toList();
    _firewallClose.clear();
    _firewallOpen.clear();
    // Each step by itself: one that fails must not keep the others from closing.
    Future<void> step(Future<void>? Function() close) async {
      try {
        await close();
      } on Object {
        // Gone already, or not reachable: nothing more can be done about it here.
      }
    }

    await step(() => door?.stop());
    await step(() => listener?.stop());
    // The router and the firewall together: a slow router must not keep the firewall's ports open (the app may be
    // closing, with little time left).
    await Future.wait([step(() => _doors?.close()), for (final close in firewall) step(close)]);
    // A door the router did not confirm closing stays in the records, so the next start closes it.
    if (_doors case final doors? when !_done) await step(() async => saveDoors(doors.saved));
  }

  /// Lets [ports] in through the PC's own firewall for this session, when it would block them: asked in one go, so
  /// the system asks for the admin password once ([step] says so first). Declined: hosting cannot be reached, and
  /// says so.
  Future<void> _openFirewall(List<int> ports, [void Function(String)? step]) async {
    final wanted = [
      for (final port in ports)
        if (!_firewallOpen.contains(port)) port,
    ];
    if (wanted.isEmpty) return;
    final doors = await net.ports.openFirewall(
      wanted,
      asking: step == null ? null : (blocked) => step(firewallAsk(blocked)),
    );
    if (doors.notAsked) throw HostingFailure(firewallNotAsked(wanted));
    if (doors.refused) throw const HostingFailure(firewallRefused);
    _firewallOpen.addAll(wanted);
    if (doors.close != null) _firewallClose.add(doors.close!);
    if (_stopped) await _closeAll();
  }

  /// Throws when hosting was stopped meanwhile (whatever was opened since is closed by [stop]'s caller or here).
  void _alive() {
    if (!_stopped) return;
    unawaited(_closeAll());
    throw const HostingFailure('Hosting was stopped.');
  }

  void _saveDoors() {
    if (_done) return;
    if (_doors case final doors?) saveDoors(doors.saved);
  }

  Future<void> _internet(bool ipv6, void Function(String) step) async {
    final doors = _doors ??= net.doors();
    _ipv6 = ipv6;
    step(ipv6 ? 'Asking your router to let IPv6 connections in…' : 'Asking your router to open port $port…');
    if (ipv6) {
      final r = await doors.open(outsidePort: port, insidePort: port, ipv6: true);
      _alive();
      if (!r.ok) throw HostingFailure(doorMessage(r.problem!, port));
      _saveDoors();
      // Only now, when IPv6 can work at all: this may ask for the admin password.
      await _ensureCanListen(InternetAddress.anyIPv6, [port, net.checkDoor], step, ipv6: true);
      _address = r.address!;
      _inside = port;
      _same = true;
      _direct = false;
    } else {
      final inside = await _freePort();
      final r = await doors.open(outsidePort: port, insidePort: inside, ipv6: false);
      _alive();
      if (!r.ok) throw HostingFailure(doorMessage(r.problem!, port));
      if (r.protocol == DoorProtocol.direct) {
        // The PC has a public address itself: people connect to its own port.
        await _ensureCanListen(InternetAddress.anyIPv4, [port, net.checkDoor], step, ipv6: false);
        _address = r.address!;
        _inside = port;
        _same = true;
        _direct = true;
      } else {
        _address = r.address!;
        _inside = inside;
        _same = false;
        _direct = false;
      }
    }
    _saveDoors();
    await _serve(step);
  }

  /// Manual: the user forwards [port] and door 80 in the router to this PC, so it listens on both itself, as a PC with
  /// a public address of its own does, and the router is never asked. The address in the link is looked up.
  Future<void> _forwarded(void Function(String) step) async {
    _manual = true;
    _ipv6 = false;
    if ((await net.readNetwork()).vpn) throw HostingFailure(doorMessage(DoorProblem.vpnActive, port));
    _home = await net.localAddresses();
    step("Looking up this PC's internet address…");
    final address = await _lookUp();
    _alive();
    if (address == null) throw const HostingFailure(lookUpFailed);
    if (!isPublicAddress(address)) throw HostingFailure(doorMessage(DoorProblem.sharedAddress, port));
    _sinceLookUp
      ..reset()
      ..start();
    // Only now, when it can work at all: this may ask for the admin password.
    await _ensureCanListen(InternetAddress.anyIPv4, [port, net.checkDoor], step, ipv6: false);
    _address = address;
    _inside = port;
    _same = true;
    _direct = true;
    await _serve(step);
  }

  /// [ServeNet.publicAddress], IPv4 only; null when it fails.
  Future<InternetAddress?> _lookUp() async {
    try {
      final address = await net.publicAddress();
      return address?.type == InternetAddressType.IPv4 ? address : null;
    } on Object {
      return null;
    }
  }

  /// The firewall, the certificate and the https front door, once the address and the ports are known.
  Future<void> _serve(void Function(String) step) async {
    // Everything the session needs from the PC's firewall, asked once: the front door and the check's door (the
    // check comes again every few days for a renewed certificate, with nobody there to answer a password prompt).
    _checkPort = _same ? net.checkDoor : await _freePort();
    await _openFirewall([_inside, _checkPort], step);
    _alive();
    _certificate = await _certificateFor(step);
    await _startHttps();
  }

  /// The address in the link as it is now: the router's outside address, or this PC's own.
  Future<InternetAddress?> _currentAddress() async {
    if (_manual) {
      // Each lookup is a request to a server: only every [ServeNet.lookUpEvery]. One that fails changes nothing and
      // is tried again at the next check. Null: as before.
      if (_sinceLookUp.elapsed < net.lookUpEvery) return null;
      final now = await _lookUp();
      if (now == null || !isPublicAddress(now)) {
        _lookUpFails++;
        return null;
      }
      _lookUpFails = 0;
      _sinceLookUp.reset();
      return now;
    }
    if (!_ipv6 && !_direct) return _doors!.outsideAddress();
    final home = await net.readNetwork();
    if (!_ipv6) return home.address;
    // A PC has several IPv6 addresses and their order is no promise: the one in the link has changed only when it
    // is no longer among them.
    return home.addresses6.any((a) => a.address == _address!.address) ? _address : home.addresses6.firstOrNull;
  }

  /// A saved certificate for the address that is not half used up, else a new one from Let's Encrypt.
  Future<SavedCertificate> _certificateFor(void Function(String) step) async {
    final saved = SavedCertificate.load(certificateFolder);
    if (saved != null && saved.addresses.join() == _address!.address && !saved.needsRenewal(net.clock())) {
      try {
        saved.securityContext();
        status = _fine = 'Ready. Last checked from the internet ${_when(saved.checked)}.';
        return saved;
      } on TlsException {
        // The files do not load: a new one is fetched.
      }
    }
    step("Getting a certificate from Let's Encrypt (it checks this PC from the internet)…");
    final certificate = await _fetchCertificate(_address!);
    status = _fine = reachable;
    return certificate;
  }

  /// A new certificate for [address] from Let's Encrypt. Its check comes in on port 80 (http-01) or, when the link's
  /// outside port is 443, on that port (tls-alpn-01): the way that worked last in this session first, the other when
  /// the first could not reach this PC.
  Future<SavedCertificate> _fetchCertificate(InternetAddress address) async {
    final checks = port != net.tlsDoor
        ? [CertificateCheck.http01]
        : [_worked, ...CertificateCheck.values.where((c) => c != _worked)];
    var local80 = false;
    for (final check in checks) {
      try {
        final certificate = check == CertificateCheck.http01 ? await _viaPort80(address) : await _viaPort443(address);
        _worked = check;
        return certificate;
      } on _Unreached catch (u) {
        local80 |= u.local80;
        if (check != checks.last) continue;
        if (checks.length == 1) throw HostingFailure('${u.message} $try443', retryAt: u.retryAt);
        throw HostingFailure(
          checksFailed(local80: local80, manual: _manual, home: _home),
          retryAt: u.retryAt,
        );
      }
    }
    throw StateError('no certificate check'); // not reached: the last check returns or throws
  }

  /// http-01: door 80 is opened for the check (to a listener on [_checkPort]) and closed again.
  Future<SavedCertificate> _viaPort80(InternetAddress address) async {
    ChallengeListener listener;
    try {
      listener = await ChallengeListener.start(_checkPort, ipv6: _ipv6);
    } on SocketException catch (e) {
      // This PC listens on port 80 itself and another program holds it: Let's Encrypt cannot reach it there.
      if (_same && _inUse(e)) throw const _Unreached(checkDoorInUse, local80: true);
      // Behind a router the check's port on this PC is any free one: taken meanwhile, another is used.
      if (_same || !_inUse(e)) throw _listenFailure(e, _checkPort, checkDoor: _same);
      _checkPort = await _freePort();
      await _openFirewall([_checkPort]);
      listener = await ChallengeListener.start(_checkPort, ipv6: _ipv6);
    }
    _listener = listener;
    var opened80 = false;
    try {
      _alive();
      if (!_direct) {
        final r = await _doors!.open(outsidePort: 80, insidePort: listener.port, ipv6: _ipv6);
        _alive();
        if (!r.ok) throw _Unreached(doorMessage(r.problem!, 80));
        opened80 = true;
        _saveDoors();
      }
      return _issued(
        await _run(
          address,
          CertificateCheck.http01,
          (token, answer) => listener.setChallenge(token, answer),
          listener.clearChallenge,
        ),
      );
    } finally {
      if (identical(_listener, listener)) _listener = null;
      await listener.stop();
      if (opened80 && !_stopped) {
        await _doors!.closeOne(outsidePort: 80, ipv6: _ipv6);
        _saveDoors();
      }
    }
  }

  /// tls-alpn-01: the check comes in on the link's own door (443), so no other door is opened. While hosting, the
  /// front door answers it; before it runs, a listener on its port does.
  Future<SavedCertificate> _viaPort443(InternetAddress address) async {
    final door = _door;
    final listener = door == null ? _listener = await _tlsListener() : null;
    void answer(SecurityContext? challenge) => door != null ? door.acmeTls = challenge : listener!.acmeTls = challenge;
    try {
      _alive();
      return _issued(
        await _run(
          address,
          CertificateCheck.tlsAlpn01,
          (token, keyAuthorization) => answer(tlsAlpnContext(address, keyAuthorization)),
          (_) => answer(null),
        ),
      );
    } finally {
      answer(null);
      if (listener != null) {
        if (identical(_listener, listener)) _listener = null;
        await listener.stop();
      }
    }
  }

  /// The tls-alpn-01 listener on the inside port, before the front door takes it. Behind a router, an inside port
  /// another program took meanwhile is swapped for a free one (and the router's door moved to it).
  Future<ChallengeListener> _tlsListener() async {
    for (var tries = 0; ; tries++) {
      try {
        return await ChallengeListener.startTls(_inside, ipv6: _ipv6);
      } on SocketException catch (e) {
        if (_same || tries >= 3 || !_inUse(e)) throw _listenFailure(e, _inside);
        await _moveInside();
      }
    }
  }

  /// One certificate run with [check]; [present] and [cleanup] serve its answer. Stop gives the run up at once (and
  /// closes its connection, which ends it).
  Future<CertificateOutcome> _run(
    InternetAddress address,
    CertificateCheck check,
    void Function(String token, String keyAuthorization) present,
    void Function(String token) cleanup,
  ) async {
    final client = _acmeHttp = _acmeClient() ?? (HttpClient()..connectionTimeout = const Duration(seconds: 20));
    try {
      final outcome = await Future.any([
        net.fetch(
          folder: certificateFolder,
          addresses: [address.address],
          present: (token, answer) async => present(token, answer),
          cleanup: (token) async => cleanup(token),
          check: check,
          directoryUrl: Platform.environment['RUNMYAI_ACME_DIRECTORY'] ?? letsEncryptProduction,
          httpClient: client,
        ),
        _stopping.future.then<CertificateOutcome>((_) => throw const HostingFailure('Hosting was stopped.')),
      ]);
      _alive();
      return outcome;
    } finally {
      client.close(force: true);
      if (identical(_acmeHttp, client)) _acmeHttp = null;
    }
  }

  /// The certificate [outcome] brought, or why not: [_Unreached] when Let's Encrypt's check did not reach this PC (or
  /// something else answered), so the other way may still work.
  SavedCertificate _issued(CertificateOutcome outcome) {
    if (outcome.certificate case final certificate?) {
      _fetchedAt = net.clock();
      return certificate;
    }
    final message = _manual ? forwardedCertificateMessage(outcome, port, _home) : certificateMessage(outcome);
    throw switch (outcome.problem) {
      CertificateProblem.doorClosed ||
      CertificateProblem.doorNoAnswer ||
      CertificateProblem.wrongAnswer => _Unreached(message, retryAt: outcome.retryAt),
      _ => HostingFailure(message, retryAt: outcome.retryAt),
    };
  }

  /// Testing against another ACME directory (RUNMYAI_ACME_DIRECTORY): RUNMYAI_ACME_CA names the certificate it is
  /// trusted with.
  static HttpClient? _acmeClient() {
    final ca = Platform.environment['RUNMYAI_ACME_CA'];
    if (ca == null || ca.isEmpty) return null;
    return HttpClient(context: SecurityContext()..setTrustedCertificates(ca))
      ..connectionTimeout = const Duration(seconds: 20);
  }

  /// Starts the https front door on the inside port. Behind a router, an inside port another program took meanwhile
  /// is swapped for a free one (and the router's door moved to it).
  Future<void> _startHttps() async {
    final any = _ipv6 ? InternetAddress.anyIPv6 : InternetAddress.anyIPv4;
    for (var tries = 0; ; tries++) {
      try {
        _door = await FrontDoor.start(
          enginePort: _enginePort,
          engineKey: engineKey,
          gate: gate,
          listen: [(address: any, port: _inside)],
          tls: _certificate!.securityContext(),
        );
        _door!
          ..loading = _loading
          ..thinking = _thinking
          ..sampling = _sampling
          ..notFetchable = [?_address];
        break;
      } on SocketException catch (e) {
        if (_same || tries >= 3 || !_inUse(e)) throw _listenFailure(e, _inside);
        await _moveInside();
      }
    }
    _alive();
    await _openFirewall([_inside]);
    _setLinks();
  }

  /// Behind a router: the inside port was taken by another program meanwhile, so a free one is used and the router's
  /// door moved to it.
  Future<void> _moveInside() async {
    await _doors!.closeOne(outsidePort: port, ipv6: false);
    _inside = await _freePort();
    final r = await _doors!.open(outsidePort: port, insidePort: _inside, ipv6: false);
    _alive();
    _saveDoors();
    if (!r.ok) throw HostingFailure(doorMessage(r.problem!, port));
    await _openFirewall([_inside]);
  }

  /// "Your network": a link per address other devices reach this PC on, and the line under them: what to check when
  /// a device can't connect, or why there is no link.
  Future<void> _setNetworkLinks() async {
    final addresses = await net.localAddresses();
    final vpn = addresses.isEmpty && await net.vpnOnly();
    if (_stopped) return;
    links = [
      for (final a in addresses) 'http://${a.type == InternetAddressType.IPv6 ? '[${a.address}]' : a.address}:$port/v1',
    ];
    ipv6Link = addresses.isNotEmpty && addresses.first.type == InternetAddressType.IPv6;
    final line = addresses.isNotEmpty
        ? networkHint
        : vpn
        ? onlyVpnNetwork
        : noNetwork;
    status = line;
    _fine = addresses.isNotEmpty ? line : null;
    onChange?.call();
  }

  void _setLinks() {
    final host = _ipv6 ? '[${_address!.address}]' : _address!.address;
    links = ['https://$host${port == 443 ? '' : ':$port'}/v1'];
    ipv6Link = _ipv6;
  }

  /// Starts the plain front door on the home network: IPv4 and IPv6 together, IPv4 alone on a PC without IPv6.
  Future<void> _startDoor(List<Listen> listen, {bool local = false, bool privateOnly = false}) async {
    try {
      _door = await FrontDoor.start(
        enginePort: _enginePort,
        engineKey: engineKey,
        gate: gate,
        listen: listen,
        local: local,
        privateOnly: privateOnly,
      );
      _door!
        ..loading = _loading
        ..thinking = _thinking
        ..sampling = _sampling;
    } on SocketException catch (e) {
      if (_inUse(e) || _denied(e) || listen.length == 1) throw _listenFailure(e, port);
      return _startDoor(listen.take(1).toList(), local: local, privateOnly: privateOnly);
    }
  }

  /// Tries listening on [ports] before asking the router, so a port that cannot be used is said at once. Ports below
  /// 1024 that Linux keeps for administrators: the system is asked once for the permission (its password prompt).
  Future<void> _ensureCanListen(
    InternetAddress any,
    List<int> ports,
    void Function(String) step, {
    required bool ipv6,
  }) async {
    for (var asked = false; ; asked = true) {
      var denied = false;
      for (final port in ports) {
        try {
          await (await ServerSocket.bind(any, port, v6Only: ipv6)).close();
        } on SocketException catch (e) {
          if (port == net.checkDoor && _inUse(e)) {
            // With the link on 443 the certificate can be checked there instead ([_fetchCertificate]).
            if (this.port == net.tlsDoor) continue;
            throw HostingFailure('$checkDoorInUse $try443');
          }
          if (!_denied(e)) throw _listenFailure(e, port, ipv6: ipv6, checkDoor: port == net.checkDoor);
          denied = true;
        }
      }
      if (!denied) return;
      if (asked) throw HostingFailure(lowDoorsMessage(ipv6: ipv6, manual: _manual));
      step(lowDoorsAsk(ipv6: ipv6, manual: _manual));
      switch (await net.ports.allowLowPorts()) {
        case AdminAnswer.allowed:
          break;
        case AdminAnswer.notAsked:
          throw HostingFailure(lowDoorsNotAsked(ipv6: ipv6, manual: _manual));
        case AdminAnswer.declined:
          throw HostingFailure(lowDoorsMessage(ipv6: ipv6, manual: _manual));
      }
      _alive();
    }
  }

  /// [checkDoor]: [port] is the certificate check's door on this PC (port 80), which the user cannot change.
  HostingFailure _listenFailure(SocketException e, int port, {bool? ipv6, bool checkDoor = false}) {
    if (_denied(e) && reach != ServeReach.internet) {
      return HostingFailure('Only administrators can use port $port on this PC. Pick a port of 1024 or higher.');
    }
    if (_denied(e)) return HostingFailure(lowDoorsMessage(ipv6: ipv6 ?? _ipv6, manual: _manual));
    if (_inUse(e)) return HostingFailure(checkDoor ? checkDoorInUse : portInUse(port));
    return HostingFailure('Port $port could not be opened on this PC (${e.osError?.message ?? e.message}).');
  }

  /// A free port on this PC (the system picks it).
  static Future<int> _freePort() async {
    final socket = await ServerSocket.bind(InternetAddress.anyIPv4, 0);
    final port = socket.port;
    await socket.close();
    return port;
  }
}

/// Let's Encrypt's check could not get through this way (port 80 or 443 not reachable, or not this PC's): the other
/// way may. [local80]: another program on this PC holds port 80.
class _Unreached extends HostingFailure {
  const _Unreached(super.message, {super.retryAt, this.local80 = false});

  final bool local80;
}

// Linux, Windows and macOS error numbers; Dart's own words when this app holds the port already.
bool _inUse(SocketException e) =>
    const {98, 10048, 48}.contains(e.osError?.errorCode) || '${e.osError?.message}'.contains('binding multiple times');
bool _denied(SocketException e) => const {13, 10013}.contains(e.osError?.errorCode);
