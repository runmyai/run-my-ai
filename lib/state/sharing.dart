import 'dart:async';
import 'dart:io';
import 'dart:ui' show PlatformDispatcher;

import 'package:flutter/foundation.dart' show FlutterError;
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../backend/backend.dart';
import '../backend/engine_backend.dart' show EngineBackend;
import '../benchmark/hardware.dart' show HardwareInfo;
import '../benchmark/read_hardware.dart';
import '../data/models.dart';
import '../sharing/address.dart';
import '../sharing/clean.dart';
import '../sharing/place.dart';
import '../sharing/sharing.dart';
import '../system/app_version.dart';
import 'about.dart' show engineVersionProvider;
import 'prefs.dart';
import 'providers.dart';
import 'updates.dart';

export '../sharing/sharing.dart' show ShareChoice;

/// What the app tells us ([Sharing]), with the user's choices.
final sharingProvider = Provider<Sharing>(
  (ref) => Sharing(
    ref.read(storageProvider).dir,
    version: appVersion,
    choices: () => ref.read(prefsProvider).sharing,
    url: sharingUrl(Platform.environment),
  ),
);

/// Notes and sends what the app tells us, beside everything else: no failure here ever reaches the user.
class SharingWatch {
  SharingWatch(this._ref) {
    current = this;
    unawaited(_start());
    _timer = Timer.periodic(const Duration(minutes: 10), (_) => unawaited(_look()));
    GestureBinding.instance.pointerRouter.addGlobalRoute(_touched);
    HardwareKeyboard.instance.addHandler(_key);
    _listenToPrograms();
    // Each choice that goes off takes what waits of it along; one that goes on is told this PC again.
    _ref.listen(prefsProvider.select((p) => p.sharing), (old, now) {
      for (final c in (old ?? const <ShareChoice>{}).difference(now)) {
        _sharing.turnedOff(c);
      }
      if (now.difference(old ?? const {}).isNotEmpty) unawaited(_machine());
    });
  }

  /// The running app's, for errors that belong to no widget.
  static SharingWatch? current;

  final Ref _ref;
  late final Timer _timer;
  DateTime? _lastTouch;
  HardwareInfo? _hardware;

  /// Names the load the engine's figures belong to.
  String? _load;

  Sharing get _sharing => _ref.read(sharingProvider);

  /// The engine's state and failures, and the helper's.
  void _listenToPrograms() {
    final backend = _ref.read(backendProvider);
    if (backend is EngineControl) {
      final state = (backend as EngineControl).engineState;
      var phase = state.value.phase;
      void changed() {
        final now = state.value;
        if (now.phase == EnginePhase.ready && phase != EnginePhase.ready && now.modelId != null) loaded(now.modelId!);
        if (now.phase == EnginePhase.stopped) _load = null;
        phase = now.phase;
      }

      state.addListener(changed);
      _ref.onDispose(() => state.removeListener(changed));
    }
    if (backend is EngineBackend) {
      backend.onFailure = (failure, {required loading, required fileId}) =>
          crash(loading ? 'load' : 'engine', failure.message, log: failure.log, fileId: fileId);
    }
    _ref.read(harnessManagerProvider)?.onCrash = (code, log) => crash('harness', 'The harness ended with exit code $code', log: log);
  }

  void dispose() {
    if (identical(current, this)) current = null;
    _timer.cancel();
    GestureBinding.instance.pointerRouter.removeGlobalRoute(_touched);
    HardwareKeyboard.instance.removeHandler(_key);
  }

  void _touched(PointerEvent event) {
    if (event is PointerDownEvent || event is PointerScrollEvent) _lastTouch = DateTime.now();
  }

  bool _key(KeyEvent event) {
    _lastTouch = DateTime.now();
    return false;
  }

  Future<String?>? _version;

  /// The engine's version (its program is asked once, and again after a new one was put in place).
  Future<String?> _engineVersion() => _version ??= _ref.read(engineVersionProvider.future).catchError((Object _) => null);

  Future<T?> _quietly<T>(FutureOr<T> Function() work) async {
    try {
      return await work();
    } on Object catch (e) {
      logSharing(e);
      return null;
    }
  }

  Future<void> _start() => _quietly(() async {
    // what an earlier run that was stopped left
    _sharing.finish();
    await _used();
    await _machine();
    await _sharing.send();
  });

  /// Left open for days, the app counts the days its window is really used; a new day also looks for updates.
  Future<void> _look() => _quietly(() async {
    final touch = _lastTouch;
    if (touch != null && Sharing.dayOf(touch) == _sharing.today && await _used()) {
      _sharing.finish();
      if (_ref.read(updatesEnabledProvider)) unawaited(_ref.read(updatesProvider.notifier).check());
    }
    await _sharing.send();
  });

  Future<bool> _used() async {
    final engine = await _engineVersion();
    return _sharing.used(
      system: systemName,
      opened: 'window',
      place: machinePlace(),
      engineVersion: engine,
      fromBefore04: () => _ref.read(storageProvider).setUpBefore04,
    );
  }

