import 'dart:async';
import 'dart:io';

import '../data/storage.dart';
import '../engine/engine_download.dart';
import 'command_groups.dart';
import '../engine/runtime_install.dart';
import '../system/downloads.dart' show DownloadFailure;
import 'harness_process.dart';

/// Development path of the harness bundle built in this repository
/// (`packages/coding-agent/dist/bundle` of the harness checkout). The
/// `harnessBundlePath` setting overrides it; how the release packages the
/// bundle comes later.
const devHarnessBundlePath =
    '/run/media/Harin/Shared/Projects/MoE_Lab/traces/prs/wt-harness/harness/packages/coding-agent/dist/bundle';

String _join(String folder, String name) =>
    '$folder${Platform.pathSeparator}$name';

/// The folder holding the harness's own data (its agent directory lives in
/// `agent/` under it): never `~/.pi`.
String harnessFolderOf(Directory dataDir) => _join(dataDir.path, 'harness');

/// Creates the harness manager for [storage] and, in the background, installs
/// the runtime it needs (first setup) and starts the harness once Node is
/// there. The manager is returned at once so the app can stop it on close
/// while setup is still running.
HarnessManager startHarnessSetup(Storage storage) {
  final dataDir = storage.dir;
  final prefs = storage.readPrefs();
  final bundle = prefs.harnessBundlePath ?? devHarnessBundlePath;
  final harnessFolder = harnessFolderOf(dataDir);
  final runtimeFolder = runtimeFolderOf(dataDir);
  final paths = RuntimePaths(runtimeFolder, thisOs);
  final manager = HarnessManager(
    bundleCli: _join(bundle, 'cli.js'),
    nodePath: paths.node,
    agentDir: _join(harnessFolder, 'agent'),
    homeDir: _join(harnessFolder, 'home'),
    pathEntries: paths.pathEntries,
    uvEnvironment: paths.uvEnvironment,
    bridgeDir: Platform.environment['RUNMYAI_HARNESS_BRIDGE_DIR'],
    logFile: File(_join(harnessFolder, 'harness.log')),
  );
  unawaited(_setup(storage, manager, paths));
  return manager;
}

Future<void> _setup(Storage storage, HarnessManager manager, RuntimePaths paths) async {
  // Leftovers from an app crash: detached command groups a previous harness
  // recorded before it (and the app) died are ended before starting fresh.
  await cleanupRecordedCommandGroups(manager.agentDir);
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 20);
  try {
    EngineRelease? release;
    try {
      release = await latestEngineRelease(client, engineReleases);
    } on DownloadFailure {
      release = null; // offline or GitHub down: an installed runtime still starts below
    }
    if (release == null) {
      if (paths.nodeReady && paths.ripgrepReady) {
        await manager.start();
      } else {
        manager.reportError('No engine release was found, so the harness runtime was not installed.');
      }
      return;
    }
    final installedBefore = _runtimeSnapshot(paths);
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
    // Never replace files under a running harness: ensureRuntime already
    // swapped the runtime folder, so a harness started earlier in this
    // process keeps its already-loaded Node. Restarting is the next
    // chunk's concern once screens drive the harness; here the harness
    // has not been started yet in this process.
    if (_runtimeChanged(installedBefore, paths)) {
      await manager.stop();
    }
    await manager.start();
  } on DownloadFailure catch (e) {
    // An installed runtime starts anyway; only a missing one is an error.
    if (paths.nodeReady && paths.ripgrepReady) {
      await manager.start();
    } else {
      manager.reportError(e.message);
    }
  } on Exception catch (e) {
    manager.reportError('The harness could not be started: $e');
  } finally {
    client.close(force: true);
  }
}

/// The installed-checksum marker of the runtime folder (build.json), or null.
String? _runtimeSnapshot(RuntimePaths paths) {
  try {
    return File('${paths.folder}${Platform.pathSeparator}build.json').readAsStringSync();
  } on FileSystemException {
    return null;
  }
}

bool _runtimeChanged(String? before, RuntimePaths paths) => before != null && before != _runtimeSnapshot(paths) && (paths.nodeReady || paths.ripgrepReady);
