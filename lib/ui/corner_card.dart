import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../state/first_run.dart';
import '../state/user_message.dart';
import '../theme.dart';
import 'buttons.dart';
import 'community_links.dart';

/// A small quiet card in the page's bottom right corner, with a way to close it and at most one button; it rises into
/// place from a little below while it fades in. [id] begins the keys of its parts.
class CornerCard extends StatelessWidget {
  const CornerCard({super.key, required this.id, required this.onClose, required this.child, this.button});

  final String id;
  final VoidCallback onClose;
  final Widget child;
  final Widget? button;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: 0, end: 1),
      duration: const Duration(milliseconds: 420),
      curve: Curves.easeOutCubic,
      builder: (context, t, child) => Opacity(
        opacity: t,
        child: Transform.translate(offset: Offset(0, 28 * (1 - t)), child: child),
      ),
      child: Container(
        key: Key(id),
        width: 290,
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: c.inputFill,
          border: Border.all(color: c.inputBorder),
          borderRadius: BorderRadius.circular(12),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Tooltip(
                  message: 'Close',
                  child: InkWell(
                    key: Key('$id-close'),
                    mouseCursor: SystemMouseCursors.click,
                    borderRadius: BorderRadius.circular(10),
                    onTap: onClose,
                    child: Padding(
                      padding: const EdgeInsets.all(2),
                      child: Icon(Icons.close, size: 15, semanticLabel: 'Close', color: c.textMuted),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(child: child),
              ],
            ),
            if (button case final button?) ...[const SizedBox(height: 12), button],
          ],
        ),
      ),
    );
  }
}

/// What the corner shows: our message to everyone, else (in a chat) the one-time star card.
class CornerCards extends ConsumerWidget {
  const CornerCards({super.key, this.star = false});

  final bool star;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final message = ref.watch(userMessageProvider);
    // (not over the first screens)
    if (message == null || ref.watch(firstRunProvider.select((f) => f.setupOpen))) {
      return star ? const StarCard() : const SizedBox.shrink();
    }
    final c = context.colors, close = ref.read(userMessageProvider.notifier).close;
    return CornerCard(
      // (a newer message comes in like a new card)
      key: ValueKey(message.sent),
      id: 'user-message',
      onClose: close,
      button: message.button.isEmpty
          ? null
          : MainButton(
              key: const Key('user-message-button'),
              label: message.button,
              dense: true,
              onTap: () {
                ref.read(linkOpenerProvider)(message.link);
                close();
              },
            ),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxHeight: 260),
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (message.title.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(bottom: 4),
                  child: Text(
                    message.title,
                    style: TextStyle(fontSize: FontSizes.ui, height: 1.4, fontWeight: FontWeight.w600, color: c.text),
                  ),
                ),
              Text(message.text, style: TextStyle(fontSize: FontSizes.ui, height: 1.4, color: c.textSecondary)),
            ],
          ),
        ),
      ),
    );
  }
}
