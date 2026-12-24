// The context ring (lib/state/context_ring.dart, lib/ui/context_ring.dart): anchor/live/fallback token derivation, compaction queueing, ring
// colours at the settled thresholds, and the card's settled lines.
// Run: flutter test test/context_ring_test.dart
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:runmyai/backend/dummy_backend.dart';
import 'package:runmyai/data/models.dart';
import 'package:runmyai/data/reply_stats.dart';
import 'package:runmyai/data/storage.dart';
import 'package:runmyai/state/chats.dart';
import 'package:runmyai/state/context_ring.dart';
import 'package:runmyai/state/library.dart';
import 'package:runmyai/state/providers.dart';
import 'package:runmyai/theme.dart';
import 'package:runmyai/ui/buttons.dart';
import 'package:runmyai/ui/context_ring.dart';
import 'package:runmyai/ui/model_picker.dart';

import 'fake_harness_client.dart';

class _StubChats extends ChatsNotifier {
  _StubChats(this._initial);

  final ChatsState _initial;
  String? harness;

  @override
  String? get harnessChatId => harness;

  @override
  ChatsState build() => _initial;

  void set(ChatsState s) => state = s;

  @override
  Future<void> reloadFromFile(String chatId) async {}

  /// The chats the harness was asked to open.
  final opened = <String>[];

  @override
  Future<bool> ensureHarnessOnChat(String chatId) async {
    opened.add(chatId);
    harness = chatId;
    return true;
  }
}

ChatInfo info(String id) =>
    ChatInfo(id: id, title: id, createdAt: DateTime(2026), updatedAt: DateTime(2026), contextLength: 65536);

ChatsState chatsState({
  String? replyingId,
  ({int processed, int total})? promptProgress,
  ShownSpeed? speed,
  bool compacting = false,
  int? lastPromptTokens,
  int? lastReplyTokens,
  ({String chatId, int tokens, int written})? contextAt,
  bool paused = false,
}) {
  final messages = lastPromptTokens == null
      ? [if (paused) const ChatMessage(Role.assistant, 'half', stopped: true)]
      : [
          ChatMessage(
            Role.assistant,
            'answer',
            stats: ReplyStats(promptTokens: lastPromptTokens, replyTokens: lastReplyTokens ?? 0),
          ),
        ];
  return ChatsState(
    chats: [info('cA')],
    openId: 'cA',
    open: Chat.of(info('cA'), messages),
    replyingId: replyingId,
    promptProgress: promptProgress,
    speed: speed,
    compacting: compacting,
    contextAt: contextAt,
  );
}

