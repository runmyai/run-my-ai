import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// What kind of attachment is carried with a user message.
enum AttachmentKind { image, text, pdf }

/// How an attached image is scaled before it is sent to a vision model.
///
/// - [auto]: picks [highText] for screenshots, documents, receipts, PDF page renders, and high-edge/text-heavy
///   images, and a compact budget (~0.8 MP) for natural photos to save context.
/// - [highText]: preserves small text sharpness (up to model max tokens, lossless PNG, and tiles ultra-tall images).
/// - [compact]: downscales aggressively (~512 vision tokens, OpenAI `detail: "low"`) to save context.
enum ImageQualityMode {
  auto,
  highText,
  compact;

  String get label => switch (this) {
    ImageQualityMode.auto => 'Auto',
    ImageQualityMode.highText => 'High Text',
    ImageQualityMode.compact => 'Compact',
  };

  ImageQualityMode get next => switch (this) {
    ImageQualityMode.auto => ImageQualityMode.highText,
    ImageQualityMode.highText => ImageQualityMode.compact,
    ImageQualityMode.compact => ImageQualityMode.auto,
  };
}

/// One encoded image (or one slice of a tiled tall screenshot / one rendered PDF page) ready to send.
class AttachmentImagePart {
  const AttachmentImagePart({
    required this.mimeType,
    required this.width,
    required this.height,
    required this.estimatedTokens,
    this.storagePath,
    this.base64Data,
    this.detail = 'auto',
    this.maxTokens,
  });

  final String mimeType;
  final int width;
  final int height;
  final int estimatedTokens;

  /// Relative path under the app's data folder (`attachments/<file>`), or absolute path on disk; null for in-memory.
  final String? storagePath;

  /// Base64 payload when kept in memory (or fallback when [storagePath] is null).
  final String? base64Data;

  /// OpenAI `image_url.detail`: `"low"`, `"high"`, or `"auto"`.
  final String detail;

  /// Optional explicit per-image token cap for TokenWing's `image_url.max_tokens`.
  final int? maxTokens;

  /// Loads the raw bytes from disk ([dataDir] + [storagePath]) or decodes [base64Data]; null if missing.
  Uint8List? loadBytes(Directory? dataDir) {
    if (base64Data != null && base64Data!.isNotEmpty) {
      return base64Decode(base64Data!);
    }
    final file = resolveFile(dataDir);
    if (file != null && file.existsSync()) return file.readAsBytesSync();
    return null;
  }

  /// Resolves [storagePath] against [dataDir] (or returns absolute path directly).
  File? resolveFile(Directory? dataDir) {
    final p = storagePath;
    if (p == null || p.isEmpty) return null;
    if (File(p).isAbsolute) return File(p);
    if (dataDir == null) return null;
    return File('${dataDir.path}${Platform.pathSeparator}${p.replaceAll('/', Platform.pathSeparator)}');
  }

  /// Returns a `data:<mime>;base64,...` URI for OpenAI `/v1/chat/completions`; null if image data is missing.
  String? toDataUri(Directory? dataDir) {
    if (base64Data != null && base64Data!.isNotEmpty) {
      return 'data:$mimeType;base64,$base64Data';
    }
    final bytes = loadBytes(dataDir);
    if (bytes == null || bytes.isEmpty) return null;
    return 'data:$mimeType;base64,${base64Encode(bytes)}';
  }

  Map<String, Object?> toJson({bool includeBase64 = false}) => {
    'mimeType': mimeType,
    'width': width,
    'height': height,
    'estimatedTokens': estimatedTokens,
    if (storagePath != null) 'storagePath': storagePath,
    if (includeBase64 && base64Data != null) 'base64Data': base64Data,
    'detail': detail,
    if (maxTokens != null) 'maxTokens': maxTokens,
  };

  factory AttachmentImagePart.fromJson(Map<String, Object?> json) => AttachmentImagePart(
    mimeType: json['mimeType'] as String? ?? 'image/png',
    width: (json['width'] as num?)?.toInt() ?? 0,
    height: (json['height'] as num?)?.toInt() ?? 0,
    estimatedTokens: (json['estimatedTokens'] as num?)?.toInt() ?? 0,
    storagePath: json['storagePath'] as String?,
    base64Data: json['base64Data'] as String?,
    detail: json['detail'] as String? ?? 'auto',
    maxTokens: (json['maxTokens'] as num?)?.toInt(),
  );
}

/// One image or file attached to a user message.
class ChatAttachment {
  const ChatAttachment({
    required this.id,
    required this.name,
    required this.kind,
    required this.mimeType,
    required this.sizeBytes,
    this.formatLabel = '',
    this.estimatedTokens = 0,
    this.extractedText,
    this.truncated = false,
    this.sourcePath,
    this.originalWidth,
    this.originalHeight,
    this.qualityMode = ImageQualityMode.auto,
    this.detectedTextHeavy = false,
    this.pdfAsImages = false,
    this.pdfPageCount,
    this.pdfScannedHint = false,
    this.imageParts = const [],
  });

