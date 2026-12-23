import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../state/prefs.dart';
import '../../state/sharing.dart';
import '../../system/open_url.dart';
import '../../theme.dart';
import '../buttons.dart';

/// The three choices, with what each is good for.
const shareChoiceTexts = {
  ShareChoice.performance: ('Performance data', 'helps us make models faster on PCs like yours'),
  ShareChoice.usage: ('Usage data', 'helps us decide which models and skills to work on next'),
  ShareChoice.crashes: ('Crash reports', 'help us fix problems you run into'),
};

const shareTitle = 'Help make Run My AI better';
const shareWhy =
    "People run it on all kinds of PCs, and we can't test them all. What you share shows us what to fix and what to make "
    "faster. It's anonymous. We don't see your chats or what you use your AI for.";
const shareLater = 'You can change this anytime in Settings.';

/// The three boxes of what may be shared: on the first start's screen ([large]) and in Settings.
class SharingChoices extends ConsumerWidget {
  const SharingChoices({super.key, this.large = false});

  final bool large;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = context.colors;
    final on = ref.watch(prefsProvider.select((p) => p.sharing));
    final size = large ? FontSizes.body : FontSizes.small;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (final MapEntry(key: choice, value: (name, why)) in shareChoiceTexts.entries)
          InkWell(
            key: Key('share-${choice.name}'),
            borderRadius: BorderRadius.circular(6),
            onTap: () => ref.read(prefsProvider.notifier).setSharing(choice, !on.contains(choice)),
            child: Padding(
              padding: EdgeInsets.symmetric(vertical: large ? 6 : 2),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  SizedBox.square(
                    dimension: large ? 20 : 16,
                    child: Transform.scale(
                      scale: large ? 0.9 : 0.75,
                      child: Checkbox(
                        value: on.contains(choice),
                        onChanged: (v) => ref.read(prefsProvider.notifier).setSharing(choice, v ?? false),
                        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        visualDensity: VisualDensity.compact,
                        activeColor: c.mainFill,
                        checkColor: c.mainText,
                        side: BorderSide(color: c.buttonBorder, width: 1.5),
                      ),
                    ),
                  ),
                  SizedBox(width: large ? 10 : 6),
                  Flexible(
                    child: Text.rich(
                      TextSpan(
                        children: [
                          TextSpan(text: '$name: ', style: TextStyle(color: large ? c.text : c.textSecondary, fontWeight: FontWeight.w500)),
                          TextSpan(text: why),
                        ],
                      ),
                      style: TextStyle(fontSize: size, color: large ? c.textSecondary : c.textMuted),
                    ),
                  ),
                ],
              ),
            ),
          ),
      ],
    );
  }
}

/// Settings' last lines: the choices, and what each sends for who wants to know.
class PrivacySection extends StatelessWidget {
  const PrivacySection({super.key});

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      const SharingChoices(),
      const SizedBox(height: 4),
      InkWell(
        key: const Key('whats-shared'),
        borderRadius: BorderRadius.circular(6),
        onTap: () => showDialog<void>(context: context, builder: (_) => const WhatsSharedDialog()),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 2),
          child: Text(
            "What's shared?",
            style: TextStyle(fontSize: FontSizes.small, color: context.colors.textMuted, decoration: TextDecoration.underline),
          ),
        ),
      ),
    ],
  );
}

/// What each choice sends.
const whatsShared = [
  (
    'Performance data',
    'Your processor, graphics card, memory and system. How fast a model loads, reads and writes, the memory it uses, and '
        "the engine's own measurements. Your benchmark results.",
  ),
  ('Usage data', 'The models and Store skills you download, the models you load, and whether you host one.'),
  ('Crash reports', 'What broke, with the technical log lines around it. Names of files and folders are taken out first.'),
];
const whatsSharedEnd = "All of it is sent under a random ID that isn't linked to you. We don't see your chats or what you use your AI for.";
const dailyCheckLine = 'Once a day, Run My AI checks for updates and counts that it was used.';

class WhatsSharedDialog extends StatelessWidget {
  const WhatsSharedDialog({super.key});

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    Text body(String text) => Text(text, style: TextStyle(fontSize: FontSizes.ui, height: 1.45, color: c.textSecondary));
    return AlertDialog(
      title: const Text("What's shared?"),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 460),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              for (final (name, what) in whatsShared) ...[
                Text(name, style: TextStyle(fontSize: FontSizes.ui, fontWeight: FontWeight.w500, color: c.text)),
                const SizedBox(height: 2),
                body(what),
                const SizedBox(height: 12),
              ],
              body(whatsSharedEnd),
              const SizedBox(height: 12),
              body(dailyCheckLine),
            ],
          ),
        ),
      ),
      actions: [
        AppButton(key: const Key('whats-shared-more'), label: 'The full list', onTap: () => openUrl('https://runmyai.org/data')),
        MainButton(label: 'Close', onTap: () => Navigator.pop(context)),
      ],
    );
  }
}
