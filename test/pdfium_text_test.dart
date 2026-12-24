// PDF text reading: PDFium is the main reader; the own pure-Dart reader is
// the fallback when PDFium cannot open the file or returns no text.
// Run: flutter test test/pdfium_text_test.dart
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:runmyai/attachments/file_extractor.dart';

void main() {
  test('PDFium reads a PDF the own reader cannot (ASCII85+Flate streams)', () async {
    // plain.pdf (reportlab default filters) extracts to nothing with the own
    // reader, so text arriving here can only have come through PDFium.
    final bytes = await File('test/fixtures/plain.pdf').readAsBytes();
    expect(FileAttachmentExtractor.extractPdfText(bytes).text, isEmpty);
    final att = await FileAttachmentExtractor.fromFile(
      File('test/fixtures/plain.pdf'),
      modelSupportsVision: false,
    );
    expect(att.extractedText, contains('quick brown fox'));
    expect(att.extractedText, isNot(contains('\r')), reason: 'PDFium line breaks are normalized to newlines');
    expect(att.pdfScannedHint, isFalse);
  });

  test('PDFium reads columns, tables, symbols and CJK text', () async {
    final columns = await FileAttachmentExtractor.fromFile(
      File('test/fixtures/columns.pdf'),
      modelSupportsVision: false,
    );
    expect(columns.extractedText, contains('Left column line one'));
    expect(columns.extractedText, contains('Right column line one'));

    final table = await FileAttachmentExtractor.fromFile(
      File('test/fixtures/table.pdf'),
      modelSupportsVision: false,
    );
    expect(table.extractedText, contains('Alice'));
    expect(table.extractedText, contains('91'));

    final symbols = await FileAttachmentExtractor.fromFile(
      File('test/fixtures/symbols.pdf'),
      modelSupportsVision: false,
    );
    expect(symbols.extractedText, contains('\u20ac100'));

    final nonlatin = await FileAttachmentExtractor.fromFile(
      File('test/fixtures/nonlatin.pdf'),
      modelSupportsVision: false,
    );
    expect(nonlatin.extractedText, contains('\u6f22\u5b57\u6d4b\u8bd5'));
    expect(nonlatin.extractedText, contains('\u65e5\u672c\u8a9e'));
  });

  test('a scanned PDF falls through both readers to the scanned hint', () async {
    final att = await FileAttachmentExtractor.fromFile(
      File('test/fixtures/scanned.pdf'),
      modelSupportsVision: false,
    );
    expect(att.pdfScannedHint, isTrue);
    expect(att.extractedText, isNot(contains('Scanned page heading')));
  });

  test('the own reader still reads a plain FlateDecode PDF (fallback shape)', () async {
    final bytes = await File('test/fixtures/plain_flate.pdf').readAsBytes();
    final own = FileAttachmentExtractor.extractPdfText(bytes);
    expect(own.text, contains('quick brown fox'));
  });
}