  final String id;
  final String name;
  final AttachmentKind kind;
  final String mimeType;
  final int sizeBytes;

  /// Short uppercase badge such as `PNG`, `PDF`, `PY`, `DOCX`, `XLSX`.
  final String formatLabel;

  /// Estimated token cost (vision tokens for images / PDF-as-images, or text tokens for extracted text).
  final int estimatedTokens;

  /// Extracted text for text/code/office files and text-mode PDFs.
  final String? extractedText;

  /// Whether [extractedText] or PDF pages were truncated to stay within safe prompt bounds.
  final bool truncated;

  /// Original local file path when available (used for re-processing on quality or PDF mode toggle before send).
  final String? sourcePath;

  /// Source image dimensions before smart downscaling.
  final int? originalWidth;
  final int? originalHeight;

  /// Active scaling policy for images (and PDF page renders).
  final ImageQualityMode qualityMode;

  /// True when the content-aware analyzer classified the image as containing dense/small text or UI.
  final bool detectedTextHeavy;

  /// For PDFs: true when pages are rendered and sent as images instead of extracted text.
  final bool pdfAsImages;
  final int? pdfPageCount;
  final bool pdfScannedHint;

  /// Encoded image payload(s): 1 for normal images, N for tiled ultra-tall screenshots or rendered PDF pages.
  final List<AttachmentImagePart> imageParts;

  bool get sendsImages => kind == AttachmentKind.image || (kind == AttachmentKind.pdf && pdfAsImages);

  /// Human-readable short summary of the effective resolution mode for UI chips.
  String get modeBadge {
    if (kind == AttachmentKind.pdf) {
      return pdfAsImages ? 'Images' : 'Text';
    }
    if (kind != AttachmentKind.image) return formatLabel;
    if (qualityMode == ImageQualityMode.auto) {
      return detectedTextHeavy ? 'Auto · Text' : 'Auto · Photo';
    }
    return qualityMode.label;
  }

  /// Formatted text block injected for text/office/PDF-text attachments. [images]: images are sent; otherwise a PDF
  /// sent as page images falls back to its text.
  String? formattedTextBlock({bool images = true}) {
    if (kind == AttachmentKind.image || (images && sendsImages)) return null;
    final body = extractedText;
    if (body == null || body.isEmpty) return null;
    final fmt = formatLabel.isEmpty ? '' : ' format="${formatLabel.toLowerCase()}"';
    return '<file name="$name"$fmt>\n$body\n</file>';
  }

  ChatAttachment copyWith({
    String? name,
    int? estimatedTokens,
    String? extractedText,
    bool? truncated,
    ImageQualityMode? qualityMode,
    bool? detectedTextHeavy,
    bool? pdfAsImages,
    int? pdfPageCount,
    bool? pdfScannedHint,
    List<AttachmentImagePart>? imageParts,
  }) => ChatAttachment(
    id: id,
    name: name ?? this.name,
    kind: kind,
    mimeType: mimeType,
    sizeBytes: sizeBytes,
    formatLabel: formatLabel,
    estimatedTokens: estimatedTokens ?? this.estimatedTokens,
    extractedText: extractedText ?? this.extractedText,
    truncated: truncated ?? this.truncated,
    sourcePath: sourcePath,
    originalWidth: originalWidth,
    originalHeight: originalHeight,
    qualityMode: qualityMode ?? this.qualityMode,
    detectedTextHeavy: detectedTextHeavy ?? this.detectedTextHeavy,
    pdfAsImages: pdfAsImages ?? this.pdfAsImages,
    pdfPageCount: pdfPageCount ?? this.pdfPageCount,
    pdfScannedHint: pdfScannedHint ?? this.pdfScannedHint,
    imageParts: imageParts ?? this.imageParts,
  );

  Map<String, Object?> toJson({bool includeBase64 = false}) => {
    'id': id,
    'name': name,
    'kind': kind.name,
    'mimeType': mimeType,
    'sizeBytes': sizeBytes,
    if (formatLabel.isNotEmpty) 'formatLabel': formatLabel,
    'estimatedTokens': estimatedTokens,
    if (extractedText != null) 'extractedText': extractedText,
    if (truncated) 'truncated': true,
    if (originalWidth != null) 'originalWidth': originalWidth,
    if (originalHeight != null) 'originalHeight': originalHeight,
    if (qualityMode != ImageQualityMode.auto) 'qualityMode': qualityMode.name,
    if (detectedTextHeavy) 'detectedTextHeavy': true,
    if (pdfAsImages) 'pdfAsImages': true,
    if (pdfPageCount != null) 'pdfPageCount': pdfPageCount,
    if (pdfScannedHint) 'pdfScannedHint': true,
    if (imageParts.isNotEmpty)
      'imageParts': [for (final p in imageParts) p.toJson(includeBase64: includeBase64)],
  };

