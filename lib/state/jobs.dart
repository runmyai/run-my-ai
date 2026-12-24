// Background jobs state: rows from the harness's get_jobs + live job_*
// events (over HarnessChatClient — the one RPC path), per-chat pending
// notices, spool-tail output per job, and per-chat terminal state. The
// helper process owns the jobs; this is the app's mirror of them for the
// Background tasks panel, the sidebar marks and the notices bar.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:xterm/xterm.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/models.dart';
import '../harness/harness_chat_client.dart';
import '../harness/harness_process.dart' show HarnessPhase;
import '../system/keep_awake.dart';
import '../system/chime.dart';
import 'chats.dart';
import 'notifications.dart';
import 'serve.dart';
import 'providers.dart';
import 'chat_settings.dart';

/// A sidebar mark for a chat: a job is running there, or finished jobs are
/// waiting unreported there.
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
    this.noWake = false,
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

  /// The user ended the waiting on it (the small Stop next to Send): its finish no longer wakes the model.
  final bool noWake;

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
    bool? noWake,
    int? durationMs,
  }) => JobRow(
    jobId: jobId,
    kind: kind,
    command: command,
    sessionId: sessionId,
    state: state ?? this.state,
    startedAt: startedAt ?? this.startedAt,
    durationMs: durationMs ?? this.durationMs,
    exitCode: exitCode ?? this.exitCode,
    signal: signal ?? this.signal,
    spoolPath: spoolPath ?? this.spoolPath,
    newestLine: newestLine ?? this.newestLine,
    waiting: waiting ?? this.waiting,
    backgrounded: backgrounded ?? this.backgrounded,
    noWake: noWake ?? this.noWake,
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
      noWake: raw['noWake'] == true,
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
  const TerminalState({required this.jobId, required this.spoolPath, required this.terminal, this.cwd = ''});

  final String jobId;
  final String spoolPath;

  /// The folder its shell started in (the chat's working folder then).
  final String cwd;

  /// The chat's terminal as it is drawn: its screen history, then every output as it arrives (also while the panel
  /// shows something else); what is typed in it goes straight to the shell.
  final Terminal terminal;
}

/// Joins a terminal's history with its live output: the history holds every output up to its number, so only
/// outputs with a higher number are added (live ones that come before the history is in wait for it).
class _TerminalFeed {
  /// [lineEnds]: a bare line end starts the next line at its left edge too (output that did not come through a
  /// terminal of its own has no carriage returns).
  _TerminalFeed(Terminal terminal) : this.into(terminal.write);

  /// A feed whose text goes to [write] (decoded).
  _TerminalFeed.into(void Function(String) write)
    : _decoder = const Utf8Decoder(allowMalformed: true).startChunkedConversion(_TerminalSink(write));

  // (UTF-8 across pieces: a character split between two outputs is decoded whole)
  final ByteConversionSink _decoder;
  int? _seq;
  final _early = <(int, List<int>)>[];

  void history(List<int> bytes, int seq) {
    _decoder.add(bytes);
    _seq = seq;
    _early.sort((a, b) => a.$1.compareTo(b.$1));
    for (final (n, data) in _early) {
      output(n, data);
    }
    _early.clear();
  }

  void output(int seq, List<int> bytes) {
    final last = _seq;
    if (last == null) {
      _early.add((seq, bytes));
    } else if (seq > last) {
      _seq = seq;
      _decoder.add(bytes);
    }
  }
}

class _TerminalSink implements Sink<String> {
  const _TerminalSink(this.write);
  final void Function(String) write;
  @override
  void add(String data) => write(data);
  @override
  void close() {}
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

  /// Rows in display order: running first, then finished, each the newest started first.
  /// Only backgrounded jobs appear: a command that finished inside its
  /// wait is a normal result, not a background task.
  List<JobRow> get rows {
    final all = jobs.values.where((j) => j.backgrounded).toList()..sort((a, b) => b.startedAt.compareTo(a.startedAt));
    return [...all.where((j) => j.running), ...all.where((j) => !j.running)];
  }

  /// The news waiting in [sessionId] for the model.
  int pendingCountFor(String sessionId) => noticesBySession[sessionId]?.length ?? 0;

