// The app's reader for a chat.jsonl (lib/data/chat_file.dart): Pi's header and entries plus the hidden runmyai-*
// custom entries become the shapes the chat list and chat screen use today (ChatInfo, ChatMessage, ChatPath).
// Run: flutter test test/chat_file_test.dart
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:runmyai/data/attachments.dart';
import 'package:runmyai/data/chat_file.dart';
import 'package:runmyai/data/models.dart';

ChatFile _read(String name) =>
    ChatFile.parse(File('test/fixtures/chat_jsonl/$name').readAsStringSync());

void main() {
  group('plain chat', () {
    test('info, messages, stats and thinking time come from the file', () {
      final chat = _read('plain.jsonl');
      expect(chat.formatVersion, 1);
      expect(chat.pcId, 'pc-1');
      final info = chat.info;
      expect(info.id, 'chat-plain');
      expect(
        info.title,
        'Renamed plain',
        reason: 'the latest session_info wins',
      );
      expect(
        info.createdAt.millisecondsSinceEpoch,
        DateTime.utc(2026, 1, 1, 10, 0, 0).millisecondsSinceEpoch,
      );
      expect(
        info.updatedAt.millisecondsSinceEpoch,
        DateTime.utc(2026, 1, 1, 10, 0, 7).millisecondsSinceEpoch,
        reason: 'the newest entry time, satellites included',
      );
      expect(info.kind, ChatKind.chat);
      expect(chat.pin, 2);
      expect(info.archivedAt, isNull);
      expect(info.sort, 1.5);
      expect(info.modelId, 'model-x');
      expect(info.contextLength, 32000);

      expect(chat.messages.map((m) => m.text), ['hello there', 'hi yourself']);
      expect(chat.messages.map((m) => m.role), [Role.user, Role.assistant]);
      expect(chat.messages.map((m) => m.node), [0, 1]);
      expect(
        chat.messages.every(
          (m) => m.version == 0 && m.versions == 1 && m.conv == null,
        ),
        isTrue,
      );
      final reply = chat.messages[1];
      expect(reply.thinking, 'let me think');
      expect(reply.thinkingMillis, 250);
      expect(reply.stopped, isFalse);
      expect(reply.stats?.wordsPerSecond, 12.5);
      expect(reply.stats?.promptTokens, 100);
      expect(reply.stats?.replyTokens, 20);
      expect(reply.stats?.totalMillis, 2000);
      expect(reply.stats?.modelName, 'Model X');
      expect(chat.path.messages.map((m) => m.text), [
        'hello there',
        'hi yourself',
      ]);
      expect(chat.path.nextNode, 2);
      expect(chat.notes, isEmpty);
    });
  });

  group('versions at a place', () {
    test('an edit and a regeneration are versions; without a shown choice the newest is shown', () {
      final chat = _read('versions.jsonl');
      expect(chat.messages.map((m) => m.text), [
        'question one',
        'answer one',
        'question two',
        'answer two',
        'question two, edited',
        'answer to the edit',
        'answer two, again',
      ]);
      expect(chat.messages.map((m) => m.node), [0, 1, 2, 3, 4, 5, 6]);
      expect(chat.messages.map((m) => (m.version, m.versions)).toList(), [
        (0, 1),
        (0, 1),
        (0, 2),
        (0, 2),
        (1, 2),
        (0, 1),
        (1, 2),
      ]);
      expect(chat.path.messages.map((m) => m.text), [
        'question one',
        'answer one',
        'question two, edited',
        'answer to the edit',
      ]);
      expect(chat.path.messages.map((m) => m.node), [0, 1, 4, 5]);
      expect(chat.path.nextNode, 7);
    });

    test('the shown choice per place wins, latest over the whole file', () {
      final chat = _read('shown.jsonl');
      expect(chat.path.messages.map((m) => m.text), [
        'question one',
        'answer one',
        'question two',
        'answer two',
      ]);
      expect(chat.path.messages.map((m) => m.node), [0, 1, 2, 3]);
      expect(chat.path.nextNode, 7);
    });
  });

  group('branch conversation ids', () {
    test('effective conv is the branch at the deepest ancestor-or-self, null on the base branch', () {
      final chat = _read('branches.jsonl');
      expect(chat.messages.map((m) => m.conv), [
        null,
        null,
        null,
        'chat-branches-b1',
        'chat-branches-b1',
        'chat-branches-b1',
        'chat-branches-b2',
      ]);
      expect(chat.path.messages.map((m) => m.text), [
        'question one',
        'answer one',
        'question two, edited',
        'answer to the edit',
        'third question',
      ]);
      expect(chat.path.messages.last.conv, 'chat-branches-b1');
    });
  });

  group('bookmarks and stats', () {
    test('a bookmark label sets, a label with no name clears, another label is ignored', () {
      final chat = _read('bookmarks.jsonl');
      expect(chat.messages.map((m) => m.bookmark), [true, false, false, false]);
    });

    test('a stopped reply keeps its partial stats; a reply without a stats entry has none', () {
      final chat = _read('stats.jsonl');
      final stopped = chat.messages[1];
      expect(stopped.stopped, isTrue, reason: 'stopReason aborted');
      expect(stopped.thinking, 'was thinking');
      expect(stopped.stats?.replyTokens, 5);
      expect(stopped.stats?.wordsPerSecond, isNull);
      expect(stopped.thinkingMillis, isNull);
      final plain = chat.messages[3];
      expect(plain.stopped, isFalse);
      expect(plain.stats, isNull);
      expect(plain.thinkingMillis, isNull);
    });
  });

  group('images', () {
    test('attachment blocks leave the text; image bytes, detail and maxTokens come from the message parts', () {
      final chat = _read('images.jsonl');
      final sent = chat.messages[0];
      expect(sent.text, 'look at these');
      expect(sent.attachments.map((a) => a.name), ['notes.txt', 'photo.png']);
      expect(sent.attachments[0].extractedText, 'hello file');
      final photo = sent.attachments[1];
      expect(photo.imageParts, hasLength(2));
      expect(photo.imageParts[0].data, [1, 2, 3]);
      expect(
        photo.imageParts[0].detail,
        'high',
        reason: 'the message part wins over the saved default',
      );
      expect(photo.imageParts[0].maxTokens, 1024);
      expect(photo.imageParts[0].width, 10);
      expect(photo.imageParts[0].estimatedTokens, 1024);
      expect(photo.imageParts[1].data, [4, 5]);
      expect(photo.imageParts[1].detail, 'low');
      expect(
        photo.imageParts[1].maxTokens,
        512,
        reason: 'the saved part record, when the message part has none',
      );
      expect(sent.attachments[1].kind, AttachmentKind.image);
    });
  });

  group('interleaved entries', () {
    test('custom and other entries between messages do not move a message\'s place; malformed lines are skipped', () {
      final chat = _read('interleaved.jsonl');
      expect(chat.path.messages.map((m) => m.text), [
        'question one',
        'answer one',
        'question two',
        'answer two',
      ]);
      expect(chat.path.messages.map((m) => m.node), [0, 1, 2, 3]);
      expect(chat.messages[1].stats?.replyTokens, 42);
      expect(chat.messages[1].thinkingMillis, 900);
      // The chat snapshot at the end of the file wins over the whole file, not only the shown path.
      expect(chat.info.kind, ChatKind.code);
      expect(chat.pin, 5);
      expect(
        chat.info.archivedAt?.millisecondsSinceEpoch,
        DateTime.utc(2026, 1, 2, 10, 0, 0).millisecondsSinceEpoch,
      );
      expect(chat.info.modelId, 'model-y');
      expect(chat.info.contextLength, 64000);
      expect(
        chat.info.updatedAt.millisecondsSinceEpoch,
        DateTime.utc(2026, 1, 1, 10, 0, 11).millisecondsSinceEpoch,
      );
    });
  });

  group('half replies', () {
    test(
      'partial deltas after a crash are joined and shown as a stopped reply',
      () {
        final chat = _read('partial.jsonl');
        expect(
          chat.messages,
          hasLength(3),
          reason: 'the half reply is no entry of its own',
        );
        expect(chat.path.messages.map((m) => m.text), [
          'question one',
          'answer one',
          'question two',
          'half reply',
        ]);
        final half = chat.path.messages.last;
        expect(half.role, Role.assistant);
        expect(half.thinking, 'thinking');
        expect(half.stopped, isTrue);
        expect(half.node, 3);
        expect((half.version, half.versions), (0, 1));
        expect(half.stats, isNull);
        expect(chat.path.nextNode, 4);
      },
    );

    test('only the latest run of partial deltas is joined: a restarted seq drops the earlier crashing attempt', () {
      final chat = _read('partial-two-runs.jsonl');
      final half = chat.path.messages.last;
      expect(half.text, 'second try');
      expect(half.thinking, 'two again');
      expect(half.stopped, isTrue);
    });

    test('partials of a finished turn add nothing, stopped or not', () {
      final chat = _read('partial-finished.jsonl');
      expect(chat.messages, hasLength(4));
      expect(chat.path.messages.map((m) => m.text), [
        'question one',
        'final one',
        'question two',
        'cut off',
      ]);
      expect(chat.path.messages.map((m) => m.stopped), [
        false,
        false,
        false,
        true,
      ]);
      expect(chat.path.nextNode, 4);
    });
  });

  group('info-only parse and tree edges', () {
    test('parseInfo reads the chat info and pin without the messages', () {
      final info = ChatFile.parseInfo(
        File('test/fixtures/chat_jsonl/plain.jsonl').readAsStringSync(),
      );
      expect(info.info.id, 'chat-plain');
      expect(info.info.title, 'Renamed plain');
      expect(info.pin, 2);
      expect(info.formatVersion, 1);
      expect(info.pcId, 'pc-1');
      expect(
        () => ChatFile.parseInfo(
          File('test/fixtures/chat_jsonl/newer.jsonl').readAsStringSync(),
        ),
        throwsA(isA<ChatFileTooNewException>()),
      );
    });

    test('parents and shown choices per place are exposed for the index', () {
      final versions = _read('versions.jsonl');
      expect(versions.parents, [null, 0, 1, 2, 1, 4, 2]);
      expect(versions.shownByPlace, isEmpty);
      final shown = _read('shown.jsonl');
      expect(shown.parents, [null, 0, 1, 2, 1, 4, 2]);
      expect(shown.shownByPlace, {1: 2, 2: 3});
    });

    test('a shown choice for the start (parent null) is keyed by null', () {
      final chat = ChatFile.parse([
        '{"type":"session","version":3,"id":"chat-start","timestamp":"2026-01-01T10:00:00.000Z","cwd":"/files"}',
        '{"type":"custom","id":"h1","parentId":null,"timestamp":"2026-01-01T10:00:01.000Z",'
            '"customType":"runmyai-header","data":{"formatVersion":1,"pcId":"pc-1"}}',
        '{"type":"message","id":"u1","parentId":"h1","timestamp":"2026-01-01T10:00:02.000Z",'
            '"message":{"role":"user","content":"hi","timestamp":0}}',
        '{"type":"message","id":"u2","parentId":"h1","timestamp":"2026-01-01T10:00:03.000Z",'
            '"message":{"role":"user","content":"hi again","timestamp":0}}',
        '{"type":"custom","id":"sh1","parentId":"u2","timestamp":"2026-01-01T10:00:04.000Z",'
            '"customType":"runmyai-shown","data":{"parent":null,"child":"u1"}}',
      ].join('\n'));
      expect(chat.shownByPlace, {null: 0});
      expect(chat.path.messages.single.text, 'hi');
    });

    test(
      'without decoding images the parts keep their records but carry no bytes',
      () {
        final chat = ChatFile.parse(
          File('test/fixtures/chat_jsonl/images.jsonl').readAsStringSync(),
          decodeImages: false,
        );
        final parts = chat.messages[0].attachments[1].imageParts;
        expect(parts, hasLength(2));
        expect(parts.every((p) => p.data == null), isTrue);
        expect(parts[0].detail, 'high');
        expect(parts[0].maxTokens, 1024);
        expect(parts[1].maxTokens, 512);
      },
    );
  });

  group('folders in the snapshot', () {
    test('main and extra folders are read; absent means none (a Default / Chat chat)', () {
      final chat = ChatFile.parse([
        '{"type":"session","version":3,"id":"chat-folders","timestamp":"2026-01-01T10:00:00.000Z","cwd":"/files"}',
        '{"type":"custom","id":"h1","parentId":null,"timestamp":"2026-01-01T10:00:01.000Z",'
          '"customType":"runmyai-header","data":{"formatVersion":1,"pcId":"pc-1"}}',
        '{"type":"custom","id":"s1","parentId":"h1","timestamp":"2026-01-01T10:00:02.000Z",'
          '"customType":"runmyai-chat","data":{"kind":"code","pin":null,"archivedAt":null,"sort":null,'
          '"modelFileId":null,"contextLength":null,"mainFolder":"/work/proj","extraFolders":["/work/other"]}}',
        '{"type":"message","id":"u1","parentId":"s1","timestamp":"2026-01-01T10:00:03.000Z",'
          '"message":{"role":"user","content":"hi","timestamp":0}}',
      ].join('\n'));
      expect(chat.info.mainFolder, '/work/proj');
      expect(chat.info.extraFolders, ['/work/other']);

      final plain = _read('plain.jsonl');
      expect(plain.info.mainFolder, isNull);
      expect(plain.info.extraFolders, isEmpty);
    });
  });

  group('damaged note and format guard', () {
    test('the damaged note is kept with the message it follows', () {
      final chat = _read('damaged.jsonl');
      expect(chat.notes, hasLength(1));
      expect(
        chat.notes.single.text,
        '(one message in this chat was damaged and could not be read)',
      );
      expect(chat.notes.single.afterNode, 1);
      expect(chat.path.messages.map((m) => m.text), [
        'question one',
        'answer one',
        'question two',
        'answer two',
      ]);
    });

    test('a newer formatVersion is reported and not parsed', () {
      expect(
        () => _read('newer.jsonl'),
        throwsA(
          isA<ChatFileTooNewException>().having(
            (e) => e.formatVersion,
            'formatVersion',
            2,
          ),
        ),
      );
    });

    test('a missing formatVersion reads as 1, and a file with no header is unreadable', () {
      final chat = ChatFile.parse(
        [
          '{"type":"session","version":3,"id":"chat-bare","timestamp":"2026-01-01T10:00:00.000Z","cwd":"/files"}',
          '{"type":"message","id":"u1","parentId":null,"timestamp":"2026-01-01T10:00:01.000Z",'
              '"message":{"role":"user","content":"hi","timestamp":0}}',
        ].join('\n'),
      );
      expect(chat.formatVersion, 1);
      expect(chat.pcId, isNull);
      expect(chat.info.title, '');
      expect(chat.path.messages.single.text, 'hi');
      expect(
        () => ChatFile.parse('not json\n{"type":"message"}'),
        throwsFormatException,
      );
      expect(() => ChatFile.parse(''), throwsFormatException);
    });
  });

  group('bash runs', () {
    test('! commands surface as bashRuns, not messages, placed after the message they follow', () {
      final chat = _read('bash.jsonl');
      expect(chat.messages.map((m) => m.text), ['first question', 'done']);
      expect(chat.messages.map((m) => m.node), [0, 1], reason: 'bash entries take no node');
      expect(chat.path.messages.map((m) => m.text), ['first question', 'done']);

      final runs = chat.bashRuns;
      expect(runs, hasLength(2));
      expect(runs[0].command, 'echo hi');
      expect(runs[0].output, 'hi\n');
      expect(runs[0].exitCode, 0);
      expect(runs[0].cancelled, isFalse);
      expect(runs[0].placeNode, 0);
      expect(runs[1].command, 'sleep 30');
      expect(runs[1].exitCode, isNull);
      expect(runs[1].cancelled, isTrue);
      expect(runs[1].placeNode, 1);
      expect(chat.path.bashRuns, runs);
    });
  });
}
