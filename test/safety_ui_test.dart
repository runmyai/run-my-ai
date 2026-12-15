// The permission card and its place in the chat: buttons per mode, the
// footer only with Always, the unboxed card's own buttons; and in the
// full app — the message box disabled while a card waits (enabled again
// after the answer), Stop dropping the card with no decision, and the
// mode picker under the box answering a waiting card by switching to
// Full access.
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
import 'package:runmyai/state/safety.dart';
import 'package:runmyai/state/today.dart';
import 'package:runmyai/theme.dart';
import 'package:runmyai/ui/safety_card.dart';
import 'package:runmyai/ui/settings/safety_section.dart';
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

class _Today extends TodayNotifier {
  @override
  DateTime build() => DateTime(2026, 12, 15);
}

PermissionCard card({
  String kind = 'read',
  String place = '/outside',
  String? path,
  String? host,
  String? program,
  String command = 'cat /outside/x.txt',
  String? text,
}) => PermissionCard(
  id: 'p1',
  jobId: 'j1',
  sessionId: 'sess-1',
  kind: kind,
  place: place,
  path: path,
  host: host,
  program: program,
  commandLabel: command,
  text: text,
);

void main() {
  group('the card widget', () {
    Future<String?> pumpCard(
      WidgetTester tester, {
      required PermissionCard theCard,
      required SafetyMode mode,
      String model = 'Qwen',
    }) async {
      String? decision;
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(Brightness.light),
          home: Scaffold(
            body: PermissionCardWidget(
              card: theCard,
              mode: mode,
              modelName: model,
              onDecision: (d) => decision = d,
            ),
          ),
        ),
      );
      return decision;
    }

    testWidgets('Ask when needed: Allow once / Always allow / Don\'t allow, footer, title and Asked by', (tester) async {
      final seen = <String>[];
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(Brightness.light),
          home: Scaffold(
            body: PermissionCardWidget(
              card: card(path: '/outside/x.txt'),
              mode: SafetyMode.askWhenNeeded,
              modelName: 'Qwen',
              onDecision: seen.add,
            ),
          ),
        ),
      );
      expect(find.byKey(const Key('permission-title')), findsOneWidget);
      expect(find.text('Allow Qwen to read files in /outside?'), findsOneWidget);
      expect(find.text('Asked by: cat /outside/x.txt'), findsOneWidget);
      expect(find.text('Applies to all chats. You can change this in Settings.'), findsOneWidget);

      await tester.tap(find.byKey(const Key('permission-always')));
      await tester.pump();
      expect(seen, ['always']);
      await tester.tap(find.byKey(const Key('permission-allow-once')));
      await tester.pump();
      expect(seen, ['always', 'allow_once']);
      await tester.tap(find.byKey(const Key('permission-deny')));
      await tester.pump();
      expect(seen, ['always', 'allow_once', 'deny']);
    });

    testWidgets('Ask every time: Allow / Don\'t allow only, no footer', (tester) async {
      final seen = <String>[];
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(Brightness.light),
          home: Scaffold(
            body: PermissionCardWidget(card: card(), mode: SafetyMode.askEveryTime, modelName: 'Qwen', onDecision: seen.add),
          ),
        ),
      );
      expect(find.byKey(const Key('permission-allow')), findsOneWidget);
      expect(find.byKey(const Key('permission-allow-once')), findsNothing);
      expect(find.byKey(const Key('permission-always')), findsNothing);
      expect(find.byKey(const Key('permission-footer')), findsNothing);
      await tester.tap(find.byKey(const Key('permission-allow')));
      await tester.pump();
      expect(seen, ['allow_once']);
    });

    testWidgets('admin offers no Always; private shows its extra line; unboxed has Run it / Don\'t run', (tester) async {
      await pumpCard(tester, theCard: card(kind: 'admin', place: 'sudo apt install x'), mode: SafetyMode.askWhenNeeded);
      expect(find.text('Allow Qwen to run this as administrator?'), findsOneWidget);
      expect(find.text('Administrator commands can change your whole computer.'), findsOneWidget);
      expect(find.byKey(const Key('permission-always')), findsNothing);
      expect(find.byKey(const Key('permission-allow-once')), findsOneWidget);

      await pumpCard(
        tester,
        theCard: card(kind: 'private', place: '/home/u/.ssh', path: '/home/u/.ssh/id_rsa'),
        mode: SafetyMode.askWhenNeeded,
      );
      expect(find.text('Allow Qwen to read id_rsa?'), findsOneWidget);
      expect(find.text('This file may hold passwords or sign-ins.'), findsOneWidget);
      expect(find.byKey(const Key('permission-always')), findsOneWidget);

      await pumpCard(
        tester,
        theCard: card(kind: 'unboxed', place: '/proj', text: "The safe workspace can't run on this system. Run this command without it?"),
        mode: SafetyMode.askWhenNeeded,
      );
      expect(find.text("The safe workspace can't run on this system. Run this command without it?"), findsOneWidget);
      expect(find.byKey(const Key('permission-run')), findsOneWidget);
      expect(find.byKey(const Key('permission-dont-run')), findsOneWidget);
      expect(find.byKey(const Key('permission-always')), findsNothing);
      expect(find.byKey(const Key('permission-footer')), findsNothing);
    });
  });

  group('settings sections', () {
    late Directory dir;
    late FakeHarnessClient client;
    late ProviderContainer container;

    setUp(() {
      dir = Directory.systemTemp.createTempSync('runmyai-safety-settings-');
      client = FakeHarnessClient();
      container = ProviderContainer(
        overrides: [
          storageProvider.overrideWithValue(Storage(dir)),
          harnessChatClientProvider.overrideWithValue(client),
        ],
      );
      addTearDown(container.dispose);
      addTearDown(() => client.dispose());
    });

    tearDown(() => dir.deleteSync(recursive: true));

    Future<void> pumpSections(WidgetTester tester) async {
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            theme: buildTheme(Brightness.light),
            home: const Scaffold(
              body: SingleChildScrollView(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [SafetySection(), AlwaysAllowedSection()],
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
    }

    testWidgets('offline switch carries its settled line and pushes offline', (tester) async {
      await pumpSections(tester);
      expect(find.text('Offline mode'), findsOneWidget);
      expect(find.text('Nothing in Run My AI reaches the internet. Things on this computer still work.'), findsOneWidget);
      expect(find.text('Used in Ask when needed.'), findsOneWidget);
      final notifier = container.read(safetyProvider.notifier);
      notifier.noteSession('cA', 'sess-1');
      await tester.tap(find.byKey(const Key('safety-offline')));
      await tester.pump();
      expect(container.read(safetyProvider).prefs.offline, isTrue);
      expect(client.safetyCalls.last['offline'], isTrue);
    });

    testWidgets('Remove all asks with its confirm dialog; Cancel keeps, Remove all clears', (tester) async {
      await pumpSections(tester);
      final notifier = container.read(safetyProvider.notifier);
      notifier.noteSession('cA', 'sess-1');
      notifier.addAlways((kind: 'website', value: 'example.com'));
      await tester.pump();
      expect(find.text('website: example.com'), findsOneWidget);

      await tester.ensureVisible(find.byKey(const Key('always-remove-all')));
      await tester.pump();
      await tester.tap(find.byKey(const Key('always-remove-all')));
      await tester.pump();
      expect(find.text('Remove everything from Always allowed?'), findsOneWidget);
      expect(find.text('The model will ask again for each of these.'), findsOneWidget);
      await tester.tap(find.byKey(const Key('always-remove-all-cancel')));
      await tester.pump();
      expect(container.read(safetyProvider).prefs.alwaysAllow, isNotEmpty);

      await tester.ensureVisible(find.byKey(const Key('always-remove-all')));
      await tester.pump();
      await tester.tap(find.byKey(const Key('always-remove-all')));
      await tester.pump();
      await tester.tap(find.byKey(const Key('always-remove-all-confirm')));
      await tester.pump();
      expect(container.read(safetyProvider).prefs.alwaysAllow, isEmpty);
      expect(find.text('Nothing is always allowed yet.'), findsOneWidget);
    });
  });

  group('in the app', () {
    late Directory dir;
    late FakeHarnessClient client;
    late ProviderContainer container;

    const file = ModelFile(id: 'dummy/test', quantization: 'q', sizeBytes: 1);

    Future<void> pumpApp(WidgetTester tester) async {
      tester.view.physicalSize = const Size(1600, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final storage = Storage(dir)
        ..writeFirstRun(const {'welcomeShown': true, 'storeHintClosed': true, 'firstMessageSent': true})
        ..writeLibrary(const LibraryData(downloaded: {'dummy/test'}, picked: 'dummy/test'));
      final store = (await tester.runAsync(() => ChatStore.open(dir)))!;
      addTearDown(() => tester.runAsync(store.close));
      client = FakeHarnessClient();
      container = ProviderContainer(
        overrides: [
          storageProvider.overrideWithValue(storage),
          chatStoreProvider.overrideWithValue(store),
          backendProvider.overrideWithValue(_Dummy()),
          foldersProvider.overrideWith(() => FakeFolders('${dir.path}/main')),
          todayProvider.overrideWith(_Today.new),
          harnessChatClientProvider.overrideWithValue(client),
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
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 1));
    }

    setUp(() {
      dir = Directory.systemTemp.createTempSync('runmyai-safety-ui-');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('window_manager'),
        (_) async => false,
      );
    });

    tearDown(() => dir.deleteSync(recursive: true));

    /// Sends one message (its reply stays open in the fake) and shows a
    /// permission card for that chat. Returns the chat id.
    Future<String> sendWithCard(WidgetTester tester) async {
      final chats = container.read(chatsProvider.notifier);
      await tester.runAsync(() async {
        expect(await chats.send('hello', file), isTrue);
      });
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 120)));
      await tester.pump();
      final chatId = container.read(chatsProvider).openId!;
      client.emitEvent({
        'type': 'permission_request',
        'id': 'p1',
        'jobId': 'job-p1',
        'sessionId': chatId,
        'kind': 'read',
        'place': '/outside',
        'commandLabel': 'cat /outside/x.txt',
      });
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 60)));
      await tester.pump();
      return chatId;
    }

    testWidgets('the box is disabled while a card waits, enabled after the answer; the picker sits under it', (tester) async {
      await pumpApp(tester);
      await sendWithCard(tester);

      expect(find.byKey(const Key('permission-card')), findsOneWidget);
      expect(tester.widget<TextField>(find.byKey(const Key('message-box'))).enabled, isFalse);
      expect(find.byKey(const Key('mode-picker-full')), findsOneWidget);
      expect(find.text('Full access'), findsOneWidget);

      await tester.tap(find.byKey(const Key('permission-allow-once')));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 60)));
      await tester.pump();
      expect(find.byKey(const Key('permission-card')), findsNothing);
      expect(tester.widget<TextField>(find.byKey(const Key('message-box'))).enabled, isTrue);
      expect(client.permissionResponses, [(id: 'p1', decision: 'allow_once')]);
      await closeApp(tester);
    });

    testWidgets('Stop takes the card away and sends no decision', (tester) async {
      await pumpApp(tester);
      await sendWithCard(tester);
      expect(find.byKey(const Key('permission-card')), findsOneWidget);
      expect(find.byKey(const Key('stop')), findsOneWidget);

      await tester.tap(find.byKey(const Key('stop')));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 60)));
      await tester.pump();
      expect(find.byKey(const Key('permission-card')), findsNothing);
      expect(client.permissionResponses, isEmpty);
      await closeApp(tester);
    });

    testWidgets('switching to Full access under the box resolves the waiting card', (tester) async {
      await pumpApp(tester);
      await sendWithCard(tester);
      expect(find.byKey(const Key('permission-card')), findsOneWidget);

      await tester.tap(find.byKey(const Key('mode-picker-full')));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 80)));
      await tester.pump();
      expect(find.byKey(const Key('permission-card')), findsNothing);
      expect(client.safetyCalls.last['mode'], 'full');
      await closeApp(tester);
    });
  });
}
