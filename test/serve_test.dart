// Serve: hosting a model for other programs, the remembered port and key, the Serve page, and chats and benchmarks
// paused while a model is loading or hosted.
// Run: flutter test test/serve_test.dart
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart' hide EnginePhase;
import 'package:runmyai/backend/backend.dart';
import 'package:runmyai/backend/engine_backend.dart';
import 'package:runmyai/benchmark/metrics.dart';
import 'package:runmyai/data/chat_store.dart';
import 'package:runmyai/data/models.dart';
import 'package:runmyai/data/storage.dart';
import 'package:runmyai/engine/engine_process.dart';
import 'package:runmyai/serve_net/gate.dart';
import 'package:runmyai/serve_net/hosting.dart';
import 'package:runmyai/serve_net/router_doors.dart';
import 'package:runmyai/state/benchmark.dart';
import 'package:runmyai/state/chats.dart';
import 'package:runmyai/theme.dart';
import 'package:runmyai/ui/buttons.dart';
import 'package:runmyai/ui/serve_panel.dart';
import 'package:runmyai/ui/shell.dart';
import 'package:runmyai/ui/sidebar.dart';
import 'package:runmyai/ui/title_bar.dart';
import 'package:runmyai/ui/welcome.dart';
import 'package:runmyai/state/providers.dart';
import 'package:runmyai/state/serve.dart';
import 'package:runmyai/state/today.dart';
import 'package:runmyai/state/tuning_runs.dart';
import 'package:runmyai/system/watch.dart';

import 'fake_harness_client.dart';
import 'serve_net/fake_net.dart';

/// Answers chats with a reply that never ends, and hosts without an engine.
class _Backend implements Backend, ServeControl, EngineControl {
  final asked = <String>[];
  final started = <({String model, int context, int port, String alias, String key})>[];
  final saved = <bool>[];

  /// While set, a start answers on its port like the engine does: 200 with the key it was sent, as JSON.
  var answer = false;
  HttpServer? engine;
  final engineStarts = <String>[];
  var stops = 0;

  /// What the next start does instead of working.
  Object? failWith;

  /// While set, a start waits for it (the model is loading).
  Completer<void>? hold;
  void Function(EngineFailure)? ended;

  @override
  Future<void> startEngine(ModelFile file, EngineRun run, {bool restart = false}) async => engineStarts.add(file.id);
  @override
  Future<void> stopEngine() async {}
  @override
  Future<void> eraseChatState(String chatId) async {}
  @override
  Future<void> setPinnedChats(List<String> chatIds) async {}
  @override
  Future<String?> reportedVersion() async => null;
  @override
  Watchable<EngineState> get engineState => Watch(const EngineState(EnginePhase.stopped));
  @override
  List<String> get logLines => const [];
  @override
  Changes get logChanged => Signal();

  @override
  Stream<ReplyEvent> reply({
    required String chatId,
    required ModelFile model,
    required List<ChatMessage> messages,
    required EngineRun run,
    bool thinking = false,
    String? effort,
    int? maxTokens,
  }) =>
      throw StateError('the direct engine reply path must not be used');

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
    if (hold case final Completer<void> h) await h.future;
    if (failWith case final Object e) throw e;
    started.add((model: file.id, context: run.contextLength, port: port, alias: alias, key: apiKey));
    saved.add(saveStates);
    ended = onEnded;
    if (answer) {
      engine = await HttpServer.bind(InternetAddress.loopbackIPv4, port);
      engine!.listen((r) {
        r.response.write('{"engine saw":"${r.headers.value('authorization')}"}');
        r.response.close();
      });
    }
  }

  @override
  Future<void> stopServing() async {
    stops++;
    await engine?.close(force: true);
    engine = null;
  }

  @override
  Map<int, String> autoCommands(ModelFile file) => const {defaultContextLength: '-c $defaultContextLength'};
  @override
  int maxContext(ModelFile file) => defaultContextLength;
  @override
  Future<List<CatalogModel>> loadCatalog() async => const [];
  @override
  Stream<double> download(ModelFile file) => const Stream.empty();
  @override
  Future<void> deleteDownload(ModelFile file) async {}
}

