// The safety surface state: SafetyPrefs defaults and persistence, the
// set_safety push (bind + every change, whole snapshot), the card queue
// (one at a time, withdrawn, Full access, Stop), the Always list, and the
// background-chat marker. Over the FakeHarnessClient, like the chats tests.
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:runmyai/data/models.dart';
import 'package:runmyai/data/storage.dart';
import 'package:runmyai/state/chats.dart';
import 'package:runmyai/state/notifications.dart';
import 'package:runmyai/state/prefs.dart';
import 'package:runmyai/state/providers.dart';
import 'package:runmyai/state/safety.dart';
import 'package:runmyai/system/chime.dart';

import 'fake_harness_client.dart';

class _Chats extends ChatsNotifier {
  @override
  ChatsState build() => ChatsState(
    openId: 'cA',
    chats: [
      ChatInfo(id: 'cA', title: 'A', createdAt: DateTime(2026), updatedAt: DateTime(2026)),
      ChatInfo(id: 'cB', title: 'B', createdAt: DateTime(2026), updatedAt: DateTime(2026)),
    ],
  );
}

class _Platform implements NotificationsPlatform {
  bool focused = true;
  final popups = <String>[];

  @override
  bool isFocused() => focused;

  @override
  Future<void> showPopup(String summary, String body, {required String chatId, required void Function() onOpen}) async {
    popups.add(summary);
  }

  @override
  Future<void> flash() async {}
}

class _Chime extends Chime {
  _Chime(Ref ref) : super(ref, null, Duration.zero);

  int needsYouRings = 0;

  @override
  void needsYou() => needsYouRings++;
}

Map<String, Object?> requestEvent(
  String id, {
  String session = 'sess-1',
  String kind = 'read',
  String place = '/outside',
  String? path,
  String? host,
  String command = 'cat /outside/x.txt',
}) => {
  'type': 'permission_request',
  'id': id,
  'jobId': 'job-$id',
  'sessionId': session,
  'kind': kind,
  'place': place,
  'path': ?path,
  'host': ?host,
  'commandLabel': command,
};

