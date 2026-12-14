// Background jobs state: rows from the harness's get_jobs + live job_*
// events, spool-tail output per job, pending notices per chat, and the
// Terminal tab's data side. The helper process owns the jobs; this is the
// app's mirror of them for the Background tasks panel, the sidebar marks
// and the "Let the model continue" bar.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../harness/harness_process.dart';
import 'chats.dart';
import 'providers.dart';

/// A sidebar mark for a chat: a job is running there, or finished jobs are
/// waiting unreported there.
enum JobMark { none, running, pending }

class JobRow {
  const JobRow({
    required this.jobId,
    required this.kind,
    required this.command,
    required this.sessionId,
    required this.state,
    required this.startedAt,
    this.durationMs,
    this.exitCode,
    this.signal,
    this.spoolPath = '',
    this.newestLine,
    this.waiting = false,
  });

  final String jobId;
  final String kind;
  final String command;
  final String sessionId;

  /// "running" or "exited".
  final String state;
  final int startedAt;
  final int? durationMs;
  final int? exitCode;
  final String? signal;
  final String spoolPath;
  final String? newestLine;
  final bool waiting;

  bool get running => state == 'running';

  JobRow copyWith({String? state, int? exitCode, String? signal, String? newestLine, bool? waiting}) => JobRow(
    jobId: jobId,
    kind: kind,
    command: command,
    sessionId: sessionId,
    state: state ?? this.state,
    startedAt: startedAt,
    durationMs: durationMs,
    exitCode: exitCode ?? this.exitCode,
    signal: signal ?? this.signal,
    spoolPath: spoolPath,
    newestLine: newestLine ?? this.newestLine,
    waiting: waiting ?? this.waiting,
  );

  static JobRow? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final jobId = raw['jobId'] as String?;
    if (jobId == null) return null;
    return JobRow(
      jobId: jobId,
      kind: raw['kind'] as String? ?? 'command',
      command: raw['command'] as String? ?? '',
      sessionId: raw['sessionId'] as String? ?? '',
      state: raw['state'] as String? ?? 'running',
      startedAt: (raw['startedAt'] as num?)?.toInt() ?? 0,
      durationMs: (raw['durationMs'] as num?)?.toInt(),
      exitCode: (raw['exitCode'] as num?)?.toInt(),
      signal: raw['signal'] as String?,
      spoolPath: raw['spoolPath'] as String? ?? '',
      newestLine: raw['newestLine'] as String?,
    );
  }
}

class JobNotice {
  const JobNotice({required this.noticeId, required this.kind, required this.text, this.jobId, required this.createdAt});

  final String noticeId;
  final String kind;
  final String text;
  final String? jobId;
  final int createdAt;

  static JobNotice? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final id = raw['noticeId'] as String?;
    final text = raw['text'] as String?;
    if (id == null || text == null) return null;
    return JobNotice(
      noticeId: id,
      kind: raw['kind'] as String? ?? '',
      text: text,
      jobId: raw['jobId'] as String?,
      createdAt: (raw['createdAt'] as num?)?.toInt() ?? 0,
    );
  }
}

class JobsState {
  const JobsState({
    this.jobs = const {},
    this.noticesBySession = const {},
    this.selectedJobId,
    this.outputByJob = const {},
    this.terminalJobId,
    this.terminalSpoolPath,
    this.terminalTail = '',
  });

  final Map<String, JobRow> jobs;
  final Map<String, List<JobNotice>> noticesBySession;
  final String? selectedJobId;
  final Map<String, String> outputByJob;
  final String? terminalJobId;
  final String? terminalSpoolPath;
  final String terminalTail;

  /// Rows in display order: running first (oldest first), then finished.
  List<JobRow> get rows {
    final all = jobs.values.toList()..sort((a, b) => a.startedAt.compareTo(b.startedAt));
    return [...all.where((j) => j.running), ...all.where((j) => !j.running).toList().reversed];
  }

  int pendingCountFor(String sessionId) => noticesBySession[sessionId]?.length ?? 0;

  JobMark markFor(String sessionId) {
    if (pendingCountFor(sessionId) > 0) return JobMark.pending;
    if (jobs.values.any((j) => j.sessionId == sessionId && j.running)) return JobMark.running;
    return JobMark.none;
  }