  /// A background command the model started in [sessionId] is still running and will wake the model when it
  /// finishes (the user has not ended the waiting on it).
  bool wakesLater(String sessionId) => jobs.values.any(
    (j) => j.sessionId == sessionId && j.running && j.backgrounded && j.kind == 'command' && !j.noWake,
  );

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

/// A terminal's text as plain words for a line on screen: its colour / title codes and other control characters out.
String cleanTerminalText(String text) => stripAnsi(text).replaceAll(RegExp(r'[\x00-\x08\x0b-\x1f\x7f]'), '');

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
      // The PC stays awake while any background task runs (servers too; a chat's own terminal does not count: it is
      // open for as long as the user keeps it).
      listenSelf((_, next) {
        final running = next.jobs.values.any((j) => j.running && j.kind != 'terminal');
        if (running && _awake == null) {
          _awake = KeepAwakeGate.instance.acquire();
        } else if (!running && _awake != null) {
          final release = _awake!;
          _awake = null;
          unawaited(release.then((r) => r()));
        }
      });
      ref.onDispose(() {
        final release = _awake;
        _awake = null;
        if (release != null) unawaited(release.then((r) => r()));
      });
      // While the app hosts (Serve), job news waits: it never starts a reply then (it goes when hosting ends).
      ref.listen(serveProvider.select((s) => s.busy), (_, busy) => _send('set_hosting', {'active': busy}), fireImmediately: true);
      // (A harness that started again knows nothing of it: told again.)
      final restarts = _client?.harnessStates.listen((s) {
        if (s.phase == HarnessPhase.running && ref.read(serveProvider).busy) _send('set_hosting', {'active': true});
      });
      ref.onDispose(() => restarts?.cancel());
      // A chat's terminal follows its working folder: when the folder changes (the first one picked for it, or taken
      // out again before the first message), its shell starts again there.
      ref.listen(chatsProvider.select((s) => (s.chats, s.newChatFolders.main)), (_, _) {
        for (final MapEntry(key: sessionId, value: t) in state.terminals.entries) {
          final now = terminalPathsFor(sessionId)?.cwd;
          if (now != null && t.cwd.isNotEmpty && now != t.cwd) unawaited(restartTerminal(sessionId));
        }
      });
      // A deleted chat's sessions leave the chat settings state (forgetChat): drop their job rows.
      ref.listen(chatSettingsProvider.select((s) => s.chatBySession), (prev, next) {
        if (prev == null) return;
        final removed = {for (final k in prev.keys) if (!next.containsKey(k)) k};
        if (removed.isNotEmpty) forgetSessions(removed);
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
    // News for the idle active chat (model loaded): its reply starts like any other, apart from the one before.
    if (type == 'job_news_ready') {
      final sessionId = msg['sessionId'];
      if (sessionId is String) unawaited(deliverNotices(sessionId, auto: true));
      return;
    }
    final jobId = msg['jobId'] as String?;
    if (jobId == null) return;
    if (type == 'terminal_output') {
      final feed = _feeds[msg['sessionId']];
      final seq = msg['seq'];
      final data = msg['dataB64'];
      if (feed != null && seq is num && data is String) feed.output(seq.toInt(), base64Decode(data));
      return;
    }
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
        // A chat's shell that ended (`exit`): its terminal goes; the tab starts a fresh one.
        final ended = [for (final e in state.terminals.entries) if (e.value.jobId == jobId) e.key];
        if (ended.isNotEmpty) {
          for (final sessionId in ended) {
            _feeds.remove(sessionId);
          }
          state = state.copyWith(terminals: {...state.terminals}..removeWhere((k, _) => ended.contains(k)));
        }
        final row = state.jobs[jobId];
        if (row != null) {
          state = state.copyWith(
            jobs: {
              ...state.jobs,
              jobId: row.copyWith(
                state: 'exited',
                exitCode: (msg['exitCode'] as num?)?.toInt(),
                signal: msg['signal'] as String?,
                durationMs: (msg['durationMs'] as num?)?.toInt(),
              ),
            },
          );
          final before = state.pendingCountFor(row.sessionId);
          unawaited(fetchNotices(row.sessionId).then((_) => _newsWaiting(row.sessionId, before)));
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
          // A command waiting for an answer needs the user: the sound and the chat's dot (a password ask has its own).
          if (type == 'job_waiting_input' && !row.waiting && row.kind != 'terminal') {
            ref.read(chimeProvider).needsYou();
            final chatId = ref.read(chatSettingsProvider).chatBySession[row.sessionId] ?? row.sessionId;
            ref.read(notificationsProvider.notifier).needsYou(chatId, NeedsYouKind.input);
          }
          if (type == 'job_password_wait') {
            // The question belongs to the job's own chat (through its session), set only
            // while that chat is the one replying.
            final chatId = ref.read(chatSettingsProvider).chatBySession[row.sessionId];
            if (chatId != null) {
              final question = msg['promptTail'] is String
                  ? cleanTerminalText(msg['promptTail'] as String)
                  : 'A command is waiting for a password.';
              ref.read(chatsProvider.notifier).setWaitingQuestion(chatId, question);
            }
          }
        }
    }
  }

