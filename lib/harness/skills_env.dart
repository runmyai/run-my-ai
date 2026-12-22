import 'dart:convert';
import 'dart:io';

import '../engine/runtime_install.dart';
import 'skill_analysis.dart' show isValidNodeSpec, isValidUvToolSpec;

/// Runs one of our programs (uv) and reports its exit code and stderr tail.
/// Injectable for tests; the default runs the real process with the confined uv environment.
typedef SkillsProcessRunner =
    Future<({int exitCode, String stderr})> Function(String exe, List<String> args, Map<String, String> environment);

/// The declared-python-spec grammar mirrored from the harness catalog
/// (`isValidPythonSpec`): a package name, optional extras, one version
/// clause. Re-checked here so a spec can never reach `uv pip install` as a
/// flag (`--system`, `--extra-index-url`, a URL) whatever its source.
final _pythonSpecPattern = RegExp(
  r'^[A-Za-z0-9][A-Za-z0-9._-]*(\[[A-Za-z0-9_,.-]+\])?(\s*(===|==|>=|<=|~=|!=|>|<)\s*[A-Za-z0-9][A-Za-z0-9._*+!-]*\s*)?$',
);

class SkillsEnvException implements Exception {
  const SkillsEnvException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// The one shared Python environment skills' scripts run in (design section 4.3):
/// created on demand beside the runtime's Python installs with the pinned uv,
/// packages installed into it by the user's own Install taps (never by the model).
class SkillsEnv {
  SkillsEnv(this.paths, {SkillsProcessRunner? runner}) : _runner = runner ?? _runProcess;

  final RuntimePaths paths;
  final SkillsProcessRunner _runner;

  static Future<({int exitCode, String stderr})> _runProcess(
    String exe,
    List<String> args,
    Map<String, String> environment,
  ) async {
    final result = await Process.run(exe, args, environment: environment);
    final err = result.stderr.toString().trim();
    return (exitCode: result.exitCode, stderr: err.length > 400 ? err.substring(err.length - 400) : err);
  }

  /// The venv folder, beside the runtime's Python installs.
  String get dir => paths.skillsEnvDir;

  /// The env's python.
  String get python => paths.skillsPython;

  bool get exists => File(python).existsSync();

  Map<String, String> get environment => {...Platform.environment, ...paths.uvEnvironment};

  /// Creates the env with the pinned uv (Python 3.14) when it is not there yet.
  Future<void> ensure() async {
    if (exists) return;
    final r = await _runner(paths.uv, ['venv', '--python', '3.14', dir], environment);
    if (r.exitCode != 0) throw SkillsEnvException('uv venv failed: ${r.stderr}');
  }

  /// Installs [packages] (specs as declared, e.g. `requests>=2`) into the env.
  /// A spec outside the name+version grammar is refused before anything runs.
  /// When the combined install fails, each is tried alone so one bad name does
  /// not stop the others; the combined failure is still thrown.
  Future<void> install(List<String> packages) async {
    if (packages.isEmpty) return;
    for (final spec in packages) {
      if (!_pythonSpecPattern.hasMatch(spec)) {
        throw SkillsEnvException('refusing to install invalid package spec: $spec');
      }
    }
    await ensure();
    Future<({int exitCode, String stderr})> pip(List<String> specs) =>
        _runner(paths.uv, ['pip', 'install', '--python', python, ...specs], environment);
    final r = await pip(packages);
    if (r.exitCode == 0) return;
    if (packages.length > 1) {
      for (final spec in packages) {
        await pip([spec]);
      }
    }
    throw SkillsEnvException('uv pip install failed: ${r.stderr}');
  }

  /// Installs command-line tools with `uv tool install` into our uv tool folder
  /// (`UV_TOOL_DIR` / `UV_TOOL_BIN_DIR`). Specs outside the safe grammar are refused.
  Future<void> installTools(List<String> packages) async {
    if (packages.isEmpty) return;
    for (final spec in packages) {
      if (!isValidUvToolSpec(spec)) {
        throw SkillsEnvException('refusing to install invalid tool spec: $spec');
      }
    }
    final r = await _runner(paths.uv, ['tool', 'install', ...packages], environment);
    if (r.exitCode != 0) throw SkillsEnvException('uv tool install failed: ${r.stderr}');
  }

  /// Total size in bytes of the shared skills Python environment (0 when not created yet).
  Future<int> diskSizeBytes() async {
    final folder = Directory(dir);
    if (!folder.existsSync()) return 0;
    var total = 0;
    try {
      await for (final entity in folder.list(recursive: true, followLinks: false)) {
        if (entity is File) {
          try {
            total += (await entity.stat()).size;
          } on FileSystemException {
            // Skip transient files removed during scanning.
          }
        }
      }
    } on FileSystemException {
      return total;
    }
    return total;
  }

