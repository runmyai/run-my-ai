import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

// Named pipes for the command line's channel on Windows. Not a Unix socket there: Windows has them too, but its driver
// for them (afunix.sys) can bring the whole system down when a connection ends early.
//
// Everything here returns at once: what a pipe has to read and room to write is asked first, and nothing is read or
// written beyond that. So one timer per pipe is enough, without threads.

final class _SecurityAttributes extends Struct {
  @Uint32()
  external int length;
  external Pointer<Void> descriptor;
  @Int32()
  external int inherit;
}

/// Windows' FILE_PIPE_LOCAL_INFORMATION.
final class _PipeInfo extends Struct {
  @Array(10)
  external Array<Uint32> values;
}

final _k32 = DynamicLibrary.open('kernel32.dll');
final _createPipe = _k32
    .lookupFunction<
      IntPtr Function(Pointer<Utf16>, Uint32, Uint32, Uint32, Uint32, Uint32, Uint32, Pointer<_SecurityAttributes>),
      int Function(Pointer<Utf16>, int, int, int, int, int, int, Pointer<_SecurityAttributes>)
    >('CreateNamedPipeW');
final _createFile = _k32
    .lookupFunction<
      IntPtr Function(Pointer<Utf16>, Uint32, Uint32, Pointer<Void>, Uint32, Uint32, IntPtr),
      int Function(Pointer<Utf16>, int, int, Pointer<Void>, int, int, int)
    >('CreateFileW');
typedef _Move = Int32 Function(IntPtr, Pointer<Uint8>, Uint32, Pointer<Uint32>, Pointer<Void>);
typedef _MoveDart = int Function(int, Pointer<Uint8>, int, Pointer<Uint32>, Pointer<Void>);
final _read = _k32.lookupFunction<_Move, _MoveDart>('ReadFile');
final _write = _k32.lookupFunction<_Move, _MoveDart>('WriteFile');
final _closeHandle = _k32.lookupFunction<Int32 Function(IntPtr), int Function(int)>('CloseHandle');
final _lastError = _k32.lookupFunction<Uint32 Function(), int Function()>('GetLastError');
final _localFree = _k32.lookupFunction<Pointer<Void> Function(Pointer<Void>), Pointer<Void> Function(Pointer<Void>)>(
  'LocalFree',
);
final _queryFile = DynamicLibrary.open('ntdll.dll')
    .lookupFunction<
      Int32 Function(IntPtr, Pointer<Uint64>, Pointer<_PipeInfo>, Uint32, Int32),
      int Function(int, Pointer<Uint64>, Pointer<_PipeInfo>, int, int)
    >('NtQueryInformationFile');
final _descriptorFrom = DynamicLibrary.open('advapi32.dll')
    .lookupFunction<
      Int32 Function(Pointer<Utf16>, Uint32, Pointer<Pointer<Void>>, Pointer<Uint32>),
      int Function(Pointer<Utf16>, int, Pointer<Pointer<Void>>, Pointer<Uint32>)
    >('ConvertStringSecurityDescriptorToSecurityDescriptorW');

enum _State { free, connected, ending, gone }

/// How the pipe is, how many bytes can be read from it, and how many fit in without waiting.
({_State state, int waiting, int room}) _look(int handle) => using((a) {
  const filePipeLocalInformation = 24;
  final info = a<_PipeInfo>();
  if (_queryFile(handle, a<Uint64>(2), info, sizeOf<_PipeInfo>(), filePipeLocalInformation) < 0) {
    return (state: _State.gone, waiting: 0, room: 0);
  }
  final v = info.ref.values;
  final state = switch (v[8]) {
    2 => _State.free,
    3 => _State.connected,
    4 => _State.ending,
    _ => _State.gone,
  };
  return (state: state, waiting: v[5], room: v[7]);
});

/// One end of a connected pipe.
class PipeEnd {
  PipeEnd._(this._handle);

  static const _soon = Duration(milliseconds: 10);
  static const _quiet = Duration(milliseconds: 50);

  int _handle;
  Timer? _timer;
  var _idleRounds = 0;
  var _unsent = BytesBuilder(copy: false);
  final _sent = <Completer<void>>[];
  late final _input = StreamController<List<int>>(onListen: _round);

  /// What the other end sends; ends when it goes away.
  Stream<List<int>> get input => _input.stream;

  /// Connects to the pipe called [name]; null when nobody listens there.
  static Future<PipeEnd?> connect(String name) async {
    const readWrite = 0xC0000000, openExisting = 3, fileNotFound = 2;
    const mayNotActAsUs = 0x00100000 | 0x00010000; // SECURITY_SQOS_PRESENT | SECURITY_IDENTIFICATION
    // The listener makes the next free end a moment after one is taken: worth another try.
    for (var i = 0; i < 100; i++) {
      final (handle, error) = using((a) {
        final h = _createFile(name.toNativeUtf16(allocator: a), readWrite, 0, nullptr, openExisting, mayNotActAsUs, 0);
        return (h, h == -1 ? _lastError() : 0);
      });
      if (handle != -1) return PipeEnd._(handle);
      if (error == fileNotFound) return null;
      await Future<void>.delayed(_soon);
    }
    return null;
  }

