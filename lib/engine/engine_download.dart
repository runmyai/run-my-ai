import 'dart:async';
import 'dart:convert';
import 'dart:ffi' show Abi;
import 'dart:io';
import 'dart:isolate';

import 'package:archive/archive_io.dart';

import '../benchmark/hardware.dart';
import '../data/models.dart';
import '../system/downloads.dart';
import '../system/folders.dart';
import '../system/github.dart';
import '../system/signature.dart';
import 'tuning.dart';

/// Where the engine's releases are listed: the latest release of TokenWing on GitHub.
Uri get engineReleases => gitHubApi().resolve('/repos/runmyai/tokenwing/releases/latest');

/// What the app needs to know of a graphics card to pick the engine build: its make and its own video memory.
enum GpuBrand { nvidia, amd, other }

typedef DetectedGpu = ({GpuBrand brand, int mib});

/// The engine builds released for a system ('linux' / 'windows') and CPU ('x64' / 'arm64'), in the order the list shows them.
List<String> engineBuilds(String os, String arch) => switch ((os, arch)) {
  ('windows', 'arm64') => const ['cpu'],
  ('windows', _) => const ['cuda13', 'cuda12', 'hip', 'vulkan', 'cpu'],
  (_, 'arm64') => const ['cuda13', 'cpu'],
  _ => const ['cuda13', 'cuda12', 'rocm', 'vulkan', 'cpu'],
};

/// The release file of one build, e.g. `tokenwing-linux-x64-cuda13.tar.gz`.
String engineAsset(String os, String arch, String build) =>
    'tokenwing-$os-$arch-$build.${os == 'windows' ? 'zip' : 'tar.gz'}';

/// What a build is called in the list.
String engineBuildLabel(String build) => switch (build) {
  'cuda13' => 'NVIDIA (CUDA 13)',
  'cuda12' => 'NVIDIA, older cards or drivers (CUDA 12)',
  'rocm' => 'AMD (ROCm)',
  'hip' => 'AMD (HIP)',
  'vulkan' => 'Other graphics cards (Vulkan)',
  'cpu' => 'No graphics card (CPU only)',
  _ => build,
};

/// The build that suits this PC: NVIDIA -> CUDA 13, or CUDA 12 when the cards or the driver are too old for it ([cuda12],
/// see needsCuda12); AMD -> ROCm (HIP on Windows); other cards -> Vulkan; none -> CPU only; an ARM64 PC: CUDA 13 with an
/// NVIDIA GPU (DGX Spark), else CPU only. With cards of two makes the make with more video memory is used ([mixed] is then
/// true). A card with less than 2 GiB of its own memory (a laptop's built-in GPU beside a separate card) counts only when
/// there is nothing else.
({String build, bool mixed}) pickEngineBuild({
  required String os,
  required String arch,
  required List<DetectedGpu> gpus,
  required bool cuda12,
}) {
  final big = gpus.where((g) => g.mib >= 2048).toList();
  // Without a card of 2 GiB, a small built-in AMD chip (the memory set aside for it) counts only when nothing else is
  // there: beside an NVIDIA card whose driver is missing (a container without NVIDIA's runtime, or the open driver),
  // the NVIDIA card is the one to build for.
  final besideBuiltIn = gpus.where((g) => !(g.brand == GpuBrand.amd && g.mib < 2048)).toList();
  final counted = big.isNotEmpty ? big : (besideBuiltIn.isNotEmpty ? besideBuiltIn : gpus);
  final memory = <GpuBrand, int>{};
  for (final g in counted) {
    memory[g.brand] = (memory[g.brand] ?? 0) + g.mib;
  }
  // ties go to the make listed first in GpuBrand
  final brand = GpuBrand.values
      .where(memory.containsKey)
      .fold<GpuBrand?>(null, (best, b) => best == null || memory[b]! > memory[best]! ? b : best);
  final offered = engineBuilds(os, arch);
  final wanted = switch (brand) {
    GpuBrand.nvidia => cuda12 && arch != 'arm64' ? 'cuda12' : 'cuda13',
    GpuBrand.amd => os == 'windows' ? 'hip' : 'rocm',
    GpuBrand.other => 'vulkan',
    null => 'cpu',
  };
  return (build: offered.contains(wanted) ? wanted : 'cpu', mixed: memory.length > 1);
}

