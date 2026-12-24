import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart' show sha256;
import 'package:pdfrx_engine/pdfrx_engine.dart';

import '../data/attachments.dart';
import 'document_markdown.dart';
import 'image_processor.dart';
import 'supported_formats.dart';

/// Result of extracting text from a PDF file in pure Dart.
class PdfTextExtraction {
  const PdfTextExtraction({
    required this.text,
    required this.pageCount,
    required this.likelyScanned,
    required this.truncated,
    this.isEncrypted = false,
  });

  final String text;
  final int pageCount;

  /// True when extracted text density is very low (e.g. scanned/image-only PDF).
  final bool likelyScanned;
  final bool truncated;

  /// True when the PDF declares an `/Encrypt` dictionary (may be password-protected).
  final bool isEncrypted;
}

/// Asks the user for a PDF's password: [wrongPassword] is true on a retry after a wrong entry.
/// Returning null means cancel — the PDF is then simply not attached. The password is used only to open
/// the file on this PC; it is never stored by the extractor.
typedef PdfPasswordAsker = Future<String?> Function(bool wrongPassword, String fileName);

/// The user cancelled the PDF password prompt.
class PdfPasswordCancelled implements Exception {
  const PdfPasswordCancelled();

  @override
  String toString() => 'PdfPasswordCancelled';
}

/// Converts attached files (images, PDFs, Office docs, plain text/code) into [ChatAttachment]s ready for
/// OpenAI `/v1/chat/completions`.
class FileAttachmentExtractor {
  /// Default character cap for extracted text files (~30k tokens) so a giant file cannot blow up context silently.
  static const defaultMaxTextChars = 120000;

  /// Default page cap when rendering a PDF as vision page images.
  static const defaultMaxPdfImagePages = 8;

  /// Default max rows exported per spreadsheet sheet.
  static const defaultMaxSpreadsheetRows = 400;

  /// The largest file that can be attached.
  static const maxFileBytes = 50 * 1024 * 1024;

  /// The most a document may unpack to while it is read (a zip-based document's parts together, a PDF's streams
  /// together), so a small file that unpacks without end fails instead of filling the memory.
  static const maxUnpackedBytes = 200 * 1024 * 1024;

  /// Characters per token for English and code. Scripts where one character is about one token (CJK and
  /// friends, see [_isWideRune]) count 1 each instead — the 3.6 rule is only true for English/code text.
  static const charsPerToken = 3.6;

  /// Whether [rune] belongs to a script where one character is about one token: Han, Hiragana, Katakana,
  /// Hangul, Bopomofo, Yi, fullwidth forms and the CJK extension blocks.
  static bool _isWideRune(int r) =>
      (r >= 0x1100 && r <= 0x11FF) || // Hangul Jamo
      (r >= 0x2E80 && r <= 0x9FFF) || // CJK radicals, Kangxi, ideographs (Han), Hiragana, Katakana, Bopomofo
      (r >= 0xA960 && r <= 0xA97F) || // Hangul Jamo Extended-A
      (r >= 0xAC00 && r <= 0xD7AF) || // Hangul syllables
      (r >= 0xF900 && r <= 0xFAFF) || // CJK compatibility ideographs
      (r >= 0xFF00 && r <= 0xFF60) || // fullwidth forms
      (r >= 0xFF65 && r <= 0xFF9F) || // halfwidth kana
      (r >= 0xA000 && r <= 0xA4CF) || // Yi
      (r >= 0x20000 && r <= 0x2FA1F); // CJK extension B and beyond

  static double _tokenCost(int rune) => _isWideRune(rune) ? 1.0 : 1 / charsPerToken;

  /// Estimated tokens in [text]: wide (CJK etc.) characters count 1 each, everything else at
  /// [charsPerToken] characters per token. A flat length/4 badly undercounts CJK text.
  static int estimateTextTokens(String text) {
    if (text.isEmpty) return 0;
    var wide = 0;
    var narrow = 0;
    for (final rune in text.runes) {
      if (_isWideRune(rune)) {
        wide++;
      } else {
        narrow++;
      }
    }
    return max(1, (wide + narrow / charsPerToken).ceil());
  }

  /// Head+tail truncation by estimated tokens (see [estimateTextTokens]): the same 65/35 split and
  /// line-boundary snapping as [truncateHeadTail], but the cut points are chosen by token cost, so CJK
  /// text is cut after far fewer characters. A few tokens are reserved for the marker line itself.
  static (String, bool) truncateHeadTailByTokens(String input, int maxTokens) {
    if (maxTokens <= 0 || estimateTextTokens(input) <= maxTokens) return (input, false);
    final effective = maxTokens > 200 ? maxTokens - 32 : maxTokens;
    final headTokens = max(1, (effective * 0.65).floor());
    final tailTokens = max(1, effective - headTokens);
    final head = _prefixWithinTokens(input, headTokens);
    final tail = _suffixWithinTokens(input, tailTokens);
    final omitted = max(0, input.length - head.length - tail.length);
    return (
      '$head\n\n[Truncated: omitted $omitted of ${input.length} characters '
      '(showing first ${head.length} and last ${tail.length} to fit context)]\n\n$tail',
      true,
    );
  }

  static String _prefixWithinTokens(String s, int tokenBudget) {
    var cost = 0.0;
    var units = 0;
    for (final rune in s.runes) {
      final c = _tokenCost(rune);
      if (cost + c > tokenBudget) break;
      cost += c;
      units += rune > 0xFFFF ? 2 : 1;
    }
    return _snapHeadBoundary(s, units);
  }

  static String _suffixWithinTokens(String s, int tokenBudget) {
    final runes = s.runes.toList();
    var cost = 0.0;
    var count = 0;
    while (count < runes.length) {
      final c = _tokenCost(runes[runes.length - 1 - count]);
      if (cost + c > tokenBudget) break;
      cost += c;
      count++;
    }
    var units = 0;
    for (var i = runes.length - count; i < runes.length; i++) {
      units += runes[i] > 0xFFFF ? 2 : 1;
    }
    return _snapTailBoundary(s, units);
  }

  static void _checkSize(String name, int bytes) {
    if (bytes > maxFileBytes) throw FormatException('"$name" is larger than 50 MB, too large to attach.');
  }

  /// Processes one local file on disk into a [ChatAttachment]. Text and documents are read and extracted on a
  /// background isolate; images are decoded on the engine's threads.
  static Future<ChatAttachment> fromFile(
    File file, {
    required bool modelSupportsVision,
    bool preferPdfAsImages = false,
    ImageQualityMode imageMode = ImageQualityMode.auto,
    int patchAlign = SmartImageProcessor.defaultPatchAlign,
    int modelMaxTokens = SmartImageProcessor.defaultModelMaxTokens,
    int maxTextChars = defaultMaxTextChars,
    int maxPdfImagePages = defaultMaxPdfImagePages,
    int? pdfPageMaxTokens,
    int? maxTotalImageTokens,
    int maxTiles = SmartImageProcessor.maxTiles,
    int? maxTextTokens,
    PdfPasswordAsker? passwordAsker,
  }) async {
    final name = SupportedFormats.baseNameOf(file.path);
    final fileLength = await file.length();
    _checkSize(name, fileLength);
    final head = BytesBuilder(copy: false);
    await file.openRead(0, 10240).forEach(head.add);
    final category = SupportedFormats.classify(name, headerBytes: head.takeBytes());
    final id = _newId();
    final path = file.path;
    switch (category) {
      case SupportedFileCategory.image:
        return SmartImageProcessor.processImageBytes(
          id: id,
          name: name,
          bytes: await file.readAsBytes(),
          sourcePath: path,
          mimeType: SupportedFormats.mimeTypeFor(name, category),
          mode: imageMode,
          patchAlign: patchAlign,
          modelMaxTokens: modelMaxTokens,
          maxTiles: maxTiles,
          maxTotalTokens: maxTotalImageTokens,
        );
      case SupportedFileCategory.pdf:
        return _processPdf(
          id: id,
          name: name,
          read: () => File(path).readAsBytesSync(),
          sourcePath: path,
          modelSupportsVision: modelSupportsVision,
          preferImages: preferPdfAsImages,
          imageMode: imageMode,
          patchAlign: patchAlign,
          modelMaxTokens: modelMaxTokens,
          maxTextChars: maxTextChars,
          maxPdfImagePages: maxPdfImagePages,
          pdfPageMaxTokens: pdfPageMaxTokens,
          maxTotalImageTokens: maxTotalImageTokens,
          maxTextTokens: maxTextTokens,
          passwordAsker: passwordAsker,
        );
      case SupportedFileCategory.plainText when fileLength > maxTextChars * 4:
        // Stream head + tail directly off disk on the background isolate instead of allocating a multi-megabyte buffer.
        return Isolate.run(() => largePlainTextAttachment(id, name, path, fileLength, maxTextChars, maxTextTokens: maxTextTokens));
      default:
        return Isolate.run(() => textAttachment(id, name, category, File(path).readAsBytesSync(), maxTextChars, path, maxTextTokens: maxTextTokens));
    }
  }

