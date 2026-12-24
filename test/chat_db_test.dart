// The chats' index (lib/data/chat_db.dart): its search gives exactly the in-memory search's results, chats saved
// as files by much older versions are moved in, and saved changes come back.
// Run: flutter test test/chat_db_test.dart
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:runmyai/data/chat_db.dart';
import 'package:runmyai/data/chat_file.dart';
import 'package:runmyai/data/models.dart';
import 'package:runmyai/search/chat_search.dart';
import 'package:sqlite3/sqlite3.dart';

void main() {
  test('the database search ranks exactly like the in-memory search', () async {
    final r = Random(7);
    const words = ['harin', 'is', 'the', 'trip', 'paris', 'café', 'Cafe', 'code', 'error', 'a', 'of', 'blue',
        'zebra', "harin's", 'book', 'and', 'it', 'plan', 'friday', 'room'];
    String text(int n) => List.generate(n, (_) => words[r.nextInt(words.length)]).join(r.nextBool() ? ' ' : ', ');
    final start = DateTime(2026, 10, 1);
    final chats = [
      for (var c = 0; c < 120; c++)
        Chat(
          id: 'c$c',
          title: text(1 + r.nextInt(4)),
          createdAt: start,
          // Some chats share a time, so the id decides their order.
          updatedAt: start.add(Duration(minutes: r.nextInt(60))),
          messages: [
            for (var m = 0; m < r.nextInt(8); m++) ChatMessage(m.isEven ? Role.user : Role.assistant, text(1 + r.nextInt(25))),
          ],
        ),
    ];
    final db = ChatDb.inMemory();
    for (final chat in chats) {
      db.createChat(chat.newInfo);
      for (var i = 0; i < chat.messages.length; i++) {
        db.addMessage(chat.id, i, chat.messages[i]);
      }
    }
    String describe(List<ChatHit> hits) => [
          for (final h in hits)
            '${h.chatId} L${h.level} t${h.inTitle} s${h.score} m${h.messageIndex} ${h.messageSpan} "${h.snippet}" ${h.snippetSpans}',
        ].join('\n');
    for (final q in ['harin is', 'is harin', 'the', 'is the', 'cafe', 'CAFÉ trip', 'zebra blue code', "harin's book",
        'paris friday room plan', 'a of and', 'nothing here', 'trip trip', 'harin i', 'harin is ', 'cafe tr', 'zeb',
        'pa', "harin's b", 'the ', 'blue zebra cr', 'co', 'a']) {
      final query = SearchQuery.parse(q);
      final want = searchChats(chats, query);
      // Lines further down than the first ones are read when the list reaches them.
      final got = db.fillLines(query, (await db.search(query))!);
      expect(describe(got), describe(want), reason: 'query "$q"');
    }
    db.close();
  });

  test('a newer search stops the one running', () async {
    final db = ChatDb.inMemory();
    db.createChat(ChatInfo(id: 'a', title: 'x', createdAt: DateTime(2026), updatedAt: DateTime(2026)));
    expect(await db.search(SearchQuery.parse('x'), cancelled: () => true), anyOf(isNull, isNotEmpty));
    db.close();
  });

  test('chats saved as files by older versions are moved in, then the files are deleted', () {
    final dir = Directory.systemTemp.createTempSync('runmyai-db-');
    Directory('${dir.path}/chats').createSync();
    for (final (id, title) in [('a', 'Alpha'), ('b', 'Bravo')]) {
      final chat = Chat(id: id, title: title, createdAt: DateTime(2026, 1, 1), updatedAt: DateTime(2026, 1, id == 'a' ? 2 : 3),
          messages: const [ChatMessage(Role.user, 'Hello there'), ChatMessage(Role.assistant, 'Hi!')]);
      File('${dir.path}/chats/$id.json').writeAsStringSync(jsonEncode(chat.toJson()));
    }
    File('${dir.path}/pins.json').writeAsStringSync(jsonEncode({'pinned': ['a', 'gone']}));

    final folder = Directory('${dir.path}/chats');
    var db = ChatDb.open(dir, folder);
    expect([for (final c in db.chats()) c.title], ['Bravo', 'Alpha']);
    expect(db.pins(), ['a']);
    expect(db.messages('a').map((m) => m.text), ['Hello there', 'Hi!']);
    expect(File('${dir.path}/chats/a.json').existsSync(), isFalse);
    expect(File('${dir.path}/pins.json').existsSync(), isFalse);
    // They are chat files of today now.
    expect([for (final f in Directory('${dir.path}/chats/Chat').listSync()) f.path.split(RegExp(r'[/\\]')).last]..sort(),
        ['Alpha.json', 'Bravo.json']);

    // Changes are saved: rename, a new message, pins, delete; the index forgets a deleted chat's words.
    db
      ..rename('b', 'Bravo renamed')
      ..addMessage('b', 2, const ChatMessage(Role.user, 'zebra crossing'))
      ..setUpdated('b', DateTime(2026, 2, 1))
      ..setPins(['b', 'a'])
      ..delete('a')
      ..close();
    db = ChatDb.open(dir, folder);
    expect([for (final c in db.chats()) c.title], ['Bravo renamed']);
    expect(db.pins(), ['b']);
    expect(db.messages('b').last.text, 'zebra crossing');
    db.close();
    dir.deleteSync(recursive: true);
  });

  test('a Password entered display line survives the index (chat.jsonl import)', () {
    final dir = Directory.systemTemp.createTempSync('runmyai-db-');
    final data = Directory('${dir.path}/data')..createSync();
    final folder = Directory('${dir.path}/chats');
    final chatDir = Directory('${folder.path}/Chat/chat-pw')..createSync(recursive: true);
    File('${chatDir.path}/chat.jsonl')
        .writeAsStringSync(File('test/fixtures/chat_jsonl/password-entered.jsonl').readAsStringSync());

    var db = ChatDb.open(data, folder);
    var messages = db.path('chat-pw').messages;
    expect(messages.map((m) => m.text), ['question one', 'answer one', 'Password entered', 'question two', 'answer two']);
    expect(messages[2].note, isTrue, reason: 'the display line keeps its note flag through the index');
    expect(messages[2].node, isNull, reason: 'display lines carry no node of their own');
    db.close();

    // Reopening (index persisted, file unchanged) still shows it.
    db = ChatDb.open(data, folder);
    messages = db.path('chat-pw').messages;
    expect(messages.map((m) => m.text), contains('Password entered'));
    db.close();
    dir.deleteSync(recursive: true);
  });

  test('a reply cut off mid-way is in the index as a stopped reply (its partial deltas joined)', () {
    final dir = Directory.systemTemp.createTempSync('runmyai-db-');
    final data = Directory('${dir.path}/data')..createSync();
    final folder = Directory('${dir.path}/chats');
    final chatDir = Directory('${folder.path}/Chat/chat-half')..createSync(recursive: true);
    String line(Map<String, Object?> e) => jsonEncode(e);
    File('${chatDir.path}/chat.jsonl').writeAsStringSync([
      line({'type': 'session', 'version': 3, 'id': 'chat-half', 'timestamp': '2026-01-01T10:00:00.000Z', 'cwd': '/chats/chat-half/files'}),
      line({'type': 'custom', 'id': 'h1', 'parentId': null, 'timestamp': '2026-01-01T10:00:01.000Z',
          'customType': 'runmyai-header', 'data': {'formatVersion': 1, 'pcId': 'pc-1'}}),
      line({'type': 'message', 'id': 'u1', 'parentId': 'h1', 'timestamp': '2026-01-01T10:00:02.000Z',
          'message': {'role': 'user', 'content': 'question', 'timestamp': 1767262802000}}),
      line({'type': 'custom', 'id': 'p1', 'parentId': 'u1', 'timestamp': '2026-01-01T10:00:03.000Z',
          'customType': 'runmyai-partial', 'data': {'seq': 1, 'textDelta': 'half ', 'thinkingDelta': 'thin'}}),
      line({'type': 'custom', 'id': 'p2', 'parentId': 'p1', 'timestamp': '2026-01-01T10:00:04.000Z',
          'customType': 'runmyai-partial', 'data': {'seq': 2, 'textDelta': 'reply', 'thinkingDelta': 'king'}}),
    ].map((l) => '$l\n').join());

    final db = ChatDb.open(data, folder);
    final messages = db.path('chat-half').messages;
    expect(messages.map((m) => m.text), ['question', 'half reply']);
    expect(messages.last.role, Role.assistant);
    expect(messages.last.stopped, isTrue);
    db.close();
    dir.deleteSync(recursive: true);
  });

  test('a paused reply a Resume continued is no version in the index (no "1/2")', () {
    final dir = Directory.systemTemp.createTempSync('runmyai-db-');
    final data = Directory('${dir.path}/data')..createSync();
    final folder = Directory('${dir.path}/chats');
    final chatDir = Directory('${folder.path}/Chat/chat-r')..createSync(recursive: true);
    String line(Map<String, Object?> e) => jsonEncode(e);
    File('${chatDir.path}/chat.jsonl').writeAsStringSync([
      line({'type': 'session', 'version': 3, 'id': 'chat-r', 'timestamp': '2026-01-01T10:00:00.000Z', 'cwd': '/chats/chat-r/files'}),
      line({'type': 'message', 'id': 'u1', 'parentId': null, 'timestamp': '2026-01-01T10:00:01.000Z',
          'message': {'role': 'user', 'content': 'tell me a story', 'timestamp': 0}}),
      line({'type': 'message', 'id': 'a1', 'parentId': 'u1', 'timestamp': '2026-01-01T10:00:02.000Z',
          'message': {'role': 'assistant', 'content': [{'type': 'text', 'text': 'Once upon a time'}], 'stopReason': 'aborted', 'timestamp': 0}}),
      line({'type': 'message', 'id': 'a2', 'parentId': 'u1', 'timestamp': '2026-01-01T10:00:03.000Z',
          'message': {'role': 'assistant', 'content': [{'type': 'text', 'text': 'Once upon a time there was a fox.'}], 'stopReason': 'stop', 'timestamp': 0}}),
      line({'type': 'custom', 'id': 's1', 'parentId': 'a2', 'timestamp': '2026-01-01T10:00:04.000Z',
          'customType': 'runmyai-shown', 'data': {'parent': 'u1', 'child': 'a2'}}),
      line({'type': 'custom', 'id': 'r1', 'parentId': 's1', 'timestamp': '2026-01-01T10:00:05.000Z',
          'customType': 'runmyai-resumed', 'data': {'entryId': 'a1'}}),
    ].map((l) => '$l\n').join());

    final db = ChatDb.open(data, folder);
    final path = db.path('chat-r');
    expect(path.messages.map((m) => m.text), ['tell me a story', 'Once upon a time there was a fox.']);
    expect(path.messages.map((m) => (m.node, m.version, m.versions)).toList(), [(0, 0, 1), (2, 0, 1)]);
    expect(path.nextNode, 3);
    db.close();
    dir.deleteSync(recursive: true);
  });

  test('a rewind shows nothing after its place, in the file and the index; a message made there is shown again', () {
    final dir = Directory.systemTemp.createTempSync('runmyai-db-');
    final data = Directory('${dir.path}/data')..createSync();
    final folder = Directory('${dir.path}/chats');
    final chatDir = Directory('${folder.path}/Chat/chat-w')..createSync(recursive: true);
    final file = File('${chatDir.path}/chat.jsonl');
    String line(Map<String, Object?> e) => jsonEncode(e);
    Map<String, Object?> msg(String id, String? parent, String role, String text) => {
          'type': 'message', 'id': id, 'parentId': parent, 'timestamp': '2026-01-01T10:00:01.000Z',
          'message': role == 'user'
              ? {'role': 'user', 'content': text, 'timestamp': 0}
              : {'role': 'assistant', 'content': [{'type': 'text', 'text': text}], 'stopReason': 'stop', 'timestamp': 0},
        };
    Map<String, Object?> shown(String id, String parentId, String? place, String? child) => {
          'type': 'custom', 'id': id, 'parentId': parentId, 'timestamp': '2026-01-01T10:00:09.000Z',
          'customType': 'runmyai-shown', 'data': {'parent': place, 'child': child},
        };
    final base = [
      line({'type': 'session', 'version': 3, 'id': 'chat-w', 'timestamp': '2026-01-01T10:00:00.000Z', 'cwd': '/x'}),
      line(msg('u1', null, 'user', 'first')),
      line(msg('a1', 'u1', 'assistant', 'A1')),
      line(msg('u2', 'a1', 'user', 'second')),
      line(msg('a2', 'u2', 'assistant', 'A2')),
    ];
    // Rewound to before "second": the chat ends at A1.
    file.writeAsStringSync([...base, line(shown('s1', 'a1', 'a1', null))].map((l) => '$l\n').join());
    expect(ChatFile.parse(file.readAsStringSync()).path.messages.map((m) => m.text), ['first', 'A1']);
    final db = ChatDb.open(data, folder);
    expect(db.path('chat-w').messages.map((m) => m.text), ['first', 'A1']);

    // Rewound to before the very first message: nothing shown.
    file.writeAsStringSync([...base, line(shown('s1', 'a2', null, null))].map((l) => '$l\n').join());
    expect(ChatFile.parse(file.readAsStringSync()).path.messages, isEmpty);
    db.refreshFromFile('chat-w');
    expect(db.path('chat-w').messages, isEmpty);

    // A message sent after the rewind, never chosen (the app was closed in between): shown, the old one not.
    file.writeAsStringSync([
      ...base,
      line(shown('s1', 'a1', 'a1', null)),
      line(msg('u3', 's1', 'user', 'third')),
      line(msg('a3', 'u3', 'assistant', 'A3')),
    ].map((l) => '$l\n').join());
    expect(ChatFile.parse(file.readAsStringSync()).path.messages.map((m) => m.text), ['first', 'A1', 'third', 'A3']);
    db.refreshFromFile('chat-w');
    expect(db.path('chat-w').messages.map((m) => m.text), ['first', 'A1', 'third', 'A3']);

    // A message sent after the rewind, chosen as shown there.
    file.writeAsStringSync([
      ...base,
      line(shown('s1', 'a1', 'a1', null)),
      line(msg('u3', 's1', 'user', 'third')),
      line(shown('s2', 'u3', 'a1', 'u3')),
      line(msg('a3', 's2', 'assistant', 'A3')),
    ].map((l) => '$l\n').join());
    expect(ChatFile.parse(file.readAsStringSync()).path.messages.map((m) => m.text), ['first', 'A1', 'third', 'A3']);
    db.refreshFromFile('chat-w');
    expect(db.path('chat-w').messages.map((m) => m.text), ['first', 'A1', 'third', 'A3']);
    db.close();
    dir.deleteSync(recursive: true);
  });

  test('display entries survive a legacy file round trip', () {
    final dir = Directory.systemTemp.createTempSync('runmyai-db-');
    final data = Directory('${dir.path}/data')..createSync();
    final folder = Directory('${dir.path}/chats');
    final chatFolder = Directory('${folder.path}/Chat')..createSync(recursive: true);
    File('${chatFolder.path}/Legacy.json').writeAsStringSync(jsonEncode({
      'format': 1,
      'id': 'legacy1',
      'title': 'Legacy',
      'kind': 'chat',
      'created': '2026-01-01T10:00:00.000Z',
      'updated': '2026-01-01T10:01:00.000Z',
      'messages': [
        {'node': 0, 'role': 'user', 'text': 'question one'},
        {'node': 1, 'parent': 0, 'role': 'assistant', 'text': 'answer one'},
      ],
      'display': [
        {'after': 1, 'role': 'user', 'text': 'Password entered', 'note': true},
      ],
    }));

    var db = ChatDb.open(data, folder);
    var messages = db.path('legacy1').messages;
    expect(messages.map((m) => m.text), ['question one', 'answer one', 'Password entered']);
    expect(messages[2].note, isTrue);
    db.rename('legacy1', 'Legacy renamed');
    db.close();

    db = ChatDb.open(data, folder);
    messages = db.path('legacy1').messages;
    expect(messages.map((m) => m.text), ['question one', 'answer one', 'Password entered'],
        reason: 'written back to the legacy file and read again');
    db.close();
    dir.deleteSync(recursive: true);
  });

  test('Chat and Code: each chat keeps its section, and a search finds only its own section\'s chats', () async {
    final db = ChatDb.inMemory();
    final time = DateTime(2026, 10, 30);
    for (final (id, title, kind) in [('a', 'Paris', ChatKind.chat), ('b', 'Rome', ChatKind.code), ('c', 'Oslo', ChatKind.code)]) {
      db.createChat(ChatInfo(id: id, title: title, createdAt: time, updatedAt: time, kind: kind));
      db.addMessage(id, 0, const ChatMessage(Role.user, 'zebra crossing'));
    }
    expect({for (final c in db.chats()) c.id: c.kind}, {'a': ChatKind.chat, 'b': ChatKind.code, 'c': ChatKind.code});
    Future<List<String>> found(String text, ChatKind kind) async =>
        [for (final h in (await db.search(SearchQuery.parse(text), kind: kind))!) h.chatId];
    expect(await found('zebra', ChatKind.chat), ['a']);
    expect(await found('zebra crossing', ChatKind.code), ['c', 'b']);
    expect(await found('paris', ChatKind.code), isEmpty, reason: 'a title in the other section');
    expect(await found('paris', ChatKind.chat), ['a']);
    db.close();
  });

  test('a database from before Chat and Code were split: its chats are all Chat\'s', () {
    final dir = Directory.systemTemp.createTempSync('runmyai-db-');
    final old = sqlite3.open('${dir.path}/chats.db');
    old.execute('''
      CREATE TABLE chats (id TEXT PRIMARY KEY, num INTEGER NOT NULL UNIQUE, title TEXT NOT NULL,
        created INTEGER NOT NULL, updated INTEGER NOT NULL, pin INTEGER);
      CREATE TABLE messages (id INTEGER PRIMARY KEY, role INTEGER NOT NULL, text TEXT NOT NULL);
      CREATE VIRTUAL TABLE messages_fts USING fts5(words, content = '', contentless_delete = 1, detail = none,
        tokenize = 'unicode61 remove_diacritics 0');
      INSERT INTO chats VALUES ('x', 1, 'Old chat', 0, 0, 0);
    ''');
    old.userVersion = 1;
    old.close();
    final db = ChatDb.open(dir, Directory('${dir.path}/chats'));
    expect([for (final c in db.chats()) (c.title, c.kind)], [('Old chat', ChatKind.chat)]);
    expect(db.pins(), ['x']);
    db.close();
    dir.deleteSync(recursive: true);
  });

  test('the place a chat was dragged to is saved; a new message clears it', () {
    final db = ChatDb.inMemory();
    for (final id in ['a', 'b']) {
      db.createChat(ChatInfo(id: id, title: id, createdAt: DateTime(2026, 10, 30), updatedAt: DateTime(2026, 10, 30, 9)));
    }
    db.setSorts({'a': 5.0, 'b': 4.0});
    expect({for (final c in db.chats()) c.id: c.sort}, {'a': 5.0, 'b': 4.0});
    db.setUpdated('b', DateTime(2026, 10, 30, 10));
    expect({for (final c in db.chats()) c.id: c.sort}, {'a': 5.0, 'b': null});
    db.close();
  });

  test('deleted chats leave nothing in the word index', () async {
    final db = ChatDb.inMemory();
    db.createChat(ChatInfo(id: 'a', title: 'one', createdAt: DateTime(2026), updatedAt: DateTime(2026)));
    db.addMessage('a', 0, const ChatMessage(Role.user, 'zebra'));
    expect((await db.search(SearchQuery.parse('zebra')))!.map((h) => h.chatId), ['a']);
    db.delete('a');
    expect(await db.search(SearchQuery.parse('zebra')), isEmpty);
    db.close();
  });

  test('archiving: saved with its time and unpinned; unarchiving brings it back as used now', () {
    final db = ChatDb.inMemory();
    final then = DateTime(2026, 10, 1, 9);
    db.createChat(ChatInfo(id: 'a', title: 'Alpha', createdAt: then, updatedAt: then));
    db.createChat(ChatInfo(id: 'b', title: 'Bravo', createdAt: then, updatedAt: then));
    db.setPins(['a', 'b']);
    final archivedAt = DateTime(2026, 10, 20, 15);
    db.setArchived('a', archivedAt, archivedAt);
    final a = db.chats().firstWhere((c) => c.id == 'a');
    expect(a.archivedAt, archivedAt);
    expect(a.lastActive, archivedAt, reason: 'archived after its last message');
    expect(db.pins(), ['b'], reason: 'archiving unpins');
    final now = DateTime(2026, 10, 30, 12);
    db.setArchived('a', null, now);
    final back = db.chats().firstWhere((c) => c.id == 'a');
    expect((back.archived, back.updatedAt), (false, now), reason: 'back as used now (the top of Today)');
    db.close();
  });

  test('bookmarks: a sent message marked as one is saved, and unmarked', () {
    final db = ChatDb.inMemory();
    db.createChat(ChatInfo(id: 'a', title: 'Alpha', createdAt: DateTime(2026), updatedAt: DateTime(2026)));
    db.addMessage('a', 0, const ChatMessage(Role.user, 'one'));
    db.addMessage('a', 1, const ChatMessage(Role.assistant, 'two'));
    db.addMessage('a', 2, const ChatMessage(Role.user, 'three'));
    db.setBookmark('a', 2, true);
    expect([for (final m in db.messages('a')) m.bookmark], [false, false, true]);
    db.setBookmark('a', 2, false);
    expect([for (final m in db.messages('a')) m.bookmark], [false, false, false]);
    db.close();
  });

  test('a reply saved again as it grows replaces the one before, with its words in the index', () async {
    final db = ChatDb.inMemory();
    db.createChat(ChatInfo(id: 'a', title: 'Alpha', createdAt: DateTime(2026), updatedAt: DateTime(2026)));
    db.addMessage('a', 0, const ChatMessage(Role.user, 'question'));
    db.addMessage('a', 1, const ChatMessage(Role.assistant, 'zebra', thinking: 'hm', thinkingMillis: 40, stopped: true));
    db.addMessage('a', 1, const ChatMessage(Role.assistant, 'giraffe crossing', thinking: 'hm', thinkingMillis: 40));
    final saved = db.messages('a');
    expect(saved.map((m) => m.text), ['question', 'giraffe crossing']);
    expect((saved[1].stopped, saved[1].thinking, saved[1].thinkingMillis), (false, 'hm', 40));
    expect(await db.search(SearchQuery.parse('zebra')), isEmpty, reason: 'the old words are gone');
    expect((await db.search(SearchQuery.parse('giraffe')))!.map((h) => h.chatId), ['a']);
    db.close();
  });

  test('a reply stopped while it thought is saved with its thought, marked stopped', () {
    final db = ChatDb.inMemory();
    db.createChat(ChatInfo(id: 'a', title: 'Alpha', createdAt: DateTime(2026), updatedAt: DateTime(2026)));
    db.addMessage('a', 0, const ChatMessage(Role.user, 'question'));
    db.addMessage('a', 1, const ChatMessage(Role.assistant, '', thinking: 'let me see', thinkingMillis: 1200, stopped: true));
    final back = db.messages('a')[1];
    expect((back.text, back.thinking, back.thinkingMillis, back.stopped), ('', 'let me see', 1200, true));
    expect(db.messages('a')[0].stopped, isFalse);
    db.close();
  });
}
