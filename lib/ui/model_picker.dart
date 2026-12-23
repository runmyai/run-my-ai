import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../backend/backend.dart';
import '../data/models.dart';
import '../engine/commands.dart';
import '../state/benchmark.dart';
import '../state/chats.dart';
import '../state/context_ring.dart';
import '../state/library.dart';
import '../state/providers.dart';
import '../state/section.dart';
import '../state/serve.dart';
import '../system/open_url.dart';
import '../theme.dart';
import 'watch_listenable.dart';
import 'buttons.dart';
import 'clicky.dart';
import 'menu_panel.dart';

/// The model picker at the top of the chat: only downloaded models, the context length and, while a model is loaded, a
/// button that unloads it.
class ModelPicker extends ConsumerWidget {
  const ModelPicker({super.key, this.showContext = true});

  final bool showContext;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = context.colors;
    final library = ref.watch(libraryProvider);
    final files = ref.watch(catalogFilesProvider);
    final picked = ref.watch(shownModelProvider);
    final downloaded = [for (final id in library.downloaded) ?files[id]];
    void toStore() => ref.read(sectionProvider.notifier).select(Section.store);

    if (picked == null) {
      return _Lift(
        onTap: toStore,
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          Icon(Icons.storefront_outlined, size: 18, color: c.text),
          const SizedBox(width: 8),
          Text('Get a model from the Store', style: TextStyle(fontSize: FontSizes.body, color: c.text)),
        ]),
      );
    }

    final modelMenu = MenuAnchor(
      style: bareMenuStyle,
      clipBehavior: Clip.none,
      menuChildren: [
        MenuPanel(
          color: c.inputFill,
          border: c.inputBorder,
          elevation: 2,
          shadowColor: Theme.of(context).shadowColor,
          padding: const EdgeInsets.symmetric(vertical: 8),
          children: [
            for (final e in downloaded)
              MenuItemButton(
                onPressed: () => ref.read(chatsProvider.notifier).pickModel(e.file.id),
                trailingIcon: e.file.id == picked.file.id ? Icon(Icons.check, size: 16, color: c.text) : null,
                child: _Label(name: e.model.name, quantization: e.file.quantization),
              ),
            const Divider(height: 1),
            MenuItemButton(
              onPressed: toStore,
              child: Text('Get more in the Store', style: TextStyle(fontSize: FontSizes.body, color: c.textSecondary)),
            ),
          ],
        ),
      ],
      builder: (context, menu, _) => _Lift(
        raised: menu.isOpen,
        onTap: () => menu.isOpen ? menu.close() : menu.open(),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          _Label(name: picked.model.name, quantization: picked.file.quantization, bold: true),
          const SizedBox(width: 4),
          Icon(Icons.keyboard_arrow_down, size: 18, color: c.textMuted),
        ]),
      ),
    );
    if (!showContext) return modelMenu;
    return Row(mainAxisSize: MainAxisSize.min, children: [modelMenu, const SizedBox(width: 4), const _ContextPicker(), const UnloadButton()]);
  }
}

