// The installed skills and what the Store says about each one installed from it: a newer version, no longer listed,
// reported as harmful, or edited by the user (then the Store never updates it). Skills added from a link or made by the
// user are never compared.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../engine/engine_download.dart' show thisOs;
import '../engine/runtime_install.dart' show RuntimePaths, runtimeFolderOf;
import '../harness/harness_chat_client.dart';
import '../harness/skill_analysis.dart' show RepoFileMapping, pythonPackageSpecsInFolder;
import '../harness/skill_automation.dart';
import '../harness/skill_collection.dart';
import '../harness/skills_env.dart';
import '../system/updater.dart' show pathKey;
import '../ui/settings/skills_section.dart' show deleteSkillFolder, installSkillFromGitHub;
import 'add_from_link.dart' show isValidGitHubSegment, sanitizeGitRef;
import 'chats.dart';
import 'engine_setup.dart';
import 'providers.dart';
import 'sharing.dart';
import 'store.dart';

/// Run My AI's own skills folder.
Directory oursSkillsDir(Directory dataDir) => Directory('${dataDir.path}/skills');

/// Gives every already-installed skill folder (ours) the shared Node
/// `node_modules` link, so skills installed before the shared Node env still
/// resolve ESM imports. Project skills are the user's own folders and are
/// never touched.
void ensureExistingSkillNodeLinks(Directory dataDir, RuntimePaths paths) {
  final ours = oursSkillsDir(dataDir);
  if (!ours.existsSync()) return;
  final nodeEnv = SkillsNodeEnv(paths);
  try {
    for (final e in ours.listSync(followLinks: false)) {
      if (e is! Directory || FileSystemEntity.isLinkSync(e.path)) continue;
      if (!File('${e.path}${Platform.pathSeparator}SKILL.md').existsSync()) continue;
      try {
        nodeEnv.linkIntoSkillFolder(e.path);
      } on Object {
        // Best effort; a later install/update retries.
      }
    }
  } on Object {
    // Missing/unreadable skills folder: nothing to link.
  }
}

/// Staging folder for in-progress skill updates, outside the scanned `skills/` folder.
Directory oursSkillsUpdatingDir(Directory dataDir) => Directory('${dataDir.path}/skills-updating');

/// Trash folder for deleted skills so Undo can restore them cleanly.
Directory oursSkillsTrashDir(Directory dataDir) => Directory('${dataDir.path}/skills-trash');

/// The shared Python environment skills' scripts run in (tests can override it).
final skillsEnvProvider = Provider<SkillsEnv>(
  (ref) => SkillsEnv(RuntimePaths(runtimeFolderOf(ref.read(storageProvider).dir), thisOs)),
);

/// The shared Node environment skills' scripts run in (tests can override it).
final skillsNodeEnvProvider = Provider<SkillsNodeEnv>(
  (ref) => SkillsNodeEnv(RuntimePaths(runtimeFolderOf(ref.read(storageProvider).dir), thisOs)),
);

final skillAutomationProvider = Provider<SkillAutomation>(
  (ref) => SkillAutomation(
    RuntimePaths(runtimeFolderOf(ref.read(storageProvider).dir), thisOs),
    ref.watch(skillsEnvProvider),
    ref.watch(skillsNodeEnvProvider),
  ),
);

/// Skill folders whose automatic needs are installing right now (kept out of
/// red "missing" in the UI until the install succeeds or fails).
String skillFolderKey(String folder) {
  final sep = Platform.pathSeparator;
  var p = Directory(folder).path;
  while (p.length > 1 && p.endsWith(sep)) {
    p = p.substring(0, p.length - sep.length);
  }
  return p;
}

class SkillInstallingNotifier extends Notifier<Set<String>> {
  @override
  Set<String> build() => const {};

  void begin(Iterable<String> folders) {
    state = {...state, for (final f in folders) skillFolderKey(f)};
  }

  void end(Iterable<String> folders) {
    final next = {...state};
    for (final f in folders) {
      next.remove(skillFolderKey(f));
    }
    state = next;
  }
}

final skillInstallingProvider = NotifierProvider<SkillInstallingNotifier, Set<String>>(SkillInstallingNotifier.new);

/// Finishes a skill install (main + companions): Node link/packages, exact
/// user-level install lines, Python packages detected from the skill's own
/// files (works without the harness running), then provider refreshes.
class SkillInstallFinisher {
  SkillInstallFinisher(this.ref);

  final Ref ref;

