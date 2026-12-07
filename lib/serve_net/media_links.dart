import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'gate.dart' show Refusal;
import 'router_doors.dart' show isPublicAddress;

/// A request from another device may name an image, a sound or a video by a link instead of carrying it. Left to
/// the engine, this PC would open whatever address the link names, also ones only this PC and its home network can
/// reach (a camera, the router, a program on this PC). So the front door fetches such links itself, from the public
/// internet only, and puts the file into the request; the engine then never fetches anything for other devices.

/// A file fetched for a link: its bytes and the kind the server said it is.
typedef Media = ({Uint8List bytes, String? type});

/// Fetches the file at a link; throws [MediaProblem] when it cannot or may not be had.
typedef FetchMedia = Future<Media> Function(Uri link);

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
/// have public-looking IPv6 addresses the router shields from outside, but not from this PC.
bool isFetchable(InternetAddress address, List<InternetAddress> own) {
  final b = address.rawAddress;
  if (address.type == InternetAddressType.IPv6) {
    // An IPv4 address reached through the provider's translator (NAT64, 64:ff9b::/96) counts as that address.
    if (b[0] == 0 && b[1] == 0x64 && b[2] == 0xff && b[3] == 0x9b && b.sublist(4, 12).every((x) => x == 0)) {
      return isPublicAddress(InternetAddress.fromRawAddress(Uint8List.fromList(b.sublist(12))));
    }
    // Tunnels that carry an IPv4 address inside (6to4, Teredo) could lead to a private one.
    if ((b[0] == 0x20 && b[1] == 0x02) || (b[0] == 0x20 && b[1] == 0x01 && b[2] == 0 && b[3] == 0)) return false;
  }
  if (!isPublicAddress(address)) return false;
  for (final mine in own) {
    if (mine.type != address.type) continue;
    final m = mine.rawAddress;
    final same = address.type == InternetAddressType.IPv6 ? 8 : 4; // IPv6: the same /64
    if (Iterable<int>.generate(same).every((i) => m[i] == b[i])) return false;
  }
  return true;
}

