// The setup step at the first start (lib/ui/engine_setup.dart with lib/harness/setup_progress.dart): below the engine
// it lists the assistant's tools, Python and Git, each with how far it is and what can be done, and it closes only when
// the engine and all of them are there.
// Run: flutter test test/setup_step_test.dart
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:runmyai/backend/dummy_backend.dart';
import 'package:runmyai/data/storage.dart';
import 'package:runmyai/harness/harness_process.dart';
import 'package:runmyai/harness/setup_progress.dart';
import 'package:runmyai/state/engine_setup.dart';
import 'package:runmyai/state/providers.dart';
import 'package:runmyai/theme.dart';
import 'package:runmyai/ui/engine_setup.dart';
import 'package:runmyai/ui/welcome.dart';

void main() {
  late Directory dir;
  late HarnessManager manager;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('runmyai-setup-step-');
    manager = HarnessManager(bundleCli: 'unused.js', nodePath: 'node', agentDir: '${dir.path}/a', homeDir: '${dir.path}/h');
  });
  tearDown(() async {
    await manager.dispose();
    dir.deleteSync(recursive: true);
  });

  /// The step opened at the first start over a page; the engine is there (the stand-in backend needs none).
  Future<void> open(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1200, 1400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          storageProvider.overrideWithValue(Storage(dir)),
          backendProvider.overrideWithValue(DummyBackend()),
          harnessManagerProvider.overrideWithValue(manager),
        ],
        child: MaterialApp(
          theme: buildTheme(Brightness.light),
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                key: const Key('open'),
                onPressed: () => showEngineSetup(context, firstStart: true),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.byKey(const Key('open')));
    await tester.pumpAndSettle();
  }

  String text(String key) => (find.byKey(Key(key)).evaluate().single.widget as Text).data!;

  testWidgets('everything is listed with its progress, and the step closes only when all of it is there', (tester) async {
    await open(tester);
    expect(find.text('Set up Run My AI'), findsOneWidget);
    expect(find.byKey(const Key('engine-installed')), findsOneWidget);

    manager.setup.update(
      (s) => s.copyWith(tools: const SetupPart(PartPhase.working, fraction: 0.42), git: GitPhase.present),
    );
    await tester.pump();
    expect(text('setup-tools'), 'Downloading · 42 %');
    expect(text('setup-python'), 'Waiting for the tools...');
    expect(text('setup-git'), 'Found on this PC');

    manager.setup.update((s) => s.copyWith(tools: const SetupPart(PartPhase.done), python: const SetupPart(PartPhase.working)));
    await tester.pump();
    expect(find.byKey(const Key('engine-setup')), findsOneWidget, reason: 'Python is still being set up');

    manager.setup.update((s) => s.copyWith(python: const SetupPart(PartPhase.done)));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('engine-setup')), findsNothing, reason: 'all of it is there: the step closed');
  });

  testWidgets('a failed download offers Try again; missing Git offers Install Git and Check again', (tester) async {
    var retried = 0, installs = 0, checks = 0;
    manager.setup
      ..retry = (() => retried++)
      ..installGit = (() async => installs++)
      ..checkGit = (() async => checks++);
    await open(tester);
    manager.setup.update(
      (s) => s.copyWith(
        tools: const SetupPart(PartPhase.failed, message: 'No engine release was found.'),
        git: GitPhase.missing,
        canInstallGit: true,
      ),
    );
    await tester.pump();
    expect(text('setup-tools'), 'No engine release was found.');
    await tester.tap(find.byKey(const Key('setup-tools-retry')));
    await tester.tap(find.byKey(const Key('setup-git-install')));
    await tester.tap(find.byKey(const Key('setup-git-check')));
    expect((retried, installs, checks), (1, 1, 1));

    // The password window closed without an install: the reason, and Install Git again.
    manager.setup.update(
      (s) => s.copyWith(git: GitPhase.failed, gitMessage: 'Git was not installed: the password window was closed.'),
    );
    await tester.pump();
    expect(text('setup-git'), 'Git was not installed: the password window was closed.');
    expect(find.byKey(const Key('setup-git-install')), findsOneWidget);

    // Where the app cannot install Git, it says how, with Check again only.
    manager.setup.update((s) => s.copyWith(git: GitPhase.missing, canInstallGit: false));
    await tester.pump();
    expect(find.byKey(const Key('setup-git-install')), findsNothing);
    expect(find.byKey(const Key('setup-git-check')), findsOneWidget);
  });

  testWidgets('an app set up before gets the step back for what is missing (the assistant\'s tools after an update)', (
    tester,
  ) async {
    Storage(dir).writeFirstRun(const {'welcomeShown': true, 'sharingAsked': true});
    manager.setup.update(
      (s) => s.copyWith(tools: const SetupPart(PartPhase.working), git: GitPhase.present, looked: true),
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          storageProvider.overrideWithValue(Storage(dir)),
          backendProvider.overrideWithValue(DummyBackend()),
          harnessManagerProvider.overrideWithValue(manager),
        ],
        child: MaterialApp(theme: buildTheme(Brightness.light), home: const FirstRunGate(child: Scaffold())),
      ),
    );
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(find.byKey(const Key('engine-setup')), findsOneWidget);
    expect(find.byKey(const Key('setup-tools')), findsOneWidget);
    expect(Storage(dir).readFirstRun()['setupDone'], isNot(true));
    manager.setup.update((s) => s.copyWith(tools: const SetupPart(PartPhase.done), python: const SetupPart(PartPhase.done)));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('engine-setup')), findsNothing);
    expect(Storage(dir).readFirstRun()['setupDone'], isTrue);
  });

  testWidgets('an app with everything there never shows the step, not even for a moment at start', (tester) async {
    Storage(dir).writeFirstRun(const {'welcomeShown': true, 'sharingAsked': true});
    // At start the setup has not looked yet: what it has not looked at is not missing.
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          storageProvider.overrideWithValue(Storage(dir)),
          backendProvider.overrideWithValue(DummyBackend()),
          harnessManagerProvider.overrideWithValue(manager),
        ],
        child: MaterialApp(theme: buildTheme(Brightness.light), home: const FirstRunGate(child: Scaffold())),
      ),
    );
    for (var i = 0; i < 3; i++) {
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.byKey(const Key('engine-setup')), findsNothing);
    }
    manager.setup.update(
      (s) => s.copyWith(
        tools: const SetupPart(PartPhase.done),
        python: const SetupPart(PartPhase.done),
        git: GitPhase.present,
        looked: true,
      ),
    );
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.byKey(const Key('engine-setup')), findsNothing);
    }
  });

  testWidgets('set up before and something gone: only that is listed, with a Download button', (tester) async {
    Storage(dir).writeFirstRun(const {'welcomeShown': true, 'sharingAsked': true, 'setupDone': true});
    var got = 0;
    manager.setup
      ..retry = (() => got++)
      ..update(
        (s) => s.copyWith(
          tools: const SetupPart(PartPhase.done),
          python: const SetupPart(PartPhase.missing),
          git: GitPhase.present,
          looked: true,
        ),
      );
    await open(tester);
    expect(find.text('Something is missing'), findsOneWidget);
    expect(text('setup-python'), 'Not installed');
    for (final there in ['engine-installed', 'setup-tools', 'setup-git']) {
      expect(find.byKey(Key(there)), findsNothing, reason: '$there was there already');
    }
    await tester.tap(find.byKey(const Key('setup-python-get')));
    expect(got, 1);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('engine-setup')), findsOneWidget, reason: 'there is no way past it');
    manager.setup.update((s) => s.copyWith(python: const SetupPart(PartPhase.done)));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('engine-setup')), findsNothing);
  });

  testWidgets('left while it downloads: the app shows with a button for the progress, and the step comes back when '
      'something fails', (tester) async {
    Storage(dir).writeFirstRun(const {'welcomeShown': true, 'sharingAsked': true});
    manager.setup.update(
      (s) => s.copyWith(tools: const SetupPart(PartPhase.working, fraction: 0.42), git: GitPhase.missing, looked: true),
    );
    final container = ProviderContainer(
      overrides: [
        storageProvider.overrideWithValue(Storage(dir)),
        backendProvider.overrideWithValue(DummyBackend()),
        harnessManagerProvider.overrideWithValue(manager),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: buildTheme(Brightness.light),
          home: const FirstRunGate(child: Scaffold(body: SetupButton())),
        ),
      ),
    );
    Future<void> settle() async {
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
    }

    final step = find.byKey(const Key('engine-setup')), leave = find.byKey(const Key('setup-background'));
    final button = find.byKey(const Key('setup-button'));
    await settle();
    expect(step, findsOneWidget);
    expect(leave, findsNothing, reason: 'Git needs the user first');
    manager.setup.update((s) => s.copyWith(git: GitPhase.present));
    await settle();
    await tester.tap(leave);
    await settle();
    expect(step, findsNothing);
    expect(find.descendant(of: button, matching: find.text('42 %')), findsOneWidget);
    expect(container.read(settingUpProvider), isTrue);
    expect(Storage(dir).readFirstRun()['setupDone'], isNot(true));

    // The button opens the step; what waits for the setup still waits.
    await tester.tap(button);
    await settle();
    expect(step, findsOneWidget);
    expect(container.read(settingUpProvider), isTrue);
    await tester.tap(leave);
    await settle();
    expect(step, findsNothing);

    // A failed download brings the step back, with no way past it.
    manager.setup.update((s) => s.copyWith(tools: const SetupPart(PartPhase.failed, message: 'No connection.')));
    await settle();
    expect(step, findsOneWidget);
    expect(find.byKey(const Key('setup-tools-retry')), findsOneWidget);
    expect(leave, findsNothing);
    manager.setup.update((s) => s.copyWith(tools: const SetupPart(PartPhase.working, fraction: 0.5)));
    await settle();
    await tester.tap(leave);
    await settle();

    manager.setup.update((s) => s.copyWith(tools: const SetupPart(PartPhase.done), python: const SetupPart(PartPhase.working)));
    await settle();
    expect(find.descendant(of: button, matching: find.text('Setting up')), findsOneWidget);
    var waited = false;
    container.read(engineSetupProvider.notifier).finished().then((_) => waited = true);
    await settle();
    expect(waited, isFalse);
    manager.setup.update((s) => s.copyWith(python: const SetupPart(PartPhase.done)));
    await settle();
    expect(step, findsNothing, reason: 'it ends by itself');
    expect(button, findsNothing);
    expect(waited, isTrue);
    expect(container.read(settingUpProvider), isFalse);
    expect(Storage(dir).readFirstRun()['setupDone'], isTrue);
  });
}
