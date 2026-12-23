import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show debugPrint;

import 'engine_download.dart';
import '../system/downloads.dart';
import '../system/signature.dart' show sha256OfFile;
import '../system/folders.dart' show freeBytes;

/// The runtime files the harness needs beside the engine: our pinned Node, uv (which installs Python), and
/// ripgrep. They come from the same signed release file list as the engine (a `runtime-<os>-<arch>` build next
/// to the engine builds), so the same checked, resumable download installs and updates them.
String runtimeBuildName(String os, String arch) => 'runtime-$os-$arch';

/// The release asset holding the runtime build's file list package.
String runtimeAsset(String os, String arch) =>
    'tokenwing-runtime-$os-$arch.${os == 'windows' ? 'zip' : 'tar.gz'}';

/// Where the runtime programs live inside the runtime folder, by system.
String runtimeNodeRel(String os) => os == 'windows' ? 'node/node.exe' : 'node/bin/node';
String runtimeUvRel(String os) => os == 'windows' ? 'uv/uv.exe' : 'uv/uv';
String runtimeRipgrepRel(String os) => os == 'windows' ? 'ripgrep/rg.exe' : 'ripgrep/rg';

/// Where the pinned Python build sits inside the runtime folder (installed
/// from the signed list, then handed to uv as a local file).
String runtimePythonRel(String os) => os == 'windows' ? 'python/cpython-3.14.zip' : 'python/cpython-3.14.tar.gz';

/// The pinned Python 3.14 build (uv's python-build-standalone release; the
/// release job updates these together with the archive file).
const pinnedPythonVersion = '3.14.11';
const pinnedPythonBuild = '20261211';

/// The runtime folder's programs and Python home. The signed build (Node, uv,
/// ripgrep and the Python archive) lives in [buildFolder], the one folder a
/// refresh swaps; everything uv writes or installs (the unpacked Python, its
/// cache, config and tool dirs) lives beside it in [folder] and is never
/// swapped away.
class RuntimePaths {
  const RuntimePaths(this.folder, this.os);

  /// The base runtime folder (inside the app's data folder).
  final String folder;
  final String os;

  String _join(String rel) {
    final sep = Platform.pathSeparator;
    return '$buildFolder$sep${rel.replaceAll('/', sep)}';
  }

  String _baseJoin(String rel) {
    final sep = Platform.pathSeparator;
    return '$folder$sep${rel.replaceAll('/', sep)}';
  }

  /// The folder holding the signed build's files; a refresh replaces only this.
  String get buildFolder => _baseJoin('build');

  String get node => _join(runtimeNodeRel(os));
  String get npm => _join(os == 'windows' ? 'node/npm.cmd' : 'node/bin/npm');
  String get uv => _join(runtimeUvRel(os));
  String get ripgrep => _join(runtimeRipgrepRel(os));

  /// Where uv installs Python (`UV_PYTHON_INSTALL_DIR`): outside the swapped
  /// build folder, so a refresh never unpacks Python again.
  String get pythonDir => _baseJoin('python');

  /// The pinned Python archive inside the build (uv installs it from this
  /// local file, never the network).
  String get pythonArchive => _join(runtimePythonRel(os));

  /// Whether the signed build has all it needs: the programs, and Python or the archive it is installed from. If not,
  /// the build is downloaded again (only what is missing).
  bool get buildWhole => runnable && uvReady && (pythonReady || File(pythonArchive).existsSync());

  /// The installed-build record (`build.json`, written by the installer).
  String get buildRecord => _baseJoin('build${Platform.pathSeparator}$installedFileName');

  /// uv's cache, kept inside our folder (`UV_CACHE_DIR`).
  String get uvCacheDir => '$folder${Platform.pathSeparator}uv-cache';

  /// uv's config home, kept inside our folder (`UV_CONFIG_DIR`).
  String get uvConfigDir => '$folder${Platform.pathSeparator}uv-config';

