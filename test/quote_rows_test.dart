// Quoted rows of a sent message: kept in the chat file beside the message and read back from it, for the message
// that starts a turn and for one sent while the model works, and brought back into the box by Edit.
// Run: flutter test test/quote_rows_test.dart
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart' hide EnginePhase;
import 'package:runmyai/backend/backend.dart';
import 'package:runmyai/data/chat_db.dart';
import 'package:runmyai/data/chat_file.dart';
import 'package:runmyai/data/chat_store.dart';
import 'package:runmyai/data/models.dart';
import 'package:runmyai/data/quote_row.dart';
import 'package:runmyai/data/storage.dart';
import 'package:runmyai/state/chats.dart';
import 'package:runmyai/state/library.dart';
import 'package:runmyai/state/providers.dart';
import 'package:runmyai/system/watch.dart';

import 'fake_harness_client.dart';

class _Backend implements Backend, EngineControl {
  @override
  Stream<ReplyEvent> reply({
    required String chatId,
    required ModelFile model,
    required List<ChatMessage> messages,
    required EngineRun run,
    bool thinking = false,
    String? effort,
    int? maxTokens,
  }) => throw StateError('the direct engine reply path must not be used');

  @override
  Future<void> eraseChatState(String chatId) async {}
  @override
  Future<void> setPinnedChats(List<String> chatIds) async {}
  @override
  Future<String?> reportedVersion() async => null;
  @override
  Future<void> startEngine(ModelFile file, EngineRun run, {bool restart = false}) async {}
  @override
  Future<void> stopEngine() async {}
  @override
  Watchable<EngineState> get engineState => Watch(const EngineState(EnginePhase.ready));
  @override
  List<String> get logLines => const [];
  @override
  Changes get logChanged => Signal();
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

const _t = '2026-12-16T10:00:00.000Z';

String _line(Map<String, Object?> e) => jsonEncode(e);

Map<String, Object?> _user(String id, String parent, String text) => {
  'type': 'message',
  'id': id,
  'parentId': parent,
  'timestamp': _t,
  'message': {
    'role': 'user',
    'content': [
      {'type': 'text', 'text': text},
    ],
    'timestamp': 1,
  },
};

Map<String, Object?> _reply(String id, String parent, String text) => {
  'type': 'message',
  'id': id,
  'parentId': parent,
  'timestamp': _t,
  'message': {
    'role': 'assistant',
    'content': [
      {'type': 'text', 'text': text},
    ],
    'stopReason': 'stop',
    'timestamp': 2,
  },
};

Map<String, Object?> _header(String id, String cwd) => {'type': 'session', 'version': 3, 'id': id, 'timestamp': _t, 'cwd': cwd};

Map<String, Object?> _custom(String id, String parent, String type, Map<String, Object?> data) =>
    {'type': 'custom', 'customType': type, 'data': data, 'id': id, 'parentId': parent, 'timestamp': _t};

void main() {
  const sky = QuoteRow(quote: 'blue sky', source: 'from your earlier reply', comment: 'why?', node: 1, from: 4, to: 12);
  const grass = QuoteRow(quote: 'green grass', source: 'from your earlier reply', node: 1, from: 20, to: 31);

  group('the chat file', () {
    String file(String userText, {List<QuoteRow>? rows}) => [
      _line(_header('c', '/c/files')),
      _line(_custom('h', 'c', 'runmyai-header', {'formatVersion': 1, 'pcId': 'pc'})),
      _line(_user('u1', 'h', userText)),
      if (rows != null) _line(_custom('r1', 'u1', 'runmyai-rows', {'entryId': 'u1', 'rows': [for (final r in rows) r.toJson()]})),
      _line(_reply('a1', rows == null ? 'u1' : 'r1', 'ok')),
    ].join('\n');

    test('the rows come back as rows and the message is what the user typed', () {
      final chat = ChatFile.parse(file(withRows([sky, grass], 'and the sea?'), rows: [sky, grass]));
      final sent = chat.messages.first;
      expect(sent.text, 'and the sea?');
      expect([for (final r in sent.rows) (r.quote, r.comment, r.node, r.from, r.to)], [
        ('blue sky', 'why?', 1, 4, 12),
        ('green grass', '', 1, 20, 31),
      ]);
      expect(sent.modelText, withRows([sky, grass], 'and the sea?'));
    });

    test('rows alone are a message with no text; a file without the record keeps the text as written', () {
      expect(ChatFile.parse(file(withRows([sky], ''), rows: [sky])).messages.first.text, '');
      final plain = ChatFile.parse(file(withRows([sky], 'x')));
      expect(plain.messages.first.text, withRows([sky], 'x'));
      expect(plain.messages.first.rows, isEmpty);
    });
  });

  test('the index keeps the rows of a message and gives them back, also when the message is saved again', () {
    final db = ChatDb.inMemory();
    db.createChat(ChatInfo(id: 'c', title: 'C', createdAt: DateTime(2026), updatedAt: DateTime(2026)));
    db.addMessage('c', 0, const ChatMessage(Role.user, 'hello', rows: [sky]));
    db.addMessage('c', 0, const ChatMessage(Role.user, 'hello', rows: [sky, grass]));
    final back = db.messages('c').single;
    expect(back.text, 'hello');
    expect([for (final r in back.rows) (r.quote, r.comment, r.from, r.to)], [
      ('blue sky', 'why?', 4, 12),
      ('green grass', '', 20, 31),
    ]);
    db.close();
  });

  group('a turn', () {
    const model = ModelFile(id: 'm/f', quantization: 'q', sizeBytes: 1);
    const catalog = CatalogModel(
      id: 'm', name: 'M', lab: 'L', madeBy: '', country: '', released: '', type: '', input: '', output: '',
      maxContext: '', parameters: '1B', activeParameters: '1B', files: [model],
    );
    late Directory dir;
    late ChatStore store;
    late FakeHarnessClient client;
    late ProviderContainer container;
    Future<void> settle([int ms = 40]) => Future<void>.delayed(Duration(milliseconds: ms));
    ChatsNotifier chats() => container.read(chatsProvider.notifier);

    setUp(() async {
      dir = Directory.systemTemp.createTempSync('runmyai-quote-rows-');
      store = await ChatStore.open(dir);
      client = FakeHarnessClient();
      container = ProviderContainer(
        overrides: [
          storageProvider.overrideWithValue(Storage(dir)),
          chatStoreProvider.overrideWithValue(store),
          backendProvider.overrideWithValue(_Backend()),
          harnessChatClientProvider.overrideWithValue(client),
          foldersProvider.overrideWith(() => FakeFolders(dir.path)),
          pickedModelProvider.overrideWithValue((model: catalog, file: model)),
        ],
      );
      await settle();
    });

    tearDown(() async {
      container.dispose();
      await store.close();
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    });

    Future<void> waitReply(int count) async {
      for (var i = 0; i < 50 && client.replies.length < count; i++) {
        await settle(20);
      }
    }

    test('the rows are recorded in the chat file next to the message and read back from it', () async {
      final sentText = withRows(const [sky], 'and the sea?');
      chats().send('and the sea?', model, rows: const [sky]);
      await waitReply(1);
      expect(client.promptTexts.single, sentText);
      final id = container.read(chatsProvider).openId!;
      final chatDir = Directory('${Storage(dir).chatsDir.path}/Chat/$id')..createSync(recursive: true);
      final path = '${chatDir.path}/chat.jsonl';
      // The harness has the turn in its file: the user message as sent (rows in front), the reply.
      File(path).writeAsStringSync(
        [
          _line(_header(id, '${chatDir.path}/files')),
          _line(_custom('h', id, 'runmyai-header', {'formatVersion': 1, 'pcId': 'pc'})),
          _line(_user('u1', 'h', sentText)),
          _line(_reply('a1', 'u1', 'The sea is blue too.')),
        ].join('\n'),
      );
      client.entriesOverride = [(id: 'u1', type: 'message', role: 'user'), (id: 'a1', type: 'message', role: 'assistant')];
      client.entryTexts = {'u1': [sentText]};
      // add_reply_records writes the record as the harness does.
      client.onRows = (rows) async {
        for (final item in rows) {
          File(path).writeAsStringSync(
            '\n${_line(_custom('r1', 'a1', 'runmyai-rows', item.cast<String, Object?>()))}',
            mode: FileMode.append,
          );
        }
      };
      final reply = client.replies.last;
      reply.add(const ReplyText('The sea is blue too.'));
      await reply.close();
      for (var i = 0; i < 50 && client.replyRecords.isEmpty; i++) {
        await settle(20);
      }
      await settle(100);

      final record = client.replyRecords.single.rows!.single;
      expect(record['entryId'], 'u1', reason: 'the record is on the user message, found by the words it was sent with');
      expect(((record['rows'] as List).single as Map)['quote'], 'blue sky');
      final shown = container.read(chatsProvider).open!.messages.first;
      expect(shown.text, 'and the sea?', reason: 'what the user typed, not the blocks');
      expect([for (final r in shown.rows) (r.quote, r.comment, r.node)], [('blue sky', 'why?', 1)]);
    });

    test('a message sent while the model works is recorded the same way', () async {
      chats().send('first', model);
      await waitReply(1);
      final steerText = withRows(const [grass], 'and this?');
      expect(await chats().steer('and this?', rows: const [grass]), isTrue);
      expect(client.steers.single, steerText);
      final id = container.read(chatsProvider).openId!;
      final chatDir = Directory('${Storage(dir).chatsDir.path}/Chat/$id')..createSync(recursive: true);
      File('${chatDir.path}/chat.jsonl').writeAsStringSync(
        [
          _line(_header(id, '${chatDir.path}/files')),
          _line(_custom('h', id, 'runmyai-header', {'formatVersion': 1, 'pcId': 'pc'})),
          _line(_user('u1', 'h', 'first')),
          _line(_user('u2', 'u1', steerText)),
          _line(_reply('a1', 'u2', 'ok')),
        ].join('\n'),
      );
      client.entriesOverride = [
        (id: 'u1', type: 'message', role: 'user'),
        (id: 'u2', type: 'message', role: 'user'),
        (id: 'a1', type: 'message', role: 'assistant'),
      ];
      client.entryTexts = {'u1': ['first'], 'u2': [steerText]};
      final reply = client.replies.last;
      reply.add(const ReplyText('ok'));
      await reply.close();
      for (var i = 0; i < 50 && client.replyRecords.isEmpty; i++) {
        await settle(20);
      }
      final record = client.replyRecords.single.rows!.single;
      expect(record['entryId'], 'u2', reason: 'only the steering message carried rows');
      expect(((record['rows'] as List).single as Map)['quote'], 'green grass');
    });

  });
}