/// The cards on a Linux PC: the NVIDIA ones from `nvidia-smi --query-gpu=memory.total --format=csv,noheader,nounits` ([nvidiaSmi],
/// null when it did not run; a card whose memory reads "[N/A]", like a DGX Spark's, counts with 0), the others from
/// /sys/class/drm: AMD with its video memory, Intel as "other", and an NVIDIA card without NVIDIA's driver as "other"
/// (only Vulkan can use it then). Other makes (a virtual machine's display) are left out.
/// shortcut: Intel's separate Arc cards count with 0 MiB (their memory is not read from sysfs yet).
List<DetectedGpu> linuxGpus({String? nvidiaSmi, required FileSource sys}) {
  final nvidia = [
    for (final line in const LineSplitter().convert(nvidiaSmi ?? ''))
      if (line.trim().isNotEmpty) (brand: GpuBrand.nvidia, mib: int.tryParse(line.trim()) ?? 0),
  ];
  const drm = '/sys/class/drm';
  final cards = [
    for (final n in sys.list(drm))
      if (RegExp(r'^card\d+$').hasMatch(n)) n,
  ]..sort();
  return [
    ...nvidia,
    for (final card in cards)
      ?switch (sys.read('$drm/$card/device/vendor')?.trim()) {
        '0x1002' => (
          brand: GpuBrand.amd,
          mib: (int.tryParse(sys.read('$drm/$card/device/mem_info_vram_total')?.trim() ?? '') ?? 0) >> 20,
        ),
        '0x8086' => (brand: GpuBrand.other, mib: 0),
        '0x10de' when nvidia.isEmpty => (brand: GpuBrand.other, mib: 0),
        _ => null,
      },
  ];
}

/// The cards on a Windows PC other than NVIDIA's (those come from nvidia-smi): lines of `maker|AdapterRAM bytes` from
/// Win32_VideoController.
/// shortcut: AdapterRAM stops at 4 GiB, so an AMD card beside an NVIDIA one with more than 4 GiB loses; read the registry's
/// qwMemorySize when Windows is tested.
List<DetectedGpu> windowsGpus(String text) => [
  for (final line in const LineSplitter().convert(text))
    if (line.split('|') case [final maker, final ram])
      ?switch (maker.toLowerCase()) {
        final m when m.contains('advanced micro') || m.contains('amd') || m.contains('ati ') => (
          brand: GpuBrand.amd,
          mib: (int.tryParse(ram.trim()) ?? 0) >> 20,
        ),
        final m when m.contains('intel') || m.contains('qualcomm') => (brand: GpuBrand.other, mib: 0),
        _ => null,
      },
];

/// This PC's system and CPU in the release files' words.
String get thisOs => Platform.isWindows ? 'windows' : 'linux';
String get thisArch => Abi.current() == Abi.linuxArm64 || Abi.current() == Abi.windowsArm64 ? 'arm64' : 'x64';

Future<String?> _run(String program, List<String> args) async {
  try {
    final r = await Process.run(program, args);
    return r.exitCode == 0 ? r.stdout as String : null;
  } on ProcessException {
    return null;
  }
}

