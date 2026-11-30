import 'dart:io';

import 'package:flutter/material.dart';

import '../backend/backend.dart';
import '../data/attachments.dart';
import '../state/providers.dart';
import '../theme.dart';
import 'buttons.dart';

/// Why images cannot be sent with [model] now, in a short sentence; null when they can.
String? imageNote(ImageSupport support, CatalogEntry? model) => switch (support) {
  ImageSupport.ready => null,
  ImageSupport.none => '${model?.model.name ?? 'This model'} reads text only: images cannot be sent to it.',
  ImageSupport.missingFile => 'Images need ${model?.model.visionFile ?? 'the model\'s vision file'} next to the model.',
  ImageSupport.oldEngine => 'Update the engine to send images.',
};

/// The image of [part]: in memory for a draft, from its file once sent (read and decoded off the screen's thread, and
/// kept in the image cache, so a build makes no new copy). [width]: decoded at most this wide.
ImageProvider? attachmentImage(AttachmentImagePart part, Directory? dir, {int? width}) {
  final data = part.data;
  final file = data == null ? part.resolveFile(dir) : null;
  final ImageProvider? image = data != null ? MemoryImage(data) : file != null ? FileImage(file) : null;
  return image == null ? null : ResizeImage.resizeIfNeeded(width, null, image);
}

String formatTokenEstimate(int tokens) {
  if (tokens >= 1000) return '~${(tokens / 1000).toStringAsFixed(1)}k tok';
  return '~$tokens tok';
}

/// Pending attachments displayed above the message box before sending:
/// - Image thumbnails with live Qwen vision token count, tile indicator, and 1-click `Auto / High Text / Compact` toggle.
/// - PDF chips with page count and 1-click `Text / Images` toggle.
/// - Text/code/Office chips with format label and token estimate.
class DraftAttachmentsStrip extends StatelessWidget {
  const DraftAttachmentsStrip({
    super.key,
    required this.attachments,
    required this.dataDir,
    required this.imagesReady,
    this.imagesNote,
    required this.busy,
    this.error,
    required this.onRemove,
    required this.onCycleImageMode,
    required this.onTogglePdfMode,
    this.onDismissError,
  });

  final List<ChatAttachment> attachments;
  final Directory? dataDir;

  /// Images are sent with the model; when not, [imagesNote] says why (shown while images are attached).
  final bool imagesReady;
  final String? imagesNote;
  final bool busy;
  final String? error;
  final void Function(ChatAttachment) onRemove;
  final void Function(ChatAttachment) onCycleImageMode;
  final void Function(ChatAttachment) onTogglePdfMode;
  final VoidCallback? onDismissError;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    // (Images that will not be sent cost nothing.)
    final totalTokens = attachments.fold<int>(0, (sum, a) => sum + (a.sendsImages && !imagesReady ? 0 : a.estimatedTokens));
    final visionNote = !imagesReady && attachments.any((a) => a.sendsImages) ? imagesNote : null;

    if (attachments.isEmpty && !busy && error == null) return const SizedBox.shrink();

    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (error != null)
            Container(
              key: const Key('attachment-error'),
              margin: const EdgeInsets.only(bottom: 6),
              padding: const EdgeInsets.fromLTRB(12, 6, 6, 6),
              decoration: BoxDecoration(
                color: c.inputFill,
                border: Border.all(color: c.inputBorder),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Row(
                children: [
                  Icon(Icons.error_outline_rounded, size: 15, color: c.textSecondary),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(error!, style: TextStyle(fontSize: 12.5, color: c.textSecondary)),
                  ),
                  if (onDismissError != null)
                    AppIconButton(
                      icon: Icons.close,
                      tooltip: 'Dismiss',
                      muted: true,
                      round: true,
                      size: 22,
                      iconSize: 13,
                      onTap: onDismissError,
                    ),
                ],
              ),
            ),
          if (visionNote != null)
            Container(
              key: const Key('attachment-vision-warning'),
              margin: const EdgeInsets.only(bottom: 6),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
              decoration: BoxDecoration(
                color: c.selected,
                border: Border.all(color: c.inputBorder),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Row(
                children: [
                  Icon(Icons.info_outline_rounded, size: 15, color: c.textSecondary),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(visionNote, style: TextStyle(fontSize: 12.5, color: c.textSecondary)),
                  ),
                ],
              ),
            ),
          if (attachments.isNotEmpty || busy)
            Wrap(
              spacing: 6,
              runSpacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                for (final a in attachments)
                  _DraftAttachmentChip(
                    attachment: a,
                    dataDir: dataDir,
                    modelSupportsVision: imagesReady,
                    onRemove: () => onRemove(a),
                    onCycleImageMode: () => onCycleImageMode(a),
                    onTogglePdfMode: () => onTogglePdfMode(a),
                  ),
                if (busy)
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        SizedBox(
                          width: 12,
                          height: 12,
                          child: CircularProgressIndicator(strokeWidth: 1.8, color: c.textMuted),
                        ),
                        const SizedBox(width: 6),
                        Text('Preparing…', style: TextStyle(fontSize: 12, color: c.textMuted)),
                      ],
                    ),
                  ),
                if (attachments.length > 1 && totalTokens > 0)
                  Padding(
                    padding: const EdgeInsets.only(left: 4),
                    child: Text(
                      'Total ${formatTokenEstimate(totalTokens)}',
                      key: const Key('attachments-total-tokens'),
                      style: TextStyle(fontSize: 11.5, color: c.textMuted),
                    ),
                  ),
              ],
            ),
        ],
      ),
    );
  }
}

