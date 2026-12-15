import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../backend/backend.dart';
import '../data/chat_store.dart';
import '../engine/engine_download.dart';
import '../engine/runtime_install.dart';
import '../harness/harness_process.dart';
import '../data/models.dart';
import '../data/storage.dart';
import '../system/at_files.dart';
import '../system/firebase.dart';
import '../system/folders.dart';

/// Set in main() (and in tests) with ProviderScope overrides.
final storageProvider = Provider<Storage>((ref) => throw UnimplementedError('storageProvider not set'));
final backendProvider = Provider<Backend>((ref) => throw UnimplementedError('backendProvider not set'));
final chatStoreProvider = Provider<ChatStore>((ref) => throw UnimplementedError('chatStoreProvider not set'));

/// The harness process owner, set in main(); null in tests that do not start one.
final harnessManagerProvider = Provider<HarnessManager?>((ref) => null);

/// The `@` completion's file listing: ripgrep from the runtime folder, streamed (tests
/// override it with a fake stream).
final atFileListerProvider = Provider<AtFileLister>((ref) {
  final rg = RuntimePaths(runtimeFolderOf(ref.watch(storageProvider).dir), thisOs).ripgrep;
  return (folders) => streamRgFiles(rg, folders);
});

final catalogProvider = FutureProvider<List<CatalogModel>>((ref) => ref.read(backendProvider).loadCatalog());

/// A model file together with the model it belongs to.
typedef CatalogEntry = ({CatalogModel model, ModelFile file});

/// Every model file in the catalog by its id (empty while the catalog loads).
final catalogFilesProvider = Provider<Map<String, CatalogEntry>>((ref) {
  final catalog = ref.watch(catalogProvider).value ?? const [];
  return {
    for (final m in catalog)
      for (final f in m.files) f.id: (model: m, file: f),
  };
});

/// The app's folders, saved in its data folder; Settings changes them.
class FoldersNotifier extends Notifier<FolderSet> {
  @override
  FolderSet build() => FolderSet.load(ref.read(storageProvider).dir);

  void set(FolderSet folders) {
    folders.save(ref.read(storageProvider).dir);
    state = folders;
  }
}

final foldersProvider = NotifierProvider<FoldersNotifier, FolderSet>(FoldersNotifier.new);

/// The database (the tests give their own).
final firestoreProvider = Provider<Firestore>((ref) => Firestore());
