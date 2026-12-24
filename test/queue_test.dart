// Messages waiting for their turn (Ctrl+Enter during a reply): the order they go out, holding, and what is saved.
// Run: flutter test test/queue_test.dart
import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:runmyai/backend/backend.dart';
import 'package:runmyai/data/attachments.dart';
import 'package:runmyai/data/chat_store.dart';
import 'package:runmyai/data/models.dart';
import 'package:runmyai/data/quote_row.dart';
import 'package:runmyai/data/storage.dart';
import 'package:runmyai/engine/engine_process.dart';
import 'package:runmyai/harness/harness_chat_client.dart';
import 'package:runmyai/state/chats.dart';
import 'package:runmyai/state/drafts.dart';
import 'package:runmyai/state/library.dart';
import 'package:runmyai/state/providers.dart';
import 'package:runmyai/state/queue.dart';

import 'fake_harness_client.dart';

/// The engine side; replies go through the fake harness client instead.
class _Backend implements Backend {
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
  late _Backend backend;
  late FakeHarnessClient client;
  late ProviderContainer container;
  Future<void> settle() => Future<void>.delayed(const Duration(milliseconds: 20));

  ChatsNotifier chats() => container.read(chatsProvider.notifier);
  QueueNotifier queue() => container.read(queueProvider.notifier);
  ChatsState state() => container.read(chatsProvider);
  ChatQueue? waiting() => container.read(queueProvider)[state().openId];
  List<String> texts() => [for (final m in waiting()?.messages ?? const <QueuedMessage>[]) m.text];

  /// Waits (up to 30 s) until [ok]: on a busy PC (the whole suite at once) a reply's end can take seconds to save.
  Future<void> until(bool Function() ok) async {
    for (var i = 0; i < 1500 && !ok(); i++) {
      await settle();
    }
  }

