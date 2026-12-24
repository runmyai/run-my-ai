import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' show sha256;

import 'pipe.dart';

// The command-line program's short commands talk to its background part (which hosts, downloads and tunes) over a
// socket file only this user can open (a named pipe on Windows, see pipe.dart): never a network port. Each message is
// one line of JSON.

/// Where the background part of the data folder [dir] listens: a socket file in it, or, when that path is too long for
/// a socket file (the system allows about 100 bytes), in the user's runtime folder (else the temporary folder), named
/// after the data folder; on Windows a pipe named after the data folder.
String socketPath(Directory dir, Map<String, String> env) {
  if (Platform.isWindows) {
    return '\\\\.\\pipe\\runmyai-cli-${_short(dir.absolute.path.replaceAll('/', r'\').toLowerCase())}';
  }
  final inside = '${dir.absolute.path}/cli.sock';
  if (utf8.encode(inside).length <= 100) return inside;
  final runtime = env['XDG_RUNTIME_DIR'];
  final base = runtime != null && runtime.startsWith('/') ? runtime : '/tmp';
  return '$base/runmyai-${_short(dir.absolute.path)}.sock';
}

String _short(String text) => sha256.convert(utf8.encode(text)).toString().substring(0, 16);

/// One connection, either end: messages in ([messages]) and out ([send]).
class Channel {
  Channel._(Stream<List<int>> input, this._write, this._end, this.path) {
    // The other end may go away at any moment (a terminal closed, a reader that stopped): its errors end this
    // connection, never the program.
    messages = input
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

  factory Channel._socket(Socket socket, [String path = '']) {
    final channel = Channel._(socket.cast<List<int>>(), socket.write, () async {
      try {
        await socket.flush();
      } on Object {
        // gone already
      }
      socket.destroy();
    }, path);
    unawaited(socket.done.then<void>((_) {}, onError: (Object _) => channel._closed = true));
    return channel;
  }

  factory Channel._pipe(PipeEnd pipe, [String path = '']) => Channel._(pipe.input, pipe.write, pipe.close, path);

  final void Function(String text) _write;
  final Future<void> Function() _end;

  /// Where the background part listens (on the connecting end).
  final String path;
  late final Stream<Map<String, Object?>> messages;
  var _closed = false;

  /// Connects to the background part at [path]; null when it does not run.
  static Future<Channel?> connect(String path) async {
    if (Platform.isWindows) {
      final pipe = await PipeEnd.connect(path);
      return pipe == null ? null : Channel._pipe(pipe, path);
    }
    try {
      return Channel._socket(await Socket.connect(InternetAddress(path, type: InternetAddressType.unix), 0), path);
    } on SocketException {
      return null;
    }
  }

  void send(Map<String, Object?> message) {
    if (_closed) return;
    try {
      _write('${jsonEncode(message)}\n');
    } on Object {
      _closed = true; // the other end is gone
    }
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await _end();
  }
}

/// The background part's side: the commands that connect, until it is closed.
class ChannelListener {
  ChannelListener._(this.connections, this.close);

  final Stream<Channel> connections;
  final Future<void> Function() close;
}

/// Listens at [path], only this user may use it: a socket file left by a background part that ended without removing it
/// is replaced (a pipe goes away with its program).
Future<ChannelListener> listenAt(String path) async {
  if (Platform.isWindows) {
    final pipe = PipeListener.bind(path);
    if (pipe == null) throw StateError('another background part runs');
    return ChannelListener._(pipe.connections.map(Channel._pipe), pipe.close);
  }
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
  return ChannelListener._(server.map(Channel._socket), () async {
    await server.close();
    try {
      file.deleteSync();
    } on FileSystemException {
      // gone already
    }
  });
}
