import 'dart:io';

import '../state/feedback.dart' show cleanEngineLog;
import '../system/log.dart' show logLine;

void logSharing(Object e) => logLine('Sharing: $e');

String cutTo(String text, int max) => text.length <= max ? text : text.substring(0, max);

final _quoted = RegExp('"[^"]*"|\'[^\']*\'|`[^`]*`|“[^”]*”');
final _path = RegExp(r'(?:[A-Za-z]:)?(?:[\\/][^\\/\s:()"]+)+[\\/]?|~[\\/][^\s:()"]+');
final _frame = RegExp(r'^\s*(?:#\d+\s|at\s)');

/// An error's text without anything of the user's: only its first line, what stands in quotes left out, a path cut to
/// "…". (Error texts quote what they were given: a file's name, a piece of a chat.)
String cleanText(String text) {
  final first = text.trimLeft().split('\n').first;
  return cutTo(first.replaceAll(_quoted, '"…"').replaceAll(_path, '…').trim(), 300);
}

/// The log that goes with a crash. The engine's: its own lines that never hold chat text ([cleanEngineLog]). Anything
/// else: only the lines of a call stack, each path cut to its file's name.
String cleanLog(String part, List<String> lines) {
  if (part == 'engine' || part == 'load') {
    final env = Platform.environment;
    return cleanEngineLog(lines, max: 60000, home: env['HOME'] ?? env['USERPROFILE'], user: env['USER'] ?? env['USERNAME']);
  }
  final kept = [
    for (final l in lines.expand((l) => l.split('\n')))
      if (_frame.hasMatch(l))
        l.replaceAllMapped(RegExp(r'(?:file://|package:)?[^\s()]*[\\/]([^\\/\s()]+)'), (m) => m[1]!).trimRight(),
  ];
  return cutTo(kept.take(60).join('\n'), 60000);
}
