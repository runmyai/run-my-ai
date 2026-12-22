// The Store screens (Models / Skills / Installed) over a local stand-in of the website's store API (our entries sealed
// with the tests' own key, skills.sh's live) and of GitHub's archives: our entries first, only sealed ones of ours
// shown, the Store unreachable, install from a card, Installed with the Store's word (newer + Update all), and
// Details date resolution.
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:runmyai/data/storage.dart';
import 'package:runmyai/engine/runtime_install.dart';
import 'package:runmyai/harness/harness_chat_client.dart';
import 'package:runmyai/harness/skills_env.dart';
import 'package:runmyai/state/chats.dart';
import 'package:runmyai/state/installed.dart';
import 'package:runmyai/state/providers.dart';
import 'package:runmyai/state/store.dart';
import 'package:runmyai/theme.dart';
import 'package:runmyai/ui/pages/store_page.dart';
import 'package:runmyai/ui/settings/skills_section.dart';

import 'fake_harness_client.dart';
import 'signing.dart';

Map<String, Object?> _skill(String owner, String repo, String name, {String from = 'skills.sh', String? fingerprint}) => {
  'id': 'skills.sh:$owner/$repo/$name',
  'kind': 'skill',
  'from': from,
  'name': name,
  'description': '$name does things.',
  'author': owner,
  'official': false,
  'source': 'github:$owner/$repo',
  'skill': name,
  'version': '',
  'fingerprint': fingerprint,
  'popularity': 1200,
  'license': '',
  'repo': 'https://github.com/$owner/$repo',
};

Map<String, String> _seal(Map<String, Object?> entry) {
  final e = jsonEncode(entry);
  return {'e': e, 's': testSign(utf8.encode(e))};
}

/// A GitHub archive of one repo holding `skills/<name>/SKILL.md`.
List<int> _repoArchive(String name, {String body = 'Body'}) {
  final tar = Archive();
  final bytes = utf8.encode('---\nname: $name\ndescription: $name does things.\n---\n$body\n');
  tar.addFile(ArchiveFile('repo-abc123/skills/$name/SKILL.md', bytes.length, bytes));
  return GZipEncoder().encode(TarEncoder().encode(tar));
}

/// No chats: the Installed list reads only Run My AI's own skills.
class _NoChats extends ChatsNotifier {
  @override
  ChatsState build() => const ChatsState();
}

