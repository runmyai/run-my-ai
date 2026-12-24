import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

import '../backend/engine_backend.dart';
import '../data/storage.dart';
import '../engine/engine_download.dart' show engineProgram;
import '../system/folders.dart';
import '../system/app_image.dart';
import '../system/app_version.dart';
import 'channel.dart';
import 'lock.dart';
import 'service.dart';

// The command-line program as people use it: `runmyai <command>`. Each command is sent to the background part (started
// when it does not run yet), whose lines are printed here; admin steps it asks for run here with sudo.

const _commands = '''
Commands:
  runmyai                     what is going on, and this list
  runmyai models              the models: downloaded, available, sizes
  runmyai download <model>    download a model (Ctrl+C pauses; the same command continues)
  runmyai tune <model>        measure this PC for a model again
  runmyai delete <model>      delete a downloaded model
  runmyai host [<model>]      host a model for other apps; asks what it needs
                              --this-pc | --network | --internet, --connection automatic|ipv4|ipv6|manual,
                              --port <n>, --context <tokens>
  runmyai stop                stop hosting
  runmyai keys [...]          the API keys: list, new <name>, show <key>, on|off <key>, renew <key>,
                              rename <key> <name>, delete <key>, priority <key> high|normal|low,
                              new-devices <key> allow|ask, limit <key> per-hour|tokens-per-day|waiting|max-output <n|none>
  runmyai devices [...]       who is using it; allow <n>, deny <n>, unblock <address>
  runmyai settings            the settings for models and hosting (runmyai settings help)
  runmyai setup               the first start: folders, the engine, sharing (--yes takes the defaults)
  runmyai update              install a newer engine
  runmyai version             the version''';

/// Whether someone can answer questions here: stdin is a terminal. (Dart's own check calls any character device a
/// terminal, /dev/null too, so the system decides: isatty, on Windows whether it has a console's settings.)
final bool _interactive = () {
  try {
    if (Platform.isWindows) {
      final kernel = DynamicLibrary.open('kernel32.dll');
      final handle = kernel.lookupFunction<IntPtr Function(Uint32), int Function(int)>('GetStdHandle');
      final mode = kernel.lookupFunction<Int32 Function(IntPtr, Pointer<Uint32>), int Function(int, Pointer<Uint32>)>(
        'GetConsoleMode',
      );
      return using((arena) => mode(handle(0xFFFFFFF6), arena<Uint32>()) != 0); // STD_INPUT_HANDLE
    }
    final isatty = DynamicLibrary.process().lookupFunction<Int32 Function(Int32), int Function(int)>('isatty');
    return isatty(0) == 1;
  } on Object {
    return stdin.hasTerminal;
  }
}();

/// Exit codes: 0 done, 1 it did not work, 2 the command was not understood, 3 the window app is open.
Future<int> runCli(List<String> argv, {Map<String, String>? environment}) async {
  final env = environment ?? Platform.environment;
  if (!Platform.isLinux && !Platform.isWindows) {
    stderr.writeln('The Run My AI command line runs on Linux and Windows for now.');
    return 1;
  }
  final dir = Storage.customDir(env) ?? (Platform.isWindows ? Storage.windowsDataDir(env) : Storage.linuxDataDir(env));
  if (argv.firstOrNull == '__service') return _service(dir, env);
  final (:args, :options, :bad) = parseCliArgs(argv);
  if (bad != null) {
    stderr.writeln(bad);
    return 2;
  }
  final command = args.isEmpty ? 'status' : args.first;
  final rest = args.skip(1).toList();
  switch (command) {
    case 'help' || '--help' || '-h':
      stdout.writeln(_commands);
      return 0;
    case 'version' || '--version':
      stdout.writeln('Run My AI $appVersion');
      return 0;
  }
  const known = {
    'status',
    'models',
    'download',
    'tune',
    'delete',
    'host',
    'stop',
    'keys',
    'devices',
    'settings',
    'setup',
    'update', //
  };
  if (!known.contains(command)) {
    stderr.writeln('Unknown command: $command\n\n$_commands');
    return 2;
  }
  if (DataLock.holder(dir) == Holder.app) {
    stderr.writeln('The Run My AI app is open. Close it first to use Run My AI from the terminal.');
    return 3;
  }
  // (set up before there was a choice what to share: asked once, where somebody can answer)
  final setUp = _setUp(dir) && (!_interactive || Storage(dir).readFirstRun()['sharingAsked'] == true);
  if (!setUp && command != 'setup' && !_interactive) {
    stderr.writeln("Run My AI isn't set up yet. Run: runmyai setup (with --yes it takes the defaults)");
    return 1;
  }
  final channel = await _connect(dir, env);
  if (channel == null) return 1;
  try {
    if (!setUp || command == 'setup') {
      final share = options['yes'] == 'true' || !_interactive ? false : _yes(_shareQuestion, otherwise: false);
      if (share == null) return 1;
      final code = await _send(channel, 'setup', const [], {'share': share ? 'on' : 'off'});
      if (code != 0 || command == 'setup') return code;
    }
    if (command == 'host') {
      final asked = await _hostQuestions(channel, rest, options);
      if (asked == null) return 1;
      return await _send(channel, 'host', asked.args, asked.options);
    }
    final code = await _send(channel, command, absoluteFolders(command, rest), options);
    if (command == 'status') stdout.writeln('\n$_commands');
    return code;
  } finally {
    await channel.close();
  }
}

