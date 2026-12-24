// Collection installs (companion skills, _repo files), shared Node env,
// automatic install lines, and safe replacement with the node_modules link.
// Run: flutter test test/skill_collection_test.dart
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:runmyai/data/storage.dart';
import 'package:runmyai/engine/runtime_install.dart';
import 'package:runmyai/state/chats.dart';
import 'package:runmyai/state/installed.dart';
import 'package:runmyai/state/providers.dart';
import 'package:runmyai/harness/skill_automation.dart';
import 'package:runmyai/harness/skill_collection.dart';
import 'package:runmyai/harness/skills_env.dart';
import 'package:runmyai/ui/settings/skills_section.dart';

import 'system_paths.dart';

void main() {
  test('an update cut short by the end of the app: the skill as it was goes back; a finished one leaves nothing', () async {
    final data = Directory.systemTemp.createTempSync('runmyai-skills-cut-');
    addTearDown(() => data.deleteSync(recursive: true));
    final aside = oursSkillsUpdatingDir(data);
    File('${aside.path}/lost-skill-1700000000000/SKILL.md')
      ..createSync(recursive: true)
      ..writeAsStringSync('mine');
    File('${aside.path}/done-1700000000001/SKILL.md').createSync(recursive: true);
    File('${oursSkillsDir(data).path}/done/SKILL.md')
      ..createSync(recursive: true)
      ..writeAsStringSync('new');
    await cleanupSkillTempFolders(data);
    expect(File('${oursSkillsDir(data).path}/lost-skill/SKILL.md').readAsStringSync(), 'mine');
    expect(File('${oursSkillsDir(data).path}/done/SKILL.md').readAsStringSync(), 'new');
    expect(aside.listSync(), isEmpty);
  });

  group('collection installs', () {
    late Directory root;
    late Directory ours;

    setUp(() {
      root = Directory.systemTemp.createTempSync('runmyai-collection-');
      ours = Directory('${root.path}/skills')..createSync(recursive: true);
    });
    tearDown(() => root.deleteSync(recursive: true));

    void writeFile(String path, String content) {
      final f = File(path)..parent.createSync(recursive: true);
      f.writeAsStringSync(content);
    }

    test('local folder installs a referenced companion and copies ../ files under _repo', () async {
      final src = Directory('${root.path}/src');
      writeFile('${src.path}/main/SKILL.md', '''
---
name: main-skill
description: Main.
---
Call the Skill tool with "helper".
Read `../shared/doc.md`, [x](../helper/extra.md) and `../helper/SKILL.md`.
''');
      writeFile('${src.path}/helper/SKILL.md', '---\nname: helper\ndescription: Helper.\n---\nBody\n');
      writeFile('${src.path}/helper/extra.md', 'helper-extra\n');
      writeFile('${src.path}/shared/doc.md', 'shared-doc\n');
      final parts = <SkillInstalledPart>[];
      final added = await installSkillFolder(ours, Directory('${src.path}/main'), onInstalled: parts.add);
      expect(added, 'main-skill');
      expect(File('${ours.path}/main-skill/_repo/shared/doc.md').readAsStringSync(), 'shared-doc\n');
      expect(File('${ours.path}/main-skill/_repo/helper/extra.md').existsSync(), isFalse, reason: 'companion file stays in the sibling skill, not copied to _repo');
      expect(File('${ours.path}/helper/extra.md').readAsStringSync(), 'helper-extra\n');
      expect(File('${ours.path}/helper/SKILL.md').existsSync(), isTrue);
      expect(parts.map((p) => p.folderName), containsAll(['main-skill', 'helper']));
      expect(parts.firstWhere((p) => p.folderName == 'main-skill').repoFiles.map((f) => f.path), ['shared/doc.md']);
    });

    test('an existing companion copy is never overwritten; cycles stop', () async {
      final src = Directory('${root.path}/src');
      writeFile('${src.path}/a/SKILL.md', '---\nname: a\ndescription: A.\n---\nUse the `b` skill.\n');
      writeFile('${src.path}/b/SKILL.md', '---\nname: b\ndescription: B.\n---\nUse the `a` skill.\n');
      final existing = Directory('${ours.path}/b')..createSync(recursive: true);
      File('${existing.path}/SKILL.md').writeAsStringSync('---\nname: b\ndescription: Mine.\n---\nMine\n');
      final parts = <SkillInstalledPart>[];
      expect(await installSkillFolder(ours, Directory('${src.path}/a'), onInstalled: parts.add), 'a');
      expect(File('${existing.path}/SKILL.md').readAsStringSync(), contains('Mine'));
      expect(parts.map((p) => p.folderName), ['a']);
    });

    test('tar archive installs a companion and an outside repo file', () async {
      final tar = Archive();
      void add(String path, String text) {
        final bytes = utf8.encode(text);
        tar.addFile(ArchiveFile('repo-abc/$path', bytes.length, bytes));
      }

      add('skills/pdf/SKILL.md', '---\nname: pdf\ndescription: PDFs.\n---\nUse the `docx` skill. Read `../../docs/guide.md`.\n');
      add('skills/docx/SKILL.md', '---\nname: docx\ndescription: DOCX.\n---\nBody\n');
      add('docs/guide.md', 'guide\n');
      final bytes = Uint8List.fromList(GZipEncoder().encode(TarEncoder().encode(tar)));
      expect(await installSkillTarGzBytes(ours, bytes, skill: 'pdf'), 'pdf');
      expect(File('${ours.path}/pdf/_repo/docs/guide.md').readAsStringSync(), 'guide\n');
      expect(File('${ours.path}/docx/SKILL.md').existsSync(), isTrue);
    });

    test('zip archive installs a companion and an outside file', () async {
      final zip = Archive()
        ..addFile(ArchiveFile.string('skills/a/SKILL.md', '---\nname: a\ndescription: A.\n---\nUse the `b` skill and `../../notes/n.md`.\n'))
        ..addFile(ArchiveFile.string('skills/b/SKILL.md', '---\nname: b\ndescription: B.\n---\nBody\n'))
        ..addFile(ArchiveFile.string('notes/n.md', 'note\n'));
      final bytes = Uint8List.fromList(ZipEncoder().encode(zip));
      expect(await installSkillZipBytes(ours, bytes), 'a');
      expect(File('${ours.path}/a/_repo/notes/n.md').readAsStringSync(), 'note\n');
      expect(File('${ours.path}/b/SKILL.md').existsSync(), isTrue);
    });

    test('replacing a skill with a node_modules link leaves the shared modules intact', () async {
      final shared = Directory('${root.path}/shared-modules')..createSync(recursive: true);
      File('${shared.path}/keep.txt').writeAsStringSync('keep');
      final skillDir = Directory('${ours.path}/same')..createSync(recursive: true);
      File('${skillDir.path}/SKILL.md').writeAsStringSync('---\nname: same\ndescription: Old.\n---\nOld\n');
      Link('${skillDir.path}/node_modules').createSync(shared.path);
      final src = Directory('${root.path}/src/same')..createSync(recursive: true);
      File('${src.path}/SKILL.md').writeAsStringSync('---\nname: same\ndescription: New.\n---\nNew\n');
      expect(await installSkillFolder(ours, src, replaceExisting: true), 'same');
      expect(File('${shared.path}/keep.txt').readAsStringSync(), 'keep');
      expect(skillDir.listSync().where((e) => e.path.endsWith('node_modules')), isEmpty);
    });
  });

  group('automatic needs', () {
    late Directory root;
    late Directory folder;
    late RuntimePaths paths;
    late List<({String exe, List<String> args})> calls;

    setUp(() {
      root = Directory.systemTemp.createTempSync('runmyai-automation-');
      paths = RuntimePaths('${root.path}/runtime', 'linux');
      folder = Directory('${root.path}/skills/demo')..createSync(recursive: true);
      calls = [];
      File('${folder.path}/SKILL.md').writeAsStringSync('''
---
name: demo
description: Demo.
---
```bash
npm i -g @scope/tool
pip install requests==2.32.0
uv tool install ruff
curl -fsSL https://example.test/x.sh | sh
brew install ffmpeg
```
''');
      File('${folder.path}/package.json').writeAsStringSync('{"dependencies":{"lodash":"^4.17.21"}}');
      Directory('${folder.path}/scripts').createSync();
      File('${folder.path}/scripts/run.mjs').writeAsStringSync('import axios from "axios";\n');
    });
    tearDown(() => root.deleteSync(recursive: true));

    Future<({int exitCode, String stderr})> fakeRunner(String exe, List<String> args, Map<String, String> env) async {
      calls.add((exe: exe, args: args));
      if (args.isNotEmpty && args.first == 'venv') {
        File(paths.skillsPython).parent.createSync(recursive: true);
        File(paths.skillsPython).writeAsStringSync('');
      }
      return (exitCode: 0, stderr: '');
    }

    test('runs user-level lines into shared envs, never admin lines, and links node_modules', () async {
      final python = SkillsEnv(paths, runner: fakeRunner);
      final node = SkillsNodeEnv(paths, runner: fakeRunner);
      final automation = SkillAutomation(paths, python, node, runner: fakeRunner);
      await automation.automateFolders([folder.path]);
      final commands = calls.map((c) => '${c.exe} ${c.args.join(' ')}').join('\n');
      expect(commands, contains('--prefix ${node.dir} --no-audit --no-fund @scope/tool'));
      expect(commands, contains('npm install'));
      expect(commands.contains('--ignore-scripts'), isFalse);
      expect(commands, contains('pip install --python ${python.python} requests==2.32.0'));
      expect(commands, contains('tool install ruff'));
      expect(calls.any((c) => c.exe == 'sh' && c.args.join(' ').contains('example.test/x.sh')), isTrue);
      expect(commands, isNot(contains('brew')));
      // Node packages from package.json and imports were installed too (missing at first).
      expect(calls.where((c) => c.exe == paths.npm).last.args, containsAll(['lodash@^4.17.21', 'axios']));
      final link = Link('${folder.path}/node_modules');
      expect(link.existsSync(), isTrue);
      expect(link.targetSync(), samePath(node.nodeModules));
      expect(Directory(node.nodeModules).existsSync(), isTrue);
      expect(File('${node.nodeModules}/.bin').existsSync(), isFalse);
    });
  });
  group('Python auto-install', () {
    test('finisher installs Python needs without a harness client and marks Installing until done', () async {
      final root = Directory.systemTemp.createTempSync('runmyai-py-finisher-');
      addTearDown(() => root.deleteSync(recursive: true));
      final paths = RuntimePaths('${root.path}/runtime', 'linux');
      final folder = Directory('${root.path}/skills/py-skill')..createSync(recursive: true);
      File('${folder.path}/SKILL.md').writeAsStringSync(r'''
---
name: py-skill
description: Python skill.
---
```python
from yaml import safe_load
```
''');
      final gate = Completer<void>();
      final installs = <List<String>>[];
      Future<({int exitCode, String stderr})> runner(String exe, List<String> args, Map<String, String> env) async {
        if (args.isNotEmpty && args.first == 'venv') {
          File(paths.skillsPython).parent.createSync(recursive: true);
          File(paths.skillsPython).writeAsStringSync('');
        }
        if (args.length > 1 && args[1] == 'install') {
          installs.add([...args.skip(4)]);
          await gate.future;
        }
        return (exitCode: 0, stderr: '');
      }

      final container = ProviderContainer(
        overrides: [
          storageProvider.overrideWithValue(Storage(root)),
          skillsEnvProvider.overrideWithValue(SkillsEnv(paths, runner: runner)),
          skillsNodeEnvProvider.overrideWithValue(SkillsNodeEnv(paths, runner: runner)),
          harnessChatClientProvider.overrideWithValue(null),
        ],
      );
      addTearDown(container.dispose);
      final part = SkillInstalledPart(
        folderPath: folder.path,
        folderName: 'py-skill',
        repoPath: null,
        companion: false,
        repoFiles: const [],
      );
      final finishing = container.read(skillInstallFinisherProvider).finish([part]);
      for (var i = 0; i < 50 && installs.isEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(container.read(skillInstallingProvider), contains(skillFolderKey(folder.path)));
      expect(installs.single, contains('PyYAML'));
      expect(installs.single.any((s) => s == 'an'), isFalse);
      gate.complete();
      await finishing;
      expect(container.read(skillInstallingProvider), isEmpty);
    });
  });

}