/// Unloads the model while one is loaded, giving back its memory; the next message loads it again. Not there while nothing
/// is loaded, a model is hosted or a benchmark runs (their own Stop unloads it); greyed while a reply is being written.
class UnloadButton extends ConsumerWidget {
  const UnloadButton({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final backend = ref.watch(backendProvider);
    if (backend is! EngineControl) return const SizedBox.shrink();
    final control = backend as EngineControl;
    if (ref.watch(serveProvider.select((s) => s.busy)) || ref.watch(benchmarkProvider.select((s) => s.running))) {
      return const SizedBox.shrink();
    }
    final replying = ref.watch(chatsProvider.select((s) => s.replyingId != null));
    return ValueListenableBuilder<EngineState>(
      valueListenable: listenableOf(control.engineState),
      builder: (context, engine, _) => engine.phase != EnginePhase.ready
          ? const SizedBox.shrink()
          : Padding(
              padding: const EdgeInsets.only(left: 4),
              child: AppIconButton(
                key: const Key('unload-model'),
                icon: Icons.eject_outlined,
                tooltip: replying ? 'The model is replying. Stop the reply first.' : 'Unload the model',
                size: 30,
                iconSize: 17,
                onTap: replying ? null : control.stopEngine,
              ),
            ),
    );
  }
}

/// The context length of the chat, next to the model: only the lengths the model can run with.
class _ContextPicker extends ConsumerWidget {
  const _ContextPicker();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = context.colors;
    final shown = ref.watch(shownContextProvider);
    if (shown == null) return const SizedBox.shrink();
    final tokens = ref.watch(contextRingProvider.select((r) => r.tokens)) ?? 0;
    // (the chat's own length stays: it is compacted there)
    bool tooLong(int length) => length != shown.value && tokens >= length * compactsAtShare;
    return MenuAnchor(
      style: bareMenuStyle,
      clipBehavior: Clip.none,
      menuChildren: [
        MenuPanel(
          color: c.inputFill,
          border: c.inputBorder,
          elevation: 2,
          shadowColor: Theme.of(context).shadowColor,
          padding: const EdgeInsets.symmetric(vertical: 8),
          children: [
            for (final length in shown.options)
              Tooltip(
                message: tooLong(length) ? 'This chat is too long for ${contextLabel(length)}. Compact it first.' : '',
                child: MenuItemButton(
                  key: Key('context-$length'),
                  onPressed: tooLong(length) ? null : () => ref.read(chatsProvider.notifier).pickContext(length),
                  trailingIcon: length == shown.value ? Icon(Icons.check, size: 16, color: c.text) : null,
                  child: SizedBox(
                    width: 56,
                    child: Text(
                      contextLabel(length),
                      style: TextStyle(fontSize: FontSizes.body, color: tooLong(length) ? c.textMuted : c.text),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ],
      builder: (context, menu, _) => _Lift(
        key: const Key('context-picker'),
        raised: menu.isOpen,
        onTap: () => menu.isOpen ? menu.close() : menu.open(),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          Text(contextLabel(shown.value), style: TextStyle(fontSize: FontSizes.body, color: c.textSecondary)),
          const SizedBox(width: 4),
          Icon(Icons.keyboard_arrow_down, size: 18, color: c.textMuted),
        ]),
      ),
    );
  }
}

/// Opens a folder in the computer's file manager (tests give their own).
@visibleForTesting
Future<bool> Function(String path) openWorkFolder = openPath;

/// The folder a Projects chat works in, next to the context length: its name, and a click opens it in the file manager.
/// A new chat shows the folder picked for it, and nothing while none is; a chat started without one says "Default
/// folder" (its own folder in the chats folder). It gives way in a narrow window: the name is cut.
class WorkFolder extends ConsumerWidget {
  const WorkFolder({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final (kind, info, picked) = ref.watch(
      chatsProvider.select((s) => (s.kind, s.openId == null ? null : s.byId(s.openId), s.openId == null ? s.newChatFolders.main : null)),
    );
    ref.watch(foldersProvider); // (the chats folder can be moved)
    final String? path = info != null
        ? (info.kind == ChatKind.code ? ref.read(chatsProvider.notifier).workFolderOf(info) : null)
        : (kind == ChatKind.code ? picked : null);
    if (path == null) return const SizedBox.shrink();
    final name = info != null && info.mainFolder == null ? 'Default folder' : folderNameOf(path);

    Future<void> open() async {
      final messenger = ScaffoldMessenger.maybeOf(context);
      if (!await openWorkFolder(path)) messenger?.showSnackBar(SnackBar(content: Text("Couldn't open $path")));
    }

    return _GivesWay(
      child: Padding(
        padding: const EdgeInsets.only(left: 4),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 280),
          child: Tooltip(
            message: path,
            child: _Lift(
              key: const Key('work-folder'),
              onTap: () => unawaited(open()),
              child: Text(
                name,
                maxLines: 1,
                softWrap: false,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: FontSizes.body, color: context.colors.textSecondary),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Asks for no width of its own, so the row it is in does not make the window's smallest width larger.
class _GivesWay extends SingleChildRenderObjectWidget {
  const _GivesWay({required Widget super.child});

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderGivesWay();
}

class _RenderGivesWay extends RenderProxyBox {
  @override
  double computeMinIntrinsicWidth(double height) => 0;

  @override
  double computeMaxIntrinsicWidth(double height) => 0;
}

/// The picker's button: plain at rest; under the pointer (and while its list is open, [raised]) it lifts at once
/// into a small raised surface, square-ish, with a clear fill and a very faint, short shadow.
class _Lift extends StatelessWidget {
  const _Lift({super.key, required this.onTap, required this.child, this.raised = false});

  final VoidCallback onTap;
  final Widget child;
  final bool raised;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Clicky.builder(
      key: const Key('picker'),
      onTap: onTap,
      builder: (context, s) {
        final up = s.hovered || s.pressed || raised;
        return Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
          decoration: up
              ? BoxDecoration(
                  color: s.pressed ? c.rowPressed : c.rowHover,
                  borderRadius: BorderRadius.circular(8),
                  boxShadow: [
                    BoxShadow(color: c.shadow.withValues(alpha: c.shadow.a * 0.3), blurRadius: 5, offset: const Offset(0, 1.5)),
                    BoxShadow(color: c.shadow.withValues(alpha: c.shadow.a * 0.25), blurRadius: 1, offset: const Offset(0, 0.5)),
                  ],
                )
              : null,
          child: child,
        );
      },
    );
  }
}

class _Label extends StatelessWidget {
  const _Label({required this.name, required this.quantization, this.bold = false});

  final String name;
  final String quantization;
  final bool bold;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Text.rich(TextSpan(children: [
      TextSpan(
        text: name,
        style: TextStyle(fontSize: FontSizes.body, color: c.text, fontWeight: bold ? FontWeight.w500 : FontWeight.w400),
      ),
      TextSpan(text: '  $quantization', style: TextStyle(fontSize: FontSizes.ui, color: c.textMuted)),
    ]));
  }
}
