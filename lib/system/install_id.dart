import 'dart:io';
import 'dart:math';

/// The random name of this PC's install, made once and kept in the app's data folder [dir]: tied to nothing else.
String installIdIn(Directory dir) {
  final file = File('${dir.path}${Platform.pathSeparator}install-id');
  try {
    final kept = file.readAsStringSync().trim();
    if (RegExp(r'^[0-9a-f]{32}$').hasMatch(kept)) return kept;
  } on FileSystemException {
    // (None yet.)
  }
  final random = Random.secure();
  final id = [for (var i = 0; i < 16; i++) random.nextInt(256).toRadixString(16).padLeft(2, '0')].join();
  file.writeAsStringSync(id);
  return id;
}
