import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_svg/flutter_svg.dart';

import '../data/attachments.dart';
import 'run_tool.dart';

/// Result of analyzing an image for dense/small text vs natural photographic content.
class ImageTextAnalysis {
  const ImageTextAnalysis({
    required this.isTextHeavy,
    required this.edgeDensity,
    required this.flatBackgroundRatio,
    required this.aspectRatio,
  });

  final bool isTextHeavy;
  final double edgeDensity;
  final double flatBackgroundRatio;
  final double aspectRatio;
}

/// One target crop + resize rectangle produced by [computeSmartImagePlan].
class PlannedImageSlice {
  const PlannedImageSlice({
    required this.srcX,
    required this.srcY,
    required this.srcWidth,
    required this.srcHeight,
    required this.dstWidth,
    required this.dstHeight,
    required this.estimatedTokens,
    required this.detail,
    this.maxTokens,
  });

  final int srcX;
  final int srcY;
  final int srcWidth;
  final int srcHeight;
  final int dstWidth;
  final int dstHeight;
  final int estimatedTokens;
  final String detail;
  final int? maxTokens;
}

/// Scaling & tiling plan for one source image.
class SmartImagePlan {
  const SmartImagePlan({
    required this.slices,
    required this.effectiveHighText,
    required this.totalEstimatedTokens,
  });

  final List<PlannedImageSlice> slices;
  final bool effectiveHighText;
  final int totalEstimatedTokens;
}

/// Content-aware image preprocessor tailored for Qwen-VL / dynamic-resolution vision encoders:
///
/// 1. Preserves sharp legibility for screenshots, receipts, code, tables, and tiny-text documents (high pixel
///    budget, lossless PNG, and overlapping tiles for ultra-tall/wide captures).
/// 2. Saves context tokens on general camera photos by downscaling to a compact Qwen patch-aligned resolution.
/// 3. Bakes EXIF orientation automatically via Skia (`dart:ui`) and normalizes WebP/GIF/BMP/HEIC/TIFF/SVG to PNG.
class SmartImageProcessor {
  /// Default Qwen3-VL / Qwen3.5 / Qwen3.8 patch alignment (`patch_size=16 * spatial_merge=2 = 32 px`).
  static const defaultPatchAlign = 32;

  /// Default Qwen-VL model ceiling when `/props` has not reported `vision_image_max_tokens`.
  static const defaultModelMaxTokens = 4096;

  /// Vision token budgets per tier.
  static const compactMaxTokens = 512;
  static const autoPhotoMaxTokens = 768;
  static const highTextMaxTokens = 3600;

  /// Long-axis threshold & overlap for slicing ultra-tall/wide scrolling captures (e.g. chat logs, webpages, receipts).
  static const tileTriggerLongEdge = 3200;
  static const tileTriggerAspectRatio = 2.4;
  static const tileOverlapFraction = 0.10;
  static const maxTiles = 6;

