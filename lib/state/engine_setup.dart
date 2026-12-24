import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../backend/backend.dart';
import '../engine/engine_download.dart';
import '../harness/setup_progress.dart';
import '../system/downloads.dart';
import 'prefs.dart';
import 'providers.dart';
import 'sharing.dart';

enum EngineSetupPhase { looking, unavailable, choose, downloading, paused, checking, failed, installed }

/// The engine's part of the setup step, and whether the step was left while it downloads.
class EngineSetupState {
  const EngineSetupState({
    this.phase = EngineSetupPhase.looking,
    this.message,
    this.release,
    this.mixed = false,
    this.build = 'cpu',
    this.picked = 'cpu',
    this.progress,
    this.needsEngine = false,
    this.needsTools = false,
    this.settingUp = false,
    this.background = false,
  });

  final EngineSetupPhase phase;

  /// Why there is no release, or why the download failed.
  final String? message;
  final EngineRelease? release;

  /// GPUs of several brands are in this PC.
  final bool mixed;

  /// The build chosen, and the one picked for this PC.
  final String build, picked;
  final DownloadProgress? progress;

  /// What was missing when the step first opened (the downloads the percent counts).
  final bool needsEngine, needsTools;

  /// The step was left for the background and the setup is not finished yet: the app shows, but nothing that needs
  /// the engine or the assistant's tools starts.
  final bool settingUp;

  /// The step is not showing: the button in the top row stands in for it.
  final bool background;

  EngineSetupState copyWith({
    EngineSetupPhase? phase,
    String? Function()? message,
    EngineRelease? Function()? release,
    bool? mixed,
    String? build,
    String? picked,
    DownloadProgress? progress,
    bool? needsEngine,
    bool? needsTools,
    bool? settingUp,
    bool? background,
  }) => EngineSetupState(
    phase: phase ?? this.phase,
    message: message != null ? message() : this.message,
    release: release != null ? release() : this.release,
    mixed: mixed ?? this.mixed,
    build: build ?? this.build,
    picked: picked ?? this.picked,
    progress: progress ?? this.progress,
    needsEngine: needsEngine ?? this.needsEngine,
    needsTools: needsTools ?? this.needsTools,
    settingUp: settingUp ?? this.settingUp,
    background: background ?? this.background,
  );

  /// Everything is there: the engine and, where the app has them, the assistant's tools, Python and Git.
  bool complete(SetupStatus? rest) => phase == EngineSetupPhase.installed && (rest?.complete ?? true);

  /// Whatever is still missing is being downloaded or installed, so the step can be left. Not when something was not
  /// started, was paused, failed, or needs the user (Git that cannot be installed from here).
  bool underWay(SetupStatus? rest) {
    if (complete(rest)) return false;
    final engine = switch (phase) {
      EngineSetupPhase.downloading || EngineSetupPhase.checking || EngineSetupPhase.installed => true,
      _ => false,
    };
    if (!engine || rest == null) return engine;
    final tools = rest.tools.phase == PartPhase.working || rest.tools.done;
    final python = rest.python.phase != PartPhase.failed && rest.python.phase != PartPhase.missing;
    return tools && python && (rest.git == GitPhase.present || rest.git == GitPhase.installing);
  }

  /// All downloads of the setup taken together, in bytes. Before a download has said how large it is, its package's
  /// size stands in.
  DownloadProgress total(SetupStatus? rest) {
    var done = 0, total = 0;
    double? speed;
    void add(DownloadProgress? p, String asset, {required bool there, required bool going}) {
      final size = p != null && p.total > 0 ? p.total : release?.assets[asset]?.size ?? 0;
      total += size;
      done += there ? size : (p?.done ?? 0);
      if (going && p?.bytesPerSecond != null) speed = (speed ?? 0) + p!.bytesPerSecond!;
    }

    if (needsEngine) {
      add(
        progress,
        engineAsset(thisOs, thisArch, build),
        there: phase == EngineSetupPhase.installed || phase == EngineSetupPhase.checking,
        going: phase == EngineSetupPhase.downloading,
      );
    }
    if (needsTools && rest != null) {
      for (final part in [rest.tools, rest.python]) {
        if (part.progress case final p?) {
          final there = part.phase == PartPhase.done || part.phase == PartPhase.working && part == rest.python;
          add(p, '', there: there, going: rest.downloading);
        }
      }
    }
    if (rest?.gitProgress case final p?) add(p, '', there: rest!.git == GitPhase.present, going: rest.downloading);
    return DownloadProgress(done: done, total: total, bytesPerSecond: speed);
  }

  /// How much of all downloads is there (0..99); null once nothing is left to download (the rest is being set up).
  int? percent(SetupStatus? rest) {
    final engine = !needsEngine || phase == EngineSetupPhase.installed || phase == EngineSetupPhase.checking;
    final tools =
        !needsTools || rest == null || rest.tools.done && (rest.python.done || rest.python.phase == PartPhase.working);
    if (engine && tools && (rest?.gitFetched ?? true)) return null;
    final all = total(rest);
    return all.total == 0 ? 0 : (all.done * 100 / all.total).floor().clamp(0, 99);
  }
}

/// Finds and downloads the engine for the setup step. It outlives the step's window, so the download goes on when the
/// window is left for the background.
class EngineSetupNotifier extends Notifier<EngineSetupState> {
  EngineDownload? _download;
  var _cancelled = false;
  var _first = false;
  Uri? _releases;
  Completer<void>? _finished;