  /// Processes raw file bytes (a pasted image) into a [ChatAttachment].
  static Future<ChatAttachment> fromBytes({
    required String name,
    required Uint8List bytes,
    String? sourcePath,
    required bool modelSupportsVision,
    bool preferPdfAsImages = false,
    ImageQualityMode imageMode = ImageQualityMode.auto,
    int patchAlign = SmartImageProcessor.defaultPatchAlign,
    int modelMaxTokens = SmartImageProcessor.defaultModelMaxTokens,
    int maxTextChars = defaultMaxTextChars,
    int maxPdfImagePages = defaultMaxPdfImagePages,
    int? pdfPageMaxTokens,
    int? maxTotalImageTokens,
    int maxTiles = SmartImageProcessor.maxTiles,
    int? maxTextTokens,
    PdfPasswordAsker? passwordAsker,
  }) async {
    _checkSize(name, bytes.length);
    final id = _newId();
    final category = SupportedFormats.classify(name, headerBytes: bytes.length > 10240 ? bytes.sublist(0, 10240) : bytes);
    switch (category) {
      case SupportedFileCategory.image:
        return SmartImageProcessor.processImageBytes(
          id: id,
          name: name,
          bytes: bytes,
          sourcePath: sourcePath,
          mimeType: SupportedFormats.mimeTypeFor(name, category),
          mode: imageMode,
          patchAlign: patchAlign,
          modelMaxTokens: modelMaxTokens,
          maxTiles: maxTiles,
          maxTotalTokens: maxTotalImageTokens,
        );
      case SupportedFileCategory.pdf:
        return _processPdf(
          id: id,
          name: name,
          read: () => bytes,
          sourcePath: sourcePath,
          modelSupportsVision: modelSupportsVision,
          preferImages: preferPdfAsImages,
          imageMode: imageMode,
          patchAlign: patchAlign,
          modelMaxTokens: modelMaxTokens,
          maxTextChars: maxTextChars,
          maxPdfImagePages: maxPdfImagePages,
          pdfPageMaxTokens: pdfPageMaxTokens,
          maxTotalImageTokens: maxTotalImageTokens,
          maxTextTokens: maxTextTokens,
          passwordAsker: passwordAsker,
        );
      default:
        return Isolate.run(() => textAttachment(id, name, category, bytes, maxTextChars, sourcePath, maxTextTokens: maxTextTokens));
    }
  }

  /// Streams only the head and tail slices of a large plain-text/log file directly from disk so attaching a 20–50 MB
  /// log never loads the entire file into memory.
  static ChatAttachment largePlainTextAttachment(
    String id,
    String name,
    String path,
    int fileLength,
    int maxTextChars, {
    int? maxTextTokens,
  }) {
    final headChars = max(1, (maxTextChars * 0.65).floor());
    final tailChars = max(1, maxTextChars - headChars);
    // Read up to 3 bytes/char margin so multi-byte UTF-8 (CJK is 3 bytes/char) still fills the char budget.
    final headByteBudget = min(fileLength, max(4096, headChars * 3));
    final tailByteBudget = min(max(0, fileLength - headByteBudget), max(4096, tailChars * 3));

    final raf = File(path).openSync(mode: FileMode.read);
    late Uint8List headBytes;
    late Uint8List tailBytes;
    try {
      headBytes = raf.readSync(headByteBudget);
      if (tailByteBudget > 0) {
        raf.setPositionSync(fileLength - tailByteBudget);
        tailBytes = raf.readSync(tailByteBudget);
      } else {
        tailBytes = Uint8List(0);
      }
    } finally {
      raf.closeSync();
    }

    if (!SupportedFormats.isLikelyTextBytes(headBytes) ||
        (tailBytes.isNotEmpty && !SupportedFormats.isLikelyTextBytes(tailBytes))) {
      throw FormatException('"$name" appears to contain binary data rather than readable text.');
    }

    final headClean = _trimIncompleteUtf8End(headBytes);
    final tailClean = _trimIncompleteUtf8Start(tailBytes);
    final headStr = const Utf8Decoder(allowMalformed: true).convert(headClean);
    final tailStr = const Utf8Decoder(allowMalformed: true).convert(tailClean);
    final skippedBytes = max(0, fileLength - headClean.length - tailClean.length);

    final String text;
    final bool truncated;
    if (maxTextTokens != null &&
        estimateTextTokens(headStr) + estimateTextTokens(tailStr) > maxTextTokens) {
      // The char slices hold far more tokens than the room (CJK): cut by tokens inside each slice.
      final effective = maxTextTokens > 200 ? maxTextTokens - 32 : maxTextTokens;
      final headTokens = max(1, (effective * 0.65).floor());
      final cutHead = _prefixWithinTokens(headStr, headTokens);
      final cutTail = _suffixWithinTokens(tailStr, max(1, effective - headTokens));
      final omittedBytes = max(0, fileLength - utf8.encode(cutHead).length - utf8.encode(cutTail).length);
      final marker = '\n\n[Truncated: omitted ~${_formatBytes(omittedBytes)} from the middle of '
          '${_formatBytes(fileLength)} (showing first ${cutHead.length} and last ${cutTail.length} characters to fit context)]\n\n';
      text = '$cutHead$marker$cutTail';
      truncated = true;
    } else if (skippedBytes == 0 && headStr.length + tailStr.length <= maxTextChars) {
      text = '$headStr$tailStr';
      truncated = false;
    } else {
      final cutHead = _snapHeadBoundary(headStr, min(headStr.length, headChars));
      final cutTail = _snapTailBoundary(tailStr, min(tailStr.length, tailChars));
      final omittedBytes = max(0, fileLength - utf8.encode(cutHead).length - utf8.encode(cutTail).length);
      final marker = '\n\n[Truncated: omitted ~${_formatBytes(omittedBytes)} from the middle of '
          '${_formatBytes(fileLength)} (showing first ${cutHead.length} and last ${cutTail.length} characters to fit context)]\n\n';
      text = '$cutHead$marker$cutTail';
      truncated = true;
    }

    if (text.trim().isEmpty) {
      throw FormatException('"$name" contains no readable text.');
    }
    return ChatAttachment(
      id: id,
      name: name,
      kind: AttachmentKind.text,
      mimeType: SupportedFormats.mimeTypeFor(name, SupportedFileCategory.plainText),
      sizeBytes: fileLength,
      formatLabel: SupportedFormats.formatLabelFor(name, SupportedFileCategory.plainText),
      estimatedTokens: estimateTextTokens(text),
      extractedText: text,
      truncated: truncated,
      sourcePath: path,
    );
  }