void main() {
  late HttpServer server;
  late String storeUrl;
  late FakeHarnessClient client;
  late List<Map<String, Object?>> ours;
  late List<Map<String, Object?>> live;
  late List<Map<String, Object?>> livePage;
  late List<Map<String, String>> extraSealed;
  late List<Map<String, String>> asked;
  late List<String> archiveRefs;
  late List<String> rawPaths;
  late bool treeEnabled;
  late bool down;
  late Directory data;
  late SkillsEnv fakeSkillsEnv;
  late List<List<String>> envInstalls;
  late String archiveBody;
  final oldArchiveBase = githubArchiveBase;
  final oldApiBase = githubApiBase;
  final oldRawBase = githubRawBase;

  setUp(() async {
    useTestKey();
    ours = [_skill('runmyai', 'skills', 'our-skill', from: 'ours', fingerprint: 'c2')];
    live = [_skill('acme', 'skills', 'some-skill')];
    livePage = [];
    extraSealed = [];
    asked = [];
    archiveRefs = [];
    rawPaths = [];
    treeEnabled = false;
    down = false;
    archiveBody = 'Body';
    // Real loopback HTTP for the stand-in: flutter_test's mock client (installed by the binding) answers 400.
    HttpOverrides.global = null;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      final q = request.uri.queryParameters;
      if (treeEnabled && request.uri.path.contains('/git/trees/')) {
        request.response.headers.contentType = ContentType.json;
        request.response.write(jsonEncode({
          'truncated': false,
          'tree': [
            {'type': 'blob', 'path': 'skills/some-skill/SKILL.md', 'size': 56, 'mode': '100644'},
            {'type': 'blob', 'path': 'skills/some-skill/extra.txt', 'size': 5, 'mode': '100644'},
            {'type': 'blob', 'path': 'unrelated/big.txt', 'size': 999, 'mode': '100644'},
          ],
        }));
        await request.response.close();
        return;
      }
      if (treeEnabled && request.uri.path.startsWith('/acme/skills/')) {
        rawPaths.add(request.uri.path);
        request.response.write(
          request.uri.path.endsWith('SKILL.md')
              ? '---\nname: some-skill\ndescription: some-skill does things.\n---\nBody\n'
              : 'extra',
        );
        await request.response.close();
        return;
      }
      if (request.uri.path.contains('/commits/')) {
        request.response.headers.contentType = ContentType.json;
        request.response.write(jsonEncode({'sha': 'a' * 40}));
        await request.response.close();
        return;
      }
      if (request.uri.path.contains('/tar.gz/')) {
        // GitHub's archive: /<owner>/<repo>/tar.gz/<ref>
        final repo = request.uri.pathSegments[1];
        archiveRefs.add(request.uri.pathSegments[3]);
        request.response.add(_repoArchive(repo == 'skills' ? 'some-skill' : repo, body: archiveBody));
        await request.response.close();
        return;
      }
      asked.add(q);
      Object? body;
      if (down) {
        request.response.statusCode = 500;
      } else if (q['models'] != null) {
        body = {'models': <Object?>[]};
      } else if (q['ids'] != null) {
        // ours sealed, skills.sh's live; ours no longer listed come back as missing
        final ids = q['ids']!.split(',');
        final listed = {for (final e in ours) e['id']: e};
        body = {
          'items': [for (final id in ids) if (listed[id] != null) _seal(listed[id]!)],
          'live': [for (final e in live) if (ids.contains(e['id'])) e],
          'missing': <Object?>[],
        };
      } else {
        final listedLive = livePage.isEmpty ? live : livePage;
        body = {
          'total': ours.length + listedLive.length,
          'items': [for (final e in ours) _seal(e), ...extraSealed],
          'live': listedLive,
        };
      }
      request.response.headers.contentType = ContentType.json;
      if (body != null) request.response.write(jsonEncode(body));
      await request.response.close();
    });
    storeUrl = 'http://127.0.0.1:${server.port}/api/store';
    githubArchiveBase = 'http://127.0.0.1:${server.port}';
    githubApiBase = 'http://127.0.0.1:${server.port}';
    githubRawBase = 'http://127.0.0.1:${server.port}';
    client = FakeHarnessClient();
    data = Directory.systemTemp.createTempSync('runmyai-store-');
    envInstalls = [];
    fakeSkillsEnv = SkillsEnv(
      RuntimePaths('${data.path}/runtime', 'linux'),
      runner: (exe, args, env) async {
        if (args.length > 3 && args[1] == 'install') envInstalls.add([...args.skip(4)]);
        return (exitCode: 0, stderr: '');
      },
    );
    addTearDown(() async {
      githubArchiveBase = oldArchiveBase;
      githubApiBase = oldApiBase;
      githubRawBase = oldRawBase;
      await server.close(force: true);
      await client.dispose();
      data.deleteSync(recursive: true);
    });
  });

  /// Real-async pumps: the store fetches are real loopback HTTP and the seals are checked on another isolate.
  Future<void> pumpReal(WidgetTester tester) async {
    for (var i = 0; i < 25; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
      await tester.pump();
    }
  }

  Future<void> pumpStore(WidgetTester tester, {bool fresh = false}) async {
    tester.view.physicalSize = const Size(1600, 1400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      ProviderScope(
        key: fresh ? UniqueKey() : null,
        overrides: [
          harnessChatClientProvider.overrideWithValue(client),
          storeUrlProvider.overrideWithValue(storeUrl),
          storageProvider.overrideWithValue(Storage(data)),
          skillsEnvProvider.overrideWithValue(fakeSkillsEnv),
          chatsProvider.overrideWith(_NoChats.new),
        ],
        child: MaterialApp(theme: buildTheme(Brightness.light), home: const Scaffold(body: StorePage())),
      ),
    );
    await pumpReal(tester);
  }

  testWidgets('Skills lists ours first, then skills.sh; the search asks the Store', (tester) async {
    await pumpStore(tester);
    await tester.tap(find.byKey(const Key('store-tab-skills')));
    await pumpReal(tester);
    expect(find.text('our-skill'), findsOneWidget);
    expect(find.text('some-skill'), findsOneWidget);
    expect(tester.getTopLeft(find.text('our-skill')).dx, lessThan(tester.getTopLeft(find.text('some-skill')).dx));
    expect(asked.where((q) => q['tab'] == 'skill'), isNotEmpty);
    await tester.enterText(find.byKey(const Key('store-search')), 'pdf');
    await tester.pump(const Duration(milliseconds: 400));
    await pumpReal(tester);
    expect(asked.last['q'], 'pdf');
  });

  testWidgets('an entry of ours whose seal does not check out is not shown', (tester) async {
    final forged = jsonEncode(_skill('evil', 'skills', 'forged', from: 'ours'));
    extraSealed = [{'e': forged, 's': testSign(utf8.encode('something else'))}];
    await pumpStore(tester);
    await tester.tap(find.byKey(const Key('store-tab-skills')));
    await pumpReal(tester);
    expect(find.text('some-skill'), findsOneWidget);
    expect(find.text('forged'), findsNothing);
  });

  testWidgets('while the website cannot be reached, Skills says so and keeps nothing', (tester) async {
    down = true;
    await pumpStore(tester);
    await tester.tap(find.byKey(const Key('store-tab-skills')));
    await pumpReal(tester);
    expect(find.text(storeUnreachableText), findsOneWidget);
    expect(find.text('some-skill'), findsNothing);
  });

  testWidgets('Install from a card writes the skill with its Store origin', (tester) async {
    await pumpStore(tester);
    await tester.tap(find.byKey(const Key('store-tab-skills')));
    await pumpReal(tester);
    await tester.tap(find.byKey(const Key('store-install-skills.sh:acme/skills/some-skill')));
    await pumpReal(tester);
    final skill = File('${data.path}/skills/some-skill/SKILL.md');
    expect(skill.existsSync(), isTrue);
    expect(skill.readAsStringSync(), contains('skills.sh:acme/skills/some-skill#'));
  });

  testWidgets('auto-installs missing Python needs right after a skill installs', (tester) async {
    archiveBody = '```python\nimport yaml\n```';
    live = [_skill('acme', 'skills', 'some-skill')];
    client.skillsFixture = ({folder, includeDisabled = false}) => [
      SkillCommand(
        name: 'some-skill',
        description: 'some-skill does things.',
        sourceLabel: 'ours',
        skillPath: '${data.path}/skills/some-skill/SKILL.md',
        shadowed: false,
        disabled: false,
        diagnostics: const [],
        needsPrograms: const [],
        needsPython: const [(module: 'yaml', package: 'PyYAML')],
        needsMissingPrograms: const [],
        needsMissingPython: const [(module: 'yaml', package: 'PyYAML')],
      ),
    ];
    await pumpStore(tester);
    await tester.tap(find.byKey(const Key('store-tab-skills')));
    await pumpReal(tester);
    await tester.tap(find.byKey(const Key('store-install-skills.sh:acme/skills/some-skill')));
    await pumpReal(tester);
    expect(envInstalls, isNotEmpty);
    expect(envInstalls.last, contains('PyYAML'));
  });

  testWidgets('Keep both renames the second skill so both stay usable', (tester) async {
    final existingDir = Directory('${data.path}/skills/some-skill')..createSync(recursive: true);
    File('${existingDir.path}/SKILL.md').writeAsStringSync('---\nname: some-skill\ndescription: old\n---\nOld body\n');
    await pumpStore(tester);
    await tester.tap(find.byKey(const Key('store-tab-skills')));
    await pumpReal(tester);
    await tester.tap(find.byKey(const Key('store-install-skills.sh:acme/skills/some-skill')));
    await pumpReal(tester);
    expect(find.text('Keep both'), findsOneWidget);
    await tester.tap(find.text('Keep both'));
    await pumpReal(tester);
    final second = File('${data.path}/skills/some-skill-2/SKILL.md');
    expect(second.existsSync(), isTrue);
    expect(second.readAsStringSync(), contains('name: some-skill-2'));
    expect(File('${existingDir.path}/SKILL.md').readAsStringSync(), contains('Old body'));
    final meta = File('${data.path}/skills/some-skill-2/.runmyai-skill.json').readAsStringSync();
    expect(meta, contains('"skill":"some-skill-2"'));
  });

  testWidgets('Install from a Skills card resolves the commit so Installed shows no fake Update', (tester) async {
    livePage = [_skill('acme', 'skills', 'some-skill')];
    live = [_skill('acme', 'skills', 'some-skill', fingerprint: 'c7')];
    await pumpStore(tester);
    await tester.tap(find.byKey(const Key('store-tab-skills')));
    await pumpReal(tester);
    await tester.tap(find.byKey(const Key('store-install-skills.sh:acme/skills/some-skill')));
    await pumpReal(tester);
    final skill = File('${data.path}/skills/some-skill/SKILL.md');
    expect(skill.existsSync(), isTrue);
    expect(archiveRefs, ['c7']);
    expect(skill.readAsStringSync(), contains('skills.sh:acme/skills/some-skill#c7'));
    client.skillsFixture = ({folder, includeDisabled = false}) => [
      SkillCommand(
        name: 'some-skill',
        description: 'some-skill does things.',
        sourceLabel: 'ours',
        skillPath: skill.path,
        shadowed: false,
        disabled: false,
        diagnostics: const [],
        needsPrograms: const [],
        needsPython: const [],
        needsMissingPrograms: const [],
        needsMissingPython: const [],
        storeOrigin: 'skills.sh:acme/skills/some-skill#c7',
      ),
    ];
    await pumpStore(tester, fresh: true);
    await tester.tap(find.byKey(const Key('store-tab-installed')));
    await pumpReal(tester);
    expect(find.byKey(const Key('skill-update-some-skill')), findsNothing);
    expect(find.byKey(const Key('installed-update-all')), findsNothing);
  });

  test('lookUpStore keeps a sealed entry when a live entry shares the same id', () async {
    ours = [_skill('runmyai', 'skills', 'our-skill', from: 'ours', fingerprint: 'sealed-sha')];
    live = [_skill('runmyai', 'skills', 'our-skill', from: 'skills.sh', fingerprint: 'live-sha')];
    final lookup = await lookUpStore(storeUrl, ['skills.sh:runmyai/skills/our-skill']);
    expect(lookup.entries['skills.sh:runmyai/skills/our-skill']?.fingerprint, 'sealed-sha');
  });

  testWidgets('Installed: a newer Store version marks Update available', (tester) async {
    final dir = Directory('${data.path}/skills/our-skill')..createSync(recursive: true);
    client.skillsFixture = ({folder, includeDisabled = false}) => [
      SkillCommand(
        name: 'our-skill',
        description: 'our-skill does things.',
        sourceLabel: 'ours',
        skillPath: '${dir.path}/SKILL.md',
        shadowed: false,
        disabled: false,
        diagnostics: const [],
        needsPrograms: const [],
        needsPython: const [],
        needsMissingPrograms: const [],
        needsMissingPython: const [],
        storeOrigin: 'skills.sh:runmyai/skills/our-skill#c1',
      ),
    ];
    await pumpStore(tester);
    await tester.tap(find.byKey(const Key('store-tab-installed')));
    await pumpReal(tester);
    expect(find.text('Update available'), findsOneWidget);
  });

  testWidgets('Installed: a skills.sh skill\'s newer commit comes in the live answer and marks Update available', (tester) async {
    final dir = Directory('${data.path}/skills/some-skill')..createSync(recursive: true);
    File('${dir.path}/SKILL.md').writeAsStringSync('---\nname: some-skill\n---\nBody\n');
    client.skillsFixture = ({folder, includeDisabled = false}) => [
      SkillCommand(
        name: 'some-skill',
        description: 'some-skill does things.',
        sourceLabel: 'ours',
        skillPath: '${dir.path}/SKILL.md',
        shadowed: false,
        disabled: false,
        diagnostics: const [],
        needsPrograms: const [],
        needsPython: const [],
        needsMissingPrograms: const [],
        needsMissingPython: const [],
        storeOrigin: 'skills.sh:acme/skills/some-skill#c1',
      ),
    ];
    live = [_skill('acme', 'skills', 'some-skill', fingerprint: 'c2')];
    await pumpStore(tester);
    await tester.tap(find.byKey(const Key('store-tab-installed')));
    await pumpReal(tester);
    expect(find.text('Update available'), findsOneWidget);
  });

  testWidgets('Installed: a skill the user edited offers no update and says so', (tester) async {
    await pumpStore(tester);
    await tester.tap(find.byKey(const Key('store-tab-skills')));
    await pumpReal(tester);
    await tester.tap(find.byKey(const Key('store-install-skills.sh:acme/skills/some-skill')));
    await pumpReal(tester);
    final file = File('${data.path}/skills/some-skill/SKILL.md');
    expect(file.existsSync(), isTrue);
    // the user edits it, and the Store has a newer commit than the one installed
    file.writeAsStringSync('${file.readAsStringSync()}\nMy own words\n');
    live = [_skill('acme', 'skills', 'some-skill', fingerprint: 'c9')];
    client.skillsFixture = ({folder, includeDisabled = false}) => [
      SkillCommand(
        name: 'some-skill',
        description: 'some-skill does things.',
        sourceLabel: 'ours',
        skillPath: file.path,
        shadowed: false,
        disabled: false,
        diagnostics: const [],
        needsPrograms: const [],
        needsPython: const [],
        needsMissingPrograms: const [],
        needsMissingPython: const [],
        storeOrigin: 'skills.sh:acme/skills/some-skill#c2',
      ),
    ];
    // the app checks again at its next start: the edit and the newer commit are seen then
    await pumpStore(tester, fresh: true);
    await tester.tap(find.byKey(const Key('store-tab-installed')));
    await pumpReal(tester);
    expect(find.text('Update available'), findsNothing, reason: 'an edited skill is not updated');
    expect(find.text('Edited by you — updates stopped'), findsOneWidget);
  });

  testWidgets('Installed: an old install with nothing recorded still gets its update', (tester) async {
    final dir = Directory('${data.path}/skills/some-skill')..createSync(recursive: true);
    File('${dir.path}/SKILL.md').writeAsStringSync('---\nname: some-skill\n---\nBody\n');
    client.skillsFixture = ({folder, includeDisabled = false}) => [
      SkillCommand(
        name: 'some-skill',
        description: 'some-skill does things.',
        sourceLabel: 'ours',
        skillPath: '${dir.path}/SKILL.md',
        shadowed: false,
        disabled: false,
        diagnostics: const [],
        needsPrograms: const [],
        needsPython: const [],
        needsMissingPrograms: const [],
        needsMissingPython: const [],
        storeOrigin: 'skills.sh:acme/skills/some-skill#c1',
      ),
    ];
    live = [_skill('acme', 'skills', 'some-skill', fingerprint: 'c2')];
    await pumpStore(tester);
    await tester.tap(find.byKey(const Key('store-tab-installed')));
    await pumpReal(tester);
    expect(find.text('Update available'), findsOneWidget, reason: 'nothing recorded yet = unchanged');
    final prints = File('${data.path}/skill_prints.json');
    expect(prints.existsSync(), isTrue, reason: 'the files are recorded at the first check');
    expect(prints.readAsStringSync(), contains('some-skill'));
  });

  testWidgets('Installed: nothing from the Store = no Update available', (tester) async {
    await pumpStore(tester);
    await tester.tap(find.byKey(const Key('store-tab-installed')));
    await pumpReal(tester);
    expect(find.text('Update available'), findsNothing);
  });

  testWidgets('Installed hides Add from link; Details resolves date for uninstalled skills and raw tree installs skill folder only', (tester) async {
    livePage = [_skill('acme', 'skills', 'some-skill')];
    live = [{..._skill('acme', 'skills', 'some-skill', fingerprint: 'deadbeef'), 'version': '2026-12-19', 'path': 'skills/some-skill'}];
    treeEnabled = true;

    await pumpStore(tester);
    await tester.tap(find.byKey(const Key('store-tab-installed')));
    await pumpReal(tester);
    expect(find.byKey(const Key('add-from-link')), findsNothing);

    await tester.tap(find.byKey(const Key('store-tab-skills')));
    await pumpReal(tester);
    await tester.tap(find.byKey(const Key('store-details-skills.sh:acme/skills/some-skill')));
    await pumpReal(tester);
    expect(find.textContaining('Dec 19, 2026'), findsOneWidget);
    expect(asked.any((q) => q['ids'] == 'skills.sh:acme/skills/some-skill' && q['fast'] == '1'), isTrue);
    await tester.tap(find.byKey(const Key('store-details-close')));
    await tester.pump();

    asked.clear();
    await tester.tap(find.byKey(const Key('store-install-skills.sh:acme/skills/some-skill')));
    await pumpReal(tester);
    expect(asked.where((q) => q['ids'] != null), isEmpty, reason: 'cached details lookup is reused by install');
    expect(archiveRefs, isEmpty, reason: 'tree path skips whole-repo archive');
    expect(rawPaths.any((p) => p.contains('SKILL.md')), isTrue);
    expect(rawPaths.any((p) => p.contains('extra.txt')), isTrue);
    expect(rawPaths.any((p) => p.contains('big.txt')), isFalse);
    expect(File('${data.path}/skills/some-skill/extra.txt').existsSync(), isTrue);
  });


  testWidgets('Details shows compatibility from SKILL.md and Needs with Add key', (tester) async {
    final dir = Directory('${data.path}/skills/some-skill')..createSync(recursive: true);
    File('${dir.path}/SKILL.md').writeAsStringSync(
      '---\nname: some-skill\ndescription: Some.\ncompatibility: macOS only\n---\nBody\n',
    );
    client.skillsFixture = ({folder, includeDisabled = false}) => [
      SkillCommand(
        name: 'some-skill',
        description: 'some-skill does things.',
        sourceLabel: 'ours',
        skillPath: '${dir.path}/SKILL.md',
        shadowed: false,
        disabled: false,
        diagnostics: const [],
        needsPrograms: const ['ffmpeg'],
        needsPython: const [],
        needsMissingPrograms: const ['ffmpeg'],
        needsMissingPython: const [],
        needsKeys: const ['RUNCOMFY_TOKEN'],
        needsMissingKeys: const ['RUNCOMFY_TOKEN'],
        needsProgramLines: const [(program: 'ffmpeg', line: 'brew install ffmpeg')],
        storeOrigin: 'skills.sh:acme/skills/some-skill#deadbeef',
      ),
    ];
    live = [{..._skill('acme', 'skills', 'some-skill', fingerprint: 'deadbeef'), 'version': '2026-12-19'}];
    await pumpStore(tester);
    await tester.tap(find.byKey(const Key('store-tab-skills')));
    await pumpReal(tester);
    await tester.tap(find.byKey(const Key('store-details-skills.sh:acme/skills/some-skill')));
    await pumpReal(tester);
    expect(find.textContaining('macOS only — not for this system'), findsOneWidget);
    expect(find.textContaining('Needs: program ffmpeg (missing: brew install ffmpeg), key RUNCOMFY_TOKEN (missing)'), findsOneWidget);
    expect(find.byKey(const Key('store-add-key-RUNCOMFY_TOKEN')), findsOneWidget);
    await tester.tap(find.byKey(const Key('store-details-close')));
    await tester.pump();
  });

  testWidgets('Card shows standing date for an installed skill without a local date field', (tester) async {
    final dir = Directory('${data.path}/skills/some-skill')..createSync(recursive: true);
    File('${dir.path}/SKILL.md').writeAsStringSync('---\nname: some-skill\n---\nBody\n');
    client.skillsFixture = ({folder, includeDisabled = false}) => [
      SkillCommand(
        name: 'some-skill',
        description: 'some-skill does things.',
        sourceLabel: 'ours',
        skillPath: '${dir.path}/SKILL.md',
        shadowed: false,
        disabled: false,
        diagnostics: const [],
        needsPrograms: const [],
        needsPython: const [],
        needsMissingPrograms: const [],
        needsMissingPython: const [],
        storeOrigin: 'skills.sh:acme/skills/some-skill#deadbeef',
      ),
    ];
    live = [{..._skill('acme', 'skills', 'some-skill', fingerprint: 'deadbeef'), 'version': '2026-12-19'}];
    await pumpStore(tester);
    await tester.tap(find.byKey(const Key('store-tab-skills')));
    await pumpReal(tester);
    expect(find.text('Dec 19, 2026'), findsOneWidget);
  });
}
