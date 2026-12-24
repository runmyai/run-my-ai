// The `/` list's pure logic (lib/ui/slash_completion.dart): token detection, grouping
// (Skills / Commands / Prompts), fuzzy filtering with typos
// forgiven, the scrollable popup, clash tags, and the list widget itself.
// Run: flutter test test/slash_completion_test.dart
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:runmyai/harness/harness_chat_client.dart';
import 'package:runmyai/theme.dart';
import 'package:runmyai/ui/slash_completion.dart';

SkillCommand skillOf(String name, {String sourceLabel = 'ours', bool savedPrompt = false, String argumentHint = '', bool shadowed = false}) =>
    SkillCommand(
      name: name,
      description: 'About $name.',
      sourceLabel: sourceLabel,
      skillPath: '/data/skills/$name/SKILL.md',
      shadowed: shadowed,
      disabled: false,
      diagnostics: const [],
      needsPrograms: const [],
      needsPython: const [],
      needsMissingPrograms: const [],
      needsMissingPython: const [],
      savedPrompt: savedPrompt,
      disableModelInvocation: savedPrompt,
      argumentHint: argumentHint,
    );

Map<String, Object?> cmd(String name, String source, {String sourceName = ''}) => {
  'name': name,
  'description': 'Command $name.',
  'source': source,
  'sourceInfo': {'source': sourceName, 'path': '/pkg/$name'},
};

void main() {
  group('slashTokenAt', () {
    test('finds / at the start and mid-sentence after whitespace', () {
      expect(slashTokenAt('/cv', 3), (start: 0, query: 'cv', skillOnly: false));
      expect(slashTokenAt('please /cv', 10), (start: 7, query: 'cv', skillOnly: false));
      expect(slashTokenAt('a/b', 3), isNull, reason: 'slash inside a path is not a token');
      expect(slashTokenAt('x /a b', 6), isNull, reason: 'caret past whitespace after the token');
      expect(slashTokenAt('/skill:cv', 9), (start: 0, query: 'cv', skillOnly: true));
      expect(slashTokenAt('no token', 8), isNull);
    });
  });

  final skills = [
    skillOf('cv-writer'),
    skillOf('invoice-helper', sourceLabel: '.agents'),
    skillOf('greet', savedPrompt: true, argumentHint: 'who to greet'),
    skillOf('cv-writer', sourceLabel: 'ours', shadowed: true),
  ];
  final commands = [
    cmd('weather_forecast', 'extension', sourceName: 'weather-pack'),
    cmd('weather_forecast', 'extension', sourceName: 'other-pack'),
    cmd('deploy', 'prompt'),
  ];

  List<SlashItem> build() => buildSlashItems(
    skills: skills,
    commands: commands,
    projectName: 'proj',
  );

  group('buildSlashItems', () {
    test('groups skills, commands and prompts; shadowed skills hidden; sources labelled', () {
      final items = build();
      expect(items.where((i) => i.group == SlashGroup.skill).map((i) => i.name), ['cv-writer', 'invoice-helper', 'greet']);
      expect(items.where((i) => i.group == SlashGroup.command).map((i) => i.name), ['weather_forecast', 'weather_forecast']);
      expect(items.where((i) => i.group == SlashGroup.command).map((i) => i.source), ['weather-pack', 'other-pack'],
          reason: 'clashing package commands are both listed, tagged by package');
      expect(items.where((i) => i.group == SlashGroup.prompt).map((i) => i.name), ['deploy']);
      final cv = items.firstWhere((i) => i.name == 'cv-writer');
      expect(cv.insertText, '/skill:cv-writer ');
      expect(cv.key, 'skill:cv-writer');
      expect(cv.source, '');
      final invoice = items.firstWhere((i) => i.name == 'invoice-helper');
      expect(invoice.source, '');
      final greet = items.firstWhere((i) => i.name == 'greet');
      expect(greet.hint, 'who to greet');
      final weather = items.where((i) => i.name == 'weather_forecast').first;
      expect(weather.insertText, '/weather_forecast ');
    });
  });

  group('filterSlashItems', () {
    test('empty query keeps catalog order; all matches are returned for the scrolling popup', () {
      final many = buildSlashItems(
        skills: [for (var i = 0; i < 12; i++) skillOf('skill-$i')],
        commands: [for (var i = 0; i < 6; i++) cmd('cmd-$i', 'extension')],
        projectName: null,
      );
      final out = filterSlashItems(many, '');
      expect(out, hasLength(18));
      expect(out.first.name, 'skill-0');
      expect(out.last.name, 'cmd-5');
    });

    test('typos are forgiven (edit distance 1 and subsequence)', () {
      final items = build();
      expect(filterSlashItems(items, 'calender').map((i) => i.name), isNot(contains('invoice-helper')));
      expect(filterSlashItems(items, 'cvv').map((i) => i.name), contains('cv-writer'));
      expect(filterSlashItems(items, 'invhlpr').map((i) => i.name), contains('invoice-helper'));
      expect(filterSlashItems(items, 'wether').map((i) => i.name), contains('weather_forecast'));
      expect(filterSlashItems(items, 'zzzznope'), isEmpty);
    });

    test('skillOnly narrows to skills', () {
      final items = build();
      final out = filterSlashItems(items, '', skillOnly: true);
      expect(out.every((i) => i.key.startsWith('skill:')), isTrue);
      expect(out.map((i) => i.name), containsAll(['cv-writer', 'invoice-helper', 'greet']));
      expect(out.map((i) => i.name), isNot(contains('weather_forecast')));
    });
  });

  group('the list widget', () {
    testWidgets('caps the viewport at about 8 rows, scrolls through the rest and follows the selection', (tester) async {
      final many = buildSlashItems(
        skills: [for (var i = 0; i < 14; i++) skillOf('skill-$i')],
        commands: const [],
        projectName: null,
      );
      final items = filterSlashItems(many, '');
      expect(items, hasLength(14));
      Widget app(int selected) => MaterialApp(
        theme: buildTheme(Brightness.light),
        home: Scaffold(
          body: Align(
            alignment: Alignment.topLeft,
            child: SlashListView(items: items, selectedIndex: selected, onPick: (_) {}),
          ),
        ),
      );
      await tester.pumpWidget(app(0));
      final scrollable = find.descendant(of: find.byType(SlashListView), matching: find.byType(Scrollable));
      expect(tester.getSize(find.byType(SlashListView)).height, lessThanOrEqualTo(22 + 8 * 28 + 0.1));
      await tester.pumpWidget(app(13));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 20));
      final position = tester.state<ScrollableState>(scrollable).position;
      expect(position.pixels, greaterThan(0), reason: 'the last selected row was scrolled into view');
      expect(position.pixels, lessThanOrEqualTo(position.maxScrollExtent + 0.1));
    });

    testWidgets('renders group headings, rows with hint and source; taps pick', (tester) async {
      SlashItem? picked;
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(Brightness.light),
          home: Scaffold(
            body: SlashListView(items: filterSlashItems(build(), ''), selectedIndex: 0, onPick: (i) => picked = i),
          ),
        ),
      );
      expect(find.text('Skills'), findsOneWidget);
      expect(find.text('Commands'), findsOneWidget);
      expect(find.text('Prompts'), findsOneWidget);
      expect(find.text('who to greet'), findsOneWidget);
      expect(find.text('Ours'), findsNothing);
      expect(find.byIcon(Icons.star_outline_rounded), findsNothing);
      await tester.tap(find.byKey(const Key('slash-item-0')));
      await tester.pump();
      expect(picked?.name, 'cv-writer');
    });
  });
}
