// The app's reader for a chat.jsonl (lib/data/chat_file.dart): Pi's header and entries plus the hidden runmyai-*
// custom entries become the shapes the chat list and chat screen use today (ChatInfo, ChatMessage, ChatPath).
// Run: flutter test test/chat_file_test.dart
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:runmyai/data/attachments.dart';
import 'package:runmyai/data/chat_file.dart';
import 'package:runmyai/data/models.dart';
import 'package:runmyai/ui/step_block.dart';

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
        DateTime.utc(2026, 1, 1, 10, 0, 5).millisecondsSinceEpoch,
        reason: 'the newest message, not the rename and the records after it',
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

  group('wrong-typed fields', () {
    test('the reader never throws: bad fields are absent, good entries still parse', () {
      String entry(String id, String parent, String ts, String message) =>
          '{"type":"message","id":"$id","parentId":"$parent","timestamp":"$ts","message":$message}';
      final source = [
        '{"type":"session","version":3,"id":"chat-wrong","timestamp":"2026-01-01T10:00:00.000Z","cwd":"/x"}',
        '{"type":"session_info","id":"si1","parentId":"chat-wrong","timestamp":"2026-01-01T10:00:01.000Z","name":42}',
        '{"type":"custom","id":"s1","parentId":null,"timestamp":"2026-01-01T10:00:01.000Z","customType":"runmyai-chat","data":{"kind":"chat"}}',
        // A message entry with no id at all: skipped, not fatal.
        '{"type":"message","parentId":"s1","timestamp":"2026-01-01T10:00:02.000Z","message":{"role":"user","content":"ghost","timestamp":1}}',
        entry('u1', 's1', '2026-01-01T10:00:03.000Z', '{"role":"user","content":"question","timestamp":1767266402000}'),
        entry(
          'a1',
          'u1',
          '2026-01-01T10:00:04.000Z',
          '{"role":"assistant","content":[{"type":"toolCall","id":42,"name":true,"arguments":{"path":"notes.txt"}}],'
              '"api":"openai-completions","provider":"tokenwing","model":"m","stopReason":"toolUse","timestamp":1767266403000}',
        ),
        entry(
          'r1',
          'a1',
          '2026-01-01T10:00:05.000Z',
          '{"role":"toolResult","toolCallId":42,"toolName":"read","content":[{"type":"text","text":"body"}],"isError":false,"timestamp":1767266404000}',
        ),
        entry(
          'a2',
          'r1',
          '2026-01-01T10:00:06.000Z',
          '{"role":"assistant","content":[{"type":"text","text":"done"}],"api":"openai-completions","provider":"tokenwing","model":"m","stopReason":"stop","timestamp":1767266405000}',
        ),
        entry(
          'b1',
          'a2',
          '2026-01-01T10:00:07.000Z',
          '{"role":"bashExecution","command":42,"output":[1,2],"exitCode":"x","timestamp":1767266406000}',
        ),
      ].join('\n');

      final chat = ChatFile.parse(source);
      expect(chat.info.title, '', reason: 'a numeric session_info name is absent, not fatal');
      expect(chat.path.messages.map((m) => m.text), containsAll(['question', 'done']));
      expect(chat.path.bashRuns.single.command, '');
      expect(chat.path.bashRuns.single.output, '');
      expect(chat.path.bashRuns.single.exitCode, isNull);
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

    test('the thinking its last reply ran with; a change nothing ran with yet does not count', () {
      String engine(String id, String thinking) =>
          '{"type":"custom","id":"$id","parentId":null,"timestamp":"2026-01-01T00:00:00.000Z",'
          '"customType":"tokenwing-engine","data":{"baseUrl":"http://x","conversationId":"c"$thinking}}';
      String reply(String id) =>
          '{"type":"message","id":"$id","parentId":null,"timestamp":"2026-01-01T00:00:00.000Z",'
          '"message":{"role":"assistant","content":[{"type":"text","text":"ok"}]}}';
      String? ran(List<String> lines) => ChatFile.parse(
        ['{"type":"session","version":3,"id":"s","timestamp":"2026-01-01T00:00:00.000Z","cwd":"/"}', ...lines].join('\n'),
      ).ranThinking;
      final low = engine('e1', ',"thinking":{"enabled":true,"effort":"low"}');
      expect(ran([low, reply('a1')]), 'low');
      expect(ran([low, reply('a1'), engine('e2', ',"thinking":{"enabled":false}')]), 'low');
      expect(ran([low, reply('a1'), engine('e2', ',"thinking":{"enabled":false}'), reply('a2')]), 'off');
      expect(ran([engine('e1', ',"thinking":{"enabled":true}'), reply('a1')]), 'on');
      expect(ran([engine('e1', ''), reply('a1')]), isNull);
      expect(ran([reply('a1')]), isNull);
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
        DateTime.utc(2026, 1, 1, 10, 0, 10).millisecondsSinceEpoch,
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

    test('a paused reply a Resume continued is no version of its own: no "1/2", the continued one is shown', () {
      final chat = ChatFile.parse(resumedChatLines.join('\n'));
      // Both stay in the messages for the node numbers (the harness counts every message entry) ...
      expect(chat.messages.map((m) => m.node), [0, 1, 2]);
      expect(chat.resumedNodes, {1});
      // ... but the paused one is no version at the place.
      expect(chat.path.messages.map((m) => m.text), ['tell me a story', 'Once upon a time there was a fox.']);
      expect(chat.path.messages.map((m) => (m.version, m.versions)).toList(), [(0, 1), (0, 1)]);
      expect(chat.path.messages.last.stopped, isFalse);
      expect(chat.messages[2].versions, 1);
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

  group('password entered line', () {
    test('a password-entered custom entry shows as a note line after its message', () {
      final chat = _read('password-entered.jsonl');
      expect(chat.path.messages.map((m) => m.text), [
        'question one',
        'answer one',
        'Password entered',
        'question two',
        'answer two',
      ]);
      final line = chat.path.messages[2];
      expect(line.note, isTrue);
      expect(line.node, isNull, reason: 'display-only: no place of its own');
      expect(chat.path.messages.where((m) => m.note), hasLength(1));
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

    test('compaction and failed-compaction entries surface as notes where they sit', () {
      final chat = ChatFile.parse(
        [
          '{"type":"session","version":3,"id":"chat-compact","timestamp":"2026-01-01T10:00:00.000Z","cwd":"/files"}',
          '{"type":"message","id":"u1","parentId":null,"timestamp":"2026-01-01T10:00:01.000Z","message":{"role":"user","content":"question one","timestamp":0}}',
          '{"type":"message","id":"a1","parentId":"u1","timestamp":"2026-01-01T10:00:02.000Z","message":{"role":"assistant","content":[{"type":"text","text":"answer one"}],"stopReason":"stop","timestamp":0}}',
          '{"type":"compaction","id":"c1","parentId":"a1","timestamp":"2026-01-01T10:00:03.000Z","summary":"The earlier part summary.","firstKeptEntryId":"u2","tokensBefore":42000}',
          '{"type":"custom","id":"f1","parentId":"c1","timestamp":"2026-01-01T10:00:04.000Z","customType":"runmyai-compact-failed","data":{"reason":"the model returned nothing"}}',
          '{"type":"message","id":"u2","parentId":"f1","timestamp":"2026-01-01T10:00:05.000Z","message":{"role":"user","content":"question two","timestamp":0}}',
          '{"type":"message","id":"a2","parentId":"u2","timestamp":"2026-01-01T10:00:06.000Z","message":{"role":"assistant","content":[{"type":"text","text":"answer two"}],"stopReason":"stop","timestamp":0}}',
        ].join('\n'),
      );
      expect(chat.notes, hasLength(2));
      expect([chat.notes[0].compacted, chat.notes[0].text, chat.notes[0].afterNode], [true, 'Compacted', 1]);
      expect(chat.notes[1].compacted, isFalse);
      expect(chat.notes[1].text, "Couldn't compact: the model returned nothing");
      expect(chat.path.messages.map((m) => m.text), ['question one', 'answer one', 'question two', 'answer two']);
    });

    test('one line per compaction: shortened messages in a row, with or without a summary; a failed one has none', () {
      String at(String id, String parent, String rest) =>
          '{"id":"$id","parentId":${parent.isEmpty ? 'null' : '"$parent"'},"timestamp":"2026-01-01T10:00:00.000Z",$rest}';
      String say(String role, String text) =>
          '"type":"message","message":{"role":"$role","content":[{"type":"text","text":"$text"}],"stopReason":"stop","timestamp":0}';
      const cut = '"type":"context_edit","targetId":"a1","replacement":{"content":[{"type":"text","text":"short"}]}';
      final chat = ChatFile.parse(
        [
          '{"type":"session","version":3,"id":"c","timestamp":"2026-01-01T10:00:00.000Z","cwd":"/files"}',
          at('u1', '', say('user', 'one')),
          at('a1', 'u1', say('assistant', 'answer one')),
          at('e1', 'a1', cut),
          at('e2', 'e1', cut),
          at('u2', 'e2', say('user', 'two')),
          at('a2', 'u2', say('assistant', 'answer two')),
          at('e3', 'a2', cut),
          at('c1', 'e3', '"type":"compaction","summary":"S","firstKeptEntryId":"u2","tokensBefore":9'),
          at('u3', 'c1', say('user', 'three')),
          at('a3', 'u3', say('assistant', 'answer three')),
          // (a reply left out because it filled the context is no compaction)
          at('e4', 'a3', '"type":"context_edit","targetId":"a3","replacement":null'),
          at('f1', 'e4', '"type":"custom","customType":"runmyai-compact-failed","data":{"reason":"why"}'),
          at('e5', 'f1', cut),
        ].join('\n'),
      );
      expect([for (final n in chat.notes) (n.text, n.afterNode)], [('Compacted', 1), ('Compacted', 3), ("Couldn't compact: why", 5)]);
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

  group('thinking time of a reopened turn', () {
    test('a thinking-only reply keeps its saved thinking time in the step span', () {
      final chat = ChatFile.parse([
        '{"type":"session","version":3,"id":"c","timestamp":"2026-01-01T10:00:00.000Z","cwd":"/files"}',
        '{"type":"custom","id":"h1","parentId":null,"timestamp":"2026-01-01T10:00:01.000Z",'
            '"customType":"runmyai-header","data":{"formatVersion":1,"pcId":"pc-1"}}',
        '{"type":"message","id":"u1","parentId":"h1","timestamp":"2026-01-01T10:00:02.000Z",'
            '"message":{"role":"user","content":"hi","timestamp":0}}',
        '{"type":"message","id":"a1","parentId":"u1","timestamp":"2026-01-01T10:00:20.000Z",'
            '"message":{"role":"assistant","content":[{"type":"thinking","thinking":"hmm"},{"type":"text","text":"ok"}]}}',
        '{"type":"custom","id":"st1","parentId":"a1","timestamp":"2026-01-01T10:00:21.000Z",'
            '"customType":"runmyai-reply-stats","data":{"entryId":"a1","stats":{"replyTokens":5},"thinkingMillis":12000}}',
      ].join('\n'));
      final steps = chat.turnSteps.values.single;
      expect(stepDoneLine(steps), startsWith('Worked for 12 s'));
    });

    test('a step counts from when the model began to write it, in the block it belongs to', () {
      // Thinks 2-10 s, says a line at 10-12 s, writes a file 12-372 s; it is saved at once.
      final start = DateTime.utc(2026, 1, 1, 10).millisecondsSinceEpoch;
      List<String> lines(String partsMs) => [
        '{"type":"session","version":3,"id":"c","timestamp":"2026-01-01T10:00:00.000Z","cwd":"/files"}',
        '{"type":"message","id":"u1","parentId":null,"timestamp":"2026-01-01T10:00:00.000Z",'
            '"message":{"role":"user","content":"hi","timestamp":0}}',
        '{"type":"message","id":"a1","parentId":"u1","timestamp":"2026-01-01T10:06:12.000Z",'
            '"message":{"role":"assistant","content":[{"type":"thinking","thinking":"hmm"},{"type":"text","text":"Now the game."},'
            '{"type":"toolCall","id":"w1","name":"write","arguments":{"path":"Game.ts","content":"x"}}],'
            '"timestamp":$start,"durationMs":372000$partsMs}}',
        '{"type":"message","id":"r1","parentId":"a1","timestamp":"2026-01-01T10:06:13.000Z",'
            '"message":{"role":"toolResult","toolCallId":"w1","toolName":"write","content":[{"type":"text","text":"ok"}]}}',
        '{"type":"message","id":"a2","parentId":"r1","timestamp":"2026-01-01T10:06:20.000Z",'
            '"message":{"role":"assistant","content":[{"type":"text","text":"Done."}],"timestamp":0}}',
      ];
      List<String?> done(String partsMs) =>
          [for (final steps in ChatFile.parse(lines(partsMs).join('\n')).turnSteps.values) stepDoneLine(steps)];
      expect(done(',"partsMs":[2000,10000,12000]'), ['Worked for 8 s', 'Worked for 6 min 1 s · wrote 1']);
      // A chat file from before the times were kept.
      expect(done(''), ['Worked for 1 s', 'Worked for 1 s · wrote 1']);
    });
  });

  test('a chat is as old as its newest message: a rename, pin or move does not count, an unarchiving does', () {
    Map<String, Object?> entry(String type, int day, [Map<String, Object?> more = const {}]) =>
        {'type': type, 'id': 'e$day', 'timestamp': '2026-11-${'$day'.padLeft(2, '0')}T10:00:00.000Z', ...more};
    Map<String, Object?> meta(int day, Map<String, Object?> data) =>
        entry('custom', day, {'customType': 'runmyai-chat', 'data': {'kind': 'chat', ...data}});
    int dayOf(List<Map<String, Object?>> entries) =>
        ChatFile.parse(entries.map(jsonEncode).join('\n')).info.updatedAt.toUtc().day;
    final chat = [
      entry('session', 1, {'id': 'x'}),
      entry('message', 2, {'message': {'role': 'user', 'content': 'hi'}}),
      entry('session_info', 3, {'name': 'New name'}),
      meta(4, {'pin': 0}),
      meta(5, {'sort': 2.0}),
      meta(6, {'archivedAt': '2026-11-06T10:00:00.000Z'}),
    ];
    expect(dayOf(chat), 2);
    expect(dayOf([...chat, meta(7, {'archivedAt': null})]), 7);
    expect(dayOf([...chat, meta(7, {'archivedAt': null}), meta(8, {'pin': 1})]), 7);
  });
}

/// A chat whose reply was paused after "Once upon a time" and resumed: the paused message stays in the file, the
/// continued one is a new message at the same place, shown, and a runmyai-resumed entry names the paused one.
const resumedChatLines = [
  '{"type":"session","version":3,"id":"chat-r","timestamp":"2026-01-01T10:00:00.000Z","cwd":"/files"}',
  '{"type":"message","id":"u1","parentId":null,"timestamp":"2026-01-01T10:00:01.000Z",'
      '"message":{"role":"user","content":"tell me a story","timestamp":0}}',
  '{"type":"message","id":"a1","parentId":"u1","timestamp":"2026-01-01T10:00:02.000Z",'
      '"message":{"role":"assistant","content":[{"type":"text","text":"Once upon a time"}],"stopReason":"aborted","timestamp":0}}',
  '{"type":"message","id":"a2","parentId":"u1","timestamp":"2026-01-01T10:00:03.000Z",'
      '"message":{"role":"assistant","content":[{"type":"text","text":"Once upon a time there was a fox."}],"stopReason":"stop","timestamp":0}}',
  '{"type":"custom","id":"s1","parentId":"a2","timestamp":"2026-01-01T10:00:04.000Z",'
      '"customType":"runmyai-shown","data":{"parent":"u1","child":"a2"}}',
  '{"type":"custom","id":"r1","parentId":"s1","timestamp":"2026-01-01T10:00:05.000Z",'
      '"customType":"runmyai-resumed","data":{"entryId":"a1"}}',
];
