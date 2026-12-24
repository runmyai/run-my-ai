// The encrypted password store, matching and the one-try rule, over a
// fake keyring (the real secret-tool command lines are proved against a
// real gnome-keyring in the container script).
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:runmyai/data/models.dart';
import 'package:runmyai/data/storage.dart';
import 'package:runmyai/state/chats.dart';
import 'package:runmyai/state/jobs.dart';
import 'package:runmyai/state/providers.dart';
import 'package:runmyai/state/chat_settings.dart';
import 'package:runmyai/state/secrets.dart';
import 'package:runmyai/system/keyring.dart';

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

class _FakeKeyring implements KeyringStore {
  String? stored;

  /// When set, lookups fail with this error (locked keyring / D-Bus down).
  String? lookupError;

  /// How often a key was minted into the keyring.
  int storeCalls = 0;

  @override
  Future<({String? value, String? error})> lookupStoreKey() async =>
      lookupError != null ? (value: null, error: lookupError) : (value: stored, error: null);

  @override
  Future<void> storeStoreKey(String value) async {
    storeCalls++;
    stored = value;
  }

  @override
  Future<void> clearStoreKey() async => stored = null;
}

/// No keyring answers (lookup misses, store fails): the master-password fallback.
class _RefusingKeyring implements KeyringStore {
  @override
  Future<({String? value, String? error})> lookupStoreKey() async => (value: null, error: null);

  @override
  Future<void> storeStoreKey(String value) async => throw StateError('no keyring');

  @override
  Future<void> clearStoreKey() async {}
}

