import 'dart:io';

import 'open_url.dart';

/// What opening a target (a link tap, a path in a message) should do. The harness `open` tool
/// keeps the same could-run list (its `couldRunFile`); one rule, written once per language.
enum OpenTargetKind { missing, website, localWeb, folder, file, programFile }

/// Extensions whose files could run something when opened (checked case-insensitively).
const programExtensions = ['.desktop', '.exe', '.bat', '.cmd', '.ps1', '.msi', '.app', '.sh', '.appimage'];

/// Whether the existing file [path] could run something when opened: a program extension, any
/// executable bit, or a shebang.
bool couldRunFile(String path) {
  FileStat stat;
  try {
    stat = FileStat.statSync(path);
  } catch (_) {
    return false;
  }
  if (stat.type != FileSystemEntityType.file) return false;
  final lower = path.toLowerCase();
  if (programExtensions.any(lower.endsWith)) return true;
  if (stat.mode & 0x49 != 0) return true; // any executable bit (0o111)
  try {
    final raf = File(path).openSync();
    final bytes = raf.readSync(2);
    raf.closeSync();
    return bytes.length >= 2 && bytes[0] == 0x23 && bytes[1] == 0x21; // '#!'
  } catch (_) {
    return false;
  }
}

const _localHosts = {'localhost', '127.0.0.1', '::1'};

/// Classifies [target] (a path resolved against [cwd] when relative) for opening: a local web
/// address, any other website, a folder, a file, a program file (its folder opens instead),
/// or missing ([path] then holds the target as given).
({OpenTargetKind kind, String path}) classifyOpenTarget(String target, {String? cwd}) {
  final trimmed = target.trim();
  if (trimmed.isEmpty) return (kind: OpenTargetKind.missing, path: trimmed);
  // A Windows drive path is a path however it looks to a URI parser.
  if (!RegExp(r'^[a-zA-Z]:[\\/]').hasMatch(trimmed)) {
    final uri = Uri.tryParse(trimmed);
    if (uri != null && uri.hasScheme && (uri.scheme == 'http' || uri.scheme == 'https')) {
      return _localHosts.contains(uri.host)
          ? (kind: OpenTargetKind.localWeb, path: trimmed)
          : (kind: OpenTargetKind.website, path: trimmed);
    }
    if (uri != null && uri.scheme == 'file') {
      return _classifyPath(uri.toFilePath(), trimmed);
    }
    if (uri != null && uri.hasScheme && trimmed.contains('://')) {
      return (kind: OpenTargetKind.website, path: trimmed);
    }
  }
  return _classifyPath(trimmed, trimmed, cwd: cwd);
}

({OpenTargetKind kind, String path}) _classifyPath(String path, String shown, {String? cwd}) {
  final resolved = _resolve(path, cwd);
  final type = FileSystemEntity.typeSync(resolved);
  if (type == FileSystemEntityType.notFound) return (kind: OpenTargetKind.missing, path: shown);
  if (type == FileSystemEntityType.directory) return (kind: OpenTargetKind.folder, path: resolved);
  if (couldRunFile(resolved)) return (kind: OpenTargetKind.programFile, path: resolved);
  return (kind: OpenTargetKind.file, path: resolved);
}

String _resolve(String path, String? cwd) {
  final absolute = File(path).isAbsolute ? path : '${cwd ?? Directory.current.path}${Platform.pathSeparator}$path';
  return _normalize(absolute);
}

/// Folds `.` and `..` segments of an absolute path (either separator kept as written).
String _normalize(String path) {
  final sep = path.contains('\\') && !path.contains('/') ? '\\' : '/';
  var rest = path.replaceAll('\\', '/');
  var drive = '';
  if (rest.length > 2 && rest[1] == ':') {
    drive = rest.substring(0, 2);
    rest = rest.substring(2);
  }
  final rooted = drive.isNotEmpty || rest.startsWith('/');
  final parts = <String>[];
  for (final seg in rest.split('/')) {
    if (seg.isEmpty || seg == '.') continue;
    if (seg == '..') {
      if (parts.isNotEmpty) parts.removeLast();
    } else {
      parts.add(seg);
    }
  }
  final joined = parts.join(sep);
  if (drive.isNotEmpty) return '$drive$sep$joined';
  return rooted ? '$sep$joined' : joined;
}

/// Opens [target] the way a tap on it should: web addresses (local or public — the user's own
/// click) in the browser, folders and files with their default program, a program file's
/// folder instead of the file. False when there is nothing to open; never throws.
Future<bool> openTargetForTap(String target) async {
  final verdict = classifyOpenTarget(target);
  return switch (verdict.kind) {
    OpenTargetKind.missing => false,
    OpenTargetKind.website || OpenTargetKind.localWeb => openUrl(verdict.path),
    OpenTargetKind.folder || OpenTargetKind.file => openPath(verdict.path),
    OpenTargetKind.programFile => openPath(File(verdict.path).parent.path),
  };
}
