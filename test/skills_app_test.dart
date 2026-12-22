// Settings -> Skills (lib/ui/settings/skills_section.dart) and the switches behind it:
// prefs round trip (global offs, per-project offs keyed by folder), the effective disabled
// list riding the one set_safety push (at bind and on toggle), rows/groups/marks from a
// fixture catalog, and Delete only ever offered (and only ever acting) on our own skills.
// Run: flutter test test/skills_app_test.dart
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:runmyai/data/models.dart';
import 'package:runmyai/data/storage.dart';
import 'package:runmyai/harness/harness_chat_client.dart';
import 'package:runmyai/state/chats.dart';
import 'package:runmyai/state/installed.dart';
import 'package:runmyai/state/prefs.dart';
import 'package:runmyai/state/providers.dart';
import 'package:runmyai/state/chat_settings.dart';
import 'package:runmyai/theme.dart';
import 'package:runmyai/ui/buttons.dart';
import 'package:runmyai/ui/settings/skills_section.dart';

import 'fake_harness_client.dart';

class _Chats extends ChatsNotifier {
  _Chats(this.projectFolder);
  final String? projectFolder;

  @override
  ChatsState build() => ChatsState(
    openId: 'cA',
    chats: [
      ChatInfo(id: 'cA', title: 'A', createdAt: DateTime(2026), updatedAt: DateTime(2026), kind: ChatKind.code, mainFolder: projectFolder),
      ChatInfo(id: 'cB', title: 'B', createdAt: DateTime(2026), updatedAt: DateTime(2026)),
    ],
  );
}

SkillCommand skill({
  required String name,
  String description = 'Does things.',
  String sourceLabel = 'ours',
  String? skillPath,
  bool shadowed = false,
  String storeOrigin = '',
  List<String> diagnostics = const [],
  List<String> missingPrograms = const [],
  List<({String module, String package})> missingPython = const [],
}) => SkillCommand(
  name: name,
  description: description,
  sourceLabel: sourceLabel,
  skillPath: skillPath ?? '/data/skills/$name/SKILL.md',
  shadowed: shadowed,
  disabled: false,
  diagnostics: diagnostics,
  needsPrograms: missingPrograms,
  needsPython: missingPython,
  needsMissingPrograms: missingPrograms,
  needsMissingPython: missingPython,
  storeOrigin: storeOrigin,
);

