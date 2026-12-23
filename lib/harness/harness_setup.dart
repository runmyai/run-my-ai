import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart' show kDebugMode;

import '../data/storage.dart';
import '../engine/engine_download.dart';
import 'command_groups.dart';
import '../engine/runtime_install.dart';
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
  unawaited(_setup(storage, manager, paths, ask: true));
  return manager;
}

/// The setup stopped its download because the user paused it (the setup step shows that already).
class _Paused implements Exception {
  const _Paused();
}

/// With [ask] (at the app's start) nothing is downloaded or installed: what is missing waits for the user's click in the
/// setup step.
Future<void> _setup(Storage storage, HarnessManager manager, RuntimePaths paths, {bool ask = false}) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 20);
  final progress = manager.setup
    ..start = () {
      final now = manager.setup.value;
      if (now.tools.phase case PartPhase.missing || PartPhase.failed) {
        final failed = now.tools.phase == PartPhase.failed;
        manager.setup.update(
          (s) => s.copyWith(
            tools: SetupPart(PartPhase.working, progress: s.tools.progress),
            python: s.python.done ? null : SetupPart(PartPhase.waiting, progress: s.python.progress),
          ),
        );
        failed ? manager.retry() : unawaited(_setup(storage, manager, paths));
      } else if (now.python.phase case PartPhase.missing || PartPhase.failed when now.tools.done) {
        unawaited(_setUpPython(storage, paths, manager.setup));
      }
    }
    ..installGit = (() => _installGit(manager.setup))
    ..checkGit = (() => _checkGit(manager.setup));
  final gitChecked = _checkGit(progress);
  // Once Git and the parts' first state are known, the setup has looked (the first-start step decides only then).
  void looked() => unawaited(gitChecked.then((_) => progress.update((s) => s.copyWith(looked: true))));
  var paused = false;
  EngineDownload? download;
  if (!ask) {
    progress.pause = () {
      final tools = progress.value.tools;
      if (tools.phase != PartPhase.working) return;
      paused = true;
      download?.stop();
      progress.update(
        (s) => s.copyWith(
          tools: SetupPart(PartPhase.missing, progress: tools.progress ?? const DownloadProgress(done: 0, total: 0)),
          python: s.python.done ? null : SetupPart(PartPhase.missing, progress: s.python.progress),
        ),
      );
    };
  }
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
    // A refresh staged in the background of an earlier run is applied now,
    // before the harness starts: local work only, never under a running
    // harness and never waiting for the network. A failed apply keeps the
    // installed build (applyPendingRuntime drops a broken pending record);
    // any error here at all must not stop the harness from starting.
    RuntimeStatus? applied;
    try {
      applied = await applyPendingRuntime(folder: paths.folder, os: paths.os, arch: thisArch);
    } catch (_) {
      applied = null;
    }
    if (applied != null) writeRuntimeState(storage.dir, applied);
    if (paths.buildWhole) {
      // The installed runtime can run the harness: start at once, without
      // asking the network anything. The refresh check runs afterwards in
      // the background and only stages a changed build for the next start.
      progress.update(
        (s) => s.copyWith(
          tools: const SetupPart(PartPhase.done),
          python: SetupPart(
            paths.pythonReady
                ? PartPhase.done
                : ask
                ? PartPhase.missing
                : PartPhase.working,
          ),
        ),
      );
      looked();
      await manager.start();
      unawaited(_backgroundRefresh(paths));
      if (paths.pythonReady || !ask) unawaited(_setUpPython(storage, paths, progress));
      return;
    }
    if (ask) {
      progress.update(
        (s) => s.copyWith(
          tools: const SetupPart(PartPhase.missing),
          python: SetupPart(paths.pythonReady ? PartPhase.done : PartPhase.missing),
        ),
      );
      looked();
      return;
    }
    // First setup: no runnable runtime yet, so installing waits for the
    // release (an installed-but-incomplete runtime takes the same path).
    // Meanwhile the harness counts as starting: a message sent waits for it.
    manager.markSettingUp();
    if (paused) return;
    progress.update(
      (s) => s.copyWith(
        tools: SetupPart(PartPhase.working, progress: s.tools.progress),
        python: s.python.done ? null : SetupPart(PartPhase.waiting, progress: s.python.progress),
      ),
    );
    looked();
    EngineRelease? release;
    try {
      release = await latestEngineRelease(client, engineReleases);
    } on DownloadFailure {
      release = null; // offline or GitHub down: nothing runnable to start
    }
    if (paused) return;
    if (release == null) {
      _toolsFailed(
        manager,
        storage,
        paths,
        'No engine release was found, so the assistant\'s tools were not installed.',
      );
      return;
    }
    final status = await ensureRuntime(
      client: client,
      release: release,
      folder: paths.folder,
      os: paths.os,
      arch: thisArch,
      onProgress: (p) {
        if (paused) return;
        progress.update((s) {
          final python = s.python.done ? null : p.apart;
          if (python == null) return s.copyWith(tools: SetupPart(PartPhase.working, progress: p));
          final speed = p.bytesPerSecond;
          return s.copyWith(
            tools: SetupPart(
              PartPhase.working,
              progress: DownloadProgress(
                done: p.done - python.done,
                total: p.total - python.total,
                bytesPerSecond: speed == null ? null : speed - (python.bytesPerSecond ?? 0),
              ),
            ),
            python: SetupPart(PartPhase.waiting, progress: python),
          );
        });
      },
      installFiles:
          ({required client, required release, required folder, required os, required arch, free, onProgress}) async {
            final files = download = runtimeDownload(
              release: release,
              folder: folder,
              os: os,
              arch: arch,
              free: free,
              onProgress: onProgress,
            );
            if (!await files.run() || paused) throw const _Paused();
            return true;
          },
      installPythonFn: (paths, {run = _run}) async {
        progress.update(
          (s) => s.copyWith(
            tools: SetupPart(PartPhase.done, progress: s.tools.progress),
            python: s.python.done ? null : SetupPart(PartPhase.working, progress: s.python.progress),
          ),
        );
        return installPython(paths, run: run);
      },
    );
    writeRuntimeState(storage.dir, status);
    if (!status.requiredReady) {
      _toolsFailed(
        manager,
        storage,
        paths,
        'Node and ripgrep are required for the harness, but they are not installed.',
      );
      return;
    }
    progress.update(
      (s) => s.copyWith(
        tools: SetupPart(PartPhase.done, progress: s.tools.progress),
        python: status.pythonReady
            ? const SetupPart(PartPhase.done)
            : const SetupPart(PartPhase.failed, message: 'Python 3.14 could not be set up.'),
      ),
    );
    await manager.start();
  } on _Paused {
    return;
  } on DownloadFailure catch (e) {
    if (paused) return;
    // An installed runtime starts anyway; only a missing one is an error.
    if (paths.buildWhole) {
      manager.setup.update((s) => s.copyWith(tools: const SetupPart(PartPhase.done)));
      await manager.start();
      unawaited(_backgroundRefresh(paths));
      unawaited(_setUpPython(storage, paths, manager.setup));
    } else {
      _toolsFailed(manager, storage, paths, e.message);
    }
  } on Exception catch (e) {
    _toolsFailed(manager, storage, paths, 'The harness could not be started: $e');
  } catch (e) {
    // Errors (TypeError and friends) are not Exceptions in Dart: never let
    // setup die silently without an error state and without a harness.
    _toolsFailed(manager, storage, paths, 'The harness could not be started: $e');
  } finally {
    client.close(force: true);
  }
}

