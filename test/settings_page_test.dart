// The Settings page (lib/ui/pages/settings_page.dart): Folders as a drop-down that starts closed (its rows in order, the
// saved chat states' disk limit inside their row, its Change buttons held while the model is in use), each setting's
// description shown as a tooltip on its name instead of as text under it, and the KV cache quantization
// picker (lib/ui/context_settings.dart), which sets each length's cache type and never the chat's context length, and
// the sharing choice as one small line at the end of the page.
// Run: flutter test test/settings_page_test.dart
import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:runmyai/backend/dummy_backend.dart';
import 'package:runmyai/data/chat_store.dart';
import 'package:runmyai/data/models.dart';
import 'package:runmyai/data/storage.dart';
import 'package:runmyai/state/chats.dart';
import 'package:runmyai/state/library.dart';
import 'package:runmyai/state/prefs.dart';
import 'package:runmyai/state/profiles.dart';
import 'package:runmyai/state/providers.dart';
import 'package:runmyai/system/folders.dart';
import 'package:runmyai/system/keyring.dart';
import 'package:runmyai/theme.dart';
import 'package:runmyai/ui/buttons.dart';
import 'package:runmyai/state/jobs.dart';
import 'package:runmyai/ui/pages/settings_page.dart';
import 'package:runmyai/ui/settings/folders_section.dart';
import 'package:runmyai/ui/settings/setting_name.dart';
import 'package:runmyai/ui/welcome.dart' show shareBenchmarksLabel, shareBenchmarksNote;

/// The app's folders in the test's folder.
const _file = ModelFile(id: 'm/f', quantization: 'q', sizeBytes: 1);
const CatalogEntry _entry = (
  model: CatalogModel(id: 'm', name: 'M', lab: 'L', madeBy: '', country: '', released: '', type: '', input: '', output: '', maxContext: '', parameters: '1B', activeParameters: '1B', files: [_file]),
  file: _file,
);

class _FakeKeyring implements KeyringStore {
  String? stored;
  @override
  Future<({String? value, String? error})> lookupStoreKey() async => (value: stored, error: null);
  @override
  Future<void> storeStoreKey(String value) async => stored = value;
  @override
  Future<void> clearStoreKey() async => stored = null;
}

class _Folders extends FoldersNotifier {
  _Folders(this.main);
  final String main;

  @override
  FolderSet build() => FolderSet(main: main, models: '$main/models', chats: '$main/chats', cache: '$main/cache');
}

