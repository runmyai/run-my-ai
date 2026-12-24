import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../sharing/address.dart';
import '../system/signature.dart';
import 'providers.dart';

/// The public key of the key our messages are signed with. It is used for nothing else: updates have their own.
const _messageKey = 'WZwqWTlmVQu+U1q710eKx/LTlwvFs0wAC6kBxbTJ1rE=';

/// The key signatures are checked against (tests sign with their own).
@visibleForTesting
String messageCheckKey = _messageKey;

/// A message from us to everyone who uses the app.
class UserMessage {
  const UserMessage({required this.sent, required this.text, this.title = '', this.button = '', this.link = ''});

  final DateTime sent;
  final String title, text;

  /// A button that opens [link] in the browser; both empty: none.
  final String button, link;

  /// What our server answered, once our signature covers it; null for anything else.
  static UserMessage? of(String body) {
    try {
      if (jsonDecode(body) case {'message': final String message, 'signature': final String signature}
          when signedByUs(utf8.encode(message), signature, key: messageCheckKey)) {
        if (jsonDecode(message) case {
          'format': 1,
          'sent': final String sent,
          'title': final String title,
          'text': final String text,
          'button': final String button,
          'link': final String link,
        } when link.isEmpty == button.isEmpty && (link.isEmpty || Uri.tryParse(link)?.scheme == 'https')) {
          return UserMessage(sent: DateTime.parse(sent), title: title, text: text, button: button, link: link);
        }
      }
    } on FormatException {
      // Not ours, or not readable.
    }
    return null;
  }
}

/// The message to show now. Our server is asked at the start and every few minutes; nothing about the user is told. Only
/// the newest message is there, it shows until it is closed, and one that was closed (or taken back) is gone for good.
class UserMessageNotifier extends Notifier<UserMessage?> {
  static const every = Duration(minutes: 5);

  /// On a PC that never asked before, an older message is not news.
  static const newsFor = Duration(days: 14);

  Uri? get _url => messageUrl(Platform.environment);

  @override
  UserMessage? build() {
    final url = _url;
    if (url != null) {
      final timer = Timer.periodic(every, (_) => unawaited(look(url)));
      ref.onDispose(timer.cancel);
      unawaited(Future(() => look(url)));
    }
    return null;
  }

  /// The time of the newest message that was closed.
  DateTime _closed(DateTime now) {
    final storage = ref.read(storageProvider);
    final saved = DateTime.tryParse('${storage.readUserMessage()['closed']}');
    if (saved != null) return saved;
    final first = now.subtract(newsFor);
    storage.writeUserMessage({'closed': first.toUtc().toIso8601String()});
    return first;
  }

  Future<void> look(Uri url, {DateTime? now}) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 15);
    try {
      final (int status, String body) = await () async {
        final answer = await (await client.getUrl(url)).close();
        final bytes = <int>[];
        await for (final part in answer) {
          bytes.addAll(part);
          if (bytes.length > 20000) throw const FormatException('too long');
        }
        return (answer.statusCode, utf8.decode(bytes));
      }().timeout(const Duration(seconds: 30));
      if (!ref.mounted) return;
      if (status == 204) state = null;
      if (status != 200) return;
      final message = UserMessage.of(body);
      if (message == null || !message.sent.isAfter(_closed(now ?? DateTime.now()))) return;
      if (state == null || message.sent.isAfter(state!.sent)) state = message;
    } on Exception {
      // No connection now: what shows stays, and it is asked again later.
    } finally {
      client.close(force: true);
    }
  }

  void close() {
    final message = state;
    if (message == null) return;
    ref.read(storageProvider).writeUserMessage({'closed': message.sent.toUtc().toIso8601String()});
    state = null;
  }
}

final userMessageProvider = NotifierProvider<UserMessageNotifier, UserMessage?>(UserMessageNotifier.new);
