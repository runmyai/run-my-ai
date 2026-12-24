import 'dart:math';

import '../data/attachments.dart';
import '../engine/context_fit.dart';
import 'file_extractor.dart';
import 'image_processor.dart';

/// Per-attachment text and vision budgets derived from the chat's active context length (`-c`) and any
/// text/attachments already sitting in the current draft. The same on every PC: only the chat's room and the
/// chosen image quality limit an image (CPU-only included) — no graphics-card tiers.
///
/// Pure Dart (no Flutter UI dependencies) so it can be unit-tested exhaustively across context lengths.
class AttachmentBudget {
  const AttachmentBudget({
    required this.contextLength,
    required this.turnTokenRoom,
    required this.turnVisionTokenCap,
    required this.remainingTokens,
    required this.remainingVisionTokens,
    required this.maxTextChars,
    required this.maxTextTokens,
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
  final int turnTokenRoom;
  final int turnVisionTokenCap;
  final int remainingTokens;
  final int remainingVisionTokens;

  /// Character budget for one text/code/Office/PDF-text attachment (a memory/UI ceiling derived at the
  /// English/code rate; the accurate token bound is [maxTextTokens], enforced while extracting).
  final int maxTextChars;

  /// Token budget for one text/code/Office/PDF-text attachment, counted with the script-aware estimator.
  final int maxTextTokens;

  /// Per-image vision token ceiling (single slice): the model limit bounded by this attachment's room share.
  final int maxImageTokens;

  /// Total vision token ceiling across all slices of one attachment (caps tiled tall captures too).
  final int maxTotalImageTokens;

  /// Max overlapping slices allowed for an ultra-tall scrolling capture.
  final int maxTiles;

  /// Max pages rendered when attaching a PDF as images.
  final int maxPdfImagePages;

  /// Per-page vision token cap when rendering a PDF as images.
  final int pdfPageMaxTokens;

  /// Computes safe per-attachment budgets for one incoming file in a batch of [incomingCount] files.
  factory AttachmentBudget.compute({
    required int contextLength,
    int modelMaxTokens = SmartImageProcessor.defaultModelMaxTokens,
    int existingDraftTokens = 0,
    int existingDraftImageTokens = 0,
    String draftText = '',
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

    // Never let vision attachments alone consume more than 75% of the turn's context room.
    final contextVisionCap = max(512, (turnTokenRoom * 3) ~/ 4);
    final turnVisionTokenCap = contextVisionCap;

    final draftTextTokens = draftText.isEmpty ? 0 : FileAttachmentExtractor.estimateTextTokens(draftText);
    final usedTokens = max(0, existingDraftTokens) + draftTextTokens;
    final usedVision = max(0, existingDraftImageTokens);

    final remainingTokens = max(256, turnTokenRoom - usedTokens);
    final remainingVisionTokens = max(256, min(remainingTokens, turnVisionTokenCap - usedVision));

    final perFileTokens = max(256, remainingTokens ~/ batch);
    final perAttachVision = max(256, remainingVisionTokens ~/ batch);

    final maxTextTokens = perFileTokens;
    final maxTextChars = (perFileTokens * _charsPerToken).floor().clamp(minTextCharsFloor, maxTextCharsCeiling);
    final maxTotalImageTokens = max(256, perAttachVision);
    // The model's own ceiling, bounded by this attachment's share of the room;
    // the chosen quality mode's own cap applies on top in the image planner.
    final maxImageTokens = min(capModel, maxTotalImageTokens).clamp(256, capModel);
    final maxTiles = min(SmartImageProcessor.maxTiles, max(1, maxTotalImageTokens ~/ 512));

    // PDF pages share this attachment's vision room (sized per page when drawn).
    final desiredPdfPageTokens = imageMode == ImageQualityMode.compact
        ? min(SmartImageProcessor.compactMaxTokens, capModel)
        : capModel;
    final pdfPageMaxTokens = min(desiredPdfPageTokens, maxTotalImageTokens).clamp(256, capModel);
    final maxPdfImagePages = (maxTotalImageTokens ~/ pdfPageMaxTokens).clamp(1, maxPdfImagePagesCeiling);

    return AttachmentBudget(
      contextLength: ctx,
      turnTokenRoom: turnTokenRoom,
      turnVisionTokenCap: turnVisionTokenCap,
      remainingTokens: remainingTokens,
      remainingVisionTokens: remainingVisionTokens,
      maxTextChars: maxTextChars,
      maxTextTokens: maxTextTokens,
      maxImageTokens: maxImageTokens,
      maxTotalImageTokens: maxTotalImageTokens,
      maxTiles: maxTiles,
      maxPdfImagePages: maxPdfImagePages,
      pdfPageMaxTokens: pdfPageMaxTokens,
    );
  }
}