  /// Cheap (<5 ms) pixel-level classifier distinguishing text-heavy screenshots/docs/UI from natural photos.
  ///
  /// Uses three complementary signals:
  /// - Extreme aspect ratio (`>= 2.2:1`, typical of receipts, scrolling chats, terminals, banners).
  /// - Flat/bimodal luminance dominance (top 2 of 32 luminance buckets hold a large share of pixels — signature
  ///   of solid backgrounds behind dark/light text).
  /// - Crisp high-contrast local jumps (`|ΔL| >= 42`) adjacent to flat runs (glyph strokes on uniform surfaces).
  static ImageTextAnalysis analyzeRgba({
    required Uint8List rgba,
    required int width,
    required int height,
    bool losslessSourceHint = false,
    bool forceDocumentHint = false,
  }) {
    if (width <= 0 || height <= 0 || rgba.length < width * height * 4) {
      return const ImageTextAnalysis(
        isTextHeavy: false,
        edgeDensity: 0,
        flatBackgroundRatio: 0,
        aspectRatio: 1,
      );
    }
    final aspect = max(width, height) / max(1, min(width, height));
    if (forceDocumentHint) {
      return ImageTextAnalysis(
        isTextHeavy: true,
        edgeDensity: 1,
        flatBackgroundRatio: 1,
        aspectRatio: aspect,
      );
    }

    // Stride to sample up to ~256x256 pixels across the whole image.
    final stepX = max(1, width ~/ 256);
    final stepY = max(1, height ~/ 256);
    final hist = Int32List(32);
    var total = 0;
    var sharpEdges = 0;
    var flatNeighbors = 0;

    int lumaAt(int x, int y) {
      final i = (y * width + x) * 4;
      // Fast integer Rec.601 luminance (0..255).
      return (rgba[i] * 77 + rgba[i + 1] * 150 + rgba[i + 2] * 29) >> 8;
    }

    for (var y = 0; y < height; y += stepY) {
      var prevL = lumaAt(0, y);
      for (var x = 0; x < width; x += stepX) {
        final l = lumaAt(x, y);
        hist[l >> 3]++;
        total++;
        if (x > 0) {
          final dx = (l - prevL).abs();
          if (dx >= 42) {
            sharpEdges++;
          } else if (dx <= 2) {
            flatNeighbors++;
          }
        }
        if (y >= stepY) {
          final dy = (l - lumaAt(x, y - stepY)).abs();
          if (dy >= 42) {
            sharpEdges++;
          } else if (dy <= 2) {
            flatNeighbors++;
          }
        }
        prevL = l;
      }
    }

    var top1 = 0;
    var top2 = 0;
    for (final c in hist) {
      if (c > top1) {
        top2 = top1;
        top1 = c;
      } else if (c > top2) {
        top2 = c;
      }
    }
    final flatRatio = total > 0 ? (top1 + top2) / total : 0.0;
    final edgeDensity = total > 0 ? sharpEdges / (total * 2.0) : 0.0;
    final neighborFlatRatio = total > 0 ? flatNeighbors / (total * 2.0) : 0.0;

    // Text/UI/document heuristics:
    // 1. Solid/bimodal background + noticeable crisp edges (screenshots, IDE, slides, scanned docs)
    // 2. Very flat uniform surface with crisp strokes (diagrams, receipts, whiteboards)
    // 3. Extreme aspect ratio with any text/UI contrast
    // 4. Lossless PNG with strong flat-background dominance (common desktop capture)
    final bool isTextHeavy =
        (flatRatio >= 0.42 && edgeDensity >= 0.012) ||
        (neighborFlatRatio >= 0.52 && edgeDensity >= 0.015) ||
        (aspect >= 2.2 && (flatRatio >= 0.28 || edgeDensity >= 0.015)) ||
        (losslessSourceHint && flatRatio >= 0.36 && neighborFlatRatio >= 0.45 && edgeDensity >= 0.006);

    return ImageTextAnalysis(
      isTextHeavy: isTextHeavy,
      edgeDensity: edgeDensity,
      flatBackgroundRatio: flatRatio,
      aspectRatio: aspect,
    );
  }

