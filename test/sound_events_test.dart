// The notification sound: once when a reply finishes by itself or stops on an error, never when the user pressed Pause
// (lib/state/chats.dart); and no desktop notification is shown by any code (the pop-up platform is gone).
// Run: flutter test test/sound_events_test.dart
import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart' hide EnginePhase;
import 'package:runmyai/backend/backend.dart';
import 'package:runmyai/data/chat_store.dart';
import 'package:runmyai/data/models.dart';
import 'package:runmyai/data/storage.dart';
import 'package:runmyai/engine/engine_process.dart';
import 'package:runmyai/state/chats.dart';
import 'package:runmyai/state/library.dart';
import 'package:runmyai/state/providers.dart';
import 'package:runmyai/system/folders.dart';
import 'package:runmyai/system/chime.dart';
import 'package:runmyai/system/watch.dart';

import 'fake_harness_client.dart';

class _Folders extends FoldersNotifier {
  _Folders(this.root);
  final String root;
  @override
  FolderSet build() => FolderSet(
        main: root,
        models: '$root/models',
        chats: '$root/chats',
        cache: '$root/cache',
      );
}

class _Backend implements Backend, EngineControl {
  final _state = Watch(const EngineState(EnginePhase.stopped));
  final _logChanged = Signal();

  @override
  Watchable<EngineState> get engineState => _state;
  @override
  List<String> get logLines => const [];
  @override
  Changes get logChanged => _logChanged;
  @override
  Future<void> startEngine(ModelFile file, EngineRun run, {bool restart = false}) async =>
      _state.value = EngineState(EnginePhase.ready, modelId: file.id, run: run);
  @override
  Future<void> stopEngine() async => _state.value = const EngineState(EnginePhase.stopped);
  @override
  Future<void> eraseChatState(String chatId) async {}
  @override
  Future<void> setPinnedChats(List<String> chatIds) async {}
  @override
  Future<String?> reportedVersion() async => null;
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
    name: 'M',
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

  late Directory dir;
  late ChatStore store;
  late FakeHarnessClient client;
  late StreamController<ReplyEvent> held;
  late ProviderContainer container;
  late _Chime chime;

  Future<void> settle([int ms = 60]) => Future<void>.delayed(Duration(milliseconds: ms));

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('runmyai-h09-steer-');
    store = await ChatStore.open(dir);
    client = FakeHarnessClient();
    held = StreamController<ReplyEvent>();
    client.heldOf = () => held;
    container = ProviderContainer(
      overrides: [
        storageProvider.overrideWithValue(Storage(dir)),
        chatStoreProvider.overrideWithValue(store),
        backendProvider.overrideWithValue(_Backend()),
        pickedModelProvider.overrideWithValue((model: model, file: file)),
        harnessChatClientProvider.overrideWithValue(client),
        foldersProvider.overrideWith(() => _Folders(dir.path)),
        chimeProvider.overrideWith((ref) => chime = _Chime(ref)),
      ],
    );
    container.read(chimeProvider);
    await settle();
  });

  tearDown(() async {
    container.dispose();
    await client.dispose();
    await store.close();
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });

  Future<void> start() async {
    expect(await container.read(chatsProvider.notifier).send('hello', file), isTrue);
    await settle(100);
  }

  test('a reply that finishes by itself rings once', () async {
    await start();
    held
      ..add(const ReplyText('ok'))
      ..add(const ReplyDone({'predicted_n': 1, 'predicted_ms': 100}, finishReason: 'stop'));
    await held.close();
    await settle(100);
    expect(chime.rings, 1);
  });

  test('a reply that stops on an error rings once', () async {
    await start();
    held.addError(const EngineFailure('the engine stopped'));
    await settle(100);
    expect(container.read(chatsProvider).failure, isNotNull);
    expect(chime.rings, 1);
  });

  test('a reply the user paused does not ring', () async {
    await start();
    container.read(chatsProvider.notifier).pause();
    await settle(100);
    expect(container.read(chatsProvider).replyingId, isNull);
    expect(chime.rings, 0);
  });

  test('no code shows a desktop notification', () {
    final code = [
      for (final f in Directory('lib').listSync(recursive: true))
        if (f is File && f.path.endsWith('.dart')) f.readAsStringSync(),
    ].join('\n');
    expect(code, isNot(contains('notify-send')));
    expect(code, isNot(contains('showPopup')));
  });
}

/// Counts the sounds instead of playing them.
class _Chime extends Chime {
  _Chime(Ref ref) : super(ref, null, Duration.zero);

  int rings = 0;

  @override
  Future<void> play() async => rings++;
}
