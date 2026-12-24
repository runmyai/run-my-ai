// The password box and Settings -> Passwords & sign-ins: their exact words,
// the tick's default and visibility, the wrong-password line, Remove
// with its confirm, and in the full app a saved match filled at once.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart' hide EnginePhase;
import 'package:runmyai/backend/backend.dart';
import 'package:runmyai/backend/dummy_backend.dart';
import 'package:runmyai/data/chat_store.dart';
import 'package:runmyai/data/models.dart';
import 'package:runmyai/data/storage.dart';
import 'package:runmyai/state/chats.dart';
import 'package:runmyai/state/providers.dart';
import 'package:runmyai/state/chat_settings.dart';
import 'package:runmyai/state/secrets.dart';
import 'package:runmyai/state/today.dart';
import 'package:runmyai/system/chime.dart';
import 'package:runmyai/system/keyring.dart';
import 'package:runmyai/theme.dart';
import 'package:runmyai/ui/password_box.dart';
import 'package:runmyai/ui/settings/passwords_section.dart';
import 'package:runmyai/ui/shell.dart';
import 'package:runmyai/ui/welcome.dart';

import 'fake_harness_client.dart';

class _Dummy extends DummyBackend {
  @override
  Stream<ReplyEvent> reply({
    required String chatId,
    required ModelFile model,
    required List<ChatMessage> messages,
    required EngineRun run,
    bool thinking = false,
    String? effort,
    int? maxTokens,
  }) => Stream.value(const ReplyText('ok'));
}

/// Counts the sounds instead of playing them.
class _Chime extends Chime {
  _Chime(Ref ref) : super(ref, null, Duration.zero);

  int rings = 0;

  @override
  Future<void> play() async => rings++;
}

class _Today extends TodayNotifier {
  @override
  DateTime build() => DateTime(2026, 12, 15);
}

class _FakeKeyring implements KeyringStore {
  String? stored;

  @override
  Future<({String? value, String? error})> lookupStoreKey() async => (value: stored, error: null);

  @override
  Future<void> storeStoreKey(String value) async => stored = value;

  @override
  Future<void> clearStoreKey() async => stored = null;
}

PasswordAsk ask({required String tail, String? wrong, String program = 'git'}) => PasswordAsk(
  jobId: 'j1',
  chatId: 'cA',
  program: program,
  target: 'github.com',
  promptTail: tail,
  wrongMessage: wrong,
);

