import 'dart:convert';
import 'dart:isolate';

import '../data/models.dart' show ModelThinking;
import 'gate.dart' show Refusal;

/// What the hosted model can do with its thinking: never think, always think, or be switched off; and its levels of
/// thinking effort, lowest first (empty: only on or off).
typedef ThinkingSupport = ({ModelThinking kind, List<String> levels});

/// The effort names cloud APIs use, lowest first; "none" (off) aside.
const _knownEfforts = ['minimal', 'low', 'medium', 'high', 'xhigh', 'max'];

/// The level of [levels] a caller's effort [asked] means: the same name when the model has it; else the lowest for
/// the low names, the middle one for "medium", the highest for the high names. Null: not an effort name.
String? effortLevel(String asked, List<String> levels) {
  final name = asked.trim().toLowerCase();
  if (levels.contains(name)) return name;
  if (levels.isEmpty || !_knownEfforts.contains(name)) return null;
  return switch (name) {
    'minimal' || 'low' => levels.first,
    'medium' => levels[levels.length ~/ 2],
    _ => levels.last,
  };
}

/// The request [body] with the caller's choice of thinking said the way the hosted model understands it, so every
/// usual client works: OpenAI's `reasoning_effort` (chat) and `reasoning.effort` (Responses), Anthropic's
/// `thinking: {"type": "disabled"}`, and `chat_template_kwargs` (`enable_thinking`, `reasoning_effort`).
///
/// - "none", `enable_thinking: false` or Anthropic's "disabled": thinking off, where the model can switch it off. A
///   model that always thinks keeps thinking (its reply then still comes with its thinking apart, as usual).
/// - An effort name: the model's nearest level (`high` on a model with low / medium / xhigh is xhigh), or left out on
///   a model without levels. An effort name no API uses: a 400 that lists the ones there are.
///
/// The result goes to the engine as `chat_template_kwargs` (read the same way on every API path), the caller's own
/// fields taken out. Null body: unchanged (nothing about thinking in it, or not JSON).
Future<({List<int>? body, Refusal? refusal})> fitThinking(List<int> body, ThinkingSupport model) async =>
    body.length < _readHere ? _fit(body, model) : Isolate.run(() => _fit(body, model));

const _readHere = 256 << 10;

({List<int>? body, Refusal? refusal}) _fit(List<int> body, ThinkingSupport model) {
  const unchanged = (body: null, refusal: null);
  final Object? decoded;
  try {
    decoded = jsonDecode(utf8.decode(body));
  } on FormatException {
    return unchanged;
  }
  if (decoded is! Map<String, dynamic>) return unchanged;
  final json = decoded;
  final kwargs = json['chat_template_kwargs'] is Map ? Map<String, dynamic>.of(json['chat_template_kwargs']) : null;
  final reasoning = json['reasoning'] is Map ? Map<String, dynamic>.of(json['reasoning']) : null;
  final thinking = json['thinking'] is Map ? json['thinking'] as Map : null;

  // What the caller asked, wherever it said it.
  String? effort;
  for (final v in [json['reasoning_effort'], reasoning?['effort'], kwargs?['reasoning_effort']]) {
    if (v is String && v.trim().isNotEmpty) effort ??= v;
  }
  final off =
      effort?.trim().toLowerCase() == 'none' || kwargs?['enable_thinking'] == false || thinking?['type'] == 'disabled';
  if (effort == null && !off) return unchanged;

  String? level;
  if (!off && effort != null && model.kind != ModelThinking.none) {
    level = effortLevel(effort, model.levels);
    if (level == null && !_knownEfforts.contains(effort.trim().toLowerCase())) {
      final names = ['none', ...model.levels, ..._knownEfforts.where((n) => !model.levels.contains(n))];
      return (
        body: null,
        refusal: (
          status: 400,
          message: 'Unknown reasoning effort "$effort". Use one of: ${names.join(', ')}.',
          type: 'invalid_request_error',
          code: 'invalid_reasoning_effort',
          retryAfter: null,
        ),
      );
    }
  }

  // The caller's own fields go; what the model understands is set in their place.
  json.remove('reasoning_effort');
  if (reasoning != null) {
    reasoning.remove('effort');
    reasoning.isEmpty ? json.remove('reasoning') : json['reasoning'] = reasoning;
  }
  final out = kwargs ?? <String, dynamic>{}
    ..remove('reasoning_effort')
    ..remove('enable_thinking');
  if (off && model.kind == ModelThinking.optional) out['enable_thinking'] = false;
  if (level != null) out['reasoning_effort'] = level;
  out.isEmpty ? json.remove('chat_template_kwargs') : json['chat_template_kwargs'] = out;
  return (body: utf8.encode(jsonEncode(json)), refusal: null);
}
