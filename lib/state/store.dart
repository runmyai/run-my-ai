// The Store's list, from our website (`/api/store`, built by the website's store job). Every entry arrives sealed on
// its own (its JSON text + an Ed25519 signature by the update key) and is used only when the seal checks out; an
// entry whose seal fails is dropped, and a page where none checks out counts as the Store being unreachable. Nothing
// is kept between runs: while the website can't be reached the Store shows only what is on this PC.
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../system/store_api.dart';

export '../system/store_api.dart';

/// One Store entry: a skill.
class StoreEntry {
  const StoreEntry({
    required this.id,
    required this.kind,
    required this.name,
    this.from = '',
    this.description = '',
    this.author = '',
    this.official = false,
    required this.source,
    this.version = '',
    this.fingerprint,
    this.popularity,
    this.license = '',
    this.repo = '',
    this.skill,
    this.path,
  });

  /// `skills.sh:<owner/repo/skill>`.
  final String id;

  /// `skill`.
  final String kind;
  final String name;

  /// Where it was listed from: `skills.sh` or `ours`.
  final String from;
  final String description;
  final String author;

  /// Made by the company behind the tool it is for.
  final bool official;

  /// The exact install source: `github:<owner>/<repo>`.
  final String source;
  final String version;

  /// The skill's commit, when the list names it.
  final String? fingerprint;
  final int? popularity;
  final String license;
  final String repo;

  /// A skills.sh skill's name inside its repo.
  final String? skill;

  /// The skill's folder path inside its repo when known.
  final String? path;

  static String _str(Object? v) => v is String ? v : '';

  factory StoreEntry.fromJson(Map<String, Object?> json) {
    return StoreEntry(
      id: _str(json['id']),
      kind: _str(json['kind']),
      name: _str(json['name']),
      from: _str(json['from']),
      description: _str(json['description']),
      author: _str(json['author']),
      official: json['official'] == true,
      source: _str(json['source']),
      version: _str(json['version']),
      fingerprint: json['fingerprint'] is String ? json['fingerprint'] as String : null,
      popularity: json['popularity'] is num ? (json['popularity'] as num).toInt() : null,
      license: _str(json['license']),
      repo: _str(json['repo']),
      skill: json['skill'] is String ? json['skill'] as String : null,
      path: json['path'] is String ? json['path'] as String : null,
    );
  }
}

/// Where the Store's list lives (tests point it at a stand-in).
final storeUrlProvider = Provider<String>((ref) => storeUrl());


/// The entries of one view as far as they are loaded, in the list's order.
class StorePages {
  const StorePages({this.items = const [], this.total, this.done = false, this.loading = false, this.error});

  final List<StoreEntry> items;

  /// How many entries the server reports matching this query (null before the first answer).
  final int? total;

  /// Everything the view has is loaded.
  final bool done;
  final bool loading;

  /// Why the last page could not be loaded (the Store unreachable); null when fine.
  final String? error;

  StorePages copyWith({
    List<StoreEntry>? items,
    int? Function()? total,
    bool? done,
    bool? loading,
    String? Function()? error,
  }) => StorePages(
    items: items ?? this.items,
    total: total != null ? total() : this.total,
    done: done ?? this.done,
    loading: loading ?? this.loading,
    error: error != null ? error() : this.error,
  );
}

/// The skills list's pages for the search words [q]: the first loads at once, the next as the list is scrolled or
/// prefetched ([more]). Our own items come sealed and are used only when the seal checks out; skills.sh's come live.
class StorePagesNotifier extends Notifier<StorePages> {
  StorePagesNotifier(this.q);

  final String q;

  static const pageSize = 15;

  var _offset = 0;
  var _gen = 0;
  final _seen = <String>{};
  StoreCancelSignal? _activeCancel;

  @override
  StorePages build() {
    _offset = 0;
    _seen.clear();
    _activeCancel?.cancel();
    _activeCancel = null;
    ref.onDispose(() {
      _gen++;
      _activeCancel?.cancel();
      _activeCancel = null;
    });
    final gen = ++_gen;
    Future.microtask(() => more(gen: gen));
    return const StorePages(loading: true);
  }

