import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

import '../data/storage.dart';

/// Makes `runmyai` work in every terminal, without admin rights, the way uv and JetBrains Toolbox do it: a link in the
/// user's own command folder (`$XDG_BIN_HOME`, else `~/.local/bin`) to the command line in the app's folder
/// (`cli/bin/runmyai`) - or, for an AppImage, to the AppImage file, whose AppRun runs the command line when started by
/// that name - and, when that folder is not on the PATH, one marked line in the login shell's settings file
/// (terminals opened after it find the command). Done at each start, so a moved or updated app is followed; nothing
/// keeps running. A `runmyai` the user made (a file, or a link to something that is not Run My AI) is left alone, and
/// so are the shell's settings then. On Windows the command line's folder itself is on the user's own PATH (links need
/// admin rights there), and the entry follows the app. [appDir]: the app's folder; [env], [userPath]: for tests.
void linkTerminalCommand({String? appDir, Map<String, String>? env, UserPath? userPath}) {
  // shortcut: Linux and Windows; macOS (~/.zprofile) in its round.
  final e = env ?? Platform.environment;
  if (Platform.isWindows) {
    // (a test copy of the app with its own data folder leaves the user's command alone)
    if (Storage.customDir(e) != null) return;
    return _addToUserPath(appDir ?? File(Platform.resolvedExecutable).parent.path, userPath ?? const UserPath());
  }
  if (!Platform.isLinux) return;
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

/// Puts the command line's folder in [appDir] on the user's PATH, in the place of an older version's.
void _addToUserPath(String appDir, UserPath userPath) {
  final bin = '$appDir\\cli\\bin';
  if (!File('$bin\\runmyai.exe').existsSync()) return;
  final now = userPath.read();
  if (now == null) return; // it can't be read: left as it is
  final entries = now.split(';');
  final old = RegExp(r'\\RunMyAI\\app\\[^\\]+\\cli\\bin\\?$', caseSensitive: false);
  final kept = [
    for (final entry in entries)
      if (entry.toLowerCase() != bin.toLowerCase() && !old.hasMatch(entry)) entry,
  ];
  if (entries.length == kept.length + 1 && entries.any((entry) => entry.toLowerCase() == bin.toLowerCase())) return;
  while (kept.isNotEmpty && kept.last.isEmpty) {
    kept.removeLast();
  }
  userPath.write([...kept, bin].join(';'));
}

/// The user's own part of the PATH on Windows (HKEY_CURRENT_USER\Environment), as it is written there: its %NAMES% stay.
class UserPath {
  const UserPath();

  static const _user = 0x80000001, _name = 'Path';

  /// Empty when there is none; null when it can't be read.
  String? read() => using((arena) {
    final get = DynamicLibrary.open('advapi32.dll')
        .lookupFunction<
          Int32 Function(IntPtr, Pointer<Utf16>, Pointer<Utf16>, Uint32, Pointer<Uint32>, Pointer<Void>, Pointer<Uint32>),
          int Function(int, Pointer<Utf16>, Pointer<Utf16>, int, Pointer<Uint32>, Pointer<Void>, Pointer<Uint32>)
        >('RegGetValueW');
    final size = arena<Uint32>()..value = 65536;
    final text = arena<Uint16>(32768);
    // text of either kind (0x2, 0x4), its %NAMES% not replaced (0x10000000)
    final got = get(
      _user,
      'Environment'.toNativeUtf16(allocator: arena),
      _name.toNativeUtf16(allocator: arena),
      0x10000006,
      nullptr,
      text.cast(),
      size,
    );
    return switch (got) {
      0 => text.cast<Utf16>().toDartString(),
      2 => '', // there is none
      _ => null,
    };
  });

  /// Saves [path], and tells running programs, so that new terminals have it.
  void write(String path) => using((arena) {
    final set = DynamicLibrary.open('advapi32.dll')
        .lookupFunction<
          Int32 Function(IntPtr, Pointer<Utf16>, Pointer<Utf16>, Uint32, Pointer<Utf16>, Uint32),
          int Function(int, Pointer<Utf16>, Pointer<Utf16>, int, Pointer<Utf16>, int)
        >('RegSetKeyValueW');
    final environment = 'Environment'.toNativeUtf16(allocator: arena);
    final name = _name.toNativeUtf16(allocator: arena);
    const withNames = 2; // REG_EXPAND_SZ
    final bytes = (path.length + 1) * 2;
    if (set(_user, environment, name, withNames, path.toNativeUtf16(allocator: arena), bytes) != 0) return;
    final tell = DynamicLibrary.open('user32.dll')
        .lookupFunction<
          IntPtr Function(IntPtr, Uint32, IntPtr, Pointer<Utf16>, Uint32, Uint32, Pointer<IntPtr>),
          int Function(int, int, int, Pointer<Utf16>, int, int, Pointer<IntPtr>)
        >('SendMessageTimeoutW');
    // every window (0xFFFF), WM_SETTINGCHANGE, skipping ones that hang
    tell(0xFFFF, 0x1A, 0, environment, 2, 100, arena<IntPtr>());
  });
}