/// The build for this PC, read from its cards (see [pickEngineBuild]).
Future<({String build, bool mixed})> pickEngineBuildHere() async {
  final smi = await _run('nvidia-smi', ['--query-gpu=memory.total', '--format=csv,noheader,nounits']);
  final gpus = [
    if (Platform.isWindows) ...[
      for (final line in const LineSplitter().convert(smi ?? ''))
        if (line.trim().isNotEmpty) (brand: GpuBrand.nvidia, mib: int.tryParse(line.trim()) ?? 0),
      ...windowsGpus(
        await _run('powershell', [
              '-NoProfile',
              '-Command',
              // the cards present; each one's memory from its driver's 64-bit value when there (AdapterRAM is 32-bit: any
              // card above 4 GiB read as 4 GiB, so a big AMD card beside a smaller NVIDIA one got the CUDA build)
              r"$r = Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Class\{4d36e968-e325-11ce-bfc1-08002be10318}\0*' -ErrorAction SilentlyContinue; "
              r"Get-CimInstance Win32_VideoController | ForEach-Object { $n = $_.Name; "
              r"$q = ($r | Where-Object DriverDesc -eq $n | Select-Object -First 1).'HardwareInformation.qwMemorySize'; "
              r"$_.AdapterCompatibility + '|' + $(if ($q) { $q } else { $_.AdapterRAM }) }",
            ]) ??
            '',
      ),
    ] else
      ...linuxGpus(nvidiaSmi: smi, sys: const DiskFiles()),
  ];
  var cuda12 = false;
  if (gpus.any((g) => g.brand == GpuBrand.nvidia)) {
    cuda12 = needsCuda12(
      await _run('nvidia-smi', ['--query-gpu=compute_cap,driver_version', '--format=csv,noheader']) ?? 'unreadable',
    );
  }
  return pickEngineBuild(os: thisOs, arch: thisArch, gpus: gpus, cuda12: cuda12);
}

// ---- The release --------------------------------------------------------------------------------------------------

/// One release of the engine: its tag (`v0.1.0`) and its files by name.
class EngineRelease {
  const EngineRelease(this.tag, this.assets);

  final String tag;
  final Map<String, ({Uri url, int size})> assets;
}

/// The latest release from GitHub's API at [api]; null when there is none to be seen (no release yet, or the repo is not
/// public). Throws [DownloadFailure] when GitHub cannot be reached or refuses.
Future<EngineRelease?> latestEngineRelease(HttpClient client, Uri api) async {
  try {
    final request = await client.getUrl(api);
    request.headers.set(HttpHeaders.acceptHeader, 'application/vnd.github+json');
    final response = await request.close();
    final body = await response.transform(utf8.decoder).join();
    if (response.statusCode == 404) return null;
    if (response.statusCode != 200) {
      throw DownloadFailure('GitHub answered with an error (${response.statusCode}). Try again in a few minutes.');
    }
    final json = jsonDecode(body);
    if (json case {'tag_name': final String tag, 'assets': final List assets}) {
      return EngineRelease(tag, {
        for (final a in assets)
          if (a case {'name': final String name, 'size': final int size, 'browser_download_url': final String url})
            name: (url: Uri.parse(url), size: size),
      });
    }
    return null;
  } on IOException {
    throw const DownloadFailure('Could not reach GitHub. Check the internet connection, then try again.');
  } on FormatException {
    throw const DownloadFailure('GitHub sent an answer that could not be read. Try again in a few minutes.');
  }
}

// ---- The installed engine ------------------------------------------------------------------------------------------

/// The file in the engine folder that says which build and version were installed (for updates).
const installedFileName = 'build.json';

/// The build and version of the downloaded engine in [folder]; null when the engine there was not downloaded by the app.
({String build, String version})? installedEngine(String folder) {
  try {
    final json = jsonDecode(File('$folder${Platform.pathSeparator}$installedFileName').readAsStringSync());
    if (json case {'build': final String build, 'version': final String version}) {
      return (build: build, version: version);
    }
  } on FileSystemException {
    // Not downloaded.
  } on FormatException {
    // Damaged: treated as not downloaded.
  }
  return null;
}

/// The engine's program name on this system.
String get engineProgram => Platform.isWindows ? 'llama-server.exe' : 'llama-server';

// ---- The download -------------------------------------------------------------------------------------------------

