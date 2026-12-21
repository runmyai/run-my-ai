// The `/` list in the message box: token detection, the grouped item list
// (Skills / Commands / Prompts), fuzzy filtering
// that forgives small typos, and the list widget. Pure logic lives here so
// chat_page only wires it into the box (mirroring the `@` completion).
import 'package:flutter/material.dart';

import '../harness/harness_chat_client.dart';
import '../theme.dart';

/// The `/` token being typed at [caret] in [text]: a `/` at the start or after
/// whitespace, no whitespace between it and the caret. [query] is the text after
/// the slash (`skill:` prefix stripped when [skillOnly]); null when not typing one.
({int start, String query, bool skillOnly})? slashTokenAt(String text, int caret) {
  if (caret < 1 || caret > text.length) return null;
  final before = text.substring(0, caret);
  final slash = before.lastIndexOf('/');
  if (slash < 0) return null;
  if (slash > 0 && !RegExp(r'\s').hasMatch(before[slash - 1])) return null;
  final raw = before.substring(slash + 1);
  if (raw.contains(' ') || raw.contains('\n') || raw.contains('\t')) return null;
  final skillOnly = raw.startsWith('skill:');
  return (start: slash, query: skillOnly ? raw.substring(6) : raw, skillOnly: skillOnly);
}

/// The list's groups, in display order.
enum SlashGroup { skill, command, prompt }

/// The groups' titles.
const slashGroupTitles = {
  SlashGroup.skill: 'Skills',
  SlashGroup.command: 'Commands',
  SlashGroup.prompt: 'Prompts',
};

/// One row of the `/` list.
class SlashItem {
  const SlashItem({
    required this.group,
    required this.name,
    required this.description,
    required this.hint,
    required this.source,
    required this.insertText,
    required this.key,
  });

  final SlashGroup group;
  final String name;
  final String description;

  /// Grey hint when the item expects input (a saved prompt's argument hint).
  final String hint;

  /// Where it comes from: ours / the project folder's name / the package's name.
  final String source;

  /// What picking inserts at the caret (a `/skill:name ` label or `/name `).
  final String insertText;

  /// Stable identity for the item: `skill:<name>`, `command:<name>` or `prompt:<name>`.
  final String key;
}

String _sourceNameOf(Map<String, Object?> command) {
  final info = command['sourceInfo'];
  if (info is Map) {
    final source = info['source'];
    if (source is String && source.trim().isNotEmpty && source != 'local') return source;
  }
  return '';
}

/// All `/` items from one catalog read: skills (shadowed hidden), extension
/// commands and prompts.
List<SlashItem> buildSlashItems({
  required List<SkillCommand> skills,
  required List<Map<String, Object?>> commands,
  required String? projectName,
}) {
  final items = <SlashItem>[];
  for (final s in skills) {
    if (s.shadowed) continue;
    items.add(
      SlashItem(
        group: SlashGroup.skill,
        name: s.name,
        description: s.description,
        hint: s.savedPrompt ? s.argumentHint : '',
        source: '',
        insertText: '/skill:${s.name} ',
        key: 'skill:${s.name}',
      ),
    );
  }
  for (final c in commands) {
    final source = c['source'];
    if (source == 'skill') continue;
    final name = c['name'] is String ? c['name'] as String : '';
    if (name.isEmpty) continue;
    final group = source == 'prompt' ? SlashGroup.prompt : SlashGroup.command;
    items.add(
      SlashItem(
        group: group,
        name: name,
        description: c['description'] is String ? c['description'] as String : '',
        hint: '',
        source: _sourceNameOf(c),
        insertText: '/$name ',
        key: '${group == SlashGroup.prompt ? 'prompt' : 'command'}:$name',
      ),
    );
  }
  return items;
}

/// Fuzzy score of [query] against one item (0 = no match): name prefix and
/// substring score high, then subsequence, then a one-typo (edit distance 1)
/// name, then a description hit. [query] is lowercased here.
int slashScore(String query, SlashItem item) {
  final q = query.toLowerCase();
  if (q.isEmpty) return 1;
  final name = item.name.toLowerCase();
  if (name == q) return 100;
  if (name.startsWith(q)) return 80;
  if (name.contains(q)) return 60;
  if (_isSubsequence(q, name)) return 40;
  if (_editDistanceAtMostOne(q, name)) return 30;
  // Name segments (`cv-writer`, `weather_forecast`): a typo'd or partial
  // segment (`cvv`, `wether`) still finds its item.
  for (final seg in name.split(RegExp(r'[-_]'))) {
    if (seg.startsWith(q)) return 35;
    if (_editDistanceAtMostOne(q, seg)) return 25;
  }
  if (item.description.toLowerCase().contains(q)) return 20;
  return 0;
}

bool _isSubsequence(String query, String text) {
  var i = 0;
  for (var j = 0; j < text.length && i < query.length; j++) {
    if (text[j] == query[i]) i++;
  }
  return i == query.length;
}

bool _editDistanceAtMostOne(String a, String b) {
  if ((a.length - b.length).abs() > 1) return false;
  var i = 0, j = 0, edits = 0;
  while (i < a.length && j < b.length) {
    if (a[i] == b[j]) {
      i++;
      j++;
    } else {
      if (++edits > 1) return false;
      if (a.length > b.length) {
        i++;
      } else if (b.length > a.length) {
        j++;
      } else {
        i++;
        j++;
      }
    }
  }
  return edits + (a.length - i) + (b.length - j) <= 1;
}

