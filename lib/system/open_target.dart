import 'dart:io';

import 'open_url.dart';

/// What opening a target (a link tap, a path in a message) should do. The harness `open` tool
/// keeps the same could-run list (its `couldRunFile`); one rule, written once per language.
enum OpenTargetKind { missing, website, localWeb, folder, file, programFile, reveal }

/// Extensions whose files could run something when opened, per platform: Chromium's dangerous
/// download types (components/safe_browsing/content/resources/download_file_types.asciipb
/// @ c5d0c57a9a309f02995fd5674e8d3f6666a42d7d — the entries with danger_level DANGEROUS or
/// ALLOW_ON_USER_GESTURE for the platform, platform-less settings applying everywhere), plus
/// PATHEXT at run time on Windows. The harness open tool keeps the same lists.
const chromiumProgramExtensions = <String, List<String>>{
  'windows': [
    'accda', 'accdb', 'accde', 'accdr', 'ad', 'ade',
    'adp', 'app', 'application', 'appref-ms', 'appx', 'appxbundle',
    'asp', 'asx', 'bas', 'bash', 'bat', 'bgi',
    'cer', 'cfg', 'chi', 'chm', 'class', 'cmd',
    'com', 'cpi', 'cpl', 'crt', 'crx', 'csh',
    'der', 'diagcab', 'diagcfg', 'diagpkg', 'dll', 'drv',
    'efi', 'eml', 'exe', 'fon', 'fxp', 'gadget',
    'grp', 'hlp', 'hta', 'htt', 'img', 'inf',
    'ini', 'ins', 'inx', 'iqy', 'isp', 'isu',
    'jar', 'jnlp', 'job', 'js', 'jse', 'ksh',
    'library-ms', 'lnk', 'local', 'mad', 'maf', 'mag',
    'mam', 'manifest', 'maq', 'mar', 'mas', 'mat',
    'mau', 'mav', 'maw', 'mda', 'mdb', 'mde',
    'mdt', 'mdw', 'mdz', 'mht', 'mhtml', 'mmc',
    'mof', 'msc', 'msg', 'msh', 'msh1', 'msh1xml',
    'msh2', 'msh2xml', 'mshxml', 'msi', 'msix', 'msixbundle',
    'msp', 'mst', 'ocx', 'ops', 'oxt', 'paf',
    'partial', 'pcd', 'pif', 'pl', 'plg', 'prf',
    'prg', 'ps1', 'ps1xml', 'ps2', 'ps2xml', 'psc1',
    'psc2', 'psm1', 'pst', 'py', 'pyc', 'pyd',
    'pyo', 'pyw', 'pyz', 'pyzw', 'rb', 'reg',
    'rels', 'rgs', 'scf', 'scr', 'sct', 'search-ms',
    'settingcontent-ms', 'sh', 'shar', 'shb', 'shs', 'slk',
    'spl', 'swf', 'sys', 'tcsh', 'u3p', 'url',
    'vb', 'vbe', 'vbs', 'vbscript', 'vdx', 'vsd',
    'vsdm', 'vsdx', 'vsmacros', 'vss', 'vssm', 'vssx',
    'vst', 'vstm', 'vstx', 'vsw', 'vsx', 'vtx',
    'website', 'ws', 'wsc', 'wsf', 'wsh', 'xbap',
    'xll', 'xml', 'xnk', 'xrm-ms', 'xsd', 'xsl',
  ],
  'macos': [
    'action', 'applescript', 'as', 'atloc', 'bash', 'caction',
    'cdr', 'class', 'command', 'configprofile', 'cpgz', 'crx',
    'csh', 'dart', 'dc42', 'definition', 'diskcopy42', 'dmg',
    'dmgpart', 'dvdr', 'dylib', 'efi', 'fileloc', 'ftploc',
    'img', 'imgpart', 'inetloc', 'internetconnect', 'jar', 'jnlp',
    'ksh', 'mobileconfig', 'mpkg', 'ndif', 'networkconnect', 'osas',
    'osax', 'oxt', 'pax', 'pkg', 'pl', 'py',
    'pyc', 'pyd', 'pyo', 'pyw', 'pyz', 'pyzw',
    'rb', 'scpt', 'scptd', 'seplugin', 'service', 'sh',
    'shar', 'smi', 'sparsebundle', 'sparseimage', 'spl', 'swf',
    'tcsh', 'toast', 'udif', 'webloc', 'wflow', 'workflow',
    'xip',
  ],
  // (plus the Wine-handled bat/exe/lnk/msi: on Linux they run under Wine, so their folder opens)
  'linux': [
    'apk', 'bash', 'bat', 'class', 'crx', 'csh', 'deb',
    'desktop', 'efi', 'exe', 'jar', 'jnlp', 'ksh', 'lnk', 'msi', 'out',
    'oxt', 'pet', 'pkg', 'pl', 'pup', 'py',
    'pyc', 'pyd', 'pyo', 'pyw', 'pyz', 'pyzw',
    'rb', 'rpm', 'run', 'sh', 'shar', 'slp',
    'spl', 'swf', 'tcsh',
  ],
  'android': [
    'apk', 'bash', 'class', 'crx', 'csh', 'dex',
    'dng', 'jar', 'jnlp', 'ksh', 'oxt', 'sh',
    'shar', 'spl', 'swf', 'tcsh',
  ],
  'chromeos': [
    'apk', 'bash', 'class', 'crx', 'csh', 'dex',
    'jar', 'jnlp', 'ksh', 'oxt', 'sh', 'shar',
    'spl', 'swf', 'tcsh',
  ],
};

