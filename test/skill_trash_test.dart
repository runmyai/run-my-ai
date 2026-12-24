// Delete / trash / restore safety for installed skills (lib/state/installed.dart).
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:runmyai/state/installed.dart';

void main() {
  late Directory root;

  setUp(() => root = Directory.systemTemp.createTempSync('runmyai-trash-'));
  tearDown(() => root.deleteSync(recursive: true));

  test('writeSkillMeta does nothing when its skill folder is gone', () {
    final missing = '${root.path}/skills/gone';
    writeSkillMeta(missing, const SkillMeta(id: 'skills.sh:a/b/gone', commit: 'c', origin: 'store'));
    expect(Directory(missing).existsSync(), isFalse);
  });

  test('skillOriginFor does not recreate a deleted folder while migrating frontmatter', () {
    final missing = '${root.path}/skills/gone';
    final origin = skillOriginFor(missing, 'skills.sh:a/b/gone#c');
    expect(origin, 'skills.sh:a/b/gone#c');
    expect(Directory(missing).existsSync(), isFalse);
  });

  test('restore removes an orphan sidecar-only folder and puts the trashed skill back', () async {
    final data = Directory(root.path);
    final skills = Directory('${data.path}/skills')..createSync(recursive: true);
    final original = Directory('${skills.path}/renamed')..createSync(recursive: true);
    File('${original.path}/SKILL.md').writeAsStringSync('---\nname: renamed\n---\nBody\n');
    File('${original.path}/script.sh').writeAsStringSync('echo hi\n');
    final trashPath = await moveSkillToTrash(data, original.path);
    expect(original.existsSync(), isFalse);

    // Old bug shape: an empty folder with only the metadata sidecar exists at the target.
    original.createSync(recursive: true);
    File('${original.path}/.runmyai-skill.json').writeAsStringSync('{"id":"skills.sh:a/b/renamed","commit":"c","origin":"store"}');

    await restoreSkillFromTrash(trashPath, original.path);
    expect(File('${original.path}/SKILL.md').existsSync(), isTrue);
    expect(File('${original.path}/script.sh').existsSync(), isTrue);
    expect(Directory(trashPath).existsSync(), isFalse);
  });

  test('restore refuses to overwrite a folder that holds real files', () async {
    final data = Directory(root.path);
    final original = Directory('${data.path}/skills/demo')..createSync(recursive: true);
    File('${original.path}/SKILL.md').writeAsStringSync('---\nname: demo\n---\nOld\n');
    final trashPath = await moveSkillToTrash(data, original.path);
    original.createSync(recursive: true);
    File('${original.path}/SKILL.md').writeAsStringSync('---\nname: demo\n---\nNew\n');

    await expectLater(restoreSkillFromTrash(trashPath, original.path), throwsA(isA<StateError>()));
    expect(File('${original.path}/SKILL.md').readAsStringSync(), contains('New'));
    expect(Directory(trashPath).existsSync(), isTrue);
  });
}
