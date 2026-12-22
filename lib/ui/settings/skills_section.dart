// Settings -> Skills: every skill the harness catalog reports — ours first, then one
// group per project folder that has skills — with its on/off toggle (global for ours,
// per project for project skills), its marks, and Open / Open folder / Delete
// actions. Toggling persists in prefs and pushes the open chat's effective disabled
// list inside the one set_safety (the safety notifier's push).
//
// Labels are kept in the constants below, so changing one is a one-line edit.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:desktop_drop/desktop_drop.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../harness/harness_chat_client.dart';
import '../../harness/skill_collection.dart';
import '../../harness/skills_env.dart';
import '../../state/add_from_link.dart';
import '../../state/chats.dart';
import '../../state/installed.dart';
import '../../state/store.dart';
import '../../state/prefs.dart';
import '../../state/chat_settings.dart';
import '../../state/section.dart';
import '../../state/providers.dart';
import '../../system/open_target.dart';
import '../../theme.dart';
import 'passwords_section.dart' show showAddKeyDialog;
import '../skill_text.dart';
import '../buttons.dart';
import '../pages/chat_page.dart' show focusMessageBox, typeIntoMessageBox;

/// The section's title.
const skillsSectionTitle = 'Skills';

/// Proposed group heading for our own skills (and their row source word).
const skillsOursHeading = 'Ours';

/// Proposed action labels.
const skillsOpenLabel = 'Open';
const skillsOpenFolderLabel = 'Open folder';
const skillsDeleteLabel = 'Delete';
const skillsCancelLabel = 'Cancel';

/// Proposed search hint.
const skillsSearchHint = 'Search skills';

/// Proposed empty/unavailable lines.
const skillsNoneText = 'No skills yet.';
const skillsUnavailableText = 'Skills are unavailable while the engine is not running.';

/// The Add flow's labels.
const skillsAddLinkLabel = 'Add from link…';
const skillsAskModelLabel = 'Ask the model';
const skillsTerminalLabel = 'Copy terminal command';
const skillsTerminalCopiedText = 'Copied.';
const skillsAddFailedText = 'Could not add that skill.';
const skillsInstallLabel = 'Install';
const skillsInstallingLabel = 'Installing…';
const skillsInstallFailedText = 'Could not install what this skill needs.';
const skillsAddKeyLabel = 'Add key';

/// Proposed prompt the Ask-the-model button puts in the box for the user to finish.
const askModelPromptText = 'Please make me a skill for the following:\n\n';

/// The terminal one-liner the Copy button puts on the clipboard.
String skillsTerminalCommand(String oursDir) => 'mkdir -p "$oursDir"';

/// The mark for skills added from a link (not from the store), behind one constant.
const skillsNotFromStoreText = 'Not from the store';
const skillsEditedText = 'Edited by you — updates stopped';

/// The settled "not used" mark (harness texts: Settings -> Skills row marks).
const skillsNotUsedText = 'Not used: a project skill has the same name';
const skillsNotUsedOtherText = 'Not used: another skill has the same name';

/// The settled "can't load" mark for one skill's diagnostics.
String skillsCantLoadText(List<String> diagnostics) => "Can't load: ${diagnostics.join('; ')}";

/// One line item of a skill's Needs line, with its installed/missing state.
class SkillNeedDisplay {
  const SkillNeedDisplay({
    required this.label,
    required this.missing,
    this.installing = false,
    this.installLine,
    this.keyName,
  });

  final String label;
  final bool missing;
  final bool installing;
  final String? installLine;
  final String? keyName;
}

/// Every need a skill declares or has detected (programs, Python, Node,
/// referenced skills, repo files and keys), each marked installed or missing.
List<SkillNeedDisplay> skillNeedsDisplay(SkillCommand skill, {bool installing = false}) {
  final out = <SkillNeedDisplay>[];
  for (final p in skill.needsPrograms) {
    final line = skill.needsProgramLines.where((l) => l.program == p).firstOrNull?.line;
    out.add(SkillNeedDisplay(
      label: 'program $p',
      missing: skill.needsMissingPrograms.contains(p),
      installLine: line,
    ));
  }
  for (final n in skill.needsPython) {
    final label = n.package == n.module ? 'Python library ${n.package}' : 'Python library ${n.package} (import ${n.module})';
    final missing = skill.needsMissingPython.any((m) => m.module == n.module && m.package == n.package);
    out.add(SkillNeedDisplay(label: label, missing: missing, installing: installing && missing));
  }
  for (final n in skill.needsNode) {
    final missing = skill.needsMissingNode.any((m) => m.name == n.name);
    out.add(SkillNeedDisplay(label: 'Node library ${n.name}', missing: missing, installing: installing && missing));
  }
  for (final r in skill.needsReferencedSkills) {
    out.add(SkillNeedDisplay(label: 'skill $r', missing: skill.needsMissingReferencedSkills.contains(r)));
  }
  for (final f in skill.needsFiles) {
    final missing = skill.needsMissingFiles.any((m) => m.from == f.from && m.path == f.path);
    out.add(SkillNeedDisplay(label: 'file ${f.from}', missing: missing));
  }
  for (final k in skill.needsKeys) {
    out.add(SkillNeedDisplay(label: 'key $k', missing: skill.needsMissingKeys.contains(k), keyName: k));
  }
  return out;
}

/// The Needs line's items, without the leading "Needs: ".
String skillsNeedsValue(SkillCommand skill, {bool installing = false}) => [
  for (final item in skillNeedsDisplay(skill, installing: installing))
    if (item.missing && item.installing)
      '${item.label} (Installing…)'
    else if (item.missing && item.installLine != null)
      '${item.label} (missing: ${item.installLine})'
    else
      '${item.label} (${item.missing ? 'missing' : 'installed'})',
].join(', ');

/// The settled "needs" line: every need marked installed, installing or missing.
String skillsNeedsText(SkillCommand skill, {bool installing = false}) =>
    'Needs: ${skillsNeedsValue(skill, installing: installing)}';

bool skillHasMissingNeeds(SkillCommand skill, {bool installing = false}) =>
    skillNeedsDisplay(skill, installing: installing).any((i) => i.missing && !i.installing);


/// The skill name declared in a SKILL.md's frontmatter, or null.
String? skillNameFromContent(String content) {
  final m = RegExp(r'^name:\s*"?([A-Za-z0-9][A-Za-z0-9_-]*)', multiLine: true).firstMatch(content);
  return m?.group(1);
}

/// Returns [content] with the top-level frontmatter `name:` set to [newName], or null when the file has no
/// frontmatter or no editable scalar `name:` line. Keeps the line endings and any BOM.
String? _renameSkillInContent(String content, String newName) {
  var bom = '';
  var body = content;
  if (body.startsWith('\uFEFF')) {
    bom = '\uFEFF';
    body = body.substring(1);
  }
  final eol = body.contains('\r\n') ? '\r\n' : '\n';
  final lines = body.split(eol).map((l) => l.endsWith('\r') ? l.substring(0, l.length - 1) : l).toList();
  if (lines.isEmpty || lines.first.trim() != '---') return null;
  var close = -1;
  for (var i = 1; i < lines.length; i++) {
    if (lines[i].trim() == '---') {
      close = i;
      break;
    }
  }
  if (close < 0) return null;
  final key = RegExp(r'^name\s*:\s*(.*)$');
  for (var i = 1; i < close; i++) {
    final m = key.firstMatch(lines[i]);
    if (m == null) continue;
    final value = m.group(1)!.trim();
    if (value.isEmpty || value.startsWith('|') || value.startsWith('>') || value.startsWith('{') || value.startsWith('[')) {
      return null;
    }
    lines[i] = 'name: $newName';
    return bom + lines.join(eol);
  }
  return null;
}

/// Whether [path] is [dir] itself or inside it, separator-insensitive
/// (resolved paths use `\` on Windows, `/` elsewhere — comparing against a
/// literal `/` would drop every nested file there).
bool skillPathInside(String dir, String path) {
  String norm(String p) {
    var n = p.replaceAll('\\', '/');
    while (n.endsWith('/') && n.length > 1) {
      n = n.substring(0, n.length - 1);
    }
    return n;
  }

  final d = norm(dir);
  final p = norm(path);
  return p == d || p.startsWith('$d/');
}

/// Writes [files] (relative path, bytes) under `<oursDir>/<name>/`, suffixing
/// `-2`, `-3`… while the name is taken (unless [replaceExisting] is true, in
/// which case `<oursDir>/<wanted>/` is replaced cleanly). Returns the folder name used.
/// On POSIX, marks paths in [executable] (or `.sh` scripts) executable (`+x`).
String _writeSkillFiles(
  Directory oursDir,
  String wanted,
  List<(String, Uint8List)> files, {
  bool replaceExisting = false,
  Set<String> executable = const {},
  bool renameToUnique = false,
  String? desiredName,
}) {
  var name = desiredName ?? wanted;
  final existing = Directory('${oursDir.path}/$name');
  var replaceTarget = replaceExisting && (existing.existsSync() || FileSystemEntity.isLinkSync(existing.path));
  if (!replaceExisting) {
    var n = 2;
    while (Directory('${oursDir.path}/$name').existsSync()) {
      name = '${desiredName ?? wanted}-${n++}';
    }
  }
  var outFiles = files;
  if (renameToUnique || (desiredName != null && name != wanted)) {
    if (name != wanted) {
      final at = outFiles.indexWhere((f) => f.$1 == 'SKILL.md');
      if (at < 0) {
        throw StateError('This skill cannot be kept as a second copy: its SKILL.md is missing.');
      }
      final renamed = _renameSkillInContent(utf8.decode(outFiles[at].$2, allowMalformed: true), name);
      if (renamed == null) {
        throw StateError('This skill cannot be kept as a second copy: its SKILL.md has no editable name field.');
      }
      outFiles = [...outFiles];
      outFiles[at] = ('SKILL.md', Uint8List.fromList(utf8.encode(renamed)));
    }
  }
  if (replaceTarget) {
    if (FileSystemEntity.isLinkSync(existing.path)) {
      Link(existing.path).deleteSync();
    } else {
      existing.deleteSync(recursive: true);
    }
  }
  final dir = Directory('${oursDir.path}/$name')..createSync(recursive: true);
  final dirPath = dir.resolveSymbolicLinksSync();
  final toChmod = <String>[];
  for (final (rel, bytes) in outFiles) {
    // Against archive traversal: no `.` / `..` segments, every folder created one by one refusing a linked one (a
    // recursive create through a swapped-in link would land outside), and the resolved folder checked to be inside.
    final parts = rel.replaceAll('\\', '/').split('/').where((p) => p.isNotEmpty).toList();
    if (parts.isEmpty || parts.any((p) => p == '.' || p == '..')) {
      debugPrint('Run My AI: refusing to write $rel outside the skill folder during install');
      continue;
    }
    var current = dir.path;
    var refused = false;
    for (final part in parts.sublist(0, parts.length - 1)) {
      current = '$current${Platform.pathSeparator}$part';
      if (FileSystemEntity.isLinkSync(current)) {
        debugPrint('Run My AI: refusing to write $rel through a linked folder during install');
        refused = true;
        break;
      }
      if (!Directory(current).existsSync()) Directory(current).createSync();
    }
    if (refused) continue;
    final out = File('$current${Platform.pathSeparator}${parts.last}');
    if (FileSystemEntity.isLinkSync(out.path) || !skillPathInside(dirPath, out.parent.resolveSymbolicLinksSync())) {
      debugPrint('Run My AI: refusing to write $rel outside the skill folder during install');
      continue;
    }
    out.writeAsBytesSync(bytes);
    final normRel = parts.join('/');
    if (!Platform.isWindows && (executable.contains(normRel) || normRel.endsWith('.sh'))) {
      toChmod.add(out.path);
    }
  }
  if (toChmod.isNotEmpty) {
    try {
      Process.runSync('chmod', ['+x', ...toChmod]);
    } catch (_) {
      // Non-fatal if chmod is unavailable.
    }
  }
  return name;
}