  static Uint8List _trimIncompleteUtf8End(Uint8List bytes) {
    if (bytes.isEmpty) return bytes;
    // Check up to the last 3 bytes for an incomplete UTF-8 lead byte.
    var end = bytes.length;
    var cont = 0;
    while (end > 0 && cont < 3 && (bytes[end - 1] & 0xC0) == 0x80) {
      end--;
      cont++;
    }
    if (end == 0) return bytes;
    final lead = bytes[end - 1];
    final expected = lead < 0x80
        ? 1
        : (lead & 0xE0) == 0xC0
        ? 2
        : (lead & 0xF0) == 0xE0
        ? 3
        : (lead & 0xF8) == 0xF0
        ? 4
        : 1;
    final have = bytes.length - (end - 1);
    return have < expected ? bytes.sublist(0, end - 1) : bytes;
  }

  static Uint8List _trimIncompleteUtf8Start(Uint8List bytes) {
    var start = 0;
    while (start < bytes.length && start < 3 && (bytes[start] & 0xC0) == 0x80) {
      start++;
    }
    return start == 0 ? bytes : bytes.sublist(start);
  }

  static String _formatBytes(int bytes) {
    if (bytes >= 1024 * 1024) return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    if (bytes >= 1024) return '${(bytes / 1024).toStringAsFixed(0)} KB';
    return '$bytes B';
  }

  /// A text, code or document file's text as an attachment (no images): plain data in and out, so it runs on a
  /// background isolate.
  static ChatAttachment textAttachment(
    String id,
    String name,
    SupportedFileCategory category,
    Uint8List bytes,
    int maxTextChars,
    String? sourcePath, {
    int? maxTextTokens,
  }) {
    final mime = SupportedFormats.mimeTypeFor(name, category);
    final label = SupportedFormats.formatLabelFor(name, category);
    final (String raw, String format) = switch (category) {
      SupportedFileCategory.unsupportedBinary => throw FormatException('"$name" is an unsupported binary file format.'),
      SupportedFileCategory.officeDocx => (extractDocxText(bytes), 'DOCX'),
      SupportedFileCategory.officeXlsx => (extractXlsxText(bytes), 'XLSX'),
      SupportedFileCategory.officePptx => (extractPptxText(bytes), 'PPTX'),
      SupportedFileCategory.officeOdf => (extractOdfText(bytes), label),
      SupportedFileCategory.ebookEpub => (extractEpubText(bytes), 'EPUB'),
      SupportedFileCategory.richTextRtf => (extractRtfText(const Utf8Decoder(allowMalformed: true).convert(bytes)), 'RTF'),
      SupportedFileCategory.plainText when !SupportedFormats.isLikelyTextBytes(bytes) =>
        throw FormatException('"$name" appears to contain binary data rather than readable text.'),
      _ => (const Utf8Decoder(allowMalformed: true).convert(bytes), label),
    };
    final (text, truncated) =
        maxTextTokens != null ? truncateHeadTailByTokens(raw, maxTextTokens) : _truncate(raw, maxTextChars);
    if (text.trim().isEmpty) {
      throw FormatException('"$name" contains no readable text.');
    }
    return ChatAttachment(
      id: id,
      name: name,
      kind: AttachmentKind.text,
      mimeType: mime,
      sizeBytes: bytes.length,
      formatLabel: format,
      estimatedTokens: estimateTextTokens(text),
      extractedText: text,
      truncated: truncated,
      sourcePath: sourcePath,
    );
  }

  /// The cache of whole-text conversions for the read tool and run-command searches, under the
  /// app's main folder.
  static Directory extractCacheDirIn(String mainFolder) =>
      Directory('$mainFolder${Platform.pathSeparator}extract-cache');

  /// One cached conversion's file name: the hash of the file's bytes, so identical bytes always
  /// hit the cache and changed bytes never do (the request carries bytes, never a path).
  static String extractCacheKeyForBytes(Uint8List bytes) => sha256.convert(bytes).toString();

  /// Caps the extract cache at [maxBytes] (500 MB by default), deleting the oldest files first.
  static Future<void> pruneExtractCache(Directory dir, {int maxBytes = 500 * 1024 * 1024}) async {
    if (!await dir.exists()) return;
    final files = <(File, int, DateTime)>[];
    var total = 0;
    await for (final entity in dir.list()) {
      if (entity is! File) continue;
      final stat = await entity.stat();
      files.add((entity, stat.size, stat.modified));
      total += stat.size;
    }
    files.sort((a, b) => a.$3.compareTo(b.$3));
    for (final (file, size, _) in files) {
      if (total <= maxBytes) break;
      try {
        await file.delete();
        total -= size;
      } catch (_) {
        // A file going away under us (or unremovable) just stays.
      }
    }
  }

  /// The whole extracted text of a PDF or Word (.docx) [file] for the read tool and run-command
  /// searches: no head/tail cut (they page and search afterwards), only the safety limits
  /// ([maxFileBytes] for the file, [maxUnpackedBytes] while unpacking). Throws [FormatException]
  /// over a limit or when the file holds no readable text. Never prompts for a PDF password: a
  /// protected PDF is an error here.
  static Future<String> extractWholeText(File file) async {
    final name = SupportedFormats.baseNameOf(file.path);
    _checkSize(name, await file.length());
    return _extractWholeText(name, await file.readAsBytes(), file.path);
  }

  /// The whole extracted text of a PDF or Word (.docx) file given its [bytes] (the harness sends
  /// bytes, never a path).
  /// Same limits and errors as [extractWholeText].
  static Future<String> extractWholeTextBytes(String name, Uint8List bytes) async {
    _checkSize(name, bytes.length);
    return _extractWholeText(name, bytes, null);
  }

  static Future<String> _extractWholeText(String name, Uint8List bytes, String? pdfiumPath) async {
    final lower = name.toLowerCase();
    if (lower.endsWith('.pdf')) {
      PdfTextExtraction? viaPdfium;
      try {
        viaPdfium = await _extractPdfTextViaPdfium(
          sourcePath: pdfiumPath,
          read: () => bytes,
          passwordProvider: () async => null,
          maxChars: 1 << 30,
        );
      } catch (_) {
        viaPdfium = null;
      }
      if (viaPdfium != null && (viaPdfium.text.trim().isNotEmpty || viaPdfium.isEncrypted)) {
        if (viaPdfium.text.trim().isEmpty) {
          throw FormatException('"$name" is password-protected and cannot be read here.');
        }
        return viaPdfium.text;
      }
      final own = await Isolate.run(() => extractPdfText(bytes, maxChars: 1 << 30));
      if (own.text.trim().isEmpty) {
        throw FormatException(
          own.isEncrypted
              ? '"$name" is password-protected and cannot be read here.'
              : '"$name" contains no readable text.',
        );
      }
      return own.text;
    }
    if (lower.endsWith('.docx')) {
      final text = await Isolate.run(() => extractDocxText(bytes));
      if (text.trim().isEmpty) throw FormatException('"$name" contains no readable text.');
      return text;
    }
    throw FormatException('"$name" is not a PDF or Word (.docx) file.');
  }

  /// Re-processes a PDF attachment when the user clicks the `Text <-> Images` mode toggle on its chip.
  static Future<ChatAttachment> togglePdfMode(
    ChatAttachment pdf, {
    required bool asImages,
    required bool modelSupportsVision,
    int patchAlign = SmartImageProcessor.defaultPatchAlign,
    int modelMaxTokens = SmartImageProcessor.defaultModelMaxTokens,
    int maxTextChars = defaultMaxTextChars,
    int maxPdfImagePages = defaultMaxPdfImagePages,
    int? pdfPageMaxTokens,
    int? maxTotalImageTokens,
    int? maxTextTokens,
    PdfPasswordAsker? passwordAsker,
  }) async {
    final path = pdf.sourcePath;
    if (path == null || !await File(path).exists()) {
      throw const FormatException('Original PDF file is no longer available to re-process.');
    }
    return _processPdf(
      id: pdf.id,
      name: pdf.name,
      read: () => File(path).readAsBytesSync(),
      sourcePath: path,
      modelSupportsVision: modelSupportsVision,
      preferImages: asImages,
      forceMode: true,
      imageMode: pdf.qualityMode,
      patchAlign: patchAlign,
      modelMaxTokens: modelMaxTokens,
      maxTextChars: maxTextChars,
      maxPdfImagePages: maxPdfImagePages,
      pdfPageMaxTokens: pdfPageMaxTokens,
      maxTotalImageTokens: maxTotalImageTokens,
      maxTextTokens: maxTextTokens,
      passwordAsker: passwordAsker,
    );
  }

