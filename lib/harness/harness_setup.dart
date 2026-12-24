import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart' show debugPrint, kDebugMode;

import '../data/storage.dart';
import '../engine/engine_download.dart';
import 'command_groups.dart';
import '../engine/runtime_install.dart';
import '../engine/tools_list.dart';
import '../state/installed.dart' show cleanupSkillTempFolders, ensureExistingSkillNodeLinks;
import '../system/downloads.dart' show DownloadProgress, DownloadFailure;
import 'harness_process.dart';
import 'skills_env.dart';
import 'setup_progress.dart';
import 'term_helper.dart';

String _join(String folder, String name) => '$folder${Platform.pathSeparator}$name';

/// The folder holding the built harness bundle (`cli.js`): the first of
/// [setting] (the `harnessBundlePath` setting), the
/// `RUNMYAI_HARNESS_BUNDLE` environment variable and `harness/` next to the
/// app's executable ([executableFolder]) that exists; null when none does.
/// [environment] and [executableFolder] default to this process's own;
/// [exists] is for tests.
String? harnessBundleFolder({
  String? setting,
  Map<String, String>? environment,
  String? executableFolder,
  bool Function(String folder)? exists,
}) {
  final env = environment ?? Platform.environment;
  final exeFolder = executableFolder ?? File(Platform.resolvedExecutable).parent.path;
  final there = exists ?? (String folder) => Directory(folder).existsSync();
  for (final folder in [setting, env['RUNMYAI_HARNESS_BUNDLE'], _join(exeFolder, 'harness')]) {
    if (folder != null && folder.isNotEmpty && there(folder)) return folder;
  }
  return null;
}

/// The terminal helper: the one the release ships inside the harness [bundle]; a bundle without it (a development
/// build) uses the one in the runtime folder [runtime].
String termHelperPath(String? bundle, String runtime) {
  final name = Platform.isWindows ? 'term-helper.exe' : 'term-helper';
  if (bundle != null && File(_join(bundle, name)).existsSync()) return _join(bundle, name);
  return _join(runtime, name);
}

/// The folder holding the harness's own data (its agent directory lives in
/// `agent/` under it): never `~/.pi`.
String harnessFolderOf(Directory dataDir) => _join(dataDir.path, 'harness');

/// Creates the harness manager for [storage] and, in the background, installs
/// the runtime it needs (first setup) and starts the harness once Node is
/// there. The manager is returned at once so the app can stop it on close
/// while setup is still running. When no bundle folder exists
/// ([harnessBundleFolder]) the returned manager is in its error state and
/// nothing is started. [environment], [executableFolder] and [exists] are
/// passed to [harnessBundleFolder] (for tests).
HarnessManager startHarnessSetup(
  Storage storage, {
  Map<String, String>? environment,
  String? executableFolder,
  bool Function(String folder)? exists,
}) {
  final dataDir = storage.dir;
  final prefs = storage.readPrefs();
  final bundle = harnessBundleFolder(
    setting: prefs.harnessBundlePath,
    environment: environment,
    executableFolder: executableFolder,
    exists: exists,
  );
  final harnessFolder = harnessFolderOf(dataDir);
  final runtimeFolder = runtimeFolderOf(dataDir);
  final paths = RuntimePaths(runtimeFolder, thisOs);
  final termHelper = TermHelperManager(
    helperPath: termHelperPath(bundle, paths.folder),
    agentDir: _join(harnessFolder, 'agent'),
    cacheDir: _join(harnessFolder, 'cache'),
  );
  final manager = HarnessManager(
    termHelper: termHelper,
    // No bundle: never started, so the CLI path is never used.
    bundleCli: bundle == null ? '' : _join(bundle, 'cli.js'),
    nodePath: paths.node,
    agentDir: _join(harnessFolder, 'agent'),
    homeDir: _join(harnessFolder, 'home'),
    pathEntries: paths.pathEntries,
    gitCmd: Platform.isWindows ? paths.gitCmd : null,
    gitBash: Platform.isWindows ? paths.gitBash : null,
    uvEnvironment: paths.uvEnvironment,
    skillsPython: SkillsEnv(paths).python,
    skillsNode: SkillsNodeEnv(paths).dir,
    // The dev bridge exists only in debug builds (the manager also drops
    // it in release, so this is belt and braces, not the only gate).
    bridgeDir: kDebugMode ? Platform.environment['RUNMYAI_HARNESS_BRIDGE_DIR'] : null,
    logFile: File(_join(harnessFolder, 'harness.log')),
  );
  if (bundle == null) {
    const message = 'The harness bundle was not found, so the harness could not be started.';
    manager.reportError(message);
    manager.setup.update((s) => s.copyWith(looked: true, tools: const SetupPart(PartPhase.failed, message: message)));
    return manager;
  }
  unawaited(cleanupSkillTempFolders(dataDir));
  ensureExistingSkillNodeLinks(dataDir, paths);
  unawaited(_setup(storage, manager, paths));
  return manager;
}