void main() {
  group('the box', () {
    testWidgets('password prompt: title, line, tick off by default; Continue carries value and tick', (tester) async {
      String? gotValue;
      bool? gotSave;
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(Brightness.light),
          home: Scaffold(
            body: PasswordBox(
              ask: ask(tail: "Password for 'https://github.com':"),
              onContinue: (v, save) {
                gotValue = v;
                gotSave = save;
              },
              onCancel: () {},
            ),
          ),
        ),
      );
      expect(find.text('Enter your password'), findsOneWidget);
      expect(find.text('git is asking for your password.'), findsOneWidget);
      expect(find.text('Remember this password'), findsOneWidget);
      expect(tester.widget<Checkbox>(find.byKey(const Key('pw-save-tick'))).value, isFalse);

      await tester.enterText(find.byKey(const Key('pw-field')), 'typed-value');
      await tester.tap(find.byKey(const Key('pw-save-tick-row')));
      await tester.pump();
      expect(tester.widget<Checkbox>(find.byKey(const Key('pw-save-tick'))).value, isTrue);
      await tester.tap(find.byKey(const Key('pw-box-continue')));
      await tester.pump();
      expect(gotValue, 'typed-value');
      expect(gotSave, isTrue);
    });

    testWidgets('code prompt: code title and line, no tick', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(Brightness.light),
          home: Scaffold(body: PasswordBox(ask: ask(tail: 'Enter your code:'), onContinue: (_, _) {}, onCancel: () {})),
        ),
      );
      expect(find.text('Enter the code'), findsOneWidget);
      expect(find.text('git is asking for a code.'), findsOneWidget);
      expect(find.text('Code'), findsOneWidget, reason: 'the field label is Code for a one-time code');
      expect(find.byKey(const Key('pw-save-tick')), findsNothing);
    });

    testWidgets('an empty program falls back to the settled waiting line', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(Brightness.light),
          home: Scaffold(body: PasswordBox(ask: ask(tail: 'Password:', program: ''), onContinue: (_, _) {}, onCancel: () {})),
        ),
      );
      expect(find.text('A command is waiting for a password.'), findsOneWidget);
      expect(find.text('Password'), findsOneWidget, reason: 'the field label is Password');
    });

    testWidgets('Enter never sends an empty value', (tester) async {
      String? gotValue;
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(Brightness.light),
          home: Scaffold(
            body: PasswordBox(
              ask: ask(tail: 'Password:'),
              onContinue: (v, _) => gotValue = v,
              onCancel: () {},
            ),
          ),
        ),
      );
      await tester.tap(find.byKey(const Key('pw-field')));
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(gotValue, isNull, reason: 'an empty Enter sends nothing');

      await tester.enterText(find.byKey(const Key('pw-field')), '   ');
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(gotValue, isNull, reason: 'a whitespace-only Enter sends nothing');
      await tester.tap(find.byKey(const Key('pw-box-continue')));
      await tester.pump();
      expect(gotValue, isNull, reason: 'Continue is disabled for whitespace-only text');
      await tester.tap(find.byKey(const Key('pw-box-continue')));
      await tester.pump();
      expect(gotValue, isNull, reason: 'Continue stays disabled for whitespace-only text');
    });

    testWidgets('a rejected fill re-shows the box with the program\'s own text', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(Brightness.light),
          home: Scaffold(
            body: PasswordBox(
              ask: ask(tail: "Password for 'https://github.com':", wrong: "Password for 'https://github.com': Permission denied, please try again."),
              onContinue: (_, _) {},
              onCancel: () {},
            ),
          ),
        ),
      );
      expect(
        find.text("That didn't work: Password for 'https://github.com': Permission denied, please try again."),
        findsOneWidget,
      );
    });

    testWidgets('the master unlock dialog carries its exact words and the wrong-password line', (tester) async {
      ({String? password, bool forgot})? result;
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(Brightness.light),
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () async {
                  result = await showMasterPasswordDialog(context, setting: false, wrong: true);
                },
                child: const Text('open'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pump();
      expect(find.text('Enter your master password'), findsOneWidget);
      expect(find.text('Run My AI needs it to use your saved passwords.'), findsOneWidget);
      expect(find.text("That's not the right password."), findsOneWidget);
      await tester.enterText(find.byKey(const Key('master-pw-field')), 'pw123');
      await tester.pump();
      await tester.tap(find.byKey(const Key('master-pw-ok')));
      await tester.pump();
      expect(result?.password, 'pw123');
      expect(result?.forgot, isFalse);
    });

    testWidgets('the set dialog asks twice and refuses a mismatch', (tester) async {
      ({String? password, bool forgot})? result;
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(Brightness.light),
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () async {
                  result = await showMasterPasswordDialog(context, setting: true);
                },
                child: const Text('open'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pump();
      expect(find.text('Set a master password'), findsOneWidget);
      expect(find.text('Master password again'), findsOneWidget);
      await tester.enterText(find.byKey(const Key('master-pw-field')), 'abc12345');
      await tester.enterText(find.byKey(const Key('master-pw-confirm-field')), 'abc99999');
      await tester.pump();
      expect(find.text("Those passwords don't match."), findsOneWidget);
      await tester.tap(find.byKey(const Key('master-pw-ok')));
      await tester.pump();
      expect(result, isNull, reason: 'a mismatch never submits');
      await tester.enterText(find.byKey(const Key('master-pw-confirm-field')), 'abc12345');
      await tester.pump();
      await tester.tap(find.byKey(const Key('master-pw-ok')));
      await tester.pump();
      expect(result?.password, 'abc12345');
    });

    testWidgets('forgot password: confirm resets, cancel keeps the dialog', (tester) async {
      ({String? password, bool forgot})? result;
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(Brightness.light),
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () async {
                  result = await showMasterPasswordDialog(context, setting: false);
                },
                child: const Text('open'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pump();
      expect(find.text('Forgot it?'), findsOneWidget);
      await tester.tap(find.byKey(const Key('master-pw-forgot')));
      await tester.pump();
      expect(find.text('Start over?'), findsOneWidget);
      await tester.tap(find.byKey(const Key('master-reset-cancel')));
      await tester.pump();
      expect(find.text('Enter your master password'), findsOneWidget, reason: 'still on the unlock dialog');
      await tester.tap(find.byKey(const Key('master-pw-forgot')));
      await tester.pump();
      await tester.tap(find.byKey(const Key('master-reset-confirm')));
      await tester.pump();
      expect(result?.forgot, isTrue);
      expect(result?.password, isNull);
    });

    testWidgets('the save pop-up: toggle uses the last message (masked), typed fields save what was typed', (tester) async {
      ({String name, String value})? result;
      var answered = false;
      Future<void> openDialog() async {
        await tester.pumpWidget(
          MaterialApp(
            theme: buildTheme(Brightness.light),
            home: Scaffold(
              body: Builder(
                builder: (context) => TextButton(
                  onPressed: () async {
                    result = await showSaveSecretDialog(context, description: 'GitHub token', lastUserText: 'last-message-secret');
                    answered = true;
                  },
                  child: const Text('open'),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('open'));
        await tester.pump();
      }

      await openDialog();
      expect(find.text('Save this password?'), findsOneWidget);
      expect(find.text('GitHub token'), findsOneWidget, reason: 'the offered name is prefilled');
      expect(find.text('Use the password from your last message'), findsOneWidget);
      expect(find.byKey(const Key('save-secret-value')), findsOneWidget, reason: 'the typed field shows first');

      await tester.tap(find.byKey(const Key('save-secret-last-row')));
      await tester.pump();
      expect(find.byKey(const Key('save-secret-value-masked')), findsOneWidget, reason: 'the last message shows masked');
      expect(
        tester.widget<TextField>(find.byKey(const Key('save-secret-value-masked'))).obscureText,
        isTrue,
        reason: 'the value itself is never printed readable',
      );
      await tester.tap(find.byKey(const Key('save-secret-save')));
      await tester.pump();
      expect(answered, isTrue);
      expect(result, (name: 'GitHub token', value: 'last-message-secret'));

      result = null;
      answered = false;
      await openDialog();
      await tester.enterText(find.byKey(const Key('save-secret-value')), 'typed-offered');
      await tester.pump();
      await tester.tap(find.byKey(const Key('save-secret-save')));
      await tester.pump();
      expect(result, (name: 'GitHub token', value: 'typed-offered'));

      result = null;
      answered = false;
      await openDialog();
      await tester.tap(find.byKey(const Key('save-secret-not-now')));
      await tester.pump();
      expect(answered, isTrue);
      expect(result, isNull, reason: 'Not now saves nothing');
    });
  });

  group('settings', () {
    late Directory dir;
    late _FakeKeyring keyring;
    late ProviderContainer container;

    setUp(() async {
      dir = Directory.systemTemp.createTempSync('runmyai-pw-settings-');
      keyring = _FakeKeyring();
      final seeding = SecretStore(dir: dir, keyring: keyring);
      await seeding.saveEntry(
        name: 'Password for github.com',
        kind: 'password',
        program: 'git',
        target: 'github.com',
        value: 'saved-value',
      );
      container = ProviderContainer(
        overrides: [
          storageProvider.overrideWithValue(Storage(dir)),
          harnessChatClientProvider.overrideWithValue(FakeHarnessClient()),
          keyringStoreProvider.overrideWithValue(keyring),
        ],
      );
      addTearDown(container.dispose);
    });

    tearDown(() => dir.deleteSync(recursive: true));

    testWidgets('the list shows the entry; Remove asks with its confirm and deletes', (tester) async {
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(theme: buildTheme(Brightness.light), home: const Scaffold(body: PasswordsSection())),
        ),
      );
      for (var i = 0; i < 4; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 60)));
        await tester.pump();
      }
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 60)));
      await tester.pump();
      expect(
        find.text('Passwords and keys Run My AI can type in for you. The model never sees them.'),
        findsOneWidget,
      );
      expect(find.text('Password for github.com'), findsOneWidget);
      expect(find.textContaining('git · github.com'), findsOneWidget);
      expect(find.textContaining('saved-value'), findsNothing, reason: 'values are never shown');

      await tester.tap(find.byKey(const Key('pw-remove-0')));
      await tester.pump();
      expect(find.text('Remove "Password for github.com"? Commands will ask for it again.'), findsOneWidget);
      await tester.tap(find.byKey(const Key('pw-remove-cancel')));
      await tester.pump();
      expect(container.read(secretsProvider).entries, hasLength(1));

      await tester.tap(find.byKey(const Key('pw-remove-0')));
      await tester.pump();
      await tester.tap(find.byKey(const Key('pw-remove-confirm')));
      for (var i = 0; i < 20 && container.read(secretsProvider).entries.isNotEmpty; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 40)));
        await tester.pump();
      }
      expect(container.read(secretsProvider).entries, isEmpty);
    });
  });

  group('in the app', () {
    late Directory dir;
    late FakeHarnessClient client;
    late _FakeKeyring keyring;
    late ProviderContainer container;

    const file = ModelFile(id: 'dummy/test', quantization: 'q', sizeBytes: 1);

    Future<void> pumpApp(WidgetTester tester) async {
      tester.view.physicalSize = const Size(1600, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final storage = Storage(dir)
        ..writeFirstRun(const {'welcomeShown': true, 'sharingAsked': true, 'storeHintClosed': true, 'firstMessageSent': true})
        ..writeLibrary(const LibraryData(downloaded: {'dummy/test'}, picked: 'dummy/test'));
      final store = (await tester.runAsync(() => ChatStore.open(dir)))!;
      addTearDown(() => tester.runAsync(store.close));
      client = FakeHarnessClient();
      keyring = _FakeKeyring();
      await tester.runAsync(() async {
        final seeding = SecretStore(dir: dir, keyring: keyring);
        await seeding.saveEntry(
          name: 'Password for github.com',
          kind: 'password',
          program: 'git',
          target: 'github.com',
          value: 'saved-value',
        );
      });
      container = ProviderContainer(
        overrides: [
          storageProvider.overrideWithValue(storage),
          chatStoreProvider.overrideWithValue(store),
          backendProvider.overrideWithValue(_Dummy()),
          foldersProvider.overrideWith(() => FakeFolders('${dir.path}/main')),
          todayProvider.overrideWith(_Today.new),
          harnessChatClientProvider.overrideWithValue(client),
          keyringStoreProvider.overrideWithValue(keyring),
          chimeProvider.overrideWith(_Chime.new),
        ],
      );
      addTearDown(container.dispose);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(theme: buildTheme(Brightness.light), home: const FirstRunGate(child: Shell())),
        ),
      );
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 80)));
      await tester.pump();
    }

    Future<void> closeApp(WidgetTester tester) async {
      // (a password's last use is still being saved)
      for (var i = 0; i < 10; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pump();
      }
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 1));
    }

    setUp(() {
      dir = Directory.systemTemp.createTempSync('runmyai-pw-ui-');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('window_manager'),
        (_) async => false,
      );
    });

    tearDown(() => dir.deleteSync(recursive: true));

    testWidgets('a saved match fills at once: no card, no box, the line stays usable', (tester) async {
      await pumpApp(tester);
      final chats = container.read(chatsProvider.notifier);
      final safety = container.read(chatSettingsProvider.notifier);
      await tester.runAsync(() async {
        expect(await chats.send('hello', file), isTrue);
      });
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 120)));
      await tester.pump();
      final chatId = container.read(chatsProvider).openId!;
      safety.noteSession(chatId, chatId);
      client.emitEvent({
        'type': 'job_started',
        'jobId': 'j1',
        'kind': 'command',
        'command': 'git fetch',
        'sessionId': chatId,
        'startedAt': 1,
        'spoolPath': '${dir.path}/j1.out',
      });
      client.emitEvent({
        'type': 'job_password_wait',
        'jobId': 'j1',
        'promptTail': "Password for 'https://github.com':",
      });
      for (var i = 0; i < 20 && client.passwordInputs.isEmpty; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
        await tester.pump();
      }

      expect(client.passwordInputs, [(jobId: 'j1', value: 'saved-value')]);
      expect(container.read(secretsProvider).askForChat(chatId), isNull);
      expect(find.byKey(const Key('pw-box-title')), findsNothing);
      expect((container.read(chimeProvider) as _Chime).rings, 0, reason: 'nothing waits for the user');
      expect(tester.widget<TextField>(find.byKey(const Key('message-box'))).enabled, isTrue);
      await closeApp(tester);
    });

    testWidgets('an ask for another chat gets its box when that chat opens', (tester) async {
      Future<void> waitReplyEnd() async {
        for (var i = 0; i < 40 && container.read(chatsProvider).replyingId != null; i++) {
          await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
          await tester.pump();
        }
      }

      await pumpApp(tester);
      final chats = container.read(chatsProvider.notifier);
      final safety = container.read(chatSettingsProvider.notifier);
      await tester.runAsync(() async {
        expect(await chats.send('hello', file), isTrue);
      });
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 120)));
      await tester.pump();
      await waitReplyEnd();
      final chatA = container.read(chatsProvider).openId!;
      // A second chat to switch to (seeded in state: the switch itself is
      // what is under test, not creating a chat).
      final withB = container.read(chatsProvider);
      final chatB = ChatInfo(
        id: 'chat-b',
        title: 'B',
        createdAt: DateTime(2026, 12, 15),
        updatedAt: DateTime(2026, 12, 15),
      );
      // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
      chats.state = withB.copyWith(chats: [...withB.chats, chatB], openId: () => chatB.id, open: () => null);
      await tester.pump();
      expect(container.read(chatsProvider).openId, chatB.id);

      safety.noteSession(chatA, 'sess-a');
      client.emitEvent({
        'type': 'job_started',
        'jobId': 'j9',
        'kind': 'command',
        'command': 'mystery-tool run',
        'sessionId': 'sess-a',
        'startedAt': 1,
        'spoolPath': '${dir.path}/j9.out',
      });
      client.emitEvent({'type': 'job_password_wait', 'jobId': 'j9', 'promptTail': 'Password:'});
      for (var i = 0; i < 20 && client.secretPicks.isEmpty; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
        await tester.pump();
      }
      expect(client.secretPicks, hasLength(1), reason: 'entries exist, so the model picks first');
      // The pick answers none: the empty box is the fallback, for chat A.
      client.emitEvent({'type': 'secret_pick_done', 'jobId': 'j9', 'entryId': null, 'wrongAnswer': false});
      for (var i = 0; i < 20 && container.read(secretsProvider).askForChat(chatA) == null; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
        await tester.pump();
      }
      expect(container.read(secretsProvider).askForChat(chatA), isNotNull);
      expect(find.byKey(const Key('pw-box-title')), findsNothing, reason: 'no box while chat A is not open');
      expect(
        tester.widget<TextField>(find.byKey(const Key('message-box'))).enabled,
        isTrue,
        reason: 'the open chat box is not disabled by another chat ask',
      );

      await tester.runAsync(() => chats.open(chatA));
      for (var i = 0; i < 20 && find.byKey(const Key('pw-box-title')).evaluate().isEmpty; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
        await tester.pump();
      }
      expect(find.byKey(const Key('pw-box-title')), findsOneWidget, reason: 'the box follows the open chat');
      expect(tester.widget<TextField>(find.byKey(const Key('message-box'))).enabled, isFalse);

      await tester.tap(find.byKey(const Key('pw-box-cancel')));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 80)));
      await tester.pump();
      expect(client.passwordCancels, ['j9']);
      expect(container.read(secretsProvider).askForChat(chatA), isNull);
      expect(tester.widget<TextField>(find.byKey(const Key('message-box'))).enabled, isTrue);
      await closeApp(tester);
    });
  });
}
