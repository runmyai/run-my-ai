import 'dart:async';

import 'package:flutter/material.dart';

import '../data/models.dart';
import '../system/open_target.dart';
import '../theme.dart';
import 'command_output.dart';

/// One file change a step made, as `snapshot_changes` reports it (the chats state fetches
/// them lazily when a step opens).
typedef StepFileChange = ({String path, String kind, String? diff});

/// The kind of one parsed diff line.
enum DiffLineKind { context, add, del, skip }

/// One line of a diff, with its gutter numbers (null where a side has none).
class DiffLine {
  const DiffLine({required this.kind, required this.text, this.oldLine, this.newLine, this.hunk = 0});

  final DiffLineKind kind;
  final String text;
  final int? oldLine;
  final int? newLine;

  /// Which hunk the line belongs to (big changes fold to the first hunk).
  final int hunk;
}

final _hunkHeader = RegExp(r'^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@');

/// Parses a unified patch (an edit tool's `details.patch`, a snapshot's git diff) into
/// lines: file headers and the no-newline marker are skipped, hunks continue their own
/// numbering, and a skip line stands between hunks.
List<DiffLine> parseUnifiedPatch(String patch) {
  final lines = <DiffLine>[];
  var hunk = -1;
  var oldNo = 0, newNo = 0, oldLeft = 0, newLeft = 0;
  var inHunk = false;
  for (final raw in patch.split('\n')) {
    final header = _hunkHeader.firstMatch(raw);
    if (header != null) {
      if (hunk >= 0) lines.add(DiffLine(kind: DiffLineKind.skip, text: '...', hunk: hunk + 1));
      hunk++;
      oldNo = int.parse(header.group(1)!);
      oldLeft = int.parse(header.group(2) ?? '1');
      newNo = int.parse(header.group(3)!);
      newLeft = int.parse(header.group(4) ?? '1');
      inHunk = oldLeft > 0 || newLeft > 0;
      continue;
    }
    if (!inHunk) continue;
    if (raw.startsWith('\\')) continue; // "\ No newline at end of file"
    if (raw.startsWith('+')) {
      lines.add(DiffLine(kind: DiffLineKind.add, text: raw.substring(1), newLine: newNo, hunk: hunk));
      newNo++;
      newLeft--;
    } else if (raw.startsWith('-')) {
      lines.add(DiffLine(kind: DiffLineKind.del, text: raw.substring(1), oldLine: oldNo, hunk: hunk));
      oldNo++;
      oldLeft--;
    } else {
      lines.add(
        DiffLine(
          kind: DiffLineKind.context,
          text: raw.startsWith(' ') ? raw.substring(1) : raw,
          oldLine: oldNo,
          newLine: newNo,
          hunk: hunk,
        ),
      );
      oldNo++;
      newNo++;
      oldLeft--;
      newLeft--;
    }
    inHunk = oldLeft > 0 || newLeft > 0;
  }
  return lines;
}

final _displayLine = RegExp(r'^([+\- ])(\s*\d+) (.*)$');

/// Parses Pi's display diff (`+12 content`, `-12 content`, ` 12 content`, a `...` skip
/// marker) into the same lines.
List<DiffLine> parseDisplayDiff(String diff) {
  final lines = <DiffLine>[];
  var hunk = 0;
  for (final raw in diff.split('\n')) {
    if (raw.trim() == '...') {
      lines.add(DiffLine(kind: DiffLineKind.skip, text: '...', hunk: hunk));
      hunk++;
      continue;
    }
    final m = _displayLine.firstMatch(raw);
    if (m == null) continue;
    final no = int.parse(m.group(2)!.trim());
    final kind = switch (m.group(1)) {
      '+' => DiffLineKind.add,
      '-' => DiffLineKind.del,
      _ => DiffLineKind.context,
    };
    lines.add(
      DiffLine(
        kind: kind,
        text: m.group(3)!,
        oldLine: kind == DiffLineKind.add ? null : no,
        newLine: kind == DiffLineKind.del ? null : no,
        hunk: hunk,
      ),
    );
  }
  return lines;
}

