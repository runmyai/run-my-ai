import 'dart:async';
import 'dart:io';

import '../backend/backend.dart';
import '../backend/engine_backend.dart';
import '../data/models.dart';
import '../data/storage.dart';
import '../engine/commands.dart';
import '../engine/engine_download.dart';
import '../engine/run_settings.dart';
import '../serve_net/gate.dart';
import '../serve_net/hosting.dart';
import '../serve_net/serve_session.dart';
import '../sharing/address.dart';
import '../sharing/place.dart';
import '../sharing/sharing.dart';
import '../system/downloads.dart';
import '../system/app_version.dart';
import '../system/folders.dart';
import '../system/serve_ports.dart';
import '../system/updater.dart' show compareVersions;
import 'channel.dart';

// The command-line program's background part: it holds the data folder (one at a time with the window app), hosts,
// downloads and tunes, and answers the short commands over the channel. It ends by itself when it has nothing to do.

/// A request's way of answering: lines for the person at the terminal, and admin steps to run there.
class Reply {
  Reply(this._channel);

  final Channel _channel;
  var _asks = 0;
  final _answers = <int, Completer<({int code, String out})>>{};

  void line(String text) => _channel.send({'t': 'line', 'text': text});
  void progress(String text) => _channel.send({'t': 'progress', 'text': text});
  void end([int code = 0]) => _channel.send({'t': 'end', 'code': code});

  /// Fails the request: [text] on its own line, then the end with [code].
  void fail(String text, {int code = 1}) {
    _channel.send({'t': 'error', 'text': text});
    end(code);
  }

  /// Asks the terminal to run [command] as the administrator (sudo there); its exit code and output.
  Future<({int code, String out})> sudo(List<String> command) {
    final id = ++_asks;
    final answer = _answers[id] = Completer();
    _channel.send({'t': 'sudo', 'id': id, 'cmd': command});
    return answer.future;
  }

  void answered(Map<String, Object?> m) {
    final answer = _answers.remove(m['id']);
    answer?.complete((code: (m['code'] as num?)?.toInt() ?? 1, out: '${m['out'] ?? ''}'));
  }

  /// The terminal went away: admin steps still asked for end as "nobody could be asked".
  void gone() {
    for (final answer in _answers.values) {
      answer.complete((code: 127, out: ''));
    }
    _answers.clear();
  }
}

class CliService {
  CliService(this.storage, {this.net, this.idleAfter = const Duration(seconds: 10)});

  final Storage storage;

  /// What hosting reaches the system through; null: the real one, with admin steps run at the asking terminal.
  final ServeNet? net;

  /// How long it waits with nothing to do and no command connected before it ends.
  final Duration idleAfter;

  late final EngineBackend backend = EngineBackend(storage);
  late final ServeSession session = ServeSession(
    storage: storage,
    net: net ?? ServeNet(ports: ServePorts(run: _admin)),
  );
  List<CatalogModel> catalog = const [];

  /// The request whose terminal admin steps go to (the one hosting or stopping).
  Reply? _adminTo;
  bool? _root;

  final _done = Completer<void>();
  var _clients = 0;
  Timer? _idle;

  /// Downloads in line and the one running, by file id, with the last progress line.
  final _downloads = <String, ModelDownload>{};
  final _queue = <ModelFile>[];
  final _progress = <String, String>{};
  String? _tuning;

  bool get _busy =>
      session.progress.phase != ServePhase.idle || _downloads.isNotEmpty || _queue.isNotEmpty || _tuning != null;

  /// Runs until there is nothing left to do and no command is connected, or [stop] is called.
  Future<void> run(String socket) async {
    final server = await listenAt(socket);
    catalog = await backend.loadCatalog();
    session.gate.setKeys(ServeSetup.load(storage).setup.keys);
    unawaited(session.closeLeftovers());
    unawaited(_tell());
    server.connections.listen(_serve);
    for (final signal in [
      if (!Platform.isWindows) ProcessSignal.sigterm, // (Windows has none)
      ProcessSignal.sigint,
      ProcessSignal.sighup,
    ]) {
      signal.watch().listen((_) => stop());
    }
    _armIdle();
    await _done.future;
    await server.close();
  }

  /// What this program tells us, as the window app does ([Sharing]; one of the two runs at a time).
  late final sharing = Sharing(
    storage.dir,
    version: appVersion,
    choices: () => storage.readPrefs().sharing,
    url: sharingUrl(Platform.environment),
  );

  static const _shareSettings = [
    ('share-performance-data', ShareChoice.performance),
    ('share-usage-data', ShareChoice.usage),
    ('share-crash-reports', ShareChoice.crashes),
  ];

  /// That it is used today, and what waits; again each hour while it runs (hosting for days).
  Future<void> _tell() async {
    Future<void> once() async {
      try {
        sharing
          ..used(system: systemName, opened: 'terminal', place: machinePlace(), fromBefore04: () => storage.setUpBefore04)
          ..finish();
        await sharing.send();
      } on Object {
        // tried again
      }
    }

    await once();
    final hourly = Timer.periodic(const Duration(hours: 1), (_) => once());
    unawaited(_done.future.then((_) => hourly.cancel()));
  }

  /// Stops hosting and downloads, then ends.
  Future<void> stop() async {
    for (final d in _downloads.values) {
      d.stop();
    }
    _queue.clear();
    await session.stop(backend);
    await backend.stopEngine();
    if (!_done.isCompleted) _done.complete();
  }

