import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../backend/backend.dart';
import '../backend/engine_backend.dart';
import '../data/models.dart';
import '../engine/engine_download.dart';
import '../engine/runtime_install.dart';
import '../engine/tools_list.dart';
import '../system/downloads.dart';
import '../system/github.dart';
import '../system/relaunch.dart';
import '../system/signature.dart';
import '../system/updater.dart';
import 'about.dart';
import 'benchmark.dart';
import 'chats.dart';
import 'installed.dart';
import 'jobs.dart';
import 'library.dart';
import 'prefs.dart';
import 'providers.dart';
import 'serve.dart';
import 'sharing.dart';
import 'store.dart' show StoreEntry;
import 'tuning_runs.dart';

export '../system/updater.dart' show modelNeedsUpdate;

/// A newer version of the app: its releases newest first, and why it is not put in place by the app, if it is not
/// (then the user downloads it from the website).
class AppUpdate {
  const AppUpdate(this.releases, {this.asset, this.manual});

  final List<GitHubRelease> releases;
  final String? asset;
  final String? manual;

  GitHubRelease get newest => releases.first;
  int? get size => newest.assets[asset]?.size;
}

/// A newer version of the downloaded engine: its releases newest first, and the build installed (the one updated).
class EngineUpdate {
  const EngineUpdate(this.releases, this.build, this.asset);

  final List<GitHubRelease> releases;
  final String build, asset;

  GitHubRelease get newest => releases.first;
  int? get size => newest.assets[asset]?.size;
}

/// A downloaded model with newer files: the versions since its own (newest first) and the files that change.
class ModelUpdate {
  const ModelUpdate({
    required this.file,
    required this.name,
    required this.folder,
    required this.versions,
    required this.files,
  });

  final ModelFile file;
  final String name, folder;
  final List<ModelVersion> versions;
  final Map<String, FileSum> files;

  int get size => files.values.fold(0, (sum, f) => sum + f.size);
}

/// The assistant's tools whose version we changed, and a Git that is too old.
class RuntimeUpdate {
  const RuntimeUpdate({required this.set, required this.tools, required this.have, this.git, this.gitHere = false});

  final ToolsSet set;

  /// The tools to replace, and the versions installed now.
  final List<String> tools;
  final Map<String, String> have;

  /// The PC's Git when it is older than [ToolsSet.gitAtLeast]; [gitHere]: the app can install the newer one.
  final String? git;
  final bool gitHere;

  int get size => tools.fold(0, (sum, t) => sum + set.tools[t]!.size);
}

class UpdatesState {
  const UpdatesState({
    this.app,
    this.engine,
    this.models = const [],
    this.tools = const [],
    this.runtime,
    this.updating = false,
    this.step,
    this.progress,
    this.message,
    this.failed = false,
  });

  final AppUpdate? app;
  final EngineUpdate? engine;
  final List<ModelUpdate> models;

  /// Installed skills the Store has newer versions of.
  final List<({InstalledThing thing, StoreEntry entry})> tools;

  /// Node, Python, uv, ripgrep and Git.
  final RuntimeUpdate? runtime;

  /// An update is running: [step] says what it does, [progress] how far its download is.
  final bool updating;
  final String? step;
  final DownloadProgress? progress;

  /// Why Update did nothing (the engine is in use), why the update failed ([failed]), or that it is done.
  final String? message;
  final bool failed;

  /// Something is newer than what this PC has.
  bool get any => app != null || engine != null || models.isNotEmpty || tools.isNotEmpty || runtime != null;

  /// Something the Update button puts in place.
  bool get updatable =>
      engine != null ||
      models.isNotEmpty ||
      tools.isNotEmpty ||
      (runtime != null && (runtime!.tools.isNotEmpty || runtime!.gitHere)) ||
      (app != null && app!.manual == null);