  /// Pure-Dart Qwen-aligned dimension + optional tiling planner (zero platform dependencies, fully unit-tested).
  ///
  /// [maxTotalTokens], when given, caps the combined vision tokens across all slices of this image (including tiled
  /// ultra-tall captures) so the attachment stays inside the active context & VRAM budget.
  static SmartImagePlan computeSmartImagePlan({
    required int width,
    required int height,
    required ImageQualityMode mode,
    required bool detectedTextHeavy,
    int patchAlign = defaultPatchAlign,
    int modelMaxTokens = defaultModelMaxTokens,
    int maxTiles = SmartImageProcessor.maxTiles,
    int? maxTotalTokens,
  }) {
    final align = patchAlign > 0 ? patchAlign : defaultPatchAlign;
    final capModel = modelMaxTokens > 0 ? modelMaxTokens : defaultModelMaxTokens;
    final totalBudget = maxTotalTokens != null && maxTotalTokens > 0 ? maxTotalTokens : null;
    final singleCap = totalBudget != null ? min(capModel, totalBudget) : capModel;
    final effectiveHighText = switch (mode) {
      ImageQualityMode.highText => true,
      ImageQualityMode.maximum => true,
      ImageQualityMode.compact => false,
      ImageQualityMode.auto => detectedTextHeavy,
    };

    final targetMaxTokens = switch (mode) {
      ImageQualityMode.compact => min(compactMaxTokens, singleCap),
      ImageQualityMode.highText => min(highTextMaxTokens, singleCap),
      // Maximum: the model's own ceiling (already bounded by the room via singleCap).
      ImageQualityMode.maximum => singleCap,
      ImageQualityMode.auto => effectiveHighText ? min(highTextMaxTokens, singleCap) : min(autoPhotoMaxTokens, singleCap),
    };

    final detail = switch (mode) {
      ImageQualityMode.compact => 'low',
      ImageQualityMode.highText => 'high',
      ImageQualityMode.maximum => 'high',
      ImageQualityMode.auto => effectiveHighText ? 'high' : 'auto',
    };

    final longEdge = max(width, height);
    final shortEdge = max(1, min(width, height));
    final aspect = longEdge / shortEdge;
    final tileLimit = totalBudget != null ? min(maxTiles, max(1, totalBudget ~/ 256)) : max(1, maxTiles);

    // Ultra-tall or ultra-wide text-heavy captures: slice into overlapping tiles instead of crushing tiny fonts.
    if (effectiveHighText && tileLimit > 1 && longEdge >= tileTriggerLongEdge && aspect >= tileTriggerAspectRatio) {
      final vertical = height >= width;
      final crossSpan = vertical ? width : height;
      // Keep each tile well within high-text sharpness (~1536..1792 px long side).
      final sliceSpan = max(align * 16, min(1792, (crossSpan * 1.45).round()));
      final overlap = max(align * 2, (sliceSpan * tileOverlapFraction).round());
      final step = max(align * 8, sliceSpan - overlap);

      final rects = <(int sx, int sy, int sw, int sh)>[];
      var pos = 0;
      while (pos < longEdge && rects.length < tileLimit) {
        final remaining = longEdge - pos;
        final isLast = rects.length == tileLimit - 1 || remaining <= sliceSpan;
        final span = isLast ? remaining : sliceSpan;
        final sx = vertical ? 0 : pos;
        final sy = vertical ? pos : 0;
        final sw = vertical ? width : span;
        final sh = vertical ? span : height;
        rects.add((sx, sy, sw, sh));
        if (isLast) break;
        pos += step;
      }

      // Per-tile budget so all slices together stay comfortably inside totalBudget (and context).
      // Maximum lifts the usual 1,600 tile sharpness cap (the total still binds).
      var perTileCap = mode == ImageQualityMode.maximum
          ? min(capModel, targetMaxTokens)
          : min(capModel, max(512, min(1600, targetMaxTokens)));
      if (totalBudget != null && rects.isNotEmpty) {
        perTileCap = min(perTileCap, max(256, totalBudget ~/ rects.length));
      }

      final slices = <PlannedImageSlice>[];
      for (final (sx, sy, sw, sh) in rects) {
        final (dw, dh, toks) = _smartFitSize(sw, sh, align: align, maxTokens: perTileCap);
        slices.add(
          PlannedImageSlice(
            srcX: sx,
            srcY: sy,
            srcWidth: sw,
            srcHeight: sh,
            dstWidth: dw,
            dstHeight: dh,
            estimatedTokens: toks,
            detail: 'high',
            maxTokens: totalBudget != null ? perTileCap : null,
          ),
        );
      }
      final total = slices.fold<int>(0, (sum, s) => sum + s.estimatedTokens);
      return SmartImagePlan(slices: slices, effectiveHighText: true, totalEstimatedTokens: total);
    }

    final (dw, dh, toks) = _smartFitSize(width, height, align: align, maxTokens: targetMaxTokens);
    return SmartImagePlan(
      slices: [
        PlannedImageSlice(
          srcX: 0,
          srcY: 0,
          srcWidth: width,
          srcHeight: height,
          dstWidth: dw,
          dstHeight: dh,
          estimatedTokens: toks,
          detail: detail,
          maxTokens: mode == ImageQualityMode.compact || (totalBudget != null && targetMaxTokens < capModel) ? targetMaxTokens : null,
        ),
      ],
      effectiveHighText: effectiveHighText,
      totalEstimatedTokens: toks,
    );
  }

