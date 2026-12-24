import 'dart:async';
import 'dart:io';

import 'package:runmyai/cli/client.dart';

Future<void> main(List<String> args) async {
  final code = await runZonedGuarded(() => runCli(args), (error, stack) {
    // Output read by a program that stopped reading (`runmyai models | head -1`): end quietly, as other tools do.
    // (a closed pipe: 32, on Windows 109 or 232)
    if (error is FileSystemException && const {32, 109, 232}.contains(error.osError?.errorCode)) exit(0);
    stderr.writeln('Something went wrong: $error');
    exit(1);
  });
  try {
    await stdout.flush();
  } on Object {
    // nobody reads it any more
  }
  exit(code ?? 1);
}
