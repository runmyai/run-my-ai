import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../state/chats.dart';
import '../state/context_ring.dart';
import '../theme.dart';
import 'buttons.dart';
import 'clicky.dart';

/// Shown under the breakdown rows when they are estimated rather than exact engine
/// counts.
const estimatedRowsLabel = 'Estimated counts';

/// The ring's colour by fill percent (the rounded percent the card shows): blue to 55%,
/// yellow to 80%, red above, in the command-output colours (outPass blue,
/// outWarn brown-yellow, outError red).
Color ringColorForPercent(int percent, AppColors c) =>
    percent <= 55 ? c.outPass : (percent <= 80 ? c.outWarn : c.outError);

/// The ring's arc: [fraction] of the circle in [color] over a [track] circle.
class RingPainter extends CustomPainter {
  const RingPainter({required this.fraction, required this.color, required this.track});

  final double fraction;
  final Color color;
  final Color track;

  @override
  void paint(Canvas canvas, Size size) {
    final radius = (math.min(size.width, size.height) - 3) / 2;
    final center = Offset(size.width / 2, size.height / 2);
    final arcRect = Rect.fromCircle(center: center, radius: radius);
    final trackPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.5
      ..color = track;
    canvas.drawArc(arcRect, 0, math.pi * 2, false, trackPaint);
    if (fraction <= 0) return;
    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.5
      ..strokeCap = StrokeCap.round
      ..color = color;
    canvas.drawArc(arcRect, -math.pi / 2, math.pi * 2 * fraction.clamp(0, 1), false, paint);
  }

  @override
  bool shouldRepaint(RingPainter old) => fraction != old.fraction || color != old.color || track != old.track;
}

/// Groups an integer with commas (`19,640`), as the card's token lines are written.
String groupedInt(int value) {
  final digits = value.abs().toString();
  final out = StringBuffer(value < 0 ? '-' : '');
  for (var i = 0; i < digits.length; i++) {
    if (i > 0 && (digits.length - i) % 3 == 0) out.write(',');
    out.write(digits[i]);
  }
  return out.toString();
}

/// The context ring above the message box, over the Send button. Pointing at it says how full the context is; a click
/// opens the whole card, floating right above the ring over the chat ([cardShift]: how far right of the ring's right
/// edge the card's right edge goes, to line up with the box). A click elsewhere closes it.
class ContextRing extends ConsumerStatefulWidget {
  const ContextRing({super.key, this.cardShift = 0});

  final double cardShift;

  /// The ring's width and height.
  static const size = 22.0;

  @override
  ConsumerState<ContextRing> createState() => _ContextRingState();
}

class _ContextRingState extends ConsumerState<ContextRing> {
  final _link = LayerLink();
  final _card = OverlayPortalController();
  final _group = Object();

  @override
  Widget build(BuildContext context) {
    final ring = ref.watch(contextRingProvider);
    final c = context.colors;
    final window = ring.window;
    final tokens = ring.tokens;
    final known = tokens != null && window != null && window > 0;
    final fraction = known ? (tokens / window).clamp(0.0, 1.0) : 0.0;
    final percent = known ? (tokens * 100 / window).round() : 0;
    final color = ringColorForPercent(percent, c);
    // (the card follows the state: opened and closed by the ring's click, a click elsewhere, a chat switch)
    if (ring.cardOpen != _card.isShowing) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        ref.read(contextRingProvider).cardOpen ? _card.show() : _card.hide();
      });
    }
    void close() {
      if (ref.read(contextRingProvider).cardOpen) ref.read(contextRingProvider.notifier).toggleCard();
    }

    return TapRegion(
      groupId: _group,
      onTapOutside: (_) => close(),
      child: CompositedTransformTarget(
        link: _link,
        child: OverlayPortal(
          controller: _card,
          overlayChildBuilder: (_) => CompositedTransformFollower(
            link: _link,
            targetAnchor: Alignment.topRight,
            followerAnchor: Alignment.bottomRight,
            offset: Offset(widget.cardShift, -8),
            child: Align(
              alignment: Alignment.bottomRight,
              child: TapRegion(
                groupId: _group,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 300),
                  child: const Material(type: MaterialType.transparency, child: ContextCard()),
                ),
              ),
            ),
          ),
          child: Semantics(
            button: true,
            label: known ? 'Context · $percent% full' : 'Context',
            child: Tooltip(
              message: known ? 'Context · $percent% full' : 'Context',
              waitDuration: const Duration(milliseconds: 300),
              child: Clicky.builder(
                key: const Key('context-ring'),
                radius: 11,
                onTap: () => ref.read(contextRingProvider.notifier).toggleCard(),
                builder: (context, s) => SizedBox(
                  width: ContextRing.size,
                  height: ContextRing.size,
                  child: CustomPaint(
                    painter: RingPainter(fraction: fraction.toDouble(), color: color, track: c.border),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// The ring's card: fill, totals, breakdown rows and
/// Compact now. Rows appear once the breakdown has been fetched; the earlier row only
/// after a compaction.
class ContextCard extends ConsumerWidget {
  const ContextCard({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final ring = ref.watch(contextRingProvider);
    final compacting = ring.compacting;
    final c = context.colors;
    final tokens = ring.tokens;
    final window = ring.window;
    if (tokens == null || window == null || window <= 0) return const SizedBox.shrink();
    final pct = (tokens * 100 / window).round();
    final rows = ring.rows;
    final labelStyle = TextStyle(fontSize: FontSizes.ui, color: c.textSecondary);
    final valueStyle = TextStyle(fontSize: FontSizes.ui, color: c.text, fontFeatures: const [FontFeature.tabularFigures()]);
    Widget row(String label, int value) => Padding(
          padding: const EdgeInsets.only(top: 3),
          child: Row(
            children: [
              Expanded(child: Text(label, style: labelStyle)),
              Text(groupedInt(value), style: valueStyle),
            ],
          ),
        );
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(
        color: c.inputFill,
        border: Border.all(color: c.inputBorder),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text('Context · $pct% full', style: TextStyle(fontSize: FontSizes.body, fontWeight: FontWeight.w600, color: c.text)),
          const SizedBox(height: 2),
          Text('${groupedInt(tokens)} of ${groupedInt(window)} tokens', style: labelStyle),
          if (rows != null) ...[
            const SizedBox(height: 6),
            row('Instructions and tools', rows.instructions),
            if (rows.earlier != null) row('Earlier part (compacted)', rows.earlier!),
            row('Chat', rows.chat),
            row('Files and command output', rows.files),
            if (!ring.exact)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(estimatedRowsLabel, style: TextStyle(fontSize: FontSizes.small, color: c.textMuted)),
              ),
          ],
          const SizedBox(height: 8),
          Align(
            alignment: Alignment.centerLeft,
            child: AppButton(
              key: const Key('context-compact'),
              label: !ring.compactQueued
                  ? 'Compact now'
                  : (ref.watch(chatsProvider.select((s) => s.replyingId == s.openId))
                      ? 'Compacts after this step'
                      : 'Compacts after the other chat'),
              dense: true,
              // (greyed out while the chat is too short for a compaction to help)
              onTap: (compacting || ring.compactQueued || tokens < window * compactFromShare)
                  ? null
                  : () => ref.read(contextRingProvider.notifier).requestCompact(),
            ),
          ),
        ],
      ),
    );
  }
}
