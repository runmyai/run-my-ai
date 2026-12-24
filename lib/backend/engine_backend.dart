import 'dart:async';
import '../dev/event_note.dart';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'package:meta/meta.dart';

import '../benchmark/amd_gpu.dart';
import '../benchmark/hardware.dart';
import '../benchmark/nvml.dart';
import '../data/attachments.dart';
import '../data/model_records.dart';
import '../data/models.dart';
import '../data/storage.dart';
import '../engine/commands.dart';
import '../engine/chat_states.dart';
import '../engine/chat_stream.dart';
import '../engine/context_fit.dart';
import '../engine/engine_download.dart';
import '../system/app_version.dart';
import '../engine/engine_flags.dart';
import '../engine/engine_process.dart';
import '../engine/gguf.dart';
import '../engine/live_speed.dart';
import '../engine/tuning.dart';
import '../system/busy.dart';
import '../system/downloads.dart';
import '../system/folders.dart';
import '../system/signature.dart';
import '../system/store_api.dart';
import '../system/updater.dart' show modelNeedsUpdate;
import '../system/watch.dart';
import '../system/win32_processes.dart';
import 'backend.dart';

/// The models on this computer and how each one starts.
class _LocalModel {
  const _LocalModel({
    required this.model,
    this.dataFlags = const [],
    this.cardDataFlags = const [],
    this.thinkingSwitch = false,
  });

  /// A model as the Store lists it (the engine's data flags and the thinking switch ride its entry).
  static _LocalModel? fromModel(CatalogModel? model) {
    final record = model?.record;
    if (model == null || record == null) return null;
    final json = jsonDecode(record.e);
    if (json is! Map<String, Object?>) return null;
    List<String> strings(String k) => [if (json[k] is List) ...(json[k] as List).whereType<String>()];
    return _LocalModel(
      model: model,
      dataFlags: strings('dataFlags'),
      cardDataFlags: strings('cardDataFlags'),
      thinkingSwitch: json['thinkingSwitch'] == true,
    );
  }

  final CatalogModel model;

  /// The file the engine loads: the weights, the first of the model's files.
  String get path => model.files.first.parts.first;

  /// Its data files that are not named after the model file ({models} = its folder): on every PC ([dataFlags]), and
  /// with a graphics card in use ([cardDataFlags]). The others are found by their name (withModelData).
  final List<String> dataFlags, cardDataFlags;

  /// Its thinking can be turned off.
  final bool thinkingSwitch;
}

/// The real engine: TokenWing's llama-server, started directly by the app. One model is loaded at a time: the first
/// message loads it, a message for another model swaps it.
class EngineBackend implements Backend, EngineControl, EngineInsight, ServeControl, TuneControl, VisionControl {
  EngineBackend(this._storage);

  final Storage _storage;

  final _visionCaps = Watch<VisionCapabilities>(const VisionCapabilities());

  @override
  Watchable<VisionCapabilities> get visionCapabilities => _visionCaps;

  @override
  Future<ImageSupport> imageSupport(ModelFile file) async {
    final local = _models.where((m) => m.model.files.contains(file)).firstOrNull;
    if (local?.model.visionFile == null) return ImageSupport.none;
    if (_visionPath(local!) == null) return ImageSupport.missingFile;
    return await acceptsFlag(_onDemand) ? ImageSupport.ready : ImageSupport.oldEngine;
  }

  /// The engine option that loads the vision file only for a message that has an image. Without it the vision file is
  /// never passed: loaded at start it would hold memory the model streams with, for every chat.
  static const _onDemand = '--mmproj-on-demand';

  /// The engine option that gives a model's KV store its folder on the drive.
  static const _kvStoreFlag = '--kv-store-dir';

  /// [local]'s vision file: next to the model file, else in a folder models are read from; null when it has none.
  String? _visionPath(_LocalModel local) {
    final name = local.model.visionFile;
    return name == null ? null : findVisionFile(name, {_modelFolder(local), ..._folders.modelFolders});
  }

  /// The engines started with their model's vision file.
  final _withVision = Expando<bool>();

  /// The app's folders as last set in Settings.
  FolderSet get _folders => FolderSet.load(_storage.dir);

  /// Where the chats' saved states and snapshots are kept: one file per state, in the cache folder.
  String get _activeStateFolder => _folders.cache;

  /// The folder holding all of [m]'s files: the models folder, or a folder models are read from; the models folder
  /// when none has them (where they would be downloaded).
  String _modelFolder(_LocalModel m) {
    final folders = _folders;
    return folders.folderWith(m.model.files.first.parts) ?? folders.models;
  }

  /// The model file the engine loads.
  String _modelPath(_LocalModel m) => '${_modelFolder(m)}${Platform.pathSeparator}${m.path}';

  /// The chats whose saved states go last.
  List<String> _pinnedChats = const [];

  /// Where the engine is until the user sets another folder: the app's own folder.
  static String get defaultEngineFolder => File(Platform.resolvedExecutable).parent.path;

  /// The engine folder: the user's own ([own]), else the app's (in its main folder) once an engine is there, else
  /// next to the app.
  static String engineFolder(String? own, FolderSet folders) {
    if (own != null) return own;
    final app = folders.engine;
    return File('$app/llama-server${Platform.isWindows ? '.exe' : ''}').existsSync() ? app : defaultEngineFolder;
  }

