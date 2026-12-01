import 'dart:typed_data';

import 'package:file_selector/file_selector.dart';

import '../data/attachments.dart';

/// Classification of an uploaded/dropped/pasted file before processing.
enum SupportedFileCategory {
  image,
  pdf,
  officeDocx,
  officeXlsx,
  officePptx,
  officeOdf,
  ebookEpub,
  richTextRtf,
  plainText,
  unsupportedBinary,
}

/// Supported extensions and file-type heuristics for Run My AI attachments.
class SupportedFormats {
  static const imageExtensions = {
    'png', 'jpg', 'jpeg', 'webp', 'gif', 'bmp', 'tif', 'tiff', 'heic', 'heif', 'svg',
  };

  static const pdfExtensions = {'pdf'};

  static const officeDocxExtensions = {'docx'};
  static const officeXlsxExtensions = {'xlsx'};
  static const officePptxExtensions = {'pptx'};
  static const officeOdfExtensions = {'odt', 'ods', 'odp'};
  static const epubExtensions = {'epub'};
  static const rtfExtensions = {'rtf'};

  static const textAndCodeExtensions = {
    // Plain text & docs
    'txt', 'md', 'markdown', 'rst', 'adoc', 'org', 'tex', 'bib', 'log', 'diff', 'patch',
    // Structured data & config
    'csv', 'tsv', 'json', 'jsonl', 'ndjson', 'yaml', 'yml', 'toml', 'xml', 'ini', 'cfg', 'conf', 'env',
    'properties', 'plist', 'graphql', 'gql', 'proto', 'sql',
    // Web
    'html', 'htm', 'css', 'scss', 'sass', 'less', 'js', 'mjs', 'cjs', 'ts', 'mts', 'cts', 'jsx', 'tsx',
    'vue', 'svelte', 'astro',
    // Systems & backend
    'py', 'pyi', 'dart', 'c', 'h', 'cpp', 'cc', 'cxx', 'hpp', 'hh', 'hxx', 'cu', 'cuh',
    'rs', 'go', 'java', 'kt', 'kts', 'cs', 'fs', 'swift', 'm', 'mm', 'rb', 'php', 'pl', 'lua',
    'scala', 'hs', 'ex', 'exs', 'erl', 'clj', 'zig', 'nim', 'v', 'r', 'jl', 'jlx', 'ml', 'mli',
    // Shell & build
    'sh', 'bash', 'zsh', 'fish', 'ps1', 'psm1', 'bat', 'cmd', 'cmake', 'mk', 'gradle', 'dockerfile',
    'gitignore', 'gitattributes', 'editorconfig', 'lock',
  };

  static const knownTextFilenames = {
    'makefile', 'dockerfile', 'cmakelists.txt', 'readme', 'license', 'changelog', 'procfile', 'gemfile', 'rakefile',
  };

  static const blockedBinaryExtensions = {
    'exe', 'dll', 'so', 'dylib', 'bin', 'o', 'obj', 'a', 'lib', 'pdb', 'class', 'jar', 'pyc', 'pyo',
    'msi', 'msix', 'dmg', 'pkg', 'deb', 'rpm', 'appimage', 'iso', 'img',
    'gguf', 'safetensors', 'pt', 'pth', 'onnx', 'ckpt', 'parquet', 'arrow', 'db', 'sqlite', 'sqlite3',
    'zip', 'tar', 'gz', 'bz2', 'xz', '7z', 'rar', 'zst',
    'mp3', 'wav', 'flac', 'ogg', 'm4a', 'aac', 'mp4', 'mkv', 'mov', 'avi', 'webm',
    'doc', 'xls', 'ppt', 'pages', 'numbers', 'key',
  };

  /// Native file-picker filter groups for `file_selector`; [images]: the model can be sent images (else they are not
  /// offered).
  static List<XTypeGroup> pickerTypeGroups({bool images = true}) => [
    XTypeGroup(
      label: 'All supported files',
      extensions: [
        if (images) ...imageExtensions,
        ...pdfExtensions,
        ...officeDocxExtensions,
        ...officeXlsxExtensions,
        ...officePptxExtensions,
        ...officeOdfExtensions,
        ...epubExtensions,
        ...rtfExtensions,
        ...textAndCodeExtensions,
      ],
    ),
    if (images) XTypeGroup(label: 'Images', extensions: [...imageExtensions]),
    const XTypeGroup(label: 'Documents (PDF, Office)', extensions: ['pdf', 'docx', 'xlsx', 'pptx', 'odt', 'ods', 'odp', 'rtf', 'epub']),
    XTypeGroup(label: 'Text & Code', extensions: [...textAndCodeExtensions]),
  ];

  static String extensionOf(String filename) {
    final slash = filename.lastIndexOf(RegExp(r'[/\\]'));
    final base = slash >= 0 ? filename.substring(slash + 1) : filename;
    final dot = base.lastIndexOf('.');
    if (dot <= 0 || dot == base.length - 1) return '';
    return base.substring(dot + 1).toLowerCase();
  }

  static String baseNameOf(String path) {
    final slash = path.lastIndexOf(RegExp(r'[/\\]'));
    return slash >= 0 ? path.substring(slash + 1) : path;
  }

