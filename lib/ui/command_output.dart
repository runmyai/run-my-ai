import 'dart:async';

import 'package:flutter/material.dart';

import '../state/jobs.dart' show stripAnsi;
import '../theme.dart';

/// The colour class of one output line.
enum OutputLineKind { error, pass, warn, value, grey }

/// The theme colour for an output line class.
Color outputLineColor(OutputLineKind kind, AppColors c) => switch (kind) {
      OutputLineKind.error => c.outError,
      OutputLineKind.pass => c.outPass,
      OutputLineKind.warn => c.outWarn,
      OutputLineKind.value => c.outValue,
      OutputLineKind.grey => c.outGrey,
    };

/// Output text as display lines: ANSI escapes stripped (the harness's bash executor
/// already strips them upstream — this is the belt to its braces), carriage returns
/// resolved terminal-style (a redraw overwrites the line from its start, it does not
/// append a new one), CRLF a plain line break.
List<String> logicalOutputLines(String text) {
  final plain = stripAnsi(text);
  final lines = <String>[];
  var line = <String>[];
  var cursor = 0;
  void flush() {
    lines.add(line.join());
    line = <String>[];
    cursor = 0;
  }

  final runes = plain.runes.toList();
  for (var i = 0; i < runes.length; i++) {
    final r = runes[i];
    if (r == 0x0D) {
      // CR: back to the line start; CR LF is one break.
      if (i + 1 < runes.length && runes[i + 1] == 0x0A) {
        flush();
        i++;
      } else {
        cursor = 0;
      }
      continue;
    }
    if (r == 0x0A) {
      flush();
      continue;
    }
    final ch = String.fromCharCode(r);
    if (cursor < line.length) {
      line[cursor] = ch;
    } else {
      line.add(ch);
    }
    cursor++;
  }
  if (line.isNotEmpty) lines.add(line.join());
  return lines;
}

/// The newest non-empty logical line of [text], trimmed; null when there is none.
String? newestOutputLine(String text) {
  final lines = logicalOutputLines(text);
  for (var i = lines.length - 1; i >= 0; i--) {
    final trimmed = lines[i].trim();
    if (trimmed.isNotEmpty) return trimmed;
  }
  return null;
}

final _trailingPercent = RegExp(r'(\d{1,3})\s*%\s*$');

/// The percent a progress line ends with (`... 45%`), when it carries one.
int? trailingPercent(String line) {
  final m = _trailingPercent.firstMatch(line.trim());
  if (m == null) return null;
  final value = int.parse(m.group(1)!);
  return value <= 100 ? value : null;
}

/// A progress line as the closed detail line shows it: the text, then `· NN%`
/// (`Downloading vite · 45%`).
String progressDetail(String line) {
  final trimmed = line.trim();
  final m = _trailingPercent.firstMatch(trimmed);
  if (m == null) return line;
  final percent = trailingPercent(trimmed);
  if (percent == null) return line;
  final prefix = trimmed.substring(0, m.start).trim();
  return prefix.isEmpty ? trimmed : '$prefix · $percent%';
}

final _wordTokens = RegExp(r'[A-Za-z]+');
final _passWord = RegExp(r'\bPASS\b');
final _bareToken = RegExp(r'^\S+$');
final _hasDigit = RegExp(r'\d');
final _countBeforeWord = RegExp(r'(\d+)\s*(?:failed|failures?|errors?)\b', caseSensitive: false);
final _countAfterWord = RegExp(r'\b(?:failed|failures?|errors?)\s*[:=]?\s*(\d+)', caseSensitive: false);

/// Every count a failure word is attached to (`3 failed`, `failed: 0`, `Errors: 0`).
List<int> _failureCounts(String line) => [
      for (final m in _countBeforeWord.allMatches(line)) int.parse(m.group(1)!),
      for (final m in _countAfterWord.allMatches(line)) int.parse(m.group(1)!),
    ];

/// [line] without its zero-count failure phrases: `0 failed`/`failed: 0` mention no
/// failure (cargo/pytest summaries), so they must not trip the error tokens — while a
/// bare `error:` elsewhere on the line still does.
String _withoutZeroFailures(String line) {
  var out = line.replaceAllMapped(_countBeforeWord, (m) => int.parse(m.group(1)!) == 0 ? '' : m.group(0)!);
  out = out.replaceAllMapped(_countAfterWord, (m) => int.parse(m.group(1)!) == 0 ? '' : m.group(0)!);
  return out;
}

/// Whether a key-value [value] reads as data rather than prose: it carries a digit, or
/// starts with a quote or bracket.
bool _looksLikeValue(String value) {
  final v = value.trim();
  if (v.isEmpty) return false;
  if (_hasDigit.hasMatch(v)) return true;
  final first = v[0];
  return first == '"' || first == "'" || first == '[' || first == '{';
}