  /// The engine program's folder: the engine folder, or its cuda12 folder (the engine built with CUDA 12) on a PC whose NVIDIA
  /// cards or driver the CUDA 13 build cannot run (needsCuda12). Asked once. A downloaded engine is already the build
  /// picked for this PC (the CUDA 12 one included), so no cuda12 folder is looked for in it.
  String get _engineFolder {
    final own = _storage.readPrefs().engineFolder;
    final base = engineFolder(own, _folders);
    if (own == null && installedEngine(base) != null) return base;
    final old = '$base${Platform.pathSeparator}cuda12';
    if (!File('$old/llama-server${Platform.isWindows ? '.exe' : ''}').existsSync()) return base;
    _cuda12 ??= () {
      try {
        final r = Process.runSync('nvidia-smi', ['--query-gpu=compute_cap,driver_version', '--format=csv,noheader']);
        return needsCuda12(r.exitCode == 0 ? r.stdout as String : 'unreadable');
      } on ProcessException {
        return false;   // no NVIDIA driver
      }
    }();
    return _cuda12! ? old : base;
  }

  bool? _cuda12;

  /// The models this app knows: the Store's list when it was reached, else the downloaded models' kept details. Set by
  /// [loadCatalog]; one list for the app (a backend made later uses the last one read).
  static List<_LocalModel> _models = [];

  /// The largest graphics card's memory, read once through NVML / AMD's driver files: the cards before the autotuner's
  /// first run.
  static final ({double giB}) _gpu = () {
    final nvidia = NvmlReader.open();
    final amd = AmdGpuReader.open(const DiskFiles(), firstIndex: nvidia?.names.length ?? 0);
    final gpus = GpuSources([?nvidia, ?amd]);
    try {
      return (giB: gpus.read().entries.where((e) => e.key.endsWith('.vramTotal')).fold(0.0, (a, e) => max(a, e.value ?? 0)));
    } finally {
      gpus.close();
    }
  }();

  static const _tuneVersion = 2;

  File get _tuneFile => File('${_storage.dir.path}${Platform.pathSeparator}autotuner.json');

  /// The autotuner's saved results (the cards, and per model what it measured), or null before its first run; a file
  /// from an older app is ignored (measured again).
  Map<String, dynamic>? get _savedTune {
    try {
      if (!_tuneFile.existsSync()) return null;
      final decoded = jsonDecode(_tuneFile.readAsStringSync());
      return decoded is Map<String, dynamic> && decoded['version'] == _tuneVersion ? decoded : null;
    } on Exception {
      return null;
    }
  }

  /// The graphics cards the engine sees (name and MiB), largest first: the autotuner's list once it has run, else the
  /// largest card read through NVML / AMD's driver files.
  List<({String name, int mib})> get _cards {
    final tune = _savedTune;
    if (tune == null || tune['gpus'] == null) return _gpu.giB > 0 ? [(name: '', mib: (_gpu.giB * 1024).round())] : const [];
    return cardsFrom(tune);
  }

  /// The key a model's result is kept under: the model file (name and size) and the autotuner build (size and time),
  /// so either changing measures again; null when the autotuner or the model file is missing.
  String? _tuneKey(_LocalModel local) {
    final tool = File('$_engineFolder/autotuner${Platform.isWindows ? '.exe' : ''}');
    final model = File(_modelPath(local));
    final m = model.statSync(), a = tool.statSync();
    if (m.type == FileSystemEntityType.notFound || a.type == FileSystemEntityType.notFound) return null;
    return '${model.uri.pathSegments.last}:${m.size}:${a.size}:${a.modified.millisecondsSinceEpoch}';
  }

  @override
  Map<String, dynamic>? savedTune(ModelFile file) {
    final local = _models.where((m) => m.model.files.contains(file)).firstOrNull;
    final key = local == null ? null : _tuneKey(local);
    if (key == null) return null;
    final kept = (_savedTune?['models'] as Map<String, dynamic>?)?[key];
    return kept is Map<String, dynamic> ? kept : null;
  }

  final _tuning = Watch<String?>(null);

  @override
  Watchable<String?> get tuning => _tuning;

  /// The latest tune: the next one, and every engine start, waits for it.
  Future<Map<String, dynamic>?>? _tuneRun;

  @override
  Future<Map<String, dynamic>?> tune(ModelFile file) {
    final before = _tuneRun;
    return _tuneRun = () async {
      await before;
      return _measure(_local(file));
    }();
  }

  /// Runs the autotuner for [local] (the cards, threads, fast cores, SSD readers at the model's expert size), with the busy
  /// check beside it, and keeps the result in autotuner.json per model.
  Future<Map<String, dynamic>?> _measure(_LocalModel local) async {
    final id = local.model.files.first.id;
    try {
      final folder = _engineFolder;
      final key = _tuneKey(local);
      if (key == null) return null;
      _tuning.value = id;
      final model = _modelPath(local);
      final p = await Process.start('$folder/autotuner${Platform.isWindows ? '.exe' : ''}', ['--file', model],
          workingDirectory: folder);
      final meter = BusyMeter.start(p.pid, model);
      final out = p.stdout.transform(utf8.decoder).join();
      unawaited(p.stderr.drain<void>());
      // a hung autotuner (a broken driver, a stalled disk) is stopped: the engine then starts with its own picks
      final code = await p.exitCode.timeout(const Duration(seconds: 30), onTimeout: () {
        p.kill();
        return -1;
      });
      final busy = meter?.stop() ?? false;
      if (code != 0) return null;
      final t = parseAutotunerJson(await out);
      if (t == null) return null;
      t['busy'] = busy;
      final store = _savedTune;
      final models = <String, dynamic>{...?(store?['models'] as Map<String, dynamic>?), key: t};
      _tuneFile.writeAsStringSync(jsonEncode({
        'version': _tuneVersion,
        'gpus': t['gpus'] ?? store?['gpus'] ?? const [],
        'igpus': t['igpus'] ?? store?['igpus'] ?? const [],
        'models': models,
      }));
      return t;
    } on Exception {
      return null;   // the engine's own picks then stand
    } finally {
      if (_tuning.value == id) _tuning.value = null;
    }
  }

