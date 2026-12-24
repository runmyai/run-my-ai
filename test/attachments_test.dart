import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:archive/archive.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:runmyai/attachments/attachment_budget.dart';
import 'package:runmyai/attachments/clipboard_and_drop.dart';
import 'package:runmyai/attachments/file_extractor.dart';
import 'package:runmyai/attachments/image_processor.dart';
import 'package:runmyai/attachments/run_tool.dart';
import 'package:runmyai/attachments/supported_formats.dart';
import 'package:runmyai/backend/backend.dart';
import 'package:runmyai/backend/engine_backend.dart';
import 'package:runmyai/data/attachments.dart';
import 'package:runmyai/data/chat_db.dart';
import 'package:runmyai/data/chat_store.dart';
import 'package:runmyai/data/models.dart';
import 'package:runmyai/data/storage.dart';
import 'package:runmyai/engine/commands.dart';
import 'package:runmyai/engine/context_fit.dart';
import 'package:runmyai/system/folders.dart';
import 'package:runmyai/theme.dart';
import 'package:runmyai/ui/attachment_widgets.dart';
import 'store_models.dart';
import 'system_paths.dart';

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
  setUp(useTestStoreModels);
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
      expect(FileAttachmentExtractor.extractDocxText(docx), 'Hello & Welcome\n\nSecond line');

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

    test('extractWholeText returns a .docx whole text from a file', () async {
      final dir = Directory.systemTemp.createTempSync('runmyai-whole-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final docx = _zipOf({
        'word/document.xml':
            '<w:document><w:body><w:p><w:r><w:t>Alpha docx text</w:t></w:r></w:p></w:body></w:document>',
      });
      final file = File('${dir.path}/doc.docx')..writeAsBytesSync(docx);
      expect(await FileAttachmentExtractor.extractWholeText(file), contains('Alpha docx text'));
    });

    test('extractWholeText does not head/tail-cut a long PDF', () async {
      final dir = Directory.systemTemp.createTempSync('runmyai-whole-pdf-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final lines = [for (var i = 1; i <= 4000; i++) '(line $i padding padding padding) Tj'];
      final pdfStr =
          '%PDF-1.4\n1 0 obj << /Type /Page >> endobj\n'
          '2 0 obj << /Length ${lines.join('\n').length} >>\nstream\nBT /F1 12 Tf\n${lines.join('\n')}\nET\nendstream\nendobj\n';
      final file = File('${dir.path}/big.pdf')..writeAsStringSync(pdfStr);
      final text = await FileAttachmentExtractor.extractWholeText(file);
      expect(text.length, greaterThan(120000));
      expect(text, contains('line 4000 padding'));
      expect(text, isNot(contains('[Truncated:')));
    });

    test('extractWholeText rejects files over the size limit and non-docx .doc', () async {
      final dir = Directory.systemTemp.createTempSync('runmyai-whole-big-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final big = File('${dir.path}/big.pdf');
      await big.writeAsString(List.filled(51 * 1024 * 1024, 'x').join());
      await expectLater(FileAttachmentExtractor.extractWholeText(big), throwsFormatException);
      final doc = File('${dir.path}/old.doc')..writeAsStringSync('not a real doc');
      await expectLater(FileAttachmentExtractor.extractWholeText(doc), throwsFormatException);
    });

    test('extract cache key is a content hash; pruning caps oldest-first', () async {
      final dir = Directory.systemTemp.createTempSync('runmyai-cache-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final cacheDir = FileAttachmentExtractor.extractCacheDirIn(dir.path);
      expect(cacheDir.path, samePath('${dir.path}/extract-cache'));
      final k1 = FileAttachmentExtractor.extractCacheKeyForBytes(Uint8List.fromList([1, 2, 3]));
      expect(k1, FileAttachmentExtractor.extractCacheKeyForBytes(Uint8List.fromList([1, 2, 3])));
      expect(k1, isNot(FileAttachmentExtractor.extractCacheKeyForBytes(Uint8List.fromList([1, 2, 4]))));
      expect(k1, isNot(FileAttachmentExtractor.extractCacheKeyForBytes(Uint8List.fromList([1, 2, 3, 4]))));

      await cacheDir.create(recursive: true);
      for (var i = 0; i < 3; i++) {
        final f = File('${cacheDir.path}/f$i.txt')..writeAsStringSync('x' * 100);
        await f.setLastModified(DateTime(2026, 1, 1).add(Duration(days: i)));
      }
      await FileAttachmentExtractor.pruneExtractCache(cacheDir, maxBytes: 150);
      expect(File('${cacheDir.path}/f0.txt').existsSync(), isFalse);
      expect(File('${cacheDir.path}/f2.txt').existsSync(), isTrue);
    });
  });

  group('OpenAI payload, mmproj discovery, persistence, and DIB wrapping', () {
    test('builds plain string for text-only and OpenAI multipart array with detail for attachments', () {
      expect(buildOpenAiMessageContent('hi', const []), 'hi');

      final att = ChatAttachment(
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
            data: Uint8List.fromList([0, 0, 0]),
            detail: 'high',
          ),
        ],
      );
      final parts = buildOpenAiMessageContent('Read the total', [att]) as List<Map<String, Object?>>;
      expect(parts.length, 2);
      expect(parts[0]['type'], 'image_url');
      final imgUrl = parts[0]['image_url']! as Map<String, Object?>;
      expect(imgUrl['url'], 'data:image/png;base64,AAAA');
      expect(imgUrl['detail'], 'high');
      expect(parts[1], {'type': 'text', 'text': 'Read the total'});
    });

    test('the model is told where each attached file is, and none of it shows in the message', () {
      final chats = Directory('/chats/attachments');
      AttachmentImagePart part(String? stored) =>
          AttachmentImagePart(mimeType: 'image/png', width: 8, height: 8, estimatedTokens: 1, storagePath: stored);
      ChatAttachment file(String name, AttachmentKind kind, {String? path, String? text, List<String?> images = const []}) =>
          ChatAttachment(
            id: name, name: name, kind: kind, mimeType: '', sizeBytes: 1, sourcePath: path, extractedText: text,
            pdfAsImages: kind == AttachmentKind.pdf, imageParts: [for (final i in images) part(i)],
          );
      final cases = {
        file('a.txt', AttachmentKind.text, path: '/home/a.txt', text: 'hello'):
            '<file name="a.txt" path="/home/a.txt">\nhello\n</file>',
        file('b.png', AttachmentKind.image, path: '/home/b.png', images: ['c/b.png']):
            '[Attached image "b.png"; its file: /home/b.png]',
        file('pasted.png', AttachmentKind.image, images: ['c/p_0.png']):
            '[Attached image "pasted.png"; its file: ${chats.path}${Platform.pathSeparator}c${Platform.pathSeparator}p_0.png]',
        file('tall.png', AttachmentKind.image, images: ['c/t_0.png', 'c/t_1.png']):
            '[Attached tall image "tall.png" split into 2 overlapping slices top-to-bottom]',
        file('d.pdf', AttachmentKind.pdf, path: '/home/d.pdf', images: ['c/d_0.png']):
            '[Attached PDF "d.pdf" rendered as 1 page image(s); its file: /home/d.pdf]',
      };
      cases.forEach((a, line) {
        final content = buildOpenAiMessageContent('hi', [a], dataDir: chats) as List;
        expect((content.first as Map)['text'], line);
        expect(a.contributed(line), isTrue);
        expect(a.contributed('hi'), isFalse);
      });
      // Sent before the model was told the place.
      expect(cases.keys.first.contributed('<file name="a.txt">\nhello\n</file>'), isTrue);
      expect(cases.keys.last.contributed('[Attached PDF "d.pdf" rendered as 1 page image(s)]'), isTrue);
    });

    test('the vision file goes in with --mmproj-on-demand, only when there is one; the batch size is left alone', () {
      const args = ['-c', '65536', '--moe-stream', 'model'];
      expect(withVisionArgs(args, null), args);
      final withFile = withVisionArgs(args, '/models/v.gguf');
      expect(withFile, [...args, '--mmproj', '/models/v.gguf', '--mmproj-on-demand']);
      expect(withFile.contains('-ub'), isFalse);
    });

    test('a vision file is found by its exact name, the model\'s folder first', () {
      final tmp = Directory.systemTemp.createTempSync('runmyai-vision-find-');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final own = Directory('${tmp.path}/own')..createSync();
      final other = Directory('${tmp.path}/other')..createSync();
      File('${own.path}/mmproj-BF16.gguf').writeAsStringSync('x');
      expect(findVisionFile('Qwen-mmproj-BF16.gguf', [own.path, other.path]), isNull, reason: 'no guessing by "mmproj"');
      File('${other.path}/Qwen-mmproj-BF16.gguf').writeAsStringSync('x');
      expect(findVisionFile('Qwen-mmproj-BF16.gguf', [own.path, other.path]), '${other.path}${Platform.pathSeparator}Qwen-mmproj-BF16.gguf');
      File('${own.path}/Qwen-mmproj-BF16.gguf').writeAsStringSync('x');
      expect(findVisionFile('Qwen-mmproj-BF16.gguf', [own.path, other.path]), '${own.path}${Platform.pathSeparator}Qwen-mmproj-BF16.gguf');
    });

    test('images are sent only to the model that names a vision file, with the file there and an engine that loads it on demand',
        () async {
      if (Platform.isWindows) return markTestSkipped('the stand-in engine is a shell script');
      final dir = Directory.systemTemp.createTempSync('runmyai-vision-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final models = Directory('${dir.path}/models')..createSync();
      FolderSet(main: dir.path, models: models.path, chats: '${dir.path}/chats', cache: '${dir.path}/cache').save(dir);
      // Projector files of other names in the shared models folder: never given to any model.
      File('${models.path}/mmproj-BF16.gguf').writeAsStringSync('x');
      File('${models.path}/Ling-mmproj-F16.gguf').writeAsStringSync('x');
      Future<Directory> engine(String name, {required bool onDemand}) async {
        final folder = Directory('${dir.path}/$name')..createSync();
        final program = File('${folder.path}/llama-server')
          ..writeAsStringSync('#!/bin/sh\nif [ "\$1" = "--help" ]; then echo "--mmproj FILE${onDemand ? ' --mmproj-on-demand --kv-store-dir DIR' : ''}"; exit 0; fi\n'
              'echo "\$@" > "${dir.path}/args"\nexec sleep 300\n');
        await Process.run('chmod', ['+x', program.path]);
        return folder;
      }

      final storage = Storage(dir)..writePrefs(PrefsData(engineFolder: (await engine('old', onDemand: false)).path));
      final backend = EngineBackend(storage);
      final catalog = await backend.loadCatalog();
      ModelFile file(String id) => catalog.firstWhere((m) => m.id == id).files.first;
      final qwen = catalog.firstWhere((m) => m.id == 'qwen3.8-flash-next');
      expect([for (final m in catalog) if (m.supportsVision) m.id], [qwen.id]);
      expect(await backend.imageSupport(file('ling-3.0-flash')), ImageSupport.none);
      expect(await backend.imageSupport(file('flint-40b')), ImageSupport.none);
      expect(await backend.imageSupport(file(qwen.id)), ImageSupport.missingFile);
      File('${models.path}/${qwen.visionFile}').writeAsStringSync('x');
      expect(await backend.imageSupport(file(qwen.id)), ImageSupport.oldEngine);
      storage.writePrefs(PrefsData(engineFolder: (await engine('new', onDemand: true)).path));
      expect(await backend.imageSupport(file(qwen.id)), ImageSupport.ready);
      expect(await backend.imageSupport(file('ling-3.0-flash')), ImageSupport.none);

      // What each engine is started with: Ling never gets a vision file, Qwen gets its own, loaded on demand.
      Future<String> startedWith(String id, {int kvCardShare = PrefsData.defaultKvCardShare}) async {
        final args = File('${dir.path}/args');
        if (args.existsSync()) args.deleteSync();
        File('${models.path}/${file(id).parts.first}').writeAsStringSync('');
        unawaited(backend.startEngine(file(id), EngineRun(flags: '-c 4096', contextLength: 4096, kvCardShare: kvCardShare)));
        while (!args.existsSync() || args.readAsStringSync().isEmpty) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        await backend.stopEngine();
        return args.readAsStringSync();
      }

      expect(await startedWith('ling-3.0-flash'), isNot(contains('mmproj')));
      expect(await startedWith(qwen.id), contains('--mmproj ${models.path}/${qwen.visionFile} --mmproj-on-demand'));
      // A model whose KV cache can live partly on the drive gets its folder (with the saved chat states) and 20 % on the
      // card; other models get neither.
      expect(await startedWith(qwen.id), contains('--kv-store-dir ${dir.path}/cache/kv --kv-card-share 20'));
      expect(await startedWith('ling-3.0-flash'), isNot(contains('--kv-store-dir')));
      expect(await startedWith(qwen.id, kvCardShare: 65), contains('--kv-card-share 65'));
    }, timeout: const Timeout(Duration(minutes: 1)));

    test('images a model does not see are neither sent nor counted; a PDF sent as pages falls back to its text', () {
      const pdf = ChatAttachment(
        id: 'p1',
        name: 'scan.pdf',
        kind: AttachmentKind.pdf,
        mimeType: 'application/pdf',
        sizeBytes: 10,
        formatLabel: 'PDF',
        estimatedTokens: 50000,
        extractedText: 'Invoice total 42',
        pdfAsImages: true,
        imageParts: [AttachmentImagePart(mimeType: 'image/png', width: 32, height: 32, estimatedTokens: 50000)],
      );
      const big = ChatAttachment(
        id: 'i1', name: 'big.png', kind: AttachmentKind.image, mimeType: 'image/png', sizeBytes: 1, estimatedTokens: 50000);
      const messages = [ChatMessage(Role.user, 'hi', attachments: [pdf, big])];
      expect(ContextFit.surelyFits(messages, 8192), isFalse);
      expect(ContextFit.surelyFits(messages, 8192, images: false), isTrue);
      final content = buildOpenAiMessageContent('hi', const [pdf, big], includeImages: false) as List;
      expect(content.where((p) => (p as Map)['type'] == 'image_url'), isEmpty);
      expect(content.first, {'type': 'text', 'text': '<file name="scan.pdf" format="pdf">\nInvoice total 42\n</file>'});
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
      final imgAtt = ChatAttachment(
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
            data: base64Decode(tinyPngB64),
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

      Widget strip({required bool ready}) => MaterialApp(
        theme: buildTheme(Brightness.light),
        home: Scaffold(
          body: DraftAttachmentsStrip(
            attachments: [imgAtt, pdfAtt],
            dataDir: null,
            imagesReady: ready,
            imagesNote: ready ? null : 'Images need Qwen3.8-Flash-Next-mmproj-BF16.gguf next to the model.',
            busy: false,
            onRemove: (a) => removed = a,
            onCycleImageMode: (a) => cycled = a,
            onTogglePdfMode: (a) => toggled = a,
          ),
        ),
      );

      // Images that cannot be sent: the note says why and a PDF has no "Images" choice; no token estimates anywhere.
      await tester.pumpWidget(strip(ready: false));
      expect(find.byKey(const Key('draft-attachment-img1')), findsOneWidget);
      expect(find.byKey(const Key('draft-attachment-pdf1')), findsOneWidget);
      expect(find.textContaining('mmproj-BF16.gguf'), findsOneWidget);
      expect(find.textContaining('tok'), findsNothing);
      expect(find.byKey(const Key('attachment-pdf-mode-pdf1')), findsNothing);

      await tester.pumpWidget(strip(ready: true));
      expect(find.textContaining('mmproj-BF16.gguf'), findsNothing);
      expect(find.textContaining('tok'), findsNothing);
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
      final imgAtt = ChatAttachment(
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
            data: base64Decode(tinyPngB64),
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
          home: Scaffold(
            body: MessageAttachmentsView(
              attachments: [imgAtt, docAtt],
              dataDir: null,
            ),
          ),
        ),
      );

      expect(find.byType(Image), findsOneWidget);
      expect(find.text('notes.docx'), findsOneWidget);
      expect(find.textContaining('tok'), findsNothing);
    });
  });

  group('Reading files without stalling, within limits', () {
    late Directory tmp;
    setUp(() => tmp = Directory.systemTemp.createTempSync('runmyai-att-read-'));
    tearDown(() => tmp.deleteSync(recursive: true));

    test('documents are read on a background isolate', () async {
      final file = File('${tmp.path}/notes.docx')
        ..writeAsBytesSync(_zipOf({'word/document.xml': '<w:p><w:r><w:t>Hello from a file</w:t></w:r></w:p>'}));
      final att = await FileAttachmentExtractor.fromFile(file, modelSupportsVision: false);
      expect(att.extractedText, 'Hello from a file');
      expect(att.formatLabel, 'DOCX');
    });

    test('a file over 50 MB is refused with a clear message', () async {
      final file = File('${tmp.path}/big.txt');
      (file.openSync(mode: FileMode.write)..truncateSync(FileAttachmentExtractor.maxFileBytes + 1)).closeSync();
      expect(
        () => FileAttachmentExtractor.fromFile(file, modelSupportsVision: false),
        throwsA(isA<FormatException>().having((e) => e.message, 'message', contains('larger than 50 MB'))),
      );
    });

    test('a document that unpacks past 200 MB fails instead of filling the memory', () {
      // A zip whose one part says it is 250 MB (the zip reader never unpacks past what a part says).
      final zip = _zipOf({'word/document.xml': '<w:t>x</w:t>'});
      final view = ByteData.sublistView(zip);
      for (var i = 0; i + 4 <= zip.length; i++) {
        final sig = view.getUint32(i, Endian.little);
        if (sig == 0x04034b50) view.setUint32(i + 22, 250 * 1024 * 1024, Endian.little);
        if (sig == 0x02014b50) view.setUint32(i + 24, 250 * 1024 * 1024, Endian.little);
      }
      expect(() => FileAttachmentExtractor.extractDocxText(zip),
          throwsA(isA<FormatException>().having((e) => e.message, 'message', contains('200 MB'))));

      final bomb = zlib.encode(Uint8List(FileAttachmentExtractor.maxUnpackedBytes + 1));
      final pdf = BytesBuilder()
        ..add(latin1.encode('%PDF-1.4\n1 0 obj << /Type /Page >> endobj\n2 0 obj << /Filter /FlateDecode >>\nstream\n'))
        ..add(bomb)
        ..add(latin1.encode('\nendstream\n'));
      expect(() => FileAttachmentExtractor.extractPdfText(pdf.takeBytes()),
          throwsA(isA<FormatException>().having((e) => e.message, 'message', contains('200 MB'))));
    });

    test('images are saved to their folder on send, off the screen\'s thread, and then refer to their files', () async {
      final att = ChatAttachment(
        id: 'att_1',
        name: 'a.png',
        kind: AttachmentKind.image,
        mimeType: 'image/png',
        sizeBytes: 3,
        imageParts: [AttachmentImagePart(mimeType: 'image/png', width: 1, height: 1, estimatedTokens: 1, data: Uint8List.fromList([1, 2, 3]))],
      );
      final dir = attachmentsDirIn('${tmp.path}/chats');
      final [saved] = await saveAttachmentImages([att], dir, 'c1');
      final part = saved.imageParts.single;
      expect(part.data, isNull);
      expect(part.storagePath, 'c1/att_1_0.png');
      expect(File('${tmp.path}/chats/attachments/c1/att_1_0.png').existsSync(), isTrue);
      expect(part.loadBytes(dir), [1, 2, 3]);
    });

    testWidgets('an image is classified from a small sample, the same as from its full pixels', (tester) async {
      Future<Uint8List> png(Uint8List rgba, int w, int h) async {
        final done = Completer<ui.Image>();
        ui.decodeImageFromPixels(rgba, w, h, ui.PixelFormat.rgba8888, done.complete);
        final image = await done.future;
        final data = await image.toByteData(format: ui.ImageByteFormat.png);
        image.dispose();
        return data!.buffer.asUint8List();
      }

      await tester.runAsync(() async {
        const w = 1200, h = 900;
        final text = _makeSyntheticTextImage(w, h), photo = _makeSyntheticNaturalPhoto(w, h);
        final asText = await SmartImageProcessor.processImageBytes(id: 't', name: 't.png', bytes: await png(text, w, h));
        final asPhoto = await SmartImageProcessor.processImageBytes(id: 'p', name: 'p.jpg', mimeType: 'image/jpeg', bytes: await png(photo, w, h));
        expect(asText.detectedTextHeavy, SmartImageProcessor.analyzeRgba(rgba: text, width: w, height: h, losslessSourceHint: true).isTextHeavy);
        expect(asText.detectedTextHeavy, isTrue);
        expect(asPhoto.detectedTextHeavy, isFalse);
        expect(asText.imageParts.single.data, isNotEmpty);
        expect(asText.originalWidth, w);
      });
    });
  });

  group('Attached images live with their chat', () {
    late Directory tmp;
    setUp(() => tmp = Directory.systemTemp.createTempSync('runmyai-att-chat-'));
    tearDown(() => tmp.deleteSync(recursive: true));

    test('a stored path is used only inside the attachments folder', () {
      final dir = Directory('${tmp.path}/chats/attachments')..createSync(recursive: true);
      File('${tmp.path}/secret.txt').writeAsStringSync('secret');
      for (final bad in ['../../secret.txt', '/etc/passwd', 'c1/../../../secret.txt', 'C:/Windows/win.ini', r'c1\..\x', '', 'c1//a.png']) {
        expect(attachmentFile(dir, bad), isNull, reason: bad);
        final part = AttachmentImagePart(mimeType: 'image/png', width: 1, height: 1, estimatedTokens: 1, storagePath: bad);
        expect(part.loadBytes(dir), isNull, reason: bad);
        expect(part.toDataUri(dir), isNull, reason: bad);
      }
      expect(attachmentFile(dir, 'c1/a_0.png')!.path, '${dir.path}${Platform.pathSeparator}c1${Platform.pathSeparator}a_0.png');
    });

    test('a removed message takes its images along, a deleted chat all of them, and at start unused files go', () async {
      final data = Directory('${tmp.path}/data')..createSync();
      final chats = Directory('${tmp.path}/chats')..createSync();
      final images = attachmentsDirIn(chats.path);
      File file(String path) => File('${images.path}/$path')..parent.createSync(recursive: true);
      for (final path in ['c1/a_0.png', 'c1/b_0.png', 'gone/old_0.png']) {
        file(path).writeAsBytesSync([1]);
      }
      ChatAttachment image(String id) => ChatAttachment(
        id: id,
        name: '$id.png',
        kind: AttachmentKind.image,
        mimeType: 'image/png',
        sizeBytes: 1,
        imageParts: [AttachmentImagePart(mimeType: 'image/png', width: 1, height: 1, estimatedTokens: 1, storagePath: 'c1/${id}_0.png')],
      );
      final db = ChatDb.open(data, chats);
      final now = DateTime.utc(2026, 11, 30);
      db.createChat(ChatInfo(id: 'c1', title: 'Pictures', createdAt: now, updatedAt: now));
      db.addMessage('c1', 0, ChatMessage(Role.user, 'one', attachments: [image('a')]), parent: ChatDb.noParent);
      // A second version of the first message, showing the same picture and one more.
      db.addMessage('c1', 2, ChatMessage(Role.user, 'one again', attachments: [image('a'), image('b')]), parent: ChatDb.noParent);

      db.removeMessage('c1', 2);
      expect(file('c1/b_0.png').existsSync(), isTrue, reason: 'the message may be sent again, with its picture');

      db.dropImageFiles();
      expect(file('c1/b_0.png').existsSync(), isFalse, reason: 'no message shows it any more');
      expect(Directory('${images.path}/gone').existsSync(), isFalse);
      expect(file('c1/a_0.png').existsSync(), isTrue);

      db.delete('c1');
      expect(Directory('${images.path}/c1').existsSync(), isFalse);
      db.close();

      // At start, in the chats database's worker.
      file('orphan/x_0.png').writeAsBytesSync([1]);
      final store = await ChatStore.open(data, folder: chats);
      await store.close();
      expect(Directory('${images.path}/orphan').existsSync(), isFalse);
    });
  });

  group('Linux and Windows input', () {
    test('copied files are read from a uri-list; only text that names files makes a paste look for them', () {
      expect(DesktopClipboardAndDrop.parseUriList('# copied\r\nfile:///home/me/a%20b.png\r\nhttps://x.org/c\nfile:///tmp/d.pdf\n'),
          [for (final p in ['/home/me/a b.png', '/tmp/d.pdf']) Platform.isWindows ? p.replaceAll('/', r'\') : p]);
      expect(DesktopClipboardAndDrop.namesFiles('file:///home/me/a.png'), isTrue);
      expect(DesktopClipboardAndDrop.namesFiles('/home/me/a.png\n/home/me/b.pdf'), isTrue);
      expect(DesktopClipboardAndDrop.namesFiles(r'C:\Users\me\a.png'), isTrue);
      expect(DesktopClipboardAndDrop.namesFiles('hello world'), isFalse);
      expect(DesktopClipboardAndDrop.namesFiles('see /home/me/a.png'), isFalse);
      expect(DesktopClipboardAndDrop.namesFiles('  \n'), isFalse);
    });

    test('a helper program runs with a time limit and a clear message; a missing one is skipped', () async {
      if (Platform.isWindows) return markTestSkipped('uses sleep');
      expect(await runTool('runmyai-no-such-program', const []), isNull);
      final ok = await runTool('sh', ['-c', 'printf "\$X"'], environment: {'X': 'it’s "fine"; rm -rf /'});
      expect(toolText(ok), 'it’s "fine"; rm -rf /', reason: 'values pass as they are, never through a shell line');
      expect(() => runTool('sleep', ['30'], limit: const Duration(milliseconds: 300)),
          throwsA(isA<FormatException>().having((e) => e.message, 'message', contains('did not finish within'))));
    });

    testWidgets('an SVG is drawn by the app where no program can, an icon large enough to see', (tester) async {
      await tester.runAsync(() async {
        Future<ChatAttachment> read(String svg) => SmartImageProcessor.processImageBytes(
          id: 's', name: 'shapes.svg', mimeType: 'image/svg+xml', bytes: Uint8List.fromList(utf8.encode(svg)));
        final a = await read('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 12"><rect width="24" height="12" fill="#ff0000"/></svg>');
        expect((a.originalWidth, a.originalHeight), (1024, 512));
        final image = await decodeImageFromList(a.imageParts.single.data!);
        final pixels = (await image.toByteData())!;
        expect(pixels.getUint32(pixels.lengthInBytes ~/ 8 * 4), 0xff0000ff, reason: 'red, not empty');
        image.dispose();
        await expectLater(read('<svg'), throwsFormatException);
      });
    });

    testWidgets('PDF pages are drawn by the PDFium that comes with the app', (tester) async {
      final tmp = Directory.systemTemp.createTempSync('runmyai-pdf-');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final file = _onePagePdf(tmp);

      await tester.runAsync(() async {
        final pages = await FileAttachmentExtractor.renderPdfPages(path: file.path, read: file.readAsBytesSync);
        expect(pages, hasLength(1));
        expect((pages.single.width, pages.single.height), (1275, 1650));
        pages.single.dispose();

        final att = await FileAttachmentExtractor.fromFile(file, modelSupportsVision: true, preferPdfAsImages: true);
        expect(att.pdfAsImages, isTrue);
        expect(att.imageParts, hasLength(1));
        expect(att.extractedText, contains('Hello PDF'));
        final asText = await FileAttachmentExtractor.fromFile(file, modelSupportsVision: false, preferPdfAsImages: true);
        expect(asText.pdfAsImages, isFalse, reason: 'a model that reads text only gets the text');
      });
    });
  });

  group('Preview window', () {
    const tinyPngB64 =
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==';
    final image = ChatAttachment(
      id: 'img',
      name: 'receipt.png',
      kind: AttachmentKind.image,
      mimeType: 'image/png',
      sizeBytes: 1200000,
      formatLabel: 'PNG',
      imageParts: [
        AttachmentImagePart(mimeType: 'image/png', width: 1, height: 1, estimatedTokens: 0, data: base64Decode(tinyPngB64)),
      ],
    );
    const code = ChatAttachment(
      id: 'code',
      name: 'main.py',
      kind: AttachmentKind.text,
      mimeType: 'text/x-python',
      sizeBytes: 40,
      formatLabel: 'PY',
      extractedText: 'print("hello")',
    );

    Widget app(Widget body) => MaterialApp(theme: buildTheme(Brightness.dark), home: Scaffold(body: body));

    testWidgets('a draft chip opens it; arrows and the left / right keys move between files; Esc closes it', (tester) async {
      await tester.pumpWidget(
        app(
          DraftAttachmentsStrip(
            attachments: [image, code],
            dataDir: null,
            imagesReady: true,
            busy: false,
            onRemove: (_) {},
            onCycleImageMode: (_) {},
            onTogglePdfMode: (_) {},
          ),
        ),
      );
      await tester.tap(find.byKey(const Key('attachment-open-code')));
      await tester.pumpAndSettle();
      String name() => tester.widget<Text>(find.byKey(const Key('preview-name'))).data!;
      expect(name(), 'main.py');
      expect(find.text('2 of 2'), findsOneWidget);
      expect(tester.widget<SelectableText>(find.byKey(const Key('preview-text'))).style!.fontFamily, codeFont);

      await tester.tap(find.byKey(const Key('preview-next')));
      await tester.pump();
      expect(name(), 'receipt.png', reason: 'past the last it goes round to the first');
      expect(find.text('1.2 MB'), findsOneWidget);
      expect(find.byKey(const Key('preview-open')), findsNothing, reason: 'a pasted image has no file to open');

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      expect(name(), 'main.py');
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.pump();
      expect(name(), 'receipt.png');

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.byType(AttachmentPreview), findsNothing);
    });

    testWidgets('the top bar: name and size on the left, the buttons at the right edge, a long name cut short', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final dir = Directory.systemTemp.createTempSync('runmyai-preview-bar-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final source = File('${dir.path}/notes.docx')..writeAsStringSync('hello');
      for (final name in ['notes.docx', '${'a very long file name ' * 12}.docx']) {
        final doc = ChatAttachment(
          id: 'doc',
          name: name,
          kind: AttachmentKind.text,
          mimeType: 'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
          sizeBytes: 41000,
          extractedText: 'hello',
          sourcePath: source.path,
        );
        await tester.pumpWidget(app(MessageAttachmentsView(attachments: [doc], dataDir: dir)));
        await tester.tap(find.byKey(const Key('attachment-open-doc')));
        await tester.pumpAndSettle();
        final dialog = tester.getRect(find.descendant(of: find.byType(Dialog), matching: find.byType(Material)).first);
        final close = tester.getRect(find.byKey(const Key('preview-close')));
        final open = tester.getRect(find.byKey(const Key('preview-open')));
        final title = tester.getRect(find.byKey(const Key('preview-name')));
        expect(dialog.right - close.right, lessThan(16), reason: 'close is at the right edge');
        expect(close.left - open.right, lessThan(8), reason: 'open sits right next to close');
        expect(title.left - dialog.left, lessThan(50), reason: 'the name starts at the left');
        expect(title.right, lessThan(open.left), reason: 'a long name never runs under the buttons');
        expect(find.text('41 KB'), findsOneWidget, reason: 'the size stays');
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
      }

      // A script would run in its own program: it is shown in the preview only.
      final script = File('${dir.path}/run.bat')..writeAsStringSync('echo hi');
      final bat = ChatAttachment(
        id: 'bat',
        name: 'run.bat',
        kind: AttachmentKind.text,
        mimeType: 'text/plain',
        sizeBytes: 7,
        extractedText: 'echo hi',
        sourcePath: script.path,
      );
      expect(attachmentFileOnDisk(bat, dir), isNull);
      expect(attachmentFileOnDisk(bat.copyWith(name: 'photo.png'), dir), isNull, reason: 'the path decides, not the name');
    });

    testWidgets('from a sent message: one file has no arrows; a stored image that is gone shows a note', (tester) async {
      final dir = Directory.systemTemp.createTempSync('runmyai-preview-');
      addTearDown(() => dir.deleteSync(recursive: true));
      const gone = ChatAttachment(
        id: 'gone',
        name: 'old.png',
        kind: AttachmentKind.image,
        mimeType: 'image/png',
        sizeBytes: 10,
        imageParts: [AttachmentImagePart(mimeType: 'image/png', width: 1, height: 1, estimatedTokens: 0, storagePath: 'c/old.png')],
      );
      await tester.pumpWidget(app(MessageAttachmentsView(attachments: const [gone], dataDir: dir)));
      await tester.tap(find.byKey(const Key('attachment-open-gone')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('preview-note')), findsOneWidget);
      expect(find.byKey(const Key('preview-next')), findsNothing);
      expect(find.byKey(const Key('preview-position')), findsNothing);
      await tester.tap(find.byKey(const Key('preview-close')));
      await tester.pumpAndSettle();
      expect(find.byType(AttachmentPreview), findsNothing);
    });

    testWidgets('a PDF shows its pages from its file, and its text once the file is gone', (tester) async {
      final dir = Directory.systemTemp.createTempSync('runmyai-preview-pdf-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final file = _onePagePdf(dir);
      final pdf = ChatAttachment(
        id: 'pdf',
        name: 'page.pdf',
        kind: AttachmentKind.pdf,
        mimeType: 'application/pdf',
        sizeBytes: file.lengthSync(),
        extractedText: 'Hello PDF',
        sourcePath: file.path,
      );
      expect(ChatAttachment.fromJson(pdf.toJson()).sourcePath, file.path, reason: 'kept with the sent message');

      await tester.pumpWidget(app(MessageAttachmentsView(attachments: [pdf], dataDir: dir)));
      await tester.tap(find.byKey(const Key('attachment-open-pdf')));
      await tester.pump();
      expect(find.byKey(const Key('preview-open')), findsOneWidget);
      for (var i = 0; i < 50 && find.byType(RawImage).evaluate().isEmpty; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
        await tester.pump();
      }
      expect(find.byType(RawImage), findsOneWidget);
      expect(find.text('Page 1'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();

      file.deleteSync();
      await tester.tap(find.byKey(const Key('attachment-open-pdf')));
      await tester.pumpAndSettle();
      expect(tester.widget<SelectableText>(find.byKey(const Key('preview-text'))).data, 'Hello PDF');
      expect(find.byKey(const Key('preview-open')), findsNothing);
    });
  });

  group('Fixes', () {
    test('a saved attachment with a value this version does not know reads as the default, not an error', () {
      final a = ChatAttachment.fromJson({'id': 'x', 'name': 'v.mp4', 'kind': 'video', 'qualityMode': 'ultra'});
      expect(a.kind, AttachmentKind.text);
      expect(a.qualityMode, ImageQualityMode.auto);
      expect(ChatAttachment.fromJson({'id': 'y', 'kind': 3}).kind, AttachmentKind.text);
    });

    test('xlsx: an empty self-closing cell or row does not take in the next one', () {
      final xlsx = _zipOf({
        'xl/sharedStrings.xml': '<sst><si><t>Name</t></si><si><t>Score</t></si></sst>',
        'xl/worksheets/sheet1.xml': '<worksheet><sheetData>'
            '<row r="1"><c r="A1" t="s"><v>0</v></c><c r="B1" s="2"/><c r="C1" t="s"><v>1</v></c></row>'
            '<row r="2"/>'
            '<row r="3"><c r="A3"><v>7</v></c><c r="B3"/><c r="C3"><v>9</v></c></row>'
            '</sheetData></worksheet>',
      });
      final text = FileAttachmentExtractor.extractXlsxText(xlsx);
      // (Column B is empty in every row, so it is left out.)
      expect(text, contains('| Name | Score |'));
      expect(text, contains('| 7 | 9 |'));
    });
  });

  group('password-protected PDFs', () {
    test('a restricted-only PDF opens with the empty password and never asks', () async {
      var asks = 0;
      final att = await FileAttachmentExtractor.fromFile(
        File('test/fixtures/restricted.pdf'),
        modelSupportsVision: false,
        passwordAsker: (wrong, fileName) async {
          asks++;
          return 'should-not-be-used';
        },
      );
      expect(asks, 0);
      expect(att.extractedText, contains('quick brown fox'));
    });

    test('a locked PDF asks once and reads with the right password', () async {
      final wrongFlags = <bool>[];
      final att = await FileAttachmentExtractor.fromFile(
        File('test/fixtures/locked.pdf'),
        modelSupportsVision: false,
        passwordAsker: (wrong, fileName) async {
          wrongFlags.add(wrong);
          return 'secret123';
        },
      );
      expect(wrongFlags, [false]);
      expect(att.extractedText, contains('quick brown fox'));
      // The password appears nowhere in what the attachment carries onward.
      expect(att.toJson().toString(), isNot(contains('secret123')));
      expect(att.extractedText, isNot(contains('secret123')));
    });

    test('a wrong password asks again flagged as wrong', () async {
      final wrongFlags = <bool>[];
      final att = await FileAttachmentExtractor.fromFile(
        File('test/fixtures/locked.pdf'),
        modelSupportsVision: false,
        passwordAsker: (wrong, fileName) async {
          wrongFlags.add(wrong);
          return wrongFlags.length == 1 ? 'nope' : 'secret123';
        },
      );
      expect(wrongFlags, [false, true]);
      expect(att.extractedText, contains('quick brown fox'));
    });

    test('Cancel attaches nothing', () async {
      await expectLater(
        FileAttachmentExtractor.fromFile(
          File('test/fixtures/locked.pdf'),
          modelSupportsVision: false,
          passwordAsker: (wrong, fileName) async => null,
        ),
        throwsA(isA<PdfPasswordCancelled>()),
      );
    });

    test('a locked scanned PDF with the right password gives the scanned result, not a password error', () async {
      final att = await FileAttachmentExtractor.fromFile(
        File('test/fixtures/locked_scanned.pdf'),
        modelSupportsVision: false,
        passwordAsker: (wrong, fileName) async => 'secret123',
      );
      expect(att.pdfScannedHint, isTrue);
      expect(att.extractedText, contains('appears to be scanned'));
    });

    test('a locked PDF with no way to ask keeps the password-protected message', () async {
      await expectLater(
        FileAttachmentExtractor.fromFile(File('test/fixtures/locked.pdf'), modelSupportsVision: false),
        throwsA(
          isA<FormatException>().having((e) => e.message, 'message', contains('password-protected')),
        ),
      );
    });
  });

  group('Context-aware attachment budgets', () {
    test('text char and PDF page caps scale cleanly across 8k, 16k, 32k, 128k, and 256k contexts', () {
      final b8k = AttachmentBudget.compute(contextLength: 8192);
      final b16k = AttachmentBudget.compute(contextLength: 16384);
      final b32k = AttachmentBudget.compute(contextLength: 32768);
      final b128k = AttachmentBudget.compute(contextLength: 131072);
      final b256k = AttachmentBudget.compute(contextLength: 262144);

      // 8k & 16k must stay well below the context window (never overflowing with a static 120k-char cap).
      expect(b8k.maxTextChars, lessThan(30000));
      expect(FileAttachmentExtractor.estimateTextTokens('a' * b8k.maxTextChars), lessThanOrEqualTo(b8k.turnTokenRoom));
      expect(b16k.maxTextChars, greaterThan(b8k.maxTextChars));
      expect(FileAttachmentExtractor.estimateTextTokens('a' * b16k.maxTextChars), lessThanOrEqualTo(b16k.turnTokenRoom));
      expect(b32k.maxTextChars, greaterThan(b16k.maxTextChars));
      // 128k unlocks far more than the old static 120k-char / 8-page ceilings; 256k respects the 600k ceiling.
      expect(b128k.maxTextChars, greaterThan(300000));
      expect(b128k.maxPdfImagePages, greaterThan(8));
      expect(b256k.maxTextChars, AttachmentBudget.maxTextCharsCeiling);
      // PDF vision pages * per-page tokens must never exceed the turn's vision room.
      for (final b in [b8k, b16k, b32k, b128k, b256k]) {
        expect(b.maxPdfImagePages * b.pdfPageMaxTokens, lessThanOrEqualTo(b.maxTotalImageTokens));
        expect(b.turnVisionTokenCap, lessThan(b.turnTokenRoom));
      }
    });

    test('token estimates count CJK characters at about one token each', () {
      // English/code: 3.6 characters per token.
      expect(FileAttachmentExtractor.estimateTextTokens('a' * 3600), 1000);
      // Han ideographs: about one token per character (the old /4 rule
      // would call this 1,000 tokens and badly overflow small contexts).
      expect(FileAttachmentExtractor.estimateTextTokens('\u6f22' * 4000), 4000);
      // Mixed: 1,800 latin chars (500 tokens) + 1,800 CJK chars (1,800).
      expect(FileAttachmentExtractor.estimateTextTokens('${'a' * 1800}${'\u6f22' * 1800}'), 2300);
      expect(FileAttachmentExtractor.estimateTextTokens(''), 0);
    });

    test('a CJK draft text eats the 8k room at one token per character', () {
      final b = AttachmentBudget.compute(contextLength: 8192, draftText: '\u6f22' * 4000);
      // Turn room at 8k is 8192 - 1024 reply - 256 reserve = 6912; the draft
      // already holds 4,000 tokens of it, not the ~1,112 the old rule saw.
      expect(b.remainingTokens, 2912);
      expect(b.maxTextTokens, 2912);
    });

    test('token-budget truncation keeps a CJK file inside an 8k room', () {
      final line = '\u6f22' * 50;
      final cjk = List.filled(200, line).join('\n'); // 10,000 wide chars
      final att = FileAttachmentExtractor.textAttachment(
        'att-cjk',
        'big.txt',
        SupportedFileCategory.plainText,
        utf8.encode(cjk),
        120000,
        null,
        maxTextTokens: 1000,
      );
      expect(att.truncated, isTrue);
      expect(att.estimatedTokens, lessThanOrEqualTo(1000));
      expect(att.extractedText, contains(line));
      expect(att.extractedText, contains('[Truncated: omitted'));
    });

    test('vision budgets are the same on every PC (no graphics-card tiers)', () {
      // At 32k: turn room 32768 - 4096 reply - 1024 reserve = 27648; vision
      // room is 3/4 of that, a single image may use the whole model cap, and
      // PDF pages share the vision room up to 16 pages.
      final b32k = AttachmentBudget.compute(contextLength: 32768);
      expect(b32k.maxImageTokens, SmartImageProcessor.defaultModelMaxTokens);
      expect(b32k.maxTiles, SmartImageProcessor.maxTiles);
      expect(b32k.pdfPageMaxTokens, SmartImageProcessor.defaultModelMaxTokens);
      expect(b32k.maxPdfImagePages, 5);
      // At 128k the room fits all 16 PDF pages at the per-page cap.
      final b128k = AttachmentBudget.compute(contextLength: 131072);
      expect(b128k.maxPdfImagePages, 16);
      expect(b128k.maxPdfImagePages * b128k.pdfPageMaxTokens, lessThanOrEqualTo(b128k.maxTotalImageTokens));
      // At 8k there is room for one full-size page image.
      final b8k = AttachmentBudget.compute(contextLength: 8192);
      expect(b8k.maxImageTokens, SmartImageProcessor.defaultModelMaxTokens);
      expect(b8k.maxPdfImagePages, 1);
    });

    test('Maximum quality uses the model ceiling beyond High Text, still room-bounded', () {
      expect(ImageQualityMode.maximum.label, 'Maximum');
      expect(ImageQualityMode.highText.next, ImageQualityMode.maximum);
      expect(ImageQualityMode.maximum.next, ImageQualityMode.compact);
      final plan = SmartImageProcessor.computeSmartImagePlan(
        width: 2000,
        height: 2000,
        mode: ImageQualityMode.maximum,
        detectedTextHeavy: false,
        modelMaxTokens: 8192,
      );
      expect(plan.effectiveHighText, isTrue);
      expect(plan.totalEstimatedTokens, greaterThan(SmartImageProcessor.highTextMaxTokens));
      expect(plan.totalEstimatedTokens, lessThanOrEqualTo(8192));
      expect(plan.slices.single.detail, 'high');
      // The room (total budget) still caps Maximum.
      final capped = SmartImageProcessor.computeSmartImagePlan(
        width: 2000,
        height: 2000,
        mode: ImageQualityMode.maximum,
        detectedTextHeavy: false,
        modelMaxTokens: 8192,
        maxTotalTokens: 2000,
      );
      expect(capped.totalEstimatedTokens, lessThanOrEqualTo(2000));
    });

    test('multi-attachment batches and existing drafts share the turn token budget', () {
      final batch5 = AttachmentBudget.compute(contextLength: 16384, incomingCount: 5);
      expect(batch5.maxTotalImageTokens * 5, lessThanOrEqualTo(batch5.turnVisionTokenCap));

      final crowded = AttachmentBudget.compute(
        contextLength: 8192,
        existingDraftTokens: 5000,
        existingDraftImageTokens: 2000,
      );
      expect(crowded.remainingTokens, lessThan(2200));
      expect(crowded.maxTextChars, lessThan(8000));
    });

    test('tiled ultra-tall image plan obeys maxTiles and maxTotalTokens ceiling', () {
      final plan = SmartImageProcessor.computeSmartImagePlan(
        width: 1200,
        height: 9000,
        mode: ImageQualityMode.auto,
        detectedTextHeavy: true,
        maxTiles: 3,
        maxTotalTokens: 2048,
      );
      expect(plan.slices.length, inInclusiveRange(2, 3));
      expect(plan.totalEstimatedTokens, lessThanOrEqualTo(2048));
      for (final s in plan.slices) {
        expect(s.maxTokens, isNotNull);
        expect(s.estimatedTokens, lessThanOrEqualTo(s.maxTokens!));
      }
    });

    test('head+tail truncation preserves both start and end of long text on newline boundaries', () {
      final lines = [
        'HEADER_START_MARKER',
        for (var i = 0; i < 400; i++) 'log line $i: payload payload payload payload payload payload',
        'FATAL_CRASH_TAIL_MARKER',
      ];
      final doc = lines.join('\n');
      final (cut, truncated) = FileAttachmentExtractor.truncateHeadTail(doc, 2000);
      expect(truncated, isTrue);
      expect(cut, contains('HEADER_START_MARKER'));
      expect(cut, contains('FATAL_CRASH_TAIL_MARKER'));
      expect(cut, contains('[Truncated: omitted'));
      expect(cut.length, lessThan(2300));
    });

    test('long multi-stream digital PDF preserves both opening and closing pages when truncated', () {
      final buf = StringBuffer('%PDF-1.4\n');
      for (var p = 0; p < 30; p++) {
        final marker = p == 0
            ? 'CHAPTER_ONE_OPENING_MARKER'
            : p == 29
            ? 'CHAPTER_THIRTY_CLOSING_MARKER'
            : 'middle_page_${p}_content_${'x' * 180}';
        final stream = 'BT ($marker) Tj ET';
        buf.write('${p * 2 + 1} 0 obj << /Type /Page >> endobj\n');
        buf.write('${p * 2 + 2} 0 obj << /Length ${stream.length} >>\nstream\n$stream\nendstream\nendobj\n');
      }
      final res = FileAttachmentExtractor.extractPdfText(Uint8List.fromList(latin1.encode(buf.toString())), maxChars: 1200);
      expect(res.pageCount, 30);
      expect(res.truncated, isTrue);
      expect(res.likelyScanned, isFalse);
      expect(res.text, contains('CHAPTER_ONE_OPENING_MARKER'));
      expect(res.text, contains('CHAPTER_THIRTY_CLOSING_MARKER'));
    });

    test('large plain-text file streams head+tail off disk cleanly with multi-byte UTF-8', () async {
      final tmp = Directory.systemTemp.createTempSync('runmyai-stream-txt-');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final logFile = File('${tmp.path}/server.log');
      final sink = logFile.openWrite();
      sink.writeln('BOOT_HEAD_MARKER café 日本語');
      for (var i = 0; i < 6000; i++) {
        sink.writeln('entry $i — 0123456789 abcdefghijklmnopqrstuvwxyz éöü');
      }
      sink.writeln('EXCEPTION_TAIL_MARKER stacktrace end');
      await sink.close();

      // fileLength (~360 KB) > maxTextChars (2000) * 4 -> exercises the RandomAccessFile streaming path.
      final att = await FileAttachmentExtractor.fromFile(
        logFile,
        modelSupportsVision: false,
        maxTextChars: 2000,
      );
      expect(att.truncated, isTrue);
      expect(att.extractedText, contains('BOOT_HEAD_MARKER'));
      expect(att.extractedText, contains('EXCEPTION_TAIL_MARKER'));
      expect(att.extractedText, contains('[Truncated: omitted'));
      expect(att.sizeBytes, logFile.lengthSync());
    });

    test('encrypted PDF without readable text is flagged and rejected with a password-protected message', () async {
      const encPdf = '%PDF-1.4\n1 0 obj << /Type /Page >> endobj\ntrailer << /Encrypt 2 0 R >>\n%%EOF\n';
      final bytes = Uint8List.fromList(latin1.encode(encPdf));
      final ext = FileAttachmentExtractor.extractPdfText(bytes);
      expect(ext.isEncrypted, isTrue);

      await expectLater(
        () => FileAttachmentExtractor.fromBytes(
          name: 'secret.pdf',
          bytes: bytes,
          modelSupportsVision: false,
        ),
        throwsA(isA<FormatException>().having((e) => e.message, 'message', contains('password-protected'))),
      );
    });

    test('changeImageQuality re-encodes from rawSourceBytes so Compact -> High Text recovers full resolution', () async {
      final rgba = _makeSyntheticTextImage(1280, 1280);
      final done = Completer<ui.Image>();
      ui.decodeImageFromPixels(rgba, 1280, 1280, ui.PixelFormat.rgba8888, done.complete);
      final img = await done.future;
      final png = (await img.toByteData(format: ui.ImageByteFormat.png))!.buffer.asUint8List();
      img.dispose();

      final compact = await SmartImageProcessor.processImageBytes(
        id: 'clip_1',
        name: 'pasted.png',
        bytes: png,
        mode: ImageQualityMode.compact,
      );
      expect(compact.estimatedTokens, lessThanOrEqualTo(SmartImageProcessor.compactMaxTokens));

      final restored = await FileAttachmentExtractor.changeImageQuality(
        compact,
        mode: ImageQualityMode.highText,
        rawSourceBytes: png,
      );
      expect(restored.qualityMode, ImageQualityMode.highText);
      expect(restored.estimatedTokens, greaterThan(compact.estimatedTokens));
      expect(restored.imageParts.first.width, greaterThan(compact.imageParts.first.width));
    });
  });
}

/// A one-page PDF with "Hello PDF" on it, written into [dir].
File _onePagePdf(Directory dir) {
  const content = 'BT /F1 24 Tf 72 700 Td (Hello PDF) Tj ET';
  final objects = [
    '<< /Type /Catalog /Pages 2 0 R >>',
    '<< /Type /Pages /Kids [3 0 R] /Count 1 >>',
    '<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >>',
    '<< /Length ${content.length} >>\nstream\n$content\nendstream',
    '<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>',
  ];
  final pdf = StringBuffer('%PDF-1.4\n');
  final offsets = <int>[];
  for (var i = 0; i < objects.length; i++) {
    offsets.add(pdf.length);
    pdf.write('${i + 1} 0 obj\n${objects[i]}\nendobj\n');
  }
  final xref = pdf.length;
  pdf.write('xref\n0 ${objects.length + 1}\n0000000000 65535 f \n');
  for (final o in offsets) {
    pdf.write('${o.toString().padLeft(10, '0')} 00000 n \n');
  }
  pdf.write('trailer\n<< /Size ${objects.length + 1} /Root 1 0 R >>\nstartxref\n$xref\n%%EOF\n');
  return File('${dir.path}/page.pdf')..writeAsStringSync(pdf.toString());
}
