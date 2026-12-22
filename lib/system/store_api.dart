// The Store's web API (our website's `/api/store`): one answer at a time, and the seal check of what it sends. Every
// entry arrives sealed on its own (its JSON text + an Ed25519 signature by the update key).
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:meta/meta.dart';

import 'signature.dart';

/// One sealed item: the entry's exact JSON text and its signature.
typedef Sealed = ({String e, String s});

List<Sealed> sealedList(Object? raw) => [
  if (raw is List)
    for (final x in raw)
      if (x is Map && x['e'] is String && x['s'] is String) (e: x['e'] as String, s: x['s'] as String),
];

/// The decoded JSON of each item of [items] whose seal [key] verifies; the rest are dropped. Runs off the screen's
/// thread (a page is tens of signatures).
Future<List<Map<String, Object?>>> openSeals(List<Sealed> items, {String? key}) {
  final k = key ?? currentCheckKey();
  return Isolate.run(() => [
    for (final item in items)
      if (signedByUs(utf8.encode(item.e), item.s, key: k))
        if (jsonDecode(item.e) case final Map<String, Object?> json) json,
  ]);
}

/// The website can't be reached, or what it sent doesn't carry our seal.
class StoreUnreachable implements Exception {
  const StoreUnreachable(this.reason);

  final String reason;

  @override
  String toString() => reason;
}

/// Where the Store's list lives: our website, or a test copy's local stand-in (`RUNMYAI_STORE_URL`).
String storeUrl() {
  final env = Platform.environment['RUNMYAI_STORE_URL'];
  return env != null && env.isNotEmpty ? env : 'https://runmyai.org/api/store';
}

/// Cancellation signal for an in-flight [fetchStore] request.
class StoreCancelSignal {
  var _cancelled = false;
  final _onCancel = <void Function()>[];

  bool get cancelled => _cancelled;

  void addListener(void Function() fn) {
    if (_cancelled) {
      fn();
    } else {
      _onCancel.add(fn);
    }
  }

  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    for (final fn in [..._onCancel]) {
      fn();
    }
    _onCancel.clear();
  }
}

/// Thrown when a Store API call was cancelled before completing.
class StoreRequestCancelled implements Exception {
  const StoreRequestCancelled();
}

/// One answer of the store API for [query].
Future<Map<String, Object?>> fetchStore(String url, Map<String, String> query, {StoreCancelSignal? cancel}) async {
  if (cancel?.cancelled == true) throw const StoreRequestCancelled();
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 15);
  cancel?.addListener(() => client.close(force: true));
  try {
    final uri = Uri.parse(url).replace(queryParameters: query);
    final request = await client.getUrl(uri).timeout(const Duration(seconds: 20));
    if (cancel?.cancelled == true) throw const StoreRequestCancelled();
    final response = await request.close().timeout(const Duration(seconds: 30));
    final body = await response.transform(utf8.decoder).join();
    if (cancel?.cancelled == true) throw const StoreRequestCancelled();
    if (response.statusCode != 200) throw StoreUnreachable('The Store answered ${response.statusCode}.');
    final json = jsonDecode(body);
    if (json is! Map<String, Object?>) throw const StoreUnreachable('The Store sent something unreadable.');
    return json;
  } on StoreRequestCancelled {
    rethrow;
  } on StoreUnreachable {
    rethrow;
  } catch (e) {
    if (cancel?.cancelled == true) throw const StoreRequestCancelled();
    throw StoreUnreachable('$e');
  } finally {
    client.close(force: true);
  }
}

/// Tests only: where the models come from instead of the website (null = the website).
@visibleForTesting
Future<List<Sealed>> Function()? testStoreModels;

/// The models the Store offers, sealed (each checked by the catalog that reads them).
Future<List<Sealed>> fetchStoreModels(String url) async =>
    testStoreModels != null ? testStoreModels!() : sealedList((await fetchStore(url, {'models': '1'}))['models']);

