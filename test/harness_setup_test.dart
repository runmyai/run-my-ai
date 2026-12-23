// Where the harness bundle is found (lib/harness/harness_setup.dart): the setting first, then the
// RUNMYAI_HARNESS_BUNDLE environment variable, then harness/ next to the app's executable; with none
// of them the manager is in its error state and nothing starts.
// Run: flutter test test/harness_setup_test.dart
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:runmyai/data/storage.dart';
import 'package:runmyai/engine/runtime_install.dart';
import 'package:runmyai/harness/harness_process.dart';
import 'package:runmyai/harness/harness_setup.dart';
import 'package:runmyai/harness/setup_progress.dart';

void main() {
  late Directory dir;

  setUp(() => dir = Directory.systemTemp.createTempSync('runmyai-bundle-'));
  tearDown(() => dir.deleteSync(recursive: true));

  Directory folder(String name) => Directory('${dir.path}/$name')..createSync(recursive: true);

  String? bundle({String? setting, Map<String, String> environment = const {}, String? executableFolder}) =>
      harnessBundleFolder(setting: setting, environment: environment, executableFolder: executableFolder ?? dir.path);

  test('the setting wins over the environment and the executable folder', () {
    final setting = folder('setting').path;
    final env = folder('env').path;
    folder('harness');
    expect(bundle(setting: setting, environment: {'RUNMYAI_HARNESS_BUNDLE': env}), setting);
  });

  test('a setting whose folder is not there falls through to the environment, then the executable folder', () {
    final env = folder('env').path;
    folder('harness');
    expect(bundle(setting: '${dir.path}/missing', environment: {'RUNMYAI_HARNESS_BUNDLE': env}), env);
    expect(bundle(setting: '${dir.path}/missing'), '${dir.path}${Platform.pathSeparator}harness');
  });

  test('the environment wins over the executable folder; empty values are skipped', () {
    final env = folder('env').path;
    final besideExe = folder('harness').path;
    expect(bundle(environment: {'RUNMYAI_HARNESS_BUNDLE': env}), env);
    expect(bundle(setting: '', environment: {'RUNMYAI_HARNESS_BUNDLE': ''}), besideExe);
  });

  test('none of them there: no bundle', () {
    expect(bundle(setting: '${dir.path}/missing', environment: {'RUNMYAI_HARNESS_BUNDLE': '${dir.path}/also-missing'}), isNull);
    expect(harnessBundleFolder(environment: const {}, executableFolder: dir.path), isNull);
  });

  test('the terminal helper shipped in the bundle is used; without it, the runtime folder\'s', () {
    final harness = folder('app/harness'), runtime = folder('data/runtime');
    expect(termHelperPath(harness.path, runtime.path), '${runtime.path}/term-helper');
    expect(termHelperPath(null, runtime.path), '${runtime.path}/term-helper');
    File('${harness.path}/term-helper').writeAsStringSync('');
    expect(termHelperPath(harness.path, runtime.path), '${harness.path}/term-helper');
  });

  test('with no bundle the manager reports the error and starts nothing', () async {
    final manager = startHarnessSetup(
      Storage(Directory('${dir.path}/data')),
      environment: const {},
      executableFolder: dir.path,
      exists: (_) => false,
    );
    addTearDown(manager.dispose);
    expect(manager.state.phase, HarnessPhase.error);
    expect(manager.state.message, contains('could not be started'));
    expect(manager.running, isFalse);
  });

  test('tools gone from a finished setup are told as missing, and nothing is downloaded before the user asks', () async {
    final bundle = folder('harness');
    final storage = Storage(folder('data'))..writeFirstRun(const {'setupDone': true});
    final manager = startHarnessSetup(storage, environment: {'RUNMYAI_HARNESS_BUNDLE': bundle.path}, executableFolder: dir.path);
    addTearDown(manager.dispose);
    for (var i = 0; i < 100 && !manager.setup.value.looked; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(manager.setup.value.tools.phase, PartPhase.missing);
    expect(manager.setup.value.python.phase, PartPhase.waiting);
    expect(manager.running, isFalse);
  });

  test('a build whose Python and its archive are both gone is not whole: it is downloaded again', () {
    final paths = RuntimePaths(folder('runtime').path, 'linux');
    void put(String path) => File(path)..createSync(recursive: true);
    [paths.node, paths.uv, paths.ripgrep].forEach(put);
    expect(paths.runnable, isTrue);
    expect(paths.buildWhole, isFalse);
    put(paths.pythonArchive);
    expect(paths.buildWhole, isTrue);
  });
}
