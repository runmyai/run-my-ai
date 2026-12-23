import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../state/providers.dart';
import '../../theme.dart';
import 'setting_name.dart';

/// The most the box takes; the harness reads no more of the file either.
const instructionsMax = 8000;

/// The user's own instructions, which every chat gets: one text box, saved as it is typed.
class InstructionsSection extends ConsumerStatefulWidget {
  const InstructionsSection({super.key});

  @override
  ConsumerState<InstructionsSection> createState() => _InstructionsSectionState();
}

class _InstructionsSectionState extends ConsumerState<InstructionsSection> {
  late final _storage = ref.read(storageProvider);
  late final _text = TextEditingController(text: _storage.readInstructions());
  Timer? _save;
  var _failed = false;

  void _write() {
    _save?.cancel();
    _save = null;
    var failed = false;
    try {
      _storage.writeInstructions(_text.text);
    } on Object {
      failed = true;
    }
    if (mounted && failed != _failed) setState(() => _failed = failed);
  }

  @override
  void deactivate() {
    // (Settings closed right after the last key: saved now)
    if (_save != null) _write();
    super.deactivate();
  }

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    OutlineInputBorder border(Color color) =>
        OutlineInputBorder(borderRadius: BorderRadius.circular(10), borderSide: BorderSide(color: color));
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SettingName(
          'Instructions',
          description: "What the model should know or do in every chat. A message in the chat and a project's notes come first.",
        ),
        const SizedBox(height: 12),
        TextField(
          key: const Key('instructions'),
          controller: _text,
          minLines: 3,
          maxLines: 10,
          maxLength: instructionsMax,
          // (the count only when the end is near)
          buildCounter: (context, {required currentLength, required isFocused, maxLength}) =>
              currentLength < instructionsMax - 500
                  ? null
                  : Text('$currentLength / $maxLength', style: TextStyle(fontSize: FontSizes.small, color: c.textMuted)),
          onChanged: (_) {
            _save?.cancel();
            _save = Timer(const Duration(milliseconds: 400), _write);
          },
          style: TextStyle(fontSize: FontSizes.ui, height: 1.4, color: c.text),
          cursorColor: c.text,
          decoration: InputDecoration(
            isDense: true,
            filled: true,
            fillColor: c.inputFill,
            hintText: 'For every chat, e.g. "Keep answers short."',
            hintStyle: TextStyle(fontSize: FontSizes.ui, color: c.textMuted),
            border: border(c.inputBorder),
            enabledBorder: border(c.inputBorder),
            focusedBorder: border(c.textMuted),
          ),
        ),
        if (_failed) ...[
          const SizedBox(height: 6),
          Text('Could not be saved.', style: TextStyle(fontSize: FontSizes.ui, color: c.danger)),
        ],
      ],
    );
  }
}
