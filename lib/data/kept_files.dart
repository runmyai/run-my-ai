import 'dart:io';

/// The folder (in the chats folder) that holds the files of deleted chats, each chat's under its name.
const keptFilesFolderName = 'Kept files';

final _sep = Platform.pathSeparator;

String _nameOf(String path) => path.split(_sep).last;

/// Whether a chat's own `files/` folder holds anything of the user's or the AI's (an empty notes file is the app's).
bool holdsFiles(Directory files) {
  if (!files.existsSync()) return false;
  return files
      .listSync(followLinks: false)
      .any((e) => !(e is File && _nameOf(e.path) == 'AGENTS.md' && e.lengthSync() == 0));
}

/// A chat's name as a folder name every system takes.
String keptFolderName(String title) {
  var name = title.replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1f]'), ' ').replaceAll(RegExp(r'\s+'), ' ').trim();
  if (name.runes.length > 60) name = String.fromCharCodes(name.runes.take(60)).trim();
  name = name.replaceAll(RegExp(r'[. ]+$'), '');
  if (name.isEmpty) return 'Chat';
  // (names Windows keeps for devices)
  return RegExp(r'^(con|prn|aux|nul|com\d|lpt\d)$', caseSensitive: false).hasMatch(name) ? '$name chat' : name;
}

/// Moves [files] whole into [chatsFolder]'s kept files, under the chat's [title]; a taken name gets a number. Answers
/// the new folder. Throws a [FileSystemException] when it can't be moved: [files] is as it was then.
Directory keepFiles(Directory files, {required String chatsFolder, required String title}) {
  final kept = Directory('$chatsFolder$_sep$keptFilesFolderName')..createSync(recursive: true);
  final name = keptFolderName(title);
  for (var i = 1;; i++) {
    final target = '${kept.path}$_sep${i == 1 ? name : '$name ($i)'}';
    if (FileSystemEntity.typeSync(target, followLinks: false) != FileSystemEntityType.notFound) continue;
    return files.renameSync(target);
  }
}

/// Removes a deleted chat's own [folder], but never a `files/` that still holds something.
void removeChatFolder(Directory folder) {
  if (!folder.existsSync()) return;
  final files = Directory('${folder.path}${_sep}files');
  if (!holdsFiles(files)) return folder.deleteSync(recursive: true);
  for (final e in folder.listSync(followLinks: false)) {
    if (_nameOf(e.path) != 'files') e.deleteSync(recursive: true);
  }
}