/// Writes one planned skill folder. For the main skill the Store origin is
/// injected and the duplicate rules apply; companions are normal skills and
/// never overwrite an existing copy of the same name.
String? _writePlannedSkill(
  Directory oursDir,
  PlannedSkillBundle bundle, {
  required bool isMain,
  String? storeOrigin,
  bool replaceExisting = false,
  bool renameToUnique = false,
  String? desiredName,
  void Function(SkillInstalledPart part)? onInstalled,
}) {
  if (!isMain && installedSkillNameExists(oursDir, bundle.wantedName)) return null;
  final files = [for (final f in bundle.files) (f.rel, f.bytes)];
  if (isMain && storeOrigin != null) {
    final at = files.indexWhere((f) => f.$1 == 'SKILL.md');
    if (at >= 0) {
      final marked = _injectStoreOrigin(utf8.decode(files[at].$2, allowMalformed: true), storeOrigin, bundle.wantedName);
      files[at] = ('SKILL.md', Uint8List.fromList(utf8.encode(marked)));
    }
  }
  final added = _writeSkillFiles(
    oursDir,
    bundle.wantedName,
    files,
    replaceExisting: isMain && replaceExisting,
    executable: bundle.executable,
    renameToUnique: isMain && renameToUnique,
    desiredName: isMain ? desiredName : null,
  );
  final folderPath = '${oursDir.path}${Platform.pathSeparator}$added';
  onInstalled?.call(
    SkillInstalledPart(
      folderPath: folderPath,
      folderName: added,
      repoPath: bundle.dir.isEmpty ? null : bundle.dir,
      companion: !isMain,
      repoFiles: bundle.repoFiles,
    ),
  );
  return added;
}

Future<String?> _writeSkillPlan(
  Directory oursDir,
  List<PlannedSkillBundle> planned, {
  String? storeOrigin,
  bool replaceExisting = false,
  bool renameToUnique = false,
  String? desiredName,
  void Function(SkillInstalledPart part)? onInstalled,
}) async {
  if (planned.isEmpty) return null;
  final mainName = _writePlannedSkill(
    oursDir,
    planned.first,
    isMain: true,
    storeOrigin: storeOrigin,
    replaceExisting: replaceExisting,
    renameToUnique: renameToUnique,
    desiredName: desiredName,
    onInstalled: onInstalled,
  );
  if (mainName == null) return null;
  for (final bundle in planned.skip(1)) {
    _writePlannedSkill(oursDir, bundle, isMain: false, onInstalled: onInstalled);
  }
  return mainName;
}

/// Returns [content] with `runmyai.store: "<origin>"` recorded in its
/// frontmatter metadata (created when absent; left alone when already set).
///
/// Strictly frontmatter surgery: only a file whose first line is the `---`
/// fence has frontmatter — a body-only file (its `---` lines are horizontal
/// rules) is returned unchanged rather than gaining metadata in its body.
/// Inside the fence, "already set" means a key-shaped line
/// (`runmyai.store:` at a key position), never a substring of a description;
/// an existing top-level `metadata:` block gains the key at its children's
/// indentation (a second block is never appended), and a flow-style
/// `metadata: {...}` is left alone rather than corrupted.
String _injectStoreOrigin(String content, String origin, String name) {
  // Callers decode with utf8.decode, which strips a BOM before we see the
  // text; a BOM-prefixed file therefore still shows its fence (and loses
  // the mark on rewrite — harmless, parsers accept either form).
  final eol = content.contains('\r\n') ? '\r\n' : '\n';
  final body = content;
  final lines = body.split(eol).map((l) => l.endsWith('\r') ? l.substring(0, l.length - 1) : l).toList();
  if (lines.isEmpty || lines.first.trim() != '---') return content;
  var close = -1;
  for (var i = 1; i < lines.length; i++) {
    if (lines[i].trim() == '---') {
      close = i;
      break;
    }
  }
  if (close < 0) return content;
  final keyLine = RegExp(r'^\s*runmyai\.store\s*:');
  if (lines.sublist(1, close).any((l) => keyLine.hasMatch(l))) return content;
  final metaAt = lines.indexWhere((l) => l.startsWith('metadata:'));
  if (metaAt < 0 && lines.sublist(1, close).any((l) => l.startsWith(' ') && l.trimLeft().startsWith('metadata:'))) {
    // A metadata block nested under another key: appending a second
    // top-level block could duplicate the key. Leave the file unmarked.
    return content;
  }
  final out = [...lines];
  if (metaAt >= 1 && metaAt < close) {
    final rest = lines[metaAt].substring('metadata:'.length).trim();
    if (rest.isNotEmpty) return content; // flow style or a value on the line: leave it alone
    var indent = '  ';
    for (var i = metaAt + 1; i < close; i++) {
      final child = lines[i];
      if (child.trim().isEmpty) continue;
      final m = RegExp(r'^(\s+)\S').firstMatch(child);
      if (m != null) indent = m.group(1)!;
      break;
    }
    out.insert(metaAt + 1, '$indent' 'runmyai.store: "$origin"');
  } else {
    out.insertAll(close, ['metadata:', '  runmyai.store: "$origin"']);
  }
  return out.join(eol);
}

String _normSlashPath(String path) => path.replaceAll('\\', '/').replaceAll(RegExp(r'/+$'), '');

String _joinPath(String base, String rel) {
  if (rel.isEmpty) return base;
  final sep = Platform.pathSeparator;
  return '$base$sep${rel.replaceAll('/', sep)}';
}

/// Resolves a repo-relative path inside [base] without traversing symlinks or
/// leaving [base]. Returns null when unsafe/missing.
File? _safeLocalFile(String base, String rel) {
  if (rel.contains('\\')) return null;
  final parts = rel.split('/');
  if (parts.isEmpty || parts.any((p) => p.isEmpty || p == '.' || p == '..')) return null;
  var current = _normSlashPath(base);
  for (var i = 0; i < parts.length; i++) {
    current = '$current${Platform.pathSeparator}${parts[i]}';
    if (FileSystemEntity.isLinkSync(current)) return null;
    if (i < parts.length - 1 && !Directory(current).existsSync()) return null;
  }
  if (!skillPathInside(_normSlashPath(base), _normSlashPath(current))) return null;
  final file = File(current);
  return file.existsSync() ? file : null;
}

Future<List<SkillSourceFile>?> _readLocalSkillDir(Directory dir) async {
  if (!dir.existsSync() || FileSystemEntity.isLinkSync(dir.path)) return null;
  final files = <SkillSourceFile>[];
  final stack = <Directory>[dir];
  while (stack.isNotEmpty) {
    final current = stack.removeLast();
    for (final e in current.listSync(followLinks: false)) {
      if (FileSystemEntity.isLinkSync(e.path)) continue;
      final name = e.uri.pathSegments.where((s) => s.isNotEmpty).lastOrNull ?? '';
      if (e is Directory) {
        if (name == 'node_modules' || name == '.git') continue;
        stack.add(e);
      } else if (e is File) {
        final rel = e.path.substring(dir.path.length + 1).replaceAll('\\', '/');
        final st = e.statSync();
        final executable = !Platform.isWindows && (st.mode & 0x49) != 0;
        files.add(SkillSourceFile(rel, await e.readAsBytes(), executable: executable));
      }
    }
  }
  return files;
}

/// Installs the skill at [src] (a folder holding SKILL.md, or holding one
/// folder that does) into [oursDir]. Returns its folder name, or null when
/// no SKILL.md is found. [storeOrigin] (e.g. `link`) is recorded in the
/// installed SKILL.md's metadata. Companion skills and referenced repo files
/// inside the same parent folder are installed with it.
Future<String?> installSkillFolder(
  Directory oursDir,
  Directory src, {
  String? storeOrigin,
  bool replaceExisting = false,
  void Function(SkillInstalledPart part)? onInstalled,
}) async {
  Directory? root;
  if (File('${src.path}/SKILL.md').existsSync()) {
    root = src;
  } else if (src.existsSync()) {
    final children = src.listSync(followLinks: false).whereType<Directory>().toList()
      ..sort((a, b) => a.path.compareTo(b.path));
    for (final child in children) {
      if (FileSystemEntity.isLinkSync(child.path)) continue;
      if (File('${child.path}/SKILL.md').existsSync()) {
        root = child;
        break;
      }
    }
  }
  if (root == null || FileSystemEntity.isLinkSync(root.path)) return null;
  final baseRoot = root.path == src.path ? _normSlashPath(src.parent.path) : _normSlashPath(src.path);
  final basePath = _normSlashPath(baseRoot);
  final skillRoot = Directory(root.path);
  String repoDirOf(String abs) {
    final n = _normSlashPath(abs);
    if (n == basePath) return '';
    return n.substring(basePath.length + 1).replaceAll('\\', '/');
  }
  String? absForRepo(String repoDir) {
    final norm = repoDir.replaceAll(RegExp(r'^/+|/+$'), '');
    if (norm.isEmpty) return basePath;
    final abs = _joinPath(basePath, norm);
    return skillPathInside(basePath, abs) ? abs : null;
  }
  final mainDir = repoDirOf(skillRoot.path);
  final available = <String>[];
  try {
    for (final e in Directory(basePath).listSync(followLinks: false)) {
      if (e is! Directory || FileSystemEntity.isLinkSync(e.path)) continue;
      if (File('${e.path}${Platform.pathSeparator}SKILL.md').existsSync()) {
        available.add(repoDirOf(e.path));
      }
    }
  } on Object {
    // The main skill is still installable when its parent cannot be listed.
  }
  if (!available.contains(mainDir)) available.add(mainDir);
  final source = SkillCollectionSource(
    availableSkillDirs: available,
    readSkillMd: (repoDir) async {
      final abs = absForRepo(repoDir);
      if (abs == null) return null;
      final file = _safeLocalFile(abs, 'SKILL.md');
      return file?.readAsString();
    },
    readSkillDir: (repoDir) async {
      final abs = absForRepo(repoDir);
      if (abs == null) return null;
      return _readLocalSkillDir(Directory(abs));
    },
    readRepoFile: (path) async {
      final file = _safeLocalFile(basePath, path);
      if (file == null) return null;
      final st = file.statSync();
      final executable = !Platform.isWindows && (st.mode & 0x49) != 0;
      return (await file.readAsBytes(), executable);
    },
  );
  final planned = await planSkillCollection(
    source,
    mainDir: mainDir,
    alreadyInstalled: (name) => installedSkillNameExists(oursDir, name),
  );
  if (planned.isEmpty) return null;
  return _writeSkillPlan(
    oursDir,
    planned,
    storeOrigin: storeOrigin,
    replaceExisting: replaceExisting,
    onInstalled: onInstalled,
  );
}

