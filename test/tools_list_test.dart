// The signed list of the assistant's tools (lib/engine/tools_list.dart): which set an app takes, which tools changed, and
// their download and install, each on its own, against a local server.
// Run: flutter test test/tools_list_test.dart
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:runmyai/engine/engine_download.dart' show thisArch;
import 'package:runmyai/engine/runtime_install.dart';
import 'package:runmyai/engine/tools_list.dart';
import 'package:runmyai/system/downloads.dart';

import 'signing.dart';
import 'tools_server.dart';

void main() {
  late Directory dir;
  late RuntimePaths paths;
  late ToolsServer server;
  late HttpClient client;
  setUp(() async {
    useTestKey();
    dir = Directory.systemTemp.createTempSync('runmyai-tools-');
    paths = RuntimePaths('${dir.path}/runtime', 'linux');
    server = ToolsServer();
    await server.start();
    client = HttpClient();
  });
  tearDown(() async {
    client.close(force: true);
    await server.http.close(force: true);
    dir.deleteSync(recursive: true);
  });

  Future<ToolsSet> fetch() => fetchTools(client, list: server.listUrl);
  Future<ToolsDownload> download() async {
    final set = await fetch();
    return ToolsDownload(paths, set, changedTools(paths, set), free: (_) async => 1 << 40);
  }

  /// Installs what the list says, Python as uv would.
  Future<void> install() async {
    expect(await (await download()).run(), isTrue);
    await putToolsInPlace(paths);
    await installPython(
      paths,
      run: (program, args, {environment}) async {
        File('${paths.pythonDir}/cpython-3.14.x/bin/python3.14').createSync(recursive: true);
        return ProcessResult(1, 0, '', '');
      },
    );
  }

  String said(String program) => File(program).readAsStringSync();

  test('exactly the versions of the list are installed; a changed one alone is replaced, also by an older one', () async {
    server.put([server.set(firstTools)]);
    expect(changedTools(paths, await fetch()), unorderedEquals(firstTools.keys));
    await install();
    expect((said(paths.node), said(paths.uv), said(paths.ripgrep)), ('node 24.1.0', 'uv 0.1.0', 'ripgrep 16.0.0'));
    if (!Platform.isWindows) expect(File(paths.node).statSync().modeString(), startsWith('rwx'));
    expect(Directory('${paths.toolFolder('node')}/include').existsSync(), isFalse);
    expect(paths.pythonReady, isTrue);
    expect({for (final e in installedTools(paths).entries) e.key: e.value.version}, firstTools);
    expect(changedTools(paths, await fetch()), isEmpty);
    expect(Directory(paths.toolsDownloads).existsSync(), isFalse);

    server
      ..asked.clear()
      ..put([server.set({...firstTools, 'node': '24.2.0'})]);
    expect(changedTools(paths, await fetch()), ['node']);
    await install();
    expect(server.asked.toSet(), hasLength(1), reason: 'only Node was downloaded');
    expect(said(paths.node), 'node 24.2.0');
    expect(Directory('${paths.toolFolder('node')}.old').existsSync(), isFalse, reason: 'the old one is deleted');

    server.put([server.set(firstTools)]);
    expect(changedTools(paths, await fetch()), ['node']);
    await install();
    expect(said(paths.node), 'node 24.1.0');
  });

  test('an app takes the first set that does not need a newer app', () {
    server.put([
      server.set({...firstTools, 'node': '30.0.0'}, needsApp: '0.9.0'),
      server.set(firstTools, git: '2.40'),
    ]);
    ToolsSet? of(String app) => parseTools(server.list, app: app, os: 'linux');
    expect(of('0.9.1')?.tools['node']?.version, '30.0.0');
    expect(of('0.5.0')?.tools['node']?.version, '24.1.0');
    expect(of('0.5.0')?.gitAtLeast, '2.40');
    expect(of('0.3.2'), isNull);
    expect(parseTools(server.list, app: '0.5.0', os: 'macos'), isNull, reason: 'nothing for that PC');
    for (final bad in ['', '[]', '{"format": 2}', '{"format": 1, "store": "x", "sets": []}']) {
      expect(parseTools(bad), isNull);
    }
  });

  test("Windows' own Git: only where the list has it and the PC has none", () async {
    final list = server.set({...firstTools, 'git': '2.56.1.2'});
    (((list['tools']! as Map)['git'] as Map)['files'] as Map).remove('linux-$thisArch');
    server.put([list]);
    final linux = parseTools(server.list, os: 'linux')!, set = parseTools(server.list, os: 'windows')!;
    expect(linux.tools.keys, unorderedEquals(firstTools.keys), reason: 'Linux installs its own');
    final windows = RuntimePaths('${dir.path}/runtime', 'windows');
    expect(changedTools(windows, set), isNot(contains('git')), reason: "the PC's own is in use");
    expect(await ToolsDownload(windows, set, ['git'], free: (_) async => 1 << 40).run(), isTrue);
    await putToolsInPlace(
      windows,
      unpack: (archive, folder) async {
        for (final program in ['bin/bash.exe', 'cmd/git.exe']) {
          File('$folder/$program').createSync(recursive: true);
        }
      },
    );
    expect(windows.hasTool('git'), isTrue);
    expect(changedTools(windows, set), isNot(contains('git')));
    recordTool(windows, 'git', version: '2.55.0', sha256: '0' * 64);
    expect(changedTools(windows, set), contains('git'), reason: "the app's own is updated like the others");
  });

  test('a list we did not sign installs nothing', () async {
    server
      ..signed = false
      ..put([server.set(firstTools)]);
    await expectLater(fetch(), throwsA(isA<DownloadFailure>()));
  });

  test('a new tool that cannot be put in place leaves the old one working', () async {
    server.put([server.set(firstTools)]);
    await install();
    server.put([server.set({...firstTools, 'node': '24.2.0'})]);
    expect(await (await download()).run(), isTrue);
    expect(toolsWaiting(paths), isTrue);
    await expectLater(
      putToolsInPlace(paths, unpack: (archive, folder) async => throw const FileSystemException('disk full')),
      throwsA(isA<DownloadFailure>()),
    );
    expect(said(paths.node), 'node 24.1.0');
    // The archive holds something else than Node.
    await expectLater(
      putToolsInPlace(paths, unpack: (archive, folder) async => File('$folder/a/b').createSync(recursive: true)),
      throwsA(isA<DownloadFailure>()),
    );
    expect(said(paths.node), 'node 24.1.0');
    expect(installedTools(paths)['node']?.version, '24.1.0');
    // It still waits, and goes in at the next try (the app's next start).
    await putToolsInPlace(paths);
    expect(said(paths.node), 'node 24.2.0');
    expect(toolsWaiting(paths), isFalse);
  });

  test('a download changed on the disk is not installed', () async {
    server.put([server.set(firstTools)]);
    expect(await (await download()).run(), isTrue);
    for (final f in Directory(paths.toolsDownloads).listSync().whereType<File>()) {
      f.writeAsStringSync('else');
    }
    await expectLater(putToolsInPlace(paths), throwsA(isA<DownloadFailure>()));
    expect(paths.toolsReady, isFalse);
  });
}
