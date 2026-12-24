import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:runmyai/state/installed.dart';

void main() {
  late Directory root;
  late Directory skillDir;
  late SkillPrints prints;

  setUp(() {
    root = Directory.systemTemp.createTempSync('runmyai-prints-');
    skillDir = Directory('${root.path}/skills/demo')..createSync(recursive: true);
    File('${skillDir.path}/SKILL.md').writeAsStringSync('---\nname: demo\n---\nHello\n');
    prints = SkillPrints(File('${root.path}/skill_prints.json'));
  });

  tearDown(() => root.deleteSync(recursive: true));

  test('first check records an unrecorded folder and reports unchanged', () async {
    expect(await prints.unchanged(skillDir.path), isTrue);
    expect(prints.store.existsSync(), isTrue);
    expect(await prints.unchanged(skillDir.path), isTrue);
  });

  test('detects modified, added, and removed files', () async {
    await prints.save(skillDir.path);
    expect(await prints.unchanged(skillDir.path), isTrue);

    final skillFile = File('${skillDir.path}/SKILL.md');
    final original = skillFile.readAsStringSync();
    skillFile.writeAsStringSync('$original\nEdited line\n');
    expect(await prints.unchanged(skillDir.path), isFalse);

    skillFile.writeAsStringSync(original);
    await prints.save(skillDir.path);
    expect(await prints.unchanged(skillDir.path), isTrue);

    final extra = File('${skillDir.path}/notes.txt')..writeAsStringSync('extra');
    expect(await prints.unchanged(skillDir.path), isFalse);

    extra.deleteSync();
    expect(await prints.unchanged(skillDir.path), isTrue);

    final sub = File('${skillDir.path}/sub/helper.py')..createSync(recursive: true)..writeAsStringSync('print(1)\n');
    await prints.save(skillDir.path);
    expect(await prints.unchanged(skillDir.path), isTrue);

    sub.deleteSync();
    expect(await prints.unchanged(skillDir.path), isFalse);
  });

  test('recovers from corrupt json and handles trailing separator', () async {
    prints.store.writeAsStringSync('{not-json');
    expect(await prints.unchanged('${skillDir.path}${Platform.pathSeparator}'), isTrue);
    expect(await prints.unchanged(skillDir.path), isTrue);
  });
}

