import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// What kind of attachment is carried with a user message.
enum AttachmentKind { image, text, pdf }

/// How an attached image is scaled before it is sent to a vision model.
///
/// - [auto]: picks [highText] for screenshots, documents, receipts, PDF page renders, and high-edge/text-heavy
///   images, and a compact budget (~0.8 MP) for natural photos to save context.
/// - [highText]: preserves small text sharpness (up to 3,600 tokens, lossless PNG, and tiles ultra-tall images).
/// - [maximum]: the model's own maximum vision tokens (still bounded by the chat's room).
/// - [compact]: downscales aggressively (~512 vision tokens, OpenAI `detail: "low"`) to save context.
enum ImageQualityMode {
  auto,
  highText,
  maximum,
  compact;

  String get label => switch (this) {
    ImageQualityMode.auto => 'Auto',
    ImageQualityMode.highText => 'High Text',
    ImageQualityMode.maximum => 'Maximum',
    ImageQualityMode.compact => 'Compact',
  };

  ImageQualityMode get next => switch (this) {
    ImageQualityMode.auto => ImageQualityMode.highText,
    ImageQualityMode.highText => ImageQualityMode.maximum,
    ImageQualityMode.maximum => ImageQualityMode.compact,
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
    this.data,
    this.detail = 'auto',
    this.maxTokens,
  });

  final String mimeType;
  final int width;
  final int height;
  final int estimatedTokens;

  /// Where the image is kept once the message is sent: `<chat id>/<file>` in the attachments folder (in the chats
  /// folder, so it moves with the chats); null while it is only in memory ([data]).
  final String? storagePath;

  /// The encoded image while it is not saved yet (a draft).
  final Uint8List? data;

  /// OpenAI `image_url.detail`: `"low"`, `"high"`, or `"auto"`.
  final String detail;

  /// Optional explicit per-image token cap for TokenWing's `image_url.max_tokens`.
  final int? maxTokens;

  /// The encoded image: [data], or read from [dir] + [storagePath]; null if missing. Reads the disk: not for the
  /// screen's thread.
  Uint8List? loadBytes(Directory? dir) {
    if (data != null) return data;
    final file = resolveFile(dir);
    if (file != null && file.existsSync()) return file.readAsBytesSync();
    return null;
  }

  /// [storagePath] in [dir]; null when there is none, or it could lead outside [dir].
  File? resolveFile(Directory? dir) {
    final p = storagePath;
    return p == null || dir == null ? null : attachmentFile(dir, p);
  }

  /// Returns a `data:<mime>;base64,...` URI for OpenAI `/v1/chat/completions`; null if image data is missing.
  String? toDataUri(Directory? dir) {
    final bytes = loadBytes(dir);
    if (bytes == null || bytes.isEmpty) return null;
    return 'data:$mimeType;base64,${base64Encode(bytes)}';
  }

  AttachmentImagePart saved(String path) => AttachmentImagePart(
    mimeType: mimeType,
    width: width,
    height: height,
    estimatedTokens: estimatedTokens,
    storagePath: path,
    detail: detail,
    maxTokens: maxTokens,
  );

  Map<String, Object?> toJson() => {
    'mimeType': mimeType,
    'width': width,
    'height': height,
    'estimatedTokens': estimatedTokens,
    if (storagePath != null) 'storagePath': storagePath,
    'detail': detail,
    if (maxTokens != null) 'maxTokens': maxTokens,
  };

  factory AttachmentImagePart.fromJson(Map<String, Object?> json) => AttachmentImagePart(
    mimeType: json['mimeType'] as String? ?? 'image/png',
    width: (json['width'] as num?)?.toInt() ?? 0,
    height: (json['height'] as num?)?.toInt() ?? 0,
    estimatedTokens: (json['estimatedTokens'] as num?)?.toInt() ?? 0,
    storagePath: json['storagePath'] as String?,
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

  /// Original local file path when available: re-processing on a quality or PDF mode toggle before send; the preview
  /// draws a PDF's pages from it and opens the file in its own program (kept with the sent message for that). The model
  /// is told it, so its tools can work on the file itself.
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
  /// sent as page images falls back to its text. [path]: with where the file is.
  String? formattedTextBlock({bool images = true, bool path = true}) {
    if (kind == AttachmentKind.image || (images && sendsImages)) return null;
    final body = extractedText;
    if (body == null || body.isEmpty) return null;
    final fmt = formatLabel.isEmpty ? '' : ' format="${formatLabel.toLowerCase()}"';
    final at = path && sourcePath != null ? ' path="$sourcePath"' : '';
    return '<file name="$name"$fmt$at>\n$body\n</file>';
  }

  /// What the line in front of the attachment's images says, without where its file is.
  String get _imagesLine => kind == AttachmentKind.pdf && imageParts.isNotEmpty
      ? '[Attached PDF "$name" rendered as ${imageParts.length} page image(s)'
      : imageParts.length > 1
      ? '[Attached tall image "$name" split into ${imageParts.length} overlapping slices top-to-bottom'
      : '[Attached image "$name"';

  static const _itsFile = '; its file: ';

  /// The line in front of the attachment's images: what they are, and where the file is ([sourcePath]; for a pasted
  /// image the copy the app keeps in [dataDir]). Null for one image with no file.
  String? imagesLine([Directory? dataDir]) {
    final path = sourcePath ?? (imageParts.length == 1 ? imageParts.single.resolveFile(dataDir)?.path : null);
    if (path != null) return '$_imagesLine$_itsFile$path]';
    return kind == AttachmentKind.pdf && imageParts.isNotEmpty || imageParts.length > 1 ? '$_imagesLine]' : null;
  }

  /// Whether [text], a text part of a sent message, came from this attachment and not from the user. Messages sent
  /// before the model was told where files are carry no path.
  bool contributed(String text) => sendsImages
      ? text == '$_imagesLine]' || (text.startsWith('$_imagesLine$_itsFile') && text.endsWith(']'))
      : text == formattedTextBlock() || text == formattedTextBlock(path: false);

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

  Map<String, Object?> toJson() => {
    'id': id,
    'name': name,
    'kind': kind.name,
    'mimeType': mimeType,
    'sizeBytes': sizeBytes,
    if (formatLabel.isNotEmpty) 'formatLabel': formatLabel,
    'estimatedTokens': estimatedTokens,
    if (extractedText != null) 'extractedText': extractedText,
    if (truncated) 'truncated': true,
    if (sourcePath != null) 'sourcePath': sourcePath,
    if (originalWidth != null) 'originalWidth': originalWidth,
    if (originalHeight != null) 'originalHeight': originalHeight,
    if (qualityMode != ImageQualityMode.auto) 'qualityMode': qualityMode.name,
    if (detectedTextHeavy) 'detectedTextHeavy': true,
    if (pdfAsImages) 'pdfAsImages': true,
    if (pdfPageCount != null) 'pdfPageCount': pdfPageCount,
    if (pdfScannedHint) 'pdfScannedHint': true,
    if (imageParts.isNotEmpty)
      'imageParts': [for (final p in imageParts) p.toJson()],
  };

  factory ChatAttachment.fromJson(Map<String, Object?> json) => ChatAttachment(
    id: json['id'] as String? ?? '',
    name: json['name'] as String? ?? 'attachment',
    // (A value this version does not know, from a newer or a hand-edited chat file, reads as the default.)
    kind: AttachmentKind.values.asNameMap()[json['kind']] ?? AttachmentKind.text,
    mimeType: json['mimeType'] as String? ?? 'application/octet-stream',
    sizeBytes: (json['sizeBytes'] as num?)?.toInt() ?? 0,
    formatLabel: json['formatLabel'] as String? ?? '',
    estimatedTokens: (json['estimatedTokens'] as num?)?.toInt() ?? 0,
    extractedText: json['extractedText'] as String?,
    truncated: json['truncated'] as bool? ?? false,
    sourcePath: json['sourcePath'] as String?,
    originalWidth: (json['originalWidth'] as num?)?.toInt(),
    originalHeight: (json['originalHeight'] as num?)?.toInt(),
    qualityMode: ImageQualityMode.values.asNameMap()[json['qualityMode']] ?? ImageQualityMode.auto,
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
      if (a.imagesLine(dataDir) case final line?) parts.add({'type': 'text', 'text': line});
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

/// The folder attached images are kept in, inside the chats folder [chats].
Directory attachmentsDirIn(String chats) => Directory('$chats${Platform.pathSeparator}attachments');

/// The file a stored image [path] (`/`-separated, as chats save it) names inside [dir]; null for a path that could lead
/// outside it (absolute, `..`, a drive, a backslash), so a chat file can never make the app read any other file.
File? attachmentFile(Directory dir, String path) {
  final parts = path.split('/');
  if (path.contains('\\') || path.contains(':') || parts.any((p) => p.isEmpty || p == '.' || p == '..')) return null;
  return File([dir.path, ...parts].join(Platform.pathSeparator));
}

/// The stored image paths that attachments saved as JSON (decoded) refer to.
Iterable<String> storagePathsIn(Object? json) sync* {
  if (json is Map) {
    if (json['storagePath'] case final String path) yield path;
    for (final value in json.values) {
      yield* storagePathsIn(value);
    }
  } else if (json is List) {
    for (final value in json) {
      yield* storagePathsIn(value);
    }
  }
}

/// Writes the images of [attachments] that are only in memory into chat [chatId]'s folder in [dir] (one file each, named
/// after the attachment) and returns the attachments referring to their files.
Future<List<ChatAttachment>> saveAttachmentImages(List<ChatAttachment> attachments, Directory dir, String chatId) async {
  final folder = Directory('${dir.path}${Platform.pathSeparator}$chatId');
  final out = <ChatAttachment>[];
  for (final a in attachments) {
    final parts = <AttachmentImagePart>[];
    for (var i = 0; i < a.imageParts.length; i++) {
      final part = a.imageParts[i];
      final data = part.data;
      if (data == null) {
        parts.add(part);
        continue;
      }
      final name = '${a.id}_$i.${part.mimeType == 'image/jpeg' ? 'jpg' : 'png'}';
      await folder.create(recursive: true);
      await File('${folder.path}${Platform.pathSeparator}$name').writeAsBytes(data, flush: true);
      parts.add(part.saved('$chatId/$name'));
    }
    out.add(a.imageParts.isEmpty ? a : a.copyWith(imageParts: parts));
  }
  return out;
}
