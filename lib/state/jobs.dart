// Background jobs state: rows from the harness's get_jobs + live job_*
// events (over HarnessChatClient — the one RPC path), per-chat pending
// notices, spool-tail output per job, and per-chat terminal state. The
// helper process owns the jobs; this is the app's mirror of them for the
// Background tasks panel, the sidebar marks and the notices bar.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/models.dart';
import '../harness/harness_chat_client.dart';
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
    this.backgrounded = false,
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

  /// True only once the job carried on past its wait: quick foreground
  /// commands are normal results, not background tasks, and never show.
  final bool backgrounded;

  bool get running => state == 'running';

  JobRow copyWith({
    String? state,
    int? exitCode,
    String? signal,
    String? spoolPath,
    int? startedAt,
    String? newestLine,
    bool? waiting,
    bool? backgrounded,
  }) => JobRow(
    jobId: jobId,
    kind: kind,
    command: command,
    sessionId: sessionId,
    state: state ?? this.state,
    startedAt: startedAt ?? this.startedAt,
    durationMs: durationMs,
    exitCode: exitCode ?? this.exitCode,
    signal: signal ?? this.signal,
    spoolPath: spoolPath ?? this.spoolPath,
    newestLine: newestLine ?? this.newestLine,
    waiting: waiting ?? this.waiting,
    backgrounded: backgrounded ?? this.backgrounded,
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
      backgrounded: raw['backgrounded'] == true,
      waiting: raw['waiting'] == true,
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

/// One chat's terminal PTY (opened on its first show in the Terminal tab).
class TerminalState {
  const TerminalState({required this.jobId, required this.spoolPath, this.tail = ''});

  final String jobId;
  final String spoolPath;
  final String tail;

  TerminalState copyWith({String? tail}) =>
      TerminalState(jobId: jobId, spoolPath: spoolPath, tail: tail ?? this.tail);
}

class JobsState {
  const JobsState({
    this.jobs = const {},
    this.noticesBySession = const {},
    this.selectedJobId,
    this.outputByJob = const {},
    this.terminals = const {},
  });

  final Map<String, JobRow> jobs;
  final Map<String, List<JobNotice>> noticesBySession;
  final String? selectedJobId;
  final Map<String, String> outputByJob;

  /// Terminal PTYs by chat (session) id: each chat opened in the Terminal
  /// tab keeps its own shell, independent of the harness's current session.
  final Map<String, TerminalState> terminals;

  /// Rows in display order: running first (oldest first), then finished.
  /// Only backgrounded jobs appear: a command that finished inside its
  /// wait is a normal result, not a background task.
  List<JobRow> get rows {
    final all = jobs.values.where((j) => j.backgrounded).toList()..sort((a, b) => a.startedAt.compareTo(b.startedAt));
    return [...all.where((j) => j.running), ...all.where((j) => !j.running).toList().reversed];
  }

  int pendingCountFor(String sessionId) => noticesBySession[sessionId]?.length ?? 0;

  JobMark markFor(String sessionId) {
    if (pendingCountFor(sessionId) > 0) return JobMark.pending;
    if (jobs.values.any((j) => j.sessionId == sessionId && j.running && j.backgrounded)) return JobMark.running;
    return JobMark.none;
  }

  String outputFor(String jobId) => outputByJob[jobId] ?? '';

  TerminalState? terminalFor(String sessionId) => terminals[sessionId];

  JobsState copyWith({
    Map<String, JobRow>? jobs,
    Map<String, List<JobNotice>>? noticesBySession,
    String? selectedJobId,
    Map<String, String>? outputByJob,
    Map<String, TerminalState>? terminals,
  }) => JobsState(
    jobs: jobs ?? this.jobs,
    noticesBySession: noticesBySession ?? this.noticesBySession,
    selectedJobId: selectedJobId ?? this.selectedJobId,
    outputByJob: outputByJob ?? this.outputByJob,
    terminals: terminals ?? this.terminals,
  );
}

final _ansiRe = RegExp(r'\x1b\[[0-9;?]*[ -/]*[@-~]|\x1b\][^\x07]*(\x07|\x1b\\)|\x1b[@-Z\\-_]');

/// Terminal bytes → plain display text (the panel has no VT widget yet;
/// the raw spool file itself is untouched).
String stripAnsi(String text) => text.replaceAll(_ansiRe, '');

/// Reads only the last [maxBytes] of [path] (seek, do not slurp the whole
/// spool): returns the ANSI-stripped text and how many bytes were read.
Future<({String text, int bytesRead})> readTailText(String path, {int maxBytes = 65536}) async {
  try {
    final raf = await File(path).open(mode: FileMode.read);
    try {
      final len = await raf.length();
      final start = len > maxBytes ? len - maxBytes : 0;
      if (start > 0) await raf.setPosition(start);
      final bytes = await raf.read(len - start);
      return (text: stripAnsi(utf8.decode(bytes, allowMalformed: true)), bytesRead: bytes.length);
    } finally {
      await raf.close();
    }
  } catch (_) {
    return (text: '', bytesRead: 0);
  }
}

class JobsNotifier extends Notifier<JobsState> {
  HarnessChatClient? _client;
  StreamSubscription<Map<String, Object?>>? _sub;
  Timer? _pollTimer;

  @override
  JobsState build() {
    final client = ref.read(harnessChatClientProvider);
    _client = client;
    if (client != null) {
      _sub = client.events.listen(_onEvent);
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
    final client = _client;
    if (client == null) return null;
    try {
      return await client.request(type, fields);
    } on HarnessCommandException {
      return null;
    }
  }

  void _send(String type, [Map<String, Object?> fields = const {}]) {
    final client = _client;
    if (client == null) return;
    try {
      unawaited(client.request(type, fields).catchError((Object _) => <String, Object?>{}));
    } catch (_) {
      // Not running: nothing to send to.
    }
  }

  static Map<String, Object?> _dataOf(Map<String, Object?>? reply) {
    if (reply == null) return const {};
    return reply['data'] is Map ? (reply['data'] as Map).cast<String, Object?>() : const {};
  }

  void _onEvent(Map<String, Object?> msg) {
    final type = msg['type'] as String?;
    if (type == 'response') return; // request() owns its responses
    final jobId = msg['jobId'] as String?;
    if (jobId == null) return;
    switch (type) {
      case 'job_started':
        final existing = state.jobs[jobId];
        final row = JobRow(
          jobId: jobId,
          kind: msg['kind'] as String? ?? existing?.kind ?? 'command',
          command: msg['command'] as String? ?? existing?.command ?? '',
          sessionId: msg['sessionId'] as String? ?? existing?.sessionId ?? '',
          state: 'running',
          startedAt: (msg['startedAt'] as num?)?.toInt() ?? existing?.startedAt ?? DateTime.now().millisecondsSinceEpoch,
          spoolPath: msg['spoolPath'] as String? ?? existing?.spoolPath ?? '',
          newestLine: existing?.newestLine,
          backgrounded: msg['backgrounded'] == true,
        );
        state = state.copyWith(jobs: {...state.jobs, jobId: row});
      case 'job_backgrounded':
        final row = state.jobs[jobId];
        if (row != null) {
          state = state.copyWith(jobs: {...state.jobs, jobId: row.copyWith(backgrounded: true)});
        }
      case 'job_updated':
        final row = state.jobs[jobId];
        if (row != null) {
          state = state.copyWith(jobs: {...state.jobs, jobId: row.copyWith(newestLine: msg['newestLine'] as String?)});
        }
      case 'job_finished':
        final row = state.jobs[jobId];
        if (row != null) {
          state = state.copyWith(
            jobs: {
              ...state.jobs,
              jobId: row.copyWith(
                state: 'exited',
                exitCode: (msg['exitCode'] as num?)?.toInt(),
                signal: msg['signal'] as String?,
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
    if (reply == null) return;
    final jobs = (_dataOf(reply)['jobs'] as List?) ?? const [];
    final rows = <String, JobRow>{};
    for (final raw in jobs) {
      final row = JobRow.fromJson(raw);
      if (row != null) rows[row.jobId] = row;
    }
    state = state.copyWith(jobs: rows);
  }

  Future<void> fetchNotices(String sessionId) async {
    final reply = await _request('get_job_notices', {'sessionId': sessionId});
    if (reply == null) return;
    final raw = (_dataOf(reply)['notices'] as List?) ?? const [];
    final notices = [for (final n in raw) ?JobNotice.fromJson(n)];
    state = state.copyWith(noticesBySession: {...state.noticesBySession, sessionId: notices});
  }

  Future<void> deliverNotices(String sessionId) async {
    final reply = await _request('deliver_notices', {'sessionId': sessionId});
    if (reply == null) return;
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
    final tail = await readTailText(path);
    state = state.copyWith(outputByJob: {...state.outputByJob, jobId: tail.text});
  }

  // -- terminal (per chat; data side, no VT widget yet) ------------------------

  /// The chat's folder layout (as the converter lays it out): Chat chats in
  /// their own folder, Code chats under `Projects/Default/<id>`.
  ({String cwd, String spoolPath})? terminalPathsFor(String sessionId) {
    try {
      final info = ref.read(chatsProvider).byId(sessionId);
      if (info == null) return null;
      final chats = ref.read(foldersProvider).chats;
      String join(String a, String b) => '$a${Platform.pathSeparator}$b';
      if (info.kind == ChatKind.chat) {
        final folder = join(join(chats, 'Chat'), info.id);
        return (cwd: join(folder, 'files'), spoolPath: join(join(folder, 'jobs'), 'terminal.out'));
      }
      final folder = join(join(join(chats, 'Projects'), 'Default'), info.id);
      return (
        cwd: join(join(join(chats, 'Projects'), 'Default'), 'files'),
        spoolPath: join(join(folder, 'jobs'), 'terminal.out'),
      );
    } catch (_) {
      return null;
    }
  }

  /// Opens (once per chat) and remembers the chat's own terminal. Explicit
  /// [cwd]/[spoolPath] override the derived layout (tests).
  Future<void> openTerminalForChat(String sessionId, {String? cwd, String? spoolPath}) async {
    final existing = state.terminals[sessionId];
    if (existing != null) return;
    final paths = terminalPathsFor(sessionId);
    final reply = await _request('terminal_open', {
      'sessionId': sessionId,
      'cwd': cwd ?? paths?.cwd ?? '',
      'spoolPath': spoolPath ?? paths?.spoolPath,
    });
    if (reply == null) return;
    final data = _dataOf(reply);
    final jobId = data['jobId'] as String?;
    if (jobId == null) return;
    state = state.copyWith(terminals: {
      ...state.terminals,
      sessionId: TerminalState(jobId: jobId, spoolPath: data['spoolPath'] as String? ?? spoolPath ?? paths?.spoolPath ?? ''),
    });
    await loadTerminalTail(sessionId);
  }

  Future<void> loadTerminalTail(String sessionId) async {
    final entry = state.terminals[sessionId];
    if (entry == null || entry.spoolPath.isEmpty) return;
    final tail = await readTailText(entry.spoolPath);
    final current = state.terminals[sessionId];
    if (current == null) return;
    state = state.copyWith(terminals: {...state.terminals, sessionId: current.copyWith(tail: tail.text)});
  }

  Future<void> writeTerminal(String sessionId, String line) async {
    _send('terminal_write', {'sessionId': sessionId, 'dataB64': base64Encode(utf8.encode('$line\n'))});
  }

  void resizeTerminal(String sessionId, int cols, int rows) {
    _send('terminal_resize', {'sessionId': sessionId, 'cols': cols, 'rows': rows});
  }

  // -- polling (panel open) ----------------------------------------------------

  void startPolling() {
    _pollTimer?.cancel();
    _pollTimer = Timer.periodic(const Duration(milliseconds: 500), (_) {
      final selected = state.selectedJobId;
      if (selected != null) unawaited(loadTail(selected));
      for (final sessionId in state.terminals.keys) {
        unawaited(loadTerminalTail(sessionId));
      }
    });
  }

  void stopPolling() {
    _pollTimer?.cancel();
    _pollTimer = null;
  }
}

final jobsProvider = NotifierProvider<JobsNotifier, JobsState>(JobsNotifier.new);
