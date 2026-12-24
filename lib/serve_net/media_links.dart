import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'gate.dart' show Refusal;
import 'router_doors.dart' show isPublicAddress;

/// A request from another device may name an image, a sound or a video by a link instead of carrying it. Left to
/// the engine, this PC would open whatever address the link names, also ones only this PC and its home network can
/// reach (a camera, the router, a program on this PC). So the front door fetches such links itself, from the public
/// internet only, and puts the file into the request; the engine then never fetches anything for other devices.

/// A file fetched for a link: its bytes and the kind the server said it is.
typedef Media = ({Uint8List bytes, String? type});

/// Fetches the file at a link; throws [MediaProblem] when it cannot or may not be had. [hold] is told each piece's
/// size as it arrives and says false when that is more than may be held in memory (the fetch then stops).
typedef FetchMedia = Future<Media> Function(Uri link, {bool Function(int bytes)? hold});

/// Why a link's file could not be had, in words for the caller.
class MediaProblem implements Exception {
  const MediaProblem(this.message);
  final String message;

  @override
  String toString() => message;
}

/// The largest file fetched for a link and the longest one fetch may take (the engine's own limits for links), and
/// the most links fetched for one request.
const maxMediaBytes = 10 << 20, mediaWait = Duration(seconds: 10), maxMediaLinks = 8;

const _sendItself = 'Send the file itself (base64) instead.';

/// Whether a file may be fetched from [address]: only from the public internet. Not from a private or local address,
/// not from one of this PC's own addresses ([own]) and not from this PC's own IPv6 blocks (/64): devices at home
/// have public-looking IPv6 addresses the router shields from outside, but not from this PC. Never from one of
/// [refused] either (the home's own outside address: a link to it would reach the router from inside).
bool isFetchable(InternetAddress address, List<InternetAddress> own, [List<InternetAddress> refused = const []]) {
  final b = address.rawAddress;
  if (address.type == InternetAddressType.IPv6) {
    // An IPv4 address reached through the provider's translator (NAT64, 64:ff9b::/96) counts as that address.
    if (b[0] == 0 && b[1] == 0x64 && b[2] == 0xff && b[3] == 0x9b && b.sublist(4, 12).every((x) => x == 0)) {
      return isFetchable(InternetAddress.fromRawAddress(Uint8List.fromList(b.sublist(12))), own, refused);
    }
    // Tunnels that carry an IPv4 address inside (6to4, Teredo) could lead to a private one.
    if ((b[0] == 0x20 && b[1] == 0x02) || (b[0] == 0x20 && b[1] == 0x01 && b[2] == 0 && b[3] == 0)) return false;
  }
  if (!isPublicAddress(address)) return false;
  bool same(InternetAddress a, int bytes) =>
      a.type == address.type && Iterable<int>.generate(bytes).every((i) => a.rawAddress[i] == b[i]);
  if (refused.any((r) => same(r, b.length))) return false;
  // IPv6: the same /64
  return !own.any((mine) => same(mine, address.type == InternetAddressType.IPv6 ? 8 : 4));
}

