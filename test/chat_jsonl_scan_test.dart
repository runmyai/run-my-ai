// The chat index learning chat.jsonl (lib/data/chat_db.dart scanFiles) and converting old chats at start
// (lib/data/chat_store.dart): converted chats are indexed from their chat.jsonl, a chat that failed conversion
// still shows through the legacy file (and is named as a legacy, read-only chat), and the index never writes a
// chat.jsonl back.
// Run: flutter test test/chat_jsonl_scan_test.dart
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:runmyai/data/chat_db.dart';
import 'package:runmyai/data/chat_store.dart';
import 'package:runmyai/data/models.dart';

import 'system_paths.dart';

/// A chats folder holding the given chat.jsonl fixtures at index paths ("Chat/id/chat.jsonl" etc.).
Directory _chatsWithJsonl(Map<String, String> files) {
  final dir = Directory.systemTemp.createTempSync('runmyai-jsonl-scan-');
  addTearDown(() => dir.deleteSync(recursive: true));
  final chats = Directory('${dir.path}/chats')..createSync(recursive: true);
  for (final MapEntry(key: path, value: fixture) in files.entries) {
    final file = File('${chats.path}/$path')
      ..parent.createSync(recursive: true);
    file.writeAsStringSync(
      File('test/fixtures/chat_jsonl/$fixture').readAsStringSync(),
    );
  }
  return dir;
}

