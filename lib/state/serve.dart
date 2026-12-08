import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../backend/backend.dart';
import '../data/models.dart';
import '../engine/engine_process.dart';
import '../serve_net/gate.dart';
import '../serve_net/hosting.dart';
import 'benchmark.dart';
import 'chats.dart';
import 'profiles.dart';
import 'providers.dart';
import 'tuning_runs.dart';

export '../serve_net/gate.dart' show generateApiKey, validApiKey;

const defaultServePort = 8080;

/// The outside door asked of the router first for Internet: https' own, so the link needs no port.
const defaultInternetPort = 443;

/// Shown on the Serve setup when the saved setup could not be read.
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

/// What hosting on the network reaches the system through (tests put stand-ins in).
final serveNetProvider = Provider<ServeNet>((ref) => const ServeNet());

class ServeState {
  const ServeState({
    this.port = defaultServePort,
    this.keys = const [],
    this.phase = ServePhase.idle,
    this.hosted,
    this.error,
    this.open = false,
    this.reach = ServeReach.thisPc,
    this.connection = ServeConnection.automatic,
    this.internetPort = defaultInternetPort,
    this.step,
    this.links = const [],
    this.ipv6Link = false,
    this.netStatus,
    this.notice,
  });

  /// The port the user typed, and the keys other programs connect with (both remembered; there is always one key at
  /// least).
  final int port;
  final List<ServeKey> keys;
  final ServePhase phase;

  /// What is loaded for hosting or hosted, while [phase] is not idle.
  final Hosted? hosted;

  /// Why the last Host did not work, or why hosting ended.
  final String? error;

  /// The user opened the Serve page (it also shows whenever a model is loading or hosted).
  final bool open;

  /// Who can connect, and for Internet the kind of address and the outside door (remembered with [port] and [keys];
  /// [port] is This PC's and Your network's).
  final ServeReach reach;
  final ServeConnection connection;
  final int internetPort;

  /// What the app is doing while it gets ready to host (null: loading the model).
  final String? step;

  /// The addresses other programs connect to, while hosted; [ipv6Link]: the internet link is an IPv6 one.
  final List<String> links;
  final bool ipv6Link;

  /// Internet: whether others can reach it ([fine]), or why not (one line).
  final ({String text, bool fine})? netStatus;

  /// A line for the setup about the saved setup itself (it could not be read and was reset).
  final String? notice;

  /// Another program's server: the app's chats are paused.
  bool get hosting => phase == ServePhase.hosting;

  /// A model is loading for hosting or hosted: it owns the engine, so nothing else may start or use it.
  bool get busy => phase != ServePhase.idle;

  /// The Serve page takes the window.
  bool get pageShown => open || busy;

  ServeState copyWith({
    int? port,
    List<ServeKey>? keys,
    ServePhase? phase,
    Hosted? Function()? hosted,
    String? Function()? error,
    bool? open,
    ServeReach? reach,
    ServeConnection? connection,
    int? internetPort,
    String? Function()? step,
    List<String>? links,
    bool? ipv6Link,
    ({String text, bool fine})? Function()? netStatus,
  }) => ServeState(
    port: port ?? this.port,
    keys: keys ?? this.keys,
    phase: phase ?? this.phase,
    hosted: hosted != null ? hosted() : this.hosted,
    error: error != null ? error() : this.error,
    open: open ?? this.open,
    reach: reach ?? this.reach,
    connection: connection ?? this.connection,
    internetPort: internetPort ?? this.internetPort,
    step: step != null ? step() : this.step,
    links: links ?? this.links,
    ipv6Link: ipv6Link ?? this.ipv6Link,
    netStatus: netStatus != null ? netStatus() : this.netStatus,
    notice: notice,
  );
}

/// Hosting a downloaded model for other programs on this computer, on the home network or on the internet, and the
/// setup remembered for it.
class ServeNotifier extends Notifier<ServeState> {
  /// The keys, the queue and who is using the model, for every hosting in a row (a day's limits keep counting).
  final gate = ServeGate();

  /// The way in while hosting.
  NetworkHosting? _hosting;

  /// Counts Host and Stop, so a Host that waited sees whether it was stopped (and maybe hosted again) meanwhile.
  var _attempts = 0;

  /// Closing doors a crashed run left on the router, while it runs.
  Future<void>? _leftovers;

