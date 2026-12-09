import 'dart:async';
import 'dart:io';

import 'package:runmyai/cli/client.dart';

Future<void> main(List<String> args) async {
  final code = await runZonedGuarded(() => runCli(args), (error, stack) {
    // Output read by a program that stopped reading (`runmyai models | head -1`): end quietly, as other tools do.
    if (error is FileSystemException && error.osError?.errorCode == 32) exit(0);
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
