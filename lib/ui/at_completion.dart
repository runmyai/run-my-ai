import 'package:flutter/material.dart';

/// The `@` token being typed at [caret] in [text]: an `@` at the start or after whitespace,
/// with no whitespace between it and the caret. Returns the token's start and the query typed
/// so far (the text after `@`, up to the caret); null when the caret is not in a token.
({int start, String query})? atTokenAt(String text, int caret) {
  if (caret < 1 || caret > text.length) return null;
  final before = text.substring(0, caret);
  final at = before.lastIndexOf('@');
  if (at < 0) return null;
  if (at > 0 && !RegExp(r'\s').hasMatch(before[at - 1])) return null;
  final query = before.substring(at + 1);
  if (query.contains(' ') || query.contains('\n') || query.contains('\t')) return null;
  return (start: at, query: query);
}

final _atTokenRe = RegExp(r'(?:^|\s)@(\S+)');

/// The spans of `@` tokens in [text] (from the `@` to the next whitespace), in order.
List<({int start, int end})> atTokenSpans(String text) => [
      for (final m in _atTokenRe.allMatches(text)) (start: text.indexOf('@', m.start), end: m.end),
    ];

/// When [newValue] deletes (only deletes) into an `@` token of [oldValue], the edit expanded
/// to removing the whole token (and the one space after it when the caret stood there);
/// otherwise null (the deletion stands as typed).
TextEditingValue? expandAtTokenDeletion(TextEditingValue oldValue, TextEditingValue newValue) {
  final oldText = oldValue.text;
  final newText = newValue.text;
  if (newText.length >= oldText.length) return null;
  var prefix = 0;
  while (prefix < newText.length &&
      prefix < oldText.length &&
      newText.codeUnitAt(prefix) == oldText.codeUnitAt(prefix)) {
    prefix++;
  }
  var suffix = 0;
  while (suffix < newText.length - prefix &&
      suffix < oldText.length - prefix &&
      newText.codeUnitAt(newText.length - 1 - suffix) == oldText.codeUnitAt(oldText.length - 1 - suffix)) {
    suffix++;
  }
  if (newText.length - prefix - suffix > 0) return null; // something was also inserted
  final delStart = prefix;
  final delEnd = oldText.length - suffix;
  for (final span in atTokenSpans(oldText)) {
    final withSpaceEnd = span.end < oldText.length && oldText[span.end] == ' ' ? span.end + 1 : span.end;
    if (delStart < withSpaceEnd && delEnd > span.start) {
      return TextEditingValue(
        text: oldText.substring(0, span.start) + oldText.substring(withSpaceEnd),
        selection: TextSelection.collapsed(offset: span.start),
      );
    }
  }
  return null;
}

/// The message box's controller: `@` tokens drawn bold and underlined, and one Backspace over
/// a token deleting the whole of it.
class AtTokenController extends TextEditingController {
  @override
  set value(TextEditingValue newValue) {
    super.value = expandAtTokenDeletion(super.value, newValue) ?? newValue;
  }

  @override
  TextSpan buildTextSpan({required BuildContext context, TextStyle? style, required bool withComposing}) {
    if (withComposing && value.composing.isValid) {
      return super.buildTextSpan(context: context, style: style, withComposing: withComposing);
    }
    final text = this.text;
    final spans = atTokenSpans(text);
    if (spans.isEmpty) return super.buildTextSpan(context: context, style: style, withComposing: withComposing);
    final base = style ?? const TextStyle();
    final tokenStyle = base.copyWith(fontWeight: FontWeight.w700, decoration: TextDecoration.underline);
    final children = <InlineSpan>[];
    var at = 0;
    for (final span in spans) {
      if (span.start > at) children.add(TextSpan(text: text.substring(at, span.start)));
      children.add(TextSpan(text: text.substring(span.start, span.end), style: tokenStyle));
      at = span.end;
    }
    if (at < text.length) children.add(TextSpan(text: text.substring(at)));
    return TextSpan(style: base, children: children);
  }
}
