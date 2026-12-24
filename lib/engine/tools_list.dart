import 'dart:convert';
import 'dart:io';

import '../data/models.dart';
import '../harness/harness_setup.dart' show harnessBundleFolder, termHelperPath;
import '../system/app_version.dart';
import '../system/downloads.dart';
import '../system/folders.dart' show freeBytes;
import '../system/signature.dart';
import '../system/updater.dart' show compareVersions;
import 'engine_download.dart' show thisArch, thisOs, unpackArchive;
import 'runtime_install.dart';

/// The tools the app installs for itself, in the order they are shown. Git last: the list has it only for Windows (Linux
/// installs its own), and it is only for a PC that has none.
const toolNames = ['node', 'python', 'uv', 'ripgrep', 'git'];

String toolTitle(String tool) => const {'node': 'Node', 'python': 'Python', 'git': 'Git'}[tool] ?? tool;

/// One tool of the list for this PC: its version and its official archive.
class ToolFile {
  const ToolFile({required this.version, required this.name, required this.sha256, required this.size, this.build});

  final String version;

  /// The archive's own file name (its ending says how it is packed).
  final String name;
  final String sha256;
  final int size;

  /// Python's build number (uv asks for it).
  final String? build;

  Map<String, Object?> toJson() => {'version': version, 'name': name, 'sha256': sha256, 'size': size, 'build': ?build};

  static ToolFile? of(Object? json, {String? version, String? build}) {
    if (json case {'name': final String name, 'sha256': final String sha, 'size': final int size}) {
      final v = version ?? (json as Map)['version'];
      if (v is! String || !RegExp(r'^[0-9a-f]{64}$').hasMatch(sha) || !RegExp(r'^[\w.+-]+$').hasMatch(name)) {
        return null;
      }
      return ToolFile(
        version: v,
        name: name,
        sha256: sha,
        size: size,
        build: build ?? (json as Map)['build'] as String?,
      );
    }
    return null;
  }
}

/// The versions we set for this app (tool/tools/versions.json): exactly these are installed, newer or older ones are
/// replaced. Git is the PC's own where there is one; [gitAtLeast] is the oldest one that works (null: any).
class ToolsSet {
  const ToolsSet({required this.server, required this.repo, required this.tools, this.notes = '', this.gitAtLeast});

  final Uri server;
  final String repo;
  final Map<String, ToolFile> tools;
  final String notes;
  final String? gitAtLeast;
}

/// Where the signed list is ([RUNMYAI_TOOLS_LIST]: a local stand-in, for tests).
Uri toolsListAddress() => Uri.parse(
  Platform.environment['RUNMYAI_TOOLS_LIST'] ??
      'https://huggingface.co/runmyai/tokenwing-files/resolve/main/tools.json',
);

/// The set of the list [text] for an app of version [app] on this kind of PC: the first one that does not need a newer
/// app. Null when the list is not one this app reads, or has nothing for this PC.
ToolsSet? parseTools(String text, {String app = appVersion, String? os, String? arch}) {
  try {
    if (jsonDecode(text) case {'format': 1, 'store': final String store, 'sets': final List sets}) {
      final m = RegExp(r'^(https?://[^/]+)/(.+)/resolve/main/?$').firstMatch(store);
      if (m == null) return null;
      for (final s in sets) {
        if (s case {'needsApp': final String needs, 'tools': final Map tools} when compareVersions(app, needs) >= 0) {
          final found = <String, ToolFile>{};
          for (final name in toolNames) {
            final t = tools[name];
            if (t case {'version': final String version, 'files': final Map files}) {
              final file = ToolFile.of(
                files['${os ?? thisOs}-${arch ?? thisArch}'],
                version: version,
                build: t['build'] as String?,
              );
              if (file != null) {
                found[name] = file;
                continue;
              }
            }
            if (name != 'git') return null;
          }
          return ToolsSet(
            server: Uri.parse(m[1]!),
            repo: m[2]!,
            tools: found,
            notes: s['notes'] as String? ?? '',
            gitAtLeast: s['gitAtLeast'] as String?,
          );
        }
      }
    }
  } on FormatException {
    // Not readable.
  } on TypeError {
    // Not in the form this app reads.
  }
  return null;
}