  /// Mirrors Qwen-VL `smart_resize`: aligns to [align], never upscales above original unless smaller than 1 patch,
  /// and downscales cleanly if total tokens exceed [maxTokens].
  static (int width, int height, int tokens) _smartFitSize(
    int width,
    int height, {
    required int align,
    required int maxTokens,
  }) {
    final w0 = max(1, width);
    final h0 = max(1, height);
    final maxPixels = max(align * align, maxTokens * align * align);

    int roundFactor(double x) => max(align, (x / align).round() * align);
    int floorFactor(double x) => max(align, (x / align).floor() * align);

    var wBar = roundFactor(w0.toDouble());
    var hBar = roundFactor(h0.toDouble());

    if (wBar * hBar > maxPixels) {
      final beta = sqrt((w0 * h0) / maxPixels);
      wBar = floorFactor(w0 / beta);
      hBar = floorFactor(h0 / beta);
      // Guard rounding edge case where floor still sits just above maxPixels.
      while ((wBar ~/ align) * (hBar ~/ align) > maxTokens && (wBar > align || hBar > align)) {
        if (wBar >= hBar && wBar > align) {
          wBar -= align;
        } else if (hBar > align) {
          hBar -= align;
        } else {
          break;
        }
      }
    }

    final tokens = max(1, (wBar ~/ align) * (hBar ~/ align));
    return (wBar, hBar, tokens);
  }

  /// The most pixels an image is decoded at; a larger one is decoded smaller (no slice is sent larger anyway).
  static const maxDecodePixels = 40000000;

  /// Decodes raw image bytes (normalizing EXIF + format), analyzes tiny-text density, applies the smart resize/tiling
  /// plan, and returns a ready-to-send [ChatAttachment]. Decoding, drawing and encoding run on the engine's threads;
  /// only a small sample of pixels is looked at here.
  static Future<ChatAttachment> processImageBytes({
    required String id,
    required String name,
    required Uint8List bytes,
    String? sourcePath,
    String mimeType = 'image/png',
    ImageQualityMode mode = ImageQualityMode.auto,
    int patchAlign = defaultPatchAlign,
    int modelMaxTokens = defaultModelMaxTokens,
    int maxTiles = SmartImageProcessor.maxTiles,
    int? maxTotalTokens,
    bool forceDocumentHint = false,
  }) async {
    var decoded = await _decode(bytes);
    if (decoded == null && sourcePath != null) {
      final converted = await _transcodeToPngViaOs(sourcePath);
      if (converted != null) decoded = await _decode(converted);
    }
    if (decoded == null && (mimeType == 'image/svg+xml' || name.toLowerCase().endsWith('.svg'))) decoded = await _drawSvg(bytes);
    if (decoded == null) {
      throw FormatException('Could not decode image "$name". Try PNG, JPEG, WebP, GIF, or BMP.');
    }
    final (image, originalWidth, originalHeight) = decoded;
    try {
      final losslessHint = mimeType == 'image/png' ||
          mimeType == 'image/bmp' ||
          mimeType == 'image/gif' ||
          mimeType == 'image/svg+xml' ||
          name.toLowerCase().endsWith('.png');
      return await processImage(
        image,
        id: id,
        name: name,
        sizeBytes: bytes.length,
        sourcePath: sourcePath,
        originalWidth: originalWidth,
        originalHeight: originalHeight,
        mode: mode,
        patchAlign: patchAlign,
        modelMaxTokens: modelMaxTokens,
        maxTiles: maxTiles,
        maxTotalTokens: maxTotalTokens,
        losslessHint: losslessHint,
        forceDocumentHint: forceDocumentHint,
      );
    } finally {
      image.dispose();
    }
  }

