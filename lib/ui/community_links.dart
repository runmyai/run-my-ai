import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../state/chats.dart';
import '../state/prefs.dart';
import '../system/open_url.dart';
import '../theme.dart';
import 'buttons.dart';
import 'corner_card.dart';

const starUsLabel = 'Star us on GitHub';
const starUsUrl = 'https://github.com/runmyai/run-my-ai';
const discordUrl = 'https://discord.gg/BfpvUFp58';
const sponsorUrl = 'https://github.com/sponsors/HarinManiK';

/// The project's accounts, as (name, address) pairs; the About and Community pages show them in this order.
const communityLinks = [
  ('GitHub', 'https://github.com/runmyai'),
  ('Discord', discordUrl),
  ('YouTube', 'https://www.youtube.com/@RunMyAI'),
  ('X', 'https://x.com/runmyai7'),
  ('LinkedIn', 'https://www.linkedin.com/company/run-my-ai'),
  ('Hugging Face', 'https://huggingface.co/runmyai'),
];

/// Opens a link in the browser (replaced in tests, which must not start one).
final linkOpenerProvider = Provider<Future<bool> Function(String)>((_) => openUrl);

const starCardText = 'Enjoying Run My AI? Star us on GitHub';

/// RMAI_SHOW_STAR_CARD=1: the star card shows at every start, whatever was counted or saved, for looking at its design.
final starCardForcedProvider = Provider<bool>((_) => Platform.environment['RMAI_SHOW_STAR_CARD'] == '1');

/// The star card was closed in this session.
class _StarClosedNotifier extends Notifier<bool> {
  @override
  bool build() => false;

  void close() => state = true;
}

final _starClosedProvider = NotifierProvider<_StarClosedNotifier, bool>(_StarClosedNotifier.new);

/// The star card shows: after the [starCardAfter]th finished reply ever until one of its buttons closes it for good,
/// and never while a reply is written.
final starCardProvider = Provider<bool>((ref) {
  if (ref.watch(_starClosedProvider) || ref.watch(chatsProvider.select((s) => s.replyingId != null))) return false;
  if (ref.watch(starCardForcedProvider)) return true;
  final (count, closed) = ref.watch(prefsProvider.select((p) => (p.starReplies, p.starCardClosed)));
  return !closed && count >= starCardAfter;
});

/// A small quiet card asking for a GitHub star, shown once (see [starCardProvider]).
class StarCard extends ConsumerWidget {
  const StarCard({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (!ref.watch(starCardProvider)) return const SizedBox.shrink();
    final c = context.colors;
    void close() {
      ref.read(_starClosedProvider.notifier).close();
      if (!ref.read(starCardForcedProvider)) ref.read(prefsProvider.notifier).closeStarCard();
    }

    return CornerCard(
      id: 'star-card',
      onClose: close,
      button: MainButton(
        key: const Key('star-card-star'),
        label: 'Star on GitHub',
        dense: true,
        onTap: () {
          ref.read(linkOpenerProvider)(starUsUrl);
          close();
        },
      ),
      child: Text(starCardText, style: TextStyle(fontSize: FontSizes.ui, height: 1.4, color: c.textSecondary)),
    );
  }
}

/// A monochrome picture from assets/social, in [color].
class SocialIcon extends StatelessWidget {
  const SocialIcon(this.name, {super.key, required this.color, this.size = 16});

  final String name;
  final Color color;
  final double size;

  @override
  Widget build(BuildContext context) => Image.asset(
    'assets/social/$name.png',
    width: size,
    height: size,
    color: color,
    filterQuality: FilterQuality.medium,
  );
}
