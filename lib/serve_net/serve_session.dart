import 'dart:async';
import 'dart:io';

import '../backend/backend.dart';
import '../data/models.dart';
import '../data/storage.dart';
import '../engine/engine_process.dart';
import 'gate.dart';
import 'hosting.dart';

// Hosting a model for other programs, as the app's Serve page and the command-line program both do it: the setup that
// is remembered, and one hosting at a time with its network side and its engine. No window code here.

const defaultServePort = 8080;

/// The outside door asked of the router first for Internet: https' own, so the link needs no port.
const defaultInternetPort = 443;

/// Said when the saved setup could not be read.
const serveSetupResetNotice =
    "The hosting settings couldn't be read, so they were reset (with a new key). The old file is kept as "
    "serve.json.bad in the app's data folder.";

/// The model name other programs use for [model]: its name as a plain word (lower case, dashes between words).
String serveAlias(CatalogModel model) {
  final plain = model.name.toLowerCase().replaceAll(RegExp(r'[^a-z0-9.]+'), '-').replaceAll(RegExp(r'^-+|-+$'), '');
  return plain.isEmpty ? 'model' : plain;
}

/// Whether [port] can be listened on.
bool validPort(int? port) => port != null && port >= 1 && port <= 65535;

/// Why [port] cannot be used to reach [reach]; null when it can.
String? portRefused(ServeReach reach, int port) => switch (reach) {
  ServeReach.network when port < 1024 => 'On your network the port must be 1024 or higher. Pick another port.',
  ServeReach.internet when port == 80 => 'Port 80 is kept for the certificate check. Pick another port.',
  _ => null,
};

/// What hosting remembers (serve.json): the ports, the keys other programs connect with (always one at least), who
/// can connect and how, and whether the user picked the Internet port themselves.
class ServeSetup {
  const ServeSetup({
    this.port = defaultServePort,
    this.keys = const [],
    this.reach = ServeReach.thisPc,
    this.connection = ServeConnection.automatic,
    this.internetPort = defaultInternetPort,
    this.internetPortChosen = false,
  });

  final int port;
  final List<ServeKey> keys;
  final ServeReach reach;
  final ServeConnection connection;
  final int internetPort;
  final bool internetPortChosen;

  /// The setup kept in [storage]'s data folder. [made]: it had no keys yet, so one was made (and is saved at once, so
  /// it stays the same); [reset]: the file could not be read and was set aside.
  static ({ServeSetup setup, bool made, bool reset}) load(Storage storage) {
    final saved = storage.readServeSetup();
    final port = saved?['port'], internetPort = saved?['internetPort'];
    final keys = savedKeys(saved?['keys']);
    final setup = ServeSetup(
      port: port is int && validPort(port) ? port : defaultServePort,
      keys: keys ?? [firstKey(saved?['apiKey'])],
      reach: ServeReach.values.asNameMap()[saved?['reach']] ?? ServeReach.thisPc,
      connection: ServeConnection.values.asNameMap()[saved?['connection']] ?? ServeConnection.automatic,
      internetPort: internetPort is int && validPort(internetPort) ? internetPort : defaultInternetPort,
      internetPortChosen: saved?['internetPortChosen'] == true,
    );
    if (keys == null) setup.save(storage);
    return (setup: setup, made: keys == null, reset: storage.serveSetupReset);
  }

  void save(Storage storage) => storage.writeServeSetup({
    'port': port,
    'keys': [for (final k in keys) k.toJson()],
    'reach': reach.name,
    'connection': connection.name,
    'internetPort': internetPort,
    'internetPortChosen': internetPortChosen,
  });

  ServeSetup copyWith({
    int? port,
    List<ServeKey>? keys,
    ServeReach? reach,
    ServeConnection? connection,
    int? internetPort,
    bool? internetPortChosen,
  }) => ServeSetup(
    port: port ?? this.port,
    keys: keys ?? this.keys,
    reach: reach ?? this.reach,
    connection: connection ?? this.connection,
    internetPort: internetPort ?? this.internetPort,
    internetPortChosen: internetPortChosen ?? this.internetPortChosen,
  );

