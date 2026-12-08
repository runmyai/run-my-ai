@TestOn('linux')
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:runmyai/cli/terminal_command.dart';

void main() {
  late Directory tmp;
  late String app, home, target, bin, link;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('termcmd');
    app = '${tmp.path}/app';
    home = '${tmp.path}/home';
    target = '$app/cli/bin/runmyai';
    bin = '$home/.local/bin';
    link = '$bin/runmyai';
    File(target).createSync(recursive: true);
    Directory(home).createSync();
  });
  tearDown(() => tmp.deleteSync(recursive: true));

  /// The app's start with ~/.local/bin on the PATH (most Linux desktops), unless [env] says otherwise.
  void run([Map<String, String> env = const {}]) =>
      linkTerminalCommand(appDir: app, env: {'HOME': home, 'PATH': '/usr/bin:$bin', 'SHELL': '/bin/bash', ...env});

  String? read(String path) => File(path).existsSync() ? File(path).readAsStringSync() : null;

  test('makes ~/.local/bin and the link; the shell is left alone when the folder is on the PATH', () {
    run();
    expect(Link(link).targetSync(), target);
    expect(read('$home/.bashrc'), isNull);
  });

  test('follows a moved app: an old Run My AI link and a broken link are replaced', () {
    Link(link).createSync('/old/place/cli/bin/runmyai', recursive: true);
    run();
    expect(Link(link).targetSync(), target);
    Link(link).updateSync('gone/somewhere');
    run();
    expect(Link(link).targetSync(), target);
  });

  test("leaves the user's own runmyai alone, and the shell too", () {
    File('${tmp.path}/mine').createSync();
    Link(link).createSync('${tmp.path}/mine', recursive: true);
    run({'PATH': '/usr/bin'});
    expect(Link(link).targetSync(), '${tmp.path}/mine');
    expect(read('$home/.bashrc'), isNull);
    Link(link).deleteSync();
    File(link).writeAsStringSync('#!/bin/sh\n');
    run();
    expect(FileSystemEntity.isLinkSync(link), isFalse);
  });

  test('does nothing without a command line in the app (an older app, a build without it)', () {
    File(target).deleteSync();
    run();
    run({'APPIMAGE': '${tmp.path}/RunMyAI-linux-x64.AppImage'});
    expect(FileSystemEntity.typeSync(link, followLinks: false), FileSystemEntityType.notFound);
  });

  test("from an AppImage: the link goes to the AppImage file, and follows a newer one", () {
    final old = '${tmp.path}/old/RunMyAI-linux-x64.AppImage', now = '${tmp.path}/RunMyAI-linux-x64.AppImage';
    File(old).createSync(recursive: true);
    File(now).createSync();
    run({'APPIMAGE': old});
    expect(Link(link).targetSync(), old);
    run({'APPIMAGE': now}); // the old file is still there, but it is Run My AI's own
    expect(Link(link).targetSync(), now);
  });

  test('uses \$XDG_BIN_HOME when it is set', () {
    final xdg = '${tmp.path}/xdgbin';
    run({'XDG_BIN_HOME': xdg, 'PATH': '/usr/bin:$xdg/'});
    expect(Link('$xdg/runmyai').targetSync(), target);
    expect(FileSystemEntity.typeSync(link, followLinks: false), FileSystemEntityType.notFound);
  });

  test("not on the PATH: one marked line in the login shell's file, kept once, after the user's own lines", () {
    File('$home/.bashrc').writeAsStringSync('alias ll="ls -l"'); // no newline at its end
    run({'PATH': '/usr/bin'});
    run({'PATH': '/usr/bin'});
    final text = read('$home/.bashrc')!;
    expect(text, startsWith('alias ll="ls -l"\n'));
    expect(shellMark.allMatches(text), hasLength(1));
    expect(text, contains(r'export PATH="$HOME/.local/bin:$PATH"'));
    // the line itself works in a real shell, and twice in one adds the folder once
    final shell = Process.runSync('bash', ['-c', 'HOME=$home; PATH=/usr/bin:/bin; . $home/.bashrc; . $home/.bashrc; echo \$PATH']);
    expect((shell.stdout as String).trim(), '$bin:/usr/bin:/bin');
  });

  test('zsh, fish and other shells get their own file', () {
    run({'PATH': '/usr/bin', 'SHELL': '/usr/bin/zsh'});
    expect(read('$home/.zshrc'), contains(shellMark));
    run({'PATH': '/usr/bin', 'SHELL': '/usr/bin/fish'});
    expect(read('$home/.config/fish/config.fish'), contains(r'set -gx PATH "$HOME/.local/bin" $PATH'));
    run({'PATH': '/usr/bin', 'SHELL': '/bin/dash'});
    expect(read('$home/.profile'), contains(shellMark));
    expect(read('$home/.bashrc'), isNull);
  });
}
