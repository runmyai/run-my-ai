import 'dart:convert';
import 'dart:io';

/// Lists files for the message box's `@` completion: streams paths relative to their folder,
/// at most [cap] across all [folders] (the process is stopped there, so a huge repo cannot
/// flood the box). A ripgrep that cannot run just yields nothing.
typedef AtFileLister = Stream<String> Function(List<String> folders);

Stream<String> streamRgFiles(String ripgrep, List<String> folders, {int cap = 20000}) async* {
  var count = 0;
  for (final folder in folders) {
    if (count >= cap) return;
    Process process;
    try {
      process = await Process.start(ripgrep, ['--files', '--', folder]);
    } catch (_) {
      return;
    }
    // Drain stderr so a chatty ripgrep cannot block on a full pipe.
    process.stderr.listen((_) {});
    final lines = process.stdout.transform(utf8.decoder).transform(const LineSplitter());
    await for (final line in lines) {
      final rel = _relativeTo(line, folder);
      if (rel.isEmpty) continue;
      yield rel;
      if (++count >= cap) {
        process.kill();
        break;
      }
    }
    await process.exitCode;
  }
}

/// [line] made relative to [folder] when ripgrep printed it with the folder as prefix.
String _relativeTo(String line, String folder) {
  final prefix = folder.endsWith('/') || folder.endsWith('\\') ? folder : '$folder/';
  return line.startsWith(prefix) ? line.substring(prefix.length) : line;
}
