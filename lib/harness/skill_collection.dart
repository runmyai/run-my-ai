// Installs a skill with its collection: sibling skills it names or points at,
// and repository files it references outside its folder (copied under `_repo/`).
import 'dart:io';
import 'dart:typed_data';

import 'skill_analysis.dart';

/// One file of a skill, relative to its folder.
class SkillSourceFile {
  const SkillSourceFile(this.rel, this.bytes, {this.executable = false});

  final String rel;
  final Uint8List bytes;
  final bool executable;
}

/// One skill ready to be written: main or a companion brought in with it.
class PlannedSkillBundle {
  const PlannedSkillBundle({
    required this.dir,
    required this.wantedName,
    required this.files,
    required this.executable,
    required this.repoFiles,
    required this.companion,
  });

  /// Repository-relative folder ('' for the repository root skill).
  final String dir;
  final String wantedName;
  final List<SkillSourceFile> files;
  final Set<String> executable;
  final List<RepoFileMapping> repoFiles;
  final bool companion;
}

/// What the installers report back so callers can write metadata and run needs.
class SkillInstalledPart {
  const SkillInstalledPart({
    required this.folderPath,
    required this.folderName,
    required this.repoPath,
    required this.companion,
    required this.repoFiles,
  });

  final String folderPath;
  final String folderName;
  final String? repoPath;
  final bool companion;
  final List<RepoFileMapping> repoFiles;
}

/// Callbacks an installer supplies for one source (GitHub, archive, folder).
class SkillCollectionSource {
  const SkillCollectionSource({
    required this.readSkillMd,
    required this.readSkillDir,
    required this.readRepoFile,
    required this.availableSkillDirs,
  });

  /// The SKILL.md text of [dir], or null when there is no such skill.
  final Future<String?> Function(String dir) readSkillMd;

  /// Every file of the skill at [dir], relative to that folder, or null.
  final Future<List<SkillSourceFile>?> Function(String dir) readSkillDir;

  /// One repository file by repo-relative path (null when absent/not a file).
  final Future<(Uint8List, bool)?> Function(String path) readRepoFile;

  /// All repository folders that hold a SKILL.md.
  final List<String> availableSkillDirs;
}

class _BundleBuilder {
  String dir = '';
  String wantedName = '';
  String skillMd = '';
  final Map<String, Uint8List> files = {};
  final Map<String, bool> executable = {};
  final List<RepoFileMapping> repoFiles = [];
  final Set<String> repoPaths = {};
  var companion = false;
}

String _normDir(String dir) => dir.replaceAll('\\', '/').replaceAll(RegExp(r'^/+|/+$'), '');

String _parentDir(String dir) {
  final slash = dir.lastIndexOf('/');
  return slash < 0 ? '' : dir.substring(0, slash);
}

String _baseName(String dir) {
  final slash = dir.lastIndexOf('/');
  return slash < 0 ? dir : dir.substring(slash + 1);
}

String? _skillNameFromContent(String content) {
  final m = RegExp(r'^name:\s*"?([A-Za-z0-9][A-Za-z0-9_-]*)', multiLine: true).firstMatch(content);
  return m?.group(1);
}

String _slug(String raw) {
  final slug = raw.toLowerCase().split(RegExp(r'[^a-z0-9]+')).where((s) => s.isNotEmpty).join('-');
  return slug.isEmpty ? 'skill' : slug;
}

String _wantedNameFor(String dir, String skillMd) {
  final fromContent = _skillNameFromContent(skillMd);
  if (fromContent != null && fromContent.isNotEmpty) return fromContent;
  final base = _baseName(dir);
  return _slug(base.isEmpty ? 'skill' : base);
}

bool _hiddenRel(String rel) {
  final parts = rel.replaceAll('\\', '/').split('/');
  if (parts.any((p) => p.isEmpty || p == '.' || p == '..')) return true;
  if (parts.contains('node_modules') || parts.contains('.git')) return true;
  if (parts.last == '.runmyai-skill.json' || parts.last == '.runmyai-skill.json.tmp') return true;
  return false;
}

String? _resolveDirFrom(String currentDir, String ref) {
  final stack = currentDir.split('/').where((s) => s.isNotEmpty).toList();
  for (final part in ref.replaceAll('\\', '/').split('/')) {
    if (part.isEmpty || part == '.') continue;
    if (part == '..') {
      if (stack.isEmpty) return null;
      stack.removeLast();
      continue;
    }
    stack.add(part);
  }
  return stack.join('/');
}