  /// uv's tool/data home, kept inside our folder (`UV_TOOL_DIR`).
  String get uvToolDir => '$folder${Platform.pathSeparator}uv-tools';

  /// Where uv tool install puts its executables (`UV_TOOL_BIN_DIR`).
  String get uvToolBinDir => '$uvToolDir${Platform.pathSeparator}bin';

  /// The environment that keeps every uv the harness or this installer runs
  /// inside our folders: cache, config, tool dir and Python installs.
  Map<String, String> get uvEnvironment => {
    'UV_CACHE_DIR': uvCacheDir,
    'UV_CONFIG_DIR': uvConfigDir,
    'UV_TOOL_DIR': uvToolDir,
    'UV_TOOL_BIN_DIR': uvToolBinDir,
    'UV_PYTHON_INSTALL_DIR': pythonDir,
    'UV_NO_PROGRESS': '1',
  };

  /// The shared Python environment skills run in (beside the Python installs):
  /// created at first setup, packages installed into it from Settings only.
  String get skillsEnvDir => _baseJoin('skills-env');

  /// The skills env's python.
  String get skillsPython =>
      os == 'windows' ? '$skillsEnvDir${Platform.pathSeparator}Scripts${Platform.pathSeparator}python.exe' : '$skillsEnvDir/bin/python';

  /// The shared Node environment skills' scripts run in (installed packages).
  String get skillsNodeDir => _baseJoin('skills-node');

  /// Shared Node modules folder (a `node_modules` link in each skill points here).
  String get skillsNodeModules => '$skillsNodeDir${Platform.pathSeparator}node_modules';

  /// Shared Node package binaries folder.
  String get skillsNodeBin => '$skillsNodeModules${Platform.pathSeparator}.bin';

  /// The folders holding the programs, for the harness's PATH (ripgrep first: the harness looks only there).
  List<String> get pathEntries => [
    _join('ripgrep'),
    _join(os == 'windows' ? 'node' : 'node/bin'),
    _join('uv'),
  ];

  bool get nodeReady => File(node).existsSync();
  bool get uvReady => File(uv).existsSync();
  bool get ripgrepReady => File(ripgrep).existsSync();

  /// The installed build can run the harness (Node and ripgrep are there).
  bool get runnable => nodeReady && ripgrepReady;

  /// The Python uv installed (3.14), if it is there.
  bool get pythonReady {
    final dir = Directory(pythonDir);
    if (!dir.existsSync()) return false;
    for (final e in dir.listSync()) {
      if (e is Directory && e.path.split(Platform.pathSeparator).last.contains('3.14')) {
        final bin = os == 'windows' ? 'python.exe' : 'python3.14';
        final sub = os == 'windows' ? '' : 'bin${Platform.pathSeparator}';
        if (File('${e.path}${Platform.pathSeparator}$sub$bin').existsSync()) return true;
      }
    }
    return false;
  }
}

/// What the installed build record (`build.json` in the build folder) says:
/// which release made it, the checksum of the signed file list it came from,
/// and each listed file's checksum by build-relative path.
({String build, String version, String? listSha256, Map<String, String> files})? readRuntimeBuildRecord(RuntimePaths paths) {
  try {
    final json = jsonDecode(File(paths.buildRecord).readAsStringSync());
    if (json case {'build': final String build, 'version': final String version}) {
      final files = <String, String>{};
      if (json['files'] case final Map raw) {
        for (final e in raw.entries) {
          if (e.value case final String sha) files[e.key.toString()] = sha;
        }
      }
      return (
        build: build,
        version: version,
        listSha256: json['filesSha256'] as String?,
        files: files,
      );
    }
  } on FileSystemException {
    // Not installed.
  } on FormatException {
    // Damaged: treated as not installed.
  }
  return null;
}

/// The file in the runtime folder recording a staged refresh to apply at the
/// next start (see [stageRuntimeRefresh]).
const runtimePendingFileName = 'runtime-pending.json';