/// Classifies one output line (first match wins, fixed by the test fixtures):
/// errors, then passed, then warnings, then values, else grey. Passed tokens are
/// whole words only, so "token" never passes.
OutputLineKind classifyOutputLine(String line) {
  final trimmed = line.trim();
  if (trimmed.isEmpty) return OutputLineKind.grey;
  final lower = line.toLowerCase();
  // A failure word attached to a count is an error only above zero; zero-count mentions
  // are stripped before the token checks so the line's passed part can decide instead.
  final residual = _withoutZeroFailures(line);
  final lowerResidual = residual.toLowerCase();
  if (lowerResidual.contains('panic') ||
      lowerResidual.contains('traceback') ||
      lowerResidual.contains('npm err!') ||
      residual.contains('✗') ||
      residual.contains('✖') ||
      lowerResidual.contains('error:') ||
      residual.contains('ERROR') ||
      lowerResidual.contains('failed') ||
      residual.contains('FAIL') ||
      _failureCounts(lower).any((n) => n > 0)) {
    return OutputLineKind.error;
  }
  final words = [for (final m in _wordTokens.allMatches(lower)) m.group(0)!];
  if (words.contains('ok') ||
      words.contains('passed') ||
      _passWord.hasMatch(line) ||
      trimmed.startsWith('✓') ||
      trimmed.startsWith('✔') ||
      trimmed.endsWith('✓') ||
      trimmed.endsWith('✔')) {
    return OutputLineKind.pass;
  }
  if (lower.contains('warn') || lower.contains('deprecated')) return OutputLineKind.warn;
  if ((trimmed.startsWith('"') && trimmed.endsWith('"')) || (trimmed.startsWith("'") && trimmed.endsWith("'"))) {
    return OutputLineKind.value;
  }
  if (_bareToken.hasMatch(trimmed) && _hasDigit.hasMatch(trimmed)) return OutputLineKind.value;
  final cut = _firstOf(line, [':', '=']);
  if (cut >= 0 && _looksLikeValue(line.substring(cut + 1))) return OutputLineKind.value;
  return OutputLineKind.grey;
}

int _firstOf(String text, List<String> chars) {
  var best = -1;
  for (final ch in chars) {
    final at = text.indexOf(ch);
    if (at >= 0 && (best < 0 || at < best)) best = at;
  }
  return best;
}

/// Command output as classified monospace lines (the one classifier for tool output and
/// the user's `!` output): long output folds behind `Show all` (`+N more lines`), and
/// the expanded form is a lazy list in a bounded window, so even 10k lines build only
/// what is on screen. When [onLoadFull] is given (the step's output spilled to a file),
/// expanding loads that file once and swaps it in for the stored text.
class CommandOutput extends StatefulWidget {
  const CommandOutput({super.key, required this.text, this.onLoadFull});

  final String text;

  /// Loads the full spilled output when expanded; null: the stored text is all there is.
  final Future<String?> Function()? onLoadFull;

  @override
  State<CommandOutput> createState() => _CommandOutputState();
}

class _CommandOutputState extends State<CommandOutput> {
  static const _foldAbove = 12;
  static const _expandedHeight = 240.0;

  var _showAll = false;
  var _loadingFull = false;
  String? _fullText;

  @override
  void didUpdateWidget(CommandOutput old) {
    super.didUpdateWidget(old);
    if (old.text != widget.text) _fullText = null; // live output moved on; stored text wins again
  }

  Future<void> _expand() async {
    final load = widget.onLoadFull;
    if (load != null && _fullText == null && !_loadingFull) {
      final forText = widget.text;
      setState(() => _loadingFull = true);
      final full = await load();
      if (!mounted) return;
      setState(() {
        _loadingFull = false;
        // The text moved on while loading (a flip reusing this state): drop the stale
        // result instead of resurrecting the previous step's full text.
        if (widget.text == forText) {
          _fullText = full;
          _showAll = true;
        }
      });
      return;
    }
    setState(() => _showAll = true);
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final lines = logicalOutputLines(_fullText ?? widget.text);
    while (lines.isNotEmpty && lines.last.isEmpty) {
      lines.removeLast();
    }
    if (lines.isEmpty) return const SizedBox.shrink();
    final style = TextStyle(fontSize: FontSizes.small, height: 1.45, fontFamily: codeFont, color: c.outGrey);
    Widget row(int i) => Text(
          lines[i],
          style: style.copyWith(color: outputLineColor(classifyOutputLine(lines[i]), c)),
        );
    if (lines.length <= _foldAbove) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [for (var i = 0; i < lines.length; i++) row(i)],
      );
    }
    if (!_showAll) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          for (var i = 0; i < _foldAbove; i++) row(i),
          Text('+${lines.length - _foldAbove} more lines', style: style),
          TextButton(
            style: TextButton.styleFrom(
              padding: const EdgeInsets.symmetric(horizontal: 6),
              minimumSize: const Size(0, 28),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            onPressed: _loadingFull ? null : () => unawaited(_expand()),
            child: Text('Show all', style: TextStyle(fontSize: FontSizes.small, color: c.textSecondary)),
          ),
        ],
      );
    }
    return SizedBox(
      height: _expandedHeight,
      child: ListView.builder(
        itemCount: lines.length,
        itemBuilder: (context, i) => row(i),
      ),
    );
  }
}
