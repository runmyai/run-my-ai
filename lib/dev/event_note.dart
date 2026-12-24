import 'dart:io';

// No Flutter imports: the command-line program reaches files that call this.

/// Whether the test-copy event log is on (RUNMYAI_EVENT_LOG=1; never set by a release).
final bool eventLogOn = Platform.environment['RUNMYAI_EVENT_LOG'] == '1';

/// One line of the test-copy event log on stderr, with the time to the millisecond.
void eventNote(String what) {
  if (!eventLogOn) return;
  final t = DateTime.now();
  String two(int n) => n.toString().padLeft(2, '0');
  stderr.writeln('EVENT ${two(t.hour)}:${two(t.minute)}:${two(t.second)}.${t.millisecond.toString().padLeft(3, '0')} $what');
}