  /// The port hosting listens on for [reach].
  int portFor(ServeReach reach) => reach == ServeReach.internet ? internetPort : port;

  /// The saved keys; null when there are none (a setup from before keys had names, or none yet).
  static List<ServeKey>? savedKeys(Object? saved) {
    final keys = <ServeKey>[];
    for (final json in saved is List ? saved : const []) {
      final key = ServeKey.fromJson(json);
      if (key != null && keys.every((k) => k.id != key.id)) keys.add(key);
    }
    return keys.isEmpty ? null : keys;
  }

  /// The first key, named Main: the single key saved before keys had names, so the programs using it keep working,
  /// or a new one.
  static ServeKey firstKey(Object? oldKey) {
    final key = ServeKey.create('Main');
    return oldKey is String && validApiKey(oldKey) ? key.copyWith(key: oldKey) : key;
  }

  /// [keys] with one more key with no limits, named "Key 2", "Key 3"... (or [name]).
  static List<ServeKey> withNewKey(List<ServeKey> keys, [String? name]) {
    final names = {for (final k in keys) k.name};
    var n = keys.length + 1;
    while (names.contains('Key $n')) {
      n++;
    }
    return [...keys, ServeKey.create(name ?? 'Key $n')];
  }
}

enum ServePhase { idle, starting, hosting }

/// What is being hosted: as other programs see it ([port]: what they connect to), who can reach it, and the engine
/// behind it ([enginePort], [engineKey]: it stays on 127.0.0.1 with a key of its own behind the app's front door,
/// which checks the keys other programs send).
typedef Hosted = ({
  String modelId,
  String alias,
  int port,
  int contextLength,
  ServeReach reach,
  int enginePort,
  String engineKey,
});

Hosted _withEnginePort(Hosted h, int enginePort) => (
  modelId: h.modelId,
  alias: h.alias,
  port: h.port,
  contextLength: h.contextLength,
  reach: h.reach,
  enginePort: enginePort,
  engineKey: h.engineKey,
);

/// How a hosting is going, as [ServeSession] tells it.
class ServeProgress {
  const ServeProgress({
    this.phase = ServePhase.idle,
    this.hosted,
    this.error,
    this.step,
    this.links = const [],
    this.ipv6Link = false,
    this.netStatus,
  });

  final ServePhase phase;

  /// What is loaded for hosting or hosted, while [phase] is not idle.
  final Hosted? hosted;

  /// Why the last Host did not work, or why hosting ended.
  final String? error;

  /// What is being done while it gets ready to host (null: loading the model).
  final String? step;

  /// The addresses other programs connect to, while hosted; [ipv6Link]: the internet link is an IPv6 one.
  final List<String> links;
  final bool ipv6Link;

  /// Internet: whether others can reach it ([fine]), or why not (one line).
  final ({String text, bool fine})? netStatus;

  ServeProgress copyWith({
    ServePhase? phase,
    Hosted? Function()? hosted,
    String? Function()? error,
    String? Function()? step,
    List<String>? links,
    bool? ipv6Link,
    ({String text, bool fine})? Function()? netStatus,
  }) => ServeProgress(
    phase: phase ?? this.phase,
    hosted: hosted != null ? hosted() : this.hosted,
    error: error != null ? error() : this.error,
    step: step != null ? step() : this.step,
    links: links ?? this.links,
    ipv6Link: ipv6Link ?? this.ipv6Link,
    netStatus: netStatus != null ? netStatus() : this.netStatus,
  );
}

/// One hosting at a time: the network side (front door, router, firewall, certificate) and the engine, started and
/// stopped in the right order. The keys, the queue and who is using the model ([gate]) last across hostings, so a
/// day's limits keep counting. [onChange] is told every change of [progress].
class ServeSession {
  ServeSession({required this.storage, required this.net});

  final Storage storage;
  final ServeNet net;
  final gate = ServeGate();

  ServeProgress _progress = const ServeProgress();
  ServeProgress get progress => _progress;
  void Function()? onChange;

  set _state(ServeProgress p) {
    _progress = p;
    onChange?.call();
  }