  /// What the autotuner measured on this PC for [local]: the kept result, or measured now for a model never tuned (one
  /// found in a folder, or a tune that failed); first waits for a tune that is running.
  Future<Map<String, dynamic>?> _tuned(_LocalModel local) async {
    await _tuneRun;
    final file = local.model.files.first;
    return savedTune(file) ?? await tune(file);
  }

  /// The cards the engine can use: the autotuner's list ([cardsFrom]: separate cards of any size and make, a built-in GPU
  /// with 24 GiB or more); before its first run the one-time reading.
  @override
  List<({String key, String name, String desc, int mib})> get cards {
    final list = _cards, keys = cardKeys(list);
    final tune = _savedTune;
    // the full names the autotuner reports next to the device names (none from an older engine)
    final descs = <String, String>{
      for (final g in [...?(tune?['gpus'] as List?), ...?(tune?['igpus'] as List?)])
        if (g is Map && g['name'] is String && g['desc'] is String) g['name'] as String: g['desc'] as String,
    };
    return [
      for (var i = 0; i < list.length; i++) (key: keys[i], name: list[i].name, desc: descs[list[i].name] ?? '', mib: list[i].mib),
    ];
  }

  @override
  bool get sharesRam {
    final tune = _savedTune;
    return tune != null && ((tune['gpus'] as List?) ?? const []).isEmpty && _cards.isNotEmpty;
  }

  /// The value of `--moe-stream-vram-free`: each card's own headroom, the pool's card's too (see [vramFreeValue]).
  String _vramFree(VramHeadroom headroom) {
    final cards = _cards, keys = cardKeys(cards);
    return cards.isEmpty ? vramSize(headroom.of('')) : vramFreeValue(cards, [for (final k in keys) headroom.of(k)]);
  }

  /// The model's Auto commands on this PC, one per context length (autoCommand). The app decides only what is the
  /// user's: which cards are used (the autotuner's list: separate cards, or a built-in GPU with 24 GiB or more; none =
  /// the CPU), the graphics memory kept free on each, and elastic RAM - on a PC with a separate card and on one that
  /// runs on the CPU alone; a built-in GPU used as the card runs with fixed memory (its memory is the RAM). Everything that depends on the PC's speed - threads, fast cores, SSD
  /// readers, the card of the expert pool - is the autotuner's, put in when the engine starts.
  Map<int, String> _flagsFor(_LocalModel m, VramHeadroom vramHeadroom) {
    final none = _cards.isEmpty;
    return {
      for (final length in autoContextLengths)
        length: autoCommand(
          length,
          vramFree: none ? null : _vramFree(vramHeadroom),
          elastic: !sharesRam,
          modelFlags: [...m.dataFlags, if (!none) ...m.cardDataFlags],
        ),
    };
  }

  _LocalModel _local(ModelFile file) => _models.firstWhere((m) => m.model.files.contains(file));

  EngineProcess? _engine;

  /// The latest load or swap: the next one waits for it.
  Future<EngineProcess>? _loading;

  /// The engine that is loading its model, until it answers: Stop ends it.
  EngineProcess? _loadingEngine;

  /// How many times the engine has been stopped, so a load can tell it was stopped on purpose.
  var _stops = 0;

  /// The engines told to stop that have not ended yet. The app counts an engine as stopped the moment it is told to
  /// stop; a new one starts only after these have ended, so two never hold the memory (or the port) at once.
  Future<void> _ending = Future.value();

  /// How many of each chat's oldest messages are left out, by chat and context length.
  final _leftOut = <String, int>{};

  /// Each message's length in tokens, as far as it has been counted, by model.
  final _tokens = <String, Expando<int>>{};

  @override
  Future<List<CatalogModel>> loadCatalog() async {
    final folders = _folders;
    final kept = {folders.models, ...folders.modelFolders};
    List<CatalogModel> models;
    try {
      final sealed = await fetchStoreModels(storeUrl());
      models = [
        for (final m in sealed)
          if (signedByUs(utf8.encode(m.e), m.s))
            if (jsonDecode(m.e) case final Map<String, Object?> json) ?CatalogModel.fromJson(json, record: m),
      ];
      if (sealed.isNotEmpty && models.isEmpty) throw const StoreUnreachable("The Store's models don't carry our seal.");
      // the downloaded ones keep their details next to their files (models downloaded by an older app get them here)
      for (final m in models) {
        final folder = folders.folderWith(m.files.first.parts);
        if (folder != null) writeModelRecord(folder, m);
      }
    } on StoreUnreachable {
      // offline: only what is on this PC
      models = [
        for (final m in readModelRecords(kept))
          if (folders.folderWith(m.files.first.parts) != null) m,
      ];
    }
    _models = [for (final m in models) ?_LocalModel.fromModel(m)];
    return [for (final m in _models) m.model];
  }

  /// Whether the model is on this computer (in the models folder or a folder models are read from): the Store
  /// downloads Hugging Face models itself (lib/system/downloads.dart).
  @override
  Stream<double> download(ModelFile file) => File(_modelPath(_local(file))).existsSync()
      ? Stream.value(1)
      : Stream.error(EngineFailure('The model file is not on this computer: ${_modelPath(_local(file))}'));

  /// The graphics card headroom saved in the settings.
  VramHeadroom _vramHeadroom() {
    final prefs = _storage.readPrefs();
    return VramHeadroom(byCard: prefs.vramHeadroom, others: prefs.vramHeadroomGiB ?? defaultVramHeadroomGiB);
  }

  @override
  Map<int, String> autoCommands(ModelFile file) =>
      _flagsFor(_local(file), _vramHeadroom());

