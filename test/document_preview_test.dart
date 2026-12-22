// Attached documents and spreadsheets keep their headings, lists, bold text and tables: in the text the model gets
// (lib/attachments/document_markdown.dart, file_extractor.dart) and in the preview (lib/ui/preview_table.dart).
import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:runmyai/attachments/document_markdown.dart';
import 'package:runmyai/attachments/file_extractor.dart';
import 'package:runmyai/data/attachments.dart';
import 'package:runmyai/theme.dart';
import 'package:runmyai/ui/attachment_widgets.dart';
import 'package:runmyai/ui/markdown/md_parse.dart';
import 'package:runmyai/ui/markdown/md_view.dart';
import 'package:runmyai/ui/preview_table.dart';

Uint8List _zip(Map<String, String> files) {
  final archive = Archive();
  files.forEach((name, text) => archive.addFile(ArchiveFile.bytes(name, utf8.encode(text))));
  return ZipEncoder().encodeBytes(archive);
}

String _p(String runs, [String settings = '']) => '<w:p><w:pPr>$settings</w:pPr>$runs</w:p>';
String _r(String text, [String look = '']) =>
    '<w:r><w:rPr>$look</w:rPr><w:t xml:space="preserve">$text</w:t></w:r>';
String _doc(String body) => '<w:document><w:body>$body</w:body></w:document>';

/// The drawn words of [markdown]'s only paragraph, each with its style.
List<(String, int)> _drawn(String markdown) {
  final p = parseBlocks(markdown).single as MdParagraph;
  return [for (final r in parseInline(markdown, p.lines)) (markdown.substring(r.from, r.to), r.style)];
}