  UpdatesState copyWith({
    AppUpdate? Function()? app,
    EngineUpdate? Function()? engine,
    List<ModelUpdate>? models,
    List<({InstalledThing thing, StoreEntry entry})>? tools,
    RuntimeUpdate? Function()? runtime,
    bool? updating,
    String? Function()? step,
    DownloadProgress? Function()? progress,
    String? Function()? message,
    bool? failed,
  }) => UpdatesState(
    app: app != null ? app() : this.app,
    engine: engine != null ? engine() : this.engine,
    models: models ?? this.models,
    tools: tools ?? this.tools,
    runtime: runtime != null ? runtime() : this.runtime,
    updating: updating ?? this.updating,
    step: step != null ? step() : this.step,
    progress: progress != null ? progress() : this.progress,
    message: message != null ? message() : this.message,
    failed: failed ?? this.failed,
  );
}

/// GitHub's API (tests use their own server).
final gitHubApiProvider = Provider<Uri>((ref) => gitHubApi());

/// Where the app asks for new versions first: the website answers with GitHub's list of releases. GitHub's API is asked
/// when it does not answer. None when GitHub's address is replaced (a release tested from a local server). (That the app
/// was used today is told beside this look, see sharing.dart.)
final websiteReleasesProvider = Provider<Uri?>(
  (ref) => Platform.environment.containsKey('RUNMYAI_GITHUB_API') ? null : Uri.parse('$websiteUrl/api/releases'),
);

/// Where the signed list of the assistant's tools is (tests give their own).
final toolsListProvider = Provider<Uri>((ref) => toolsListAddress());

/// Whether updates are looked for: with the real engine (tests that look for them say so).
final updatesEnabledProvider = Provider<bool>((ref) => ref.read(backendProvider) is EngineBackend);

/// The app's own file an update replaces: the AppImage it was started from (Linux) or the launcher that started it
/// (Windows); null when there is none (a build run from its folder).
final appFileProvider = Provider<String?>(
  (ref) => Platform.environment[Platform.isWindows ? launcherVariable : 'APPIMAGE'],
);

/// Starts the new app and ends this one (tests only note it).
final relaunchProvider = Provider<Future<void> Function()>((ref) => relaunchApp);

/// The checksums of the model files, kept in the app's data folder.
final fileHashesProvider = Provider<FileHashes>(
  (ref) => FileHashes(File('${ref.read(storageProvider).dir.path}${Platform.pathSeparator}file_hashes.json')),
);

/// Whether the engine has a model in memory (or is loading one).
final modelLoadedProvider = Provider<bool>((ref) {
  final Object backend = ref.watch(backendProvider);
  if (backend is! EngineControl) return false;
  final state = backend.engineState;
  void changed() => ref.invalidateSelf();
  state.addListener(changed);
  ref.onDispose(() => state.removeListener(changed));
  return state.value.phase != EnginePhase.stopped;
});

/// Why nothing can be updated now; null when it can. The update restarts the app, so nothing may be running in it.
final updateBusyProvider = Provider<String?>((ref) {
  if (ref.watch(chatsProvider.select((s) => s.replyingId != null))) {
    return 'A reply is being written - update when it finishes.';
  }
  if (ref.watch(benchmarkProvider.select((s) => s.running))) {
    return 'A benchmark is running - update when it finishes.';
  }
  if (ref.watch(serveProvider.select((s) => s.busy))) return 'A model is hosted - update when hosting ends.';
  if (ref.watch(tuningRunsProvider.select((s) => s.tuning != null || s.preparing != null))) {
    return 'The PC is being measured for a model - update when that finishes.';
  }
  if (ref.watch(skillInstallingProvider.select((s) => s.isNotEmpty))) {
    return 'A skill is being installed - update when it finishes.';
  }
  if (ref.watch(chatsProvider.select((s) => s.idleCompacting != null))) {
    return 'A chat is being shortened - update when it finishes.';
  }
  if (ref.watch(jobsProvider.select((s) => s.jobs.values.any((j) => j.running && j.backgrounded)))) {
    return 'A background task is running. Stop it first.';
  }
  if (ref.watch(modelLoadedProvider)) return 'The model is loaded. Unload it in a chat first.';
  return null;
});