/// [argv] as the command's words, its options and, when it cannot be understood, why.
({List<String> args, Map<String, String> options, String? bad}) parseCliArgs(List<String> argv) {
  final args = <String>[], options = <String, String>{};
  for (var i = 0; i < argv.length; i++) {
    final a = argv[i];
    switch (a) {
      case '--this-pc' || '--network' || '--internet':
        options['reach'] = {'--this-pc': 'thisPc', '--network': 'network', '--internet': 'internet'}[a]!;
      case '--connection' || '--port' || '--context':
        if (i + 1 >= argv.length) return (args: args, options: options, bad: '$a needs a value.');
        options[a.substring(2)] = argv[++i];
      case '--yes' || '-y':
        options['yes'] = 'true';
      default:
        if (a.startsWith('--') && a != '--help' && a != '--version') {
          return (args: args, options: options, bad: 'Unknown option: $a');
        }
        args.add(a);
    }
  }
  if (options['connection'] case final c? when !const {'automatic', 'ipv4', 'ipv6', 'manual'}.contains(c)) {
    return (args: args, options: options, bad: '--connection is automatic, ipv4, ipv6 or manual.');
  }
  return (args: args, options: options, bad: null);
}

const _shareQuestion =
    'Help make Run My AI better\n'
    "People run it on all kinds of PCs, and we can't test them all. What you share shows us what to fix and what to make\n"
    "faster. It's anonymous. We don't see your chats or what you use your AI for.\n"
    'Share performance data, usage data and crash reports? Each can be changed anytime: runmyai settings';

/// Whether the first start was done, in the window app or here: the folders chosen, the welcome seen and an engine.
bool _setUp(Directory dir) {
  final storage = Storage(dir);
  if (storage.readFirstRun()['welcomeShown'] != true || !FolderSet.savedIn(dir)) return false;
  final folder = EngineBackend.engineFolder(storage.readPrefs().engineFolder, FolderSet.load(dir));
  return File('$folder/$engineProgram').existsSync();
}

/// Asks a yes / no [question]; Enter is yes. Null when the input ended.
bool? _yes(String question, {bool otherwise = true}) {
  stdout.writeln(question);
  while (true) {
    stdout.write(otherwise ? '[Y/n] ' : '[y/N] ');
    final line = stdin.readLineSync(encoding: utf8)?.trim().toLowerCase();
    if (line == null) return null;
    if (line.isEmpty) return otherwise;
    if (line == 'y' || line == 'yes') return true;
    if (line == 'n' || line == 'no') return false;
  }
}