/// The file in the runtime folder recording which Python archive the
/// installed Python came from (its SHA-256), so an unchanged Python is not
/// unpacked again.
const pythonInstalledFileName = 'python-installed.json';

String? _readPythonInstalledSha(RuntimePaths paths) {
  try {
    final json = jsonDecode(File('${paths.folder}${Platform.pathSeparator}$pythonInstalledFileName').readAsStringSync());
    if (json case {'sha256': final String sha}) return sha;
  } on FileSystemException {
    // Nothing recorded.
  } on FormatException {
    // Damaged: treated as nothing recorded.
  }
  return null;
}

void _writePythonInstalledSha(RuntimePaths paths, String sha) {
  try {
    Directory(paths.folder).createSync(recursive: true);
    File('${paths.folder}${Platform.pathSeparator}$pythonInstalledFileName')
        .writeAsStringSync(jsonEncode({'sha256': sha}));
  } on FileSystemException {
    // The record is a courtesy for the next start; Python itself is installed.
  }
}

/// What first setup found and installed.
class RuntimeStatus {
  const RuntimeStatus({
    required this.nodeReady,
    required this.ripgrepReady,
    required this.uvReady,
    required this.pythonReady,
    required this.pythonMissing,
    required this.gitPresent,
  });

  final bool nodeReady;
  final bool ripgrepReady;
  final bool uvReady;

  /// Python is there (installed by uv, or already was).
  final bool pythonReady;

  /// Python could not be installed; only skills that need it are affected (Node, ripgrep and the harness are not).
  final bool pythonMissing;

  /// The PC's own Git answers `git --version`.
  final bool gitPresent;

  bool get gitMissing => !gitPresent;

  /// Node and ripgrep are the required programs: without them the harness cannot run.
  bool get requiredReady => nodeReady && ripgrepReady;

  Map<String, Object?> toJson() => {
    'nodeReady': nodeReady,
    'ripgrepReady': ripgrepReady,
    'uvReady': uvReady,
    'pythonReady': pythonReady,
    'pythonMissing': pythonMissing,
    'gitPresent': gitPresent,
  };
}

/// Runs a program for the probes below (tests give their own).
typedef ProcessRunner = Future<ProcessResult> Function(
  String program,
  List<String> args, {
  Map<String, String>? environment,
});

Future<ProcessResult> _defaultRunner(String program, List<String> args, {Map<String, String>? environment}) =>
    Process.run(program, args, environment: environment);

/// Whether [program] answers on PATH (tests give their own).
typedef ProgramProbe = Future<bool> Function(String program);

Future<bool> _defaultProbe(String program) async {
  try {
    final r = await Process.run(Platform.isWindows ? 'where' : 'which', [program]);
    return r.exitCode == 0;
  } on ProcessException {
    return false;
  }
}

/// Whether the PC's own Git is usable.
Future<bool> gitPresent({ProcessRunner run = _defaultRunner}) async {
  try {
    return (await run('git', ['--version'])).exitCode == 0;
  } on ProcessException {
    return false;
  }
}

/// Installs the runtime build (Node, uv, ripgrep) of [release] into [folder] through the engine file list:
/// signed, checked by SHA-256 file by file, resumable after a stop. True when installed (or already was, when
/// [alreadyThere] covered everything); false when stopped. Throws [DownloadFailure] when the download fails.
typedef RuntimeFileInstaller =
    Future<bool> Function({
      required HttpClient client,
      required EngineRelease release,
      required String folder,
      required String os,
      required String arch,
      Future<int?> Function(String path)? free,
      void Function(DownloadProgress progress)? onProgress,
    });

Future<bool> _installRuntimeFiles({
  required HttpClient client,
  required EngineRelease release,
  required String folder,
  required String os,
  required String arch,
  Future<int?> Function(String path)? free,
  void Function(DownloadProgress progress)? onProgress,
}) => runtimeDownload(release: release, folder: folder, os: os, arch: arch, free: free, onProgress: onProgress).run();

