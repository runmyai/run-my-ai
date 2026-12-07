// The caller's choice of thinking, said the way the hosted model understands it.
// Run: flutter test test/serve_net/thinking_test.dart
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:runmyai/data/models.dart';
import 'package:runmyai/serve_net/hosting.dart';
import 'package:runmyai/serve_net/thinking.dart';

const ThinkingSupport qwen = (kind: ModelThinking.optional, levels: ['low', 'medium', 'xhigh']);
const ThinkingSupport ling = (kind: ModelThinking.optional, levels: []);
const ThinkingSupport flint = (kind: ModelThinking.always, levels: []);

void main() {
  Future<(Map<String, dynamic>?, String?)> fit(Map<String, Object?> body, ThinkingSupport model) async {
    final r = await fitThinking(utf8.encode(jsonEncode(body)), model);
    return (r.body == null ? null : jsonDecode(utf8.decode(r.body!)) as Map<String, dynamic>, r.refusal?.message);
  }

  test('every API\'s way of asking reaches the model as its own level', () async {
    for (final (asked, level) in [
      ('low', 'low'),
      ('medium', 'medium'),
      ('xhigh', 'xhigh'),
      ('minimal', 'low'),
      ('high', 'xhigh'),
      ('max', 'xhigh'),
      (' HIGH ', 'xhigh'),
    ]) {
      final want = {
        'messages': [],
        'chat_template_kwargs': {'reasoning_effort': level},
      };
      expect((await fit({'messages': [], 'reasoning_effort': asked}, qwen)).$1, want, reason: 'chat $asked');
      expect(
        (await fit({
          'messages': [],
          'reasoning': {'effort': asked},
        }, qwen)).$1,
        want,
        reason: 'Responses $asked',
      );
      expect(
        (await fit({
          'messages': [],
          'chat_template_kwargs': {'reasoning_effort': asked},
        }, qwen)).$1,
        want,
        reason: 'kwargs $asked',
      );
    }
    // Responses' other reasoning fields stay.
    expect(
      (await fit({
        'reasoning': {'effort': 'high', 'summary': 'auto'},
      }, qwen)).$1,
      {
        'reasoning': {'summary': 'auto'},
        'chat_template_kwargs': {'reasoning_effort': 'xhigh'},
      },
    );
  });

  test(
    'every way of turning thinking off turns it off where the model can; one that always thinks keeps thinking',
    () async {
      for (final off in [
        {'reasoning_effort': 'none'},
        {
          'reasoning': {'effort': 'none'},
        },
        {
          'chat_template_kwargs': {'enable_thinking': false},
        },
        {
          'thinking': {'type': 'disabled'},
        },
      ]) {
        final (q, _) = await fit({'model': 'm', ...off}, qwen);
        expect(q!['chat_template_kwargs'], {'enable_thinking': false}, reason: '$off');
        expect(q.containsKey('reasoning_effort'), isFalse);
        final (l, _) = await fit({'model': 'm', ...off}, ling);
        expect(l!['chat_template_kwargs'], {'enable_thinking': false}, reason: '$off');
        final (f, _) = await fit({'model': 'm', ...off}, flint);
        expect(f!.containsKey('chat_template_kwargs'), isFalse, reason: '$off: Flint keeps thinking');
        expect(f.containsKey('reasoning_effort'), isFalse);
      }
    },
  );

  test('a model without levels: an effort name is left out (it thinks as usual); unknown names are a 400', () async {
    expect((await fit({'reasoning_effort': 'high', 'x': 1}, ling)).$1, {'x': 1});
    expect((await fit({'reasoning_effort': 'low', 'x': 1}, flint)).$1, {'x': 1});
    final (_, refusal) = await fit({'reasoning_effort': 'extreme'}, qwen);
    expect(refusal, 'Unknown reasoning effort "extreme". Use one of: none, low, medium, xhigh, minimal, high, max.');
    // Other template settings the caller sent stay.
    expect(
      (await fit({
        'reasoning_effort': 'low',
        'chat_template_kwargs': {'preserve_thinking': false},
      }, qwen)).$1,
      {
        'chat_template_kwargs': {'preserve_thinking': false, 'reasoning_effort': 'low'},
      },
    );
  });

  test('nothing about thinking, not JSON, or a large request: handled without fuss', () async {
    expect((await fitThinking(utf8.encode('{"messages":[]}'), qwen)).body, isNull);
    expect((await fitThinking(utf8.encode('not json'), qwen)).body, isNull);
    final big = 'x' * (300 << 10);
    final (out, _) = await fit({'pad': big, 'reasoning_effort': 'high'}, qwen);
    expect(out!['chat_template_kwargs'], {'reasoning_effort': 'xhigh'});
    expect(out['pad'], big);
  });

  test('the hosted screen says how callers pick it', () {
    expect(
      thinkingNote(qwen),
      'Thinking: requests pick it with reasoning_effort: none (off), low, medium, xhigh. Without it: xhigh. Other '
      'names are matched to the nearest: minimal to low, high and max to xhigh.',
    );
    expect(thinkingNote(ling), 'Thinking: on unless a request turns it off (reasoning_effort "none").');
    expect(thinkingNote(flint), 'Thinking: always on (this model has no setting for it).');
    expect(thinkingNote((kind: ModelThinking.none, levels: [])), isNull);
  });
}
