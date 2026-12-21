import 'dart:convert';
import 'dart:io';

/// Lists files for the message box's `@` completion: streams absolute paths (each pick keeps
/// the folder it belongs to — a relative path would resolve against the main folder at send),
/// at most [cap] across all [folders] (the process is stopped there, so a huge
/// repo cannot flood the box). A ripgrep that cannot run just yields nothing.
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
      if (line.isEmpty) continue;
      yield line;
      if (++count >= cap) {
        process.kill();
        break;
      }
    }
    await process.exitCode;
  }
}
