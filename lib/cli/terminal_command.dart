import 'dart:io';

/// Makes `runmyai` work in every terminal, without admin rights, the way uv and JetBrains Toolbox do it: a link in the
/// user's own command folder (`$XDG_BIN_HOME`, else `~/.local/bin`) to the command line in the app's folder
/// (`cli/bin/runmyai`) - or, for an AppImage, to the AppImage file, whose AppRun runs the command line when started by
/// that name - and, when that folder is not on the PATH, one marked line in the login shell's settings file
/// (terminals opened after it find the command). Done at each start, so a moved or updated app is followed; nothing
/// keeps running. A `runmyai` the user made (a file, or a link to something that is not Run My AI) is left alone, and
/// so are the shell's settings then. [appDir]: the app's folder; [env]: for tests.
void linkTerminalCommand({String? appDir, Map<String, String>? env}) {
  // shortcut: Linux only; Windows (the user's PATH) and macOS (~/.zprofile) in their round.
  if (!Platform.isLinux) return;
  final e = env ?? Platform.environment;
  final home = e['HOME'];
  final cli = '${appDir ?? File(Platform.resolvedExecutable).parent.path}/cli/bin/runmyai';
  if (home == null || !home.startsWith('/') || !File(cli).existsSync()) return;
  // An AppImage's own files are gone once it closes: the link goes to the AppImage file.
  final appImage = e['APPIMAGE'] ?? '';
  final target = appImage.isNotEmpty ? appImage : cli;
  final xdg = e['XDG_BIN_HOME'];
  final bin = _trim(xdg != null && xdg.startsWith('/') ? xdg : '$home/.local/bin');
  try {
    if (!_link('$bin/runmyai', target)) return;
    final onPath = (e['PATH'] ?? '').split(':').any((p) => _trim(p) == bin);
    if (!onPath) _addToShell(home: home, bin: bin, shell: e['SHELL']);
  } on FileSystemException {
    // a home that can't be written: the app works without the command
  }
}

/// Points [path] at [target]; false when [path] is the user's own and stays as it is.
bool _link(String path, String target) {
  final link = Link(path);
  switch (FileSystemEntity.typeSync(path, followLinks: false)) {
    case FileSystemEntityType.notFound:
      link.createSync(target, recursive: true);
      return true;
    case FileSystemEntityType.link:
      final now = link.targetSync();
      if (now == target) return true;
      final absolute = now.startsWith('/') ? now : '${link.parent.path}/$now';
      if (!_ours(now) && File(absolute).existsSync()) return false;
      link.updateSync(target);
      return true;
    default:
      return false;
  }
}

/// A link target Run My AI made: a command line in an app's folder, or a Run My AI AppImage.
bool _ours(String target) =>
    target.endsWith('/cli/bin/runmyai') || RegExp(r'runmyai[^/]*\.appimage$', caseSensitive: false).hasMatch(target);

/// The marker of the lines this adds; a settings file that has it is not changed again.
const shellMark = '# Added by Run My AI: its terminal command';

/// Adds [bin] to the PATH in the settings file of the user's login [shell] (bash, zsh, fish; any other shell:
/// ~/.profile). The line itself checks the PATH first, so a terminal started from another one gets it once.
void _addToShell({required String home, required String bin, String? shell}) {
  final shown = bin.startsWith('$home/') ? '\$HOME${bin.substring(home.length)}' : bin;
  final posix = 'case ":\$PATH:" in *":$shown:"*) ;; *) export PATH="$shown:\$PATH" ;; esac';
  final (path, line) = switch ((shell ?? '').split('/').last) {
    'bash' => ('$home/.bashrc', posix),
    'zsh' => ('$home/.zshrc', posix),
    'fish' => ('$home/.config/fish/config.fish', 'contains "$shown" \$PATH; or set -gx PATH "$shown" \$PATH'),
    _ => ('$home/.profile', posix),
  };
  final file = File(path);
  final text = file.existsSync() ? file.readAsStringSync() : '';
  if (text.contains(shellMark)) return;
  file.parent.createSync(recursive: true);
  final gap = text.isEmpty || text.endsWith('\n') ? '' : '\n';
  file.writeAsStringSync('$gap\n$shellMark\n$line\n', mode: FileMode.append);
}

String _trim(String path) => path.length > 1 && path.endsWith('/') ? path.substring(0, path.length - 1) : path;
