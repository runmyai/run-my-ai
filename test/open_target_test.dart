// The link-tap rule (lib/system/open_target.dart), the Dart twin of the harness open tool's
// classification: files, folders, programs (extension, shebang, exec bit, .desktop),
// local addresses, websites, missing.
// Run: flutter test test/open_target_test.dart
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:runmyai/system/open_target.dart';

void main() {
  late Directory root;

  setUp(() {
    root = Directory.systemTemp.createTempSync('runmyai-open-target-');
  });
  tearDown(() => root.deleteSync(recursive: true));

  String file(String name, [String content = 'hello\n']) {
    final path = File('${root.path}/$name')..writeAsStringSync(content);
    return path.path;
  }

  test('classifies files, folders, programs, local addresses, websites and missing targets', () async {
    final notes = file('notes.txt');
    final dir = Directory('${root.path}/folder')..createSync();
    final script = file('run.sh');
    final shebang = file('tool', '#!/bin/sh\necho hi\n');
    final desktop = file('app.desktop', '[Desktop Entry]\n');
    final installer = file('setup.MSI', 'x');
    final appBundle = Directory('${root.path}/Thing.app')..createSync();
    final execBit = file('data.bin', 'x');
    if (Platform.isLinux || Platform.isMacOS) {
      await Process.run('chmod', ['755', execBit]);
    }

    OpenTargetKind kindOf(String t) => classifyOpenTarget(t, cwd: root.path).kind;
    String pathOf(String t) => classifyOpenTarget(t, cwd: root.path).path;

    expect(kindOf(notes), OpenTargetKind.file);
    expect(pathOf(notes), notes);
    expect(kindOf(dir.path), OpenTargetKind.folder);
    expect(kindOf('notes.txt'), OpenTargetKind.file);
    expect(pathOf('notes.txt'), notes);
    expect(kindOf(script), OpenTargetKind.programFile);
    expect(kindOf(shebang), OpenTargetKind.programFile);
    expect(kindOf(desktop), OpenTargetKind.programFile);
    expect(classifyOpenTarget(installer, cwd: root.path, platform: 'windows').kind, OpenTargetKind.programFile);
    if (Platform.isLinux || Platform.isMacOS) {
      expect(kindOf(execBit), OpenTargetKind.programFile, reason: 'any executable bit could run');
    }
    expect(kindOf(appBundle.path), OpenTargetKind.folder, reason: 'a .app bundle is a directory');
    expect(kindOf('${root.path}/nope.txt'), OpenTargetKind.missing);
    expect(pathOf('${root.path}/nope.txt'), '${root.path}/nope.txt');

    for (final url in ['http://localhost:8080/x', 'http://127.0.0.1:3000', 'http://[::1]:9000/a']) {
      expect(kindOf(url), OpenTargetKind.localWeb, reason: url);
    }
    expect(kindOf('https://example.com/page'), OpenTargetKind.website);
    expect(kindOf('http://example.com'), OpenTargetKind.website);
  });

  test('couldRunFile follows Chromium per-platform lists, plus PATHEXT on Windows', () async {
    const win = 'windows';
    const mac = 'macos';
    const linux = 'linux';
    // Windows: ShellExecute runs all of these.
    expect(couldRunFile(file('a.exe'), platform: win), isTrue);
    expect(couldRunFile(file('a.bat'), platform: win), isTrue);
    expect(couldRunFile(file('a.cmd'), platform: win), isTrue);
    expect(couldRunFile(file('a.ps1'), platform: win), isTrue);
    expect(couldRunFile(file('a.js'), platform: win), isTrue);
    expect(couldRunFile(file('a.lnk'), platform: win), isTrue);
    expect(couldRunFile(file('a.scr'), platform: win), isTrue);
    expect(couldRunFile(file('a.msi'), platform: win), isTrue);
    // macOS: open runs these.
    expect(couldRunFile(file('a.command'), platform: mac), isTrue);
    expect(couldRunFile(file('a.dmg'), platform: mac), isTrue);
    expect(couldRunFile(file('a.pkg'), platform: mac), isTrue);
    expect(couldRunFile(file('a.scpt'), platform: mac), isTrue);
    // Linux: .desktop and friends.
    expect(couldRunFile(file('a.desktop'), platform: linux), isTrue);
    expect(couldRunFile(file('a.deb'), platform: linux), isTrue);
    // The lists are per platform: the same file is plain elsewhere.
    expect(couldRunFile(file('b.js'), platform: linux), isFalse);
    expect(couldRunFile(file('b.exe'), platform: linux), isFalse);
    expect(couldRunFile(file('b.desktop'), platform: win), isFalse);
    expect(couldRunFile(file('b.command'), platform: linux), isFalse);
    expect(couldRunFile(file('a.txt'), platform: win), isFalse);
    // PATHEXT adds Windows extensions at run time (and is ignored elsewhere).
    expect(couldRunFile(file('a.foo'), platform: win, pathext: '.FOO;.BAR'), isTrue);
    expect(couldRunFile(file('a.foo'), platform: linux, pathext: '.FOO'), isFalse);
    // Shebang and (off Windows) the executable bit count on every platform.
    expect(couldRunFile(file('script', '#!/usr/bin/env python3\n'), platform: linux), isTrue);
    expect(couldRunFile(file('plain', 'no shebang here\n'), platform: linux), isFalse);
    // A missing file is not classified by extension alone.
    expect(couldRunFile('${root.path}/missing.sh'), isFalse);
    final execBit = file('data.bin', 'x');
    if (Platform.isLinux || Platform.isMacOS) {
      await Process.run('chmod', ['755', execBit]);
      expect(couldRunFile(execBit, platform: linux), isTrue);
      expect(couldRunFile(execBit, platform: win), isFalse, reason: 'mode bits say nothing on Windows');
    }
  });

  test('classifies by platform: a Windows .js, a macOS .command, a Linux .desktop open their folder', () {
    final js = file('run.js');
    expect(classifyOpenTarget(js, cwd: root.path, platform: 'windows').kind, OpenTargetKind.programFile);
    expect(classifyOpenTarget(js, cwd: root.path, platform: 'linux').kind, OpenTargetKind.file);
    final cmd = file('setup.command');
    expect(classifyOpenTarget(cmd, cwd: root.path, platform: 'macos').kind, OpenTargetKind.programFile);
    final desktop = file('app.desktop', '[Desktop Entry]\n');
    expect(classifyOpenTarget(desktop, cwd: root.path, platform: 'linux').kind, OpenTargetKind.programFile);
    final lnk = file('shortcut.lnk');
    expect(classifyOpenTarget(lnk, cwd: root.path, platform: 'windows').kind, OpenTargetKind.programFile);
  });
}