void main() {
  group('scanFiles reads chat.jsonl', () {
    test('a Chat chat and a Projects/Default chat are indexed from their files, in their sections', () {
      final dir = _chatsWithJsonl({
        'Chat/chat-versions/chat.jsonl': 'versions.jsonl',
        'Projects/Default/chat-plain/chat.jsonl': 'plain.jsonl',
        'Chat/chat-newer/chat.jsonl': 'newer.jsonl',
      });
      final db = ChatDb.open(dir, Directory('${dir.path}/chats'));

      final byId = {for (final c in db.chats()) c.id: c};
      expect(byId.keys, {
        'chat-versions',
        'chat-plain',
      }, reason: 'the newer-format file is left out');
      expect(byId['chat-versions']!.kind, ChatKind.chat);
      expect(byId['chat-versions']!.title, 'Versions');
      expect(byId['chat-plain']!.kind, ChatKind.code);
      expect(byId['chat-plain']!.title, 'Renamed plain');
      expect(db.unreadable, ['Chat/chat-newer/chat.jsonl']);

      final path = db.path('chat-versions');
      expect(path.messages.map((m) => m.text), [
        'question one',
        'answer one',
        'question two, edited',
        'answer to the edit',
      ]);
      expect(path.messages.map((m) => m.node), [0, 1, 4, 5]);
      expect(path.nextNode, 7);
      // The pin from the snapshot is in the index.
      expect(db.pins(), ['chat-plain']);
      db.close();
    });

    test('folders ride the index: from the snapshot, and from a legacy file that carries them', () {
      final dir = _chatsWithJsonl({'Projects/Default/chat-plain/chat.jsonl': 'plain.jsonl'});
      // Give the scanned copy a snapshot with folders (Chat-kind extras ride along too).
      final file = File('${dir.path}/chats/Projects/Default/chat-plain/chat.jsonl');
      final lines = file.readAsStringSync().split('\n');
      lines[2] = lines[2].replaceFirst('"contextLength":32000}', '"contextLength":32000,"mainFolder":"/work/proj",'
          '"extraFolders":["/work/other","/work/third"]}');
      file.writeAsStringSync(lines.join('\n'));

      final db = ChatDb.open(dir, Directory('${dir.path}/chats'));
      final chat = db.chats().single;
      expect(chat.mainFolder, '/work/proj');
      expect(chat.extraFolders, ['/work/other', '/work/third']);
      db.close();
      // (A legacy file without the fields imports with none, as before.)
      final dir2 = Directory.systemTemp.createTempSync('runmyai-jsonl-legacy-');
      addTearDown(() => dir2.deleteSync(recursive: true));
      final legacyDir = Directory('${dir2.path}/chats/Chat')..createSync(recursive: true);
      File('${legacyDir.path}/Old.json').writeAsStringSync(
          '{"format":1,"id":"old1","title":"Old","kind":"chat","created":"2026-01-01T10:00:00.000Z",'
          '"updated":"2026-01-01T10:00:00.000Z","mainFolder":null,"extraFolders":["/work/x"],"messages":[]}');
      final db2 = ChatDb.open(dir2, Directory('${dir2.path}/chats'));
      final old = db2.chats().single;
      expect(old.mainFolder, isNull);
      expect(old.extraFolders, ['/work/x']);
      db2.close();
    });

    test('the index never writes a chat.jsonl chat back as a legacy file', () {
      final dir = _chatsWithJsonl({
        'Chat/chat-plain/chat.jsonl': 'plain.jsonl',
      });
      final file = File('${dir.path}/chats/Chat/chat-plain/chat.jsonl');
      final before = file.readAsStringSync();
      final db = ChatDb.open(dir, Directory('${dir.path}/chats'));
      db.addMessage(
        'chat-plain',
        2,
        const ChatMessage(Role.user, 'index only'),
      );
      db.close();

      expect(
        file.readAsStringSync(),
        before,
        reason: 'the harness is the only writer of chat.jsonl',
      );
      expect(
        File('${dir.path}/chats/Chat/Renamed plain.json').existsSync(),
        isFalse,
      );
    });
  });

  group('conversion at start', () {
    test('old chats convert before the index is built; a failed one shows as legacy and is retried', () async {
      final dir = Directory.systemTemp.createTempSync('runmyai-convert-start-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final chats = Directory('${dir.path}/chats/Chat')
        ..createSync(recursive: true);
      // A convertable old chat (the branched fixture) and one whose stored image is gone.
      File('test/fixtures/old_chats/Chat/Branched.json')
          .copySync('${chats.path}/Branched.json');
      File('${chats.path}/Missing Image.json').writeAsStringSync(
        jsonEncode({
          'format': 1,
          'id': '3002',
          'title': 'Missing image',
          'kind': 'chat',
          'created': '2026-01-01T10:00:00.000Z',
          'updated': '2026-01-01T10:00:00.000Z',
          'messages': [
            {
              'node': 0,
              'role': 'user',
              'text': 'see',
              'attachments': [
                {
                  'id': 'a',
                  'name': 'gone.png',
                  'kind': 'image',
                  'mimeType': 'image/png',
                  'sizeBytes': 3,
                  'imageParts': [
                    {
                      'mimeType': 'image/png',
                      'width': 1,
                      'height': 1,
                      'estimatedTokens': 1,
                      'storagePath': '3002/gone.png',
                    },
                  ],
                },
              ],
            },
            {'node': 1, 'parent': 0, 'role': 'assistant', 'text': 'sad'},
          ],
        }),
      );

      var store = await ChatStore.open(dir);
      expect(
        File('${chats.path}/Branched.json').existsSync(),
        isFalse,
        reason: 'converted at start',
      );
      expect(
        File('${dir.path}/chats/Chat/1001/chat.jsonl').existsSync(),
        isTrue,
      );
      expect([
        for (final c in store.chats) c.id,
      ], containsAll(<String>['1001', '3002']));
      expect(store.legacyChats, [
        '3002',
      ], reason: 'shown through its legacy file, read-only');
      expect(store.conversionFailures.map((f) => f.path), samePath([
        File('${chats.path}/Missing Image.json').path,
      ]));
      final persisted = File('${dir.path}/conversion-failures.json');
      expect(persisted.existsSync(), isTrue);
      expect(
        (jsonDecode(persisted.readAsStringSync()) as List).single['path'],
        samePath('${chats.path}/Missing Image.json'),
      );
      expect((await store.messages('3002')).map((m) => m.text), ['see', 'sad']);
      expect((await store.messages('1001')).map((m) => m.text), [
        'question one',
        'answer one',
        'question two',
        'answer two, cut off',
      ]);
      await store.close();

      // The stored image appears: the next start converts it and retires the failure.
      final stored = Directory('${dir.path}/chats/attachments/3002')
        ..createSync(recursive: true);
      File('${stored.path}/gone.png').writeAsStringSync('here now');
      store = await ChatStore.open(dir);
      expect(store.legacyChats, isEmpty);
      expect(store.conversionFailures, isEmpty);
      expect(File('${chats.path}/Missing Image.json').existsSync(), isFalse);
      expect((jsonDecode(persisted.readAsStringSync()) as List), isEmpty);
      await store.close();
    });
  });
}