/// At the app's start: looks what is there and starts the harness if its tools are. Nothing is downloaded: what is
/// missing waits for the user's click in the setup step ([_getTools]).
Future<void> _setup(Storage storage, HarnessManager manager, RuntimePaths paths) async {
  final progress = manager.setup
    ..start = () {
      final now = manager.setup.value;
      if (now.tools.phase == PartPhase.failed) {
        manager.retry();
      } else if (now.tools.phase == PartPhase.missing) {
        unawaited(_getTools(storage, manager, paths));
      } else if (now.python.phase case PartPhase.missing || PartPhase.failed) {
        File(paths.pythonArchive).existsSync()
            ? unawaited(_setUpPython(storage, paths, manager.setup))
            : unawaited(_getTools(storage, manager, paths));
      }
    }
    ..installGit = (() => Platform.isWindows ? _getTools(storage, manager, paths) : _installGit(manager.setup))
    ..checkGit = (() => _checkGit(manager.setup, paths));
  final gitChecked = _checkGit(progress, paths);
  try {
    // Leftovers from an app crash: detached command groups a previous harness
    // recorded before it (and the app) died are ended before starting fresh.
    await cleanupRecordedCommandGroups(manager.agentDir);
    // The terminal helper starts before the harness and outlives its
    // restarts (jobs survive them by design). Best effort here: a missing
    // or failing helper reports its own error state and never blocks the
    // harness start (nothing consumes it until the jobs chunk lands).
    final termHelper = manager.termHelper;
    if (termHelper != null) unawaited(termHelper.start());
    // An update of the tools that could not be put in place while they were in use: now nothing uses them. One that
    // does not work out is dropped (the update is offered again); the tools there stay.
    if (toolsWaiting(paths)) {
      try {
        await putToolsInPlace(paths);
      } on Exception catch (e) {
        debugPrint('Run My AI: the downloaded tools were not put in place: $e');
        dropWaitingTools(paths);
      }
    }
    progress.update(
      (s) => s.copyWith(
        tools: SetupPart(paths.toolsReady ? PartPhase.done : PartPhase.missing),
        python: SetupPart(paths.pythonReady ? PartPhase.done : PartPhase.missing),
      ),
    );
    // Once Git and the parts' first state are known, the setup has looked (the first-start step decides only then).
    unawaited(gitChecked.then((_) => progress.update((s) => s.copyWith(looked: true))));
    if (!paths.toolsReady) return;
    await manager.start();
    if (File(paths.pythonArchive).existsSync() && paths.pythonReady) unawaited(_setUpPython(storage, paths, progress));
  } catch (e) {
    // Errors (TypeError and friends) are not Exceptions in Dart: never let
    // setup die silently without an error state and without a harness.
    _toolsFailed(manager, 'The harness could not be started: $e', () => _setup(storage, manager, paths));
  }
}

