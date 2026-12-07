import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// A [Socket] over a [RawSocket] its maker still holds. Dart's own way from a raw connection to a `Socket` (the https
/// handshake) gives the connection away until the handshake has ended, so one that stalls can never be closed; with
/// this the maker does the handshake on the raw connection itself, under its own time limit, and only then hands the
/// result on as a `Socket`. Reading, writing with back-pressure and half-close behave as Dart's own do.
///
/// [destroy] lets what was already written go out first (an https connection still holds the last encrypted bytes
/// of a reply when its writer is done), but only for [linger]: a peer that takes nothing more would keep the
/// connection open for good otherwise. [onClosed] is called once when the connection has really ended: its maker
/// closes what is underneath and counts it as gone there.
class SocketOver extends Stream<Uint8List> implements Socket {
  SocketOver(this._raw, {this._onClosed, this.linger = const Duration(seconds: 10)}) {
    _raw
      ..readEventsEnabled = false
      ..writeEventsEnabled = false;
    _events = _raw.listen(_event, onError: _error, onDone: _closeIn);
  }

  final RawSocket _raw;
  final Duration linger;
  void Function()? _onClosed;
  late final StreamSubscription<RawSocketEvent> _events;
  late final _writer = _Writer(this);
  late final IOSink _sink = IOSink(_writer);
  var _destroyed = false, _inClosed = false;

  // What is read: handed on as it comes; reading stops while nobody listens or the listener is paused.
  late final _in = StreamController<Uint8List>(
    sync: true,
    onListen: () => _reading(true),
    onPause: () => _reading(false),
    onResume: () => _reading(true),
    onCancel: destroy,
  );

  void _reading(bool on) {
    if (!_destroyed) _raw.readEventsEnabled = on;
  }

  void _event(RawSocketEvent event) {
    switch (event) {
      case RawSocketEvent.read:
        final Uint8List? data;
        try {
          data = _raw.read();
        } on Object catch (e, st) {
          return _error(e, st);
        }
        if (data != null && !_inClosed) _in.add(data);
      case RawSocketEvent.write:
        _writer.writable();
      case RawSocketEvent.readClosed:
        _closeIn();
      case RawSocketEvent.closed:
        break;
    }
  }

  void _closeIn() {
    if (_inClosed) return;
    _inClosed = true;
    _in.close();
  }

  void _error(Object error, [StackTrace? stack]) {
    if (!_inClosed) _in.addError(error, stack);
    _writer.failed(error, stack);
    destroy();
  }

  @override
  StreamSubscription<Uint8List> listen(
    void Function(Uint8List event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => _in.stream.listen(onData, onError: onError, onDone: onDone, cancelOnError: cancelOnError);

  @override
  void destroy() {
    if (_destroyed) return;
    _destroyed = true;
    _writer.stop();
    unawaited(_events.cancel());
    _closeIn();
    void ended() {
      final closed = _onClosed;
      _onClosed = null;
      closed?.call();
    }

    final tooLong = Timer(linger, ended);
    _raw.close().then<void>((_) {}, onError: (_) {}).whenComplete(() {
      tooLong.cancel();
      ended();
    });
  }

  @override
  Encoding get encoding => _sink.encoding;
  @override
  set encoding(Encoding value) => _sink.encoding = value;
  @override
  void add(List<int> data) => _sink.add(data);
  @override
  void addError(Object error, [StackTrace? stackTrace]) => _sink.addError(error, stackTrace);
  @override
  Future<void> addStream(Stream<List<int>> stream) => _sink.addStream(stream);
  @override
  Future<void> flush() => _sink.flush();
  @override
  Future<void> close() => _sink.close();
  @override
  Future<void> get done => _sink.done;
  @override
  void write(Object? object) => _sink.write(object);
  @override
  void writeAll(Iterable<Object?> objects, [String separator = '']) => _sink.writeAll(objects, separator);
  @override
  void writeln([Object? object = '']) => _sink.writeln(object);
  @override
  void writeCharCode(int charCode) => _sink.writeCharCode(charCode);
  @override
  int get port => _raw.port;
  @override
  int get remotePort => _raw.remotePort;
  @override
  InternetAddress get address => _raw.address;
  @override
  InternetAddress get remoteAddress => _raw.remoteAddress;
  @override
  bool setOption(SocketOption option, bool enabled) => _destroyed ? false : _raw.setOption(option, enabled);
  @override
  Uint8List getRawOption(RawSocketOption option) => _raw.getRawOption(option);
  @override
  void setRawOption(RawSocketOption option) => _raw.setRawOption(option);
}

/// Writes what the sink is given to the raw connection: one piece at a time, and while the connection takes no more
/// the source is paused until it does (so memory does not fill when the other side reads slowly).
class _Writer implements StreamConsumer<List<int>> {
  _Writer(this._socket);

  final SocketOver _socket;
  StreamSubscription<List<int>>? _source;
  Completer<void>? _streamDone;
  List<int>? _piece;
  var _offset = 0;
  var _paused = false;

  @override
  Future<void> addStream(Stream<List<int>> stream) {
    if (_socket._destroyed) {
      // Nothing can be written any more: what comes is let go, as Dart's own socket does.
      unawaited(stream.listen(null).cancel());
      return Future.value();
    }
    final done = _streamDone = Completer<void>();
    _source = stream.listen(
      (piece) {
        _piece = piece;
        _offset = 0;
        _write();
      },
      onError: (Object e, StackTrace st) {
        _socket.destroy();
        _end(e, st);
      },
      onDone: _end,
      cancelOnError: true,
    );
    return done.future;
  }

  @override
  Future<void> close() {
    // The writing side is finished: the other side sees the end, reading goes on until it closes too.
    if (!_socket._destroyed) {
      try {
        _socket._raw.shutdown(SocketDirection.send);
      } on Object {
        // closed already
      }
    }
    return Future.value();
  }

  /// The connection takes data again.
  void writable() {
    if (_piece != null) _write();
  }

  void _write() {
    final piece = _piece, source = _source;
    if (piece == null || source == null || _socket._destroyed) return;
    try {
      _offset += _socket._raw.write(piece, _offset, piece.length - _offset);
    } on Object catch (e, st) {
      _socket.destroy();
      return _end(e, st);
    }
    if (_offset < piece.length) {
      if (!_paused) {
        _paused = true;
        source.pause();
      }
      _socket._raw.writeEventsEnabled = true;
    } else {
      _piece = null;
      if (_paused) {
        _paused = false;
        source.resume();
      }
    }
  }

  void _end([Object? error, StackTrace? stack]) {
    final done = _streamDone;
    _streamDone = null;
    _source = null;
    _piece = null;
    _paused = false;
    if (done == null || done.isCompleted) return;
    error == null ? done.complete() : done.completeError(error, stack);
  }

  /// The connection broke while writing.
  void failed(Object error, [StackTrace? stack]) {
    final source = _source;
    _source = null;
    unawaited(source?.cancel());
    _end(error, stack);
  }

  /// The connection was destroyed: what is still to write is dropped.
  void stop() {
    final source = _source;
    _source = null;
    unawaited(source?.cancel());
    _end();
  }
}