  Future<void> finish(List<SkillInstalledPart> parts) async {
    if (parts.isEmpty) return;
    final folders = [for (final p in parts) p.folderPath];
    final installing = ref.read(skillInstallingProvider.notifier);
    installing.begin(folders);
    try {
      // (its packages need our Node and Python)
      await ref.read(engineSetupProvider.notifier).finished();
      await ref.read(skillAutomationProvider).automateFolders(folders);
      final packages = <String>[];
      final seen = <String>{};
      for (final folder in folders) {
        for (final spec in pythonPackageSpecsInFolder(Directory(folder))) {
          final key = spec.toLowerCase();
          if (seen.add(key)) packages.add(spec);
        }
      }
      if (packages.isNotEmpty) await ref.read(skillsEnvProvider).install(packages);
    } catch (e) {
      debugPrint('Run My AI: skill needs were not all installed: $e');
    } finally {
      ref.invalidate(installedSkillsProvider);
      ref.invalidate(installedThingsProvider);
      ref.invalidate(installedStandingProvider);
      try {
        await ref.read(installedSkillsProvider.future);
      } catch (_) {
        // The list refresh is best effort; the Needs line still reflects the disk.
      }
      installing.end(folders);
    }
  }
}

final skillInstallFinisherProvider = Provider<SkillInstallFinisher>(SkillInstallFinisher.new);

String _skillNameOfInstalledFolder(String folderPath, String fallback) {
  try {
    final content = File('$folderPath${Platform.pathSeparator}SKILL.md').readAsStringSync();
    final m = RegExp(r'^name:\s*"?([A-Za-z0-9][A-Za-z0-9_-]*)', multiLine: true).firstMatch(content);
    if (m != null && m.group(1)!.isNotEmpty) return m.group(1)!;
  } on Object {
    // Fall back to the folder name.
  }
  return fallback;
}

/// [base] metadata with the installed parts' companion list and the main
/// skill's repo files filled in.
SkillMeta metaWithInstalledParts(SkillMeta base, List<SkillInstalledPart> parts) {
  if (parts.isEmpty) return base;
  final mainPart = parts.firstWhere((p) => !p.companion, orElse: () => parts.first);
  final companions = <SkillCompanionMeta>[...base.companions];
  for (final p in parts.where((p) => p.companion)) {
    companions.removeWhere((c) => c.folder == p.folderName);
    companions.add(
      SkillCompanionMeta(
        name: _skillNameOfInstalledFolder(p.folderPath, p.folderName),
        folder: p.folderName,
        path: p.repoPath,
      ),
    );
  }
  return SkillMeta(
    id: base.id,
    commit: base.commit,
    date: base.date,
    source: base.source,
    ref: base.ref,
    path: base.path,
    skill: base.skill ?? mainPart.folderName,
    origin: base.origin,
    companions: companions,
    repoFiles: mainPart.repoFiles,
  );
}

/// Writes each companion's own metadata sidecar: same repo/commit as the main
/// skill, its own repo path and repo files, no Store id (it updates with the
/// main skill, not as a separate Store item).
void writeCompanionSkillMetas(SkillMeta base, List<SkillInstalledPart> parts) {
  for (final p in parts.where((p) => p.companion)) {
    writeSkillMeta(
      p.folderPath,
      SkillMeta(
        commit: base.commit,
        date: base.date,
        source: base.source,
        ref: base.ref,
        path: p.repoPath,
        skill: p.folderName,
        origin: base.origin == 'store' ? 'store' : base.origin,
        repoFiles: p.repoFiles,
      ),
    );
  }
}

/// Sidecar file kept inside each skill folder so origin/version metadata survives any SKILL.md YAML style.
const skillMetaFileName = '.runmyai-skill.json';

/// A companion skill a main skill brought in (updated with it, never deleted by it).
class SkillCompanionMeta {
  const SkillCompanionMeta({required this.folder, this.name, this.path});

  final String folder;
  final String? name;
  final String? path;

  Map<String, Object?> toJson() => {
    if (name != null) 'name': name,
    'folder': folder,
    if (path != null) 'path': path,
  };

  factory SkillCompanionMeta.fromJson(Map<String, dynamic> json) => SkillCompanionMeta(
    folder: json['folder'] is String ? json['folder'] as String : (json['skill'] is String ? json['skill'] as String : ''),
    name: json['name'] is String ? json['name'] as String : (json['skill'] is String ? json['skill'] as String : null),
    path: json['path'] is String ? json['path'] as String : null,
  );
}

