/// Turns a skill description from a store page or SKILL.md into clean display text:
/// markdown links/images keep their label, inline code loses its backticks, and whitespace is tidied.
/// The stored description itself is never changed.
String cleanSkillDescription(String raw) {
  var s = raw.trim();
  if (s.isEmpty) return s;
  // Images ![alt](url) -> alt
  s = s.replaceAllMapped(RegExp(r'!\[([^\]]*)\]\((?:[^()]|\([^()]*\))*\)'), (m) => m[1] ?? '');
  // Links [label](url) -> label
  s = s.replaceAllMapped(RegExp(r'\[([^\]]+)\]\((?:[^()]|\([^()]*\))*\)'), (m) => m[1] ?? '');
  // Reference-style links [label][ref] -> label
  s = s.replaceAllMapped(RegExp(r'\[([^\]]+)\]\[[^\]]*\]'), (m) => m[1] ?? '');
  // Inline code `code` -> code
  s = s.replaceAllMapped(RegExp(r'`([^`]+)`'), (m) => m[1] ?? '');
  // Bold/italic markers, only when they wrap text
  s = s.replaceAllMapped(RegExp(r'\*\*([^*]+)\*\*'), (m) => m[1] ?? '');
  s = s.replaceAllMapped(RegExp(r'__([^_]+)__'), (m) => m[1] ?? '');
  // Headings at the start of lines
  s = s.replaceAll(RegExp(r'^\s{0,3}#{1,6}\s+', multiLine: true), '');
  // Collapse repeated whitespace but keep sentence spacing
  s = s.replaceAll(RegExp(r'\s+'), ' ').trim();
  return s;
}