/// The user's click: downloads the tools that are missing and puts them in place, then sets Python up and starts the
/// harness. With only Python or Git missing the harness runs already, and only that is fetched. A Windows PC without Git
/// gets the app's own with them.
Future<void> _getTools(Storage storage, HarnessManager manager, RuntimePaths paths) async {
  final progress = manager.setup, all = !paths.toolsReady;
  final python = !progress.value.python.done && !File(paths.pythonArchive).existsSync();
  final git =
      Platform.isWindows &&
      progress.value.canInstallGit &&
      (progress.value.git == GitPhase.missing || progress.value.git == GitPhase.failed);
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 20);
  const nothing = DownloadProgress(done: 0, total: 0);
  var paused = false, fetched = false;
  ToolsDownload? download;
  // Meanwhile the harness counts as starting: a message sent waits for it.
  if (all) manager.markSettingUp();
  progress
    ..update(
      (s) => s.copyWith(
        tools: all ? SetupPart(PartPhase.working, progress: s.tools.progress) : null,
        python: s.python.done ? null : SetupPart(PartPhase.waiting, progress: s.python.progress),
        git: git ? GitPhase.installing : null,
        gitProgress: git ? s.gitProgress ?? nothing : null,
      ),
    )
    ..pause = () {
      if (fetched || !progress.value.downloading) return;
      paused = true;
      download?.stop();
      progress.update(
        (s) => s.copyWith(
          tools: all ? SetupPart(PartPhase.missing, progress: s.tools.progress ?? nothing) : null,
          python: s.python.done
              ? null
              : SetupPart(PartPhase.missing, progress: s.python.progress ?? (all ? null : nothing)),
          git: git ? GitPhase.missing : null,
        ),
      );
    };
  try {
    final set = await fetchTools(client);
    if (paused) return;
    final files = download = ToolsDownload(
      paths,
      set,
      [
        if (all) ...changedTools(paths, set) else if (python) 'python',
        if (git && set.tools.containsKey('git')) 'git',
      ],
      onProgress: (p) {
        if (paused) return;
        progress.update((s) {
          final python = p.apart['python'], own = p.apart.values, speed = p.bytesPerSecond;
          final rest = p.total - own.fold<int>(0, (sum, o) => sum + o.total);
          return s.copyWith(
            tools: !all || rest == 0
                ? null
                : SetupPart(
                    PartPhase.working,
                    progress: DownloadProgress(
                      done: p.done - own.fold<int>(0, (sum, o) => sum + o.done),
                      total: rest,
                      bytesPerSecond: speed == null ? null : speed - own.fold<double>(0, (sum, o) => sum + (o.bytesPerSecond ?? 0)),
                    ),
                  ),
            python: python == null || s.python.done ? null : SetupPart(PartPhase.waiting, progress: python),
            gitProgress: p.apart['git'],
          );
        });
      },
    );
    if (!await files.run() || paused) return;
    fetched = true;
    String? noGit;
    try {
      await putToolsInPlace(paths);
    } on Exception catch (e) {
      // (Git comes last: the rest is in place and works without it)
      if (!git || !paths.toolsReady || (python && !File(paths.pythonArchive).existsSync())) rethrow;
      noGit = e is DownloadFailure ? e.message : 'Git could not be installed: $e';
    }
    if (!paths.toolsReady) throw const DownloadFailure('The tools were not installed.');
    if (git) {
      progress.update(
        (s) => paths.hasTool('git')
            ? s.copyWith(git: GitPhase.present)
            : s.copyWith(git: GitPhase.failed, gitMessage: noGit ?? 'There is no Git for this PC in the list.'),
      );
    }
    progress.update(
      (s) => s.copyWith(
        tools: SetupPart(PartPhase.done, progress: s.tools.progress),
        python: SetupPart(PartPhase.working, progress: s.python.progress),
      ),
    );
    await _setUpPython(storage, paths, progress);
    if (all) await manager.start();
  } catch (e) {
    // (never silent: Errors are not Exceptions in Dart)
    if (paused) return;
    final why = e is DownloadFailure ? e.message : 'The tools could not be installed: $e';
    if (git) progress.update((s) => s.copyWith(git: GitPhase.failed, gitMessage: why));
    if (all) {
      _toolsFailed(manager, why, () => _getTools(storage, manager, paths));
    } else if (python) {
      progress.update(
        (s) => s.copyWith(
          python: SetupPart(PartPhase.failed, progress: s.python.progress, message: why),
        ),
      );
    }
  } finally {
    client.close(force: true);
  }
}

/// The setup failed before the harness could run: the error state (Try again runs the setup again) and the tools'
/// part shows why.
void _toolsFailed(HarnessManager manager, String message, Future<void> Function() retry) {
  manager.reportError(message, retry: retry);
  manager.setup.update(
    (s) => s.copyWith(
      tools: SetupPart(PartPhase.failed, progress: s.tools.progress, message: message),
      python: s.python.done ? null : SetupPart(PartPhase.missing, progress: s.python.progress),
      looked: true,
    ),
  );
}

/// Installs the Python that was downloaded and records what is there. The setup step shows how it went.
Future<void> _setUpPython(Storage storage, RuntimePaths paths, SetupProgress progress) async {
  SetupPart part(PartPhase phase, [String? message]) =>
      SetupPart(phase, progress: progress.value.python.progress, message: message);
  // (one that works already shows as done while a newer one takes its place)
  if (!paths.pythonReady) progress.update((s) => s.copyWith(python: part(PartPhase.working)));
  String? why;
  try {
    writeRuntimeState(storage.dir, await finishTools(paths));
  } catch (e) {
    why = ': $e';
  }
  progress.update(
    (s) => s.copyWith(
      python: paths.pythonReady
          ? part(PartPhase.done)
          : part(PartPhase.failed, 'Python 3.14 could not be set up${why ?? '.'}'),
    ),
  );
}

/// Looks whether the PC's Git (or the app's own) is there, and whether the app can install it here.
Future<void> _checkGit(SetupProgress progress, RuntimePaths paths) async {
  if (paths.hasTool('git') || await gitPresent()) {
    progress.update((s) => s.copyWith(git: GitPhase.present));
    return;
  }
  final canInstall = Platform.isWindows ? thisArch == 'x64' : Platform.isLinux && await gitPackageManager() != null;
  if (progress.value.git == GitPhase.installing) return;
  progress.update((s) => s.copyWith(git: GitPhase.missing, canInstallGit: canInstall));
}

/// Installs Git through the system's package manager (its own password window), then looks again.
Future<void> _installGit(SetupProgress progress) async {
  progress.update((s) => s.copyWith(git: GitPhase.installing));
  if (await installGit()) {
    progress.update((s) => s.copyWith(git: GitPhase.present));
  } else {
    progress.update(
      (s) => s.copyWith(
        git: GitPhase.failed,
        gitMessage: 'Git was not installed: the password window was closed, or the install did not finish.',
      ),
    );
  }
}
