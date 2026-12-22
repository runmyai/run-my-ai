import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../attachments/file_extractor.dart';
import '../attachments/supported_formats.dart';
import '../backend/backend.dart';
import '../benchmark/summary.dart' show formatBytes;
import '../data/attachments.dart';
import '../state/providers.dart';
import '../system/open_url.dart';
import '../theme.dart';
import 'buttons.dart';
import 'markdown/md_view.dart';
import 'preview_table.dart';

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

/// Pending attachments displayed above the message box before sending:
/// - Image thumbnails with tile indicator and 1-click `Auto / High Text / Maximum / Compact` toggle.
/// - PDF chips with page count and 1-click `Text / Images` toggle.
/// - Text/code/Office chips with format label.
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
                    child: Text(error!, style: TextStyle(fontSize: FontSizes.ui, color: c.textSecondary)),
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
                    child: Text(visionNote, style: TextStyle(fontSize: FontSizes.ui, color: c.textSecondary)),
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
                for (final (i, a) in attachments.indexed)
                  _DraftAttachmentChip(
                    attachment: a,
                    dataDir: dataDir,
                    modelSupportsVision: imagesReady,
                    onOpen: () => showAttachmentPreview(context, attachments, i, dataDir),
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
                        Text('Preparing…', style: TextStyle(fontSize: FontSizes.small, color: c.textMuted)),
                      ],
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
    required this.onOpen,
    required this.onRemove,
    required this.onCycleImageMode,
    required this.onTogglePdfMode,
  });

  final ChatAttachment attachment;
  final Directory? dataDir;
  final bool modelSupportsVision;

  /// Opens the attachment in the preview window.
  final VoidCallback onOpen;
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
          // The picture and the name open the preview.
          MouseRegion(
            cursor: SystemMouseCursors.click,
            child: GestureDetector(
              key: Key('attachment-open-${attachment.id}'),
              behavior: HitTestBehavior.opaque,
              onTap: onOpen,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (thumb != null)
                    ClipRRect(
                      borderRadius: BorderRadius.circular(6),
                      child: Image(image: thumb, width: 34, height: 34, fit: BoxFit.cover, gaplessPlayback: true),
                    )
                  else
                    Container(
                      width: 34,
                      height: 34,
                      decoration: BoxDecoration(color: c.selected, borderRadius: BorderRadius.circular(6)),
                      alignment: Alignment.center,
                      child: Text(
                        attachment.formatLabel.length > 4
                            ? attachment.formatLabel.substring(0, 4)
                            : attachment.formatLabel,
                        style: TextStyle(fontSize: FontSizes.tiny, fontWeight: FontWeight.w700, color: c.textSecondary),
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
                          style: TextStyle(fontSize: FontSizes.ui, fontWeight: FontWeight.w500, color: c.text),
                        ),
                        if (subParts.isNotEmpty)
                          Text(
                            subParts.join(' · '),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: FontSizes.tiny, color: c.textMuted),
                          ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(width: 6),
          if (attachment.kind == AttachmentKind.image)
            _ModePill(
              key: Key('attachment-mode-${attachment.id}'),
              label: attachment.modeBadge,
              tooltip: 'Click to switch image resolution: Auto / High Text / Maximum / Compact',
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
            style: TextStyle(fontSize: FontSizes.tiny, fontWeight: FontWeight.w500, color: c.textSecondary),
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
    void open(ChatAttachment a) => showAttachmentPreview(context, attachments, attachments.indexOf(a), dataDir);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (imageItems.isNotEmpty)
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final a in imageItems) _SentImageTile(attachment: a, dataDir: dataDir, onOpen: () => open(a)),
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
                  MouseRegion(
                    cursor: SystemMouseCursors.click,
                    child: GestureDetector(
                      key: Key('attachment-open-${a.id}'),
                      onTap: () => open(a),
                      child: Container(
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
                                style: TextStyle(fontSize: FontSizes.small, color: c.text),
                              ),
                            ),
                          ],
                        ),
                      ),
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
  const _SentImageTile({required this.attachment, required this.dataDir, required this.onOpen});

  final ChatAttachment attachment;
  final Directory? dataDir;
  final VoidCallback onOpen;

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
      key: Key('attachment-open-${attachment.id}'),
      onTap: onOpen,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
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
                      ? '${attachment.imageParts.length} ${attachment.kind == AttachmentKind.pdf ? 'pages' : 'tiles'}'
                      : attachment.modeBadge,
                  style: const TextStyle(fontSize: FontSizes.tiny, color: Colors.white),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Opens [attachments] in a window over the chat, at [index]: images as large as they fit, a PDF's pages, a document's
/// text. With several, arrows (and the left / right keys) move between them. It closes with X, Esc or a click outside.
void showAttachmentPreview(BuildContext context, List<ChatAttachment> attachments, int index, Directory? dataDir) {
  if (attachments.isEmpty) return;
  showDialog<void>(
    context: context,
    builder: (_) => AttachmentPreview(
      attachments: attachments,
      index: index.clamp(0, attachments.length - 1),
      dataDir: dataDir,
    ),
  );
}

/// The file on disk that [a] can be opened from in its own program: its stored image, else the file it was attached
/// from; null when neither is there. Only images, PDFs and documents: the system's default for a script or a program
/// is to run it, so text and code files are shown in the preview only. Resolved off the build path by callers
/// (initState/event time), never from build itself.
File? attachmentFileOnDisk(ChatAttachment a, Directory? dataDir) {
  bool opens(File? f) =>
      f != null &&
      switch (SupportedFormats.classify(f.path)) {
        SupportedFileCategory.plainText || SupportedFileCategory.unsupportedBinary => false,
        _ => true,
      } &&
      f.existsSync();
  final stored = a.imageParts.length == 1 ? a.imageParts.first.resolveFile(dataDir) : null;
  if (opens(stored)) return stored;
  final source = a.sourcePath == null ? null : File(a.sourcePath!);
  return opens(source) ? source : null;
}

class AttachmentPreview extends StatefulWidget {
  const AttachmentPreview({super.key, required this.attachments, required this.index, required this.dataDir});

  final List<ChatAttachment> attachments;
  final int index;
  final Directory? dataDir;

  @override
  State<AttachmentPreview> createState() => _AttachmentPreviewState();
}

class _AttachmentPreviewState extends State<AttachmentPreview> {
  late int _index = widget.index;
  File? _onDisk;

  @override
  void initState() {
    super.initState();
    _resolveDisk();
  }

  @override
  void didUpdateWidget(AttachmentPreview old) {
    super.didUpdateWidget(old);
    if (old.index != widget.index) _index = widget.index;
    _resolveDisk();
  }

  void _resolveDisk() {
    _onDisk = attachmentFileOnDisk(widget.attachments[_index], widget.dataDir);
  }

  void _go(int step) {
    final n = widget.attachments.length;
    if (n > 1) {
      setState(() => _index = (_index + step + n) % n);
      _resolveDisk();
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final all = widget.attachments;
    final a = all[_index];
    final onDisk = _onDisk;
    final several = all.length > 1;
    return Dialog(
      backgroundColor: c.inputFill,
      shape: RoundedRectangleBorder(side: BorderSide(color: c.inputBorder), borderRadius: BorderRadius.circular(14)),
      child: CallbackShortcuts(
        bindings: {
          const SingleActivator(LogicalKeyboardKey.arrowLeft): () => _go(-1),
          const SingleActivator(LogicalKeyboardKey.arrowRight): () => _go(1),
        },
        child: Focus(
          autofocus: true,
          child: SizedBox(
            width: 880,
            height: 680,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(14, 10, 10, 10),
                  child: Row(
                    children: [
                      Icon(_kindIcon(a.kind), size: 17, color: c.textSecondary),
                      const SizedBox(width: 8),
                      // The name and size take the room left of the buttons; a long name is cut, the size stays.
                      Expanded(
                        child: Row(
                          children: [
                            Flexible(
                              child: Text(
                                a.name,
                                key: const Key('preview-name'),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(fontSize: FontSizes.body, fontWeight: FontWeight.w600, color: c.text),
                              ),
                            ),
                            if (a.sizeBytes > 0) ...[
                              const SizedBox(width: 8),
                              Text(formatBytes(a.sizeBytes), style: TextStyle(fontSize: FontSizes.ui, color: c.textMuted)),
                            ],
                          ],
                        ),
                      ),
                      const SizedBox(width: 8),
                      if (onDisk != null)
                        AppIconButton(
                          key: const Key('preview-open'),
                          icon: Icons.open_in_new_rounded,
                          tooltip: 'Open in its own app',
                          muted: true,
                          round: true,
                          onTap: () => unawaited(openPath(onDisk.path)),
                        ),
                      AppIconButton(
                        key: const Key('preview-close'),
                        icon: Icons.close,
                        tooltip: 'Close',
                        round: true,
                        onTap: () => Navigator.of(context).pop(),
                      ),
                    ],
                  ),
                ),
                Divider(height: 1, color: c.inputBorder),
                Expanded(
                  child: Stack(
                    children: [
                      Positioned.fill(
                        child: _PreviewBody(key: ValueKey(a.id), attachment: a, dataDir: widget.dataDir, side: several ? 56 : 20),
                      ),
                      if (several) ...[
                        Positioned(
                          left: 8,
                          top: 0,
                          bottom: 0,
                          child: Center(
                            child: AppIconButton(
                              key: const Key('preview-previous'),
                              icon: Icons.chevron_left_rounded,
                              tooltip: 'Previous',
                              look: IconButtonLook.outlined,
                              round: true,
                              onTap: () => _go(-1),
                            ),
                          ),
                        ),
                        Positioned(
                          right: 8,
                          top: 0,
                          bottom: 0,
                          child: Center(
                            child: AppIconButton(
                              key: const Key('preview-next'),
                              icon: Icons.chevron_right_rounded,
                              tooltip: 'Next',
                              look: IconButtonLook.outlined,
                              round: true,
                              onTap: () => _go(1),
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                if (several) ...[
                  Divider(height: 1, color: c.inputBorder),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(12, 8, 14, 8),
                    child: Row(
                      children: [
                        Expanded(
                          child: SingleChildScrollView(
                            scrollDirection: Axis.horizontal,
                            child: Row(
                              children: [
                                for (var i = 0; i < all.length; i++)
                                  Padding(
                                    padding: const EdgeInsets.only(right: 6),
                                    child: _PreviewChip(
                                      attachment: all[i],
                                      chosen: i == _index,
                                      onTap: () => setState(() => _index = i),
                                    ),
                                  ),
                              ],
                            ),
                          ),
                        ),
                        const SizedBox(width: 10),
                        Text(
                          '${_index + 1} of ${all.length}',
                          key: const Key('preview-position'),
                          style: TextStyle(fontSize: FontSizes.small, color: c.textMuted),
                        ),
                      ],
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

IconData _kindIcon(AttachmentKind kind) => switch (kind) {
  AttachmentKind.image => Icons.image_outlined,
  AttachmentKind.pdf => Icons.picture_as_pdf_outlined,
  AttachmentKind.text => Icons.description_outlined,
};

class _PreviewChip extends StatelessWidget {
  const _PreviewChip({required this.attachment, required this.chosen, required this.onTap});

  final ChatAttachment attachment;
  final bool chosen;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(999),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3),
        decoration: BoxDecoration(
          color: chosen ? c.selected : null,
          border: Border.all(color: c.inputBorder),
          borderRadius: BorderRadius.circular(999),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(_kindIcon(attachment.kind), size: 13, color: c.textSecondary),
            const SizedBox(width: 5),
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 160),
              child: Text(
                attachment.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: FontSizes.small, color: chosen ? c.text : c.textSecondary),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// What the preview shows of one attachment: its images, else a PDF's pages drawn from its file, else its text.
class _PreviewBody extends StatelessWidget {
  const _PreviewBody({super.key, required this.attachment, required this.dataDir, required this.side});

  final ChatAttachment attachment;
  final Directory? dataDir;

  /// Room on the left and right: wider when the arrows are there.
  final double side;

  @override
  Widget build(BuildContext context) {
    final a = attachment;
    if (a.imageParts.isNotEmpty) return _PreviewImages(attachment: a, dataDir: dataDir, side: side);
    final source = a.sourcePath == null ? null : File(a.sourcePath!);
    if (a.kind == AttachmentKind.pdf && source != null && source.existsSync()) {
      return _PreviewPdfPages(file: source, fallbackText: a.extractedText, side: side);
    }
    final text = a.extractedText;
    if (text == null || text.isEmpty) return const _PreviewNote('This file is no longer on the computer.');
    final ext = SupportedFormats.extensionOf(a.name);
    switch (SupportedFormats.classify(a.name)) {
      // (A chat from before spreadsheets were kept as tables has other text: it is shown as a document.)
      case SupportedFileCategory.officeXlsx || SupportedFileCategory.officeOdf when ext != 'odt' && ext != 'odp' && text.contains('\n| '):
        return PreviewTables(text: text, extension: ext, side: side);
      case SupportedFileCategory.officeXlsx ||
          SupportedFileCategory.officeDocx ||
          SupportedFileCategory.officePptx ||
          SupportedFileCategory.officeOdf ||
          SupportedFileCategory.ebookEpub:
        return _PreviewDocument(text: text, side: side);
      case SupportedFileCategory.plainText when ext == 'csv' || ext == 'tsv':
        return PreviewTables(text: text, extension: ext, side: side);
      case final category:
        return _PreviewText(text: text, code: category == SupportedFileCategory.plainText, side: side);
    }
  }
}

class _PreviewNote extends StatelessWidget {
  const _PreviewNote(this.text);

  final String text;

  @override
  Widget build(BuildContext context) => Center(
    child: Text(text, key: const Key('preview-note'), style: TextStyle(fontSize: FontSizes.ui, color: context.colors.textMuted)),
  );
}

class _PreviewImages extends StatelessWidget {
  const _PreviewImages({required this.attachment, required this.dataDir, required this.side});

  final ChatAttachment attachment;
  final Directory? dataDir;
  final double side;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final parts = attachment.imageParts;
    const missing = _PreviewNote('This file is no longer on the computer.');
    Widget image(AttachmentImagePart part) {
      final stored = part.data == null ? part.resolveFile(dataDir) : null;
      final provider = attachmentImage(part, dataDir);
      if (provider == null || (stored != null && !stored.existsSync())) return missing;
      return Image(image: provider, fit: BoxFit.contain, gaplessPlayback: true, errorBuilder: (_, _, _) => missing);
    }

    // One image: as large as fits. Several (tiles of a tall image, a PDF's pages): one under the other.
    if (parts.length == 1) {
      return Padding(padding: EdgeInsets.fromLTRB(side, 16, side, 16), child: Center(child: image(parts.first)));
    }
    final label = attachment.kind == AttachmentKind.pdf ? 'Page' : 'Part';
    return ListView(
      padding: EdgeInsets.fromLTRB(side, 12, side, 16),
      children: [
        for (var i = 0; i < parts.length; i++) ...[
          Padding(
            padding: const EdgeInsets.only(top: 6, bottom: 4),
            child: Text('$label ${i + 1} of ${parts.length}', style: TextStyle(fontSize: FontSizes.small, color: c.textMuted)),
          ),
          ClipRRect(borderRadius: BorderRadius.circular(8), child: image(parts[i])),
        ],
      ],
    );
  }
}

/// A PDF's pages drawn from its file (the first [_maxPages]); its text when they cannot be drawn.
class _PreviewPdfPages extends StatefulWidget {
  const _PreviewPdfPages({required this.file, required this.fallbackText, required this.side});

  final File file;
  final String? fallbackText;
  final double side;

  @override
  State<_PreviewPdfPages> createState() => _PreviewPdfPagesState();
}

class _PreviewPdfPagesState extends State<_PreviewPdfPages> {
  static const _maxPages = 30;
  List<ui.Image>? _pages;
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    unawaited(_draw());
  }

  Future<void> _draw() async {
    try {
      final pages = await FileAttachmentExtractor.renderPdfPages(
        path: widget.file.path,
        read: widget.file.readAsBytesSync,
        maxPages: _maxPages,
        maxSide: 1400,
      );
      if (!mounted) {
        for (final p in pages) {
          p.dispose();
        }
        return;
      }
      setState(() => _pages = pages);
    } on Object catch (_) {
      if (mounted) setState(() => _failed = true);
    }
  }

  @override
  void dispose() {
    for (final p in _pages ?? const <ui.Image>[]) {
      p.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final pages = _pages;
    if (_failed || (pages != null && pages.isEmpty)) {
      final text = widget.fallbackText;
      return text == null || text.isEmpty
          ? const _PreviewNote('The pages of this PDF could not be drawn.')
          : _PreviewText(text: text, code: false, side: widget.side);
    }
    if (pages == null) {
      return Center(
        child: SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2, color: c.textMuted)),
      );
    }
    return ListView(
      padding: EdgeInsets.fromLTRB(widget.side, 12, widget.side, 16),
      children: [
        for (var i = 0; i < pages.length; i++) ...[
          Padding(
            padding: const EdgeInsets.only(top: 6, bottom: 4),
            child: Text('Page ${i + 1}', style: TextStyle(fontSize: FontSizes.small, color: c.textMuted)),
          ),
          AspectRatio(
            aspectRatio: pages[i].width / pages[i].height,
            child: RawImage(image: pages[i], fit: BoxFit.contain),
          ),
        ],
        if (pages.length == _maxPages)
          Padding(
            padding: const EdgeInsets.only(top: 10),
            child: Text(
              'The first $_maxPages pages. Open it in its own app to see the rest.',
              style: TextStyle(fontSize: FontSizes.small, color: c.textMuted),
            ),
          ),
      ],
    );
  }
}

/// A document's text with its headings, lists and tables.
class _PreviewDocument extends StatelessWidget {
  const _PreviewDocument({required this.text, required this.side});

  final String text;
  final double side;

  @override
  Widget build(BuildContext context) => SingleChildScrollView(
    key: const Key('preview-document'),
    padding: EdgeInsets.fromLTRB(side, 16, side, 16),
    child: SizedBox(
      width: double.infinity,
      child: MarkdownView(
        text: text,
        style: TextStyle(fontSize: FontSizes.body, height: 1.5, color: context.colors.text),
      ),
    ),
  );
}

class _PreviewText extends StatelessWidget {
  const _PreviewText({required this.text, required this.code, required this.side});

  final String text;

  /// Code and plain text files show in a fixed-width font.
  final bool code;
  final double side;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return SingleChildScrollView(
      padding: EdgeInsets.fromLTRB(side, 16, side, 16),
      child: SelectableText(
        text,
        key: const Key('preview-text'),
        style: TextStyle(fontSize: FontSizes.ui, height: 1.5, color: c.text, fontFamily: code ? codeFont : null),
      ),
    );
  }
}
