import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

import '../theme.dart';
import 'clicky.dart';

/// A sent message's text: longer than [lines] lines, it shows only its first [lines] (the last one fading out),
/// with an arrow under it that opens it to its full length (growing downwards) and folds it again.
class FoldedText extends StatefulWidget {
  const FoldedText({
    super.key,
    required this.text,
    required this.plain,
    required this.style,
    required this.open,
    required this.onToggle,
    this.arrowKey,
  });

  /// As many lines as the message box shows while typing.
  static const lines = 8;

  /// The text as shown (selectable, maybe with search marks), and as plain text, to tell whether it is long.
  final Widget text;
  final String plain;
  final TextStyle style;

  final bool open;
  final VoidCallback onToggle;
  final Key? arrowKey;

  /// Selectable text keeps this much room at the right for its cursor.
  static const _cursorRoom = 3.0;

  @override
  State<FoldedText> createState() => _FoldedTextState();
}

class _FoldedTextState extends State<FoldedText> {
  /// What the text was last measured for, and what it measured: whether it is longer than [FoldedText.lines] lines, the
  /// height of those lines and of one line. (The page is built again with every piece of a reply; a long message is
  /// measured again only when its text, width, style, size or direction changes.)
  Object? _measuredFor;
  ({bool long, double folded, double line})? _measured;

  ({bool long, double folded, double line}) _measure(BuildContext context, double width) {
    final style = DefaultTextStyle.of(context).style.merge(widget.style);
    final direction = Directionality.of(context);
    final scaler = MediaQuery.textScalerOf(context);
    final key = (widget.plain, style, width, direction, scaler);
    if (key == _measuredFor) return _measured!;
    final painter = TextPainter(
      text: TextSpan(text: widget.plain, style: style),
      maxLines: FoldedText.lines,
      textDirection: direction,
      textScaler: scaler,
    )..layout(maxWidth: width - FoldedText._cursorRoom);
    final measured = (long: painter.didExceedMaxLines, folded: painter.height, line: painter.preferredLineHeight);
    painter.dispose();
    _measuredFor = key;
    return _measured = measured;
  }

  @override
  Widget build(BuildContext context) {
    final text = widget.text, open = widget.open;
    return LayoutBuilder(builder: (context, box) {
      final (:long, :folded, :line) = _measure(context, box.maxWidth);
      if (!long) return text;
      final c = context.colors;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.end,
        mainAxisSize: MainAxisSize.min,
        children: [
          AnimatedSize(
            duration: const Duration(milliseconds: 200),
            curve: Curves.easeOutCubic,
            alignment: Alignment.topCenter,
            child: ClipRect(
              child: ShaderMask(
                // Folded, the last line fades out.
                shaderCallback: (rect) => LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [Colors.white, Colors.white, open ? Colors.white : Colors.white.withValues(alpha: 0)],
                  stops: [0, open ? 1 : ((rect.height - line) / rect.height).clamp(0.0, 1.0), 1],
                ).createShader(rect),
                blendMode: BlendMode.dstIn,
                child: ConstrainedBox(
                  constraints: BoxConstraints(maxHeight: open ? double.infinity : folded),
                  child: OverflowBox(
                    fit: OverflowBoxFit.deferToChild,
                    alignment: Alignment.topCenter,
                    maxHeight: double.infinity,
                    child: text,
                  ),
                ),
              ),
            ),
          ),
          Tooltip(
            message: open ? 'Show less' : 'Show more',
            waitDuration: const Duration(milliseconds: 400),
            excludeFromSemantics: true,
            child: Clicky(
              key: widget.arrowKey,
              radius: 13,
              label: open ? 'Show less' : 'Show more',
              onTap: widget.onToggle,
              child: SizedBox(
                width: 26,
                height: 26,
                child: AnimatedRotation(
                  turns: open ? 0.5 : 0,
                  duration: const Duration(milliseconds: 200),
                  curve: Curves.easeOutCubic,
                  child: Icon(Icons.keyboard_arrow_down, size: 20, color: c.textSecondary),
                ),
              ),
            ),
          ),
        ],
      );
    });
  }
}
