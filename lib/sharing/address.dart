import '../engine/engine_download.dart' show thisArch, thisOs;
import 'sharing.dart';

/// The system as the checks name it.
String get systemName => '${const {'linux', 'windows', 'macos'}.contains(thisOs) ? thisOs : 'linux'}-${const {'x64', 'arm64'}.contains(thisArch) ? thisArch : 'other'}';

/// Where records go: our address, or the one RUNMYAI_DATA_URL names (a test copy); nowhere in tests.
Uri? sharingUrl(Map<String, String> env) {
  if (env['RUNMYAI_DATA_URL'] case final given?) return given.isEmpty ? null : Uri.tryParse(given);
  return env.containsKey('FLUTTER_TEST') ? null : Sharing.address;
}