  /// The last hosting closing everything it opened (its ports, the router's doors, the firewall's); the next Host
  /// waits for it, so two hostings never overlap.
  Future<void>? _closing;

  /// The user typed in the Internet port box: the port is theirs, and a free one is no longer looked for.
  var _portChosen = false;

  @override
  ServeState build() {
    final storage = ref.read(storageProvider);
    final saved = storage.readServeSetup();
    final port = saved?['port'], internetPort = saved?['internetPort'];
    _portChosen = saved?['internetPortChosen'] == true;
    ref.onDispose(() => _hosting?.stop());
    _closeLeftovers();
    final keys = _savedKeys(saved?['keys']);
    final setup = ServeState(
      port: port is int && validPort(port) ? port : defaultServePort,
      keys: keys ?? [_firstKey(saved?['apiKey'])],
      reach: ServeReach.values.asNameMap()[saved?['reach']] ?? ServeReach.thisPc,
      connection: ServeConnection.values.asNameMap()[saved?['connection']] ?? ServeConnection.automatic,
      internetPort: internetPort is int && validPort(internetPort) ? internetPort : defaultInternetPort,
      notice: storage.serveSetupReset ? serveSetupResetNotice : null,
    );
    // A first key just made (or the old single key moved into the list) is kept at once, so it stays the same.
    if (keys == null) _save(setup);
    gate.setKeys(setup.keys);
    return setup;
  }

  /// The saved keys; null when there are none (a setup from before keys had names, or none yet).
  static List<ServeKey>? _savedKeys(Object? saved) {
    final keys = <ServeKey>[];
    for (final json in saved is List ? saved : const []) {
      final key = ServeKey.fromJson(json);
      if (key != null && keys.every((k) => k.id != key.id)) keys.add(key);
    }
    return keys.isEmpty ? null : keys;
  }

  /// The first key, named Main: the single key saved before keys had names, so the programs using it keep working,
  /// or a new one.
  static ServeKey _firstKey(Object? oldKey) {
    final key = ServeKey.create('Main');
    return oldKey is String && validApiKey(oldKey) ? key.copyWith(key: oldKey) : key;
  }

  /// Closes the router doors a run that ended without closing them left (a crash); they would close by themselves
  /// within minutes anyway.
  Future<void> _closeLeftovers() {
    final storage = ref.read(storageProvider);
    final records = storage.readServeDoors();
    if (records.isEmpty) return Future.value();
    return _leftovers ??= () async {
      try {
        await NetworkHosting.closeLeftovers(ref.read(serveNetProvider), records);
      } on Object {
        // The router is away: its leases end them.
      }
      storage.writeServeDoors(const []);
      _leftovers = null;
    }();
  }

  void setReach(ServeReach reach) {
    if (state.busy) return;
    state = state.copyWith(reach: reach);
    _save();
    if (reach == ServeReach.internet) unawaited(findInternetPort());
  }

  void setConnection(ServeConnection connection) {
    state = state.copyWith(connection: connection);
    _save();
    if (state.reach == ServeReach.internet) unawaited(findInternetPort());
  }

  /// The port the user typed for Internet.
  void setInternetPort(int port) {
    if (!validPort(port)) return;
    _portChosen = true;
    state = state.copyWith(internetPort: port);
    _save();
  }

  /// The Internet port box was emptied: the port is found by itself again, as before anything was typed.
  Future<void> internetPortAuto() {
    _portChosen = false;
    _save();
    return findInternetPort();
  }

  /// The user is typing in the Internet port box (also while what is in it is not a port yet): a free port found
  /// meanwhile must not be written over it.
  void internetPortEdited() {
    if (_portChosen) return;
    _portChosen = true;
    _save();
  }

  /// Fills the Internet port with an outside port no other device in the home holds, until the user types one
  /// (theirs stays). Only where the router translates ports: IPv4 through the router. Over IPv6 and with Manual the
  /// port is this PC's own. The search starts from 443 each time (https' own port: the link needs none then).
  Future<void> findInternetPort() async {
    bool wanted() =>
        !_portChosen &&
        !state.busy &&
        (state.connection == ServeConnection.automatic || state.connection == ServeConnection.ipv4);
    if (!wanted()) return;
    final before = state.internetPort;
    final int free;
    try {
      free = await ref.read(serveNetProvider).doors().freeOutsidePort(preferred: defaultInternetPort);
    } on Object {
      return;
    }
    if (!wanted() || state.internetPort != before || !validPort(free)) return;
    state = state.copyWith(internetPort: free);
    _save();
  }

