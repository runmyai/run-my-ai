import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:ui' show PlatformDispatcher;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';

import 'backend/backend.dart';
import 'backend/engine_backend.dart';
import 'cli/lock.dart';
import 'cli/terminal_command.dart';
import 'data/chat_store.dart';
import 'data/storage.dart';
import 'dev/event_log.dart';
import 'dev/event_note.dart';
import 'dev/screenshot.dart';
import 'harness/harness_process.dart';
import 'harness/harness_setup.dart';
import 'state/chats.dart';
import 'state/prefs.dart';
import 'state/providers.dart';
import 'state/section.dart';
import 'state/sharing.dart';
import 'system/app_menu.dart';
import 'system/appearance.dart';
import 'system/chime.dart';
import 'system/folders.dart';
import 'system/keep_awake.dart';
import 'theme.dart';
import 'ui/cli_running.dart';
import 'ui/close_guard.dart';
import 'ui/shell.dart';
import 'ui/title_bar.dart';
import 'ui/welcome.dart';
import 'window/app_window.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final env = Platform.environment;
  final storage = Storage(
    Storage.customDir(env) ?? (Platform.isLinux ? Storage.linuxDataDir(env) : await getApplicationSupportDirectory()),
  );
  // Only one of the app and Run My AI's command line runs at a time: they share the models, the keys and the engine.
  var windowReady = false;
  DataLock.app = DataLock.take(storage.dir, Holder.app);
  if (DataLock.app == null) {
    await setUpWindow(storage);
    windowReady = true;
    final free = Completer<DataLock>();
    runApp(CliRunning(storage: storage, onFree: free.complete));
    DataLock.app = await free.future;
  }
  final ChatStore chatStore;
  final String chatsFolder;
  if (FolderSet.savedIn(storage.dir)) {
    chatsFolder = FolderSet.load(storage.dir).chats;
    (chatStore, _) = await (
      ChatStore.open(storage.dir, folder: Directory(chatsFolder)),
      windowReady ? Future<void>.value() : setUpWindow(storage),
    ).wait;
  } else {
    // The first start chooses the main folder, which asks the system about its drives (on Windows through PowerShell,
    // seconds): the window shows meanwhile, and the asking is done in the background.
    if (!windowReady) await setUpWindow(storage);
    runApp(const _Starting());
    final main = await Isolate.run(defaultMainFolder);
    chatsFolder = FolderSet.load(storage.dir, chooseMain: () => main).chats;
    chatStore = await ChatStore.open(storage.dir, folder: Directory(chatsFolder));
  }
  // Folders of new chats never sent in an earlier run (a terminal opened before a first message) go, in the
  // background; only folders made before this start are looked at.
  {
    final known = {for (final c in chatStore.chats) c.id};
    final before = DateTime.now().microsecondsSinceEpoch;
    unawaited(Isolate.run(() => removeUnsentChatFolders(chatsFolder, known, before: before)).catchError((Object _) {}));
  }
  final section = Section.values.where((s) => s.name == forcedSection).firstOrNull;
  final themeMode = switch (forcedTheme) {
    'light' || 'silklight' || 'dusk' => ThemeMode.light,
    'dark' || 'dark2' || 'dark3' => ThemeMode.dark,
    _ => null,
  };
  // The harness starts with the app (its runtime installs in the background on
  // first setup) and stops with it; screens do not use it yet.
  final harnessManager = startHarnessSetup(storage);
  watchAppErrors();
  runApp(
    appWith(
      storage: storage,
      chatStore: chatStore,
      backend: EngineBackend(storage)..removeKvLeftovers(),
      section: section,
      themeMode: themeMode,
      harnessManager: harnessManager,
    ),
  );
  scheduleScreenshot();
  startEventLog();
  // In the background: the Linux app menu entry and icon (the dock shows the app's icon through it).
  if (Platform.isLinux) unawaited(addToAppMenu());
  linkTerminalCommand();
}