/// The most uncompressed data a skill zip may declare (compressed caps do not
/// bound decompression: a small zip can inflate without limit).
const skillZipMaxUncompressedBytes = 200 * 1024 * 1024;

/// The total uncompressed size [bytes] declares in its central directory, or
/// null when the directory cannot be read (zip64 included): parsed before any
/// decoding so a decompression bomb is refused without inflating it.
int? zipDeclaredUncompressedTotal(Uint8List bytes) {
  int u16(int at) => bytes[at] | (bytes[at + 1] << 8);
  int u32(int at) => bytes[at] | (bytes[at + 1] << 8) | (bytes[at + 2] << 16) | (bytes[at + 3] << 24);
  // Find the end-of-central-directory record (search the last 64 KiB + comment).
  final window = bytes.length < 66000 ? 0 : bytes.length - 66000;
  var eocd = -1;
  for (var i = bytes.length - 22; i >= window; i--) {
    if (u32(i) == 0x06054b50 && i + 22 + u16(i + 20) == bytes.length) {
      eocd = i;
      break;
    }
  }
  if (eocd < 0) return null;
  final count = u16(eocd + 10);
  var at = u32(eocd + 16);
  if (count == 0xffff || at == 0xffffffff) return null; // zip64: not verifiable here
  var total = 0;
  for (var n = 0; n < count; n++) {
    if (at + 46 > bytes.length || u32(at) != 0x02014b50) return null;
    final size = u32(at + 24);
    if (size == 0xffffffff) return null;
    total += size;
    if (total > skillZipMaxUncompressedBytes) return total;
    at += 46 + u16(at + 28) + u16(at + 30) + u16(at + 32);
  }
  return total;
}

/// Deletes a skill folder's [path]: a symlink sitting there is removed as a
/// link, never followed into its target's contents.
Future<void> deleteSkillFolder(String path) async {
  if (FileSystemEntity.isLinkSync(path)) {
    await Link(path).delete();
    return;
  }
  await Directory(path).delete(recursive: true);
}

/// Installs the skill inside zip [bytes] (the folder holding its SKILL.md)
/// into [oursDir]. Returns its folder name, or null when no SKILL.md is found.
/// [storeOrigin] (e.g. `link`) is recorded in the installed SKILL.md.
Future<String?> installSkillZipBytes(
  Directory oursDir,
  Uint8List bytes, {
  String? storeOrigin,
  bool replaceExisting = false,
  void Function(SkillInstalledPart part)? onInstalled,
}) async {
  final declared = zipDeclaredUncompressedTotal(bytes);
  if (declared == null || declared > skillZipMaxUncompressedBytes) return null;
  final List<(String, Uint8List, int)> entries;
  try {
    entries = await Isolate.run(() {
      final zip = ZipDecoder().decodeBytes(bytes);
      return [
        for (final f in zip.files)
          if (f.isFile && (f.unixPermissions & 0xF000) != 0xA000)
            (f.name.replaceAll('\\', '/'), Uint8List.fromList(f.content), f.unixPermissions),
      ];
    });
  } catch (_) {
    return null;
  }
  final filesByPath = <String, (Uint8List, int)>{};
  for (final f in entries) {
    final name = f.$1.replaceAll(RegExp(r'^/+'), '');
    final parts = name.split('/');
    if (parts.isEmpty || parts.any((p) => p.isEmpty || p == '.' || p == '..')) continue;
    filesByPath[name] = (f.$2, f.$3);
  }
  final candidates = filesByPath.keys.where((p) => p == 'SKILL.md' || p.endsWith('/SKILL.md')).toList();
  if (candidates.isEmpty) return null;
  final roots = <String, (Uint8List, int)>{
    for (final p in candidates) p == 'SKILL.md' ? '' : p.substring(0, p.length - 'SKILL.md'.length): filesByPath[p]!,
  };
  String ownerOf(String name) {
    var best = '';
    for (final r in roots.keys) {
      if (name.startsWith(r) && r.length > best.length) best = r;
    }
    return best;
  }

  final counts = <String, int>{};
  for (final name in filesByPath.keys) {
    final owner = ownerOf(name);
    counts[owner] = (counts[owner] ?? 0) + 1;
  }
  final root = roots.keys.reduce((a, b) => (counts[b] ?? 0) > (counts[a] ?? 0) ? b : a);
  final mainDir = root.isEmpty ? '' : root.substring(0, root.length - 1);
  final available = <String>[
    for (final r in roots.keys) if (r != mainDir) r.isEmpty ? '' : r.substring(0, r.length - 1),
    mainDir,
  ];
  final source = SkillCollectionSource(
    availableSkillDirs: available,
    readSkillMd: (dir) async {
      final entry = filesByPath[dir.isEmpty ? 'SKILL.md' : '$dir/SKILL.md'];
      return entry == null ? null : utf8.decode(entry.$1, allowMalformed: true);
    },
    readSkillDir: (dir) async {
      final prefix = dir.isEmpty ? '' : '$dir/';
      final out = <SkillSourceFile>[];
      for (final e in filesByPath.entries) {
        if (!e.key.startsWith(prefix)) continue;
        final rel = e.key.substring(prefix.length);
        if (rel.isEmpty || rel.split('/').any((p) => p == '..' || p == '.')) continue;
        out.add(SkillSourceFile(rel, e.value.$1, executable: (e.value.$2 & 0x49) != 0));
      }
      return out;
    },
    readRepoFile: (path) async {
      final entry = filesByPath[path];
      if (entry == null) return null;
      return (entry.$1, (entry.$2 & 0x49) != 0);
    },
  );
  final planned = await planSkillCollection(
    source,
    mainDir: mainDir,
    alreadyInstalled: (name) => installedSkillNameExists(oursDir, name),
  );
  if (planned.isEmpty) return null;
  return _writeSkillPlan(
    oursDir,
    planned,
    storeOrigin: storeOrigin,
    replaceExisting: replaceExisting,
    onInstalled: onInstalled,
  );
}

/// Thrown when the user cancels a skill download.
class DownloadCancelled implements Exception {
  const DownloadCancelled();

  @override
  String toString() => 'Download cancelled.';
}

/// Where GitHub's repo archives come from (tests point it at a stand-in).
@visibleForTesting
String githubArchiveBase = 'https://codeload.github.com';

/// Where GitHub's REST API lives (tests point it at a stand-in).
@visibleForTesting
String githubApiBase = 'https://api.github.com';

/// Where GitHub's raw file host lives (tests point it at a stand-in).
@visibleForTesting
String githubRawBase = 'https://raw.githubusercontent.com';

/// The most a downloaded skill archive may be.
const skillDownloadMaxBytes = 50 * 1024 * 1024;

/// The body at [url], refused past [max] bytes, with stall timeout, retry on transient failures,
/// optional progress reporting, and cancellation.
Future<Uint8List> downloadCapped(
  Uri url, {
  int max = skillDownloadMaxBytes,
  Duration connectTimeout = const Duration(seconds: 15),
  Duration stallTimeout = const Duration(seconds: 25),
  int retries = 2,
  void Function(int received, int? total)? onProgress,
  bool Function()? isCancelled,
}) async {
  Object? lastError;
  for (var attempt = 0; attempt <= retries; attempt++) {
    if (isCancelled?.call() == true) throw const DownloadCancelled();
    final client = HttpClient()..connectionTimeout = connectTimeout;
    try {
      final request = await client.getUrl(url).timeout(connectTimeout);
      final response = await request.close().timeout(stallTimeout);
      if (response.statusCode != 200) {
        final err = HttpException('answered ${response.statusCode}', uri: url);
        // Retry only transient server/rate errors.
        if (response.statusCode >= 500 || response.statusCode == 429) {
          lastError = err;
          if (attempt < retries) {
            await Future<void>.delayed(Duration(milliseconds: 300 * (1 << attempt)));
            continue;
          }
        }
        throw err;
      }
      final total = response.contentLength >= 0 ? response.contentLength : null;
      final chunks = BytesBuilder(copy: false);
      final sub = response.timeout(stallTimeout);
      var lastNotify = 0;
      await for (final chunk in sub) {
        if (isCancelled?.call() == true) throw const DownloadCancelled();
        chunks.add(chunk);
        if (chunks.length > max) throw HttpException('too large', uri: url);
        if (onProgress != null) {
          final now = DateTime.now().millisecondsSinceEpoch;
          if (now - lastNotify >= 100 || (total != null && chunks.length >= total)) {
            lastNotify = now;
            onProgress(chunks.length, total);
          }
        }
      }
      final result = chunks.takeBytes();
      onProgress?.call(result.length, total ?? result.length);
      return result;
    } on DownloadCancelled {
      rethrow;
    } on HttpException catch (e) {
      if (e.message == 'too large') rethrow;
      lastError = e;
      if (attempt >= retries) rethrow;
      await Future<void>.delayed(Duration(milliseconds: 300 * (1 << attempt)));
    } catch (e) {
      lastError = e;
      if (attempt >= retries) rethrow;
      await Future<void>.delayed(Duration(milliseconds: 300 * (1 << attempt)));
    } finally {
      client.close(force: true);
    }
  }
  throw lastError ?? HttpException('download failed', uri: url);
}

/// Resolves [ref] (a branch, tag, or `HEAD`) in [owner]/[repo] to a concrete commit SHA, or null when unavailable.
Future<String?> resolveGitHubCommit(String owner, String repo, {String ref = 'HEAD'}) async {
  if (!isValidGitHubSegment(owner) || !isValidGitHubSegment(repo)) return null;
  final cleanRef = sanitizeGitRef(ref);
  if (cleanRef == null) return null;
  if (RegExp(r'^[0-9a-f]{40}$', caseSensitive: false).hasMatch(cleanRef)) return cleanRef.toLowerCase();
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 10);
  try {
    final uri = Uri.parse('$githubApiBase/repos/$owner/$repo/commits/${Uri.encodeComponent(cleanRef)}');
    final request = await client.getUrl(uri).timeout(const Duration(seconds: 10));
    request.headers.set('Accept', 'application/vnd.github+json');
    request.headers.set('User-Agent', 'runmyai-app');
    final response = await request.close().timeout(const Duration(seconds: 15));
    if (response.statusCode != 200) return null;
    final decoded = jsonDecode(await response.transform(utf8.decoder).join());
    if (decoded is Map && decoded['sha'] is String) {
      final sha = decoded['sha'] as String;
      if (RegExp(r'^[0-9a-f]{40}$', caseSensitive: false).hasMatch(sha)) return sha.toLowerCase();
    }
  } catch (_) {
    return null;
  } finally {
    client.close(force: true);
  }
  return null;
}

