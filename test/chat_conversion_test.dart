// Converting old-format chats (lib/data/chat_conversion.dart): every old chat becomes one chat.jsonl in its new
// folder, read back through the Dart reader (lib/data/chat_file.dart) and compared field by field before the old
// file goes. A chat that cannot be converted stays exactly as it was and is reported.
// Run: flutter test test/chat_conversion_test.dart
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:runmyai/data/attachments.dart';
import 'package:runmyai/data/chat_conversion.dart';
import 'package:runmyai/data/chat_file.dart';
import 'package:runmyai/data/chat_store.dart';
import 'package:runmyai/data/models.dart';

import 'system_paths.dart';

/// Copies the hand-made old chats (test/fixtures/old_chats/) into a fresh chats folder and returns it.
Directory _chatsCopy() {
  final dir = Directory.systemTemp.createTempSync('runmyai-convert-');
  addTearDown(() => dir.deleteSync(recursive: true));
  final from = Directory('test/fixtures/old_chats');
  for (final entity in from.listSync(recursive: true)) {
    if (entity is File) {
      final to = File('${dir.path}${entity.path.substring(from.path.length)}');
      to.parent.createSync(recursive: true);
      entity.copySync(to.path);
    }
  }
  return dir;
}

ChatFile _converted(Directory chats, String folder, String id) =>
    ChatFile.parse(
      File('${chats.path}/$folder/$id/chat.jsonl').readAsStringSync(),
    );

/// Every thinking block in a converted chat's file, as written.
List<Map<String, Object?>> _thinkingBlocks(
  Directory chats,
  String folder,
  String id,
) => [
  for (final line in File(
    '${chats.path}/$folder/$id/chat.jsonl',
  ).readAsLinesSync())
    if (line.trim().isNotEmpty)
      if (jsonDecode(line) case {'message': {'content': final List content}})
        for (final b in content)
          if (b is Map && b['type'] == 'thinking') b.cast<String, Object?>(),
];

