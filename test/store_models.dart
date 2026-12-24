// The Store's three models for tests, sealed with the tests' own key and served without the network
// (`test/fixtures/store_models.json` is the website's `scripts/store-data/models.json`).
import 'dart:convert';
import 'dart:io';

import 'package:runmyai/system/store_api.dart';

import 'signing.dart';

/// Serves the fixture models to every catalog load (the tests' key checks their seals).
void useTestStoreModels() {
  useTestKey();
  final models = jsonDecode(File('test/fixtures/store_models.json').readAsStringSync()) as List;
  final sealed = [
    for (final m in models)
      if (jsonEncode(m) case final e) (e: e, s: testSign(utf8.encode(e))),
  ];
  testStoreModels = () async => sealed;
}