  static SupportedFileCategory classify(String filename, {Uint8List? headerBytes}) {
    final ext = extensionOf(filename);
    if (imageExtensions.contains(ext)) return SupportedFileCategory.image;
    if (pdfExtensions.contains(ext)) return SupportedFileCategory.pdf;
    if (officeDocxExtensions.contains(ext)) return SupportedFileCategory.officeDocx;
    if (officeXlsxExtensions.contains(ext)) return SupportedFileCategory.officeXlsx;
    if (officePptxExtensions.contains(ext)) return SupportedFileCategory.officePptx;
    if (officeOdfExtensions.contains(ext)) return SupportedFileCategory.officeOdf;
    if (epubExtensions.contains(ext)) return SupportedFileCategory.ebookEpub;
    if (rtfExtensions.contains(ext)) return SupportedFileCategory.richTextRtf;
    if (blockedBinaryExtensions.contains(ext)) return SupportedFileCategory.unsupportedBinary;
    if (textAndCodeExtensions.contains(ext)) return SupportedFileCategory.plainText;

    final base = baseNameOf(filename).toLowerCase();
    if (knownTextFilenames.contains(base)) return SupportedFileCategory.plainText;

    // Magic-byte sniffing for extensionless or renamed files.
    if (headerBytes != null && headerBytes.length >= 4) {
      if (_isImageMagic(headerBytes)) return SupportedFileCategory.image;
      if (_isPdfMagic(headerBytes)) return SupportedFileCategory.pdf;
      return isLikelyTextBytes(headerBytes)
          ? SupportedFileCategory.plainText
          : SupportedFileCategory.unsupportedBinary;
    }

    return ext.isEmpty ? SupportedFileCategory.plainText : SupportedFileCategory.unsupportedBinary;
  }

  static AttachmentKind kindFor(SupportedFileCategory category) => switch (category) {
    SupportedFileCategory.image => AttachmentKind.image,
    SupportedFileCategory.pdf => AttachmentKind.pdf,
    _ => AttachmentKind.text,
  };

  static String mimeTypeFor(String filename, SupportedFileCategory category) {
    final ext = extensionOf(filename);
    return switch (category) {
      SupportedFileCategory.image => switch (ext) {
        'jpg' || 'jpeg' => 'image/jpeg',
        'webp' => 'image/webp',
        'gif' => 'image/gif',
        'bmp' => 'image/bmp',
        'tif' || 'tiff' => 'image/tiff',
        'heic' => 'image/heic',
        'heif' => 'image/heif',
        'svg' => 'image/svg+xml',
        _ => 'image/png',
      },
      SupportedFileCategory.pdf => 'application/pdf',
      SupportedFileCategory.officeDocx => 'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
      SupportedFileCategory.officeXlsx => 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
      SupportedFileCategory.officePptx => 'application/vnd.openxmlformats-officedocument.presentationml.presentation',
      SupportedFileCategory.officeOdf => 'application/vnd.oasis.opendocument.text',
      SupportedFileCategory.ebookEpub => 'application/epub+zip',
      SupportedFileCategory.richTextRtf => 'application/rtf',
      _ => ext == 'json'
          ? 'application/json'
          : ext == 'csv'
          ? 'text/csv'
          : ext == 'md' || ext == 'markdown'
          ? 'text/markdown'
          : 'text/plain',
    };
  }

  static String formatLabelFor(String filename, SupportedFileCategory category) {
    final ext = extensionOf(filename);
    if (ext.isNotEmpty) return ext.toUpperCase();
    return switch (category) {
      SupportedFileCategory.image => 'IMG',
      SupportedFileCategory.pdf => 'PDF',
      SupportedFileCategory.officeDocx => 'DOCX',
      SupportedFileCategory.officeXlsx => 'XLSX',
      SupportedFileCategory.officePptx => 'PPTX',
      SupportedFileCategory.officeOdf => 'ODF',
      SupportedFileCategory.ebookEpub => 'EPUB',
      SupportedFileCategory.richTextRtf => 'RTF',
      SupportedFileCategory.plainText => 'TXT',
      SupportedFileCategory.unsupportedBinary => 'BIN',
    };
  }

  /// Heuristic matching `tokenwing/tools/ui`'s binary detector: checks the first 10 KiB for null bytes or
  /// excessive non-whitespace control characters.
  static bool isLikelyTextBytes(Uint8List bytes) {
    if (bytes.isEmpty) return true;
    final len = bytes.length < 10240 ? bytes.length : 10240;
    var nulls = 0;
    var suspicious = 0;
    for (var i = 0; i < len; i++) {
      final b = bytes[i];
      if (b == 0) {
        nulls++;
        if (nulls > 2) return false;
      } else if (b < 32 && b != 9 && b != 10 && b != 13 && b != 12) {
        suspicious++;
      }
    }
    return suspicious / len <= 0.15;
  }

  static bool _isPdfMagic(Uint8List b) =>
      b.length >= 4 && b[0] == 0x25 && b[1] == 0x50 && b[2] == 0x44 && b[3] == 0x46; // %PDF

  static bool _isImageMagic(Uint8List b) {
    if (b.length < 4) return false;
    // PNG
    if (b[0] == 0x89 && b[1] == 0x50 && b[2] == 0x4E && b[3] == 0x47) return true;
    // JPEG
    if (b[0] == 0xFF && b[1] == 0xD8 && b[2] == 0xFF) return true;
    // GIF
    if (b[0] == 0x47 && b[1] == 0x49 && b[2] == 0x46 && b[3] == 0x38) return true;
    // BMP
    if (b[0] == 0x42 && b[1] == 0x4D) return true;
    // WEBP (RIFF....WEBP)
    if (b.length >= 12 &&
        b[0] == 0x52 && b[1] == 0x49 && b[2] == 0x46 && b[3] == 0x46 &&
        b[8] == 0x57 && b[9] == 0x45 && b[10] == 0x42 && b[11] == 0x50) {
      return true;
    }
    return false;
  }
}