/// The rows to show for [query]: matching items in group order (Skills,
/// Package commands, Connector prompts), best score first inside a group,
/// catalog order breaking ties. The popup limits its height to about 8 visible
/// rows and scrolls through the rest. [skillOnly] (typed `/skill:`) keeps
/// skills only.
List<SlashItem> filterSlashItems(List<SlashItem> items, String query, {bool skillOnly = false}) {
  final kept = <SlashItem>[];
  for (final item in items) {
    if (skillOnly && !item.key.startsWith('skill:')) continue;
    if (slashScore(query, item) > 0) kept.add(item);
  }
  final order = {for (final (i, g) in SlashGroup.values.indexed) g: i};
  final scored = [for (final (i, item) in kept.indexed) (i, item)];
  scored.sort((a, b) {
    final byGroup = order[a.$2.group]!.compareTo(order[b.$2.group]!);
    if (byGroup != 0) return byGroup;
    final byScore = slashScore(query, b.$2).compareTo(slashScore(query, a.$2));
    if (byScore != 0) return byScore;
    return a.$1.compareTo(b.$1);
  });
  return [for (final (_, item) in scored) item];
}

IconData? _groupIcon(SlashGroup group) => switch (group) {
  SlashGroup.skill => null,
  SlashGroup.command => Icons.terminal_rounded,
  SlashGroup.prompt => Icons.bolt_rounded,
};

/// The `/` list popup: grouped rows (icon, name, one-line description, grey
/// hint, source), the selected row highlighted; taps pick. About 8 rows are
/// visible at once and the list scrolls to reach the rest; the selected row is
/// kept in view when moving with the keyboard.
class SlashListView extends StatefulWidget {
  const SlashListView({super.key, required this.items, required this.selectedIndex, required this.onPick});

  final List<SlashItem> items;
  final int selectedIndex;
  final void Function(SlashItem item) onPick;

  @override
  State<SlashListView> createState() => _SlashListViewState();
}

class _SlashListViewState extends State<SlashListView> {
  static const _rowHeight = 28.0;
  static const _headerHeight = 22.0;

  final _scroll = ScrollController();
  final _rowKeys = <int, GlobalKey>{};

  GlobalKey _rowKey(int index) => _rowKeys.putIfAbsent(index, GlobalKey.new);

  static List<String> _identity(List<SlashItem> items) => [
    for (final i in items) '${i.group.name}|${i.key}|${i.name}|${i.source}',
  ];

  @override
  void didUpdateWidget(covariant SlashListView oldWidget) {
    super.didUpdateWidget(oldWidget);
    final sameItems = _sameIdentity(oldWidget.items, widget.items);
    if (!sameItems) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _scroll.hasClients) _scroll.jumpTo(0);
      });
    } else if (oldWidget.selectedIndex != widget.selectedIndex) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _revealSelected());
    }
  }

  static bool _sameIdentity(List<SlashItem> a, List<SlashItem> b) {
    final ai = _identity(a);
    final bi = _identity(b);
    if (ai.length != bi.length) return false;
    for (var i = 0; i < ai.length; i++) {
      if (ai[i] != bi[i]) return false;
    }
    return true;
  }

  void _revealSelected() {
    if (!mounted || widget.items.isEmpty) return;
    final index = widget.selectedIndex.clamp(0, widget.items.length - 1);
    final context = _rowKeys[index]?.currentContext;
    if (context == null) return;
    Scrollable.ensureVisible(context, alignment: 0.5, duration: Duration.zero);
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final items = widget.items;
    final selected = items.isEmpty ? -1 : widget.selectedIndex.clamp(0, items.length - 1);
    final groups = [
      for (final group in SlashGroup.values)
        if (items.any((i) => i.group == group)) group,
    ];
    if (groups.isEmpty) return const SizedBox.shrink();
    final visibleRows = items.length < 8 ? items.length : 8;
    final maxHeight = groups.length * _headerHeight + visibleRows * _rowHeight;
    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 520),
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: maxHeight),
        child: SingleChildScrollView(
          controller: _scroll,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (final group in groups) ...[
                SizedBox(
                  height: _headerHeight,
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(10, 4, 10, 0),
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: Text(
                        slashGroupTitles[group]!,
                        style: TextStyle(fontSize: FontSizes.small, fontWeight: FontWeight.w600, color: c.textMuted),
                      ),
                    ),
                  ),
                ),
                for (final (index, item) in items.indexed)
                  if (item.group == group)
                    SizedBox(
                      height: _rowHeight,
                      child: InkWell(
                        key: Key('slash-item-$index'),
                        onTap: () => widget.onPick(item),
                        child: Container(
                          key: _rowKey(index),
                          color: index == selected ? c.inputBorder.withValues(alpha: 0.5) : null,
                          padding: const EdgeInsets.symmetric(horizontal: 10),
                          child: Row(
                            children: [
                              if (_groupIcon(group) case final icon?) ...[
                                Icon(icon, size: 14, color: c.textMuted),
                                const SizedBox(width: 8),
                              ],
                              Text(
                                item.name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(fontSize: FontSizes.ui, color: c.text),
                              ),
                              if (item.description.isNotEmpty) ...[
                                const SizedBox(width: 8),
                                Expanded(
                                  child: Text(
                                    item.description,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(fontSize: FontSizes.ui, color: c.textMuted),
                                  ),
                                ),
                              ] else
                                const Expanded(child: SizedBox()),
                              if (item.hint.isNotEmpty) ...[
                                const SizedBox(width: 8),
                                Text(item.hint, style: TextStyle(fontSize: FontSizes.ui, color: c.textMuted)),
                              ],
                              if (item.source.isNotEmpty) ...[
                                const SizedBox(width: 8),
                                Text(item.source, style: TextStyle(fontSize: FontSizes.ui, color: c.textMuted)),
                              ],
                            ],
                          ),
                        ),
                      ),
                    ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
