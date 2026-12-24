// The About page (lib/ui/pages/about_page.dart): the versions it shows, its credits and licences, and how Settings opens
// it. The files that must stay equal to their sources (the licence texts, the thanks list, the version) are checked
// against them when the engine's folder is next to the app.
// Run: flutter test test/about_test.dart
import 'dart:io';

import 'package:flutter/foundation.dart' show LicenseEntryWithLineBreaks, LicenseRegistry;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:runmyai/backend/dummy_backend.dart';
import 'package:runmyai/data/storage.dart';
import 'package:runmyai/engine/engine_version.dart';
import 'package:runmyai/state/about.dart';
import 'package:runmyai/state/library.dart';
import 'package:runmyai/state/providers.dart';
import 'package:runmyai/system/open_url.dart';
import 'package:runmyai/theme.dart';
import 'package:runmyai/ui/community_links.dart';
import 'package:runmyai/ui/pages/about_page.dart';
import 'package:runmyai/ui/pages/settings_page.dart';

void main() {
  group('versions', () {
    test('the engine\'s own --version output is read', () {
      const output = 'version: 0.8.0-dev (build 12270, commit 1d839794e)\nbuilt with GNU 16.2.1 for Linux x86_64\n';
      expect(parseEngineVersion(output), '0.8.0-dev (build 12270, commit 1d839794e)');
      expect(parseEngineVersion('usage: llama-server [options]\n'), isNull);
      expect(parseEngineVersion(''), isNull);
    });

    test('a program in the folder is asked; a folder without one gives null', () async {
      final folder = Directory.systemTemp.createTempSync('runmyai-engine-');
      addTearDown(() => folder.deleteSync(recursive: true));
      expect(await readEngineVersion(folder.path), isNull);
      if (Platform.isWindows) return;
      final program = File('${folder.path}/llama-server')
        ..writeAsStringSync('#!/bin/sh\necho "version: 1.2.3 (build 4, commit abc)" >&2\n');
      Process.runSync('chmod', ['+x', program.path]);
      expect(await readEngineVersion(folder.path), '1.2.3 (build 4, commit abc)');
    });

    test('the app\'s version is the one in pubspec.yaml', () {
      final pubspec = File('pubspec.yaml').readAsStringSync();
      expect(RegExp(r'^version:\s*([^+\s]+)', multiLine: true).firstMatch(pubspec)![1], appVersion);
    });
  });

  group('shipped texts', () {
    test('each licence in the app is the file it was copied from', () {
      const sources = {
        'assets/licenses/LICENSE-run-my-ai': 'LICENSE',
        'assets/licenses/LICENSE-tokenwing': '../llama.cpp/LICENSE',
        'assets/licenses/LICENSE-ik_llama.cpp': '../llama.cpp/licenses/LICENSE-ik_llama.cpp',
        'assets/licenses/LICENSE-harness': 'assets/licenses/LICENSE-harness',
        'assets/licenses/LICENSE-nodejs': 'assets/licenses/LICENSE-nodejs',
        'assets/licenses/LICENSE-python': 'assets/licenses/LICENSE-python',
        'assets/licenses/LICENSE-uv': 'assets/licenses/LICENSE-uv',
        'assets/licenses/LICENSE-ripgrep': 'assets/licenses/LICENSE-ripgrep',
        'assets/licenses/LICENSE-pdfium': '../pdfium/LICENSE',
        'assets/licenses/LICENSE-noto-fonts': 'assets/fonts/OFL.txt',
        'assets/licenses/LICENSE-aes': 'native/term-helper/vendor/aes/LICENSE',
        'assets/licenses/LICENSE-anyhow': 'native/term-helper/vendor/anyhow/LICENSE',
        'assets/licenses/LICENSE-bitflags': 'native/term-helper/vendor/bitflags/LICENSE',
        'assets/licenses/LICENSE-block-buffer': 'native/term-helper/vendor/block-buffer/LICENSE',
        'assets/licenses/LICENSE-block-padding': 'native/term-helper/vendor/block-padding/LICENSE',
        'assets/licenses/LICENSE-cbc': 'native/term-helper/vendor/cbc/LICENSE',
        'assets/licenses/LICENSE-cfg-if': 'native/term-helper/vendor/cfg-if/LICENSE',
        'assets/licenses/LICENSE-cipher': 'native/term-helper/vendor/cipher/LICENSE',
        'assets/licenses/LICENSE-cpufeatures': 'native/term-helper/vendor/cpufeatures/LICENSE',
        'assets/licenses/LICENSE-crypto-common': 'native/term-helper/vendor/crypto-common/LICENSE',
        'assets/licenses/LICENSE-digest': 'native/term-helper/vendor/digest/LICENSE',
        'assets/licenses/LICENSE-downcast-rs': 'native/term-helper/vendor/downcast-rs/LICENSE',
        'assets/licenses/LICENSE-endi': 'native/term-helper/vendor/endi/LICENSE',
        'assets/licenses/LICENSE-filedescriptor': 'native/term-helper/vendor/filedescriptor/LICENSE',
        'assets/licenses/LICENSE-generic-array': 'native/term-helper/vendor/generic-array/LICENSE',
        'assets/licenses/LICENSE-hex': 'native/term-helper/vendor/hex/LICENSE',
        'assets/licenses/LICENSE-inout': 'native/term-helper/vendor/inout/LICENSE',
        'assets/licenses/LICENSE-lazy_static': 'native/term-helper/vendor/lazy_static/LICENSE',
        'assets/licenses/LICENSE-libc': 'native/term-helper/vendor/libc/LICENSE',
        'assets/licenses/LICENSE-linux-raw-sys': 'native/term-helper/vendor/linux-raw-sys/LICENSE',
        'assets/licenses/LICENSE-log': 'native/term-helper/vendor/log/LICENSE',
        'assets/licenses/LICENSE-nix': 'native/term-helper/vendor/nix/LICENSE',
        'assets/licenses/LICENSE-num-bigint': 'native/term-helper/vendor/num-bigint/LICENSE',
        'assets/licenses/LICENSE-num-integer': 'native/term-helper/vendor/num-integer/LICENSE',
        'assets/licenses/LICENSE-num-traits': 'native/term-helper/vendor/num-traits/LICENSE',
        'assets/licenses/LICENSE-portable-pty': 'native/term-helper/vendor/portable-pty/LICENSE',
        'assets/licenses/LICENSE-proc-macro2': 'native/term-helper/vendor/proc-macro2/LICENSE',
        'assets/licenses/LICENSE-quote': 'native/term-helper/vendor/quote/LICENSE',
        'assets/licenses/LICENSE-rustix': 'native/term-helper/vendor/rustix/LICENSE',
        'assets/licenses/LICENSE-serde_core': 'native/term-helper/vendor/serde_core/LICENSE',
        'assets/licenses/LICENSE-serde_derive': 'native/term-helper/vendor/serde_derive/LICENSE',
        'assets/licenses/LICENSE-serde_repr': 'native/term-helper/vendor/serde_repr/LICENSE',
        'assets/licenses/LICENSE-serde': 'native/term-helper/vendor/serde/LICENSE',
        'assets/licenses/LICENSE-serial2': 'native/term-helper/vendor/serial2/LICENSE',
        'assets/licenses/LICENSE-sha2': 'native/term-helper/vendor/sha2/LICENSE',
        'assets/licenses/LICENSE-shared_library': 'native/term-helper/vendor/shared_library/LICENSE',
        'assets/licenses/LICENSE-shell-words': 'native/term-helper/vendor/shell-words/LICENSE',
        'assets/licenses/LICENSE-syn': 'native/term-helper/vendor/syn/LICENSE',
        'assets/licenses/LICENSE-thiserror-impl': 'native/term-helper/vendor/thiserror-impl/LICENSE',
        'assets/licenses/LICENSE-thiserror': 'native/term-helper/vendor/thiserror/LICENSE',
        'assets/licenses/LICENSE-typenum': 'native/term-helper/vendor/typenum/LICENSE',
        'assets/licenses/LICENSE-unicode-ident': 'native/term-helper/vendor/unicode-ident/LICENSE',
        'assets/licenses/LICENSE-uuid': 'native/term-helper/vendor/uuid/LICENSE',
        'assets/licenses/LICENSE-winapi': 'native/term-helper/vendor/winapi/LICENSE',
        'assets/licenses/LICENSE-windows-link': 'native/term-helper/vendor/windows-link/LICENSE',
        'assets/licenses/LICENSE-windows-sys': 'native/term-helper/vendor/windows-sys/LICENSE',
        'assets/licenses/LICENSE-winnow': 'native/term-helper/vendor/winnow/LICENSE',
        'assets/licenses/LICENSE-winreg': 'native/term-helper/vendor/winreg/LICENSE',
        'assets/licenses/LICENSE-zbus_macros': 'native/term-helper/vendor/zbus_macros/LICENSE',
        'assets/licenses/LICENSE-zbus_utils': 'native/term-helper/vendor/zbus_utils/LICENSE',
        'assets/licenses/LICENSE-zbus': 'native/term-helper/vendor/zbus/LICENSE',
        'assets/licenses/LICENSE-zcheapstr': 'native/term-helper/vendor/zcheapstr/LICENSE',
      };
      expect([for (final (_, asset) in bundledLicenses) asset], sources.keys);
      for (final MapEntry(key: asset, value: source) in sources.entries) {
        if (!File(source).existsSync()) continue;
        expect(File(asset).readAsStringSync(), File(source).readAsStringSync(), reason: '$asset differs from $source');
      }
    }, skip: File('../llama.cpp/LICENSE').existsSync() ? null : 'the engine is not next to the app');

    test('every project the engine thanks is named on the page', () {
      final readme = File('../llama.cpp/README.md').readAsStringSync();
      final thanks = readme.substring(readme.indexOf('## Thanks'), readme.indexOf('## License'));
      for (final name in [...thanksProjects, ...thanksPeople]) {
        expect(thanks, contains(name), reason: '$name is not in the engine\'s Thanks section');
      }
      for (final name in RegExp(r'\[([^\]]+)\]\(https://(?:github\.com|arxiv\.org)[^)]*\)').allMatches(thanks)) {
        final label = name[1]!;
        final named = [...thanksProjects, ...thanksPeople].any(label.contains);
        expect(named, isTrue, reason: '"$label" is in the engine\'s Thanks section but not on the page');
      }
    }, skip: File('../llama.cpp/README.md').existsSync() ? null : 'the engine is not next to the app');
  });

  group('author card', () {
    test('only web addresses are opened', () async {
      expect(await openUrl('file:///etc/passwd'), isFalse);
      expect(await openUrl('mailto:someone@example.com'), isFalse);
      expect(await openUrl('not a url'), isFalse);
    });

    test('the photo is a shipped asset and the links are the two profiles', () {
      expect(File('assets/author/author.png').existsSync(), isTrue);
      expect(File('pubspec.yaml').readAsStringSync(), contains('- assets/author/'));
      expect([for (final (name, _) in authorLinks) name], ['GitHub', 'LinkedIn']);
      expect(
        [for (final (_, url) in authorLinks) url],
        ['https://github.com/HarinManiK', 'https://www.linkedin.com/in/harinmani/'],
      );
    });
  });

  group('page', () {
    late Directory dir;
    setUp(() {
      dir = Directory.systemTemp.createTempSync('runmyai-about-');
      // An engine folder with no engine in it.
      File('${dir.path}/settings.json').writeAsStringSync('{"engineFolder": "${dir.path}/no-engine"}');
    });
    tearDown(() => dir.deleteSync(recursive: true));

    Future<void> open(WidgetTester tester) async {
      tester.view.physicalSize = const Size(1000, 2800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            storageProvider.overrideWithValue(Storage(dir)),
            backendProvider.overrideWithValue(DummyBackend()),
            shownModelProvider.overrideWithValue(null),
          ],
          child: MaterialApp(
            theme: buildTheme(Brightness.light),
            home: const Scaffold(body: SettingsPage()),
          ),
        ),
      );
      await tester.tap(find.byKey(const Key('about-link')));
      // The licence texts are read from the app's files.
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 200)));
      await tester.pump();
      await tester.pump();
    }

    testWidgets('Settings opens it, it shows versions, credits and licences, and Back returns', (tester) async {
      LicenseRegistry.addLicense(
        () => Stream.value(LicenseEntryWithLineBreaks(['a_test_package'], 'A test licence text.')),
      );
      await open(tester);
      expect(find.byKey(const Key('about-page')), findsOneWidget);
      expect(find.byKey(const Key('about-author-photo')), findsOneWidget);
      expect(find.text('“$authorQuote”'), findsOneWidget);
      expect(find.text(authorBio), findsOneWidget);
      expect(find.byKey(const Key('about-link-GitHub')), findsOneWidget);
      expect(find.byKey(const Key('about-link-LinkedIn')), findsOneWidget);
      expect(find.text(grawnchName), findsOneWidget);
      expect(find.text('“$grawnchQuote”'), findsOneWidget);
      expect(find.byKey(const Key('about-link-Hugging Face')), findsOneWidget);
      expect(tester.widget<SelectableText>(find.byKey(const Key('about-app-version'))).data, appVersion);
      expect(
        tester.widget<SelectableText>(find.byKey(const Key('about-engine-version'))).data,
        'unknown',
        reason: 'no engine in the folder, none running',
      );
      expect(find.text(authorName), findsOneWidget);
      expect(find.textContaining('are made by Harin Mani Karri'), findsOneWidget);
      expect(find.textContaining('llama.cpp'), findsWidgets);

      expect(find.byKey(Key('licence-${bundledLicenses[0].$1}')), findsNothing, reason: 'the licences start closed');
      expect(find.text('Licences'), findsOneWidget, reason: 'only their heading shows');
      await tester.tap(find.byKey(const Key('fold-Licences')));
      await tester.pump();
      // (texts over 50 KB, Node's and the harness's, are decoded on another isolate: real time has to pass)
      for (var i = 0; i < 20 && find.byKey(Key('licence-${bundledLicenses[0].$1}')).evaluate().isEmpty; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
        await tester.pump();
      }
      for (final (name, _) in bundledLicenses) {
        expect(find.byKey(Key('licence-$name')), findsOneWidget, reason: name);
      }
      expect(find.textContaining('Permission is hereby granted'), findsNothing, reason: 'a licence opens when chosen');
      await tester.tap(find.byKey(Key('licence-${bundledLicenses[1].$1}')));
      await tester.pump();
      expect(find.textContaining('The ggml authors', findRichText: true), findsOneWidget);
      expect(find.textContaining('Harin Mani Karri', findRichText: true), findsWidgets);

      expect(find.byKey(const Key('licence-a_test_package')), findsNothing, reason: 'the packages\' licences start closed');
      await tester.scrollUntilVisible(
        find.byKey(const Key('fold-Flutter and its packages')),
        300,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pump();
      await tester.tap(find.byKey(const Key('fold-Flutter and its packages')));
      await tester.pump();
      await tester.pump();
      await tester.tap(find.byKey(const Key('licence-a_test_package')));
      await tester.pump();
      expect(find.text('A test licence text.', findRichText: true), findsOneWidget);

      // The thanks sentence leaves out the user name of the co-founder, who has his own card.
      final thanks = find.textContaining('whose designs and code it started from');
      for (var i = 0; i < 40 && thanks.evaluate().isEmpty; i++) {
        await tester.drag(find.byType(Scrollable).first, const Offset(0, 500));
        await tester.pump();
      }
      await tester.ensureVisible(thanks);
      expect(tester.widget<Text>(thanks).data, isNot(contains('grawnchtoader')));
      expect(tester.widget<Text>(thanks).data, contains('freedomljc, leloch and hikarioyama'));

      // (Back is at the top: dragged down until it is really on screen, not just built above it)
      final back = find.byKey(const Key('about-back'));
      for (var i = 0; i < 40 && back.hitTestable().evaluate().isEmpty; i++) {
        await tester.drag(find.byType(Scrollable).first, const Offset(0, 500));
        await tester.pump();
      }
      await tester.tap(find.byKey(const Key('about-back')));
      await tester.pump();
      expect(find.byKey(const Key('about-page')), findsNothing);
      expect(find.byKey(const Key('about-link')), findsOneWidget);
    });

    testWidgets('it shows the star ask, Sponsor and all six community links, in order', (tester) async {
      await open(tester);
      expect(find.byKey(const Key('community-star')), findsOneWidget);
      expect(find.byKey(const Key('community-sponsor')), findsOneWidget);
      expect(communityLinks.map((l) => l.$1), ['GitHub', 'Discord', 'YouTube', 'X', 'LinkedIn', 'Hugging Face']);
      for (final (label, _) in communityLinks) {
        expect(find.byKey(Key('community-link-$label')), findsOneWidget, reason: label);
      }
    });

    testWidgets('Settings calls the link Credits with no description; the page keeps its title', (tester) async {
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            storageProvider.overrideWithValue(Storage(dir)),
            backendProvider.overrideWithValue(DummyBackend()),
            shownModelProvider.overrideWithValue(null),
          ],
          child: MaterialApp(
            theme: buildTheme(Brightness.light),
            home: const Scaffold(body: SettingsPage()),
          ),
        ),
      );
      tester.view.physicalSize = const Size(1000, 2800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pump();
      expect(find.text('Credits'), findsOneWidget);
      expect(find.text('About'), findsNothing);
      expect(find.text('Versions, credits and licences.'), findsNothing);
      expect(find.byTooltip('Versions, credits and licences.'), findsNothing);
      expect(find.ancestor(of: find.text('Credits'), matching: find.byType(Tooltip)), findsNothing);
      expect(find.text('About Run My AI'), findsOneWidget);
      await tester.tap(find.byKey(const Key('about-link')));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 200)));
      await tester.pump();
      expect(find.text('About'), findsOneWidget, reason: 'the page\'s title');
    });

    testWidgets('Model credits start closed and name each model\'s maker, quantized file and licence', (tester) async {
      await open(tester);
      expect(find.byKey(const Key('model-credit-Ling 3.0 Flash')), findsNothing);
      await tester.tap(find.byKey(const Key('fold-Model credits')));
      await tester.pump();
      for (final m in modelCredits) {
        expect(find.byKey(Key('model-credit-${m.model}')), findsOneWidget);
        expect(find.text('Made by ${m.maker}. Quantized file by ${m.quant}. Licence: ${m.licence}.'), findsOneWidget);
      }
      expect([for (final m in modelCredits) m.model], ['Ling 3.0 Flash', 'Flint 40B', 'Qwen3.8 Flash Next', 'Qwen4 35B A3B']);
    });
  });
}
