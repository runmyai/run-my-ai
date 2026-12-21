// Text and folder analysis for skills: referenced skills, repo files outside the
// skill folder, Node packages, keys, install lines and OS compatibility. The
// harness mirrors the need detection on its side; this side drives installs and
// needs automation.
import 'dart:convert';
import 'dart:io';

/// Repo-relative paths copied beside a skill under `_repo/`.
class RepoFileMapping {
  const RepoFileMapping({required this.from, required this.path});

  final String from;
  final String path;

  Map<String, Object?> toJson() => {'from': from, 'path': path};
}

/// One admin-only install line (shown as missing, never run).
class AdminInstallLine {
  const AdminInstallLine({required this.programs, required this.line});

  final List<String> programs;
  final String line;
}

enum SkillInstallKind { npm, pip, uvTool, curlSh, admin }

/// One recognized install line in a SKILL.md body.
class SkillInstallLine {
  const SkillInstallLine({
    required this.kind,
    required this.line,
    this.packages = const [],
    this.programs = const [],
  });

  final SkillInstallKind kind;
  final String line;
  final List<String> packages;
  final List<String> programs;
}

/// One Node package need: display name and npm install spec.
class NodePackageNeed {
  const NodePackageNeed({required this.name, required this.package});

  final String name;
  final String package;
}

/// Strip a leading YAML frontmatter block (leaves the body).
String stripSkillFrontmatter(String content) {
  final text = content.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
  if (!text.startsWith('---')) return text;
  final end = text.indexOf('\n---', 3);
  if (end < 0) return text;
  var rest = text.substring(end + 4);
  if (rest.startsWith('\n')) rest = rest.substring(1);
  return rest;
}

/// The `compatibility` frontmatter value (scalar or simple list), or null.
String? skillCompatibilityOf(String content) {
  final text = content.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
  if (!text.startsWith('---')) return null;
  final end = text.indexOf('\n---', 3);
  if (end < 0) return null;
  final lines = text.substring(4, end).split('\n');
  for (var i = 0; i < lines.length; i++) {
    final m = RegExp(r'^compatibility\s*:\s*(.*)$').firstMatch(lines[i]);
    if (m == null) continue;
    final raw = m.group(1)!.trim();
    if (raw.isNotEmpty) {
      if (raw.startsWith('[') && raw.endsWith(']')) {
        return raw.substring(1, raw.length - 1).split(',').map((s) => s.trim().replaceAll(RegExp(r'''^["']|["']$'''), '')).join(' ');
      }
      return raw.replaceAll(RegExp(r'''^["']|["']$'''), '');
    }
    final items = <String>[];
    for (var j = i + 1; j < lines.length; j++) {
      final item = RegExp(r'^\s*-\s*(.+)$').firstMatch(lines[j]);
      if (item == null) {
        if (lines[j].trim().isEmpty) continue;
        break;
      }
      items.add(item.group(1)!.trim().replaceAll(RegExp(r'''^["']|["']$'''), ''));
    }
    return items.isEmpty ? null : items.join(' ');
  }
  return null;
}

const _osTokens = <String, String>{
  'linux': 'linux',
  'macos': 'macos',
  'darwin': 'macos',
  'osx': 'macos',
  'windows': 'windows',
  'win32': 'windows',
};

/// Whether a frontmatter `compatibility` value allows [platform] (`linux`,
/// `macos` or `windows`): hide only when it names recognised OS tokens and
/// none matches; unknown values are accepted.
bool skillCompatibilityAllows(String? value, String platform) {
  if (value == null || value.trim().isEmpty) return true;
  final mentioned = <String>{};
  for (final m in RegExp(r'\b(macos|darwin|osx|windows|win32|linux)\b', caseSensitive: false).allMatches(value)) {
    final os = _osTokens[m.group(1)!.toLowerCase()];
    if (os != null) mentioned.add(os);
  }
  if (mentioned.isEmpty) return true;
  final current = switch (platform.toLowerCase()) {
    'darwin' || 'macos' => 'macos',
    'windows' || 'win32' => 'windows',
    _ => 'linux',
  };
  return mentioned.contains(current);
}