  /// The way in while hosting.
  NetworkHosting? _hosting;

  /// Counts Host and Stop, so a Host that waited sees whether it was stopped (and maybe hosted again) meanwhile.
  var _attempts = 0;

  /// Closing doors a crashed run left on the router, while it runs.
  Future<void>? _leftovers;

  /// The last hosting closing everything it opened (its ports, the router's doors, the firewall's); the next Host
  /// waits for it, so two hostings never overlap.
  Future<void>? _closing;

  /// Where the certificate for hosting on the internet is kept.
  Directory get certificateFolder => Directory('${storage.dir.path}${Platform.pathSeparator}serve-certificate');

  /// Says why the last hosting did not work or ended in [error], without changing anything else.
  void setError(String? error) => _state = _progress.copyWith(error: () => error);

  /// Closes the router doors a run that ended without closing them left (a crash); they would close by themselves
  /// within minutes anyway.
  Future<void> closeLeftovers() {
    final records = storage.readServeDoors();
    if (records.isEmpty) return Future.value();
    return _leftovers ??= () async {
      try {
        await NetworkHosting.closeLeftovers(net, records);
      } on Object {
        // The router is away: its leases end them.
      }
      storage.writeServeDoors(const []);
      _leftovers = null;
    }();
  }

  /// Stops the engine that is running, loads [entry]'s model the way [run] says and starts answering other programs
  /// on [port] for [reach] ([connection]: how, for Internet). The caller has checked that nothing else uses the engine.
  Future<void> host(
    ServeControl backend, {
    required CatalogModel model,
    required ModelFile file,
    required EngineRun run,
    required ServeReach reach,
    required ServeConnection connection,
    required int port,
  }) async {
    if (_progress.phase != ServePhase.idle) return;
    final refused = portRefused(reach, port);
    if (refused != null) {
      setError(refused);
      return;
    }
    final local = reach == ServeReach.thisPc;
    var hosted = (
      modelId: file.id,
      alias: serveAlias(model),
      port: port,
      contextLength: run.contextLength,
      reach: reach,
      enginePort: 0, // a free one, just below
      engineKey: generateApiKey(),
    );
    _state = _progress.copyWith(
      phase: ServePhase.starting,
      hosted: () => hosted,
      error: () => null,
      step: () => null,
      links: const [],
      ipv6Link: false,
      netStatus: () => null,
    );
    final attempt = ++_attempts;
    bool stopped() => attempt != _attempts || _progress.phase != ServePhase.starting; // Stop was pressed meanwhile
    // The hosting before this one has closed everything first, so its port and its doors are free.
    await _closing;
    if (stopped()) return;
    final enginePort = await EngineProcess.freePort();
    if (stopped()) return;
    hosted = _withEnginePort(hosted, enginePort);
    _state = _progress.copyWith(hosted: () => hosted);
    if (!local) await closeLeftovers();
    if (stopped()) return;
    late final NetworkHosting hosting;
    hosting = _hosting = NetworkHosting(
      net: net,
      reach: reach,
      connection: connection,
      port: port,
      gate: gate,
      enginePort: hosted.enginePort,
      engineKey: hosted.engineKey,
      certificateFolder: certificateFolder,
      saveDoors: storage.writeServeDoors,
      onChange: () => _netChanged(hosting),
    )
      ..modelThinking = (kind: model.thinking, levels: model.thinkingLevels)
      ..modelSampling = model.sampling;
    try {
      await hosting.start((step) {
        if (identical(_hosting, hosting) && _progress.phase == ServePhase.starting) {
          _state = _progress.copyWith(step: () => step);
        }
      });
    } on HostingFailure catch (f) {
      if (identical(_hosting, hosting)) {
        _hosting = null;
        gate.endSession();
        if (_progress.phase == ServePhase.starting) {
          _state = _progress.copyWith(
            phase: ServePhase.idle,
            hosted: () => null,
            step: () => null,
            error: () => f.message,
          );
        }
      }
      return;
    }
    if (!identical(_hosting, hosting) || stopped()) {
      // Stopped meanwhile: Stop closed it already, unless it started only after Stop had looked.
      if (identical(_hosting, hosting)) await _stopNet();
      return;
    }
    _state = _progress.copyWith(step: () => null);
    _netChanged(hosting);
    try {
      for (var tries = 0; ; tries++) {
        try {
          await backend.startServing(
            file,
            run,
            port: hosted.enginePort,
            alias: hosted.alias,
            apiKey: hosted.engineKey,
            // Guests' conversations are not kept on this PC's disk.
            saveStates: local,
            onEnded: _ended,
          );
          break;
        } on PortInUse {
          // The engine's own port behind the front door was taken meanwhile: another one.
          if (tries >= 2 || _progress.phase != ServePhase.starting) rethrow;
          hosted = _withEnginePort(hosted, await EngineProcess.freePort());
          hosting.enginePort = hosted.enginePort;
          _state = _progress.copyWith(hosted: () => _withEnginePort(_progress.hosted ?? hosted, hosted.enginePort));
        }
      }
      hosting.modelLoading = false;
      if (_progress.phase == ServePhase.starting) _state = _progress.copyWith(phase: ServePhase.hosting);
    } on EngineStopped {
      // Stop hosting while it loaded is not a failure (the phase is idle already); anything else that stopped the
      // engine is said.
      if (_progress.phase == ServePhase.starting) {
        // The page first (closing the network side can take seconds), then the closing.
        _state = _progress.copyWith(
          phase: ServePhase.idle,
          hosted: () => null,
          error: () => 'The model stopped loading: something else stopped the engine. Host it again.',
        );
        await _stopNet();
      }
    } on EngineFailure catch (e) {
      if (_progress.phase == ServePhase.starting) {
        _state = _progress.copyWith(phase: ServePhase.idle, hosted: () => null, error: () => _words(e));
        await _stopNet();
      }
    } on Object catch (e) {
      // Anything else that went wrong while the engine started: never left loading with the network side open.
      if (_progress.phase == ServePhase.starting) {
        _state = _progress.copyWith(
          phase: ServePhase.idle,
          hosted: () => null,
          error: () =>
              'Hosting stopped while the model was loading, because of an unexpected error: $e. Host it again.',
        );
        await _stopNet();
      }
    }
  }