  void write(String text) {
    if (_handle == 0) return;
    _unsent.add(utf8.encode(text));
    _round();
  }

  /// Ends the connection once what was written is on its way (at most [patience]: the other end may not read any more).
  Future<void> close({Duration patience = const Duration(seconds: 2)}) async {
    if (_handle != 0 && _unsent.isNotEmpty) {
      final sent = Completer<void>();
      _sent.add(sent);
      await sent.future.timeout(patience, onTimeout: () {});
    }
    _end();
  }

  void _end() {
    _timer?.cancel();
    if (_handle == 0) return;
    _closeHandle(_handle);
    _handle = 0;
    _unsent.clear();
    _wasSent();
    unawaited(_input.close());
  }

  void _wasSent() {
    for (final s in _sent) {
      s.complete();
    }
    _sent.clear();
  }

  /// Moves what can move now, and comes back for the rest.
  void _round() {
    _timer?.cancel();
    if (_handle == 0) return;
    final now = _look(_handle);
    if (now.state == _State.gone) return _end();
    var moved = false;
    if (now.waiting > 0 && _input.hasListener) {
      final bytes = _take(now.waiting);
      if (bytes == null) return _end();
      _input.add(bytes);
      moved = true;
    } else if (now.state == _State.ending && now.waiting == 0) {
      return _end();
    }
    if (_unsent.isNotEmpty && now.state == _State.connected && now.room > 0) {
      if (!_give(now.room)) return _end();
      moved = true;
    }
    _idleRounds = moved ? 0 : _idleRounds + 1;
    _timer = Timer(_unsent.isNotEmpty || _idleRounds < 100 ? _soon : _quiet, _round);
  }

  Uint8List? _take(int count) => using((a) {
    final buffer = a<Uint8>(count), got = a<Uint32>();
    if (_read(_handle, buffer, count, got, nullptr) == 0) return null;
    return Uint8List.fromList(buffer.asTypedList(got.value));
  });

  bool _give(int room) => using((a) {
    final all = _unsent.takeBytes();
    final count = all.length < room ? all.length : room;
    final buffer = a<Uint8>(count), got = a<Uint32>();
    buffer.asTypedList(count).setAll(0, Uint8List.sublistView(all, 0, count));
    if (_write(_handle, buffer, count, got, nullptr) == 0) return false;
    _unsent = BytesBuilder(copy: false);
    if (got.value < all.length) {
      _unsent.add(Uint8List.sublistView(all, got.value));
    } else {
      _wasSent();
    }
    return true;
  });
}

/// Listens on a named pipe only this user can open, and never over the network. One free end always waits.
class PipeListener {
  PipeListener._(this._name, this._free);

  final String _name;
  int _free;
  Timer? _timer;
  late final _connections = StreamController<PipeEnd>(onListen: _round);

  Stream<PipeEnd> get connections => _connections.stream;

  /// Null when a program already listens there.
  static PipeListener? bind(String name) {
    final end = _newEnd(name, first: true);
    return end == -1 ? null : PipeListener._(name, end);
  }

  static int _newEnd(String name, {bool first = false}) => using((a) {
    const bothWays = 3, firstOnly = 0x00080000, noNetwork = 8, anyNumber = 255, buffer = 1 << 16;
    final descriptor = a<Pointer<Void>>();
    // (full use for its owner and the system, nothing for anybody else)
    if (_descriptorFrom('D:P(A;;GA;;;OW)(A;;GA;;;SY)'.toNativeUtf16(allocator: a), 1, descriptor, nullptr) == 0) {
      return -1;
    }
    final security = a<_SecurityAttributes>();
    security.ref
      ..length = sizeOf<_SecurityAttributes>()
      ..descriptor = descriptor.value
      ..inherit = 0;
    try {
      final mode = bothWays | (first ? firstOnly : 0);
      return _createPipe(name.toNativeUtf16(allocator: a), mode, noNetwork, anyNumber, buffer, buffer, 0, security);
    } finally {
      _localFree(descriptor.value);
    }
  });

  void _round() {
    if (_connections.isClosed) return;
    if (_free == -1) {
      _free = _newEnd(_name);
    } else if (_look(_free).state != _State.free) {
      // Somebody came (and may be gone again: the connection then ends by itself).
      final taken = _free;
      _free = _newEnd(_name);
      _connections.add(PipeEnd._(taken));
    }
    _timer = Timer(PipeEnd._quiet, _round);
  }

  Future<void> close() async {
    _timer?.cancel();
    if (_free != -1) _closeHandle(_free);
    _free = -1;
    unawaited(_connections.close());
  }
}