void main() {
  late Directory dir;
  late ProviderContainer container;
  late ChatStore store;
  setUp(() async {
    dir = Directory.systemTemp.createTempSync('runmyai-settings-');
    store = await ChatStore.open(dir);
    container = ProviderContainer(
      overrides: [
        storageProvider.overrideWithValue(Storage(dir)),
        chatStoreProvider.overrideWithValue(store),
        shownModelProvider.overrideWithValue(null),
        backendProvider.overrideWithValue(DummyBackend()),
        foldersProvider.overrideWith(() => _Folders('${dir.path}/main')),
        keyringStoreProvider.overrideWithValue(_FakeKeyring()),
      ],
    );
  });
  tearDown(() async {
    container.dispose();
    await store.close();
    dir.deleteSync(recursive: true);
  });

  Future<void> show(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1400, 3000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: buildTheme(Brightness.light),
          home: const Scaffold(body: SettingsPage()),
        ),
      ),
    );
  }

  testWidgets('the Passwords & sign-ins fold is always there with its Add key flow', (tester) async {
    await show(tester);
    expect(find.text('Passwords & sign-ins'), findsOneWidget);
    await tester.tap(find.text('Passwords & sign-ins'));
    await tester.pump();
    expect(find.byKey(const Key('pw-add-key')), findsOneWidget);
  });

  testWidgets('the Passwords & sign-ins fold appears when a store file exists', (tester) async {
    Directory('${dir.path}/secrets').createSync(recursive: true);
    File('${dir.path}/secrets/secrets.enc.json').writeAsStringSync('{}');
    await show(tester);
    expect(find.text('Passwords & sign-ins'), findsOneWidget);
  });

  testWidgets('sections stand in order: notifications grouped, no undo storage', (tester) async {
    await show(tester);
    double topOf(String text) => tester.getTopLeft(find.text(text)).dy;
    expect(find.text('Safety'), findsNothing);
    expect(topOf('Show live reply speed'), lessThan(topOf('Notifications')));
    expect(topOf('Notifications'), lessThan(topOf('Folders')));
    expect(find.text('Notification Sound'), findsNothing, reason: 'the sound row is relabelled under Notifications');
    expect(topOf('Sound'), lessThan(topOf('A dot on the chat')));
    expect(topOf('A dot on the chat'), lessThan(topOf('Folders')));
    expect(find.text('Undo storage'), findsNothing);
    expect(find.text('Folders undo skips'), findsNothing);
    expect(find.text('Passwords & sign-ins'), findsOneWidget);
  });

  testWidgets('Instructions are saved as they are typed, also when Settings closes right after, and are there again', (tester) async {
    final file = File('${dir.path}/instructions.md');
    await show(tester);
    expect(file.existsSync(), isFalse);
    await tester.enterText(find.byKey(const Key('instructions')), 'Keep answers short.');
    await tester.pump(const Duration(milliseconds: 500));
    expect(file.readAsStringSync(), 'Keep answers short.');
    await tester.enterText(find.byKey(const Key('instructions')), 'I use Python.');
    await tester.pumpWidget(const SizedBox());
    expect(file.readAsStringSync(), 'I use Python.');
    await show(tester);
    expect(find.text('I use Python.'), findsOneWidget);
    await tester.enterText(find.byKey(const Key('instructions')), '');
    await tester.pump(const Duration(milliseconds: 500));
    expect(file.readAsStringSync(), isEmpty);
  });

  testWidgets('there is no Send feedback section (it is in the top bar)', (tester) async {
    await show(tester);
    expect(find.text('Send feedback'), findsNothing);
    expect(find.byKey(const Key('feedback-open')), findsNothing);
  });

  testWidgets('Folders starts closed and opens on a click; there is no Storage drop-down', (tester) async {
    await show(tester);
    expect(find.byKey(const Key('fold-Storage')), findsNothing);
    expect(find.text('Storage'), findsNothing);
    expect(find.byKey(const Key('state-limit')), findsNothing);
    expect(find.byKey(const Key('folder-path-models')), findsNothing);

    await tester.tap(find.byKey(const Key('fold-Folders')));
    await tester.pump();
    for (final id in ['models', 'chats', 'cache', 'engine']) {
      expect(find.byKey(Key('folder-path-$id')), findsOneWidget);
    }
    expect(find.byKey(const Key('folder-path-main')), findsNothing, reason: 'the main folder is only in the first start');
  });

  testWidgets('the folders are in order: engine, chats, saved chat states, models, then the folders read under models', (
    tester,
  ) async {
    await show(tester);
    await tester.tap(find.byKey(const Key('fold-Folders')));
    await tester.pump();
    final tops = [
      for (final id in ['engine', 'chats', 'cache', 'models']) tester.getTopLeft(find.byKey(Key('folder-path-$id'))).dy,
      tester.getTopLeft(find.text('Also read models from')).dy,
    ];
    expect(tops, [...tops]..sort());
    expect(
      tester.getTopLeft(find.text('Also read models from')).dx,
      greaterThan(tester.getTopLeft(find.text('Models')).dx),
      reason: 'indented under Models',
    );
  });

  testWidgets('the disk-space limit is a field in the saved chat states row and saves the setting', (tester) async {
    await show(tester);
    await tester.tap(find.byKey(const Key('fold-Folders')));
    await tester.pump();
    final field = find.byKey(const Key('state-limit'));
    expect(field, findsOneWidget);
    expect(find.text('Up to'), findsOneWidget);
    // In the same row as the folder's path: level with it, below the chats row and above the models row.
    final y = tester.getCenter(field).dy;
    expect(y, greaterThan(tester.getBottomLeft(find.byKey(const Key('folder-path-chats'))).dy));
    expect(y, lessThan(tester.getTopLeft(find.byKey(const Key('folder-path-models'))).dy));
    expect(find.text('Saved chats'), findsNothing, reason: 'no separate setting with its own name');

    await tester.enterText(field, '25');
    await tester.pump();
    expect(container.read(prefsProvider).stateLimitGiB, 25);
    await tester.enterText(field, '0');
    await tester.pump();
    expect(container.read(prefsProvider).stateLimitGiB, 25, reason: 'a limit of 0 or less is not taken');
    await tester.enterText(field, 'x');
    await tester.pump();
    expect(container.read(prefsProvider).stateLimitGiB, 25, reason: 'nor text that is not a number');
  });

  testWidgets('the folder buttons: Reinstall engine and Change, held while a reply is being written', (tester) async {
    await show(tester);
    await tester.tap(find.byKey(const Key('fold-Folders')));
    await tester.pump();
    expect(find.text('Reinstall engine...'), findsOneWidget);
    expect(find.text('Download engine...'), findsNothing);
    expect(find.text('Move...'), findsNothing);
    expect(find.text('Choose...'), findsNothing);
    const ids = ['engine', 'chats', 'cache', 'models'];
    bool enabled(String id) => tester.widget<AppButton>(find.byKey(Key('folder-move-$id'))).onTap != null;
    for (final id in ids) {
      expect(tester.widget<AppButton>(find.byKey(Key('folder-move-$id'))).label, 'Change...');
      expect(enabled(id), isTrue, reason: '$id: nothing is running');
    }

    final chats = container.read(chatsProvider.notifier);
    // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
    chats.state = chats.state.copyWith(replyingId: () => 'c1');
    await tester.pump();
    for (final id in ids) {
      expect(enabled(id), isFalse, reason: '$id: a reply is being written');
    }

    // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
    chats.state = chats.state.copyWith(replyingId: () => null);
    await tester.pump();
    for (final id in ids) {
      expect(enabled(id), isTrue, reason: '$id: the reply ended');
    }

    // The chats' move starts the app again: not while a background task runs.
    final jobs = container.read(jobsProvider.notifier);
    JobRow task(String kind) => JobRow(jobId: 'j', kind: kind, command: 'x', sessionId: 'c1', state: 'running', startedAt: 0, spoolPath: '', backgrounded: true);
    // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
    jobs.state = jobs.state.copyWith(jobs: {'j': task('command')});
    await tester.pump();
    expect([for (final id in ids) enabled(id)], [true, false, true, true]);
    expect(find.byTooltip('A background task is running. Stop it first.'), findsOneWidget);
    // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
    jobs.state = jobs.state.copyWith(jobs: {'j': task('terminal')});
    await tester.pump();
    expect(enabled('chats'), isTrue, reason: 'an open terminal does not hold it');
  });

  testWidgets('descriptions are tooltips on the names, never text on the page', (tester) async {
    await show(tester);
    await tester.tap(find.byKey(const Key('fold-Folders')));
    await tester.pump();
    for (final description in [
      'Plays a sound when a reply is finished.',
      foldersAbout,
      'The program that runs the models.',
      'Your conversations, one file per chat.',
      'The engine saves its memory of each chat here, so an old chat continues instantly. When they reach the limit, '
          'the oldest are deleted. Your conversations are never deleted; an old chat just takes longer to continue.',
      'Models you download are stored here.',
      'Other folders that already hold model files. They are used from there, not copied.',
      'How precisely the context cache is stored at each context length. A smaller type uses less memory and is '
          'slightly less exact. Applies the next time the model loads.',
    ]) {
      expect(find.text(description), findsNothing, reason: description);
      expect(find.byTooltip(description), findsOneWidget, reason: description);
    }
    expect(find.byIcon(Icons.info_outline), findsNothing, reason: 'no info buttons');
    for (final tooltip in tester.widgetList<Tooltip>(find.byType(Tooltip))) {
      expect(tooltip.message, isNot(contains('stop')), reason: 'no description says the model or engine stops');
    }
  });

  testWidgets('a description shows only after the pointer has rested on the name for 1.2 seconds', (tester) async {
    await show(tester);
    const description = 'Plays a sound when a reply is finished.';
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    addTearDown(mouse.removePointer);
    await mouse.addPointer(location: Offset.zero);
    await mouse.moveTo(tester.getCenter(find.text('Sound')));
    await tester.pump(const Duration(milliseconds: 1100));
    expect(find.text(description), findsNothing, reason: 'not yet');
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.text(description), findsOneWidget);
    await mouse.moveTo(Offset.zero);
    await tester.pumpAndSettle();
  });

  testWidgets('every description tooltip waits the same 1.2 seconds', (tester) async {
    await show(tester);
    expect(descriptionTooltipWait, const Duration(milliseconds: 1200));
    for (final message in ['Plays a sound when a reply is finished.', foldersAbout, shareBenchmarksNote]) {
      final tooltip = find.ancestor(of: find.byTooltip(message), matching: find.byType(Tooltip)).first;
      expect(tester.widget<Tooltip>(tooltip).waitDuration, descriptionTooltipWait, reason: message);
    }
  });

  testWidgets('the KV cache block sets each length\'s cache type and has no buttons that pick a length', (tester) async {
    container.dispose();
    container = ProviderContainer(
      overrides: [
        storageProvider.overrideWithValue(Storage(dir)),
        chatStoreProvider.overrideWithValue(store),
        shownModelProvider.overrideWithValue(_entry),
        backendProvider.overrideWithValue(DummyBackend()),
        foldersProvider.overrideWith(() => _Folders('${dir.path}/main')),
        keyringStoreProvider.overrideWithValue(_FakeKeyring()),
      ],
    );
    await show(tester);
    expect(find.text('KV cache quantization'), findsOneWidget);
    expect(find.text('Context length'), findsNothing);
    final before = container.read(libraryProvider).contextLength;

    // A length's name is plain text: a click on it picks nothing.
    await tester.tap(find.text('32k'));
    await tester.pump();
    expect(container.read(libraryProvider).contextLength, before);

    // Every length up to the longest context of the models present has its cache type (the stand-in runs to 65k).
    for (final tokens in [32768, 65536]) {
      expect(find.byKey(Key('kv-$tokens')), findsOneWidget);
    }
    expect(find.byKey(const Key('kv-131072')), findsNothing, reason: 'beyond the longest present model');
    await tester.tap(find.byKey(const Key('kv-65536')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Full Quality (F16)'));
    await tester.pumpAndSettle();
    expect(container.read(profilesProvider)[_file.id]!.kv[65536], 'f16');
    expect(container.read(libraryProvider).contextLength, before, reason: 'the chat\'s length is chosen in its picker');
  });

  testWidgets('the KV cache share slider shows only for a model with a drive-backed cache, and saves its steps', (
    tester,
  ) async {
    Widget slider() => tester.widget(find.byKey(const Key('kv-card-share')));
    for (final kvStore in [false, true]) {
      container.dispose();
      final model = CatalogModel(
        id: 'm', name: 'M', lab: 'L', madeBy: '', country: '', released: '', type: '', input: '', output: '',
        maxContext: '', parameters: '1B', activeParameters: '1B', files: const [_file], kvStore: kvStore,
      );
      container = ProviderContainer(
        overrides: [
          storageProvider.overrideWithValue(Storage(dir)),
          chatStoreProvider.overrideWithValue(store),
          shownModelProvider.overrideWithValue((model: model, file: _file)),
          backendProvider.overrideWithValue(DummyBackend()),
          foldersProvider.overrideWith(() => _Folders('${dir.path}/main')),
          keyringStoreProvider.overrideWithValue(_FakeKeyring()),
        ],
      );
      await tester.pumpWidget(const SizedBox());
      await show(tester);
      expect(find.byKey(const Key('kv-card-share')), kvStore ? findsOneWidget : findsNothing);
    }
    final s = slider() as Slider;
    expect((s.min, s.max, s.divisions, s.value), (10, 100, 18, 20));
    expect(find.text('20%'), findsOneWidget);
    s.onChanged!(65);
    await tester.pump();
    expect(find.text('65%'), findsOneWidget);
    expect(Storage(dir).readPrefs().kvCardShare, 65);
  });

  test('a damaged or out-of-range saved KV cache share is the nearest allowed one', () {
    for (final (saved, share) in [(3, 10), (250, 100), (37, 35), (38, 40), ('x', 20), (null, 20), (double.infinity, 20)]) {
      expect(PrefsData.kvCardShareOf(saved), share, reason: '$saved');
    }
  });

  testWidgets('the sharing choice is one small muted line at the end, its note a tooltip, and it still switches', (
    tester,
  ) async {
    await show(tester);
    final label = tester.widget<Text>(find.text(shareBenchmarksLabel));
    expect((label.style!.fontSize, label.style!.color), (12, tester.element(find.text(shareBenchmarksLabel)).colors.textMuted));
    expect(find.text(shareBenchmarksNote), findsNothing);
    expect(find.byTooltip(shareBenchmarksNote), findsOneWidget);
    expect(
      tester.getTopLeft(find.byKey(const Key('share-check'))).dy,
      greaterThan(tester.getBottomLeft(find.byKey(const Key('about-link'))).dy),
      reason: 'low on the page',
    );
    expect(container.read(prefsProvider).shareBenchmarks, isTrue);
    await tester.tap(find.byKey(const Key('share-check')));
    await tester.pump();
    expect(container.read(prefsProvider).shareBenchmarks, isFalse);
    await tester.tap(find.byType(Checkbox));
    await tester.pump();
    expect(container.read(prefsProvider).shareBenchmarks, isTrue, reason: 'the small box itself works too');
  });
}