  /// Re-processes an image attachment when the user cycles `Auto / High Text / Compact` on its chip.
  ///
  /// When [rawSourceBytes] is supplied (e.g. cached in-memory bytes of a clipboard paste), quality switches always
  /// re-encode from the original image rather than an already-downscaled buffer.
  static Future<ChatAttachment> changeImageQuality(
    ChatAttachment image, {
    required ImageQualityMode mode,
    int patchAlign = SmartImageProcessor.defaultPatchAlign,
    int modelMaxTokens = SmartImageProcessor.defaultModelMaxTokens,
    int maxTiles = SmartImageProcessor.maxTiles,
    int? maxTotalImageTokens,
    Uint8List? rawSourceBytes,
  }) async {
    final source = image.sourcePath;
    final rawBytes = rawSourceBytes ??
        (source != null && await File(source).exists()
            ? await File(source).readAsBytes()
            : image.imageParts.length == 1
            ? image.imageParts.first.data
            : null);
    if (rawBytes == null) return image.copyWith(qualityMode: mode);
    return SmartImageProcessor.processImageBytes(
      id: image.id,
      name: image.name,
      bytes: rawBytes,
      sourcePath: image.sourcePath,
      mimeType: image.mimeType,
      mode: mode,
      patchAlign: patchAlign,
      modelMaxTokens: modelMaxTokens,
      maxTiles: maxTiles,
      maxTotalTokens: maxTotalImageTokens,
    );
  }

  /// Truncates [input] to fit within [maxChars] using **head + tail** slicing (~65% head, ~35% tail snapped to nearby
  /// line boundaries) so long logs, PDFs, and documents preserve both opening context and trailing conclusions/errors.
  static (String, bool) truncateHeadTail(String input, int maxChars) {
    if (input.length <= maxChars) return (input, false);
    if (maxChars < 200) {
      final cut = input.substring(0, max(1, maxChars));
      return ('$cut\n\n[Truncated: showing first ${cut.length} of ${input.length} characters]', true);
    }
    final headTarget = max(1, (maxChars * 0.65).floor());
    final tailTarget = max(1, maxChars - headTarget);
    final head = _snapHeadBoundary(input, headTarget);
    final tail = _snapTailBoundary(input, tailTarget);
    final omitted = max(0, input.length - head.length - tail.length);
    return (
      '$head\n\n[Truncated: omitted $omitted of ${input.length} characters '
      '(showing first ${head.length} and last ${tail.length} to fit context)]\n\n$tail',
      true,
    );
  }

  static (String, bool) _truncate(String input, int maxChars) => truncateHeadTail(input, maxChars);

  static String _snapHeadBoundary(String s, int target) {
    if (target >= s.length) return s;
    final windowStart = max(1, (target * 0.90).floor());
    final nl = s.lastIndexOf('\n', target);
    if (nl >= windowStart) return s.substring(0, nl);
    return s.substring(0, target);
  }

  static String _snapTailBoundary(String s, int target) {
    if (target >= s.length) return s;
    final rawStart = s.length - target;
    final windowEnd = min(s.length - 1, rawStart + max(1, (target * 0.10).floor()));
    final nl = s.indexOf('\n', rawStart);
    if (nl >= rawStart && nl <= windowEnd && nl + 1 < s.length) {
      return s.substring(nl + 1);
    }
    return s.substring(rawStart);
  }

  // ---- Dual-mode PDF -------------------------------------------------------------------------------------------

  /// [read]: the PDF's bytes (called on a background isolate, and again when its pages are drawn).
  static Future<ChatAttachment> _processPdf({
    required String id,
    required String name,
    required Uint8List Function() read,
    required String? sourcePath,
    required bool modelSupportsVision,
    required bool preferImages,
    bool forceMode = false,
    required ImageQualityMode imageMode,
    required int patchAlign,
    required int modelMaxTokens,
    required int maxTextChars,
    required int maxPdfImagePages,
    int? pdfPageMaxTokens,
    int? maxTotalImageTokens,
    int? maxTextTokens,
    PdfPasswordAsker? passwordAsker,
  }) async {
    // The password for this one attach operation: asked through [passwordAsker], cached in this local
    // across the (at most two) PDFium opens below, and dropped when this call returns. PDFium
    // first tries the empty password, so restricted-only PDFs never prompt.
    String? enteredPassword;
    var passwordCancelled = false;
    PdfPasswordProvider providerForOpen() {
      var askedThisOpen = false;
      return () async {
        if (enteredPassword != null && !askedThisOpen) return enteredPassword;
        final asker = passwordAsker;
        if (asker == null) return null;
        final entered = await asker(askedThisOpen, name);
        askedThisOpen = true;
        if (entered == null) {
          passwordCancelled = true;
          return null;
        }
        enteredPassword = entered;
        return entered;
      };
    }

    // PDFium is the main text reader; the own pure-Dart reader is the fallback when PDFium cannot
    // open the file or returns no text (scanned pages then go to images below, as before).
    final pdfiumText = await _extractPdfTextViaPdfium(
      sourcePath: sourcePath,
      read: read,
      passwordProvider: providerForOpen(),
      maxChars: maxTextChars,
    );
    if (passwordCancelled) throw const PdfPasswordCancelled();
    // PDFium opened the file (the password was accepted, or none was needed): for an encrypted PDF
    // its empty text is the answer — the own reader cannot read encrypted streams, and its
    // isEncrypted flag must not turn a correct password into a "password-protected" error. An
    // unencrypted empty result still falls back to the own reader below.
    final pdfiumOpened = pdfiumText != null;
    final PdfTextExtraction textResult;
    final int size;
    if (pdfiumText != null && (pdfiumText.text.trim().isNotEmpty || pdfiumText.isEncrypted)) {
      textResult = pdfiumText;
      size = sourcePath != null ? await File(sourcePath).length() : read().length;
    } else {
      final (ownText, ownSize) = await Isolate.run(() {
        final bytes = read();
        return (extractPdfText(bytes, maxChars: maxTextChars), bytes.length);
      });
      textResult = ownText;
      size = ownSize;
    }
    final wantImages = modelSupportsVision && (preferImages || (!forceMode && textResult.likelyScanned));
    // Bound the extracted text: by tokens when a token budget was given (CJK PDFs especially),
    // otherwise by characters, shared by both modes below.
    final (boundedText, boundTruncated) = maxTextTokens != null
        ? truncateHeadTailByTokens(textResult.text, maxTextTokens)
        : _truncate(textResult.text, maxTextChars);

    if (wantImages) {
      var rendered = const <ui.Image>[];
      try {
        rendered = await renderPdfPages(path: sourcePath, read: read, maxPages: maxPdfImagePages, passwordProvider: providerForOpen());
      } on Exception catch (e) {
        if (passwordCancelled) throw const PdfPasswordCancelled();
        if (!pdfiumOpened && textResult.isEncrypted) {
          throw FormatException('"$name" is password-protected and cannot be read. Unlock the PDF first and attach it again.');
        }
        if (forceMode) throw FormatException('Could not draw the pages of "$name": $e');
      }
      if (rendered.isNotEmpty) {
        final parts = <AttachmentImagePart>[];
        var totalTokens = 0;
        final basePageCap = min(modelMaxTokens, pdfPageMaxTokens ?? 2048);
        final pageCap = maxTotalImageTokens != null && maxTotalImageTokens > 0
            ? min(basePageCap, max(256, maxTotalImageTokens ~/ rendered.length))
            : basePageCap;
        try {
          for (var i = 0; i < rendered.length; i++) {
            final processed = await SmartImageProcessor.processImage(
              rendered[i],
              id: '${id}_p$i',
              name: '$name (page ${i + 1})',
              sizeBytes: 0,
              // PDF pages always contain document text: route through high-text unless user chose compact.
              mode: imageMode == ImageQualityMode.compact
                  ? ImageQualityMode.compact
                  : imageMode == ImageQualityMode.maximum
                  ? ImageQualityMode.maximum
                  : ImageQualityMode.highText,
              patchAlign: patchAlign,
              modelMaxTokens: pageCap,
              maxTiles: 1,
              maxTotalTokens: pageCap,
              forceDocumentHint: true,
            );
            parts.addAll(processed.imageParts);
            totalTokens += processed.estimatedTokens;
          }
        } finally {
          for (final image in rendered) {
            image.dispose();
          }
        }
        return ChatAttachment(
          id: id,
          name: name,
          kind: AttachmentKind.pdf,
          mimeType: 'application/pdf',
          sizeBytes: size,
          formatLabel: 'PDF',
          estimatedTokens: totalTokens,
          extractedText: boundedText.isEmpty ? null : boundedText,
          truncated: textResult.pageCount > rendered.length || boundTruncated,
          sourcePath: sourcePath,
          qualityMode: imageMode,
          detectedTextHeavy: true,
          pdfAsImages: true,
          pdfPageCount: max(textResult.pageCount, rendered.length),
          pdfScannedHint: textResult.likelyScanned,
          imageParts: parts,
        );
      }
      if (passwordCancelled) throw const PdfPasswordCancelled();
      if (!pdfiumOpened && textResult.isEncrypted && textResult.text.trim().isEmpty) {
        throw FormatException('"$name" is password-protected and cannot be read. Unlock the PDF first and attach it again.');
      }
      if (forceMode) {
        throw const FormatException('Could not render PDF pages as images on this computer.');
      }
    }

    if (passwordCancelled) throw const PdfPasswordCancelled();
    if (!pdfiumOpened && textResult.isEncrypted && textResult.text.trim().isEmpty) {
      throw FormatException('"$name" is password-protected and cannot be read. Unlock the PDF first and attach it again.');
    }

    final fallbackText = boundedText.trim().isNotEmpty
        ? boundedText
        : '[PDF "$name" (${textResult.pageCount} page(s)) appears to be scanned or uses embedded fonts that could not be extracted as plain text.]';

    return ChatAttachment(
      id: id,
      name: name,
      kind: AttachmentKind.pdf,
      mimeType: 'application/pdf',
      sizeBytes: size,
      formatLabel: 'PDF',
      estimatedTokens: estimateTextTokens(fallbackText),
      extractedText: fallbackText,
      truncated: textResult.truncated || boundTruncated,
      sourcePath: sourcePath,
      pdfAsImages: false,
      pdfPageCount: textResult.pageCount,
      pdfScannedHint: textResult.likelyScanned,
    );
  }

