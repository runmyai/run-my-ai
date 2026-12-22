import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/models.dart';
import '../state/prefs.dart';
import '../theme.dart';
import 'buttons.dart';
import 'menu_panel.dart';

/// A thinking level as the menu and the tooltip show it ('xhigh' keeps the model's own name).
String thinkingLabel(String choice) => switch (choice) {
  'off' => 'Off',
  'on' => 'On',
  'xhigh' => 'XHigh',
  _ when choice.isEmpty => choice,
  _ => choice[0].toUpperCase() + choice.substring(1),
};

/// The bulb: whether [model] thinks before it answers, and how much. A model with levels fills it a part per level
/// (the base, then a third of the rest per level of three: XHigh all of it) and picks them from a menu; a model with only on / off switches with a
/// click; a model that always thinks shows it lit, and says so. Each model keeps its own choice; a change applies
/// from the next reply.
class ThinkingToggle extends ConsumerWidget {
  const ThinkingToggle({super.key, required this.model});

  final CatalogModel model;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final choice = ref.watch(prefsProvider.select((p) => p.thinkingChoice(model)));
    final levels = model.thinkingLevels;
    final canChoose = model.thinking == ModelThinking.optional;
    final on = choice != 'off';
    // The bottom tenth (the base) fills at the lowest level already; the rest a part per level.
    final fill = levels.contains(choice) ? 0.1 + 0.9 * (levels.indexOf(choice) + 1) / levels.length : null;
    final tooltip = !canChoose
        ? 'This model thinks before it answers.'
        : levels.isNotEmpty
        ? 'Thinking: ${thinkingLabel(choice)}. Click to change.'
        : on
        ? 'Thinking is on. Click to turn it off.'
        : 'Thinking is off. Click to turn it on.';
    final prefs = ref.read(prefsProvider.notifier);
    Widget bulb(VoidCallback? onTap) => AppIconButton(
      key: const Key('thinking-toggle'),
      tooltip: tooltip,
      icon: fill != null ? Icons.lightbulb_outline : (on ? Icons.lightbulb : Icons.lightbulb_outline),
      filled: fill,
      filledIcon: Icons.lightbulb,
      round: true,
      muted: !on,
      keepIconColor: true,
      size: 28,
      iconSize: 16,
      tooltipWait: const Duration(milliseconds: 1500),
      onTap: onTap,
    );

    // Quiet at rest: only the bulb; a soft round background comes under the pointer, when it can be switched.
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: !canChoose
          ? bulb(null)
          : levels.isEmpty
          ? bulb(() => prefs.setThinking(model.id, on ? 'off' : 'on'))
          : MenuAnchor(
              style: bareMenuStyle,
              alignmentOffset: const Offset(0, 4),
              clipBehavior: Clip.none,
              menuChildren: [
                Builder(
                  builder: (context) {
                    final c = context.colors;
                    return MenuPanel(
                      color: c.inputFill,
                      border: c.inputBorder,
                      elevation: 2,
                      padding: const EdgeInsets.symmetric(vertical: 6),
                      children: [
                        for (final option in ['off', ...levels])
                          MenuItemButton(
                            key: Key('thinking-$option'),
                            onPressed: () => prefs.setThinking(model.id, option),
                            trailingIcon: option == choice ? Icon(Icons.check, size: 14, color: c.text) : null,
                            child: Padding(
                              padding: const EdgeInsets.symmetric(vertical: 2, horizontal: 4),
                              child: Text(
                                thinkingLabel(option),
                                style: TextStyle(
                                  fontSize: FontSizes.ui,
                                  fontWeight: option == choice ? FontWeight.w600 : FontWeight.w500,
                                  color: c.text,
                                ),
                              ),
                            ),
                          ),
                      ],
                    );
                  },
                ),
              ],
              builder: (context, menu, _) => bulb(() => menu.isOpen ? menu.close() : menu.open()),
            ),
    );
  }
}