Future<Map<String, Object?>?> _githubJson(Uri uri) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 15);
  try {
    final request = await client.getUrl(uri).timeout(const Duration(seconds: 15));
    request.headers.set('Accept', 'application/vnd.github+json');
    request.headers.set('User-Agent', 'runmyai-app');
    final response = await request.close().timeout(const Duration(seconds: 20));
    if (response.statusCode != 200) return null;
    final decoded = jsonDecode(await response.transform(utf8.decoder).join());
    if (decoded is Map<String, Object?>) return decoded;
  } catch (_) {
    return null;
  } finally {
    client.close(force: true);
  }
  return null;
}

Future<List<Object?>?> _githubList(Uri uri) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 15);
  try {
    final request = await client.getUrl(uri).timeout(const Duration(seconds: 15));
    request.headers.set('Accept', 'application/vnd.github+json');
    request.headers.set('User-Agent', 'runmyai-app');
    final response = await request.close().timeout(const Duration(seconds: 20));
    if (response.statusCode != 200) return null;
    final decoded = jsonDecode(await response.transform(utf8.decoder).join());
    if (decoded is List<Object?>) return decoded;
  } catch (_) {
    return null;
  } finally {
    client.close(force: true);
  }
  return null;
}

Future<List<(String, Uint8List)>> _downloadSkillBlobsParallel(
  List<({String rel, Uri url, int? size})> items, {
  required int maxTotalBytes,
  void Function(int received, int? total)? onProgress,
  void Function(int done, int total)? onFiles,
  bool Function()? isCancelled,
}) async {
  final allSized = items.every((e) => e.size != null);
  final totalBytes = allSized ? items.fold<int>(0, (sum, e) => sum + e.size!) : null;
  if (totalBytes != null && totalBytes > maxTotalBytes) {
    throw const HttpException('too large');
  }
  final out = List<(String, Uint8List)?>.filled(items.length, null);
  var next = 0;
  var done = 0;
  var received = 0;
  var lastNotify = 0;

  void notify({bool force = false}) {
    final now = DateTime.now().millisecondsSinceEpoch;
    if (!force && now - lastNotify < 80) return;
    lastNotify = now;
    onFiles?.call(done, items.length);
    onProgress?.call(received, totalBytes);
  }

  notify(force: true);
  Future<void> worker() async {
    while (true) {
      if (isCancelled?.call() == true) throw const DownloadCancelled();
      final idx = next++;
      if (idx >= items.length) return;
      final item = items[idx];
      var lastItemBytes = 0;
      final bytes = await downloadCapped(
        item.url,
        max: maxTotalBytes,
        isCancelled: isCancelled,
        onProgress: (r, _) {
          received += r - lastItemBytes;
          lastItemBytes = r;
          if (received > maxTotalBytes) throw HttpException('too large', uri: item.url);
          notify();
        },
      );
      received += bytes.length - lastItemBytes;
      if (received > maxTotalBytes) throw HttpException('too large', uri: item.url);
      out[idx] = (item.rel, bytes);
      done++;
      notify(force: done == items.length);
    }
  }

  final concurrency = items.length < 6 ? items.length : 6;
  await Future.wait([for (var i = 0; i < concurrency; i++) worker()]);
  return [for (final item in out) ?item];
}

Uri _rawGitHubUri(String owner, String repo, String ref, String itemPath) {
  final encodedPath = itemPath.split('/').where((s) => s.isNotEmpty).map(Uri.encodeComponent).join('/');
  return Uri.parse('$githubRawBase/${Uri.encodeComponent(owner)}/${Uri.encodeComponent(repo)}/${Uri.encodeComponent(ref)}/$encodedPath');
}

/// Fast path using GitHub's git tree + raw file endpoints so only the skill's folder is fetched in parallel
/// with exact byte/file counts; returns null when the tree is unavailable or does not name the folder cleanly.
Future<String?> _tryInstallSkillFromTree(
  Directory oursDir, {
  required String owner,
  required String repo,
  required String ref,
  String? skill,
  String? path,
  String? storeOrigin,
  void Function(int received, int? total)? onProgress,
  void Function(int done, int total)? onFiles,
  void Function(String step)? onStep,
  bool Function()? isCancelled,
  bool replaceExisting = false,
  bool renameToUnique = false,
  String? desiredName,
  void Function(SkillInstalledPart part)? onInstalled,
}) async {
  if (path == null && (skill == null || skill.isEmpty)) return null;
  final tree = await _githubJson(
    Uri.parse('$githubApiBase/repos/${Uri.encodeComponent(owner)}/${Uri.encodeComponent(repo)}/git/trees/${Uri.encodeComponent(ref)}?recursive=1'),
  );
  if (isCancelled?.call() == true) throw const DownloadCancelled();
  if (tree == null || tree['truncated'] == true) return null;
  final rawTree = tree['tree'];
  if (rawTree is! List) return null;

  final blobs = <({String path, int? size, bool exec})>[];
  final skillDirs = <String>{};
  for (final raw in rawTree) {
    if (raw is! Map || raw['type'] != 'blob' || raw['path'] is! String) continue;
    if (raw['mode'] == '120000') continue;
    final p = raw['path'] as String;
    final sz = raw['size'] is int ? raw['size'] as int : null;
    final exec = raw['mode'] == '100755';
    blobs.add((path: p, size: sz, exec: exec));
    if (p == 'SKILL.md') {
      skillDirs.add('');
    } else if (p.endsWith('/SKILL.md')) {
      skillDirs.add(p.substring(0, p.length - '/SKILL.md'.length));
    }
  }

  String? picked;
  if (path != null) {
    final clean = path.replaceAll(RegExp(r'^/+|/+$'), '');
    if (skillDirs.contains(clean)) picked = clean;
  }
  if (picked == null && skill != null && skill.isNotEmpty) {
    if (skillDirs.contains('skills/$skill')) {
      picked = 'skills/$skill';
    } else if (skillDirs.contains(skill)) {
      picked = skill;
    } else {
      final matching = skillDirs.where((d) => d.endsWith('/$skill')).toList()
        ..sort((a, b) => a.length.compareTo(b.length));
      if (matching.isNotEmpty) picked = matching.first;
    }
  }
  if (picked == null) return null;

  final blobByPath = <String, ({int? size, bool exec})>{
    for (final b in blobs) b.path: (size: b.size, exec: b.exec),
  };
  final bytesByPath = <String, Uint8List>{};

  Future<Uint8List?> fetchBlob(String repoPath) async {
    final cached = bytesByPath[repoPath];
    if (cached != null) return cached;
    final blob = blobByPath[repoPath];
    if (blob == null) return null;
    final downloaded = await _downloadSkillBlobsParallel(
      [(rel: repoPath, url: _rawGitHubUri(owner, repo, ref, repoPath), size: blob.size)],
      maxTotalBytes: skillDownloadMaxBytes,
      isCancelled: isCancelled,
    );
    if (downloaded.isEmpty) return null;
    final bytes = downloaded.first.$2;
    bytesByPath[repoPath] = bytes;
    return bytes;
  }

  final source = SkillCollectionSource(
    availableSkillDirs: skillDirs.toList(),
    readSkillMd: (dir) async {
      final bytes = await fetchBlob(dir.isEmpty ? 'SKILL.md' : '$dir/SKILL.md');
      return bytes == null ? null : utf8.decode(bytes, allowMalformed: true);
    },
    readSkillDir: (dir) async {
      final prefix = dir.isEmpty ? '' : '$dir/';
      final targets = <({String rel, String path, int? size, bool exec})>[];
      for (final b in blobs) {
        if (!b.path.startsWith(prefix)) continue;
        final rel = b.path.substring(prefix.length);
        if (rel.isEmpty || rel.split('/').any((p) => p == '..' || p == '.')) continue;
        if (rel.split('/').contains('node_modules') || rel.split('/').contains('.git')) continue;
        targets.add((rel: rel, path: b.path, size: b.size, exec: b.exec));
      }
      if (targets.isEmpty) return null;
      final isMain = dir == picked;
      if (isMain) onStep?.call('Downloading…');
      final downloaded = await _downloadSkillBlobsParallel(
        [
          for (final t in targets)
            if (!bytesByPath.containsKey(t.path))
              (rel: t.rel, url: _rawGitHubUri(owner, repo, ref, t.path), size: t.size),
        ],
        maxTotalBytes: skillDownloadMaxBytes,
        onProgress: isMain ? onProgress : null,
        onFiles: isMain ? onFiles : null,
        isCancelled: isCancelled,
      );
      final dlByRel = {for (final d in downloaded) d.$1: d.$2};
      final out = <SkillSourceFile>[];
      for (final t in targets) {
        final bytes = bytesByPath[t.path] ?? dlByRel[t.rel];
        if (bytes == null) continue;
        bytesByPath[t.path] = bytes;
        out.add(SkillSourceFile(t.rel, bytes, executable: t.exec));
      }
      return out.isEmpty ? null : out;
    },
    readRepoFile: (repoPath) async {
      final blob = blobByPath[repoPath];
      if (blob == null) return null;
      final bytes = await fetchBlob(repoPath);
      return bytes == null ? null : (bytes, blob.exec);
    },
  );
  final planned = await planSkillCollection(
    source,
    mainDir: picked,
    alreadyInstalled: (name) => installedSkillNameExists(oursDir, name),
  );
  if (planned.isEmpty) return null;
  onStep?.call('Saving…');
  return _writeSkillPlan(
    oursDir,
    planned,
    storeOrigin: storeOrigin,
    replaceExisting: replaceExisting,
    renameToUnique: renameToUnique,
    desiredName: desiredName,
    onInstalled: onInstalled,
  );
}