  /// Adds a key with no limits, named "Key 2", "Key 3"...
  void addKey() {
    final names = {for (final k in state.keys) k.name};
    var n = state.keys.length + 1;
    while (names.contains('Key $n')) {
      n++;
    }
    _setKeys([...state.keys, ServeKey.create('Key $n')]);
  }

  /// Deletes a key (not the last one): it stops working at once.
  void deleteKey(String id) {
    if (state.keys.length <= 1) return;
    _setKeys([for (final k in state.keys) ?(k.id == id ? null : k)]);
  }

  /// Changes a key; it takes effect at once, also while hosting.
  void editKey(String id, ServeKey Function(ServeKey key) change) =>
      _setKeys([for (final k in state.keys) k.id == id ? change(k) : k]);

  /// A new key in place of one: the old one stops working at once.
  void newKey(String id) => editKey(id, (k) => k.copyWith(key: generateApiKey()));

  /// The host's answer to a new device; Allow is kept with the key.
  void decide(ApprovalView device, ApprovalChoice choice) {
    if (choice == ApprovalChoice.allow) {
      editKey(
        device.keyId,
        (k) => k.allowed.contains(device.address) ? k : k.copyWith(allowed: [...k.allowed, device.address]),
      );
    }
    gate.decide(device.keyId, device.address, choice);
  }

  /// A blocked device may ask again.
  void unblock(String keyId, String address) => gate.unblock(keyId, address);

  /// [address] is no longer always allowed with the key [keyId].
  void forgetDevice(String keyId, String address) =>
      editKey(keyId, (k) => k.copyWith(allowed: [for (final a in k.allowed) ?(a == address ? null : a)]));

  void _setKeys(List<ServeKey> keys) {
    state = state.copyWith(keys: keys);
    _save();
    gate.setKeys(keys);
  }

  void setPort(int port) {
    if (!validPort(port)) return;
    state = state.copyWith(port: port);
    _save();
  }

  /// Opens the Serve page (an old message from the last time is dropped).
  void openPage() => state = state.copyWith(open: true, error: state.busy ? null : () => null);

  /// Back to the app; not while a model is loading or hosted.
  void closePage() {
    if (state.busy) return;
    state = state.copyWith(open: false, error: () => null);
  }

  void _save([ServeState? setup]) {
    final s = setup ?? state;
    ref.read(storageProvider).writeServeSetup({
      'port': s.port,
      'keys': [for (final k in s.keys) k.toJson()],
      'reach': s.reach.name,
      'connection': s.connection.name,
      'internetPort': s.internetPort,
      'internetPortChosen': _portChosen,
    });
  }

