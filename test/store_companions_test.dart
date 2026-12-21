// Store installs a skill with a companion and updates both when the main
// skill updates (same repo/commit, companion never a separate Store item).
// Run: flutter test test/store_companions_test.dart
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:runmyai/data/storage.dart';
import 'package:runmyai/state/chats.dart';
import 'package:runmyai/state/installed.dart';
import 'package:runmyai/state/providers.dart';
import 'package:runmyai/state/store.dart';
import 'package:runmyai/ui/settings/skills_section.dart';

import 'fake_harness_client.dart';

void main() {
  late HttpServer server;
  late String base;
  late Directory data;
  late FakeHarnessClient client;
  late ProviderContainer container;
  final oldApi = githubApiBase;
  final oldRaw = githubRawBase;
  final oldArchive = githubArchiveBase;

  String mainMd(String version) =>
      '---\nname: main\ndescription: Main $version.\n---\nUse the `helper` skill. Version $version.\n';
  String helperMd(String version) => '---\nname: helper\ndescription: Helper $version.\n---\nHelper $version.\n';

  Map<String, String> filesFor(String ref) => {
    'skills/main/SKILL.md': mainMd(ref == 'c1' ? 'V1' : 'V2'),
    'skills/helper/SKILL.md': helperMd(ref == 'c1' ? 'V1' : 'V2'),
  };

  setUp(() async {
    HttpOverrides.global = null;
    data = Directory.systemTemp.createTempSync('runmyai-store-companions-');
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    base = 'http://127.0.0.1:${server.port}';
    githubApiBase = base;
    githubRawBase = base;
    githubArchiveBase = base;
    server.listen((request) async {
      final path = request.uri.path;
      final tree = RegExp(r'^/repos/acme/skills/git/trees/([^/]+)$').firstMatch(path);
      if (tree != null) {
        final ref = Uri.decodeComponent(tree.group(1)!);
        final files = filesFor(ref);
        request.response.headers.contentType = ContentType.json;
        request.response.write(jsonEncode({
          'truncated': false,
          'tree': [
            for (final e in files.entries)
              {'type': 'blob', 'path': e.key, 'size': utf8.encode(e.value).length, 'mode': '100644'},
          ],
        }));
        await request.response.close();
        return;
      }
      final raw = RegExp(r'^/acme/skills/([^/]+)/(.+)$').firstMatch(path);
      if (raw != null) {
        final ref = Uri.decodeComponent(raw.group(1)!);
        final rel = raw.group(2)!;
        final body = filesFor(ref)[rel];
        if (body != null) {
          request.response.write(body);
        } else {
          request.response.statusCode = 404;
        }
        await request.response.close();
        return;
      }
      request.response.statusCode = 404;
      await request.response.close();
    });
    client = FakeHarnessClient();
    container = ProviderContainer(
      overrides: [
        storageProvider.overrideWithValue(Storage(data)),
        harnessChatClientProvider.overrideWithValue(client),
      ],
    );
  });

  tearDown(() async {
    container.dispose();
    await client.dispose();
    await server.close(force: true);
    githubApiBase = oldApi;
    githubRawBase = oldRaw;
    githubArchiveBase = oldArchive;
    data.deleteSync(recursive: true);
  });

  StoreEntry entry(String commit) => StoreEntry(
    id: 'skills.sh:acme/skills/main',
    kind: 'skill',
    name: 'main',
    source: 'github:acme/skills',
    version: '',
    fingerprint: commit,
    skill: 'main',
  );

  test('installs companion and updates both on main update', () async {
    final actions = container.read(storeActionsProvider);
    final added = await actions.install(entry('c1'));
    expect(added, 'main');
    final ours = oursSkillsDir(data);
    expect(File('${ours.path}/main/SKILL.md').readAsStringSync(), contains('V1'));
    expect(File('${ours.path}/helper/SKILL.md').readAsStringSync(), contains('Helper V1'));
    final mainMeta = readSkillMeta('${ours.path}/main')!;
    expect(mainMeta.companions.single.folder, 'helper');
    expect(mainMeta.companions.single.path, 'skills/helper');
    final helperMeta = readSkillMeta('${ours.path}/helper')!;
    expect(helperMeta.id, isNull, reason: 'companion is not a separate Store item');
    expect(helperMeta.commit, 'c1');
    expect(helperMeta.path, 'skills/helper');

    await actions.update(
      InstalledThing(
        kind: 'skill',
        name: 'main',
        key: '${ours.path}/main',
        storeId: 'skills.sh:acme/skills/main',
        version: 'c1',
      ),
      entry('c2'),
    );
    expect(File('${ours.path}/main/SKILL.md').readAsStringSync(), contains('V2'));
    expect(File('${ours.path}/helper/SKILL.md').readAsStringSync(), contains('Helper V2'));
    expect(readSkillMeta('${ours.path}/helper')!.commit, 'c2');
    expect(readSkillMeta('${ours.path}/main')!.companions.single.folder, 'helper');
  });
}