/// Sidecar metadata stored next to a skill's `SKILL.md`.
class SkillMeta {
  const SkillMeta({
    this.id,
    this.commit,
    this.date,
    this.source,
    this.ref,
    this.path,
    this.skill,
    this.origin,
    this.companions = const [],
    this.repoFiles = const [],
  });

  final String? id;
  final String? commit;
  final String? date;
  final String? source;
  final String? ref;
  final String? path;
  final String? skill;

  /// `store` (from the Store), `link` (added from a link), or null (local/manual).
  final String? origin;

  /// Companion skills this skill brought in (same repo commit; updated with it).
  final List<SkillCompanionMeta> companions;

  /// Repository files copied under `_repo/` beside this skill.
  final List<RepoFileMapping> repoFiles;

  String get storeOriginString {
    if (origin == 'link') return 'link';
    if (id != null && id!.isNotEmpty) return '$id#${commit ?? ''}';
    return '';
  }

  Map<String, Object?> toJson() => {
    if (id != null) 'id': id,
    if (commit != null) 'commit': commit,
    if (date != null) 'date': date,
    if (source != null) 'source': source,
    if (ref != null) 'ref': ref,
    if (path != null) 'path': path,
    if (skill != null) 'skill': skill,
    if (origin != null) 'origin': origin,
    if (companions.isNotEmpty) 'companions': [for (final c in companions) c.toJson()],
    if (repoFiles.isNotEmpty) 'repoFiles': [for (final f in repoFiles) f.toJson()],
  };

  factory SkillMeta.fromJson(Map<String, dynamic> json) => SkillMeta(
    id: json['id'] is String ? json['id'] as String : null,
    commit: json['commit'] is String ? json['commit'] as String : null,
    date: json['date'] is String ? json['date'] as String : null,
    source: json['source'] is String ? json['source'] as String : null,
    ref: json['ref'] is String ? json['ref'] as String : null,
    path: json['path'] is String ? json['path'] as String : null,
    skill: json['skill'] is String ? json['skill'] as String : null,
    origin: json['origin'] is String ? json['origin'] as String : null,
    companions: [
      for (final c in json['companions'] as List? ?? const [])
        if (c is Map) SkillCompanionMeta.fromJson(c.cast<String, dynamic>()),
    ],
    repoFiles: [
      for (final f in json['repoFiles'] as List? ?? const [])
        if (f is Map && f['from'] is String && f['path'] is String)
          RepoFileMapping(from: f['from'] as String, path: f['path'] as String),
    ],
  );
}

/// Reads `.runmyai-skill.json` inside [folder], or null when absent or unreadable.
SkillMeta? readSkillMeta(String folder) {
  try {
    final file = File('$folder${Platform.pathSeparator}$skillMetaFileName');
    if (!file.existsSync()) return null;
    final json = jsonDecode(file.readAsStringSync());
    if (json is Map<String, dynamic>) return SkillMeta.fromJson(json);
  } on Object {
    // Missing or damaged metadata is ignored and treated as untracked.
  }
  return null;
}

/// Writes [meta] atomically into `.runmyai-skill.json` inside [folder].
/// Does nothing when the skill folder is gone, so a stale lookup never recreates it.
void writeSkillMeta(String folder, SkillMeta meta) {
  try {
    if (!Directory(folder).existsSync()) return;
    final target = File('$folder${Platform.pathSeparator}$skillMetaFileName');
    final tmp = File('${target.path}.tmp')..writeAsStringSync(jsonEncode(meta.toJson()), flush: true);
    tmp.renameSync(target.path);
  } on FileSystemException {
    // Best effort: frontmatter origin (if present) stays as fallback.
  }
}

/// Returns the effective origin string for a skill folder, preferring the sidecar file and migrating a legacy
/// frontmatter value into the sidecar when present.
String skillOriginFor(String folder, String frontmatterOrigin) {
  final sidecar = readSkillMeta(folder);
  if (sidecar != null) {
    final s = sidecar.storeOriginString;
    if (s.isNotEmpty) return s;
  }
  if (frontmatterOrigin.isEmpty) return '';
  if (!Directory(folder).existsSync()) return frontmatterOrigin;
  final parsed = skillStoreOrigin(frontmatterOrigin);
  if (parsed != null) {
    writeSkillMeta(folder, SkillMeta(id: parsed.id, commit: parsed.commit, origin: 'store'));
  } else if (frontmatterOrigin == 'link') {
    writeSkillMeta(folder, const SkillMeta(origin: 'link'));
  }
  return frontmatterOrigin;
}