  /// Installed Python packages (`name==version`) inside the shared env, or empty when absent/unreadable.
  Future<List<String>> listPackages() async {
    if (!exists) return const [];
    try {
      final result = await Process.run(
        paths.uv,
        ['pip', 'list', '--python', python, '--format=json'],
        environment: environment,
      );
      if (result.exitCode != 0) return const [];
      final decoded = jsonDecode(result.stdout.toString());
      if (decoded is! List) return const [];
      final out = <String>[
        for (final item in decoded)
          if (item is Map && item['name'] is String)
            item['version'] is String ? '${item['name']}==${item['version']}' : item['name'] as String,
      ]..sort();
      return out;
    } on Object {
      return const [];
    }
  }

  /// Removes the shared skills Python environment so it will be rebuilt cleanly on the next install.
  Future<void> reset() async {
    final folder = Directory(dir);
    if (!folder.existsSync()) return;
    await folder.delete(recursive: true);
  }
}

/// The one shared Node environment skills' scripts run in: packages installed
/// by the bundled npm, on the shared runtime's Node. Its `node_modules/.bin`
/// is on the model commands' PATH and `NODE_PATH` names its `node_modules`;
/// every installed skill also gets a `node_modules` link to it so ESM imports
/// resolve from the skill folder.
class SkillsNodeEnv {
  SkillsNodeEnv(this.paths, {SkillsProcessRunner? runner}) : _runner = runner ?? _runProcess;

  final RuntimePaths paths;
  final SkillsProcessRunner _runner;

  static Future<({int exitCode, String stderr})> _runProcess(
    String exe,
    List<String> args,
    Map<String, String> environment,
  ) async {
    final result = await Process.run(exe, args, environment: environment);
    final err = result.stderr.toString().trim();
    return (exitCode: result.exitCode, stderr: err.length > 400 ? err.substring(err.length - 400) : err);
  }

  String get dir => paths.skillsNodeDir;
  String get nodeModules => paths.skillsNodeModules;
  String get bin => paths.skillsNodeBin;

  bool get exists => Directory(nodeModules).existsSync();

  Map<String, String> get environment {
    final nodeDir = File(paths.node).parent.path;
    final userPath = Platform.environment['PATH'] ?? '';
    final sep = Platform.isWindows ? ';' : ':';
    return {
      ...Platform.environment,
      'PATH': userPath.isEmpty ? '$nodeDir$sep$bin' : '$nodeDir$sep$bin$sep$userPath',
      'NODE_PATH': nodeModules,
      'npm_config_prefix': dir,
      'npm_config_cache': '${paths.folder}${Platform.pathSeparator}npm-cache',
      'npm_config_update_notifier': 'false',
    };
  }

  /// Makes sure the shared folder exists.
  void ensure() {
    Directory(nodeModules).createSync(recursive: true);
  }

  /// Installs [packages] (npm specs, e.g. `lodash@^4.17.21`) into the shared
  /// env with the bundled npm. Package install scripts run as with Python
  /// packages; specs outside the name+version grammar are refused.
  Future<void> install(List<String> packages) async {
    if (packages.isEmpty) return;
    for (final spec in packages) {
      if (!isValidNodeSpec(spec)) {
        throw SkillsEnvException('refusing to install invalid Node package spec: $spec');
      }
    }
    ensure();
    final r = await _runner(
      paths.npm,
      ['install', '--prefix', dir, '--no-audit', '--no-fund', ...packages],
      environment,
    );
    if (r.exitCode != 0) throw SkillsEnvException('npm install failed: ${r.stderr}');
  }

  /// Gives [skillFolder] a `node_modules` link to the shared modules when it
  /// has none, so ESM `import` resolves there too. Existing folders/links are
  /// left alone.
  void linkIntoSkillFolder(String skillFolder) {
    ensure();
    final linkPath = '$skillFolder${Platform.pathSeparator}node_modules';
    if (FileSystemEntity.typeSync(linkPath, followLinks: false) != FileSystemEntityType.notFound) return;
    try {
      Link(linkPath).createSync(nodeModules);
    } on FileSystemException {
      // Windows without symlink rights still resolves CommonJS via NODE_PATH.
    }
  }

  /// Removes the shared skills Node environment.
  Future<void> reset() async {
    final folder = Directory(dir);
    if (!folder.existsSync()) return;
    await folder.delete(recursive: true);
  }
}
