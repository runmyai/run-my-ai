/// The text of a Word, PowerPoint, OpenDocument or ebook file as markdown: its headings, lists, bold and italic text
/// and tables stay what they are, for the model and for the preview.
library;

/// One tag or one piece of text of an XML document, in order.
class _Tok {
  _Tok(this._m);

  final RegExpMatch _m;

  /// The tag's name; null for text.
  String? get name => _m[2];
  bool get closing => _m[1]!.isNotEmpty;
  bool get selfClosing => _m[4]!.isNotEmpty;
  String get text => unescapeXml(_m[5]!);

  String? attr(String name) => xmlAttr(_m[3]!, name);

  /// A yes / no property such as `<w:b/>` or `<w:b w:val="0"/>`.
  bool get on => !const {'0', 'false', 'off', 'none'}.contains(attr('w:val'));
}

final _tokenRe = RegExp('''<(/?)([\\w:.-]+)((?:"[^"]*"|'[^']*'|[^>"'])*?)(/?)>|([^<]+)''');
final _notContentRe = RegExp(r'<!--[\s\S]*?-->|<[?!][^>]*>');

/// The tags and texts of [xml], without those inside the elements named in [skip].
Iterable<_Tok> _tokens(String xml, [Set<String> skip = const {}]) sync* {
  String? skipping;
  var depth = 0;
  for (final m in _tokenRe.allMatches(xml.replaceAll(_notContentRe, ''))) {
    final t = _Tok(m);
    if (skipping == null) {
      if (t.name == null || !skip.contains(t.name)) {
        yield t;
      } else if (!t.closing && !t.selfClosing) {
        skipping = t.name;
        depth = 1;
      }
    } else if (t.name == skipping && !t.selfClosing) {
      depth += t.closing ? -1 : 1;
      if (depth == 0) skipping = null;
    }
  }
}

/// The attribute [name] in a tag's [attributes].
String? xmlAttr(String attributes, String name) {
  final m = RegExp('''(?:^|\\s)${RegExp.escape(name)}\\s*=\\s*(?:"([^"]*)"|'([^']*)')''').firstMatch(attributes);
  return m == null ? null : unescapeXml(m[1] ?? m[2]!);
}

final _entityRe = RegExp(r'&(?:#x([0-9a-fA-F]{1,6})|#(\d{1,7})|(amp|lt|gt|quot|apos|nbsp));');

String unescapeXml(String text) => text.replaceAllMapped(_entityRe, (m) {
  final code = m[1] != null ? int.parse(m[1]!, radix: 16) : (m[2] != null ? int.parse(m[2]!) : null);
  if (code != null) return code > 0x10FFFF ? m[0]! : String.fromCharCode(code);
  return const {'amp': '&', 'lt': '<', 'gt': '>', 'quot': '"', 'apos': "'", 'nbsp': ' '}[m[3]]!;
});

const _bold = 1, _italic = 2, _strike = 4;

/// Writes markdown from paragraphs and tables as a document's reader meets them.
class _Writer {
  final _out = StringBuffer();
  final _paragraphs = <List<({String text, int style})>>[];

  /// The open tables (one inside a cell of the other): rows of cells of paragraphs.
  final _tables = <List<List<List<String>>>>[];

  /// The list items the next one can sit under: their level and how far their text is in.
  final _items = <({int level, int width})>[];
  var _afterItem = false;

  bool get inParagraph => _paragraphs.isNotEmpty;

  void begin() => _paragraphs.add([]);

  void text(String text, [int style = 0]) {
    if (text.isEmpty || _paragraphs.isEmpty) return;
    final runs = _paragraphs.last;
    if (runs.isNotEmpty && runs.last.style == style) {
      runs.last = (text: runs.last.text + text, style: style);
    } else {
      runs.add((text: text, style: style));
    }
  }