  /// Pure-Dart PDF text extractor: decompresses `FlateDecode` streams via `archive`, parses `BT..ET` text operators
  /// (`Tj`, `TJ`, `'`, `"`), counts `/Type /Page` entries, detects `/Encrypt`, and preserves head+tail text in bounded
  /// memory for long documents.
  static PdfTextExtraction extractPdfText(Uint8List bytes, {int maxChars = defaultMaxTextChars}) {
    final latin = latin1.decode(bytes, allowInvalid: true);
    final pageCount = max(1, RegExp(r'/Type\s*/Page\b(?!s)').allMatches(latin).length);
    final isEncrypted = RegExp(r'/Encrypt\b').hasMatch(latin);

    final headBuf = StringBuffer();
    final tailChunks = <String>[];
    var tailChars = 0;
    final headLimit = max(256, maxChars);
    final tailLimit = max(256, maxChars);
    var overflowed = false;
    var totalExtractedChars = 0;
    var unpacked = 0;
    final streamRe = RegExp(r'stream\r?\n');
    final endStreamToken = 'endstream';

    for (final match in streamRe.allMatches(latin)) {
      final start = match.end;
      final end = latin.indexOf(endStreamToken, start);
      if (end <= start) continue;

      // Look back up to 512 bytes for the stream dictionary to detect FlateDecode / Image streams.
      final dictStart = max(0, match.start - 512);
      final dict = latin.substring(dictStart, match.start);
      if (dict.contains('/Subtype /Image') || dict.contains('/Subtype/Image')) continue;

      Uint8List streamBytes = bytes.sublist(start, end);
      // Trim trailing CR/LF before endstream.
      var trimEnd = streamBytes.length;
      while (trimEnd > 0 && (streamBytes[trimEnd - 1] == 10 || streamBytes[trimEnd - 1] == 13)) {
        trimEnd--;
      }
      if (trimEnd < streamBytes.length) streamBytes = streamBytes.sublist(0, trimEnd);

      String? decoded;
      if (dict.contains('/FlateDecode')) {
        final Uint8List inflated;
        try {
          inflated = const ZLibDecoder().decodeBytes(streamBytes, maxOutputSize: maxUnpackedBytes - unpacked);
        } on ArchiveLimitException {
          throw const FormatException('The PDF unpacks to more than 200 MB, too large to read.');
        } catch (_) {
          continue;
        }
        unpacked += inflated.length;
        decoded = latin1.decode(inflated, allowInvalid: true);
      } else if (!dict.contains('/Filter')) {
        decoded = latin1.decode(streamBytes, allowInvalid: true);
      } else {
        continue;
      }

      if (!decoded.contains('BT')) continue;
      final extracted = _extractPdfContentStreamText(decoded);
      if (extracted.isEmpty) continue;

      totalExtractedChars += extracted.length + (totalExtractedChars > 0 ? 1 : 0);
      if (!overflowed) {
        if (headBuf.isNotEmpty) headBuf.writeln();
        headBuf.write(extracted);
        if (headBuf.length > headLimit) {
          overflowed = true;
          // Seed the rolling tail with the tail of what we collected so far so short overflows keep smooth continuity.
          final soFar = headBuf.toString();
          final seed = soFar.length > tailLimit ? soFar.substring(soFar.length - tailLimit) : soFar;
          tailChunks.add(seed);
          tailChars = seed.length;
        }
      } else {
        tailChunks.add('\n$extracted');
        tailChars += extracted.length + 1;
        while (tailChunks.length > 1 && tailChars - tailChunks.first.length >= tailLimit) {
          tailChars -= tailChunks.removeAt(0).length;
        }
      }
    }

    if (!overflowed) {
      final raw = headBuf.toString().replaceAll(RegExp(r'\n{3,}'), '\n\n').trim();
      final (text, truncated) = _truncate(raw, maxChars);
      final avgPerPage = raw.length / pageCount;
      final likelyScanned = raw.isEmpty || avgPerPage < 40;
      return PdfTextExtraction(
        text: text,
        pageCount: pageCount,
        likelyScanned: likelyScanned,
        truncated: truncated,
        isEncrypted: isEncrypted,
      );
    }

    final headRaw = headBuf.toString().replaceAll(RegExp(r'\n{3,}'), '\n\n').trim();
    final tailRaw = tailChunks.join().replaceAll(RegExp(r'\n{3,}'), '\n\n').trim();
    final headTarget = max(1, (maxChars * 0.65).floor());
    final tailTarget = max(1, maxChars - headTarget);
    final head = _snapHeadBoundary(headRaw, min(headRaw.length, headTarget));
    final tail = _snapTailBoundary(tailRaw, min(tailRaw.length, tailTarget));
    final totalChars = max(totalExtractedChars, head.length + tail.length);
    final omitted = max(0, totalChars - head.length - tail.length);
    final text = maxChars < 200
        ? _truncate(headRaw, maxChars).$1
        : '$head\n\n[Truncated: omitted ~$omitted of ~$totalChars characters '
            '(showing first ${head.length} and last ${tail.length} to fit context)]\n\n$tail';
    final avgPerPage = totalChars / pageCount;
    final likelyScanned = totalChars == 0 || avgPerPage < 40;
    return PdfTextExtraction(
      text: text,
      pageCount: pageCount,
      likelyScanned: likelyScanned,
      truncated: true,
      isEncrypted: isEncrypted,
    );
  }