/// Downloads the file at [link] (http or https) from the public internet: the name is looked up here and the
/// connection goes to exactly the address that was checked, so a name cannot lead somewhere else between the check
/// and the fetch; a redirect is checked the same way. [refused]: addresses never fetched from besides the usual ones
/// ([isFetchable]); [hold]: as in [FetchMedia]. Tests give [allowed] and shorter limits.
Future<Media> fetchPublicMedia(
  Uri link, {
  bool Function(int bytes)? hold,
  List<InternetAddress> refused = const [],
  bool Function(InternetAddress address)? allowed,
  int maxBytes = maxMediaBytes,
  Duration wait = mediaWait,
}) async {
  if (allowed == null) {
    final own = [for (final i in await NetworkInterface.list()) ...i.addresses];
    allowed = (a) => isFetchable(a, own, refused);
  }
  final ok = allowed;
  final client = HttpClient()
    ..findProxy = ((_) => 'DIRECT')
    ..userAgent = 'RunMyAI'
    ..connectionTimeout = const Duration(seconds: 5)
    ..connectionFactory = (uri, _, _) async {
      final List<InternetAddress> found;
      try {
        found = await InternetAddress.lookup(uri.host);
      } on SocketException {
        throw MediaProblem("The address ${uri.host} couldn't be found.");
      }
      final address =
          found.where(ok).firstOrNull ??
          (throw const MediaProblem('This host fetches files from the public internet only. $_sendItself'));
      // (The looked-up address keeps the site's name, which an https connection is checked against.)
      return uri.isScheme('https')
          ? SecureSocket.startConnect(address, uri.port)
          : Socket.startConnect(address, uri.port);
    };
  Future<Media> fetch() async {
    final request = await client.getUrl(link);
    request.maxRedirects = 3;
    final response = await request.close();
    if (response.statusCode != HttpStatus.ok) {
      throw MediaProblem("The file at ${link.host} couldn't be downloaded (it answered ${response.statusCode}).");
    }
    final tooLarge = MediaProblem(
      'The file at ${link.host} is larger than ${maxBytes >> 20} MB. Send a smaller one, or the file itself (base64).',
    );
    if (response.contentLength > maxBytes) throw tooLarge;
    final bytes = BytesBuilder(copy: false);
    await for (final piece in response) {
      if (bytes.length + piece.length > maxBytes) throw tooLarge;
      if (hold != null && !hold(piece.length)) throw const MediaProblem(_busyMessage);
      bytes.add(piece);
    }
    return (bytes: bytes.takeBytes(), type: response.headers.contentType?.mimeType);
  }

  try {
    return await fetch().timeout(wait);
  } on MediaProblem {
    rethrow;
  } on TimeoutException {
    throw MediaProblem("The file at ${link.host} took longer than ${wait.inSeconds} seconds to download.");
  } on Object {
    throw MediaProblem("The file at ${link.host} couldn't be downloaded.");
  } finally {
    client.close(force: true);
  }
}

bool _isLink(Object? v) {
  if (v is! String) return false;
  final start = (v.length > 16 ? v.substring(0, 16) : v).trimLeft().toLowerCase();
  return start.startsWith('http') || start.startsWith('file:');
}

/// A place in the request that holds a link: [put] sets the fetched file in its place.
typedef _Slot = ({String link, void Function(Media file) put});

