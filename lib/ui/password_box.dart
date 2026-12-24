// The password box: the box
// (title, the asking line, the Save tick off unless the prompt is a
// password prompt, Continue/Cancel, the wrong-password line with the
// program's own text), the one-time-code variant (no tick), and the master-password
// set/unlock dialogs for the no-keyring fallback (with their
// wrong-password line).
import 'dart:async';

import 'package:flutter/material.dart';

import '../state/jobs.dart';
import '../state/secrets.dart';
import '../theme.dart';
import 'buttons.dart';

/// Shows the password box for [ask]; Continue calls [onContinue] with
/// the typed value and the tick, Cancel calls [onCancel]. Answers the box's
/// route, so the caller can take it away when its command ends unanswered.
DialogRoute<void> showPasswordBox(
  BuildContext context,
  PasswordAsk ask, {
  required void Function(String value, bool save) onContinue,
  required VoidCallback onCancel,
}) {
  final navigator = Navigator.of(context, rootNavigator: true);
  final route = DialogRoute<void>(
    context: context,
    barrierDismissible: false,
    themes: InheritedTheme.capture(from: context, to: navigator.context),
    builder: (_) => PasswordBox(ask: ask, onContinue: onContinue, onCancel: onCancel),
  );
  unawaited(navigator.push(route));
  return route;
}

class PasswordBox extends StatefulWidget {
  const PasswordBox({super.key, required this.ask, required this.onContinue, required this.onCancel});

  final PasswordAsk ask;
  final void Function(String value, bool save) onContinue;
  final VoidCallback onCancel;

  @override
  State<PasswordBox> createState() => _PasswordBoxState();
}

class _PasswordBoxState extends State<PasswordBox> {
  final _controller = TextEditingController();
  var _saveTick = false;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _continue() {
    // Enter never sends an empty value.
    if (_controller.text.trim().isEmpty) return;
    final value = _controller.text;
    Navigator.pop(context);
    widget.onContinue(value, _saveTick);
  }

  void _cancel() {
    Navigator.pop(context);
    widget.onCancel();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final ask = widget.ask;
    final isCode = !ask.showTick;
    final wrong = ask.wrongMessage;
    return AlertDialog(
      constraints: const BoxConstraints(maxWidth: 400),
      title: Text(isCode ? 'Enter the code' : 'Enter your password', key: const Key('pw-box-title')),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (wrong != null && wrong.isNotEmpty) ...[
            Text(
              "That didn't work: ${cleanTerminalText(wrong).trim().split('\n').first.trim()}",
              key: const Key('pw-box-wrong'),
              style: TextStyle(fontSize: FontSizes.body, height: 1.4, color: c.danger),
            ),
            const SizedBox(height: 8),
          ],
          Text(
            ask.program.isEmpty
                ? 'A command is waiting for a password.'
                : isCode
                ? '${ask.program} is asking for a code.'
                : '${ask.program} is asking for your password.',
            style: TextStyle(fontSize: FontSizes.body, height: 1.4, color: c.textMuted),
          ),
          const SizedBox(height: 12),
          TextField(
            key: const Key('pw-field'),
            controller: _controller,
            obscureText: true,
            autofocus: true,
            decoration: InputDecoration(labelText: isCode ? 'Code' : 'Password', isDense: true),
            onSubmitted: (_) => _continue(),
            onChanged: (_) => setState(() {}),
          ),
          if (ask.showTick)
            Padding(
              padding: const EdgeInsets.only(top: 10),
              child: InkWell(
                key: const Key('pw-save-tick-row'),
                borderRadius: BorderRadius.circular(6),
                onTap: () => setState(() => _saveTick = !_saveTick),
                child: Row(
                  children: [
                    SizedBox.square(
                      dimension: 16,
                      child: Transform.scale(
                        scale: 0.75,
                        child: Checkbox(
                          key: const Key('pw-save-tick'),
                          value: _saveTick,
                          onChanged: (v) => setState(() => _saveTick = v ?? false),
                          materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          visualDensity: VisualDensity.compact,
                          activeColor: c.mainFill,
                          checkColor: c.mainText,
                          side: BorderSide(color: c.buttonBorder, width: 1.5),
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    Text('Remember this password', style: TextStyle(fontSize: FontSizes.body, color: c.text)),
                  ],
                ),
              ),
            ),
        ],
      ),
      actions: [
        AppButton(key: const Key('pw-box-cancel'), label: 'Cancel', dense: true, onTap: _cancel),
        ValueListenableBuilder<TextEditingValue>(
          valueListenable: _controller,
          builder: (context, value, _) => AppButton(
            key: const Key('pw-box-continue'),
            label: 'Continue',
            dense: true,
            onTap: value.text.trim().isEmpty ? null : _continue,
          ),
        ),
      ],
    );
  }
}

/// The save pop-up the model offers through the save-secret tool
/// (texts section 2): the offered name prefilled, and either the
/// password from the user's last message (shown masked, never printed)
/// or a blank field. Saving happens only on its Save button.
Future<({String name, String value})?> showSaveSecretDialog(
  BuildContext context, {
  required String description,
  String? lastUserText,
}) => showDialog<({String name, String value})?>(
  context: context,
  barrierDismissible: false,
  builder: (_) => _SaveSecretDialog(description: description, lastUserText: lastUserText),
);

class _SaveSecretDialog extends StatefulWidget {
  const _SaveSecretDialog({required this.description, this.lastUserText});