/// The window's first frame while the first start chooses the main folder: the app's background only.
class _Starting extends StatelessWidget {
  const _Starting();

  @override
  Widget build(BuildContext context) {
    final light = PlatformDispatcher.instance.platformBrightness == Brightness.light;
    return ColoredBox(color: light ? AppColors.light.page : AppColors.dark3.page);
  }
}

/// The app with its data folder, chats database and backend (main() and the tests choose them).
/// [themeMode] forces a theme (developer screenshots); otherwise the user's saved choice is used. [chime]: the
/// reply-finished sound (the tests count it instead of playing it).
Widget appWith({
  required Storage storage,
  required ChatStore chatStore,
  required Backend backend,
  Section? section,
  ThemeMode? themeMode,
  Chime Function(Ref ref)? chime,
  HarnessManager? harnessManager,
}) {
  // Background jobs keep the PC awake while they run (the gate is the
  // process-wide one hosting also acquires through).
  if (harnessManager != null && harnessManager.termHelper != null) {
    attachJobsToKeepAwake(harnessManager, KeepAwakeGate.instance);
  }
  return ProviderScope(
    overrides: [
      storageProvider.overrideWithValue(storage),
      chatStoreProvider.overrideWithValue(chatStore),
      backendProvider.overrideWithValue(backend),
      if (harnessManager != null) harnessManagerProvider.overrideWithValue(harnessManager),
      if (section != null) sectionProvider.overrideWith(() => SectionNotifier(section)),
      if (chime != null) chimeProvider.overrideWith(chime),
    ],
    child: RunMyAiApp(themeMode: themeMode),
  );
}

class RunMyAiApp extends ConsumerWidget {
  const RunMyAiApp({super.key, this.themeMode});

  final ThemeMode? themeMode;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    ref.watch(sharingWatchProvider);
    if (eventLogOn) {
      ref.listen(
        chatsProvider.select((s) => (open: s.openId, replying: s.replyingId, loading: s.loadingModel)),
        (_, now) => eventNote('chat: open ${now.open}, replying ${now.replying}, loading ${now.loading}'),
      );
    }
    return RepaintBoundary(
      key: screenshotKey,
      child: MaterialApp(
        title: 'Run My AI',
        debugShowCheckedModeBanner: false,
        theme: buildTheme(
          Brightness.light,
          lightColors: switch (forcedTheme ?? ref.watch(prefsProvider.select((p) => p.lightStyle))) {
            'silklight' => AppColors.silkLight,
            'dusk' => AppColors.dusk,
            _ => AppColors.light,
          },
        ),
        darkTheme: buildTheme(
          Brightness.dark,
          darkColors: switch (forcedTheme ?? ref.watch(prefsProvider.select((p) => p.darkStyle))) {
            'dark2' => AppColors.dark2,
            'dark' => AppColors.dark,
            _ => AppColors.dark3,
          },
        ),
        themeMode: themeMode ?? _mode(ref.watch(prefsProvider.select((p) => p.theme)), ref.watch(systemLightProvider)),
        builder: (context, child) {
          // The user's text size (Ctrl+= / Ctrl+-), on top of the system's.
          final scale = ref.watch(prefsProvider.select((p) => p.textScale));
          final media = MediaQuery.of(context);
          return MediaQuery(
            data: media.copyWith(textScaler: TextScaler.linear(media.textScaler.scale(16) / 16 * scale)),
            child: WindowShape(child: child!),
          );
        },
        home: const CloseGuard(child: FirstRunGate(child: Shell())),
      ),
    );
  }
}

/// The theme picked; until one is, light only when the computer is explicitly set to light (else Run My AI Dark).
ThemeMode _mode(ThemeMode picked, bool systemLight) =>
    picked != ThemeMode.system ? picked : (systemLight ? ThemeMode.light : ThemeMode.dark);