/// Fetches the list and checks its signature. Throws [DownloadFailure].
Future<ToolsSet> fetchTools(HttpClient client, {Uri? list}) async {
  final address = list ?? toolsListAddress();
  final List<int> text, signature;
  try {
    text = await fetchBytes(client, address, 'The list of tools');
    signature = await fetchBytes(client, address.replace(path: '${address.path}.sig'), 'The signature of the list');
  } on IOException {
    throw const DownloadFailure('Could not reach the download server. Check the internet connection, then try again.');
  }
  if (!signedByUs(text, utf8.decode(signature, allowMalformed: true))) {
    throw const DownloadFailure('The list of tools is not signed by us, so nothing was installed.', broken: true);
  }
  final set = parseTools(utf8.decode(text, allowMalformed: true));
  if (set == null) throw const DownloadFailure('There are no tools for this PC in the list.');
  return set;
}

// ---- What is installed ---------------------------------------------------------------------------------------------

/// The tools installed from the list: their version and archive's checksum.
Map<String, ({String version, String sha256})> installedTools(RuntimePaths paths) {
  try {
    final json = jsonDecode(File(paths.toolsRecord).readAsStringSync());
    return {
      if (json is Map)
        for (final MapEntry(:key, :value) in json.entries)
          if (value case {'version': final String version, 'sha256': final String sha})
            '$key': (version: version, sha256: sha),
    };
  } on FileSystemException {
    return const {};
  } on FormatException {
    return const {};
  }
}

void recordTool(RuntimePaths paths, String tool, {required String version, required String sha256}) {
  final all = {
    for (final MapEntry(:key, :value) in installedTools(paths).entries)
      key: {'version': value.version, 'sha256': value.sha256},
    tool: {'version': version, 'sha256': sha256},
  };
  _write(paths.toolsRecord, all);
}

void _write(String path, Object json) {
  final file = File(path)..parent.createSync(recursive: true);
  File('$path.tmp')
    ..writeAsStringSync(jsonEncode(json), flush: true)
    ..renameSync(file.path);
}

/// The tools of [set] this PC does not have in exactly that version. Git only where the app's own is in use.
List<String> changedTools(RuntimePaths paths, ToolsSet set) {
  final have = installedTools(paths);
  return [
    for (final MapEntry(key: tool, value: file) in set.tools.entries)
      if (paths.hasTool(tool) ? have[tool]?.sha256 != file.sha256 : tool != 'git') tool,
  ];
}

// ---- Download and install ------------------------------------------------------------------------------------------

/// Downloads the archives of [tools]; a stopped or broken one goes on where it was. [run] is true once all are there and
/// checked: [putToolsInPlace] installs them then, now or at the app's next start.
class ToolsDownload {
  ToolsDownload(this.paths, this.set, this.tools, {this.onProgress, this.free = freeBytes});

  final RuntimePaths paths;
  final ToolsSet set;
  final List<String> tools;
  final Future<int?> Function(String path) free;

  /// Python's and Git's archives are told apart ([DownloadProgress.apart], by the tool's name).
  final void Function(DownloadProgress progress)? onProgress;

  ModelDownload? _download;
  var _stopped = false;

  void stop() {
    _stopped = true;
    _download?.stop();
  }

  Future<bool> run() async {
    if (_stopped) return false;
    final files = [for (final t in tools) set.tools[t]!];
    final folder = Directory(paths.toolsDownloads);
    // What an earlier list wanted is not needed any more.
    if (folder.existsSync()) {
      for (final e in folder.listSync()) {
        final name = e.uri.pathSegments.lastWhere((s) => s.isNotEmpty);
        if (!files.any((f) => name.startsWith(f.sha256))) deleteAll(e);
      }
    }
    final download = _download = ModelDownload(
      ModelFile(
        id: set.repo,
        quantization: '',
        sizeBytes: files.fold(0, (sum, f) => sum + f.size),
        repo: set.repo,
        parts: [for (final f in files) f.sha256],
      ),
      folder.path,
      server: set.server,
      known: [for (final f in files) RemoteFile(f.sha256, f.size, sha256: f.sha256)],
      onProgress: (p) => onProgress?.call(
        DownloadProgress(
          done: p.done,
          total: p.total,
          bytesPerSecond: p.bytesPerSecond,
          checking: p.checking,
          apart: {
            for (final t in tools) t: ?p.apart[set.tools[t]!.sha256],
          },
        ),
      ),
      free: free,
      apart: [
        for (final t in tools)
          if (t == 'python' || t == 'git') set.tools[t]!.sha256,
      ],
    );
    if (!await download.run()) return false;
    _write(paths.toolsPending, {for (final t in tools) t: set.tools[t]!.toJson()});
    return true;
  }
}

