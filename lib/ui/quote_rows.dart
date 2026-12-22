import 'package:flutter/material.dart';

import '../data/quote_row.dart';
import '../theme.dart';
import 'buttons.dart';

/// The quoted words of [row] on one line: spaces and line breaks collapsed, cut where they are long.
String quoteLabel(QuoteRow row) {
  final one = row.quote.trim().replaceAll(RegExp(r'\s+'), ' ');
  return one.length <= 70 ? one : '${one.substring(0, 70).trimRight()}…';
}

/// One passage quoted from a reply, as a line: the quoted words and the user's comment. Pointing at it lights the
/// passage up in its reply ([onHover]); clicking it goes there ([onTap]).
///
/// With [onComment] it is a row of the message box: while the row is not [QuoteRow.saved] it holds a one-line field
/// for the comment and a Save button; saved, it is compact with an Edit button. Both have a Remove button. Without
/// [onComment] it is a row of a sent message, only to look at.
class QuoteRowLine extends StatefulWidget {
  const QuoteRowLine({
    super.key,
    required this.row,
    this.focus = false,
    this.onHover,
    this.onTap,
    this.onComment,
    this.onSave,
    this.onEdit,
    this.onRemove,
  });

  final QuoteRow row;

  /// Whether its comment field takes the cursor when the row is first drawn (a row just added).
  final bool focus;
  final void Function(bool inside)? onHover;
  final VoidCallback? onTap;
  final ValueChanged<String>? onComment;
  final VoidCallback? onSave;
  final VoidCallback? onEdit;
  final VoidCallback? onRemove;

  @override
  State<QuoteRowLine> createState() => _QuoteRowLineState();
}

class _QuoteRowLineState extends State<QuoteRowLine> {
  late final _comment = TextEditingController(text: widget.row.comment);
  final _commentFocus = FocusNode();

  @override
  void initState() {
    super.initState();
    if (widget.focus) WidgetsBinding.instance.addPostFrameCallback((_) => _commentFocus.requestFocus());
  }

  @override
  void didUpdateWidget(QuoteRowLine old) {
    super.didUpdateWidget(old);
    // (The row at this place may be another one now, after one above it was removed.)
    if (_comment.text != widget.row.comment) _comment.text = widget.row.comment;
  }

  @override
  void dispose() {
    _comment.dispose();
    _commentFocus.dispose();
    super.dispose();
  }

  Widget _button(Key key, IconData icon, String tooltip, VoidCallback? onTap) => AppIconButton(
    key: key,
    tooltip: tooltip,
    icon: icon,
    round: true,
    muted: true,
    size: 24,
    iconSize: 14,
    tooltipWait: const Duration(milliseconds: 1500),
    onTap: onTap,
  );

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final row = widget.row;
    final inBox = widget.onComment != null;
    final open = inBox && !row.saved;
    final quoted = Text(
      '“${quoteLabel(row)}”',
      key: const Key('quote-text'),
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: TextStyle(fontSize: FontSizes.ui, color: c.textSecondary, fontStyle: FontStyle.italic),
    );
    // Pointing at the quoted words (not at the field or the buttons) lights them up in the reply.
    final place = MouseRegion(
      cursor: widget.onTap == null ? MouseCursor.defer : SystemMouseCursors.click,
      onEnter: (_) => widget.onHover?.call(true),
      onExit: (_) => widget.onHover?.call(false),
      child: GestureDetector(key: const Key('quote-place'), behavior: HitTestBehavior.opaque, onTap: widget.onTap, child: quoted),
    );
    final comment = row.comment.trim().replaceAll(RegExp(r'\s+'), ' ');
    // One line, shortened when long; only then the user's own comment shows whole on pointing at it.
    final commentStyle = TextStyle(fontSize: FontSizes.ui, color: c.text);
    final said = LayoutBuilder(
      builder: (context, box) {
        final text = Text(
          comment,
          key: const Key('quote-comment-text'),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: commentStyle,
        );
        final painter = TextPainter(
          text: TextSpan(text: comment, style: DefaultTextStyle.of(context).style.merge(commentStyle)),
          maxLines: 1,
          textDirection: Directionality.of(context),
          textScaler: MediaQuery.textScalerOf(context),
        )..layout(maxWidth: box.maxWidth);
        final shortened = painter.didExceedMaxLines;
        painter.dispose();
        return shortened
            ? Tooltip(message: row.comment.trim(), waitDuration: const Duration(milliseconds: 500), child: text)
            : text;
      },
    );
    final words = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Flexible(child: place),
        if (comment.isNotEmpty) ...[const SizedBox(width: 8), Flexible(child: said)],
      ],
    );
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Container(
        padding: EdgeInsets.fromLTRB(10, inBox ? 2 : 3, inBox ? 2 : 10, inBox ? 2 : 3),
        decoration: BoxDecoration(color: c.text.withValues(alpha: 0.06), borderRadius: BorderRadius.circular(8)),
        child: !inBox
            ? words
            : LayoutBuilder(builder: (context, box) => Row(
                children: [
                  if (open) ...[
                    ConstrainedBox(
                      constraints: BoxConstraints(maxWidth: box.maxWidth * 0.4),
                      child: Row(mainAxisSize: MainAxisSize.min, children: [
                        Flexible(child: place),
                        Text(':', style: TextStyle(fontSize: FontSizes.ui, color: c.textSecondary)),
                      ]),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: TextField(
                        key: const Key('quote-comment'),
                        controller: _comment,
                        onChanged: (text) {
                          widget.onComment?.call(text);
                          setState(() {});   // (Save is offered once there is a comment)
                        },
                        onSubmitted: (_) {
                          if (_comment.text.trim().isNotEmpty) widget.onSave?.call();
                        },
                        focusNode: _commentFocus,
                        style: TextStyle(fontSize: FontSizes.ui, color: c.text),
                        cursorColor: c.text,
                        // (drawn as a field of its own: the place to type)
                        decoration: InputDecoration(
                          hintText: 'Your comment on this',
                          hintStyle: TextStyle(fontSize: FontSizes.ui, color: c.textMuted),
                          filled: true,
                          fillColor: c.inputFill,
                          border: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(6),
                            borderSide: BorderSide(color: c.inputBorder),
                          ),
                          enabledBorder: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(6),
                            borderSide: BorderSide(color: c.inputBorder),
                          ),
                          focusedBorder: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(6),
                            borderSide: BorderSide(color: c.textMuted),
                          ),
                          isDense: true,
                          contentPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 7),
                        ),
                      ),
                    ),
                    _button(const Key('quote-save'), Icons.check, 'Save', _comment.text.trim().isEmpty ? null : widget.onSave),
                  ] else ...[
                    Expanded(child: Align(alignment: Alignment.centerLeft, child: words)),
                    _button(const Key('quote-edit'), Icons.edit_outlined, 'Edit', widget.onEdit),
                  ],
                  _button(const Key('quote-remove'), Icons.close, 'Remove', widget.onRemove),
                ],
              )),
      ),
    );
  }
}
