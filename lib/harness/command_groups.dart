import 'dart:convert';
import 'dart:io';

/// One detached command group the harness recorded (`command-groups.json` in
/// its agent folder): the group's pid (its leader) and the process start time
/// from /proc at spawn, so a reused pid is never killed by mistake.
typedef CommandGroupRecord = ({int pid, int startTime});

/// The record file inside the harness's agent folder.
File commandGroupsFile(String agentDir) =>
    File('$agentDir${Platform.pathSeparator}command-groups.json');

/// The recorded command groups in [text]: the append-only record folded in
/// order (an add line sets its pid's entry, a null startTime removes it;
/// junk lines are skipped). A legacy whole-file JSON array line folds the
/// same way. A missing or damaged file reads as none.
List<CommandGroupRecord> parseCommandGroups(String text) {
  final byPid = <int, CommandGroupRecord>{};
  void apply(Object? e) {
    if (e is! Map || e['pid'] is! int) return;
    final pid = e['pid'] as int;
    final startTime = e['startTime'];
    if (startTime == null) {
      byPid.remove(pid);
    } else if (startTime is int) {
      byPid[pid] = (pid: pid, startTime: startTime);
    }
  }

  for (final line in text.split('\n')) {
    final trimmed = line.trim();
    if (trimmed.isEmpty) continue;
    Object? json;
    try {
      json = jsonDecode(trimmed);
    } on FormatException {
      continue;
    }
    if (json is List) {
      for (final e in json) {
        apply(e);
      }
    } else {
      apply(json);
    }
  }
  return byPid.values.toList();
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
/// start time match, so a reused pid is never touched), then removes only
/// the entries it handled from the record (appending remove lines — entries
/// recorded meanwhile by a starting harness stay). Returns how many groups
/// were ended. This is the cleanup for
/// commands the harness started detached (its bash tool, MCP stdio servers):
/// they survive a harness crash in their own groups, and the app ends them
/// when the harness exits for any reason and again at startup for leftovers
/// from an app crash. On Windows the Job Object already ends the harness's
/// whole tree (Pi does not detach commands there), so this is a no-op.
Future<int> cleanupRecordedCommandGroups(
  String agentDir, {
  GroupKillRunner run = _defaultKill,
  int? Function(int pid)? startTimeOf,
  Duration termGrace = const Duration(milliseconds: 500),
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
  final handled = <int>[];
  final targets = <CommandGroupRecord>[];
  for (final r in records) {
    if (same(r.pid) != r.startTime) {
      handled.add(r.pid); // gone, or a reused pid: stale entry, drop it from the record
    } else {
      targets.add(r);
    }
  }
  // Polite first: TERM lets a command finish cleanly (e.g. git removes its
  // lock file). Only survivors of the grace get KILL.
  for (final r in targets) {
    try {
      // (`--`: without it the kill of Ubuntu 22.04 and Debian 11 ends our own group instead)
      await run('/bin/kill', ['-TERM', '--', '-${r.pid}']);
    } on ProcessException {
      // The kill itself failed to run; the KILL phase below still tries.
    }
  }
  final deadline = DateTime.now().add(termGrace);
  final survivors = <CommandGroupRecord>[];
  for (final r in targets) {
    var gone = same(r.pid) != r.startTime;
    while (!gone && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 25));
      gone = same(r.pid) != r.startTime;
    }
    if (gone) {
      ended++;
      handled.add(r.pid);
    } else {
      survivors.add(r);
    }
  }
  for (final r in survivors) {
    try {
      final result = await run('/bin/kill', ['-KILL', '--', '-${r.pid}']);
      if (result.exitCode == 0) {
        ended++;
        handled.add(r.pid);
      }
    } on ProcessException {
      // Leave the entry for the next cleanup.
    }
  }
  if (handled.isNotEmpty) {
    try {
      // A legacy/damaged file may not end with a newline; never glue lines.
      var prefix = '';
      final existing = file.readAsStringSync();
      if (existing.isNotEmpty && !existing.endsWith('\n')) prefix = '\n';
      file.writeAsStringSync(
        '$prefix${[for (final pid in handled) '${jsonEncode({'pid': pid, 'startTime': null})}\n'].join()}',
        mode: FileMode.append,
      );
    } on FileSystemException {
      // The record is a courtesy; a failed append leaves entries for next time.
    }
  }
  return ended;
}
