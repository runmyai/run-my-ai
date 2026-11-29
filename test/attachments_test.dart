import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:runmyai/attachments/clipboard_and_drop.dart';
import 'package:runmyai/attachments/file_extractor.dart';
import 'package:runmyai/attachments/image_processor.dart';
import 'package:runmyai/attachments/supported_formats.dart';
import 'package:runmyai/data/attachments.dart';
import 'package:runmyai/data/chat_db.dart';
import 'package:runmyai/data/models.dart';
import 'package:runmyai/engine/commands.dart';
import 'package:runmyai/engine/context_fit.dart';
import 'package:runmyai/theme.dart';
import 'package:runmyai/ui/attachment_widgets.dart';

Uint8List _makeSyntheticTextImage(int w, int h) {
  // White background with crisp black horizontal/vertical glyph strokes -> textbook text screenshot.
  final rgba = Uint8List(w * h * 4);
  for (var i = 0; i < rgba.length; i += 4) {
    rgba[i] = 250;
    rgba[i + 1] = 250;
    rgba[i + 2] = 250;
    rgba[i + 3] = 255;
  }
  for (var y = 20; y < h - 20; y += 18) {
    for (var x = 20; x < w - 20; x += 6) {
      if ((x + y) % 12 < 6) {
        for (var dy = 0; dy < 8 && y + dy < h; dy++) {
          for (var dx = 0; dx < 2 && x + dx < w; dx++) {
            final idx = ((y + dy) * w + (x + dx)) * 4;
            rgba[idx] = 15;
            rgba[idx + 1] = 15;
            rgba[idx + 2] = 15;
          }
        }
      }
    }
  }
  return rgba;
}

Uint8List _makeSyntheticNaturalPhoto(int w, int h) {
  // Smooth continuous multi-tone gradient + subtle low-frequency waves -> natural photograph.
  final rgba = Uint8List(w * h * 4);
  for (var y = 0; y < h; y++) {
    for (var x = 0; x < w; x++) {
      final i = (y * w + x) * 4;
      final r = (40 + (x * 170) ~/ w + (sin(y * 0.03) * 18)).round().clamp(0, 255);
      final g = (30 + (y * 165) ~/ h + (cos(x * 0.025) * 20)).round().clamp(0, 255);
      final b = (50 + ((x + y) * 120) ~/ (w + h)).clamp(0, 255);
      rgba[i] = r;
      rgba[i + 1] = g;
      rgba[i + 2] = b;
      rgba[i + 3] = 255;
    }
  }
  return rgba;
}

Uint8List _zipOf(Map<String, String> entries) {
  final archive = Archive();
  for (final MapEntry(:key, :value) in entries.entries) {
    final bytes = utf8.encode(value);
    archive.addFile(ArchiveFile(key, bytes.length, bytes));
  }
  return Uint8List.fromList(ZipEncoder().encode(archive));
}