  /// [processImageBytes] for an image already decoded (the caller disposes it).
  static Future<ChatAttachment> processImage(
    ui.Image image, {
    required String id,
    required String name,
    required int sizeBytes,
    String? sourcePath,
    int? originalWidth,
    int? originalHeight,
    ImageQualityMode mode = ImageQualityMode.auto,
    int patchAlign = defaultPatchAlign,
    int modelMaxTokens = defaultModelMaxTokens,
    int maxTiles = SmartImageProcessor.maxTiles,
    int? maxTotalTokens,
    bool losslessHint = true,
    bool forceDocumentHint = false,
  }) async {
    final srcW = image.width;
    final srcH = image.height;
    final analysis = await _analyze(image, losslessHint: losslessHint, forceDocumentHint: forceDocumentHint);
    final plan = computeSmartImagePlan(
      width: srcW,
      height: srcH,
      mode: mode,
      detectedTextHeavy: analysis.isTextHeavy,
      patchAlign: patchAlign,
      modelMaxTokens: modelMaxTokens,
      maxTiles: maxTiles,
      maxTotalTokens: maxTotalTokens,
    );

    final parts = <AttachmentImagePart>[];
    for (final slice in plan.slices) {
      parts.add(
        AttachmentImagePart(
          mimeType: 'image/png',
          width: slice.dstWidth,
          height: slice.dstHeight,
          estimatedTokens: slice.estimatedTokens,
          data: await _renderSliceToPng(image, slice),
          detail: slice.detail,
          maxTokens: slice.maxTokens,
        ),
      );
    }

    return ChatAttachment(
      id: id,
      name: name,
      kind: AttachmentKind.image,
      mimeType: 'image/png',
      sizeBytes: sizeBytes,
      formatLabel: 'IMG',
      estimatedTokens: plan.totalEstimatedTokens,
      sourcePath: sourcePath,
      originalWidth: originalWidth ?? srcW,
      originalHeight: originalHeight ?? srcH,
      qualityMode: mode,
      detectedTextHeavy: analysis.isTextHeavy,
      imageParts: parts,
    );
  }

  /// [analyzeRgba] on a nearest-pixel copy of at most about 256 x 256 pixels: the same pixels its stride reads from the
  /// full image, without copying the full image's pixels.
  static Future<ImageTextAnalysis> _analyze(ui.Image image, {required bool losslessHint, required bool forceDocumentHint}) async {
    final w = image.width, h = image.height;
    if (forceDocumentHint) {
      return ImageTextAnalysis(
        isTextHeavy: true,
        edgeDensity: 1,
        flatBackgroundRatio: 1,
        aspectRatio: max(w, h) / max(1, min(w, h)),
      );
    }
    final sw = (w / max(1, w ~/ 256)).ceil(), sh = (h / max(1, h ~/ 256)).ceil();
    final small = await _draw(image, ui.Rect.fromLTWH(0, 0, w.toDouble(), h.toDouble()), sw, sh, ui.FilterQuality.none);
    try {
      final rgba = await small.toByteData(format: ui.ImageByteFormat.rawRgba);
      if (rgba == null) {
        return ImageTextAnalysis(
          isTextHeavy: losslessHint,
          edgeDensity: 0,
          flatBackgroundRatio: 0,
          aspectRatio: max(w, h) / max(1, min(w, h)),
        );
      }
      return analyzeRgba(rgba: rgba.buffer.asUint8List(), width: sw, height: sh, losslessSourceHint: losslessHint);
    } finally {
      small.dispose();
    }
  }

  /// The SVG in [bytes] drawn by the app itself, for a PC without a program that can; a small one (an icon) larger, so
  /// its shapes can be seen. Null when it cannot be drawn.
  static Future<(ui.Image, int, int)?> _drawSvg(Uint8List bytes) async {
    PictureInfo? svg;
    try {
      svg = await vg.loadPicture(SvgBytesLoader(bytes), null);
      final w = svg.size.width, h = svg.size.height;
      final scale = min(max(1.0, 1024 / max(w, h)), sqrt(maxDecodePixels / (w * h)));
      final recorder = ui.PictureRecorder();
      ui.Canvas(recorder)
        ..scale(scale)
        ..drawPicture(svg.picture);
      final drawn = recorder.endRecording();
      try {
        final image = await drawn.toImage(max(1, (w * scale).round()), max(1, (h * scale).round()));
        return (image, image.width, image.height);
      } finally {
        drawn.dispose();
      }
    } catch (_) {
      return null;
    } finally {
      svg?.picture.dispose();
    }
  }