/// The download of one engine build of [release] into [engineFolder]: fetched (continued where a pause left it, with
/// HTTP ranges) into `<asset>.<tag>.part` in the engine folder's parent, checked against the release's SHA256SUMS,
/// unpacked into a new folder beside it, and only when that is complete swapped in for the old engine. [stop] pauses
/// (what is written stays); [cancel] also deletes it.
class EngineDownload {
  EngineDownload({
    required this.release,
    required this.asset,
    required this.build,
    required this.engineFolder,
    this.free = freeBytes,
    this.onProgress,
    this.unpack = unpackArchive,
    this.beforeInstall,
    this.installTop = 'tokenwing',
    this.installMarker,
    this.apart,
  });

  final EngineRelease release;
  final String asset, build, engineFolder;

  /// The one top folder inside the unpacked archive / file list that holds the installed files (the engine's
  /// `tokenwing` folder; the runtime installer passes `runtime`).
  final String installTop;

  /// The file (relative to [installTop]) whose presence proves the install is complete; the engine program by
  /// default.
  final String? installMarker;

  /// The path of a file of the build whose bytes are also told on their own ([DownloadProgress.apart]).
  final String? apart;
  final Future<int?> Function(String path) free;
  final void Function(DownloadProgress progress)? onProgress;

  /// Unpacks an archive into a folder (tests give a failing one).
  final Future<void> Function(String archive, String folder) unpack;

  /// Called once the download is checked, before the old engine is replaced (Settings stops a running engine here).
  final Future<void> Function()? beforeInstall;

  HttpClient? _client;
  var _stopped = false;
  final _speed = <(int, int)>[];

  String get _parent => Directory(engineFolder).parent.path;
  File get part => File('$_parent${Platform.pathSeparator}$asset.${release.tag}.part');

  void stop() {
    _stopped = true;
    _client?.close(force: true);
    _files?.stop();
  }

  /// Stops and deletes what was downloaded.
  void cancel() {
    stop();
    try {
      part.deleteSync();
    } on FileSystemException {
      // Nothing written yet.
    }
  }

