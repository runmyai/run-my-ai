// Runs a freshly installed/updated skill's automatic needs: the shared Node
// modules folder link, Node packages, Python packages handled by the caller's
// harness catalog, and exact user-level install lines from SKILL.md.
import 'dart:io';

import 'package:flutter/foundation.dart' show debugPrint;

import '../engine/runtime_install.dart';
import 'skill_analysis.dart';
import 'skills_env.dart';

class SkillAutomation {
  SkillAutomation(
    this.paths,
    this.pythonEnv,
    this.nodeEnv, {
    SkillsProcessRunner? runner,
  }) : _runner = runner ?? _runProcess;

  final RuntimePaths paths;
  final SkillsEnv pythonEnv;
  final SkillsNodeEnv nodeEnv;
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

  Map<String, String> get shellEnvironment {
    final sep = Platform.isWindows ? ';' : ':';
    final dirs = <String>[
      paths.skillsNodeBin,
      File(paths.skillsPython).parent.path,
      paths.uvToolBinDir,
      File(paths.node).parent.path,
      File(paths.uv).parent.path,
      if (!Platform.isWindows) ...['${Platform.environment['HOME'] ?? ''}/.local/bin', '${Platform.environment['HOME'] ?? ''}/.npm-global/bin'],
    ].where((d) => d.isNotEmpty).toList();
    final existing = (Platform.environment['PATH'] ?? '').split(sep).where((d) => d.isNotEmpty && !dirs.contains(d));
    return {
      ...Platform.environment,
      ...paths.uvEnvironment,
      'PATH': [...dirs, ...existing].join(sep),
      'NODE_PATH': nodeEnv.nodeModules,
    };
  }

  /// Applies automatic needs to every skill folder in [folders]: Node link +
  /// missing Node packages, and exact user-level install lines (admin lines
  /// are never run). Failures are logged and do not stop the skill install.
  Future<void> automateFolders(Iterable<String> folders) async {
    for (final folder in folders) {
      final dir = Directory(folder);
      if (!dir.existsSync()) continue;
      try {
        nodeEnv.linkIntoSkillFolder(folder);
      } catch (e) {
        debugPrint('Run My AI: could not link the shared Node modules into $folder: $e');
      }
      final md = File('${dir.path}${Platform.pathSeparator}SKILL.md');
      if (md.existsSync()) {
        try {
          final body = stripSkillFrontmatter(md.readAsStringSync());
          for (final line in detectInstallLines(body)) {
            if (line.kind == SkillInstallKind.admin) continue;
            try {
              await runInstallLine(line);
            } catch (e) {
              debugPrint('Run My AI: install line for $folder failed (${line.line}): $e');
            }
          }
        } on Object catch (e) {
          debugPrint('Run My AI: could not read install lines in $folder: $e');
        }
      }
      try {
        final missing = <String>[];
        for (final need in detectNodeNeedsInFolder(dir)) {
          final pkg = File(
            '${nodeEnv.nodeModules}${Platform.pathSeparator}${need.name.split('/').join(Platform.pathSeparator)}${Platform.pathSeparator}package.json',
          );
          if (!pkg.existsSync()) missing.add(need.package);
        }
        if (missing.isNotEmpty) await nodeEnv.install(missing);
      } catch (e) {
        debugPrint('Run My AI: Node packages for $folder were not installed: $e');
      }
    }
  }

  /// Runs one recognized user-level install line, rewritten into our shared
  /// environments (npm -g -> shared Node, pip -> shared Python, uv tool -> our
  /// uv); curl | sh runs as written.
  Future<void> runInstallLine(SkillInstallLine line) async {
    switch (line.kind) {
      case SkillInstallKind.admin:
        return;
      case SkillInstallKind.npm:
        await nodeEnv.install(line.packages);
      case SkillInstallKind.pip:
        await pythonEnv.install(line.packages);
      case SkillInstallKind.uvTool:
        await pythonEnv.installTools(line.packages);
      case SkillInstallKind.curlSh:
        final shell = Platform.isWindows ? 'sh' : 'sh';
        final result = await _runner(shell, ['-c', line.line], shellEnvironment);
        if (result.exitCode != 0) {
          throw SkillsEnvException('install line failed: ${result.stderr}');
        }
    }
  }
}
