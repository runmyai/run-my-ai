// Qwen4 tiered QSA KV offload, embedded wv_q4_* fast-path, supporting files, autotuner QSA KV plan,
// and /moe-stream/stats telemetry parsing.
// Run: flutter test test/qwen4_kv_and_wv_test.dart
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:runmyai/backend/engine_backend.dart';
import 'package:runmyai/benchmark/engine_stats.dart';
import 'package:runmyai/benchmark/memory_layout.dart';
import 'package:runmyai/data/models.dart';
import 'package:runmyai/data/storage.dart';
import 'package:runmyai/engine/commands.dart';
import 'package:runmyai/engine/tuning.dart';
import 'package:runmyai/system/downloads.dart';
import 'package:runmyai/system/folders.dart';
import 'package:runmyai/ui/context_settings.dart';

void main() {
  group('withModelData & Qwen4 supporting files', () {
    test('picks up .share-file.txt alongside .correction and .vram-experts.json when present', () {
      const base = ['-c', '65536', '--moe-stream', 'model'];
      bool there(String p) =>
          p == '/m/qwen4.gguf.correction' ||
          p == '/m/qwen4.gguf.vram-experts.json' ||
          p == '/m/qwen4.gguf.share-file.txt';
      expect(withModelData(base, '/m/qwen4.gguf', exists: there), [
        ...base,
        '--moe-stream-correction',
        '/m/qwen4.gguf.correction',
        '--moe-stream-vram-experts-file',
        '/m/qwen4.gguf.vram-experts.json',
        '--moe-stream-share-file',
        '/m/qwen4.gguf.share-file.txt',
      ]);
    });

    test('kvTypeOf parses -ctk and --cache-type-k forms', () {
      expect(kvTypeOf('-c 65536 -ctk q8_0 -ctv q8_0'), 'q8_0');
      expect(kvTypeOf('-c 65536 --cache-type-k=f16'), 'f16');
      expect(kvTypeOf('-c 65536 -ctv q4_0'), 'q4_0');
      expect(kvTypeOf('-c 65536'), isNull);
    });
  });

  group('QSA tiered KV offload flags', () {
    test('strips tiered KV flags cleanly for older engine builds', () {
      const cmd = [
        '-c', '262144', '--moe-stream', 'model',
        '--kv-offload', 'nvme',
        '--kv-vram-tokens', '8192',
        '--kv-ram-tokens', '65536',
        '--kv-page-tokens', '16',
        '--kv-disk-path=/tmp/cold.kv',
      ];
      expect(
        withKvOffloadArgs(cmd, supported: false, kvDiskPath: '/cache/qsa_kv_cold.kv'),
        ['-c', '262144', '--moe-stream', 'model'],
      );
    });

    test('injects app cache Direct-I/O path for --kv-offload nvme when omitted', () {
      const cmd = ['-c', '262144', '--kv-offload', 'nvme', '--kv-vram-tokens', '4096'];
      expect(
        withKvOffloadArgs(cmd, supported: true, kvDiskPath: '/cache/qsa_kv_cold.kv'),
        [...cmd, '--kv-disk-path', '/cache/qsa_kv_cold.kv'],
      );
      // Preserves user-supplied --kv-disk-path.
      const withOwn = [...cmd, '--kv-disk-path', '/nvme2/my.kv'];
      expect(withKvOffloadArgs(withOwn, supported: true, kvDiskPath: '/cache/qsa_kv_cold.kv'), withOwn);
      // Does not add --kv-disk-path for ram or none tiers.
      const ramOnly = ['-c', '131072', '--kv-offload', 'ram', '--kv-vram-tokens', '16384'];
      expect(withKvOffloadArgs(ramOnly, supported: true, kvDiskPath: '/cache/qsa_kv_cold.kv'), ramOnly);
    });
  });

  group('Embedded wv_q4_* fast-path discovery & flags', () {
    test('detects WV-v6.4 / NVFP4 directories and runtime libraries', () {
      final sep = r'\';
      bool existsWin(String p) =>
          p == 'D:${sep}models${sep}qwen4-wv${sep}config.json' ||
          p == 'D:${sep}models${sep}qwen4-wv${sep}embed_head_global.safetensors' ||
          p == 'D:${sep}engine${sep}wv_runtime_core.dll';
      expect(
        findWvRuntime(['D:${sep}engine', 'D:${sep}models'], exists: existsWin, isWindows: true),
        'D:${sep}engine${sep}wv_runtime_core.dll',
      );
      expect(
        findWvRuntime(['/opt/engine'], exists: (p) => p == '/opt/engine/wv_runtime_core.so', isWindows: false),
        '/opt/engine/wv_runtime_core.so',
      );
      expect(findWvRuntime(['/empty'], exists: (_) => false, isWindows: false), isNull);
    });

    test('wires --wv-fastpath auto + dir + runtime when supported, strips when unsupported, respects off', () {
      const base = ['-c', '65536', '--moe-stream', 'model'];
      expect(
        withWvFastpathArgs(base, supported: true, wvModelDir: '/m/qwen4_16gb', wvRuntimePath: '/eng/wv_runtime_core.so'),
        [...base, '--wv-fastpath', 'auto', '--wv-model-dir', '/m/qwen4_16gb', '--wv-runtime', '/eng/wv_runtime_core.so'],
      );
      // Explicit --wv-fastpath off stays untouched.
      const off = [...base, '--wv-fastpath', 'off'];
      expect(
        withWvFastpathArgs(off, supported: true, wvModelDir: '/m/qwen4_16gb', wvRuntimePath: '/eng/wv_runtime_core.so'),
        off,
      );
      // Unsupported older engine strips all --wv-* flags cleanly.
      const full = [...base, '--wv-fastpath', 'on', '--wv-model-dir', '/m/qwen4_16gb', '--wv-greedy-fastpath=1'];
      expect(
        withWvFastpathArgs(full, supported: false, wvModelDir: '/m/qwen4_16gb', wvRuntimePath: '/eng/wv_runtime_core.so'),
        base,
      );
    });
  });

  group('Autotuner QSA KV arguments & plan parsing', () {
    test('autotunerArgs adds QSA context/KV/WV flags only when supported', () {
      expect(autotunerArgs('/m/qwen4.gguf', contextLength: 65536, kvType: 'q8_0'), ['--file', '/m/qwen4.gguf']);
      expect(
        autotunerArgs(
          '/m/qwen4.gguf',
          contextLength: 262144,
          kvType: 'f16',
          kvDiskPath: '/cache/qsa_kv_cold.kv',
          wvDir: '/m/qwen4_16gb',
          supportsQsaArgs: true,
        ),
        [
          '--file', '/m/qwen4.gguf',
          '--ctx', '262144',
          '--kv-type', 'bf16',
          '--kv-disk-path', '/cache/qsa_kv_cold.kv',
          '--wv-dir', '/m/qwen4_16gb',
        ],
      );
    });

    test('qsaKvPlanFrom parses 3-pool QSA KV plan & withTuning respects --flag=val overrides', () {
      final tune = <String, dynamic>{
        'threads': 8,
        'qsa_kv': {
          'tier': 'ram',
          'vram_tokens': 16384,
          'ram_tokens': 245760,
          'nvme_tokens': 0,
          'page_tokens': 16,
          'b_gdn_state_mib': 60.0,
          'b_idx_k_mib': 160.0,
          'b_qsa_kv_mib': 5120.0,
          'b_kv_hot_min_mib': 80.0,
          'qd_knee': 8,
          'qd_moe': 6,
          'qd_kv': 2,
          't_kv_io_ms': 0.12,
          'wv_fastpath': true,
        },
        'recommended_args': [
          '--moe-stream', 'model',
          '--kv-offload', 'ram',
          '--kv-vram-tokens', '16384',
          '--kv-ram-tokens', '245760',
          '--kv-page-tokens', '16',
          '--wv-fastpath', 'auto',
        ],
      };
      final plan = qsaKvPlanFrom(tune)!;
      expect(plan.tier, 'ram');
      expect(plan.vramTokens, 16384);
      expect(plan.ramTokens, 245760);
      expect(plan.pageTokens, 16);
      expect(plan.qdMoe + plan.qdKv <= plan.qdKnee, isTrue);
      expect(plan.wvFastpath, isTrue);

      // User's --kv-offload=none is preserved against autotuner's --kv-offload ram.
      final merged = withTuning(['-c', '65536', '--kv-offload=none'], tune);
      expect(merged, contains('--kv-offload=none'));
      expect(merged, isNot(contains('ram')));
      expect(merged, containsAllInOrder(['--wv-fastpath', 'auto']));
    });
  });

  group('Qwen4-35B-A3B KV sizing & 3-pool breakdown', () {
    test('kvCacheBytes and qsaKvPoolsBytes model Qwen4-35B-A3B and Qwen3.8-Flash-Next', () {
      expect(kvCacheBytes(modelId: 'qwen4-35b-a3b', tokens: 65536, quant: 'f16'), isNotNull);
      final p35 = qsaKvPoolsBytes(modelId: 'qwen4-35b-a3b', tokens: 65536, quant: 'f16')!;
      expect(p35.gdnStateBytes, 62914560);
      expect(p35.idxKBytes, 65536 * 10 * 32 * 2); // 40 MiB at 64k BF16
      expect(p35.qsaKvBytes, 65536 * 10 * 1024 * 2); // 1.25 GiB at 64k BF16
      expect(p35.hotMinBytes, 4096 * 10 * 1024 * 2); // 80 MiB hot floor
      expect(qsaKvPoolsBytes(modelId: 'qwen3.8-flash-next', tokens: 65536, quant: 'q8_0'), isNotNull);
      expect(qsaKvPoolsBytes(modelId: 'flint-40b', tokens: 65536, quant: 'q8_0'), isNull);
    });
  });

  group('/moe-stream/stats telemetry for qsa_kv_tier and wv_fastpath', () {
    test('EngineSnapshot and MemoryLayout parse qsa_kv_tier and wv_fastpath cleanly', () {
      final doc = <String, Object?>{
        'total': {
          'reply': {'tokens': 64, 'hits': 500, 'misses': 10, 'stall_ms': 4.0},
        },
        'layout': {
          'streamed_layers': 0,
          'kv_cache_mib': 1340.5,
          'qsa_kv_tier': {'tier': 'ram'},
          'wv_fastpath': {'active': true},
        },
        'qsa_kv_tier': {
          'active': true,
          'tier': 'ram',
          'vram_pages': 1024,
          'ram_pages': 3072,
          'nvme_pages': 0,
          'vram_hits': 4000,
          'ram_hits': 120,
          'nvme_hits': 0,
          'nvme_writes': 0,
          'ram_miss_rate': 0.029,
          'nvme_miss_rate': 0.0,
          'kv_io_ms': 1.8,
        },
        'wv_fastpath': {
          'active': true,
          'prefill_calls': 1,
          'prefill_tokens': 2048,
          'greedy_steps': 64,
          'logits_steps': 0,
          'mtp_calls': 12,
          'mtp_accepted': 38,
        },
      };
      final snap = EngineSnapshot.parse(doc)!;
      expect(snap.counters['kvVramHits'], 4000);
      expect(snap.counters['kvRamHits'], 120);
      expect(snap.counters['wvPrefillCalls'], 1);
      expect(snap.counters['wvPrefillTokens'], 2048);
      expect(snap.counters['wvMtpAccepted'], 38);
      expect(snap.gauges['kvVramPages'], 1024);
      expect(snap.gauges['kvRamPages'], 3072);
      expect(snap.gauges['wvFastpathActive'], 1);

      final layout = MemoryLayout.read(
        const [],
        '-c 65536 --kv-offload ram --wv-fastpath on',
        layout: snap.layout,
      );
      expect(layout.kvOffloadTier, 'ram');
      expect(layout.wvFastpath, isTrue);
      final roundtrip = MemoryLayout.fromJson(layout.toJson());
      expect(roundtrip.kvOffloadTier, 'ram');
      expect(roundtrip.wvFastpath, isTrue);
    });
  });

  group('1-click Qwen4 35B Store catalog, subfolder isolation & WV launcher flags', () {
    test('EngineBackend exposes Qwen4 35B with simple selector names and isolated subfolders', () async {
      final tmp = Directory.systemTemp.createTempSync('runmyai_q4_cat_');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final backend = EngineBackend(Storage(tmp));
      final catalog = await backend.loadCatalog();
      final q4 = catalog.firstWhere((m) => m.id == 'qwen4-35b');
      expect(q4.name, 'Qwen4 35B');
      expect(q4.lab, 'Qwen');
      expect(q4.files.map((f) => f.quantization).toList(), ['WV-v6.4 16GB', 'WV-v6.4 12GB']);
      expect(q4.files[0].subfolder, 'Qwen4-35B-WV-v6.4-16GB');
      expect(q4.files[1].subfolder, 'Qwen4-35B-WV-v6.4-12GB');
      for (final f in q4.files) {
        expect(f.parts.first, endsWith('.wv-launcher.gguf'));
        expect(f.parts, contains('embed_head_global.safetensors'));
        expect(f.parts, contains('ple_q4_0.safetensors'));
        expect(f.parts, isNot(contains('ple_q8_0.safetensors')));
        expect(f.parts.length, 56);
      }
      expect(kvCacheBytes(modelId: 'qwen4-35b', tokens: 65536, quant: 'q8_0'), isNotNull);
      expect(qsaKvPoolsBytes(modelId: 'qwen4-35b', tokens: 65536, quant: 'q8_0'), isNotNull);
    });

    test('subfolder keeps sibling WV quants isolated across scan, downloadedBytes, and delete', () async {
      final tmp = Directory.systemTemp.createTempSync('runmyai_q4_sub_');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final models = '${tmp.path}${Platform.pathSeparator}models';
      final folders = FolderSet(
        main: tmp.path,
        models: models,
        chats: '${tmp.path}${Platform.pathSeparator}chats',
        cache: '${tmp.path}${Platform.pathSeparator}cache',
      );
      const f16 = ModelFile(
        id: 'qwen4-35b/WV-v6.4-16GB',
        quantization: 'WV-v6.4 16GB',
        sizeBytes: 100,
        repo: 'Grawnch/Qwen4-35B-A3B-WV-v6.4-16GB-SM120',
        subfolder: 'Qwen4-35B-WV-v6.4-16GB',
        parts: ['q16.wv-launcher.gguf', 'embed_head_global.safetensors'],
      );
      const f12 = ModelFile(
        id: 'qwen4-35b/WV-v6.4-12GB',
        quantization: 'WV-v6.4 12GB',
        sizeBytes: 100,
        repo: 'Grawnch/Qwen4-35B-A3B-WV-v6.4-12GB-SM120',
        subfolder: 'Qwen4-35B-WV-v6.4-12GB',
        parts: ['q12.wv-launcher.gguf', 'embed_head_global.safetensors'],
      );
      final d16 = Directory(folders.downloadFolderFor(f16.subfolder))..createSync(recursive: true);
      final d12 = Directory(folders.downloadFolderFor(f12.subfolder))..createSync(recursive: true);
      for (final n in f16.parts) {
        File('${d16.path}${Platform.pathSeparator}$n').writeAsStringSync('16gb');
      }
      for (final n in f12.parts) {
        File('${d12.path}${Platform.pathSeparator}$n').writeAsStringSync('12gb');
      }

      expect(folders.folderWith(f16.parts, subfolder: f16.subfolder), d16.path);
      expect(folders.folderWith(f12.parts, subfolder: f12.subfolder), d12.path);

      await deleteModelFiles(models, f16);
      expect(d16.existsSync(), isFalse);
      expect(folders.folderWith(f16.parts, subfolder: f16.subfolder), isNull);
      // Deleting 16GB leaves 12GB untouched!
      expect(folders.folderWith(f12.parts, subfolder: f12.subfolder), d12.path);
    });

    test('autoCommand(wvFastpath: true) and withWvFastpathArgs(forceOn: true) strip --moe-stream and parse kv_plan', () {
      final cmd = autoCommand(65536, wvFastpath: true);
      expect(cmd, contains('--wv-fastpath on'));
      expect(cmd, isNot(contains('--moe-stream')));

      final args = withWvFastpathArgs(
        ['-c', '65536', '--moe-stream', 'model', '--moe-stream-elastic', '1', '--device', 'none'],
        supported: true,
        wvModelDir: '/models/Qwen4-35B-WV-v6.4-16GB',
        wvRuntimePath: '/engine/wv_runtime_core.so',
        forceOn: true,
      );
      expect(args, containsAllInOrder(['--wv-fastpath', 'on']));
      expect(args, containsAllInOrder(['--wv-model-dir', '/models/Qwen4-35B-WV-v6.4-16GB']));
      expect(args, containsAllInOrder(['--wv-runtime', '/engine/wv_runtime_core.so']));
      expect(args, isNot(contains('--moe-stream')));
      expect(args, isNot(contains('--moe-stream-elastic')));
      expect(args, isNot(contains('none')));

      final plan = qsaKvPlanFrom({
        'kv_plan': {
          'tier': 'none',
          'vram_tokens': 65536,
          'ram_tokens': 0,
          'nvme_tokens': 0,
          'page_tokens': 16,
          'wv_fastpath_eligible': true,
        },
      })!;
      expect(plan.tier, 'none');
      expect(plan.vramTokens, 65536);
      expect(plan.wvFastpath, isTrue);
    });

    test('ModelDownload writes multi-file WV checkpoint into its isolated subfolder and verifies SHA-256', () async {
      final tmp = Directory.systemTemp.createTempSync('runmyai_q4_dl_');
      final payloadLauncher = utf8.encode('GGUF_LAUNCHER_BYTES');
      final payloadWeights = utf8.encode('WV_SAFETENSORS_BYTES');
      final shaLauncher = sha256.convert(payloadLauncher).toString();
      final shaWeights = sha256.convert(payloadWeights).toString();

      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() async {
        await server.close(force: true);
        tmp.deleteSync(recursive: true);
      });
      server.listen((req) async {
        final p = req.uri.path;
        if (p == '/api/models/test/qwen4/tree/main') {
          req.response
            ..headers.contentType = ContentType.json
            ..write(jsonEncode([
              {'type': 'file', 'path': 'q4.wv-launcher.gguf', 'lfs': {'oid': shaLauncher, 'size': payloadLauncher.length}},
              {'type': 'file', 'path': 'embed_head_global.safetensors', 'lfs': {'oid': shaWeights, 'size': payloadWeights.length}},
            ]));
        } else if (p == '/test/qwen4/resolve/main/q4.wv-launcher.gguf') {
          req.response.add(payloadLauncher);
        } else if (p == '/test/qwen4/resolve/main/embed_head_global.safetensors') {
          req.response.add(payloadWeights);
        } else {
          req.response.statusCode = 404;
        }
        await req.response.close();
      });

      const file = ModelFile(
        id: 'qwen4-35b/WV-v6.4-16GB',
        quantization: 'WV-v6.4 16GB',
        sizeBytes: 39,
        repo: 'test/qwen4',
        subfolder: 'Qwen4-35B-WV-v6.4-16GB',
        parts: ['q4.wv-launcher.gguf', 'embed_head_global.safetensors'],
      );
      final models = '${tmp.path}${Platform.pathSeparator}models';
      final verified = <String>[];
      final dl = ModelDownload(
        file,
        models,
        server: Uri.http('${server.address.address}:${server.port}'),
        free: (_) async => 1 << 40,
        onVerified: (path, _) => verified.add(path),
      );
      expect(await dl.run(), isTrue);
      final sub = '$models${Platform.pathSeparator}Qwen4-35B-WV-v6.4-16GB';
      expect(File('$sub${Platform.pathSeparator}q4.wv-launcher.gguf').readAsBytesSync(), payloadLauncher);
      expect(File('$sub${Platform.pathSeparator}embed_head_global.safetensors').readAsBytesSync(), payloadWeights);
      expect(verified.length, 2);

      // FolderSet locates it inside the subfolder and marks it deletable from managed models dir.
      final folders = FolderSet(main: tmp.path, models: models, chats: tmp.path, cache: tmp.path);
      expect(folders.folderWith(file.parts, subfolder: file.subfolder), sub);
      expect(folders.downloadFolderFor(file.subfolder), sub);
    });
  });
}
