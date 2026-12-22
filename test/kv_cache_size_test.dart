// The KV cache sizes the quantization picker shows (lib/ui/context_settings.dart): each model's formula by its catalogue
// id, F16 (its id is 'f16') sized as F16, and no size for a model without a formula.
// Run: flutter test test/kv_cache_size_test.dart
import 'package:flutter_test/flutter_test.dart';
import 'package:runmyai/ui/context_settings.dart';

void main() {
  test('Ling, Flint, Qwen and Qwen4 sizes follow their formulas, by catalogue id', () {
    int bytes(String id, int tokens, String quant) => kvCacheBytes(modelId: id, tokens: tokens, quant: quant)!;
    // Ling: 7 x 576 values a token at 1.0625 / 0.5625 / 2 bytes, plus the fixed state.
    expect(bytes('ling-3.0-flash', 65536, 'q8_0'), 359317504);
    expect(bytes('ling-3.0-flash', 65536, 'f16'), 607043584);
    expect(bytes('ling-3.0-flash', 65536, 'q4_0'), 227196928);
    // Flint: the full layers, and the window's cells (2,816 below 262,144 tokens, 1,792 at it).
    expect(bytes('flint-40b', 65536, 'q8_0'), 1105477632);
    expect(bytes('flint-40b', 262144, 'q8_0'), 4061216768);
    // Qwen: 12 attention layers a token, plus the fixed state.
    expect(bytes('qwen3.8-flash-next', 65536, 'q8_0'), 1187586048);
    // A length that is not a multiple of 256 is sized as the engine rounds it up (100,000 -> 100,096 cells).
    expect(bytes('ling-3.0-flash', 100000, 'q8_0'), 507372544);
    expect(bytes('qwen3.8-flash-next', 200000, 'q8_0'), 3385171968);
    // Qwen4: within 0.01 MiB of what the engine reported at load (attention + recurrent state + indexer store), MiB.
    double mib(int tokens, String quant) => bytes('qwen4-35b-a3b', tokens, quant) / (1 << 20);
    for (final (tokens, quant, engine) in [
      (32768, 'q8_0', 340 + 63.09 + 14.17),
      (32768, 'f16', 640 + 63.09 + 26.56),
      (32768, 'q4_0', 180 + 63.09 + 7.57),
      (65536, 'q8_0', 680 + 63.09 + 24.92),
      (131072, 'q8_0', 1360 + 63.09 + 46.42),
    ]) {
      expect(mib(tokens, quant), closeTo(engine, 0.01), reason: '$tokens $quant');
    }
    // (at 1M the engine picks a smaller batch: its indexer store is 0.9 MiB smaller than the formula's)
    expect(mib(1048576, 'q4_0'), closeTo(5760 + 63.09 + 184.93, 1));
  });

  test('a model without a formula has no size', () {
    expect(kvCacheBytes(modelId: 'dummy', tokens: 65536, quant: 'q8_0'), isNull);
  });

  test('sizes are rounded to 25 MB, and to one decimal in GB from 1024 MB on', () {
    expect(formatKvCacheBytes(1187217408), '1.1 GB');
    expect(formatKvCacheBytes(359317504), '350 MB');
    expect(formatKvCacheBytes(607043584), '575 MB');
    expect(formatKvCacheBytes(1070000000), '1.0 GB');
    expect(formatKvCacheBytes(5000000), '25 MB');
  });
}
