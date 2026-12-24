// The reading percent of a reply (lib/state/chats.dart readingPercent / readPassOf): only the part of the prompt
// not already in the engine's memory counts, a long prompt's one batch moves with its layers, one decimal.
// Run: flutter test test/reading_percent_test.dart

import 'package:flutter_test/flutter_test.dart';
import 'package:runmyai/state/chats.dart';

void main() {
  test('only the new part counts: a long chat with a short new message starts at 0, not at its cached share', () {
    expect(readingPercent(processed: 9500, total: 10000, cached: 9500, pass: null), 0.0);
    expect(readingPercent(processed: 9750, total: 10000, cached: 9500, pass: null), 50.0);
    expect(readingPercent(processed: 10000, total: 10000, cached: 9500, pass: null), 100.0);
  });

  test('one long batch moves with its layers; one decimal, rounded down', () {
    const pass = (layer: 1, layers: 40, tokens: 8000);
    expect(readingPercent(processed: 0, total: 8000, cached: 0, pass: pass), 2.5);
    expect(readingPercent(processed: 0, total: 8000, cached: 0, pass: (layer: 39, layers: 40, tokens: 8000)), 97.5);
    expect(readingPercent(processed: 0, total: 3, cached: 0, pass: (layer: 1, layers: 3, tokens: 3)), 33.3);
  });

  test('two rounds read as one: the second batch goes on from where the first ended', () {
    // 10,000 new tokens: 8,000 in the first batch, 2,000 in the second.
    expect(readingPercent(processed: 0, total: 10000, cached: 0, pass: (layer: 20, layers: 40, tokens: 8000)), 40.0);
    expect(readingPercent(processed: 8000, total: 10000, cached: 0, pass: (layer: 20, layers: 40, tokens: 2000)), 90.0);
  });

  test('a pass at its last layer adds nothing (that batch is counted by the engine\'s own progress)', () {
    expect(readingPercent(processed: 0, total: 8000, cached: 0, pass: (layer: 40, layers: 40, tokens: 8000)), 0.0);
  });

  test('nothing new to read: no percent', () {
    expect(readingPercent(processed: 100, total: 100, cached: 100, pass: null), isNull);
  });

  test('the engine\'s prompt_pass is read only while active', () {
    expect(readPassOf({'prompt_pass': {'active': true, 'layer': 3, 'layers': 40, 'tokens': 500}}),
        (layer: 3, layers: 40, tokens: 500));
    expect(readPassOf({'prompt_pass': {'active': false}}), isNull);
    expect(readPassOf({'moe_stream': true}), isNull);
    expect(readPassOf(null), isNull);
  });
}