/// Connects to the background part, starting it when it does not run.
Future<Channel?> _connect(Directory dir, Map<String, String> env) async {
  final path = socketPath(dir, env);
  var channel = await Channel.connect(path);
  if (channel != null) return channel;
  final appImage = env['APPIMAGE'] ?? '';
  if (appImage.isNotEmpty) {
    // Inside an AppImage this program's files are gone once the command that started it ends: the background part is
    // started through the AppImage itself (its AppRun runs the command line for RUNMYAI_CLI), which keeps its own
    // files there while it runs.
    await Process.start(
      appImage,
      ['__service'],
      mode: ProcessStartMode.detached,
      environment: {...appImageEnvironment(env), 'RUNMYAI_CLI': '1'},
      includeParentEnvironment: false,
    );
  } else {
    await Process.start(Platform.resolvedExecutable, ['__service'], mode: ProcessStartMode.detached, environment: env);
  }
  for (var i = 0; i < 100 && channel == null; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 100));
    channel = await Channel.connect(path);
    if (channel == null && DataLock.holder(dir) == Holder.app) {
      stderr.writeln('The Run My AI app is open. Close it first to use Run My AI from the terminal.');
      return null;
    }
  }
  if (channel == null) stderr.writeln("Run My AI's background part did not start. Its log: ${dir.path}/cli.log");
  return channel;
}

/// The [args] of [command] with a folder named from the terminal's own folder made absolute: the background part that
/// keeps it runs in another folder.
List<String> absoluteFolders(String command, List<String> args) {
  if (command != 'settings' || args.length < 2) return args;
  final first = switch (args.first) {
    'models-folder' || 'engine-folder' => 1,
    'read-models-from' => 2,
    _ => args.length,
  };
  final folder = args.skip(first).join(' ');
  if (folder.isEmpty || (first == 1 && folder == 'default')) return args;
  return [...args.take(first), Uri.directory(Directory(folder).absolute.path).normalizePath().toFilePath().replaceFirst(RegExp(r'(?<=[^/\\:])[/\\]$'), '')];
}

/// Sends one command and prints what comes back until it ends; its exit code.
Future<int> _send(Channel channel, String command, List<String> args, Map<String, String> options) async {
  final tty = stdout.hasTerminal && (Platform.environment['TERM'] ?? '') != 'dumb';
  var onProgressLine = false;
  void clearProgress() {
    if (onProgressLine) stdout.write('\r\x1B[2K');
    onProgressLine = false;
  }

  final ended = Completer<int>();
  StreamSubscription<ProcessSignal>? interrupt;
  if (command == 'download') {
    // Ctrl+C pauses the download (closing the terminal does not: it goes on in the background).
    interrupt = ProcessSignal.sigint.watch().listen((_) {
      clearProgress();
      channel.send({'t': 'do', 'cmd': 'pause', 'args': args});
    });
  } else if (command == 'host') {
    // Ctrl+C while it gets ready stops it.
    interrupt = ProcessSignal.sigint.watch().listen((_) async {
      clearProgress();
      stderr.writeln('Stopping…');
      final stopper = await Channel.connect(channel.path);
      stopper?.send({'t': 'do', 'cmd': 'stop'});
    });
  }
  final sub = channel.messages.listen(
    (m) async {
      switch (m['t']) {
        case 'line':
          clearProgress();
          stdout.writeln(m['text']);
        case 'progress':
          if (tty) {
            clearProgress();
            stdout.write('${m['text']}');
            onProgressLine = true;
          } else {
            stdout.writeln(m['text']);
          }
        case 'error':
          clearProgress();
          stderr.writeln(m['text']);
        case 'sudo':
          clearProgress();
          final answer = await _sudo([for (final a in m['cmd'] as List) '$a']);
          channel.send({'t': 'sudo-done', 'id': m['id'], 'code': answer.code, 'out': answer.out});
        case 'end':
          clearProgress();
          if (!ended.isCompleted) ended.complete((m['code'] as num?)?.toInt() ?? 0);
      }
    },
    onDone: () {
      clearProgress();
      if (!ended.isCompleted) {
        stderr.writeln("Run My AI's background part ended.");
        ended.complete(1);
      }
    },
  );
  channel.send({'t': 'do', 'cmd': command, 'args': args, 'options': options});
  final code = await ended.future;
  await interrupt?.cancel();
  await sub.cancel();
  return code;
}