  void _armIdle() {
    _idle?.cancel();
    if (_clients > 0 || _busy) return;
    _idle = Timer(idleAfter, () {
      if (_clients == 0 && !_busy && !_done.isCompleted) _done.complete();
    });
  }

  void _serve(Channel channel) {
    _clients++;
    _idle?.cancel();
    Reply? current;
    channel.messages.listen(
      (m) {
        if (m['t'] == 'sudo-done') {
          current?.answered(m);
          return;
        }
        if (m['t'] != 'do') return;
        final reply = current = Reply(channel);
        unawaited(_handle(m, reply).catchError((Object e) => reply.fail('Something went wrong: $e')));
      },
      onDone: () {
        current?.gone();
        if (identical(_adminTo, current)) _adminTo = null;
        _clients--;
        _armIdle();
      },
    );
  }

  Future<void> _handle(Map<String, Object?> m, Reply reply) async {
    final args = [for (final a in m['args'] as List? ?? const []) '$a'];
    final options = {for (final MapEntry(:key, :value) in (m['options'] as Map? ?? const {}).entries) '$key': '$value'};
    switch (m['cmd']) {
      case 'status':
        _status(reply);
      case 'models':
        _models(reply);
      case 'download':
        await _download(args, reply);
      case 'pause':
        _pause(args, reply);
      case 'tune':
        await _tune(args, reply);
      case 'delete':
        await _delete(args, reply);
      case 'host':
        await _host(args, options, reply);
      case 'stop':
        await _stopHosting(reply);
      case 'keys':
        _keys(args, options, reply);
      case 'devices':
        _devices(args, reply);
      case 'settings':
        await _settings(args, reply);
      case 'choices':
        _choices(reply);
      case 'setup':
        await _setup(options, reply);
      case 'update':
        await _update(reply);
      case 'quit':
        // (the window app wants the data folder: everything stops and this ends)
        reply.end();
        await stop();
      default:
        reply.fail('Unknown command: ${m['cmd']}');
    }
    _armIdle();
  }

  // ---- What there is ----

  FolderSet get _folders => FolderSet.load(storage.dir);

  List<ModelFile> get _files => [for (final m in catalog) ...m.files];

  bool _downloaded(ModelFile f) => _folders.folderWith(f.parts) != null;

  CatalogModel _modelOf(ModelFile f) => catalog.firstWhere((m) => m.files.contains(f));

  /// The model file [name] names: a model's name, its name as a word ("qwen3.8-flash-next"), its first word ("qwen"),
  /// or a file id; null with a line saying why when none or several match.
  ModelFile? _find(String? name, Reply reply, {bool downloaded = false}) {
    final candidates = [
      for (final f in _files)
        if (!downloaded || _downloaded(f)) f,
    ];
    if (name == null || name.trim().isEmpty) {
      if (candidates.length == 1) return candidates.single;
      reply.fail(downloaded ? 'Name the model: ${_names(candidates)}.' : 'Name a model: ${_names(candidates)}.');
      return null;
    }
    final want = name.trim().toLowerCase();
    bool fits(ModelFile f) {
      final m = _modelOf(f);
      final alias = serveAlias(m);
      return f.id.toLowerCase() == want ||
          m.name.toLowerCase() == want ||
          alias == want ||
          alias.startsWith('$want-') ||
          RegExp(r'^[a-z]+').firstMatch(alias)?[0] == want;
    }

    final found = candidates.where(fits).toList();
    if (found.length == 1) return found.single;
    if (found.isEmpty) {
      final any = _files.where(fits).toList();
      reply.fail(
        any.isNotEmpty && downloaded
            ? '${_modelOf(any.first).name} isn\'t downloaded. Download it with: runmyai download ${_word(any.first)}'
            : 'No model is called "$name". Models: ${_names(_files)}.',
      );
      return null;
    }
    reply.fail('"$name" fits several models: ${_names(found)}.');
    return null;
  }

  /// The short name a model goes by here: the first word of its name ("qwen" for Qwen3.8 Flash Next).
  String _word(ModelFile f) {
    final alias = serveAlias(_modelOf(f));
    return RegExp(r'^[a-z]+').firstMatch(alias)?[0] ?? alias;
  }

  String _names(List<ModelFile> files) => files.isEmpty ? 'none' : files.map(_word).join(', ');

  void _models(Reply reply) {
    for (final f in _files) {
      final m = _modelOf(f);
      final tune = backend.savedTune(f);
      final state = _downloads.containsKey(f.id) || _queue.contains(f)
          ? (_progress[f.id] ?? 'downloading')
          : _downloaded(f)
          ? (tune == null
                ? 'downloaded'
                : (tune['busy'] == true ? 'downloaded, tuned while the PC was busy' : 'downloaded, tuned'))
          : switch (downloadedBytes(_folders.models, f)) {
              final bytes? when bytes > 0 => 'paused at ${_gb(bytes)} of ${_gb(f.sizeBytes)}',
              _ => 'not downloaded',
            };
      reply.line(
        '${_word(f).padRight(8)} ${m.name}, ${m.parameters} (${m.activeParameters} active), ${_gb(f.sizeBytes)}: $state',
      );
    }
    reply.end();
  }

  static String _gb(int bytes) => '${(bytes / 1e9).toStringAsFixed(bytes < 10e9 ? 1 : 0)} GB';

  // ---- Status ----