/// Removes stale update backups in `skills-updating/` and trash entries older than [maxTrashAge].
Future<void> cleanupSkillTempFolders(Directory dataDir, {Duration maxTrashAge = const Duration(days: 7)}) async {
  final updating = oursSkillsUpdatingDir(dataDir);
  if (updating.existsSync()) {
    try {
      for (final e in updating.listSync()) {
        try {
          // (an update the app's end cut short: the skill as it was goes back)
          final name = e.path.split(RegExp(r'[/\\]')).last.replaceFirst(RegExp(r'-\d+$'), '');
          final place = Directory('${oursSkillsDir(dataDir).path}${Platform.pathSeparator}$name');
          if (e is Directory && !place.existsSync()) {
            await e.rename(place.path);
          } else if (e is Directory) {
            await deleteSkillFolder(e.path);
          } else {
            await e.delete();
          }
        } on Object {
          // Skip locked leftovers; retried on the next start.
        }
      }
    } on Object {
      // Ignore cleanup errors at startup.
    }
  }
  final trash = oursSkillsTrashDir(dataDir);
  if (trash.existsSync()) {
    final cutoff = DateTime.now().subtract(maxTrashAge);
    try {
      for (final e in trash.listSync()) {
        try {
          if (e.statSync().modified.isBefore(cutoff)) {
            if (e is Directory) {
              await deleteSkillFolder(e.path);
            } else {
              await e.delete();
            }
          }
        } on Object {
          // Skip locked entries.
        }
      }
    } on Object {
      // Ignore cleanup errors at startup.
    }
  }
}

/// Moves [folder] into `<dataDir>/skills-trash/` and returns the trash path so Undo can restore it.
Future<String> moveSkillToTrash(Directory dataDir, String folder) async {
  final src = Directory(folder);
  final name = src.uri.pathSegments.where((s) => s.isNotEmpty).lastOrNull ?? 'skill';
  final trash = oursSkillsTrashDir(dataDir)..createSync(recursive: true);
  final dest = '${trash.path}${Platform.pathSeparator}$name-${DateTime.now().millisecondsSinceEpoch}';
  await src.rename(dest);
  return dest;
}

/// Moves a trashed skill folder back to [originalPath].
/// An orphan target holding only the metadata sidecar is removed first; one with real files is left alone and
/// reported as an error instead of being overwritten.
Future<void> restoreSkillFromTrash(String trashPath, String originalPath) async {
  await Directory(originalPath).parent.create(recursive: true);
  final targetType = FileSystemEntity.typeSync(originalPath, followLinks: false);
  if (targetType != FileSystemEntityType.notFound) {
    if (targetType != FileSystemEntityType.directory) {
      throw StateError('A file already exists at $originalPath.');
    }
    final target = Directory(originalPath);
    final entries = target.listSync(followLinks: false);
    final onlySidecar = entries.every(
      (e) => e is File && e.uri.pathSegments.where((s) => s.isNotEmpty).lastOrNull == skillMetaFileName,
    );
    if (!onlySidecar) {
      throw StateError('A skill folder with files already exists at $originalPath.');
    }
    await target.delete(recursive: true);
  }
  await Directory(trashPath).rename(originalPath);
}

/// One installed skill, as far as the Store is concerned.
class InstalledThing {
  const InstalledThing({required this.kind, required this.name, required this.key, this.storeId, this.version, this.date = ''});

  /// `skill`.
  final String kind;
  final String name;

  /// How the app finds it again: the skill's folder.
  final String key;

  /// Its Store id when it was installed from the Store; null for link and own skills.
  final String? storeId;

  /// The version installed (commit SHA for comparisons).
  final String? version;

  /// Human-readable commit date (`YYYY-MM-DD`) when known.
  final String date;
}

/// A skill's Store origin (`skills.sh:<owner/repo/skill>#<commit>`), split; null for other skills.
({String id, String commit})? skillStoreOrigin(String origin) {
  final hash = origin.lastIndexOf('#');
  if (!origin.startsWith('skills.sh:') || hash < 0) return null;
  return (id: origin.substring(0, hash), commit: origin.substring(hash + 1));
}

/// Run My AI's own skills (with their disabled ones), from the harness; empty without one.
final installedSkillsProvider = FutureProvider<List<SkillCommand>>((ref) async {
  final client = ref.watch(harnessChatClientProvider);
  if (client == null) return const [];
  try {
    return [for (final s in await client.getSkills(includeDisabled: true)) if (s.sourceLabel == 'ours') s];
  } on Object {
    return const [];
  }
});

