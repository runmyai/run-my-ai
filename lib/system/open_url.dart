import 'dart:io';

/// Opens [url] in the computer's default browser. Returns whether the system's opener accepted it; it never throws
/// (a computer with no opener installed just gets false). Only web addresses are opened.
Future<bool> openUrl(String url) async {
  final uri = Uri.tryParse(url);
  if (uri == null || (uri.scheme != 'https' && uri.scheme != 'http')) return false;
  return _open(url);
}

/// Opens the file or folder at [path] with the computer's default program for it (a folder in
/// the file manager). Returns whether the opener accepted it; it never throws. A path that is
/// not there is not opened.
Future<bool> openPath(String path) async {
  if (FileSystemEntity.typeSync(path) == FileSystemEntityType.notFound) return false;
  return _open(path);
}

Future<bool> _open(String target) async {
  final (program, arguments) = switch (Platform.operatingSystem) {
    'windows' => ('rundll32', ['url.dll,FileProtocolHandler', target]),
    'macos' => ('open', [target]),
    _ => ('xdg-open', [target]),
  };
  try {
    final result = await Process.run(program, arguments);
    return result.exitCode == 0;
  } on Object catch (_) {
    return false;
  }
}