  void _status(Reply reply) {
    final p = session.progress;
    switch (p.phase) {
      case ServePhase.idle:
        reply.line(p.error == null ? 'Not hosting.' : 'Not hosting. ${p.error}');
      case ServePhase.starting:
        reply.line('Getting ready to host ${_hostedName(p)}: ${p.step ?? 'loading the model…'}');
      case ServePhase.hosting:
        reply.line('Hosting ${_hostedName(p)}.');
        _details(reply);
    }
    for (final MapEntry(key: id, value: line) in _progress.entries) {
      final f = _files.where((f) => f.id == id).firstOrNull;
      if (f != null) reply.line('${_modelOf(f).name}: $line');
    }
    if (_tuning != null) reply.line('Tuning ${_hostedNameOf(_tuning!)}…');
    reply.end();
  }

  String _hostedName(ServeProgress p) => _hostedNameOf(p.hosted?.modelId);

  String _hostedNameOf(String? fileId) {
    final f = _files.where((f) => f.id == fileId).firstOrNull;
    return f == null ? 'a model' : _modelOf(f).name;
  }

  /// What other apps need to connect, as the hosted screen's Connection card says it.
  void _details(Reply reply) {
    final p = session.progress;
    final hosted = p.hosted;
    if (hosted == null) return;
    final setup = ServeSetup.load(storage).setup;
    final keys = [
      for (final k in setup.keys)
        if (k.on) k,
    ];
    reply.line('');
    reply.line('API type: $apiTypes');
    for (final (i, link) in p.links.indexed) {
      reply.line(i == 0 ? 'Base URL: $link' : "Base URL (another of this PC's networks): $link");
    }
    for (final k in keys) {
      reply.line('API key${keys.length > 1 ? ' (${k.shownName})' : ''}: ${k.key}');
    }
    if (keys.isEmpty) reply.line('API key: every key is off. Turn one on with: runmyai keys on <name>');
    reply.line('Model: ${hosted.alias}');
    reply.line('Max context length: ${contextTokens(hosted.contextLength)}');
    final f = _files.where((f) => f.id == hosted.modelId).firstOrNull;
    if (f != null) {
      final m = _modelOf(f);
      if (thinkingNote((kind: m.thinking, levels: m.thinkingLevels)) case final note?) reply.line('Thinking: $note');
    }
    if (p.netStatus case final status?) {
      reply.line('');
      reply.line(status.text);
    }
  }

  // ---- Downloads and tuning ----

  Future<void> _download(List<String> args, Reply reply) async {
    final file = _find(args.firstOrNull, reply);
    if (file == null) return;
    if (_downloaded(file)) {
      reply.line('${_modelOf(file).name} is downloaded already.');
      return reply.end();
    }
    if (!_downloads.containsKey(file.id) && !_queue.contains(file)) {
      _queue.add(file);
      unawaited(_nextDownload());
    }
    // Follows its progress until it is done; the download goes on without the terminal.
    String? last;
    while (_downloads.containsKey(file.id) || _queue.contains(file)) {
      final now = _progress[file.id];
      if (now != null && now != last) reply.progress('${_modelOf(file).name}: ${last = now}');
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }
    final failed = _failed.remove(file.id);
    if (failed != null) return reply.fail(failed);
    if (!_downloaded(file)) {
      reply.line('Paused. Run the same command again to continue.');
      return reply.end();
    }
    reply.line('${_modelOf(file).name} is downloaded.');
    await _tuneAfter(file, reply);
    reply.end();
  }

  final _failed = <String, String>{};

  Future<void> _nextDownload() async {
    if (_downloads.isNotEmpty || _queue.isEmpty) return;
    final file = _queue.removeAt(0);
    final download = _downloads[file.id] = ModelDownload(
      file,
      _folders.models,
      onProgress: (p) => _progress[file.id] = p.checking
          ? 'checking the file…'
          : '${_gb(p.done)} of ${_gb(p.total)}${p.bytesPerSecond == null ? '' : ', ${(p.bytesPerSecond! / 1e6).toStringAsFixed(0)} MB/s'}',
    );
    try {
      await download.run();
    } on DownloadFailure catch (e) {
      _failed[file.id] = e.message;
    } on Object catch (e) {
      _failed[file.id] = 'The download stopped: $e';
    } finally {
      _downloads.remove(file.id);
      _progress.remove(file.id);
      unawaited(_nextDownload());
      _armIdle();
    }
  }

  /// Ctrl+C while [_download] follows a download: it ends that command itself, with what it says then.
  void _pause(List<String> args, Reply reply) {
    final file = _find(args.firstOrNull, reply);
    if (file == null) return;
    _queue.remove(file);
    _downloads[file.id]?.stop();
  }

  /// Measures the PC for [file] after its download, as the app does; while a model is hosted it is left for later
  /// (the engine measures it by itself before its first load).
  Future<void> _tuneAfter(ModelFile file, Reply reply) async {
    if (session.progress.phase != ServePhase.idle) {
      reply.line("It's measured for this PC before it's first hosted (a model is hosted now).");
      return;
    }
    await _runTune(file, reply);
  }

  Future<bool> _runTune(ModelFile file, Reply reply) async {
    if (_tuning != null) {
      reply.line('Another model is being tuned. Try again when it is done.');
      return false;
    }
    _tuning = file.id;
    reply.progress('Measuring this PC for ${_modelOf(file).name} (tuning)…');
    try {
      final result = await backend.tune(file);
      if (result == null) {
        reply.line('Tuning could not run. The engine measures the PC by itself before its first load.');
        return false;
      }
      reply.line(
        result['busy'] == true
            ? "Tuned while the PC was busy. Tune again when it's free for the best speed: runmyai tune ${_word(file)}"
            : 'Tuned for this PC.',
      );
      return true;
    } finally {
      _tuning = null;
    }
  }