  /// Ends the reply being written (once it has started); the text arrives first. Returns once the next one started or
  /// none is being written.
  Future<void> finish([String text = 'reply']) async {
    await until(() => client.replies.isNotEmpty && !client.replies.last.isClosed);
    final reply = client.replies.last;
    final count = client.replies.length;
    reply.add(ReplyText(text));
    await reply.close();
    await until(() => client.replies.length > count || (state().replyingId == null && !chats().handingOver));
    await settle();
  }

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('runmyai-queue-');
    store = await ChatStore.open(dir);
    backend = _Backend();
    client = FakeHarnessClient();
    container = ProviderContainer(
      overrides: [
        storageProvider.overrideWithValue(Storage(dir)),
        chatStoreProvider.overrideWithValue(store),
        backendProvider.overrideWithValue(backend),
        harnessChatClientProvider.overrideWithValue(client),
        foldersProvider.overrideWith(() => FakeFolders(dir.path)),
        pickedModelProvider.overrideWithValue((model: model, file: file)),
      ],
    );
    await settle();
  });

  tearDown(() async {
    container.dispose();
    await store.close();
    dir.deleteSync(recursive: true);
  });

  test('waiting messages go out one after another, each as its own message, in the chosen order', () async {
    chats().send('first', file);
    final id = state().openId!;
    queue()
      ..add(id, 'b')
      ..add(id, 'c')
      ..add(id, 'a');
    queue().move(id, [for (final m in container.read(queueProvider)[id]!.messages) m.id], 2, 0);
    expect(texts(), ['a', 'b', 'c']);
    final second = waiting()!.messages[1];
    queue().remove(id, second.id);
    expect(texts(), ['a', 'c']);

    await finish();
    expect(client.promptTexts, ['first', 'a']);
    expect(state().replyingId, id, reason: 'no gap: other chats stay blocked');
    await finish();
    expect(client.promptTexts, ['first', 'a', 'c']);
    await finish();
    expect(state().replyingId, isNull);
    expect(state().open!.messages.map((m) => m.text), ['first', 'reply', 'a', 'reply', 'c', 'reply']);
    expect(waiting(), isNull);
  });

  test('Stop puts the queue on hold; Send next starts it again and the rest follow', () async {
    chats().send('first', file);
    final id = state().openId!;
    queue()
      ..add(id, 'a')
      ..add(id, 'b');
    await settle();
    chats().pause();
    await settle();
    expect(client.promptTexts, ['first'], reason: 'nothing starts by itself');
    expect(waiting()!.hold, QueueHold.stopped);

    chats().sendQueued(file);
    await settle();
    expect(client.promptTexts, ['first', 'a']);
    expect(waiting()!.hold, isNull);
    await finish();
    expect(client.promptTexts, ['first', 'a', 'b']);
  });

  test('a new message sent while on hold goes first, and the queue stays on hold', () async {
    chats().send('first', file);
    final id = state().openId!;
    queue().add(id, 'a');
    await settle();
    chats().pause();
    await settle();

    chats().send('new', file);
    await finish();
    expect(client.promptTexts, ['first', 'new']);
    expect(waiting()!.hold, QueueHold.stopped);
    expect(texts(), ['a']);
  });

  test('an engine failure holds the queue; a successful Try again lets it carry on', () async {
    chats().send('first', file);
    final id = state().openId!;
    queue().add(id, 'a');
    await settle();
    client.replies.last.addError(const EngineFailure('stopped'));
    await settle();
    expect(state().failure, isNotNull);
    expect(waiting()!.hold, QueueHold.failed);
    expect(client.promptTexts, ['first']);

    chats().retry();
    await settle();
    expect(client.retryEntryIds, ['e1']);
    await finish();
    expect(client.promptTexts, ['first', 'a']);
  });

  test('Try again does not undo a Stop', () async {
    chats().send('first', file);
    final id = state().openId!;
    queue().add(id, 'a');
    await settle();
    chats().pause();
    await settle();
    chats().send('new', file);
    await settle();
    client.replies.last.addError(const EngineFailure('stopped'));
    await settle();

    chats().retry();
    await settle();
    await finish();
    expect(client.promptTexts, ['first', 'new'], reason: 'still on hold');
    expect(client.retryEntryIds, ['e3']);
    expect(waiting()!.hold, QueueHold.stopped);
  });

  test('the waiting messages of another chat go out with that chat off screen', () async {
    chats().send('first', file);
    final id = state().openId!;
    queue().add(id, 'a');
    chats().newChat();
    await finish();
    expect(client.promptTexts, ['first', 'a']);
    expect(state().openId, isNull, reason: 'the screen stays where the user went');
    expect(state().replyingId, id);
  });

  test('saved on every change, and on hold after a restart', () async {
    chats().send('first', file);
    final id = state().openId!;
    queue()
      ..add(id, 'a')
      ..add(id, 'b');
    expect(Storage(dir).readQueues()[id], ['a', 'b']);

    final again = ProviderContainer(
      overrides: [
        storageProvider.overrideWithValue(Storage(dir)),
        chatStoreProvider.overrideWithValue(store),
        backendProvider.overrideWithValue(backend),
      ],
    );
    addTearDown(again.dispose);
    final restored = again.read(queueProvider)[id]!;
    expect(restored.messages.map((m) => m.text), ['a', 'b']);
    expect(restored.hold, QueueHold.stopped);
    await finish();
  });

  test('a waiting message keeps its version when saved; reordering one version leaves the others in place', () async {
    const m = QueuedMessage(7, 'hi', after: 4);
    final back = QueuedMessage.fromJson(7, m.toJson())!;
    expect((back.text, back.after), ('hi', 4));
    expect(QueuedMessage.fromJson(1, 'plain')!.after, isNull, reason: 'one saved before versions counted: any version');

    chats().send('first', file);
    final id = state().openId!;
    queue()
      ..add(id, 'a', after: 1)
      ..add(id, 'x', after: 9)
      ..add(id, 'b', after: 1);
    final shown = [for (final m in container.read(queueProvider)[id]!.messages) if (m.after == 1) m.id];
    queue().move(id, shown, 1, 0);
    expect(texts(), ['b', 'x', 'a'], reason: 'b and a swap; x keeps its place');
    expect(queue().take(id, {1})!.text, 'b');
    expect(queue().take(id, {5}), isNull, reason: 'no message of that version waits');
  });

  test('a waiting message keeps its rows when saved, and they go to the model with it', () async {
    const sky = QuoteRow(quote: 'blue sky', source: 'from your earlier reply', comment: 'why?', node: 1, from: 2, to: 10);
    const m = QueuedMessage(7, 'hi', rows: [sky]);
    final back = QueuedMessage.fromJson(7, m.toJson())!;
    expect((back.text, back.rows.single.quote, back.rows.single.comment, back.rows.single.node), ('hi', 'blue sky', 'why?', 1));
    expect(const QueuedMessage(8, '', rows: [sky]).toJson(), isA<Map>(), reason: 'rows alone are kept too');

    chats().send('first', file);
    final id = state().openId!;
    queue().add(id, '', rows: const [sky]);
    await settle();
    await finish();
    expect(client.promptTexts.last, withRows(const [sky], ''));
    expect(state().open!.messages[2].rows.single.quote, 'blue sky', reason: 'the sent message shows its row');
    expect(state().open!.messages[2].text, '');
  });

  test('what is in the box goes along when a waiting message goes out on the version shown', () async {
    chats().send('first', file);
    final id = state().openId!;
    queue().add(id, 'queued', after: lastShownNode(state().open!.messages));
    final drafts = container.read(draftsProvider.notifier);
    final before = shownDraftKey(state());
    drafts.set(before, 'half typed');
    container.read(draftRowsProvider.notifier).add(before, const QuoteRow(quote: 'repl', source: 'from your earlier reply', node: 1, from: 0, to: 4));

    await finish();
    expect(client.promptTexts, ['first', 'queued'], reason: 'the waiting message went out');
    final after = shownDraftKey(state());
    expect(after, isNot(before));
    expect(container.read(draftsProvider)[after], 'half typed');
    expect(container.read(draftRowsProvider.notifier).of(after), hasLength(1));
    expect(container.read(draftsProvider)[before], isNull);
  });

  test('a deleted chat takes its waiting messages with it', () async {
    chats().send('first', file);
    final id = state().openId!;
    queue().add(id, 'a');
    chats().delete(id);
    await settle();
    expect(container.read(queueProvider), isEmpty);
    expect(Storage(dir).readQueues(), isEmpty);
  });

  test('a waiting message keeps its attachments, also over a restart, and goes out with them', () async {
    chats().send('first', file);
    final id = state().openId!;
    const doc = ChatAttachment(
      id: 'att_1',
      name: 'notes.txt',
      kind: AttachmentKind.text,
      mimeType: 'text/plain',
      sizeBytes: 5,
      extractedText: 'hello',
    );
    const image = ChatAttachment(
      id: 'att_2',
      name: 'a.png',
      kind: AttachmentKind.image,
      mimeType: 'image/png',
      sizeBytes: 1,
      imageParts: [AttachmentImagePart(mimeType: 'image/png', width: 1, height: 1, estimatedTokens: 1, storagePath: 'c/att_2_0.png')],
    );
    queue().add(id, 'look', attachments: [doc, image]);
    queue().add(id, 'plain');
    final saved = Storage(dir).readQueues()[id]!;
    expect(saved.last, 'plain', reason: 'a text alone is saved as before');

    final again = ProviderContainer(
      overrides: [
        storageProvider.overrideWithValue(Storage(dir)),
        chatStoreProvider.overrideWithValue(store),
        backendProvider.overrideWithValue(backend),
      ],
    );
    addTearDown(again.dispose);
    final restored = again.read(queueProvider)[id]!.messages.first;
    expect(restored.text, 'look');
    expect([for (final a in restored.attachments) a.name], ['notes.txt', 'a.png']);
    expect(restored.attachments.last.imageParts.single.storagePath, 'c/att_2_0.png');

    await finish();
    expect(client.promptTexts.last, 'look');
    expect([for (final p in client.contents.last ?? const <HarnessPromptPart>[]) if (p is HarnessTextPart) p.text].join(),
        contains('hello'));
    await finish();
    await finish();
  });

  test('a message that cannot be taken says so (the message box then keeps its draft)', () async {
    expect(await chats().send('first', file), isTrue);
    expect(await chats().send('second', file), isFalse, reason: 'a reply is being written');
    expect(await chats().send('   ', file), isFalse);
    await finish();
  });
}
