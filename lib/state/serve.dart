import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../backend/backend.dart';
import '../serve_net/gate.dart';
import '../serve_net/hosting.dart';
import '../serve_net/serve_session.dart';
import 'benchmark.dart';
import 'chats.dart';
import 'engine_setup.dart';
import 'profiles.dart';
import 'providers.dart';
import 'sharing.dart';
import 'tuning_runs.dart';

export '../serve_net/gate.dart' show generateApiKey, validApiKey;
export '../serve_net/serve_session.dart';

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

  /// This state with [p]'s hosting progress.
  ServeState withProgress(ServeProgress p) => copyWith(
    phase: p.phase,
    hosted: () => p.hosted,
    error: () => p.error,
    step: () => p.step,
    links: p.links,
    ipv6Link: p.ipv6Link,
    netStatus: () => p.netStatus,
  );
}

/// Hosting a downloaded model for other programs on this computer, on the home network or on the internet, and the
/// setup remembered for it (the hosting itself is [ServeSession]'s, shared with the command-line program).
class ServeNotifier extends Notifier<ServeState> {
  late final _session = ServeSession(storage: ref.read(storageProvider), net: ref.read(serveNetProvider));

  /// The keys, the queue and who is using the model, for every hosting in a row (a day's limits keep counting).
  ServeGate get gate => _session.gate;

  /// The user typed in the Internet port box: the port is theirs, and a free one is no longer looked for.
  var _portChosen = false;

  @override
  ServeState build() {
    final (:setup, made: _, :reset) = ServeSetup.load(ref.read(storageProvider));
    _portChosen = setup.internetPortChosen;
    ref.onDispose(_session.dispose);
    _session.closeLeftovers();
    _session.onChange = () => state = state.withProgress(_session.progress);
    gate.setKeys(setup.keys);
    return ServeState(
      port: setup.port,
      keys: setup.keys,
      reach: setup.reach,
      connection: setup.connection,
      internetPort: setup.internetPort,
      notice: reset ? serveSetupResetNotice : null,
    );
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
  void addKey() => _setKeys(ServeSetup.withNewKey(state.keys));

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
  void openPage() {
    if (!state.busy) _session.setError(null);
    state = state.copyWith(open: true);
  }

  /// Back to the app; not while a model is loading or hosted.
  void closePage() {
    if (state.busy) return;
    _session.setError(null);
    state = state.copyWith(open: false);
  }

  void _save() => ServeSetup(
    port: state.port,
    keys: state.keys,
    reach: state.reach,
    connection: state.connection,
    internetPort: state.internetPort,
    internetPortChosen: _portChosen,
  ).save(ref.read(storageProvider));

  /// Stops the engine that is running, loads [entry]'s model with [contextLength] and starts answering other programs.
  Future<void> host(CatalogEntry entry, int contextLength) async {
    final backend = ref.read(backendProvider);
    if (state.phase != ServePhase.idle || backend is! ServeControl) return;
    if (ref.read(chatsProvider).replyingId != null || ref.read(benchmarkProvider).running) {
      _session.setError('A reply or a benchmark is running. Wait for it or stop it first.');
      return;
    }
    if (ref.read(settingUpProvider)) {
      _session.setError('You can host once the setup is finished.');
      return;
    }
    if (ref.read(tuningRunsProvider).tuning != null) {
      _session.setError('The PC is being measured for a model (tuning). Host once that finishes.');
      return;
    }
    if (ref.read(tuningRunsProvider).preparing != null) {
      await ref.read(chatsProvider.notifier).endOpenings();
      if (!ref.mounted || state.phase != ServePhase.idle) return;
    }
    final reach = state.reach;
    final port = reach == ServeReach.internet ? state.internetPort : state.port;
    if (portRefused(reach, port) case final refused?) {
      _session.setError(refused);
      return;
    }
    await _session.host(
      backend as ServeControl,
      model: entry.model,
      file: entry.file,
      run: ref.read(profilesProvider.notifier).runFor(entry.file, contextLength),
      reach: reach,
      connection: state.connection,
      port: port,
    );
    if (ref.mounted && state.hosted != null) SharingWatch.current?.hosted(entry.file.id);
  }

  Future<void> stop() async {
    final backend = ref.read(backendProvider);
    if (state.phase == ServePhase.idle || backend is! ServeControl) return;
    await _session.stop(backend as ServeControl);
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
