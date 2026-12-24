// Each model's own thinking: Off, On, or one of its levels, picked on the bulb and sent with its replies.
// Run: flutter test test/thinking_levels_test.dart
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:runmyai/backend/engine_backend.dart';
import 'package:runmyai/data/models.dart';
import 'package:runmyai/data/storage.dart';
import 'package:runmyai/state/chats.dart';
import 'package:runmyai/state/context_ring.dart';
import 'package:runmyai/state/prefs.dart';
import 'package:runmyai/state/providers.dart';
import 'package:runmyai/theme.dart';
import 'package:runmyai/ui/buttons.dart';
import 'package:runmyai/ui/thinking_toggle.dart';

CatalogModel model(String id, ModelThinking thinking, [List<String> levels = const []]) => CatalogModel(
  id: id,
  name: id,
  lab: '',
  parameters: '',
  activeParameters: '',
  madeBy: '',
  country: '',
  released: '',
  type: '',
  input: '',
  output: '',
  maxContext: '',
  files: const [],
  thinking: thinking,
  thinkingLevels: levels,
);

final qwen = model('qwen', ModelThinking.optional, ['low', 'medium', 'xhigh']);
final ling = model('ling', ModelThinking.optional);
final flint = model('flint', ModelThinking.always);

/// The open chat: none, or one with a turn that ran with thinking off.
class _OpenChat extends ChatsNotifier {
  _OpenChat({this.hasTurn = false});
  final bool hasTurn;
  final agreed = <String>[];
  @override
  ChatsState build() => const ChatsState();
  @override
  bool rereadsWith(String choice, {bool whenUnknown = true}) => hasTurn && choice != 'off';
  @override
  void agreeThinking(String choice) => agreed.add(choice);
}

class _Ring extends ContextRingNotifier {
  @override
  ContextRingState build() => const ContextRingState(tokens: 1234);
}