/// The changed middle of a 1-removed/1-added pair: the ranges of [del] and [add] outside
/// their common prefix and suffix (the word-inverse spans).
({int start, int end}) _changedRange(String a, String b) {
  var start = 0;
  final maxStart = a.length < b.length ? a.length : b.length;
  while (start < maxStart && a.codeUnitAt(start) == b.codeUnitAt(start)) {
    start++;
  }
  var suffix = 0;
  while (suffix < a.length - start &&
      suffix < b.length - start &&
      a.codeUnitAt(a.length - 1 - suffix) == b.codeUnitAt(b.length - 1 - suffix)) {
    suffix++;
  }
  return (start: start, end: a.length - suffix);
}

/// The changed ranges of one removed line and the added line paired with it.
({(int, int) del, (int, int) add}) changedSpanRanges(String del, String add) {
  final d = _changedRange(del, add);
  final a = _changedRange(add, del);
  return (del: (d.start, d.end), add: (a.start, a.end));
}

/// The last path segment of [path] (either separator).
String fileBaseName(String path) {
  final trimmed = path.replaceAll(RegExp(r'[/\\]+$'), '');
  final at = trimmed.lastIndexOf(RegExp(r'[/\\]'));
  return at < 0 ? trimmed : trimmed.substring(at + 1);
}

/// The one line for a changed file that has no text diff (settled wording).
String fileChangeLine(String path, String kind) {
  final name = fileBaseName(path);
  return switch (kind) {
    'added' => '$name was added',
    'deleted' => '$name was deleted',
    _ => '$name was replaced',
  };
}

/// Whether a snapshot [changePath] is the file the step worked on ([argsPath] as the model
/// gave it: equal, a suffix of the absolute path, or the same base name).
bool _sameFile(String changePath, String argsPath) {
  String norm(String p) => p.replaceAll('\\', '/');
  final change = norm(changePath);
  final given = norm(argsPath);
  return change == given || change.endsWith('/$given') || fileBaseName(change) == fileBaseName(given);
}

/// A parsed diff as monospace rows: gutter numbers, additions and deletions in the diff
/// colours, the changed middle of a 1-1 pair inverted. Big changes fold to their first
/// hunk behind `Show all` (settled).
class DiffView extends StatefulWidget {
  const DiffView({super.key, required this.lines});

  final List<DiffLine> lines;

  @override
  State<DiffView> createState() => _DiffViewState();
}

class _DiffViewState extends State<DiffView> {
  static const _foldAbove = 14;
  static const _firstHunkCap = 24;

  var _showAll = false;