  /// News came in [sessionId] that the model does not get by itself (its chat is not the active one): the chat's dot
  /// tells the user where to look (no sound for a finished background task). (In the active chat the reply it starts
  /// tells them when done.)
  void _newsWaiting(String sessionId, int before) {
    if (!ref.mounted || state.pendingCountFor(sessionId) <= before) return;
    final chats = ref.read(chatsProvider.notifier);
    if (chats.isActiveChat(sessionId)) return;
    final chatId = ref.read(chatSettingsProvider).chatBySession[sessionId] ?? sessionId;
    ref.read(notificationsProvider.notifier).needsYou(chatId, NeedsYouKind.news);
  }

  /// Drops a deleted chat's job rows and notices (its sessions).
  void forgetSessions(Set<String> sessions) {
    if (sessions.isEmpty) return;
    state = state.copyWith(
      jobs: {...state.jobs}..removeWhere((_, row) => sessions.contains(row.sessionId)),
      noticesBySession: {...state.noticesBySession}..removeWhere((k, _) => sessions.contains(k)),
    );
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

  /// Hands [sessionId]'s finished-job news to its model as a reply of its own (the bar's button). [auto]: the
  /// harness found the chat active and idle; the reply starts only if that still holds (never a model start).
  Future<void> deliverNotices(String sessionId, {bool auto = false}) async {
    if (!await ref.read(chatsProvider.notifier).continueWithNews(sessionId, auto: auto)) return;
    state = state.copyWith(noticesBySession: {...state.noticesBySession, sessionId: const []});
  }

  /// Ends the waiting in [sessionId]: its running background commands no longer wake the model when they finish
  /// (they keep running; their news goes with the next message).
  Future<void> endWaiting(String sessionId) async {
    final reply = await _request('end_waiting', {'sessionId': sessionId});
    if (reply == null) return;
    final ended = {for (final id in (_dataOf(reply)['jobIds'] as List?) ?? const []) if (id is String) id};
    state = state.copyWith(
      jobs: {
        for (final MapEntry(:key, :value) in state.jobs.entries)
          key: ended.contains(key) ? value.copyWith(noWake: true) : value,
      },
    );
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
  /// their own folder, Code chats under `Projects/Default/<id>`. The terminal
  /// starts in the chat's main folder, else the files folder it works in.
  ({String cwd, String spoolPath})? terminalPathsFor(String sessionId) {
    try {
      final chatsState = ref.read(chatsProvider);
      final info = chatsState.byId(sessionId);
      // A new chat (no message yet) has its terminal under the id it will get: its section, its picked folder.
      final upcoming = info == null && chatsState.openId == null && ref.read(chatsProvider.notifier).upcomingChatIdIfMade == sessionId;
      if (info == null && !upcoming) return null;
      final kind = info?.kind ?? chatsState.kind;
      final mainFolder = info == null ? chatsState.newChatFolders.main : info.mainFolder;
      final chats = ref.read(foldersProvider).chats;
      String join(String a, String b) => '$a${Platform.pathSeparator}$b';
      if (kind == ChatKind.chat) {
        final folder = join(join(chats, 'Chat'), sessionId);
        return (cwd: join(folder, 'files'), spoolPath: join(join(folder, 'jobs'), 'terminal.out'));
      }
      final folder = join(join(join(chats, 'Projects'), 'Default'), sessionId);
      return (
        cwd: mainFolder ?? join(folder, 'files'),
        spoolPath: join(join(folder, 'jobs'), 'terminal.out'),
      );
    } catch (_) {
      return null;
    }
  }

  /// Starts the chat's terminal again (its folder changed: the first folder picked for it): the shell is ended, and
  /// the tab opens a new one in the new folder.
  Future<void> restartTerminal(String sessionId) async {
    final jobId = state.terminals[sessionId]?.jobId;
    if (jobId != null) await stopJob(jobId);
  }

  /// The keep-awake hold while a background command runs (its release, once acquired).
  Future<Future<void> Function()>? _awake;

  /// The chats' terminals being fed (one each, from the open request on).
  final _feeds = <String, _TerminalFeed>{};

  /// Opens (once per chat) and remembers the chat's own terminal: a real terminal on screen, fed its history and
  /// then each output as the shell writes it. Explicit [cwd]/[spoolPath] override the derived layout (tests).
  Future<void> openTerminalForChat(String sessionId, {String? cwd, String? spoolPath}) async {
    if (state.terminals[sessionId] != null || _feeds.containsKey(sessionId)) return;
    final terminal = Terminal(maxLines: 10000);
    final feed = _feeds[sessionId] = _TerminalFeed(terminal);
    terminal.onOutput = (data) => writeTerminal(sessionId, data);
    terminal.onResize = (cols, rows, _, _) => resizeTerminal(sessionId, cols, rows);
    final paths = terminalPathsFor(sessionId);
    // (a chat's own folder may not be there yet - a Default chat before the model worked in it: made now, or the
    // shell would start in the home folder)
    // (never a project folder of the user's that went missing: only the chat's own; a Projects chat's own folder
    // gets its notes file, as an opened project does)
    final chatsState = ref.read(chatsProvider);
    final info = chatsState.byId(sessionId);
    final ownFolder = info == null ? chatsState.newChatFolders.main == null : info.mainFolder == null;
    if (cwd == null && paths != null && ownFolder) {
      try {
        Directory(paths.cwd).createSync(recursive: true);
        if ((info?.kind ?? chatsState.kind) == ChatKind.code) createProjectNotesFile(paths.cwd);
      } on FileSystemException catch (_) {}
    }
    final reply = await _request('terminal_open', {
      'sessionId': sessionId,
      'cwd': cwd ?? paths?.cwd ?? '',
      'spoolPath': spoolPath ?? paths?.spoolPath,
    });
    final data = _dataOf(reply);
    final jobId = data['jobId'] as String?;
    if (reply == null || jobId == null) {
      _feeds.remove(sessionId);
      return;
    }
    final history = data['historyB64'];
    final seq = data['seq'];
    feed.history(history is String ? base64Decode(history) : const [], seq is num ? seq.toInt() : 0);
    state = state.copyWith(terminals: {
      ...state.terminals,
      sessionId: TerminalState(
        jobId: jobId,
        spoolPath: data['spoolPath'] as String? ?? spoolPath ?? paths?.spoolPath ?? '',
        terminal: terminal,
        cwd: cwd ?? paths?.cwd ?? '',
      ),
    });
  }

  /// What was typed in the chat's terminal (keys as the terminal encodes them: Enter is a carriage return).
  Future<void> writeTerminal(String sessionId, String data) async {
    _send('terminal_write', {'sessionId': sessionId, 'dataB64': base64Encode(utf8.encode(data))});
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
    });
  }

  void stopPolling() {
    _pollTimer?.cancel();
    _pollTimer = null;
  }
}

final jobsProvider = NotifierProvider<JobsNotifier, JobsState>(JobsNotifier.new);

/// The right panel's tab shown: 0 Background tasks, 1 Terminal (Ctrl+Tab cycles them).
class PanelTabNotifier extends Notifier<int> {
  static const count = 2;

  @override
  int build() => 0;

  void select(int tab) => state = tab;

  /// The next tab ([step] 1) or the one before (-1), round.
  void cycle(int step) => state = (state + step) % count;
}

final panelTabProvider = NotifierProvider<PanelTabNotifier, int>(PanelTabNotifier.new);
