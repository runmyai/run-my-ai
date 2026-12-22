import 'package:flutter/material.dart';

import '../theme.dart';

/// What the preview of a spreadsheet or a CSV file shows, from top to bottom.
sealed class PreviewItem {}

/// A sheet's name, or a note such as what was left out.
class PreviewLine extends PreviewItem {
  PreviewLine(this.text, {this.heading = false});
  final String text;
  final bool heading;
}

class PreviewRows extends PreviewItem {
  PreviewRows(this.rows);
  final List<List<String>> rows;
}

final _cutRe = RegExp(r'^\[Truncated: .*\]$', multiLine: true);

/// The sheets in the text of an attached spreadsheet (a `## name` heading, then its rows as `| a | b |`).
List<PreviewItem> sheetItems(String text) {
  final items = <PreviewItem>[];
  for (final line in text.split('\n')) {
    if (line.trim().isEmpty) continue;
    if (!line.startsWith('|')) {
      final heading = line.startsWith('## ');
      items.add(PreviewLine(heading ? line.substring(3) : line, heading: heading));
      continue;
    }
    final cells = line.substring(1).split(RegExp(r'(?<!\\)\|')).map((c) => c.trim().replaceAll(r'\|', '|')).toList();
    if (cells.length > 1 && cells.last.isEmpty) cells.removeLast();
    if (cells.every((c) => c == '---')) continue;
    if (items.lastOrNull case PreviewRows(:final rows)) {
      rows.add(cells);
    } else {
      items.add(PreviewRows([cells]));
    }
  }
  return items;
}

/// The rows of a CSV file; [tabs]: they are separated by tabs, else by the mark its first line has the most of.
List<PreviewItem> csvItems(String text, {bool tabs = false}) {
  var separator = tabs ? '\t' : ',';
  if (!tabs) {
    final first = text.trimLeft().split('\n').first.replaceAll(RegExp('"[^"]*"'), '');
    int count(String mark) => mark.allMatches(first).length;
    for (final mark in const [';', '\t', '|']) {
      if (count(mark) > count(separator)) separator = mark;
    }
  }
  final items = <PreviewItem>[];
  void add(String part) {
    final rows = _csvRows(part.trim(), separator);
    if (rows.isNotEmpty) items.add(PreviewRows(rows));
  }

  // (The part before a cut can end inside quotes: the part after is read on its own.)
  final cut = _cutRe.firstMatch(text);
  if (cut == null) {
    add(text);
  } else {
    add(text.substring(0, cut.start));
    items.add(PreviewLine(cut[0]!));
    add(text.substring(cut.end));
  }
  return items;
}

List<List<String>> _csvRows(String text, String separator) {
  final rows = <List<String>>[];
  var row = <String>[];
  final cell = StringBuffer();
  var quoted = false;
  void endCell() {
    row.add(cell.toString().trim());
    cell.clear();
  }

  void endRow() {
    endCell();
    if (row.any((c) => c.isNotEmpty)) rows.add(row);
    row = [];
  }

  for (var i = 0; i < text.length; i++) {
    final c = text[i];
    if (quoted) {
      if (c != '"') {
        cell.write(c);
      } else if (i + 1 < text.length && text[i + 1] == '"') {
        cell.write('"');
        i++;
      } else {
        quoted = false;
      }
    } else if (c == '"' && cell.toString().trim().isEmpty) {
      quoted = true;
    } else if (c == separator) {
      endCell();
    } else if (c == '\n') {
      endRow();
    } else if (c != '\r') {
      cell.write(c);
    }
  }
  if (text.isNotEmpty) endRow();
  return rows;
}

/// Tables with grid lines, scrolled both ways; only the rows on screen are built.
class PreviewTables extends StatefulWidget {
  const PreviewTables({super.key, required this.text, required this.extension, required this.side});

  /// The attached file's text and its kind (`csv`, `tsv`, else a spreadsheet).
  final String text;
  final String extension;

  /// Room on the left and right.
  final double side;

  @override
  State<PreviewTables> createState() => _PreviewTablesState();
}

class _PreviewTablesState extends State<PreviewTables> {
  static const _minColumn = 48.0, _maxColumn = 360.0, _cellPadding = 9.0;
  static final _numberRe = RegExp(r'^[-+(]?[$€£¥₹]?\s?-?[\d.,\s]*\d\)?\s?%?$');

  final _down = ScrollController();
  final _across = ScrollController();

