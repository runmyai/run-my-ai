/// [env] without the entries of path lists (PATH, LD_LIBRARY_PATH, ...) that point into the running AppImage's
/// folder (APPDIR), and without a variable left empty by that.
Map<String, String> appImageEnvironment(Map<String, String> env) {
  final appDir = env['APPDIR'];
  if (appDir == null || appDir.isEmpty) return {...env};
  final kept = <String, String>{};
  for (final MapEntry(:key, :value) in env.entries) {
    final rest = value.split(':').where((p) => !p.startsWith(appDir)).join(':');
    if (key != 'APPDIR' && rest.isNotEmpty) kept[key] = rest;
  }
  return kept;
}