void main() {
  late Directory dir;
  late _FakeKeyring keyring;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('runmyai-secrets-');
    keyring = _FakeKeyring();
  });

  tearDown(() => dir.deleteSync(recursive: true));

  SecretStore store({String? Function()? master, String? Function()? newMaster, KeyringStore? withKeyring}) => SecretStore(
    dir: dir,
    keyring: withKeyring ?? keyring,
    masterPassword: master == null ? null : () async => master(),
    newMasterPassword: newMaster == null ? null : () async => newMaster(),
  );

  test('store round trip with a fake keyring; the file never holds the plaintext', () async {
    final first = store(newMaster: () => 'unused-master');
    final entry = await first.saveEntry(
      name: 'Password for github.com',
      kind: 'password',
      program: 'git',
      target: 'github.com',
      value: 'hunter2-secret',
    );
    expect(keyring.stored, isNotNull, reason: 'the store key went to the keyring');
    expect(File('${dir.path}/secrets/secrets.key').existsSync(), isFalse, reason: 'no master-password file while the keyring answers');

    final bytes = File('${dir.path}/secrets/secrets.enc.json').readAsBytesSync();
    expect(utf8.decode(bytes, allowMalformed: true), isNot(contains('hunter2-secret')));

    final second = store();
    expect(await second.unlock(), isTrue);
    expect(second.entries.single.value, 'hunter2-secret');
    expect(second.entries.single.id, entry.id);
    expect(second.findExact('git', 'github.com')?.id, entry.id);
    expect(second.findExact('git', 'gitlab.com'), isNull);
    expect(second.findExact('ssh', 'github.com'), isNull);
  });

  test('master-password fallback: set once, wrong password refused, right one unlocks', () async {
    final refusing = _RefusingKeyring();
    var askedNew = 0;
    final first = store(withKeyring: refusing, newMaster: () {
      askedNew++;
      return 'correct horse battery';
    });
    await first.saveEntry(name: 'n', kind: 'password', program: 'git', target: 'github.com', value: 'v1');
    expect(askedNew, 1);
    expect(File('${dir.path}/secrets/secrets.key').existsSync(), isTrue);
    final keyFile = jsonDecode(File('${dir.path}/secrets/secrets.key').readAsStringSync()) as Map;
    expect(keyFile['params'], {'parallelism': 1, 'memory': 65536, 'iterations': 3, 'hashLength': 32});

    final wrong = store(withKeyring: refusing);
    expect(await wrong.unlockWith('wrong horse'), isFalse);
    expect(wrong.entries, isEmpty);

    final right = store(withKeyring: refusing);
    final sw = Stopwatch()..start();
    expect(await right.unlockWith('correct horse battery'), isTrue, reason: 'unlock() alone is keyring-only; the dialog loop calls unlockWith');
    // ignore: avoid_print
    print('ARGON2ID unlock ms=${sw.elapsedMilliseconds}');
    expect(right.entries.single.value, 'v1');
  });

  test('matching derivation: admin, ssh passphrase, git host, generic', () {
    expect(
      deriveProgramTarget(command: 'sudo apt update', promptTail: '[sudo] password for harin:', userName: 'harin'),
      (program: 'admin', target: 'harin'),
    );
    expect(
      deriveProgramTarget(command: 'pkexec ls', promptTail: 'Password:', userName: 'harin'),
      (program: 'admin', target: 'harin'),
    );
    expect(
      deriveProgramTarget(command: 'ssh git@github.com', promptTail: "Enter passphrase for key '/home/harin/.ssh/id_ed25519':", userName: 'harin'),
      (program: 'ssh', target: '/home/harin/.ssh/id_ed25519'),
    );
    expect(
      deriveProgramTarget(command: 'git fetch', promptTail: "Password for 'https://github.com':", userName: 'harin'),
      (program: 'git', target: 'github.com'),
    );
    expect(
      deriveProgramTarget(command: 'curl https://example.com', promptTail: 'Password:', userName: 'harin'),
      (program: 'curl', target: ''),
    );
    expect(
      deriveProgramTarget(command: '/usr/bin/sudo -k true', promptTail: '[sudo] password for harin:', userName: 'harin'),
      (program: 'admin', target: 'harin'),
    );
  });

  test('entry names come from (program, target) by template', () {
    expect(entryNameFor('admin', 'harin'), 'Admin password for this PC (user harin)');
    expect(entryNameFor('ssh', '/home/harin/.ssh/server'), 'Passphrase of ssh key /home/harin/.ssh/server');
    expect(entryNameFor('git', 'github.com'), 'Password for github.com');
    expect(entryNameFor('curl', ''), 'curl password');
    expect(entryNameFor('', ''), 'Password', reason: 'no leading space for a command-less wait');
    expect(entryNameFor('mytool', '/some/path'), 'mytool password for /some/path');
  });

  test('rejection disables auto-use for that entry+target; saving over re-enables it', () async {
    final s = store(newMaster: () => 'unused-master');
    final entry = await s.saveEntry(name: 'n', kind: 'password', program: 'git', target: 'github.com', value: 'old');
    await s.markRejected(entry.id, 'git', 'github.com');
    expect(s.findExact('git', 'github.com'), isNull, reason: 'not auto-used at that target again');

    final replaced = await s.saveEntry(name: 'n', kind: 'password', program: 'git', target: 'github.com', value: 'new');
    expect(replaced.id, entry.id, reason: 'saving over the exact match replaces it');
    expect(replaced.value, 'new');
    expect(s.findExact('git', 'github.com')?.value, 'new');
    expect(s.entries, hasLength(1));
  });

  test('classification: password prompts show the tick, code prompts do not', () {
    expect(promptShowsSaveTick('[sudo] password for harin:'), isTrue);
    expect(promptShowsSaveTick("Enter passphrase for key '/x':"), isTrue);
    expect(promptShowsSaveTick('Password:'), isTrue);
    expect(promptShowsSaveTick('Enter your code:'), isFalse);
    expect(promptShowsSaveTick('Verification code:'), isFalse);
  });

  group('the waits', () {
    late FakeHarnessClient client;
    late ProviderContainer container;
    late _FakeKeyring fakeKeyring;

    Future<void> settle([int ms = 40]) => Future<void>.delayed(Duration(milliseconds: ms));

    /// Waits until [done]: a save is encrypted and written first, which
    /// takes as long as the PC needs.
    Future<void> until(bool Function() done) async {
      for (var i = 0; i < 500 && !done(); i++) {
        await settle(20);
      }
    }

    SecretsNotifier secrets() => container.read(secretsProvider.notifier);
    SecretsState secretsState() => container.read(secretsProvider);

    setUp(() async {
      client = FakeHarnessClient();
      fakeKeyring = _FakeKeyring();
      container = ProviderContainer(
        overrides: [
          storageProvider.overrideWithValue(Storage(dir)),
          harnessChatClientProvider.overrideWithValue(client),
          chatsProvider.overrideWith(_Chats.new),
          keyringStoreProvider.overrideWithValue(fakeKeyring),
        ],
      );
      addTearDown(container.dispose);
      addTearDown(client.dispose);
      container.read(jobsProvider);
      container.read(chatSettingsProvider);
      container.read(secretsProvider);
      container.read(chatSettingsProvider.notifier).noteSession('cA', 'sess-1');
      await settle();
    });

    Future<void> seedEntry() async {
      final seeding = SecretStore(dir: dir, keyring: fakeKeyring);
      await seeding.saveEntry(name: 'Password for github.com', kind: 'password', program: 'git', target: 'github.com', value: 'saved-value');
    }

    void jobStarted(String jobId, String command) {
      client.emitEvent({
        'type': 'job_started',
        'jobId': jobId,
        'kind': 'command',
        'command': command,
        'sessionId': 'sess-1',
        'startedAt': 1,
        'spoolPath': '${dir.path}/$jobId.out',
      });
    }

    void passwordWait(String jobId, String tail) {
      client.emitEvent({'type': 'job_password_wait', 'jobId': jobId, 'promptTail': tail});
    }

    test('a saved match fills at once, no box, naming the saved password to the harness', () async {
      await seedEntry();
      final seeded = DateTime.now();
      jobStarted('j1', 'git fetch');
      passwordWait('j1', "Password for 'https://github.com':");
      // (the use is recorded last)
      await until(() => secretsState().entries.any((e) => e.lastUsedAt!.isAfter(seeded)));

      expect(client.passwordInputs, [(jobId: 'j1', value: 'saved-value')]);
      expect(client.passwordInputNames, ['Password for github.com']);
      expect(secretsState().askForChat('cA'), isNull);
    });

    test('a rejection (second wait) disables auto-use and the box carries the program text; saving over re-enables', () async {
      await seedEntry();
      jobStarted('j1', 'git fetch');
      passwordWait('j1', "Password for 'https://github.com':");
      await until(() => client.passwordInputs.isNotEmpty);
      expect(client.passwordInputs, [(jobId: 'j1', value: 'saved-value')]);

      passwordWait('j1', "Password for 'https://github.com': Permission denied, please try again.");
      await until(() => secretsState().askForChat('cA') != null);
      var ask = secretsState().askForChat('cA');
      expect(ask, isNotNull);
      expect(ask!.wrongMessage, contains('Permission denied'));
      final entry = secretsState().entries.single;
      expect(entry.uses.single.autoUse, isFalse);

      await secrets().continueTyped('j1', 'typed-replacement', save: true);
      expect(client.passwordInputs.last, (jobId: 'j1', value: 'typed-replacement'));
      expect(
        secretsState().entries.single.value,
        'saved-value',
        reason: 'a ticked value is not saved until the program accepts it',
      );
      client.emitEvent({'type': 'job_finished', 'jobId': 'j1', 'exitCode': 0});
      await until(() => secretsState().entries.single.value == 'typed-replacement');
      final replaced = secretsState().entries.single;
      expect(replaced.value, 'typed-replacement');
      expect(replaced.uses.single.autoUse, isTrue);
    });

    test('no match opens the empty box; Cancel sends password_cancel and closes it', () async {
      jobStarted('j1', 'mystery-tool run');
      passwordWait('j1', 'Password:');
      await until(() => secretsState().askForChat('cA') != null);
      final ask = secretsState().askForChat('cA');
      expect(ask, isNotNull);

      await secrets().cancelAsk('j1');
      expect(client.passwordCancels, ['j1']);
      expect(secretsState().askForChat('cA'), isNull);
    });

    Future<String> seedSecondEntry() async {
      final seeding = SecretStore(dir: dir, keyring: fakeKeyring);
      final entry = await seeding.saveEntry(
        name: 'Admin password for this PC (user harin)',
        kind: 'password',
        program: 'admin',
        target: 'harin',
        value: 'admin-value',
      );
      return entry.id;
    }

    test('no exact match with entries saved starts the hidden pick; its answer fills and records the use', () async {
      await seedEntry();
      final secondId = await seedSecondEntry();
      jobStarted('j1', 'mystery-tool run');
      passwordWait('j1', 'Password:');
      await until(() => client.secretPicks.isNotEmpty);

      expect(client.secretPicks, hasLength(1), reason: 'the pick was asked instead of the box');
      expect(client.secretPicks.single['jobId'], 'j1');
      expect(secretsState().askForChat('cA'), isNull, reason: 'no box while the model picks');

      client.emitEvent({'type': 'secret_pick_done', 'jobId': 'j1', 'entryId': secondId, 'wrongAnswer': false});
      await until(() => secretsState().entries.any((e) => e.id == secondId && e.uses.any((u) => u.program == 'mystery-tool')));
      expect(client.passwordInputs, [(jobId: 'j1', value: 'admin-value')]);
      final entry = secretsState().entries.firstWhere((e) => e.id == secondId);
      expect(entry.uses.map((u) => (u.program, u.target)), contains(('mystery-tool', '')));
    });

    test('a pick answered none falls back to the empty box', () async {
      await seedEntry();
      jobStarted('j1', 'mystery-tool run');
      passwordWait('j1', 'Password:');
      await until(() => client.secretPicks.isNotEmpty);
      expect(client.secretPicks, hasLength(1));

      client.emitEvent({'type': 'secret_pick_done', 'jobId': 'j1', 'entryId': null, 'wrongAnswer': true});
      await until(() => secretsState().askForChat('cA') != null);
      final ask = secretsState().askForChat('cA');
      expect(ask, isNotNull);
      expect(ask, isNotNull);
    });

    test('a secret fill request answers from the store by name; unknown names answer null', () async {
      await seedEntry();
      client.emitEvent({'type': 'secret_fill_request', 'id': 'f1', 'name': 'Password for github.com'});
      await until(() => client.secretFillResponses.isNotEmpty);
      expect(client.secretFillResponses, [(id: 'f1', value: 'saved-value')]);

      client.emitEvent({'type': 'secret_fill_request', 'id': 'f2', 'name': 'NOPE'});
      await until(() => client.secretFillResponses.length == 2);
      expect(client.secretFillResponses.last, (id: 'f2', value: null));
    });

    test('a save-secret offer saves through the pop-up answer only', () async {
      secrets().saveSecretPrompt = (description) async => (name: description, value: 'offered-value');
      client.emitEvent({'type': 'secret_save_request', 'id': 's1', 'sessionId': 'sess-1', 'description': 'GitHub token'});
      await until(() => client.secretSaveResponses.isNotEmpty && secretsState().entries.isNotEmpty);
      expect(client.secretSaveResponses, [(id: 's1', saved: true, name: 'GitHub token')]);
      final saved = secretsState().entries.single;
      expect(saved.name, 'GitHub token');
      expect(saved.value, 'offered-value');
      expect(saved.uses, isEmpty, reason: 'a named entry auto-fills nowhere');

      secrets().saveSecretPrompt = (_) async => null;
      client.emitEvent({'type': 'secret_save_request', 'id': 's2', 'sessionId': 'sess-1', 'description': 'Other'});
      await until(() => client.secretSaveResponses.length == 2);
      expect(client.secretSaveResponses.last, (id: 's2', saved: false, name: null));
      expect(secretsState().entries, hasLength(1), reason: 'Not now saved nothing');
    });

    test('a code prompt hides the tick (typed fill without save)', () async {
      jobStarted('j1', 'auth-cli login');
      passwordWait('j1', 'Enter your code:');
      await until(() => secretsState().askForChat('cA') != null);
      final ask = secretsState().askForChat('cA');
      expect(ask, isNotNull);
      expect(ask!.showTick, isFalse);

      await secrets().continueTyped('j1', '123456', save: true);
      expect(client.passwordInputs, [(jobId: 'j1', value: '123456')]);
      expect(secretsState().entries, isEmpty, reason: 'codes are never saved');
    });

    test('a ticked typo is discarded when the same prompt comes again', () async {
      jobStarted('j1', 'mystery-tool run');
      passwordWait('j1', 'Password:');
      await until(() => secretsState().askForChat('cA') != null);
      await secrets().continueTyped('j1', 'typo-value', save: true);
      expect(secretsState().entries, isEmpty, reason: 'not saved before acceptance');

      passwordWait('j1', 'Password:');
      await until(() => secretsState().askForChat('cA') != null);
      expect(secretsState().askForChat('cA'), isNotNull, reason: 'the retry is asked again');
      client.emitEvent({'type': 'job_password_accepted', 'jobId': 'j1'});
      await settle(80);
      expect(secretsState().entries, isEmpty, reason: 'the rejected ticked value never lands');
    });

    test('the echo-restore signal alone never saves a ticked value; a same prompt after it discards it', () async {
      jobStarted('j1', 'mystery-tool run');
      passwordWait('j1', 'Password:');
      await until(() => secretsState().askForChat('cA') != null);
      await secrets().continueTyped('j1', 'maybe-wrong', save: true);
      // Echo came back (the program read the line) but has not verified
      // it yet: saving here could overwrite a correct saved password
      // with a typo, so nothing lands on this signal alone.
      client.emitEvent({'type': 'job_password_accepted', 'jobId': 'j1'});
      await settle(80);
      expect(secretsState().entries, isEmpty, reason: 'echo restore is not acceptance');

      passwordWait('j1', 'Password:');
      await until(() => secretsState().askForChat('cA') != null);
      final ask = secretsState().askForChat('cA');
      expect(ask, isNotNull);
      expect(ask, isNotNull);
      expect(ask!.wrongMessage, isNotNull, reason: 'the same prompt again is the rejection');
      expect(secretsState().entries, isEmpty, reason: 'the rejected ticked value never landed');
    });

    test('a second prompt for a different target is new, even with the same last line', () async {
      jobStarted('j1', 'ssh git@github.com');
      passwordWait('j1', "Enter passphrase for key '/home/harin/.ssh/id_a':\nPassword:");
      await until(() => secretsState().askForChat('cA') != null);
      await secrets().continueTyped('j1', 'first-value', save: false);
      passwordWait('j1', 'Password:');
      await until(() => secretsState().askForChat('cA') != null);
      final ask = secretsState().askForChat('cA');
      expect(ask, isNotNull);
      expect(ask!.wrongMessage, isNull, reason: 'a different target is a new prompt, not a rejection');
    });

    test('a different second prompt is new: the first ticked fill is saved', () async {
      jobStarted('j1', 'mystery-tool run');
      passwordWait('j1', 'Password:');
      await until(() => secretsState().askForChat('cA') != null);
      await secrets().continueTyped('j1', 'first-value', save: true);

      passwordWait('j1', "Enter passphrase for key '/home/harin/.ssh/id_ed25519':");
      await until(() => secretsState().entries.isNotEmpty && secretsState().askForChat('cA') != null);
      expect(secretsState().entries.single.value, 'first-value', reason: 'the earlier fill stood accepted');
      expect(secretsState().askForChat('cA'), isNotNull, reason: 'the new prompt is asked');
    });

    test('a clean job end saves a ticked fill; a stopped job discards it and drops its ask', () async {
      // (stops first: once a password is saved, the later prompts are filled from it and ask nothing)
      jobStarted('j2', 'mystery-tool run');
      passwordWait('j2', 'Password for other-host:');
      await until(() => secretsState().askForChat('cA') != null);
      expect(secretsState().askForChat('cA')?.jobId, 'j2');
      client.emitEvent({'type': 'job_stopped', 'jobId': 'j2'});
      await settle(80);
      expect(secretsState().askForChat('cA'), isNull, reason: 'a stopped job leaves no ask behind');

      jobStarted('j3', 'mystery-tool run');
      passwordWait('j3', 'Password:');
      await until(() => secretsState().askForChat('cA') != null);
      await secrets().continueTyped('j3', 'dropped-value', save: true);
      client.emitEvent({'type': 'job_stopped', 'jobId': 'j3'});
      await settle(80);
      client.emitEvent({'type': 'job_password_accepted', 'jobId': 'j3'});
      await settle(80);
      expect(secretsState().entries.map((e) => e.value), isNot(contains('dropped-value')));

      jobStarted('j1', 'mystery-tool run');
      passwordWait('j1', 'Password:');
      await until(() => secretsState().askForChat('cA') != null);
      await secrets().continueTyped('j1', 'kept-value', save: true);
      client.emitEvent({'type': 'job_finished', 'jobId': 'j1', 'exitCode': 0});
      // (it is encrypted and written first: that takes as long as the PC needs)
      for (var i = 0; i < 100 && secretsState().entries.isEmpty; i++) {
        await settle(80);
      }
      expect(secretsState().entries.single.value, 'kept-value');
    });

    test('a keyring error at a wait keeps the store file and still asks', () async {
      await seedEntry();
      final fileBefore = File('${dir.path}/secrets/secrets.enc.json').readAsBytesSync();
      fakeKeyring.lookupError = 'The name org.freedesktop.secrets was not provided';
      jobStarted('j1', 'mystery-tool run');
      passwordWait('j1', 'Password:');
      await until(() => secretsState().askForChat('cA') != null);

      expect(secretsState().loadFailed, isTrue, reason: 'the user is told the saved passwords could not be read');
      expect(secretsState().askForChat('cA'), isNotNull, reason: 'typed fills still work');
      await secrets().continueTyped('j1', 'typed-anyway', save: true);
      client.emitEvent({'type': 'job_finished', 'jobId': 'j1', 'exitCode': 0});
      await settle(80);
      expect(client.passwordInputs, [(jobId: 'j1', value: 'typed-anyway')]);
      client.emitEvent({'type': 'job_finished', 'jobId': 'j1', 'exitCode': 0});
      await settle(80);
      expect(File('${dir.path}/secrets/secrets.enc.json').readAsBytesSync(), fileBefore, reason: 'nothing was overwritten or minted');
    });
  });

  test('the master password is not asked for a variable the PC sets itself, nor again right after a Cancel', () async {
    final refusing = _RefusingKeyring();
    await store(withKeyring: refusing, newMaster: () => 'correct horse battery')
        .saveNamedEntry(name: 'MY_KEY', kind: 'password', value: 'v');
    final client = FakeHarnessClient();
    final container = ProviderContainer(
      overrides: [
        storageProvider.overrideWithValue(Storage(dir)),
        harnessChatClientProvider.overrideWithValue(client),
        chatsProvider.overrideWith(_Chats.new),
        keyringStoreProvider.overrideWithValue(refusing),
      ],
    );
    addTearDown(container.dispose);
    addTearDown(client.dispose);
    container.read(secretsProvider);
    var asked = 0;
    container.read(secretsProvider.notifier).masterPrompt = (setting, wrong) async {
      asked++;
      return null;
    };
    Future<String?> fill(String name) async {
      final n = client.secretFillResponses.length;
      client.emitEvent({'type': 'secret_fill_request', 'id': 'f$n', 'name': name});
      for (var i = 0; i < 500 && client.secretFillResponses.length == n; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      return client.secretFillResponses.last.value;
    }

    expect(await fill('PATH'), isNull);
    expect(asked, 0);
    expect(await fill('MY_KEY'), isNull);
    expect(asked, 1);
    expect(await fill('OTHER'), isNull);
    expect(asked, 1, reason: 'closed a moment ago');
  });

  test('a keyring error never mints over an existing store', () async {
    final first = store(newMaster: () => 'unused-master');
    await first.saveEntry(name: 'n', kind: 'password', program: 'git', target: 'github.com', value: 'v1');
    final fileBefore = File('${dir.path}/secrets/secrets.enc.json').readAsBytesSync();

    keyring.lookupError = 'The name org.freedesktop.secrets was not provided';
    final second = store();
    expect(await second.unlock(), isFalse);
    await expectLater(
      second.saveEntry(name: 'x', kind: 'password', program: 'git', target: 'github.com', value: 'evil'),
      throwsStateError,
    );
    expect(keyring.storeCalls, 1, reason: 'only the original seed minted a key');
    expect(File('${dir.path}/secrets/secrets.enc.json').readAsBytesSync(), fileBefore);
  });

  test('a store that fails to decrypt is kept as it is, never overwritten', () async {
    final first = store(newMaster: () => 'unused-master');
    await first.saveEntry(name: 'n', kind: 'password', program: 'git', target: 'github.com', value: 'v1');
    final file = File('${dir.path}/secrets/secrets.enc.json');
    final corrupted = file.readAsStringSync().replaceFirst('data', 'XXXX');
    file.writeAsStringSync(corrupted);

    final second = store();
    expect(await second.unlock(), isTrue, reason: 'the key is fine; only the blob is unreadable');
    expect(second.loadFailed, isTrue);
    await expectLater(
      second.saveEntry(name: 'x', kind: 'password', program: 'git', target: 'github.com', value: 'evil'),
      throwsStateError,
    );
    expect(file.readAsStringSync(), corrupted, reason: 'the unreadable store is kept byte for byte');
  });

  test('a fixed store reloads on the same instance after a failed load', () async {
    final first = store(newMaster: () => 'unused-master');
    await first.saveEntry(name: 'n', kind: 'password', program: 'git', target: 'github.com', value: 'v1');
    final file = File('${dir.path}/secrets/secrets.enc.json');
    final good = file.readAsStringSync();
    final corrupted = good.replaceFirst('data', 'XXXX');
    file.writeAsStringSync(corrupted);

    final second = store();
    expect(await second.unlock(), isTrue);
    expect(second.loadFailed, isTrue);
    await expectLater(
      second.saveEntry(name: 'x', kind: 'password', program: 'git', target: 'github.com', value: 'evil'),
      throwsStateError,
    );
    expect(second.entries, isEmpty, reason: 'a refused save leaves no in-memory entry behind');
    expect(file.readAsStringSync(), corrupted);

    // The user fixes the keyring/file: the same instance must recover
    // without a restart or a Forgot-it reset.
    file.writeAsStringSync(good);
    expect(await second.unlock(), isTrue);
    expect(second.loadFailed, isFalse);
    expect(second.entries.single.value, 'v1');
  });

  test('saving a pop-up name twice replaces by name instead of duplicating', () async {
    final s = store(newMaster: () => 'unused-master');
    final first = await s.saveNamedEntry(name: 'GitHub token', kind: 'password', value: 'first-value');
    final second = await s.saveNamedEntry(name: 'GitHub token', kind: 'password', value: 'second-value');
    expect(second.id, first.id);
    expect(s.entries, hasLength(1));
    expect(s.findByName('GitHub token')?.value, 'second-value');
  });

  test('a save with an empty program carries no use', () async {
    final s = store(newMaster: () => 'unused-master');
    final entry = await s.saveEntry(name: 'n', kind: 'password', program: '', target: '', value: 'v');
    expect(entry.uses, isEmpty);
    expect(s.findExact('', ''), isNull, reason: 'a command-less wait never matches it exactly');
  });

  test('a fresh unlock asks no master password', () async {
    var asked = 0;
    final s = store(master: () {
      asked++;
      return 'whatever';
    });
    expect(await s.unlock(), isFalse);
    expect(asked, 0);
    expect(s.hasWrappedKey, isFalse);
  });

  test('concurrent saves serialize and all land', () async {
    final s = store(newMaster: () => 'unused-master');
    await Future.wait([
      for (var i = 0; i < 3; i++)
        s.saveEntry(name: 'n$i', kind: 'password', program: 'p$i', target: 't$i', value: 'v$i'),
    ]);
    expect(s.entries, hasLength(3));
    final again = store();
    await again.unlock();
    expect(again.entries.map((e) => e.name), containsAll(['n0', 'n1', 'n2']));
  });

  test('remove deletes the entry for good', () async {
    final s = store(newMaster: () => 'unused');
    final entry = await s.saveEntry(name: 'n', kind: 'password', program: 'git', target: 'github.com', value: 'v');
    await s.removeEntry(entry.id);
    expect(s.entries, isEmpty);
    final again = store();
    await again.unlock();
    expect(again.entries, isEmpty);
  });
}