/// The setup failed before the harness could run: the error state (Try again runs the setup again) and the tools'
/// part shows why.
void _toolsFailed(HarnessManager manager, Storage storage, RuntimePaths paths, String message) {
  manager.reportError(message, retry: () => _setup(storage, manager, paths));
  manager.setup.update(
    (s) => s.copyWith(
      tools: SetupPart(PartPhase.failed, progress: s.tools.progress, message: message),
      python: s.python.done ? null : SetupPart(PartPhase.missing, progress: s.python.progress),
      looked: true,
    ),
  );
}

Future<ProcessResult> _run(String program, List<String> args, {Map<String, String>? environment}) =>
    Process.run(program, args, environment: environment);

/// Sets Python up when it is missing (after the harness started; it never holds the harness), then records the
/// runtime state. The setup step shows how it went.
Future<void> _setUpPython(Storage storage, RuntimePaths paths, SetupProgress progress) async {
  if (paths.pythonReady) {
    progress.update((s) => s.copyWith(python: const SetupPart(PartPhase.done)));
    return;
  }
  progress.update((s) => s.copyWith(python: const SetupPart(PartPhase.working)));
  try {
    final status = await retryPythonOnly(paths);
    writeRuntimeState(storage.dir, status);
    progress.update(
      (s) => s.copyWith(
        python: status.pythonReady
            ? const SetupPart(PartPhase.done)
            : const SetupPart(PartPhase.failed, message: 'Python 3.14 could not be set up.'),
      ),
    );
  } catch (e) {
    progress.update(
      (s) => s.copyWith(python: SetupPart(PartPhase.failed, message: 'Python 3.14 could not be set up: $e')),
    );
  }
}

/// Looks whether the PC's Git is there, and whether the app can install it here.
Future<void> _checkGit(SetupProgress progress) async {
  if (await gitPresent()) {
    progress.update((s) => s.copyWith(git: GitPhase.present));
    return;
  }
  final canInstall = Platform.isLinux && await gitPackageManager() != null;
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

/// The background runtime refresh: asks the release for its file list and,
/// when it changed since the installed build, downloads the changed files
/// beside the installed build and records them for the next start. It never
/// swaps files under the running harness and never reports an error (the
/// installed build keeps running; the next start retries the check).
Future<void> _backgroundRefresh(RuntimePaths paths) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 20);
  try {
    final release = await latestEngineRelease(client, engineReleases);
    if (release == null) return;
    await stageRuntimeRefresh(client: client, release: release, folder: paths.folder, os: paths.os, arch: thisArch);
  } catch (_) {
    // Offline or the release is unreachable: the next start checks again.
  } finally {
    client.close(force: true);
  }
}