  static String _extractPdfContentStreamText(String stream) {
    final buf = StringBuffer();
    final btRe = RegExp(r'\bBT\b([\s\S]*?)\bET\b');
    for (final block in btRe.allMatches(stream)) {
      final body = block.group(1)!;
      // Match either [(...) -120 (...)] TJ or (...) Tj / ' / " or <HEX> Tj
      var i = 0;
      while (i < body.length) {
        final ch = body.codeUnitAt(i);
        if (ch == 0x28) {
          // '(' literal string
          final (str, next) = _readPdfLiteralString(body, i);
          i = next;
          if (_followedByOp(body, i, const ['Tj', "'", '"'])) {
            buf.write(str);
            if (_followedByOp(body, i, const ["'", '"'])) buf.writeln();
          }
        } else if (ch == 0x3C && i + 1 < body.length && body.codeUnitAt(i + 1) != 0x3C) {
          // '<hex>' string
          final close = body.indexOf('>', i + 1);
          if (close < 0) break;
          final hex = body.substring(i + 1, close);
          i = close + 1;
          if (_followedByOp(body, i, const ['Tj', "'", '"'])) {
            buf.write(_decodePdfHexString(hex));
          }
        } else if (ch == 0x5B) {
          // '[' TJ array
          final arrayBuf = StringBuffer();
          i++;
          while (i < body.length && body.codeUnitAt(i) != 0x5D) {
            final c = body.codeUnitAt(i);
            if (c == 0x28) {
              final (str, next) = _readPdfLiteralString(body, i);
              arrayBuf.write(str);
              i = next;
            } else if (c == 0x3C && i + 1 < body.length && body.codeUnitAt(i + 1) != 0x3C) {
              final close = body.indexOf('>', i + 1);
              if (close < 0) break;
              arrayBuf.write(_decodePdfHexString(body.substring(i + 1, close)));
              i = close + 1;
            } else if (c == 0x2D || (c >= 0x30 && c <= 0x39)) {
              final start = i;
              i++;
              while (i < body.length &&
                  ((body.codeUnitAt(i) >= 0x30 && body.codeUnitAt(i) <= 0x39) || body.codeUnitAt(i) == 0x2E)) {
                i++;
              }
              final kern = double.tryParse(body.substring(start, i));
              if (kern != null && kern <= -180) arrayBuf.write(' ');
            } else {
              i++;
            }
          }
          if (i < body.length && body.codeUnitAt(i) == 0x5D) i++;
          if (_followedByOp(body, i, const ['TJ'])) {
            buf.write(arrayBuf.toString());
          }
        } else if (ch == 0x54 && i + 1 < body.length) {
          // T* / Td / TD newline hint
          final next = body.codeUnitAt(i + 1);
          if (next == 0x2A || next == 0x64 || next == 0x44) {
            if (buf.isNotEmpty && !buf.toString().endsWith('\n')) buf.writeln();
          }
          i++;
        } else {
          i++;
        }
      }
      if (buf.isNotEmpty && !buf.toString().endsWith('\n')) buf.writeln();
    }
    return buf.toString();
  }

  static (String, int) _readPdfLiteralString(String s, int start) {
    final out = StringBuffer();
    var depth = 0;
    var i = start;
    while (i < s.length) {
      final c = s.codeUnitAt(i);
      if (c == 0x5C && i + 1 < s.length) {
        final next = s.codeUnitAt(i + 1);
        switch (next) {
          case 0x6E: out.write('\n'); i += 2;
          case 0x72: out.write('\r'); i += 2;
          case 0x74: out.write('\t'); i += 2;
          case 0x62: out.write('\b'); i += 2;
          case 0x66: out.write('\f'); i += 2;
          case 0x28: out.write('('); i += 2;
          case 0x29: out.write(')'); i += 2;
          case 0x5C: out.write('\\'); i += 2;
          default:
            if (next >= 0x30 && next <= 0x37) {
              var oct = '';
              var j = i + 1;
              while (j < s.length && oct.length < 3 && s.codeUnitAt(j) >= 0x30 && s.codeUnitAt(j) <= 0x37) {
                oct += s[j++];
              }
              out.writeCharCode(int.parse(oct, radix: 8));
              i = j;
            } else {
              i += 2;
            }
        }
        continue;
      }
      if (c == 0x28) {
        if (depth > 0) out.write('(');
        depth++;
      } else if (c == 0x29) {
        depth--;
        if (depth == 0) return (out.toString(), i + 1);
        out.write(')');
      } else {
        out.writeCharCode(c);
      }
      i++;
    }
    return (out.toString(), i);
  }

  static String _decodePdfHexString(String hex) {
    final clean = hex.replaceAll(RegExp(r'\s+'), '');
    final padded = clean.length.isOdd ? '${clean}0' : clean;
    final bytes = <int>[];
    for (var i = 0; i + 1 < padded.length; i += 2) {
      final v = int.tryParse(padded.substring(i, i + 2), radix: 16);
      if (v != null) bytes.add(v);
    }
    if (bytes.length >= 2 && bytes[0] == 0xFE && bytes[1] == 0xFF) {
      final units = <int>[];
      for (var i = 2; i + 1 < bytes.length; i += 2) {
        units.add((bytes[i] << 8) | bytes[i + 1]);
      }
      return String.fromCharCodes(units);
    }
    return String.fromCharCodes(bytes.where((b) => b >= 32 || b == 9 || b == 10 || b == 13));
  }

  static bool _followedByOp(String body, int from, List<String> ops) {
    var i = from;
    while (i < body.length && (body.codeUnitAt(i) <= 32)) {
      i++;
    }
    for (final op in ops) {
      if (body.startsWith(op, i)) return true;
    }
    return false;
  }

  /// Draws up to [maxPages] pages of the PDF at [path] (else from [read]) with PDFium, which comes with the app, at
  /// [dpi] and at most [maxSide] pixels on a page's long side. The caller disposes the images.
  /// Reads a PDF's text with PDFium (`page.loadText`), opening it with the empty password first and
  /// [passwordProvider] when it really needs one. Null when PDFium cannot open or read it.
  static Future<PdfTextExtraction?> _extractPdfTextViaPdfium({
    required String? sourcePath,
    required Uint8List Function() read,
    required PdfPasswordProvider passwordProvider,
    required int maxChars,
  }) async {
    await pdfrxInitialize(tmpPath: Directory.systemTemp.path);
    final PdfDocument doc;
    try {
      doc = sourcePath != null
          ? await PdfDocument.openFile(sourcePath, passwordProvider: passwordProvider, firstAttemptByEmptyPassword: true)
          : await PdfDocument.openData(read(), passwordProvider: passwordProvider, firstAttemptByEmptyPassword: true);
    } catch (_) {
      return null;
    }
    try {
      // Bounded accumulation: keep the head in full and a rolling tail, so a huge PDF's text
      // never has to sit in memory whole (the caller cuts head+tail again to fit).
      final head = StringBuffer();
      var tail = '';
      var totalChars = 0;
      var overflow = false;
      for (final page in doc.pages) {
        final t = await page.loadText();
        if (t == null || t.fullText.isEmpty) continue;
        // PDFium separates lines with \r; normalize so the head/tail snapping (which looks for \n) works.
        final pageText = t.fullText.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
        totalChars += pageText.length + (totalChars > 0 ? 1 : 0);
        if (!overflow) {
          if (head.isNotEmpty) head.writeln();
          head.write(pageText);
          if (head.length > maxChars) overflow = true;
        }
        if (overflow) {
          tail = tail.isEmpty ? pageText : '$tail\n$pageText';
          if (tail.length > maxChars) tail = tail.substring(tail.length - maxChars);
        }
      }
      final pages = max(1, doc.pages.length);
      final text = overflow ? '${head.toString()}\n$tail' : head.toString();
      return PdfTextExtraction(
        text: text,
        pageCount: pages,
        likelyScanned: totalChars == 0 || totalChars / pages < 40,
        truncated: overflow,
        isEncrypted: doc.isEncrypted,
      );
    } catch (_) {
      return null;
    } finally {
      await doc.dispose();
    }
  }