/// Every installed skill the Store could know about.
final installedThingsProvider = FutureProvider<List<InstalledThing>>((ref) async {
  final skills = await ref.watch(installedSkillsProvider.future);
  return [
    for (final s in skills)
      () {
        final key = File(s.skillPath).parent.path;
        final origin = skillOriginFor(key, s.storeOrigin);
        final parsed = skillStoreOrigin(origin);
        final sidecar = readSkillMeta(key);
        return InstalledThing(
          kind: 'skill',
          name: s.name,
          key: key,
          storeId: parsed?.id,
          version: parsed?.commit,
          date: sidecar?.date ?? '',
        );
      }(),
  ];
});

/// The Store leaves an edited skill as it is.
class SkillEdited implements Exception {
  const SkillEdited();

  @override
  String toString() => 'Edited by you — updates stopped';
}

/// The files of each skill installed from the Store, as the app last compared them (a file's size and time stand for
/// it; a changed one is hashed again), kept in a small file in the app's data folder. A skill whose files differ from
/// these (changed, added or removed) was edited by the user.
class SkillPrints {
  SkillPrints(this.store);

  final File store;

  Map<String, dynamic> _read() {
    try {
      final json = jsonDecode(store.readAsStringSync());
      if (json is Map<String, dynamic>) return json;
    } on FileSystemException {
      // None kept yet.
    } on FormatException {
      // Damaged: every skill is recorded again and updates continue.
    }
    return {};
  }

  void _write(Map<String, dynamic> all) {
    try {
      store.parent.createSync(recursive: true);
      final tmp = File('${store.path}.tmp')..writeAsStringSync(jsonEncode(all), flush: true);
      tmp.renameSync(store.path);
    } on FileSystemException {
      // Not kept: recorded again next time.
    }
  }

  static String _norm(String folder) {
    final sep = Platform.pathSeparator;
    var p = pathKey(folder);
    while (p.length > 1 && p.endsWith(sep)) {
      p = p.substring(0, p.length - sep.length);
    }
    return p;
  }

  /// The files under [folder], by their path inside it (ignoring the app's own sidecar metadata file).
  static Map<String, File> _files(String folder) {
    final root = _norm(folder);
    final dir = Directory(root);
    if (!dir.existsSync()) return {};
    final prefix = root.endsWith(Platform.pathSeparator) ? root : '$root${Platform.pathSeparator}';
    return {
      for (final f in dir.listSync(recursive: true, followLinks: false))
        if (f is File)
          if (f.path.substring(prefix.length).replaceAll(Platform.pathSeparator, '/') case final rel
              when rel != skillMetaFileName && rel != '$skillMetaFileName.tmp')
            rel: f,
    };
  }

  static Future<String> _sha(File f) async => (await sha256.bind(f.openRead()).first).toString();

  static Future<Map<String, Map<String, Object>>> _prints(String folder) async {
    final out = <String, Map<String, Object>>{};
    for (final MapEntry(key: rel, value: f) in _files(folder).entries) {
      final stat = f.statSync();
      out[rel] = {'size': stat.size, 'modified': stat.modified.millisecondsSinceEpoch, 'sha256': await _sha(f)};
    }
    return out;
  }

  /// Records how [folder] is now (after an install).
  Future<void> save(String folder) async {
    final key = _norm(folder);
    if (_files(key).isEmpty) return;
    final all = _read()..[key] = await _prints(key);
    _write(all);
  }

  /// Whether [folder] is as it was last recorded: true when none of its files was changed, added or removed. A skill
  /// with nothing recorded (installed before this check existed) is recorded now and counts as unchanged.
  Future<bool> unchanged(String folder) async {
    final key = _norm(folder);
    final saved = _read()[key];
    if (saved is! Map) {
      await save(key);
      return true;
    }
    final files = _files(key);
    if (saved.length != files.length) return false;
    for (final MapEntry(key: rel, value: f) in files.entries) {
      final rec = saved[rel];
      if (rec is! Map) return false;
      final stat = f.statSync();
      final same = stat.size == rec['size'] && stat.modified.millisecondsSinceEpoch == rec['modified'];
      if (!same && await _sha(f) != rec['sha256']) return false;
    }
    return true;
  }

  /// Drops entries whose folders are no longer present in [activeFolders] or on disk.
  void prune(Iterable<String> activeFolders) {
    final keep = {for (final f in activeFolders) _norm(f)};
    final all = _read();
    var changed = false;
    for (final key in [...all.keys]) {
      if (!keep.contains(_norm(key)) || !Directory(key).existsSync()) {
        all.remove(key);
        changed = true;
      }
    }
    if (changed) _write(all);
  }
}

