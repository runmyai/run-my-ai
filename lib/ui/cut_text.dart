import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../theme.dart';

/// Where a cut title's card goes: just past the sidebar's right edge, level with the chat's row, kept inside the
/// window. (A title ends 46 before that edge: the row's menu button and paddings.)
Offset rightOfRow(TooltipPositionContext p) {
  const edge = 8.0;
  final x = p.target.dx + p.targetSize.width / 2 + 46 + edge;
  final y = p.target.dy - p.tooltipSize.height / 2;
  return Offset(
    x.clamp(edge, math.max(edge, p.overlaySize.width - p.tooltipSize.width - edge)),
    y.clamp(edge, math.max(edge, p.overlaySize.height - p.tooltipSize.height - edge)),
  );
}

/// A title on one line, cut with "…" when it does not fit; then, held under the pointer a moment, a card shows all of it.
class CutTitle extends StatelessWidget {
  const CutTitle(this.text, {super.key, required this.full, this.style, this.place});

  final InlineSpan text;

  /// The whole title, for the card.
  final String full;
  final TextStyle? style;

  /// Where the card goes (null: under the text).
  final TooltipPositionDelegate? place;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(builder: (context, box) {
      final title = Text.rich(text, style: style, maxLines: 1, overflow: TextOverflow.ellipsis);
      final painter = TextPainter(
        text: TextSpan(style: DefaultTextStyle.of(context).style.merge(style), children: [text]),
        maxLines: 1,
        textDirection: Directionality.of(context),
        textScaler: MediaQuery.textScalerOf(context),
      )..layout(maxWidth: box.maxWidth);
      final cut = painter.didExceedMaxLines;
      painter.dispose();
      if (!cut) return title;
      final c = context.colors;
      return Tooltip(
        message: full,
        waitDuration: const Duration(milliseconds: 500),
        positionDelegate: place,
        constraints: const BoxConstraints(maxWidth: 380),
        margin: EdgeInsets.zero,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        textStyle: TextStyle(fontSize: FontSizes.ui, height: 1.35, color: c.text),
        decoration: BoxDecoration(
          color: c.inputFill,
          border: Border.all(color: c.inputBorder),
          borderRadius: BorderRadius.circular(8),
          boxShadow: [BoxShadow(color: c.shadow.withValues(alpha: c.shadow.a * 0.5), blurRadius: 10, offset: const Offset(0, 2))],
        ),
        child: title,
      );
    });
  }
}
