// A deleted chat's files: found when another program has one open, moved whole to the kept files under the chat's
// name, never deleted; the chat's own folder goes without them.
// Run: flutter test test/kept_files_test.dart
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:runmyai/data/kept_files.dart';
import 'package:runmyai/system/open_files.dart';
import 'package:runmyai/system/win32_processes.dart';
import 'package:runmyai/ui/chat_list.dart' show keepFilesProblemText;

import 'system_paths.dart';

void main() {
  late Directory chats;
  late Directory files;
  setUp(() {
    chats = Directory.systemTemp.createTempSync('runmyai-kept-');
    files = Directory('${chats.path}/Chat/1/files')..createSync(recursive: true);
  });
  tearDown(() => chats.deleteSync(recursive: true));

  void fill() {
    Directory('${files.path}/web/empty').createSync(recursive: true);
    File('${files.path}/web/a.txt').writeAsStringSync('a');
    File('${files.path}/invoice.pdf').writeAsStringSync('pdf');
  }

  test('nothing to keep in an empty folder or one with only an empty notes file', () {
    expect(holdsFiles(files), isFalse);
    File('${files.path}/AGENTS.md').createSync();
    expect(holdsFiles(files), isFalse);
    File('${files.path}/AGENTS.md').writeAsStringSync('mine');
    expect(holdsFiles(files), isTrue);
  });

  test('the folder moves whole, and a taken name gets a number', () {
    for (final name in ['Invoice', 'Invoice (2)', 'Invoice (3)']) {
      fill();
      final kept = keepFiles(files, chatsFolder: chats.path, title: 'Invoice');
      expect(kept.path, samePath('${chats.path}/Kept files/$name'));
      expect(File('${kept.path}/web/a.txt').readAsStringSync(), 'a');
      expect(Directory('${kept.path}/web/empty').existsSync(), isTrue);
      expect(files.existsSync(), isFalse);
    }
  });

  test('a chat name becomes a folder name every system takes', () {
    expect(keptFolderName('What is 3/4 of "x"?'), 'What is 3 4 of x');
    expect(keptFolderName('  ..  '), 'Chat');
    expect(keptFolderName('con'), 'con chat');
    expect(keptFolderName('Ends with a dot.'), 'Ends with a dot');
    expect(keptFolderName('😀' * 100).runes.length, 60);
  });

  test("a chat's folder is removed, but never files still in it", () {
    final folder = files.parent;
    File('${folder.path}/chat.jsonl').createSync();
    Directory('${folder.path}/jobs').createSync();
    fill();
    removeChatFolder(folder);
    expect(folder.listSync().map((e) => e.path), samePath([files.path]));
    files.deleteSync(recursive: true);
    files.createSync();
    removeChatFolder(folder);
    expect(folder.existsSync(), isFalse);
  });

  test('a file another program has open is named, with the program; ours are left out', () async {
    fill();
    expect(await openFileUnder(files.path), isNull);
    final reader = await Process.start('sh', ['-c', 'exec 3<"\$1"; echo ready; exec sleep 30', 'sh', '${files.path}/web/a.txt']);
    addTearDown(reader.kill);
    await reader.stdout.first;
    // (the shell says "ready" a moment before it becomes the program)
    for (var i = 0; i < 100 && !File('/proc/${reader.pid}/comm').readAsStringSync().startsWith('sleep'); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    // (The test started the program itself, so by the app's own rule it is one of ours.)
    expect(await openFileUnder(files.path), isNull);
    expect(await openFileUnder(files.path, ours: _nobody), (name: 'a.txt', program: 'sleep'));
    expect(await openFileUnder('${files.path}/web/empty', ours: _nobody), isNull);
  }, skip: Platform.isLinux ? false : 'reads /proc');

  test('Windows: a file another program has open is named, with the program; ours are left out', () async {
    fill();
    expect(await openFileUnder(files.path), isNull);
    // (the shell starts another one: a program of ours need not be started by the app itself)
    final hold = "\$f = [IO.File]::Open('${files.path}/web/a.txt', 'Open', 'Read', 'ReadWrite'); 'ready'; Start-Sleep 30";
    final reader = await Process.start('cmd', ['/c', 'powershell', '-NoProfile', '-Command', hold]);
    addTearDown(() => Process.run('taskkill', ['/F', '/T', '/PID', '${reader.pid}']));
    await reader.stdout.first;
    expect(await openFileUnder(files.path), isNull);
    final open = await openFileUnder(files.path, ours: _nobody);
    expect(open?.name, 'a.txt');
    expect(open?.program, contains('PowerShell'));
    expect(win32Processes()[pid], isNotNull);
    expect(win32Processes(), isNot(contains(999999999)));
  }, skip: Platform.isWindows ? false : 'asks Windows');

  test('the box says what is open and where, else why it did not work', () {
    expect(keepFilesProblemText('Invoice', (open: (name: 'invoice.pdf', program: 'okular'), reason: '')),
        '"invoice.pdf" is open in okular. Close it, then try again.');
    expect(keepFilesProblemText('Invoice', (open: null, reason: 'No space left on device')),
        'Before "Invoice" is deleted, its files are moved to "Kept files". That didn\'t work: No space left on device. '
        'The chat and its files are still there.');
  });
}

bool _nobody(int pid) => false;