  /// The image in [bytes], at most [maxDecodePixels] large, and its own size; null when it cannot be decoded.
  static Future<(ui.Image, int, int)?> _decode(Uint8List bytes) async {
    ui.ImmutableBuffer? buffer;
    ui.ImageDescriptor? descriptor;
    try {
      buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
      descriptor = await ui.ImageDescriptor.encoded(buffer);
      final w = descriptor.width, h = descriptor.height;
      final scale = w * h > maxDecodePixels ? sqrt(maxDecodePixels / (w * h)) : 1.0;
      // (Only the width is given: the codec keeps the shape, whichever way the photo's orientation turns it.)
      final codec = await descriptor.instantiateCodec(targetWidth: scale < 1 ? (w * scale).floor() : null);
      try {
        final image = (await codec.getNextFrame()).image;
        return scale < 1 ? (image, w, h) : (image, image.width, image.height);
      } finally {
        codec.dispose();
      }
    } catch (_) {
      return null;
    } finally {
      descriptor?.dispose();
      buffer?.dispose();
    }
  }

  static Future<ui.Image> _draw(ui.Image src, ui.Rect from, int width, int height, ui.FilterQuality quality) async {
    final recorder = ui.PictureRecorder();
    ui.Canvas(recorder).drawImageRect(
      src,
      from,
      ui.Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble()),
      ui.Paint()..filterQuality = quality,
    );
    final picture = recorder.endRecording();
    try {
      return await picture.toImage(width, height);
    } finally {
      picture.dispose();
    }
  }

  static Future<Uint8List> _renderSliceToPng(ui.Image src, PlannedImageSlice slice) async {
    final from = ui.Rect.fromLTWH(
      slice.srcX.toDouble(),
      slice.srcY.toDouble(),
      slice.srcWidth.toDouble(),
      slice.srcHeight.toDouble(),
    );
    final rendered = await _draw(src, from, slice.dstWidth, slice.dstHeight, ui.FilterQuality.high);
    try {
      final data = await rendered.toByteData(format: ui.ImageByteFormat.png);
      if (data == null) throw const FormatException('Failed to encode PNG image.');
      return data.buffer.asUint8List();
    } finally {
      rendered.dispose();
    }
  }

  /// Best-effort OS conversion for formats Skia may not decode directly (HEIC/HEIF, TIFF, SVG): null when no converter
  /// is installed or none could convert it; a [FormatException] when a converter did not finish in time.
  static Future<Uint8List?> _transcodeToPngViaOs(String sourcePath) async {
    final tmpDir = await Directory.systemTemp.createTemp('runmyai-img-');
    final outPath = '${tmpDir.path}${Platform.pathSeparator}out.png';
    Future<Uint8List?> converted(String command, List<String> args, {Map<String, String>? environment}) async {
      final r = await runTool(command, args, environment: environment);
      final out = File(outPath);
      return r != null && r.exitCode == 0 && await out.exists() ? out.readAsBytes() : null;
    }

    try {
      if (Platform.isMacOS) return await converted('sips', ['-s', 'format', 'png', sourcePath, '--out', outPath]);
      if (Platform.isWindows) {
        // System.Drawing handles TIFF/BMP/WMF/EMF; the paths come in through the environment, never inside the script,
        // so no file name can break it.
        final drawn = await converted(
          'powershell',
          [
            '-NoProfile',
            '-NonInteractive',
            '-Command',
            r'Add-Type -AssemblyName System.Drawing; $img = [System.Drawing.Image]::FromFile($env:RMAI_IN); '
                r'$img.Save($env:RMAI_OUT, [System.Drawing.Imaging.ImageFormat]::Png); $img.Dispose()',
          ],
          environment: {'RMAI_IN': sourcePath, 'RMAI_OUT': outPath},
        );
        if (drawn != null) return drawn;
      }
      // ImageMagick or ffmpeg handle HEIC/SVG if installed; rsvg-convert handles SVG.
      for (final cmd in [
        ['magick', sourcePath, outPath],
        if (Platform.isLinux) ['convert', sourcePath, outPath],
        if (Platform.isLinux) ['rsvg-convert', '-o', outPath, sourcePath],
        ['ffmpeg', '-y', '-i', sourcePath, '-frames:v', '1', outPath],
      ]) {
        final bytes = await converted(cmd.first, cmd.sublist(1));
        if (bytes != null) return bytes;
      }
      return null;
    } finally {
      try {
        await tmpDir.delete(recursive: true);
      } catch (_) {}
    }
  }
}
