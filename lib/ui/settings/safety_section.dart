// Settings -> Safety: the line ("Used in Ask when needed.") and the
// sixteen switches, each Free or Asks; and Settings -> Always allowed:
// one row per entry with Remove, or the empty line.
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../state/safety.dart';
import '../../theme.dart';
import '../buttons.dart';

/// The sixteen switches (Ask when needed takes them; the other modes
/// override them, which the line above them says).
class SafetySection extends ConsumerWidget {
  const SafetySection({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = context.colors;
    final prefs = ref.watch(safetyProvider.select((s) => s.prefs.switches));
    final notifier = ref.read(safetyProvider.notifier);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('Used in Ask when needed.', style: TextStyle(fontSize: 13, color: c.textMuted)),
        const SizedBox(height: 12),
        for (var i = 0; i < 16; i++)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    safetySwitchLabels[i],
                    style: TextStyle(fontSize: 14, color: c.text),
                  ),
                ),
                OptionPill(
                  key: Key('safety-switch-${i + 1}-free'),
                  label: 'Free',
                  chosen: !prefs[i],
                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
                  onTap: () => notifier.setSwitch(i, asks: false),
                ),
                const SizedBox(width: 6),
                OptionPill(
                  key: Key('safety-switch-${i + 1}-asks'),
                  label: 'Asks',
                  chosen: prefs[i],
                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
                  onTap: () => notifier.setSwitch(i, asks: true),
                ),
              ],
            ),
          ),
      ],
    );
  }
}

/// The Always-allow list: kind-and-value rows with Remove, or the
/// settled empty line.
class AlwaysAllowedSection extends ConsumerWidget {
  const AlwaysAllowedSection({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = context.colors;
    final entries = ref.watch(safetyProvider.select((s) => s.prefs.alwaysAllow));
    final notifier = ref.read(safetyProvider.notifier);
    if (entries.isEmpty) {
      return Text('Nothing is always allowed yet.', style: TextStyle(fontSize: 14, color: c.textMuted));
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (var i = 0; i < entries.length; i++)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    '${entries[i].kind}: ${entries[i].value}',
                    style: TextStyle(fontSize: 14, color: c.text),
                  ),
                ),
                AppButton(
                  key: Key('always-remove-$i'),
                  label: 'Remove',
                  dense: true,
                  onTap: () => notifier.removeAlways(entries[i]),
                ),
              ],
            ),
          ),
      ],
    );
  }
}
