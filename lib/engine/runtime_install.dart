import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show debugPrint;

import 'engine_download.dart' show thisArch;
import 'tools_list.dart' show ToolFile, recordTool;

/// Where the runtime programs live inside the runtime folder, by system.
String runtimeNodeRel(String os) => os == 'windows' ? 'node/node.exe' : 'node/bin/node';
String runtimeUvRel(String os) => os == 'windows' ? 'uv/uv.exe' : 'uv/uv';
String runtimeRipgrepRel(String os) => os == 'windows' ? 'ripgrep/rg.exe' : 'ripgrep/rg';

/// Deletes [e] and all in it, as far as that goes: a file left over is no reason to fail (Windows keeps programs in use,
/// and an NTFS drive under Linux can call a large folder "not empty" while it is being emptied: it is tried again).
void deleteAll(FileSystemEntity e) {
  for (var i = 0; i < 5 && FileSystemEntity.typeSync(e.path, followLinks: false) != FileSystemEntityType.notFound; i++) {
    try {
      e.deleteSync(recursive: e is Directory);
    } on FileSystemException catch (error) {
      if (i == 4) debugPrint('Run My AI: ${e.path} was not deleted: $error');
    }
  }
}

/// The tools the app installs for itself: Node, uv, ripgrep and, on a Windows PC without it, Git (each its own folder in
/// [buildFolder], replaced on its own) and Python with everything uv writes (beside it in [folder], never replaced with them). Which versions: see
/// tools_list.dart.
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

  String get buildFolder => _baseJoin('build');

  String get node => _join(runtimeNodeRel(os));
  String get npm => _join(os == 'windows' ? 'node/npm.cmd' : 'node/bin/npm');
  String get uv => _join(runtimeUvRel(os));
  String get ripgrep => _join(runtimeRipgrepRel(os));

  /// The app's own Git (Windows): its folder for PATH, and its shell, which the assistant's commands run in.
  String get gitCmd => _join('git/cmd');
  String get gitBash => _join('git/bin/bash.exe');

  /// Where uv installs Python (`UV_PYTHON_INSTALL_DIR`): outside the swapped
  /// build folder, so a refresh never unpacks Python again.
  String get pythonDir => _baseJoin('python');

  /// The Python archive waiting to be installed by uv (deleted once it is), and which one it is.
  String get pythonArchive => _join('python/cpython-3.14.tar.gz');
  String get pythonPin => _join('python/archive.json');

  /// The version and checksum of each installed tool.
  String get toolsRecord => _join('tools.json');

  /// Archives being downloaded, and the ones that wait to be put in place.
  String get toolsDownloads => _baseJoin('tools-download');
  String get toolsPending => _baseJoin('tools-waiting.json');

  String toolFolder(String tool) => _join(tool);

  bool hasTool(String tool) => switch (tool) {
    'node' => nodeReady,
    'uv' => uvReady,
    'ripgrep' => ripgrepReady,
    'python' => pythonReady,
    'git' => File(gitBash).existsSync(),
    _ => false,
  };

  Future<void> makeRunnable(String tool) async {
    if (Platform.isWindows) return;
    final program = switch (tool) {
      'node' => node,
      'uv' => uv,
      _ => ripgrep,
    };
    try {
      await Process.run('chmod', ['755', program]);
    } on ProcessException {
      // Best effort: the archives keep their programs' permissions.
    }
  }

  /// The installed tools let the harness run and install packages; only Python may be missing.
  bool get toolsReady => runnable && uvReady;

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