  /// Downloads, checks and installs the build. True when it is installed; false when [stop] was called. Throws
  /// [DownloadFailure].
  Future<bool> run() async {
    final file = release.assets[asset];
    if (file == null) throw DownloadFailure('This release has no $asset.');
    final client = _client = HttpClient()..connectionTimeout = const Duration(seconds: 20);
    Timer? ticks;
    try {
      Directory(_parent).createSync(recursive: true);
      final Map<String, String> sums;
      try {
        sums = await signedSums(client, release.assets);
      } on IOException {
        if (_stopped) return false;
        throw const DownloadFailure('Could not reach GitHub. Check the internet connection, then press Resume.');
      }
      // a release with a file list: only the files this PC does not have yet are downloaded
      if (release.assets[engineFilesName] case final list? when sums.containsKey(engineFilesName)) {
        return await _runFiles(client, list.url, sums[engineFilesName]!);
      }
      final sha = sums[asset];
      if (sha == null) throw DownloadFailure('The release has no checksum for $asset, so it was not installed.');

      var have = part.existsSync() ? part.lengthSync() : 0;
      if (have > file.size) {
        part.deleteSync();
        have = 0;
      }
      // the packed file, the unpacked engine and the old engine until the swap
      final needed = file.size * 3 + spareBytes - have;
      final room = await free(_parent);
      if (_stopped) return false;
      if (room != null && room < needed) {
        throw DownloadFailure(
          'Not enough free space. Free ${((needed - room) / 1e9).toStringAsFixed(1)} GB on the drive of $_parent '
          '(the engine needs ${(file.size * 3 / 1e9).toStringAsFixed(1)} GB while it is unpacked, and 0.5 GB to '
          'spare), then try again.',
        );
      }

      var done = have;
      void tell({bool checking = false}) {
        final now = DateTime.now().millisecondsSinceEpoch;
        _speed
          ..add((now, done))
          ..removeWhere((s) => now - s.$1 > 5000);
        final seconds = (_speed.last.$1 - _speed.first.$1) / 1000;
        onProgress?.call(
          DownloadProgress(
            done: done,
            total: file.size,
            bytesPerSecond: seconds >= 1 ? (_speed.last.$2 - _speed.first.$2) / seconds : null,
            checking: checking,
          ),
        );
      }

      ticks = Timer.periodic(const Duration(milliseconds: 500), (_) => tell());
      tell();
      if (have < file.size) {
        try {
          final request = await client.getUrl(file.url);
          if (have > 0) request.headers.set(HttpHeaders.rangeHeader, 'bytes=$have-');
          final response = await request.close();
          // a server that ignores the range sends the whole file again
          final append = response.statusCode == 206;
          if (!append && response.statusCode != 200) {
            await response.drain<void>();
            throw DownloadFailure('GitHub answered with an error (${response.statusCode}). Try again.');
          }
          if (!append) done = 0;
          final out = part.openWrite(mode: append ? FileMode.append : FileMode.write);
          try {
            await for (final data in response.timeout(downloadIdleTimeout)) {
              out.add(data);
              done += data.length;
            }
          } finally {
            await out.close();
          }
        } on Exception catch (e) {
          if (e is! IOException && e is! TimeoutException) rethrow;
          if (_stopped) return false;
          throw const DownloadFailure('The download broke off. Check the internet connection, then press Resume.');
        }
        if (_stopped) return false;
        if (part.lengthSync() != file.size) {
          throw const DownloadFailure('The download broke off. Check the internet connection, then press Resume.');
        }
      }
      ticks.cancel();
      tell(checking: true);
      if (!await checksumMatches(part.path, RemoteFile(asset, file.size, sha256: sha))) {
        part.deleteSync();
        throw const DownloadFailure(
          'The engine was damaged in the download. Press Download to get it again.',
          broken: true,
        );
      }
      await beforeInstall?.call();
      await install(part.path);
      return true;
    } finally {
      ticks?.cancel();
      client.close(force: true);
    }
  }

  /// Unpacks [archive] into a new folder beside the engine folder and swaps it in for the old engine, then deletes the
  /// archive. A failed unpack leaves the old engine as it was.
  Future<void> install(String archive) async {
    final fresh = Directory('$engineFolder.new'), old = Directory('$engineFolder.old');
    for (final d in [fresh, old]) {
      if (d.existsSync()) d.deleteSync(recursive: true);
    }
    try {
      await unpack(archive, fresh.path);
    } on Object catch (e) {
      if (fresh.existsSync()) fresh.deleteSync(recursive: true);
      throw DownloadFailure('The engine could not be unpacked ($e). Nothing was changed; try again.');
    }
    // the archive holds one top folder with the engine in it
    final inside = fresh.listSync();
    final top = inside.length == 1 && inside.single is Directory ? inside.single.path : fresh.path;
    _swapIn(top);
  }

