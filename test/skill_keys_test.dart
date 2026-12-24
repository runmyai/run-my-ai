// Saved skill keys: kind `key` (separate from passwords), pushed by name to
// the harness, Add key dialog in Settings and save_secret by env name.
// Run: flutter test test/skill_keys_test.dart
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:runmyai/data/storage.dart';
import 'package:runmyai/state/chats.dart';
import 'package:runmyai/state/providers.dart';
import 'package:runmyai/state/secrets.dart';
import 'package:runmyai/system/keyring.dart';
import 'package:runmyai/theme.dart';
import 'package:runmyai/ui/settings/passwords_section.dart';

import 'fake_harness_client.dart';

class _FakeKeyring implements KeyringStore {
  String? stored;

  @override
  Future<({String? value, String? error})> lookupStoreKey() async => (value: stored, error: null);

  @override
  Future<void> storeStoreKey(String value) async => stored = value;

  @override
  Future<void> clearStoreKey() async => stored = null;
}

void main() {
  late Directory dir;
  late _FakeKeyring keyring;
  late FakeHarnessClient client;
  late ProviderContainer container;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('runmyai-skill-keys-');
    keyring = _FakeKeyring();
    client = FakeHarnessClient();
    container = ProviderContainer(
      overrides: [
        storageProvider.overrideWithValue(Storage(dir)),
        harnessChatClientProvider.overrideWithValue(client),
        keyringStoreProvider.overrideWithValue(keyring),
      ],
    );
  });
  tearDown(() async {
    container.dispose();
    await client.dispose();
    dir.deleteSync(recursive: true);
  });

  Future<void> settle([int n = 8]) async {
    for (var i = 0; i < n; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  }

  test('saved skill keys are kind key and their names are pushed; passwords are not', () async {
    final seeding = SecretStore(dir: dir, keyring: keyring);
    await seeding.saveNamedEntry(name: 'Password for x', kind: 'password', value: 'pw');
    final notifier = container.read(secretsProvider.notifier);
    await notifier.saveSkillKey(name: 'RUNCOMFY_TOKEN', value: 'secret-value');
    expect(container.read(secretsProvider).entries.map((e) => e.name), containsAll(['Password for x', 'RUNCOMFY_TOKEN']));
    expect(container.read(secretsProvider).entries.firstWhere((e) => e.name == 'RUNCOMFY_TOKEN').kind, 'key');
    expect(client.skillKeyPushes.last, ['RUNCOMFY_TOKEN']);
    // The values never travel to the harness on the push.
    expect(client.skillKeyPushes.expand((e) => e).join(), isNot(contains('secret-value')));
    await settle();
    expect(client.skillKeyPushes.last, ['RUNCOMFY_TOKEN']);
  });

  test('save_secret saves kind key when the AI asks by env name', () async {
    final notifier = container.read(secretsProvider.notifier);
    notifier.saveSecretPrompt = (description) async => (name: description, value: 'tok');
    client.emitEvent({'type': 'secret_save_request', 'id': 's1', 'sessionId': 'sess-1', 'description': 'RUNCOMFY_TOKEN'});
    for (var i = 0; i < 20 && client.secretSaveResponses.isEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
    await settle();
    final entry = container.read(secretsProvider).entries.single;
    expect(entry.kind, 'key');
    expect(client.skillKeyPushes.last, contains('RUNCOMFY_TOKEN'));

    client.emitEvent({'type': 'secret_save_request', 'id': 's2', 'sessionId': 'sess-1', 'description': 'GitHub token'});
    for (var i = 0; i < 20 && client.secretSaveResponses.length < 2; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
    await settle();
    expect(container.read(secretsProvider).entries.firstWhere((e) => e.name == 'GitHub token').kind, 'password');
    expect(client.skillKeyPushes.last, ['RUNCOMFY_TOKEN']);
  });

  testWidgets('Passwords & sign-ins Add key saves a key and pushes its name', (tester) async {
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(theme: buildTheme(Brightness.light), home: const Scaffold(body: PasswordsSection())),
      ),
    );
    await tester.pump();
    await tester.tap(find.byKey(const Key('pw-add-key')));
    await tester.pump();
    expect(find.text('Add key'), findsWidgets);
    await tester.enterText(find.byKey(const Key('add-key-name')), 'MY_SKILL_KEY');
    await tester.enterText(find.byKey(const Key('add-key-value')), 'value-123');
    await tester.pump();
    await tester.tap(find.byKey(const Key('add-key-save')));
    for (var i = 0; i < 20 && container.read(secretsProvider).entries.isEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
      await tester.pump();
    }
    expect(container.read(secretsProvider).entries.single.name, 'MY_SKILL_KEY');
    expect(container.read(secretsProvider).entries.single.kind, 'key');
    expect(client.skillKeyPushes.last, ['MY_SKILL_KEY']);
    expect(find.text('MY_SKILL_KEY'), findsOneWidget);
    expect(find.textContaining('value-123'), findsNothing);
  });
}
