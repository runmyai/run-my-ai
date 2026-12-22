import '../backend/backend.dart';
import '../data/models.dart';
import '../data/storage.dart' show PrefsData;
import 'commands.dart';

// How the engine is run for a model: its profiles (Auto and the user's own), the context cache type per length, and
// the run that comes of them. Shared by the app and the command-line program, so both start the engine the same way.

/// The profile that comes with each model. It cannot be changed; its commands can be copied.
const autoProfileId = 'auto';

/// A way to run a model: one command per context length, and a memory cap.
class EngineProfile {
  const EngineProfile({required this.id, required this.name, required this.commands, this.memoryCapGiB});

  final String id;
  final String name;
  final List<String> commands;

  /// Memory headroom, the RAM the engine leaves free; null: the engine's own default ([defaultHeadroomGiB]).
  final double? memoryCapGiB;

  bool get isAuto => id == autoProfileId;

  /// The context lengths it has commands for, smallest first.
  List<int> get lengths => [for (final c in commands) ?contextOf(c)]..sort();

  EngineProfile copyWith({String? name, List<String>? commands, double? Function()? memoryCapGiB}) => EngineProfile(
    id: id,
    name: name ?? this.name,
    commands: commands ?? this.commands,
    memoryCapGiB: memoryCapGiB != null ? memoryCapGiB() : this.memoryCapGiB,
  );

  Map<String, Object?> toJson() => {'id': id, 'name': name, 'commands': commands, 'memoryCapGiB': memoryCapGiB};

  factory EngineProfile.fromJson(Map<String, Object?> json) => EngineProfile(
    id: json['id']! as String,
    name: json['name']! as String,
    commands: (json['commands']! as List).cast<String>(),
    memoryCapGiB: (json['memoryCapGiB'] as num?)?.toDouble(),
  );
}

/// The user's profiles of one model, and which profile is in use.
class ModelProfiles {
  const ModelProfiles({this.active = autoProfileId, this.custom = const [], this.memoryCapGiB, this.kv = const {}});

  final String active;
  final List<EngineProfile> custom;
  final double? memoryCapGiB;

  /// The context cache type the user picked per context length (one of [kvTypes]); a length not here keeps its command's.
  final Map<int, String> kv;

  ModelProfiles copyWith({
    String? active,
    List<EngineProfile>? custom,
    double? Function()? memoryCapGiB,
    Map<int, String>? kv,
  }) => ModelProfiles(
    active: active ?? this.active,
    custom: custom ?? this.custom,
    memoryCapGiB: memoryCapGiB != null ? memoryCapGiB() : this.memoryCapGiB,
    kv: kv ?? this.kv,
  );
}

/// The profiles saved in profiles.json ([saved]), by model file id.
Map<String, ModelProfiles> parseProfiles(Map<String, Object?> saved) => {
  for (final MapEntry(key: fileId, value: json) in saved.entries)
    if (json is Map)
      fileId: ModelProfiles(
        active: json['active'] as String? ?? autoProfileId,
        custom: [
          for (final p in json['custom'] as List? ?? const [])
            EngineProfile.fromJson((p as Map).cast<String, Object?>()),
        ],
        memoryCapGiB: (json['memoryCapGiB'] as num?)?.toDouble(),
        kv: {
          for (final MapEntry(:key, :value) in (json['kv'] as Map? ?? const {}).entries)
            if (int.tryParse('$key') case final length? when kvTypes.contains(value)) length: value as String,
        },
      ),
};

/// [profiles] as profiles.json keeps them.
Map<String, Object?> profilesJson(Map<String, ModelProfiles> profiles) => {
  for (final MapEntry(key: id, value: m) in profiles.entries)
    id: {
      'active': m.active,
      'custom': [for (final p in m.custom) p.toJson()],
      if (m.memoryCapGiB != null) 'memoryCapGiB': m.memoryCapGiB,
      if (m.kv.isNotEmpty) 'kv': {for (final MapEntry(:key, :value) in m.kv.entries) '$key': value},
    },
};

/// The profile [file] comes with: the backend's commands at every context length the model takes.
EngineProfile autoProfile(Backend backend, Map<String, ModelProfiles> profiles, ModelFile file) {
  final commands = backend.autoCommands(file);
  final sharedCap = profiles.values.map((m) => m.memoryCapGiB).whereType<double>().firstOrNull;
  return EngineProfile(
    id: autoProfileId,
    name: 'Auto',
    memoryCapGiB: profiles[file.id]?.memoryCapGiB ?? sharedCap,
    commands: [
      for (final length in contextOptions(backend.maxContext(file)))
        if (commands[length] ?? _sameLabel(commands, length) case final command?) withContextLength(command, length),
    ],
  );
}

String? _sameLabel(Map<int, String> commands, int length) {
  final label = contextLabel(length);
  return commands.entries.where((e) => contextLabel(e.key) == label).firstOrNull?.value;
}

/// The profile in use for [file] (Auto when the saved one is gone).
EngineProfile activeProfile(Backend backend, Map<String, ModelProfiles> profiles, ModelFile file) {
  final id = profiles[file.id]?.active;
  return [autoProfile(backend, profiles, file), ...?profiles[file.id]?.custom].where((p) => p.id == id).firstOrNull ??
      autoProfile(backend, profiles, file);
}

/// How to run [file] at [contextLength] (the closest length its profile in use has) with [vramHeadroom].
EngineRun runSettingsFor(
  Backend backend,
  Map<String, ModelProfiles> profiles,
  ModelFile file,
  int contextLength,
  VramHeadroom vramHeadroom, {
  int kvCardShare = PrefsData.defaultKvCardShare,
}) => runWithProfile(
  profiles,
  file,
  activeProfile(backend, profiles, file),
  contextLength,
  vramHeadroom,
  kvCardShare: kvCardShare,
);

/// How to run [file] at [contextLength] with [profile].
EngineRun runWithProfile(
  Map<String, ModelProfiles> profiles,
  ModelFile file,
  EngineProfile profile,
  int contextLength,
  VramHeadroom vramHeadroom, {
  int kvCardShare = PrefsData.defaultKvCardShare,
}) {
  final length = closestContext(profile.lengths, contextLength);
  var command = profile.commands.firstWhere((c) => contextOf(c) == length);
  // Auto's commands leave the engine its own RAM headroom (no --moe-stream-ram-free; a custom profile keeps what its
  // command says): elastic RAM fills only empty RAM and gives it back when other apps need it.
  if (profile.isAuto) command = withoutRamFree(command);
  if (profiles[file.id]?.kv[length] case final type?) command = withKvType(command, type);
  return EngineRun(flags: command, contextLength: length, vramHeadroom: vramHeadroom, kvCardShare: kvCardShare);
}

/// [wanted] if it is among [options] (smallest first); else the largest below it; else the smallest.
int closestContext(List<int> options, int wanted) => options.lastWhere((n) => n <= wanted, orElse: () => options.first);