  Future<void> _tune(List<String> args, Reply reply) async {
    final file = _find(args.firstOrNull, reply, downloaded: true);
    if (file == null) return;
    if (session.progress.phase != ServePhase.idle) {
      return reply.fail('A model is hosted. Stop hosting first (runmyai stop), then tune.');
    }
    await _runTune(file, reply);
    reply.end();
  }

  Future<void> _delete(List<String> args, Reply reply) async {
    final file = _find(args.firstOrNull, reply);
    if (file == null) return;
    if (session.progress.hosted?.modelId == file.id) {
      return reply.fail('${_modelOf(file).name} is hosted. Stop hosting first: runmyai stop');
    }
    _queue.remove(file);
    _downloads[file.id]?.stop();
    if (!_downloaded(file) && downloadedBytes(_folders.models, file) == null) {
      return reply.fail("${_modelOf(file).name} isn't downloaded.");
    }
    try {
      await backend.deleteDownload(file);
      await deleteModelFiles(_folders.models, file);
    } on FileSystemException catch (e) {
      return reply.fail("${_modelOf(file).name} couldn't be deleted: ${e.osError?.message ?? e.message}");
    }
    reply.line(
      '${_modelOf(file).name} is deleted. Its ${_gb(file.sizeBytes)} will have to be downloaded again to use it.',
    );
    reply.end();
  }

  // ---- Hosting ----

  /// The downloaded models and the setup, for the questions `runmyai host` asks.
  void _choices(Reply reply) {
    final setup = ServeSetup.load(storage).setup;
    _channelSend(reply, {
      't': 'choices',
      'models': [
        for (final f in _files)
          if (_downloaded(f)) {'word': _word(f), 'name': _modelOf(f).name},
      ],
      'reach': setup.reach.name,
      'connection': setup.connection.name,
      'context': storedContextLength(storage.readLibrary().contextLength ?? defaultContextLength),
    });
    reply.end();
  }

  void _channelSend(Reply reply, Map<String, Object?> m) => reply._channel.send(m);

  Future<void> _host(List<String> args, Map<String, String> options, Reply reply) async {
    if (session.progress.phase != ServePhase.idle) {
      return reply.fail('A model is hosted already (runmyai shows it). Stop it first: runmyai stop');
    }
    if (_tuning != null) return reply.fail('The PC is being measured for a model (tuning). Host once that finishes.');
    final file = _find(args.firstOrNull, reply, downloaded: true);
    if (file == null) return;
    var (:setup, made: _, reset: _) = ServeSetup.load(storage);
    final reach = ServeReach.values.asNameMap()[options['reach']] ?? setup.reach;
    final connection = ServeConnection.values.asNameMap()[options['connection']] ?? setup.connection;
    final port = int.tryParse(options['port'] ?? '');
    if (options['port'] != null && !validPort(port)) return reply.fail('The port must be a number from 1 to 65535.');
    setup = setup.copyWith(
      reach: reach,
      connection: connection,
      port: reach == ServeReach.internet ? null : port,
      internetPort: reach == ServeReach.internet ? port : null,
      internetPortChosen: reach == ServeReach.internet && port != null ? true : null,
    );
    setup.save(storage);
    session.gate.setKeys(setup.keys);
    final library = storage.readLibrary();
    final contextLength = int.tryParse(options['context'] ?? '') ?? library.contextLength ?? defaultContextLength;
    final prefs = storage.readPrefs();
    final run = runSettingsFor(
      backend,
      parseProfiles(storage.readProfiles()),
      file,
      contextLength,
      VramHeadroom(byCard: prefs.vramHeadroom, others: prefs.vramHeadroomGiB ?? defaultVramHeadroomGiB),
      kvCardShare: prefs.kvCardShare,
    );
    // (the app remembers the length picked last; so does this)
    storage.writeLibrary(
      LibraryData(downloaded: library.downloaded, picked: library.picked, contextLength: run.contextLength),
    );
    _adminTo = reply;
    String? said;
    void follow() {
      final p = session.progress;
      if (p.phase != ServePhase.starting) return;
      // The network side's steps come first; the model loads once that side is up (its links are there).
      final step = p.step ?? (p.links.isEmpty ? null : 'Loading ${_modelOf(file).name}…');
      if (step != null && step != said) reply.progress(said = step);
    }

    session.onChange = follow;
    try {
      await session.host(
        backend,
        model: _modelOf(file),
        file: file,
        run: run,
        reach: reach,
        connection: connection,
        port: setup.portFor(reach),
      );
    } finally {
      session.onChange = null;
      if (identical(_adminTo, reply)) _adminTo = null;
    }
    final p = session.progress;
    if (p.phase != ServePhase.hosting) return reply.fail(p.error ?? 'Hosting stopped.');
    reply.line(
      'Hosting ${_modelOf(file).name}. It keeps running after this terminal closes; stop it with: runmyai stop',
    );
    _details(reply);
    reply.end();
  }

  Future<void> _stopHosting(Reply reply) async {
    if (session.progress.phase == ServePhase.idle) {
      reply.line('Not hosting.');
      return reply.end();
    }
    _adminTo = reply;
    try {
      await session.stop(backend);
    } finally {
      if (identical(_adminTo, reply)) _adminTo = null;
    }
    reply.line('Stopped hosting.');
    reply.end();
  }

