// The one "Add from link…" box for skills: a GitHub link, a skills.sh link, a zip, or a folder on this PC. What it adds
// is marked "Not from the store" ("Made by you" for a folder on this PC).
import 'dart:io';

/// What a pasted text adds.
sealed class LinkTarget {
  const LinkTarget();
}

/// A skill in a GitHub repo: the one named [skill], or the folder at [path], or the repo's only skill.
class GitHubSkillLink extends LinkTarget {
  const GitHubSkillLink({required this.owner, required this.repo, this.ref = 'HEAD', this.path, this.skill});

  final String owner;
  final String repo;
  final String ref;
  final String? path;
  final String? skill;
}

/// A skill in a zip file, online ([url]) or on this PC ([path]).
class SkillZipLink extends LinkTarget {
  const SkillZipLink({this.url, this.path});

  final Uri? url;
  final String? path;
}

/// A skill folder on this PC.
class SkillFolderLink extends LinkTarget {
  const SkillFolderLink(this.path);

  final String path;
}

/// The box's title.
const addFromLinkTitle = 'Add from link…';

/// The box's field label.
const addLinkFieldLabel = 'Link, zip or folder';

/// The line when nothing fits.
const addLinkNothingText = "That doesn't look like a skill. Check the link, zip or folder and try again.";

final _githubSegmentPattern = RegExp(r'^[A-Za-z0-9._-]+$');
final _githubRefPattern = RegExp(r'^[A-Za-z0-9._/@+-]+$');

/// Whether [s] is a safe GitHub owner, repo, or skill path segment (no traversal, spaces, or URL delimiters).
bool isValidGitHubSegment(String s) =>
    s.isNotEmpty && s != '.' && s != '..' && !s.startsWith('-') && _githubSegmentPattern.hasMatch(s);

/// Whether [s] is a safe Git branch, tag, or commit ref.
bool isValidGitRef(String s) =>
    s.isNotEmpty &&
    !s.startsWith('-') &&
    !s.startsWith('/') &&
    !s.endsWith('/') &&
    !s.contains('..') &&
    !s.contains('//') &&
    !s.contains('@{') &&
    _githubRefPattern.hasMatch(s);

/// Cleans a user-supplied Git ref, falling back to `HEAD` when blank; returns null when invalid.
String? sanitizeGitRef(String? raw) {
  final r = (raw ?? '').trim();
  if (r.isEmpty) return 'HEAD';
  return isValidGitRef(r) ? r : null;
}

/// Short human-readable preview of what [text] will add, or null when empty or unrecognized.
String? describeLink(String text, {bool Function(String)? isDir, bool Function(String)? isFile}) {
  final target = classifyLink(text, isDir: isDir, isFile: isFile);
  return switch (target) {
    GitHubSkillLink(:final owner, :final repo, :final skill) when skill != null =>
      'skills.sh skill: $owner/$repo/$skill',
    GitHubSkillLink(:final owner, :final repo, ref: final gitRef, :final path) when path != null =>
      'GitHub folder: $owner/$repo/$path ($gitRef)',
    GitHubSkillLink(:final owner, :final repo, ref: final gitRef) => 'GitHub repo: $owner/$repo ($gitRef)',
    SkillZipLink(:final url) when url != null => 'Zip link: ${url.host}',
    SkillZipLink(:final path) when path != null => 'Local zip file',
    SkillZipLink() => 'Zip file',
    SkillFolderLink() => 'Local skill folder',
    null => null,
  };
}

/// What [text] adds. [isDir] / [isFile] look at this PC's files (tests give their own); null when nothing fits.
LinkTarget? classifyLink(String text, {bool Function(String)? isDir, bool Function(String)? isFile}) {
  var t = text.trim();
  if (t.isEmpty) return null;
  // a link pasted without its https://
  if (RegExp(r'^(www\.)?(github\.com|skills\.sh)/', caseSensitive: false).hasMatch(t)) t = 'https://$t';
  final dir = isDir ?? (p) => Directory(p).existsSync();
  final file = isFile ?? (p) => File(p).existsSync();
  final uri = Uri.tryParse(t);
  if (uri != null && (uri.scheme == 'http' || uri.scheme == 'https') && uri.host.isNotEmpty && !t.contains(' ')) {
    final host = uri.host.toLowerCase();
    final parts = uri.pathSegments.where((s) => s.isNotEmpty).toList();
    if ((host == 'skills.sh' || host == 'www.skills.sh') && parts.length >= 3) {
      if (!isValidGitHubSegment(parts[0]) || !isValidGitHubSegment(parts[1]) || !isValidGitHubSegment(parts[2])) {
        return null;
      }
      return GitHubSkillLink(owner: parts[0], repo: parts[1], skill: parts[2]);
    }
    if (host == 'github.com' && parts.length >= 2) {
      final repo = parts[1].replaceAll(RegExp(r'\.git$'), '');
      if (!isValidGitHubSegment(parts[0]) || !isValidGitHubSegment(repo)) return null;
      // /owner/repo/tree/<ref>/<path...> (a folder inside the repo)
      if (parts.length >= 4 && (parts[2] == 'tree' || parts[2] == 'blob')) {
        final gitRef = sanitizeGitRef(parts[3]);
        if (gitRef == null) return null;
        final rest = parts.skip(4).toList();
        if (rest.any((s) => s == '.' || s == '..' || s.contains('\\'))) return null;
        final path = rest.join('/');
        return GitHubSkillLink(owner: parts[0], repo: repo, ref: gitRef, path: path.isEmpty ? null : path);
      }
      return GitHubSkillLink(owner: parts[0], repo: repo);
    }
    if (uri.path.toLowerCase().endsWith('.zip')) return SkillZipLink(url: uri);
    return null;
  }
  if (dir(t)) return SkillFolderLink(t);
  if (file(t) && t.toLowerCase().endsWith('.zip')) return SkillZipLink(path: t);
  return null;
}