String _platformKey(String platform) => switch (platform) {
      'win32' || 'windows' => 'windows',
      'darwin' || 'macos' => 'macos',
      'android' => 'android',
      'chromeos' => 'chromeos',
      _ => 'linux',
    };

/// The program extensions for [platform] (PATHEXT merged in on Windows), without dots, lowercased.
Set<String> programExtensionsFor(String platform, {String? pathext}) {
  final key = _platformKey(platform);
  final out = {...chromiumProgramExtensions[key]!};
  if (key == 'windows') {
    for (final part in (pathext ?? '').split(';')) {
      var ext = part.trim().toLowerCase();
      if (ext.startsWith('.')) ext = ext.substring(1);
      if (ext.isNotEmpty) out.add(ext);
    }
  }
  return out;
}

/// Whether the existing file [path] could run something when opened: a program extension for
/// the platform, any executable bit (not on Windows, where mode bits say nothing), or a shebang.
bool couldRunFile(String path, {String? platform, String? pathext}) {
  FileStat stat;
  try {
    stat = FileStat.statSync(path);
  } catch (_) {
    return false;
  }
  if (stat.type != FileSystemEntityType.file) return false;
  final plat = platform ?? Platform.operatingSystem;
  final base = path.substring(path.lastIndexOf(RegExp(r'[/\\]')) + 1).toLowerCase();
  final dot = base.lastIndexOf('.');
  final ext = dot < 0 ? '' : base.substring(dot + 1);
  if (ext.isNotEmpty && programExtensionsFor(plat, pathext: pathext).contains(ext)) return true;
  if (_platformKey(plat) != 'windows' && stat.mode & 0x49 != 0) return true; // any executable bit (0o111)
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
({OpenTargetKind kind, String path}) classifyOpenTarget(String target, {String? cwd, String? platform, String? pathext}) {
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
      // A query or fragment must not hide the file (toFilePath rejects them), and a host or
      // other oddity must never throw on a tap: unclassifiable means missing.
      try {
        final clean = Uri(scheme: 'file', host: uri.host, path: uri.path);
        return _classifyPath(clean.toFilePath(), trimmed, platform: platform, pathext: pathext);
      } catch (_) {
        return (kind: OpenTargetKind.missing, path: trimmed);
      }
    }
    if (uri != null && uri.hasScheme && trimmed.contains('://')) {
      return (kind: OpenTargetKind.website, path: trimmed);
    }
  }
  return _classifyPath(trimmed, trimmed, cwd: cwd, platform: platform, pathext: pathext);
}