  /// Ends the paragraph: a [heading] of that level, a list [item] (its level, from 0, and its marker), or plain text.
  void end({int heading = 0, ({int level, String marker})? item}) {
    if (_paragraphs.isEmpty) return;
    final runs = _paragraphs.removeLast();
    final inCell = _tables.isNotEmpty;
    final text = _join(heading > 0 ? [(text: runs.map((r) => r.text).join(), style: 0)] : runs);
    if (text.isEmpty) return;
    if (inCell) {
      if (_tables.last.isEmpty || _tables.last.last.isEmpty) return;
      final marker = item == null ? '' : '${item.marker == '-' ? '•' : item.marker} ';
      _tables.last.last.last.add('$marker${text.replaceAll('\n', '<br>')}');
    } else if (heading > 0) {
      _block('${'#' * heading.clamp(1, 6)} ${text.replaceAll('\n', ' ')}');
    } else if (item != null) {
      while (_items.isNotEmpty && _items.last.level >= item.level) {
        _items.removeLast();
      }
      final indent = ' ' * _items.fold(0, (sum, i) => sum + i.width);
      _items.add((level: item.level, width: item.marker.length + 1));
      final inner = '$indent${' ' * (item.marker.length + 1)}';
      if (_out.isNotEmpty) _out.write(_afterItem ? '\n' : '\n\n');
      _out.write('$indent${item.marker} ${text.replaceAll('\n', '\n$inner')}');
      _afterItem = true;
    } else {
      _block(text);
    }
  }

  void _block(String text) {
    if (_out.isNotEmpty) _out.write('\n\n');
    _out.write(text);
    _items.clear();
    _afterItem = false;
  }

  void beginTable() => _tables.add([]);
  void beginRow() => _tables.lastOrNull?.add([]);
  void beginCell() => _tables.lastOrNull?.lastOrNull?.add([]);

  /// Empty cells: the rest of a cell that spans several columns.
  void emptyCells(int count) {
    for (var i = 0; i < count.clamp(0, 100); i++) {
      beginCell();
    }
  }

  void endTable() {
    if (_tables.isEmpty) return;
    final rows = [
      for (final row in _tables.removeLast()) [for (final cell in row) cell.join('<br>')],
    ]..removeWhere((row) => row.every((cell) => cell.isEmpty));
    if (rows.isEmpty) return;
    final outer = _tables.lastOrNull?.lastOrNull?.lastOrNull;
    if (outer != null) {
      // (Markdown has no table inside a table.)
      for (final row in rows) {
        outer.add(row.where((cell) => cell.isNotEmpty).join(', '));
      }
      return;
    }
    _block(markdownTable([
      for (final row in rows) [for (final cell in row) cell.replaceAll('|', r'\|')],
    ]));
  }

  @override
  String toString() => _out.toString();

  /// The paragraph's [runs] as markdown. A style's marks go around its words, not the spaces beside them; where marks
  /// would not be read as such (against a letter or another style), tags are.
  static String _join(List<({String text, int style})> runs) {
    final parts = <({String text, int style})>[];
    for (final r in runs) {
      final words = r.text.trim();
      if (r.style == 0 || words.isEmpty) {
        parts.add((text: r.text, style: 0));
        continue;
      }
      final at = r.text.indexOf(words);
      if (at > 0) parts.add((text: r.text.substring(0, at), style: 0));
      parts.add((text: words, style: r.style));
      if (at + words.length < r.text.length) parts.add((text: r.text.substring(at + words.length), style: 0));
    }
    final out = StringBuffer();
    for (var i = 0; i < parts.length; i++) {
      final (:text, :style) = parts[i];
      final escaped = _escape(text);
      if (style == 0) {
        out.write(escaped);
        continue;
      }
      bool clear(int neighbour, bool before) {
        if (neighbour < 0 || neighbour >= parts.length) return true;
        final n = parts[neighbour];
        if (_spaceRe.hasMatch(before ? n.text[n.text.length - 1] : n.text[0])) return true;
        return n.style == 0 && _wordRe.hasMatch(before ? text[0] : text[text.length - 1]);
      }

      final marks = clear(i - 1, true) && clear(i + 1, false);
      final open = [
        if (style & _strike != 0) marks ? '~~' : '<s>',
        if (style & _bold != 0) marks ? '**' : '<b>',
        if (style & _italic != 0) marks ? '*' : '<i>',
      ];
      final close = [for (final o in open.reversed) marks ? o : o.replaceFirst('<', '</')];
      out.write('${open.join()}$escaped${close.join()}');
    }
    // (A line's leading spaces would make it code.)
    return out.toString().trim().split('\n').map((l) => l.trim().replaceFirstMapped(_lineStartRe, (m) => '\\${m[0]}')).join('\n');
  }

  static final _spaceRe = RegExp(r'\s');
  static final _wordRe = RegExp(r'[\p{L}\p{N}]', unicode: true);
  static final _lineStartRe = RegExp(r'^(?:#{1,6}(?=\s)|>)');
  static final _formulaRe = RegExp(r'\$[^\s$][^$]*\$(?!\d)');

  /// What markdown would read as a mark or a tag in a document's own words.
  static final _markRe = RegExp(
    r'\\(?=[!-/:-@\[-`{-~])' // a backslash that would hide the next character
    r'|`|~~'
    r'|\*(?=\S)|(?<=\S)\*'
    r'|(?<![\p{L}\p{N}_])_+(?=[^\s_])'
    r'|<(?=/?[a-zA-Z])'
    r'|(?<=\[[^\]]*)\](?=\()' // a link; its opening bracket cannot be the one: \[ starts a formula
    r'|(?<=\[)\^',
    unicode: true,
  );

  static String _escape(String text) {
    final s = text.replaceAllMapped(_markRe, (m) => m[0]!.split('').map((c) => '\\$c').join());
    return _formulaRe.hasMatch(s) ? s.replaceAll(r'$', r'\$') : s;
  }
}

/// [rows] as a markdown table (the first row is its head), every row as wide as the widest. The cells are written as
/// they are.
String markdownTable(List<List<String>> rows) {
  final width = rows.fold(0, (w, row) => row.length > w ? row.length : w);
  String line(List<String> cells) => '| ${[...cells, ...List.filled(width - cells.length, '')].join(' | ')} |';
  return [line(rows.first), line(List.filled(width, '---')), for (final row in rows.skip(1)) line(row)].join('\n');
}

/// Counts a document's numbered items: one count per list and level, the deeper ones starting again under each item.
class _Numbers {
  final _counts = <String, Map<int, int>>{};