/// The download of the runtime build into [folder].
EngineDownload runtimeDownload({
  required EngineRelease release,
  required String folder,
  required String os,
  required String arch,
  Future<int?> Function(String path)? free,
  void Function(DownloadProgress progress)? onProgress,
}) => EngineDownload(
  release: release,
  asset: runtimeAsset(os, arch),
  build: runtimeBuildName(os, arch),
  // Only the build subfolder is installed and swapped; Python and uv's
  // folders beside it (in [folder]) are never touched by a refresh.
  engineFolder: RuntimePaths(folder, os).buildFolder,
  installTop: 'runtime',
  installMarker: runtimeNodeRel(os),
  apart: runtimePythonRel(os),
  free: free ?? freeBytes,
  onProgress: onProgress,
);

/// Makes the installed programs runnable (the file list restores bytes, not permissions, for files it does
/// not mark as programs; Node/uv/ripgrep are marked, this is belt and braces off Windows).
Future<void> _makeRunnable(RuntimePaths paths) async {
  if (Platform.isWindows) return;
  for (final p in [paths.node, paths.uv, paths.ripgrep]) {
    if (File(p).existsSync()) {
      try {
        await Process.run('chmod', ['755', p]);
      } on ProcessException {
        // Best effort: the file list already chmods programs.
      }
    }
  }
}

/// The local python-downloads index uv reads instead of the network: one
/// entry for the pinned build, its URL a `file://` pointer at the archive
/// in the runtime folder. Written next to the archive; returns its path.
Future<String> writeLocalPythonDownloadsIndex(RuntimePaths paths) async {
  final sep = Platform.pathSeparator;
  final sha = await sha256OfFile(paths.pythonArchive);
  final parts = pinnedPythonVersion.split('.');
  final os = paths.os;
  // uv's libc words: "gnu" on Linux, "none" everywhere else (uv's metadata
  // generator emits "none" for every non-Linux triple; "" does not parse and
  // uv skips the entry entirely — verified against uv 0.13.15).
  final libc = os == 'linux' ? 'gnu' : 'none';
  // uv's arch families, not the release asset words.
  final archFamily = switch (thisArch) {
    'arm64' => 'aarch64',
    _ => 'x86_64',
  };
  final key = 'cpython-$pinnedPythonVersion-$archFamily-$os-$libc';
  final index = {
    key: {
      'name': 'cpython',
      'arch': {'family': archFamily},
      'os': os,
      'libc': libc,
      'major': int.parse(parts[0]),
      'minor': int.parse(parts[1]),
      'patch': int.parse(parts[2]),
      'prerelease': null,
      'url': File(paths.pythonArchive).uri.toString(),
      'sha256': sha,
      'variant': null,
      'build': pinnedPythonBuild,
    },
  };
  final file = File('${paths.folder}${sep}python-downloads.json');
  file.parent.createSync(recursive: true);
  await file.writeAsString(jsonEncode(index));
  return file.path;
}

/// Installs the pinned Python 3.14 through uv from the local archive in the
/// build folder (never the network). True when Python is there afterwards.
/// Python already unpacked from the same archive (recorded in
/// [pythonInstalledFileName]) is kept as is; only a changed archive (or a
/// missing Python) runs uv again.
Future<bool> installPython(RuntimePaths paths, {ProcessRunner run = _defaultRunner}) async {
  final archiveExists = File(paths.pythonArchive).existsSync();
  final sha = archiveExists ? await sha256OfFile(paths.pythonArchive) : null;
  final installedSha = _readPythonInstalledSha(paths);
  if (paths.pythonReady) {
    if (sha == null || installedSha == sha) return true;
    if (installedSha == null) {
      // Python from before the record existed: trust it and record its archive.
      _writePythonInstalledSha(paths, sha);
      return true;
    }
    // The signed list's Python file changed: clear the old unpack so uv puts
    // the new one in its place.
    final dir = Directory(paths.pythonDir);
    if (dir.existsSync()) {
      for (final e in dir.listSync()) {
        if (e is Directory && e.path.split(Platform.pathSeparator).last.contains('3.14')) {
          e.deleteSync(recursive: true);
        }
      }
    }
  }
  if (!paths.uvReady || !archiveExists) return false;
  try {
    final indexPath = await writeLocalPythonDownloadsIndex(paths);
    final r = await run(
      paths.uv,
      ['python', 'install', '3.14', '--python-downloads-json-url', indexPath],
      environment: {...Platform.environment, ...paths.uvEnvironment},
    );
    if (r.exitCode != 0 || !paths.pythonReady) return false;
    if (sha != null) _writePythonInstalledSha(paths, sha);
    return true;
  } on ProcessException {
    return false;
  }
}