/// Skill-only fallback when a repo archive exceeds [skillDownloadMaxBytes]: downloads only the skill's folder via
/// GitHub's contents API.
Future<String?> _installSkillFolderFromGitHubApi(
  Directory oursDir, {
  required String owner,
  required String repo,
  required String ref,
  String? skill,
  String? path,
  String? storeOrigin,
  void Function(int received, int? total)? onProgress,
  void Function(int done, int total)? onFiles,
  bool replaceExisting = false,
  bool Function()? isCancelled,
  bool renameToUnique = false,
  String? desiredName,
  void Function(SkillInstalledPart part)? onInstalled,
}) async {
  String? folder = path?.replaceAll(RegExp(r'^/+|/+$'), '');
  final availableDirs = <String>[];
  if (folder == null && skill != null) {
    final candidates = ['skills/$skill', skill];
    for (final c in candidates) {
      final list = await _githubList(Uri.parse('$githubApiBase/repos/$owner/$repo/contents/$c?ref=${Uri.encodeQueryComponent(ref)}'));
      if (list != null && list.any((e) => e is Map && e['name'] == 'SKILL.md')) {
        folder = c;
        break;
      }
    }
  }
  try {
    final tree = await _githubJson(Uri.parse('$githubApiBase/repos/$owner/$repo/git/trees/${Uri.encodeComponent(ref)}?recursive=1'));
    final entries = tree?['tree'];
    if (entries is List) {
      for (final e in entries) {
        if (e is! Map || e['type'] != 'blob' || e['path'] is! String) continue;
        final p = e['path'] as String;
        if (p == 'SKILL.md' || p.endsWith('/SKILL.md')) {
          final dir = p == 'SKILL.md' ? '' : p.substring(0, p.length - '/SKILL.md'.length);
          if (!availableDirs.contains(dir)) availableDirs.add(dir);
          if (folder == null && skill != null && (dir == skill || dir.endsWith('/$skill'))) folder = dir;
        }
      }
    }
  } on Object {
    // Contents API still works when the tree endpoint does not.
  }
  if (folder == null) return null;
  if (!availableDirs.contains(folder)) availableDirs.add(folder);

  Future<List<({String rel, Uri url, int? size})>> queueForDir(String dir) async {
    final queued = <({String rel, Uri url, int? size})>[];
    Future<void> walk(String current, String relPrefix) async {
      if (isCancelled?.call() == true) throw const DownloadCancelled();
      final endpoint = current.isEmpty
          ? '$githubApiBase/repos/$owner/$repo/contents?ref=${Uri.encodeQueryComponent(ref)}'
          : '$githubApiBase/repos/$owner/$repo/contents/$current?ref=${Uri.encodeQueryComponent(ref)}';
      final entries = await _githubList(Uri.parse(endpoint));
      if (entries == null) return;
      for (final raw in entries) {
        if (raw is! Map) continue;
        final type = raw['type'];
        final name = raw['name'];
        final itemPath = raw['path'];
        if (name is! String || itemPath is! String) continue;
        if (name == '.' || name == '..' || name.contains('/') || name.contains('\\')) continue;
        if (name == 'node_modules' || name == '.git') continue;
        final rel = relPrefix.isEmpty ? name : '$relPrefix/$name';
        if (type == 'dir') {
          await walk(itemPath, rel);
        } else if (type == 'file' && raw['download_url'] is String) {
          final sz = raw['size'] is int ? raw['size'] as int : null;
          queued.add((rel: rel, url: Uri.parse(raw['download_url'] as String), size: sz));
        }
      }
    }

    await walk(dir, '');
    return queued;
  }

  final downloadedDirs = <String, List<SkillSourceFile>>{};
  Future<List<SkillSourceFile>> readDir(String dir) async {
    final cached = downloadedDirs[dir];
    if (cached != null) return cached;
    final queued = await queueForDir(dir);
    final isMain = dir == folder;
    final files = queued.isEmpty
        ? <(String, Uint8List)>[]
        : await _downloadSkillBlobsParallel(
            queued,
            maxTotalBytes: skillDownloadMaxBytes,
            onProgress: isMain ? onProgress : null,
            onFiles: isMain ? onFiles : null,
            isCancelled: isCancelled,
          );
    final exec = {for (final q in queued) q.rel: false};
    final out = [for (final f in files) SkillSourceFile(f.$1, f.$2, executable: exec[f.$1] ?? false)];
    downloadedDirs[dir] = out;
    return out;
  }

  final source = SkillCollectionSource(
    availableSkillDirs: availableDirs,
    readSkillMd: (dir) async {
      final files = await readDir(dir);
      final md = files.where((f) => f.rel == 'SKILL.md').firstOrNull;
      return md == null ? null : utf8.decode(md.bytes, allowMalformed: true);
    },
    readSkillDir: (dir) async {
      final files = await readDir(dir);
      return files.isEmpty ? null : files;
    },
    readRepoFile: (repoPath) async {
      final raw = await _githubJson(
        Uri.parse('$githubApiBase/repos/$owner/$repo/contents/${repoPath.split('/').map(Uri.encodeComponent).join('/')}?ref=${Uri.encodeQueryComponent(ref)}'),
      );
      final url = raw?['download_url'];
      if (url is! String) return null;
      final bytes = await downloadCapped(Uri.parse(url), isCancelled: isCancelled, max: skillDownloadMaxBytes);
      return (bytes, false);
    },
  );
  final planned = await planSkillCollection(
    source,
    mainDir: folder,
    alreadyInstalled: (name) => installedSkillNameExists(oursDir, name),
  );
  if (planned.isEmpty) return null;
  return _writeSkillPlan(
    oursDir,
    planned,
    storeOrigin: storeOrigin,
    replaceExisting: replaceExisting,
    renameToUnique: renameToUnique,
    desiredName: desiredName,
    onInstalled: onInstalled,
  );
}

/// Installs one skill out of a GitHub repo archive ([bytes], tar.gz) into [oursDir]: the folder whose SKILL.md is
/// named [skill], else the folder at [path] (a repo-relative folder), else the archive's only skill. Returns its folder
/// name, or null when no such skill is in it.
Future<String?> installSkillTarGzBytes(
  Directory oursDir,
  Uint8List bytes, {
  String? skill,
  String? path,
  String? storeOrigin,
  bool replaceExisting = false,
  bool renameToUnique = false,
  String? desiredName,
  void Function(SkillInstalledPart part)? onInstalled,
}) async {
  // gzip's last four bytes declare the unpacked size (mod 4 GiB): refuse a bomb before inflating it
  if (bytes.length < 18) return null;
  final declared = bytes[bytes.length - 4] | (bytes[bytes.length - 3] << 8) | (bytes[bytes.length - 2] << 16) |
      (bytes[bytes.length - 1] << 24);
  if (declared > skillZipMaxUncompressedBytes) return null;
  final List<(String, Uint8List, int)> entries;
  try {
    entries = await Isolate.run(() {
      final tar = TarDecoder().decodeBytes(GZipDecoder().decodeBytes(bytes));
      return [
        for (final f in tar.files)
          if (f.isFile && !f.isSymbolicLink) (f.name.replaceAll('\\', '/'), Uint8List.fromList(f.content), f.unixPermissions),
      ];
    });
  } catch (_) {
    return null;
  }
  // every path inside GitHub's archive starts with "<repo>-<ref>/"
  String inner(String name) {
    final slash = name.indexOf('/');
    return slash < 0 ? '' : name.substring(slash + 1);
  }

  final filesByPath = <String, (Uint8List, int)>{};
  for (final f in entries) {
    final name = inner(f.$1).replaceAll(RegExp(r'^/+'), '');
    final parts = name.split('/');
    if (name.isEmpty || parts.any((p) => p.isEmpty || p == '.' || p == '..')) continue;
    filesByPath[name] = (f.$2, f.$3);
  }
  final roots = <String, String>{}; // folder -> SKILL.md name
  for (final e in filesByPath.entries) {
    if (e.key == 'SKILL.md' || e.key.endsWith('/SKILL.md')) {
      final folder = e.key == 'SKILL.md' ? '' : e.key.substring(0, e.key.length - '/SKILL.md'.length);
      roots[folder] = skillNameFromContent(utf8.decode(e.value.$1, allowMalformed: true)) ?? '';
    }
  }
  String? root;
  if (skill != null) root = roots.entries.where((e) => e.value == skill).firstOrNull?.key;
  if (root == null && path != null) {
    final wanted = path.replaceAll(RegExp(r'^/+|/+$'), '');
    if (roots.containsKey(wanted)) root = wanted;
  }
  if (root == null && skill == null && path == null && roots.length == 1) root = roots.keys.single;
  if (root == null) return null;
  final mainDir = root;
  final source = SkillCollectionSource(
    availableSkillDirs: roots.keys.toList(),
    readSkillMd: (dir) async {
      final entry = filesByPath[dir.isEmpty ? 'SKILL.md' : '$dir/SKILL.md'];
      return entry == null ? null : utf8.decode(entry.$1, allowMalformed: true);
    },
    readSkillDir: (dir) async {
      final prefix = dir.isEmpty ? '' : '$dir/';
      final out = <SkillSourceFile>[];
      for (final e in filesByPath.entries) {
        if (!e.key.startsWith(prefix)) continue;
        final rel = e.key.substring(prefix.length);
        if (rel.isEmpty || rel.split('/').any((p) => p == '..' || p == '.')) continue;
        out.add(SkillSourceFile(rel, e.value.$1, executable: (e.value.$2 & 0x49) != 0));
      }
      return out;
    },
    readRepoFile: (repoPath) async {
      final entry = filesByPath[repoPath];
      if (entry == null) return null;
      return (entry.$1, (entry.$2 & 0x49) != 0);
    },
  );
  final planned = await planSkillCollection(
    source,
    mainDir: mainDir,
    alreadyInstalled: (name) => installedSkillNameExists(oursDir, name),
  );
  if (planned.isEmpty) return null;
  return _writeSkillPlan(
    oursDir,
    planned,
    storeOrigin: storeOrigin,
    replaceExisting: replaceExisting,
    renameToUnique: renameToUnique,
    desiredName: desiredName,
    onInstalled: onInstalled,
  );
}

/// Installs [skill] (or the folder at [path], or the only skill) from GitHub repo [owner]/[repo] at [ref] (a commit,
/// or HEAD) into [oursDir]. Falls back to a skill-folder-only fetch when the repo archive exceeds 50 MB.
Future<String?> installSkillFromGitHub(
  Directory oursDir, {
  required String owner,
  required String repo,
  String ref = 'HEAD',
  String? skill,
  String? path,
  String? storeOrigin,
  void Function(int received, int? total)? onProgress,
  void Function(int done, int total)? onFiles,
  void Function(String step)? onStep,
  bool Function()? isCancelled,
  bool replaceExisting = false,
  bool renameToUnique = false,
  String? desiredName,
  void Function(SkillInstalledPart part)? onInstalled,
}) async {
  if (!isValidGitHubSegment(owner) || !isValidGitHubSegment(repo)) {
    throw const FormatException('Invalid GitHub owner or repository name.');
  }
  final cleanRef = sanitizeGitRef(ref);
  if (cleanRef == null) throw const FormatException('Invalid GitHub ref.');

  try {
    final fast = await _tryInstallSkillFromTree(
      oursDir,
      owner: owner,
      repo: repo,
      ref: cleanRef,
      skill: skill,
      path: path,
      storeOrigin: storeOrigin,
      onProgress: onProgress,
      onFiles: onFiles,
      onStep: onStep,
      isCancelled: isCancelled,
      replaceExisting: replaceExisting,
      renameToUnique: renameToUnique,
      desiredName: desiredName,
      onInstalled: onInstalled,
    );
    if (fast != null) return fast;
  } on DownloadCancelled {
    rethrow;
  } on HttpException catch (e) {
    if (e.message == 'too large') rethrow;
    // Fall back to the repository tarball on transient or rate-limited raw/tree responses.
  }

  onStep?.call('Downloading…');
  final url = Uri.parse('$githubArchiveBase/$owner/$repo/tar.gz/$cleanRef');
  try {
    final bytes = await downloadCapped(url, onProgress: onProgress, isCancelled: isCancelled);
    onStep?.call('Unpacking…');
    return await installSkillTarGzBytes(
      oursDir,
      bytes,
      skill: skill,
      path: path,
      storeOrigin: storeOrigin,
      replaceExisting: replaceExisting,
      renameToUnique: renameToUnique,
      desiredName: desiredName,
      onInstalled: onInstalled,
    );
  } on HttpException catch (e) {
    if (e.message != 'too large') rethrow;
    onStep?.call('Fetching skill files…');
    return _installSkillFolderFromGitHubApi(
      oursDir,
      owner: owner,
      repo: repo,
      ref: cleanRef,
      skill: skill,
      path: path,
      storeOrigin: storeOrigin,
      onProgress: onProgress,
      onFiles: onFiles,
      replaceExisting: replaceExisting,
      isCancelled: isCancelled,
      renameToUnique: renameToUnique,
      desiredName: desiredName,
      onInstalled: onInstalled,
    );
  }
}