/// Looks once, when the app starts, for newer versions of the app, the downloaded engine and the downloaded models
/// (quietly: nothing is said when that fails), and updates them all to the newest on the user's click.
class UpdatesNotifier extends Notifier<UpdatesState> {
  @override
  UpdatesState build() {
    if (ref.read(updatesEnabledProvider)) {
      unawaited(Future(check));
      // what the Store has newer for installed tools, as soon as it is known (and whenever it changes)
      ref.listen(storeUpdatesProvider, (_, next) {
        if (next.value case final tools?) state = state.copyWith(tools: tools);
      });
    }
    return const UpdatesState();
  }

  /// Looks for newer versions; each part on its own, a part that fails is left out.
  Future<void> check() async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 20);
    Future<T?> quietly<T>(Future<T?> Function() look) async {
      try {
        return await look();
      } on Object {
        return null;
      }
    }

    try {
      final app = await quietly(() => _checkApp(client));
      final engine = await quietly(() => _checkEngine(client));
      final models = await quietly(() => _checkModels(client)) ?? const <ModelUpdate>[];
      final runtime = await quietly(() => _checkRuntime(client));
      if (!ref.mounted) return;
      state = state.copyWith(app: () => app, engine: () => engine, models: models, runtime: () => runtime);
    } finally {
      client.close(force: true);
    }
  }

  /// The releases of [repo] (`run-my-ai` or `tokenwing`): from the website, else from GitHub at [path].
  Future<List<GitHubRelease>> _releases(HttpClient client, String repo, String path) async {
    if (ref.read(websiteReleasesProvider) case final site?) {
      try {
        return await gitHubReleases(client, site.replace(queryParameters: {'repo': repo}));
      } on Object {
        // the website is down or changed: GitHub itself
      }
    }
    return gitHubReleases(client, ref.read(gitHubApiProvider).resolve(path));
  }

  Future<AppUpdate?> _checkApp(HttpClient client) async {
    final releases = newerReleases(await _releases(client, 'run-my-ai', appReleasesPath), appVersion);
    if (releases.isEmpty) return null;
    final asset = appAsset(thisOs, thisArch);
    if (asset == null) {
      return AppUpdate(releases, manual: 'Download the new version from the website.');
    }
    if (!releases.first.assets.containsKey(asset)) return null;
    if (ref.read(appFileProvider) == null) {
      return AppUpdate(
        releases,
        asset: asset,
        manual:
            'This copy of Run My AI was not started from its ${Platform.isWindows ? 'download' : 'AppImage'}, so it is '
            'not replaced. Download the new version from the website.',
      );
    }
    return AppUpdate(releases, asset: asset);
  }

  Future<EngineUpdate?> _checkEngine(HttpClient client) async {
    // the user's own engine folder is never replaced
    if (ref.read(prefsProvider).engineFolder != null) return null;
    final installed = installedEngine(ref.read(foldersProvider).engine);
    if (installed == null) return null;
    final releases = newerReleases(await _releases(client, 'tokenwing', engineReleasesPath), installed.version);
    final asset = engineAsset(thisOs, thisArch, installed.build);
    if (releases.isEmpty || !releases.first.assets.containsKey(asset)) return null;
    return EngineUpdate(releases, installed.build, asset);
  }

  RuntimePaths get _paths => RuntimePaths(runtimeFolderOf(ref.read(storageProvider).dir), thisOs);

  Future<RuntimeUpdate?> _checkRuntime(HttpClient client) async {
    final paths = _paths;
    // (what the setup has not installed yet is the setup's)
    if (ref.read(harnessManagerProvider) == null || !paths.toolsReady || !paths.pythonReady) return null;
    final set = await fetchTools(client, list: ref.read(toolsListProvider));
    final tools = changedTools(paths, set);
    final least = set.gitAtLeast, git = least == null ? null : await gitVersion();
    final old = git != null && git.isNotEmpty && compareVersions(git, least!) < 0;
    if (tools.isEmpty && !old) return null;
    return RuntimeUpdate(
      set: set,
      tools: tools,
      have: {for (final MapEntry(:key, :value) in installedTools(paths).entries) key: value.version},
      git: old ? git : null,
      gitHere: old && Platform.isLinux && await gitPackageManager() != null,
    );
  }

  /// Replaces the tools (the harness stops for it) and updates Git. True when the new tools are in use; false when they
  /// wait for the app's next start, as one of them is in use (Windows).
  Future<bool> _updateRuntime(RuntimeUpdate runtime) async {
    final paths = _paths, manager = ref.read(harnessManagerProvider)!;
    if (runtime.gitHere) {
      _step('Updating Git...');
      if (!await installGit()) throw const DownloadFailure('Git was not updated.');
    }
    if (runtime.tools.isEmpty) return true;
    _step("Updating the assistant's tools...");
    if (!await ToolsDownload(paths, runtime.set, runtime.tools, onProgress: _show).run()) {
      throw const DownloadFailure('The update of the tools stopped. Nothing was changed.');
    }
    await manager.stop();
    try {
      await putToolsInPlace(paths);
      await finishTools(paths);
      return !File(paths.pythonArchive).existsSync();
    } on FileSystemException {
      return false;
    } finally {
      unawaited(manager.start());
    }
  }

  Future<List<ModelUpdate>> _checkModels(HttpClient client) async {
    final catalog = await ref.read(catalogProvider.future);
    final folders = ref.read(foldersProvider);
    final server = ref.read(downloadServerProvider);
    final hashes = ref.read(fileHashesProvider);
    final lists = <String, List<ModelVersion>?>{};
    final found = <ModelUpdate>[];
    for (final model in catalog) {
      for (final file in model.files) {
        final repo = file.repo;
        final folder = repo == null ? null : folders.folderWith(file.parts);
        if (repo == null || folder == null) continue;
        if (!lists.containsKey(repo)) lists[repo] = await _modelList(client, server, repo);
        final versions = lists[repo];
        if (versions == null) continue;
        // every file of the newest version (a data file not here yet is downloaded too), and the model's own
        final names = {...versions.last.files.keys, ...file.parts.where((p) => versions.any((v) => v.files.containsKey(p)))};
        final local = <String, LocalFile>{
          for (final name in names)
            name: switch (File('$folder${Platform.pathSeparator}$name')) {
              final f when f.existsSync() => (sha256: hashes.known(f.path), size: f.lengthSync()),
              _ => (sha256: null, size: -1),
            },
        };
        final update = modelUpdate(versions, local);
        if (update != null) {
          found.add(
            ModelUpdate(file: file, name: model.name, folder: folder, versions: update.versions, files: update.files),
          );
        }
      }
    }
    return found;
  }

  /// The versions in [repo]'s list file; null when it has none, or when its signature does not verify (no model
  /// updates then).
  Future<List<ModelVersion>?> _modelList(HttpClient client, Uri server, String repo) async {
    final list = await fetchBytes(client, server.resolve('/$repo/resolve/main/runmyai.json'), 'The model list');
    final sig = await fetchBytes(client, server.resolve('/$repo/resolve/main/runmyai.json.sig'), 'The model list signature');
    if (!signedByUs(list, utf8.decode(sig, allowMalformed: true))) return null;
    return parseModelVersions(utf8.decode(list));
  }

  /// Why the engine cannot be stopped for an update now; null when it can.
  String? get busyReason => ref.read(updateBusyProvider);

  void _show(DownloadProgress p) {
    if (ref.mounted) state = state.copyWith(progress: () => p);
  }

  void _step(String step) => state = state.copyWith(step: () => step, progress: () => null);

  /// Updates everything newer to the newest: the engine stopped first, then the engine, the models and last the app
  /// (which then starts again in its new version). Each is downloaded and checked before it replaces the old one, so a
  /// failure leaves it as it was. Nothing happens while the engine writes a reply, runs a benchmark, hosts or tunes.
  Future<void> update() async {
    if (state.updating) return;
    final busy = busyReason;
    if (busy != null) {
      state = state.copyWith(message: () => busy, failed: false);
      return;
    }
    state = state.copyWith(updating: true, message: () => null, failed: false);
    try {
      final Object backend = ref.read(backendProvider);
      if (backend is EngineControl) await backend.stopEngine();
      if (state.engine case final engine?) {
        _step('Updating the engine to ${engine.newest.tag}...');
        final done = await EngineDownload(
          release: engine.newest.asEngine,
          asset: engine.asset,
          build: engine.build,
          engineFolder: ref.read(foldersProvider).engine,
          onProgress: _show,
        ).run();
        if (!done) throw const DownloadFailure('The engine update stopped. Nothing was changed.');
        SharingWatch.current?.engineDownloaded(engine.asset, engine.newest.tag);
        state = state.copyWith(engine: () => null);
      }
      for (final model in state.models) {
        _step('Updating ${model.name}...');
        await updateModelFiles(
          repo: model.file.repo!,
          folder: model.folder,
          files: model.files,
          server: ref.read(downloadServerProvider),
          hashes: ref.read(fileHashesProvider),
          onProgress: _show,
        );
        state = state.copyWith(
          models: [
            for (final m in state.models)
              if (m != model) m,
          ],
        );
      }
      // installed tools (between messages: nothing updates while a reply is written, see busyReason)
      final skipped = <String>[];
      final failedTools = <String>[];
      for (final t in [...state.tools]) {
        _step('Updating ${t.thing.name}...');
        try {
          await ref.read(storeActionsProvider).update(t.thing, t.entry);
        } on SkillEdited {
          skipped.add(t.thing.name);
        } catch (_) {
          failedTools.add(t.thing.name);
        }
        state = state.copyWith(tools: [for (final x in state.tools) if (x.thing.key != t.thing.key) x]);
      }
      if (skipped.isNotEmpty || failedTools.isNotEmpty) ref.invalidate(installedStandingProvider);
      if (state.tools.isEmpty) ref.invalidate(installedThingsProvider);
      var toolsInUse = true;
      if (state.runtime case final runtime? when runtime.tools.isNotEmpty || runtime.gitHere) {
        toolsInUse = await _updateRuntime(runtime);
        state = state.copyWith(runtime: () => null);
      }
      final app = state.app, appFile = ref.read(appFileProvider);
      if (app != null && app.manual == null && appFile != null) {
        _step('Updating Run My AI to ${app.newest.tag}...');
        await replaceAppFile(release: app.newest, asset: app.asset!, appFile: appFile, onProgress: _show);
        state = state.copyWith(app: () => null);
        await ref.read(relaunchProvider)();
        return;
      }
      final notes = <String>[
        if (!toolsInUse) "The assistant's new tools are used from the app's next start",
        if (skipped.isNotEmpty) 'Skipped (edited by you — updates stopped): ${skipped.join(', ')}',
        if (failedTools.isNotEmpty) 'Could not update: ${failedTools.join(', ')}',
      ];
      final message = notes.isEmpty ? 'Updated.' : 'Updated. ${notes.join('. ')}.';
      state = state.copyWith(updating: false, step: () => null, progress: () => null, message: () => message);
    } on Exception catch (e) {
      if (!ref.mounted) return;
      state = state.copyWith(
        updating: false,
        step: () => null,
        progress: () => null,
        failed: true,
        message: () => e is DownloadFailure ? e.message : 'The update stopped: $e',
      );
    }
  }
}

final updatesProvider = NotifierProvider<UpdatesNotifier, UpdatesState>(UpdatesNotifier.new);