void main() {
  group('converting old chats', () {
    test('a branched chat converts whole: edits, shown choices, convs, bookmark, stats, stopped', () {
      final chats = _chatsCopy();
      final report = convertOldChats(chats, pcId: 'pc-test');
      expect(report.failures, isEmpty);
      expect(
        report.convertedIds,
        containsAll(<String>['1001', '1002', '1003', '1004', '2001']),
      );

      final chat = _converted(chats, 'Chat', '1001');
      expect(chat.pcId, 'pc-test');
      expect(chat.formatVersion, 1);
      expect(chat.info.title, 'Branched chat');
      expect(
        chat.info.mainFolder,
        isNull,
        reason: 'the converter writes the folder defaults',
      );
      expect(chat.info.extraFolders, isEmpty);
      expect(chat.info.kind, ChatKind.chat);
      expect(
        chat.info.createdAt.millisecondsSinceEpoch,
        DateTime.utc(2026, 1, 1, 10).millisecondsSinceEpoch,
      );
      expect(
        chat.info.updatedAt.millisecondsSinceEpoch,
        DateTime.utc(2026, 1, 3, 10).millisecondsSinceEpoch,
        reason: 'the old updated time is preserved',
      );
      expect(chat.messages.map((m) => m.text), [
        'question one',
        'answer one',
        'question two',
        'answer two, cut off',
        'question two, edited',
        'answer to the edit',
        'answer two, again',
      ]);
      expect(chat.messages.map((m) => m.conv), [
        null,
        null,
        null,
        null,
        '1001-b1',
        '1001-b1',
        '1001-b2',
      ]);
      expect(chat.messages.map((m) => m.bookmark), [
        false,
        false,
        true,
        false,
        false,
        false,
        false,
      ]);
      expect(chat.messages[1].thinking, 'thinking one');
      // Pi sends earlier thinking back to the model only when the block names the field it came in.
      expect(
        _thinkingBlocks(
          chats,
          'Chat',
          '1001',
        ).map((b) => b['thinkingSignature']).toSet(),
        {'reasoning_content'},
      );
      expect(chat.messages[1].thinkingMillis, 1200);
      expect(chat.messages[1].stats?.wordsPerSecond, 9.5);
      expect(chat.messages[3].stopped, isTrue);
      expect(chat.messages[3].stats?.replyTokens, 3);
      expect(chat.messages[5].thinkingMillis, 300);
      expect(
        chat.messages[5].stats,
        isNull,
        reason: 'thinking time alone is not a stats entry',
      );
      expect(chat.messages[6].stats?.modelName, 'Model X');
      // The shown choices (original question two, its first reply) are the path the reader computes.
      expect(chat.path.messages.map((m) => m.node), [0, 1, 2, 3]);
      expect(chat.path.nextNode, 7);

      // The old file is gone, the new folder holds the chat and its (empty) files folder.
      expect(File('${chats.path}/Chat/Branched.json').existsSync(), isFalse);
      expect(File('${chats.path}/Chat/1001/chat.jsonl').existsSync(), isTrue);
      expect(Directory('${chats.path}/Chat/1001/files').existsSync(), isTrue);
      final header = (jsonDecode(
        File('${chats.path}/Chat/1001/chat.jsonl')
            .readAsStringSync()
            .split('\n')
            .first,
      ) as Map);
      expect(header['cwd'], samePath('${chats.path}/Chat/1001/files'));
    });

    test('images inline their bytes; a text attachment stays text; the stored images stay', () {
      final chats = _chatsCopy();
      final report = convertOldChats(chats, pcId: 'pc-test');
      expect(report.failures, isEmpty);

      final chat = _converted(chats, 'Chat', '1002');
      final sent = chat.messages[0];
      expect(sent.text, 'look at these');
      expect(sent.attachments.map((a) => a.name), ['photo.png', 'notes.txt']);
      final photo = sent.attachments[0];
      expect(photo.imageParts.single.data, utf8.encode('png-bytes'));
      expect(photo.imageParts.single.detail, 'high');
      expect(photo.imageParts.single.maxTokens, 1024);
      expect(photo.imageParts.single.storagePath, '1002/photo_0.png');
      expect(sent.attachments[1].extractedText, 'hello file');
      expect(File('${chats.path}/Chat/With Images.json').existsSync(), isFalse);
      expect(
        File('${chats.path}/attachments/1002/photo_0.png').existsSync(),
        isTrue,
        reason: 'the app shows them from there',
      );
    });

    test('a PDF sent as page images and one sent as text both survive', () {
      final chats = _chatsCopy();
      final report = convertOldChats(chats, pcId: 'pc-test');
      expect(report.failures, isEmpty);

      final chat = _converted(chats, 'Chat', '1003');
      final sent = chat.messages[0];
      expect(sent.text, 'read this');
      final pages = sent.attachments[0];
      expect(pages.pdfAsImages, isTrue);
      expect(
        [for (final p in pages.imageParts) utf8.decode(p.data!)],
        ['page0', 'page1x'],
      );
      expect(sent.attachments[1].extractedText, 'pdf text');
    });

    test('a Code chat lands in Projects/Default with the shared files folder and its snapshot whole', () {
      final chats = _chatsCopy();
      final report = convertOldChats(chats, pcId: 'pc-test');
      expect(report.failures, isEmpty);

      final chat = _converted(chats, 'Projects/Default', '2001');
      expect(chat.info.kind, ChatKind.code);
      expect(chat.pin, 7);
      expect(chat.info.sort, 2.5);
      expect(chat.info.modelId, 'model-y');
      expect(chat.info.contextLength, 64000);
      expect(
        chat.info.archivedAt?.millisecondsSinceEpoch,
        DateTime.utc(2026, 1, 2, 15).millisecondsSinceEpoch,
      );
      expect(chat.path.messages.map((m) => m.text), ['fix it', 'fixed']);
      expect(
        Directory('${chats.path}/Projects/Default/2001/files').existsSync(),
        isTrue,
      );
      expect(File('${chats.path}/Code/Code Chat.json').existsSync(), isFalse);
      final header = (jsonDecode(
        File('${chats.path}/Projects/Default/2001/chat.jsonl')
            .readAsStringSync()
            .split('\n')
            .first,
      ) as Map);
      expect(header['cwd'], samePath('${chats.path}/Projects/Default/2001/files'), reason: 'each Default chat works in its own folder');
    });

    test('updated is the old updated time, unless the synthesized message times pass it', () {
      final chats = _chatsCopy();
      final report = convertOldChats(chats, pcId: 'pc-test');
      expect(report.failures, isEmpty);
      // Fast.json was last updated 1 s after it was made, with three messages: the synthesized times
      // (created + node seconds) pass the old updated time, and the derived updated is theirs.
      final chat = _converted(chats, 'Chat', '1004');
      expect(
        chat.info.updatedAt.millisecondsSinceEpoch,
        DateTime.utc(2026, 1, 1, 13, 0, 2).millisecondsSinceEpoch,
      );
      expect(chat.path.messages.map((m) => m.text), ['one', 'two', 'three']);
    });

    test('an id of files is refused: it would name the files folder beside the chats (the one Default chats shared before)', () {
      final chats = _chatsCopy();
      final sharedFiles = Directory('${chats.path}/Projects/Default/files')
        ..createSync(recursive: true);
      File('${sharedFiles.path}/keep.txt').writeAsStringSync('keep me');
      File('${chats.path}/Code/Files Chat.json').writeAsStringSync(
        jsonEncode({
          'format': 1,
          'id': 'files',
          'title': 'Files chat',
          'kind': 'code',
          'created': '2026-01-01T10:00:00.000Z',
          'updated': '2026-01-01T10:00:00.000Z',
          'messages': [
            {'node': 0, 'role': 'user', 'text': 'hi'},
          ],
        }),
      );

      final report = convertOldChats(chats, pcId: 'pc-test');
      expect(report.convertedIds, isNot(contains('files')));
      expect(
        report.failures.map((f) => f.path),
        contains(samePath('${chats.path}/Code/Files Chat.json')),
      );
      expect(File('${chats.path}/Code/Files Chat.json').existsSync(), isTrue);
      expect(
        File('${sharedFiles.path}/keep.txt').readAsStringSync(),
        'keep me',
      );
      expect(File('${sharedFiles.path}/chat.jsonl').existsSync(), isFalse);
    });

    test('a retry keeps a pre-existing target folders own files; only the converters are replaced', () {
      final chats = _chatsCopy();
      final target = Directory('${chats.path}/Chat/1001')
        ..createSync(recursive: true);
      File('${target.path}/extra.txt').writeAsStringSync('not the converters');
      File('${target.path}/chat.jsonl.tmp').writeAsStringSync('stale tmp');

      final report = convertOldChats(chats, pcId: 'pc-test');
      expect(report.failures, isEmpty);
      expect(report.convertedIds, contains('1001'));
      expect(
        File('${target.path}/extra.txt').readAsStringSync(),
        'not the converters',
      );
      expect(_converted(chats, 'Chat', '1001').info.id, '1001');
    });

    test('a chat.jsonl already there (the real chat of the harness) is never replaced by a stale old file', () {
      final chats = _chatsCopy();
      final target = Directory('${chats.path}/Chat/1001')
        ..createSync(recursive: true);
      const real =
          '{"type":"session","version":3,"id":"1001"}\n{"type":"message","note":"the whole real chat"}\n';
      File('${target.path}/chat.jsonl').writeAsStringSync(real);
      final oldFiles = [
        for (final f in Directory('${chats.path}/Chat').listSync())
          if (f is File &&
              f.path.endsWith('.json') &&
              (jsonDecode(f.readAsStringSync()) as Map)['id'] == '1001')
            f.path,
      ];
      expect(oldFiles, hasLength(1));

      final report = convertOldChats(chats, pcId: 'pc-test');
      expect(report.convertedIds, isNot(contains('1001')));
      expect(
        File('${target.path}/chat.jsonl').readAsStringSync(),
        real,
        reason: 'the real chat is untouched',
      );
      expect(
        [for (final p in oldFiles) File(p).existsSync()],
        everyElement(isTrue),
        reason: 'the old file stays too',
      );
    });

    test('the converted chats still show their images', () async {
      final chats = _chatsCopy(), data = Directory.systemTemp.createTempSync('runmyai-convert-data-');
      addTearDown(() => data.deleteSync(recursive: true));
      for (var start = 0; start < 2; start++) {
        final store = await ChatStore.open(data, folder: chats);
        final photo = (await store.messages('1002')).first.attachments.first;
        final pages = (await store.messages('1003')).first.attachments.first;
        await store.close();
        final from = attachmentsDirIn(chats.path);
        expect(photo.imageParts.single.loadBytes(from), utf8.encode('png-bytes'), reason: 'start $start');
        expect([for (final p in pages.imageParts) utf8.decode(p.loadBytes(from)!)], ['page0', 'page1x'], reason: 'start $start');
      }
    });

    test('a failed conversion removes only its own files and keeps the rest of the folder', () {
      final chats = _chatsCopy();
      File('${chats.path}/Chat/Missing Image.json').writeAsStringSync(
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
          ],
        }),
      );
      final target = Directory('${chats.path}/Chat/3002')
        ..createSync(recursive: true);
      File('${target.path}/extra.txt').writeAsStringSync('keep me too');
      File('${target.path}/chat.jsonl').writeAsStringSync('stale');

      final report = convertOldChats(chats, pcId: 'pc-test');
      expect(
        report.failures.map((f) => f.path),
        contains(samePath('${chats.path}/Chat/Missing Image.json')),
      );
      expect(
        File('${target.path}/extra.txt').readAsStringSync(),
        'keep me too',
      );
      expect(
        File('${target.path}/chat.jsonl').readAsStringSync(),
        'stale',
        reason: 'a chat.jsonl that is not exactly what the conversion writes may be the real chat: it stays',
      );
      expect(target.existsSync(), isTrue);
    });

    test(
      'a chat that cannot be converted is left exactly as it was and reported',
      () {
        final chats = _chatsCopy();
        // A newer-format file, and a chat whose stored image is gone.
        File('${chats.path}/Chat/Broken.json').writeAsStringSync(
          '{"format": 2, "id": "3001", "title": "Broken", "kind": "chat",'
          ' "created": "2026-01-01T10:00:00.000Z", "updated": "2026-01-01T10:00:00.000Z", "messages": []}',
        );
        File('${chats.path}/Chat/Missing Image.json').writeAsStringSync(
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
            ],
          }),
        );

        final report = convertOldChats(chats, pcId: 'pc-test');
        expect(
          report.convertedIds,
          containsAll(<String>['1001', '1002', '1003', '1004', '2001']),
        );
        expect(
          report.failures.map((f) => f.path),
          containsAll([
            samePath('${chats.path}/Chat/Broken.json'),
            samePath('${chats.path}/Chat/Missing Image.json'),
          ]),
        );
        expect(report.failures.every((f) => f.reason.isNotEmpty), isTrue);
        // Left as they were: old files there, no new folders.
        expect(File('${chats.path}/Chat/Broken.json').existsSync(), isTrue);
        expect(
          File('${chats.path}/Chat/Missing Image.json').existsSync(),
          isTrue,
        );
        expect(Directory('${chats.path}/Chat/3001').existsSync(), isFalse);
        expect(Directory('${chats.path}/Chat/3002').existsSync(), isFalse);
      },
    );

    test('a reply cut by steering keeps its interrupted mark', () {
      final chats = _chatsCopy();
      File('${chats.path}/Chat/Steered.json').writeAsStringSync(
        jsonEncode({
          'format': 1,
          'id': '3010',
          'title': 'Steered',
          'kind': 'chat',
          'created': '2026-01-01T10:00:00.000Z',
          'updated': '2026-01-01T10:00:00.000Z',
          'messages': [
            {'node': 0, 'role': 'user', 'text': 'ask'},
            {
              'node': 1,
              'parent': 0,
              'role': 'assistant',
              'text': 'cut off',
              'interrupted': true,
            },
          ],
        }),
      );

      final report = convertOldChats(chats, pcId: 'pc-test');
      expect(report.failures, isEmpty);
      final chat = _converted(chats, 'Chat', '3010');
      expect(chat.messages.map((m) => m.interrupted), [false, true]);
    });
  });
}
