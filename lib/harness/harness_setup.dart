import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart' show kDebugMode;

import '../data/storage.dart';
import '../engine/engine_download.dart';
import 'command_groups.dart';
import '../engine/runtime_install.dart';
import '../system/downloads.dart' show DownloadFailure;
import 'harness_process.dart';
import 'term_helper.dart';

String _join(String folder, String name) =>
    '$folder${Platform.pathSeparator}$name';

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
    helperPath: _join(paths.folder, Platform.isWindows ? 'term-helper.exe' : 'term-helper'),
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
    // The dev bridge exists only in debug builds (the manager also drops
    // it in release, so this is belt and braces, not the only gate).
    bridgeDir: kDebugMode ? Platform.environment['RUNMYAI_HARNESS_BRIDGE_DIR'] : null,
    logFile: File(_join(harnessFolder, 'harness.log')),
  );
  if (bundle == null) {
    manager.reportError('The harness bundle was not found, so the harness could not be started.');
    return manager;
  }
  unawaited(_setup(storage, manager, paths));
  return manager;
}

Future<void> _setup(Storage storage, HarnessManager manager, RuntimePaths paths) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 20);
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
    if (paths.runnable) {
      // The installed runtime can run the harness: start at once, without
      // asking the network anything. The refresh check runs afterwards in
      // the background and only stages a changed build for the next start.
      await manager.start();
      unawaited(_backgroundRefresh(paths));
      unawaited(_backgroundPythonRetry(storage, paths));
      return;
    }
    // First setup: no runnable runtime yet, so installing waits for the
    // release (an installed-but-incomplete runtime takes the same path).
    EngineRelease? release;
    try {
      release = await latestEngineRelease(client, engineReleases);
    } on DownloadFailure {
      release = null; // offline or GitHub down: nothing runnable to start
    }
    if (release == null) {
      manager.reportError('No engine release was found, so the harness runtime was not installed.');
      return;
    }
    final status = await ensureRuntime(
      client: client,
      release: release,
      folder: paths.folder,
      os: paths.os,
      arch: thisArch,
    );
    writeRuntimeState(storage.dir, status);
    if (!status.requiredReady) {
      manager.reportError('Node and ripgrep are required for the harness, but they are not installed.');
      return;
    }
    await manager.start();
  } on DownloadFailure catch (e) {
    // An installed runtime starts anyway; only a missing one is an error.
    if (paths.runnable) {
      await manager.start();
      unawaited(_backgroundRefresh(paths));
      unawaited(_backgroundPythonRetry(storage, paths));
    } else {
      manager.reportError(e.message);
    }
  } on Exception catch (e) {
    manager.reportError('The harness could not be started: $e');
  } catch (e) {
    // Errors (TypeError and friends) are not Exceptions in Dart: never let
    // setup die silently without an error state and without a harness.
    manager.reportError('The harness could not be started: $e');
  } finally {
    client.close(force: true);
  }
}

/// Retries a missing Python install in the background after the harness has
/// started, then refreshes the recorded runtime state. Never blocks the
/// start and never reports an error (Python only affects skills that need it).
Future<void> _backgroundPythonRetry(Storage storage, RuntimePaths paths) async {
  if (paths.pythonReady) return;
  try {
    final status = await retryPythonOnly(paths);
    writeRuntimeState(storage.dir, status);
  } catch (_) {
    // The next start retries again.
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
    await stageRuntimeRefresh(
      client: client,
      release: release,
      folder: paths.folder,
      os: paths.os,
      arch: thisArch,
    );
  } catch (_) {
    // Offline or the release is unreachable: the next start checks again.
  } finally {
    client.close(force: true);
  }
}