  /// Runs a system program for hosting; the ones that need the administrator (pkexec for the window app, firewalld's
  /// changes) go to the terminal that asked, to be run with sudo there, or straight when this runs as root.
  Future<ProcessResult> _admin(String exe, List<String> args) async {
    final command = adminCommand(exe, args);
    if (command == null) return Process.run(exe, args);
    _root ??= (await Process.run('id', ['-u'])).stdout.toString().trim() == '0';
    if (_root!) return Process.run(command.first, command.skip(1).toList());
    final to = _adminTo;
    final answer = to == null ? (code: 127, out: '') : await to.sudo(command);
    return ProcessResult(0, adminExit(exe, answer.code), answer.out, '');
  }

  /// What [exe] [args] runs as the administrator: pkexec's command (the window app's way of asking), or firewalld's
  /// changes (it asks through the desktop otherwise); null when it runs as it is.
  static List<String>? adminCommand(String exe, List<String> args) {
    if (exe == 'pkexec') return args;
    final changes =
        exe == 'firewall-cmd' && args.any((a) => a.startsWith('--add-port') || a.startsWith('--remove-port'));
    return changes ? [exe, ...args] : null;
  }

  /// The exit code [exe]'s caller reads when the terminal answered [code] (126: declined; 127: nobody could be asked),
  /// as pkexec and firewall-cmd themselves would say it (firewall-cmd says 253 for both: a quick one reads as nobody
  /// asked).
  static int adminExit(String exe, int code) => switch (code) {
    126 || 127 when exe != 'pkexec' => 253,
    _ => code,
  };

  // ---- Keys and devices ----

  void _saveKeys(ServeSetup setup) {
    setup.save(storage);
    session.gate.setKeys(setup.keys);
  }

  ServeKey? _key(List<ServeKey> keys, String? name, Reply reply) {
    if (name == null) {
      reply.fail('Name the key: ${keys.map((k) => k.shownName).join(', ')}.');
      return null;
    }
    final want = name.toLowerCase();
    final found = keys.where((k) => k.shownName.toLowerCase() == want || k.id == name).toList();
    if (found.length == 1) return found.single;
    reply.fail(
      found.isEmpty
          ? 'No key is called "$name". Keys: ${keys.map((k) => k.shownName).join(', ')}.'
          : '"$name" fits several keys.',
    );
    return null;
  }

  void _keys(List<String> args, Map<String, String> options, Reply reply) {
    final setup = ServeSetup.load(storage).setup;
    final keys = setup.keys;
    final action = args.firstOrNull ?? 'list';
    ServeSetup change(ServeKey key, ServeKey Function(ServeKey) edit) =>
        setup.copyWith(keys: [for (final k in keys) k.id == key.id ? edit(k) : k]);
    switch (action) {
      case 'list':
        for (final k in keys) {
          reply.line(
            '${k.shownName}: ${k.on ? 'on' : 'off'}, ${k.key.substring(0, 8)}…, priority ${k.priority.name}, new devices: '
            '${k.newDevices == NewDevices.allow ? 'allow' : 'ask me'}${_limits(k)}',
          );
        }
        reply.line('');
        reply.line('Show a whole key with: runmyai keys show <name>');
        return reply.end();
      case 'new':
        final name = args.length > 1 ? args.skip(1).join(' ') : null;
        final next = setup.copyWith(keys: ServeSetup.withNewKey(keys, name));
        _saveKeys(next);
        final made = next.keys.last;
        reply.line('${made.shownName}: ${made.key}');
        return reply.end();
      default:
        final key = _key(keys, args.length > 1 ? args[1] : null, reply);
        if (key == null) return;
        final rest = args.skip(2).toList();
        switch (action) {
          case 'show':
            reply.line(key.key);
          case 'on' || 'off':
            _saveKeys(change(key, (k) => k.copyWith(on: action == 'on')));
            reply.line('${key.shownName} is ${action == 'on' ? 'on' : 'off'}.');
          case 'delete':
            if (keys.length <= 1) {
              return reply.fail('The last key cannot be deleted. Make another first: runmyai keys new');
            }
            _saveKeys(
              setup.copyWith(
                keys: [
                  for (final k in keys)
                    if (k.id != key.id) k,
                ],
              ),
            );
            reply.line('${key.shownName} is deleted: it stopped working at once.');
          case 'renew':
            final next = change(key, (k) => k.copyWith(key: generateApiKey()));
            _saveKeys(next);
            reply.line('${key.shownName} has a new key (the old one stopped working at once):');
            reply.line(next.keys.firstWhere((k) => k.id == key.id).key);
          case 'rename':
            if (rest.isEmpty) return reply.fail('Give the new name: runmyai keys rename <key> <new name>');
            _saveKeys(change(key, (k) => k.copyWith(name: rest.join(' '))));
            reply.line('Renamed to ${rest.join(' ')}.');
          case 'priority':
            final p = KeyPriority.values.asNameMap()[rest.firstOrNull];
            if (p == null) return reply.fail('Priority is high, normal or low.');
            _saveKeys(change(key, (k) => k.copyWith(priority: p)));
            reply.line('${key.shownName}: priority ${p.name}.');
          case 'new-devices':
            final mode = switch (rest.firstOrNull) {
              'allow' => NewDevices.allow,
              'ask' => NewDevices.ask,
              _ => null,
            };
            if (mode == null) return reply.fail('New devices: allow or ask.');
            _saveKeys(change(key, (k) => k.copyWith(newDevices: mode)));
            reply.line('${key.shownName}: new devices ${mode == NewDevices.allow ? 'are let in' : 'are asked about'}.');
          case 'limit':
            if (rest.length != 2) {
              return reply.fail(
                'Give a limit and a number, or "none": runmyai keys limit <key> per-hour|tokens-per-day|waiting|max-output <n|none>',
              );
            }
            final value = rest[1] == 'none' ? null : int.tryParse(rest[1]);
            if (rest[1] != 'none' && (value == null || value < 1)) {
              return reply.fail('A limit is a whole number from 1, or none.');
            }
            int? set() => value;
            final next = switch (rest[0]) {
              'per-hour' => change(key, (k) => k.copyWith(perHour: set)),
              'tokens-per-day' => change(key, (k) => k.copyWith(tokensPerDay: set)),
              'waiting' => change(key, (k) => k.copyWith(waiting: set)),
              'max-output' => change(key, (k) => k.copyWith(longestReply: set)),
              _ => null,
            };
            if (next == null) return reply.fail('Limits: per-hour, tokens-per-day, waiting, max-output.');
            _saveKeys(next);
            reply.line('${key.shownName}: ${rest[0]} ${value ?? 'no limit'}.');
          default:
            return reply.fail('Unknown keys action: $action. Try: runmyai keys help');
        }
        reply.end();
    }
  }