void main() {
  late Directory dir;
  late Directory project;
  late Directory oursDir;
  late String projectFolder;
  late FakeHarnessClient client;
  late ProviderContainer container;

  Future<void> settle([int ms = 30]) => Future<void>.delayed(Duration(milliseconds: ms));

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('runmyai-skills-app-');
    project = Directory('${dir.path}/proj')..createSync(recursive: true);
    projectFolder = project.path;
    oursDir = Directory('${dir.path}/data/skills/demo')..createSync(recursive: true);
    File('${oursDir.path}/SKILL.md').writeAsStringSync('---\nname: demo\ndescription: Demo skill.\n---\nBody\n');
    client = FakeHarnessClient();
    container = ProviderContainer(
      overrides: [
        storageProvider.overrideWithValue(Storage(dir)),
        harnessChatClientProvider.overrideWithValue(client),
        chatsProvider.overrideWith(() => _Chats(projectFolder)),
      ],
    );
    container.read(chatSettingsProvider);
    container.read(prefsProvider);
    await settle();
  });

  tearDown(() async {
    container.dispose();
    await client.dispose();
    dir.deleteSync(recursive: true);
  });

  PrefsNotifier prefs() => container.read(prefsProvider.notifier);
  ChatSettingsNotifier settings() => container.read(chatSettingsProvider.notifier);

  group('skill switch prefs', () {
    test('global and per-project offs round trip through storage; effective list is their union', () async {
      final notifier = prefs();
      notifier.setSkillDisabled('cv-writer', disabled: true);
      notifier.setSkillDisabled('invoice-helper', disabled: true, projectFolder: projectFolder);
      notifier.setSkillDisabled('other-project-skill', disabled: true, projectFolder: '/elsewhere/proj');
      await settle();

      final saved = Storage(dir).readPrefs();
      expect(saved.disabledSkills, contains('cv-writer'));
      expect(saved.disabledSkillsByProject.values.expand((v) => v), containsAll(['invoice-helper', 'other-project-skill']));

      final state = container.read(prefsProvider);
      expect(state.skillDisabled('cv-writer', projectFolder: projectFolder), isTrue);
      expect(state.skillDisabled('invoice-helper', projectFolder: projectFolder), isTrue);
      expect(state.skillDisabled('invoice-helper', projectFolder: '/elsewhere/proj'), isFalse);
      expect(state.skillDisabled('invoice-helper'), isFalse, reason: 'per-project offs are not global');
      expect(
        state.effectiveDisabledSkills(projectFolder: projectFolder),
        containsAll(['cv-writer', 'invoice-helper']),
      );
      expect(state.effectiveDisabledSkills(projectFolder: projectFolder), isNot(contains('other-project-skill')));
      expect(state.effectiveDisabledSkills(), ['cv-writer']);

      // A trailing slash spells the same folder.
      expect(state.skillDisabled('invoice-helper', projectFolder: '$projectFolder/'), isTrue);

      // Turning back on removes only that scope's entry.
      notifier.setSkillDisabled('invoice-helper', disabled: false, projectFolder: projectFolder);
      await settle();
      expect(container.read(prefsProvider).skillDisabled('invoice-helper', projectFolder: projectFolder), isFalse);
      expect(container.read(prefsProvider).skillDisabled('cv-writer', projectFolder: projectFolder), isTrue);
      expect(Storage(dir).readPrefs().disabledSkillsByProject.values.expand((v) => v), isNot(contains('invoice-helper')));
    });
  });

  group('the one set_chat_settings push', () {
    test('bind carries the effective list for the chat folder', () async {
      prefs().setSkillDisabled('cv-writer', disabled: true);
      prefs().setSkillDisabled('invoice-helper', disabled: true, projectFolder: projectFolder);
      prefs().setSkillDisabled('elsewhere-skill', disabled: true, projectFolder: '/elsewhere/proj');
      await settle();
      client.settingsCalls.clear();

      settings().noteSession('cA', 'sess-1');
      await settings().pushBound(chatId: 'cA', sessionId: 'sess-1');
      expect(client.settingsCalls, hasLength(1), reason: 'one push per bind');
      final call = client.settingsCalls.single;
      expect(call['sessionId'], 'sess-1');
      expect(call['skillsDisabled'], containsAll(['cv-writer', 'invoice-helper']));
      expect(call['skillsDisabled'], isNot(contains('elsewhere-skill')));

      // A chat without a folder takes only the global offs.
      client.settingsCalls.clear();
      await settings().pushBound(chatId: 'cB', sessionId: 'sess-2');
      expect(client.settingsCalls.single['skillsDisabled'], ['cv-writer']);
    });

    test('a toggle pushes the updated effective list in the one push', () async {
      settings().noteSession('cA', 'sess-1');
      await settings().pushBound(chatId: 'cA', sessionId: 'sess-1');
      client.settingsCalls.clear();

      prefs().setSkillDisabled('cv-writer', disabled: true);
      await settings().pushAllNow();
      expect(client.settingsCalls, hasLength(1));
      expect(client.settingsCalls.single['skillsDisabled'], contains('cv-writer'));
    });
  });

  group('the section widget', () {
    late Directory skillsOurs;
    late Directory skillsProject;

    Future<void> pumpSection(WidgetTester tester, {bool storeMode = false}) async {
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            theme: buildTheme(Brightness.light),
            home: Scaffold(body: SingleChildScrollView(child: SkillsSection(storeMode: storeMode))),
          ),
        ),
      );
      for (var i = 0; i < 20; i++) {
        await tester.pump(const Duration(milliseconds: 20));
      }
    }

    setUp(() async {
      skillsOurs = Directory('${dir.path}/data/skills/cv-writer')..createSync(recursive: true);
      File('${skillsOurs.path}/SKILL.md').writeAsStringSync('---\nname: cv-writer\n---\nBody\n');
      skillsProject = Directory('$projectFolder/.agents/skills/invoice-helper')..createSync(recursive: true);
      File('${skillsProject.path}/SKILL.md').writeAsStringSync('---\nname: invoice-helper\n---\nBody\n');
      client.skillsFixture = ({folder, includeDisabled = false}) {
        if (folder == null) {
          return [
            skill(name: 'cv-writer', description: 'Write a CV.', skillPath: '${skillsOurs.path}/SKILL.md'),
            skill(name: 'needs-skill', description: 'Needs things.', missingPrograms: ['ffmpeg'], missingPython: [(module: 'cv2', package: 'opencv-python')]),
            skill(name: 'broken-skill', description: '', diagnostics: ['no description']),
            skill(name: 'linked-skill', description: 'From a link.', storeOrigin: 'link'),
          ];
        }
        return [
          skill(
            name: 'invoice-helper',
            description: 'Chases invoices.',
            sourceLabel: '.agents',
            skillPath: '${skillsProject.path}/SKILL.md',
          ),
          skill(name: 'cv-writer', description: 'Project copy.', sourceLabel: '.claude', skillPath: '$projectFolder/.claude/skills/cv-writer/SKILL.md', shadowed: true),
        ];
      };
    });

    testWidgets('lists installed skills and project groups; rows carry project source and the marks', (tester) async {
      await pumpSection(tester);
      expect(find.text('Ours'), findsNothing);
      expect(find.text('proj'), findsWidgets);
      expect(find.text('cv-writer'), findsWidgets);
      expect(find.text('invoice-helper'), findsOneWidget);
      expect(
        find.textContaining('Needs: program ffmpeg (missing), Python library opencv-python (import cv2) (missing)'),
        findsOneWidget,
      );
      expect(find.text("Can't load: no description"), findsOneWidget);
      expect(find.text('Not used: a project skill has the same name'), findsOneWidget);
      expect(find.text('Not from the store'), findsOneWidget);
      // The catalog was read for ours and for the project folder, disabled included.
      expect(client.skillsCalls, contains((folder: null, includeDisabled: true)));
      expect(client.skillsCalls, contains((folder: projectFolder, includeDisabled: true)));
    });

    testWidgets('a toggle persists and pushes; Delete exists only for ours and really deletes', (tester) async {
      settings().noteSession('cA', 'sess-1');
      await pumpSection(tester);
      await tester.tap(find.byKey(const Key('skill-toggle-cv-writer-ours')));
      await tester.pump();
      expect(container.read(prefsProvider).skillDisabled('cv-writer'), isTrue);
      expect(Storage(dir).readPrefs().disabledSkills, contains('cv-writer'));
      await tester.pump(const Duration(milliseconds: 60));
      expect(client.settingsCalls.last['skillsDisabled'], contains('cv-writer'));

      // Project skills are the user's files: no Delete button there.
      expect(find.byKey(const Key('skill-delete-invoice-helper-proj')), findsNothing);
      expect(find.byKey(const Key('skill-delete-cv-writer-proj')), findsNothing);

      // Our skill: Delete asks first, then removes its folder.
      await tester.tap(find.byKey(const Key('skill-delete-cv-writer-ours')));
      await tester.pump();
      expect(find.byKey(const Key('skill-delete-confirm')), findsOneWidget);
      await tester.tap(find.byKey(const Key('skill-delete-confirm')));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
      for (var i = 0; i < 20; i++) {
        await tester.pump(const Duration(milliseconds: 20));
      }
      expect(skillsOurs.existsSync(), isFalse);
      final trash = Directory('${dir.path}/skills-trash');
      expect(trash.listSync().where((e) => e.path.contains('cv-writer')), isNotEmpty);

      // Undo puts the folder back with its files.
      expect(find.text('Undo'), findsOneWidget);
      await tester.tap(find.text('Undo'));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
      for (var i = 0; i < 20; i++) {
        await tester.pump(const Duration(milliseconds: 20));
      }
      expect(skillsOurs.existsSync(), isTrue);
      expect(File('${skillsOurs.path}/SKILL.md').existsSync(), isTrue);
      expect(trash.listSync().where((e) => e.path.contains('cv-writer')), isEmpty);
    });

    testWidgets('Store -> Installed shows project skills grouped, toggles them per project, and keeps global marks', (tester) async {
      await pumpSection(tester, storeMode: true);
      expect(find.text('proj'), findsWidgets);
      expect(find.text('invoice-helper'), findsOneWidget);
      expect(find.byKey(const Key('skill-delete-cv-writer-ours')), findsOneWidget);
      expect(find.byKey(const Key('skill-delete-invoice-helper-proj')), findsNothing);
      expect(find.byKey(const Key('skill-ask-model')), findsNothing);
      expect(find.byKey(const Key('skills-env-toggle')), findsNothing);
      expect(find.text('Not used: a project skill has the same name'), findsOneWidget);

      final projectToggle = find.byKey(const Key('skill-toggle-invoice-helper-proj'));
      await tester.ensureVisible(projectToggle);
      await tester.pump();
      await tester.tap(projectToggle);
      await tester.pump();
      expect(container.read(prefsProvider).skillDisabled('invoice-helper', projectFolder: projectFolder), isTrue);
      expect(container.read(prefsProvider).skillDisabled('invoice-helper'), isFalse);
    });

    testWidgets('a same-name global duplicate says "another skill", not a project skill', (tester) async {
      client.skillsFixture = ({folder, includeDisabled = false}) {
        if (folder != null) return const [];
        return [
          skill(name: 'dupe', description: 'First.', skillPath: '${dir.path}/data/skills/dupe/SKILL.md'),
          skill(name: 'dupe', description: 'Second.', skillPath: '${dir.path}/data/skills/dupe-2/SKILL.md', shadowed: true),
        ];
      };
      await pumpSection(tester);
      expect(find.text('Not used: another skill has the same name'), findsOneWidget);
      expect(find.text('Not used: a project skill has the same name'), findsNothing);
    });


    testWidgets('Ask the model is offered (link box and terminal copy hidden); a needs row carries Install', (tester) async {
      await pumpSection(tester);
      expect(find.text('Add from link…'), findsNothing);
      expect(find.text('Ask the model'), findsOneWidget);
      expect(find.text('Copy terminal command'), findsNothing);
      expect(find.byKey(const Key('skill-install-needs-skill-ours')), findsOneWidget);
      expect(find.byKey(const Key('skill-install-cv-writer-ours')), findsNothing);
    });



    testWidgets('needs being installed show Installing…, then missing only after a failure', (tester) async {
      client.skillsFixture = ({folder, includeDisabled = false}) => [
        skill(
          name: 'needy-py',
          description: 'Needs Python.',
          skillPath: '/data/skills/needy-py/SKILL.md',
          missingPython: [(module: 'yaml', package: 'PyYAML')],
        ),
      ];
      await pumpSection(tester);
      container.read(skillInstallingProvider.notifier).begin(['/data/skills/needy-py']);
      await tester.pump();
      expect(find.textContaining('Python library PyYAML (import yaml) (Installing…)'), findsOneWidget);
      expect(find.textContaining('(missing)'), findsNothing);
      final installButton = find.byKey(const Key('skill-install-needy-py-ours'));
      expect(installButton, findsOneWidget);
      expect(tester.widget<AppButton>(installButton).label, 'Installing…');
      expect(tester.widget<AppButton>(installButton).onTap, isNull);

      container.read(skillInstallingProvider.notifier).end(['/data/skills/needy-py']);
      await tester.pump();
      expect(find.textContaining('Python library PyYAML (import yaml) (missing)'), findsOneWidget);
      expect(tester.widget<AppButton>(installButton).label, 'Install');
      expect(tester.widget<AppButton>(installButton).onTap, isNotNull);
    });

    testWidgets('Needs shows every category installed/missing; Add key opens the key dialog', (tester) async {
      client.skillsFixture = ({folder, includeDisabled = false}) => [
        const SkillCommand(
          name: 'needy',
          description: 'Needs everything.',
          sourceLabel: 'ours',
          skillPath: '/data/skills/needy/SKILL.md',
          shadowed: false,
          disabled: false,
          diagnostics: [],
          needsPrograms: ['git', 'ffmpeg'],
          needsPython: [
            (module: 'requests', package: 'requests'),
            (module: 'cv2', package: 'opencv-python'),
          ],
          needsMissingPrograms: ['ffmpeg'],
          needsMissingPython: [(module: 'cv2', package: 'opencv-python')],
          needsNode: [
            (name: 'lodash', package: 'lodash@^4.17.21'),
            (name: 'axios', package: 'axios'),
          ],
          needsMissingNode: [(name: 'axios', package: 'axios')],
          needsKeys: ['RUNCOMFY_TOKEN'],
          needsMissingKeys: ['RUNCOMFY_TOKEN'],
          needsReferencedSkills: ['helper'],
          needsMissingReferencedSkills: ['helper'],
          needsFiles: [(from: '../../docs/x.md', path: 'docs/x.md')],
          needsMissingFiles: [(from: '../../docs/x.md', path: 'docs/x.md')],
          needsProgramLines: [(program: 'ffmpeg', line: 'brew install ffmpeg')],
        ),
      ];
      await pumpSection(tester);
      expect(
        find.textContaining(
          'Needs: program git (installed), program ffmpeg (missing: brew install ffmpeg), '
          'Python library requests (installed), Python library opencv-python (import cv2) (missing), '
          'Node library lodash (installed), Node library axios (missing), skill helper (missing), '
          'file ../../docs/x.md (missing), key RUNCOMFY_TOKEN (missing)',
        ),
        findsOneWidget,
      );
      final addKey = find.byKey(const Key('skill-add-key-RUNCOMFY_TOKEN-ours'));
      expect(addKey, findsOneWidget);
      await tester.tap(addKey);
      await tester.pump();
      expect(find.text('Add key'), findsWidgets);
      final field = tester.widget<TextField>(find.byKey(const Key('add-key-name')));
      expect(field.controller?.text, 'RUNCOMFY_TOKEN');
      await tester.tap(find.text('Cancel'));
      await tester.pump();
    });

    testWidgets('search filters rows by name and description', (tester) async {
      await pumpSection(tester);
      await tester.enterText(find.byKey(const Key('skill-search')), 'invoice');
      await tester.pump();
      expect(find.text('invoice-helper'), findsOneWidget);
      expect(find.text('cv-writer'), findsNothing);
      await tester.enterText(find.byKey(const Key('skill-search')), 'write a cv');
      await tester.pump();
      expect(find.text('cv-writer'), findsWidgets);
      expect(find.text('invoice-helper'), findsNothing);
    });
  });

  group('save as prompt', () {
    test('writes a saved-prompt skill folder, -2 on a name clash', () async {
      client.skillsFixture = ({folder, includeDisabled = false}) => [
        skill(name: 'plan-my-trip-to-paris'),
      ];
      final name = await container.read(chatsProvider.notifier).saveAsPrompt('Plan my trip to Paris\nsecond line');
      expect(name, 'plan-my-trip-to-paris-2');
      final file = File('${dir.path}/skills/plan-my-trip-to-paris-2/SKILL.md');
      expect(file.existsSync(), isTrue);
      final text = file.readAsStringSync();
      expect(text, contains('name: plan-my-trip-to-paris-2'));
      expect(text, contains('disable-model-invocation: true'));
      expect(text, contains('runmyai.saved-prompt: "true"'));
      expect(text, contains('Plan my trip to Paris'));

      final again = await container.read(chatsProvider.notifier).saveAsPrompt('Plan my trip to Paris\nsecond line');
      expect(again, 'plan-my-trip-to-paris-3');
    });

    test('a fresh slug from the first line, no clash', () async {
      final name = await container.read(chatsProvider.notifier).saveAsPrompt('Write a haiku about autumn leaves falling');
      expect(name, 'write-a-haiku-about-autumn-leaves-fallin');
    });
  });
}