class _DraftAttachmentChip extends StatelessWidget {
  const _DraftAttachmentChip({
    required this.attachment,
    required this.dataDir,
    required this.modelSupportsVision,
    required this.onRemove,
    required this.onCycleImageMode,
    required this.onTogglePdfMode,
  });

  final ChatAttachment attachment;
  final Directory? dataDir;
  final bool modelSupportsVision;
  final VoidCallback onRemove;
  final VoidCallback onCycleImageMode;
  final VoidCallback onTogglePdfMode;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final thumb = attachment.imageParts.isEmpty ? null : attachmentImage(attachment.imageParts.first, dataDir, width: 68);
    final subParts = <String>[
      if (attachment.kind == AttachmentKind.image && attachment.imageParts.length > 1)
        '${attachment.imageParts.length} tiles',
      if (attachment.kind == AttachmentKind.pdf && attachment.pdfPageCount != null)
        '${attachment.pdfPageCount} pp',
      if (attachment.estimatedTokens > 0) formatTokenEstimate(attachment.estimatedTokens),
      if (attachment.truncated) 'trimmed',
    ];

    return Container(
      key: Key('draft-attachment-${attachment.id}'),
      padding: const EdgeInsets.fromLTRB(6, 5, 4, 5),
      decoration: BoxDecoration(
        color: c.inputFill,
        border: Border.all(color: c.inputBorder),
        borderRadius: BorderRadius.circular(11),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (thumb != null)
            GestureDetector(
              onTap: () => showAttachmentImageDialog(context, attachment, dataDir),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(6),
                child: Image(image: thumb, width: 34, height: 34, fit: BoxFit.cover, gaplessPlayback: true),
              ),
            )
          else
            Container(
              width: 34,
              height: 34,
              decoration: BoxDecoration(color: c.selected, borderRadius: BorderRadius.circular(6)),
              alignment: Alignment.center,
              child: Text(
                attachment.formatLabel.length > 4 ? attachment.formatLabel.substring(0, 4) : attachment.formatLabel,
                style: TextStyle(fontSize: 10, fontWeight: FontWeight.w700, color: c.textSecondary),
              ),
            ),
          const SizedBox(width: 8),
          ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 185),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  attachment.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w500, color: c.text),
                ),
                if (subParts.isNotEmpty)
                  Text(
                    subParts.join(' · '),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 11, color: c.textMuted),
                  ),
              ],
            ),
          ),
          const SizedBox(width: 6),
          if (attachment.kind == AttachmentKind.image)
            _ModePill(
              key: Key('attachment-mode-${attachment.id}'),
              label: attachment.modeBadge,
              tooltip: 'Click to switch image resolution: Auto / High Text / Compact',
              onTap: onCycleImageMode,
            )
          else if (attachment.kind == AttachmentKind.pdf && (modelSupportsVision || attachment.pdfAsImages))
            _ModePill(
              key: Key('attachment-pdf-mode-${attachment.id}'),
              label: attachment.pdfAsImages ? 'Images' : 'Text',
              tooltip: attachment.pdfAsImages
                  ? 'Sending PDF pages as images — click to switch to extracted text'
                  : 'Sending extracted PDF text — click to render pages as images for charts/scans',
              onTap: onTogglePdfMode,
            ),
          const SizedBox(width: 2),
          AppIconButton(
            key: Key('attachment-remove-${attachment.id}'),
            icon: Icons.close,
            tooltip: 'Remove attachment',
            muted: true,
            round: true,
            size: 22,
            iconSize: 13,
            onTap: onRemove,
          ),
        ],
      ),
    );
  }
}

class _ModePill extends StatelessWidget {
  const _ModePill({super.key, required this.label, required this.tooltip, required this.onTap});

  final String label;
  final String tooltip;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Tooltip(
      message: tooltip,
      waitDuration: const Duration(milliseconds: 500),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(6),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
          decoration: BoxDecoration(
            color: c.selected,
            borderRadius: BorderRadius.circular(6),
          ),
          child: Text(
            label,
            style: TextStyle(fontSize: 11, fontWeight: FontWeight.w500, color: c.textSecondary),
          ),
        ),
      ),
    );
  }
}

/// Renders attached images and file chips inside a sent user message bubble.
class MessageAttachmentsView extends StatelessWidget {
  const MessageAttachmentsView({super.key, required this.attachments, required this.dataDir});