void main() {
  group('Word', () {
    test('headings by the style\'s own name, bold and italic text, bullets and numbers', () {
      final text = docxMarkdown(
        _doc([
          _p(_r('Report'), '<w:pStyle w:val="Titel"/>'),
          _p(_r('Costs'), '<w:pStyle w:val="berschrift2"/>'),
          _p('${_r('All ')}${_r('good ', '<w:b/>')}${_r('here', '<w:i/>')}${_r('.', '<w:b w:val="0"/>')}'),
          _p(_r('one'), '<w:numPr><w:ilvl w:val="0"/><w:numId w:val="1"/></w:numPr>'),
          _p(_r('inside'), '<w:numPr><w:ilvl w:val="1"/><w:numId w:val="1"/></w:numPr>'),
          _p(_r('two'), '<w:numPr><w:ilvl w:val="0"/><w:numId w:val="1"/></w:numPr>'),
          _p(_r('dot'), '<w:pStyle w:val="Punkt"/>'),
        ].join()),
        styles: '<w:style w:styleId="Titel"><w:name w:val="Title"/></w:style>'
            '<w:style w:styleId="berschrift2"><w:name w:val="heading 2"/></w:style>'
            '<w:style w:styleId="Punkt"><w:name w:val="List Bullet"/><w:pPr><w:numPr><w:numId w:val="2"/></w:numPr></w:pPr></w:style>',
        numbering: '<w:abstractNum w:abstractNumId="7"><w:lvl w:ilvl="0"><w:start w:val="1"/><w:numFmt w:val="decimal"/></w:lvl>'
            '<w:lvl w:ilvl="1"><w:numFmt w:val="bullet"/></w:lvl></w:abstractNum>'
            '<w:abstractNum w:abstractNumId="8"><w:lvl w:ilvl="0"><w:numFmt w:val="bullet"/></w:lvl></w:abstractNum>'
            '<w:num w:numId="1"><w:abstractNumId w:val="7"/></w:num><w:num w:numId="2"><w:abstractNumId w:val="8"/></w:num>',
      );
      expect(text, '# Report\n\n## Costs\n\nAll **good** *here*.\n\n1. one\n   - inside\n2. two\n- dot');
    });

    test('a table, with a merged cell, a bar in a cell and two paragraphs in one', () {
      String cell(String inside, [String settings = '']) => '<w:tc><w:tcPr>$settings</w:tcPr>$inside</w:tc>';
      final text = docxMarkdown(_doc('<w:tbl>'
          '<w:tr>${cell(_p(_r('Name')))}${cell(_p(_r('Notes')))}${cell(_p(_r('N')))}</w:tr>'
          '<w:tr>${cell(_p(_r('a|b')))}${cell('${_p(_r('first'))}${_p(_r('second'))}', '<w:gridSpan w:val="2"/>')}</w:tr>'
          '</w:tbl>${_p(_r('after'))}'));
      expect(text, '| Name | Notes | N |\n| --- | --- | --- |\n| a\\|b | first<br>second |  |\n\nafter');
    });

    test('deleted text, field codes and the second copy of a text box are left out', () {
      final text = docxMarkdown(_doc(_p('${_r('kept')}<w:del><w:r><w:delText>gone</w:delText></w:r></w:del>'
          '<w:r><w:instrText>PAGE</w:instrText></w:r>'
          '<w:r><mc:AlternateContent><mc:Choice>${_p(_r('box'))}</mc:Choice>'
          '<mc:Fallback>${_p(_r('box'))}</mc:Fallback></mc:AlternateContent></w:r>')));
      expect(text, 'box\n\nkept');
    });

    test('the document\'s own characters are shown as they are, never read as marks', () {
      for (final words in [r'2 * 3 * 4 and a*b*c', r'snake_case_name _x_', r'C:\Users\me', '# 5', '> quoted', r'$5 and $6$', '<b>not bold</b>', '[a](b)', '[^1] note', '`x`', '~~s~~', r'a \* b']) {
        final md = docxMarkdown(_doc(_p(_r(words.replaceAll('<', '&lt;').replaceAll('>', '&gt;')))));
        final drawn = _drawn(md);
        expect(drawn.map((d) => d.$1).join(), words, reason: md);
        expect(drawn.every((d) => d.$2 == 0), isTrue, reason: md);
      }
      expect(docxMarkdown(_doc(_p(_r('snake_case and C:\\Users, 5 * 3')))), 'snake_case and C:\\Users, 5 * 3');
    });

    test('bold right against other letters is still read as bold', () {
      final md = docxMarkdown(_doc(_p('${_r('Name:', '<w:b/>')}${_r('Ann')}${_r('x', '<w:i/>')}${_r('y', '<w:b/>')}')));
      expect(_drawn(md), [('Name:', MdRun.bold), ('Ann', 0), ('x', MdRun.italic), ('y', MdRun.bold)]);
    });
  });

  test('PowerPoint: titles, bullets, a text box, a table; the slide number is left out', () {
    String shape(String place, String body) => '<p:sp><p:nvSpPr><p:nvPr>$place</p:nvPr></p:nvSpPr><p:txBody>$body</p:txBody></p:sp>';
    String p(String text, [String settings = '']) => '<a:p><a:pPr $settings/><a:r><a:rPr/><a:t>$text</a:t></a:r></a:p>';
    final text = FileAttachmentExtractor.extractPptxText(_zip({
      'ppt/slides/slide1.xml': '<p:sld>'
          '${shape('<p:ph type="title"/>', p('Plan'))}'
          '${shape('<p:ph idx="1"/>', p('first') + p('deeper', 'lvl="1"'))}'
          '${shape('', p('free text'))}'
          '${shape('<p:ph type="sldNum"/>', p('1'))}'
          '<a:tbl><a:tr><a:tc><a:txBody>${p('A')}</a:txBody></a:tc><a:tc><a:txBody>${p('B')}</a:txBody></a:tc></a:tr>'
          '<a:tr><a:tc><a:txBody>${p('1')}</a:txBody></a:tc><a:tc><a:txBody>${p('2')}</a:txBody></a:tc></a:tr></a:tbl>'
          '</p:sld>',
    }));
    expect(text, '## Slide 1: Plan\n\n- first\n  - deeper\n\nfree text\n\n| A | B |\n| --- | --- |\n| 1 | 2 |');
  });

  test('OpenDocument text: headings, lists, bold and a table', () {
    final text = FileAttachmentExtractor.extractOdfText(_zip({
      'content.xml': '<office:document-content><office:automatic-styles>'
          '<style:style style:name="T1" style:family="text"><style:text-properties fo:font-weight="bold"/></style:style>'
          '<text:list-style style:name="L1"><text:list-level-style-number text:level="1"/></text:list-style>'
          '</office:automatic-styles><office:body><office:text>'
          '<text:h text:outline-level="2">Head</text:h>'
          '<text:p>so <text:span text:style-name="T1">bold</text:span><text:s text:c="2"/>it is</text:p>'
          '<text:list text:style-name="L1"><text:list-item><text:p>one</text:p>'
          '<text:list text:style-name="X"><text:list-item><text:p>in</text:p></text:list-item></text:list></text:list-item>'
          '<text:list-item><text:p>two</text:p></text:list-item></text:list>'
          '<table:table><table:table-row><table:table-cell><text:p>a</text:p></table:table-cell>'
          '<table:table-cell><text:p>b</text:p></table:table-cell></table:table-row></table:table>'
          '</office:text></office:body></office:document-content>',
    }));
    expect(text, '## Head\n\nso **bold**  it is\n\n1. one\n   - in\n2. two\n\n| a | b |\n| --- | --- |');
  });

  test('an ebook chapter: headings, lists and a table', () {
    final text = htmlMarkdown('<html><head><title>x</title></head><body><h1>One</h1><p>Some <b>bold</b>\n text &amp; more.</p>'
        '<ul><li>a</li><li>b</li></ul><table><tr><th>k</th><th>v</th></tr><tr><td>1</td><td>2</td></tr></table></body></html>');
    expect(text, '# One\n\nSome **bold** text & more.\n\n- a\n- b\n\n| k | v |\n| --- | --- |\n| 1 | 2 |');
  });

  group('spreadsheets', () {
    test('Excel: cells in their own columns, sheet names, dates, yes / no, and no stray digits', () {
      final text = FileAttachmentExtractor.extractXlsxText(_zip({
        'xl/workbook.xml': '<workbook><sheets><sheet name="Costs &amp; more" sheetId="2" r:id="rId2"/><sheet name="Other" sheetId="1" r:id="rId1"/></sheets></workbook>',
        'xl/_rels/workbook.xml.rels': '<Relationships><Relationship Id="rId1" Target="worksheets/sheet1.xml"/><Relationship Id="rId2" Target="/xl/worksheets/sheet2.xml"/></Relationships>',
        'xl/styles.xml': '<styleSheet><numFmts><numFmt numFmtId="164" formatCode="d\\-mmm;@"/><numFmt numFmtId="165" formatCode="[Red]0.00&quot;days&quot;"/></numFmts>'
            '<cellXfs><xf numFmtId="0"/><xf numFmtId="14"/><xf numFmtId="164"/><xf numFmtId="165"/><xf numFmtId="22"/></cellXfs></styleSheet>',
        'xl/worksheets/sheet1.xml': '<worksheet><sheetData><row r="1"><c r="A1" t="inlineStr"><is><t>x</t></is></c></row></sheetData></worksheet>',
        'xl/worksheets/sheet2.xml': '<worksheet><sheetData>'
            '<row r="1"><c r="A1" t="inlineStr"><is><t>when</t></is></c><c r="C1" t="inlineStr"><is><t>much</t></is></c><c r="AB1"><v>7</v></c></row>'
            '<row r="2"><c r="A2" s="1"><v>45292</v></c><c r="C2"><v>33.299999999999997</v></c></row>'
            '<row r="3"><c r="C3" s="3"><v>2</v></c><c r="AB3" t="b"><v>1</v></c></row>'
            '<row r="4"><c r="A4" s="2"><v>45293</v></c><c r="C4" s="4"><v>45292.5</v></c></row>'
            '</sheetData></worksheet>',
      }));
      expect(
        text,
        '## Costs & more\n| when | much | 7 |\n| --- | --- | --- |\n| 2024-01-01 | 33.3 |  |\n|  | 2 | TRUE |\n'
        '| 2024-01-02 | 2024-01-01 12:00 |  |\n\n## Other\n| x |\n| --- |',
      );
    });

    test('Excel: rows over the limit are counted out', () {
      final rows = [for (var i = 1; i <= 5; i++) '<row r="$i"><c r="A$i"><v>$i</v></c></row>'].join();
      final text = FileAttachmentExtractor.extractXlsxText(
          _zip({'xl/worksheets/sheet1.xml': '<sheetData>$rows</sheetData>'}), maxRowsPerSheet: 3);
      expect(text, '## Sheet 1\n| 1 |\n| --- |\n| 2 |\n| 3 |\n... (more rows omitted: only the first 3 are here)');
    });

    test('OpenDocument: repeated cells, and the million empty rows at the end of a sheet', () {
      String cell(String text, [String more = '']) => '<table:table-cell $more><text:p>$text</text:p></table:table-cell>';
      final text = FileAttachmentExtractor.extractOdfText(_zip({
        'content.xml': '<office:spreadsheet><table:table table:name="Data">'
            '<table:table-row>${cell('a')}<table:table-cell table:number-columns-repeated="2"/>${cell('b')}'
            '<table:table-cell table:number-columns-repeated="16380"/></table:table-row>'
            '<table:table-row>${cell('5', 'table:number-columns-repeated="2"')}</table:table-row>'
            '<table:table-row table:number-rows-repeated="1048574"><table:table-cell table:number-columns-repeated="16384"/></table:table-row>'
            '</table:table></office:spreadsheet>',
      }));
      expect(text, '## Data\n| a |  | b |\n| --- | --- | --- |\n| 5 | 5 |  |');
    });

    List<List<String>> rowsOf(PreviewItem item) => (item as PreviewRows).rows;

    test('the sheets are read back from the text', () {
      final items = sheetItems('## One\n| a\\|b |  |\n| --- | --- |\n| 1 | 2 |\n\n[Truncated: omitted 5 of 9 characters]\n\n| 3 | 4 |\n\n## Two\n| x |');
      expect((items[0] as PreviewLine).text, 'One');
      expect(rowsOf(items[1]), [['a|b', ''], ['1', '2']]);
      expect((items[2] as PreviewLine).heading, isFalse);
      expect(rowsOf(items[3]), [['3', '4']]);
      expect((items[4] as PreviewLine).text, 'Two');
      expect(rowsOf(items[5]), [['x']]);
    });

    test('CSV: quotes, line breaks inside them, other separators, a cut file', () {
      expect(rowsOf(csvItems('a,b\r\n"x, ""y""","two\nlines"\n\n1,').single), [['a', 'b'], ['x, "y"', 'two\nlines'], ['1', '']]);
      expect(rowsOf(csvItems('a;b;c\n1,5;2;3').single), [['a', 'b', 'c'], ['1,5', '2', '3']]);
      expect(rowsOf(csvItems('a,b\tc', tabs: true).single), [['a,b', 'c']]);
      final cut = csvItems('a,"open\n\n[Truncated: omitted 5 of 9 characters]\n\n3,4');
      expect(cut, hasLength(3));
      expect(rowsOf(cut.last), [['3', '4']]);
    });
  });

  group('preview', () {
    ChatAttachment file(String name, String text) => ChatAttachment(
        id: name, name: name, kind: AttachmentKind.text, mimeType: 'x', sizeBytes: 1, extractedText: text);

    Future<void> show(WidgetTester tester, ChatAttachment a) => tester.pumpWidget(MaterialApp(
          theme: ThemeData(extensions: const [AppColors.light]),
          home: Scaffold(body: AttachmentPreview(attachments: [a], index: 0, dataDir: null)),
        ));

    testWidgets('a spreadsheet and a CSV file show as a table, a document as a document', (tester) async {
      await show(tester, file('a.xlsx', '## Costs\n| name | n |\n| --- | --- |\n| tea | 5 |'));
      expect(find.byKey(const Key('preview-table')), findsOneWidget);
      expect(find.text('Costs'), findsOneWidget);
      expect(find.text('tea'), findsOneWidget);
      expect(find.textContaining('---'), findsNothing);
      // The cells of a column line up, and the rows sit right under each other.
      expect(tester.getTopRight(find.text('5')).dx, tester.getTopRight(find.byType(Container).last).dx - 10);

      await show(tester, file('b.csv', 'x,y\n1,2'));
      expect(find.text('y'), findsOneWidget);

      await show(tester, file('c.docx', '# Head\n\nSome **bold** text'));
      expect(find.byType(MarkdownView), findsOneWidget);
      expect(find.textContaining('**', findRichText: true), findsNothing);

      await show(tester, file('d.py', 'x = 1  # y'));
      expect(find.byKey(const Key('preview-text')), findsOneWidget);
    });

    testWidgets('a wide and long table builds only what is on screen and scrolls both ways', (tester) async {
      final row = [for (var i = 0; i < 40; i++) 'column $i'].join(',');
      await show(tester, file('big.csv', [for (var i = 0; i < 5000; i++) '$i,$row'].join('\n')));
      expect(find.byType(IntrinsicHeight).evaluate().length, lessThan(60));
      await tester.dragFrom(const Offset(400, 400), const Offset(0, -3000));
      await tester.pumpAndSettle();
      expect(find.text('0'), findsNothing);
      await tester.dragFrom(const Offset(400, 400), const Offset(-8000, 0));
      await tester.pumpAndSettle();
      expect(tester.getTopRight(find.text('column 39').first).dx, lessThan(800));
      expect(tester.takeException(), isNull);
    });
  });
}
