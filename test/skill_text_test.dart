// Skill description cleanup for display (lib/ui/skill_text.dart).
import 'package:flutter_test/flutter_test.dart';
import 'package:runmyai/ui/skill_text.dart';

void main() {
  test('markdown links and images keep their label', () {
    expect(
      cleanSkillDescription('Execute Python via [inference.sh](https://inference.sh) safely.'),
      'Execute Python via inference.sh safely.',
    );
    expect(
      cleanSkillDescription('See ![logo](https://x.test/a_(b).png) here'),
      'See logo here',
    );
    expect(cleanSkillDescription('Use [docs][d] first'), 'Use docs first');
  });

  test('inline code, emphasis, headings and whitespace are tidied', () {
    expect(
      cleanSkillDescription('## Title\nUse `python` and **bold** text.\n  More.'),
      'Title Use python and bold text. More.',
    );
  });

  test('plain descriptions are unchanged apart from surrounding whitespace', () {
    expect(cleanSkillDescription('  Plain description.  '), 'Plain description.');
    expect(cleanSkillDescription(''), '');
  });
}