/// The system package manager that can install Git here, in preference order; null when none is found.
Future<String?> gitPackageManager({ProgramProbe hasProgram = _defaultProbe}) async {
  for (final (probe, name) in [('dnf', 'dnf'), ('apt-get', 'apt'), ('zypper', 'zypper'), ('pacman', 'pacman')]) {
    if (await hasProgram(probe)) return name;
  }
  return null;
}

/// The exact command that installs Git with [manager] through the system's own admin prompt (`pkexec`):
/// the user types the admin password into the system's window, never into ours.
List<String> gitInstallCommand(String manager) => switch (manager) {
  'dnf' => const ['pkexec', 'dnf', 'install', '-y', 'git'],
  'apt' => const ['pkexec', 'apt-get', 'install', '-y', 'git'],
  'zypper' => const ['pkexec', 'zypper', '--non-interactive', 'install', 'git'],
  'pacman' => const ['pkexec', 'pacman', '-S', '--noconfirm', 'git'],
  _ => throw ArgumentError.value(manager, 'manager', 'unknown package manager'),
};

/// Offers to install Git: picks the package manager found on this PC and runs its pkexec command. False when
/// no manager is found, when the prompt is refused or cancelled (pkexec exits 126/127), or when Git still does
/// not answer afterwards.
Future<bool> installGit({ProcessRunner run = _defaultRunner, ProgramProbe hasProgram = _defaultProbe}) async {
  final manager = await gitPackageManager(hasProgram: hasProgram);
  if (manager == null) return false;
  final command = gitInstallCommand(manager);
  try {
    final r = await run(command.first, command.sublist(1));
    if (r.exitCode != 0) return false;
  } on ProcessException {
    return false;
  }
  return gitPresent(run: run);
}

/// The shared tail of installing the runtime: make the programs runnable,
/// install Python through uv when it is missing or its archive changed
/// (failure only records [RuntimeStatus.pythonMissing]), then record whether
/// Git is present (missing is a state, with [installGit] offered through it,
/// never a failure here).
Future<RuntimeStatus> _finishRuntime(
  RuntimePaths paths,
  ProcessRunner runProcess,
  Future<bool> Function(RuntimePaths paths, {ProcessRunner run})? installPythonFn,
) => retryPythonOnly(paths, runProcess: runProcess, installPythonFn: installPythonFn);

/// Retries installing Python (missing or its archive changed) without
/// touching the runtime build, and reports the refreshed status. Setup runs
/// this in the background after the harness has started, so a Python install
/// that failed at first setup is retried at the next start instead of
/// waiting for the next runtime release — without blocking the start.
Future<RuntimeStatus> retryPythonOnly(
  RuntimePaths paths, {
  ProcessRunner runProcess = _defaultRunner,
  Future<bool> Function(RuntimePaths paths, {ProcessRunner run})? installPythonFn,
}) async {
  final pythonReady = await (installPythonFn ?? installPython)(paths, run: runProcess);
  if (pythonReady && paths.uvReady && !File(paths.skillsPython).existsSync()) {
    // First setup creates the shared skills env beside the Python installs
    // (best effort: installing a need later creates it on demand either way,
    // but a failure is logged so a permanently failing env is diagnosable).
    try {
      final result = await runProcess(
        paths.uv,
        ['venv', '--python', '3.14', paths.skillsEnvDir],
        environment: {...Platform.environment, ...paths.uvEnvironment},
      );
      if (result.exitCode != 0) {
        final err = '${result.stderr}'.trim();
        debugPrint(
          'Run My AI: creating the skills env failed (uv exit ${result.exitCode})'
          '${err.isEmpty ? '' : ': ${err.length > 300 ? err.substring(err.length - 300) : err}'}',
        );
      }
    } catch (e) {
      debugPrint('Run My AI: creating the skills env failed: $e');
    }
  }
  return RuntimeStatus(
    nodeReady: paths.nodeReady,
    ripgrepReady: paths.ripgrepReady,
    uvReady: paths.uvReady,
    pythonReady: pythonReady,
    pythonMissing: !pythonReady,
    gitPresent: await gitPresent(run: runProcess),
  );
}

