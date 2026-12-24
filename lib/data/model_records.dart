// A downloaded model's details (its sealed Store entry), kept next to its files so the model starts offline: the
// Store's list is never kept, but what a downloaded model needs to start is part of the download.
import 'dart:convert';
import 'dart:io';

import '../system/signature.dart';
import 'models.dart';

/// The details file of model [id] in [folder].
File modelRecordFile(String folder, String id) =>
    File('$folder${Platform.pathSeparator}${id.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_')}.runmyai-model.json');

/// Writes [model]'s sealed entry into [folder] (nothing for a model not from the Store). A failed write is not fatal:
/// the next time the Store is reached it is written again.
void writeModelRecord(String folder, CatalogModel model) {
  final record = model.record;
  if (record == null) return;
  try {
    final file = modelRecordFile(folder, model.id);
    final text = jsonEncode({'e': record.e, 's': record.s});
    if (file.existsSync() && file.readAsStringSync() == text) return;
    file.writeAsStringSync(text, flush: true);
  } on FileSystemException {
    // read-only folder: written again next time
  }
}

/// The models whose details are kept in [folders], each seal checked (a changed file is ignored).
List<CatalogModel> readModelRecords(Iterable<String> folders) {
  final found = <String, CatalogModel>{};
  for (final folder in folders) {
    final dir = Directory(folder);
    if (!dir.existsSync()) continue;
    for (final f in dir.listSync().whereType<File>()) {
      if (!f.path.endsWith('.runmyai-model.json')) continue;
      try {
        final raw = jsonDecode(f.readAsStringSync());
        if (raw case {'e': final String e, 's': final String s} when signedByUs(utf8.encode(e), s)) {
          final json = jsonDecode(e);
          if (json is Map<String, Object?>) {
            final model = CatalogModel.fromJson(json, record: (e: e, s: s));
            if (model != null) found.putIfAbsent(model.id, () => model);
          }
        }
      } on Object {
        // unreadable: ignored
      }
    }
  }
  return found.values.toList();
}