void main() {
  group('SupportedFormats', () {
    test('classifies images, PDF, office docs, code, and blocks binaries', () {
      expect(SupportedFormats.classify('shot.png'), SupportedFileCategory.image);
      expect(SupportedFormats.classify('photo.HEIC'), SupportedFileCategory.image);
      expect(SupportedFormats.classify('report.pdf'), SupportedFileCategory.pdf);
      expect(SupportedFormats.classify('spec.docx'), SupportedFileCategory.officeDocx);
      expect(SupportedFormats.classify('budget.xlsx'), SupportedFileCategory.officeXlsx);
      expect(SupportedFormats.classify('deck.pptx'), SupportedFileCategory.officePptx);
      expect(SupportedFormats.classify('kernel.cu'), SupportedFileCategory.plainText);
      expect(SupportedFormats.classify('Makefile'), SupportedFileCategory.plainText);
      expect(SupportedFormats.classify('app.exe'), SupportedFileCategory.unsupportedBinary);
      expect(SupportedFormats.classify('model.gguf'), SupportedFileCategory.unsupportedBinary);
    });

    test('binary detector accepts UTF-8 text and rejects null-heavy binaries', () {
      expect(SupportedFormats.isLikelyTextBytes(Uint8List.fromList(utf8.encode('hello\nworld\t123'))), isTrue);
      expect(SupportedFormats.isLikelyTextBytes(Uint8List.fromList([0x7F, 0x45, 0x4C, 0x46, 0, 0, 0, 1])), isFalse);
    });
  });

  group('SmartImageProcessor', () {
    test('distinguishes tiny-text screenshots from natural smooth photos', () {
      final textRgba = _makeSyntheticTextImage(512, 320);
      final photoRgba = _makeSyntheticNaturalPhoto(512, 320);

      final textAnalysis = SmartImageProcessor.analyzeRgba(
        rgba: textRgba,
        width: 512,
        height: 320,
        losslessSourceHint: true,
      );
      final photoAnalysis = SmartImageProcessor.analyzeRgba(
        rgba: photoRgba,
        width: 512,
        height: 320,
        losslessSourceHint: false,
      );

      expect(textAnalysis.isTextHeavy, isTrue);
      expect(photoAnalysis.isTextHeavy, isFalse);
    });

    test('saves context on natural photos while preserving resolution for tiny-text screenshots', () {
      final photoPlan = SmartImageProcessor.computeSmartImagePlan(
        width: 4000,
        height: 3000,
        mode: ImageQualityMode.auto,
        detectedTextHeavy: false,
        patchAlign: 32,
        modelMaxTokens: 4096,
      );
      final textPlan = SmartImageProcessor.computeSmartImagePlan(
        width: 2560,
        height: 1440,
        mode: ImageQualityMode.auto,
        detectedTextHeavy: true,
        patchAlign: 32,
        modelMaxTokens: 4096,
      );
      final compactPlan = SmartImageProcessor.computeSmartImagePlan(
        width: 2560,
        height: 1440,
        mode: ImageQualityMode.compact,
        detectedTextHeavy: true,
        patchAlign: 32,
        modelMaxTokens: 4096,
      );

      expect(photoPlan.slices.length, 1);
      expect(photoPlan.totalEstimatedTokens, lessThanOrEqualTo(SmartImageProcessor.autoPhotoMaxTokens));
      expect(photoPlan.slices.first.dstWidth % 32, 0);
      expect(photoPlan.slices.first.dstHeight % 32, 0);

      // Dense 2560x1440 text screenshot stays crisp at full resolution (3600 tokens <= 3600 high-text cap).
      expect(textPlan.effectiveHighText, isTrue);
      expect(textPlan.slices.first.dstWidth, 2560);
      expect(textPlan.slices.first.dstHeight, 1440);
      expect(textPlan.slices.first.detail, 'high');

      // Explicit compact mode caps tightly and requests detail="low".
      expect(compactPlan.totalEstimatedTokens, lessThanOrEqualTo(SmartImageProcessor.compactMaxTokens));
      expect(compactPlan.slices.first.detail, 'low');
      expect(compactPlan.slices.first.maxTokens, SmartImageProcessor.compactMaxTokens);
    });

    test('slices ultra-tall scrolling screenshots into overlapping high-detail tiles', () {
      final plan = SmartImageProcessor.computeSmartImagePlan(
        width: 1080,
        height: 4800,
        mode: ImageQualityMode.auto,
        detectedTextHeavy: true,
        patchAlign: 32,
        modelMaxTokens: 4096,
      );
      expect(plan.slices.length, greaterThanOrEqualTo(3));
      expect(plan.slices.length, lessThanOrEqualTo(SmartImageProcessor.maxTiles));
      // Adjacent tiles overlap vertically so text lines at tile boundaries are never cut in half.
      expect(plan.slices[1].srcY, lessThan(plan.slices[0].srcY + plan.slices[0].srcHeight));
      for (final s in plan.slices) {
        expect(s.dstWidth % 32, 0);
        expect(s.dstHeight % 32, 0);
        expect(s.detail, 'high');
      }
    });
  });

  group('FileAttachmentExtractor', () {
    test('extracts .docx, .xlsx, .pptx, .rtf, and digital .pdf text cleanly', () {
      final docx = _zipOf({
        'word/document.xml':
            '<w:document><w:body><w:p><w:r><w:t>Hello &amp; Welcome</w:t></w:r></w:p>'
            '<w:p><w:r><w:t>Second line</w:t></w:r></w:p></w:body></w:document>',
      });
      expect(FileAttachmentExtractor.extractDocxText(docx), 'Hello & Welcome\nSecond line');

      final xlsx = _zipOf({
        'xl/sharedStrings.xml': '<sst><si><t>Model</t></si><si><t>Score</t></si><si><t>Qwen</t></si></sst>',
        'xl/worksheets/sheet1.xml':
            '<worksheet><sheetData>'
            '<row><c t="s"><v>0</v></c><c t="s"><v>1</v></c></row>'
            '<row><c t="s"><v>2</v></c><c><v>95.5</v></c></row>'
            '</sheetData></worksheet>',
      });
      final xlsxText = FileAttachmentExtractor.extractXlsxText(xlsx);
      expect(xlsxText, contains('| Model | Score |'));
      expect(xlsxText, contains('| Qwen | 95.5 |'));

      final pptx = _zipOf({
        'ppt/slides/slide1.xml': '<p:sld><a:p><a:r><a:t>Roadmap Q4</a:t></a:r></a:p></p:sld>',
        'ppt/notesSlides/notesSlide1.xml': '<p:notes><a:p><a:r><a:t>Mention Qwen vision</a:t></a:r></a:p></p:notes>',
      });
      final pptxText = FileAttachmentExtractor.extractPptxText(pptx);
      expect(pptxText, contains('## Slide 1'));
      expect(pptxText, contains('Roadmap Q4'));
      expect(pptxText, contains('Mention Qwen vision'));

      expect(FileAttachmentExtractor.extractRtfText(r'{\rtf1\ansi Hello \b World\par Line 2}'), 'Hello World\nLine 2');

      // Minimal valid uncompressed PDF with one page and text stream.
      const pdfStr = '%PDF-1.4\n1 0 obj << /Type /Page >> endobj\n'
          '2 0 obj << /Length 64 >>\nstream\nBT /F1 12 Tf (Quarterly Revenue Report 2026: 42.5M USD total growth) Tj ET\nendstream\nendobj\n';
      final pdf = FileAttachmentExtractor.extractPdfText(Uint8List.fromList(latin1.encode(pdfStr)));
      expect(pdf.pageCount, 1);
      expect(pdf.text, contains('Quarterly Revenue Report 2026'));
      expect(pdf.likelyScanned, isFalse);
    });

    test('flags empty/image-only PDFs as likelyScanned', () {
      const scannedPdf = '%PDF-1.4\n1 0 obj << /Type /Page >> endobj\n2 0 obj << /Subtype /Image >>\nstream\nXXXX\nendstream\n';
      final res = FileAttachmentExtractor.extractPdfText(Uint8List.fromList(latin1.encode(scannedPdf)));
      expect(res.likelyScanned, isTrue);
    });
  });

  group('OpenAI payload, mmproj discovery, persistence, and DIB wrapping', () {
    test('builds plain string for text-only and OpenAI multipart array with detail for attachments', () {
      expect(buildOpenAiMessageContent('hi', const []), 'hi');

      const att = ChatAttachment(
        id: 'a1',
        name: 'receipt.png',
        kind: AttachmentKind.image,
        mimeType: 'image/png',
        sizeBytes: 1234,
        formatLabel: 'IMG',
        estimatedTokens: 1024,
        detectedTextHeavy: true,
        imageParts: [
          AttachmentImagePart(
            mimeType: 'image/png',
            width: 1024,
            height: 1024,
            estimatedTokens: 1024,
            base64Data: 'AAAA',
            detail: 'high',
          ),
        ],
      );
      final parts = buildOpenAiMessageContent('Read the total', const [att]) as List<Map<String, Object?>>;
      expect(parts.length, 2);
      expect(parts[0]['type'], 'image_url');
      final imgUrl = parts[0]['image_url']! as Map<String, Object?>;
      expect(imgUrl['url'], 'data:image/png;base64,AAAA');
      expect(imgUrl['detail'], 'high');
      expect(parts[1], {'type': 'text', 'text': 'Read the total'});
    });

    test('discovers mmproj sidecars and injects --mmproj and -ub', () {
      final found = discoverMmprojPath(
        '/models/Qwen3.8-Flash-Next.gguf',
        directoryFiles: const ['Qwen3.8-Flash-Next.gguf', 'mmproj-F16.gguf', 'mmproj-BF16.gguf'],
      );
      expect(found, endsWith('mmproj-BF16.gguf'));

      final args = withVisionArgs(
        const ['-c', '65536', '--moe-stream', 'model'],
        '/models/Qwen3.8-Flash-Next.gguf',
        contextLength: 65536,
        mmprojPath: '/models/mmproj-BF16.gguf',
      );
      expect(args, containsAllInOrder(['--mmproj', '/models/mmproj-BF16.gguf']));
      expect(args, containsAllInOrder(['-ub', '4096']));
    });

    test('ChatDb persists and reloads attachments cleanly across SQLite and JSON chat files', () {
      final tmp = Directory.systemTemp.createTempSync('runmyai-att-db-');
      try {
        final dataDir = Directory('${tmp.path}/data')..createSync();
        final chatsDir = Directory('${tmp.path}/chats')..createSync();
        final db = ChatDb.open(dataDir, chatsDir);
        final now = DateTime.utc(2026, 11, 29);
        db.createChat(ChatInfo(id: 'c1', title: 'Vision test', createdAt: now, updatedAt: now));
        const att = ChatAttachment(
          id: 'att1',
          name: 'code.py',
          kind: AttachmentKind.text,
          mimeType: 'text/plain',
          sizeBytes: 24,
          formatLabel: 'PY',
          estimatedTokens: 6,
          extractedText: 'print("hello world")',
        );
        db.addMessage('c1', 0, const ChatMessage(Role.user, 'Explain this', attachments: [att]), parent: ChatDb.noParent);
        db.writeFiles();
        db.close();

        // Reopen from disk and verify round-trip.
        final db2 = ChatDb.open(dataDir, chatsDir);
        final msgs = db2.messages('c1');
        expect(msgs.length, 1);
        expect(msgs.first.attachments.length, 1);
        expect(msgs.first.attachments.first.name, 'code.py');
        expect(msgs.first.attachments.first.extractedText, 'print("hello world")');
        db2.close();
      } finally {
        tmp.deleteSync(recursive: true);
      }
    });

    test('ContextFit accounts for attached image and text tokens', () {
      const bigImg = ChatAttachment(
        id: 'i1',
        name: 'big.png',
        kind: AttachmentKind.image,
        mimeType: 'image/png',
        sizeBytes: 100000,
        estimatedTokens: 3800,
      );
      expect(ContextFit.surelyFits(const [ChatMessage(Role.user, 'hi', attachments: [bigImg])], 4096), isFalse);
      expect(ContextFit.surelyFits(const [ChatMessage(Role.user, 'hi', attachments: [bigImg])], 65536), isTrue);
    });

    test('wrapDibAsBmp produces valid BMP header', () {
      final dib = Uint8List(40 + 16);
      ByteData.sublistView(dib)
        ..setUint32(0, 40, Endian.little)
        ..setInt32(4, 2, Endian.little)
        ..setInt32(8, 2, Endian.little)
        ..setUint16(12, 1, Endian.little)
        ..setUint16(14, 32, Endian.little);
      final bmp = DesktopClipboardAndDrop.wrapDibAsBmp(dib)!;
      expect(bmp[0], 0x42);
      expect(bmp[1], 0x4D);
      expect(bmp.length, 14 + dib.length);
    });

    testWidgets('DraftAttachmentsStrip renders chips, mode pills, warnings, and callbacks', (tester) async {
      // Valid 1x1 transparent PNG so Image.memory decodes cleanly in widget test.
      const tinyPngB64 =
          'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==';
      const imgAtt = ChatAttachment(
        id: 'img1',
        name: 'receipt.png',
        kind: AttachmentKind.image,
        mimeType: 'image/png',
        sizeBytes: 68,
        formatLabel: 'PNG',
        estimatedTokens: 1200,
        qualityMode: ImageQualityMode.auto,
        detectedTextHeavy: true,
        imageParts: [
          AttachmentImagePart(
            mimeType: 'image/png',
            width: 1120,
            height: 840,
            estimatedTokens: 1200,
            detail: 'high',
            base64Data: tinyPngB64,
          ),
        ],
      );
      const pdfAtt = ChatAttachment(
        id: 'pdf1',
        name: 'report.pdf',
        kind: AttachmentKind.pdf,
        mimeType: 'application/pdf',
        sizeBytes: 2048,
        formatLabel: 'PDF',
        pdfPageCount: 4,
        estimatedTokens: 640,
        extractedText: 'Quarterly revenue',
      );

      ChatAttachment? cycled;
      ChatAttachment? toggled;
      ChatAttachment? removed;

      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(Brightness.light),
          home: Scaffold(
            body: DraftAttachmentsStrip(
              attachments: const [imgAtt, pdfAtt],
              dataDir: null,
              modelSupportsVision: true,
              hasVisionProjector: false,
              busy: false,
              onRemove: (a) => removed = a,
              onCycleImageMode: (a) => cycled = a,
              onTogglePdfMode: (a) => toggled = a,
            ),
          ),
        ),
      );

      expect(find.byKey(const Key('draft-attachment-img1')), findsOneWidget);
      expect(find.byKey(const Key('draft-attachment-pdf1')), findsOneWidget);
      expect(find.textContaining('mmproj-BF16.gguf'), findsOneWidget);
      expect(find.text('Auto · Text'), findsOneWidget);
      expect(find.text('Text'), findsOneWidget);

      await tester.tap(find.byKey(const Key('attachment-mode-img1')));
      await tester.tap(find.byKey(const Key('attachment-pdf-mode-pdf1')));
      await tester.tap(find.byKey(const Key('attachment-remove-pdf1')));
      await tester.pump();

      expect(cycled?.id, 'img1');
      expect(toggled?.id, 'pdf1');
      expect(removed?.id, 'pdf1');
    });

    testWidgets('MessageAttachmentsView renders sent images and document chips', (tester) async {
      const tinyPngB64 =
          'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==';
      const imgAtt = ChatAttachment(
        id: 'img2',
        name: 'chart.png',
        kind: AttachmentKind.image,
        mimeType: 'image/png',
        sizeBytes: 68,
        formatLabel: 'PNG',
        estimatedTokens: 512,
        imageParts: [
          AttachmentImagePart(
            mimeType: 'image/png',
            width: 800,
            height: 600,
            estimatedTokens: 512,
            detail: 'low',
            base64Data: tinyPngB64,
          ),
        ],
      );
      const docAtt = ChatAttachment(
        id: 'doc2',
        name: 'notes.docx',
        kind: AttachmentKind.text,
        mimeType: 'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
        sizeBytes: 1200,
        formatLabel: 'DOCX',
        estimatedTokens: 320,
        extractedText: 'Meeting notes',
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(Brightness.light),
          home: const Scaffold(
            body: MessageAttachmentsView(
              attachments: [imgAtt, docAtt],
              dataDir: null,
            ),
          ),
        ),
      );

      expect(find.byType(Image), findsOneWidget);
      expect(find.text('notes.docx'), findsOneWidget);
      expect(find.text('~320 tok'), findsOneWidget);
    });
  });
}
