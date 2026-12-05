import 'dart:convert';

/// The autotuner's result: the last JSON line it printed (a driver may print its own lines before it), or null.
Map<String, dynamic>? parseAutotunerJson(String stdout) {
  for (final raw in const LineSplitter().convert(stdout).reversed) {
    final line = raw.trim();
    if (!line.startsWith('{') || !line.endsWith('}')) continue;
    try {
      final decoded = jsonDecode(line);
      if (decoded is Map<String, dynamic> && decoded['threads'] is int) return decoded;
    } on FormatException {
      continue;
    }
  }
  return null;
}

/// The drive's top read speed in GB/s that the autotuner measured for the model (the best of its `read_gbps` at each
/// number of readers); null when it measured none.
double? topReadSpeed(Map<String, dynamic>? t) {
  final speeds = [for (final v in (t?['read_gbps'] as List?) ?? const []) if (v is num && v > 0) v.toDouble()];
  return speeds.isEmpty ? null : speeds.reduce((a, b) => a > b ? a : b);
}

/// [args] with the flags the autotuner recommends for this PC and model put in (`recommended_args` of its result [t]:
/// `--moe-stream model`, the thread counts for replies and prompts, the fast cores, the SSD readers, the card of the
/// expert pool or the shared-memory mode, plus QSA tiered KV offload and `--wv-fastpath` when emitted). A flag the
/// command names already (as `--flag val` or `--flag=val`) keeps the command's value. Without a result (the autotuner is
/// missing, failed or was stopped) the command stands as it is: the engine then picks for itself.
List<String> withTuning(List<String> args, Map<String, dynamic>? t) {
  final rec = [for (final a in (t?['recommended_args'] as List?) ?? const []) '$a'];
  final out = [...args];
  bool has(String flag) => out.any((a) => a == flag || a.startsWith('$flag='));
  for (var i = 0; i < rec.length; i++) {
    // (no recommended value starts with a dash: a model word, counts, a hex mask, a device name, a tier name, a path)
    final valued = i + 1 < rec.length && !rec[i + 1].startsWith('-');
    if (!has(rec[i])) out.addAll([rec[i], if (valued) rec[i + 1]]);
    if (valued) i++;
  }
  return out;
}

/// Command-line arguments passed to TokenWing's `autotuner` for [modelPath].
/// When [supportsQsaArgs] is true, passes the requested context length, KV cache type, cold KV Direct-I/O file path,
/// and optional WV-v6.4/NVFP4 directory so the autotuner runs the Qwen4 3-pool QSA KV knapsack (`none` / `ram` / `nvme`).
List<String> autotunerArgs(
  String modelPath, {
  int? contextLength,
  String? kvType,
  String? kvDiskPath,
  String? wvDir,
  bool supportsQsaArgs = false,
}) => [
  '--file',
  modelPath,
  if (supportsQsaArgs) ...[
    if (contextLength != null && contextLength > 0) ...['--ctx', '$contextLength'],
    if (kvType != null && kvType.isNotEmpty) ...['--kv-type', kvType == 'f16' ? 'bf16' : 'fp8'],
    if (kvDiskPath != null && kvDiskPath.isNotEmpty) ...['--kv-disk-path', kvDiskPath],
    if (wvDir != null && wvDir.isNotEmpty) ...['--wv-dir', wvDir],
  ],
];

/// The Qwen4/QFN 3-pool QSA tiered KV plan emitted by TokenWing's `autotuner` under `qsa_kv`.
class QsaKvPlan {
  const QsaKvPlan({
    required this.tier,
    required this.vramTokens,
    required this.ramTokens,
    required this.nvmeTokens,
    required this.pageTokens,
    this.bGdnStateMiB = 0,
    this.bIdxKMiB = 0,
    this.bQsaKvMiB = 0,
    this.bKvHotMinMiB = 0,
    this.qdKnee = 0,
    this.qdMoe = 0,
    this.qdKv = 0,
    this.tKvIoMs = 0,
    this.wvFastpath = false,
  });

  /// `none` (100% VRAM), `ram` (hot VRAM LRU + warm Host RAM), or `nvme` (VRAM + RAM + Direct-I/O cold NVMe).
  final String tier;
  final int vramTokens;
  final int ramTokens;
  final int nvmeTokens;
  final int pageTokens;
  final double bGdnStateMiB;
  final double bIdxKMiB;
  final double bQsaKvMiB;
  final double bKvHotMinMiB;
  final int qdKnee;
  final int qdMoe;
  final int qdKv;
  final double tKvIoMs;
  final bool wvFastpath;
}