/// Whether a skill folder with [wantedName] is already installed under [ours].
bool installedSkillNameExists(Directory ours, String wantedName) {
  final wanted = wantedName.toLowerCase();
  if (!ours.existsSync()) return false;
  for (final e in ours.listSync(followLinks: false)) {
    if (e is! Directory) continue;
    final folder = e.uri.pathSegments.where((s) => s.isNotEmpty).lastOrNull ?? '';
    if (folder.toLowerCase() == wanted) return true;
    final md = File('${e.path}${Platform.pathSeparator}SKILL.md');
    if (!md.existsSync()) continue;
    try {
      final name = _skillNameFromContent(md.readAsStringSync());
      if (name != null && name.toLowerCase() == wanted) return true;
    } on Object {
      // Ignore unreadable copies.
    }
  }
  return false;
}

/// Plan [mainDir] and every companion skill it names or points at in the same
/// collection, plus the repo files they reference outside their folders.
/// Companions already installed (per [alreadyInstalled]) are not overwritten.
Future<List<PlannedSkillBundle>> planSkillCollection(
  SkillCollectionSource source, {
  required String mainDir,
  required bool Function(String wantedName) alreadyInstalled,
  int maxCompanions = 20,
  int maxRepoFilesPerSkill = 50,
  int maxRepoBytesPerSkill = 25 * 1024 * 1024,
}) async {
  final main = _normDir(mainDir);
  final dirs = {for (final d in source.availableSkillDirs) _normDir(d)};
  dirs.add(main);
  final dirList = dirs.toList()..sort();
  final mdCache = <String, String?>{};
  Future<String?> readMd(String dir) async {
    if (mdCache.containsKey(dir)) return mdCache[dir];
    final md = await source.readSkillMd(dir);
    mdCache[dir] = md;
    return md;
  }

  final readDirCache = <String, List<SkillSourceFile>?>{};
  Future<List<SkillSourceFile>?> readDir(String dir) async {
    if (readDirCache.containsKey(dir)) return readDirCache[dir];
    final files = await source.readSkillDir(dir);
    readDirCache[dir] = files;
    return files;
  }

  final fileCache = <String, (Uint8List, bool)?>{};
  Future<(Uint8List, bool)?> readRepo(String path) async {
    if (fileCache.containsKey(path)) return fileCache[path];
    final file = await source.readRepoFile(path);
    fileCache[path] = file;
    return file;
  }

  final plannedBuilders = <_BundleBuilder>[];
  final plannedNames = <String>{};
  final plannedWantedByDir = <String, String>{};
  final visited = <String>{};
  final pending = <(String, bool)>[(main, false)];

  while (pending.isNotEmpty && plannedBuilders.length <= maxCompanions) {
    final (dir, companion) = pending.removeAt(0);
    if (!visited.add(dir)) continue;
    final skillMd = await readMd(dir);
    if (skillMd == null) continue;
    final rawFiles = await readDir(dir);
    if (rawFiles == null) continue;
    final wanted = _wantedNameFor(dir, skillMd);
    final lowerWanted = wanted.toLowerCase();
    if (companion && (plannedNames.contains(lowerWanted) || alreadyInstalled(wanted))) continue;
    if (plannedNames.contains(lowerWanted)) continue;
    plannedNames.add(lowerWanted);
    plannedWantedByDir[dir] = wanted;

    final builder = _BundleBuilder()
      ..dir = dir
      ..wantedName = wanted
      ..skillMd = skillMd
      ..companion = companion;
    for (final f in rawFiles) {
      final rel = f.rel.replaceAll('\\', '/');
      if (_hiddenRel(rel)) continue;
      builder.files[rel] = f.bytes;
      if (f.executable || rel.endsWith('.sh')) builder.executable[rel] = true;
    }
    if (!builder.files.containsKey('SKILL.md')) continue;
    plannedBuilders.add(builder);

    if (plannedBuilders.length > maxCompanions) break;

    final body = stripSkillFrontmatter(skillMd);
    final companionCandidates = <String>[];
    void addCandidateDir(String? candidate) {
      if (candidate == null) return;
      final norm = _normDir(candidate);
      if (!dirs.contains(norm) || norm == dir || visited.contains(norm)) return;
      if (!companionCandidates.contains(norm)) companionCandidates.add(norm);
    }

    for (final ref in detectRelativeSkillRefs(body)) {
      addCandidateDir(_resolveDirFrom(dir, ref));
    }
    final parent = _parentDir(dir);
    final siblingDirs = dirList.where((d) => _parentDir(d) == parent && d != dir).toList();
    for (final name in detectReferencedSkillNames(body)) {
      final direct = parent.isEmpty ? name : '$parent/$name';
      if (dirs.contains(direct)) {
        addCandidateDir(direct);
        continue;
      }
      final wantedLower = name.toLowerCase();
      for (final sibling in siblingDirs) {
        if (_baseName(sibling).toLowerCase() == wantedLower) {
          addCandidateDir(sibling);
          continue;
        }
        final md = await readMd(sibling);
        if (md == null) continue;
        final declared = _skillNameFromContent(md);
        if (declared != null && declared.toLowerCase() == wantedLower) addCandidateDir(sibling);
      }
    }
    for (final candidate in companionCandidates) {
      if (!plannedNames.contains(_wantedNameFor(candidate, (await readMd(candidate)) ?? '').toLowerCase())) {
        pending.add((candidate, true));
      }
    }
  }

  // Second pass: copy outside repo files, except files that already live in a
  // skill installed alongside (its relative ../<skill>/... path works directly).
  final installedWantedByDir = <String, String>{...plannedWantedByDir};
  Future<String?> installedWantedFor(String dir) async {
    if (installedWantedByDir.containsKey(dir)) {
      final v = installedWantedByDir[dir]!;
      return v.isEmpty ? null : v;
    }
    final md = await readMd(dir);
    if (md == null) {
      installedWantedByDir[dir] = '';
      return null;
    }
    final wanted = _wantedNameFor(dir, md);
    final installed = plannedNames.contains(wanted.toLowerCase()) || alreadyInstalled(wanted);
    installedWantedByDir[dir] = installed ? wanted : '';
    return installed ? wanted : null;
  }

  Future<bool> belongsToInstalledSibling(
    String currentDir,
    String currentWanted,
    String ref,
    String repoPath,
  ) async {
    String? matchedDir;
    for (final d in dirList) {
      if (d.isEmpty || d == currentDir) continue;
      if (repoPath == d || repoPath.startsWith('$d/')) {
        if (matchedDir == null || d.length > matchedDir.length) matchedDir = d;
      }
    }
    if (matchedDir == null) return false;
    final otherWanted = await installedWantedFor(matchedDir);
    if (otherWanted == null || otherWanted.isEmpty) return false;
    final stack = <String>[currentWanted];
    for (final raw in ref.replaceAll('\\', '/').split('/')) {
      final part = raw.trim();
      if (part.isEmpty || part == '.') continue;
      if (part == '..') {
        if (stack.isEmpty) return false;
        stack.removeLast();
        continue;
      }
      stack.add(part);
    }
    if (stack.length < 2 || stack.first != otherWanted) return false;
    final target = stack.skip(1).join('/');
    final prefix = '$matchedDir/';
    if (!repoPath.startsWith(prefix)) return false;
    return target == repoPath.substring(prefix.length);
  }

  final planned = <PlannedSkillBundle>[];
  for (final builder in plannedBuilders) {
    final body = stripSkillFrontmatter(builder.skillMd);
    var copiedFiles = 0;
    var copiedBytes = 0;
    for (final ref in detectExternalFileRefs(body)) {
      if (copiedFiles >= maxRepoFilesPerSkill || copiedBytes >= maxRepoBytesPerSkill) break;
      final repoPath = resolveRepoRelative(builder.dir, ref);
      if (repoPath == null || builder.repoPaths.contains(repoPath)) continue;
      if (await belongsToInstalledSibling(builder.dir, builder.wantedName, ref, repoPath)) continue;
      final file = await readRepo(repoPath);
      if (file == null) continue;
      final bytes = file.$1;
      if (copiedBytes + bytes.length > maxRepoBytesPerSkill) continue;
      final rel = '_repo/$repoPath';
      if (builder.files.containsKey(rel)) continue;
      builder.files[rel] = bytes;
      if (file.$2 || rel.endsWith('.sh')) builder.executable[rel] = true;
      builder.repoPaths.add(repoPath);
      builder.repoFiles.add(RepoFileMapping(from: ref, path: repoPath));
      copiedFiles++;
      copiedBytes += bytes.length;
    }
    planned.add(
      PlannedSkillBundle(
        dir: builder.dir,
        wantedName: builder.wantedName,
        files: [
          for (final e in builder.files.entries)
            SkillSourceFile(e.key, e.value, executable: builder.executable[e.key] == true),
        ],
        executable: builder.executable.keys.toSet(),
        repoFiles: builder.repoFiles,
        companion: builder.companion,
      ),
    );
  }
  return planned;
}