void main() {
  late FakeHarnessClient client;
  late _StubChats stub;
  late ProviderContainer container;

  Future<void> settle([int ms = 30]) => Future<void>.delayed(Duration(milliseconds: ms));
  ContextRingState ring() => container.read(contextRingProvider);

  void setUpRig(ChatsState initial) {
    client = FakeHarnessClient();
    stub = _StubChats(initial)..harness = 'cA';
    container = ProviderContainer(
      overrides: [
        chatsProvider.overrideWith(() => stub),
        harnessChatClientProvider.overrideWithValue(client),
      ],
    );
  }

  tearDown(() async {
    container.dispose();
    await client.dispose();
  });

  test('idle ring shows the session-stats anchor', () async {
    setUpRig(chatsState());
    client.sessionStatsResult = (tokens: 5000, contextWindow: 65536);
    container.read(contextRingProvider);
    await settle();
    expect(ring().tokens, 5000);
    expect(ring().window, 65536);
  });

  test('while reading, the ring follows the prompt progress', () async {
    setUpRig(chatsState(replyingId: 'cA', promptProgress: (processed: 1000, total: 4000)));
    client.sessionStatsResult = (tokens: 5000, contextWindow: 65536);
    container.read(contextRingProvider);
    await settle();
    expect(ring().tokens, 1000);
  });

  test('while writing, the ring advances by the predicted count', () async {
    setUpRig(chatsState(
      replyingId: 'cA',
      promptProgress: (processed: 4000, total: 4000),
      speed: const ShownSpeed(chatId: 'cA', tokensPerSecond: 20, done: false, predictedTokens: 200),
    ));
    client.sessionStatsResult = (tokens: 5000, contextWindow: 65536);
    container.read(contextRingProvider);
    await settle();
    expect(ring().tokens, 4200, reason: 'prompt total + predicted');
  });

  test('in a reply with steps, the ring counts from the last real size, not the reply\'s summed counts', () async {
    setUpRig(chatsState(
      replyingId: 'cA',
      promptProgress: (processed: 4000, total: 4000),
      speed: const ShownSpeed(chatId: 'cA', tokensPerSecond: 20, done: false, predictedTokens: 300),
      contextAt: (chatId: 'cA', tokens: 24700, written: 77),
    ));
    client.sessionStatsResult = (tokens: 5000, contextWindow: 65536);
    container.read(contextRingProvider);
    await settle();
    expect(ring().tokens, 24700 + 223, reason: 'the last request\'s size and what was written since');
    // The reply ends: its last real size holds (not the size from before the reply) until the harness's count comes.
    client.sessionStatsResult = (tokens: 24950, contextWindow: 65536);
    stub.set(chatsState(contextAt: (chatId: 'cA', tokens: 24942, written: 77)));
    expect(ring().tokens, 24942);
    await settle();
    expect(ring().tokens, 24950);
  });

  test('an engine started again at another context size shows in the ring during the reply', () async {
    setUpRig(chatsState());
    client.sessionStatsResult = (tokens: 5000, contextWindow: 65536);
    container.read(contextRingProvider);
    await settle();
    expect(ring().window, 65536);
    client.sessionStatsResult = (tokens: 5000, contextWindow: 1048576);
    stub.set(chatsState(replyingId: 'cA', promptProgress: (processed: 1000, total: 6000)));
    await settle();
    expect((ring().tokens, ring().window), (1000, 1048576));
  });

  test('after compaction the anchor drops and the breakdown total takes over', () async {
    setUpRig(chatsState(lastPromptTokens: 3000, lastReplyTokens: 500));
    client.sessionStatsResult = (tokens: null, contextWindow: 65536);
    client.contextUsageResult = (
      tokens: 800,
      contextWindow: 65536,
      exact: true,
      instructions: 300,
      earlier: 100,
      chat: 250,
      files: 150,
    );
    final notifier = container.read(contextRingProvider.notifier);
    await settle();
    // Across the compaction the identity needs are stale; the end-of-compaction refetch
    // replaces the anchor with the exact breakdown total.
    stub.set(chatsState(lastPromptTokens: 3000, lastReplyTokens: 500, compacting: true));
    await settle();
    stub.set(chatsState(lastPromptTokens: 3000, lastReplyTokens: 500));
    await settle();
    expect(ring().tokens, 800, reason: 'the compaction-end refetch drops the ring to the exact total');
    await notifier.fetchBreakdown();
    await settle();
    expect(ring().tokens, 800);
    expect(ring().rows?.earlier, 100);
  });

  test('a chat with no messages yet shows 0 of the context it will run with', () async {
    client = FakeHarnessClient();
    stub = _StubChats(const ChatsState(chats: []));
    container = ProviderContainer(
      overrides: [
        chatsProvider.overrideWith(() => stub),
        harnessChatClientProvider.overrideWithValue(client),
        shownContextProvider.overrideWithValue((options: const [32768, 65536], value: 65536)),
      ],
    );
    expect(ring().tokens, 0);
    expect(ring().window, 65536);
  });

  test('the card on a chat the harness has not open opens it there first, then reads the breakdown', () async {
    setUpRig(chatsState(lastPromptTokens: 3000, lastReplyTokens: 500));
    stub.harness = null;
    client.contextUsageResult = (
      tokens: 3500,
      contextWindow: 65536,
      exact: false,
      instructions: 2000,
      earlier: null,
      chat: 1000,
      files: 500,
    );
    container.read(contextRingProvider.notifier).toggleCard();
    await settle();
    expect(stub.opened, ['cA']);
    expect(ring().rows?.chat, 1000);
  });

  test("Compact now during this chat's reply goes to the harness at once, and only once", () async {
    setUpRig(chatsState(replyingId: 'cA'));
    client.sessionStatsResult = (tokens: 5000, contextWindow: 65536);
    client.compactGate = Completer<void>();
    final notifier = container.read(contextRingProvider.notifier);
    await settle();
    unawaited(notifier.requestCompact());
    unawaited(notifier.requestCompact());
    await settle();
    expect(client.compactCalls, 1);
    expect(ring().compactQueued, isTrue);
    stub.set(chatsState());
    await settle(60);
    expect(client.compactCalls, 1);
    client.compactGate!.complete();
    await settle();
    expect(ring().compactQueued, isFalse);
  });

  test('Compact now with nothing replying shows while it runs, cannot be started twice, and is counted after', () async {
    setUpRig(chatsState());
    client.sessionStatsResult = (tokens: 50000, contextWindow: 65536);
    client.compactGate = Completer<void>();
    final notifier = container.read(contextRingProvider.notifier);
    await settle();
    unawaited(notifier.requestCompact());
    unawaited(notifier.requestCompact());
    await settle();
    expect(client.compactCalls, 1);
    expect(ring().compacting, isTrue);
    client.sessionStatsResult = (tokens: 9000, contextWindow: 65536);
    client.compactGate!.complete();
    await settle(60);
    expect(ring().compacting, isFalse);
    expect(ring().tokens, 9000);
  });

  test("Compact now during another chat's reply waits for that reply to end", () async {
    setUpRig(chatsState(replyingId: 'cB'));
    client.sessionStatsResult = (tokens: 5000, contextWindow: 65536);
    final notifier = container.read(contextRingProvider.notifier);
    await settle();
    await notifier.requestCompact();
    expect(ring().compactQueued, isTrue);
    expect(client.compactCalls, 0);
    stub.set(chatsState());
    await settle(60);
    expect(client.compactCalls, 1);
    expect(ring().compactQueued, isFalse);
  });

  test("a waiting Compact now goes with this chat's reply when that is paused before it had started", () async {
    setUpRig(chatsState(replyingId: 'cA'));
    stub.harness = null;
    final notifier = container.read(contextRingProvider.notifier);
    await settle();
    await notifier.requestCompact();
    expect(ring().compactQueued, isTrue);
    expect(client.compactCalls, 0);
    stub.set(chatsState(paused: true));
    await settle(60);
    expect(client.compactCalls, 0);
    expect(ring().compactQueued, isFalse);
  });

  group('ring widget', () {
    Future<void> pumpRing(WidgetTester tester, ContextRingState state) async {
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            contextRingProvider.overrideWith(() => _FixedRing(state)),
          ],
          child: MaterialApp(
            theme: buildTheme(Brightness.light),
            home: const Scaffold(body: ContextRing()),
          ),
        ),
      );
      await tester.pump();
    }

    Color painterColor(WidgetTester tester) {
      final paint = tester.widget<CustomPaint>(
        find.descendant(of: find.byType(ContextRing), matching: find.byType(CustomPaint)),
      );
      return (paint.painter! as RingPainter).color;
    }

    for (final (pct, expected) in <(int, Color)>[
      (54, AppColors.light.outPass),
      (55, AppColors.light.outPass),
      (56, AppColors.light.outWarn),
      (80, AppColors.light.outWarn),
      (81, AppColors.light.outError),
    ]) {
      testWidgets('at $pct% the ring is ${expected == AppColors.light.outPass ? 'blue' : expected == AppColors.light.outWarn ? 'yellow' : 'red'}', (tester) async {
        final tokens = (65536 * pct / 100).round();
        await pumpRing(tester, ContextRingState(tokens: tokens, window: 65536));
        expect(painterColor(tester), expected);
      });
    }

    testWidgets('the card shows the settled lines word for word', (tester) async {
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            contextRingProvider.overrideWith(
              () => _FixedRing(
                const ContextRingState(
                  tokens: 19640,
                  window: 65536,
                  exact: true,
                  rows: (instructions: 4000, earlier: 2000, chat: 10000, files: 3640),
                ),
              ),
            ),
          ],
          child: MaterialApp(
            theme: buildTheme(Brightness.light),
            home: const Scaffold(body: ContextCard()),
          ),
        ),
      );
      await tester.pump();
      expect(find.text('Context · 30% full'), findsOneWidget);
      expect(find.text('19,640 of 65,536 tokens'), findsOneWidget);
      expect(find.text('Instructions and tools'), findsOneWidget);
      expect(find.text('Earlier part (compacted)'), findsOneWidget);
      expect(find.text('Chat'), findsOneWidget);
      expect(find.text('Files and command output'), findsOneWidget);
      expect(find.text('4,000'), findsWidgets);
      expect(find.text('Compact now'), findsOneWidget);
    });

    testWidgets('a click opens the card right above the ring, its right edge shifted to the box; a click elsewhere closes it', (
      tester,
    ) async {
      await tester.pumpWidget(
        ProviderScope(
          overrides: [contextRingProvider.overrideWith(_ToggleRing.new)],
          child: MaterialApp(
            theme: buildTheme(Brightness.light),
            home: const Scaffold(
              body: Align(alignment: Alignment(0.5, 0.8), child: ContextRing(cardShift: 14)),
            ),
          ),
        ),
      );
      await tester.tap(find.byKey(const Key('context-ring')));
      await tester.pumpAndSettle();
      final ring = tester.getRect(find.byKey(const Key('context-ring')));
      final card = tester.getRect(find.byType(ContextCard));
      expect(card.bottom, lessThanOrEqualTo(ring.top), reason: 'above the ring');
      expect(ring.top - card.bottom, lessThan(12), reason: 'right above it, not far away');
      expect(card.right, moreOrLessEquals(ring.right + 14, epsilon: 0.5));
      expect(find.text('Context · 4% full'), findsOneWidget);
      await tester.tapAt(const Offset(5, 5));
      await tester.pumpAndSettle();
      expect(find.byType(ContextCard), findsNothing);
    });

    for (final (tokens, window, enabled) in [(6553, 65536, false), (6554, 65536, true), (99999, 1000000, false), (100000, 1000000, true)]) {
      testWidgets('Compact now at $tokens of $window tokens is ${enabled ? 'on' : 'greyed out'}', (tester) async {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              contextRingProvider.overrideWith(() => _FixedRing(ContextRingState(tokens: tokens, window: window))),
            ],
            child: MaterialApp(theme: buildTheme(Brightness.light), home: const Scaffold(body: ContextCard())),
          ),
        );
        await tester.pump();
        final button = tester.widget<AppButton>(find.byKey(const Key('context-compact')));
        expect(button.onTap != null, enabled);
      });
    }

    testWidgets('a context length the chat would fill to where it is compacted cannot be picked, its own stays', (tester) async {
      setUpRig(chatsState());
      final dir = Directory.systemTemp.createTempSync('runmyai-lengths-');
      addTearDown(() => dir.deleteSync(recursive: true));
      const file = ModelFile(id: 'm/f', quantization: 'q', sizeBytes: 1);
      const model = CatalogModel(id: 'm', name: 'M', lab: 'L', madeBy: '', country: '', released: '', type: '', input: '', output: '', maxContext: '', parameters: '1B', activeParameters: '1B', files: [file]);
      Future<Map<int, bool>> pickable(int? tokens, int value) async {
        await tester.pumpWidget(
          ProviderScope(
            key: UniqueKey(),
            overrides: [
              contextRingProvider.overrideWith(() => _FixedRing(ContextRingState(tokens: tokens, window: value))),
              shownContextProvider.overrideWithValue((options: const [32768, 65536, 131072], value: value)),
              shownModelProvider.overrideWithValue(const (model: model, file: file)),
              catalogFilesProvider.overrideWithValue(const {}),
              backendProvider.overrideWithValue(DummyBackend()),
              storageProvider.overrideWithValue(Storage(dir)),
              chatsProvider.overrideWith(() => _StubChats(chatsState())),
            ],
            child: MaterialApp(theme: buildTheme(Brightness.light), home: const Scaffold(body: ModelPicker())),
          ),
        );
        await tester.pump();
        await tester.tap(find.byKey(const Key('context-picker')));
        await tester.pumpAndSettle();
        return {
          for (final n in const [32768, 65536, 131072])
            n: tester.widget<MenuItemButton>(find.byKey(Key('context-$n'))).onPressed != null,
        };
      }

      expect(await pickable(null, 65536), {32768: true, 65536: true, 131072: true});
      expect(await pickable(27852, 65536), {32768: true, 65536: true, 131072: true});
      expect(await pickable(27853, 65536), {32768: false, 65536: true, 131072: true});
      expect(find.byTooltip('This chat is too long for 32k. Compact it first.'), findsOneWidget);
      expect(await pickable(60000, 65536), {32768: false, 65536: true, 131072: true});
      expect(await pickable(60000, 131072), {32768: false, 65536: false, 131072: true});
    });

    Future<void> pumpCardExact(WidgetTester tester, bool exact) => tester.pumpWidget(
          ProviderScope(
            overrides: [
              contextRingProvider.overrideWith(
                () => _FixedRing(
                  ContextRingState(
                    tokens: 1000,
                    window: 65536,
                    exact: exact,
                    rows: (instructions: 400, earlier: null, chat: 400, files: 200),
                  ),
                ),
              ),
            ],
            child: MaterialApp(
              theme: buildTheme(Brightness.light),
              home: const Scaffold(body: ContextCard()),
            ),
          ),
        );

    testWidgets('estimated rows are marked', (tester) async {
      await pumpCardExact(tester, false);
      await tester.pump();
      expect(find.text('Estimated counts'), findsOneWidget);
    });

    testWidgets('exact rows carry no mark', (tester) async {
      await pumpCardExact(tester, true);
      await tester.pump();
      expect(find.text('Estimated counts'), findsNothing);
    });

    testWidgets('the earlier row is absent before any compaction', (tester) async {
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            contextRingProvider.overrideWith(
              () => _FixedRing(
                const ContextRingState(
                  tokens: 1000,
                  window: 65536,
                  rows: (instructions: 400, earlier: null, chat: 400, files: 200),
                ),
              ),
            ),
          ],
          child: MaterialApp(
            theme: buildTheme(Brightness.light),
            home: const Scaffold(body: ContextCard()),
          ),
        ),
      );
      await tester.pump();
      expect(find.text('Earlier part (compacted)'), findsNothing);
    });
  });
}

class _FixedRing extends ContextRingNotifier {
  _FixedRing(this._state);

  final ContextRingState _state;

  @override
  ContextRingState build() => _state;
}

class _ToggleRing extends ContextRingNotifier {
  @override
  ContextRingState build() => const ContextRingState(tokens: 2812, window: 65536);

  @override
  void toggleCard() => state = ContextRingState(tokens: 2812, window: 65536, cardOpen: !state.cardOpen);
}

