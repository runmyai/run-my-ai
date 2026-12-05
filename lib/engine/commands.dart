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
String autoCommand(
  int length, {
  String? vramFree,
  bool elastic = false,
  List<String> modelFlags = const [],
  bool wvFastpath = false,
}) => wvFastpath
    ? ['-c $length -ctk q8_0 -ctv q8_0 -ngl 999 --wv-fastpath on', ...modelFlags].join(' ')
    : [
        '-c $length -ctk q8_0 -ctv q8_0 --moe-stream model',
        ...modelFlags,
        if (vramFree == null) '--device none' else '--moe-stream-vram-free $vramFree',
        if (elastic) '--moe-stream-elastic 1',
      ].join(' ');

/// [args] with the model's data taken from separate files next to the model file at [modelPath] where they exist
/// (`<model>.correction`, `<model>.vram-experts.json`, `<model>.share-file.txt`), instead of the copy inside the model
/// file: an update of that data then downloads a few MB, not the model. A flag that says `model` gets the file; with a
/// graphics card in use a flag the command does not have is added (the engine's own default is the copy inside the model
/// file). [exists] is for tests.
List<String> withModelData(List<String> args, String modelPath, {bool Function(String path)? exists}) {
  final there = exists ?? (String p) => File(p).existsSync();
  const files = {
    '--moe-stream-correction': '.correction',
    '--moe-stream-vram-experts-file': '.vram-experts.json',
    '--moe-stream-share-file': '.share-file.txt',
  };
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

/// The context cache type a command runs with (its `-ctk` or `-ctv` flag), or null if unset.
String? kvTypeOf(String command) {
  final args = EngineFlags.parse(command).arguments;
  for (var i = 0; i < args.length; i++) {
    for (final flag in const ['-ctk', '--cache-type-k', '-ctv', '--cache-type-v']) {
      if (args[i] == flag && i + 1 < args.length) return args[i + 1];
      if (args[i].startsWith('$flag=')) return args[i].substring(flag.length + 1);
    }
  }
  return null;
}

bool _hasFlag(List<String> args, String flag) => args.any((a) => a == flag || a.startsWith('$flag='));

String? _flagValue(List<String> args, String flag) {
  for (var i = 0; i < args.length; i++) {
    if (args[i] == flag && i + 1 < args.length) return args[i + 1];
    if (args[i].startsWith('$flag=')) return args[i].substring(flag.length + 1);
  }
  return null;
}

List<String> _stripFlags(List<String> args, Set<String> flags) {
  final out = <String>[];
  for (var i = 0; i < args.length; i++) {
    final a = args[i];
    final eq = a.indexOf('=');
    final name = eq > 0 ? a.substring(0, eq) : a;
    if (flags.contains(name)) {
      // Skip a separate argument value when present and not another flag.
      if (eq < 0 && i + 1 < args.length && !args[i + 1].startsWith('-')) i++;
      continue;
    }
    out.add(a);
  }
  return out;
}

const _kvOffloadFlags = {'--kv-offload', '--kv-vram-tokens', '--kv-ram-tokens', '--kv-page-tokens', '--kv-disk-path'};

/// Adjusts QSA tiered KV offload flags (`--kv-offload {none,ram,nvme}`, `--kv-vram-tokens`, `--kv-ram-tokens`,
/// `--kv-page-tokens`, `--kv-disk-path`) for the running engine:
/// - When [supported] is false (older engine builds without tiered KV), strips them so the engine starts cleanly.
/// - When [supported] is true and `--kv-offload nvme` is requested without `--kv-disk-path`, supplies [kvDiskPath]
///   (an unbuffered Direct-I/O file in the app's cache folder, never inside an mmap'd model file).
List<String> withKvOffloadArgs(List<String> args, {required bool supported, String? kvDiskPath}) {
  if (!supported) return _stripFlags(args, _kvOffloadFlags);
  final tier = _flagValue(args, '--kv-offload');
  if (tier == 'nvme' && kvDiskPath != null && kvDiskPath.isNotEmpty && !_hasFlag(args, '--kv-disk-path')) {
    return [...args, '--kv-disk-path', kvDiskPath];
  }
  return args;
}

const _wvFastpathFlags = {'--wv-fastpath', '--wv-runtime', '--wv-model-dir', '--wv-greedy-fastpath'};

/// Whether [dir] looks like an on-disk Qwen4 WV-v6.4 or NVFP4 checkpoint folder (`config.json` alongside
/// `embed_head_global.safetensors` or `model_layer_00.safetensors`). [exists] is for tests.
bool isWvModelDir(String dir, {bool Function(String path)? exists}) {
  final there = exists ?? (String p) => File(p).existsSync();
  final sep = Platform.pathSeparator;
  final base = dir.endsWith(sep) || dir.endsWith('/') ? dir.substring(0, dir.length - 1) : dir;
  if (!there('$base${sep}config.json')) return false;
  return there('$base${sep}embed_head_global.safetensors') || there('$base${sep}model_layer_00.safetensors');
}

/// Finds a Qwen4 WV-v6.4 / NVFP4 checkpoint folder matching [modelPath]:
/// 1. The folder containing [modelPath] itself (e.g. a launcher GGUF placed inside the WV folder);
/// 2. Sibling `<modelStem>` or `<modelStem>.wv` folders next to [modelPath] or in [folders].
String? findWvModelDir(
  String modelPath,
  Iterable<String> folders, {
  bool Function(String path)? exists,
}) {
  final f = File(modelPath);
  final parent = f.parent.path;
  if (isWvModelDir(parent, exists: exists)) return parent;
  final name = f.uri.pathSegments.isNotEmpty ? f.uri.pathSegments.last : modelPath;
  final stem = name.endsWith('.gguf') ? name.substring(0, name.length - 5) : name;
  final sep = Platform.pathSeparator;
  for (final folder in {parent, ...folders}) {
    final base = folder.endsWith(sep) || folder.endsWith('/') ? folder.substring(0, folder.length - 1) : folder;
    for (final cand in ['$base$sep$stem', '$base$sep$stem.wv']) {
      if (isWvModelDir(cand, exists: exists)) return cand;
    }
  }
  return null;
}

/// Finds the `wv_runtime_core` shared library (`.dll` on Windows, `.so` on Linux) in the first of [folders] that has it.
String? findWvRuntime(Iterable<String> folders, {bool Function(String path)? exists, bool? isWindows}) {
  final there = exists ?? (String p) => File(p).existsSync();
  final win = isWindows ?? Platform.isWindows;
  final sep = win ? r'\' : '/';
  final names = win
      ? const ['wv_runtime_core.dll', 'wv_runtime_core-win_amd64-all.dll']
      : const ['wv_runtime_core.so', 'libwv_runtime_core.so', 'wv_runtime_core-manylinux_2_28_x86_64-all.so'];
  for (final folder in folders) {
    final base = folder.endsWith(sep) || folder.endsWith('/') ? folder.substring(0, folder.length - 1) : folder;
    for (final name in names) {
      final cand = '$base$sep$name';
      if (there(cand)) return cand;
    }
  }
  return null;
}

const _moeStreamFlags = {
  '--moe-stream',
  '--moe-stream-vram-free',
  '--moe-stream-ram-free',
  '--moe-stream-elastic',
  '--moe-stream-io-threads',
  '--moe-stream-correction',
  '--moe-stream-vram-experts-file',
  '--moe-stream-share-file',
  '--moe-stream-layer-order',
  '--moe-stream-window',
  '--moe-stream-pin',
};

/// Adjusts embedded `wv_q4_*` fast-path flags (`--wv-fastpath`, `--wv-model-dir`, `--wv-runtime`, `--wv-greedy-fastpath`)
/// for the running engine:
/// - When [supported] is false (older engine builds), strips them cleanly.
/// - When [supported] is true and the user did not explicitly set `--wv-fastpath off`, wires [wvModelDir] and
///   [wvRuntimePath] whenever detected (defaulting to `--wv-fastpath on` for [forceOn] vocab-only launcher GGUFs,
///   and `--wv-fastpath auto` otherwise so streamed-MoE/8 GB cards fall back safely).
/// - When `--wv-fastpath on` is active, strips conflicting `--moe-stream*` flags and `--device none`.
List<String> withWvFastpathArgs(
  List<String> args, {
  required bool supported,
  String? wvModelDir,
  String? wvRuntimePath,
  bool forceOn = false,
}) {
  if (!supported) return _stripFlags(args, _wvFastpathFlags);
  final mode = _flagValue(args, '--wv-fastpath');
  if (mode == 'off') return args;
  var out = [...args];
  final active = forceOn || mode == 'on' || mode == 'auto' || wvModelDir != null;
  if (!active) return out;
  final effectiveMode = forceOn ? 'on' : (mode ?? 'auto');
  if (mode == null) {
    out.addAll(['--wv-fastpath', effectiveMode]);
  } else if (forceOn && mode != 'on') {
    out = [..._stripFlags(out, const {'--wv-fastpath'}), '--wv-fastpath', 'on'];
  }
  if (effectiveMode == 'on') {
    out = _stripFlags(out, _moeStreamFlags);
    // Strip `--device none` if present from CPU-only defaults so wv_runtime_core uses GPU0.
    final cleaned = <String>[];
    for (var i = 0; i < out.length; i++) {
      if (out[i] == '--device' && i + 1 < out.length && out[i + 1] == 'none') {
        i++;
        continue;
      }
      if (out[i] == '--device=none') continue;
      cleaned.add(out[i]);
    }
    out = cleaned;
  }
  if (wvModelDir != null && wvModelDir.isNotEmpty && !_hasFlag(out, '--wv-model-dir')) {
    out.addAll(['--wv-model-dir', wvModelDir]);
  }
  if (wvRuntimePath != null && wvRuntimePath.isNotEmpty && !_hasFlag(out, '--wv-runtime')) {
    out.addAll(['--wv-runtime', wvRuntimePath]);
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