  /// One entry per line shown; a row knows its table's column widths.
  final _lines = <({PreviewLine? line, List<String> cells, List<double> widths, bool first})>[];
  double _width = 0;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _measure();
  }

  @override
  void didUpdateWidget(PreviewTables old) {
    super.didUpdateWidget(old);
    if (old.text != widget.text || old.extension != widget.extension) _measure();
  }

  @override
  void dispose() {
    _down.dispose();
    _across.dispose();
    super.dispose();
  }

  /// Each column is as wide as its longest text, within limits (a longer one wraps).
  void _measure() {
    _lines.clear();
    _width = 0;
    final painter = TextPainter(textDirection: TextDirection.ltr, textScaler: MediaQuery.textScalerOf(context));
    final style = DefaultTextStyle.of(context).style.merge(const TextStyle(fontSize: FontSizes.ui));
    final items = switch (widget.extension) {
      'csv' || 'tsv' => csvItems(widget.text, tabs: widget.extension == 'tsv'),
      _ => sheetItems(widget.text),
    };
    for (final item in items) {
      if (item is PreviewLine) {
        _lines.add((line: item, cells: const [], widths: const [], first: false));
        continue;
      }
      final rows = (item as PreviewRows).rows;
      final longest = <String>[];
      for (final row in rows) {
        for (var c = 0; c < row.length; c++) {
          if (c == longest.length) longest.add('');
          for (final line in row[c].split('\n')) {
            if (line.length > longest[c].length) longest[c] = line;
          }
        }
      }
      final widths = [
        for (final text in longest)
          ((painter
                        ..text = TextSpan(text: text.length > 80 ? text.substring(0, 80) : text, style: style)
                        ..layout())
                      .width +
                  2 * _cellPadding +
                  // (The longest text by letters is not always the widest one.)
                  8)
              .ceilToDouble()
              .clamp(_minColumn, _maxColumn),
      ];
      final width = widths.fold(1.0, (sum, w) => sum + w);
      if (width > _width) _width = width;
      for (var r = 0; r < rows.length; r++) {
        _lines.add((line: null, cells: rows[r], widths: widths, first: r == 0));
      }
    }
    painter.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return LayoutBuilder(
      builder: (context, box) {
        final across = _width + 2 * widget.side;
        return ScrollConfiguration(
          behavior: ScrollConfiguration.of(context).copyWith(scrollbars: false),
          child: Scrollbar(
            controller: _down,
            // (The list is inside the sideways scroll; its bar stays at the window's edge.)
            notificationPredicate: (n) => n.depth == 1,
            child: Scrollbar(
              controller: _across,
              // (Around both scrolls: inside, it would take the sideways drags.)
              child: SelectionArea(
                child: SingleChildScrollView(
                  controller: _across,
                  scrollDirection: Axis.horizontal,
                  child: SizedBox(
                    width: across > box.maxWidth ? across : box.maxWidth,
                    child: ListView.builder(
                      key: const Key('preview-table'),
                      controller: _down,
                      padding: EdgeInsets.fromLTRB(widget.side, 12, widget.side, 16),
                      itemCount: _lines.length,
                      itemBuilder: (context, i) => _line(i, c),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _line(int i, AppColors c) {
    final (:line, :cells, :widths, :first) = _lines[i];
    if (line != null) {
      return Padding(
        padding: EdgeInsets.only(top: i == 0 ? 0 : 14, bottom: 6),
        child: Text(
          line.text,
          style: line.heading
              ? TextStyle(fontSize: FontSizes.body, fontWeight: FontWeight.w600, color: c.text)
              : TextStyle(fontSize: FontSizes.small, color: c.textMuted),
        ),
      );
    }
    final edge = BorderSide(color: c.border);
    return Align(
      alignment: Alignment.centerLeft,
      child: IntrinsicHeight(
        child: Row(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (var k = 0; k < widths.length; k++)
              Container(
                width: widths[k] + (k == 0 ? 1 : 0),
                padding: const EdgeInsets.symmetric(horizontal: _cellPadding, vertical: 5),
                decoration: BoxDecoration(
                  border: Border(
                    left: k == 0 ? edge : BorderSide.none,
                    top: first ? edge : BorderSide.none,
                    right: edge,
                    bottom: edge,
                  ),
                ),
                child: Text(
                  k < cells.length ? cells[k] : '',
                  textAlign: k < cells.length && _numberRe.hasMatch(cells[k]) ? TextAlign.right : TextAlign.left,
                  style: TextStyle(fontSize: FontSizes.ui, height: 1.4, color: c.text),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