  static Future<List<ui.Image>> renderPdfPages({
    String? path,
    required Uint8List Function() read,
    int maxPages = defaultMaxPdfImagePages,
    int dpi = 150,
    int maxSide = 2048,
    PdfPasswordProvider? passwordProvider,
  }) async {
    await pdfrxInitialize(tmpPath: Directory.systemTemp.path);
    final doc = path != null
        ? await PdfDocument.openFile(path, passwordProvider: passwordProvider, firstAttemptByEmptyPassword: true)
        : await PdfDocument.openData(read(), passwordProvider: passwordProvider, firstAttemptByEmptyPassword: true);
    final images = <ui.Image>[];
    try {
      for (final page in doc.pages.take(maxPages)) {
        final scale = min(dpi / 72, maxSide / max(1, max(page.width, page.height)));
        final w = max(1, (page.width * scale).round()), h = max(1, (page.height * scale).round());
        final drawn = await page.render(fullWidth: w.toDouble(), fullHeight: h.toDouble(), backgroundColor: 0xffffffff);
        if (drawn == null) continue;
        try {
          final done = Completer<ui.Image>();
          ui.decodeImageFromPixels(drawn.pixels, drawn.width, drawn.height, ui.PixelFormat.bgra8888, done.complete);
          images.add(await done.future);
        } finally {
          drawn.dispose();
        }
      }
    } catch (_) {
      for (final image in images) {
        image.dispose();
      }
      rethrow;
    } finally {
      await doc.dispose();
    }
    return images;
  }

  // ---- Pure-Dart Office & Document Extractors (using `archive`) ------------------------------------------------

  /// Reads a zip's files as text, failing once their unpacked sizes together pass [maxUnpackedBytes]. (The zip reader
  /// stops a file at the size the zip states for it, so the stated sizes are what is counted.)
  static String Function(ArchiveFile) _zipReader() {
    var unpacked = 0;
    return (file) {
      unpacked += file.size;
      if (unpacked > maxUnpackedBytes) throw const FormatException('The document unpacks to more than 200 MB, too large to read.');
      return utf8.decode(file.content, allowMalformed: true);
    };
  }

  static String extractDocxText(Uint8List bytes) {
    final zip = ZipDecoder().decodeBytes(bytes);
    final read = _zipReader();
    final doc = zip.findFile('word/document.xml');
    if (doc == null) throw const FormatException('Invalid .docx file (missing word/document.xml).');
    String part(String name) => switch (zip.findFile(name)) { final f? => read(f), _ => '' };
    return docxMarkdown(read(doc), styles: part('word/styles.xml'), numbering: part('word/numbering.xml'));
  }

  /// The sheets of a workbook, each a `## name` heading and its rows as a table.
  static String _sheetsText(Iterable<({String name, List<List<String>> rows})> sheets, int maxRows) {
    final out = <String>[];
    for (final (:name, :rows) in sheets) {
      out.add(out.isEmpty ? '## $name' : '\n## $name');
      final filled = [for (final row in rows) if (row.any((c) => c.isNotEmpty)) row];
      final shown = filled.take(maxRows).toList();
      final width = shown.fold(0, (w, row) => max(w, row.length));
      // (Columns with nothing in them are left out: a sheet can have a lone value far to the right.)
      final columns = [
        for (var c = 0; c < width; c++)
          if (shown.any((row) => c < row.length && row[c].isNotEmpty)) c,
      ];
      if (shown.isNotEmpty) {
        out.add(markdownTable([
          for (final row in shown)
            [for (final c in columns) c < row.length ? row[c].replaceAll('|', r'\|').replaceAll(RegExp(r'\s*\n\s*'), ' ') : ''],
        ]));
      }
      if (filled.length > shown.length) out.add('... (more rows omitted: only the first $maxRows are here)');
    }
    return out.join('\n').trim();
  }

  static String extractXlsxText(Uint8List bytes, {int maxRowsPerSheet = defaultMaxSpreadsheetRows}) {
    final zip = ZipDecoder().decodeBytes(bytes);
    final read = _zipReader();
    String part(String name) => switch (zip.findFile(name)) { final f? => read(f), _ => '' };
    final sharedStrings = [
      // (The reading aids beside a Japanese text are not part of it.)
      for (final si in RegExp(r'<si\b[^>]*?(?:/>|>([\s\S]*?)</si>)').allMatches(part('xl/sharedStrings.xml')))
        _stripXmlToText((si[1] ?? '').replaceAll(RegExp(r'<rPh\b[\s\S]*?</rPh>'), '')).trim(),
    ];

    final sheetFiles = [
      for (final f in zip.files)
        if (f.isFile && RegExp(r'^xl/worksheets/sheet\d+\.xml$').hasMatch(f.name)) f.name,
    ]..sort((a, b) => _trailingNumber(a).compareTo(_trailingNumber(b)));
    if (sheetFiles.isEmpty) throw const FormatException('Invalid .xlsx file (no worksheets found).');

    // The sheets in the workbook's order, by their names.
    final workbook = part('xl/workbook.xml');
    final fileOf = {
      for (final m in RegExp(r'<Relationship\b([^>]*)>').allMatches(part('xl/_rels/workbook.xml.rels')))
        xmlAttr(m[1]!, 'Id'): 'xl/${(xmlAttr(m[1]!, 'Target') ?? '').replaceFirst(RegExp(r'^/?xl/'), '')}',
    };
    final names = {
      for (final m in RegExp(r'<sheet\b([^>]*)>').allMatches(workbook))
        if (fileOf[xmlAttr(m[1]!, 'r:id')] case final file? when sheetFiles.contains(file)) file: xmlAttr(m[1]!, 'name') ?? '',
    };
    final order = [...names.keys, for (final f in sheetFiles) if (!names.containsKey(f)) f];

    final isDate = _dateStyles(part('xl/styles.xml'));
    final from1904 = RegExp(r'<workbookPr\b[^>]*date1904="(?:1|true)"').hasMatch(workbook);

    return _sheetsText([
      for (final file in order)
        (
          name: names[file] ?? 'Sheet ${_trailingNumber(file)}',
          rows: _xlsxRows(part(file), sharedStrings, isDate, from1904: from1904, maxRows: maxRowsPerSheet),
        ),
    ], maxRowsPerSheet);
  }