/// Referenced skill names via the Skill-tool/use-the-skill wording.
List<String> detectReferencedSkillNames(String body) {
  final found = <String>[];
  final patterns = [
    RegExp(r'''\bSkill\s+tool\s+(?:with|for|to\s+(?:call|run|invoke|load))\s+[`"']([A-Za-z0-9][A-Za-z0-9_-]*)[`"']''', caseSensitive: false),
    RegExp(r'''\bcall\s+(?:the\s+)?Skill(?:\s+tool)?\s+(?:with|on)\s+[`"']([A-Za-z0-9][A-Za-z0-9_-]*)[`"']''', caseSensitive: false),
    RegExp(r'''\buse\s+(?:the\s+)?[`"']([A-Za-z0-9][A-Za-z0-9_-]*)[`"']\s+skill\b''', caseSensitive: false),
  ];
  for (final re in patterns) {
    for (final m in re.allMatches(body)) {
      final name = m.group(1)!;
      final lower = name.toLowerCase();
      if (lower != 'skill' && lower != 'ability' && !found.contains(name)) found.add(name);
    }
  }
  return found;
}

/// Explicit `../<name>/` relative folders mentioned in the text.
List<String> detectRelativeSkillRefs(String body) {
  final out = <String>[];
  final re = RegExp(r'''(?:^|[\s`"'(\[])((?:\.\./)+[A-Za-z0-9][A-Za-z0-9._-]*)/''');
  for (final m in re.allMatches(body)) {
    final ref = m.group(1)!;
    if (!out.contains(ref)) out.add(ref);
  }
  return out;
}

/// Relative paths starting with `../` that point at files outside the skill folder.
List<String> detectExternalFileRefs(String body) {
  final out = <String>[];
  final re = RegExp(r'''(?:\.\./)+[A-Za-z0-9._~!$&'()*+,;=:@%/-]+''');
  for (final m in re.allMatches(body)) {
    var ref = m.group(0)!;
    ref = ref.replaceAll(RegExp(r'[.,;:!?\]\)]+$'), '');
    if (ref.isEmpty || ref.endsWith('/') || ref.contains('://') || ref.contains('..//')) continue;
    if (ref.split('/').contains('..') == false) continue;
    if (!out.contains(ref)) out.add(ref);
    if (out.length >= 100) break;
  }
  return out;
}

/// Resolve a `../` ref from [baseDir] (a repo-relative folder, '' for root).
/// Returns null when it would escape the collection root or stays inside [baseDir].
String? resolveRepoRelative(String baseDir, String ref) {
  final combined = [...baseDir.split('/').where((s) => s.isNotEmpty), ...ref.replaceAll('\\', '/').split('/')];
  final stack = <String>[];
  for (final raw in combined) {
    final part = raw.trim();
    if (part.isEmpty || part == '.') continue;
    if (part == '..') {
      if (stack.isEmpty) return null;
      stack.removeLast();
      continue;
    }
    if (part.contains(':')) return null;
    stack.add(part);
  }
  if (stack.isEmpty) return null;
  final path = stack.join('/');
  final base = baseDir.replaceAll(RegExp(r'^/+|/+$'), '');
  if (base.isNotEmpty && (path == base || path.startsWith('$base/'))) return null;
  return path;
}

final _nodePackagePattern = RegExp(r'^(?:@[A-Za-z0-9][A-Za-z0-9._-]*/)?[A-Za-z0-9][A-Za-z0-9._-]*$');
final _nodeSpecPattern = RegExp(
  r'^(?:@[A-Za-z0-9][A-Za-z0-9._-]*/)?[A-Za-z0-9][A-Za-z0-9._-]*(?:@[A-Za-z0-9^~<>=*+| -][A-Za-z0-9._^~<>=*+| -]*)?$',
);

bool isValidNodePackageName(String name) =>
    _nodePackagePattern.hasMatch(name) && !name.contains('..') && !name.startsWith('-');

bool isValidNodeSpec(String spec) =>
    _nodeSpecPattern.hasMatch(spec) && !spec.contains('..') && !spec.startsWith('-');

