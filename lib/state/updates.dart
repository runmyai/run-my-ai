import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../backend/backend.dart';
import '../backend/engine_backend.dart';
import '../benchmark/share.dart' show installIdIn;
import '../data/models.dart';
import '../engine/engine_download.dart';
import '../system/downloads.dart';
import '../system/github.dart';
import '../system/relaunch.dart';
import '../system/signature.dart';
import '../system/updater.dart';
import 'about.dart';
import 'benchmark.dart';
import 'chats.dart';
import 'download_events.dart';
import 'installed.dart';
import 'library.dart';
import 'prefs.dart';
import 'providers.dart';
import 'serve.dart';
import 'store.dart' show StoreEntry;
import 'tuning_runs.dart';


/// Whether this app ([app], its version) or its engine ([engine], the installed release; null when unknown, e.g. the
/// user's own engine folder) is older than [model] needs: the Store then offers an update instead of Download.
bool modelNeedsUpdate(CatalogModel model, {required String app, String? engine}) =>
    (model.minApp.isNotEmpty && compareVersions(app, model.minApp) < 0) ||
    (model.minEngine.isNotEmpty && engine != null && compareVersions(engine, model.minEngine) < 0);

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

class UpdatesState {
  const UpdatesState({
    this.app,
    this.engine,
    this.models = const [],
    this.tools = const [],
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

  /// An update is running: [step] says what it does, [progress] how far its download is.
  final bool updating;
  final String? step;
  final DownloadProgress? progress;

  /// Why Update did nothing (the engine is in use), why the update failed ([failed]), or that it is done.
  final String? message;
  final bool failed;

  /// Something is newer than what this PC has.
  bool get any => app != null || engine != null || models.isNotEmpty || tools.isNotEmpty;

  /// Something the Update button puts in place.
  bool get updatable =>
      engine != null || models.isNotEmpty || tools.isNotEmpty || (app != null && app!.manual == null);

  UpdatesState copyWith({
    AppUpdate? Function()? app,
    EngineUpdate? Function()? engine,
    List<ModelUpdate>? models,
    List<({InstalledThing thing, StoreEntry entry})>? tools,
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
    updating: updating ?? this.updating,
    step: step != null ? step() : this.step,
    progress: progress != null ? progress() : this.progress,
    message: message != null ? message() : this.message,
    failed: failed ?? this.failed,
  );
}

/// GitHub's API (tests use their own server).
final gitHubApiProvider = Provider<Uri>((ref) => gitHubApi());

/// Where the app asks for new versions first: the website answers with GitHub's list of releases and, for the app's own
/// check, keeps one record a day per install (this install's random id, the app's version and system): that is how the
/// daily users are counted. GitHub's API is asked when it does not answer. None when GitHub's address is replaced (a
/// release tested from a local server).
final websiteReleasesProvider = Provider<Uri?>(
  (ref) => Platform.environment.containsKey('RUNMYAI_GITHUB_API') ? null : Uri.parse('$websiteUrl/api/releases'),
);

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
      if (!ref.mounted) return;
      state = state.copyWith(app: () => app, engine: () => engine, models: models);
    } finally {
      client.close(force: true);
    }
  }

  /// The releases of [repo] (`run-my-ai` or `tokenwing`): from the website, else from GitHub at [path].
  Future<List<GitHubRelease>> _releases(HttpClient client, String repo, String path) async {
    if (ref.read(websiteReleasesProvider) case final site?) {
      // the app's own check carries what the website counts (the engine's check would count app users as engine users);
      // the website keeps one record a day per install, so every start may send it
      final counted = repo == 'run-my-ai';
      try {
        return await gitHubReleases(
          client,
          site.replace(
            queryParameters: {
              'repo': repo,
              if (counted) ...{'v': appVersion, 'os': '$thisOs-$thisArch', 'id': installIdIn(ref.read(storageProvider).dir)},
            },
          ),
        );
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
  String? get busyReason {
    if (ref.read(chatsProvider).replyingId != null) return 'A reply is being written - update when it finishes.';
    if (ref.read(benchmarkProvider).running) return 'A benchmark is running - update when it finishes.';
    if (ref.read(serveProvider).busy) return 'A model is hosted - update when hosting ends.';
    if (ref.read(tuningRunsProvider).tuning != null) {
      return 'The PC is being measured for a model - update when that finishes.';
    }
    return null;
  }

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
        unawaited(ref.read(downloadEventsProvider).engine(engine.asset, engine.newest.tag));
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
      final app = state.app, appFile = ref.read(appFileProvider);
      if (app != null && app.manual == null && appFile != null) {
        _step('Updating Run My AI to ${app.newest.tag}...');
        await replaceAppFile(release: app.newest, asset: app.asset!, appFile: appFile, onProgress: _show);
        state = state.copyWith(app: () => null);
        await ref.read(relaunchProvider)();
        return;
      }
      final notes = <String>[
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