/// First setup and refresh for the runtime: installs or updates Node, uv and ripgrep through the signed file
/// list (required; failures throw [DownloadFailure] like the engine download, and a later run resumes), then
/// Python through uv (failure only records [RuntimeStatus.pythonMissing]), then records whether Git is present.
///
/// When [listSha256] is the checksum of the signed file list the caller is
/// installing from and the installed record (`build.json` in the build
/// folder) already says that list made the installed build, nothing is
/// downloaded, checked, copied or swapped: the installed build is kept
/// as is and only a missing Python is installed. Callers must not run the
/// installing path under a running harness (the build folder is swapped);
/// the harness setup applies staged refreshes at the next start instead
/// (see [stageRuntimeRefresh] and [applyPendingRuntime]).
Future<RuntimeStatus> ensureRuntime({
  required HttpClient client,
  required EngineRelease release,
  required String folder,
  required String os,
  required String arch,
  String? listSha256,
  Future<int?> Function(String path)? free,
  void Function(DownloadProgress progress)? onProgress,
  RuntimeFileInstaller installFiles = _installRuntimeFiles,
  ProcessRunner runProcess = _defaultRunner,
  ProgramProbe? hasProgram,
  Future<bool> Function(RuntimePaths paths, {ProcessRunner run})? installPythonFn,
}) async {
  final paths = RuntimePaths(folder, os);
  final record = readRuntimeBuildRecord(paths);
  final unchanged = listSha256 != null && record != null && record.listSha256 == listSha256 && paths.runnable && paths.uvReady;
  if (!unchanged) {
    await installFiles(
      client: client,
      release: release,
      folder: folder,
      os: os,
      arch: arch,
      free: free,
      onProgress: onProgress,
    );
    await _makeRunnable(paths);
  }
  return _finishRuntime(paths, runProcess, installPythonFn);
}

/// Downloads a changed runtime build beside the installed one (background
/// refresh) and records it in [runtimePendingFileName] for [applyPendingRuntime]
/// at the next start. When the release's file list is still the one the
/// installed record names, nothing is read from the build folder or
/// downloaded. Returns true when a refresh is now pending. This never swaps
/// files, so it is safe while the harness is running.
Future<bool> stageRuntimeRefresh({
  required HttpClient client,
  required EngineRelease release,
  required String folder,
  required String os,
  required String arch,
  void Function(DownloadProgress progress)? onProgress,
}) async {
  final paths = RuntimePaths(folder, os);
  final record = readRuntimeBuildRecord(paths);
  final download = EngineDownload(
    release: release,
    asset: runtimeAsset(os, arch),
    build: runtimeBuildName(os, arch),
    engineFolder: paths.buildFolder,
    installTop: 'runtime',
    installMarker: runtimeNodeRel(os),
    onProgress: onProgress,
  );
  final result = await download.stageFiles(currentListSha256: record?.listSha256);
  if (result.unchanged) return false;
  final staged = result.staged;
  if (staged == null) return false;
  Directory(paths.folder).createSync(recursive: true);
  File('${paths.folder}${Platform.pathSeparator}$runtimePendingFileName').writeAsStringSync(
    jsonEncode({
      'tag': release.tag,
      'listSha256': staged.listSha256,
      'stagingDir': staged.stagingDir,
      'files': [
        for (final f in staged.files)
          {
            'path': f.path,
            'size': f.size,
            'sha256': f.sha256,
            'program': f.program,
            'link': f.link,
          },
      ],
    }),
  );
  return true;
}

