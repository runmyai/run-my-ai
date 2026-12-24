import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../backend/backend.dart';
import '../data/models.dart';
import '../engine/run_settings.dart';
import 'prefs.dart';
import 'providers.dart';

export '../engine/run_settings.dart';

/// Each model's profiles, by model file. Saved to profiles.json on every change.
class ProfilesNotifier extends Notifier<Map<String, ModelProfiles>> {
  @override
  Map<String, ModelProfiles> build() => parseProfiles(ref.read(storageProvider).readProfiles());

  EngineProfile auto(ModelFile file) => autoProfile(ref.read(backendProvider), state, file);

  List<EngineProfile> all(ModelFile file) => [auto(file), ...?state[file.id]?.custom];

  EngineProfile active(ModelFile file) => activeProfile(ref.read(backendProvider), state, file);

  EngineRun runFor(ModelFile file, int contextLength) {
    final prefs = ref.read(prefsProvider);
    return runSettingsFor(
      ref.read(backendProvider),
      state,
      file,
      contextLength,
      prefs.vramHeadroomSetting,
      kvCardShare: prefs.kvCardShare,
    );
  }

  /// How to run [file] at [contextLength] with the profile [id].
  EngineRun runWith(ModelFile file, String id, int contextLength) {
    final profile = all(file).where((p) => p.id == id).firstOrNull ?? auto(file);
    final prefs = ref.read(prefsProvider);
    return runWithProfile(state, file, profile, contextLength, prefs.vramHeadroomSetting, kvCardShare: prefs.kvCardShare);
  }

  void setActive(ModelFile file, String id) => _put(file, active: id);

  /// The context cache type for [file] at [length]; applies the next time the model loads at that length.
  void setKv(ModelFile file, int length, String type) {
    final models = state[file.id] ?? const ModelProfiles();
    state = {...state, file.id: models.copyWith(kv: {...models.kv, length: type})};
    _write();
  }

  /// A new profile with a full copy of Auto's commands; it comes into use.
  void create(ModelFile file) {
    final mine = state[file.id]?.custom ?? const [];
    var n = mine.length + 1;
    while (mine.any((p) => p.name == 'Profile $n')) {
      n++;
    }
    final profile = EngineProfile(
      id: '${DateTime.now().microsecondsSinceEpoch}',
      name: 'Profile $n',
      commands: auto(file).commands,
    );
    _put(file, active: profile.id, custom: [...mine, profile]);
  }

  void delete(ModelFile file, String id) {
    final models = state[file.id];
    if (models == null) return;
    _put(
      file,
      active: models.active == id ? autoProfileId : models.active,
      custom: [for (final p in models.custom) if (p.id != id) p],
    );
  }

  void update(ModelFile file, EngineProfile profile) {
    final models = state[file.id];
    if (models == null) return;
    _put(file, custom: [for (final p in models.custom) p.id == profile.id ? profile : p]);
  }

  void _put(ModelFile file, {String? active, List<EngineProfile>? custom, double? Function()? memoryCapGiB}) {
    final models = state[file.id] ?? const ModelProfiles();
    state = {...state, file.id: models.copyWith(active: active, custom: custom, memoryCapGiB: memoryCapGiB)};
    _write();
  }

  void _write() => ref.read(storageProvider).writeProfiles(profilesJson(state));
}

final profilesProvider = NotifierProvider<ProfilesNotifier, Map<String, ModelProfiles>>(ProfilesNotifier.new);