  static String _limits(ServeKey k) {
    final l = [
      if (k.perHour != null) '${k.perHour} requests an hour',
      if (k.tokensPerDay != null) '${k.tokensPerDay} tokens a day',
      if (k.waiting != null) '${k.waiting} waiting at once',
      if (k.longestReply != null) 'max output ${k.longestReply} tokens',
    ];
    return l.isEmpty ? '' : ', limits: ${l.join(', ')}';
  }

  void _devices(List<String> args, Reply reply) {
    final gate = session.gate;
    final setup = ServeSetup.load(storage).setup;
    String keyName(String id) => setup.keys.where((k) => k.id == id).firstOrNull?.shownName ?? 'a deleted key';
    final action = args.firstOrNull ?? 'list';
    if (action == 'list') {
      final callers = gate.callers;
      final approvals = gate.approvals;
      if (callers.isEmpty && approvals.isEmpty && gate.blocked.isEmpty) reply.line('Nobody is using it now.');
      for (final c in callers) {
        reply.line(
          '${c.address} (${keyName(c.keyId)}): ${c.running
              ? 'being answered'
              : c.waiting > 0
              ? '${c.waiting} waiting'
              : 'idle'}, '
          '${c.requestsToday} requests today',
        );
      }
      for (final (i, a) in approvals.indexed) {
        reply.line(
          'Asks to use it: ${a.address} with ${keyName(a.keyId)}. Answer: runmyai devices allow ${i + 1}, or deny ${i + 1}',
        );
      }
      for (final MapEntry(key: who, value: until) in gate.blocked.entries) {
        final address = who.split('|').last;
        reply.line(
          'Blocked until ${until.hour.toString().padLeft(2, '0')}:${until.minute.toString().padLeft(2, '0')}: $address. Unblock: runmyai devices unblock $address',
        );
      }
      return reply.end();
    }
    final which = args.length > 1 ? args[1] : null;
    switch (action) {
      case 'allow' || 'deny':
        final approvals = gate.approvals;
        final n = int.tryParse(which ?? '');
        final device = n != null && n >= 1 && n <= approvals.length
            ? approvals[n - 1]
            : approvals.where((a) => a.address == which).firstOrNull;
        if (device == null) {
          return reply.fail('No device asks with that number or address. See them with: runmyai devices');
        }
        if (action == 'allow') {
          _saveKeys(
            setup.copyWith(
              keys: [
                for (final k in setup.keys)
                  k.id == device.keyId && !k.allowed.contains(device.address)
                      ? k.copyWith(allowed: [...k.allowed, device.address])
                      : k,
              ],
            ),
          );
        }
        gate.decide(device.keyId, device.address, action == 'allow' ? ApprovalChoice.allow : ApprovalChoice.refuse);
        reply.line(
          action == 'allow'
              ? '${device.address} is allowed with ${keyName(device.keyId)}.'
              : '${device.address} is turned away.',
        );
      case 'unblock':
        final blocked = gate.blocked.keys.where((who) => who.split('|').last == which).toList();
        if (blocked.isEmpty) return reply.fail('No device with that address is blocked.');
        for (final who in blocked) {
          gate.unblock(who.split('|').first, which!);
        }
        reply.line('$which may ask again.');
      default:
        return reply.fail('Unknown devices action: $action. Try: runmyai devices help');
    }
    reply.end();
  }

  // ---- Settings ----

  Future<void> _settings(List<String> args, Reply reply) async {
    final prefs = storage.readPrefs();
    final folders = _folders;
    final library = storage.readLibrary();
    if (args.isEmpty) {
      final profiles = parseProfiles(storage.readProfiles());
      reply.line('context-length    ${contextTokens(storedContextLength(library.contextLength ?? defaultContextLength))}');
      for (final f in _files.where(_downloaded)) {
        final kv = profiles[f.id]?.kv ?? const {};
        reply.line(
          'kv-cache ${_word(f).padRight(8)} '
          '${kv.isEmpty ? 'q8_0 at every length' : kv.entries.map((e) => '${e.value} at ${contextLabel(e.key)}').join(', ')}',
        );
      }
      for (final card in backend.cards) {
        final gb = prefs.vramHeadroom[card.key] ?? prefs.vramHeadroomGiB ?? defaultVramHeadroomGiB;
        reply.line('vram-headroom ${card.key.padRight(4)} $gb GB${card.desc.isEmpty ? '' : ' (${card.desc})'}');
      }
      reply.line('models-folder     ${folders.models}');
      reply.line('read-models-from  ${folders.readFrom.isEmpty ? 'none' : folders.readFrom.join(', ')}');
      reply.line('engine-folder     ${EngineBackend.engineFolder(prefs.engineFolder, folders)}');
      for (final (name, choice) in _shareSettings) {
        reply.line('${name.padRight(22)} ${prefs.sharing.contains(choice) ? 'on' : 'off'}');
      }
      reply.line('');
      reply.line('Change one with: runmyai settings <name> <value> (runmyai settings help)');
      return reply.end();
    }
    final name = args.first, values = args.skip(1).toList();
    if (name == 'help') {
      for (final line in const [
        'runmyai settings context-length <tokens>             the context length hosting uses (e.g. 32768 or 32k)',
        'runmyai settings kv-cache <model> q4_0|q8_0|f16 [<length>]  how precisely the context cache is kept',
        'runmyai settings vram-headroom [<card>] <GB>         graphics card memory left free for other programs',
        'runmyai settings models-folder <folder>              moves the downloaded models there',
        'runmyai settings read-models-from add|remove <folder>  more folders models are read from, where they are',
        'runmyai settings engine-folder <folder>|default      the folder the engine is in',
        'runmyai settings reinstall-engine                    downloads the engine again',
        'runmyai settings share-performance-data on|off       anonymous speeds, benchmark results and what this PC is',
        'runmyai settings share-usage-data on|off             anonymous: the models and skills you download and load',
        'runmyai settings share-crash-reports on|off          anonymous reports of what broke',
      ]) {
        reply.line(line);
      }
      return reply.end();
    }
    final hosting = session.progress.phase != ServePhase.idle;
    if (hosting && name != 'share-usage-data') return reply.fail('A model is hosted. Stop hosting first: runmyai stop');
    switch (name) {
      case 'context-length':
        final asked = _tokens(values.firstOrNull);
        if (asked == null || asked < 1024) return reply.fail('Give a number of tokens, e.g. 32768 or 32k.');
        final n = storedContextLength(asked);
        storage.writeLibrary(LibraryData(downloaded: library.downloaded, picked: library.picked, contextLength: n));
        reply.line('Context length: ${contextTokens(n)} (each model takes the closest length it has).');
      case 'kv-cache':
        final file = _find(values.firstOrNull, reply, downloaded: true);
        if (file == null) return;
        final type = values.length > 1 ? values[1] : null;
        if (!kvTypes.contains(type)) return reply.fail('The cache types are ${kvTypes.join(', ')}.');
        final profiles = parseProfiles(storage.readProfiles());
        final lengths = activeProfile(backend, profiles, file).lengths;
        final asked = values.length > 2 ? _tokens(values[2]) : library.contextLength ?? defaultContextLength;
        if (asked == null || lengths.isEmpty) return reply.fail('Give a context length, e.g. 32k.');
        final length = closestContext(lengths, asked);
        final models = profiles[file.id] ?? const ModelProfiles();
        storage.writeProfiles(
          profilesJson({
            ...profiles,
            file.id: models.copyWith(kv: {...models.kv, length: type!}),
          }),
        );
        reply.line('${_modelOf(file).name}: $type at ${contextLabel(length)} (applies the next time it loads).');
      case 'vram-headroom':
        final cards = backend.cards;
        final card = values.length > 1 ? cards.where((c) => c.key == values[0]).firstOrNull : cards.firstOrNull;
        final gb = double.tryParse(values.lastOrNull ?? '');
        if (card == null) {
          return reply.fail(
            cards.isEmpty ? 'No graphics card is used here.' : 'Cards: ${cards.map((c) => c.key).join(', ')}.',
          );
        }
        if (gb == null || gb < 0) return reply.fail('Give the GB to leave free, e.g. 0.5.');
        storage.writePrefs(prefs.withSettings(vramHeadroom: {...prefs.vramHeadroom, card.key: gb}));
        reply.line('${card.desc.isEmpty ? card.key : card.desc}: $gb GB left free.');
      case 'models-folder':
        final to = values.join(' ');
        if (to.isEmpty) return reply.fail('Name the folder.');
        if (_downloads.isNotEmpty) return reply.fail('A download is running. Wait for it or pause it first.');
        await backend.stopEngine();
        try {
          await moveFolder(
            folders.models,
            to,
            progress: (done, total) => reply.progress('Moving the models: ${_gb(done)} of ${_gb(total)}'),
          );
        } on FolderMoveFailure catch (e) {
          return reply.fail(e.message);
        }
        folders.copyWith(models: to, readFrom: [...folders.readFrom]..remove(to)).save(storage.dir);
        reply.line('The models are in $to now.');
      case 'read-models-from':
        final folder = values.skip(1).join(' ');
        if (values.isEmpty || folder.isEmpty || !const {'add', 'remove'}.contains(values.first)) {
          return reply.fail('runmyai settings read-models-from add|remove <folder>');
        }
        final add = values.first == 'add';
        if (add && !Directory(folder).existsSync()) return reply.fail('There is no folder $folder.');
        folders.copyWith(readFrom: [...folders.readFrom.where((f) => f != folder), if (add) folder]).save(storage.dir);
        reply.line(add ? 'Models are also read from $folder.' : 'Models are no longer read from $folder.');
      case 'engine-folder':
        final to = values.join(' ');
        if (to == 'default') {
          storage.writePrefs(prefs.withSettings(engineFolder: () => null));
          reply.line('The engine folder is ${EngineBackend.engineFolder(null, folders)}.');
        } else if (!File('$to/$engineProgram').existsSync()) {
          return reply.fail('There is no engine in $to ($engineProgram is missing).');
        } else {
          await backend.stopEngine();
          storage.writePrefs(prefs.withSettings(engineFolder: () => to));
          reply.line('The engine folder is $to.');
        }
      case 'reinstall-engine':
        if (!await _installEngine(reply, force: true)) return;
      case 'share-performance-data' || 'share-usage-data' || 'share-crash-reports':
        final choice = _shareSettings.firstWhere((s) => s.$1 == name).$2;
        final on = switch (values.firstOrNull) {
          'on' => true,
          'off' => false,
          _ => null,
        };
        if (on == null) return reply.fail('runmyai settings $name on|off');
        storage.writePrefs(prefs.withSettings(sharing: on ? {...prefs.sharing, choice} : ({...prefs.sharing}..remove(choice))));
        if (!on) sharing.turnedOff(choice);
        reply.line('$name is ${on ? 'on' : 'off'}.');
      default:
        return reply.fail('Unknown setting: $name. See them with: runmyai settings help');
    }
    reply.end();
  }

  /// "32768", "32k", "1M" as tokens; null when it is none of these.
  static int? _tokens(String? text) {
    final t = text?.trim().toLowerCase() ?? '';
    final m = RegExp(r'^(\d+)([km]?)$').firstMatch(t);
    if (m == null) return null;
    final n = int.parse(m[1]!);
    return switch (m[2]) {
      'k' => n * 1024,
      'm' => n * 1024 * 1024,
      _ => n,
    };
  }

  // ---- First start and updates ----

  /// The first start, as the app's welcome screen does it: the folders, the share choice and the engine.
  Future<void> _setup(Map<String, String> options, Reply reply) async {
    final folders = _folders; // chosen and saved the first time
    if (options['share'] case final share?) {
      storage.writePrefs(storage.readPrefs().withSettings(sharing: share == 'on' ? ShareChoice.values.toSet() : const {}));
    }
    reply.line('Models go to ${folders.models}.');
    if (!await _installEngine(reply)) return;
    storage.writeFirstRun({...storage.readFirstRun(), 'welcomeShown': true, 'sharingAsked': true});
    reply.line('Run My AI is set up.');
    reply.end();
  }

  /// Downloads and installs the engine built for this PC when there is none (or [force]); false (the reply ended
  /// with the reason) when it could not.
  Future<bool> _installEngine(Reply reply, {bool force = false, EngineRelease? release}) async {
    final own = storage.readPrefs().engineFolder;
    final folders = _folders;
    if (!force && release == null && File('${EngineBackend.engineFolder(own, folders)}/$engineProgram').existsSync()) {
      return true;
    }
    reply.progress('Looking for the engine for this PC…');
    final pick = await pickEngineBuildHere();
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 20);
    try {
      release ??= await latestEngineRelease(client, engineReleases);
    } on DownloadFailure catch (e) {
      reply.fail(e.message);
      return false;
    } finally {
      client.close(force: true);
    }
    if (release == null) {
      reply.fail("The engine couldn't be found on GitHub. Try again later.");
      return false;
    }
    final download = EngineDownload(
      release: release,
      asset: engineAsset(thisOs, thisArch, pick.build),
      build: pick.build,
      engineFolder: folders.engine,
      onProgress: (p) => reply.progress(
        p.checking
            ? 'Checking the engine…'
            : 'Downloading the engine ${release!.tag}: ${_gb(p.done)} of ${_gb(p.total)}',
      ),
      beforeInstall: backend.stopEngine,
    );
    try {
      if (!await download.run()) {
        reply.fail('The engine download stopped.');
        return false;
      }
    } on DownloadFailure catch (e) {
      reply.fail(e.message);
      return false;
    }
    // A downloaded engine is the one in use (an own folder chosen before is let go, as the app does).
    if (own != null) storage.writePrefs(storage.readPrefs().withSettings(engineFolder: () => null));
    reply.line('The engine ${release.tag} is installed.');
    return true;
  }

  /// Installs a newer engine when there is one. The command-line program itself is updated by downloading it again.
  Future<void> _update(Reply reply) async {
    if (session.progress.phase != ServePhase.idle) {
      return reply.fail('A model is hosted. Stop hosting first: runmyai stop');
    }
    final folders = _folders;
    final own = storage.readPrefs().engineFolder;
    final installed = installedEngine(EngineBackend.engineFolder(own, folders));
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 20);
    EngineRelease? release;
    try {
      release = await latestEngineRelease(client, engineReleases);
    } on DownloadFailure catch (e) {
      return reply.fail(e.message);
    } finally {
      client.close(force: true);
    }
    if (release == null) return reply.fail("The engine's releases couldn't be read. Try again later.");
    if (installed != null && compareVersions(release.tag, installed.version) <= 0) {
      reply.line('The engine is up to date (${installed.version}).');
    } else if (!await _installEngine(reply, release: release)) {
      return;
    }
    reply.end();
  }
}