  /// Index (in [DiffView.lines]) -> its paired line's changed range, for 1-1 pairs only.
  Map<int, (int, int)> _pairedRanges(List<DiffLine> lines) {
    final ranges = <int, (int, int)>{};
    var i = 0;
    while (i < lines.length) {
      if (lines[i].kind != DiffLineKind.del) {
        i++;
        continue;
      }
      var j = i;
      while (j < lines.length && lines[j].kind == DiffLineKind.del) {
        j++;
      }
      var k = j;
      while (k < lines.length && lines[k].kind == DiffLineKind.add) {
        k++;
      }
      if (j - i == 1 && k - j == 1) {
        final r = changedSpanRanges(lines[i].text, lines[j].text);
        ranges[i] = r.del;
        ranges[j] = r.add;
      }
      i = k;
    }
    return ranges;
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final lines = widget.lines;
    final folded = !_showAll && lines.length > _foldAbove;
    final ranges = _pairedRanges(lines);
    final visible = <int>[
      for (var i = 0; i < lines.length; i++)
        if (!folded || (lines[i].hunk == 0 && i < _firstHunkCap)) i,
    ];
    var maxNo = 1;
    for (final l in lines) {
      if (l.oldLine != null && l.oldLine! > maxNo) maxNo = l.oldLine!;
      if (l.newLine != null && l.newLine! > maxNo) maxNo = l.newLine!;
    }
    final gutterW = maxNo.toString().length * 8.0;
    final style = TextStyle(fontSize: FontSizes.small, height: 1.45, fontFamily: codeFont, color: c.textMuted);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        for (final i in visible) _row(lines[i], ranges[i], gutterW, style, c),
        if (folded)
          TextButton(
            key: const Key('diff-show-all'),
            style: TextButton.styleFrom(
              padding: const EdgeInsets.symmetric(horizontal: 6),
              minimumSize: const Size(0, 28),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            onPressed: () => setState(() => _showAll = true),
            child: Text('Show all', style: TextStyle(fontSize: FontSizes.small, color: c.textSecondary)),
          ),
      ],
    );
  }

  Widget _row(DiffLine line, (int, int)? range, double gutterW, TextStyle style, AppColors c) {
    if (line.kind == DiffLineKind.skip) {
      return Text('...', style: style);
    }
    final color = switch (line.kind) {
      DiffLineKind.add => c.diffAdd,
      DiffLineKind.del => c.diffDel,
      _ => c.textMuted,
    };
    final sign = switch (line.kind) {
      DiffLineKind.add => '+',
      DiffLineKind.del => '-',
      _ => ' ',
    };
    final base = style.copyWith(color: color);
    final TextSpan content;
    if (range == null || range.$1 >= range.$2) {
      content = TextSpan(text: '$sign${line.text}', style: base);
    } else {
      final (start, end) = (range.$1.clamp(0, line.text.length), range.$2.clamp(0, line.text.length));
      content = TextSpan(
        children: [
          TextSpan(text: '$sign${line.text.substring(0, start)}', style: base),
          TextSpan(
            text: line.text.substring(start, end),
            style: base.copyWith(color: c.page, backgroundColor: color),
          ),
          TextSpan(text: line.text.substring(end), style: base),
        ],
      );
    }
    final gutter = TextStyle(fontSize: FontSizes.tiny, color: c.textMuted, fontFamily: codeFont);
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          width: gutterW + 4,
          child: Text('${line.oldLine ?? ''}', textAlign: TextAlign.right, style: gutter),
        ),
        const SizedBox(width: 6),
        SizedBox(
          width: gutterW + 4,
          child: Text('${line.newLine ?? ''}', textAlign: TextAlign.right, style: gutter),
        ),
        const SizedBox(width: 8),
        Expanded(child: Text.rich(content)),
      ],
    );
  }
}

/// Lines from a step's own details (an edit's patch, else its display diff), or null when
/// the details carry neither.
List<DiffLine>? _detailsLines(StepData step) {
  final patch = step.details?['patch'];
  if (patch is String && patch.isNotEmpty) return parseUnifiedPatch(patch);
  final diff = step.details?['diff'];
  if (diff is String && diff.isNotEmpty) return parseDisplayDiff(diff);
  return null;
}

/// The preview lines of a still-running (or detail-less) edit, from its args' old/new text.
List<DiffLine>? _argsEditLines(StepData step) {
  final edits = step.args?['edits'];
  if (edits is! List || edits.isEmpty) return null;
  final lines = <DiffLine>[];
  for (final e in edits) {
    if (e is! Map) continue;
    final oldText = e['oldText'];
    final newText = e['newText'];
    if (oldText is String) {
      for (final l in oldText.split('\n')) {
        lines.add(DiffLine(kind: DiffLineKind.del, text: l));
      }
    }
    if (newText is String) {
      for (final l in newText.split('\n')) {
        lines.add(DiffLine(kind: DiffLineKind.add, text: l));
      }
    }
  }
  return lines.isEmpty ? null : lines;
}