void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('thinking-levels'));
  tearDown(() => dir.deleteSync(recursive: true));

  ProviderContainer container([PrefsData? saved]) {
    final storage = Storage(dir);
    if (saved != null) storage.writePrefs(saved);
    final c = ProviderContainer(
      overrides: [storageProvider.overrideWithValue(storage), chatsProvider.overrideWith(_OpenChat.new)],
    );
    addTearDown(c.dispose);
    return c;
  }

  test('each model starts off, keeps its own choice, and the choice is saved', () {
    final c = container();
    final prefs = c.read(prefsProvider.notifier);
    expect(
      [
        for (final m in [qwen, ling, flint]) c.read(prefsProvider).thinkingChoice(m),
      ],
      ['off', 'off', 'on'],
    );
    prefs.setThinking('qwen', 'medium');
    expect(c.read(prefsProvider).thinkingChoice(qwen), 'medium');
    expect(c.read(prefsProvider).thinkingChoice(ling), 'off', reason: "Qwen's choice is not Ling's");
    prefs.setThinking('ling', 'on');
    expect(c.read(prefsProvider).thinkingFor(qwen), (on: true, effort: 'medium'));
    expect(c.read(prefsProvider).thinkingFor(ling), (on: true, effort: null));
    expect(c.read(prefsProvider).thinkingFor(flint), (on: true, effort: null));
    // Next start: as picked last time.
    final again = container();
    expect(again.read(prefsProvider).thinkingChoice(qwen), 'medium');
    expect(again.read(prefsProvider).thinkingChoice(ling), 'on');
  });

  test('the one on / off setting of older versions: on means on, at the highest level; a choice that no longer '
      'fits the model falls back', () {
    final c = container(const PrefsData(thinking: true));
    expect(c.read(prefsProvider).thinkingChoice(qwen), 'xhigh');
    expect(c.read(prefsProvider).thinkingChoice(ling), 'on');
    final odd = container(const PrefsData(thinkingChoices: {'qwen': 'on', 'ling': 'medium'}));
    expect(odd.read(prefsProvider).thinkingChoice(qwen), 'off');
    expect(odd.read(prefsProvider).thinkingChoice(ling), 'off');
  });

  test('what reaches the engine: on or off, and the level when on', () {
    expect(EngineBackend.thinkingArgs(true, 'low'), {'enable_thinking': true, 'reasoning_effort': 'low'});
    expect(EngineBackend.thinkingArgs(true, null), {'enable_thinking': true});
    expect(EngineBackend.thinkingArgs(false, 'low'), {'enable_thinking': false});
  });

  Future<ProviderContainer> show(WidgetTester tester, CatalogModel m, [ProviderContainer? c]) async {
    final scope = c ?? container();
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: scope,
        child: MaterialApp(
          theme: buildTheme(Brightness.light),
          home: Scaffold(
            body: Center(child: ThinkingToggle(model: m)),
          ),
        ),
      ),
    );
    return scope;
  }

  AppIconButton bulb(WidgetTester tester) => tester.widget<AppIconButton>(find.byKey(const Key('thinking-toggle')));

  testWidgets('a model with levels: the bulb fills a part per level, says it on hover, and the menu picks it', (
    tester,
  ) async {
    final c = await show(tester, qwen);
    expect(bulb(tester).filled, isNull);
    expect(bulb(tester).tooltip, 'Thinking: Off. Click to change.');
    await tester.tap(find.byKey(const Key('thinking-toggle')));
    await tester.pumpAndSettle();
    expect(
      [
        for (final o in ['off', 'low', 'medium', 'xhigh']) find.byKey(Key('thinking-$o')).evaluate().length,
      ],
      [1, 1, 1, 1],
    );
    expect(find.text('XHigh'), findsOneWidget);
    for (final (level, filled, label) in [
      ('low', 0.1 + 0.9 / 3, 'Low'), // the base and a third of the rest
      ('medium', 0.1 + 0.9 * 2 / 3, 'Medium'),
      ('xhigh', 1.0, 'XHigh'),
    ]) {
      if (find.byKey(Key('thinking-$level')).evaluate().isEmpty) {
        await tester.tap(find.byKey(const Key('thinking-toggle')));
        await tester.pumpAndSettle();
      }
      await tester.tap(find.byKey(Key('thinking-$level')));
      await tester.pumpAndSettle();
      expect(c.read(prefsProvider).thinkingChoice(qwen), level);
      expect(bulb(tester).filled, closeTo(filled, 1e-9), reason: level);
      expect(bulb(tester).tooltip, 'Thinking: $label. Click to change.');
    }
    await tester.tap(find.byKey(const Key('thinking-toggle')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('thinking-off')));
    await tester.pumpAndSettle();
    expect(c.read(prefsProvider).thinkingChoice(qwen), 'off');
    expect(bulb(tester).filled, isNull);
  });

  testWidgets('in a chat the change asks first, at any length; Cancel changes nothing', (tester) async {
    final storage = Storage(dir);
    final chats = _OpenChat(hasTurn: true);
    final c = ProviderContainer(
      overrides: [
        storageProvider.overrideWithValue(storage),
        chatsProvider.overrideWith(() => chats),
        contextRingProvider.overrideWith(_Ring.new),
      ],
    );
    addTearDown(c.dispose);
    await show(tester, qwen, c);
    Future<void> pick(String level) async {
      await tester.tap(find.byKey(const Key('thinking-toggle')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(Key('thinking-$level')));
      await tester.pumpAndSettle();
    }

    await pick('low');
    expect(find.text('Change thinking to Low?'), findsOneWidget);
    expect(find.textContaining('(about 1,234 tokens)'), findsOneWidget);
    await tester.tap(find.byKey(const Key('thinking-cancel')));
    await tester.pumpAndSettle();
    expect(c.read(prefsProvider).thinkingChoice(qwen), 'off');
    await pick('low');
    await tester.tap(find.byKey(const Key('thinking-confirm')));
    await tester.pumpAndSettle();
    expect(c.read(prefsProvider).thinkingChoice(qwen), 'low');
    expect(chats.agreed, ['low', 'low'], reason: 'agreed in the box, and kept with the choice');
    // Back to the one the chat ran with: nothing is read again, nothing is asked.
    await pick('off');
    expect(find.byType(AlertDialog), findsNothing);
    expect(c.read(prefsProvider).thinkingChoice(qwen), 'off');
  });

  testWidgets('on / off only: a click switches it; always thinking: lit and fixed', (tester) async {
    final c = await show(tester, ling);
    expect(bulb(tester).tooltip, 'Thinking is off. Click to turn it on.');
    await tester.tap(find.byKey(const Key('thinking-toggle')));
    await tester.pump();
    expect(c.read(prefsProvider).thinkingChoice(ling), 'on');
    expect(bulb(tester).icon, Icons.lightbulb);
    expect(find.byKey(const Key('thinking-off')), findsNothing, reason: 'no menu');
    await show(tester, flint, c);
    expect(bulb(tester).onTap, isNull);
    expect(bulb(tester).icon, Icons.lightbulb);
    expect(bulb(tester).tooltip, 'This model thinks before it answers.');
  });
}