  /// Stops the engine that is running, loads [entry]'s model with [contextLength] and starts answering other programs.
  Future<void> host(CatalogEntry entry, int contextLength) async {
    final backend = ref.read(backendProvider);
    if (state.phase != ServePhase.idle || backend is! ServeControl) return;
    if (ref.read(chatsProvider).replyingId != null || ref.read(benchmarkProvider).running) {
      state = state.copyWith(error: () => 'A reply or a benchmark is running. Wait for it or stop it first.');
      return;
    }
    if (ref.read(tuningRunsProvider).tuning != null) {
      state = state.copyWith(error: () => 'The PC is being measured for a model (tuning). Host once that finishes.');
      return;
    }
    final reach = state.reach;
    final local = reach == ServeReach.thisPc;
    final port = reach == ServeReach.internet ? state.internetPort : state.port;
    final refused = switch (reach) {
      ServeReach.network when port < 1024 => 'On your network the port must be 1024 or higher. Pick another port.',
      ServeReach.internet when port == 80 => 'Port 80 is kept for the certificate check. Pick another port.',
      _ => null,
    };
    if (refused != null) {
      state = state.copyWith(error: () => refused);
      return;
    }
    final run = ref.read(profilesProvider.notifier).runFor(entry.file, contextLength);
    var hosted = (
      modelId: entry.file.id,
      alias: serveAlias(entry.model),
      port: port,
      contextLength: run.contextLength,
      reach: reach,
      enginePort: 0, // a free one, just below
      engineKey: generateApiKey(),
    );
    state = state.copyWith(
      phase: ServePhase.starting,
      hosted: () => hosted,
      error: () => null,
      step: () => null,
      links: const [],
      ipv6Link: false,
      netStatus: () => null,
    );
    final attempt = ++_attempts;
    bool stopped() => attempt != _attempts || state.phase != ServePhase.starting; // Stop was pressed meanwhile
    // The hosting before this one has closed everything first, so its port and its doors are free.
    await _closing;
    if (stopped()) return;
    final enginePort = await EngineProcess.freePort();
    if (stopped()) return;
    hosted = _withEnginePort(hosted, enginePort);
    state = state.copyWith(hosted: () => hosted);
    if (!local) await _closeLeftovers();
    if (stopped()) return;
    final storage = ref.read(storageProvider);
    late final NetworkHosting hosting;
    hosting = _hosting = NetworkHosting(
      net: ref.read(serveNetProvider),
      reach: reach,
      connection: state.connection,
      port: port,
      gate: gate,
      enginePort: hosted.enginePort,
      engineKey: hosted.engineKey,
      certificateFolder: Directory('${storage.dir.path}${Platform.pathSeparator}serve-certificate'),
      saveDoors: storage.writeServeDoors,
      onChange: () => _netChanged(hosting),
    )..modelThinking = (kind: entry.model.thinking, levels: entry.model.thinkingLevels);
    try {
      await hosting.start((step) {
        if (identical(_hosting, hosting) && state.phase == ServePhase.starting) {
          state = state.copyWith(step: () => step);
        }
      });
    } on HostingFailure catch (f) {
      if (identical(_hosting, hosting)) {
        _hosting = null;
        gate.endSession();
        if (state.phase == ServePhase.starting) {
          state = state.copyWith(phase: ServePhase.idle, hosted: () => null, step: () => null, error: () => f.message);
        }
      }
      return;
    }
    if (!identical(_hosting, hosting) || stopped()) {
      // Stopped meanwhile: Stop closed it already, unless it started only after Stop had looked.
      if (identical(_hosting, hosting)) await _stopNet();
      return;
    }
    state = state.copyWith(step: () => null);
    _netChanged(hosting);
    try {
      for (var tries = 0; ; tries++) {
        try {
          await (backend as ServeControl).startServing(
            entry.file,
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
          if (tries >= 2 || state.phase != ServePhase.starting) rethrow;
          hosted = _withEnginePort(hosted, await EngineProcess.freePort());
          hosting.enginePort = hosted.enginePort;
          state = state.copyWith(hosted: () => _withEnginePort(state.hosted ?? hosted, hosted.enginePort));
        }
      }
      hosting.modelLoading = false;
      if (state.phase == ServePhase.starting) state = state.copyWith(phase: ServePhase.hosting);
    } on EngineStopped {
      // Stop hosting while it loaded is not a failure (the phase is idle already); anything else that stopped the
      // engine is said.
      if (state.phase == ServePhase.starting) {
        // The page first (closing the network side can take seconds), then the closing.
        state = state.copyWith(
          phase: ServePhase.idle,
          hosted: () => null,
          error: () => 'The model stopped loading: something else stopped the engine. Host it again.',
        );
        await _stopNet();
      }
    } on EngineFailure catch (e) {
      if (state.phase == ServePhase.starting) {
        state = state.copyWith(phase: ServePhase.idle, hosted: () => null, error: () => _words(e));
        await _stopNet();
      }
    } on Object catch (e) {
      // Anything else that went wrong while the engine started: never left loading with the network side open.
      if (state.phase == ServePhase.starting) {
        state = state.copyWith(
          phase: ServePhase.idle,
          hosted: () => null,
          error: () =>
              'Hosting stopped while the model was loading, because of an unexpected error: $e. Host it again.',
        );
        await _stopNet();
      }
    }
  }

  Future<void> stop() async {
    final backend = ref.read(backendProvider);
    if (state.phase == ServePhase.idle || backend is! ServeControl) return;
    _attempts++;
    state = state.copyWith(phase: ServePhase.idle, hosted: () => null, error: () => null, step: () => null);
    await Future.wait([_stopNet(), (backend as ServeControl).stopServing()]);
  }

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
    if (hosting == null || !identical(_hosting, hosting) || state.phase == ServePhase.idle) return;
    state = state.copyWith(
      links: hosting.links,
      ipv6Link: hosting.ipv6Link,
      netStatus: () => hosting.status == null ? null : (text: hosting.status!, fine: hosting.statusFine),
    );
  }