  final List<ChatAttachment> attachments;
  final Directory? dataDir;

  @override
  Widget build(BuildContext context) {
    if (attachments.isEmpty) return const SizedBox.shrink();
    final c = context.colors;
    final imageItems = [for (final a in attachments) if (a.imageParts.isNotEmpty) a];
    final fileItems = [for (final a in attachments) if (a.imageParts.isEmpty) a];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (imageItems.isNotEmpty)
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final a in imageItems) _SentImageTile(attachment: a, dataDir: dataDir),
            ],
          ),
        if (fileItems.isNotEmpty)
          Padding(
            padding: EdgeInsets.only(top: imageItems.isNotEmpty ? 6 : 0),
            child: Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final a in fileItems)
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                    decoration: BoxDecoration(
                      color: c.inputFill,
                      border: Border.all(color: c.inputBorder),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.description_outlined, size: 13, color: c.textSecondary),
                        const SizedBox(width: 5),
                        ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 220),
                          child: Text(
                            a.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 12, color: c.text),
                          ),
                        ),
                        if (a.estimatedTokens > 0) ...[
                          const SizedBox(width: 5),
                          Text(formatTokenEstimate(a.estimatedTokens), style: TextStyle(fontSize: 11, color: c.textMuted)),
                        ],
                      ],
                    ),
                  ),
              ],
            ),
          ),
      ],
    );
  }
}

class _SentImageTile extends StatelessWidget {
  const _SentImageTile({required this.attachment, required this.dataDir});

  final ChatAttachment attachment;
  final Directory? dataDir;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final image = attachmentImage(attachment.imageParts.first, dataDir, width: 296);
    final missing = Container(
      width: 148,
      height: 110,
      color: c.inputFill,
      alignment: Alignment.center,
      child: Icon(Icons.broken_image_outlined, color: c.textMuted),
    );
    return GestureDetector(
      onTap: image == null ? null : () => showAttachmentImageDialog(context, attachment, dataDir),
      child: MouseRegion(
        cursor: image == null ? SystemMouseCursors.basic : SystemMouseCursors.click,
        child: Stack(
          children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(10),
              child: image == null
                  ? missing
                  : Image(
                      image: image,
                      width: 148,
                      height: 110,
                      fit: BoxFit.cover,
                      gaplessPlayback: true,
                      errorBuilder: (_, _, _) => missing,
                    ),
            ),
            Positioned(
              left: 6,
              bottom: 6,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                decoration: BoxDecoration(
                  color: Colors.black.withValues(alpha: 0.65),
                  borderRadius: BorderRadius.circular(5),
                ),
                child: Text(
                  attachment.imageParts.length > 1
                      ? '${attachment.imageParts.length} ${attachment.kind == AttachmentKind.pdf ? 'pages' : 'tiles'} · ${formatTokenEstimate(attachment.estimatedTokens)}'
                      : '${attachment.modeBadge} · ${formatTokenEstimate(attachment.estimatedTokens)}',
                  style: const TextStyle(fontSize: 10.5, color: Colors.white),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Opens a full-resolution lightbox preview for an attached image (or multi-tile / PDF page set).
void showAttachmentImageDialog(BuildContext context, ChatAttachment attachment, Directory? dataDir) {
  final parts = [
    for (final p in attachment.imageParts)
      if (attachmentImage(p, dataDir) case final ImageProvider image) (p, image),
  ];
  if (parts.isEmpty) return;

  showDialog<void>(
    context: context,
    builder: (ctx) {
      final c = ctx.colors;
      return Dialog(
        backgroundColor: c.inputFill,
        shape: RoundedRectangleBorder(
          side: BorderSide(color: c.inputBorder),
          borderRadius: BorderRadius.circular(14),
        ),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 880, maxHeight: 680),
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        '${attachment.name} · ${attachment.modeBadge} · ${formatTokenEstimate(attachment.estimatedTokens)}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600, color: c.text),
                      ),
                    ),
                    AppIconButton(
                      icon: Icons.close,
                      tooltip: 'Close',
                      round: true,
                      onTap: () => Navigator.of(ctx).pop(),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                Flexible(
                  child: SingleChildScrollView(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        for (var i = 0; i < parts.length; i++) ...[
                          if (parts.length > 1)
                            Padding(
                              padding: const EdgeInsets.only(top: 6, bottom: 4),
                              child: Text(
                                '${attachment.kind == AttachmentKind.pdf ? 'Page' : 'Slice'} ${i + 1} of ${parts.length} '
                                '(${parts[i].$1.width}×${parts[i].$1.height}, ${formatTokenEstimate(parts[i].$1.estimatedTokens)})',
                                style: TextStyle(fontSize: 11.5, color: c.textMuted),
                              ),
                            ),
                          ClipRRect(
                            borderRadius: BorderRadius.circular(8),
                            child: Image(image: parts[i].$2, fit: BoxFit.contain),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    },
  );
}
