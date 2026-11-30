import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// How long a helper program (a clipboard reader, an image converter) may run.
const toolTimeLimit = Duration(seconds: 20);

/// What a helper program gave back: its exit code and its output (bytes).
typedef ToolResult = ({int exitCode, Uint8List stdout});

/// Runs [command] with [args] (passed as they are, never through a shell), stopping it after [limit]. Null when the
/// program is not installed; a [FormatException] with a clear message when it does not finish in time.
Future<ToolResult?> runTool(
  String command,
  List<String> args, {
  Map<String, String>? environment,
  Duration limit = toolTimeLimit,
}) async {
  final Process process;
  try {
    process = await Process.start(command, args, environment: environment);
  } on ProcessException {
    return null;
  }
  final out = BytesBuilder(copy: false);
  final reading = process.stdout.forEach(out.add);
  unawaited(process.stderr.drain<void>());
  try {
    final code = await process.exitCode.timeout(limit);
    await reading;
    return (exitCode: code, stdout: out.takeBytes());
  } on TimeoutException {
    process.kill();
    throw FormatException('$command did not finish within ${limit.inSeconds} s and was stopped.');
  }
}

/// [result]'s output as text, when the program succeeded.
String? toolText(ToolResult? result) =>
    result == null || result.exitCode != 0 ? null : const Utf8Decoder(allowMalformed: true).convert(result.stdout);