  String outputFor(String jobId) => outputByJob[jobId] ?? '';

  JobsState copyWith({
    Map<String, JobRow>? jobs,
    Map<String, List<JobNotice>>? noticesBySession,
    String? selectedJobId,
    Map<String, String>? outputByJob,
    String? terminalJobId,
    String? terminalSpoolPath,
    String? terminalTail,
  }) => JobsState(
    jobs: jobs ?? this.jobs,
    noticesBySession: noticesBySession ?? this.noticesBySession,
    selectedJobId: selectedJobId ?? this.selectedJobId,
    outputByJob: outputByJob ?? this.outputByJob,
    terminalJobId: terminalJobId ?? this.terminalJobId,
    terminalSpoolPath: terminalSpoolPath ?? this.terminalSpoolPath,
    terminalTail: terminalTail ?? this.terminalTail,
  );
}

final _ansiRe = RegExp(r'\x1b\[[0-9;?]*[ -/]*[@-~]|\x1b\][^\x07]*(\x07|\x1b\\)|\x1b[@-Z\\-_]');

/// Terminal bytes → plain display text (the panel has no VT widget yet;
/// the raw spool file itself is untouched).
String stripAnsi(String text) => text.replaceAll(_ansiRe, '');

class JobsNotifier extends Notifier<JobsState> {
  HarnessManager? _manager;
  StreamSubscription<String>? _sub;
  Timer? _pollTimer;
  final _pending = <String, Completer<Map<String, Object?>?>>{};
  var _seq = 0;

  @override
  JobsState build() {
    final manager = ref.read(harnessManagerProvider);
    _manager = manager;
    if (manager != null) {
      _sub = manager.stdoutLines.listen(_onLine);
      ref.onDispose(() {
        _sub?.cancel();
        _pollTimer?.cancel();
      });
      ref.listen(chatsProvider.select((s) => s.openId), (_, next) {
        if (next != null) unawaited(fetchNotices(next));
      });
      unawaited(refresh());
    }
    return const JobsState();
  }

  Future<Map<String, Object?>?> _request(String type, [Map<String, Object?> fields = const {}]) async {
    final manager = _manager;
    if (manager == null) return null;
    final id = 'jobs-${++_seq}';
    final completer = Completer<Map<String, Object?>?>();
    _pending[id] = completer;
    manager.send({'id': id, 'type': type, ...fields});
    try {
      return await completer.future.timeout(const Duration(seconds: 5), onTimeout: () => null);
    } finally {
      _pending.remove(id);
    }
  }

  void _send(String type, [Map<String, Object?> fields = const {}]) {
    final manager = _manager;
    if (manager == null) return;
    manager.send({'id': 'jobs-${++_seq}', 'type': type, ...fields});
  }

  void _onLine(String line) {
    Object? decoded;
    try {
      decoded = jsonDecode(line);
    } catch (_) {
      return;
    }
    if (decoded is! Map) return;
    final type = decoded['type'] as String?;
    if (type == 'response') {
      final id = decoded['id'] as String?;
      final pending = id == null ? null : _pending.remove(id);
      pending?.complete(decoded.cast<String, Object?>());
      return;
    }
    final jobId = decoded['jobId'] as String?;
    if (jobId == null) return;
    switch (type) {
      case 'job_started':
        final row = JobRow(
          jobId: jobId,
          kind: decoded['kind'] as String? ?? 'command',
          command: decoded['command'] as String? ?? '',
          sessionId: decoded['sessionId'] as String? ?? '',
          state: 'running',
          startedAt: DateTime.now().millisecondsSinceEpoch,
        );
        state = state.copyWith(jobs: {...state.jobs, jobId: row});
      case 'job_updated':
        final row = state.jobs[jobId];
        if (row != null) {
          state = state.copyWith(jobs: {...state.jobs, jobId: row.copyWith(newestLine: decoded['newestLine'] as String?)});
        }
      case 'job_finished':
        final row = state.jobs[jobId];
        if (row != null) {
          state = state.copyWith(
            jobs: {
              ...state.jobs,
              jobId: row.copyWith(
                state: 'exited',
                exitCode: (decoded['exitCode'] as num?)?.toInt(),
                signal: decoded['signal'] as String?,
              ),
            },
          );
          unawaited(fetchNotices(row.sessionId));
        }
      case 'job_stopped':
        final row = state.jobs[jobId];
        if (row != null && row.running) {
          state = state.copyWith(jobs: {...state.jobs, jobId: row.copyWith(state: 'exited')});
        }
      case 'job_waiting_input':
      case 'job_password_wait':
        final row = state.jobs[jobId];
        if (row != null) {
          state = state.copyWith(jobs: {...state.jobs, jobId: row.copyWith(waiting: true)});
        }
    }
  }

