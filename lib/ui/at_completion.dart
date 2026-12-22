import 'package:flutter/material.dart';

/// The `@` token being typed at [caret] in [text]: an `@` at the start or after whitespace,
/// with no whitespace between it and the caret — except inside a quoted token (`@"…"`, for
/// paths with spaces), where the query is the quoted text typed so far. Returns the token's
/// start and the query; null when the caret is not in a token.
({int start, String query})? atTokenAt(String text, int caret) {
  if (caret < 1 || caret > text.length) return null;
  final before = text.substring(0, caret);
  final at = before.lastIndexOf('@');
  if (at < 0) return null;
  if (at > 0 && !RegExp(r'\s').hasMatch(before[at - 1])) return null;
  if (at + 1 < before.length && before[at + 1] == '"') {
    // The closing quote is the first unescaped one (a `\"` inside is content).
    var close = -1;
    for (var i = at + 2; i < before.length; i++) {
      if (before[i] == '\\') {
        i++;
      } else if (before[i] == '"') {
        close = i;
        break;
      }
    }
    if (close >= 0 && caret > close + 1) return null;
    return (start: at, query: unescapeQuotedToken(before.substring(at + 2, close < 0 ? before.length : close)));
  }
  final query = before.substring(at + 1);
  if (query.contains(' ') || query.contains('\n') || query.contains('\t')) return null;
  return (start: at, query: query);
}

/// Reverses the quoting [atInsertText] applies: only `\"` and `\\` are escapes (a literal
/// quote / backslash); any other backslash stays literal, so a hand-typed Windows path
/// (`@"C:\Users\…"`) keeps its separators.
String unescapeQuotedToken(String content) {
  final out = StringBuffer();
  for (var i = 0; i < content.length; i++) {
    if (content[i] == '\\' && i + 1 < content.length && (content[i + 1] == '"' || content[i + 1] == '\\')) {
      out.write(content[++i]);
    } else {
      out.write(content[i]);
    }
  }
  return out.toString();
}

final _atTokenRe = RegExp(r'(?:^|\s)@("(?:\\.|[^"\\])*"|\S+)');

/// The text inserted for an accepted completion [path]: the path as typed when
/// it is already relative; relative to [cwd] when it sits under the chat's folder; absolute
/// when it belongs to another folder (extras keep their folder); quoted when it has spaces,
/// so it stays one token. Always ends with the space after the token.
String atInsertText(String path, String? cwd) {
  var shown = path;
  if (cwd != null) {
    final normPath = path.replaceAll('\\', '/');
    final normCwd = cwd.replaceAll('\\', '/').replaceAll(RegExp(r'/+$'), '');
    final absolute = normPath.startsWith('/') || RegExp(r'^[a-zA-Z]:/').hasMatch(normPath);
    if (absolute && normPath == normCwd) {
      shown = '.';
    } else if (absolute && normPath.startsWith('$normCwd/')) {
      shown = normPath.substring(normCwd.length + 1);
    }
  }
  if (!shown.contains(RegExp(r'\s')) && !shown.contains('"')) return '@$shown ';
  // Quoted: escape backslashes first, then quotes, so the token round-trips.
  final escaped = shown.replaceAll('\\', '\\\\').replaceAll('"', '\\"');
  return '@"$escaped" ';
}

final _slashLabelRe = RegExp(r'(?:^|\s)(/skill:[A-Za-z0-9][A-Za-z0-9_-]*)');

/// The spans of `/skill:<name>` labels in [text] (the coloured tokens a pick inserts).
List<({int start, int end})> slashLabelSpans(String text) => [
      for (final m in _slashLabelRe.allMatches(text)) (start: text.indexOf('/', m.start), end: m.end),
    ];

/// Every token span the box draws and deletes whole: `@` files and `/skill:` labels.
List<({int start, int end})> _boxTokenSpans(String text) =>
    [...atTokenSpans(text), ...slashLabelSpans(text)]..sort((a, b) => a.start.compareTo(b.start));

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
  for (final span in _boxTokenSpans(oldText)) {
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

/// The message box's controller: `@` file tokens and `/skill:` labels drawn bold and
/// underlined, and one Backspace over a token deleting the whole of it.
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
    final spans = _boxTokenSpans(text);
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