/// Reads the `kv_plan` (or legacy `qsa_kv`) plan from an autotuner JSON document [t]; null when absent.
QsaKvPlan? qsaKvPlanFrom(Map<String, dynamic>? t) {
  final raw = t?['kv_plan'] ?? t?['qsa_kv'];
  if (raw is! Map) return null;
  final tier = raw['tier'] ?? raw['kv_offload'];
  if (tier is! String || tier.isEmpty) return null;
  int i(String k) => (raw[k] as num?)?.toInt() ?? 0;
  double d(String k) => (raw[k] as num?)?.toDouble() ?? 0.0;
  return QsaKvPlan(
    tier: tier,
    vramTokens: i('vram_tokens'),
    ramTokens: i('ram_tokens'),
    nvmeTokens: i('nvme_tokens'),
    pageTokens: i('page_tokens'),
    bGdnStateMiB: d('b_gdn_state_mib'),
    bIdxKMiB: d('b_idx_k_mib'),
    bQsaKvMiB: d('b_qsa_kv_mib'),
    bKvHotMinMiB: d('b_kv_hot_min_mib'),
    qdKnee: i('qd_knee'),
    qdMoe: i('qd_moe'),
    qdKv: i('qd_kv'),
    tKvIoMs: d('t_kv_io_ms'),
    wvFastpath: raw['wv_fastpath_eligible'] == true || raw['wv_fastpath'] == true || raw['full_weights_in_vram'] == true,
  );
}

/// A size of graphics card memory as the engine reads it, in MiB.
String vramSize(double gib) => '${(gib * 1024).round()}MiB';

/// The value of `--moe-stream-vram-free`: each card's own VRAM headroom ([headroomGiB], one per card in the order of [cards]).
/// Named cards get the list form (`POOL=512MiB,FAST=...`, the pool's card first), which also keeps the headroom free when the
/// engine fits whole layers; cards without a name yet (read before the autotuner's first run) the pool's single size.
String vramFreeValue(List<({String name, int mib})> cards, List<double> headroomGiB) {
  if (cards.any((c) => c.name.isEmpty)) return vramSize(headroomGiB.last);
  final last = cards.length - 1;
  return [
    for (final i in [last, for (var i = 0; i < last; i++) i]) '${cards[i].name}=${vramSize(headroomGiB[i])}',
  ].join(',');
}

/// What each card's setting is saved under: its name as the engine lists it (with its place in the list when two cards
/// share a name); the one unnamed card read before the autotuner's first run is "gpu".
List<String> cardKeys(List<({String name, int mib})> cards) => [
  for (var i = 0; i < cards.length; i++)
    cards[i].name.isEmpty
        ? 'gpu'
        : cards.where((c) => c.name == cards[i].name).length > 1
        ? '${cards[i].name}#$i'
        : cards[i].name,
];

/// The cards from the autotuner's result, fastest first. Without a separate card, a built-in GPU that can use 24 GiB or more
/// counts as one (a DGX Spark's GB10, a Strix Halo: Flint 76.7 and 64.8 tok/s on it against 28.2 and 32.1 CPU-only); the small
/// built-in GPUs of ordinary laptops (about half of a smaller RAM) stay unused.
List<({String name, int mib})> cardsFrom(Map<String, dynamic> tune) {
  // fastest first by the measured read speed, then the larger
  List<({String name, int mib})> read(String key) {
    final list = [for (final g in (tune[key] as List?) ?? const []) g as Map];
    list.sort((a, b) {
      final s = ((b['gbps'] as num?) ?? 0).compareTo((a['gbps'] as num?) ?? 0);
      return s != 0 ? s : (b['mib'] as int) - (a['mib'] as int);
    });
    return [for (final g in list) (name: g['name'] as String, mib: g['mib'] as int)];
  }
  final cards = read('gpus');
  if (cards.isNotEmpty) return cards;
  return read('igpus').where((g) => g.mib >= 24 * 1024).take(1).toList();
}

/// Whether this PC's NVIDIA cards need the engine built with CUDA 12, from `nvidia-smi --query-gpu=compute_cap,driver_version
/// --format=csv,noheader` (one "7.5, 580.65.06" line per card): CUDA 13 runs neither cards older than the RTX 20 series
/// (compute capability under 7.5: Maxwell, Pascal, Volta) nor drivers older than 580. Null output = no NVIDIA card (no need);
/// output that does not read as such lines = a driver too old for the query, which CUDA 13 cannot use either.
bool needsCuda12(String? nvidiaSmi) {
  if (nvidiaSmi == null) return false;
  final lines = nvidiaSmi.trim().split('\n').where((l) => l.trim().isNotEmpty).toList();
  if (lines.isEmpty) return false;
  for (final l in lines) {
    final f = l.split(',').map((x) => x.trim()).toList();
    final cc = f.isNotEmpty ? double.tryParse(f[0]) : null;
    final driver = f.length > 1 ? int.tryParse(f[1].split('.').first) : null;
    if (cc == null || driver == null || cc < 7.5 || driver < 580) return true;
  }
  return false;
}

