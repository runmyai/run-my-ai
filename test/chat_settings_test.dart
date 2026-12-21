// The chat settings push (undo limit, undo skip patterns, turned-off skills): sent on bind to the chat's own harness
// session, never to a session that serves another chat. Over the FakeHarnessClient, like the chats tests.
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:runmyai/data/models.dart';
import 'package:runmyai/data/storage.dart';
import 'package:runmyai/state/chat_settings.dart';
import 'package:runmyai/state/chats.dart';
import 'package:runmyai/state/prefs.dart';
import 'package:runmyai/state/providers.dart';

import 'fake_harness_client.dart';

class _Chats extends ChatsNotifier {
  String? harness;

  @override
  String? get harnessChatId => harness;

  @override
  ChatsState build() => ChatsState(
    openId: 'cA',
    chats: [
      ChatInfo(id: 'cA', title: 'A', createdAt: DateTime(2026), updatedAt: DateTime(2026)),
      ChatInfo(id: 'cB', title: 'B', createdAt: DateTime(2026), updatedAt: DateTime(2026)),
    ],
  );
}

void main() {
  late Directory dir;
  late FakeHarnessClient client;
  late ProviderContainer container;
  ChatSettingsNotifier settings() => container.read(chatSettingsProvider.notifier);
  Future<void> settle() => Future<void>.delayed(Duration.zero);

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('runmyai-chat-settings-');
    client = FakeHarnessClient();
    container = ProviderContainer(
      overrides: [
        storageProvider.overrideWithValue(Storage(dir)),
        harnessChatClientProvider.overrideWithValue(client),
        chatsProvider.overrideWith(_Chats.new),
      ],
    );
    container.read(chatSettingsProvider);
    await settle();
  });

  tearDown(() async {
    container.dispose();
    await client.dispose();
    dir.deleteSync(recursive: true);
  });

  test('a bind pushes the undo fields and turned-off skills to the bound session', () async {
    await settings().pushBound(chatId: 'cA', sessionId: 'sess-1');
    expect(client.settingsCalls.single, {
      'sessionId': 'sess-1',
      'undoLimitBytes': 2000000000,
      'undoSkipPatterns': <String>[],
      'skillsDisabled': <String>[],
    });

    container.read(prefsProvider.notifier).setUndoLimitBytes(3000000000);
    container.read(prefsProvider.notifier).setUndoSkipPatterns(['build/']);
    await settings().pushAllNow();
    expect(client.settingsCalls.last['sessionId'], 'sess-1');
    expect(client.settingsCalls.last['undoLimitBytes'], 3000000000);
    expect(client.settingsCalls.last['undoSkipPatterns'], ['build/']);
  });

  test('a fallback-bound chat is never pushed under its chat id, nor to a session serving another chat', () async {
    final chats = container.read(chatsProvider.notifier) as _Chats;
    settings().noteSession('cB', null);
    client.fakeSessionId = 'sess-1';
    chats.harness = 'cA';
    await settings().pushAllNow();
    // (cA, which the harness serves, gets its own push; nothing goes out for cB)
    expect(client.settingsCalls.map((c) => c['sessionId']), everyElement('sess-1'));
    expect(client.settingsCalls, hasLength(1));
    client.settingsCalls.clear();

    chats.harness = 'cB';
    client.fakeSessionId = 'sess-9';
    await settings().pushAllNow();
    expect(client.settingsCalls, isNotEmpty);
    expect(client.settingsCalls.map((c) => c['sessionId']), everyElement('sess-9'), reason: 'the harness provably serves cB now');
  });

  test('forgetChat drops the chat\'s session notes', () async {
    settings().noteSession('cB', 'sess-2');
    expect(container.read(chatSettingsProvider).sessionsForChat('cB'), ['sess-2']);
    settings().forgetChat('cB');
    expect(container.read(chatSettingsProvider).sessionsForChat('cB'), isEmpty);
  });
}
