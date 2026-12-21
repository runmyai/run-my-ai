import 'package:flutter/material.dart';

import '../theme.dart';
import 'buttons.dart';

/// Asks for a locked PDF's password; returns the entered password, or null when cancelled. The password is
/// handed back to the caller only — it is not stored anywhere by this dialog.
Future<String?> showPdfPasswordDialog(BuildContext context, {required bool wrongPassword, required String fileName}) =>
    showDialog<String>(context: context, builder: (_) => PdfPasswordBox(wrongPassword: wrongPassword, fileName: fileName));

/// The small password box for a locked PDF, in the shared dialog look.
class PdfPasswordBox extends StatefulWidget {
  const PdfPasswordBox({super.key, required this.wrongPassword, required this.fileName});

  /// True on a retry after a wrong entry: the box says the password didn't work, then asks again.
  final bool wrongPassword;

  /// The locked file's name, shown so several locked PDFs in one drop are told apart.
  final String fileName;

  @override
  State<PdfPasswordBox> createState() => _PdfPasswordBoxState();
}

class _PdfPasswordBoxState extends State<PdfPasswordBox> {
  final TextEditingController _controller = TextEditingController();
  var _canUnlock = false;

  @override
  void initState() {
    super.initState();
    _controller.addListener(() {
      final can = _controller.text.isNotEmpty;
      if (can != _canUnlock) setState(() => _canUnlock = can);
    });
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _unlock() {
    if (_controller.text.isEmpty) return;
    Navigator.pop(context, _controller.text);
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return AlertDialog(
      constraints: const BoxConstraints(maxWidth: 400),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (widget.wrongPassword) ...[
            Text("That password didn't work.", style: TextStyle(fontSize: FontSizes.body, height: 1.4, color: c.danger)),
            const SizedBox(height: 8),
          ],
          Text(
            '"${widget.fileName}" is locked. Enter its password.',
            style: TextStyle(fontSize: FontSizes.title, height: 1.5, color: c.text),
          ),
          const SizedBox(height: 14),
          TextField(
            key: const Key('pdf-password-field'),
            controller: _controller,
            obscureText: true,
            autofocus: true,
            decoration: const InputDecoration(labelText: 'Password'),
            onSubmitted: (_) => _unlock(),
          ),
        ],
      ),
      actionsPadding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
      actions: [
        AppButton(key: const Key('pdf-password-cancel'), label: 'Cancel', onTap: () => Navigator.pop(context)),
        MainButton(key: const Key('pdf-password-unlock'), label: 'Unlock', onTap: _canUnlock ? _unlock : null),
      ],
    );
  }
}