/// Whether downloaded tools wait to be put in place.
bool toolsWaiting(RuntimePaths paths) => File(paths.toolsPending).existsSync();

/// Forgets downloaded tools that could not be put in place (they are offered again).
void dropWaitingTools(RuntimePaths paths) {
  try {
    File(paths.toolsPending).deleteSync();
  } on FileSystemException {
    // Not there.
  }
}

/// Unpacks a tool's [archive] into [folder]. Git's official archive for Windows (.7z.exe) is a program that shows a window
/// of its own while it unpacks, so the terminal helper takes the files out of it; then Git's last step runs, which deletes
/// itself at its end.
Future<void> _unpackTool(String archive, String folder) async {
  if (!archive.endsWith('.7z.exe')) return unpackArchive(archive, folder);
  final helper = termHelperPath(harnessBundleFolder(), '');
  final done = await Process.run(helper, ['unpack-7z', archive, folder]);
  if (done.exitCode != 0) throw FileSystemException('${done.stderr}'.trim(), archive);
  final last = File('$folder\\post-install.bat');
  if (!last.existsSync()) return;
  await Process.run('cmd', ['/d', '/c', r'.\post-install.bat'], workingDirectory: folder);
  if (last.existsSync()) throw FileSystemException('Its last step did not run', folder);
}

/// Installs the downloaded tools, each on its own: unpacked beside the old one, and the old one deleted once the new one
/// is in its place. Python's archive is only put where [installPython] takes it from. Nothing may be running from them
/// (Windows does not let go of a program in use: a [FileSystemException] then, and the download waits). Throws
/// [DownloadFailure] when a download is not what the list said.
Future<void> putToolsInPlace(
  RuntimePaths paths, {
  Future<void> Function(String archive, String folder) unpack = _unpackTool,
}) async {
  final Object? json;
  try {
    json = jsonDecode(File(paths.toolsPending).readAsStringSync());
  } on FormatException {
    throw const DownloadFailure('The downloaded tools could not be read.');
  }
  final sep = Platform.pathSeparator, have = installedTools(paths);
  for (final tool in toolNames) {
    final file = json is Map ? ToolFile.of(json[tool]) : null;
    // (put in place by an earlier try that stopped half-way)
    if (file == null || (have[tool]?.sha256 == file.sha256 && paths.hasTool(tool))) continue;
    final archive = File('${paths.toolsDownloads}$sep${file.sha256}');
    if (!archive.existsSync() || await sha256OfFile(archive.path) != file.sha256) {
      throw DownloadFailure('The download of ${toolTitle(tool)} is damaged.', broken: true);
    }
    if (tool == 'python') {
      Directory(paths.pythonArchive).parent.createSync(recursive: true);
      archive.copySync(paths.pythonArchive);
      _write(paths.pythonPin, file.toJson());
      continue;
    }
    final work = Directory('${paths.toolsDownloads}$sep${file.sha256}.new');
    deleteAll(work);
    work.createSync(recursive: true);
    // (how it is packed is read from its name)
    final named = archive.copySync('${work.path}$sep${file.name}');
    final folder = Directory('${work.path}${sep}unpacked');
    try {
      await unpack(named.path, folder.path);
    } on Object catch (e) {
      throw DownloadFailure('${toolTitle(tool)} could not be unpacked ($e).');
    }
    final inside = folder.listSync();
    final top = inside.length == 1 && inside.single is Directory ? inside.single.path : folder.path;
    // Node's headers and manuals are for building add-ons; nothing here reads them.
    if (tool == 'node') {
      for (final name in ['include', 'share']) {
        deleteAll(Directory('$top$sep$name'));
      }
    }
    final place = Directory(paths.toolFolder(tool)), old = Directory('${place.path}.old');
    deleteAll(old);
    place.parent.createSync(recursive: true);
    if (place.existsSync()) place.renameSync(old.path);
    try {
      Directory(top).renameSync(place.path);
      await paths.makeRunnable(tool);
      if (!paths.hasTool(tool)) throw DownloadFailure('The download did not hold ${toolTitle(tool)}.');
    } on Exception {
      if (old.existsSync()) {
        deleteAll(place);
        old.renameSync(place.path);
      }
      rethrow;
    }
    recordTool(paths, tool, version: file.version, sha256: file.sha256);
    deleteAll(old);
  }
  dropWaitingTools(paths);
  deleteAll(Directory(paths.toolsDownloads));
}