  void _ended(EngineFailure ended) {
    if (state.phase != ServePhase.hosting) return;
    unawaited(_stopNet());
    state = state.copyWith(
      phase: ServePhase.idle,
      hosted: () => null,
      error: () => 'Hosting stopped. ${_words(ended)}',
    );
  }

  /// A failure in words for the Serve page: what happened, then the engine's last error line if it wrote one.
  static String _words(EngineFailure e) {
    final error = engineErrorLine(e.log);
    return error == null ? e.message : '${e.message} The engine said: $error';
  }
}

final serveProvider = NotifierProvider<ServeNotifier, ServeState>(ServeNotifier.new);

/// Who is using the hosted model and the new devices waiting for the host's answer.
/// [blocked]: the devices blocked now, as "key id|address", with until when.
typedef Guests = ({List<CallerView> callers, List<ApprovalView> approvals, Map<String, DateTime> blocked});

/// [Guests], live: it changes whenever someone starts, waits, finishes, or a new device asks.
class GuestsNotifier extends Notifier<Guests> {
  @override
  Guests build() {
    final gate = ref.watch(serveProvider.notifier).gate;
    Guests read() => (callers: gate.callers, approvals: gate.approvals, blocked: gate.blocked);
    gate.onChange = () => state = read();
    ref.onDispose(() => gate.onChange = null);
    return read();
  }
}

final guestsProvider = NotifierProvider<GuestsNotifier, Guests>(GuestsNotifier.new);

/// What the hosted model is doing now.
enum HostActivity { idle, reading, writing }

/// One slot of the engine, as GET /slots tells it: whether it is answering, the request it answers (or answered
/// last), the prompt tokens read so far and the tokens written so far for that request.
typedef SlotReading = ({int id, bool processing, int? task, int promptRead, int written});

/// GET /slots' answer as [SlotReading]s; null when it is not one.
List<SlotReading>? parseSlots(String body) {
  try {
    final json = jsonDecode(body);
    if (json is! List) return null;
    return [
      for (final slot in json.whereType<Map<String, dynamic>>())
        (
          id: (slot['id'] as num?)?.toInt() ?? 0,
          processing: slot['is_processing'] == true,
          task: (slot['id_task'] as num?)?.toInt(),
          promptRead: (slot['n_prompt_tokens_processed'] as num?)?.toInt() ?? 0,
          written: switch (slot['next_token']) {
            [final Map<String, dynamic> next, ...] => (next['n_decoded'] as num?)?.toInt() ?? 0,
            _ => 0,
          },
        ),
    ];
  } on FormatException {
    return null;
  } on TypeError {
    return null;
  }
}

/// GET /metrics' Prometheus text as name -> value, without the `llamacpp:` prefix (labelled lines are left out).
Map<String, double> parseMetrics(String body) => {
  for (final line in const LineSplitter().convert(body))
    if (RegExp(r'^llamacpp:([A-Za-z_]\w*) (\S+)$').firstMatch(line.trim()) case final m?)
      m[1]!: ?double.tryParse(m[2]!),
};

/// The hosting screen's numbers: what the model does now, its speed, and the totals since hosting started.
class HostStats {
  const HostStats({
    this.activity = HostActivity.idle,
    this.speed,
    this.requests = 0,
    this.generated = 0,
    this.promptRead = 0,
    this.slots = const {},
    this.at,
  });

  final HostActivity activity;

  /// Tokens per second now: the writing speed while writing, the prompt speed while reading; null when not known.
  final double? speed;

  /// Since hosting started: requests answered or being answered, tokens written, prompt tokens read (cached ones
  /// left out).
  final int requests;
  final int generated;
  final int promptRead;

  /// Each slot as last read, and when: the next reading's speed and new requests are counted from them.
  final Map<int, SlotReading> slots;
  final DateTime? at;

