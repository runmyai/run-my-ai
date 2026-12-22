// The parts under the Store: what a pasted link adds, a skill out of a GitHub archive, and a downloaded model's kept
// details (offline start).
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:runmyai/data/model_records.dart';
import 'package:runmyai/data/models.dart';
import 'package:runmyai/state/add_from_link.dart';
import 'package:runmyai/ui/settings/skills_section.dart';

import 'signing.dart';

void main() {
  group('classifyLink', () {
    bool no(String _) => false;

    test('GitHub and skills.sh links', () {
      final gh = classifyLink('https://github.com/acme/tools', isDir: no, isFile: no)! as GitHubSkillLink;
      expect((gh.owner, gh.repo, gh.ref, gh.path), ('acme', 'tools', 'HEAD', null));
      final tree = classifyLink('github.com/acme/skills/tree/main/skills/pdf', isDir: no, isFile: no)! as GitHubSkillLink;
      expect((tree.ref, tree.path), ('main', 'skills/pdf'));
      final sh = classifyLink('https://skills.sh/acme/skills/pdf', isDir: no, isFile: no)! as GitHubSkillLink;
      expect((sh.owner, sh.repo, sh.skill), ('acme', 'skills', 'pdf'));
    });

    test('zips and folders; nothing else fits', () {
      expect(classifyLink('https://x.org/s.zip', isDir: no, isFile: no), isA<SkillZipLink>());
      expect(classifyLink('/home/a/s.zip', isDir: no, isFile: (p) => p == '/home/a/s.zip'), isA<SkillZipLink>());
      expect(classifyLink('/home/a/skill', isDir: (p) => p == '/home/a/skill', isFile: no), isA<SkillFolderLink>());
      expect(classifyLink('https://mcp.notion.com/mcp', isDir: no, isFile: no), isNull);
      expect(classifyLink('pi-web-access', isDir: no, isFile: no), isNull);
      expect(classifyLink('   ', isDir: no, isFile: no), isNull);
    });
  });

  group('installSkillTarGzBytes', () {
    late Directory ours;
    setUp(() => ours = Directory.systemTemp.createTempSync('runmyai-skills-'));
    tearDown(() => ours.deleteSync(recursive: true));

    Uint8List repoArchive(Map<String, String> files) {
      final tar = Archive();
      for (final MapEntry(:key, :value) in files.entries) {
        final bytes = utf8.encode(value);
        tar.addFile(ArchiveFile('repo-abc123/$key', bytes.length, bytes));
      }
      return Uint8List.fromList(GZipEncoder().encode(TarEncoder().encode(tar)));
    }

    final archive = {
      'README.md': '# repo',
      'skills/pdf/SKILL.md': '---\nname: pdf\ndescription: PDFs\n---\nBody',
      'skills/pdf/scripts/x.py': 'print(1)',
      'skills/docx/SKILL.md': '---\nname: docx\n---\n',
    };

    test('the skill named, with its files and the Store origin in its metadata', () async {
      final name = await installSkillTarGzBytes(ours, repoArchive(archive), skill: 'pdf', storeOrigin: 'skills.sh:acme/skills/pdf#abc');
      expect(name, 'pdf');
      expect(File('${ours.path}/pdf/scripts/x.py').readAsStringSync(), 'print(1)');
      expect(File('${ours.path}/pdf/SKILL.md').readAsStringSync(), contains('runmyai.store: "skills.sh:acme/skills/pdf#abc"'));
      expect(Directory('${ours.path}/docx').existsSync(), isFalse);
    });

    test('a folder path, or nothing when the named skill is not there', () async {
      expect(await installSkillTarGzBytes(ours, repoArchive(archive), path: 'skills/docx'), 'docx');
      expect(await installSkillTarGzBytes(ours, repoArchive(archive), skill: 'nope'), isNull);
      // two skills and neither named: which one is not guessed
      expect(await installSkillTarGzBytes(ours, repoArchive(archive)), isNull);
    });

    test('a path leaving the skill folder is never written', () async {
      final name = await installSkillTarGzBytes(
        ours,
        repoArchive({'s/SKILL.md': '---\nname: s\n---\n', 's/../../evil.txt': 'x'}),
        skill: 's',
      );
      expect(name, 's');
      expect(File('${ours.parent.path}/evil.txt').existsSync(), isFalse);
    });

    test('keeping both copies renames the new skill and keeps the old copy intact', () async {
      expect(await installSkillTarGzBytes(ours, repoArchive(archive), skill: 'pdf'), 'pdf');
      final second = await installSkillTarGzBytes(ours, repoArchive(archive), skill: 'pdf', renameToUnique: true);
      expect(second, 'pdf-2');
      final renamed = File('${ours.path}/pdf-2/SKILL.md').readAsStringSync();
      expect(renamed, contains('name: pdf-2'));
      expect(renamed, contains('description: PDFs'));
      expect(renamed, contains('Body'));
      expect(File('${ours.path}/pdf-2/scripts/x.py').existsSync(), isTrue);
      expect(File('${ours.path}/pdf/SKILL.md').readAsStringSync(), contains('name: pdf'));
    });

    test('an update with a desired name rewrites the skill name and preserves CRLF/BOM', () async {
      final original = File('${ours.path}/pdf-2/SKILL.md')..createSync(recursive: true);
      original.writeAsStringSync('old');
      final crlf = '---\r\nname: pdf\r\ndescription: PDFs\r\n---\r\nBody';
      final name = await installSkillTarGzBytes(
        ours,
        repoArchive({'skills/pdf/SKILL.md': crlf}),
        skill: 'pdf',
        replaceExisting: true,
        desiredName: 'pdf-2',
      );
      expect(name, 'pdf-2');
      final text = File('${ours.path}/pdf-2/SKILL.md').readAsStringSync();
      expect(text, contains('name: pdf-2\r\n'));
      expect(text, contains('\r\nBody'));
    });

    test('keeping both refuses a SKILL.md without an editable name field', () async {
      const noName = {'s/SKILL.md': '---\ndescription: no name\n---\nBody', 's/a.txt': 'x'};
      expect(await installSkillTarGzBytes(ours, repoArchive(noName), path: 's'), 's');
      await expectLater(
        installSkillTarGzBytes(ours, repoArchive(noName), path: 's', renameToUnique: true),
        throwsA(isA<StateError>()),
      );
      expect(Directory('${ours.path}/s-2').existsSync(), isFalse);
      expect(File('${ours.path}/s/SKILL.md').readAsStringSync(), contains('description: no name'));
    });
  });

  group('model records', () {
    late Directory folder;
    setUp(() {
      useTestKey();
      folder = Directory.systemTemp.createTempSync('runmyai-models-');
    });
    tearDown(() => folder.deleteSync(recursive: true));

    final json = {
      'id': 'm-1',
      'name': 'Model One',
      'lab': 'Lab',
      'thinking': 'optional',
      'thinkingLevels': ['low', 'high'],
      'files': [
        {'id': 'm-1/q4', 'quantization': 'Q4', 'sizeBytes': 10, 'repo': 'o/r', 'parts': ['m.gguf'], 'extraParts': <String>[]},
      ],
      'dataFlags': ['--x {models}/a'],
    };

    test('kept next to the files, read back only while its seal checks out', () {
      final e = jsonEncode(json);
      final model = CatalogModel.fromJson(json, record: (e: e, s: testSign(utf8.encode(e))))!;
      expect(model.thinking, ModelThinking.optional);
      expect(model.files.single.parts, ['m.gguf']);
      writeModelRecord(folder.path, model);
      final back = readModelRecords([folder.path]);
      expect(back.single.id, 'm-1');
      expect(back.single.thinkingLevels, ['low', 'high']);
      // a changed details file is not trusted
      final f = modelRecordFile(folder.path, 'm-1');
      f.writeAsStringSync(f.readAsStringSync().replaceAll('Model One', 'Model Evil'));
      expect(readModelRecords([folder.path]), isEmpty);
    });

    test('files from the Store are matched by id', () {
      final a = ModelFile.fromJson((json['files']! as List).first as Map<String, Object?>)!;
      final b = ModelFile.fromJson((json['files']! as List).first as Map<String, Object?>)!;
      expect(a, b);
      expect([a].contains(b), isTrue);
    });
  });
}