/// Whether the PC's own Git is usable. On Windows the assistant's commands run in the shell that comes with Git: one
/// without it (MinGit, inside other programs) is not enough. The harness looks in the same places (`getShellConfig`).
Future<bool> gitPresent({ProcessRunner run = _defaultRunner, bool? windows}) async {
  if (await gitVersion(run: run) == null) return false;
  if (!(windows ?? Platform.isWindows)) return true;
  for (final name in ['ProgramFiles', 'ProgramFiles(x86)']) {
    final folder = Platform.environment[name];
    if (folder != null && File('$folder\\Git\\bin\\bash.exe').existsSync()) return true;
  }
  final shell = '${(await run('git', ['var', 'GIT_SHELL_PATH'])).stdout}'.trim().replaceAll('/', r'\');
  const end = r'\usr\bin\sh.exe';
  return shell.toLowerCase().endsWith(end) &&
      File('${shell.substring(0, shell.length - end.length)}\\bin\\bash.exe').existsSync();
}

/// The version of the PC's own Git; null when there is none.
Future<String?> gitVersion({ProcessRunner run = _defaultRunner}) async {
  try {
    final r = await run('git', ['--version']);
    return r.exitCode != 0 ? null : RegExp(r'\d+(\.\d+)+').firstMatch('${r.stdout}')?[0] ?? '';
  } on ProcessException {
    return null;
  }
}

/// The local python-downloads index uv reads instead of the network: one
/// entry for the build we set, its URL a `file://` pointer at the archive
/// in the runtime folder. Written next to the archive; returns its path.
Future<String> writeLocalPythonDownloadsIndex(RuntimePaths paths, ToolFile pin) async {
  final sep = Platform.pathSeparator;
  final parts = pin.version.split('.');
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
  final key = 'cpython-${pin.version}-$archFamily-$os-$libc';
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
      'sha256': pin.sha256,
      'variant': null,
      'build': pin.build,
    },
  };
  final file = File('${paths.folder}${sep}python-downloads.json');
  file.parent.createSync(recursive: true);
  await file.writeAsString(jsonEncode(index));
  return file.path;
}

/// Installs the Python whose archive waits in [RuntimePaths.pythonArchive] through uv (never from the network) in place
/// of the one there; the old one is deleted once the new one works, and comes back if it does not. The packages skills
/// installed stay. True when a Python is there and none waits any more.
Future<bool> installPython(RuntimePaths paths, {ProcessRunner run = _defaultRunner}) async {
  final ToolFile? pin;
  try {
    pin = File(paths.pythonArchive).existsSync()
        ? ToolFile.of(jsonDecode(File(paths.pythonPin).readAsStringSync()))
        : null;
  } on Exception {
    return false;
  }
  if (pin == null) return paths.pythonReady;
  if (!paths.uvReady) return false;
  final sep = Platform.pathSeparator, dir = Directory(paths.pythonDir), aside = Directory('${paths.pythonDir}-old');
  List<FileSystemEntity> pythons(Directory d) => [
    if (d.existsSync())
      for (final e in d.listSync(followLinks: false))
        if (e.path.split(sep).last.startsWith('cpython-3.14')) e,
  ];
  void move(Directory from, Directory to) {
    to.createSync(recursive: true);
    for (final e in pythons(from)) {
      e.renameSync('${to.path}$sep${e.path.split(sep).last}');
    }
  }

  void clear(Directory d) {
    pythons(d).forEach(deleteAll);
  }

  /// The old one back in its place (also after an install that was cut off).
  void back() {
    if (pythons(aside).isEmpty) return;
    clear(dir);
    move(aside, dir);
  }

  try {
    back();
    final had = paths.pythonReady;
    move(dir, aside);
    final index = await writeLocalPythonDownloadsIndex(paths, pin);
    final r = await run(
      paths.uv,
      ['python', 'install', '3.14', '--python-downloads-json-url', index],
      environment: {...Platform.environment, ...paths.uvEnvironment},
    );
    if (r.exitCode != 0 || !paths.pythonReady) {
      debugPrint('Run My AI: Python ${pin.version} was not installed (uv exit ${r.exitCode}): ${r.stderr}');
      clear(dir);
      back();
      return false;
    }
    if (had && File(paths.skillsPython).existsSync()) {
      await run(
        paths.uv,
        ['venv', '--allow-existing', '--python', '3.14', paths.skillsEnvDir],
        environment: {...Platform.environment, ...paths.uvEnvironment},
      );
    }
    recordTool(paths, 'python', version: pin.version, sha256: pin.sha256);
    deleteAll(aside);
    deleteAll(Directory(paths.pythonArchive).parent);
    return true;
  } on Exception catch (e) {
    debugPrint('Run My AI: Python ${pin.version} was not installed: $e');
    try {
      back();
    } on FileSystemException {
      // (still in use: it comes back at the next try)
    }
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

/// Installs the Python that waits, makes the shared environment of the skills, and tells what is there. A Python that
/// failed is tried again at the next start.
Future<RuntimeStatus> finishTools(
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
    gitPresent: paths.hasTool('git') || await gitPresent(run: runProcess),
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
