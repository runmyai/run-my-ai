import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' show sha256;

// The command-line program's short commands talk to its background part (which hosts, downloads and tunes) over a
// socket file only this user can open: never a network port. Each message is one line of JSON.

/// The socket file for the data folder [dir]: in it, or, when that path is too long for a socket file (the system
/// allows about 100 bytes), in the user's runtime folder (else the temporary folder), named after the data folder.
String socketPath(Directory dir, Map<String, String> env) {
  final inside = '${dir.absolute.path}/cli.sock';
  if (utf8.encode(inside).length <= 100) return inside;
  final runtime = env['XDG_RUNTIME_DIR'];
  final base = runtime != null && runtime.startsWith('/') ? runtime : '/tmp';
  final name = sha256.convert(utf8.encode(dir.absolute.path)).toString().substring(0, 16);
  return '$base/runmyai-$name.sock';
}

/// One connection, either end: messages in ([messages]) and out ([send]).
class Channel {
  Channel(this._socket, [this.path = '']) {
    // The other end may go away at any moment (a terminal closed, a reader that stopped): its errors end this
    // connection, never the program.
    unawaited(_socket.done.then<void>((_) {}, onError: (Object _) => _closed = true));
    messages = _socket
        .cast<List<int>>()
        .handleError((Object _) => _closed = true)
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .map<Map<String, Object?>?>((line) {
          try {
            final json = jsonDecode(line);
            return json is Map<String, Object?> ? json : null;
          } on FormatException {
            return null;
          }
        })
        .where((m) => m != null)
        .cast<Map<String, Object?>>()
        .asBroadcastStream();
  }

  final Socket _socket;

  /// The socket file (on the connecting end).
  final String path;
  late final Stream<Map<String, Object?>> messages;
  var _closed = false;

  /// Connects to the background part at [path]; null when it does not run.
  static Future<Channel?> connect(String path) async {
    try {
      return Channel(await Socket.connect(InternetAddress(path, type: InternetAddressType.unix), 0), path);
    } on SocketException {
      return null;
    }
  }

  void send(Map<String, Object?> message) {
    if (_closed) return;
    try {
      _socket.writeln(jsonEncode(message));
    } on Object {
      _closed = true; // the other end is gone
    }
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    try {
      await _socket.flush();
    } on Object {
      // gone already
    }
    _socket.destroy();
  }
}

/// Listens on the socket file at [path], only this user may use it: a socket file left by a background part that
/// ended without removing it is replaced.
Future<ServerSocket> listenAt(String path) async {
  final file = File(path);
  if (file.existsSync() || FileSystemEntity.typeSync(path) == FileSystemEntityType.unixDomainSock) {
    // Still answered: another background part runs (the lock should have kept us out; never take its place).
    if (await Channel.connect(path) case final other?) {
      await other.close();
      throw StateError('another background part runs');
    }
    file.deleteSync();
  }
  final server = await ServerSocket.bind(InternetAddress(path, type: InternetAddressType.unix), 0);
  await Process.run('chmod', ['600', path]);
  return server;
}