  factory ChatAttachment.fromJson(Map<String, Object?> json) => ChatAttachment(
    id: json['id'] as String? ?? '',
    name: json['name'] as String? ?? 'attachment',
    kind: AttachmentKind.values.byName(json['kind'] as String? ?? 'text'),
    mimeType: json['mimeType'] as String? ?? 'application/octet-stream',
    sizeBytes: (json['sizeBytes'] as num?)?.toInt() ?? 0,
    formatLabel: json['formatLabel'] as String? ?? '',
    estimatedTokens: (json['estimatedTokens'] as num?)?.toInt() ?? 0,
    extractedText: json['extractedText'] as String?,
    truncated: json['truncated'] as bool? ?? false,
    originalWidth: (json['originalWidth'] as num?)?.toInt(),
    originalHeight: (json['originalHeight'] as num?)?.toInt(),
    qualityMode: json['qualityMode'] is String
        ? ImageQualityMode.values.byName(json['qualityMode']! as String)
        : ImageQualityMode.auto,
    detectedTextHeavy: json['detectedTextHeavy'] as bool? ?? false,
    pdfAsImages: json['pdfAsImages'] as bool? ?? false,
    pdfPageCount: (json['pdfPageCount'] as num?)?.toInt(),
    pdfScannedHint: json['pdfScannedHint'] as bool? ?? false,
    imageParts: [
      for (final raw in json['imageParts'] as List? ?? const [])
        if (raw is Map) AttachmentImagePart.fromJson(raw.cast<String, Object?>()),
    ],
  );
}

/// Converts a message's [text] and [attachments] into the OpenAI `/v1/chat/completions` `content` field:
/// a plain [String] when there are no attachments, or an OpenAI multipart content array otherwise.
Object buildOpenAiMessageContent(
  String text,
  List<ChatAttachment> attachments, {
  Directory? dataDir,
  bool includeImages = true,
}) {
  if (attachments.isEmpty) return text;
  final parts = <Map<String, Object?>>[];
  for (final a in attachments) {
    if (includeImages && a.sendsImages) {
      if (a.kind == AttachmentKind.pdf && a.imageParts.isNotEmpty) {
        parts.add({
          'type': 'text',
          'text': '[Attached PDF "${a.name}" rendered as ${a.imageParts.length} page image(s)]',
        });
      } else if (a.imageParts.length > 1) {
        parts.add({
          'type': 'text',
          'text': '[Attached tall image "${a.name}" split into ${a.imageParts.length} overlapping slices top-to-bottom]',
        });
      }
      for (final img in a.imageParts) {
        final uri = img.toDataUri(dataDir);
        if (uri == null) continue;
        parts.add({
          'type': 'image_url',
          'image_url': {
            'url': uri,
            'detail': img.detail,
            if (img.maxTokens != null && img.maxTokens! > 0) 'max_tokens': img.maxTokens,
          },
        });
      }
    } else {
      final block = a.formattedTextBlock(images: includeImages);
      if (block != null) {
        parts.add({'type': 'text', 'text': block});
      }
    }
  }
  if (text.isNotEmpty) {
    parts.add({'type': 'text', 'text': text});
  }
  if (parts.isEmpty) return text;
  return parts;
}

/// Persists in-memory [AttachmentImagePart.base64Data] payloads to `<dataDir>/attachments/` and returns updated
/// attachments referencing their relative `storagePath` (leaving SQLite and chat JSON files compact).
List<ChatAttachment> persistAttachmentImages(List<ChatAttachment> attachments, Directory dataDir) {
  if (attachments.isEmpty) return attachments;
  final dir = Directory('${dataDir.path}${Platform.pathSeparator}attachments');
  var created = false;
  return [
    for (final a in attachments)
      if (a.imageParts.isEmpty)
        a
      else
        a.copyWith(
          imageParts: [
            for (var i = 0; i < a.imageParts.length; i++)
              () {
                final part = a.imageParts[i];
                if (part.storagePath != null && part.storagePath!.isNotEmpty) return part;
                final b64 = part.base64Data;
                if (b64 == null || b64.isEmpty) return part;
                if (!created) {
                  dir.createSync(recursive: true);
                  created = true;
                }
                final ext = part.mimeType == 'image/jpeg' ? 'jpg' : 'png';
                final fileName = '${a.id}_$i.$ext';
                File('${dir.path}${Platform.pathSeparator}$fileName').writeAsBytesSync(base64Decode(b64), flush: true);
                return AttachmentImagePart(
                  mimeType: part.mimeType,
                  width: part.width,
                  height: part.height,
                  estimatedTokens: part.estimatedTokens,
                  storagePath: 'attachments/$fileName',
                  detail: part.detail,
                  maxTokens: part.maxTokens,
                );
              }(),
          ],
        ),
  ];
}