  final String description;
  final String? lastUserText;

  @override
  State<_SaveSecretDialog> createState() => _SaveSecretDialogState();
}

class _SaveSecretDialogState extends State<_SaveSecretDialog> {
  late final _name = TextEditingController(text: widget.description);
  final _value = TextEditingController();
  late final _masked = TextEditingController(text: widget.lastUserText);
  var _useLast = false;

  bool get _canSave {
    if (_name.text.trim().isEmpty) return false;
    return _useLast ? (widget.lastUserText?.isNotEmpty ?? false) : _value.text.isNotEmpty;
  }

  @override
  void dispose() {
    _name.dispose();
    _value.dispose();
    _masked.dispose();
    super.dispose();
  }

  void _save() {
    if (!_canSave) return;
    Navigator.pop(context, (
      name: _name.text.trim(),
      value: _useLast ? widget.lastUserText! : _value.text,
    ));
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final hasLast = widget.lastUserText != null && widget.lastUserText!.isNotEmpty;
    return AlertDialog(
      constraints: const BoxConstraints(maxWidth: 400),
      title: const Text('Save this password?', key: Key('save-secret-title')),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          TextField(
            key: const Key('save-secret-name'),
            controller: _name,
            autofocus: true,
            decoration: const InputDecoration(labelText: 'Name', isDense: true),
            onChanged: (_) => setState(() {}),
            onSubmitted: (_) => _save(),
          ),
          if (hasLast) ...[
            const SizedBox(height: 10),
            InkWell(
              key: const Key('save-secret-last-row'),
              borderRadius: BorderRadius.circular(6),
              onTap: () => setState(() => _useLast = !_useLast),
              child: Row(
                children: [
                  SizedBox.square(
                    dimension: 16,
                    child: Transform.scale(
                      scale: 0.75,
                      child: Checkbox(
                        key: const Key('save-secret-last'),
                        value: _useLast,
                        onChanged: (v) => setState(() => _useLast = v ?? false),
                        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        visualDensity: VisualDensity.compact,
                        activeColor: c.mainFill,
                        checkColor: c.mainText,
                        side: BorderSide(color: c.buttonBorder, width: 1.5),
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  const Expanded(
                    child: Text('Use the password from your last message', style: TextStyle(fontSize: FontSizes.body)),
                  ),
                ],
              ),
            ),
            if (_useLast) ...[
              const SizedBox(height: 10),
              // Shown masked only: the value itself is never printed.
              TextField(
                key: const Key('save-secret-value-masked'),
                enabled: false,
                obscureText: true,
                controller: _masked,
                decoration: const InputDecoration(labelText: 'Password', isDense: true),
              ),
            ],
          ],
          if (!_useLast) ...[
            const SizedBox(height: 10),
            TextField(
              key: const Key('save-secret-value'),
              controller: _value,
              obscureText: true,
              decoration: const InputDecoration(labelText: 'Password', isDense: true),
              onChanged: (_) => setState(() {}),
              onSubmitted: (_) => _save(),
            ),
          ],
        ],
      ),
      actions: [
        AppButton(
          key: const Key('save-secret-not-now'),
          label: 'Not now',
          dense: true,
          onTap: () => Navigator.pop(context),
        ),
        AppButton(key: const Key('save-secret-save'), label: 'Save', dense: true, onTap: _canSave ? _save : null),
      ],
    );
  }
}

/// The master password's texts (kept behind constants, so changing one is a one-line edit):
/// the confirm field's label, the mismatch line, and the forgot-it
/// reset path's words.
const masterPasswordAgainLabel = 'Master password again';
const masterPasswordMismatchLine = "Those passwords don't match.";
const masterPasswordForgotLabel = 'Forgot it?';
const masterResetTitle = 'Start over?';
const masterResetLine = 'Your saved passwords will be deleted. You will save them again when commands ask.';
const masterResetButton = 'Start over';

/// The master-password dialog: setting=true asks to set one (first
/// save without a keyring, typed twice); setting=false unlocks once
/// per run ([wrong] shows the wrong-password line, and
/// "Forgot it?" offers the confirmed reset to an empty store).
Future<MasterPromptResult?> showMasterPasswordDialog(BuildContext context, {required bool setting, bool wrong = false}) =>
    showDialog<MasterPromptResult>(
      context: context,
      barrierDismissible: false,
      builder: (_) => _MasterPasswordDialog(setting: setting, wrong: wrong),
    );

class _MasterPasswordDialog extends StatefulWidget {
  const _MasterPasswordDialog({required this.setting, required this.wrong});