/// The files of the skills installed from the Store as last compared (see [SkillPrints]).
final skillPrintsProvider = Provider<SkillPrints>(
  (ref) => SkillPrints(File('${ref.read(storageProvider).dir.path}${Platform.pathSeparator}skill_prints.json')),
);

/// What the Store says about one installed thing.
enum StoreStanding { current, newer, gone, harmful, edited }

/// The Store's word on every installed thing from it, by store id; null while the Store can't be reached.
final installedStandingProvider = FutureProvider<Map<String, ({StoreStanding standing, StoreEntry? entry})>?>((ref) async {
  final things = await ref.watch(installedThingsProvider.future);
  final ids = {for (final t in things) ?t.storeId};
  if (ids.isEmpty) return const {};
  final StoreLookup lookup;
  try {
    lookup = await lookUpStore(ref.read(storeUrlProvider), ids);
  } on StoreUnreachable {
    return null;
  }
  final prints = ref.watch(skillPrintsProvider);
  prints.prune(things.map((t) => t.key));
  final edited = <String>{};
  for (final t in things) {
    if (t.storeId != null && !await prints.unchanged(t.key)) edited.add(t.storeId!);
  }
  return {
    for (final (t, id) in [for (final t in things) if (t.storeId != null) (t, t.storeId!)])
        id: switch (lookup.entries[id]) {
          _ when lookup.harmful.contains(id) => (standing: StoreStanding.harmful, entry: lookup.entries[id]),
          null when lookup.missing.contains(id) => (standing: StoreStanding.gone, entry: null),
          null => (standing: StoreStanding.current, entry: null),
          final e when edited.contains(id) => (standing: StoreStanding.edited, entry: e),
          final e when _newer(t, e) => (standing: StoreStanding.newer, entry: e),
          final e => (standing: StoreStanding.current, entry: e),
        },
  };
});

bool _newer(InstalledThing t, StoreEntry e) => e.fingerprint != null && e.fingerprint != t.version;

/// The installed skills the Store has newer versions of.
final storeUpdatesProvider = FutureProvider<List<({InstalledThing thing, StoreEntry entry})>>((ref) async {
  final things = await ref.watch(installedThingsProvider.future);
  final standing = await ref.watch(installedStandingProvider.future);
  if (standing == null) return const [];
  return [
    for (final t in things)
      if (standing[t.storeId] case (standing: StoreStanding.newer, entry: final StoreEntry e)) (thing: t, entry: e),
  ];
});

/// Summary of a batch skill update.
class UpdateAllResult {
  const UpdateAllResult({this.updated = const [], this.skipped = const [], this.failed = const {}});

  final List<String> updated;
  final List<String> skipped;
  final Map<String, String> failed;

  String summary() {
    final parts = <String>[
      if (updated.isNotEmpty) '${updated.length} updated',
      if (skipped.isNotEmpty) '${skipped.length} skipped (edited)',
      if (failed.isNotEmpty) '${failed.length} failed',
    ];
    if (parts.isEmpty) return 'Everything is up to date.';
    final base = parts.join(', ');
    if (failed.isEmpty) return '$base.';
    final reasons = [for (final e in failed.entries) '${e.key}: ${e.value}'].join('; ');
    return '$base — $reasons';
  }
}

/// Parses `(owner, repo)` from a Store entry's `source` (`github:owner/repo`) or `skills.sh:` id.
({String owner, String repo})? storeEntryRepo(StoreEntry entry) {
  if (entry.source.startsWith('github:')) {
    final parts = entry.source.substring('github:'.length).split('/');
    if (parts.length == 2 && isValidGitHubSegment(parts[0]) && isValidGitHubSegment(parts[1])) {
      return (owner: parts[0], repo: parts[1]);
    }
  }
  if (entry.id.startsWith('skills.sh:')) {
    final parts = entry.id.substring('skills.sh:'.length).split('/');
    if (parts.length == 3 && isValidGitHubSegment(parts[0]) && isValidGitHubSegment(parts[1])) {
      return (owner: parts[0], repo: parts[1]);
    }
  }
  return null;
}

/// Installing and updating Store items (widgets reach it through [storeActionsProvider]).
class StoreActions {
  StoreActions(this.ref);

  final Ref ref;