  /// Puts the complete engine in [top] (inside the folder `<engine>.new`) in place of the old engine, then deletes what is
  /// left of the download. A failure leaves the old engine as it was. When [listSha256] is given (a file-list
  /// install), the record also says which file list made this build (`filesSha256`) and each file's checksum
  /// (`files`), so a later check can tell an unchanged build from a changed one without reading the folder.
  void _swapIn(String top, {String? listSha256, Map<String, String>? fileShas}) {
    final sep = Platform.pathSeparator;
    final fresh = Directory('$engineFolder.new'), old = Directory('$engineFolder.old');
    if (!File('$top$sep${(installMarker ?? engineProgram).replaceAll('/', sep)}').existsSync()) {
      fresh.deleteSync(recursive: true);
      throw const DownloadFailure('The download did not hold the engine. Nothing was changed.');
    }
    File('$top$sep$installedFileName').writeAsStringSync(jsonEncode({
      'build': build,
      'version': release.tag,
      'asset': asset,
      'filesSha256': ?listSha256,
      'files': ?fileShas,
    }));
    final engine = Directory(engineFolder);
    try {
      if (engine.existsSync()) engine.renameSync(old.path);
      Directory(top).renameSync(engineFolder);
    } on FileSystemException {
      if (old.existsSync()) old.renameSync(engineFolder);
      if (fresh.existsSync()) fresh.deleteSync(recursive: true);
      throw const DownloadFailure('The new engine could not be put in place (is it running?). Nothing was changed.');
    }
    for (final d in [old, fresh]) {
      if (d.existsSync()) d.deleteSync(recursive: true);
    }
    // this download and any other build's paused one, and the files of a file-by-file download
    for (final f in Directory(_parent).listSync()) {
      final name = f.path.split(Platform.pathSeparator).last;
      if (f is File && name.startsWith('tokenwing-') && name.endsWith('.part')) f.deleteSync();
      if (f is Directory && name.startsWith('.engine-files-')) f.deleteSync(recursive: true);
    }
  }

  /// The file-by-file install: the release's file list (checked against its signed [sha]) names every file of the
  /// build with its checksum; a file the engine here already has is copied from it, the others are downloaded from
  /// the list's store (continued after a pause, each checked), and the new engine is put together beside the old one
  /// and swapped in. True when installed; false when [stop] was called.
  Future<bool> _runFiles(HttpClient client, Uri listUrl, String sha) async {
    final prepared = await _prepareFiles(client, listUrl, sha);
    if (prepared.staged case final staged?) {
      await _assembleAndSwap(staged, have: prepared.have);
      return true;
    }
    return false;
  }

  /// Fetches the release's file list (checked against its signed [sha]), compares it with [currentListSha256]
  /// before touching the installed folder, and downloads the files the installed build does not have into the
  /// staging folder beside it. Nothing is swapped. Null when [stop] was called or the list is the one already
  /// installed ([unchanged] says which).
  Future<({bool unchanged, String listSha256, StagedEngineFiles? staged, Map<String, String>? have})> _prepareFiles(
    HttpClient client,
    Uri listUrl,
    String sha, {
    String? currentListSha256,
  }) async {
    final sep = Platform.pathSeparator;
    final listBytes = await fetchBytes(client, listUrl, 'The engine file list');
    if (sha256Hex(listBytes) != sha) {
      throw const DownloadFailure('The engine file list does not match its checksum, so nothing was installed.', broken: true);
    }
    if (currentListSha256 != null && currentListSha256 == sha) {
      return (unchanged: true, listSha256: sha, staged: null, have: null);
    }
    final list = parseEngineFiles(utf8.decode(listBytes), engineBuildName(asset));
    if (list == null) throw DownloadFailure('The release lists no files for $asset.');
    // Staging is per build now; a download paused under the old shared name
    // (`.engine-files-<tag>`, before the build suffix) continues there
    // instead of starting over when the current folder does not exist yet.
    final currentStaging = '$_parent$sep.engine-files-${release.tag}-$build';
    final legacyStaging = '$_parent$sep.engine-files-${release.tag}';
    final staging = !Directory(currentStaging).existsSync() && Directory(legacyStaging).existsSync()
        ? legacyStaging
        : currentStaging;
    Directory(staging).createSync(recursive: true);
    // what the engine here already has, by checksum
    final have = <String, String>{};
    if (Directory(engineFolder).existsSync()) {
      for (final e in Directory(engineFolder).listSync(recursive: true, followLinks: false)) {
        if (e is File) have.putIfAbsent(await sha256OfFile(e.path), () => e.path);
      }
    }
    if (_stopped) return (unchanged: false, listSha256: sha, staged: null, have: null);
    final needed = <String, int>{};
    for (final f in list.files) {
      if (f.sha256 case final s? when !have.containsKey(s)) needed[s] = f.size!;
    }
    final room = await free(_parent);
    final total = list.files.fold<int>(0, (sum, f) => sum + (f.size ?? 0));
    final want = needed.values.fold<int>(0, (a, b) => a + b) + total + spareBytes;
    if (room != null && room < want) {
      throw DownloadFailure(
        'Not enough free space. Free ${((want - room) / 1e9).toStringAsFixed(1)} GB on the drive of $_parent, then try again.',
      );
    }
    if (needed.isNotEmpty) {
      final download = _files = ModelDownload(
        ModelFile(id: list.repo, quantization: '', sizeBytes: needed.values.fold(0, (a, b) => a + b), repo: list.repo,
            parts: needed.keys.toList()),
        staging,
        server: list.server,
        known: [for (final MapEntry(:key, :value) in needed.entries) RemoteFile(key, value, sha256: key)],
        onProgress: onProgress,
        free: free,
        apart: list.files.where((f) => f.path == apart).firstOrNull?.sha256,
      );
      if (_stopped || !await download.run()) return (unchanged: false, listSha256: sha, staged: null, have: null);
    }
    final staged = (listSha256: sha, stagingDir: staging, files: list.files);
    return (unchanged: false, listSha256: sha, staged: staged, have: have);
  }