  final bool setting;
  final bool wrong;

  @override
  State<_MasterPasswordDialog> createState() => _MasterPasswordDialogState();
}

class _MasterPasswordDialogState extends State<_MasterPasswordDialog> {
  final _controller = TextEditingController();
  final _confirm = TextEditingController();

  bool get _mismatch =>
      widget.setting && _controller.text.isNotEmpty && _confirm.text.isNotEmpty && _controller.text != _confirm.text;
  bool get _canSubmit => _controller.text.isNotEmpty && (!widget.setting || (_confirm.text.isNotEmpty && !_mismatch));

  @override
  void dispose() {
    _controller.dispose();
    _confirm.dispose();
    super.dispose();
  }

  void _submit() {
    if (!_canSubmit) return;
    Navigator.pop(context, (password: _controller.text, forgot: false));
  }

  Future<void> _forgot() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        constraints: const BoxConstraints(maxWidth: 400),
        title: const Text(masterResetTitle),
        content: const Text(masterResetLine),
        actions: [
          AppButton(
            key: const Key('master-reset-cancel'),
            label: 'Cancel',
            dense: true,
            onTap: () => Navigator.pop(context, false),
          ),
          AppButton(
            key: const Key('master-reset-confirm'),
            label: masterResetButton,
            dense: true,
            onTap: () => Navigator.pop(context, true),
          ),
        ],
      ),
    );
    if (confirmed == true && mounted) {
      Navigator.pop(context, (password: null, forgot: true));
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return AlertDialog(
      constraints: const BoxConstraints(maxWidth: 400),
      title: Text(widget.setting ? 'Set a master password' : 'Enter your master password'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (widget.wrong) ...[
            Text(
              "That's not the right password.",
              key: const Key('master-pw-wrong'),
              style: TextStyle(fontSize: FontSizes.body, height: 1.4, color: c.danger),
            ),
            const SizedBox(height: 8),
          ],
          if (_mismatch) ...[
            Text(
              masterPasswordMismatchLine,
              key: const Key('master-pw-mismatch'),
              style: TextStyle(fontSize: FontSizes.body, height: 1.4, color: c.danger),
            ),
            const SizedBox(height: 8),
          ],
          Text(
            widget.setting
                ? "This computer has no keyring, so Run My AI locks your saved passwords with a master password. You'll type it once each time the app starts."
                : 'Run My AI needs it to use your saved passwords.',
            style: const TextStyle(fontSize: FontSizes.body, height: 1.4),
          ),
          const SizedBox(height: 12),
          TextField(
            key: const Key('master-pw-field'),
            controller: _controller,
            obscureText: true,
            autofocus: true,
            decoration: const InputDecoration(labelText: 'Master password', isDense: true),
            onChanged: (_) => setState(() {}),
            onSubmitted: (_) => _submit(),
          ),
          if (widget.setting) ...[
            const SizedBox(height: 10),
            TextField(
              key: const Key('master-pw-confirm-field'),
              controller: _confirm,
              obscureText: true,
              decoration: const InputDecoration(labelText: masterPasswordAgainLabel, isDense: true),
              onChanged: (_) => setState(() {}),
              onSubmitted: (_) => _submit(),
            ),
          ],
        ],
      ),
      actions: [
        if (!widget.setting)
          TextButton(key: const Key('master-pw-forgot'), onPressed: _forgot, child: const Text(masterPasswordForgotLabel)),
        AppButton(key: const Key('master-pw-cancel'), label: 'Cancel', dense: true, onTap: () => Navigator.pop(context)),
        AppButton(
          key: const Key('master-pw-ok'),
          label: widget.setting ? 'Save' : 'Unlock',
          dense: true,
          onTap: _canSubmit ? _submit : null,
        ),
      ],
    );
  }
}
