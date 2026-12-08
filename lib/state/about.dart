import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../backend/backend.dart';
import '../backend/engine_backend.dart';
import '../engine/engine_version.dart';
import 'prefs.dart';
import 'providers.dart';

export '../system/app_version.dart';


/// The engine's version for the About page: what the program in the engine folder says when asked, else what the
/// running engine reports; null when neither is known.
final engineVersionProvider = FutureProvider.autoDispose<String?>((ref) async {
  final folder = EngineBackend.engineFolder(ref.read(prefsProvider).engineFolder, ref.read(foldersProvider));
  final asked = await readEngineVersion(folder);
  if (asked != null) return asked;
  final backend = ref.read(backendProvider);
  return backend is EngineControl ? (backend as EngineControl).reportedVersion() : null;
});