  /// The stats after reading [slots] (null: the engine did not answer in time) and [metrics] (null: same) at [now].
  HostStats next(List<SlotReading>? slots, Map<String, double>? metrics, DateTime now) {
    // The engine answers between two steps of its work; a prompt read in one long step keeps it from answering
    // until the step ends, so no answer while it was idle or reading means it is reading.
    if (slots == null) {
      return HostStats(
        activity: activity == HostActivity.writing ? activity : HostActivity.reading,
        speed: speed,
        requests: requests,
        generated: generated,
        promptRead: promptRead,
        slots: this.slots,
        at: at,
      );
    }
    final seconds = at == null ? 0.0 : now.difference(at!).inMicroseconds / 1e6;
    var newRequests = 0, read = 0, written = 0, liveWritten = 0;
    var doingNow = HostActivity.idle;
    for (final slot in slots) {
      final before = this.slots[slot.id];
      final same = before != null && before.task == slot.task;
      // shortcut: two requests that both start and end between two readings count as one; fine at one reading a second.
      if (slot.task != null && !same) newRequests++;
      if (!slot.processing) continue;
      liveWritten += slot.written;
      read += slot.promptRead - (same ? before.promptRead : 0);
      written += slot.written - (same ? before.written : 0);
      final doing = slot.written > 0 ? HostActivity.writing : HostActivity.reading;
      if (doing.index > doingNow.index) doingNow = doing;
    }
    final done = doingNow == HostActivity.writing ? written : read;
    final double? speedNow = doingNow == HostActivity.idle
        ? null
        : seconds > 0 && done > 0
        ? done / seconds
        // Nothing new since the last reading (one long step): the last speed of the same kind stays.
        : (doingNow == activity ? speed : null);
    // The engine adds a reply's tokens to its total when the reply ends; until then they are counted from the slot.
    final generatedNow = metrics == null ? generated : (metrics['tokens_predicted_total'] ?? 0).round() + liveWritten;
    final promptNow = metrics == null ? promptRead : (metrics['prompt_tokens_total'] ?? 0).round();
    return HostStats(
      activity: doingNow,
      speed: speedNow,
      requests: requests + newRequests,
      generated: max(generated, generatedNow),
      promptRead: max(promptRead, promptNow),
      slots: {for (final slot in slots) slot.id: slot},
      at: now,
    );
  }
}

/// Reads one page of the hosting engine with its key; the body, or null when it did not answer (in time) or refused.
typedef HostFetch = Future<String?> Function(Uri uri, String apiKey);

final hostFetchProvider = Provider<HostFetch>((ref) => _fetch);

Future<String?> _fetch(Uri uri, String apiKey) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 1);
  try {
    final request = await client.getUrl(uri);
    request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $apiKey');
    final response = await request.close().timeout(const Duration(seconds: 2));
    final body = await response.transform(utf8.decoder).join().timeout(const Duration(seconds: 2));
    return response.statusCode == 200 ? body : null;
  } on Exception {
    return null;
  } finally {
    client.close(force: true);
  }
}

/// The hosting screen's numbers, read from the engine about once a second while a model is hosted (GET /slots and
/// GET /metrics; every page but /health needs the key).
class HostStatsNotifier extends Notifier<HostStats> {
  @override
  HostStats build() {
    // Read only once the model is loaded (the engine does not answer while it loads).
    // The engine's port and key only: a new key for other devices does not start the totals again.
    final hosted = ref.watch(
      serveProvider.select(
        (s) => s.hosting ? (enginePort: s.hosted!.enginePort, engineKey: s.hosted!.engineKey) : null,
      ),
    );
    if (hosted == null) return const HostStats();
    final fetch = ref.read(hostFetchProvider);
    Uri page(String path) => Uri(scheme: 'http', host: '127.0.0.1', port: hosted.enginePort, path: path);
    var live = true, busy = false;
    Future<void> read() async {
      if (busy) return;
      busy = true;
      try {
        // Metrics first: a reply that ends between the two readings is then counted late, never twice.
        final metrics = await fetch(page('/metrics'), hosted.engineKey);
        final slots = await fetch(page('/slots'), hosted.engineKey);
        if (live) {
          state = state.next(
            slots == null ? null : parseSlots(slots),
            metrics == null ? null : parseMetrics(metrics),
            DateTime.now(),
          );
        }
      } finally {
        busy = false;
      }
    }

    final timer = Timer.periodic(const Duration(seconds: 1), (_) => read());
    ref.onDispose(() {
      live = false;
      timer.cancel();
    });
    unawaited(read());
    return const HostStats();
  }
}

final hostStatsProvider = NotifierProvider<HostStatsNotifier, HostStats>(HostStatsNotifier.new);