  /// Installs the Store's skill [entry] into Run My AI's own skills folder.
  /// Returns the installed folder name under `skills/`.
  Future<String> install(
    StoreEntry entry, {
    void Function(String step)? onStep,
    void Function(int received, int? total)? onProgress,
    void Function(int done, int total)? onFiles,
    bool Function()? isCancelled,
    bool replaceExisting = false,
    bool keepBoth = false,
    String? desiredName,
  }) async {
    final repoInfo = storeEntryRepo(entry);
    if (repoInfo == null) throw StateError('Invalid skill repository source.');
    if (entry.skill != null && entry.skill!.isNotEmpty && !isValidGitHubSegment(entry.skill!)) {
      throw StateError('Invalid skill name.');
    }
    // A listed skills.sh entry carries no commit until looked up by id; resolve it so a fresh install is not seen as
    // out of date on the next check.
    var commit = (entry.fingerprint?.isNotEmpty ?? false) ? entry.fingerprint : null;
    var date = entry.version;
    var skillPath = entry.path;
    if (commit == null && entry.id.startsWith('skills.sh:')) {
      onStep?.call('Checking version…');
      try {
        final looked = (await lookUpStore(ref.read(storeUrlProvider), [entry.id], fast: true)).entries[entry.id];
        if (looked?.fingerprint != null && looked!.fingerprint!.isNotEmpty) commit = looked.fingerprint;
        if (looked != null && looked.version.isNotEmpty) date = looked.version;
        if (looked?.path != null) skillPath = looked!.path;
      } on StoreUnreachable {
        // Install from HEAD without a recorded commit when the lookup can't be reached.
      }
    }
    final gitRef = sanitizeGitRef(commit);
    if (gitRef == null) throw StateError('Invalid skill commit reference.');
    onStep?.call('Downloading…');
    final ours = oursSkillsDir(ref.read(storageProvider).dir);
    final parts = <SkillInstalledPart>[];
    final added = await installSkillFromGitHub(
      ours,
      owner: repoInfo.owner,
      repo: repoInfo.repo,
      ref: gitRef,
      skill: entry.skill,
      path: skillPath,
      storeOrigin: '${entry.id}#${commit ?? ''}',
      onProgress: onProgress,
      onFiles: onFiles,
      onStep: onStep,
      isCancelled: isCancelled,
      replaceExisting: replaceExisting,
      renameToUnique: keepBoth,
      desiredName: desiredName,
      onInstalled: parts.add,
    );
    if (added == null) throw StateError('The skill was not in its repo.');
    onStep?.call('Saving…');
    final installedFolder = '${ours.path}${Platform.pathSeparator}$added';
    final baseMeta = SkillMeta(
      id: entry.id,
      commit: commit ?? '',
      date: date.isNotEmpty ? date : null,
      source: entry.source.isNotEmpty ? entry.source : 'github:${repoInfo.owner}/${repoInfo.repo}',
      ref: gitRef,
      path: skillPath,
      skill: added,
      origin: 'store',
    );
    final mainMeta = metaWithInstalledParts(baseMeta, parts);
    writeSkillMeta(installedFolder, mainMeta);
    writeCompanionSkillMetas(mainMeta, parts);
    for (final part in parts) {
      await ref.read(skillPrintsProvider).save(part.folderPath);
    }
    await ref.read(skillInstallFinisherProvider).finish(parts);
    // (an update of an installed one is no new download)
    if (desiredName == null) SharingWatch.current?.skillDownloaded(entry.id);
    return added;
  }

