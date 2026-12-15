// The permission card (the Allow card): one question at a time above the
// message box, its title and extra line word for word from the settled
// texts, buttons per mode (Ask when needed: Allow once / Always allow /
// Don't allow, with the footer under Always; Ask every time: Allow /
// Don't allow), and the no-safe-workspace card with its own buttons.
import 'package:flutter/material.dart';

import '../state/safety.dart';
import '../theme.dart';
import 'buttons.dart';

/// Buttons vary by kind and mode: the unboxed card has its own pair, an
/// administrator run never offers Always, and Ask every time never does.
bool _offersAlways(PermissionCard card, SafetyMode mode) =>
    !card.isUnboxed && card.kind != 'admin' && mode != SafetyMode.askEveryTime;

class PermissionCardWidget extends StatelessWidget {
  const PermissionCardWidget({
    super.key,
    required this.card,
    required this.mode,
    required this.modelName,
    required this.onDecision,
  });

  final PermissionCard card;

  /// The chat's mode now (the buttons follow it even if it changed while
  /// the card waited).
  final SafetyMode mode;

  /// The model's short name for the title (the settled `<Model>`).
  final String modelName;

  /// `allow_once`, `always` or `deny`.
  final void Function(String decision) onDecision;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final extra = permissionExtraLineFor(card);
    final always = _offersAlways(card, mode);
    final askedBy = card.commandLabel.trim().split('\n').first.trim();
    return Container(
      key: const Key('permission-card'),
      width: double.infinity,
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.fromLTRB(14, 10, 14, 10),
      decoration: BoxDecoration(
        color: c.inputFill,
        border: Border.all(color: c.inputBorder),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            permissionTitleFor(card, modelName),
            key: const Key('permission-title'),
            style: TextStyle(fontSize: 14, height: 1.4, color: c.text),
          ),
          if (extra != null)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(extra, key: const Key('permission-extra'), style: TextStyle(fontSize: 13, height: 1.4, color: c.textMuted)),
            ),
          if (askedBy.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                'Asked by: $askedBy',
                key: const Key('permission-asked-by'),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 13, height: 1.4, color: c.textMuted),
              ),
            ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              if (card.isUnboxed) ...[
                AppButton(key: const Key('permission-run'), label: 'Run it', onTap: () => onDecision('allow_once')),
                AppButton(key: const Key('permission-dont-run'), label: "Don't run", onTap: () => onDecision('deny')),
              ] else if (mode == SafetyMode.askEveryTime) ...[
                AppButton(key: const Key('permission-allow'), label: 'Allow', onTap: () => onDecision('allow_once')),
                AppButton(key: const Key('permission-deny'), label: "Don't allow", onTap: () => onDecision('deny')),
              ] else ...[
                AppButton(key: const Key('permission-allow-once'), label: 'Allow once', onTap: () => onDecision('allow_once')),
                if (always) AppButton(key: const Key('permission-always'), label: 'Always allow', onTap: () => onDecision('always')),
                AppButton(key: const Key('permission-deny'), label: "Don't allow", onTap: () => onDecision('deny')),
              ],
            ],
          ),
          if (always)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(
                'Applies to all chats. You can change this in Settings.',
                key: const Key('permission-footer'),
                style: TextStyle(fontSize: 12.5, color: c.textMuted),
              ),
            ),
        ],
      ),
    );
  }
}
