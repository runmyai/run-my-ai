import 'dart:io';
import 'dart:math';

import 'engine_flags.dart';

/// The context length a command runs with (its -c flag); null if it has none or it is not a number.
int? contextOf(String command) {
  final args = EngineFlags.parse(command).arguments;
  for (var i = 0; i < args.length; i++) {
    for (final flag in const ['-c', '--ctx-size']) {
      if (args[i] == flag && i + 1 < args.length) return int.tryParse(args[i + 1]);
      if (args[i].startsWith('$flag=')) return int.tryParse(args[i].substring(flag.length + 1));
    }
  }
  return null;
}

/// A context length as it is shown: 65536 as "65k", 10485760 as "10M".
String contextLabel(int tokens) => tokens >= 1000000 ? '${tokens ~/ 1000000}M' : '${tokens ~/ 1000}k';

/// The context lengths the app offers, smallest first: the chat's picker, the Auto profile and the
/// Settings KV cache block all offer these (each model only up to its own longest).
const standardContextLengths = [32768, 65536, 100000, 131072, 200000, 262144, 350000, 524288, 750000, 1048576];

/// A stored context length as it is read: one below the smallest standard length (saved by an older
/// version: 4k, 8k or 16k) reads as that smallest length; the 500k an earlier build offered reads as 524k.
int storedContextLength(int length) => length < standardContextLengths.first
    ? standardContextLengths.first
    : length == 500000
    ? 524288
    : length;

/// The context lengths offered for a model whose longest is [maxContext]: the standard ones up to it. Above the last
/// standard one the model's own longest is added; when the longest shows as a standard label, that one option is
/// the full longest. A longest below the smallest standard length is the model's only option.
List<int> contextOptions(int maxContext) {
  final options = [for (final n in standardContextLengths) if (n <= maxContext) n];
  if (options.isEmpty) return [maxContext];
  final label = contextLabel(maxContext);
  final same = standardContextLengths.where((n) => contextLabel(n) == label).firstOrNull;
  if (same != null) {
    return [...options.where((n) => n != same), maxContext]..sort();
  }
  if (maxContext > standardContextLengths.last) options.add(maxContext);
  return options;
}

/// [command] with its context length set to [length].
String withContextLength(String command, int length) =>
    command.replaceFirstMapped(RegExp(r'(^|\s)(-c|--ctx-size)([ =])\d+'), (m) => '${m[1]}${m[2]}${m[3]}$length');

/// The RAM the engine leaves free for the system and other apps when the user has not set Memory headroom: the engine's own
/// default (no --moe-stream-ram-free is passed then), 1.25 GiB on Linux, 2 GiB on a Linux PC without swap, 1.5 GiB elsewhere.
final double defaultHeadroomGiB = () {
  if (!Platform.isLinux) return 1.5;
  try {
    final swap = RegExp(r'SwapTotal:\s+(\d+) kB').firstMatch(File('/proc/meminfo').readAsStringSync());
    return swap != null && swap[1] == '0' ? 2.0 : 1.25;
  } on IOException {
    return 1.25;
  }
}();

/// The graphics card memory (VRAM) left free for the desktop and other apps when the user has not set it, and the least
/// they may set.
const defaultVramHeadroomGiB = 0.5;
const minVramHeadroomGiB = 0.25;

/// The graphics card memory left free on each card: the user's value per card (by [cardKeys]), and [others] for a card
/// without one of its own (the single value older versions saved, else the default). Never under the minimum.
class VramHeadroom {
  const VramHeadroom({this.byCard = const {}, this.others = defaultVramHeadroomGiB});

  final Map<String, double> byCard;
  final double others;

  double of(String card) => max(byCard[card] ?? others, minVramHeadroomGiB);

  /// The same settings give the same text, so an engine started with them can be told from one started with others.
  String get key => '$others ${(byCard.entries.toList()..sort((a, b) => a.key.compareTo(b.key))).map((e) => '${e.key}=${e.value}').join(',')}';
}

/// The context cache types the app offers: the engine's names.
const kvTypes = ['q4_0', 'q8_0', 'f16'];

/// [command] with its context cache (keys and values) of type [type] (one of [kvTypes]).
String withKvType(String command, String type) {
  for (final flag in ['-ctk', '-ctv']) {
    final pattern = RegExp('(^|\\s)$flag([ =])\\S+');
    command = pattern.hasMatch(command)
        ? command.replaceFirstMapped(pattern, (m) => '${m[1]}$flag${m[2]}$type')
        : '$command $flag $type';
  }
  return command;
}

String _withRamFreeText(String command, String str) {
  final pattern = RegExp(r'(^|\s)--moe-stream-ram-free([ =])\S+');
  if (pattern.hasMatch(command)) {
    return command.replaceFirstMapped(pattern, (m) => '${m[1]}--moe-stream-ram-free${m[2]}$str');
  }
  return '$command --moe-stream-ram-free $str';
}

/// [command] with the value of its --moe-stream-vram-free set to [value] (a size, or a list per card); a command without
/// that flag (no graphics card memory in use) is unchanged.
String withVramFree(String command, String value) {
  final pattern = RegExp(r'(^|\s)--moe-stream-vram-free([ =])\S+');
  return command.replaceFirstMapped(pattern, (m) => '${m[1]}--moe-stream-vram-free${m[2]}$value');
}

/// [command] without --moe-stream-ram-free: the engine then leaves its own default free ([defaultHeadroomGiB]).
String withoutRamFree(String command) =>
    command.replaceAll(RegExp(r'(^|\s)--moe-stream-ram-free([ =])\S+'), '').trim();