/// Runs [command] as the administrator here: sudo asks for the password in this terminal (Run My AI never sees it).
/// 126: declined or the password was wrong; 127: nobody can be asked (no terminal, or no sudo).
Future<({int code, String out})> _sudo(List<String> command) async {
  if (!_interactive) return (code: 127, out: '');
  try {
    final check = await Process.start('sudo', ['-v'], mode: ProcessStartMode.inheritStdio);
    if (await check.exitCode != 0) return (code: 126, out: '');
    final r = await Process.run('sudo', ['-n', ...command]);
    return (code: r.exitCode, out: '${r.stdout}');
  } on ProcessException {
    return (code: 127, out: '');
  }
}

/// `runmyai host` asks for what is not given (only at a terminal): the model and who can connect.
Future<({List<String> args, Map<String, String> options})?> _hostQuestions(
  Channel channel,
  List<String> args,
  Map<String, String> options,
) async {
  if (!_interactive || (args.isNotEmpty && options.containsKey('reach'))) return (args: args, options: options);
  final choices = Completer<Map<String, Object?>>();
  final sub = channel.messages.listen((m) {
    if (m['t'] == 'choices' && !choices.isCompleted) choices.complete(m);
  });
  channel.send({'t': 'do', 'cmd': 'choices'});
  final c = await choices.future;
  await sub.cancel();
  final models = [for (final m in c['models'] as List) (m as Map).cast<String, Object?>()];
  if (models.isEmpty) {
    stderr.writeln('No model is downloaded yet. See them with: runmyai models');
    return null;
  }
  final out = (args: [...args], options: {...options});
  if (out.args.isEmpty) {
    if (models.length == 1) {
      out.args.add('${models.single['word']}');
    } else {
      final i = _ask('Which model?', [for (final m in models) '${m['name']}'], 0);
      if (i == null) return null;
      out.args.add('${models[i]['word']}');
    }
  }
  if (!out.options.containsKey('reach')) {
    const reaches = ['thisPc', 'network', 'internet'];
    final i = _ask('Who can connect?', [
      'This PC (programs on this computer)',
      'Your network (devices on the same network)',
      'Internet (anyone with the link and a key)',
    ], reaches.indexOf('${c['reach']}').clamp(0, 2));
    if (i == null) return null;
    out.options['reach'] = reaches[i];
  }
  if (out.options['reach'] == 'internet' && !out.options.containsKey('connection')) {
    const connections = ['automatic', 'ipv4', 'ipv6', 'manual'];
    final i = _ask('How?', [
      'Automatic (asks your router; IPv6 when that does not work)',
      'IPv4 (asks your router)',
      'IPv6',
      'Manual (you forward the ports in your router yourself)',
    ], connections.indexOf('${c['connection']}').clamp(0, 3));
    if (i == null) return null;
    out.options['connection'] = connections[i];
  }
  return out;
}

/// Asks [question] with numbered [choices]; Enter takes [byDefault]. Null when the input ended.
int? _ask(String question, List<String> choices, int byDefault) {
  stdout.writeln(question);
  for (final (i, c) in choices.indexed) {
    stdout.writeln('  ${i + 1}. $c${i == byDefault ? ' (Enter)' : ''}');
  }
  while (true) {
    stdout.write('> ');
    final line = stdin.readLineSync(encoding: utf8);
    if (line == null) return null;
    if (line.trim().isEmpty) return byDefault;
    final n = int.tryParse(line.trim());
    if (n != null && n >= 1 && n <= choices.length) return n - 1;
    stdout.writeln('Type a number from 1 to ${choices.length}.');
  }
}

/// The background part: holds the data folder and serves the commands until it has nothing to do.
Future<int> _service(Directory dir, Map<String, String> env) async {
  final lock = DataLock.take(dir, Holder.cli);
  if (lock == null) return 3;
  final log = File('${dir.path}/cli.log');
  final sink = log.openWrite(mode: FileMode.writeOnlyAppend);
  void note(String line) => sink.writeln('${DateTime.now().toIso8601String()} $line');
  try {
    // An error nothing caught is written down and the background part goes on: hosting never ends because of one
    // (it would leave the router's and the firewall's ports open).
    return await runZonedGuarded(
          () async {
            await CliService(Storage(dir)).run(socketPath(dir, env));
            return 0;
          },
          (error, stack) => note('error: $error\n$stack'),
          zoneSpecification: ZoneSpecification(print: (self, parent, zone, line) => note(line)),
        ) ??
        1;
  } finally {
    await sink.flush();
    await sink.close();
    lock.release();
  }
}