String _nodeSpec(String name, Object? version) {
  if (version is! String) return name;
  final v = version.trim();
  if (v.isEmpty || v == '*' || RegExp(r'^(?:file|link|workspace|git|github|https?|npm):', caseSensitive: false).hasMatch(v)) {
    return name;
  }
  if (!RegExp(r'^[A-Za-z0-9^~<>=*+.\-| ]+$').hasMatch(v)) return name;
  final spec = '$name@$v';
  return isValidNodeSpec(spec) ? spec : name;
}

const _nodeBuiltins = <String>{
  'assert', 'async_hooks', 'buffer', 'child_process', 'cluster', 'console', 'constants', 'crypto', 'dgram',
  'diagnostics_channel', 'dns', 'domain', 'events', 'fs', 'http', 'http2', 'https', 'inspector', 'module', 'net',
  'os', 'path', 'perf_hooks', 'process', 'punycode', 'querystring', 'readline', 'repl', 'stream', 'string_decoder',
  'sys', 'timers', 'tls', 'trace_events', 'tty', 'url', 'util', 'v8', 'vm', 'wasi', 'worker_threads', 'zlib',
};

String? _nodePackageFromSpecifier(String specifier) {
  if (specifier.isEmpty || specifier.startsWith('.') || specifier.startsWith('/') || specifier.startsWith('#') || specifier.startsWith('node:')) {
    return null;
  }
  final parts = specifier.split('/');
  final name = specifier.startsWith('@')
      ? (parts.length >= 2 ? '${parts[0]}/${parts[1]}' : '')
      : parts.first;
  if (name.isEmpty || _nodeBuiltins.contains(name) || !isValidNodePackageName(name)) return null;
  return name;
}

List<String> _nodeImportsOf(String code) {
  final found = <String>{};
  final patterns = [
    RegExp(r'''\brequire\s*\(\s*["']([^"']+)["']\s*\)'''),
    RegExp(r'''\bimport\s+(?:type\s+)?(?:[^"'\n]*?\s+from\s+)?["']([^"']+)["']'''),
    RegExp(r'''\bexport\s+(?:type\s+)?(?:[^"'\n]*?\s+from\s+)["']([^"']+)["']'''),
  ];
  for (final re in patterns) {
    for (final m in re.allMatches(code)) {
      final name = _nodePackageFromSpecifier(m.group(1) ?? '');
      if (name != null) found.add(name);
    }
  }
  return found.toList();
}

/// Node packages a skill's scripts need: package.json dependencies plus
/// require()/import in .js/.mjs/.cjs/.ts files under [folder].
List<NodePackageNeed> detectNodeNeedsInFolder(Directory folder) {
  final byName = <String, NodePackageNeed>{};
  try {
    final file = File('${folder.path}/package.json');
    if (file.existsSync()) {
      final json = jsonDecode(file.readAsStringSync());
      if (json is Map && json['dependencies'] is Map) {
        for (final e in (json['dependencies'] as Map).entries) {
          final name = e.key.toString();
          if (!isValidNodePackageName(name)) continue;
          final spec = _nodeSpec(name, e.value);
          if (isValidNodeSpec(spec)) byName[name] = NodePackageNeed(name: name, package: spec);
        }
      }
    }
  } on Object {
    // Unreadable package.json: script imports still count.
  }
  final files = <File>[];
  void walk(Directory dir, int depth) {
    if (depth > 6) return;
    try {
      for (final e in dir.listSync(followLinks: false)) {
        final name = e.uri.pathSegments.where((s) => s.isNotEmpty).lastOrNull ?? '';
        if (e is Directory) {
          if (name.startsWith('.') || name == 'node_modules') continue;
          walk(e, depth + 1);
        } else if (e is File && RegExp(r'\.(?:js|mjs|cjs|ts)$').hasMatch(name)) {
          files.add(e);
        }
      }
    } on Object {
      // Skip unreadable folders.
    }
  }
  walk(folder, 0);
  for (final file in files) {
    try {
      for (final name in _nodeImportsOf(file.readAsStringSync())) {
        byName.putIfAbsent(name, () => NodePackageNeed(name: name, package: name));
      }
    } on Object {
      // Skip unreadable scripts.
    }
  }
  return byName.values.toList();
}