/// The main input of a step (its path as the model gave it).
String _stepPath(StepData step) {
  if (step.argsText.isNotEmpty) return step.argsText;
  final path = step.args?['path'];
  return path is String ? path : '';
}

/// A step's expanded file changes: an edit's diff, a write's lines or its
/// `Rewrote` snapshot diff, any other step's changed-files list — each file with its
/// `Undo this file` (hidden while the step runs) and `Open` buttons. Changes are fetched
/// lazily on expand through [fetchChanges] (the chats state's snapshot fetch); steps whose
/// details already carry a diff never fetch.
class StepChangesView extends StatefulWidget {
  const StepChangesView({
    super.key,
    required this.step,
    this.fetchChanges,
    this.onUndo,
    this.onOpen,
    this.loadSpilled,
  });

  final StepData step;
  final Future<List<StepFileChange>> Function()? fetchChanges;
  final Future<bool> Function(String path)? onUndo;
  final void Function(String path)? onOpen;

  /// Loads a command's spilled full output file; null: stored text only.
  final Future<String?> Function(String path)? loadSpilled;

  @override
  State<StepChangesView> createState() => _StepChangesViewState();
}

class _StepChangesViewState extends State<StepChangesView> {
  static const _writePreviewLines = 8;

  List<StepFileChange>? _changes;
  var _fetchStarted = false;
  final _undone = <String>{};
  final _undoFailed = <String>{};

  @override
  void initState() {
    super.initState();
    _maybeFetch();
  }

  @override
  void didUpdateWidget(StepChangesView old) {
    super.didUpdateWidget(old);
    if (old.step.running && !widget.step.running) _maybeFetch();
  }

  void _maybeFetch() {
    // Edits never fetch: their details (or a running args preview) already show the diff.
    // Writes fetch to tell a new file from an overwrite; other steps fetch their list.
    if (_fetchStarted || widget.step.running || widget.fetchChanges == null) return;
    if (widget.step.name == 'edit') return;
    _fetchStarted = true;
    widget.fetchChanges!().then(
      (changes) {
        if (mounted) setState(() => _changes = changes);
      },
      onError: (_) {
        if (mounted) setState(() => _changes = const []);
      },
    );
  }

  Future<void> _undo(String path) async {
    final onUndo = widget.onUndo;
    if (onUndo == null) return;
    final ok = await onUndo(path);
    if (!mounted) return;
    setState(() {
      if (ok) {
        _undone.add(path);
        _undoFailed.remove(path);
      } else {
        _undoFailed.add(path);
      }
    });
  }

  void _open(String path) {
    final onOpen = widget.onOpen;
    if (onOpen != null) {
      onOpen(path);
    } else {
      unawaited(openTargetForTap(path));
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final step = widget.step;
    final body = switch (step.name) {
      'edit' => _editBody(c),
      'write' => _writeBody(c),
      _ => _otherBody(c),
    };
    if (body == null) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(left: 20, top: 2, bottom: 4),
      child: body,
    );
  }

