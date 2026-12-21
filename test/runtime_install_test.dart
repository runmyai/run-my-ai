// The runtime install (Node, uv, ripgrep from the signed file list), Python through uv, and the Git
// detection/install command: against a local server imitating the release.
// Run: flutter test test/runtime_install_test.dart
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_test/flutter_test.dart';
import 'package:runmyai/engine/engine_download.dart';
import 'package:runmyai/engine/runtime_install.dart';
import 'package:runmyai/system/downloads.dart';
import 'package:runmyai/system/signature.dart';

import 'signing.dart';

/// Imitates the release server: assets under /dl/, store blobs by checksum at
/// /runmyai/tokenwing-files/resolve/main/, both answering ranges.
class _Server {
  late HttpServer server;
  final files = <String, List<int>>{};
  final store = <String, List<int>>{};
  final storeRanges = <String?>[];
  final storeAsked = <String>{};
  Completer<void>? hold;

  Uri get origin => Uri.parse('http://127.0.0.1:${server.port}');

  Future<void> start() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      final path = request.uri.path, response = request.response;
      try {
        if (path.startsWith('/runmyai/tokenwing-files/resolve/main/')) {
          final sha = path.split('/').last;
          storeAsked.add(sha);
          final bytes = store[sha];
          if (bytes == null) {
            response.statusCode = 404;
            return;
          }
          final range = request.headers.value(HttpHeaders.rangeHeader);
          storeRanges.add(range);
          var from = 0;
          if (range != null) {
            from = int.parse(RegExp(r'bytes=(\d+)-').firstMatch(range)![1]!);
            response.statusCode = 206;
            response.headers.set(HttpHeaders.contentRangeHeader, 'bytes $from-${bytes.length - 1}/${bytes.length}');
          }
          response.contentLength = bytes.length - from;
          if (hold != null) {
            final middle = from + (bytes.length - from) ~/ 2;
            response.add(bytes.sublist(from, middle));
            await response.flush();
            await hold!.future;
            response.add(bytes.sublist(middle));
          } else {
            response.add(bytes.sublist(from));
          }
        } else if (path.startsWith('/dl/') && files.containsKey(path.substring(4))) {
          final bytes = files[path.substring(4)]!;
          final range = request.headers.value(HttpHeaders.rangeHeader);
          var from = 0;
          if (range != null) {
            from = int.parse(RegExp(r'bytes=(\d+)-').firstMatch(range)![1]!);
            response.statusCode = 206;
            response.headers.set(HttpHeaders.contentRangeHeader, 'bytes $from-${bytes.length - 1}/${bytes.length}');
          }
          response.contentLength = bytes.length - from;
          response.add(bytes.sublist(from));
        } else {
          response.statusCode = 404;
        }
      } finally {
        await response.close();
      }
    });
  }

  final _sums = <String, String>{};

  void put(String name, List<int> bytes) {
    files[name] = bytes;
    _sums[name] = sha256.convert(bytes).toString();
    files['SHA256SUMS'] = utf8.encode([for (final e in _sums.entries) '${e.value}  ${e.key}\n'].join());
    files['SHA256SUMS.sig'] = utf8.encode(testSign(files['SHA256SUMS']!));
  }

  void putRuntimeList(Map<String, List<int>> runtimeFiles) {
    final entries = <Map<String, Object>>[];
    for (final e in runtimeFiles.entries) {
      final sha = sha256.convert(e.value).toString();
      store[sha] = e.value;
      entries.add({
        'path': e.key,
        'size': e.value.length,
        'sha256': sha,
        'program': true,
      });
    }
    put(
      'engine-files.json',
      utf8.encode(jsonEncode({
        'format': 1,
        'version': 'v0.1.0',
        'store': '$origin/runmyai/tokenwing-files/resolve/main/',
        'builds': {runtimeBuildName('linux', 'x64'): entries},
      })),
    );
    put(runtimeAsset('linux', 'x64'), [1, 2, 3]);
  }

  EngineRelease release() => EngineRelease('v0.1.0', {
    for (final e in files.entries) e.key: (url: Uri.parse('$origin/dl/${e.key}'), size: e.value.length),
  });

  Future<void> stop() => server.close(force: true);
}

List<int> _bytes(int seed, int n) {
  final r = Random(seed);
  return [for (var i = 0; i < n; i++) r.nextInt(256)];
}