  /// Updates the installed skill [thing] to the Store's [entry]: the old folder is parked outside `skills/` during
  /// the install and restored if the new version fails.
  Future<void> update(
    InstalledThing thing,
    StoreEntry entry, {
    void Function(String step)? onStep,
    void Function(int received, int? total)? onProgress,
    bool Function()? isCancelled,
  }) async {
    if (!await ref.read(skillPrintsProvider).unchanged(thing.key)) throw const SkillEdited();
    final oldMeta = readSkillMeta(thing.key);
    final oldCompanions = oldMeta?.companions ?? const <SkillCompanionMeta>[];
    final dataDir = ref.read(storageProvider).dir;
    final old = Directory(thing.key);
    final updatingDir = oursSkillsUpdatingDir(dataDir)..createSync(recursive: true);
    final aside = Directory('${updatingDir.path}${Platform.pathSeparator}${thing.name}-${DateTime.now().millisecondsSinceEpoch}');
    if (aside.existsSync()) await deleteSkillFolder(aside.path);
    await old.rename(aside.path);
    try {
      final added = await install(
        entry,
        onStep: onStep,
        onProgress: onProgress,
        isCancelled: isCancelled,
        replaceExisting: true,
        desiredName: thing.name,
      );
      final ours = oursSkillsDir(dataDir);
      final mainFolder = '${ours.path}${Platform.pathSeparator}$added';
      final newMeta = readSkillMeta(mainFolder);
      if (newMeta != null && oldCompanions.isNotEmpty) {
        final repoInfo = storeEntryRepo(entry);
        final merged = [...newMeta.companions];
        final updatedCompanions = <SkillInstalledPart>[];
        if (repoInfo != null) {
          for (final comp in oldCompanions) {
            final compFolder = '${ours.path}${Platform.pathSeparator}${comp.folder}';
            if (comp.folder == added || !Directory(compFolder).existsSync()) continue;
            if (!await ref.read(skillPrintsProvider).unchanged(compFolder)) {
              if (!merged.any((c) => c.folder == comp.folder)) merged.add(comp); // edited by the user: left as it is
              continue;
            }
            if (comp.path != null && comp.path!.isNotEmpty) {
              try {
                final gitRef = sanitizeGitRef(newMeta.commit?.isNotEmpty == true ? newMeta.commit : newMeta.ref);
                if (gitRef == null) continue;
                final tempParts = <SkillInstalledPart>[];
                await installSkillFromGitHub(
                  ours,
                  owner: repoInfo.owner,
                  repo: repoInfo.repo,
                  ref: gitRef,
                  path: comp.path,
                  storeOrigin: null,
                  replaceExisting: true,
                  desiredName: comp.folder,
                  onInstalled: tempParts.add,
                );
                final mainPart = tempParts.where((p) => !p.companion).firstOrNull;
                if (mainPart == null) continue;
                final asCompanion = SkillInstalledPart(
                  folderPath: mainPart.folderPath,
                  folderName: mainPart.folderName,
                  repoPath: comp.path ?? mainPart.repoPath,
                  companion: true,
                  repoFiles: mainPart.repoFiles,
                );
                updatedCompanions.add(asCompanion);
                merged.removeWhere((c) => c.folder == comp.folder);
                merged.add(
                  SkillCompanionMeta(
                    name: _skillNameOfInstalledFolder(compFolder, comp.folder),
                    folder: comp.folder,
                    path: comp.path,
                  ),
                );
              } catch (_) {
                if (!merged.any((c) => c.folder == comp.folder)) merged.add(comp);
              }
            } else if (!merged.any((c) => c.folder == comp.folder)) {
              merged.add(comp);
            }
          }
        }
        final mergedMeta = SkillMeta(
          id: newMeta.id,
          commit: newMeta.commit,
          date: newMeta.date,
          source: newMeta.source,
          ref: newMeta.ref,
          path: newMeta.path,
          skill: newMeta.skill,
          origin: newMeta.origin,
          companions: merged,
          repoFiles: newMeta.repoFiles,
        );
        writeSkillMeta(mainFolder, mergedMeta);
        writeCompanionSkillMetas(mergedMeta, updatedCompanions);
        for (final part in updatedCompanions) {
          await ref.read(skillPrintsProvider).save(part.folderPath);
        }
        if (updatedCompanions.isNotEmpty) {
          await ref.read(skillInstallFinisherProvider).finish(updatedCompanions);
        }
      }
      await deleteSkillFolder(aside.path);
    } catch (_) {
      if (!old.existsSync()) await aside.rename(old.path);
      rethrow;
    }
  }

  /// Updates everything the Store has newer; edited skills are skipped and failures do not stop the remaining items.
  Future<UpdateAllResult> updateAll({void Function(int index, int total, String name)? onProgress}) async {
    final updates = await ref.read(storeUpdatesProvider.future);
    final updated = <String>[];
    final skipped = <String>[];
    final failed = <String, String>{};
    for (var i = 0; i < updates.length; i++) {
      final u = updates[i];
      onProgress?.call(i + 1, updates.length, u.thing.name);
      try {
        await update(u.thing, u.entry);
        updated.add(u.thing.name);
      } on SkillEdited {
        skipped.add(u.thing.name);
      } catch (e) {
        failed[u.thing.name] = '$e';
      }
    }
    ref.invalidate(installedSkillsProvider);
    ref.invalidate(installedThingsProvider);
    ref.invalidate(installedStandingProvider);
    return UpdateAllResult(updated: updated, skipped: skipped, failed: failed);
  }
}

final storeActionsProvider = Provider<StoreActions>(StoreActions.new);