/// The mark for skills that only open when invoked explicitly via `/name`.
const skillsTypeOnlyText = 'Runs only when you type /name';

/// What to do when adding a skill whose name already exists locally.
enum DuplicateSkillChoice { replace, keepBoth, cancel }

/// Asks how to handle installing a skill named [name] when a folder with that name already exists.
Future<DuplicateSkillChoice> promptDuplicateSkillChoice(BuildContext context, String name) async {
  final choice = await showDialog<DuplicateSkillChoice>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      constraints: const BoxConstraints(maxWidth: 420),
      title: Text('"$name" is already installed'),
      content: const Text('Replace the existing skill, or keep both copies?'),
      actions: [
        AppButton(
          label: skillsCancelLabel,
          dense: true,
          onTap: () => Navigator.pop(dialogContext, DuplicateSkillChoice.cancel),
        ),
        AppButton(
          label: 'Keep both',
          dense: true,
          onTap: () => Navigator.pop(dialogContext, DuplicateSkillChoice.keepBoth),
        ),
        AppButton(
          label: 'Replace',
          dense: true,
          onTap: () => Navigator.pop(dialogContext, DuplicateSkillChoice.replace),
        ),
      ],
    ),
  );
  return choice ?? DuplicateSkillChoice.cancel;
}

/// The shared "Add from link…" dialog used by both Store -> Installed and Settings -> Skills.
/// Shows a live link classification preview, validates before downloading, pins GitHub commits,
/// records `.runmyai-skill.json` and `skill_prints.json`, and displays a success message when added.
Future<void> showAddFromLinkDialog(
  BuildContext context,
  WidgetRef ref, {
  VoidCallback? onAdded,
}) async {
  final controller = TextEditingController();
  var error = '';
  var step = '';
  var working = false;
  var cancelled = false;
  String? preview;

  String? folderNameFor(LinkTarget target) => switch (target) {
    GitHubSkillLink(:final skill) when skill != null => skill,
    GitHubSkillLink(:final path) when path != null => path.split('/').where((s) => s.isNotEmpty).lastOrNull,
    _ => null,
  };

  Future<String?> addText(
    BuildContext dialogContext,
    String text,
    void Function(String) onStep,
  ) async {
    final target = classifyLink(text);
    if (target == null) return addLinkNothingText;
    final dataDir = ref.read(storageProvider).dir;
    final ours = oursSkillsDir(dataDir);
    var replaceExisting = false;
    final expected = folderNameFor(target);
    if (expected != null && Directory('${ours.path}${Platform.pathSeparator}$expected').existsSync()) {
      if (!dialogContext.mounted) return null;
      final choice = await promptDuplicateSkillChoice(dialogContext, expected);
      if (choice == DuplicateSkillChoice.cancel) return '';
      replaceExisting = choice == DuplicateSkillChoice.replace;
    }
    try {
      String? added;
      final installedParts = <SkillInstalledPart>[];
      late SkillMeta baseMeta;
      switch (target) {
        case GitHubSkillLink(:final owner, :final repo, ref: final gitRef, :final path, :final skill):
          onStep('Resolving version…');
          final pinned = await resolveGitHubCommit(owner, repo, ref: gitRef);
          if (cancelled) throw const DownloadCancelled();
          final effectiveRef = pinned ?? gitRef;
          onStep('Downloading…');
          added = await installSkillFromGitHub(
            ours,
            owner: owner,
            repo: repo,
            ref: effectiveRef,
            skill: skill,
            path: path,
            storeOrigin: 'link',
            onStep: onStep,
            isCancelled: () => cancelled,
            replaceExisting: replaceExisting,
            onInstalled: installedParts.add,
          );
          if (added == null) return addLinkNothingText;
          baseMeta = SkillMeta(
            source: 'github:$owner/$repo',
            ref: gitRef,
            commit: pinned ?? '',
            path: path,
            skill: skill,
            origin: 'link',
          );
        case SkillZipLink(:final url, :final path):
          onStep(url != null ? 'Downloading zip…' : 'Reading zip…');
          final Uint8List bytes = url != null
              ? await downloadCapped(url, isCancelled: () => cancelled)
              : await File(path!).readAsBytes();
          onStep('Unpacking…');
          added = await installSkillZipBytes(
            ours,
            bytes,
            storeOrigin: url != null ? 'link' : null,
            replaceExisting: replaceExisting,
            onInstalled: installedParts.add,
          );
          if (added == null) return addLinkNothingText;
          baseMeta = SkillMeta(source: url?.toString(), skill: added, origin: url != null ? 'link' : null);
        case SkillFolderLink(:final path):
          onStep('Copying folder…');
          added = await installSkillFolder(
            ours,
            Directory(path),
            replaceExisting: replaceExisting,
            onInstalled: installedParts.add,
          );
          if (added == null) return addLinkNothingText;
          baseMeta = SkillMeta(source: path, skill: added);
      }
      final folder = '${ours.path}${Platform.pathSeparator}$added';
      final mainMeta = metaWithInstalledParts(baseMeta, installedParts);
      writeSkillMeta(folder, mainMeta);
      writeCompanionSkillMetas(mainMeta, installedParts);
      for (final part in installedParts) {
        await ref.read(skillPrintsProvider).save(part.folderPath);
      }
      await ref.read(skillInstallFinisherProvider).finish(installedParts);
      ref.invalidate(installedSkillsProvider);
      ref.invalidate(installedThingsProvider);
      ref.invalidate(installedStandingProvider);
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Added skill "$added".')));
      }
      onAdded?.call();
      return null;
    } on DownloadCancelled {
      return 'Cancelled.';
    } on FormatException {
      return addLinkNothingText;
    } catch (e) {
      return "Couldn't add it: $e";
    }
  }

  await showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (dialogContext) => StatefulBuilder(
      builder: (context, setDialog) {
        final c = context.colors;
        Future<void> add() async {
          cancelled = false;
          setDialog(() {
            working = true;
            error = '';
            step = 'Checking…';
          });
          final failure = await addText(dialogContext, controller.text, (s) {
            if (dialogContext.mounted) setDialog(() => step = s);
          });
          if (!dialogContext.mounted) return;
          if (failure == null) {
            Navigator.pop(dialogContext);
          } else if (failure.isEmpty) {
            setDialog(() {
              working = false;
              step = '';
            });
          } else {
            setDialog(() {
              working = false;
              step = '';
              error = failure;
            });
          }
        }

        return AlertDialog(
          constraints: const BoxConstraints(maxWidth: 480),
          title: const Text(addFromLinkTitle),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              TextField(
                key: const Key('add-link-field'),
                controller: controller,
                autofocus: true,
                enabled: !working,
                decoration: const InputDecoration(
                  labelText: addLinkFieldLabel,
                  hintText: 'A GitHub or skills.sh link, a zip, or a folder',
                  isDense: true,
                ),
                onChanged: (v) => setDialog(() {
                  preview = describeLink(v);
                  error = '';
                }),
                onSubmitted: (_) => working ? null : add(),
              ),
              if (preview != null && !working) ...[
                const SizedBox(height: 8),
                Text(preview!, key: const Key('add-link-preview'), style: TextStyle(fontSize: FontSizes.ui, color: c.textMuted)),
              ],
              if (working && step.isNotEmpty) ...[
                const SizedBox(height: 10),
                Row(
                  children: [
                    const SizedBox.square(dimension: 14, child: CircularProgressIndicator(strokeWidth: 2)),
                    const SizedBox(width: 8),
                    Text(step, style: TextStyle(fontSize: FontSizes.ui, color: c.textSecondary)),
                  ],
                ),
              ],
              if (error.isNotEmpty) ...[
                const SizedBox(height: 12),
                Text(error, key: const Key('add-link-error'), style: TextStyle(fontSize: FontSizes.ui, color: c.danger)),
              ],
            ],
          ),
          actions: [
            AppButton(
              label: 'Cancel',
              dense: true,
              onTap: () {
                if (working) {
                  cancelled = true;
                } else {
                  Navigator.pop(dialogContext);
                }
              },
            ),
            AppButton(
              key: const Key('add-link-confirm'),
              label: working ? 'Adding…' : 'Add',
              dense: true,
              onTap: working ? null : add,
            ),
          ],
        );
      },
    ),
  );
  controller.dispose();
}

class SkillsSection extends ConsumerStatefulWidget {
  const SkillsSection({super.key, this.storeMode = false, this.onBrowseStore});

  /// When true (Store -> Installed), shows installed and project skills without Ask-the-model or env tools.
  final bool storeMode;

  /// Optional callback to jump to Store -> Skills from the empty state.
  final VoidCallback? onBrowseStore;

  @override
  ConsumerState<SkillsSection> createState() => _SkillsSectionState();
}

class _SkillsSectionState extends ConsumerState<SkillsSection> {
  final _search = TextEditingController();
  List<SkillCommand> _ours = const [];
  List<({String folder, List<SkillCommand> skills})> _projects = const [];
  final _expandedProjects = <String, bool>{};
  var _loading = true;
  var _unavailable = false;
  var _query = '';
  var _envOpen = false;
  var _envBusy = false;
  int? _envSizeBytes;
  List<String>? _envPackages;

  static bool _sameSkillPaths(List<SkillCommand> a, List<SkillCommand> b) {
    final pa = {for (final s in a) s.skillPath};
    final pb = {for (final s in b) s.skillPath};
    return pa.length == pb.length && pa.containsAll(pb);
  }

  /// Skills whose needs are installing right now (by name).
  final _installing = <String>{};

  Directory _oursDir() => Directory('${ref.read(storageProvider).dir.path}/skills');

  SkillsEnv _skillsEnv() => ref.read(skillsEnvProvider);

  String _effectiveOrigin(SkillCommand skill) =>
      skillOriginFor(File(skill.skillPath).parent.path, skill.storeOrigin);

  Future<void> _loadEnvInfo() async {
    final env = _skillsEnv();
    final size = await env.diskSizeBytes();
    final pkgs = await env.listPackages();
    if (!mounted) return;
    setState(() {
      _envSizeBytes = size;
      _envPackages = pkgs;
    });
  }