  /// Re-read every job from the harness (the authoritative list).
  Future<void> refresh() async {
    final reply = await _request('get_jobs');
    if (reply == null || reply['success'] != true) return;
    final data = reply['data'] as Map?;
    final jobs = (data?['jobs'] as List?) ?? const [];
    final rows = <String, JobRow>{};
    for (final raw in jobs) {
      final row = JobRow.fromJson(raw);
      if (row != null) rows[row.jobId] = row;
    }
    state = state.copyWith(jobs: rows);
  }

  Future<void> fetchNotices(String sessionId) async {
    final reply = await _request('get_job_notices', {'sessionId': sessionId});
    if (reply == null || reply['success'] != true) return;
    final data = reply['data'] as Map?;
    final raw = (data?['notices'] as List?) ?? const [];
    final notices = [for (final n in raw) ?JobNotice.fromJson(n)];
    state = state.copyWith(noticesBySession: {...state.noticesBySession, sessionId: notices});
  }

  Future<void> deliverNotices(String sessionId) async {
    final reply = await _request('deliver_notices', {'sessionId': sessionId});
    if (reply == null || reply['success'] != true) return;
    state = state.copyWith(noticesBySession: {...state.noticesBySession, sessionId: const []});
  }

  Future<void> stopJob(String jobId) async {
    await _request('stop_job', {'jobId': jobId});
  }

  Future<void> selectJob(String jobId) async {
    state = state.copyWith(selectedJobId: jobId);
    await loadTail(jobId);
  }

  /// (Re)read a job's spool tail into state (ANSI-stripped for display).
  Future<void> loadTail(String jobId) async {
    final path = state.jobs[jobId]?.spoolPath ?? '';
    if (path.isEmpty) return;
    final text = await _readTail(path);
    state = state.copyWith(outputByJob: {...state.outputByJob, jobId: text});
  }

  // -- terminal (data side; no VT widget yet) --------------------------------

  Future<void> openTerminal() async {
    if (state.terminalJobId != null) return;
    final reply = await _request('terminal_open');
    if (reply == null || reply['success'] != true) return;
    final data = reply['data'] as Map?;
    state = state.copyWith(
      terminalJobId: data?['jobId'] as String?,
      terminalSpoolPath: data?['spoolPath'] as String?,
    );
    await loadTerminalTail();
  }

  Future<void> loadTerminalTail() async {
    final path = state.terminalSpoolPath;
    if (path == null || path.isEmpty) return;
    state = state.copyWith(terminalTail: await _readTail(path));
  }

  Future<void> writeTerminal(String line) async {
    _send('terminal_write', {'dataB64': base64Encode(utf8.encode('$line\n'))});
  }

  void resizeTerminal(int cols, int rows) {
    _send('terminal_resize', {'cols': cols, 'rows': rows});
  }

  // -- polling (panel open) ----------------------------------------------------

  void startPolling() {
    _pollTimer?.cancel();
    _pollTimer = Timer.periodic(const Duration(milliseconds: 500), (_) {
      final selected = state.selectedJobId;
      if (selected != null) unawaited(loadTail(selected));
      if (state.terminalJobId != null) unawaited(loadTerminalTail());
    });
  }

  void stopPolling() {
    _pollTimer?.cancel();
    _pollTimer = null;
  }

  Future<String> _readTail(String path) async {
    try {
      final file = File(path);
      if (!file.existsSync()) return '';
      final bytes = await file.readAsBytes();
      final start = bytes.length > 65536 ? bytes.length - 65536 : 0;
      return stripAnsi(utf8.decode(bytes.sublist(start), allowMalformed: true));
    } catch (_) {
      return '';
    }
  }
}

final jobsProvider = NotifierProvider<JobsNotifier, JobsState>(JobsNotifier.new);
