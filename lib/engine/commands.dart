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

const _standardContexts = [
  4096, 8192, 16384, 32768, 65536, 100000, 131072, 200000, 262144, 524288, 1048576, 2097152, 5242880, 10485760, //
];

/// The context lengths offered for a model whose longest is [maxContext]: the standard ones up to it. Above the last
/// standard one the model's own longest is added; when the longest shows as a standard label, that one option is
/// the full longest.
List<int> contextOptions(int maxContext) {
  final options = [for (final n in _standardContexts) if (n <= maxContext) n];
  final label = contextLabel(maxContext);
  final same = _standardContexts.where((n) => contextLabel(n) == label).firstOrNull;
  if (same != null) {
    return [...options.where((n) => n != same), maxContext]..sort();
  }
  if (maxContext > _standardContexts.last) options.add(maxContext);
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

/// The context lengths the Auto profile offers.
const autoContextLengths = [4096, 8192, 16384, 32768, 65536, 100000, 131072, 200000, 262144];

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

/// Looks for a multimodal projector (`mmproj`) GGUF file alongside [modelPath]:
/// 1. `<modelPath>.mmproj.gguf`
/// 2. Any `*mmproj*.gguf` in the same folder (preferring BF16/F16, and matching the model's stem if multiple exist).
/// Returns null if none is found.
String? discoverMmprojPath(String modelPath, {List<String>? directoryFiles}) {
  final exact = '$modelPath.mmproj.gguf';
  if (directoryFiles == null && File(exact).existsSync()) return exact;
  final sep = Platform.pathSeparator;
  final slash = modelPath.lastIndexOf(RegExp(r'[/\\]'));
  if (slash < 0) return null;
  final dirPath = modelPath.substring(0, slash);
  final modelBase = modelPath.substring(slash + 1).toLowerCase();
  final candidates = <String>[];
  if (directoryFiles != null) {
    for (final name in directoryFiles) {
      final low = name.toLowerCase();
      if (low.contains('mmproj') && low.endsWith('.gguf')) {
        candidates.add('$dirPath$sep$name');
      }
    }
  } else {
    final dir = Directory(dirPath);
    if (!dir.existsSync()) return null;
    for (final entry in dir.listSync().whereType<File>()) {
      final name = entry.path.substring(dir.path.length + 1).toLowerCase();
      if (name.contains('mmproj') && name.endsWith('.gguf')) {
        candidates.add(entry.path);
      }
    }
  }
  if (candidates.isEmpty) return null;
  // Prefer matching model family prefix (e.g. "qwen3.8"), then BF16/F16 precision.
  final familyToken = modelBase.split(RegExp(r'[-_.]')).firstWhere((s) => s.length >= 3, orElse: () => '');
  int score(String path) {
    final low = path.toLowerCase();
    var s = 0;
    if (low == exact.toLowerCase()) s += 100;
    if (familyToken.isNotEmpty && low.contains(familyToken)) s += 30;
    if (low.contains('bf16')) s += 10;
    if (low.contains('f16')) s += 8;
    if (low.contains('q8')) s += 5;
    return s;
  }

  candidates.sort((a, b) => score(b).compareTo(score(a)));
  return candidates.first;
}

/// Appends `--mmproj <mmprojPath>` (if found and not already in [args]) and ensures `-ub` / `--ubatch-size` is at
/// least `min(2048, contextLength)` when multimodal vision is active so non-causal vision encoders are not silently
/// clamped down to the 512-token default ubatch (causal Qwen-VL models still get their full 4096 vision tokens without
/// paying the extra 4096-ubatch compute buffer cost on low-VRAM GPUs).
List<String> withVisionArgs(
  List<String> args,
  String modelPath, {
  required int contextLength,
  String? mmprojPath,
}) {
  final out = [...args];
  bool hasFlag(List<String> names) =>
      out.any((a) => names.any((n) => a == n || a.startsWith('$n=')));

  var hasMmproj = hasFlag(const ['-mm', '--mmproj', '-mmu', '--mmproj-url']);
  if (!hasMmproj) {
    final found = mmprojPath ?? discoverMmprojPath(modelPath);
    if (found != null) {
      out.addAll(['--mmproj', found]);
      hasMmproj = true;
    }
  }
  if (hasMmproj && !hasFlag(const ['-ub', '--ubatch-size'])) {
    final ub = min(2048, max(512, contextLength));
    out.addAll(['-ub', '$ub']);
  }
  return out;
}

/// The smallest context length a command may use.
const minContextLength = 1024;

// The app supplies these itself.
const _suppliedByApp = [
  '-m', '--model', '-mu', '--model-url', '-hf', '-hfr', '--hf-repo', '--host', '--port', //
  '--cache-disk', '--cache-disk-gb', '--cache-disk-checkpoints',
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