  @override
  int maxContext(ModelFile file) {
    if (_maxContexts[file.id] case final known?) return known;
    final local = _local(file);
    final read = modelContextLength(_modelPath(local));
    // (Not kept until the file is there: a model downloaded later is read then.)
    if (read != null) _maxContexts[file.id] = read;
    // (Unreadable header: 262k, the longest the present models run with, not the top of the offered list.)
    return read ?? 262144;
  }

  /// The longest context each model file says it can run with, once read.
  final _maxContexts = <String, int>{};

  final _engineState = Watch(const EngineState(EnginePhase.stopped));
  final _logChanged = Signal();

  /// The engine whose output is shown: the last one started, also after it has ended.
  EngineProcess? _lastEngine;

  @override
  Watchable<EngineState> get engineState => _engineState;

  /// The running engine's address, for binding the harness to it; null while no engine is running.
  String? get engineBaseUrl => _engine?.uri('').toString();

  @override
  List<String> get logLines => _lastEngine?.log ?? const [];

  @override
  Changes get logChanged => _logChanged;

  @override
  Future<void> startEngine(ModelFile file, EngineRun run, {bool restart = false}) async {
    eventNote('engine: start asked for ${file.id}${restart ? ' (restart)' : ''}');
    if (restart) await stopEngine();
    try {
      await _engineFor(_local(file), run);
    } on EngineStopped {
      // Stopped while it loaded: nothing went wrong.
    }
  }