  /// Which cell styles of a workbook's `styles.xml` show their number as a date or a time.
  static List<bool> _dateStyles(String styles) {
    final own = {
      for (final m in RegExp(r'<numFmt\b([^>]*)>').allMatches(styles))
        xmlAttr(m[1]!, 'numFmtId'): RegExp(r'[ymdhs]', caseSensitive: false).hasMatch(
          // (Quoted words, escaped characters and [Red] are not part of the format; [h] is.)
          (xmlAttr(m[1]!, 'formatCode') ?? '').replaceAll(RegExp(r'"[^"]*"|\\.|\[[^\]]{3,}\]|General', caseSensitive: false), ''),
        ),
    };
    final cells = RegExp(r'<cellXfs\b[^>]*>([\s\S]*?)</cellXfs>').firstMatch(styles)?[1] ?? '';
    return [
      for (final m in RegExp(r'<xf\b([^>]*)>').allMatches(cells))
        switch (xmlAttr(m[1]!, 'numFmtId')) {
          final id => own[id] ?? (switch (int.tryParse(id ?? '') ?? 0) { >= 14 && <= 22 || >= 45 && <= 47 => true, _ => false }),
        },
    ];
  }

  /// The rows of a worksheet that hold something, each cell in its own column; one row over [maxRows] tells there
  /// were more.
  static List<List<String>> _xlsxRows(
    String xml,
    List<String> sharedStrings,
    List<bool> isDate, {
    required bool from1904,
    required int maxRows,
  }) {
    final rows = <List<String>>[];
    // (A self-closing <row .../> or <c .../> is empty: it must not take in what follows it.)
    for (final rowMatch in RegExp(r'<row\b[^>]*?(?:/>|>([\s\S]*?)</row>)').allMatches(xml)) {
      if (rows.length > maxRows) break;
      final cells = <String>[];
      for (final m in RegExp(r'<c\b([^>]*?)(?:/>|>([\s\S]*?)</c>)').allMatches(rowMatch.group(1) ?? '')) {
        final attrs = m.group(1)!;
        final body = m.group(2) ?? '';
        // (Empty cells are left out of the file: the place of a cell is in its name, such as C5.)
        final column = _columnOf(xmlAttr(attrs, 'r')) ?? cells.length;
        while (cells.length < column) {
          cells.add('');
        }
        final v = unescapeXml(RegExp(r'<v\b[^>]*>([\s\S]*?)</v>').firstMatch(body)?.group(1)?.trim() ?? '');
        cells.add(switch (xmlAttr(attrs, 't')) {
          'inlineStr' => _stripXmlToText(body).trim(),
          's' => sharedStrings.elementAtOrNull(int.tryParse(v) ?? -1) ?? v,
          'b' => v == '1' ? 'TRUE' : 'FALSE',
          'str' || 'e' || 'd' => v,
          _ => _cellNumber(v, date: isDate.elementAtOrNull(int.tryParse(xmlAttr(attrs, 's') ?? '') ?? 0) ?? false, from1904: from1904),
        });
      }
      if (cells.any((c) => c.isNotEmpty)) rows.add(cells);
    }
    return rows;
  }

  /// The column (from 0) of a cell named like `C5`; null when it has no such name.
  static int? _columnOf(String? name) {
    final letters = RegExp(r'^([A-Z]{1,3})\d+$').firstMatch(name ?? '')?[1];
    return letters == null ? null : letters.codeUnits.fold(0, (n, c) => n * 26 + c - 0x40) - 1;
  }

  /// A number cell as the sheet shows it: a [date] from its count of days, and no digits past the 15 a sheet keeps
  /// (33.299999999999997 is 33.3).
  static String _cellNumber(String v, {required bool date, required bool from1904}) {
    final n = double.tryParse(v);
    if (n == null || !n.isFinite) return v;
    if (date && n >= 0 && n < 2958466) {
      final at = DateTime.utc(from1904 ? 1904 : 1899, from1904 ? 1 : 12, from1904 ? 1 : 30)
          .add(Duration(seconds: (n * Duration.secondsPerDay).round()));
      final iso = at.toIso8601String();
      final day = iso.substring(0, 10), time = iso.substring(11, at.second == 0 ? 16 : 19);
      return n < 1 ? time : (n == n.truncateToDouble() ? day : '$day $time');
    }
    if (v.length <= 15 || !v.contains('.')) return v;
    final short = double.parse(n.toStringAsPrecision(15)).toString();
    return short.endsWith('.0') ? short.substring(0, short.length - 2) : short;
  }

  static String extractPptxText(Uint8List bytes) {
    final zip = ZipDecoder().decodeBytes(bytes);
    final read = _zipReader();
    final slides = zip.files
        .where((f) => f.isFile && RegExp(r'^ppt/slides/slide\d+\.xml$').hasMatch(f.name))
        .toList()
      ..sort((a, b) => _trailingNumber(a.name).compareTo(_trailingNumber(b.name)));
    if (slides.isEmpty) throw const FormatException('Invalid .pptx file (no slides found).');

    final out = <String>[];
    for (final slide in slides) {
      final slideNum = _trailingNumber(slide.name);
      final (:title, :body) = slideMarkdown(read(slide));
      out.add('## Slide $slideNum${title.isEmpty ? '' : ': $title'}');
      if (body.isNotEmpty) out.add(body);
      final notes = zip.findFile('ppt/notesSlides/notesSlide$slideNum.xml');
      if (notes != null) {
        final notesText = _stripXmlToText(read(notes).replaceAll(RegExp(r'</a:p>'), '\n'));
        if (notesText.isNotEmpty) out.add('[Speaker notes]\n$notesText');
      }
    }
    return out.join('\n\n').trim();
  }

  static String extractOdfText(Uint8List bytes) {
    final zip = ZipDecoder().decodeBytes(bytes);
    final read = _zipReader();
    final content = zip.findFile('content.xml');
    if (content == null) throw const FormatException('Invalid OpenDocument file (missing content.xml).');
    final xml = read(content);
    return xml.contains('<office:spreadsheet')
        ? _sheetsText(odsSheets(xml, maxRows: defaultMaxSpreadsheetRows), defaultMaxSpreadsheetRows)
        : odfMarkdown(xml);
  }

  static String extractEpubText(Uint8List bytes) {
    final zip = ZipDecoder().decodeBytes(bytes);
    final read = _zipReader();
    final htmls = zip.files
        .where((f) => f.isFile && RegExp(r'\.(xhtml|html|htm)$', caseSensitive: false).hasMatch(f.name))
        .toList()
      ..sort((a, b) => a.name.compareTo(b.name));
    if (htmls.isEmpty) throw const FormatException('Invalid .epub file (no HTML chapters found).');
    return [
      for (final h in htmls)
        if (htmlMarkdown(read(h)) case final text when text.isNotEmpty) text,
    ].join('\n\n');
  }

  static String extractRtfText(String rtf) {
    // Strip RTF destinations, control words, and braces while keeping hex escapes and newlines.
    var s = rtf.replaceAll(RegExp(r'\{\\\*[^{}]*\}'), '');
    s = s.replaceAll(RegExp(r'\\(par|line)\b\s?'), '\n');
    s = s.replaceAll(RegExp(r'\\tab\b\s?'), '\t');
    s = s.replaceAllMapped(RegExp(r"\\'([0-9a-fA-F]{2})"), (m) => String.fromCharCode(int.parse(m[1]!, radix: 16)));
    s = s.replaceAll(RegExp(r'\\[a-zA-Z]+-?\d*\s?'), '');
    s = s.replaceAll(RegExp(r'[{}]'), '');
    return s.replaceAll(RegExp(r'\n{3,}'), '\n\n').trim();
  }

  static String _stripXmlToText(String xml) {
    final noTags = xml.replaceAll(RegExp(r'<[^>]+>'), '');
    final decoded = unescapeXml(noTags);
    return decoded
        .split('\n')
        .map((l) => l.trimRight())
        .join('\n')
        .replaceAll(RegExp(r'\n{3,}'), '\n\n')
        .trim();
  }

  static int _trailingNumber(String path) =>
      int.tryParse(RegExp(r'(\d+)(?=\.[^.]+$)').firstMatch(path)?.group(1) ?? '') ?? 0;

  static int _idCounter = 0;
  static String _newId() => 'att_${DateTime.now().microsecondsSinceEpoch}_${_idCounter++}';
}