const _keyIgnore = <String>{
  'PATH', 'HOME', 'USER', 'LOGNAME', 'SHELL', 'PWD', 'OLDPWD', 'TMPDIR', 'TMP', 'TEMP', 'LANG', 'LC_ALL',
  'LC_CTYPE', 'TERM', 'NODE_ENV', 'PYTHONPATH', 'VIRTUAL_ENV', 'CI', 'DEBUG', 'HOST', 'PORT', 'DISPLAY',
  'WAYLAND_DISPLAY', 'XDG_CONFIG_HOME', 'XDG_CACHE_HOME', 'XDG_DATA_HOME', 'HTTP_PROXY', 'HTTPS_PROXY', 'NO_PROXY',
  'LD_LIBRARY_PATH',
};
final _keyishRe = RegExp(r'(?:^|_)(?:KEY|TOKEN|SECRET|PASSWORD|PASS|AUTH|CREDENTIAL|CREDENTIALS|APIKEY)$|API_KEY$', caseSensitive: false);
final _keyContextRe = RegExp(
  r'(?:\bkey\b|\btoken\b|\bsecret\b|\bpassword\b|\bpasswd\b|\bcredential|\benvironment variable|\benv var)',
  caseSensitive: false,
);

/// Conservative uppercase env-style key names a SKILL.md tells the user to set.
List<String> detectKeyNamesInBody(String body) {
  final found = <String>[];
  void add(String name, String line) {
    if (!RegExp(r'^[A-Z][A-Z0-9_]{2,}$').hasMatch(name) || _keyIgnore.contains(name)) return;
    if (!_keyishRe.hasMatch(name) && !_keyContextRe.hasMatch(line)) return;
    if (!found.contains(name)) found.add(name);
  }

  for (final line in body.replaceAll('\r\n', '\n').split('\n')) {
    for (final m in RegExp(r'''(?:^|[\s`"'$(])(?:export\s+)?([A-Z][A-Z0-9_]{2,})\s*=''').allMatches(line)) {
      add(m.group(1)!, line);
    }
    for (final m in RegExp(r'`([A-Z][A-Z0-9_]{2,})`').allMatches(line)) {
      add(m.group(1)!, line);
    }
    for (final m in RegExp(r'\$([A-Z][A-Z0-9_]{2,})').allMatches(line)) {
      add(m.group(1)!, line);
    }
  }
  return found;
}

final _adminLineRe = RegExp(
  r'^(?:sudo\s+)?(?:brew|apt|apt-get|dnf|yum|pacman|zypper|apk|snap|flatpak|choco|winget|scoop|port|pkg|msiexec)\b',
  caseSensitive: false,
);
final _pythonSpecRe = RegExp(
  r'^[A-Za-z0-9][A-Za-z0-9._-]*(\[[A-Za-z0-9_,.-]+\])?(\s*(===|==|>=|<=|~=|!=|>|<)\s*[A-Za-z0-9][A-Za-z0-9._*+!-]*\s*)?$',
);
final _uvToolSpecRe = RegExp(r'^[A-Za-z0-9][A-Za-z0-9._-]*(?:@[A-Za-z0-9][A-Za-z0-9._^~<>=*+|-]*)?$');

bool isValidPythonSpecDart(String spec) => _pythonSpecRe.hasMatch(spec);
bool isValidUvToolSpec(String spec) => _uvToolSpecRe.hasMatch(spec);

List<String> _parseLinePackages(
  String rest,
  bool Function(String) valid, {
  Set<String> skipFlags = const {},
}) {
  final out = <String>[];
  for (final raw in rest.split(RegExp(r'\s+'))) {
    final token = raw.replaceAll(RegExp(r'''^["']|["']$'''), '').trim();
    if (token.isEmpty) continue;
    if (token.startsWith('-')) {
      if (skipFlags.contains(token)) return const [];
      continue;
    }
    if (token.contains('|') ||
        token.contains('&') ||
        token.contains(';') ||
        token.contains('`') ||
        token.startsWith('>') ||
        token.startsWith('<')) {
      return const [];
    }
    if (valid(token)) {
      if (!out.contains(token)) out.add(token);
    }
  }
  return out;
}