  @override
  Future<void> startServing(
    ModelFile file,
    EngineRun run, {
    required int port,
    required String alias,
    required String apiKey,
    bool saveStates = true,
    void Function(EngineFailure ended)? onEnded,
  }) async {
    // (Waits for every engine still ending, which may hold the port; a Stop meanwhile calls this start off.)
    final ending = stopEngine();
    final stops = _stops;
    await ending;
    if (stops != _stops) throw const EngineStopped();
    try {
      final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, port);
      await socket.close();
    } on SocketException {
      throw PortInUse(port);
    }
    final id = file.id;
    _engineState.value = EngineState(EnginePhase.loading, modelId: id, run: run);
    try {
      final engine = await _start(
        _local(file),
        run,
        serve: (port: port, alias: alias, apiKey: apiKey, saveStates: saveStates),
      );
      if (stops != _stops) {
        await engine.stop();
        throw const EngineStopped();
      }
      _engine = engine;
      _engineState.value = EngineState(EnginePhase.ready, modelId: id, run: run);
      unawaited(engine.exited.then((code) {
        if (identical(_engine, engine)) _engineState.value = const EngineState(EnginePhase.stopped);
        final log = engine.lastLines(12);
        onEnded?.call(EngineFailure(engineStopReason(code, log), log: log));
      }));
    } on Exception {
      _engineState.value = const EngineState(EnginePhase.stopped);
      if (stops != _stops) throw const EngineStopped();
      rethrow;
    }
  }

  @override
  Future<void> stopServing() => stopEngine();

  @override
  Future<void> eraseChatState(String chatId) async {
    final engine = _engine;
    if (engine != null && engine.running && await _eraseThrough(engine, chatId)) return;
    deleteChatStates(_activeStateFolder, chatId);
  }

  @override
  Future<void> setPinnedChats(List<String> chatIds) async {
    _pinnedChats = chatIds;
    final engine = _engine;
    if (engine != null && engine.running) await _sendPinned(engine);
  }

  @override
  Future<String?> reportedVersion() async {
    final engine = _engine;
    if (engine == null || !engine.running) return null;
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 2);
    try {
      final response = await (await client.getUrl(engine.uri('/props'))).close();
      final body = await response.transform(utf8.decoder).join();
      final info = response.statusCode == 200 ? (jsonDecode(body) as Map<String, dynamic>)['build_info'] : null;
      return info is String ? info : null;
    } on IOException {
      return null;
    } on FormatException {
      return null;
    } finally {
      client.close(force: true);
    }
  }

  /// The options each engine program lists in its help, by program path and the program's size and date (read once).
  final _options = <String, Set<String>>{};

  @override
  Future<bool> acceptsFlag(String flag) async {
    final folder = _engineFolder;
    final program = File('$folder/llama-server${Platform.isWindows ? '.exe' : ''}');
    if (!program.existsSync()) return false;
    final stat = program.statSync();
    final key = '${program.path}:${stat.size}:${stat.modified.millisecondsSinceEpoch}';
    var options = _options[key];
    if (options == null) {
      final text = await _helpText(program.path, folder);
      if (text == null) return false;
      options = RegExp(r'(?<![\w-])--?[A-Za-z][\w-]*').allMatches(text).map((m) => m[0]!).toSet();
      _options[key] = options;
    }
    return options.contains(flag);
  }

  /// What the engine program prints for --help; null when it cannot be run or does not finish within a few seconds.
  static Future<String?> _helpText(String program, String folder) async {
    try {
      final process = await Process.start(program, ['--help'], workingDirectory: folder);
      final output = StringBuffer();
      final read = Future.wait([
        for (final stream in [process.stdout, process.stderr])
          stream.transform(const Utf8Decoder(allowMalformed: true)).forEach(output.write),
      ]);
      try {
        await Future.wait([read, process.exitCode]).timeout(const Duration(seconds: 15));
      } on TimeoutException {
        process.kill();
        return null;
      }
      return output.toString();
    } on IOException {
      return null;
    }
  }

  /// Told of an engine that ended without being asked to, while it was [loading] a model or after.
  void Function(EngineFailure failure, {required bool loading, required String fileId})? onFailure;

  @override
  Future<Map<String, Object?>?> liveStats({bool experts = false}) async {
    final engine = _engine;
    if (engine == null || !engine.running) return null;
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 1);
    try {
      final response = await (await client.getUrl(engine.uri('/moe-stream/stats${experts ? '?experts=1' : ''}'))).close().timeout(const Duration(seconds: 2));
      final body = await response.transform(utf8.decoder).join();
      if (response.statusCode != 200) return null;
      final json = jsonDecode(body);
      return json is Map ? json.cast<String, Object?>() : null;
    } on Exception {
      return null;
    } finally {
      client.close(force: true);
    }
  }

  @override
  Future<({int bytes, DateTime modified})?> modelFileInfo(ModelFile file) async {
    final stat = File(_modelPath(_local(file))).statSync();
    return stat.type == FileSystemEntityType.notFound ? null : (bytes: stat.size, modified: stat.modified);
  }

  @override
  Future<int?> countTokens(String text) async {
    final engine = _engine;
    if (engine == null || !engine.running) return null;
    final client = HttpClient();
    try {
      return await _countTokens(client, engine, text);
    } on Exception {
      return null;
    } finally {
      client.close(force: true);
    }
  }

  /// Tells the engine the pinned chats; it does not remember them between starts.
  Future<void> _sendPinned(EngineProcess engine) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 2);
    try {
      final request = await client.postUrl(engine.uri('/cache-disk/pins'));
      request.headers.contentType = ContentType.json;
      request.write(jsonEncode({'pinned': _pinnedChats}));
      await (await request.close()).drain<void>();
    } on IOException {
      // The engine has ended: the next one is told when it starts.
    } finally {
      client.close(force: true);
    }
  }

  /// Has the running engine delete the state (it keeps a list of its files); false if it could not.
  static Future<bool> _eraseThrough(EngineProcess engine, String chatId) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 2);
    try {
      final request = await client.postUrl(engine.uri('/cache-disk/erase'));
      request.headers.set('X-Conversation-Id', chatId);
      // The engine answers only between its passes over a prompt, which can be minutes away.
      final response = await request.close().timeout(const Duration(seconds: 5));
      await response.drain<void>().timeout(const Duration(seconds: 5));
      return response.statusCode == 200;
    } on IOException {
      return false;
    } on TimeoutException {
      return false;
    } finally {
      client.close(force: true);
    }
  }

  @override
  Future<void> stopEngine() {
    _stops++;
    final engine = _engine;
    _engine = null;
    final loading = _loadingEngine;
    _visionCaps.value = const VisionCapabilities();
    _engineState.value = const EngineState(EnginePhase.stopped);
    // (A busy engine can take seconds to end: the app does not wait for it, the next start does. The returned future
    // ends when every engine told to stop has ended, for a caller that needs the files or the memory free.)
    final before = _ending;
    return _ending = Future.wait([before, ?engine?.stop(), ?loading?.stop()]);
  }

  /// The vision limits of an engine started with its model's vision file, from `GET /props` (the defaults when it does
  /// not say: the vision file loads with the first image, so the engine may not report it before).
  static Future<VisionCapabilities> _readVisionCapabilities(EngineProcess engine) async {
    const known = VisionCapabilities(visionReady: true);
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 2);
    try {
      final request = await client.getUrl(engine.uri('/props'));
      final response = await request.close().timeout(const Duration(seconds: 3));
      final body = await response.transform(utf8.decoder).join();
      if (response.statusCode != 200) return known;
      final json = jsonDecode(body);
      if (json is! Map<String, Object?>) return known;
      final maxTok = (json['vision_image_max_tokens'] as num?)?.toInt() ?? 4096;
      final align = (json['vision_patch_align'] as num?)?.toInt() ?? 32;
      return VisionCapabilities(
        visionReady: true,
        imageMaxTokens: maxTok > 0 ? maxTok : 4096,
        patchAlign: align > 0 ? align : 32,
      );
    } on Exception {
      return known;
    } finally {
      client.close(force: true);
    }
  }

  /// Deletes the model's files from the models folder (never from a folder models are only read from), after
  /// stopping the engine if it runs that model.
  @override
  Future<void> deleteDownload(ModelFile file) async {
    if (_engine?.modelId == file.id || _loadingEngine?.modelId == file.id) await stopEngine();
    // (An engine still ending may have the file open: Windows does not delete an open file.)
    await _ending;
    await deleteModelFiles(_folders.models, file);
  }

  @override
  Stream<ReplyEvent> reply({
    required String chatId,
    required ModelFile model,
    required List<ChatMessage> messages,
    required EngineRun run,
    bool thinking = false,
    String? effort,
    int? maxTokens,
  }) {
    late final StreamController<ReplyEvent> out;
    final turn = _Turn(chatId);
    out = StreamController<ReplyEvent>(
      onListen: () => unawaited(_write(out, turn, _local(model), messages, thinking, effort, run, maxTokens)),
      onCancel: turn.cancel,
    );
    return out.stream;
  }

  Future<void> _write(
    StreamController<ReplyEvent> out,
    _Turn turn,
    _LocalModel local,
    List<ChatMessage> messages,
    bool thinking,
    String? effort,
    EngineRun run,
    int? maxTokens,
  ) async {
    EngineProcess? engine;
    try {
      final loaded = isRunning(_engine, local.model.files.first.id, run, kvStore: local.model.kvStore);
      if (!loaded) out.add(ReplyLoading(local.model.name));
      engine = await _engineFor(local, run);
      if (!loaded && !turn.cancelled) out.add(const ReplyLoaded());
      if (turn.cancelled) return;
      final fitted = await _fit(engine, turn.chatId, local, messages);
      if (turn.cancelled) return;
      await _stream(out, turn, engine, local, fitted, thinking, effort, maxTokens, run);
    } on EngineFailure catch (failure) {
      if (!turn.cancelled) out.addError(failure);
    } on Exception {
      if (!turn.cancelled) out.addError(await _broken(engine));
    } finally {
      await out.close();
    }
  }

  /// Why the engine that ran last ended, for the reply it was writing.
  Future<EngineFailure> whyEnded() => _broken(_lastEngine);

  /// The failure to report when the connection to [engine] broke.
  static Future<EngineFailure> _broken(EngineProcess? engine) async {
    if (engine == null) return const EngineFailure('The engine stopped unexpectedly.');
    // (A crash closes the connection a moment before the process is seen to have ended.)
    try {
      await engine.exited.timeout(const Duration(seconds: 1));
    } on TimeoutException {
      // still running: only the connection broke
    }
    final log = engine.lastLines(12);
    final message = engine.running ? 'The connection to the engine broke.' : engineStopReason(engine.exitCode, log);
    return EngineFailure(message, log: log);
  }

  Future<void> _stream(
    StreamController<ReplyEvent> out,
    _Turn turn,
    EngineProcess engine,
    _LocalModel local,
    List<ChatMessage> messages,
    bool thinking,
    String? effort,
    int? maxTokens,
    EngineRun run,
  ) async {
    final client = HttpClient();
    turn.begin(engine, client);
    final reader = ChatStreamReader();
    final speed = LiveSpeed();
    final clock = Stopwatch()..start();
    final ticks = Timer.periodic(LiveSpeed.every, (_) {
      final live = speed.tick(clock.elapsed);
      if (live != null && !turn.cancelled) out.add(ReplySpeed(live: live, average: reader.average));
    });
    try {
      final request = await client.postUrl(engine.uri('/v1/chat/completions'));
      request.headers
        ..contentType = ContentType.json
        ..set('X-Conversation-Id', turn.chatId);
      request.write(await _body(messages, {
        'stream': true,
        'timings_per_token': true,
        if (run.reportProgress) 'return_progress': true,
        // (A benchmark's conversation is not kept: it would only use up the saved states' room.)
        if (!run.keepState) 'cache_disk_save': false,
        'max_tokens': ?maxTokens,
        if (local.thinkingSwitch) 'chat_template_kwargs': thinkingArgs(thinking, effort),
      }));
      final response = await request.close();
      final lines = response.transform(const Utf8Decoder(allowMalformed: true)).transform(const LineSplitter());
      if (response.statusCode != 200) {
        final body = (await lines.toList()).join('\n');
        throw EngineFailure('The engine could not answer: ${_message(body)}', log: engine.lastLines(12));
      }
      await for (final line in lines) {
        if (turn.cancelled) return;
        final List<ReplyEvent> pieces;
        try {
          pieces = reader.read(line);
        } on FormatException catch (e) {
          throw EngineFailure('The engine could not answer: ${e.message}', log: engine.lastLines(12));
        }
        speed.add(clock.elapsed, reader.written);
        pieces.forEach(out.add);
      }
      if (!reader.finished && !turn.cancelled) throw await _broken(engine);
      if (reader.average != null) out.add(ReplySpeed(average: reader.average));
      if (reader.finished) {
        out.add(ReplyDone(reader.timings, wordMillis: reader.wordMillis, finishReason: reader.finishReason));
      }
    } finally {
      ticks.cancel();
      if (!turn.cancelled) client.close(force: true);
    }
  }

  /// A chat request's body: [messages] in the OpenAI form, then [fields]. Attached images are read and encoded on a
  /// background isolate, so the screen never waits for them.
  Future<String> _body(List<ChatMessage> messages, Map<String, Object?> fields) =>
      _encode(messages, fields, attachmentsDirIn(_folders.chats).path, images: _visionCaps.value.visionReady);

  static Future<String> _encode(List<ChatMessage> messages, Map<String, Object?> fields, String dir,
      {required bool images}) async {
    String encode() => jsonEncode({
      'messages': [
        for (final m in messages)
          {
            'role': m.role.name,
            'content': buildOpenAiMessageContent(m.text, m.attachments, dataDir: Directory(dir), includeImages: images),
          },
      ],
      ...fields,
    });
    return images && messages.any((m) => m.attachments.any((a) => a.sendsImages)) ? Isolate.run(encode) : encode();
  }

  static String _message(String body) {
    try {
      final json = jsonDecode(body);
      if (json is Map<String, Object?> && json['error'] is Map<String, Object?>) {
        final message = (json['error']! as Map<String, Object?>)['message'];
        if (message is String) return message;
      }
    } on FormatException {
      // Not JSON: the text as it is.
    }
    return body;
  }

  /// How [run] starts an engine: an engine already running is the one asked for only if it was started with the
  /// same flags, memory cap and graphics card headroom.
  @visibleForTesting
  static String startedWith(EngineRun run, {bool kvStore = false}) =>
      '${run.memoryCapGiB}\n${run.vramHeadroom.key}\n${run.flags}\n${run.addedFlags}'
      '${kvStore ? '\n${run.kvCardShare}' : ''}';

  /// Whether [engine] is the one asked for: running the model [modelId] at the length [run] says, started with its
  /// flags and memory cap. One started another way (a benchmark's test flags left running) is started again.
  @visibleForTesting
  static bool isRunning(EngineProcess? engine, String modelId, EngineRun run, {bool kvStore = false}) =>
      engine != null &&
      engine.running &&
      engine.modelId == modelId &&
      engine.contextLength == run.contextLength &&
      engine.startedWith == startedWith(run, kvStore: kvStore);

  /// What of [messages] the model is sent: all of them, or without the oldest when they do not fit its context.
  Future<List<ChatMessage>> _fit(
    EngineProcess engine,
    String chatId,
    _LocalModel local,
    List<ChatMessage> messages,
  ) async {
    final key = '$chatId@${engine.contextLength}';
    final before = (_leftOut[key] ?? 0).clamp(0, messages.length - 1);
    final kept = messages.sublist(before);
    final images = _visionCaps.value.visionReady;
    if (ContextFit.surelyFits(kept, engine.contextLength, images: images)) return kept;
    final known = _tokens.putIfAbsent(local.model.id, Expando<int>.new);
    final client = HttpClient();
    try {
      final tokens = [
        for (final m in kept)
          known[m] ??= await _countMessageTokens(client, engine, m, images: images),
      ];
      final more = ContextFit.toDrop(kept, tokens, engine.contextLength);
      _leftOut[key] = before + more;
      return kept.sublist(more);
    } finally {
      client.close(force: true);
    }
  }

  /// [m]'s length in tokens; [images]: its images are sent (otherwise they cost nothing).
  static Future<int> _countMessageTokens(HttpClient client, EngineProcess engine, ChatMessage m,
      {required bool images}) async {
    var total = m.text.isEmpty ? 0 : await _countTokens(client, engine, m.text);
    for (final a in m.attachments) {
      if (images && a.sendsImages) {
        total += a.estimatedTokens + 8;
      } else if (a.formattedTextBlock(images: images) case final String block) {
        total += await _countTokens(client, engine, block);
      }
    }
    return total;
  }

  static Future<int> _countTokens(HttpClient client, EngineProcess engine, String text) async {
    final request = await client.postUrl(engine.uri('/tokenize'));
    request.headers.contentType = ContentType.json;
    request.write(jsonEncode({'content': text}));
    final response = await request.close();
    final body = await response.transform(utf8.decoder).join();
    return ((jsonDecode(body) as Map<String, Object?>)['tokens']! as List).length;
  }

  /// The engine running [local]'s model the way [run] says: the one already running if it was started that way
  /// (edits to a profile apply at the next send), or a new one once the old one has ended. Throws [EngineStopped]
  /// when the engine is stopped while this one loads.
  Future<EngineProcess> _engineFor(_LocalModel local, EngineRun run) {
    final before = _loading;
    // (A stop from now on calls this start off, also while it waits for the one before it.)
    final stops = _stops;
    return _loading = () async {
      try {
        await before;
      } on Exception {
        // That load failed and whoever asked for it has reported it.
      }
      if (stops != _stops) throw const EngineStopped();
      final id = local.model.files.first.id;
      final current = _engine;
      if (isRunning(current, id, run, kvStore: local.model.kvStore)) return current!;
      _engine = null;
      await current?.stop();
      if (stops != _stops) throw const EngineStopped();
      _engineState.value = EngineState(EnginePhase.loading, modelId: id, run: run);
      await _ending;
      if (stops != _stops) throw const EngineStopped();
      try {
        final engine = await _start(local, run);
        if (stops != _stops) {
          await engine.stop();
          throw const EngineStopped();
        }
        _engine = engine;
        await _sendPinned(engine);
        _visionCaps.value = _withVision[engine] == true ? await _readVisionCapabilities(engine) : const VisionCapabilities();
        _engineState.value = EngineState(EnginePhase.ready, modelId: id, run: run);
        unawaited(engine.exited.then((_) {
          if (identical(_engine, engine)) {
            _visionCaps.value = const VisionCapabilities();
            _engineState.value = const EngineState(EnginePhase.stopped);
          }
        }));
        return engine;
      } on Exception {
        _engineState.value = const EngineState(EnginePhase.stopped);
        if (stops != _stops) throw const EngineStopped();
        rethrow;
      }
    }();
  }

  /// Starts the engine for [local]. [serve]: for other programs instead of the app's chats (see [startServing]).
  Future<EngineProcess> _start(
    _LocalModel local,
    EngineRun run, {
    ({int port, String alias, String apiKey, bool saveStates})? serve,
  }) async {
    final prefs = _storage.readPrefs();
    final folder = _engineFolder;
    final states = _activeStateFolder;
    Directory(states).createSync(recursive: true);
    final program = '$folder/llama-server${Platform.isWindows ? '.exe' : ''}';
    if (!File(program).existsSync()) throw EngineFailure('The engine is not in this folder: $folder');
    if (!File(_modelPath(local)).existsSync()) throw EngineFailure('The model file is not on this computer: ${_modelPath(local)}');
    // A model that needs a newer app or engine than this one (a downloaded model the Store later raised, or files
    // moved in by hand) does not start: the engine could not read it.
    if (modelNeedsUpdate(local.model, app: appVersion, engine: installedEngine(folder)?.version)) {
      throw EngineFailure('${local.model.name} needs a newer Run My AI. Update it from the download arrow at the top.');
    }
    final stops = _stops;
    final tuned = await _tuned(local);
    if (stops != _stops) throw const EngineStopped();
    // the Auto command as the autotuner's card list makes it now (the first start may have shown another), with the
    // user's context cache type from the Settings
    final row = _flagsFor(local, run.vramHeadroom)[run.contextLength];
    final flags = EngineFlags.parse(
      '${withVramFree(row == null ? run.flags : withUserChoices(row, run.flags), _vramFree(run.vramHeadroom))} ${run.addedFlags}',
    );
    final visionFile = _visionPath(local);
    final vision = visionFile != null && await acceptsFlag(_onDemand) ? visionFile : null;
    // A model whose KV cache can live partly on the drive gets its folder (with the chats' saved states, under their
    // size limit) and the share kept on the card, unless the user's own flags name them.
    final kvStore = local.model.kvStore && !flags.arguments.contains(_kvStoreFlag) && await acceptsFlag(_kvStoreFlag);
    final endsWithInput = Platform.isWindows && await acceptsFlag(EngineProcess.exitWithInputFlag);
    if (stops != _stops) throw const EngineStopped();
    final port = serve?.port ?? await EngineProcess.freePort();
    final hosting = serve == null
        ? null
        : serveSetup(
            alias: serve.alias,
            apiKey: serve.apiKey,
            environment: flags.environment,
            saveStates: serve.saveStates,
          );
    final EngineProcess engine;
    try {
      engine = await EngineProcess.start(
        command: [
          program,
          '-m',
          _modelPath(local),
          ...withVisionArgs(
            withTuning(
              withModelData([
                // the model's data files are next to it
                for (final a in flags.arguments) a.replaceAll('{models}', _modelFolder(local)),
              ], _modelPath(local)),
              tuned,
            ),
            vision,
          ),
          // Conversations saved on disk, except other people's when hosting on the network.
          if (serve?.saveStates ?? true) ...[
            '--cache-disk',
            states,
            '--cache-disk-gb',
            '${prefs.stateLimitGiB}',
          ],
          // No snapshots of a chat's memory at earlier places: a chat goes forward without them, and going back
          // (Try again, an edited message, another version) reads the chat again. Kept only once it is worth its RAM
          // and disk.
          if (kvStore) ...[_kvStoreFlag, '$states${Platform.pathSeparator}kv', '--kv-card-share', '${run.kvCardShare}'],
          '--ctx-checkpoints',
          '0',
          if (endsWithInput) EngineProcess.exitWithInputFlag,
          '--host',
          '127.0.0.1',
          '--port',
          '$port',
          ...?hosting?.arguments,
        ],
        modelId: local.model.files.first.id,
        contextLength: run.contextLength,
        port: port,
        // (Never the engine a chat would reuse: it answers only to its key.)
        startedWith: '${serve == null ? '' : 'serve\n'}${startedWith(run, kvStore: local.model.kvStore)}',
        environment: {
          ...(hosting?.environment ?? flags.environment),
          ...launcherEnvironment,
        },
        workingDirectory: folder,
        onOutput: _logChanged.notify,
      );
      _lastEngine = engine;
      if (vision != null) _withVision[engine] = true;
      _logChanged.notify();
      if (kvStore) unawaited(engine.exited.then((_) => removeKvLeftovers()));
    } on ProcessException catch (e) {
      throw EngineFailure('The engine could not start: ${e.message}');
    }
    _loadingEngine = engine;
    var ready = false;
    unawaited(engine.exited.then((code) {
      if (engine.stopAsked) return;
      final log = engine.lastLines(400);
      onFailure?.call(EngineFailure(engineStopReason(code, log), log: log), loading: !ready, fileId: local.model.files.first.id);
    }));
    try {
      await engine.waitUntilReady();
      ready = true;
    } finally {
      if (identical(_loadingEngine, engine)) _loadingEngine = null;
    }
    return engine;
  }

  /// Removes what engines that crashed left of their context caches on the drive (`kv/<process id>-<number>`): an engine
  /// that ends properly removes its own. Nothing while an engine runs.
  Future<void> removeKvLeftovers() async {
    if ((_engine?.running ?? false) || _loadingEngine != null) return;
    try {
      final folder = Directory('$_activeStateFolder${Platform.pathSeparator}kv');
      if (!await folder.exists()) return;
      final running = win32Processes();
      await for (final e in folder.list(followLinks: false)) {
        final pid = RegExp(r'[\\/](\d+)-\d+$').firstMatch(e.path)?[1];
        // (Another copy of the app may run its own engine on this folder.)
        if (e is! Directory || pid == null) continue;
        if (running.containsKey(int.parse(pid)) || Directory('/proc/$pid').existsSync()) continue;
        await e.delete(recursive: true);
      }
    } on FileSystemException {
      // Still in use, or already gone: looked at again next time.
    }
  }

  /// Tells the engine who starts it and that it sends nothing itself: the app tells what the user shares.
  static const launcherEnvironment = {'TOKENWING_LAUNCHER': 'run-my-ai', 'TOKENWING_NO_STATS': '1'};

  /// What hosting adds to the engine's start: the model name other programs use, the counters the hosting screen reads
  /// (GET /metrics), one request at a time (-np 1: the front door's queue decides whose turn it is), and the key in
  /// the engine's environment (LLAMA_API_KEY), not on its command line, so other programs on this computer cannot
  /// read it from the process list. [saveStates] false (other devices connect): no chat state is kept in RAM either
  /// (--cache-ram 0), so exactly one chat's state is in memory; the engine would otherwise keep the chats of the
  /// A reply's thinking for the chat template: on or off, and at [effort] (one of the model's levels) when on.
  static Map<String, Object> thinkingArgs(bool thinking, String? effort) => {
    'enable_thinking': thinking,
    if (thinking && effort != null) 'reasoning_effort': effort,
  };

  /// users before, up to 8 GiB, out of the RAM the model runs in.
  static ({List<String> arguments, Map<String, String> environment}) serveSetup({
    required String alias,
    required String apiKey,
    Map<String, String> environment = const {},
    bool saveStates = true,
  }) => (
    arguments: ['--alias', alias, '--metrics', '-np', '1', if (!saveStates) ...['--cache-ram', '0']],
    environment: {...environment, 'LLAMA_API_KEY': apiKey},
  );
}

/// One reply being written, and how to stop it.
class _Turn {
  _Turn(this.chatId);

  final String chatId;
  var cancelled = false;
  EngineProcess? _engine;
  HttpClient? _client;

  void begin(EngineProcess engine, HttpClient client) {
    _engine = engine;
    _client = client;
  }

  /// The engine goes on writing until it is told to stop: closing the connection is not enough.
  Future<void> cancel() async {
    cancelled = true;
    final engine = _engine;
    final client = _client;
    if (engine == null || client == null) return;
    final stopper = HttpClient()..connectionTimeout = const Duration(seconds: 2);
    try {
      final request = await stopper.deleteUrl(engine.uri('/v1/stream', {'conv_id': chatId}));
      await (await request.close()).drain<void>();
    } on IOException {
      // The engine has ended: nothing to stop.
    } finally {
      stopper.close(force: true);
      client.close(force: true);
    }
  }
}
