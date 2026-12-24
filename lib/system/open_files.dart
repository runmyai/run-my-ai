import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:ffi/ffi.dart';

import 'win32_processes.dart';

/// A file another program has open, and that program's name.
typedef OpenFile = ({String name, String program});

/// The first file under [folder] that a program other than this app (and what it started) has open; null when there
/// is none, or when the system can't say. A program that read a file and let go of it is not seen.
Future<OpenFile?> openFileUnder(String folder, {bool Function(int pid)? ours}) {
  if (Platform.isLinux) return Isolate.run(() => _openOnLinux(folder, ours ?? _startedByUs));
  if (Platform.isWindows) return Isolate.run(() => _openOnWindows(folder, ours));
  return Future.value();
}

String _nameOf(String path) => path.split(Platform.pathSeparator).last;

String? _read(String path) {
  try {
    return File(path).readAsStringSync();
  } on FileSystemException {
    return null;
  }
}

/// This app, a program it started (its harness and helper among them), or a background task's program, which may
/// have cut itself loose: the helper runs each task in a group of its own.
bool _startedByUs(int other) {
  if (_read('/proc/$other/cgroup')?.contains('/job-') ?? false) return true;
  for (int? at = other, steps = 0; at != null && at > 1 && steps! < 64; steps = steps + 1) {
    if (at == pid) return true;
    final parent = RegExp(r'^PPid:\s*(\d+)', multiLine: true).firstMatch(_read('/proc/$at/status') ?? '');
    at = parent == null ? null : int.parse(parent[1]!);
  }
  return false;
}

OpenFile? _openOnLinux(String folder, bool Function(int pid) ours) {
  final String root;
  try {
    root = '${Directory(folder).resolveSymbolicLinksSync()}/';
  } on FileSystemException {
    return null;
  }
  for (final process in Directory('/proc').listSync(followLinks: false)) {
    final other = int.tryParse(_nameOf(process.path));
    if (other == null) continue;
    final List<FileSystemEntity> open;
    try {
      open = Directory('${process.path}/fd').listSync(followLinks: false);
    } on FileSystemException {
      continue; // (another user's program, or it has just ended)
    }
    for (final fd in open) {
      final String target;
      try {
        target = Link(fd.path).targetSync();
      } on FileSystemException {
        continue;
      }
      if (!target.startsWith(root) || !File(target).existsSync() || ours(other)) continue;
      return (name: _nameOf(target), program: (_read('/proc/$other/comm') ?? '').trim());
    }
  }
  return null;
}

/// Asks Windows' Restart Manager, which knows the programs that have a file open.
OpenFile? _openOnWindows(String folder, bool Function(int pid)? asked) {
  final List<String> files;
  try {
    files = [
      for (final e in Directory(folder).listSync(recursive: true, followLinks: false))
        if (e is File) e.path,
    ];
  } on FileSystemException {
    return null;
  }
  final processes = asked == null ? win32Processes() : const <int, int>{};
  final ours = asked ?? (int other) => startedBy(other, pid, processes);
  try {
    final manager = _RestartManager();
    // Many files at once, then halves of the hit, down to the one file.
    for (var from = 0; from < files.length; from += 500) {
      var part = files.sublist(from, from + 500 < files.length ? from + 500 : files.length);
      var program = manager.programUsing(part, ours);
      if (program == null) continue;
      while (part.length > 1) {
        final half = part.sublist(0, part.length ~/ 2);
        final inHalf = manager.programUsing(half, ours);
        part = inHalf == null ? part.sublist(part.length ~/ 2) : half;
        program = inHalf ?? program;
      }
      return (name: _nameOf(part.single), program: program!);
    }
  } on ArgumentError {
    // (No Restart Manager: the move itself says when a file is in use.)
  }
  return null;
}

class _RestartManager {
  final _lib = DynamicLibrary.open('rstrtmgr.dll');

  late final _start = _lib.lookupFunction<Uint32 Function(Pointer<Uint32>, Uint32, Pointer<Utf16>),
      int Function(Pointer<Uint32>, int, Pointer<Utf16>)>('RmStartSession');
  late final _register = _lib.lookupFunction<
      Uint32 Function(Uint32, Uint32, Pointer<Pointer<Utf16>>, Uint32, Pointer<Void>, Uint32, Pointer<Void>),
      int Function(int, int, Pointer<Pointer<Utf16>>, int, Pointer<Void>, int, Pointer<Void>)>('RmRegisterResources');
  late final _list = _lib.lookupFunction<
      Uint32 Function(Uint32, Pointer<Uint32>, Pointer<Uint32>, Pointer<Uint8>, Pointer<Uint32>),
      int Function(int, Pointer<Uint32>, Pointer<Uint32>, Pointer<Uint8>, Pointer<Uint32>)>('RmGetList');
  late final _end = _lib.lookupFunction<Uint32 Function(Uint32), int Function(int)>('RmEndSession');

  // One entry of the answer: the process id (4 bytes) and its start time (8), its name (256 UTF-16 units), then
  // the service name and four numbers.
  static const _entrySize = 668, _nameAt = 12, _entries = 16;

  /// The name of a program that has one of [files] open, not counting [ours].
  String? programUsing(List<String> files, bool Function(int pid) ours) => using((arena) {
        final session = arena<Uint32>();
        if (_start(session, 0, arena<Uint16>(33).cast()) != 0) return null;
        try {
          final names = arena<Pointer<Utf16>>(files.length);
          for (final (i, file) in files.indexed) {
            names[i] = file.toNativeUtf16(allocator: arena);
          }
          if (_register(session.value, files.length, names, 0, nullptr, 0, nullptr) != 0) return null;
          final needed = arena<Uint32>(), count = arena<Uint32>()..value = _entries, reasons = arena<Uint32>();
          final found = arena<Uint8>(_entrySize * _entries);
          final answer = _list(session.value, needed, count, found, reasons);
          if (answer != 0 && answer != 234) return null; // (234: more programs than asked for)
          for (var i = 0; i < count.value && i < _entries; i++) {
            final entry = found + i * _entrySize;
            if (ours(entry.cast<Uint32>().value)) continue;
            return (entry + _nameAt).cast<Utf16>().toDartString();
          }
          return null;
        } finally {
          _end(session.value);
        }
      });
}