/// Exact install lines found in [body]: user-level ones we run automatically
/// (npm -g, pip, uv tool, curl | sh) and admin-only ones (never run, shown as
/// missing with the skill's own line).
List<SkillInstallLine> detectInstallLines(String body) {
  final out = <SkillInstallLine>[];
  final seen = <String>{};

  void process(String rawLine) {
    final line = rawLine.trim().replaceFirst(RegExp(r'^[$>]\s*'), '').trim();
    if (line.isEmpty || line.startsWith('#') || line.length > 1000) return;
    if (RegExp(r'^sudo\b', caseSensitive: false).hasMatch(line) || _adminLineRe.hasMatch(line)) {
      final install = RegExp(r'\b(?:install|add|-S)\b(.*)$', caseSensitive: false).firstMatch(line);
      if (install == null) return;
      final rest = install.group(1)!.split(RegExp(r'[;&|]')).first;
      final programs = <String>[];
      for (var token in rest.split(RegExp(r'\s+'))) {
        token = token.replaceAll(RegExp(r'''^["']|["']$'''), '').trim();
        if (token.isEmpty || token.startsWith('-') || token.contains('=') || token == r'\') continue;
        if (!token.startsWith('@')) token = token.split('@').first;
        if (!RegExp(r'^[A-Za-z0-9][A-Za-z0-9._+-]*$').hasMatch(token)) continue;
        if (!programs.contains(token)) programs.add(token);
      }
      if (programs.isNotEmpty && seen.add('admin\n$line')) {
        out.add(SkillInstallLine(kind: SkillInstallKind.admin, line: line, programs: programs));
      }
      return;
    }
    if (RegExp(r'^curl\b.*\|\s*(?:sh|bash)(?:\s|$)', caseSensitive: false).hasMatch(line)) {
      if (seen.add('curl\n$line')) out.add(SkillInstallLine(kind: SkillInstallKind.curlSh, line: line));
      return;
    }
    if (RegExp(r'[;&|]').hasMatch(line)) return;
    final npm = RegExp(r'^npm\s+(?:i|install)\s+(?:-g|--global)\b(.*)$').firstMatch(line);
    if (npm != null) {
      final packages = _parseLinePackages(npm.group(1)!.trim(), isValidNodeSpec);
      if (packages.isNotEmpty && seen.add('npm\n$line')) {
        out.add(SkillInstallLine(kind: SkillInstallKind.npm, line: line, packages: packages));
      }
      return;
    }
    final pip = RegExp(r'^(?:pip3?|python3?(?:\.\d+)?)(?:\s+-m\s+pip)?\s+install\b(.*)$').firstMatch(line);
    if (pip != null) {
      final rest = pip.group(1)!.trim();
      final packages = _parseLinePackages(rest, _pythonSpecRe.hasMatch, skipFlags: {'-r', '--requirement', '-e', '--editable'});
      if (packages.isNotEmpty && seen.add('pip\n$line')) {
        out.add(SkillInstallLine(kind: SkillInstallKind.pip, line: line, packages: packages));
      }
      return;
    }
    final uv = RegExp(r'^uv\s+tool\s+install\b(.*)$').firstMatch(line);
    if (uv != null) {
      final packages = _parseLinePackages(uv.group(1)!.trim(), _uvToolSpecRe.hasMatch);
      if (packages.isNotEmpty && seen.add('uv\n$line')) {
        out.add(SkillInstallLine(kind: SkillInstallKind.uvTool, line: line, packages: packages));
      }
    }
  }

  for (final raw in body.replaceAll('\r\n', '\n').split('\n')) {
    process(raw);
    for (final span in RegExp(r'`([^`\n]+)`').allMatches(raw)) {
      process(span.group(1)!);
    }
  }
  return out;
}