  Future<void> stop(ServeControl backend) async {
    if (_progress.phase == ServePhase.idle) return;
    _attempts++;
    _state = _progress.copyWith(phase: ServePhase.idle, hosted: () => null, error: () => null, step: () => null);
    await Future.wait([_stopNet(), backend.stopServing()]);
  }

  /// Stops the network side only (the app is ending): requests and devices still waiting are turned away.
  Future<void> dispose() => _hosting?.stop() ?? Future.value();

  /// Closes the doors and the front door; requests and devices still waiting are turned away.
  Future<void> _stopNet() {
    final hosting = _hosting;
    _hosting = null;
    gate.endSession();
    if (hosting == null) return _closing ?? Future.value();
    // Whatever goes wrong while closing, the app carries on (and the next Host is not held up by an error).
    return _closing = hosting.stop().catchError((Object _) {});
  }

  /// The network side's links or status changed.
  void _netChanged(NetworkHosting? hosting) {
    if (hosting == null || !identical(_hosting, hosting) || _progress.phase == ServePhase.idle) return;
    _state = _progress.copyWith(
      links: hosting.links,
      ipv6Link: hosting.ipv6Link,
      netStatus: () => hosting.status == null ? null : (text: hosting.status!, fine: hosting.statusFine),
    );
  }

  void _ended(EngineFailure ended) {
    if (_progress.phase != ServePhase.hosting) return;
    unawaited(_stopNet());
    _state = _progress.copyWith(
      phase: ServePhase.idle,
      hosted: () => null,
      error: () => 'Hosting stopped. ${_words(ended)}',
    );
  }

  /// A failure in words: what happened, then the engine's last error line if it wrote one.
  static String _words(EngineFailure e) {
    final error = engineErrorLine(e.log);
    return error == null ? e.message : '${e.message} The engine said: $error';
  }
}
