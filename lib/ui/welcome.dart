import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../state/prefs.dart';
import '../state/providers.dart';
import '../state/first_run.dart';
import '../state/section.dart';
import '../state/sharing.dart';
import '../theme.dart';
import 'buttons.dart';
import 'engine_setup.dart';
import 'settings/privacy_section.dart';
import 'title_bar.dart';

/// The app, with the first start over it: the welcome screen, then the engine step (unless an engine is already
/// there), then the main window, one at a time. The window's top row stays usable.
class FirstRunGate extends ConsumerStatefulWidget {
  const FirstRunGate({super.key, required this.child});

  final Widget child;

  @override
  ConsumerState<FirstRunGate> createState() => _FirstRunGateState();
}

class _FirstRunGateState extends ConsumerState<FirstRunGate> {
  /// The welcome is through: what to share comes next.
  var _sharing = false;

  @override
  void initState() {
    super.initState();
    // The app was closed in the engine step last time: the step comes back, as the app has no engine yet.
    final f = ref.read(firstRunProvider);
    if (f.welcomeShown && f.setupOpen) WidgetsBinding.instance.addPostFrameCallback((_) => _afterWelcome());
    // An app that was set up before (an update brought the assistant's tools, or something went missing): the setup
    // step comes back for what is missing.
    if (f.welcomeShown && !f.setupOpen) {
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        if (await _setupMissing() && mounted) await showEngineSetup(context, firstStart: true);
        if (mounted) ref.read(firstRunProvider.notifier).setupDone();
      });
    }
  }

  /// Whether the harness still needs something (the assistant's tools, Python, Git), once the setup has looked.
  Future<bool> _setupMissing() async {
    final setup = ref.read(harnessManagerProvider)?.setup;
    if (setup == null) return false;
    for (var i = 0; i < 50 && setup.value.checking; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    return !setup.value.complete;
  }

  /// The setup step if the engine or anything the harness needs is missing, then the chat section of the main window.
  Future<void> _afterWelcome() async {
    final missing = await _setupMissing();
    if (!mounted) return;
    if (missing || engineMissing(ref)) {
      await showEngineSetup(context, firstStart: true);
    }
    if (!mounted) return;
    ref.read(sectionProvider.notifier).select(Section.chat);
    ref.read(firstRunProvider.notifier).setupDone();
  }

  @override
  Widget build(BuildContext context) {
    final f = ref.watch(firstRunProvider);
    final cover = !f.welcomeShown || f.setupOpen;
    return Stack(
      children: [
        ExcludeFocus(excluding: cover, child: widget.child),
        if (cover)
          Positioned.fill(
            top: titleBarHeight,
            // Behind the engine step a plain page, so the main window first shows when it can be used.
            child: f.welcomeShown
                ? Material(color: context.colors.page)
                : _sharing
                ? _Sharing(
                    onContinue: () {
                      ref.read(firstRunProvider.notifier).welcomeDone();
                      _afterWelcome();
                    },
                  )
                : _Welcome(onStart: () => setState(() => _sharing = true)),
          ),
      ],
    );
  }
}

class _Welcome extends StatelessWidget {
  const _Welcome({required this.onStart});

  final VoidCallback onStart;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Material(
      key: const Key('welcome'),
      color: c.page,
      child: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 580),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    // The app's mark, as in the window's top row, about as tall as the title's capitals and ascenders.
                    Image.asset(
                      c.isLight ? 'assets/logo/mark-light.png' : 'assets/logo/mark-dark.png',
                      height: 26,
                      filterQuality: FilterQuality.medium,
                    ),
                    const SizedBox(width: 12),
                    Flexible(
                      child: Text(
                        'Welcome to Run My AI',
                        style: TextStyle(fontSize: FontSizes.display, fontWeight: FontWeight.w600, color: c.text),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 14),
                Text(
                  'Simple, private, fast and models beyond your memory. This is an early version, getting better every '
                  "week. We're here to provide you the best local AI experience. We'd love to hear from you anytime.",
                  style: TextStyle(
                    fontSize: FontSizes.heading,
                    height: 1.5,
                    color: Color.lerp(c.textSecondary, c.text, 0.6),
                  ),
                ),
                const SizedBox(height: 28),
                MainButton(
                  key: const Key('welcome-start'),
                  label: 'Get started',
                  autofocus: true,
                  padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 6),
                  onTap: onStart,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// What may be shared: nothing until the user ticks it.
class _Sharing extends ConsumerWidget {
  const _Sharing({required this.onContinue});

  final VoidCallback onContinue;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = context.colors;
    final all = ref.watch(prefsProvider.select((p) => p.sharing.length == ShareChoice.values.length));
    const padding = EdgeInsets.symmetric(horizontal: 22, vertical: 6);
    return Material(
      key: const Key('welcome-sharing'),
      color: c.page,
      child: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 580),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  shareTitle,
                  style: TextStyle(fontSize: FontSizes.display, fontWeight: FontWeight.w600, color: c.text),
                ),
                const SizedBox(height: 14),
                Text(
                  shareWhy,
                  style: TextStyle(
                    fontSize: FontSizes.heading,
                    height: 1.5,
                    color: Color.lerp(c.textSecondary, c.text, 0.6),
                  ),
                ),
                const SizedBox(height: 22),
                const SharingChoices(large: true),
                const SizedBox(height: 26),
                Wrap(
                  spacing: 10,
                  runSpacing: 10,
                  children: [
                    // (one click shares everything and goes on)
                    if (!all) ...[
                      MainButton(
                        key: const Key('share-all'),
                        label: 'Select all',
                        padding: padding,
                        onTap: () {
                          ref.read(prefsProvider.notifier).shareAll();
                          onContinue();
                        },
                      ),
                      AppButton(
                        key: const Key('share-continue'),
                        label: 'Continue',
                        padding: padding,
                        onTap: onContinue,
                      ),
                    ] else
                      MainButton(
                        key: const Key('share-continue'),
                        label: 'Continue',
                        padding: padding,
                        onTap: onContinue,
                      ),
                  ],
                ),
                const SizedBox(height: 18),
                Text(
                  shareLater,
                  style: TextStyle(fontSize: FontSizes.small, color: c.textMuted),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
