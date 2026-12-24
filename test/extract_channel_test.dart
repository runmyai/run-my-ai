// App side: the chats state answers the harness's extract_text_request events
// by converting PDF/Word bytes (whole text, cached by content hash).
// Run: flutter test test/extract_channel_test.dart
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart' hide EnginePhase;
import 'package:runmyai/backend/backend.dart';
import 'package:runmyai/data/chat_store.dart';
import 'package:runmyai/data/models.dart';
import 'package:runmyai/data/storage.dart';
import 'package:runmyai/state/chats.dart';
import 'package:runmyai/state/library.dart';
import 'package:runmyai/state/providers.dart';
import 'package:runmyai/system/folders.dart';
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
  Stream<double> download(ModelFile file) async* {}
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

  Future<void> settle([int ms = 60]) => Future<void>.delayed(Duration(milliseconds: ms));
  ChatsNotifier chats() => container.read(chatsProvider.notifier);

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('runmyai-extract-');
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
      ],
    );
    await settle();
  });

  tearDown(() async {
    container.dispose();
    await client.dispose();
    await store.close();
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });

  Future<void> sendHeld() async {
    expect(await chats().send('hello', file), isTrue);
    await settle(100);
  }

  Future<({String id, String? text, String? error})> askExtract(Uint8List bytes, String ext, String id) async {
    final before = client.extractResponses.length;
    client.emitEvent({'type': 'extract_text_request', 'id': id, 'ext': ext, 'dataB64': base64Encode(bytes)});
    final deadline = DateTime.now().add(const Duration(seconds: 15));
    while (client.extractResponses.length <= before) {
      if (DateTime.now().isAfter(deadline)) fail('no extract answer for $id');
      await settle(20);
    }
    return client.extractResponses.last;
  }

  String minimalPdf(String word) {
    final stream = 'BT /F1 12 Tf ($word) Tj ET';
    return '%PDF-1.4\n1 0 obj << /Type /Page >> endobj\n'
        '2 0 obj << /Length ${stream.length} >>\nstream\n$stream\nendstream\nendobj\n';
  }

  test('answers extract requests with the whole text, caches by content hash, declares the capability', () async {
    final pdf = File('${dir.path}/doc.pdf')..writeAsStringSync(minimalPdf('AlphaText'));
    await sendHeld();
    expect(client.setEngineCalls.last.extractText, isTrue);

    final pdfBytes = await pdf.readAsBytes();
    final first = await askExtract(pdfBytes, 'pdf', 'ex-1');
    expect(first.id, 'ex-1');
    expect(first.text, contains('AlphaText'));
    expect(first.error, isNull);
    final cacheFile = Directory('${dir.path}/extract-cache')
        .listSync()
        .whereType<File>()
        .firstWhere((f) => f.path.endsWith('.txt'));
    expect(cacheFile.readAsStringSync(), contains('AlphaText'));

    // The same bytes again: the content-hash cache answers without reconverting.
    final second = await askExtract(pdfBytes, 'pdf', 'ex-2');
    expect(second.text, contains('AlphaText'));

    // Different bytes: a different content hash, so it reconverts.
    final third = await askExtract(Uint8List.fromList(minimalPdf('BravoText').codeUnits), 'pdf', 'ex-3');
    expect(third.text, contains('BravoText'));
  });

  test('parallel extract requests are all answered', () async {
    final a = File('${dir.path}/a.pdf')..writeAsStringSync(minimalPdf('AlphaText'));
    final b = File('${dir.path}/b.pdf')..writeAsStringSync(minimalPdf('BravoText'));
    await sendHeld();
    client.emitEvent({
      'type': 'extract_text_request',
      'id': 'ex-a',
      'ext': 'pdf',
      'dataB64': base64Encode(await a.readAsBytes()),
    });
    client.emitEvent({
      'type': 'extract_text_request',
      'id': 'ex-b',
      'ext': 'pdf',
      'dataB64': base64Encode(await b.readAsBytes()),
    });
    final deadline = DateTime.now().add(const Duration(seconds: 15));
    while (client.extractResponses.length < 2) {
      if (DateTime.now().isAfter(deadline)) fail('parallel extract requests not both answered');
      await settle(20);
    }
    final byId = {for (final r in client.extractResponses) r.id: r};
    expect(byId['ex-a']!.text, contains('AlphaText'));
    expect(byId['ex-b']!.text, contains('BravoText'));
  });

  test('an oversized PDF answers with an error, not text', () async {
    final big = File('${dir.path}/big.pdf');
    await big.writeAsString(List.filled(51 * 1024 * 1024, 'x').join());
    await sendHeld();
    final res = await askExtract(await big.readAsBytes(), 'pdf', 'ex-big');
    expect(res.text, isNull);
    expect(res.error, isNotNull);
  });
}