String _dataUri(Media file, String kind) =>
    'data:${file.type != null && file.type!.startsWith('$kind/') ? file.type : '$kind/*'};base64,'
    '${base64.encode(file.bytes)}';

/// Finds the links the engine would fetch: only in the content parts it loads a file for, told apart by their
/// `type` as the engine tells them apart (the same field name elsewhere, such as in a tool call's input, is data
/// the engine never opens). Everything else is looked through whatever `type` stands beside it: the engine reads a
/// message's content without looking at the message's own type.
void _collect(Object? json, List<_Slot> slots) {
  if (json is List) {
    for (final one in json) {
      _collect(one, slots);
    }
    return;
  }
  if (json is! Map) return;
  switch (json['type']) {
    case 'image_url':
      // Chat: {"type": "image_url", "image_url": {"url": ...}}.
      final part = json['image_url'];
      if (part is Map && _isLink(part['url'])) {
        slots.add((link: part['url'] as String, put: (file) => part['url'] = _dataUri(file, 'image')));
      }
    case 'input_image':
      // Responses: {"type": "input_image", "image_url": ...} with the link itself.
      if (_isLink(json['image_url'])) {
        slots.add((link: json['image_url'] as String, put: (file) => json['image_url'] = _dataUri(file, 'image')));
      }
    case final String type when type == 'input_audio' || type == 'input_video' || type == 'video_url':
      // Sound and video: the engine reads "data" when there is one, else "url"; the file goes into "data".
      final part = json[type];
      if (part is Map) {
        final link = part['data'] is String ? part['data'] : part['url'];
        if (_isLink(link)) {
          slots.add((
            link: link as String,
            put: (file) => part
              ..remove('url')
              ..['data'] = base64.encode(file.bytes),
          ));
        }
      }
    case 'image':
      // Messages: {"type": "image", "source": {"type": "url", "url": ...}} becomes {"type": "base64", ...}.
      final source = json['source'];
      if (source is Map && source['type'] == 'url' && _isLink(source['url'])) {
        slots.add((
          link: source['url'] as String,
          put: (file) => source
            ..remove('url')
            ..['type'] = 'base64'
            ..['media_type'] = file.type != null && file.type!.startsWith('image/') ? file.type : 'image/jpeg'
            ..['data'] = base64.encode(file.bytes),
        ));
      }
  }
  for (final MapEntry(:key, :value) in json.entries) {
    // A tool call's input reaches the model as text.
    if (json['type'] == 'tool_use' && key == 'input' && value is Map) continue;
    _collect(value, slots);
  }
}

Refusal _refusal(String message) =>
    (status: 400, message: message, type: 'invalid_request_error', code: 'media_link_refused', retryAfter: null);

const _busyMessage = 'Too many requests at once, try again shortly';

/// Puts every linked image, sound and video of the request [json] into it, fetched by [fetch], so the engine has
/// nothing to fetch; `changed` is false when it names none. A link that cannot or may not be fetched gives the
/// refusal to answer with instead. [hold] is told the bytes each fetched file adds to what the request holds in
/// memory, as they arrive, and says false when that is too much (the request is then turned away as busy).
Future<({bool changed, Refusal? refusal})> inlineMediaLinks(
  Object? json, {
  FetchMedia fetch = fetchPublicMedia,
  bool Function(int bytes)? hold,
}) async {
  final slots = <_Slot>[];
  _collect(json, slots);
  if (slots.isEmpty) return (changed: false, refusal: null);
  if (slots.length > maxMediaLinks) {
    return (
      changed: false,
      refusal: _refusal('This host fetches at most $maxMediaLinks linked files per request. $_sendItself'),
    );
  }
  final links = <Uri>[];
  for (final slot in slots) {
    final uri = Uri.tryParse(slot.link.trim());
    if (uri == null || !(uri.isScheme('http') || uri.isScheme('https')) || uri.host.isEmpty) {
      return (
        changed: false,
        refusal: _refusal(
          slot.link.trimLeft().toLowerCase().startsWith('file:')
              ? "This host doesn't open files on its own disk for a link. $_sendItself"
              : "A link in the request isn't a web address. $_sendItself",
        ),
      );
    }
    links.add(uri);
  }
  var tooMuch = false;
  bool take(int bytes) {
    if (tooMuch) return false;
    if (hold == null || hold(bytes)) return true;
    tooMuch = true;
    return false;
  }

  const Refusal busy = (
    status: 503,
    message: _busyMessage,
    type: 'server_error',
    code: null,
    retryAfter: Duration(seconds: 5),
  );
  final List<Media> files;
  try {
    // All at once: the request waits for the slowest one only.
    files = await Future.wait(
      links.map((link) async {
        var counted = 0;
        final file = await fetch(
          link,
          hold: (bytes) {
            if (!take(bytes)) return false;
            counted += bytes;
            return true;
          },
        );
        // A fetch that did not tell what it got as it came: counted now.
        if (file.bytes.length > counted && !take(file.bytes.length - counted)) {
          throw const MediaProblem(_busyMessage);
        }
        return file;
      }),
    );
  } on MediaProblem catch (e) {
    return (changed: false, refusal: tooMuch ? busy : _refusal(e.message));
  }
  // What the files add once written into the request (base64: four signs for three bytes).
  if (!take(files.fold(0, (sum, f) => sum + (f.bytes.length * 4 / 3).ceil()))) return (changed: false, refusal: busy);
  for (final (i, slot) in slots.indexed) {
    slot.put(files[i]);
  }
  return (changed: true, refusal: null);
}
