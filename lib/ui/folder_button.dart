import 'dart:async';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/models.dart';
import '../state/chats.dart';
import '../theme.dart';
import 'buttons.dart';
import 'menu_panel.dart';

/// The folder button (Projects chats only, beside the thinking toggle): the chat's main folder
/// and its extras. The first pick sets the main folder (exactly one); later picks add extras.
/// The main folder has no change or remove action — another project is a new chat. An extra is
/// removed here any time the model is not working.
class FolderButton extends ConsumerWidget {
  const FolderButton({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final chats = ref.watch(chatsProvider);
    final info = chats.openId == null ? null : chats.byId(chats.openId);
    if (info == null || info.kind != ChatKind.code) return const SizedBox.shrink();
    final notifier = ref.read(chatsProvider.notifier);
    final replying = chats.replyingId != null;

    Future<void> pick() async {
      try {
        if (info.mainFolder == null) {
          final path = await getDirectoryPath();
          if (path != null) await notifier.setMainFolder(info.id, path);
        } else {
          var paths = const <String>[];
          try {
            paths = [for (final p in await getDirectoryPaths()) ?p];
          } catch (_) {
            final path = await getDirectoryPath();
            paths = path == null ? const [] : [path];
          }
          if (paths.isNotEmpty) notifier.addExtraFolders(info.id, paths);
        }
      } catch (e) {
        debugPrint('Run My AI: picking a folder failed: $e');
      }
    }

    Widget folderRow(String label, {required bool removable, int? index}) {
      final c = context.colors;
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 2, horizontal: 10),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 340),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Flexible(
                child: Text(
                  label,
                  overflow: TextOverflow.ellipsis,
                  softWrap: false,
                  style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w500, color: c.text),
                ),
              ),
              if (removable) ...[
                const SizedBox(width: 4),
                IconButton(
                  key: Key('folder-extra-remove-$index'),
                  tooltip: 'Stop using this folder',
                  icon: const Icon(Icons.close, size: 14),
                  color: c.textMuted,
                  onPressed: replying ? null : () => notifier.removeExtraFolder(info.id, label),
                ),
              ],
            ],
          ),
        ),
      );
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
                folderRow(info.mainFolder ?? 'No folder yet', removable: false),
                for (var i = 0; i < info.extraFolders.length; i++) folderRow(info.extraFolders[i], removable: true, index: i),
                MenuItemButton(
                  key: const Key('folder-add'),
                  onPressed: () => unawaited(pick()),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 2, horizontal: 4),
                    child: Text('Add folder…', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w500, color: c.text)),
                  ),
                ),
              ],
            );
          },
        ),
      ],
      builder: (context, menu, _) => AppIconButton(
        key: const Key('folder-button'),
        tooltip: 'Folders this chat works in',
        icon: Icons.folder_outlined,
        round: true,
        muted: info.mainFolder == null,
        keepIconColor: true,
        size: 28,
        iconSize: 16,
        tooltipWait: const Duration(milliseconds: 1500),
        onTap: () => menu.isOpen ? menu.close() : menu.open(),
      ),
    );
  }
}
