// The skills' shared Python env (lib/harness/skills_env.dart): created on demand with the
// pinned uv, packages installed into it — with the process runner faked, so no real uv runs.
// Run: flutter test test/skills_env_test.dart
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:runmyai/engine/runtime_install.dart';
import 'package:runmyai/harness/skills_env.dart';
import 'package:runmyai/ui/settings/skills_section.dart';

void main() {
  late Directory dir;
  late RuntimePaths paths;
  final calls = <({String exe, List<String> args})>[];

  setUp(() {
    dir = Directory.systemTemp.createTempSync('runmyai-skills-env-');
    paths = RuntimePaths(dir.path, 'linux');
    calls.clear();
  });
  tearDown(() => dir.deleteSync(recursive: true));

  Future<({int exitCode, String stderr})> fakeRunner(String exe, List<String> args, Map<String, String> environment) async {
    calls.add((exe: exe, args: args));
    // Creating the venv "works": the python appears.
    if (args.first == 'venv') {
      final python = File('${dir.path}/skills-env/bin/python')..createSync(recursive: true);
      python.writeAsStringSync('');
    }
    return (exitCode: 0, stderr: '');
  }

  test('ensure creates the env once with the pinned uv; install passes the packages through', () async {
    final env = SkillsEnv(paths, runner: fakeRunner);
    expect(env.exists, isFalse);
    await env.ensure();
    expect(env.exists, isTrue);
    expect(calls.single.exe, paths.uv);
    expect(calls.single.args, ['venv', '--python', '3.14', env.dir]);

    await env.ensure();
    expect(calls, hasLength(1), reason: 'second ensure is a no-op');

    await env.install(['opencv-python', 'requests>=2']);
    expect(calls.last.args, ['pip', 'install', '--python', env.python, 'opencv-python', 'requests>=2']);
  });

  test('a failing uv surfaces as an exception', () async {
    final env = SkillsEnv(paths, runner: (_, _, _) async => (exitCode: 3, stderr: 'nope'));
    await expectLater(env.ensure(), throwsA(isA<SkillsEnvException>()));
  });

  test('a failing combined install installs the others one by one and still reports', () async {
    final env = SkillsEnv(paths, runner: (exe, args, environment) async {
      await fakeRunner(exe, args, environment);
      return (exitCode: args.contains('nope') ? 1 : 0, stderr: 'no such package');
    });
    await expectLater(env.install(['a', 'nope', 'b']), throwsA(isA<SkillsEnvException>()));
    expect([for (final c in calls.where((c) => c.args.first == 'pip')) c.args.sublist(4)], [
      ['a', 'nope', 'b'],
      ['a'],
      ['nope'],
      ['b'],
    ]);
  });

  test('install refuses specs that could be read as uv flags', () async {
    final env = SkillsEnv(paths, runner: fakeRunner);
    calls.clear();
    await expectLater(env.install(['--system']), throwsA(isA<SkillsEnvException>()));
    await expectLater(env.install(['--extra-index-url', 'https://evil.example']), throwsA(isA<SkillsEnvException>()));
    await expectLater(env.install(['pkg @ https://evil.example/x.whl']), throwsA(isA<SkillsEnvException>()));
    expect(calls.where((c) => c.args.first == 'pip'), isEmpty, reason: 'no uv pip run may happen for a bad spec');
    await env.install(['requests>=2', 'numpy==1.26']);
    expect(calls.last.args, ['pip', 'install', '--python', env.python, 'requests>=2', 'numpy==1.26']);
  });

  group('installing skill folders', () {
    late Directory ours;

    setUp(() => ours = Directory('${dir.path}/skills')..createSync(recursive: true));

    Directory makeSkill(String folder, String name) {
      final d = Directory('${dir.path}/src/$folder')..createSync(recursive: true);
      File('${d.path}/SKILL.md').writeAsStringSync('---\nname: $name\ndescription: Demo.\n---\nBody\n');
      File('${d.path}/extra.txt').writeAsStringSync('extra\n');
      return d;
    }

    test('copies a dropped folder in under its frontmatter name, -2 on clash', () async {
      expect(await installSkillFolder(ours, makeSkill('whatever', 'demo-skill')), 'demo-skill');
      expect(File('${ours.path}/demo-skill/SKILL.md').existsSync(), isTrue);
      expect(File('${ours.path}/demo-skill/extra.txt').existsSync(), isTrue);
      expect(await installSkillFolder(ours, makeSkill('other', 'demo-skill')), 'demo-skill-2');
    });

    test('installs from zip bytes, finding the SKILL.md root', () async {
      final archive = Archive()
        ..addFile(ArchiveFile.string('pkg/SKILL.md', '---\nname: zipped\ndescription: Z.\n---\nBody\n'))
        ..addFile(ArchiveFile.string('pkg/helper.sh', '#!/bin/sh\ntrue\n'));
      final bytes = ZipEncoder().encode(archive);
      expect(await installSkillZipBytes(ours, Uint8List.fromList(bytes)), 'zipped');
      expect(File('${ours.path}/zipped/helper.sh').existsSync(), isTrue);
    });

    test('zip entries that escape the skill folder are skipped', () async {
      final archive = Archive()
        ..addFile(ArchiveFile.string('pkg/SKILL.md', '---\nname: safe-skill\ndescription: S.\n---\nBody\n'))
        ..addFile(ArchiveFile.string('pkg/../../evil.txt', 'evil\n'));
      expect(await installSkillZipBytes(ours, Uint8List.fromList(ZipEncoder().encode(archive))), 'safe-skill');
      expect(File('${ours.path}/safe-skill/SKILL.md').existsSync(), isTrue);
      expect(File('${ours.path}/evil.txt').existsSync(), isFalse);
      expect(File('${dir.path}/evil.txt').existsSync(), isFalse);
    });


    test('zip entries with backslash traversal are skipped; link origin is recorded', () async {
      final archive = Archive()
        ..addFile(ArchiveFile.string('pkg/SKILL.md', '---\nname: marked\ndescription: M.\n---\nBody\n'))
        ..addFile(ArchiveFile.string('pkg\\\\..\\\\evil.txt', 'evil\n'));
      final name = await installSkillZipBytes(
        ours,
        Uint8List.fromList(ZipEncoder().encode(archive)),
        storeOrigin: 'link',
      );
      expect(name, 'marked');
      final installed = File('${ours.path}/marked/SKILL.md').readAsStringSync();
      expect(installed, contains('runmyai.store: "link"'));
      expect(File('${ours.path}/evil.txt').existsSync(), isFalse);
      expect(File('${dir.path}/evil.txt').existsSync(), isFalse);
    });

    test('symlinked files in a dropped folder are not copied', () async {
      final secret = File('${dir.path}/secret.txt')..writeAsStringSync('secret\n');
      final src = Directory('${dir.path}/src/linked-skill')..createSync(recursive: true);
      File('${src.path}/SKILL.md').writeAsStringSync('---\nname: linked-skill\ndescription: L.\n---\nBody\n');
      File('${src.path}/real.txt').writeAsStringSync('real\n');
      Link('${src.path}/leak.txt').createSync(secret.path);
      expect(await installSkillFolder(ours, src), 'linked-skill');
      expect(File('${ours.path}/linked-skill/real.txt').existsSync(), isTrue);
      expect(File('${ours.path}/linked-skill/leak.txt').existsSync(), isFalse);
    });

    test('a zip whose entries declare huge uncompressed sizes is refused before decoding', () async {
      final archive = Archive()..addFile(ArchiveFile.string('pkg/SKILL.md', '---\nname: bomb\\ndescription: B.\\n---\\nBody\\n'));
      final bytes = Uint8List.fromList(ZipEncoder().encode(archive));
      // Patch the central-directory uncompressed-size field (offset 24 in each
      // PK\x01\x02 record) to claim 500 MB: a decompression bomb shape.
      var patched = 0;
      for (var i = 0; i + 50 < bytes.length && patched == 0; i++) {
        if (bytes[i] == 0x50 && bytes[i + 1] == 0x4b && bytes[i + 2] == 0x01 && bytes[i + 3] == 0x02) {
          final huge = 500 * 1024 * 1024;
          bytes[i + 24] = huge & 0xff;
          bytes[i + 25] = (huge >> 8) & 0xff;
          bytes[i + 26] = (huge >> 16) & 0xff;
          bytes[i + 27] = (huge >> 24) & 0xff;
          patched++;
        }
      }
      expect(patched, 1);
      expect(await installSkillZipBytes(ours, bytes), isNull);
      expect(Directory(ours.path).listSync(), isEmpty);
    });

    test('link origin joins an existing metadata block without losing its other keys', () async {
      final archive = Archive()
        ..addFile(ArchiveFile.string(
          'pkg/SKILL.md',
          '---\nname: needs-skill\ndescription: N.\nmetadata:\n  runmyai.needs-python: "requests>=2"\n---\nBody\n',
        ));
      final name = await installSkillZipBytes(
        ours,
        Uint8List.fromList(ZipEncoder().encode(archive)),
        storeOrigin: 'link',
      );
      expect(name, 'needs-skill');
      final installed = File('${ours.path}/needs-skill/SKILL.md').readAsStringSync();
      expect(installed.split('metadata:').length - 1, 1, reason: 'exactly one metadata block');
      expect(installed, contains('runmyai.needs-python: "requests>=2"'));
      expect(installed, contains('runmyai.store: "link"'));
      // The recorded key sits inside the metadata block (before the closing ---).
      final metaAt = installed.indexOf('metadata:');
      final storeAt = installed.indexOf('runmyai.store:');
      final afterMeta = installed.indexOf('runmyai.needs-python:');
      expect(metaAt < storeAt, isTrue);
      expect(storeAt < afterMeta || afterMeta < storeAt, isTrue);
      expect(installed.substring(storeAt).split('---').first, isNot(contains('Body')));
    });

    test('link origin is not injected into a body without frontmatter', () async {
      const body = 'No frontmatter here.\n\n---\n\nA rule, then more text.\n';
      final archive = Archive()..addFile(ArchiveFile.string('pkg/SKILL.md', body));
      final name = await installSkillZipBytes(
        ours,
        Uint8List.fromList(ZipEncoder().encode(archive)),
        storeOrigin: 'link',
      );
      expect(name, isNotNull);
      final installed = File('${ours.path}/$name/SKILL.md').readAsStringSync();
      expect(installed, body, reason: 'the body is left exactly as it was');
      expect(installed, isNot(contains('runmyai.store')));
    });

    test('a description mentioning runmyai.store does not suppress the origin record', () async {
      final archive = Archive()
        ..addFile(ArchiveFile.string(
          'pkg/SKILL.md',
          '---\nname: mentions\ndescription: Mentions runmyai.store: in prose.\n---\nBody\n',
        ));
      final name = await installSkillZipBytes(
        ours,
        Uint8List.fromList(ZipEncoder().encode(archive)),
        storeOrigin: 'link',
      );
      expect(name, 'mentions');
      final installed = File('${ours.path}/mentions/SKILL.md').readAsStringSync();
      expect(installed, contains('runmyai.store: "link"'));
    });

    test('a CRLF skill file keeps CRLF endings after the origin record', () async {
      final archive = Archive()
        ..addFile(ArchiveFile.string(
          'pkg/SKILL.md',
          '---\r\nname: crlf-skill\r\ndescription: C.\r\n---\r\nBody\r\n',
        ));
      final name = await installSkillZipBytes(
        ours,
        Uint8List.fromList(ZipEncoder().encode(archive)),
        storeOrigin: 'link',
      );
      expect(name, 'crlf-skill');
      final installed = File('${ours.path}/crlf-skill/SKILL.md').readAsStringSync();
      expect(installed, contains('runmyai.store: "link"\r\n'));
      expect(installed.replaceAll('\r\n', ''), isNot(contains('\n')), reason: 'no bare LF lines mixed in');
    });

    test('an indented metadata block leaves the file unmarked instead of duplicating the key', () async {
      const content = '---\nname: nested-meta\ndescription: N.\nextra:\n  metadata:\n    k: v\n---\nBody\n';
      final archive = Archive()..addFile(ArchiveFile.string('pkg/SKILL.md', content));
      final name = await installSkillZipBytes(
        ours,
        Uint8List.fromList(ZipEncoder().encode(archive)),
        storeOrigin: 'link',
      );
      expect(name, 'nested-meta');
      final installed = File('${ours.path}/nested-meta/SKILL.md').readAsStringSync();
      expect(installed, content);
    });

    test('a BOM-prefixed skill file still gets its origin recorded, BOM kept', () async {
      final archive = Archive()
        ..addFile(ArchiveFile.string(
          'pkg/SKILL.md',
          '\uFEFF---\nname: bom-skill\ndescription: B.\n---\nBody\n',
        ));
      final name = await installSkillZipBytes(
        ours,
        Uint8List.fromList(ZipEncoder().encode(archive)),
        storeOrigin: 'link',
      );
      expect(name, 'bom-skill');
      final installed = File('${ours.path}/bom-skill/SKILL.md').readAsStringSync();
      expect(installed, contains('runmyai.store: "link"'),
          reason: 'utf8.decode strips the BOM before injection, so the fence is seen and marked');
    });

    test('a zip with a stray top-level SKILL.md still finds the real skill root', () async {
      final archive = Archive()
        ..addFile(ArchiveFile.string('SKILL.md', '---\nname: docs-page\ndescription: Docs.\n---\nDocs\n'))
        ..addFile(ArchiveFile.string('myskill/SKILL.md', '---\nname: real-skill\ndescription: R.\n---\nBody\n'))
        ..addFile(ArchiveFile.string('myskill/helper.py', 'print(1)\n'))
        ..addFile(ArchiveFile.string('myskill/data.txt', 'data\n'));
      final name = await installSkillZipBytes(ours, Uint8List.fromList(ZipEncoder().encode(archive)));
      expect(name, 'real-skill');
      expect(File('${ours.path}/real-skill/helper.py').existsSync(), isTrue);
    });

    test('containment compares paths separator-insensitively (Windows nested files stay)', () {
      expect(skillPathInside(r'C:\data\skills\mine', r'C:\data\skills\mine\scripts\foo.py'), isTrue);
      expect(skillPathInside(r'C:\data\skills\mine', r'C:\data\skills\mine'), isTrue);
      expect(skillPathInside(r'C:\data\skills\mine', r'C:\data\skills\other\foo.py'), isFalse);
      expect(skillPathInside('/data/skills/mine', '/data/skills/mine/scripts/foo.py'), isTrue);
      expect(skillPathInside('/data/skills/mine', '/data/skills/mine-other/foo.py'), isFalse);
    });

    test('refuses folders and zips without a SKILL.md', () async {
      final empty = Directory('${dir.path}/src/empty')..createSync(recursive: true);
      File('${empty.path}/readme.txt').writeAsStringSync('hi\n');
      expect(await installSkillFolder(ours, empty), isNull);
      final archive = Archive()..addFile(ArchiveFile.string('a.txt', 'hi'));
      expect(await installSkillZipBytes(ours, Uint8List.fromList(ZipEncoder().encode(archive))), isNull);
    });
  });
}