  /// Downloads a changed build beside the installed one without putting it in place, for refreshes that must not
  /// replace files under a running process: the caller saves the returned [StagedEngineFiles] and later calls
  /// [applyStaged] when nothing is running. When the release's file list is still the one recorded in
  /// [currentListSha256] (the installed record's checksum), no file is read or downloaded and [unchanged] is true.
  Future<({bool unchanged, String listSha256, StagedEngineFiles? staged})> stageFiles({String? currentListSha256}) async {
    final file = release.assets[asset];
    if (file == null) throw DownloadFailure('This release has no $asset.');
    final client = _client = HttpClient()..connectionTimeout = const Duration(seconds: 20);
    try {
      Directory(_parent).createSync(recursive: true);
      final Map<String, String> sums;
      try {
        sums = await signedSums(client, release.assets);
      } on IOException {
        if (_stopped) return (unchanged: false, listSha256: '', staged: null);
        throw const DownloadFailure('Could not reach GitHub. Check the internet connection, then press Resume.');
      }
      final list = release.assets[engineFilesName];
      if (list == null || !sums.containsKey(engineFilesName)) {
        throw DownloadFailure('This release has no file list for $asset, so it cannot be staged.');
      }
      final prepared = await _prepareFiles(client, list.url, sums[engineFilesName]!, currentListSha256: currentListSha256);
      return (unchanged: prepared.unchanged, listSha256: prepared.listSha256, staged: prepared.staged);
    } finally {
      client.close(force: true);
    }
  }

  /// Puts a build downloaded by [stageFiles] in place of the installed one. Files the installed build already
  /// has are copied from it (checksummed here, at apply time only); the rest come from the staging folder.
  Future<bool> applyStaged(StagedEngineFiles staged) async {
    if (_stopped) return false;
    await _assembleAndSwap(staged);
    return true;
  }