/// [row] (an Auto command as it is made now) with what the user chose in [chosen] (the command the Settings made):
/// Memory headroom (--moe-stream-ram-free, or none) and the context cache type.
String withUserChoices(String row, String chosen) {
  final free = RegExp(r'(^|\s)--moe-stream-ram-free[ =](\S+)').firstMatch(chosen);
  row = free == null ? withoutRamFree(row) : _withRamFreeText(row, free[2]!);
  final kv = RegExp(r'(^|\s)-ctk[ =](\S+)').firstMatch(chosen);
  return kv == null ? row : withKvType(row, kv[2]!);
}

/// The context lengths the Auto profile offers: the standard ones ([standardContextLengths]).
const autoContextLengths = standardContextLengths;

/// The Auto command for [length]: the context length, the context cache type the app starts with, and
/// `--moe-stream model`, with which the engine switches on its own speed-ups for prompts, replies, the CPU, the RAM
/// and the graphics memory. What depends on the PC comes from the autotuner at start (withTuning). The rest is the
/// user's or the model's:
/// - [vramFree]: the graphics memory kept free on each card (null: no card is used - the engine runs on the CPU);
/// - [elastic]: the RAM follows the other programs' memory (not with a built-in GPU as the card: its memory is the RAM);
/// - [modelFlags]: the model's own data files, where they are not named after the model file.
String autoCommand(int length, {String? vramFree, bool elastic = false, List<String> modelFlags = const []}) => [
  '-c $length -ctk q8_0 -ctv q8_0 --moe-stream model',
  ...modelFlags,
  if (vramFree == null) '--device none' else '--moe-stream-vram-free $vramFree',
  if (elastic) '--moe-stream-elastic 1',
].join(' ');

/// [args] with the model's data taken from separate files next to the model file at [modelPath] where they exist
/// (`<model>.correction`, `<model>.vram-experts.json`), instead of the copy inside the model file: an update of that data
/// then downloads a few MB, not the model. A flag that says `model` gets the file; with a graphics card in use a flag
/// the command does not have is added (the engine's own default is the copy inside the model file). [exists] is for
/// tests.
List<String> withModelData(List<String> args, String modelPath, {bool Function(String path)? exists}) {
  final there = exists ?? (String p) => File(p).existsSync();
  const files = {'--moe-stream-correction': '.correction', '--moe-stream-vram-experts-file': '.vram-experts.json'};
  final out = [
    for (var i = 0; i < args.length; i++)
      if (i > 0 && args[i] == 'model' && files[args[i - 1]] != null && there('$modelPath${files[args[i - 1]]}'))
        '$modelPath${files[args[i - 1]]}'
      else
        args[i],
  ];
  final device = out.indexOf('--device');
  final onCpu = device >= 0 && device + 1 < out.length && out[device + 1] == 'none';
  if (out.contains('--moe-stream') && !onCpu) {
    for (final MapEntry(key: flag, value: ending) in files.entries) {
      if (!out.contains(flag) && there('$modelPath$ending')) out.addAll([flag, '$modelPath$ending']);
    }
  }
  return out;
}

/// The path of the vision file [name] in the first of [folders] that has it (the model's own folder first, then the folders
/// models are read from), or null.
String? findVisionFile(String name, Iterable<String> folders) {
  for (final folder in folders) {
    final path = folder.endsWith(Platform.pathSeparator) ? '$folder$name' : '$folder${Platform.pathSeparator}$name';
    if (File(path).existsSync()) return path;
  }
  return null;
}

/// [args] with the model's vision file at [visionPath] (null: none), loaded only for a message that has an image
/// (`--mmproj PATH --mmproj-on-demand`). The batch size stays the engine's own choice: it fits it to the context and
/// the card, and the vision model's encoder needs no larger one.
List<String> withVisionArgs(List<String> args, String? visionPath) {
  if (visionPath == null) return args;
  bool has(List<String> names) => args.any((a) => names.any((n) => a == n || a.startsWith('$n=')));
  return [
    ...args,
    if (!has(const ['-mm', '--mmproj', '-mmu', '--mmproj-url'])) ...['--mmproj', visionPath, '--mmproj-on-demand'],
  ];
}

/// The smallest context length a command may use.
const minContextLength = 1024;

// The app supplies these itself.
const _suppliedByApp = [
  '-m', '--model', '-mu', '--model-url', '-hf', '-hfr', '--hf-repo', '--host', '--port', //
  '--cache-disk', '--cache-disk-gb', '--cache-disk-checkpoints', '-ctxcp', '--ctx-checkpoints', '--swa-checkpoints',
];

// Settings that would make the engine load another program's code.
final _unsafeSetting = RegExp(r'^(LD_|DYLD_|PATH$)');

/// What is wrong with [command] for a profile, in plain words; null when it can be saved. [taken]: the context lengths
/// the profile's other commands use.
String? commandProblem(String command, {required int maxContext, Iterable<int> taken = const []}) {
  final flags = EngineFlags.parse(command);
  for (final name in flags.environment.keys) {
    if (_unsafeSetting.hasMatch(name)) return '$name cannot be set here.';
  }
  for (final arg in flags.arguments) {
    for (final supplied in _suppliedByApp) {
      if (arg == supplied || arg.startsWith('$supplied=')) return 'Leave out $supplied: the app sets it.';
    }
  }
  final length = contextOf(command);
  if (length == null) return 'The command needs a context length: -c and a number.';
  if (length < minContextLength || length > maxContext) {
    return 'The context length must be between $minContextLength and $maxContext.';
  }
  if (taken.contains(length)) return 'This profile already has a command for $length.';
  return null;
}
