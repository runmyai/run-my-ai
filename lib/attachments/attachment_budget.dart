import 'dart:math';

import '../data/attachments.dart';
import '../engine/commands.dart';
import '../engine/context_fit.dart';
import 'image_processor.dart';

/// Per-attachment text and vision budgets derived from the chat's active context length (`-c`), usable GPU VRAM,
/// and any text/attachments already sitting in the current draft.
///
/// Pure Dart (no Flutter UI dependencies) so it can be unit-tested exhaustively across context & VRAM combinations.
class AttachmentBudget {
  const AttachmentBudget({
    required this.contextLength,
    required this.usableVramMiB,
    required this.turnTokenRoom,
    required this.turnVisionTokenCap,
    required this.remainingTokens,
    required this.remainingVisionTokens,
    required this.maxTextChars,
    required this.maxImageTokens,
    required this.maxTotalImageTokens,
    required this.maxTiles,
    required this.maxPdfImagePages,
    required this.pdfPageMaxTokens,
  });

  /// Upper cap on extracted text characters even at very large context lengths (`256k+`), keeping UI preview & JSON
  /// payloads responsive.
  static const maxTextCharsCeiling = 600000;

  /// Minimum character cap even when a draft is nearly full, so an error-free snippet is still produced.
  static const minTextCharsFloor = 1500;

  /// Upper cap on PDF pages rendered as images in one attachment so PDFium rendering + ViT encoding stays responsive.
  static const maxPdfImagePagesCeiling = 16;

  /// Conservative chars-per-token factor (code, tables, and JSON tokenize denser than ~4.0 chars/tok).
  static const double _charsPerToken = 3.6;

  final int contextLength;
  final int? usableVramMiB;
  final int turnTokenRoom;
  final int turnVisionTokenCap;
  final int remainingTokens;
  final int remainingVisionTokens;

  /// Character budget for one text/code/Office/PDF-text attachment.
  final int maxTextChars;

  /// Per-image vision token ceiling (single slice) considering model limit, VRAM tier, and remaining context.
  final int maxImageTokens;

  /// Total vision token ceiling across all slices of one attachment (caps tiled tall captures too).
  final int maxTotalImageTokens;

  /// Max overlapping slices allowed for an ultra-tall scrolling capture.
  final int maxTiles;

  /// Max pages rendered when attaching a PDF as images.
  final int maxPdfImagePages;

  /// Per-page vision token cap when rendering a PDF as images.
  final int pdfPageMaxTokens;

  /// Total usable GPU VRAM (in MiB) across [cards] after subtracting each card's configured [headroom], or null when
  /// running on CPU / no GPU info is available.
  static int? usableVramMiBFor(
    List<({String key, int mib})> cards,
    VramHeadroom headroom,
  ) {
    if (cards.isEmpty) return null;
    var total = 0;
    for (final c in cards) {
      final keepMiB = (headroom.of(c.key) * 1024).round();
      total += max(0, c.mib - keepMiB);
    }
    return total;
  }

  /// Computes safe per-attachment budgets for one incoming file in a batch of [incomingCount] files.
  factory AttachmentBudget.compute({
    required int contextLength,
    int? usableVramMiB,
    int modelMaxTokens = SmartImageProcessor.defaultModelMaxTokens,
    int existingDraftTokens = 0,
    int existingDraftImageTokens = 0,
    int draftTextChars = 0,
    int incomingCount = 1,
    ImageQualityMode imageMode = ImageQualityMode.auto,
  }) {
    final ctx = max(1024, contextLength);
    final capModel = modelMaxTokens > 0 ? modelMaxTokens : SmartImageProcessor.defaultModelMaxTokens;
    final batch = max(1, incomingCount);

    // Reserve room for the model's reply (ContextFit.replyRoom) plus prompt/role/template overhead.
    final replyRoom = ContextFit.replyRoom(ctx);
    final promptReserve = max(192, ctx ~/ 32);
    final turnTokenRoom = max(512, ctx - replyRoom - promptReserve);

    // Hardware VRAM vision ceilings: even with --mmproj-on-demand, ViT attention scales quadratically with patches
    // and every vision token occupies KV cache VRAM for the rest of the chat.
    final (int vramPerImage, int vramTurnVision, int vramPdfPage, int vramMaxTiles) = switch (usableVramMiB) {
      null => (2048, 6144, 1024, 4), // CPU-only / unknown GPU: keep ViT encode fast
      <= 7680 => (1024, 3072, 768, 3), // <= 8 GB card (after headroom)
      <= 11776 => (2048, 6144, 1280, 4), // ~10-12 GB card
      <= 15872 => (3072, 12288, 1600, 6), // ~16 GB card
      _ => (capModel, 24576, 2048, 8), // >= 20-24 GB+ / multi-GPU
    };

    // Never let vision attachments alone consume more than 75% of the turn's context room.
    final contextVisionCap = max(512, (turnTokenRoom * 3) ~/ 4);
    final turnVisionTokenCap = min(vramTurnVision, contextVisionCap);

    final draftTextTokens = draftTextChars <= 0 ? 0 : max(1, (draftTextChars / _charsPerToken).ceil());
    final usedTokens = max(0, existingDraftTokens) + draftTextTokens;
    final usedVision = max(0, existingDraftImageTokens);

    final remainingTokens = max(256, turnTokenRoom - usedTokens);
    final remainingVisionTokens = max(256, min(remainingTokens, turnVisionTokenCap - usedVision));

    final perFileTokens = max(256, remainingTokens ~/ batch);
    final perAttachVision = max(256, remainingVisionTokens ~/ batch);

    final maxTextChars = (perFileTokens * _charsPerToken).floor().clamp(minTextCharsFloor, maxTextCharsCeiling);
    final maxTotalImageTokens = max(256, perAttachVision);
    final maxImageTokens = min(capModel, min(vramPerImage, maxTotalImageTokens)).clamp(256, capModel);
    final maxTiles = min(vramMaxTiles, max(1, maxTotalImageTokens ~/ 512));

    final desiredPdfPageTokens = imageMode == ImageQualityMode.compact
        ? min(SmartImageProcessor.compactMaxTokens, min(capModel, vramPdfPage))
        : min(capModel, vramPdfPage);
    final pdfPageMaxTokens = min(desiredPdfPageTokens, maxTotalImageTokens).clamp(256, capModel);
    final maxPdfImagePages = (maxTotalImageTokens ~/ pdfPageMaxTokens).clamp(1, maxPdfImagePagesCeiling);

    return AttachmentBudget(
      contextLength: ctx,
      usableVramMiB: usableVramMiB,
      turnTokenRoom: turnTokenRoom,
      turnVisionTokenCap: turnVisionTokenCap,
      remainingTokens: remainingTokens,
      remainingVisionTokens: remainingVisionTokens,
      maxTextChars: maxTextChars,
      maxImageTokens: maxImageTokens,
      maxTotalImageTokens: maxTotalImageTokens,
      maxTiles: maxTiles,
      maxPdfImagePages: maxPdfImagePages,
      pdfPageMaxTokens: pdfPageMaxTokens,
    );
  }
}
