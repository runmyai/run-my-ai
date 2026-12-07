// The Unload button beside the model at the top of the chat (lib/ui/model_picker.dart): there only while a model is
// loaded and neither hosted nor benchmarked, greyed while a reply is being written, with the hand whenever it can be
// clicked, and a click stops the engine (the next message loads the model again). No engine runs.
// Run: flutter test test/unload_test.dart
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart' hide EnginePhase;
import 'package:runmyai/backend/backend.dart';
import 'package:runmyai/data/chat_store.dart';
import 'package:runmyai/data/models.dart';
import 'package:runmyai/data/storage.dart';
import 'package:runmyai/state/benchmark.dart';
import 'package:runmyai/state/chats.dart';
import 'package:runmyai/state/library.dart';
import 'package:runmyai/state/providers.dart';
import 'package:runmyai/state/serve.dart';
import 'package:runmyai/theme.dart';
import 'package:runmyai/ui/buttons.dart';
import 'package:runmyai/ui/model_picker.dart';

class _Backend implements Backend, EngineControl {
  final state = ValueNotifier(const EngineState(EnginePhase.stopped));
  var stops = 0;

  @override
  ValueListenable<EngineState> get engineState => state;
  @override
  Future<void> stopEngine() async {
    stops++;
    state.value = const EngineState(EnginePhase.stopped);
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
  }) => const Stream.empty();
  @override
  Future<void> startEngine(ModelFile file, EngineRun run, {bool restart = false}) async {}
  @override
  Future<void> eraseChatState(String chatId) async {}
  @override
  Future<void> setPinnedChats(List<String> chatIds) async {}
  @override
  Future<String?> reportedVersion() async => null;
  @override
  List<String> get logLines => const [];
  @override
  Listenable get logChanged => ChangeNotifier();
  @override
  Map<int, String> autoCommands(ModelFile file) => const {4096: '-c 4096'};
  @override
  int maxContext(ModelFile file) => 4096;
  @override
  Future<List<CatalogModel>> loadCatalog() async => const [];
  @override
  Stream<double> download(ModelFile file) => const Stream.empty();
  @override
  Future<void> deleteDownload(ModelFile file) async {}
}

void main() {
  late Directory dir;
  late ChatStore store;
  late ProviderContainer container;
  late _Backend backend;

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('runmyai-unload-');
    store = await ChatStore.open(dir);
    backend = _Backend();
    container = ProviderContainer(
      overrides: [
        storageProvider.overrideWithValue(Storage(dir)),
        chatStoreProvider.overrideWithValue(store),
        shownModelProvider.overrideWithValue(null),
        backendProvider.overrideWithValue(backend),
      ],
    );
  });
  tearDown(() async {
    container.dispose();
    await store.close();
    dir.deleteSync(recursive: true);
  });

  testWidgets('there only while a model is loaded and not hosted or benchmarked; greyed while a reply is written; a click unloads it', (tester) async {
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(theme: buildTheme(Brightness.dark), home: const Scaffold(body: Center(child: UnloadButton()))),
      ),
    );
    final button = find.byKey(const Key('unload-model'));
    expect(button, findsNothing, reason: 'nothing is loaded');

    backend.state.value = const EngineState(EnginePhase.loading, modelId: 'm/f');
    await tester.pump();
    expect(button, findsNothing, reason: 'still loading');

    backend.state.value = const EngineState(EnginePhase.ready, modelId: 'm/f');
    await tester.pump();
    expect(button, findsOneWidget);
    expect(tester.widget<AppIconButton>(button).tooltip, 'Unload the model');

    // The pointer rests on it: the hand whenever it can be clicked, also again once it can be after a reply.
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    addTearDown(mouse.removePointer);
    await mouse.addPointer(location: tester.getCenter(button));
    await tester.pump();
    MouseCursor cursor() => RendererBinding.instance.mouseTracker.debugDeviceActiveCursor(1)!;
    expect(cursor(), SystemMouseCursors.click);

    final chats = container.read(chatsProvider.notifier);
    // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
    chats.state = chats.state.copyWith(replyingId: () => 'c1');
    await tester.pump();
    expect(tester.widget<AppIconButton>(button).onTap, isNull, reason: 'a reply is being written');
    expect(tester.widget<AppIconButton>(button).tooltip, 'The model is replying. Stop the reply first.');
    expect(cursor(), SystemMouseCursors.basic);

    // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
    chats.state = chats.state.copyWith(replyingId: () => null);
    await tester.pump();
    expect(cursor(), SystemMouseCursors.click);

    // Hosted, or benchmarked: not there (their own Stop unloads the model).
    final serve = container.read(serveProvider.notifier);
    // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
    serve.state = serve.state.copyWith(phase: ServePhase.hosting);
    await tester.pump();
    expect(button, findsNothing, reason: 'hosted');
    // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
    serve.state = serve.state.copyWith(phase: ServePhase.idle);
    final bench = container.read(benchmarkProvider.notifier);
    // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
    bench.state = bench.state.copyWith(phase: BenchmarkPhase.measuring);
    await tester.pump();
    expect(button, findsNothing, reason: 'a benchmark runs');
    // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
    bench.state = bench.state.copyWith(phase: BenchmarkPhase.idle);
    await tester.pump();
    expect(button, findsOneWidget);
    expect(cursor(), SystemMouseCursors.click, reason: 'back under the pointer');

    await tester.tap(button);
    await tester.pump();
    expect(backend.stops, 1);
    expect(button, findsNothing, reason: 'the model shows as not loaded');
    expect(tester.takeException(), isNull);
  });
}
