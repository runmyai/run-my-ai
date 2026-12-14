import 'dart:convert';
import 'dart:io';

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

/// The runtime folder's programs and Python home.
class RuntimePaths {
  const RuntimePaths(this.folder, this.os);

  final String folder;
  final String os;

  String _join(String rel) {
    final sep = Platform.pathSeparator;
    return '$folder$sep${rel.replaceAll('/', sep)}';
  }

  String get node => _join(runtimeNodeRel(os));
  String get uv => _join(runtimeUvRel(os));
  String get ripgrep => _join(runtimeRipgrepRel(os));

  /// Where uv installs Python (`UV_PYTHON_INSTALL_DIR`).
  String get pythonDir => '$folder${Platform.pathSeparator}python';

  /// The pinned Python archive uv installs from (a local file, never the network).
  String get pythonArchive => _join(runtimePythonRel(os));

  /// uv's cache, kept inside our folder (`UV_CACHE_DIR`).
  String get uvCacheDir => '$folder${Platform.pathSeparator}uv-cache';

  /// uv's config home, kept inside our folder (`UV_CONFIG_DIR`).
  String get uvConfigDir => '$folder${Platform.pathSeparator}uv-config';

  /// uv's tool/data home, kept inside our folder (`UV_TOOL_DIR`).
  String get uvToolDir => '$folder${Platform.pathSeparator}uv-tools';

  /// The environment that keeps every uv the harness or this installer runs
  /// inside our folders: cache, config, tool dir and Python installs.
  Map<String, String> get uvEnvironment => {
    'UV_CACHE_DIR': uvCacheDir,
    'UV_CONFIG_DIR': uvConfigDir,
    'UV_TOOL_DIR': uvToolDir,
    'UV_PYTHON_INSTALL_DIR': pythonDir,
    'UV_NO_PROGRESS': '1',
  };

  /// The folders holding the programs, for the harness's PATH (ripgrep first: the harness looks only there).
  List<String> get pathEntries => [
    _join('ripgrep'),
    _join(os == 'windows' ? 'node' : 'node/bin'),
    _join('uv'),
  ];

  bool get nodeReady => File(node).existsSync();
  bool get uvReady => File(uv).existsSync();
  bool get ripgrepReady => File(ripgrep).existsSync();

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
}) {
  final download = EngineDownload(
    release: release,
    asset: runtimeAsset(os, arch),
    build: runtimeBuildName(os, arch),
    engineFolder: folder,
    installTop: 'runtime',
    installMarker: runtimeNodeRel(os),
    free: free ?? freeBytes,
    onProgress: onProgress,
  );
  return download.run();
}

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
  final libc = os == 'windows' ? '' : 'gnu';
  // uv's arch families, not the release asset words.
  final archFamily = switch (thisArch) {
    'arm64' => 'aarch64',
    _ => 'x86_64',
  };
  final key = 'cpython-$pinnedPythonVersion-$archFamily-$os${libc.isEmpty ? '' : '-$libc'}';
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
/// runtime folder (never the network). True when Python is there afterwards.
Future<bool> installPython(RuntimePaths paths, {ProcessRunner run = _defaultRunner}) async {
  if (paths.pythonReady) return true;
  if (!paths.uvReady || !File(paths.pythonArchive).existsSync()) return false;
  try {
    final indexPath = await writeLocalPythonDownloadsIndex(paths);
    final r = await run(
      paths.uv,
      ['python', 'install', '3.14', '--python-downloads-json-url', indexPath],
      environment: {...Platform.environment, ...paths.uvEnvironment},
    );
    return r.exitCode == 0 && paths.pythonReady;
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

/// First setup and refresh for the runtime: installs or updates Node, uv and ripgrep through the signed file
/// list (required; failures throw [DownloadFailure] like the engine download, and a later run resumes), then
/// Python through uv (failure only
/// records [RuntimeStatus.pythonMissing]), then records whether Git is present (missing is a state, with
/// [installGit] offered through it, never a failure here).
Future<RuntimeStatus> ensureRuntime({
  required HttpClient client,
  required EngineRelease release,
  required String folder,
  required String os,
  required String arch,
  Future<int?> Function(String path)? free,
  void Function(DownloadProgress progress)? onProgress,
  RuntimeFileInstaller installFiles = _installRuntimeFiles,
  ProcessRunner runProcess = _defaultRunner,
  ProgramProbe? hasProgram,
  Future<bool> Function(RuntimePaths paths, {ProcessRunner run})? installPythonFn,
}) async {
  final paths = RuntimePaths(folder, os);
  // Always refresh through the signed list (like the engine): files whose
  // checksum is already in the folder are kept, changed ones downloaded.
  // Callers must not run this under a running harness (the folder is swapped).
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
  final pythonReady = await (installPythonFn ?? installPython)(paths, run: runProcess);
  return RuntimeStatus(
    nodeReady: paths.nodeReady,
    ripgrepReady: paths.ripgrepReady,
    uvReady: paths.uvReady,
    pythonReady: pythonReady,
    pythonMissing: !pythonReady,
    gitPresent: await gitPresent(run: runProcess),
  );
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
