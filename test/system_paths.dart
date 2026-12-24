import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:runmyai/harness/term_helper.dart' show termHelperAddress;

/// The same path as [expected] (or the same list of paths): Windows takes both kinds of slash, and paths the app puts
/// together there mix them.
Matcher samePath(Object expected) => _SamePath(expected);

class _SamePath extends Matcher {
  _SamePath(this.expected);
  final Object expected;

  static Object? _plain(Object? value) => switch (value) {
    final String s => Platform.isWindows ? s.replaceAll(r'\', '/') : s,
    final Iterable<Object?> all => [for (final one in all) _plain(one)],
    _ => value,
  };

  @override
  bool matches(Object? item, Map<Object?, Object?> matchState) =>
      equals(_plain(expected)).matches(_plain(item), matchState);

  @override
  Description describe(Description description) => description.add('the same path as ').addDescriptionOf(expected);
}

/// Starts /bin/sh, which the tests' stand-in programs are written for; on Windows the one that comes with Git.
Future<Process> startSh(List<String> args, {Map<String, String>? environment, String? workingDirectory}) {
  if (!Platform.isWindows) {
    return Process.start('/bin/sh', args, environment: environment, workingDirectory: workingDirectory);
  }
  final programs = '${Platform.environment['ProgramFiles']}\\Git\\usr\\bin';
  return Process.start(
    '$programs\\sh.exe',
    args,
    environment: {...?environment, 'PATH': '$programs;${environment?['PATH'] ?? Platform.environment['PATH']}'},
    workingDirectory: workingDirectory,
  );
}

/// The name Python starts under (on Windows `python3` can be the Store's empty stand-in).
final pythonProgram = Platform.isWindows ? 'python' : 'python3';

/// The terminal helper as `cargo build` leaves it.
final termHelperBin = File('native/term-helper/target/debug/term-helper${Platform.isWindows ? '.exe' : ''}').absolute;

/// Starts the real terminal helper for [agentDir]; returns once it can be reached.
Future<Process> startTermHelper(String agentDir, {Map<String, String>? environment}) async {
  final socket = File('$agentDir/term-helper.sock');
  if (!Platform.isWindows && FileSystemEntity.typeSync(socket.path) != FileSystemEntityType.notFound) socket.deleteSync();
  final helper = await Process.start(termHelperBin.path, ['--agent-dir', agentDir, '--socket', termHelperAddress(agentDir)],
      environment: environment);
  // (a named pipe on Windows: it is there right after the start)
  for (final clock = Stopwatch()..start(); !Platform.isWindows && !socket.existsSync();) {
    if (clock.elapsed > const Duration(seconds: 10)) fail('helper socket never appeared');
    await Future<void>.delayed(const Duration(milliseconds: 25));
  }
  await Future<void>.delayed(const Duration(milliseconds: 600));
  return helper;
}

/// Puts the stand-in engine [script] into [folder] as its engine program. On Windows that must be a real program: the
/// little starter that pip gives Python's own commands.
void installEngineScript(String script, Directory folder) {
  if (!Platform.isWindows) {
    File(script).copySync('${folder.path}/llama-server');
    Process.runSync('chmod', ['+x', '${folder.path}/llama-server']);
    return;
  }
  const make = '''
import io, os, sys, zipfile, pip._vendor.distlib as d
z = io.BytesIO()
with zipfile.ZipFile(z, "w") as f: f.write(sys.argv[1], "__main__.py")
start = open(os.path.join(os.path.dirname(d.__file__), "t64.exe"), "rb").read()
open(sys.argv[2], "wb").write(start + ('#!"' + sys.executable + '"\\n').encode() + z.getvalue())
''';
  final made = Process.runSync(pythonProgram, ['-c', make, script, '${folder.path}/llama-server.exe']);
  if (made.exitCode != 0) fail('${made.stderr}');
}

/// Deletes a test's folder; Windows lets go of it a moment after the last program in it has ended.
Future<void> deleteTestFolder(Directory folder) async {
  for (var tries = 0; ; tries++) {
    try {
      return folder.deleteSync(recursive: true);
    } on FileSystemException {
      if (!Platform.isWindows || tries == 50) rethrow;
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
  }
}