  @override
  EngineSetupState build() {
    // At the first start, a folder with the user's own engine chosen under Folders is the engine.
    ref.listen(prefsProvider.select((p) => p.engineFolder), (_, folder) {
      if (!_first || folder == null || state.phase == EngineSetupPhase.installed) return;
      _download?.stop();
      _installed();
    });
    ref.onDispose(() => _download?.stop());
    return const EngineSetupState();
  }

  /// The step's window opened: with the engine there ([installed]) or looking for its release. A download that went on
  /// in the background is kept.
  void open({required bool first, required bool installed, required bool needsTools, Uri? releases}) {
    if (!ref.mounted) return;
    _releases = releases;
    _first = first;
    if (state.settingUp) return;
    state = EngineSetupState(
      phase: installed ? EngineSetupPhase.installed : EngineSetupPhase.looking,
      needsEngine: !installed,
      needsTools: needsTools,
    );
    if (!installed) unawaited(look());
  }

  /// The window closed for good: a download still going stops (what is written stays), and what waited for the setup
  /// goes on.
  void close() {
    _download?.stop();
    _download = null;
    _first = false;
    if (!ref.mounted) return;
    state = const EngineSetupState();
    _finished?.complete();
    _finished = null;
  }

  /// "Continue in the background".
  void toBackground() => state = state.copyWith(settingUp: true, background: true);

  /// The step's window is to show again (the button in the top row, or something needs the user), or all is done.
  void foreground() => state = state.copyWith(background: false);

  /// Done once no setup goes on in the background.
  Future<void> finished() => state.settingUp ? (_finished ??= Completer<void>()).future : Future<void>.value();

  void choose(String build) => state = state.copyWith(build: build);

  /// Finds the build for this PC and the latest release.
  Future<void> look() async {
    if (state.phase != EngineSetupPhase.looking) {
      state = state.copyWith(phase: EngineSetupPhase.looking, message: () => null);
    }
    final pick = await pickEngineBuildHere();
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 20);
    // (The window closed, or the user's own engine was chosen, meanwhile: nothing is shown any more.)
    bool gone() => !ref.mounted || state.phase != EngineSetupPhase.looking;
    try {
      final release = await latestEngineRelease(client, _releases ?? engineReleases);
      if (gone()) return;
      state = state.copyWith(
        release: () => release,
        mixed: pick.mixed,
        build: pick.build,
        picked: pick.build,
        phase: release == null ? EngineSetupPhase.unavailable : EngineSetupPhase.choose,
      );
    } on DownloadFailure catch (e) {
      if (gone()) return;
      state = state.copyWith(phase: EngineSetupPhase.unavailable, message: () => e.message);
    } finally {
      client.close(force: true);
    }
  }

  /// Downloads and installs the chosen build (again: a paused one goes on where it stopped).
  Future<void> start() async {
    final release = state.release!;
    final own = ref.read(prefsProvider).engineFolder;
    final asset = engineAsset(thisOs, thisArch, state.build);
    late final EngineDownload download;
    bool current() => ref.mounted && identical(_download, download);
    download = _download = EngineDownload(
      release: release,
      asset: asset,
      build: state.build,
      engineFolder: ref.read(foldersProvider).engine,
      onProgress: (p) {
        if (!current() || state.phase == EngineSetupPhase.installed) return;
        state = state.copyWith(progress: p, phase: p.checking ? EngineSetupPhase.checking : null);
      },
      beforeInstall: () async {
        final Object backend = ref.read(backendProvider);
        if (backend is EngineControl) await backend.stopEngine();
      },
    );
    _cancelled = false;
    state = state.copyWith(phase: EngineSetupPhase.downloading, message: () => null);
    // (Taken now: an install that finishes after the app's window is gone is recorded too.)
    final sharing = SharingWatch.current;
    try {
      final installed = await download.run();
      if (installed) sharing?.engineDownloaded(asset, release.tag);
      if (!current()) return;
      if (_cancelled) download.cancel();
      if (state.phase == EngineSetupPhase.installed) return;
      if (!installed) {
        state = state.copyWith(phase: _cancelled ? EngineSetupPhase.choose : EngineSetupPhase.paused);
        return;
      }
      // a download from Settings replaces the user's own engine folder: the downloaded engine is the one used
      if (own != null) ref.read(prefsProvider.notifier).setEngineFolder('');
      _installed();
    } on DownloadFailure catch (e) {
      if (!current() || state.phase == EngineSetupPhase.installed) return;
      state = state.copyWith(phase: EngineSetupPhase.failed, message: () => e.message);
    }
  }

  void pause() {
    _download?.stop();
    state = state.copyWith(phase: EngineSetupPhase.paused);
  }

  void cancel() {
    _cancelled = true;
    if (state.phase == EngineSetupPhase.paused) {
      _download?.cancel();
      state = state.copyWith(phase: EngineSetupPhase.choose);
    } else {
      _download?.stop();
    }
  }

  void _installed() => state = state.copyWith(phase: EngineSetupPhase.installed);
}

final engineSetupProvider = NotifierProvider<EngineSetupNotifier, EngineSetupState>(EngineSetupNotifier.new);

/// Whether the setup goes on behind the app ([EngineSetupState.settingUp]). (Not a provider of its own: that would
/// still say yes to whoever asks at the moment the setup ends.)
final settingUpProvider = engineSetupProvider.select((s) => s.settingUp);