/// Downloads the file at [link] (http or https) from the public internet: the name is looked up here and the
/// connection goes to exactly the address that was checked, so a name cannot lead somewhere else between the check
/// and the fetch; a redirect is checked the same way. Tests give [allowed] and shorter limits.
Future<Media> fetchPublicMedia(
  Uri link, {
  bool Function(InternetAddress address)? allowed,
  int maxBytes = maxMediaBytes,
  Duration wait = mediaWait,
}) async {
  if (allowed == null) {
    final own = [for (final i in await NetworkInterface.list()) ...i.addresses];
    allowed = (a) => isFetchable(a, own);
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

/// The fields of a request the engine would fetch a link for, and what each names.
const _mediaFields = {
  'image_url': 'image',
  'input_audio': 'audio',
  'input_video': 'video',
  'video_url': 'video',
  'source': 'image',
};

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

void _collect(Object? json, List<_Slot> slots) {
  if (json is List) {
    for (final one in json) {
      _collect(one, slots);
    }
    return;
  }
  if (json is! Map) return;
  for (final MapEntry(:key, :value) in json.entries.toList()) {
    final kind = _mediaFields[key];
    if (kind != null) {
      if (key == 'image_url' && _isLink(value)) {
        // The Responses API's form: the link itself.
        slots.add((link: value as String, put: (file) => json[key] = _dataUri(file, kind)));
        continue;
      }
      if (value is Map) {
        if (key == 'source') {
          // The Messages API's form: {"type": "url", "url": ...} becomes {"type": "base64", ...}.
          if (_isLink(value['url'])) {
            slots.add((
              link: value['url'] as String,
              put: (file) => value
                ..remove('url')
                ..['type'] = 'base64'
                ..['media_type'] = file.type != null && file.type!.startsWith('image/') ? file.type : 'image/jpeg'
                ..['data'] = base64.encode(file.bytes),
            ));
            continue;
          }
        } else if (key == 'image_url') {
          if (_isLink(value['url'])) {
            slots.add((link: value['url'] as String, put: (file) => value['url'] = _dataUri(file, kind)));
            continue;
          }
        } else {
          // Sound and video: the engine reads "data" first, then "url"; the file goes into "data".
          final field = _isLink(value['data'])
              ? 'data'
              : _isLink(value['url'])
              ? 'url'
              : null;
          if (field != null) {
            slots.add((
              link: value[field] as String,
              put: (file) => value
                ..remove('url')
                ..['data'] = base64.encode(file.bytes),
            ));
            continue;
          }
        }
      }
    }
    _collect(value, slots);
  }
}

Refusal _refusal(String message) =>
    (status: 400, message: message, type: 'invalid_request_error', code: 'media_link_refused', retryAfter: null);

const _readHere = 256 << 10;

/// The request [body] with every linked image, sound and video fetched (by [fetch]) and put into it, so the engine
/// has nothing to fetch; the same [body] when it names none, or is not JSON (the engine refuses that itself). A
/// link that cannot or may not be fetched gives the refusal to answer with instead. [hold] is told the bytes each
/// fetched file adds to what the request holds in memory, and says false when that is too much.
Future<({List<int> body, Refusal? refusal})> inlineMediaLinks(
  List<int> body, {
  FetchMedia fetch = fetchPublicMedia,
  bool Function(int bytes)? hold,
}) async {
  final Object? json;
  try {
    // A large request (it carries files already) is read on another thread, so the app's window does not stall.
    json = body.length < _readHere ? jsonDecode(utf8.decode(body)) : await _decodeApart(body);
  } on FormatException {
    return (body: body, refusal: null);
  }
  final slots = <_Slot>[];
  _collect(json, slots);
  if (slots.isEmpty) return (body: body, refusal: null);
  if (slots.length > maxMediaLinks) {
    return (
      body: body,
      refusal: _refusal('This host fetches at most $maxMediaLinks linked files per request. $_sendItself'),
    );
  }
  final links = <Uri>[];
  for (final slot in slots) {
    final uri = Uri.tryParse(slot.link.trim());
    if (uri == null || !(uri.isScheme('http') || uri.isScheme('https')) || uri.host.isEmpty) {
      return (
        body: body,
        refusal: _refusal(
          slot.link.trimLeft().toLowerCase().startsWith('file:')
              ? "This host doesn't open files on its own disk for a link. $_sendItself"
              : "A link in the request isn't a web address. $_sendItself",
        ),
      );
    }
    links.add(uri);
  }
  final List<Media> files;
  try {
    // All at once: the request waits for the slowest one only.
    files = await Future.wait(links.map(fetch));
  } on MediaProblem catch (e) {
    return (body: body, refusal: _refusal(e.message));
  }
  // What the files add once written into the request (base64: four signs for three bytes).
  final added = files.fold(0, (sum, f) => sum + (f.bytes.length * 4 / 3).ceil());
  if (hold != null && !hold(added)) {
    return (
      body: body,
      refusal: (
        status: 503,
        message: 'Too many requests at once, try again shortly',
        type: 'server_error',
        code: null,
        retryAfter: const Duration(seconds: 5),
      ),
    );
  }
  for (final (i, slot) in slots.indexed) {
    slot.put(files[i]);
  }
  final out = body.length + added < _readHere ? utf8.encode(jsonEncode(json)) : await _encodeApart(json);
  return (body: out, refusal: null);
}

// On another thread. Each in a function of its own, so nothing but its argument travels there.
Future<Object?> _decodeApart(List<int> body) => Isolate.run(() => jsonDecode(utf8.decode(body)));
Future<List<int>> _encodeApart(Object? json) => Isolate.run(() => utf8.encode(jsonEncode(json)));