  Future<void> _machine() => _quietly(() async {
    if (_ref.read(prefsProvider).sharing.isEmpty) return;
    final h = _hardware ??= await _ref.read(sharedHardwareProvider)();
    _sharing.machine({
      'version': appVersion,
      'engine_version': ?await _engineVersion(),
      'os': cutTo(h.os.isEmpty ? Platform.operatingSystem : h.os, 120),
      'cpu': cutTo(h.cpu, 120),
      'threads': h.threads,
      'ram_gib': (h.ramGiB * 10).round() / 10,
      'gpus': [for (final g in h.gpus.take(8)) {'name': cutTo(g, 120)}],
      'place': machinePlace(),
    });
  });

  ModelRun? _run(ModelFile file, int? context, String? kvCache, String? engine) {
    final name = _nameOf(file.id);
    return name == null ? null : ModelRun(model: name, quantization: file.quantization, context: context, kvCache: kvCache, engineVersion: engine);
  }

  /// The model's name; null for a file that is none of the Store's (it is never named).
  String? _nameOf(String fileId) {
    for (final m in _ref.read(catalogProvider).value ?? const <CatalogModel>[]) {
      if (m.files.any((f) => f.id == fileId)) return m.name;
    }
    return null;
  }

  String? _full(String fileId) {
    for (final m in _ref.read(catalogProvider).value ?? const <CatalogModel>[]) {
      for (final f in m.files) {
        if (f.id == fileId) return '${m.name} ${f.quantization}';
      }
    }
    return null;
  }

  /// A reply ended: its speed, and the engine's own figures of this load so far.
  Future<void> reply(ModelFile file, int? context, Map<String, Object?> timings) => _quietly(() async {
    if (!_ref.read(prefsProvider).sharing.contains(ShareChoice.performance)) return;
    final backend = _ref.read(backendProvider);
    final started = backend is EngineControl ? (backend as EngineControl).engineState.value.run : null;
    final kv = RegExp(r'(?:-ctk|--cache-type-k)\s+(\S+)').firstMatch(started?.flags ?? '')?[1];
    final run = _run(file, context, kv, await _engineVersion());
    if (run == null) return;
    _sharing.reply(run, timings);
    final load = _load;
    if (backend is! EngineInsight || load == null) return;
    final figures = await (backend as EngineInsight).liveStats(experts: true);
    if (figures != null) _sharing.engineFigures(run, load, figures);
  });

  /// A model was loaded.
  void loaded(String fileId) => unawaited(_quietly(() {
    _load = DateTime.now().toIso8601String();
    if (_full(fileId) case final name?) _sharing.usage('model_loaded', name);
  }));

  void downloaded(String fileId) => unawaited(_quietly(() {
    if (_full(fileId) case final name?) _sharing.usage('model_downloaded', name);
  }));

  void engineDownloaded(String build, String version) => unawaited(_quietly(() {
    _version = null;
    _sharing.usage('engine_downloaded', '$build $version');
  }));

  void skillDownloaded(String storeId) => unawaited(_quietly(() => _sharing.usage('skill_downloaded', storeId)));

  void hosted(String fileId) => unawaited(_quietly(() {
    if (_full(fileId) case final name?) _sharing.usage('hosted', name);
  }));

  /// Something broke in [part] (app, engine, harness, load, download).
  void crash(String part, String error, {List<String> log = const [], String? fileId}) => unawaited(_quietly(() async {
    if (!_ref.read(prefsProvider).sharing.contains(ShareChoice.crashes)) return;
    final engine = await _engineVersion();
    _sharing.crash(
      part,
      cleanText(error),
      system: systemName,
      log: log.isEmpty ? null : cleanLog(part, log),
      engineVersion: engine,
      model: fileId == null ? null : _full(fileId),
    );
    await _sharing.send();
  }));

  /// The app closes: what was added up is sent, for at most [limit]; the rest goes at the next start.
  Future<void> close({Duration limit = const Duration(seconds: 4)}) => _quietly(() async {
    _sharing.finish();
    await _sharing.send().timeout(limit, onTimeout: () {});
  });
}

/// The app's own errors that nothing caught go to the shared crash reports, when they are on; they are still written to
/// the log as before. (A row too narrow for its text is drawn wrong, but breaks nothing: left out.)
void watchAppErrors() {
  final shown = FlutterError.onError;
  FlutterError.onError = (details) {
    shown?.call(details);
    final text = details.exceptionAsString();
    if (!text.contains('overflowed')) SharingWatch.current?.crash('app', text, log: ['${details.stack}']);
  };
  final uncaught = PlatformDispatcher.instance.onError;
  PlatformDispatcher.instance.onError = (error, stack) {
    SharingWatch.current?.crash('app', '$error', log: ['$stack']);
    return uncaught?.call(error, stack) ?? false;
  };
}

/// Watched once, by the app.
final sharingWatchProvider = Provider<SharingWatch>((ref) {
  final watch = SharingWatch(ref);
  ref.onDispose(watch.dispose);
  return watch;
});

/// What the PC is (tests give their own).
final sharedHardwareProvider = Provider<Future<HardwareInfo> Function()>((_) => readHardwareInfo);