  Future<void> more({int? gen}) async {
    final activeGen = gen ?? _gen;
    if (state.done || (state.loading && (state.items.isNotEmpty || _offset > 0))) return;
    _activeCancel?.cancel();
    final cancel = StoreCancelSignal();
    _activeCancel = cancel;
    state = state.copyWith(loading: true, error: () => null);
    try {
      final query = q.trim();
      final answer = await fetchStore(
        ref.read(storeUrlProvider),
        {
          'tab': 'skill',
          if (query.isNotEmpty) 'q': query,
          'offset': '$_offset',
          'limit': '$pageSize',
        },
        cancel: cancel,
      );
      if (!ref.mounted || activeGen != _gen) return;
      final sealed = sealedList(answer['items']);
      final opened = await openSeals(sealed);
      if (!ref.mounted || activeGen != _gen) return;
      if (sealed.isNotEmpty && opened.isEmpty) throw const StoreUnreachable("The Store's list doesn't carry our seal.");
      final live = [for (final e in (answer['live'] is List ? answer['live'] as List : const [])) if (e is Map<String, Object?>) e];
      final got = [for (final json in [...opened, ...live]) StoreEntry.fromJson(json)];
      final total = answer['total'] is num ? (answer['total'] as num).toInt() : null;
      final hasMore = answer['hasMore'] is bool ? answer['hasMore'] as bool : null;
      _offset += got.length;
      final fresh = [for (final e in got) if (e.id.isNotEmpty && _seen.add(e.id)) e];
      final done = hasMore != null
          ? !hasMore || fresh.isEmpty
          : got.length < pageSize || (total != null && _offset >= total) || fresh.isEmpty;
      state = state.copyWith(
        items: [...state.items, ...fresh],
        total: () => total,
        done: done,
        loading: false,
      );
    } on StoreRequestCancelled {
      // Request was aborted because the query changed or the view left.
    } catch (e) {
      if (!ref.mounted || activeGen != _gen) return;
      state = state.copyWith(loading: false, error: () => '$e');
    } finally {
      if (identical(_activeCancel, cancel)) _activeCancel = null;
    }
  }
}

final storePagesProvider = NotifierProvider.autoDispose.family<StorePagesNotifier, StorePages, String>(
  StorePagesNotifier.new,
);

/// What the Store says about entries by id: the sealed entries and the live skills.sh entries it still lists (the
/// latter with their commit), the ids it no longer lists, and the ids it reports as harmful. Used for what is installed
/// (updates, "No longer in the Store").
class StoreLookup {
  const StoreLookup({this.entries = const {}, this.missing = const {}, this.harmful = const {}});

  final Map<String, StoreEntry> entries;
  final Set<String> missing;
  final Set<String> harmful;
}

/// Looks [ids] up in the Store; throws [StoreUnreachable] when it can't be reached or nothing checks out.
/// When [fast] is true, resolves commits/dates/folders directly without verifying sitemap membership.
Future<StoreLookup> lookUpStore(String url, Iterable<String> ids, {bool fast = false}) async {
  final wanted = ids.toSet().toList();
  if (wanted.isEmpty) return const StoreLookup();
  final entries = <String, StoreEntry>{};
  final missing = <String>{};
  final harmful = <String>{};
  for (var i = 0; i < wanted.length; i += 100) {
    final answer = await fetchStore(url, {
      'ids': wanted.skip(i).take(100).join(','),
      if (fast) 'fast': '1',
    });
    for (final json in await openSeals(sealedList(answer['items']))) {
      final entry = StoreEntry.fromJson(json);
      entries[entry.id] = entry;
    }
    // skills.sh's skills come live, as plain entries, each with its latest commit
    for (final json in (answer['live'] is List ? answer['live'] as List : const [])) {
      if (json is! Map<String, Object?>) continue;
      final entry = StoreEntry.fromJson(json);
      if (entry.id.isNotEmpty && !entries.containsKey(entry.id)) entries[entry.id] = entry;
    }
    if (answer['missing'] is List) missing.addAll((answer['missing'] as List).whereType<String>());
    harmful.addAll(await _harmfulOf(answer['harmful']));
  }
  return StoreLookup(entries: entries, missing: missing, harmful: harmful);
}

Future<Set<String>> _harmfulOf(Object? raw) async {
  if (raw is! Map || raw['e'] is! String || raw['s'] is! String) return const {};
  final opened = await openSeals([(e: raw['e'] as String, s: raw['s'] as String)]);
  final ids = opened.firstOrNull?['ids'];
  return {if (ids is List) ...ids.whereType<String>()};
}
