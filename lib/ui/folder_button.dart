import 'dart:async';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/models.dart';
import '../state/chats.dart';
import '../theme.dart';
import 'buttons.dart';
import 'menu_panel.dart';

/// The folder button (a new Projects chat only, beside the thinking toggle): the one folder the chat will work in,
/// picked before its first message. Once the chat has started its folder is fixed and the button is gone (another
/// project is a new chat; a folder that went missing is replaced through the missing-folder dialog).
class FolderButton extends ConsumerWidget {
  const FolderButton({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final chats = ref.watch(chatsProvider);
    final notifier = ref.read(chatsProvider.notifier);
    if (!(chats.openId == null && chats.kind == ChatKind.code)) return const SizedBox.shrink();
    final folder = chats.newChatFolders.main;

    Future<void> pick() async {
      try {
        final path = await getDirectoryPath();
        if (path != null) notifier.addNewChatFolders([path]);
      } catch (e) {
        debugPrint('Run My AI: picking a folder failed: $e');
      }
    }

    return MenuAnchor(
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
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 2, horizontal: 10),
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 340),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Flexible(
                          child: Text(
                            folder ?? 'No folder yet',
                            overflow: TextOverflow.ellipsis,
                            softWrap: false,
                            style: TextStyle(fontSize: FontSizes.ui, fontWeight: FontWeight.w500, color: c.text),
                          ),
                        ),
                        if (folder != null) ...[
                          const SizedBox(width: 4),
                          IconButton(
                            key: const Key('folder-remove'),
                            tooltip: 'Use no folder',
                            icon: const Icon(Icons.close, size: 14),
                            color: c.textMuted,
                            onPressed: () => notifier.removeNewChatFolder(folder),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
                MenuItemButton(
                  key: const Key('folder-choose'),
                  onPressed: () => unawaited(pick()),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 2, horizontal: 4),
                    child: Text(folder == null ? 'Choose folder…' : 'Choose another folder…', style: TextStyle(fontSize: FontSizes.ui, fontWeight: FontWeight.w500, color: c.text)),
                  ),
                ),
              ],
            );
          },
        ),
      ],
      builder: (context, menu, _) => AppIconButton(
        key: const Key('folder-button'),
        tooltip: 'The folder this chat works in',
        icon: Icons.folder_outlined,
        round: true,
        muted: folder == null,
        keepIconColor: true,
        size: 28,
        iconSize: 16,
        tooltipWait: const Duration(milliseconds: 1500),
        onTap: () => menu.isOpen ? menu.close() : menu.open(),
      ),
    );
  }
}
