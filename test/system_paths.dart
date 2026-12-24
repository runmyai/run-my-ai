import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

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