void main() {
  setUpAll(() {
    HttpOverrides.global = null;
    useTestKey();
  });

  group('runtime naming', () {
    test('build and asset names', () {
      expect(runtimeBuildName('linux', 'x64'), 'runtime-linux-x64');
      expect(runtimeAsset('linux', 'x64'), 'tokenwing-runtime-linux-x64.tar.gz');
      expect(runtimeAsset('windows', 'x64'), 'tokenwing-runtime-windows-x64.zip');
      expect(runtimeNodeRel('linux'), 'node/bin/node');
      expect(runtimeNodeRel('windows'), 'node/node.exe');
    });

    test('the file list parses for the runtime build', () {
      final sha = 'a' * 64;
      final text = jsonEncode({
        'format': 1,
        'version': 'v1',
        'store': 'http://127.0.0.1:9/runmyai/tokenwing-files/resolve/main/',
        'builds': {
          'runtime-linux-x64': [
            {'path': 'node/bin/node', 'size': 3, 'sha256': sha, 'program': true},
          ],
        },
      });
      final parsed = parseEngineFiles(text, runtimeBuildName('linux', 'x64'));
      expect(parsed, isNotNull);
      expect(parsed!.files.single.path, 'node/bin/node');
      expect(parsed.files.single.program, isTrue);
    });
  });

  group('installing the runtime', () {
    late _Server server;
    late Directory tmp;

    setUp(() async {
      server = _Server();
      await server.start();
      tmp = await Directory.systemTemp.createTemp('runmyai-runtime-test-');
    });

    tearDown(() async {
      await server.stop();
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });

    test('installs the listed files and resumes after a stop', () async {
      final nodeBytes = _bytes(1, 1 << 20);
      final rgBytes = _bytes(2, 1000);
      server.putRuntimeList({'node/bin/node': nodeBytes, 'ripgrep/rg': rgBytes});
      final folder = '${tmp.path}/runtime';
      final client = HttpClient();
      try {
        final download = EngineDownload(
          release: server.release(),
          asset: runtimeAsset('linux', 'x64'),
          build: runtimeBuildName('linux', 'x64'),
          engineFolder: folder,
          installTop: 'runtime',
          installMarker: runtimeNodeRel('linux'),
        );
        server.hold = Completer<void>();
        final first = download.run();
        // Wait until the big file is flowing, then stop; what was written stays.
        await Future<void>.delayed(const Duration(milliseconds: 400));
        download.stop();
        server.hold!.complete();
        server.hold = null;
        expect(await first, isFalse);
        expect(File('$folder${Platform.pathSeparator}node').existsSync(), isFalse);

        final resumed = EngineDownload(
          release: server.release(),
          asset: runtimeAsset('linux', 'x64'),
          build: runtimeBuildName('linux', 'x64'),
          engineFolder: folder,
          installTop: 'runtime',
          installMarker: runtimeNodeRel('linux'),
        );
        expect(await resumed.run(), isTrue);
        final installed = File('$folder${Platform.pathSeparator}node${Platform.pathSeparator}bin${Platform.pathSeparator}node');
        expect(await sha256OfFile(installed.path), sha256.convert(nodeBytes).toString());
        expect(File('$folder${Platform.pathSeparator}ripgrep${Platform.pathSeparator}rg').existsSync(), isTrue);
        // The resume asked for the rest by range.
        expect(server.storeRanges.where((r) => r != null && !r.startsWith('bytes=0-')).isNotEmpty, isTrue);
      } finally {
        client.close(force: true);
      }
    });

    test('a download paused under the old staging name resumes there instead of starting over', () async {
      final nodeBytes = _bytes(61, 1 << 20);
      final rgBytes = _bytes(62, 1000);
      server.putRuntimeList({'node/bin/node': nodeBytes, 'ripgrep/rg': rgBytes});
      final folder = '${tmp.path}/runtime';
      final sep = Platform.pathSeparator;
      EngineDownload download() => EngineDownload(
        release: server.release(),
        asset: runtimeAsset('linux', 'x64'),
        build: runtimeBuildName('linux', 'x64'),
        engineFolder: folder,
        installTop: 'runtime',
        installMarker: runtimeNodeRel('linux'),
      );
      final paused = download();
      server.hold = Completer<void>();
      final first = paused.run();
      await Future<void>.delayed(const Duration(milliseconds: 400));
      paused.stop();
      server.hold!.complete();
      server.hold = null;
      expect(await first, isFalse);
      // Simulate the pause happening before the per-build staging name: the
      // blobs sit under the legacy `.engine-files-<tag>` folder.
      final current = Directory('${tmp.path}$sep.engine-files-v0.1.0-runtime-linux-x64');
      final legacy = Directory('${tmp.path}$sep.engine-files-v0.1.0');
      expect(current.existsSync(), isTrue);
      current.renameSync(legacy.path);
      server.storeRanges.clear();
      expect(await download().run(), isTrue);
      final installed = File('$folder${sep}node${sep}bin${sep}node');
      expect(await sha256OfFile(installed.path), sha256.convert(nodeBytes).toString());
      expect(
        server.storeRanges.where((r) => r != null && !r.startsWith('bytes=0-')).isNotEmpty,
        isTrue,
        reason: 'the paused download continued by range from the legacy staging folder',
      );
    });

    test('a changed runtime file is replaced and unchanged ones are not downloaded again', () async {
      final nodeV1 = _bytes(11, 4000);
      final nodeV2 = _bytes(12, 5000);
      final rgBytes = _bytes(13, 2000);
      final folder = '${tmp.path}/runtime';
      final sep = Platform.pathSeparator;
      // v1 already installed.
      server.putRuntimeList({'node/bin/node': nodeV1, 'ripgrep/rg': rgBytes});
      final client = HttpClient();
      try {
        EngineDownload v1() => EngineDownload(
          release: server.release(),
          asset: runtimeAsset('linux', 'x64'),
          build: runtimeBuildName('linux', 'x64'),
          engineFolder: folder,
          installTop: 'runtime',
          installMarker: runtimeNodeRel('linux'),
        );
        expect(await v1().run(), isTrue);
        // v2: node changed, ripgrep identical.
        server.storeAsked.clear();
        server.putRuntimeList({'node/bin/node': nodeV2, 'ripgrep/rg': rgBytes});
        EngineDownload v2() => EngineDownload(
          release: server.release(),
          asset: runtimeAsset('linux', 'x64'),
          build: runtimeBuildName('linux', 'x64'),
          engineFolder: folder,
          installTop: 'runtime',
          installMarker: runtimeNodeRel('linux'),
        );
        expect(await v2().run(), isTrue);
        final nodePath = '$folder${sep}node${sep}bin${sep}node';
        expect(await sha256OfFile(nodePath), sha256.convert(nodeV2).toString());
        final rgSha = sha256.convert(rgBytes).toString();
        expect(server.storeAsked.contains(rgSha), isFalse, reason: 'unchanged ripgrep must not be downloaded again');
        expect(server.storeAsked.contains(sha256.convert(nodeV2).toString()), isTrue);
      } finally {
        client.close(force: true);
      }
    });

    test('a broken checksum is refused and nothing is installed', () async {
      final nodeBytes = _bytes(3, 5000);
      server.putRuntimeList({'node/bin/node': nodeBytes});
      final sha = sha256.convert(nodeBytes).toString();
      server.store[sha] = _bytes(9, 5000); // corrupted bytes under the right name
      final folder = '${tmp.path}/runtime';
      final client = HttpClient();
      try {
        await expectLater(
          _installViaEngineDownload(client, server, folder),
          throwsA(isA<DownloadFailure>().having((e) => e.broken, 'broken', isTrue)),
        );
        expect(File('$folder${Platform.pathSeparator}node${Platform.pathSeparator}bin${Platform.pathSeparator}node').existsSync(), isFalse);
      } finally {
        client.close(force: true);
      }
    });

    test('an unchanged second start installs nothing and does not unpack Python again; a changed Node is installed at the next start', () async {
      final nodeV1 = _bytes(21, 4000);
      final nodeV2 = _bytes(22, 5000);
      final rgBytes = _bytes(23, 2000);
      final uvBytes = _bytes(24, 3000);
      final pyBytes = _bytes(25, 6000);
      final folder = '${tmp.path}/runtime';
      final paths = RuntimePaths(folder, 'linux');
      Map<String, List<int>> runtimeList(List<int> node) => {
        'node/bin/node': node,
        'ripgrep/rg': rgBytes,
        'uv/uv': uvBytes,
        runtimePythonRel('linux'): pyBytes,
      };
      server.putRuntimeList(runtimeList(nodeV1));
      var uvRuns = 0;
      Future<ProcessResult> fakeRun(String program, List<String> args, {Map<String, String>? environment}) async {
        if (program == 'git') return ProcessResult(1, 0, 'git version 2.0', '');
        // Only Python unpacks count here; the skills-env venv creation at
        // first start is a separate uv run (args start with 'venv').
        if (args.isNotEmpty && args.first == 'python') uvRuns++;
        // Simulate uv unpacking Python beside (not inside) the build folder.
        if (args.isNotEmpty && args.first == 'python') {
          final bin = Directory('${paths.pythonDir}${Platform.pathSeparator}cpython-3.14.11-linux-x86_64-gnu${Platform.pathSeparator}bin')
            ..createSync(recursive: true);
          File('${bin.path}${Platform.pathSeparator}python3.14').writeAsBytesSync([9]);
        }
        return ProcessResult(1, 0, '', '');
      }

      String listSha() => sha256.convert(server.files['engine-files.json']!).toString();
      final client = HttpClient();
      Future<RuntimeStatus> ensure() => ensureRuntime(
        client: client,
        release: server.release(),
        folder: folder,
        os: 'linux',
        arch: 'x64',
        listSha256: listSha(),
        runProcess: fakeRun,
      );
      try {
        var status = await ensure();
        expect(status.requiredReady, isTrue);
        expect(status.pythonReady, isTrue);
        expect(uvRuns, 1);
        expect(await sha256OfFile(paths.node), sha256.convert(nodeV1).toString());
        final pythonBin = '${paths.pythonDir}${Platform.pathSeparator}cpython-3.14.11-linux-x86_64-gnu${Platform.pathSeparator}bin${Platform.pathSeparator}python3.14';
        final nodeMtime = File(paths.node).statSync().modified;
        final buildMtime = Directory(paths.buildFolder).statSync().modified;
        final recordMtime = File(paths.buildRecord).statSync().modified;
        final pythonMtime = File(pythonBin).statSync().modified;

        // Unchanged second start: no download, no copy/swap, no Python unpack.
        server.storeAsked.clear();
        status = await ensure();
        expect(status.requiredReady, isTrue);
        expect(uvRuns, 1, reason: 'unchanged Python must not be unpacked again');
        expect(server.storeAsked, isEmpty, reason: 'an unchanged build must not download');
        expect(File(paths.node).statSync().modified, nodeMtime, reason: 'node file must not be rewritten');
        expect(Directory(paths.buildFolder).statSync().modified, buildMtime, reason: 'build folder must not be swapped');
        expect(File(paths.buildRecord).statSync().modified, recordMtime);
        expect(File(pythonBin).statSync().modified, pythonMtime);

        // Changed Node, unchanged Python: applied at this (next) start.
        server.putRuntimeList(runtimeList(nodeV2));
        server.storeAsked.clear();
        status = await ensure();
        expect(await sha256OfFile(paths.node), sha256.convert(nodeV2).toString());
        expect(server.storeAsked.contains(sha256.convert(rgBytes).toString()), isFalse, reason: 'unchanged ripgrep must not be downloaded again');
        expect(server.storeAsked.contains(sha256.convert(nodeV2).toString()), isTrue);
        expect(uvRuns, 1, reason: 'Python unchanged: still not unpacked again');
        expect(File(pythonBin).statSync().modified, pythonMtime);
      } finally {
        client.close(force: true);
      }
    });

    test('a staged refresh is applied at the next start and an unchanged list stages nothing', () async {
      final nodeV1 = _bytes(31, 4000);
      final nodeV2 = _bytes(32, 5000);
      final rgBytes = _bytes(33, 2000);
      final uvBytes = _bytes(34, 3000);
      final pyBytes = _bytes(35, 6000);
      final folder = '${tmp.path}/runtime';
      final sep = Platform.pathSeparator;
      final paths = RuntimePaths(folder, 'linux');
      Map<String, List<int>> runtimeList(List<int> node) => {
        'node/bin/node': node,
        'ripgrep/rg': rgBytes,
        'uv/uv': uvBytes,
        runtimePythonRel('linux'): pyBytes,
      };
      server.putRuntimeList(runtimeList(nodeV1));
      var uvRuns = 0;
      Future<ProcessResult> fakeRun(String program, List<String> args, {Map<String, String>? environment}) async {
        if (program == 'git') return ProcessResult(1, 0, 'git version 2.0', '');
        // Only Python unpacks count here; the skills-env venv creation at
        // first start is a separate uv run (args start with 'venv').
        if (args.isNotEmpty && args.first == 'python') uvRuns++;
        if (args.isNotEmpty && args.first == 'python') {
          final bin = Directory('${paths.pythonDir}${sep}cpython-3.14.11-linux-x86_64-gnu${sep}bin')..createSync(recursive: true);
          File('${bin.path}${sep}python3.14').writeAsBytesSync([9]);
        }
        return ProcessResult(1, 0, '', '');
      }

      final client = HttpClient();
      try {
        final status = await ensureRuntime(
          client: client,
          release: server.release(),
          folder: folder,
          os: 'linux',
          arch: 'x64',
          runProcess: fakeRun,
        );
        expect(status.requiredReady, isTrue);
        expect(uvRuns, 1);
        final pendingFile = File('$folder$sep$runtimePendingFileName');

        // Unchanged list: staging reads the record, downloads and writes nothing.
        final nodeMtime = File(paths.node).statSync().modified;
        expect(
          await stageRuntimeRefresh(client: client, release: server.release(), folder: folder, os: 'linux', arch: 'x64'),
          isFalse,
        );
        expect(pendingFile.existsSync(), isFalse);
        expect(File(paths.node).statSync().modified, nodeMtime);

        // Changed Node: staged beside the installed build, installed build untouched.
        server.putRuntimeList(runtimeList(nodeV2));
        expect(
          await stageRuntimeRefresh(client: client, release: server.release(), folder: folder, os: 'linux', arch: 'x64'),
          isTrue,
        );
        expect(pendingFile.existsSync(), isTrue);
        expect(await sha256OfFile(paths.node), sha256.convert(nodeV1).toString(), reason: 'staging must not swap the running build');

        // Applied at the next start.
        final applied = await applyPendingRuntime(folder: folder, os: 'linux', arch: 'x64', runProcess: fakeRun);
        expect(applied?.requiredReady, isTrue);
        expect(await sha256OfFile(paths.node), sha256.convert(nodeV2).toString());
        expect(pendingFile.existsSync(), isFalse);
        expect(uvRuns, 1, reason: 'Python file unchanged: not unpacked again at apply');
      } finally {
        client.close(force: true);
      }
    });
  });

  group('git detection and install command', () {
    test('exact command per package manager', () {
      expect(gitInstallCommand('dnf'), ['pkexec', 'dnf', 'install', '-y', 'git']);
      expect(gitInstallCommand('apt'), ['pkexec', 'apt-get', 'install', '-y', 'git']);
      expect(gitInstallCommand('zypper'), ['pkexec', 'zypper', '--non-interactive', 'install', 'git']);
      expect(gitInstallCommand('pacman'), ['pkexec', 'pacman', '-S', '--noconfirm', 'git']);
    });

    test('the manager found on this PC wins, in order', () async {
      expect(await gitPackageManager(hasProgram: (p) async => p == 'apt-get' || p == 'pacman'), 'apt');
      expect(await gitPackageManager(hasProgram: (p) async => p == 'pacman'), 'pacman');
      expect(await gitPackageManager(hasProgram: (p) async => false), isNull);
    });

    test('a refused pkexec prompt is not a success', () async {
      final refused = await installGit(
        hasProgram: (p) async => p == 'dnf',
        run: (program, args, {environment}) async => ProcessResult(1, 126, '', ''),
      );
      expect(refused, isFalse);
    });

    test('a successful install leaves git answering', () async {
      var installed = false;
      final ok = await installGit(
        hasProgram: (p) async => p == 'dnf',
        run: (program, args, {environment}) async {
          if (program == 'pkexec') {
            installed = true;
            return ProcessResult(1, 0, '', '');
          }
          return ProcessResult(1, installed ? 0 : 1, 'git version 2.0', '');
        },
      );
      expect(ok, isTrue);
    });
  });

  group('local python downloads index libc per OS', () {
    Future<Map<String, dynamic>> indexFor(String os) async {
      final tmp = await Directory.systemTemp.createTemp('runmyai-python-index-');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final paths = RuntimePaths('${tmp.path}/runtime', os);
      File(paths.pythonArchive).parent.createSync(recursive: true);
      File(paths.pythonArchive).writeAsBytesSync([7, 7, 7]);
      final indexPath = await writeLocalPythonDownloadsIndex(paths);
      return jsonDecode(File(indexPath).readAsStringSync()) as Map<String, dynamic>;
    }

    test('windows and macos entries use libc none (uv rejects an empty libc)', () async {
      // uv's Libc parser knows "none" (its metadata generator emits it for
      // every non-Linux triple); "" fails to parse and uv skips the entry.
      final windows = await indexFor('windows');
      final wKey = windows.keys.single;
      expect(wKey, endsWith('-x86_64-windows-none'));
      expect(windows[wKey], containsPair('os', 'windows'));
      expect(windows[wKey], containsPair('libc', 'none'));

      final macos = await indexFor('macos');
      final mKey = macos.keys.single;
      expect(mKey, endsWith('-x86_64-macos-none'));
      expect(macos[mKey], containsPair('os', 'macos'));
      expect(macos[mKey], containsPair('libc', 'none'));
    });

    test('linux entries keep libc gnu', () async {
      final linux = await indexFor('linux');
      final key = linux.keys.single;
      expect(key, endsWith('-x86_64-linux-gnu'));
      expect(linux[key], containsPair('libc', 'gnu'));
    });
  });

  group('installPython from the local archive', () {
    test('points uv at the local downloads index with confined env', () async {
      final tmp = await Directory.systemTemp.createTemp('runmyai-python-test-');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final paths = RuntimePaths('${tmp.path}/runtime', 'linux');
      File(paths.uv).parent.createSync(recursive: true);
      File(paths.uv).writeAsBytesSync([0]);
      File(paths.pythonArchive).parent.createSync(recursive: true);
      File(paths.pythonArchive).writeAsBytesSync([7, 7, 7]);
      List<String>? seenArgs;
      Map<String, String>? seenEnv;
      final ok = await installPython(
        paths,
        run: (program, args, {environment}) async {
          seenArgs = args;
          seenEnv = environment;
          // Simulate uv installing into the expected layout.
          final bin = Directory('${paths.pythonDir}/cpython-3.14.11-linux-x86_64-gnu/bin')
            ..createSync(recursive: true);
          File('${bin.path}/python3.14').writeAsBytesSync([0]);
          return ProcessResult(1, 0, '', '');
        },
      );
      expect(ok, isTrue);
      expect(seenArgs, containsAll(<Object?>['python', 'install', '3.14', '--python-downloads-json-url']));
      expect(seenEnv?['UV_CACHE_DIR'], paths.uvCacheDir);
      expect(seenEnv?['UV_CONFIG_DIR'], paths.uvConfigDir);
      expect(seenEnv?['UV_PYTHON_INSTALL_DIR'], paths.pythonDir);
      final indexPath = seenArgs!.last;
      final index = jsonDecode(File(indexPath).readAsStringSync()) as Map;
      expect(index.keys.single, 'cpython-3.14.11-x86_64-linux-gnu');
      final entry = index.values.single as Map;
      expect(entry['url'], startsWith('file://'));
      expect(entry['url'], contains('cpython-3.14.tar.gz'));
      expect(entry['sha256'], sha256.convert([7, 7, 7]).toString());
    });
  });

  group('pending refresh robustness', () {
    test('a missing staged file drops the pending refresh and keeps the installed runtime', () async {
      final tmp = await Directory.systemTemp.createTemp('runmyai-runtime-apply-');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final folder = '${tmp.path}/runtime';
      final sep = Platform.pathSeparator;
      final paths = RuntimePaths(folder, 'linux');
      final nodeV1 = _bytes(41, 4000);
      final nodeV2 = _bytes(42, 5000);
      final rgBytes = _bytes(43, 2000);
      final uvBytes = _bytes(44, 3000);
      final pyBytes = _bytes(45, 6000);
      Map<String, List<int>> runtimeList(List<int> node) => {
        'node/bin/node': node,
        'ripgrep/rg': rgBytes,
        'uv/uv': uvBytes,
        runtimePythonRel('linux'): pyBytes,
      };
      final server2 = _Server();
      await server2.start();
      addTearDown(server2.stop);
      Future<ProcessResult> fakeRun(String program, List<String> args, {Map<String, String>? environment}) async {
        if (program == 'git') return ProcessResult(1, 0, 'git version 2.0', '');
        if (args.isNotEmpty && args.first == 'python') {
          final bin = Directory('${paths.pythonDir}${sep}cpython-3.14.11-linux-x86_64-gnu${sep}bin')..createSync(recursive: true);
          File('${bin.path}${sep}python3.14').writeAsBytesSync([9]);
        }
        return ProcessResult(1, 0, '', '');
      }

      final client = HttpClient();
      try {
        server2.putRuntimeList(runtimeList(nodeV1));
        final status = await ensureRuntime(
          client: client,
          release: server2.release(),
          folder: folder,
          os: 'linux',
          arch: 'x64',
          runProcess: fakeRun,
        );
        expect(status.requiredReady, isTrue);
        server2.putRuntimeList(runtimeList(nodeV2));
        expect(
          await stageRuntimeRefresh(client: client, release: server2.release(), folder: folder, os: 'linux', arch: 'x64'),
          isTrue,
        );
        final pendingFile = File('$folder$sep$runtimePendingFileName');
        final pending = jsonDecode(pendingFile.readAsStringSync()) as Map<String, dynamic>;
        // Kill-during-apply simulation: the staged changed blob is gone.
        final stagedNode = File('${pending['stagingDir']}$sep${sha256.convert(nodeV2)}');
        expect(stagedNode.existsSync(), isTrue);
        stagedNode.deleteSync();
        final applied = await applyPendingRuntime(folder: folder, os: 'linux', arch: 'x64', runProcess: fakeRun);
        expect(applied, isNull, reason: 'a broken pending refresh is dropped, never thrown');
        expect(pendingFile.existsSync(), isFalse, reason: 'the pending record is cleared so the next start is clean');
        expect(await sha256OfFile(paths.node), sha256.convert(nodeV1).toString(), reason: 'installed runtime untouched');
        expect(Directory('${paths.buildFolder}.new').existsSync(), isFalse);
      } finally {
        client.close(force: true);
      }
    });

    test('a full disk refuses the install before anything is assembled', () async {
      final tmp = await Directory.systemTemp.createTemp('runmyai-runtime-full-');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final server2 = _Server();
      await server2.start();
      addTearDown(server2.stop);
      server2.putRuntimeList({'node/bin/node': _bytes(51, 4000), 'ripgrep/rg': _bytes(52, 1000)});
      final client = HttpClient();
      try {
        await expectLater(
          ensureRuntime(
            client: client,
            release: server2.release(),
            folder: '${tmp.path}/runtime',
            os: 'linux',
            arch: 'x64',
            free: (_) async => 0,
          ),
          throwsA(isA<DownloadFailure>()),
        );
        expect(File('${tmp.path}/runtime').existsSync(), isFalse);
      } finally {
        client.close(force: true);
      }
    });
  });

  group('retryPythonOnly', () {
    test('installs a missing Python on a later start and reports the refreshed status', () async {
      final tmp = await Directory.systemTemp.createTemp('runmyai-python-retry-');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final paths = RuntimePaths('${tmp.path}/runtime', 'linux');
      for (final p in [paths.node, paths.uv, paths.ripgrep, paths.pythonArchive]) {
        final f = File(p);
        f.parent.createSync(recursive: true);
        f.writeAsBytesSync([0]);
      }
      var installs = 0;
      Future<bool> fakeInstall(RuntimePaths p, {ProcessRunner? run}) async {
        installs++;
        if (installs == 1) return false; // first retry still fails
        final bin = Directory('${p.pythonDir}${Platform.pathSeparator}cpython-3.14.11-linux-x86_64-gnu${Platform.pathSeparator}bin')
          ..createSync(recursive: true);
        File('${bin.path}${Platform.pathSeparator}python3.14').writeAsBytesSync([0]);
        return p.pythonReady;
      }

      Future<ProcessResult> fakeRun(String program, List<String> args, {Map<String, String>? environment}) async =>
          ProcessResult(1, 0, 'git version 2.0', '');

      final first = await retryPythonOnly(paths, runProcess: fakeRun, installPythonFn: fakeInstall);
      expect(first.pythonReady, isFalse);
      expect(first.pythonMissing, isTrue);
      expect(first.nodeReady, isTrue);
      expect(first.gitPresent, isTrue);
      // A later start retries again (no runtime release change needed).
      final second = await retryPythonOnly(paths, runProcess: fakeRun, installPythonFn: fakeInstall);
      expect(installs, 2);
      expect(second.pythonReady, isTrue);
      expect(second.pythonMissing, isFalse);
    });
  });


    test('creates the shared skills env once Python is ready (best effort)', () async {
      final tmp = await Directory.systemTemp.createTemp('runmyai-skills-env-setup-');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final paths = RuntimePaths('${tmp.path}/runtime', 'linux');
      for (final p in [paths.node, paths.uv, paths.ripgrep, paths.pythonArchive]) {
        final f = File(p);
        f.parent.createSync(recursive: true);
        f.writeAsBytesSync([0]);
      }
      final calls = <({String program, List<String> args})>[];
      Future<bool> fakeInstall(RuntimePaths p, {ProcessRunner? run}) async {
        final bin = Directory('${p.pythonDir}${Platform.pathSeparator}cpython-3.14.11-linux-x86_64-gnu${Platform.pathSeparator}bin')
          ..createSync(recursive: true);
        File('${bin.path}${Platform.pathSeparator}python3.14').writeAsBytesSync([0]);
        return p.pythonReady;
      }
      Future<ProcessResult> fakeRun(String program, List<String> args, {Map<String, String>? environment}) async {
        calls.add((program: program, args: args));
        if (args.isNotEmpty && args.first == 'venv') {
          final python = File('${paths.skillsEnvDir}/bin/python')..parent.createSync(recursive: true);
          python.writeAsBytesSync([0]);
        }
        return ProcessResult(1, 0, 'git version 2.0', '');
      }

      final status = await retryPythonOnly(paths, runProcess: fakeRun, installPythonFn: fakeInstall);
      expect(status.pythonReady, isTrue);
      expect(File(paths.skillsPython).existsSync(), isTrue);
      expect(calls.any((c) => c.program == paths.uv && c.args.first == 'venv' && c.args.contains(paths.skillsEnvDir)), isTrue);
    });

  test('a failed skills-env creation at first setup is logged, not silent', () async {
    final tmp = await Directory.systemTemp.createTemp('runmyai-skills-env-fail-');
    addTearDown(() => tmp.deleteSync(recursive: true));
    final paths = RuntimePaths('${tmp.path}/runtime', 'linux');
    for (final p in [paths.node, paths.uv, paths.ripgrep, paths.pythonArchive]) {
      final f = File(p);
      f.parent.createSync(recursive: true);
      f.writeAsBytesSync([0]);
    }
    Future<bool> fakeInstall(RuntimePaths p, {ProcessRunner? run}) async {
      final bin = Directory('${p.pythonDir}${Platform.pathSeparator}cpython-3.14.11-linux-x86_64-gnu${Platform.pathSeparator}bin')
        ..createSync(recursive: true);
      File('${bin.path}${Platform.pathSeparator}python3.14').writeAsBytesSync([0]);
      return p.pythonReady;
    }

    final logged = <String?>[];
    final previous = debugPrint;
    debugPrint = (message, {wrapWidth}) => logged.add(message);
    addTearDown(() => debugPrint = previous);
    Future<ProcessResult> fakeRun(String program, List<String> args, {Map<String, String>? environment}) async {
      if (args.isNotEmpty && args.first == 'venv') {
        return ProcessResult(1, 1, '', 'disk full');
      }
      return ProcessResult(1, 0, 'git version 2.0', '');
    }

    final status = await retryPythonOnly(paths, runProcess: fakeRun, installPythonFn: fakeInstall);
    expect(status.pythonReady, isTrue);
    expect(logged.whereType<String>().any((m) => m.contains('skills env')), isTrue,
        reason: 'the failure must be diagnosable from logs');
  });

  group('ensureRuntime', () {
    test('python failure records only pythonMissing', () async {
      final tmp = await Directory.systemTemp.createTemp('runmyai-runtime-ensure-');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final folder = '${tmp.path}/runtime';
      // Node, uv and ripgrep already there in the build folder (empty files).
      final laidOut = RuntimePaths(folder, 'linux');
      for (final p in [laidOut.node, laidOut.uv, laidOut.ripgrep]) {
        final f = File(p);
        f.parent.createSync(recursive: true);
        f.writeAsBytesSync([0]);
      }
      var installs = 0;
      final status = await ensureRuntime(
        client: HttpClient(),
        release: EngineRelease('v0', const {}),
        folder: folder,
        os: 'linux',
        arch: 'x64',
        installFiles: ({
          required client,
          required release,
          required folder,
          required os,
          required arch,
          free,
          onProgress,
        }) async {
          installs++;
          return true;
        },
        runProcess: (program, args, {environment}) async {
          if (program == 'git') return ProcessResult(1, 0, 'git version 2.0', '');
          return ProcessResult(1, 1, '', 'uv failed'); // python install fails
        },
      );
      expect(installs, 1, reason: 'no installed record yet: first setup installs through the signed list');
      expect(status.nodeReady, isTrue);
      expect(status.requiredReady, isTrue);
      expect(status.pythonReady, isFalse);
      expect(status.pythonMissing, isTrue);
      expect(status.gitPresent, isTrue);
    });
  });
}

Future<bool> _installViaEngineDownload(HttpClient client, _Server server, String folder) {
  final download = EngineDownload(
    release: server.release(),
    asset: runtimeAsset('linux', 'x64'),
    build: runtimeBuildName('linux', 'x64'),
    engineFolder: folder,
    installTop: 'runtime',
    installMarker: runtimeNodeRel('linux'),
  );
  return download.run();
}