  String next(String list, int level, [int start = 1]) {
    final counts = _counts.putIfAbsent(list, () => {});
    counts.removeWhere((l, _) => l > level);
    return '${counts[level] = (counts[level] ?? start - 1) + 1}.';
  }
}

/// A Word document's `word/document.xml`, with its `styles.xml` and `numbering.xml` for which paragraphs are headings
/// and list items.
String docxMarkdown(String document, {String styles = '', String numbering = ''}) {
  // Style id: its heading level (0: none) and the list it puts its paragraphs in.
  final styleOf = <String, ({int heading, String? list, int level})>{};
  for (final m in RegExp(r'<w:style\b([^>]*)>([\s\S]*?)</w:style>').allMatches(styles)) {
    final id = xmlAttr(m[1]!, 'w:styleId'), body = m[2]!;
    if (id == null) continue;
    final name = RegExp(r'<w:name\b([^>]*)>').firstMatch(body);
    styleOf[id] = (
      heading: _headingOf(name == null ? id : xmlAttr(name[1]!, 'w:val') ?? id),
      list: _wVal(body, 'numId'),
      level: int.tryParse(_wVal(body, 'ilvl') ?? '') ?? 0,
    );
  }
  // List id: per level, whether its items are numbered, and from what number.
  final levelsOf = <String, Map<int, ({String format, int start})>>{};
  final abstract = <String, Map<int, ({String format, int start})>>{
    for (final m in RegExp(r'<w:abstractNum\b([^>]*)>([\s\S]*?)</w:abstractNum>').allMatches(numbering))
      xmlAttr(m[1]!, 'w:abstractNumId') ?? '': {
        for (final l in RegExp(r'<w:lvl\b([^>]*)>([\s\S]*?)</w:lvl>').allMatches(m[2]!))
          int.tryParse(xmlAttr(l[1]!, 'w:ilvl') ?? '') ?? 0: (
            format: _wVal(l[2]!, 'numFmt') ?? 'decimal',
            start: int.tryParse(_wVal(l[2]!, 'start') ?? '') ?? 1,
          ),
      },
  };
  for (final m in RegExp(r'<w:num\b([^>]*)>([\s\S]*?)</w:num>').allMatches(numbering)) {
    levelsOf[xmlAttr(m[1]!, 'w:numId') ?? ''] = abstract[_wVal(m[2]!, 'abstractNumId')] ?? const {};
  }

  final out = _Writer();
  final numbers = _Numbers();
  // The open paragraphs' own settings (a text box holds paragraphs inside one).
  final settings = <({String? style, String? list, int? level})>[];
  var style = 0, span = 1;
  var inRun = false, inText = false;
  for (final t in _tokens(document, const {'mc:Fallback', 'w:moveFrom', 'w:del', 'w:sectPr'})) {
    switch (t.name) {
      case null:
        if (inText) out.text(t.text, style);
      case 'w:p':
        if (!t.closing) {
          out.begin();
          settings.add((style: null, list: null, level: null));
        }
        if (t.closing || t.selfClosing) {
          if (settings.isEmpty) break;
          final p = settings.removeLast();
          final named = styleOf[p.style] ?? (heading: _headingOf(p.style ?? ''), list: null, level: 0);
          final list = p.list ?? named.list;
          final level = p.level ?? named.level;
          final kind = levelsOf[list]?[level];
          final isItem = named.heading == 0 && list != null && list != '0' && kind?.format != 'none';
          out.end(
            heading: named.heading,
            item: !isItem
                ? null
                : (
                    level: level,
                    marker: kind == null || kind.format == 'bullet' ? '-' : numbers.next(list, level, kind.start),
                  ),
          );
        }
      case 'w:pStyle' when settings.isNotEmpty:
        settings.last = (style: t.attr('w:val'), list: settings.last.list, level: settings.last.level);
      case 'w:numId' when settings.isNotEmpty:
        settings.last = (style: settings.last.style, list: t.attr('w:val'), level: settings.last.level);
      case 'w:ilvl' when settings.isNotEmpty:
        settings.last = (style: settings.last.style, list: settings.last.list, level: int.tryParse(t.attr('w:val') ?? ''));
      case 'w:r':
        inRun = !t.closing && !t.selfClosing;
        style = 0;
      case 'w:b' when inRun:
        style = t.on ? style | _bold : style & ~_bold;
      case 'w:i' when inRun:
        style = t.on ? style | _italic : style & ~_italic;
      case 'w:strike' when inRun:
        style = t.on ? style | _strike : style & ~_strike;
      case 'w:rStyle' when inRun:
        style |= switch (t.attr('w:val')) { 'Strong' => _bold, 'Emphasis' => _italic, _ => 0 };
      case 'w:t' || 'm:t':
        inText = !t.closing && !t.selfClosing;
      // (The tab stops in a paragraph's settings have the same name.)
      case 'w:tab' when inRun:
        out.text('\t', style);
      case 'w:br' || 'w:cr' when inRun && t.attr('w:type') == null:
        out.text('\n', style);
      case 'w:noBreakHyphen':
        out.text('-', style);
      case 'w:tbl':
        t.closing ? out.endTable() : out.beginTable();
      case 'w:tr' when !t.closing:
        out.beginRow();
      case 'w:tc':
        if (!t.closing) {
          out.beginCell();
          span = 1;
        } else {
          out.emptyCells(span - 1);
          span = 1;
        }
      case 'w:gridSpan':
        span = int.tryParse(t.attr('w:val') ?? '') ?? 1;
    }
  }
  return out.toString();
}

int _headingOf(String styleName) {
  final name = styleName.toLowerCase();
  if (name == 'title') return 1;
  return int.tryParse(RegExp(r'^heading ?(\d)$').firstMatch(name)?[1] ?? '') ?? 0;
}

/// The `w:val` of the first `w:[tag]` in [xml].
String? _wVal(String xml, String tag) {
  final m = RegExp('<w:$tag\\b([^>]*)>').firstMatch(xml);
  return m == null ? null : xmlAttr(m[1]!, 'w:val');
}

/// A PowerPoint slide: its title, and the rest as markdown.
({String title, String body}) slideMarkdown(String slide) {
  final out = _Writer(), titles = _Writer();
  final numbers = _Numbers();
  String? place; // the kind of box: 'title', 'body' ...; null: a text box of its own
  var style = 0, level = 0, shape = 0;
  String? bullet;
  var inText = false;
  for (final t in _tokens(slide, const {'mc:Fallback'})) {
    final to = place == 'title' || place == 'ctrTitle' ? titles : out;
    switch (t.name) {
      case null:
        if (inText) to.text(t.text, style);
      case 'p:sp':
        place = null;
        shape++;
      case 'p:ph':
        place = t.attr('type') ?? 'body';
      case 'a:p':
        if (!t.closing) {
          to.begin();
          level = 0;
          bullet = null;
        }
        if (t.closing || t.selfClosing) {
          // (The slide's number, date and footer are not part of what it says.)
          if (const {'sldNum', 'dt', 'ftr'}.contains(place)) {
            out._paragraphs.removeLast();
            break;
          }
          final kind = bullet ?? (place == 'body' || place == 'obj' ? 'a:buChar' : 'a:buNone');
          to.end(
            item: kind == 'a:buNone' || identical(to, titles)
                ? null
                : (level: level, marker: kind == 'a:buAutoNum' ? numbers.next('$shape', level) : '-'),
          );
        }
      case 'a:pPr' when !t.closing:
        level = int.tryParse(t.attr('lvl') ?? '') ?? 0;
      case 'a:buNone' || 'a:buChar' || 'a:buAutoNum' when !t.closing:
        bullet = t.name;
      case 'a:r' || 'a:fld':
        style = 0;
      case 'a:rPr' when !t.closing:
        style = (t.attr('b') == '1' ? _bold : 0) | (t.attr('i') == '1' ? _italic : 0);
      case 'a:t':
        inText = !t.closing && !t.selfClosing;
      case 'a:br' when !t.closing:
        to.text('\n', style);
      case 'a:tbl':
        t.closing ? out.endTable() : out.beginTable();
      case 'a:tr' when !t.closing:
        out.beginRow();
      // (A cell merged into the one beside it is in the file too, empty.)
      case 'a:tc' when !t.closing:
        place = null;
        out.beginCell();
    }
  }
  return (title: titles.toString().replaceAll(RegExp(r'\s*\n\s*'), ' '), body: out.toString());
}

/// An OpenDocument text or presentation's `content.xml`.
String odfMarkdown(String content) {
  final styleOf = <String, int>{
    for (final m in RegExp(r'<style:style\b([^>]*[^/])>([\s\S]*?)</style:style>').allMatches(content))
      if (xmlAttr(m[1]!, 'style:family') == 'text')
        xmlAttr(m[1]!, 'style:name') ?? '':
            (m[2]!.contains('fo:font-weight="bold"') ? _bold : 0) |
            (m[2]!.contains('fo:font-style="italic"') ? _italic : 0),
  };
  final numbered = <String>{
    for (final m in RegExp(r'<text:list-style\b([^>]*[^/])>([\s\S]*?)</text:list-style>').allMatches(content))
      if (m[2]!.trimLeft().startsWith('<text:list-level-style-number')) xmlAttr(m[1]!, 'style:name') ?? '',
  };
  final out = _Writer();
  final numbers = _Numbers();
  final lists = <bool>[], spans = <int>[];
  var heading = 0, slide = 0, list = 0;
  // Whether the paragraph is the first of its list item, which has the marker.
  var itemStarts = false;
  for (final t in _tokens(content, const {'office:annotation', 'text:tracked-changes', 'office:automatic-styles'})) {
    switch (t.name) {
      case null:
        if (out.inParagraph) out.text(t.text, spans.fold(0, (s, v) => s | v));
      case 'text:p' || 'text:h':
        if (!t.closing) {
          out.begin();
          heading = t.name == 'text:h' ? int.tryParse(t.attr('text:outline-level') ?? '') ?? 1 : 0;
        }
        if (t.closing || t.selfClosing) {
          final level = lists.length - 1;
          out.end(
            heading: heading,
            item: heading > 0 || !itemStarts || level < 0
                ? null
                : (level: level, marker: lists.last ? numbers.next('$list', level) : '-'),
          );
          itemStarts = false;
        }
      case 'text:span' when !t.selfClosing:
        if (!t.closing) {
          spans.add(styleOf[t.attr('text:style-name')] ?? 0);
        } else if (spans.isNotEmpty) {
          spans.removeLast();
        }
      case 'text:s':
        out.text(' ' * (int.tryParse(t.attr('text:c') ?? '') ?? 1).clamp(1, 100));
      case 'text:tab':
        out.text('\t');
      case 'text:line-break':
        out.text('\n');
      case 'text:list' when !t.selfClosing:
        if (t.closing) {
          if (lists.isNotEmpty) lists.removeLast();
        } else {
          if (lists.isEmpty) list++;
          final name = t.attr('text:style-name');
          lists.add(name == null && lists.isNotEmpty ? lists.last : numbered.contains(name));
        }
      case 'text:list-item':
        itemStarts = !t.closing;
      case 'draw:page' when !t.closing:
        out
          ..begin()
          ..text('Slide ${++slide}')
          ..end(heading: 2);
      case 'table:table' when !t.selfClosing:
        t.closing ? out.endTable() : out.beginTable();
      case 'table:table-row' when !t.closing:
        out.beginRow();
      case 'table:table-cell' || 'table:covered-table-cell' when !t.closing:
        out.beginCell();
    }
  }
  return out.toString();
}

/// The sheets of an OpenDocument spreadsheet's `content.xml`: each one's name and its rows of cells.
List<({String name, List<List<String>> rows})> odsSheets(String content, {required int maxRows}) {
  final sheets = <({String name, List<List<String>> rows})>[];
  final cell = StringBuffer();
  var row = <String>[];
  var rowTimes = 1, cellTimes = 1, paragraphs = 0;
  var inParagraph = false;
  int times(_Tok t, String what) => int.tryParse(t.attr('table:number-$what-repeated') ?? '') ?? 1;
  for (final t in _tokens(content, const {'office:annotation', 'draw:frame', 'office:automatic-styles'})) {
    switch (t.name) {
      case null:
        if (inParagraph) cell.write(t.text);
      case 'text:p':
        inParagraph = !t.closing && !t.selfClosing;
        if (inParagraph && paragraphs++ > 0) cell.write(' ');
      case 'text:s':
        cell.write(' ');
      case 'table:table' when !t.closing:
        sheets.add((name: t.attr('table:name') ?? 'Sheet ${sheets.length + 1}', rows: []));
      case 'table:table-row':
        if (!t.closing) {
          row = [];
          rowTimes = times(t, 'rows');
        }
        if ((t.closing || t.selfClosing) && sheets.isNotEmpty) {
          while (row.isNotEmpty && row.last.isEmpty) {
            row.removeLast();
          }
          // (The empty rest of a sheet is one row, repeated a million times. One row over the limit tells there
          // were more.)
          for (var i = 0; row.isNotEmpty && i < rowTimes && sheets.last.rows.length <= maxRows; i++) {
            sheets.last.rows.add(row);
          }
        }
      case 'table:table-cell' || 'table:covered-table-cell':
        if (!t.closing) {
          cell.clear();
          paragraphs = 0;
          cellTimes = times(t, 'columns');
        }
        if (t.closing || t.selfClosing) {
          for (var i = 0; i < cellTimes && row.length < 1000; i++) {
            row.add(cell.toString().trim());
          }
        }
    }
  }
  return sheets;
}

/// A chapter of an ebook (XHTML).
String htmlMarkdown(String html) {
  final out = _Writer();
  final numbers = _Numbers();
  final lists = <bool>[];
  var style = 0, list = 0;
  ({int level, String marker})? item;
  void end([int heading = 0]) {
    if (!out.inParagraph) return;
    out.end(heading: heading, item: heading > 0 ? null : item);
    item = null;
  }

  for (final t in _tokens(html, const {'head', 'script', 'style'})) {
    final name = t.name?.toLowerCase();
    switch (name) {
      case null:
        final text = t.text.replaceAll(RegExp(r'\s+'), ' ');
        if (!out.inParagraph) {
          if (text == ' ') break;
          out.begin();
        }
        out.text(text, style);
      case 'h1' || 'h2' || 'h3' || 'h4' || 'h5' || 'h6':
        end(t.closing ? int.parse(name[1]) : 0);
      case 'b' || 'strong':
        style = t.closing ? style & ~_bold : style | _bold;
      case 'i' || 'em':
        style = t.closing ? style & ~_italic : style | _italic;
      case 'br' when out.inParagraph:
        out.text('\n', style);
      case 'ul' || 'ol':
        end();
        if (!t.closing) {
          if (lists.isEmpty) list++;
          lists.add(name == 'ol');
        } else if (lists.isNotEmpty) {
          lists.removeLast();
        }
      case 'li':
        end();
        item = t.closing || lists.isEmpty
            ? null
            : (level: lists.length - 1, marker: lists.last ? numbers.next('$list', lists.length - 1) : '-');
      case 'p' || 'div' || 'section' || 'blockquote' || 'pre' || 'body' || 'caption':
        end();
      case 'table':
        end();
        t.closing ? out.endTable() : out.beginTable();
      case 'tr':
        end();
        if (!t.closing) out.beginRow();
      case 'td' || 'th':
        end();
        if (!t.closing) {
          out.beginCell();
          out.emptyCells((int.tryParse(t.attr('colspan') ?? '') ?? 1) - 1);
        }
    }
  }
  end();
  return out.toString();
}
