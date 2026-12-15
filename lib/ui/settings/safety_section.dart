// Settings -> Safety: the line ("Used in Ask when needed.") and the
// sixteen switches, each Free or Asks; and Settings -> Always allowed:
// one row per entry with Remove, or the empty line.
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../state/safety.dart';
import '../../theme.dart';
import '../buttons.dart';

/// The offline switch and the sixteen switches (Ask when needed takes
/// the switches; the other modes override them, which the line above
/// them says).
class SafetySection extends ConsumerWidget {
  const SafetySection({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = context.colors;
    final prefs = ref.watch(safetyProvider.select((s) => s.prefs.switches));
    final offline = ref.watch(safetyProvider.select((s) => s.prefs.offline));
    final notifier = ref.read(safetyProvider.notifier);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        InkWell(
          key: const Key('safety-offline'),
          borderRadius: BorderRadius.circular(6),
          onTap: () => notifier.setOffline(!offline),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SizedBox.square(
                dimension: 16,
                child: Transform.scale(
                  scale: 0.75,
                  child: Checkbox(
                    value: offline,
                    onChanged: (v) => notifier.setOffline(v ?? false),
                    materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    visualDensity: VisualDensity.compact,
                    activeColor: c.mainFill,
                    checkColor: c.mainText,
                    side: BorderSide(color: c.buttonBorder, width: 1.5),
                  ),
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('Offline mode', style: TextStyle(fontSize: 14, color: c.text)),
                    Text(
                      'Nothing in Run My AI reaches the internet. Things on this computer still work.',
                      style: TextStyle(fontSize: 12.5, height: 1.4, color: c.textMuted),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 16),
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
        AppButton(
          key: const Key('always-remove-all'),
          label: 'Remove all',
          dense: true,
          onTap: () async {
            final confirmed = await showDialog<bool>(
              context: context,
              builder: (context) => AlertDialog(
                title: const Text('Remove everything from Always allowed?'),
                content: const Text('The model will ask again for each of these.'),
                actions: [
                  AppButton(
                    key: const Key('always-remove-all-cancel'),
                    label: 'Cancel',
                    dense: true,
                    onTap: () => Navigator.pop(context, false),
                  ),
                  AppButton(
                    key: const Key('always-remove-all-confirm'),
                    label: 'Remove all',
                    dense: true,
                    onTap: () => Navigator.pop(context, true),
                  ),
                ],
              ),
            );
            if (confirmed == true) notifier.removeAllAlways();
          },
        ),
      ],
    );
  }
}
