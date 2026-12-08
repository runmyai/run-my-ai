import 'dart:convert';
import 'dart:io';

/// Who holds the data folder: only one of the window app and the command-line program runs at a time, since both use
/// the same models, keys and engine.
enum Holder { app, cli }

/// The claim on the app's data folder: an exclusive lock on a file in it, which the system lets go when the process
/// ends however it ends (no claim is left behind by a crash), and a note of who holds it.
class DataLock {
  DataLock._(this._file, this._note);

  final RandomAccessFile _file;
  final File _note;

  /// The window app's claim, held from its start until it closes or starts itself again ([releaseApp]). Dart closes
  /// a file nothing refers to any more, which would let the lock go: the claim is kept here, and given up explicitly.
  static DataLock? app;

  /// Gives up the window app's claim: at its close, and before it starts a new copy of itself.
  static void releaseApp() {
    app?.release();
    app = null;
  }

  static File _lockFile(Directory dir) => File('${dir.path}${Platform.pathSeparator}running.lock');
  static File _noteFile(Directory dir) => File('${dir.path}${Platform.pathSeparator}running.json');

  /// Takes the claim for [holder]; null when another process holds it.
  static DataLock? take(Directory dir, Holder holder) {
    dir.createSync(recursive: true);
    final file = _lockFile(dir).openSync(mode: FileMode.append);
    try {
      file.lockSync(FileLock.exclusive);
    } on FileSystemException {
      file.closeSync();
      return null;
    }
    final note = _noteFile(dir)..writeAsStringSync(jsonEncode({'holder': holder.name, 'pid': pid}));
    return DataLock._(file, note);
  }

  /// Who holds the claim now; null when nobody does. (Within this process a held claim reads as free: only other
  /// processes are seen.)
  static Holder? holder(Directory dir) {
    final lock = _lockFile(dir);
    if (!lock.existsSync()) return null;
    final file = lock.openSync(mode: FileMode.append);
    try {
      file.lockSync(FileLock.exclusive);
      file.unlockSync();
      return null;
    } on FileSystemException {
      try {
        final note = jsonDecode(_noteFile(dir).readAsStringSync());
        return Holder.values.asNameMap()[note is Map ? note['holder'] : null] ?? Holder.app;
      } on Object {
        return Holder.app;
      }
    } finally {
      file.closeSync();
    }
  }

  void release() {
    try {
      _note.deleteSync();
    } on FileSystemException {
      // gone already
    }
    _file.closeSync(); // closing lets the lock go
  }
}
