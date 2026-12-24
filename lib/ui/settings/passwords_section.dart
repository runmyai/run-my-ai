// Settings -> Passwords & sign-ins: the saved entries, each with Remove
// behind its settled confirm, and an Add key flow for skill keys (saved as
// kind key, put into the model's command env by name, never shown to it).
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../state/secrets.dart';
import '../../theme.dart';
import '../buttons.dart';

/// The line when saved passwords can't be read.
const passwordsUnreadableLine =
    'Saved passwords could not be read. Unlock your keyring and try again. They are kept as they are.';

/// The Add key dialog: saves a key (kind `key`) for skills and their
/// commands. Used by Settings and by a skill's "Needs a key" button.
Future<bool> showAddKeyDialog(
  BuildContext context,
  WidgetRef ref, {
  String? suggestedName,
}) async {
  final name = TextEditingController(text: suggestedName ?? '');
  final value = TextEditingController();
  var saving = false;
  var error = '';
  final saved = await showDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (dialogContext) {
      final c = dialogContext.colors;
      return StatefulBuilder(
        builder: (dialogContext, setDialog) {
          final canSave = name.text.trim().isNotEmpty && value.text.isNotEmpty && !saving;
          Future<void> save() async {
            if (!canSave) return;
            setDialog(() {
              saving = true;
              error = '';
            });
            try {
              await ref.read(secretsProvider.notifier).saveSkillKey(name: name.text, value: value.text);
              if (dialogContext.mounted) Navigator.pop(dialogContext, true);
            } catch (e) {
              if (dialogContext.mounted) {
                setDialog(() {
                  saving = false;
                  error = 'Could not save the key: $e';
                });
              }
            }
          }

          return AlertDialog(
            constraints: const BoxConstraints(maxWidth: 420),
            title: const Text('Add key'),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                TextField(
                  key: const Key('add-key-name'),
                  controller: name,
                  autofocus: suggestedName == null || suggestedName.isEmpty,
                  enabled: !saving,
                  decoration: const InputDecoration(labelText: 'Name (e.g. RUNCOMFY_TOKEN)', isDense: true),
                  onChanged: (_) => setDialog(() {}),
                  onSubmitted: (_) => save(),
                ),
                const SizedBox(height: 10),
                TextField(
                  key: const Key('add-key-value'),
                  controller: value,
                  enabled: !saving,
                  obscureText: true,
                  decoration: const InputDecoration(labelText: 'Value', isDense: true),
                  onChanged: (_) => setDialog(() {}),
                  onSubmitted: (_) => save(),
                ),
                if (error.isNotEmpty) ...[
                  const SizedBox(height: 10),
                  Text(error, style: TextStyle(fontSize: FontSizes.ui, color: c.danger)),
                ],
              ],
            ),
            actions: [
              AppButton(
                label: 'Cancel',
                dense: true,
                onTap: saving ? null : () => Navigator.pop(dialogContext, false),
              ),
              AppButton(
                key: const Key('add-key-save'),
                label: saving ? 'Saving…' : 'Save key',
                dense: true,
                onTap: canSave ? save : null,
              ),
            ],
          );
        },
      );
    },
  );
  name.dispose();
  value.dispose();
  return saved == true;
}

class PasswordsSection extends ConsumerStatefulWidget {
  const PasswordsSection({super.key});

  @override
  ConsumerState<PasswordsSection> createState() => _PasswordsSectionState();
}

class _PasswordsSectionState extends ConsumerState<PasswordsSection> {
  var _askedUnlock = false;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final entries = ref.watch(secretsProvider.select((s) => s.entries));
    final loadFailed = ref.watch(secretsProvider.select((s) => s.loadFailed));
    if (!_askedUnlock) {
      _askedUnlock = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        ref.read(secretsProvider.notifier).ensureUnlocked();
      });
    }
    final notifier = ref.read(secretsProvider.notifier);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          'Passwords and keys Run My AI can type in for you. The model never sees them.',
          style: TextStyle(fontSize: FontSizes.ui, color: c.textMuted),
        ),
        if (loadFailed) ...[
          const SizedBox(height: 8),
          Text(
            passwordsUnreadableLine,
            key: const Key('pw-load-failed'),
            style: TextStyle(fontSize: FontSizes.ui, color: c.danger),
          ),
        ],
        const SizedBox(height: 12),
        Wrap(
          spacing: 8,
          runSpacing: 6,
          children: [
            AppButton(
              key: const Key('pw-add-key'),
              label: 'Add key',
              dense: true,
              onTap: () => showAddKeyDialog(context, ref),
            ),
          ],
        ),
        if (entries.isEmpty) ...[
          const SizedBox(height: 8),
          Text('No passwords or keys saved yet.', style: TextStyle(fontSize: FontSizes.ui, color: c.textMuted)),
        ] else ...[
          const SizedBox(height: 12),
          for (var i = 0; i < entries.length; i++)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(entries[i].name, style: TextStyle(fontSize: FontSizes.body, color: c.text)),
                        Text(
                          [
                            if (entries[i].kind == 'key') 'Key',
                            for (final u in entries[i].uses) u.target.isEmpty ? u.program : '${u.program} · ${u.target}',
                            if (entries[i].lastUsedAt != null) 'Last used ${_dateOf(entries[i].lastUsedAt!)}',
                          ].join(' · '),
                          style: TextStyle(fontSize: FontSizes.ui, color: c.textMuted),
                        ),
                      ],
                    ),
                  ),
                  AppButton(
                    key: Key('pw-remove-$i'),
                    label: 'Remove',
                    dense: true,
                    onTap: () async {
                      final name = entries[i].name;
                      final confirmed = await showDialog<bool>(
                        context: context,
                        builder: (context) => AlertDialog(
                          title: Text('Remove "$name"? Commands will ask for it again.'),
                          actions: [
                            AppButton(
                              key: const Key('pw-remove-cancel'),
                              label: 'Cancel',
                              dense: true,
                              onTap: () => Navigator.pop(context, false),
                            ),
                            AppButton(
                              key: const Key('pw-remove-confirm'),
                              label: 'Remove',
                              dense: true,
                              onTap: () => Navigator.pop(context, true),
                            ),
                          ],
                        ),
                      );
                      if (confirmed == true) await notifier.removeEntry(entries[i].id);
                    },
                  ),
                ],
              ),
            ),
        ],
      ],
    );
  }

  static String _dateOf(DateTime t) =>
      '${t.year.toString().padLeft(4, '0')}-${t.month.toString().padLeft(2, '0')}-${t.day.toString().padLeft(2, '0')}';
}