/// Applies the refresh [stageRuntimeRefresh] recorded: swaps the staged
/// build in, then finishes like [ensureRuntime] (Python only when its
/// archive changed). Null when nothing is pending. Callers must not run
/// this under a running harness (the build folder is swapped).
Future<RuntimeStatus?> applyPendingRuntime({
  required String folder,
  required String os,
  required String arch,
  ProcessRunner runProcess = _defaultRunner,
  Future<bool> Function(RuntimePaths paths, {ProcessRunner run})? installPythonFn,
}) async {
  final paths = RuntimePaths(folder, os);
  final pendingFile = File('${paths.folder}${Platform.pathSeparator}$runtimePendingFileName');
  final pending = _readPendingRuntime(paths);
  if (pending == null) {
    // A damaged record would be re-read (and fail) on every start: drop it.
    if (pendingFile.existsSync()) {
      try {
        pendingFile.deleteSync();
      } on FileSystemException {
        // Best effort: the next start retries.
      }
    }
    return null;
  }
  final download = EngineDownload(
    release: EngineRelease(pending.tag, const {}),
    asset: runtimeAsset(os, arch),
    build: runtimeBuildName(os, arch),
    engineFolder: paths.buildFolder,
    installTop: 'runtime',
    installMarker: runtimeNodeRel(os),
  );
  try {
    await download.applyStaged(pending.staged);
  } on DownloadFailure {
    // A broken staged refresh must never keep the harness from starting:
    // drop its record and keep the installed runtime.
    try {
      pendingFile.deleteSync();
    } on FileSystemException {
      // Best effort: the next start retries (and drops it again).
    }
    return null;
  }
  pendingFile.deleteSync();
  await _makeRunnable(paths);
  return _finishRuntime(paths, runProcess, installPythonFn);
}

({String tag, StagedEngineFiles staged})? _readPendingRuntime(RuntimePaths paths) {
  try {
    final json = jsonDecode(File('${paths.folder}${Platform.pathSeparator}$runtimePendingFileName').readAsStringSync());
    if (json case {
      'tag': final String tag,
      'listSha256': final String listSha256,
      'stagingDir': final String stagingDir,
      'files': final List rawFiles,
    }) {
      final files = <EngineFileEntry>[];
      for (final e in rawFiles) {
        if (e case {'path': final String path, 'program': final bool program}) {
          files.add((
            path: path,
            size: e['size'] as int?,
            sha256: e['sha256'] as String?,
            program: program,
            link: e['link'] as String?,
          ));
        } else {
          return null;
        }
      }
      return (tag: tag, staged: (listSha256: listSha256, stagingDir: stagingDir, files: files));
    }
  } on FileSystemException {
    // Nothing pending.
  } on FormatException {
    // Damaged: nothing pending (a damaged record must not block a start).
  }
  return null;
}

/// Writes [status] as `runtime-state.json` in [dataDir], through a temporary file (the same pattern as
/// FolderSet.save), so a later screen or a test can read what first setup found.
void writeRuntimeState(Directory dataDir, RuntimeStatus status) {
  dataDir.createSync(recursive: true);
  final file = File('${dataDir.path}${Platform.pathSeparator}runtime-state.json');
  final tmp = File('${file.path}.tmp')..writeAsStringSync(jsonEncode(status.toJson()), flush: true);
  tmp.renameSync(file.path);
}

/// The runtime folder inside the app's data folder.
String runtimeFolderOf(Directory dataDir) => '${dataDir.path}${Platform.pathSeparator}runtime';