void main() {
  late Directory dir;
  late FakeHarnessClient client;
  late _Platform platform;
  late _Chime chime;
  late ProviderContainer container;

  Future<void> settle([int ms = 30]) => Future<void>.delayed(Duration(milliseconds: ms));
  SafetyNotifier safety() => container.read(safetyProvider.notifier);
  SafetyState safetyState() => container.read(safetyProvider);

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('runmyai-safety-');
    client = FakeHarnessClient();
    platform = _Platform();
    container = ProviderContainer(
      overrides: [
        storageProvider.overrideWithValue(Storage(dir)),
        harnessChatClientProvider.overrideWithValue(client),
        chatsProvider.overrideWith(_Chats.new),
        notificationsPlatformProvider.overrideWithValue(platform),
        chimeProvider.overrideWith((ref) => chime = _Chime(ref)),
      ],
    );
    container.read(safetyProvider);
    await settle();
  });

  tearDown(() async {
    container.dispose();
    await client.dispose();
    dir.deleteSync(recursive: true);
  });

  test('defaults: switches 1-5 free, 6-16 ask; Ask when needed; nothing always allowed', () {
    final prefs = safetyState().prefs;
    expect(prefs.switches, [false, false, false, false, false, true, true, true, true, true, true, true, true, true, true, true]);
    expect(prefs.offline, isFalse);
    expect(prefs.alwaysAllow, isEmpty);
    expect(prefs.modeFor('any-chat'), SafetyMode.askWhenNeeded);
    expect(safetyState().waitingForChat('cA'), isFalse);
  });

  test('switches, mode and Always list survive a prefs reload', () async {
    safety().noteSession('cA', 'sess-1');
    safety().setSwitch(5, asks: false); // switch 6 becomes Free
    safety().setMode('cA', SafetyMode.full);
    safety().addAlways((kind: 'website', value: 'example.com'));
    await settle();

    final reloaded = ProviderContainer(
      overrides: [
        storageProvider.overrideWithValue(Storage(dir)),
        harnessChatClientProvider.overrideWithValue(FakeHarnessClient()),
        chatsProvider.overrideWith(_Chats.new),
      ],
    );
    addTearDown(reloaded.dispose);
    final prefs = reloaded.read(safetyProvider).prefs;
    expect(prefs.switches[5], isFalse);
    expect(prefs.modeFor('cA'), SafetyMode.full);
    expect(prefs.modeFor('cB'), SafetyMode.askWhenNeeded);
    expect(prefs.alwaysAllow, [(kind: 'website', value: 'example.com')]);
  });

  test('push sends the whole snapshot for the bound session, undo fields inside it, extra-fields seam on top', () async {
    safety().noteSession('cA', 'sess-1');
    await safety().pushBound(chatId: 'cA', sessionId: 'sess-1');
    expect(client.safetyCalls, hasLength(1));
    final call = client.safetyCalls.single;
    expect(call['sessionId'], 'sess-1');
    expect(call['mode'], 'ask_when_needed');
    expect(call['switches'], ['free', 'free', 'free', 'free', 'free', 'asks', 'asks', 'asks', 'asks', 'asks', 'asks', 'asks', 'asks', 'asks', 'asks', 'asks']);
    expect(call['offline'], isFalse);
    expect(call['alwaysAllow'], isEmpty);
    // The undo fields ride the one full push (no separate minimal push).
    expect(call['undoLimitBytes'], 2000000000);
    expect(call['undoSkipPatterns'], isEmpty);

    container.read(prefsProvider.notifier).setUndoLimitBytes(3000000000);
    container.read(prefsProvider.notifier).setUndoSkipPatterns(['build/']);
    await safety().pushBound(chatId: 'cA', sessionId: 'sess-1');
    expect(client.safetyCalls.last['undoLimitBytes'], 3000000000);
    expect(client.safetyCalls.last['undoSkipPatterns'], ['build/']);

    safety().extraFields = () => {'undoLimitBytes': 12345};
    await safety().pushBound(chatId: 'cA', sessionId: 'sess-1');
    expect(client.safetyCalls.last['undoLimitBytes'], 12345, reason: 'the seam wins over the undo fields');
  });

  test('the short model name is the one the app already uses, for every catalog model today', () {
    CatalogModel model(String name) => CatalogModel(
      id: name,
      name: name,
      lab: 'x',
      parameters: '1B',
      activeParameters: '1B',
      madeBy: '',
      country: '',
      released: '',
      type: '',
      input: '',
      output: '',
      maxContext: '',
      files: const [],
    );
    // The catalog as shipped (engine_backend.dart): Ling 3.0 Flash, Flint 40B, Qwen3.8 Flash Next.
    expect(shortModelName(model('Ling 3.0 Flash')), 'Ling');
    expect(shortModelName(model('Flint 40B')), 'Flint');
    expect(shortModelName(model('Qwen3.8 Flash Next')), 'Qwen');
    expect(shortModelName(model('Qwen4 Something')), 'Qwen');
    expect(shortModelName(null), 'The model');
  });

  test('removeAllAlways clears the list and the next push carries the empty list', () async {
    safety().noteSession('cA', 'sess-1');
    safety().addAlways((kind: 'website', value: 'example.com'));
    safety().addAlways((kind: 'read', value: '/outside'));
    safety().removeAllAlways();
    await settle();
    expect(safetyState().prefs.alwaysAllow, isEmpty);
    expect(client.safetyCalls.last['alwaysAllow'], isEmpty);
  });

  test('cards queue one at a time; answering the head sends the decision and advances', () async {
    safety().noteSession('cA', 'sess-1');
    client.emitEvent(requestEvent('p1'));
    client.emitEvent(requestEvent('p2', command: 'cat /etc/hosts'));
    await settle();

    expect(safetyState().waitingForChat('cA'), isTrue);
    expect(safetyState().headForChat('cA')?.id, 'p1');
    expect(safetyState().cardsForChat('cA').map((c) => c.id), ['p1', 'p2']);

    safety().answer('p1', 'allow_once');
    expect(client.permissionResponses, [(id: 'p1', decision: 'allow_once')]);
    expect(safetyState().headForChat('cA')?.id, 'p2');
    expect(safetyState().waitingForChat('cA'), isTrue);

    safety().answer('p2', 'deny');
    expect(client.permissionResponses.last, (id: 'p2', decision: 'deny'));
    expect(safetyState().waitingForChat('cA'), isFalse);
  });

  test('always adds the row (host for website kinds), persists it, and the next push carries it; remove deletes it', () async {
    safety().noteSession('cA', 'sess-1');
    client.emitEvent(requestEvent('p1', kind: 'website', place: 'api.example.com', host: 'api.example.com'));
    await settle();
    safety().answer('p1', 'always');
    expect(client.permissionResponses, [(id: 'p1', decision: 'always')]);
    expect(safetyState().prefs.alwaysAllow, [(kind: 'website', value: 'api.example.com')]);

    await settle();
    client.safetyCalls.clear();
    await safety().pushBound(chatId: 'cA', sessionId: 'sess-1');
    expect(client.safetyCalls.single['alwaysAllow'], [
      {'kind': 'website', 'value': 'api.example.com'},
    ]);

    safety().removeAlways((kind: 'website', value: 'api.example.com'));
    await settle();
    expect(safetyState().prefs.alwaysAllow, isEmpty);
    expect(client.safetyCalls.last['alwaysAllow'], isEmpty);
  });

  test('permission_withdrawn removes the card with no decision sent', () async {
    safety().noteSession('cA', 'sess-1');
    client.emitEvent(requestEvent('p1'));
    await settle();
    expect(safetyState().waitingForChat('cA'), isTrue);

    client.emitEvent({'type': 'permission_withdrawn', 'id': 'p1', 'sessionId': 'sess-1'});
    await settle();
    expect(safetyState().waitingForChat('cA'), isFalse);
    expect(client.permissionResponses, isEmpty);
  });

  test('switching the chat to Full access drops its waiting cards (no answer sent) and pushes full', () async {
    safety().noteSession('cA', 'sess-1');
    client.emitEvent(requestEvent('p1'));
    await settle();
    expect(safetyState().waitingForChat('cA'), isTrue);

    safety().setMode('cA', SafetyMode.full);
    await settle();
    expect(safetyState().waitingForChat('cA'), isFalse);
    expect(client.permissionResponses, isEmpty);
    expect(client.safetyCalls.last['mode'], 'full');
  });

  test('dropping a chat\'s cards (Stop) sends no decision', () async {
    safety().noteSession('cA', 'sess-1');
    client.emitEvent(requestEvent('p1'));
    await settle();
    safety().dropCardsForChat('cA');
    expect(safetyState().waitingForChat('cA'), isFalse);
    expect(client.permissionResponses, isEmpty);
  });

  test('a card for a background chat marks it needs-you and rings when unfocused', () async {
    platform.focused = false;
    safety().noteSession('cB', 'sess-2');
    client.emitEvent(requestEvent('p7', session: 'sess-2'));
    await settle(80);

    expect(container.read(notificationsProvider)['cB'], NeedsYouKind.permission);
    expect(platform.popups, isNotEmpty);
    expect(chime.needsYouRings, 1);
    expect(safetyState().waitingForChat('cB'), isTrue);
    expect(safetyState().waitingForChat('cA'), isFalse);
  });

  test('pending cards from the set_safety reply are ingested once (dedupe by id)', () async {
    safety().noteSession('cA', 'sess-1');
    client.nextSafetyPending = [
      {
        'type': 'permission_request',
        'id': 'p9',
        'jobId': 'job-p9',
        'sessionId': 'sess-1',
        'kind': 'read',
        'place': '/outside',
        'commandLabel': 'cat /outside/x.txt',
      },
    ];
    await safety().pushBound(chatId: 'cA', sessionId: 'sess-1');
    await settle();
    expect(safetyState().cardsForChat('cA').map((c) => c.id), ['p9']);

    await safety().pushBound(chatId: 'cA', sessionId: 'sess-1');
    await settle();
    expect(safetyState().cardsForChat('cA').map((c) => c.id), ['p9'], reason: 'still one card, not two');
  });
}