({OpenTargetKind kind, String path}) _classifyPath(String path, String shown, {String? cwd, String? platform, String? pathext}) {
  final resolved = _resolve(path, cwd);
  final type = FileSystemEntity.typeSync(resolved);
  if (type == FileSystemEntityType.notFound) return (kind: OpenTargetKind.missing, path: shown);
  if (type == FileSystemEntityType.directory) {
    // A .app bundle is launched by `open` on macOS, not shown: reveal it in Finder instead
    // (other bundles Chromium does not list, .bundle/.framework, open as folders).
    final plat = platform ?? Platform.operatingSystem;
    final base = resolved.substring(resolved.lastIndexOf(RegExp(r'[/\\]')) + 1).toLowerCase();
    if (_platformKey(plat) == 'macos' && base.endsWith('.app')) {
      return (kind: OpenTargetKind.reveal, path: resolved);
    }
    return (kind: OpenTargetKind.folder, path: resolved);
  }
  if (couldRunFile(resolved, platform: platform, pathext: pathext)) return (kind: OpenTargetKind.programFile, path: resolved);
  return (kind: OpenTargetKind.file, path: resolved);
}

String _resolve(String path, String? cwd) {
  final absolute = File(path).isAbsolute ? path : '${cwd ?? Directory.current.path}${Platform.pathSeparator}$path';
  return _normalize(absolute);
}

/// Folds `.` and `..` segments of an absolute path; on Windows with its own separator (`\\server\folder` keeps both
/// of its first ones).
String _normalize(String path) {
  final sep = Platform.isWindows || path.contains('\\') && !path.contains('/') ? '\\' : '/';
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
  if (path.startsWith(r'\\')) return '\\\\$joined';
  return rooted ? '$sep$joined' : joined;
}

/// Checks whether [path] is there (the default checker does it synchronously, but only ever
/// off the build path — see [OpenPathCache]).
typedef PathExistsChecker = Future<bool> Function(String path);

/// A session-long existence cache for the bare paths written in messages: building a message
/// only ever [peek]s (a map lookup from the synchronous answer an earlier check left behind),
/// while [resolve] runs the check later, once per path, off the build path. A tap re-checks
/// anyway (it classifies afresh), so a stale entry can at worst underline a path that has
/// since gone — never open the wrong thing.
class OpenPathCache {
  OpenPathCache([PathExistsChecker? checker]) : _checker = checker ?? _defaultCheck;

  static Future<bool> _defaultCheck(String path) async =>
      FileSystemEntity.typeSync(path) != FileSystemEntityType.notFound;

  final PathExistsChecker _checker;
  final _known = <String, bool>{};
  final _pending = <String, Future<bool>>{};

  /// The synchronous answer for [path] if a check has finished; null while unknown.
  bool? peek(String path) => _known[path];

  /// Checks [path] (once, deferred off the caller's stack), sharing the answer with every
  /// other caller for the same path.
  Future<bool> resolve(String path) {
    final known = _known[path];
    if (known != null) return Future.value(known);
    final pending = _pending[path];
    if (pending != null) return pending;
    final future = Future<bool>.microtask(() => _checker(path)).then((exists) {
      _known[path] = exists;
      _pending.remove(path);
      return exists;
    });
    _pending[path] = future;
    return future;
  }
}

/// The session's shared cache (one per app run; tests inject their own).
final openPathCache = OpenPathCache();

/// Opens [target] the way a tap on it should: web addresses (local or public — the user's own
/// click) in the browser, folders and files with their default program, a program file's
/// folder instead of the file. False when there is nothing to open; never throws.
Future<bool> openTargetForTap(String target, {String? cwd}) async {
  final ({OpenTargetKind kind, String path}) verdict;
  try {
    verdict = classifyOpenTarget(target, cwd: cwd, pathext: Platform.environment['PATHEXT']);
  } catch (_) {
    return false;
  }
  return switch (verdict.kind) {
    OpenTargetKind.missing => false,
    OpenTargetKind.website || OpenTargetKind.localWeb => openUrl(verdict.path),
    OpenTargetKind.folder || OpenTargetKind.file => openPath(verdict.path),
    OpenTargetKind.programFile => openPath(File(verdict.path).parent.path),
    OpenTargetKind.reveal => _revealInFinder(verdict.path),
  };
}

/// Reveals [path] in Finder (`open -R`): a macOS .app bundle must not be launched. Off macOS
/// (where the kind never arises from classification) it falls back to opening the folder.
Future<bool> _revealInFinder(String path) async {
  if (!Platform.isMacOS) return openPath(path);
  try {
    final result = await Process.run('open', ['-R', path]);
    return result.exitCode == 0;
  } catch (_) {
    return false;
  }
}
