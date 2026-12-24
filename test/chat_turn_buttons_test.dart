// Which bubble of a reopened tool turn carries Regenerate / Bookmark, and which segments are drawn at all.
// Run: flutter test test/chat_turn_buttons_test.dart
import 'package:flutter_test/flutter_test.dart';
import 'package:runmyai/data/models.dart';
import 'package:runmyai/ui/pages/chat_page.dart';

void main() {
  // [user, tool-call segment (blank), tool-call segment with text, final answer, user, answer]
  final messages = [
    const ChatMessage(Role.user, 'q'),
    const ChatMessage(Role.assistant, ''),
    const ChatMessage(Role.assistant, 'let me look'),
    const ChatMessage(Role.assistant, 'done'),
    const ChatMessage(Role.user, 'again'),
    const ChatMessage(Role.assistant, 'plain'),
  ];

  test('the reply place is the turn\'s first assistant message, found from its last one', () {
    expect(replyPlaceOf(messages, 3), 1);
    expect(replyPlaceOf(messages, 5), 5);
    expect(replyPlaceOf(messages, 1), isNull, reason: 'an earlier segment has no buttons');
    expect(replyPlaceOf(messages, 2), isNull);
    expect(replyPlaceOf(messages, 0), isNull, reason: 'a sent message');
  });

  test('a message with no text and no thinking is a blank segment', () {
    expect(isBlankSegment(messages[1]), isTrue);
    expect(isBlankSegment(messages[2]), isFalse);
    expect(isBlankSegment(const ChatMessage(Role.assistant, '', thinking: 'hmm')), isFalse);
    expect(isBlankSegment(messages[0]), isFalse);
  });
}
