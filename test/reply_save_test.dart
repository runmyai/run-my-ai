// What a reply leaves behind: a thought kept when the reply is stopped, the reply saved as it grows, a chat deleted
// mid-reply, and what may not start while a benchmark runs.
// Run: flutter test test/reply_save_test.dart
import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:runmyai/backend/backend.dart';
import 'package:runmyai/data/chat_store.dart';
import 'package:runmyai/data/models.dart';
import 'package:runmyai/data/storage.dart';
import 'package:runmyai/engine/engine_process.dart';
import 'package:runmyai/state/benchmark.dart';
import 'package:runmyai/state/chats.dart';
import 'package:runmyai/state/library.dart';
import 'package:runmyai/state/providers.dart';
import 'package:runmyai/state/queue.dart';
import 'package:runmyai/ui/close_guard.dart';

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

/// A benchmark that is on or off as the test says.
class _Benchmark extends BenchmarkNotifier {
  @override
  BenchmarkState build() => const BenchmarkState();

  void run(bool on) => state = BenchmarkState(phase: on ? BenchmarkPhase.measuring : BenchmarkPhase.idle);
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
  Future<void> settle([int millis = 20]) => Future<void>.delayed(Duration(milliseconds: millis));

  ChatsNotifier chats() => container.read(chatsProvider.notifier);
  ChatsState state() => container.read(chatsProvider);
  StreamController<ReplyEvent> reply() => client.replies.last;

  /// Waits until the reply being written has its stream (the turn starts asynchronously now).
  Future<StreamController<ReplyEvent>> waitReply() async {
    for (var i = 0; i < 500 && client.replies.isEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    return client.replies.last;
  }

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('runmyai-reply-');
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
        benchmarkProvider.overrideWith(_Benchmark.new),
      ],
    );
    await settle();
  });

  tearDown(() async {
    container.dispose();
    await store.close();
    dir.deleteSync(recursive: true);
  });

  group('stopped while thinking', () {
    test('the thought stays, marked stopped, saved like a message, and the next message is sent without it', () async {
      chats().send('hi', file);
      final id = state().openId!;
      (await waitReply()).add(const ReplyThinking('let me see'));
      await settle();
      chats().pause();
      await settle();
      final last = state().open!.messages.last;
      expect((last.role, last.text, last.thinking, last.stopped), (Role.assistant, '', 'let me see', true));
      expect(last.thinkingMillis, isNotNull, reason: 'it says how long it thought');
      final saved = (await store.messages(id)).last;
      expect((saved.text, saved.thinking, saved.stopped, saved.thinkingMillis), ('', 'let me see', true, last.thinkingMillis));

      chats().send('again', file);
      await settle();
      expect(client.promptTexts.last, 'again', reason: 'only the new message is sent; the stopped thought stays in the harness context with its reply');
      expect(state().open!.messages.map((m) => m.text), ['hi', '', 'again', '']);
    });

    test('a reply that fails while it thought keeps the thought too', () async {
      chats().send('hi', file);
      await settle();
      reply()
        ..add(const ReplyThinking('hmm'))
        ..addError(const EngineFailure('The engine stopped unexpectedly.'));
      await settle();
      expect(state().failure, isNotNull);
      final last = state().open!.messages.last;
      expect((last.thinking, last.stopped), ('hmm', true));
    });

    test('words are kept, marked paused, and a reply paused before any word stays as an empty paused reply', () async {
      chats().send('hi', file);
      final id = state().openId!;
      await settle();
      reply()
        ..add(const ReplyThinking('hmm'))
        ..add(const ReplyText('part'));
      await settle();
      chats().pause();
      await settle();
      // Paused (Resume continues it), as the chat file says when the chat is opened again.
      expect(state().open!.messages.last.stopped, isTrue);
      expect((await store.messages(id)).map((m) => m.text), ['hi', 'part']);

      chats().send('and?', file);
      await settle();
      chats().pause();
      await settle();
      // Paused while the chat was read: the empty reply stays, paused, so Resume can start it.
      expect(state().open!.messages.map((m) => m.text), ['hi', 'part', 'and?', '']);
      expect(state().open!.messages.last.stopped, isTrue);
      expect(state().openPaused, isTrue);
    });
  });

  test('the reply is saved as it grows (about once a second), and as it is at its end', () async {
    chats().send('hi', file);
    final id = state().openId!;
    await settle();
    reply()
      ..add(const ReplyThinking('hmm'))
      ..add(const ReplyText('one'));
    await settle(200);
    expect((await store.messages(id)).map((m) => m.text), ['hi'], reason: 'not yet');
    reply().add(const ReplyText(' two'));
    await settle(1100);
    final partial = (await store.messages(id)).last;
    expect((partial.text, partial.thinking, partial.stopped), ('one two', 'hmm', true));
    expect(state().replyingId, id, reason: 'still being written');

    reply().add(const ReplyText(' three'));
    await reply().close();
    await settle();
    final all = await store.messages(id);
    expect(all.map((m) => m.text), ['hi', 'one two three']);
    expect(all.last.stopped, isFalse);
  });

  test('a chat deleted mid-reply leaves no thinking time or speed for the next reply', () async {
    chats().send('hi', file);
    final id = state().openId!;
    await settle();
    reply()
      ..add(const ReplyThinking('hmm'))
      ..add(const ReplySpeed(live: 20, average: 12));
    await settle();
    chats().delete(id);
    expect(state().replyingId, isNull);
    expect(state().speed, isNull);
    await settle(300);

    chats().send('next', file);
    await settle();
    reply()
      ..add(const ReplyThinking('quick'))
      ..add(const ReplyText('done'));
    await reply().close();
    await settle();
    final last = state().open!.messages.last;
    expect(last.thinkingMillis, lessThan(250), reason: 'timed from this reply, not the deleted one');
    expect(state().speed, isNull, reason: 'no average of the deleted reply');
  });

  group('while a benchmark runs', () {
    test('nothing starts: not Send, not Try again, not Send next', () async {
      final benchmark = container.read(benchmarkProvider.notifier) as _Benchmark;
      chats().send('hi', file);
      final id = state().openId!;
      (await waitReply()).addError(const EngineFailure('The engine stopped unexpectedly.'));
      await settle();
      expect(state().failure, isNotNull);
      container.read(queueProvider.notifier).add(id, 'waiting');
      expect(client.replies, hasLength(1));

      benchmark.run(true);
      chats().retry();
      chats().send('another', file);
      chats().sendQueued(file);
      expect(client.replies, hasLength(1), reason: 'the engine was not asked');
      expect(state().replyingId, isNull);
      expect(state().failure, isNotNull, reason: 'the failure waits');
      expect(container.read(queueProvider)[id]!.messages, hasLength(1));

      benchmark.run(false);
      chats().retry();
      await settle();
      expect(client.replies, hasLength(2));
    });
  });

  group('closing the window', () {
    test('asks while a reply or a benchmark is running or a model is hosted, not otherwise', () {
      expect(
        closeQuestion(replying: false, benchmarking: false, hosting: true),
        'A model is being hosted. Closing stops it. Close anyway?',
      );
      expect(closeQuestion(replying: true, benchmarking: false), 'A reply is still running. Close anyway?');
      expect(closeQuestion(replying: false, benchmarking: true), 'A benchmark is still running. Close anyway?');
      expect(closeQuestion(replying: false, benchmarking: false), isNull);
    });
  });
}
