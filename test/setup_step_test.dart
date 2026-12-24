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
import 'package:runmyai/system/downloads.dart';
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
      (s) => s.copyWith(tools: const SetupPart(PartPhase.working, progress: DownloadProgress(done: 42, total: 100)), git: GitPhase.present),
    );
    await tester.pump();
    expect(text('setup-tools'), '42 %');
    expect(text('setup-python'), 'Waiting for the tools...');
    expect(text('setup-git'), 'Found on this PC');

    manager.setup.update((s) => s.copyWith(tools: const SetupPart(PartPhase.done), python: const SetupPart(PartPhase.working)));
    await tester.pump();
    expect(find.byKey(const Key('engine-setup')), findsOneWidget, reason: 'Python is still being set up');

    manager.setup.update((s) => s.copyWith(python: const SetupPart(PartPhase.done)));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('engine-setup')), findsNothing, reason: 'all of it is there: the step closed');
  });

  testWidgets('nothing starts before Download; one click gets all that is missing, one Pause stops it', (tester) async {
    var starts = 0, pauses = 0, installs = 0, checks = 0;
    manager.setup
      ..start = (() => starts++)
      ..pause = (() => pauses++)
      ..installGit = (() async => installs++)
      ..checkGit = (() async => checks++)
      ..update(
        (s) => s.copyWith(
          tools: const SetupPart(PartPhase.missing),
          python: const SetupPart(PartPhase.missing),
          git: GitPhase.missing,
          canInstallGit: true,
          looked: true,
        ),
      );
    await open(tester);
    final download = find.byKey(const Key('engine-download'));
    expect((starts, installs), (0, 0));
    expect((text('setup-tools'), text('setup-python')), ('Not installed', 'Not installed'));
    expect(find.byType(LinearProgressIndicator), findsNothing);
    expect(find.descendant(of: download, matching: find.text('Download')), findsOneWidget);
    await tester.tap(download);
    expect((starts, installs), (1, 1));

    manager.setup.update(
      (s) => s.copyWith(
        tools: const SetupPart(PartPhase.working, progress: DownloadProgress(done: 30, total: 100)),
        python: const SetupPart(PartPhase.waiting, progress: DownloadProgress(done: 50, total: 50)),
        git: GitPhase.installing,
      ),
    );
    await tester.pump();
    // Each with its own bar.
    expect((text('setup-tools'), text('setup-python')), ('30 %', 'Downloaded'));
    expect(find.byType(LinearProgressIndicator), findsNWidgets(3));
    expect(download, findsNothing);
    expect(find.byKey(const Key('setup-background')), findsOneWidget);
    await tester.tap(find.byKey(const Key('engine-pause')));
    expect(pauses, 1);
    // All of it is here, and the app's own Git (Windows) is being set up: nothing left to pause.
    final before = manager.setup.value;
    manager.setup.update(
      (s) => s.copyWith(
        tools: const SetupPart(PartPhase.working, progress: DownloadProgress(done: 100, total: 100)),
        gitProgress: const DownloadProgress(done: 70, total: 70),
      ),
    );
    await tester.pump();
    expect(text('setup-git'), 'Setting up...');
    expect(find.byKey(const Key('engine-pause')), findsNothing);
    manager.setup.update((s) => s.copyWith(git: GitPhase.present));
    await tester.pump();
    expect(text('setup-git'), 'Installed');
    manager.setup.value = before;
    manager.setup.update(
      (s) => s.copyWith(
        tools: const SetupPart(PartPhase.missing, progress: DownloadProgress(done: 30, total: 100)),
        python: const SetupPart(PartPhase.missing),
        git: GitPhase.present,
      ),
    );
    await tester.pump();
    expect(text('setup-tools'), 'Paused · 30 %');
    expect(find.byKey(const Key('setup-background')), findsNothing);
    await tester.tap(find.byKey(const Key('engine-resume')));
    expect((starts, installs), (2, 1));

    // Failed: the reason, and the same button tries again.
    manager.setup.update(
      (s) => s.copyWith(tools: const SetupPart(PartPhase.failed, message: 'No engine release was found.')),
    );
    await tester.pump();
    expect(text('setup-tools'), 'No engine release was found.');
    await tester.tap(find.descendant(of: download, matching: find.text('Try again')));
    expect(starts, 3);

    // Only Git left; the password window closed without an install: the reason, and again.
    manager.setup.update(
      (s) => s.copyWith(
        tools: const SetupPart(PartPhase.done),
        python: const SetupPart(PartPhase.done),
        git: GitPhase.missing,
      ),
    );
    await tester.pump();
    await tester.tap(find.descendant(of: download, matching: find.text('Install Git')));
    expect(installs, 2);
    manager.setup.update(
      (s) => s.copyWith(git: GitPhase.failed, gitMessage: 'Git was not installed: the password window was closed.'),
    );
    await tester.pump();
    expect(text('setup-git'), 'Git was not installed: the password window was closed.');
    expect(find.descendant(of: download, matching: find.text('Try again')), findsOneWidget);

    // Where the app cannot install Git, it says how, with Check again only.
    manager.setup.update((s) => s.copyWith(git: GitPhase.missing, canInstallGit: false));
    await tester.pump();
    expect(download, findsNothing);
    await tester.tap(find.byKey(const Key('setup-git-check')));
    expect(checks, 1);
  });

  test('the percentage counts the bytes of all downloads together', () {
    const engine = EngineSetupState(
      phase: EngineSetupPhase.downloading,
      progress: DownloadProgress(done: 50, total: 100, bytesPerSecond: 2),
      needsEngine: true,
      needsTools: true,
    );
    SetupStatus tools(PartPhase phase, int done) => SetupStatus(
      tools: SetupPart(phase, progress: DownloadProgress(done: done, total: 300, bytesPerSecond: 3)),
    );
    expect(engine.percent(tools(PartPhase.working, 30)), 20);
    expect(engine.total(tools(PartPhase.working, 30)).bytesPerSecond, 5);
    // Python comes in the same download and has its own bar; it counts too.
    expect(
      engine.percent(
        tools(PartPhase.working, 30).copyWith(
          python: const SetupPart(PartPhase.waiting, progress: DownloadProgress(done: 100, total: 200)),
        ),
      ),
      30,
    );
    // One of the two there: the rest still counts against all of it.
    expect(engine.percent(tools(PartPhase.done, 300)), 87);
    expect(engine.copyWith(phase: EngineSetupPhase.installed).percent(tools(PartPhase.working, 30)), 32);
    expect(
      engine
          .copyWith(phase: EngineSetupPhase.installed)
          .percent(tools(PartPhase.done, 300).copyWith(python: const SetupPart(PartPhase.working))),
      isNull,
    );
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

  testWidgets('set up before and something gone: only that is listed, with the Download button', (tester) async {
    Storage(dir).writeFirstRun(const {'welcomeShown': true, 'sharingAsked': true, 'setupDone': true});
    var got = 0;
    manager.setup
      ..start = (() => got++)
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
    await tester.tap(find.byKey(const Key('engine-download')));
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
      (s) => s.copyWith(tools: const SetupPart(PartPhase.working, progress: DownloadProgress(done: 42, total: 100)), git: GitPhase.missing, looked: true),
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
    expect(find.byKey(const Key('engine-download')), findsOneWidget);
    expect(leave, findsNothing);
    manager.setup.update((s) => s.copyWith(tools: const SetupPart(PartPhase.working, progress: DownloadProgress(done: 50, total: 100))));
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
