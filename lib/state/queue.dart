import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/attachments.dart';
import '../data/quote_row.dart';
import 'providers.dart';

/// Why a chat's waiting messages are not going out: the user stopped a reply, or the engine failed. The second ends
/// with a successful Try again; the first only with Send next.
enum QueueHold { stopped, failed }

class QueuedMessage {
  const QueuedMessage(this.id, this.text, {this.attachments = const [], this.rows = const [], this.after});

  /// Tells it from the others while the list is reordered.
  final int id;
  final String text;

  /// What goes with it (its images already saved in the chat's folder).
  final List<ChatAttachment> attachments;

  /// The passages of replies quoted with it.
  final List<QuoteRow> rows;

  /// The node of the last message on the version (branch) shown when this one was queued - a message or a reply, of
  /// whichever numbered version was shown: it is shown and goes out only while that message is on the chat's shown
  /// branch. Null: on any branch.
  final int? after;

  /// Whether it belongs to the branch whose messages are [shown] (their nodes).
  bool belongsTo(Set<int> shown) => after == null || shown.contains(after);

  /// As queues.json keeps it: the text alone, or the text with its attachments, rows and branch.
  Object toJson() => attachments.isEmpty && rows.isEmpty && after == null
      ? text
      : {
          'text': text,
          if (attachments.isNotEmpty) 'attachments': [for (final a in attachments) a.toJson()],
          if (rows.isNotEmpty) 'rows': [for (final r in rows) r.toJson()],
          'after': ?after,
        };

  static QueuedMessage? fromJson(int id, Object? json) => switch (json) {
    String text => QueuedMessage(id, text),
    {'text': String text} => QueuedMessage(id, text, after: json['after'] is int ? json['after'] as int : null, rows: quoteRowsFromJson(json['rows']), attachments: [
        for (final a in json['attachments'] as List? ?? const [])
          if (a is Map) ChatAttachment.fromJson(a.cast<String, Object?>()),
      ]),
    _ => null,
  };
}

class ChatQueue {
  const ChatQueue(this.messages, {this.hold});

  final List<QueuedMessage> messages;

  /// Set while the messages wait for the user; null: each goes out when the reply before it ends.
  final QueueHold? hold;
}

/// The messages waiting to be sent, by chat. Saved to queues.json on every change; after a restart they are on hold.
class QueueNotifier extends Notifier<Map<String, ChatQueue>> {
  var _nextId = 0;

  @override
  Map<String, ChatQueue> build() {
    return {
      for (final MapEntry(key: chatId, value: saved) in ref.read(storageProvider).readQueues().entries)
        chatId: ChatQueue([
          for (final json in saved) ?QueuedMessage.fromJson(_nextId++, json),
        ], hold: QueueHold.stopped),
    };
  }

  /// Queues [text] in [chatId]; [after]: see [QueuedMessage.after].
  void add(String chatId, String text,
      {List<ChatAttachment> attachments = const [], List<QuoteRow> rows = const [], int? after}) {
    final queue = state[chatId];
    _set(
      chatId,
      ChatQueue([...?queue?.messages, QueuedMessage(_nextId++, text, attachments: attachments, rows: rows, after: after)],
          hold: queue?.hold),
    );
  }

  void remove(String chatId, int id) {
    final queue = state[chatId];
    if (queue == null) return;
    _set(chatId, ChatQueue([for (final m in queue.messages) if (m.id != id) m], hold: queue.hold));
  }

  /// The chat is gone: its waiting messages too.
  void forget(String chatId) {
    if (state.containsKey(chatId)) _changed({...state}..remove(chatId));
  }

  /// Moves the message at [from] of the [shown] ones (a branch's waiting messages, by id, in queue order) so it ends
  /// up at [to] among them; the other branches' messages keep their places.
  void move(String chatId, List<int> shown, int from, int to) {
    final queue = state[chatId];
    if (queue == null || from < 0 || from >= shown.length) return;
    final order = [...shown];
    order.insert(to.clamp(0, order.length - 1), order.removeAt(from));
    final byId = {for (final m in queue.messages) m.id: m};
    var next = 0;
    final messages = [
      for (final m in queue.messages) shown.contains(m.id) && next < order.length ? byId[order[next++]] ?? m : m,
    ];
    _set(chatId, ChatQueue(messages, hold: queue.hold));
  }

  /// Takes the first waiting message of the branch whose sent messages are [sent] (their nodes) off the queue;
  /// null when none of that branch is waiting.
  QueuedMessage? take(String chatId, Set<int> sent) {
    final queue = state[chatId];
    final next = queue?.messages.where((m) => m.belongsTo(sent)).firstOrNull;
    if (queue == null || next == null) return null;
    _set(chatId, ChatQueue([for (final m in queue.messages) if (m.id != next.id) m], hold: queue.hold));
    return next;
  }

  /// Puts the chat's waiting messages on hold, unless they already are.
  void hold(String chatId, QueueHold why) {
    final queue = state[chatId];
    if (queue != null && queue.hold == null) _set(chatId, ChatQueue(queue.messages, hold: why));
  }

  /// Lets the chat's waiting messages go out again. [only]: only if they are on hold for that reason.
  void release(String chatId, {QueueHold? only}) {
    final queue = state[chatId];
    if (queue == null || queue.hold == null || (only != null && queue.hold != only)) return;
    _set(chatId, ChatQueue(queue.messages));
  }

  void _set(String chatId, ChatQueue queue) {
    _changed(queue.messages.isEmpty ? ({...state}..remove(chatId)) : {...state, chatId: queue});
  }

  void _changed(Map<String, ChatQueue> queues) {
    state = queues;
    ref.read(storageProvider).writeQueues({
      for (final MapEntry(key: chatId, value: queue) in queues.entries)
        chatId: [for (final m in queue.messages) m.toJson()],
    });
  }
}

final queueProvider = NotifierProvider<QueueNotifier, Map<String, ChatQueue>>(QueueNotifier.new);