  Widget? _editBody(AppColors c) {
    final lines = _detailsLines(widget.step) ?? _argsEditLines(widget.step);
    if (lines == null) return _resultFallback(c);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        _fileHeader(_stepPath(widget.step), _stepPath(widget.step)),
        DiffView(lines: lines),
      ],
    );
  }

  Widget? _writeBody(AppColors c) {
    final step = widget.step;
    final path = _stepPath(step);
    if (!step.running && widget.fetchChanges != null && _changes == null) return const SizedBox.shrink();
    StepFileChange? match;
    for (final change in _changes ?? const <StepFileChange>[]) {
      if (_sameFile(change.path, path)) {
        match = change;
        break;
      }
    }
    if (match != null && match.kind == 'modified' && match.diff != null) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          _fileHeader('Rewrote ${fileBaseName(match.path)}', match.path),
          DiffView(lines: parseUnifiedPatch(match.diff!)),
        ],
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        _fileHeader(path, match?.path ?? path),
        _contentPreview(c),
      ],
    );
  }

  Widget? _otherBody(AppColors c) {
    // A command's own output (colours C) sits above any files it changed; when Pi
    // spilled it to a file, Show all loads that file through the chats state.
    final step = widget.step;
    final spillPath = step.details?['fullOutputPath'];
    final output = step.name == 'bash' && step.resultText.trim().isNotEmpty
        ? CommandOutput(
            text: step.resultText,
            onLoadFull: (spillPath is String && !step.running && widget.loadSpilled != null)
                ? () => widget.loadSpilled!(spillPath)
                : null,
          )
        : null;
    final changes = _changes;
    if (changes == null || changes.isEmpty) return output ?? _resultFallback(c);
    final list = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        // Settled heading for several files; one file stands on its own line (texts §3).
        if (changes.length > 1)
          Text(
            'Changed ${changes.length} files:',
            style: TextStyle(fontSize: FontSizes.ui, height: 1.5, color: c.textMuted),
          ),
        for (final change in changes) ...[
          _fileHeader(fileBaseName(change.path), change.path),
          if (change.diff != null)
            DiffView(lines: parseUnifiedPatch(change.diff!))
          else
            Text(
              fileChangeLine(change.path, change.kind),
              style: TextStyle(fontSize: FontSizes.ui, height: 1.5, color: c.textMuted, fontFamily: codeFont),
            ),
        ],
      ],
    );
    if (output == null) return list;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [output, const SizedBox(height: 4), list],
    );
  }

  Widget _contentPreview(AppColors c) {
    final content = widget.step.args?['content'];
    final text = content is String ? content : '';
    var lines = text.isEmpty ? const <String>[] : text.split('\n');
    if (lines.isNotEmpty && lines.last.isEmpty) lines = lines.sublist(0, lines.length - 1);
    final style = TextStyle(fontSize: FontSizes.small, height: 1.45, fontFamily: codeFont, color: c.diffAdd);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        for (final l in lines.take(_writePreviewLines)) Text('+$l', style: style),
        if (lines.length > _writePreviewLines)
          Text('+${lines.length - _writePreviewLines} more lines', style: style.copyWith(color: c.textMuted)),
      ],
    );
  }

  Widget? _resultFallback(AppColors c) {
    final text = widget.step.resultText.trimRight();
    if (text.isEmpty) return null;
    return Text(
      text,
      style: TextStyle(fontSize: FontSizes.ui, height: 1.5, color: c.textMuted, fontFamily: codeFont),
    );
  }

  Widget _fileHeader(String title, String path) {
    final step = widget.step;
    final undoable = widget.onUndo != null && !step.running && !_undone.contains(path);
    final row = Row(
      children: [
        Expanded(
          child: Text(
            title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: FontSizes.ui, height: 1.5, color: context.colors.textMuted),
          ),
        ),
        if (undoable)
          TextButton(
            key: Key('step-undo-$path'),
            style: _smallButtonStyle(),
            onPressed: () => unawaited(_undo(path)),
            child: const Text('Undo this file'),
          ),
        TextButton(
          key: Key('step-open-$path'),
          style: _smallButtonStyle(),
          onPressed: step.running ? null : () => _open(path),
          child: const Text('Open'),
        ),
      ],
    );
    if (!_undoFailed.contains(path)) return row;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        row,
        Text(
          "Couldn't undo ${fileBaseName(path)}.",
          style: TextStyle(fontSize: FontSizes.ui, height: 1.5, color: context.colors.textMuted),
        ),
      ],
    );
  }

  ButtonStyle _smallButtonStyle() => TextButton.styleFrom(
        padding: const EdgeInsets.symmetric(horizontal: 6),
        minimumSize: const Size(0, 28),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        textStyle: const TextStyle(fontSize: FontSizes.small),
      );
}
