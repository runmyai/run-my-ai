import 'dart:convert';
import 'dart:io';

/// One detached command group the harness recorded (`command-groups.json` in
/// its agent folder): the group's pid (its leader) and the process start time
/// from /proc at spawn, so a reused pid is never killed by mistake.
typedef CommandGroupRecord = ({int pid, int startTime});

/// The record file inside the harness's agent folder.
File commandGroupsFile(String agentDir) =>
    File('$agentDir${Platform.pathSeparator}command-groups.json');

/// The recorded command groups in [file]; a missing or damaged file reads as none.
List<CommandGroupRecord> parseCommandGroups(String text) {
  try {
    final json = jsonDecode(text);
    if (json is! List) return const [];
    return [
      for (final e in json)
        if (e is Map && e['pid'] is int && e['startTime'] is int)
          (pid: e['pid'] as int, startTime: e['startTime'] as int),
    ];
  } on FormatException {
    return const [];
  }
}

/// The start time (jiffies, field 22 of the pid's /proc/stat) of [pid]; null when
/// it cannot be read (gone, or not Linux).
int? readProcessStartTime(int pid, {String procRoot = '/proc'}) {
  if (!Platform.isLinux) return null;
  try {
    final stat = File('$procRoot/$pid/stat').readAsStringSync();
    final close = stat.lastIndexOf(')');
    if (close < 0) return null;
    final rest = stat.substring(close + 2).split(' ');
    // rest[0] is field 3 (state); field 22 (starttime) is rest[19].
    return int.tryParse(rest[19]);
  } on FileSystemException {
    return null;
  }
}

/// Whether [pid] still is the process recorded with [startTime].
bool isSameProcess(int pid, int startTime, {String procRoot = '/proc'}) =>
    readProcessStartTime(pid, procRoot: procRoot) == startTime;

/// Runs a program for the group kills below (tests give their own).
typedef GroupKillRunner = Future<ProcessResult> Function(String program, List<String> args);

Future<ProcessResult> _defaultKill(String program, List<String> args) => Process.run(program, args);

/// Ends every recorded command group that is still the same process (pid +
/// start time match, so a reused pid is never touched), then clears the
/// record. Returns how many groups were ended. This is the cleanup for
/// commands the harness started detached (its bash tool, MCP stdio servers):
/// they survive a harness crash in their own groups, and the app ends them
/// when the harness exits for any reason and again at startup for leftovers
/// from an app crash. On Windows the Job Object already ends the harness's
/// whole tree (Pi does not detach commands there), so this is a no-op.
Future<int> cleanupRecordedCommandGroups(
  String agentDir, {
  GroupKillRunner run = _defaultKill,
  int? Function(int pid)? startTimeOf,
  bool force = true,
}) async {
  if (Platform.isWindows) return 0;
  final file = commandGroupsFile(agentDir);
  final List<CommandGroupRecord> records;
  try {
    if (!file.existsSync()) return 0;
    records = parseCommandGroups(file.readAsStringSync());
  } on FileSystemException {
    return 0;
  }
  final same = startTimeOf ?? readProcessStartTime;
  var ended = 0;
  for (final r in records) {
    if (same(r.pid) != r.startTime) continue; // gone, or a reused pid: not ours anymore
    try {
      final result = await run('/bin/kill', [force ? '-KILL' : '-TERM', '-${r.pid}']);
      if (result.exitCode == 0) ended++;
    } on ProcessException {
      // Already gone.
    }
  }
  try {
    file.deleteSync();
  } on FileSystemException {
    // Already gone.
  }
  return ended;
}