  /// Puts the staged files together beside the installed build and swaps the result in.
  Future<void> _assembleAndSwap(StagedEngineFiles staged, {Map<String, String>? have}) async {
    final sep = Platform.pathSeparator;
    final staging = staged.stagingDir;
    final files = staged.files;
    have ??= <String, String>{};
    if (have.isEmpty && Directory(engineFolder).existsSync()) {
      for (final e in Directory(engineFolder).listSync(recursive: true, followLinks: false)) {
        if (e is File) have.putIfAbsent(await sha256OfFile(e.path), () => e.path);
      }
    }
    // Every needed file must be staged or already installed before anything
    // is assembled (a staged blob can be missing after an interrupted apply
    // or a cleanup of the staging folder). Fail cleanly, changing nothing.
    for (final f in files) {
      if (f.link != null || f.sha256 == null) continue;
      if (!File('$staging$sep${f.sha256}').existsSync() && !have.containsKey(f.sha256)) {
        throw DownloadFailure(
          'A staged file for ${f.path} is missing, so the new build was not put together. Nothing was changed.',
        );
      }
    }
    await beforeInstall?.call();
    final fresh = Directory('$engineFolder.new');
    if (fresh.existsSync()) fresh.deleteSync(recursive: true);
    final top = '${fresh.path}$sep$installTop';
    try {
      for (final f in files) {
        final path = '$top$sep${f.path.replaceAll('/', sep)}';
        File(path).parent.createSync(recursive: true);
        if (f.link case final target?) {
          if (!Platform.isWindows) Link(path).createSync(target);
          continue;
        }
        final stagedFile = File('$staging$sep${f.sha256}');
        // Copy, never move: an interrupted assembly must leave the staged
        // blobs in place so a later retry can still complete.
        File(stagedFile.existsSync() ? stagedFile.path : have[f.sha256]!).copySync(path);
        if (f.program && !Platform.isWindows) await Process.run('chmod', ['755', path]);
      }
    } on FileSystemException catch (e) {
      if (fresh.existsSync()) fresh.deleteSync(recursive: true);
      throw DownloadFailure('The new engine could not be put together (${e.message}). Nothing was changed.');
    }
    _swapIn(
      top,
      listSha256: staged.listSha256,
      fileShas: {for (final f in files) f.path: ?f.sha256},
    );
  }

  ModelDownload? _files;
}

/// The release's list of every file of every build (see the engine's tokenwing-tools/release/engine_files.py).
const engineFilesName = 'engine-files.json';

/// The build's name in the file list: the asset without `tokenwing-` and its extension (`linux-x64-cuda13`).
String engineBuildName(String asset) =>
    asset.replaceFirst('tokenwing-', '').replaceFirst(RegExp(r'\.(tar\.gz|zip)$'), '');

/// One entry of a build in the file list: a file (size, checksum, whether it is a program) or a link.
typedef EngineFileEntry = ({String path, int? size, String? sha256, bool program, String? link});

/// A build downloaded by [EngineDownload.stageFiles] but not yet put in place: the file list's checksum, the
/// folder holding the downloaded blobs (by checksum), and the list's entries.
typedef StagedEngineFiles = ({String listSha256, String stagingDir, List<EngineFileEntry> files});

/// The files of [build] in an engine file list, and where they are stored (a Hugging Face server and repo); null when
/// the list is not one this app reads or has no such build.
({Uri server, String repo, List<EngineFileEntry> files})? parseEngineFiles(String text, String build) {
  try {
    final json = jsonDecode(text);
    if (json case {'format': 1, 'store': final String store, 'builds': final Map builds}
        when builds[build] is List) {
      final entries = builds[build] as List;
      final m = RegExp(r'^(https?://[^/]+)/(.+)/resolve/main/?$').firstMatch(store);
      if (m == null) return null;
      final files = <EngineFileEntry>[];
      for (final e in entries) {
        switch (e) {
          case {'path': final String path, 'link': final String link}:
            files.add((path: path, size: null, sha256: null, program: false, link: link));
          case {'path': final String path, 'size': final int size, 'sha256': final String sha}
              when RegExp(r'^[0-9a-f]{64}$').hasMatch(sha) && !path.contains('..'):
            files.add((path: path, size: size, sha256: sha, program: e['program'] == true, link: null));
          default:
            return null;
        }
      }
      return (server: Uri.parse(m[1]!), repo: m[2]!, files: files);
    }
  } on FormatException {
    // Not readable.
  }
  return null;
}

/// Unpacks a .tar.gz or .zip into [folder], keeping the programs' permissions and links (in its own isolate: it takes
/// a while).
Future<void> unpackArchive(String archive, String folder) =>
    Isolate.run(() => extractFileToDisk(archive, folder, verify: true));
