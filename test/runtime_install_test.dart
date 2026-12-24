// Python through uv (from the archive the download left, a newer one in place of the old one), the shared environment of
// the skills, and the Git detection/install command. (The download of the tools: tools_list_test.dart.)
// Run: flutter test test/runtime_install_test.dart
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_test/flutter_test.dart';
import 'package:runmyai/engine/engine_download.dart' show thisArch;
import 'package:runmyai/engine/runtime_install.dart';
import 'package:runmyai/engine/tools_list.dart';

/// The archive of a Python that waits, as the download leaves it.
void putPython(RuntimePaths paths, {String version = '3.14.11', List<int> bytes = const [7, 7, 7]}) {
  File(paths.pythonArchive)
    ..createSync(recursive: true)
    ..writeAsBytesSync(bytes);
  File(paths.pythonPin).writeAsStringSync(
    jsonEncode({'version': version, 'name': 'p.tar.gz', 'sha256': '${sha256.convert(bytes)}', 'size': bytes.length, 'build': '1'}),
  );
}

/// This PC's CPU as uv names it.
final cpu = thisArch == 'arm64' ? 'aarch64' : 'x86_64';

void main() {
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
      const pin = ToolFile(version: '3.14.11', name: 'p.tar.gz', sha256: '00', size: 3, build: '1');
      final indexPath = await writeLocalPythonDownloadsIndex(paths, pin);
      return jsonDecode(File(indexPath).readAsStringSync()) as Map<String, dynamic>;
    }

    test('windows and macos entries use libc none (uv rejects an empty libc)', () async {
      // uv's Libc parser knows "none" (its metadata generator emits it for
      // every non-Linux triple); "" fails to parse and uv skips the entry.
      final windows = await indexFor('windows');
      final wKey = windows.keys.single;
      expect(wKey, endsWith('-$cpu-windows-none'));
      expect(windows[wKey], containsPair('os', 'windows'));
      expect(windows[wKey], containsPair('libc', 'none'));

      final macos = await indexFor('macos');
      final mKey = macos.keys.single;
      expect(mKey, endsWith('-$cpu-macos-none'));
      expect(macos[mKey], containsPair('os', 'macos'));
      expect(macos[mKey], containsPair('libc', 'none'));
    });

    test('linux entries keep libc gnu', () async {
      final linux = await indexFor('linux');
      final key = linux.keys.single;
      expect(key, endsWith('-$cpu-linux-gnu'));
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
      putPython(paths);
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
      expect(index.keys.single, 'cpython-3.14.11-$cpu-linux-gnu');
      final entry = index.values.single as Map;
      expect(entry['url'], startsWith('file://'));
      expect(entry['url'], contains('cpython-3.14.tar.gz'));
      expect(entry['sha256'], sha256.convert([7, 7, 7]).toString());
      expect(installedTools(paths)['python']?.version, '3.14.11');
      expect(File(paths.pythonArchive).existsSync(), isFalse, reason: 'it is not needed any more');
    });

    test('a newer Python takes the old one\'s place; one that does not install leaves the old one', () async {
      final tmp = await Directory.systemTemp.createTemp('runmyai-python-test-');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final paths = RuntimePaths('${tmp.path}/runtime', 'linux');
      File(paths.uv).createSync(recursive: true);
      final calls = <String>[];
      var version = '3.14.11', fails = false;
      Future<bool> install() => installPython(
        paths,
        run: (program, args, {environment}) async {
          calls.add(args.first);
          if (args.first == 'python') {
            File('${paths.pythonDir}/cpython-$version-linux-x86_64-gnu/bin/python3.14').createSync(recursive: true);
          }
          return ProcessResult(1, fails ? 1 : 0, '', '');
        },
      );
      List<String> there() => [for (final e in Directory(paths.pythonDir).listSync()) e.path.split(RegExp(r'[/\\]')).last]..sort();
      putPython(paths);
      expect(await install(), isTrue);
      File(paths.skillsPython).createSync(recursive: true);

      version = '3.14.12';
      fails = true;
      putPython(paths, version: version, bytes: [8]);
      expect(await install(), isFalse);
      expect(there(), ['cpython-3.14.11-linux-x86_64-gnu']);
      expect(installedTools(paths)['python']?.version, '3.14.11');
      expect(File(paths.pythonArchive).existsSync(), isTrue, reason: 'it is tried again at the next start');

      fails = false;
      calls.clear();
      expect(await install(), isTrue);
      expect(there(), ['cpython-3.14.12-linux-x86_64-gnu']);
      expect(installedTools(paths)['python']?.version, '3.14.12');
      expect(calls, ['python', 'venv'], reason: 'the environment of the skills goes on with the new one');
      // Nothing waits: nothing is done.
      calls.clear();
      expect(await install(), isTrue);
      expect(calls, isEmpty);
    });
  });

  group('finishTools', () {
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

      final first = await finishTools(paths, runProcess: fakeRun, installPythonFn: fakeInstall);
      expect(first.pythonReady, isFalse);
      expect(first.pythonMissing, isTrue);
      expect(first.nodeReady, isTrue);
      expect(first.gitPresent, isTrue);
      // A later start retries again (no runtime release change needed).
      final second = await finishTools(paths, runProcess: fakeRun, installPythonFn: fakeInstall);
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

      final status = await finishTools(paths, runProcess: fakeRun, installPythonFn: fakeInstall);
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

    final status = await finishTools(paths, runProcess: fakeRun, installPythonFn: fakeInstall);
    expect(status.pythonReady, isTrue);
    expect(logged.whereType<String>().any((m) => m.contains('skills env')), isTrue,
        reason: 'the failure must be diagnosable from logs');
  });
}