void main() {
  const file = ModelFile(id: 'm/f', quantization: 'q', sizeBytes: 1);
  const model = CatalogModel(
    id: 'm',
    name: 'Ling 3.0 Flash',
    lab: 'L',
    madeBy: '',
    country: '',
    released: '',
    type: '',
    input: '',
    output: '',
    maxContext: '',
    parameters: '1B',
    activeParameters: '1B',
    files: [file],
  );
  const entry = (model: model, file: file);
  late Directory dir;
  late ChatStore store;
  late _Backend backend;
  late FakeHarnessClient client;
  late ProviderContainer container;
  late FakeDoors doors;
  late FakeNet fakeNet;
  late int thisPcPort;
  Future<void> settle() => Future<void>.delayed(const Duration(milliseconds: 20));

  /// Real loopback http for this test, also for the front door's own calls to the engine: the widget tests' binding
  /// answers every HttpClient with 400.
  void realHttp() {
    final overrides = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = overrides);
  }

  /// One call on this PC with [key]: the status and the body (after [realHttp]).
  Future<(int, String)> call(int port, String key, {String path = '/v1/models'}) async {
    final client = HttpClient();
    try {
      final req = await client.getUrl(Uri.parse('http://127.0.0.1:$port$path'));
      req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $key');
      final res = await req.close();
      return (res.statusCode, await res.transform(const SystemEncoding().decoder).join());
    } finally {
      client.close(force: true);
    }
  }

  ProviderContainer open() => ProviderContainer(
    overrides: [
      storageProvider.overrideWithValue(Storage(dir)),
      chatStoreProvider.overrideWithValue(store),
      backendProvider.overrideWithValue(backend),
      harnessChatClientProvider.overrideWithValue(client),
      foldersProvider.overrideWith(() => FakeFolders(dir.path)),
      serveNetProvider.overrideWithValue(fakeNet.net),
    ],
  );
  ServeNotifier serve() => container.read(serveProvider.notifier);
  ServeState state() => container.read(serveProvider);

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('runmyai-serve-');
    store = await ChatStore.open(dir);
    backend = _Backend();
    client = FakeHarnessClient();
    doors = FakeDoors();
    fakeNet = FakeNet(doors, null);
    container = open();
    // This PC's front door really listens: on a free port, not on 8080.
    thisPcPort = await freePort();
    container.read(serveProvider.notifier).setPort(thisPcPort);
    await settle();
  });

  tearDown(() async {
    container.dispose();
    await store.close();
    dir.deleteSync(recursive: true);
  });

  test('the model name is a plain word', () {
    expect(serveAlias(model), 'ling-3.0-flash');
  });

  test('This PC: the front door on 127.0.0.1 at the chosen port, the engine behind it on its own port and key; '
      'Stop ends both', () async {
    realHttp();
    backend.answer = true;
    final hosting = serve().host(entry, 65536);
    expect(state().phase, ServePhase.starting);
    await hosting;
    expect(state().phase, ServePhase.hosting);
    final hosted = state().hosted!;
    expect(
      (hosted.modelId, hosted.alias, hosted.port, hosted.contextLength, hosted.reach),
      ('m/f', 'ling-3.0-flash', thisPcPort, 65536, ServeReach.thisPc),
    );
    expect(hosted.enginePort, isNot(thisPcPort));
    expect(backend.started.single, (
      model: 'm/f',
      context: 65536,
      port: hosted.enginePort,
      alias: 'ling-3.0-flash',
      key: hosted.engineKey,
    ));
    final key = state().keys.single.key;
    expect(hosted.engineKey, isNot(key), reason: 'the engine has a key of its own');
    expect(backend.saved.single, isTrue, reason: "this PC's own chats keep their saved states");
    expect(state().links, ['http://127.0.0.1:$thisPcPort/v1']);
    expect(await call(thisPcPort, key), (200, '{"engine saw":"Bearer ${hosted.engineKey}"}'));
    expect(state().netStatus, isNull);

    await serve().stop();
    expect(state().phase, ServePhase.idle);
    expect(state().hosted, isNull);
    expect(backend.stops, 1);
    await (await ServerSocket.bind(InternetAddress.loopbackIPv4, thisPcPort)).close();
  });

  test('the first key is named Main, made at once and kept; a generated key is a valid strong one', () async {
    final first = state().keys.single;
    expect(
      (first.name, first.on, first.priority, first.newDevices, first.hasLimits),
      ('Main', true, KeyPriority.normal, NewDevices.allow, false),
    );
    final again = open();
    addTearDown(again.dispose);
    expect(again.read(serveProvider).keys.single.toJson(), first.toJson());

    final key = generateApiKey();
    expect(key, hasLength(32));
    expect(key, matches(RegExp(r'^[A-Za-z0-9_-]{32}$')));
    expect(validApiKey(key), isTrue);
    expect(generateApiKey(), isNot(key));
    for (final bad in ['', 'a b', 'a,b', 'a"b', 'ключ']) {
      expect(validApiKey(bad), isFalse, reason: bad);
    }
  });

  test('a setup saved with the single key of before keeps it as the key named Main', () {
    Storage(dir).writeServeSetup({'port': 9191, 'apiKey': 'old-key_1', 'reach': 'network'});
    final again = open();
    addTearDown(again.dispose);
    final s = again.read(serveProvider);
    expect((s.port, s.reach), (9191, ServeReach.network));
    expect(
      (s.keys.single.name, s.keys.single.key, s.keys.single.on, s.keys.single.hasLimits),
      ('Main', 'old-key_1', true, false),
    );
    final saved = Storage(dir).readServeSetup()!;
    expect(saved.containsKey('apiKey'), isFalse);
    expect((saved['keys']! as List).single, s.keys.single.toJson());

    // An old key that could not be one, or none: a new one.
    Storage(dir).writeServeSetup({'apiKey': ''});
    final third = open();
    addTearDown(third.dispose);
    final made = third.read(serveProvider).keys.single;
    expect(made.name, 'Main');
    expect(validApiKey(made.key), isTrue);
  });

  test('the key reaches the engine in its environment, not on its command line', () {
    final setup = EngineBackend.serveSetup(alias: 'ling', apiKey: 's3cret', environment: const {'A': '1'});
    expect(setup.environment, {'A': '1', 'LLAMA_API_KEY': 's3cret'});
    expect(setup.arguments, ['--alias', 'ling', '--metrics', '-np', '1']);
    // For other devices: one chat's state in memory, none of the users before kept in RAM.
    expect(EngineBackend.serveSetup(alias: 'ling', apiKey: 'k', saveStates: false).arguments, [
      '--alias', 'ling', '--metrics', '-np', '1', '--cache-ram', '0', //
    ]);
    expect(setup.arguments.join(' '), isNot(contains('s3cret')));
  });

  test('/slots and /metrics become the status, the speed and the totals', () {
    String slots({required bool processing, int? task, int prompt = 0, int decoded = 0}) =>
        '[{"id":0,"n_ctx":65536,"speculative":false,"is_processing":$processing'
        '${task == null ? '' : ',"id_task":$task,"n_prompt_tokens":${prompt + 10},"n_prompt_tokens_processed":$prompt,'
                  '"n_prompt_tokens_cache":0,"params":{},"next_token":[{"has_next_token":true,"has_new_line":false,'
                  '"n_remain":-1,"n_decoded":$decoded}]'}}]';
    String metrics({int prompt = 0, int predicted = 0}) =>
        '# HELP llamacpp:prompt_tokens_total Number of prompt tokens processed\n'
        '# TYPE llamacpp:prompt_tokens_total counter\n'
        'llamacpp:prompt_tokens_total $prompt\n'
        'llamacpp:tokens_predicted_total $predicted\n'
        'llamacpp:predicted_tokens_seconds 0\n'
        'llamacpp:spec_decode_num_accepted_tokens_per_pos_total{position="0"} 3\n';

    expect(parseMetrics(metrics(prompt: 120, predicted: 7)), {
      'prompt_tokens_total': 120,
      'tokens_predicted_total': 7,
      'predicted_tokens_seconds': 0,
    });
    expect(parseSlots('not json'), isNull);
    expect(parseSlots(slots(processing: false)), [(id: 0, processing: false, task: null, promptRead: 0, written: 0)]);

    final t0 = DateTime(2026);
    DateTime at(int ms) => t0.add(Duration(milliseconds: ms));
    var s = const HostStats().next(parseSlots(slots(processing: false)), parseMetrics(metrics()), t0);
    expect((s.activity, s.speed, s.requests, s.generated, s.promptRead), (HostActivity.idle, null, 0, 0, 0));

    // A request arrives: its prompt is read.
    s = s.next(parseSlots(slots(processing: true, task: 5, prompt: 400)), parseMetrics(metrics(prompt: 400)), at(1000));
    expect((s.activity, s.speed, s.requests, s.promptRead), (HostActivity.reading, 400.0, 1, 400));

    // A long prompt step: the engine does not answer; it is still reading and the speed stays.
    s = s.next(null, null, at(3000));
    expect((s.activity, s.speed, s.requests), (HostActivity.reading, 400.0, 1));

    // Writing: the speed is the tokens written since the last answer, the reply's tokens count before it ends.
    s = s.next(
      parseSlots(slots(processing: true, task: 5, prompt: 800, decoded: 20)),
      parseMetrics(metrics(prompt: 800)),
      at(4000),
    );
    expect((s.activity, s.requests, s.generated, s.promptRead), (HostActivity.writing, 1, 20, 800));
    s = s.next(
      parseSlots(slots(processing: true, task: 5, prompt: 800, decoded: 50)),
      parseMetrics(metrics(prompt: 800)),
      at(5000),
    );
    expect((s.activity, s.speed, s.generated), (HostActivity.writing, 30.0, 50));

    // It ends: the engine's own total has the reply now; nothing is counted twice and the count never goes down.
    s = s.next(
      parseSlots(slots(processing: false, task: 5)),
      parseMetrics(metrics(prompt: 800, predicted: 60)),
      at(6000),
    );
    expect((s.activity, s.speed, s.requests, s.generated), (HostActivity.idle, null, 1, 60));

    // A second request is counted once.
    s = s.next(
      parseSlots(slots(processing: true, task: 9, prompt: 5)),
      parseMetrics(metrics(prompt: 805, predicted: 60)),
      at(7000),
    );
    s = s.next(
      parseSlots(slots(processing: false, task: 9)),
      parseMetrics(metrics(prompt: 805, predicted: 70)),
      at(8000),
    );
    expect((s.requests, s.generated, s.promptRead), (2, 70, 805));
  });

  test('the numbers are read with the key about once a second, only while hosting', () async {
    final asked = <(String, String)>[];
    final reading = ProviderContainer(
      overrides: [
        storageProvider.overrideWithValue(Storage(dir)),
        chatStoreProvider.overrideWithValue(store),
        backendProvider.overrideWithValue(backend),
        hostFetchProvider.overrideWithValue((uri, key) async {
          asked.add((uri.path, key));
          return uri.path == '/slots'
              ? '[{"id":0,"is_processing":true,"id_task":3,"n_prompt_tokens_processed":12,'
                    '"next_token":[{"n_decoded":0}]}]'
              : 'llamacpp:prompt_tokens_total 12\n';
        }),
      ],
    );
    addTearDown(reading.dispose);
    reading.listen(hostStatsProvider, (_, _) {});
    await settle();
    expect(asked, isEmpty, reason: 'nothing is hosted');

    await reading.read(serveProvider.notifier).host(entry, 65536);
    final engineKey = reading.read(serveProvider).hosted!.engineKey;
    await Future<void>.delayed(const Duration(milliseconds: 1300));
    expect(asked.length, inInclusiveRange(4, 6));
    expect(asked.toSet(), {('/metrics', engineKey), ('/slots', engineKey)});
    final stats = reading.read(hostStatsProvider);
    expect((stats.activity, stats.requests, stats.promptRead), (HostActivity.reading, 1, 12));

    await reading.read(serveProvider.notifier).stop();
    await settle();
    final before = asked.length;
    await Future<void>.delayed(const Duration(milliseconds: 1300));
    expect(asked.length, before);
    expect(reading.read(hostStatsProvider).requests, 0);
  });

  test('the port and the keys are remembered; the last key cannot be deleted', () async {
    serve()
      ..setPort(9191)
      ..addKey();
    final second = state().keys[1];
    expect(second.name, 'Key 2');
    serve().editKey(
      second.id,
      (k) => k.copyWith(
        name: 'Ana',
        on: false,
        priority: KeyPriority.high,
        newDevices: NewDevices.ask,
        perHour: () => 100,
        tokensPerDay: () => 500000,
        waiting: () => 2,
        longestReply: () => 1000,
        allowed: ['10.0.0.2'],
      ),
    );
    final again = open();
    addTearDown(again.dispose);
    expect(again.read(serveProvider).port, 9191);
    expect([for (final k in again.read(serveProvider).keys) k.toJson()], [for (final k in state().keys) k.toJson()]);
    // A port that is not one is not taken.
    again.read(serveProvider.notifier).setPort(70000);
    expect(again.read(serveProvider).port, 9191);

    final first = state().keys.first;
    serve().deleteKey(first.id);
    expect(state().keys.map((k) => k.name), ['Ana']);
    serve().deleteKey(state().keys.single.id);
    expect(state().keys.map((k) => k.name), ['Ana'], reason: 'one key always stays');
  });

  test(
    'several keys while hosting: each works; one switched off or replaced stops at once, a new one works at once',
    () async {
      realHttp();
      backend.answer = true;
      await serve().host(entry, 65536);
      serve().addKey();
      final [main, second] = state().keys;
      expect((await call(thisPcPort, main.key)).$1, 200);
      expect((await call(thisPcPort, second.key)).$1, 200);
      serve().editKey(second.id, (k) => k.copyWith(on: false));
      final (status, body) = await call(thisPcPort, second.key);
      expect(status, 401);
      expect(body, contains('This key is switched off by the host.'));
      expect((await call(thisPcPort, main.key)).$1, 200, reason: 'the others go on');
      serve().editKey(second.id, (k) => k.copyWith(on: true));
      serve().newKey(second.id);
      final replaced = state().keys[1].key;
      expect(replaced, isNot(second.key));
      expect(Storage(dir).readServeSetup()!['keys'], [for (final k in state().keys) k.toJson()], reason: 'remembered');
      expect((await call(thisPcPort, replaced)).$1, 200);
      expect((await call(thisPcPort, second.key)).$1, 401, reason: 'the old one stops at once');
      await settle();
      expect(container.read(guestsProvider).callers.map((c) => (c.address, c.keyId, c.requestsToday)), [
        ('127.0.0.1', second.id, 0),
        ('127.0.0.1', main.id, 0),
      ], reason: 'GET /v1/models does not use the model');
      await serve().stop();
    },
  );

  test("a new device asks the host when its key says Ask me; Allow is kept with the key; the list shows who's "
      'using it', () async {
    realHttp();
    backend.answer = true;
    await serve().host(entry, 65536);
    final main = state().keys.single;
    serve().editKey(main.id, (k) => k.copyWith(newDevices: NewDevices.ask));
    final guests = container.listen(guestsProvider, (_, _) {});
    addTearDown(guests.close);
    final asked = call(thisPcPort, main.key);
    for (var i = 0; guests.read().approvals.isEmpty; i++) {
      if (i > 100) fail('no card');
      await settle();
    }
    final device = guests.read().approvals.single;
    expect((device.keyId, device.address), (main.id, '127.0.0.1'));
    expect(guests.read().callers.single.address, '127.0.0.1', reason: 'listed from the moment it connects');
    serve().decide(device, ApprovalChoice.allow);
    expect((await asked).$1, 200);
    expect(state().keys.single.allowed, ['127.0.0.1']);
    expect(Storage(dir).readServeSetup()!['keys'], [state().keys.single.toJson()]);
    expect(guests.read().approvals, isEmpty);
    serve().forgetDevice(main.id, '127.0.0.1');
    expect(state().keys.single.allowed, isEmpty);
    await serve().stop();
    expect(guests.read().callers, isEmpty, reason: 'a new list for the next hosting');
  });

  test('chatting is paused while hosting and works again after Stop', () async {
    final chats = container.read(chatsProvider.notifier);
    await serve().host(entry, 65536);
    chats.send('hello', file);
    await settle();
    expect(client.promptTexts, isEmpty);
    expect(container.read(chatsProvider).replyingId, isNull);

    await serve().stop();
    chats.send('hello', file);
    await settle();
    expect(client.promptTexts, ['hello']);
  });

  test('hosting does not start while a reply is being written', () async {
    container.read(chatsProvider.notifier).send('hello', file);
    await settle();
    await serve().host(entry, 65536);
    expect(state().phase, ServePhase.idle);
    expect(state().error, isNotNull);
    expect(backend.started, isEmpty);
  });

  test(
    'a port another program uses is said plainly and another can be tried; the engine\'s own port is tried again',
    () async {
      final taken = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(taken.close);
      serve().setPort(taken.port);
      await serve().host(entry, 65536);
      expect(state().phase, ServePhase.idle);
      expect(state().error, 'Another program on this PC already uses port ${taken.port}. Pick another port.');
      expect(backend.started, isEmpty, reason: 'no model loaded for nothing');

      serve().setPort(thisPcPort);
      backend.failWith = PortInUse(8080);
      await serve().host(entry, 65536);
      expect(state().phase, ServePhase.idle);
      expect(state().error, contains('Port 8080 is already in use'));

      backend.failWith = null;
      await serve().host(entry, 65536);
      expect(state().phase, ServePhase.hosting);
      expect(state().error, isNull);
    },
  );

  test('an engine that fails to start shows its last error line', () async {
    backend.failWith = const EngineFailure(
      'The engine stopped while loading the model.',
      log: ['loading', 'error: out of memory', ''],
    );
    await serve().host(entry, 65536);
    expect(state().phase, ServePhase.idle);
    expect(state().error, contains('error: out of memory'));
  });

  test(
    'an engine that ends on its own turns hosting off and says why, never an ordinary log line as the reason',
    () async {
      await serve().host(entry, 65536);
      const elastic = 'llama_moe_stream: elastic RAM keep-free short by 531 MiB at 259.830 s: covered';
      backend.ended!(const EngineFailure('The engine ran out of memory and stopped.', log: [elastic]));
      expect(state().phase, ServePhase.idle);
      expect(state().error, 'Hosting stopped. The engine ran out of memory and stopped.');
      await serve().host(entry, 65536);
      backend.ended!(
        const EngineFailure('The engine crashed and stopped.', log: ['GGML_ASSERT(n > 0) failed', 'abort']),
      );
      expect(state().error, 'Hosting stopped. The engine crashed and stopped. The engine said: abort');
      final chats = container.read(chatsProvider.notifier);
      chats.send('hello', file);
      await settle();
      expect(client.promptTexts, ['hello']);
    },
  );

  test('Stop while the model loads ends it quietly', () async {
    backend.failWith = const EngineStopped();
    final hosting = serve().host(entry, 65536);
    await serve().stop();
    await hosting;
    expect(state().phase, ServePhase.idle);
    expect(state().error, isNull);
  });

  test('any other error while the engine starts ends in idle with its cause, and the network side is closed', () async {
    realHttp();
    backend.failWith = StateError('the engine folder is gone');
    await serve().host(entry, 65536);
    expect(state().phase, ServePhase.idle);
    expect(state().hosted, isNull);
    expect(
      state().error,
      'Hosting stopped while the model was loading, because of an unexpected error: Bad state: the engine folder is '
      'gone. Host it again.',
    );
    await settle();
    await (await ServerSocket.bind(InternetAddress.loopbackIPv4, thisPcPort)).close();
  });

  test('hosting does not start while a model is being tuned', () async {
    final tuning = ProviderContainer(
      overrides: [
        storageProvider.overrideWithValue(Storage(dir)),
        chatStoreProvider.overrideWithValue(store),
        backendProvider.overrideWithValue(backend),
        serveNetProvider.overrideWithValue(fakeNet.net),
        tuningRunsProvider.overrideWith(_Tuning.new),
      ],
    );
    addTearDown(tuning.dispose);
    await tuning.read(serveProvider.notifier).host(entry, 65536);
    expect(tuning.read(serveProvider).phase, ServePhase.idle);
    expect(tuning.read(serveProvider).error, 'The PC is being measured for a model (tuning). Host once that finishes.');
    expect(backend.started, isEmpty);
  });

  test('a damaged serve.json never stops the app: kept as serve.json.bad, a fresh setup, and one line says so; other '
      'settings files that do not read count as none', () async {
    for (final damaged in [
      utf8.encode('{"port": 9191, "ke'), // cut off
      utf8.encode('[1, 2, 3]'), // not an object
      [0x7b, 0x22, 0xff, 0xfe, 0x22, 0x3a, 0x31, 0x7d], // not UTF-8
    ]) {
      File('${dir.path}/serve.json').writeAsBytesSync(damaged);
      final again = open();
      addTearDown(again.dispose);
      final setup = again.read(serveProvider);
      expect(setup.notice, serveSetupResetNotice);
      expect(setup.keys, hasLength(1));
      expect(File('${dir.path}/serve.json.bad').readAsBytesSync(), damaged);
      expect(Storage(dir).readServeSetup()!['keys'], isA<List<Object?>>(), reason: 'a fresh one is saved');
    }
    expect(
      serveSetupResetNotice,
      "The hosting settings couldn't be read, so they were reset (with a new key). The old file is kept as "
      "serve.json.bad in the app's data folder.",
    );
    expect(state().notice, isNull, reason: 'a setup that reads says nothing');
    for (final name in ['settings.json', 'window.json', 'library.json', 'drafts.json']) {
      File('${dir.path}/$name').writeAsStringSync('[1]');
    }
    File('${dir.path}/folds.json').writeAsBytesSync([0xff, 0xfe]);
    final storage = Storage(dir);
    expect(storage.readPrefs().theme, 'system');
    expect(storage.readWindow(), isNull);
    expect(storage.readLibrary().downloaded, isEmpty);
    expect(storage.readDrafts(), isEmpty);
    expect(storage.readFolds(), isEmpty);
  });

  test('a load that something else stops goes back to idle and says so', () async {
    backend.failWith = const EngineStopped();
    await serve().host(entry, 65536);
    expect(state().phase, ServePhase.idle);
    expect(state().hosted, isNull);
    expect(state().error, contains('something else stopped the engine'));
  });

  test('no chat, benchmark or second Host starts while a hosted model is loading', () async {
    final loaded = backend.hold = Completer<void>();
    final hosting = serve().host(entry, 65536);
    await settle();
    expect(state().phase, ServePhase.starting);
    expect(state().busy, isTrue);

    container.read(chatsProvider.notifier).send('hello', file);
    await container.read(benchmarkProvider.notifier).start(file, model.name, 65536);
    await serve().host(entry, 65536);
    await settle();
    expect(client.promptTexts, isEmpty);
    expect(container.read(benchmarkProvider).running, isFalse);
    expect(backend.engineStarts, isEmpty);

    loaded.complete();
    await hosting;
    expect(state().phase, ServePhase.hosting);
    expect(backend.started, hasLength(1));
  });

  test('Back is refused while a model is loading or hosted', () async {
    serve().openPage();
    expect(state().pageShown, isTrue);
    serve().closePage();
    expect(state().pageShown, isFalse);

    serve().openPage();
    await serve().host(entry, 65536);
    serve().closePage();
    expect(state().pageShown, isTrue);
    await serve().stop();
    expect(state().pageShown, isTrue, reason: 'the setup shows again');
    serve().closePage();
    expect(state().pageShown, isFalse);
  });

  test('who can connect, the connection and the internet port are remembered', () async {
    serve()
      ..setReach(ServeReach.network)
      ..setConnection(ServeConnection.ipv6)
      ..setInternetPort(8443);
    final again = open();
    addTearDown(again.dispose);
    expect(again.read(serveProvider).reach, ServeReach.network);
    expect(again.read(serveProvider).connection, ServeConnection.ipv6);
    expect(again.read(serveProvider).internetPort, 8443);
    expect(state().port, thisPcPort, reason: "This PC's and Your network's port is apart");
  });

  test('Manual: the router is not asked for a free door; the port stays as typed', () async {
    serve()
      ..setConnection(ServeConnection.manual)
      ..setInternetPort(9443);
    doors.free = 4443;
    serve().setReach(ServeReach.internet);
    await settle();
    expect(state().internetPort, 9443);
  });

  test('the free outside door is looked for from 443 each time; an emptied port box looks for one again', () async {
    serve().setInternetPort(8443);
    doors.free = 443;
    serve().setConnection(ServeConnection.ipv4);
    await settle();
    expect(state().internetPort, 8443, reason: 'a typed port stays');
    await serve().internetPortAuto();
    expect(doors.searchedFrom, 443, reason: 'not from the port before');
    expect(state().internetPort, 443);
    serve().setReach(ServeReach.internet);
    final again = open();
    addTearDown(again.dispose);
    doors.free = 4443;
    await again.read(serveProvider.notifier).findInternetPort();
    expect(again.read(serveProvider).internetPort, 4443, reason: 'automatic again, also after a restart');
  });

  test('Internet fills the port with a free outside door, unless one was typed meanwhile', () async {
    doors.free = 8443;
    serve().setReach(ServeReach.internet);
    await settle();
    expect(state().internetPort, 8443);

    doors.free = 4443;
    final finding = serve().findInternetPort();
    serve().setInternetPort(9443);
    await finding;
    expect(state().internetPort, 9443);
  });

  test('Your network: the engine stays inside with its own key and saves nothing; requests pass with the key; '
      'New key works at once', () async {
    // Real loopback http: the widget tests' binding answers every HttpClient with 400.
    final overrides = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = overrides);
    final port = await freePort();
    fakeNet.home = [InternetAddress('192.168.1.20')];
    backend.answer = true;
    serve()
      ..setReach(ServeReach.network)
      ..setPort(port);
    final userKey = state().keys.single.key;
    await serve().host(entry, 65536);
    expect(state().error, isNull);
    expect(state().phase, ServePhase.hosting);
    final hosted = state().hosted!;
    expect(hosted.reach, ServeReach.network);
    expect(backend.started.single.port, isNot(port), reason: 'the engine is behind the front door');
    expect(backend.started.single.port, hosted.enginePort);
    expect(backend.started.single.key, isNot(userKey));
    expect(backend.started.single.key, hosted.engineKey);
    expect(validApiKey(hosted.engineKey) && hosted.engineKey.length == 32, isTrue);
    expect(backend.saved.single, isFalse, reason: "others' conversations are not kept on this PC");
    expect(state().links, ['http://192.168.1.20:$port/v1']);

    Future<int> status(String key) async {
      final client = HttpClient();
      try {
        final req = await client.getUrl(Uri.parse('http://127.0.0.1:$port/v1/models'));
        req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $key');
        final res = await req.close();
        await res.drain<void>();
        return res.statusCode;
      } finally {
        client.close(force: true);
      }
    }

    expect(await status(userKey), 200);
    serve().newKey(state().keys.single.id);
    final key = state().keys.single.key;
    expect(key, isNot(userKey));
    expect(state().hosted!.engineKey, hosted.engineKey, reason: 'the engine keeps its key');
    expect(await status(key), 200);
    expect(await status(userKey), 401);

    await serve().stop();
    expect(backend.stops, 1);
    await (await ServerSocket.bind(InternetAddress.anyIPv4, port)).close();
  });

  test('Your network refuses ports below 1024 and says why; a hosting failure is said and nothing starts', () async {
    serve()
      ..setReach(ServeReach.network)
      ..setPort(80);
    await serve().host(entry, 65536);
    expect(state().error, 'On your network the port must be 1024 or higher. Pick another port.');
    expect(backend.started, isEmpty);

    final taken = await ServerSocket.bind(InternetAddress.anyIPv4, 0);
    addTearDown(taken.close);
    serve().setPort(taken.port);
    await serve().host(entry, 65536);
    expect(state().phase, ServePhase.idle);
    expect(state().error, 'Another program on this PC already uses port ${taken.port}. Pick another port.');
    expect(backend.started, isEmpty, reason: 'no model loaded for nothing');
  });

  test('Internet: a router problem is said before any model loads', () async {
    doors.answers[(443, false)] = const DoorResult.failed(DoorProblem.routerRefused);
    serve()
      ..setReach(ServeReach.internet)
      ..setConnection(ServeConnection.ipv4);
    await settle();
    serve().setInternetPort(443);
    await serve().host(entry, 65536);
    expect(state().error, doorMessage(DoorProblem.routerRefused, 443));
    expect(backend.started, isEmpty);
  });

  test('doors a crashed run left are closed when the app starts, and their record removed', () async {
    Storage(dir).writeServeDoors([
      {'outsidePort': 443, 'ipv6': false, 'protocol': 'upnp'},
    ]);
    final again = open();
    addTearDown(again.dispose);
    again.read(serveProvider);
    await settle();
    expect(doors.closedSaved, [
      {'outsidePort': 443, 'ipv6': false, 'protocol': 'upnp'},
    ]);
    expect(Storage(dir).readServeDoors(), isEmpty);
  });

  group('the Serve page', () {
    late ProviderContainer scope;

    /// The app's window as main() builds it: the window's shape around the first-start gate around the shell.
    Future<void> openApp(WidgetTester tester) async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('window_manager'),
        (_) async => false,
      );
      tester.view.physicalSize = const Size(1600, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      Storage(dir)
        ..writeLibrary(const LibraryData(downloaded: {'m/f'}, picked: 'm/f'))
        ..writeFirstRun({'welcomeShown': true, 'sharingAsked': true});
      scope = ProviderContainer(
        overrides: [
          storageProvider.overrideWithValue(Storage(dir)),
          chatStoreProvider.overrideWithValue(store),
          backendProvider.overrideWithValue(backend),
          catalogFilesProvider.overrideWithValue({'m/f': entry}),
          serveNetProvider.overrideWithValue(fakeNet.net),
          hostStatsProvider.overrideWith(_Stats.new),
          todayProvider.overrideWith(_Today.new),
        ],
      );
      addTearDown(scope.dispose);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: scope,
          child: MaterialApp(
            theme: buildTheme(Brightness.dark),
            builder: (context, child) => WindowShape(child: child!),
            home: const FirstRunGate(child: Shell()),
          ),
        ),
      );
      await tester.pump();
    }

    Future<void> tap(WidgetTester tester, String key) async {
      await tester.ensureVisible(find.byKey(Key(key)));
      await tester.tap(find.byKey(Key(key)));
      await tester.pump();
      await tester.pump();
    }

    testWidgets('fills the window inside the real wrapper, and Back or Escape returns to the app', (tester) async {
      await openApp(tester);
      expect(find.byType(Sidebar), findsOneWidget);

      await tap(tester, 'serve-button');
      expect(find.byType(ServePage), findsOneWidget);
      expect(find.byType(Sidebar), findsNothing, reason: 'a page of its own, not over the app');
      expect(find.byType(Dialog), findsNothing);
      expect(tester.getSize(find.byType(ServePage)), const Size(1600, 900));
      expect(find.text('Serve a model'), findsOneWidget);

      await tap(tester, 'serve-back');
      expect(find.byType(ServePage), findsNothing);
      expect(find.byType(Sidebar), findsOneWidget);

      await tap(tester, 'serve-button');
      expect(find.byType(ServePage), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(find.byType(Sidebar), findsOneWidget);
    });

    testWidgets('the setup shows the keys (never the key itself) and hosts; the status has no Back, and Stop hosting '
        'shows the setup', (tester) async {
      await openApp(tester);
      await tap(tester, 'serve-button');
      final main = scope.read(serveProvider).keys.single;
      expect(find.text(main.key), findsNothing, reason: 'the key is never shown');
      expect(
        tester.widget<Text>(find.byKey(Key('serve-key-dots-${main.id}'))).data,
        '${'•' * 12}${main.key.substring(28)}',
      );
      expect(find.byKey(Key('serve-copy-key-${main.id}')), findsOneWidget);
      expect(
        tester.widget<AppIconButton>(find.byKey(Key('serve-key-delete-${main.id}'))).onTap,
        isNull,
        reason: 'the last key stays',
      );
      await tap(tester, 'serve-new-key-${main.id}');
      final renewed = scope.read(serveProvider).keys.single.key;
      expect(renewed, isNot(main.key));
      // the change is visible: the last 4 signs shown are the new key's
      expect(tester.widget<Text>(find.byKey(Key('serve-key-dots-${main.id}'))).data, endsWith(renewed.substring(28)));

      await tester.ensureVisible(find.byKey(const Key('serve-add-key')));
      await tap(tester, 'serve-add-key');
      final second = scope.read(serveProvider).keys[1];
      expect(second.name, 'Key 2');
      await tester.enterText(find.byKey(Key('serve-key-name-${second.id}')), 'Ana');
      await tester.ensureVisible(find.byKey(Key('serve-key-more-${second.id}')));
      await tester.tap(
        find.descendant(
          of: find.byKey(Key('serve-key-more-${second.id}')),
          matching: find.textContaining('Priority, new devices and limits'),
        ),
      );
      await tester.pump();
      await tap(tester, 'serve-key-priority-${second.id}-low');
      await tap(tester, 'serve-key-devices-${second.id}-ask');
      await tester.enterText(find.byKey(Key('serve-key-per-hour-${second.id}')), '100');
      await tester.enterText(find.byKey(Key('serve-key-longest-${second.id}')), '0800');
      await tester.pump();
      expect(find.text('Max output tokens'), findsOneWidget);
      expect(find.text('Longest reply (tokens)'), findsNothing);
      expect(find.textContaining('Max output tokens is per reply and counts'), findsOneWidget);
      var ana = scope.read(serveProvider).keys[1];
      expect(
        (ana.name, ana.priority, ana.newDevices, ana.perHour, ana.longestReply),
        ('Ana', KeyPriority.low, NewDevices.ask, 100, null),
        reason: 'a limit cannot start with 0',
      );
      await tester.enterText(find.byKey(Key('serve-key-per-hour-${second.id}')), '');
      await tap(tester, 'serve-key-on-${second.id}-false');
      ana = scope.read(serveProvider).keys[1];
      expect((ana.perHour, ana.on), (null, false));
      expect(find.text('Switched off: programs using this key are turned away.'), findsOneWidget);

      await tester.ensureVisible(find.byKey(const Key('serve-host')));
      await tester.runAsync(() async {
        await tester.tap(find.byKey(const Key('serve-host')));
        await settle();
      });
      await tester.pump();
      expect(backend.started.single.key, scope.read(serveProvider).hosted!.engineKey);
      expect(find.byType(ServePage), findsOneWidget);
      expect(tester.getSize(find.byType(ServePage)), const Size(1600, 900));
      expect(find.text('Ling 3.0 Flash is hosted'), findsOneWidget);
      expect(find.byKey(const Key('serve-back')), findsNothing);
      expect(find.text('Writing…'), findsOneWidget);
      expect(find.text('31.5 tokens/s'), findsOneWidget);
      expect(find.text('http://127.0.0.1:$thisPcPort/v1'), findsOneWidget);
      expect(find.text('ling-3.0-flash'), findsOneWidget);
      expect(find.byKey(const Key('serve-guests-none')), findsOneWidget, reason: "who's using it, even before anyone");
      expect(
        find.byKey(Key('serve-key-card-${main.id}')),
        findsOneWidget,
        reason: 'the keys can be changed while hosting',
      );
      expect(tester.widget<Text>(find.byKey(const Key('hosting-total-requests'))).data, '3');
      expect(tester.widget<Text>(find.byKey(const Key('hosting-total-generated'))).data, formatNumber(12345, 0));
      expect(tester.widget<Text>(find.byKey(const Key('hosting-total-prompt'))).data, '678');
      // Escape does not leave while hosting.
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(find.byType(ServePage), findsOneWidget);

      await tester.ensureVisible(find.byKey(const Key('hosting-stop')));
      await tester.runAsync(() async {
        await tester.tap(find.byKey(const Key('hosting-stop')));
        await settle();
      });
      await tester.pump();
      expect(backend.stops, 1);
      expect(find.text('Serve a model'), findsOneWidget);
      expect(find.byType(Sidebar), findsNothing);
      await tester.ensureVisible(find.byKey(const Key('serve-back')));
      await tap(tester, 'serve-back');
      expect(find.byType(Sidebar), findsOneWidget);
    });

    testWidgets('a new device: a card with its address and key, the sound and the window brought up when the app is '
        'behind; Allow lets it in and is remembered; the third Don\'t allow blocks a device, Unblock undoes it; every '
        'key switched off is said', (tester) async {
      final windowCalls = <String>[];
      await openApp(tester);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('window_manager'),
        (call) async {
          windowCalls.add(call.method);
          return false; // not in front
        },
      );
      await tap(tester, 'serve-button');
      await tester.runAsync(() async {
        await tester.tap(find.byKey(const Key('serve-host')));
        await settle();
      });
      await tester.pump();
      final serve = scope.read(serveProvider.notifier);
      final main = scope.read(serveProvider).keys.single;
      serve.editKey(main.id, (k) => k.copyWith(newDevices: NewDevices.ask));
      final key = scope.read(serveProvider).keys.single;
      serve.gate.seen('203.0.113.7', key);
      Refusal? answer = (status: 0, message: '', type: '', code: null, retryAfter: null);
      serve.gate.approve(key, '203.0.113.7').then((r) => answer = r);
      await tester.pump();
      expect(find.text('A new device wants to use your model'), findsOneWidget);
      expect(
        find.text(
          'Address 203.0.113.7, with the key "Main". It waits up to 2 minutes for your answer, then it\'s turned away.',
        ),
        findsOneWidget,
      );
      expect(find.text('Asking you'), findsOneWidget);
      expect(windowCalls, containsAll(['show', 'focus']), reason: 'the app was behind another window');

      expect(find.text('Allow once'), findsNothing);
      expect(find.text('Always allow'), findsNothing);
      await tap(tester, 'serve-allow-${main.id}-203.0.113.7');
      expect(answer, isNull, reason: 'let in');
      expect(find.text('A new device wants to use your model'), findsNothing);
      expect(find.byKey(Key('serve-guest-203.0.113.7-${main.id}')), findsOneWidget);
      expect(find.text('Asking you'), findsNothing);
      expect(scope.read(serveProvider).keys.single.allowed, ['203.0.113.7'], reason: 'remembered with the key');

      // Another device, not allowed three times in a row: blocked, shown in its row, and Unblock lets it ask again.
      for (var i = 0; i < 3; i++) {
        final asking = scope.read(serveProvider).keys.single;
        serve.gate.seen('203.0.113.8', asking);
        unawaited(serve.gate.approve(asking, '203.0.113.8'));
        await tester.pump();
        await tester.ensureVisible(find.byKey(Key('serve-refuse-${main.id}-203.0.113.8')));
        await tap(tester, 'serve-refuse-${main.id}-203.0.113.8');
      }
      expect(find.textContaining('Blocked until '), findsOneWidget);
      expect(
        (await serve.gate.approve(scope.read(serveProvider).keys.single, '203.0.113.8'))!.message,
        'Blocked by the host. Try again later.',
      );
      await tester.ensureVisible(find.byKey(Key('serve-unblock-${main.id}-203.0.113.8')));
      await tap(tester, 'serve-unblock-${main.id}-203.0.113.8');
      expect(find.textContaining('Blocked until '), findsNothing);
      expect(find.byKey(Key('serve-unblock-${main.id}-203.0.113.8')), findsNothing);

      expect(find.byKey(const Key('hosting-no-key')), findsNothing);
      serve.editKey(main.id, (k) => k.copyWith(on: false));
      await tester.pump();
      expect(find.text('Every key is switched off, so nobody can connect.'), findsOneWidget);
      await tester.runAsync(serve.stop);
    });

    testWidgets('a damaged hosting setup is said in one line on the setup', (tester) async {
      File('${dir.path}/serve.json').writeAsStringSync('[]');
      await openApp(tester);
      await tap(tester, 'serve-button');
      expect(tester.widget<SelectableText>(find.byKey(const Key('serve-notice'))).data, serveSetupResetNotice);
    });

    testWidgets('who can connect: each choice with its note; Internet with its connection and a free door', (
      tester,
    ) async {
      await openApp(tester);
      await tap(tester, 'serve-button');
      expect(find.byKey(const Key('serve-note')), findsNothing, reason: 'This PC as before');
      expect(tester.widget<TextField>(find.byKey(const Key('serve-port'))).controller!.text, '$thisPcPort');

      await tap(tester, 'serve-reach-network');
      expect(find.text(networkNote), findsOneWidget);
      expect(find.byKey(const Key('serve-connection-automatic')), findsNothing);

      doors.free = 8443;
      await tester.runAsync(() async {
        await tester.tap(find.byKey(const Key('serve-reach-internet')));
        await settle();
      });
      await tester.pump();
      for (final line in internetNote) {
        expect(find.text(line), findsOneWidget);
      }
      expect(find.byKey(const Key('serve-connection-automatic')), findsOneWidget);
      expect(tester.widget<TextField>(find.byKey(const Key('serve-port'))).controller!.text, '8443');

      await tester.enterText(find.byKey(const Key('serve-port')), '80');
      await tester.pump();
      expect(find.text('Port 80 is kept for the certificate check. Pick another port.'), findsOneWidget);
      expect(tester.widget<MainButton>(find.byKey(const Key('serve-host'))).onTap, isNull);

      // Emptied: a free door is looked for again (from 443) and shown.
      doors.free = 4443;
      await tester.runAsync(() async {
        await tester.enterText(find.byKey(const Key('serve-port')), '');
        await settle();
      });
      await tester.pump();
      expect(tester.widget<TextField>(find.byKey(const Key('serve-port'))).controller!.text, '4443');
      expect(doors.searchedFrom, 443);
      await tester.enterText(find.byKey(const Key('serve-port')), '80');
      await tester.pump();

      await tester.ensureVisible(find.byKey(const Key('serve-reach-thisPc'))); // typing scrolled the page
      await tap(tester, 'serve-reach-thisPc');
      expect(tester.widget<TextField>(find.byKey(const Key('serve-port'))).controller!.text, '$thisPcPort');
    });

    testWidgets('Manual: the choice says what to forward in the router with the real numbers, follows the port box, '
        'and is remembered', (tester) async {
      await openApp(tester);
      await tap(tester, 'serve-button');
      doors.free = 8443;
      await tester.runAsync(() async {
        await tester.tap(find.byKey(const Key('serve-reach-internet')));
        await settle();
      });
      await tester.pump();
      // Each choice explains itself, with the port in the box.
      expect(find.byKey(const Key('serve-connection-note-automatic')), findsOneWidget);
      expect(
        tester.widget<Text>(find.byKey(const Key('serve-connection-intro'))).data,
        contains('forward port 8443 to this PC'),
      );
      for (final c in [ServeConnection.ipv4, ServeConnection.ipv6]) {
        await tap(tester, 'serve-connection-${c.name}');
        await tester.pump();
        expect(find.byKey(Key('serve-connection-note-${c.name}')), findsOneWidget, reason: c.name);
        expect(find.byKey(const Key('serve-connection-note-automatic')), findsNothing, reason: 'only the chosen one');
      }
      final labels = [
        for (final c in ServeConnection.values)
          tester.widget<OptionPill>(find.byKey(Key('serve-connection-${c.name}'))).label,
      ];
      expect(labels, ['Automatic', 'IPv4', 'IPv6', 'Manual']);

      await tap(tester, 'serve-connection-manual');
      await tester.pump();
      expect(find.byKey(const Key('serve-connection-note-manual')), findsOneWidget);
      expect(
        tester.widget<Text>(find.byKey(const Key('serve-connection-intro'))).data,
        "How it works: in your router's settings, you forward port 8443 and port 80 to this PC (192.168.1.20). The "
        "app doesn't ask the router anything.",
      );
      expect(find.textContaining('runmyai.org only answers with the address'), findsOneWidget);
      await tester.enterText(find.byKey(const Key('serve-port')), '9443');
      await tester.pump();
      expect(
        tester.widget<Text>(find.byKey(const Key('serve-connection-intro'))).data,
        contains('forward port 9443 and port 80'),
      );

      final again = open();
      addTearDown(again.dispose);
      expect(again.read(serveProvider).connection, ServeConnection.manual);
      expect(again.read(serveProvider).internetPort, 9443);
    });

    testWidgets('hosted on the network: the home link, New key, no saved chats', (tester) async {
      await openApp(tester);
      final port = await tester.runAsync(freePort);
      fakeNet.home = [InternetAddress('192.168.1.20')];
      scope.read(serveProvider.notifier)
        ..setReach(ServeReach.network)
        ..setPort(port!);
      await tap(tester, 'serve-button');
      await tester.ensureVisible(find.byKey(const Key('serve-host')));
      await tester.runAsync(() async {
        await tester.tap(find.byKey(const Key('serve-host')));
        await settle();
      });
      await tester.pump();
      expect(find.text('Ling 3.0 Flash is hosted'), findsOneWidget);
      expect(find.textContaining('Devices on your network can use it'), findsOneWidget);
      expect(find.text('http://192.168.1.20:$port/v1'), findsOneWidget);
      expect(find.text('http://127.0.0.1:$port/v1'), findsNothing);
      // Everything an app needs, under the names apps use.
      for (final label in ['API type', 'Base URL / API Host', 'API key', 'Model ID / Model', 'Max context length']) {
        expect(find.text(label), findsOneWidget, reason: label);
      }
      expect(find.byKey(const Key('hosting-host-only')), findsOneWidget);
      expect(find.text('65,536 tokens'), findsOneWidget);
      final key = scope.read(serveProvider).keys.single;
      expect(tester.widget<Text>(find.byKey(const Key('hosting-show-key'))).data, endsWith(key.key.substring(28)));
      expect(find.byKey(const Key('hosting-key-pick')), findsNothing, reason: 'one key: no picker');
      // Copy all: the whole set, the key in it.
      String? copied;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') copied = (call.arguments as Map)['text'] as String;
          return null;
        },
      );
      await tester.ensureVisible(find.byKey(const Key('hosting-copy-all')));
      await tap(tester, 'hosting-copy-all');
      expect(
        copied,
        'API type: OpenAI-compatible\nBase URL: http://192.168.1.20:$port/v1\nAPI key: ${key.key}\n'
        'Model: ling-3.0-flash\nMax context length: 65,536 tokens',
      );
      expect(find.text('Copied'), findsOneWidget);
      await tester.pump(const Duration(seconds: 3));
      expect(find.text('Copy all'), findsOneWidget);
      // Two keys: a picker chooses which one is shown and copied.
      scope.read(serveProvider.notifier).addKey();
      await tester.pump();
      expect(find.byKey(const Key('hosting-key-pick')), findsOneWidget);
      final before = scope.read(serveProvider).keys.first;
      await tester.ensureVisible(find.byKey(Key('serve-new-key-${before.id}')));
      await tap(tester, 'serve-new-key-${before.id}');
      expect(scope.read(serveProvider).keys.first.key, isNot(before.key));
      expect(backend.saved.single, isFalse);
      await tester.ensureVisible(find.byKey(const Key('hosting-stop')));
      await tester.runAsync(() async {
        await tester.tap(find.byKey(const Key('hosting-stop')));
        await settle();
      });
      await tester.pump();
      expect(find.text('Serve a model'), findsOneWidget);
    });

    testWidgets('loading shows on the page with Stop hosting, and hosting that ends on its own says why', (
      tester,
    ) async {
      await openApp(tester);
      final loaded = backend.hold = Completer<void>();
      await tap(tester, 'serve-button');
      await tester.runAsync(() async {
        await tester.tap(find.byKey(const Key('serve-host')));
        await settle();
      });
      await tester.pump();
      expect(find.text('Loading Ling 3.0 Flash…'), findsOneWidget);
      expect(find.byKey(const Key('serve-back')), findsNothing);
      expect(find.byKey(const Key('hosting-stop')), findsOneWidget);

      await tester.runAsync(() async {
        loaded.complete();
        await settle();
      });
      await tester.pump();
      expect(find.text('Ling 3.0 Flash is hosted'), findsOneWidget);

      backend.ended!(const EngineFailure('The engine ran out of memory and stopped.', log: ['loading']));
      await tester.pump();
      expect(find.byType(ServePage), findsOneWidget, reason: 'the page stays and says why');
      expect(find.text('Serve a model'), findsOneWidget);
      expect(find.textContaining('ran out of memory'), findsOneWidget);
    });
  });
}

/// A model being tuned now.
class _Tuning extends TuningRunsNotifier {
  @override
  TuningState build() => const TuningState(tuning: 'm/f');
}

class _Today extends TodayNotifier {
  @override
  DateTime build() => DateTime(2026, 11, 17);
}

/// Fixed numbers for the hosting screen.
class _Stats extends HostStatsNotifier {
  @override
  HostStats build() =>
      const HostStats(activity: HostActivity.writing, speed: 31.5, requests: 3, generated: 12345, promptRead: 678);
}