  Future<void> _resetEnv() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        constraints: const BoxConstraints(maxWidth: 420),
        title: const Text('Reset skills Python environment?'),
        content: const Text('This deletes the shared Python packages folder. Skills will ask to install their packages again when needed.'),
        actions: [
          AppButton(label: skillsCancelLabel, dense: true, onTap: () => Navigator.pop(dialogContext, false)),
          AppButton(label: 'Reset', dense: true, onTap: () => Navigator.pop(dialogContext, true)),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() => _envBusy = true);
    try {
      await _skillsEnv().reset();
      await _loadEnvInfo();
      await _load();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Skills Python environment reset.')));
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Could not reset environment: $e')));
      }
    } finally {
      if (mounted) setState(() => _envBusy = false);
    }
  }

  Future<void> _install(SkillCommand skill) async {
    if (_installing.contains(skill.name)) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) {
        final c = dialogContext.colors;
        return AlertDialog(
          constraints: const BoxConstraints(maxWidth: 440),
          title: Text('Install what "${skill.name}" needs?'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (skill.needsMissingPython.isNotEmpty) ...[
                Text('Python packages to install:', style: TextStyle(fontSize: FontSizes.ui, fontWeight: FontWeight.w500, color: c.text)),
                const SizedBox(height: 6),
                for (final n in skill.needsMissingPython)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 2),
                    child: Text(
                      n.package == n.module ? '• ${n.package}' : '• ${n.package} (import ${n.module})',
                      style: TextStyle(fontSize: FontSizes.ui, color: c.textSecondary),
                    ),
                  ),
              ],
              if (skill.needsMissingNode.isNotEmpty) ...[
                if (skill.needsMissingPython.isNotEmpty) const SizedBox(height: 10),
                Text('Node packages to install:', style: TextStyle(fontSize: FontSizes.ui, fontWeight: FontWeight.w500, color: c.text)),
                const SizedBox(height: 6),
                for (final n in skill.needsMissingNode)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 2),
                    child: Text('• ${n.name}', style: TextStyle(fontSize: FontSizes.ui, color: c.textSecondary)),
                  ),
              ],
              if (skill.needsMissingPrograms.isNotEmpty) ...[
                if (skill.needsMissingPython.isNotEmpty || skill.needsMissingNode.isNotEmpty) const SizedBox(height: 10),
                Text('Programs missing:', style: TextStyle(fontSize: FontSizes.ui, fontWeight: FontWeight.w500, color: c.text)),
                const SizedBox(height: 4),
                for (final p in skill.needsMissingPrograms) ...[
                  () {
                    final line = skill.needsProgramLines.where((l) => l.program == p).firstOrNull?.line;
                    return Text(
                      line == null ? '• $p' : '• $p — $line',
                      style: TextStyle(fontSize: FontSizes.ui, color: c.textMuted),
                    );
                  }(),
                ],
              ],
            ],
          ),
          actions: [
            AppButton(label: skillsCancelLabel, dense: true, onTap: () => Navigator.pop(dialogContext, false)),
            AppButton(
              key: const Key('skill-needs-install-confirm'),
              label: skillsInstallLabel,
              dense: true,
              onTap: () => Navigator.pop(dialogContext, true),
            ),
          ],
        );
      },
    );
    if (confirmed != true || !mounted) return;
    setState(() => _installing.add(skill.name));
    try {
      final folder = File(skill.skillPath).parent.path;
      await ref.read(skillInstallFinisherProvider).finish([
        SkillInstalledPart(
          folderPath: folder,
          folderName: _basename(folder),
          repoPath: null,
          companion: false,
          repoFiles: const [],
        ),
      ]);
      await _load();
      if (_envOpen) unawaited(_loadEnvInfo());
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Installed what "${skill.name}" needs.')));
      }
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text(skillsInstallFailedText)));
      }
    } finally {
      if (mounted) setState(() => _installing.remove(skill.name));
    }
  }

  Future<void> _addSkillKey(String keyName) async {
    final saved = await showAddKeyDialog(context, ref, suggestedName: keyName);
    if (!saved || !mounted) return;
    ref.invalidate(installedSkillsProvider);
    ref.invalidate(installedThingsProvider);
    ref.invalidate(installedStandingProvider);
    await _load();
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Saved key $keyName.')));
    }
  }

  /// What the Store says about [skill] when it came from the Store; null otherwise.
  ({StoreStanding standing, StoreEntry? entry})? _standing(SkillCommand skill) {
    final origin = skillStoreOrigin(_effectiveOrigin(skill));
    return origin == null ? null : ref.watch(installedStandingProvider).value?[origin.id];
  }

  String _shadowedText(SkillCommand skill, bool isOurs) {
    final projectHasSameName = _projects.any((g) => g.skills.any((s) => s.name == skill.name));
    return (isOurs && !projectHasSameName) ? skillsNotUsedOtherText : skillsNotUsedText;
  }

  void _askModel() {
    ref.read(sectionProvider.notifier).select(Section.chat);
    typeIntoMessageBox(askModelPromptText);
    focusMessageBox();
  }

  Future<void> _onDrop(List<String> paths) async {
    var added = false;
    final allParts = <SkillInstalledPart>[];
    for (final path in paths) {
      try {
        final parts = <SkillInstalledPart>[];
        String? name;
        if (Directory(path).existsSync()) {
          name = await installSkillFolder(_oursDir(), Directory(path), onInstalled: parts.add);
        } else if (path.toLowerCase().endsWith('.zip')) {
          name = await installSkillZipBytes(_oursDir(), await File(path).readAsBytes(), onInstalled: parts.add);
        }
        if (name == null) continue;
        added = true;
        final folder = '${_oursDir().path}${Platform.pathSeparator}$name';
        final mainMeta = metaWithInstalledParts(SkillMeta(skill: name), parts);
        writeSkillMeta(folder, mainMeta);
        writeCompanionSkillMetas(mainMeta, parts);
        for (final part in parts) {
          await ref.read(skillPrintsProvider).save(part.folderPath);
        }
        allParts.addAll(parts);
      } catch (_) {
        // One bad drop never blocks the others.
      }
    }
    if (added) {
      await ref.read(skillInstallFinisherProvider).finish(allParts);
      ref.invalidate(installedSkillsProvider);
      ref.invalidate(installedThingsProvider);
      await _load();
    }
  }

  @override
  void initState() {
    super.initState();
    _load();
    ref.listenManual(installedSkillsProvider, (_, _) => _load());
    ref.listenManual(skillInstallingProvider, (_, _) => _load());
  }

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  /// The known project folders (the chats' main folders, in first-seen order).
  List<String> _projectFolders() {
    final folders = <String>[];
    for (final chat in ref.read(chatsProvider).chats) {
      final folder = chat.mainFolder;
      if (folder != null && folder.isNotEmpty && !folders.contains(folder)) folders.add(folder);
    }
    return folders;
  }

  Future<void> _load() async {
    final client = ref.read(harnessChatClientProvider);
    if (client == null) {
      if (mounted) {
        setState(() {
          _unavailable = true;
          _loading = false;
        });
      }
      return;
    }
    try {
      final ours = await client.getSkills(includeDisabled: true);
      final projects = <({String folder, List<SkillCommand> skills})>[];
      for (final folder in _projectFolders()) {
        final items = await client.getSkills(folder: folder, includeDisabled: true);
        final own = [for (final s in items) if (s.sourceLabel != 'ours') s];
        if (own.isNotEmpty) projects.add((folder: folder, skills: own));
      }
      if (!mounted) return;
      final loadedOurs = [for (final s in ours) if (s.sourceLabel == 'ours') s];
      final cachedOurs = ref.read(installedSkillsProvider).value;
      if (cachedOurs != null &&
          (cachedOurs.length != loadedOurs.length ||
              !_sameSkillPaths(cachedOurs, loadedOurs))) {
        ref.invalidate(installedSkillsProvider);
        ref.invalidate(installedThingsProvider);
        ref.invalidate(installedStandingProvider);
      }
      setState(() {
        _ours = loadedOurs;
        _projects = projects;
        _loading = false;
        _unavailable = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _unavailable = true;
        _loading = false;
      });
    }
  }

  Future<void> _toggle(SkillCommand skill, {required bool isOurs, String? folder, required bool enabled}) async {
    ref.read(prefsProvider.notifier).setSkillDisabled(skill.name, disabled: !enabled, projectFolder: isOurs ? null : folder);
    await ref.read(chatSettingsProvider.notifier).pushAllNow();
  }

  Future<void> _delete(SkillCommand skill) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Delete "${skill.name}"?'),
        content: const Text('Its folder will be moved to trash. You can undo right after.'),
        actions: [
          AppButton(
            key: const Key('skill-delete-cancel'),
            label: skillsCancelLabel,
            dense: true,
            onTap: () => Navigator.pop(context, false),
          ),
          AppButton(
            key: const Key('skill-delete-confirm'),
            label: skillsDeleteLabel,
            dense: true,
            onTap: () => Navigator.pop(context, true),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    final folder = File(skill.skillPath).parent.path;
    final dataDir = ref.read(storageProvider).dir;
    String? trashPath;
    var deleted = false;
    try {
      trashPath = await moveSkillToTrash(dataDir, folder);
      deleted = true;
    } catch (_) {
      try {
        await deleteSkillFolder(folder);
        deleted = true;
      } catch (_) {
        deleted = !Directory(folder).existsSync() && !FileSystemEntity.isLinkSync(folder);
      }
    }
    if (!deleted) return;
    final wasDisabled = ref.read(prefsProvider).skillDisabled(skill.name);
    ref.read(prefsProvider.notifier).setSkillDisabled(skill.name, disabled: false);
    ref.invalidate(installedSkillsProvider);
    ref.invalidate(installedThingsProvider);
    ref.invalidate(installedStandingProvider);
    await _load();
    if (mounted && trashPath != null) {
      final savedTrash = trashPath;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Deleted "${skill.name}".'),
          action: SnackBarAction(
            label: 'Undo',
            onPressed: () async {
              try {
                await restoreSkillFromTrash(savedTrash, folder);
                if (wasDisabled) ref.read(prefsProvider.notifier).setSkillDisabled(skill.name, disabled: true);
                ref.invalidate(installedSkillsProvider);
                ref.invalidate(installedThingsProvider);
                ref.invalidate(installedStandingProvider);
                await _load();
              } catch (_) {
                if (mounted) {
                  ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Could not restore that skill.')));
                }
              }
            },
          ),
        ),
      );
    }
  }

  bool _matches(SkillCommand skill) {
    final q = _query.trim().toLowerCase();
    if (q.isEmpty) return true;
    return skill.name.toLowerCase().contains(q) || skill.description.toLowerCase().contains(q);
  }

  static String _formatBytes(int bytes) {
    if (bytes >= 1024 * 1024 * 1024) return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(1)} GB';
    if (bytes >= 1024 * 1024) return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    if (bytes >= 1024) return '${(bytes / 1024).toStringAsFixed(0)} KB';
    return '$bytes B';
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final prefs = ref.watch(prefsProvider);
    if (_loading) return const SizedBox.shrink();
    if (_unavailable) {
      return Text(skillsUnavailableText, style: TextStyle(fontSize: FontSizes.body, color: c.textMuted));
    }
    final ours = [for (final s in _ours) if (_matches(s)) s];
    final projects = [
      for (final g in _projects)
        (folder: g.folder, skills: [for (final s in g.skills) if (_matches(s)) s]),
    ];
    final anyTotal = _ours.isNotEmpty || _projects.any((g) => g.skills.isNotEmpty);
    final anyRows = ours.isNotEmpty || projects.any((g) => g.skills.isNotEmpty);
    final defaultProjectExpanded = _projects.length < 3;
    return DropTarget(
      onDragDone: (details) => _onDrop([for (final f in details.files) f.path]),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (!widget.storeMode) ...[
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                AppButton(
                  key: const Key('skill-ask-model'),
                  label: skillsAskModelLabel,
                  dense: true,
                  onTap: _askModel,
                ),
              ],
            ),
            const SizedBox(height: 12),
            _envPanel(c),
            const SizedBox(height: 12),
          ],
          TextField(
            key: const Key('skill-search'),
            controller: _search,
            decoration: InputDecoration(
              hintText: skillsSearchHint,
              isDense: true,
              suffixIcon: _query.isNotEmpty
                  ? IconButton(
                      icon: const Icon(Icons.close, size: 16),
                      tooltip: 'Clear search',
                      onPressed: () => setState(() {
                        _search.clear();
                        _query = '';
                      }),
                    )
                  : null,
            ),
            onChanged: (v) => setState(() => _query = v),
          ),
          const SizedBox(height: 12),
          if (!anyTotal)
            _emptyState(c)
          else if (!anyRows)
            Row(
              children: [
                Text('No skills match "${_query.trim()}".', style: TextStyle(fontSize: FontSizes.body, color: c.textMuted)),
                const SizedBox(width: 8),
                AppButton(
                  label: 'Clear search',
                  dense: true,
                  onTap: () => setState(() {
                    _search.clear();
                    _query = '';
                  }),
                ),
              ],
            )
          else ...[
            if (ours.isNotEmpty) ...[
              for (final s in [
                for (final s in ours)
                  if (_standing(s)?.standing == StoreStanding.newer) s,
                for (final s in ours)
                  if (_standing(s)?.standing != StoreStanding.newer) s,
              ])
                _row(c, prefs, s, isOurs: true, folder: null),
            ],
            for (final g in projects)
              if (g.skills.isNotEmpty) ...[
                _projectGroup(c, prefs, g, defaultExpanded: defaultProjectExpanded || _query.trim().isNotEmpty),
              ],
          ],
        ],
      ),
    );
  }

  Widget _emptyState(AppColors c) => Container(
    width: double.infinity,
    padding: const EdgeInsets.all(16),
    decoration: BoxDecoration(
      border: Border.all(color: c.border),
      borderRadius: BorderRadius.circular(10),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(skillsNoneText, style: TextStyle(fontSize: FontSizes.body, fontWeight: FontWeight.w500, color: c.text)),
        const SizedBox(height: 4),
        Text(
          'Install one from the Store, or drop a skill folder or .zip here.',
          style: TextStyle(fontSize: FontSizes.ui, color: c.textMuted),
        ),
        if (widget.onBrowseStore != null) ...[
          const SizedBox(height: 10),
          AppButton(label: 'Browse Store', dense: true, onTap: widget.onBrowseStore),
        ],
      ],
    ),
  );

  Widget _envPanel(AppColors c) {
    final sizeLabel = _envSizeBytes == null ? '…' : _formatBytes(_envSizeBytes!);
    final packages = _envPackages ?? const [];
    return Container(
      decoration: BoxDecoration(
        border: Border.all(color: c.border),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          InkWell(
            key: const Key('skills-env-toggle'),
            borderRadius: BorderRadius.circular(10),
            onTap: () {
              final next = !_envOpen;
              setState(() => _envOpen = next);
              if (next) unawaited(_loadEnvInfo());
            },
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              child: Row(
                children: [
                  Icon(_envOpen ? Icons.expand_less : Icons.expand_more, size: 16, color: c.textMuted),
                  const SizedBox(width: 6),
                  Text('Skills environment', style: TextStyle(fontSize: FontSizes.ui, fontWeight: FontWeight.w500, color: c.text)),
                  const Spacer(),
                  if (_envSizeBytes != null) Text(sizeLabel, style: TextStyle(fontSize: FontSizes.small, color: c.textMuted)),
                ],
              ),
            ),
          ),
          if (_envOpen)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('Disk space used: $sizeLabel', style: TextStyle(fontSize: FontSizes.ui, color: c.textSecondary)),
                  const SizedBox(height: 6),
                  if (_envPackages == null)
                    Text('Loading packages…', style: TextStyle(fontSize: FontSizes.ui, color: c.textMuted))
                  else if (packages.isEmpty)
                    Text('No Python packages installed yet.', style: TextStyle(fontSize: FontSizes.ui, color: c.textMuted))
                  else
                    Wrap(
                      spacing: 6,
                      runSpacing: 4,
                      children: [for (final p in packages) _badge(c, p)],
                    ),
                  const SizedBox(height: 10),
                  AppButton(
                    key: const Key('skills-env-reset'),
                    label: _envBusy ? 'Resetting…' : 'Reset',
                    dense: true,
                    onTap: _envBusy || (_envSizeBytes ?? 0) == 0 ? null : _resetEnv,
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  Widget _projectGroup(
    AppColors c,
    Prefs prefs,
    ({String folder, List<SkillCommand> skills}) group, {
    required bool defaultExpanded,
  }) {
    final expanded = _expandedProjects[group.folder] ?? defaultExpanded;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        InkWell(
          onTap: () => setState(() => _expandedProjects[group.folder] = !expanded),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Row(
              children: [
                Icon(expanded ? Icons.expand_more : Icons.chevron_right, size: 16, color: c.textMuted),
                const SizedBox(width: 4),
                Text(_basename(group.folder), style: TextStyle(fontSize: FontSizes.body, fontWeight: FontWeight.w600, color: c.text)),
                const SizedBox(width: 6),
                Text('${group.skills.length}', style: TextStyle(fontSize: FontSizes.small, color: c.textMuted)),
              ],
            ),
          ),
        ),
        if (expanded)
          for (final s in group.skills) _row(c, prefs, s, isOurs: false, folder: group.folder),
      ],
    );
  }

  Widget _badge(AppColors c, String text, {Key? key, bool warn = false}) => Container(
    key: key,
    padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
    decoration: BoxDecoration(
      border: Border.all(color: warn ? c.danger.withValues(alpha: 0.5) : c.border),
      borderRadius: BorderRadius.circular(6),
    ),
    child: Text(text, style: TextStyle(fontSize: FontSizes.small, color: warn ? c.danger : c.textMuted)),
  );

  Widget _row(AppColors c, Prefs prefs, SkillCommand skill, {required bool isOurs, required String? folder}) {
    final suffix = isOurs ? 'ours' : 'proj';
    final disabled = prefs.skillDisabled(skill.name, projectFolder: isOurs ? null : folder);
    final source = isOurs ? '' : _basename(folder!);
    final effectiveOrigin = _effectiveOrigin(skill);
    final standing = _standing(skill);
    final installing = ref.watch(skillInstallingProvider).contains(skillFolderKey(File(skill.skillPath).parent.path));
    final needsItems = skillNeedsDisplay(skill, installing: installing);
    final hasNeeds = needsItems.isNotEmpty;
    final hasMissing = skillHasMissingNeeds(skill, installing: installing);
    final busyInstall = _installing.contains(skill.name);
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        border: Border.all(color: c.border),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.only(top: 2),
                child: SizedBox.square(
                  dimension: 16,
                  child: Transform.scale(
                    scale: 0.75,
                    child: Checkbox(
                      key: Key('skill-toggle-${skill.name}-$suffix'),
                      value: !disabled,
                      onChanged: (v) => _toggle(skill, isOurs: isOurs, folder: folder, enabled: v ?? false),
                      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      visualDensity: VisualDensity.compact,
                      activeColor: c.mainFill,
                      checkColor: c.mainText,
                      side: BorderSide(color: c.buttonBorder, width: 1.5),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Tooltip(
                      message: skill.skillPath,
                      child: Text(skill.name, style: TextStyle(fontSize: FontSizes.body, fontWeight: FontWeight.w500, color: c.text)),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      skill.description.isNotEmpty ? cleanSkillDescription(skill.description) : 'No description',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: FontSizes.ui, color: c.textMuted),
                    ),
                    const SizedBox(height: 6),
                    Wrap(
                      spacing: 6,
                      runSpacing: 4,
                      children: [
                        if (source.isNotEmpty) _badge(c, source),
                        if (skill.disableModelInvocation)
                          _badge(c, skillsTypeOnlyText, key: Key('skill-type-only-${skill.name}')),
                        if (skill.diagnostics.isNotEmpty)
                          _badge(c, skillsCantLoadText(skill.diagnostics), warn: true),
                        if (skill.shadowed) _badge(c, _shadowedText(skill, isOurs)),
                        if (effectiveOrigin == 'link') _badge(c, skillsNotFromStoreText),
                        if (standing?.standing == StoreStanding.gone) _badge(c, 'No longer in the Store'),
                        if (standing?.standing == StoreStanding.harmful) _badge(c, 'Reported as harmful', warn: true),
                        if (standing?.standing == StoreStanding.edited)
                          _badge(c, skillsEditedText, key: Key('skill-edited-${skill.name}')),
                        if (standing?.standing == StoreStanding.newer && isOurs) _badge(c, 'Update available'),
                      ],
                    ),
                    if (hasNeeds) ...[
                      const SizedBox(height: 6),
                      Text(
                        skillsNeedsText(skill, installing: installing),
                        key: Key('skill-needs-${skill.name}-$suffix'),
                        style: TextStyle(fontSize: FontSizes.small, color: hasMissing ? c.danger : c.textMuted),
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            children: [
              AppButton(
                key: Key('skill-open-${skill.name}-$suffix'),
                label: skillsOpenLabel,
                dense: true,
                onTap: () => openTargetForTap(skill.skillPath),
              ),
              AppButton(
                key: Key('skill-open-folder-${skill.name}-$suffix'),
                label: skillsOpenFolderLabel,
                dense: true,
                onTap: () => openTargetForTap(File(skill.skillPath).parent.path),
              ),
              if (installing || busyInstall || skill.needsMissingPython.isNotEmpty || skill.needsMissingNode.isNotEmpty)
                AppButton(
                  key: Key('skill-install-${skill.name}-$suffix'),
                  label: installing || busyInstall ? skillsInstallingLabel : skillsInstallLabel,
                  dense: true,
                  onTap: installing || busyInstall ? null : () => _install(skill),
                ),
              for (final keyName in skill.needsMissingKeys)
                AppButton(
                  key: Key('skill-add-key-$keyName-$suffix'),
                  label: skillsAddKeyLabel,
                  dense: true,
                  onTap: () => _addSkillKey(keyName),
                ),
              if (isOurs)
                AppButton(
                  key: Key('skill-delete-${skill.name}-ours'),
                  label: skillsDeleteLabel,
                  dense: true,
                  onTap: () => _delete(skill),
                ),
            ],
          ),
        ],
      ),
    );
  }

  static String _basename(String path) {
    final trimmed = path.replaceAll(RegExp(r'/+$'), '');
    final slash = trimmed.lastIndexOf('/');
    return slash < 0 ? trimmed : trimmed.substring(slash + 1);
  }
}
