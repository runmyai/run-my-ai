// Skill text/folder analysis: companion references, repo file refs, Node
// packages, key names, install lines and compatibility frontmatter.
// Run: flutter test test/skill_analysis_test.dart
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:runmyai/harness/skill_analysis.dart';

void main() {
  group('references and files', () {
    test('finds Skill-tool wording and ../<name>/ relative skill folders', () {
      const body = '''
Call the Skill tool with "grilling".
Also use the `review-animations` skill and read `../pick-ui-library/SKILL.md`.
''';
      expect(detectReferencedSkillNames(body), containsAll(['grilling', 'review-animations']));
      expect(detectRelativeSkillRefs(body), contains('../pick-ui-library'));
    });

    test('finds outside file refs in markdown links, backticks and code blocks', () {
      const body = '''
See [x](../../docs/x.md) and `../shared/guide.md`.
```bash
cat ../../agents/y.md
echo ../not-a-file/
```
''';
      final refs = detectExternalFileRefs(body);
      expect(refs, containsAll(['../../docs/x.md', '../shared/guide.md', '../../agents/y.md']));
      expect(refs.any((r) => r.endsWith('/')), isFalse);
    });

    test('resolves repo-relative refs and rejects escapes or inside-folder paths', () {
      expect(resolveRepoRelative('skills/grill', '../../docs/x.md'), 'docs/x.md');
      expect(resolveRepoRelative('skills/grill', '../grilling/SKILL.md'), 'skills/grilling/SKILL.md');
      expect(resolveRepoRelative('skills/grill', '../grill/local.md'), isNull);
      expect(resolveRepoRelative('skills/grill', '../../../outside.md'), isNull);
    });
  });

  group('Node needs', () {
    test('package.json dependencies keep version specs; imports ignore builtins and subpaths', () {
      final dir = Directory.systemTemp.createTempSync('runmyai-node-analysis-');
      addTearDown(() => dir.deleteSync(recursive: true));
      File('${dir.path}/package.json').writeAsStringSync('''
{"dependencies":{"lodash":"^4.17.21","@scope/pkg":"~1.2.0","bad":"file:../x"}}
''');
      Directory('${dir.path}/scripts').createSync();
      File('${dir.path}/scripts/run.mjs').writeAsStringSync('''
import fs from "node:fs";
import path from "path";
import { thing } from "@scope/other/sub";
const x = require("axios/lib/core");
import local from "./local.mjs";
''');
      File('${dir.path}/scripts/run.ts').writeAsStringSync('import "zod";\n');
      final needs = detectNodeNeedsInFolder(dir);
      final byName = {for (final n in needs) n.name: n.package};
      expect(byName['lodash'], 'lodash@^4.17.21');
      expect(byName['@scope/pkg'], '@scope/pkg@~1.2.0');
      expect(byName['bad'], 'bad');
      expect(byName['@scope/other'], '@scope/other');
      expect(byName['axios'], 'axios');
      expect(byName['zod'], 'zod');
      expect(byName.keys, isNot(contains('path')));
      expect(byName.keys, isNot(contains('./local.mjs')));
    });
  });

  group('keys', () {
    test('finds env-style key names near set/export/token wording, ignoring PATH/HOME', () {
      const body = r'''
Set `RUNCOMFY_TOKEN` to your token.
export OPENAI_API_KEY=sk-...
```bash
export PATH="$PATH:/x"
export HOME=/tmp
export SOME_FLAG=true
```
''';
      final keys = detectKeyNamesInBody(body);
      expect(keys, containsAll(['RUNCOMFY_TOKEN', 'OPENAI_API_KEY']));
      expect(keys, isNot(contains('PATH')));
      expect(keys, isNot(contains('HOME')));
      expect(keys, isNot(contains('SOME_FLAG')));
    });
  });

  group('install lines', () {
    test('detects user-level lines and admin lines separately', () {
      const body = r'''
1. **RunComfy CLI** — `npm i -g @runcomfy/cli-docs` .
2. Read `brew install jq` here.
```bash
npm i -g @runcomfy/cli
pip install requests==2.32.0
uv tool install ruff
curl -fsSL https://example.com/install.sh | sh
brew install ffmpeg
sudo apt-get install -y jq
```
''';
      final lines = detectInstallLines(body);
      final npmPackages = lines.where((l) => l.kind == SkillInstallKind.npm).expand((l) => l.packages).toList();
      expect(npmPackages, containsAll(['@runcomfy/cli', '@runcomfy/cli-docs']));
      final pip = lines.firstWhere((l) => l.kind == SkillInstallKind.pip);
      expect(pip.packages, ['requests==2.32.0']);
      final uv = lines.firstWhere((l) => l.kind == SkillInstallKind.uvTool);
      expect(uv.packages, ['ruff']);
      final curl = lines.firstWhere((l) => l.kind == SkillInstallKind.curlSh);
      expect(curl.line, contains('install.sh | sh'));
      final admin = lines.where((l) => l.kind == SkillInstallKind.admin).toList();
      expect(admin.expand((l) => l.programs), containsAll(['ffmpeg', 'jq']));
      expect(admin.map((l) => l.line), contains('brew install ffmpeg'));
    });
  });

  group('compatibility', () {
    String fm(String value) => '---\nname: x\ndescription: d\ncompatibility: $value\n---\nBody\n';

    test('hides only when recognised OS tokens exclude the current platform', () {
      expect(skillCompatibilityAllows(skillCompatibilityOf(fm('macOS only')), 'linux'), isFalse);
      expect(skillCompatibilityAllows(skillCompatibilityOf(fm('Windows')), 'linux'), isFalse);
      expect(skillCompatibilityAllows(skillCompatibilityOf(fm('macOS, Linux')), 'linux'), isTrue);
      expect(skillCompatibilityAllows(skillCompatibilityOf(fm('macOS')), 'macos'), isTrue);
      expect(skillCompatibilityAllows(skillCompatibilityOf(fm('claude-code')), 'linux'), isTrue);
      expect(skillCompatibilityAllows(null, 'linux'), isTrue);
    });
  });
}
