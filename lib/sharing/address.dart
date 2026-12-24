import '../engine/engine_download.dart' show thisArch, thisOs;
import 'sharing.dart';

/// The system as the checks name it.
String get systemName => '${const {'linux', 'windows', 'macos'}.contains(thisOs) ? thisOs : 'linux'}-${const {'x64', 'arm64'}.contains(thisArch) ? thisArch : 'other'}';

/// Where records go: our address, or the one RUNMYAI_DATA_URL names (a test copy); nowhere in tests, and nowhere on a
/// build machine (they set CI), which starts the app to check it and is not a user.
Uri? sharingUrl(Map<String, String> env) {
  if (env['RUNMYAI_DATA_URL'] case final given?) return given.isEmpty ? null : Uri.tryParse(given);
  final build = env['CI'] ?? '';
  return env.containsKey('FLUTTER_TEST') || (build.isNotEmpty && build != 'false') ? null : Sharing.address;
}

/// Where our message to everyone is, on the same server.
Uri? messageUrl(Map<String, String> env) => sharingUrl(env)?.replace(path: '/v1/message');
