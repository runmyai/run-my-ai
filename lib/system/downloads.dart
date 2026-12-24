import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import '../data/models.dart';
import 'folders.dart';
import 'hashing.dart';

/// Where the models are downloaded from.
final huggingFace = Uri.parse('https://huggingface.co');

/// One file of a model on Hugging Face: its name, size and checksum (SHA-256 for a large file; for a small one kept
/// in git itself, git's own SHA-1 of it).
class RemoteFile {
  const RemoteFile(this.name, this.size, {this.sha256, this.gitSha1});

  final String name;
  final int size;
  final String? sha256;
  final String? gitSha1;
}

/// Why a download stopped before its end, said for the user. [broken]: a file did not match its checksum and was
/// deleted.
class DownloadFailure implements Exception {
  const DownloadFailure(this.message, {this.broken = false});

  final String message;
  final bool broken;

  @override
  String toString() => message;
}

/// How far a download is: [done] of [total] bytes, how fast it goes, and whether a finished file is being checked.
class DownloadProgress {
  const DownloadProgress({
    required this.done,
    required this.total,
    this.bytesPerSecond,
    this.checking = false,
    this.apart = const {},
  });

  final int done;
  final int total;
  final double? bytesPerSecond;
  final bool checking;

  /// The shares of the files asked to be counted on their own, by name (they are in [done] and [total] too).
  final Map<String, DownloadProgress> apart;
}

/// The answer to [request]. A server that takes the request and then says nothing for [limit] is given up on (a
/// [TimeoutException]), its connection dropped.
Future<HttpClientResponse> _answer(HttpClientRequest request, Duration limit) =>
    request.close().timeout(limit, onTimeout: () {
      final silent = TimeoutException('the server did not answer', limit);
      request.abort(silent);
      throw silent;
    });

/// The sizes and checksums of [names] in [repo], from Hugging Face's list of the repo's files.
Future<List<RemoteFile>> remoteFiles(
  HttpClient client,
  Uri server,
  String repo,
  List<String> names, {
  Duration idleTimeout = downloadIdleTimeout,
}) async {
  final response = await _answer(await client.getUrl(server.resolve('/api/models/$repo/tree/main')), idleTimeout);
  final body = await response.timeout(idleTimeout).transform(const Utf8Decoder(allowMalformed: true)).join();
  if (response.statusCode != 200) throw DownloadFailure(_refused(response.statusCode));
  final Object? list;
  try {
    list = jsonDecode(body);
  } on FormatException {
    // Something else answered in Hugging Face's place: a WiFi's sign-in page, mostly.
    throw const DownloadFailure(
      'This internet connection did not let the download through. If the WiFi has a sign-in page, open your browser '
      'and sign in there, then press Resume.',
    );
  }
  final byName = {
    if (list is List)
      for (final e in list)
        if (e is Map && e['type'] == 'file' && e['path'] is String) e['path'] as String: e,
  };
  return [
    for (final name in names)
      switch (byName[name]) {
        {'lfs': {'oid': final String sha, 'size': final int size}} => RemoteFile(name, size, sha256: sha),
        {'oid': final String sha1, 'size': final int size} => RemoteFile(name, size, gitSha1: sha1),
        _ => throw DownloadFailure('$name is not on Hugging Face.'),
      },
  ];
}

String _refused(int status) => switch (status) {
  401 || 403 => 'Hugging Face did not allow the download (error $status).',
  404 => 'The model was not found on Hugging Face (error 404).',
  _ => 'Hugging Face answered with an error ($status).',
};

bool _retryable(int status) => status == 408 || status == 429 || status >= 500;

/// What has been downloaded of a file so far, kept next to it (`<name>.part.json`) so a download continues where it
/// stopped, also after the app was closed: the file's size and checksum, how many bytes from its start are [written],
/// and the stretches written further on ([ahead]).
class PartRecord {
  PartRecord({required this.size, this.sha256, this.gitSha1, this.written = 0});

  final int size;
  final String? sha256;
  final String? gitSha1;
  int written;

  /// Stretches (from, to) written past [written], in order, apart from each other and from the first stretch: parts
  /// that came over other connections while the ones before them were still coming.
  final ahead = <(int, int)>[];

  /// All the bytes written.
  int get have => ahead.fold(written, (sum, r) => sum + r.$2 - r.$1);

  /// The end of the last stretch written.
  int get end => ahead.isEmpty ? written : ahead.last.$2;

  /// Records the bytes from [from] to [to] as written.
  void add(int from, int to) {
    if (to <= from || to <= written) return;
    final all = [...ahead, (from, to)]..sort((a, b) => a.$1.compareTo(b.$1));
    ahead.clear();
    for (final (a, b) in all) {
      if (a <= written) {
        written = max(written, b);
      } else if (ahead.isNotEmpty && a <= ahead.last.$2) {
        ahead.last = (ahead.last.$1, max(ahead.last.$2, b));
      } else {
        ahead.add((a, b));
      }
    }
  }

  /// The stretches (from, to) not written yet, in order.
  List<(int, int)> missing() {
    final gaps = <(int, int)>[];
    var at = written;
    for (final (a, b) in ahead) {
      if (a > at) gaps.add((at, a));
      at = b;
    }
    if (at < size) gaps.add((at, size));
    return gaps;
  }

  /// Keeps only what lies in the first [length] bytes (a record not yet on the disk can be ahead of its file).
  void cut(int length) {
    written = min(written, length);
    final kept = [
      for (final (a, b) in ahead)
        if (a < length) (a, min(b, length)),
    ];
    ahead
      ..clear()
      ..addAll(kept);
  }

  /// Whether this record is for that file (same size and checksum), so its bytes can be kept.
  bool isFor(RemoteFile f) => size == f.size && sha256 == f.sha256 && gitSha1 == f.gitSha1;

  Map<String, Object?> toJson() => {
    'size': size,
    'sha256': sha256,
    'gitSha1': gitSha1,
    'written': written,
    if (ahead.isNotEmpty)
      'ahead': [
        for (final (a, b) in ahead) [a, b],
      ],
  };

  /// The record in [file]; null when there is none or it cannot be read. A record of an older version of the app,
  /// which fetched a file in parts of `partBytes` (`done`: the parts written, `started`: the bytes written of each
  /// unfinished part), keeps the stretch written from the file's start.
  static PartRecord? read(File file) {
    try {
      final json = jsonDecode(file.readAsStringSync());
      if (json is! Map || json['size'] is! int) return null;
      final size = json['size'] as int;
      int? written;
      if (json['written'] case final int w) {
        written = w;
      } else if (json case {'partBytes': final int partBytes, 'done': final List done} when partBytes > 0) {
        final finished = done.whereType<int>().toSet();
        var i = 0;
        while (finished.contains(i)) {
          i++;
        }
        written = i * partBytes;
        if (json['started'] case final Map started) {
          if (started['$i'] case final int bytes when bytes > 0 && bytes < partBytes) written += bytes;
        }
      }
      if (written == null) return null;
      final record = PartRecord(
        size: size,
        sha256: json['sha256'] as String?,
        gitSha1: json['gitSha1'] as String?,
        written: written.clamp(0, size),
      );
      // (a stretch that does not make sense is left out: its bytes are fetched again)
      if (json['ahead'] case final List ahead) {
        for (final r in ahead) {
          if (r case [final int a, final int b] when 0 <= a && a < b && b <= size) record.add(a, b);
        }
      }
      return record;
    } on FileSystemException {
      // None.
    } on FormatException {
      // Damaged: started again.
    } on TypeError {
      // Damaged: started again.
    }
    return null;
  }

  /// Writes the record (through a temporary file, so it is never half written). [flush] waits until it is on the disk:
  /// not for the writes while a file streams in (a wait for the disk behind gigabytes being written can take a moment
  /// on the screen's thread), only for the last one of a file; a record not yet on the disk after a crash is at most
  /// behind, and one ahead of the file is cut back to the file's length when the download continues.
  void write(File file, {bool flush = true}) {
    final tmp = File('${file.path}.tmp')..writeAsStringSync(jsonEncode(toJson()), flush: flush);
    tmp.renameSync(file.path);
  }
}

String _join(String folder, String name) => '$folder${Platform.pathSeparator}$name';

/// How much of [file] is in [folder] while its download is unfinished (finished files and what is written of the
/// others), or null when no download of it was started there.
int? downloadedBytes(String folder, ModelFile file) {
  var started = false, bytes = 0;
  for (final name in file.allParts) {
    final whole = File(_join(folder, name));
    final record = PartRecord.read(File(_join(folder, '$name.part.json')));
    if (record != null) {
      started = true;
      bytes += record.have;
    } else if (whole.existsSync()) {
      bytes += whole.lengthSync();
    }
  }
  return started ? bytes : null;
}

/// Deletes [file]'s files in [folder]: the finished ones, an unfinished download's `.part` file and record, and what
/// the engine learned about the model next to it (`<name>.usage.json`).
Future<void> deleteModelFiles(String folder, ModelFile file) async {
  for (final name in file.allParts) {
    for (final path in [name, '$name.part', '$name.part.json', '$name.part.json.tmp', '$name.usage.json']) {
      final f = File(_join(folder, path));
      _hashers.remove(f.path)?.close();
      // (Not on the screen's thread: removing a file of tens of GB can take a while.)
      if (await f.exists()) await f.delete();
    }
  }
}

/// Whether the file at [path] matches [f]'s checksum. Read in its own isolate (SHA-256 at several GB/s with the
/// system's crypto library; slower where it is missing).
Future<bool> checksumMatches(String path, RemoteFile f) async {
  if (f.sha256 != null) return await sha256OfFile(path) == f.sha256;
  return _gitSha1Matches(path, f);
}

Future<bool> _gitSha1Matches(String path, RemoteFile f) => Isolate.run(() async {
  final stream = File(path).openRead();
  // git's SHA-1 of a file is that of "blob <size>\0" followed by the file
  late Digest digest;
  final sink = sha1.startChunkedConversion(ChunkedConversionSink<Digest>.withCallback((d) => digest = d.single));
  sink.add(utf8.encode('blob ${f.size}\x00'));
  await stream.forEach(sink.add);
  sink.close();
  return digest.toString() == f.gitSha1;
});

/// The running checksums of the unfinished downloads, by the path of their `.part` file. They stay while a download is
/// paused, so Resume in the same run of the app continues each where it was; after a restart the stretch written is
/// hashed again from its start, in the background while the rest comes.
final _hashers = <String, FileHasher>{};

/// How long a download's connection may send nothing before it is given up (a server can stop sending without closing the
/// connection, and the system would only give up on it after minutes).
const downloadIdleTimeout = Duration(seconds: 30);

/// One model's download into [folder]: its files one after another, each written as it arrives to `<name>.part` next to
/// where it goes, with its [PartRecord] (saved twice a second and when it stops). Hugging Face counts every request to
/// its own address of a file as one download, so a file larger than [partBytes] is asked there once, without following
/// the answer's redirect: the address it names (Hugging Face's file server, valid for about an hour, where requests
/// are not counted) then gives the file in parts of [partBytes] over several connections at once, as a download
/// manager does: 4 at first, twice as many every [rampEvery] while the speed keeps rising by a tenth or more, then
/// back to the count before and kept there, [connections] at most, half when the server says it is busy. The
/// address is asked again only when that one has expired, and when a paused download continues. A
/// smaller file comes with one request to Hugging Face's address. A broken connection continues from the last byte
/// it wrote; a pause or a closed app continue with the bytes not written yet. A finished file is checked against
/// Hugging Face's checksum and only then gets its name. [stop] pauses it (what is written stays).
class ModelDownload {
  ModelDownload(
    this.file,
    this.folder, {
    Uri? server,
    this.free = freeBytes,
    this.onProgress,
    this.onVerified,
    this.retryDelay = const Duration(seconds: 1),
    this.idleTimeout = downloadIdleTimeout,
    this.known,
    this.connections = 32,
    this.filesAtOnce = 8,
    this.partBytes = 32 << 20,
    this.rampEvery = const Duration(seconds: 3),
    this.apart = const [],
  }) : server = server ?? huggingFace;

  /// The names of files whose bytes are also told on their own ([DownloadProgress.apart]).
  final List<String> apart;

  /// The most connections a large file comes over at once.
  final int connections;

  /// The most files that come at once (a build or a model of many files).
  final int filesAtOnce;

  /// How often the speed is looked at while the number of connections is still being found.
  final Duration rampEvery;

  /// The size of the parts a large file is fetched in; a file this size or smaller comes with one request.
  final int partBytes;

  /// The files' sizes and checksums when the caller knows them already (from a signed list): Hugging Face's own list
  /// of the repo's files is not read then.
  final List<RemoteFile>? known;

  final ModelFile file;
  final String folder;
  final Uri server;

  /// Free bytes on a drive (tests give their own).
  final Future<int?> Function(String path) free;
  final void Function(DownloadProgress progress)? onProgress;

  /// Called for each file that passed its check and got its name, with its path (updates keep its checksum from it).
  final void Function(String path, RemoteFile file)? onVerified;

  /// The wait before the first retry after a break; each further retry with nothing new written waits twice as long.
  final Duration retryDelay;

  /// How long the connection may send nothing before it is dropped and the download continues on a new one.
  final Duration idleTimeout;

  HttpClient? _client;
  var _stopped = false;
  var _base = 0, _total = 0;

  /// The files coming now, each with its record and running checksum.
  final _open = <_OpenFile>{};

  /// The first error of a file (with its stack): the other files stop at once, and [run] throws it.
  (Object, StackTrace)? _failure;
  // files being checked after their last byte: the Store says "Checking..." then
  var _checking = 0;
  // the records of the files not finished yet, so their written bytes count from the first progress on
  final _kept = <String, PartRecord>{};
  final _speed = <(int, int)>[];
  final _apart = <(RemoteFile, List<(int, int)>)>[];

  /// Stops the download; [run] then returns false. What is written stays, to be continued.
  void stop() {
    _stopped = true;
    _client?.close(force: true);
  }

  int get _done => _base + _kept.values.fold<int>(0, (sum, r) => sum + r.have) +
      _open.fold<int>(0, (sum, o) => sum + o.flowing);

  /// Downloads every file not yet there. True when all are there and checked; false when [stop] was called. Throws
  /// [DownloadFailure].
  Future<bool> run() async {
    final client = _client = HttpClient()..connectionTimeout = const Duration(seconds: 20);
    Timer? ticks;
    try {
      Directory(folder).createSync(recursive: true);
      final List<RemoteFile> files;
      try {
        files = known ?? await remoteFiles(client, server, file.repo!, file.allParts, idleTimeout: idleTimeout);
      } on Exception catch (e) {
        if (_stopped) return false;
        if (e is! IOException && e is! TimeoutException) rethrow;
        throw const DownloadFailure('Could not reach Hugging Face. Check the internet connection, then press Resume.');
      }
      if (_stopped) return false;
      _total = files.fold(0, (sum, f) => sum + f.size);
      _apart
        ..clear()
        ..addAll([
          for (final f in files)
            if (apart.contains(f.name)) (f, []),
        ]);
      var needed = spareBytes;
      for (final f in files) {
        final record = PartRecord.read(File(_join(folder, '${f.name}.part.json')));
        if (_finished(f)) {
          _base += f.size;
        } else if (record != null && record.isFor(f) && File(_join(folder, '${f.name}.part')).existsSync()) {
          _kept[f.name] = record;
          needed += f.size - record.written;
        } else {
          needed += f.size;
        }
      }
      final room = await free(folder);
      if (_stopped) return false;
      if (room != null && room < needed) {
        throw DownloadFailure(
          'Not enough free space. Free ${((needed - room) / 1e9).toStringAsFixed(1)} GB on the drive of $folder '
          '(the download needs ${((needed - spareBytes) / 1e9).toStringAsFixed(1)} GB and 0.5 GB to spare), then '
          'press Resume.',
        );
      }
      ticks = Timer.periodic(const Duration(milliseconds: 500), (_) {
        _tell();
        _save(flush: false);
      });
      _tell();
      // Several files at once ([filesAtOnce]): a build or a model of many files does not wait for each file in turn. A
      // file that fails stops the others (they keep what they wrote, for the Resume), and its failure is thrown.
      final left = [for (final f in files) if (!_finished(f)) f];
      Future<void> worker() async {
        while (left.isNotEmpty && !_stopped && _failure == null) {
          final f = left.removeAt(0);
          try {
            if (!await _fetch(client, f)) return;
          } catch (e, stack) {
            _failure ??= (e, stack);
            client.close(force: true);
            return;
          }
          _base += f.size;
          _kept.remove(f.name);
        }
      }

      await Future.wait([for (var i = 0; i < min(filesAtOnce, left.length); i++) worker()]);
      if (_failure case (final error, final stack)) Error.throwWithStackTrace(error, stack);
      return !_stopped;
    } finally {
      ticks?.cancel();
      client.close(force: true);
    }
  }

  bool _finished(RemoteFile f) {
    final whole = File(_join(folder, f.name));
    return whole.existsSync() && whole.lengthSync() == f.size && !File('${whole.path}.part.json').existsSync();
  }

  /// Writes the open files' records that changed since they were last written ([flush]: see [PartRecord.write]).
  void _save({bool flush = true}) {
    for (final o in _open) {
      o.save(flush: flush);
    }
  }

  void _tell() {
    onProgress?.call(
      DownloadProgress(
        done: _done,
        total: _total,
        bytesPerSecond: _rate(_speed, _done),
        checking: _checking > 0,
        apart: {
          for (final (f, speed) in _apart)
            f.name: DownloadProgress(done: _doneOf(f), total: f.size, bytesPerSecond: _rate(speed, _doneOf(f))),
        },
      ),
    );
  }

  int _doneOf(RemoteFile f) {
    if (_finished(f)) return f.size;
    final record = _kept[f.name];
    if (record == null) return 0;
    return record.have + _open.where((o) => identical(o.record, record)).fold<int>(0, (sum, o) => sum + o.flowing);
  }

  /// Bytes a second over the last five seconds, from the looks kept in [seen]; null until a second went by.
  static double? _rate(List<(int, int)> seen, int done) {
    final now = DateTime.now().millisecondsSinceEpoch;
    seen
      ..add((now, done))
      ..removeWhere((s) => now - s.$1 > 5000);
    final seconds = (seen.last.$1 - seen.first.$1) / 1000;
    return seconds >= 1 ? (seen.last.$2 - seen.first.$2) / seconds : null;
  }

  /// One file: the rest of its bytes, then the check. False when stopped.
  Future<bool> _fetch(HttpClient client, RemoteFile f) async {
    final part = File(_join(folder, '${f.name}.part'));
    final recordFile = File('${part.path}.json');
    var record = PartRecord.read(recordFile);
    if (record == null || !record.isFor(f) || !part.existsSync()) {
      _hashers.remove(part.path)?.close();
      if (part.existsSync()) part.deleteSync();
      part.createSync();
      record = PartRecord(size: f.size, sha256: f.sha256, gitSha1: f.gitSha1);
    }
    // never more than the file holds (the record of a file the system did not finish writing can be ahead of it);
    // written at once, so an older version's record is in this one's form from now on
    record
      ..cut(part.lengthSync())
      ..write(recordFile);
    _kept[f.name] = record;
    final open = _OpenFile(record, recordFile);
    // git's checksum is for small files only: those are checked whole at the end
    if (f.sha256 != null) {
      // a running checksum that went past the bytes kept starts again
      if ((_hashers[part.path]?.asked ?? 0) > record.written) _hashers.remove(part.path)!.close();
      open.hasher = _hashers.putIfAbsent(part.path, () => FileHasher(part.path))..feed(record.written);
    }
    _open.add(open);
    final url = server.resolve('/${file.repo}/resolve/main/${f.name}');
    final bool finished;
    try {
      finished = await _bytes(client, url, part, record, open);
    } finally {
      open.save();
      _open.remove(open);
    }
    if (!finished || _stopped || _failure != null) return false;

    _checking++;
    _tell();
    final bool matches;
    try {
      matches = await _matches(part.path, f, open.hasher);
    } finally {
      _checking--;
    }
    if (!matches) {
      part.deleteSync();
      recordFile.deleteSync();
      throw DownloadFailure('${f.name} was damaged in the download.', broken: true);
    }
    final whole = File(_join(folder, f.name));
    if (whole.existsSync()) whole.deleteSync();
    part.renameSync(whole.path);
    recordFile.deleteSync();
    onVerified?.call(whole.path, f);
    return true;
  }

  /// Whether the finished `.part` file matches its checksum: what the running hash has not taken yet is hashed now;
  /// if the running hash failed, the file is hashed again whole.
  Future<bool> _matches(String path, RemoteFile f, FileHasher? hasher) async {
    if (hasher == null) return checksumMatches(path, f);
    _hashers.remove(path);
    try {
      return await hasher.digest(f.size) == f.sha256;
    } on FileSystemException {
      return checksumMatches(path, f);
    }
  }

  /// Fetches the bytes of the file not written yet (see the class). False when stopped.
  Future<bool> _bytes(HttpClient client, Uri url, File part, PartRecord record, _OpenFile open) async {
    // (Append mode opens without cutting the file; whatever lies past the last stretch recorded is cut, fetched again.)
    final out = await part.open(mode: FileMode.append);
    try {
      await out.truncate(record.end);
    } finally {
      await out.close();
    }
    return _Fetch(this, client, url, part, record, open).run();
  }

  /// Cuts the file back to nothing and starts its running checksum again.
  Future<void> _restart(File part, PartRecord record, _OpenFile open) async {
    final out = await part.open(mode: FileMode.append);
    try {
      await out.truncate(0);
    } finally {
      await out.close();
    }
    record
      ..written = 0
      ..ahead.clear();
    if (open.hasher != null) {
      _hashers.remove(part.path)?.close();
      open.hasher = _hashers[part.path] = FileHasher(part.path);
    }
  }
}

const _keepsBreaking = DownloadFailure(
  'The download keeps breaking off. Check the internet connection, then press Resume.',
);

/// One file's bytes not written yet, fetched in parts over one or more connections ([ModelDownload] says how).
class _Fetch {
  _Fetch(this.d, this.client, this.url, this.part, this.record, this.open);

  final ModelDownload d;
  final HttpClient client;

  /// The file's address at Hugging Face.
  final Uri url;
  final File part;
  final PartRecord record;
  final _OpenFile open;

  /// Where the bytes come from: [url], or the address Hugging Face's answer for it named.
  Uri? _link;

  /// The parts (from, to) not taken by a connection yet, in order.
  final _queue = <(int, int)>[];

  /// Set by a connection whose server sent the whole file for a part, or has no such part (the file changed): the file
  /// starts over and comes [_whole], with one request without a range.
  var _restart = false, _whole = false;

  /// Set by a connection that found [_link] expired: Hugging Face's address is asked again.
  var _expired = false;

  DownloadFailure? _failure;

  /// How many connections may run, and how many do ([_running]: theirs, until they end).
  late var _target = min(4, d.connections);
  var _active = 0;
  final _running = <Future<void>>[];

  /// Whether [_target] is found: then it changes only when the server says it is busy. [_warm]: whether the first
  /// stretch went by (it has the connections' start in it, so it is not compared).
  var _settled = false, _warm = false;

  /// The bytes received; at the last look, and the most in one stretch between two looks, with the count then.
  var _received = 0, _looked = 0, _best = -1, _before = 1;

  bool get _halt => d._stopped || d._failure != null || _failure != null || _restart;

  /// True when every byte is written; false when stopped. Throws [DownloadFailure].
  Future<bool> run() async {
    var rounds = 0;
    while (true) {
      final before = record.have;
      if (_link == null || _expired) {
        _expired = false;
        final link = await _resolve();
        if (link == null) return false;
        _link = link;
      }
      _queue
        ..clear()
        ..addAll(
          _whole
              ? [(0, record.size)]
              : [
                  for (final (a, b) in record.missing())
                    for (var x = a; x < b; x += d.partBytes) (x, min(x + d.partBytes, b)),
                ],
        );
      // (more than one connection only where requests are not counted as downloads)
      if (_counted(_link!) || _whole) {
        _target = 1;
        _settled = true;
      }
      _fill();
      final looks = _settled ? null : Timer.periodic(d.rampEvery, (_) => _look());
      while (_running.isNotEmpty) {
        final now = List.of(_running);
        _running.clear();
        await Future.wait(now);
      }
      looks?.cancel();
      if (_failure case final failure?) throw failure;
      if (d._stopped) return false;
      if (_restart) {
        _restart = false;
        _whole = true;
        await d._restart(part, record, open);
        rounds++;
      } else {
        if (record.have == record.size) return true;
        // the address expired: asked again at once when bytes came on it, else after a wait growing with each try
        rounds = record.have > before ? 0 : rounds + 1;
      }
      if (rounds >= 6) throw _keepsBreaking;
      if (rounds > 1) {
        await Future<void>.delayed(d.retryDelay * (1 << (rounds - 2)));
        if (d._stopped) return false;
      }
    }
  }

  /// The address the bytes come from: for a file larger than a part, the one Hugging Face's address redirects to (asked
  /// once, without following it: the request Hugging Face counts); else Hugging Face's address. Null when stopped.
  Future<Uri?> _resolve() async {
    if (record.size <= d.partBytes) return url;
    var tries = 0;
    while (true) {
      try {
        // (a renamed repo's address redirects to its new one at Hugging Face, also counted: asked in turn)
        var at = url;
        for (var hop = 0; hop < 3; hop++) {
          final request = await client.headUrl(at);
          request.followRedirects = false;
          final response = await _answer(request, d.idleTimeout);
          await response.timeout(d.idleTimeout).drain<void>();
          final to = response.headers.value(HttpHeaders.locationHeader);
          if (response.isRedirect && to != null) {
            at = at.resolve(to);
            if (_counted(at)) continue;
            return at;
          }
          if (response.statusCode == 200) return at;
          throw _Status(response.statusCode);
        }
        return at;
      } on Exception catch (e) {
        if (d._stopped) return null;
        if (e is _Status && !_retryable(e.status)) throw DownloadFailure(_refused(e.status));
        if (++tries >= 6) throw _keepsBreaking;
        await Future<void>.delayed(d.retryDelay * (1 << (tries - 1)));
        if (d._stopped) return null;
      }
    }
  }

  /// Whether a request to [link] counts as a download at Hugging Face (its own address of a file).
  bool _counted(Uri link) => link.host == url.host && link.path.contains('/resolve/');

  /// Starts connections up to [_target] while parts are left.
  void _fill() {
    for (var n = min(_target - _active, _queue.length); n > 0; n--) {
      _active++;
      _running.add(_connection());
    }
  }

  /// Every [ModelDownload.rampEvery] until the count is found (after the first stretch): twice the connections while the
  /// bytes received since the last look are a tenth or more above the most before; when they are not, back to the
  /// count before, kept from then.
  void _look() {
    final got = _received - _looked;
    _looked = _received;
    if (_settled) return;
    if (!_warm) {
      _warm = true;
      return;
    }
    if (got > _best * 1.1) {
      _best = got;
      _before = _target;
      if (_target >= d.connections) {
        _settled = true;
        return;
      }
      _target = min(_target * 2, d.connections);
      _fill();
    } else {
      _target = _before;
      _settled = true;
    }
  }

  /// Ends the file's download with [failure]: the other connections are dropped at once.
  void _fail(DownloadFailure failure) {
    _failure ??= failure;
    client.close(force: true);
  }

  /// One connection: takes the next part not fetched yet until none is left (or more run than [_target]), writes it
  /// where it goes as it arrives, and after a break continues the part from its last byte written (six tries in a row
  /// without a new byte at most).
  Future<void> _connection() async {
    final link = _link!;
    final buffer = BytesBuilder(copy: false);
    var tries = 0;
    RandomAccessFile? out;
    try {
      out = await part.open(mode: FileMode.append);
      while (!_halt && _queue.isNotEmpty && _active <= _target) {
        var (at, end) = _queue.removeAt(0);
        final from = at;
        var pending = 0;
        // The bytes are counted as written only once they are in the file, so the progress never goes back.
        Future<void> flush() async {
          final bytes = buffer.takeBytes();
          // (never past the part's end, whatever the server sent)
          final keep = min(bytes.length, end - at);
          final file = out!;
          await file.setPosition(at);
          await file.writeFrom(bytes, 0, keep);
          record.add(at, at + keep);
          at += keep;
          pending -= bytes.length;
          open.flowing -= bytes.length;
          open.hasher?.feed(record.written);
        }

        void drop() {
          buffer.clear();
          open.flowing -= pending;
          pending = 0;
        }

        try {
          final request = await client.getUrl(link);
          if (!_whole) request.headers.set(HttpHeaders.rangeHeader, 'bytes=$at-${end - 1}');
          final response = await _answer(request, d.idleTimeout);
          final status = response.statusCode;
          if (status != (_whole ? 200 : 206)) {
            // dropped unread (from a server that ignores ranges it can be the whole file)
            (await response.detachSocket()).destroy();
            if (!_whole && (status == 200 || status == 416)) {
              _restart = true;
              break;
            }
            throw _Status(status);
          }
          await for (final data in response.timeout(d.idleTimeout)) {
            buffer.add(data);
            pending += data.length;
            _received += data.length;
            open.flowing += data.length;
            if (buffer.length >= 4 << 20) await flush();
          }
          await flush();
          if (at < end) throw const SocketException('the connection ended early');
          tries = 0;
        } on FileSystemException catch (e) {
          drop();
          if (!_halt) {
            _fail(DownloadFailure('Could not write the download in ${d.folder}: ${e.osError?.message ?? e.message}'));
          }
          return;
        } on Exception catch (e) {
          // what came before the break is good: written, so the retry or the Resume continues after it
          try {
            await flush();
          } on FileSystemException {
            drop();
          }
          if (at < end) _queue.insert(0, (at, end));
          if (_halt) return;
          if (_whole && at < end) {
            // without ranges a broken file starts over
            _restart = true;
            return;
          }
          if (e is _Status) {
            if (!_counted(link) && (e.status == 401 || e.status == 403 || e.status == 410)) {
              _expired = true;
              return;
            }
            if (!_retryable(e.status)) return _fail(DownloadFailure(_refused(e.status)));
            if (e.status == 429 || e.status == 503) {
              // the server is busy: half the connections from now on (the others end after their part)
              _target = max(1, _target ~/ 2);
              _settled = true;
            }
          }
          tries = at > from ? 1 : tries + 1;
          if (tries >= 6) return _fail(_keepsBreaking);
          await Future<void>.delayed(d.retryDelay * (1 << (tries - 1)));
        }
      }
    } on FileSystemException catch (e) {
      // (the file could not be opened)
      if (!_halt) {
        _fail(DownloadFailure('Could not write the download in ${d.folder}: ${e.osError?.message ?? e.message}'));
      }
    } finally {
      _active--;
      await out?.close();
    }
  }
}

/// A file coming now: its record (written twice a second and at the end) and its running checksum.
class _OpenFile {
  _OpenFile(this.record, this.file) : saved = record.have;

  /// Bytes received and not in [record] yet.
  var flowing = 0;

  final PartRecord record;
  final File file;
  FileHasher? hasher;

  /// The bytes the record last written held, and whether that write was waited for until it was on the disk.
  int saved;
  var savedOnDisk = true;

  /// Writes the record when it changed since it was last written ([flush]: see [PartRecord.write]).
  void save({bool flush = true}) {
    if (record.have == saved && (savedOnDisk || !flush)) return;
    try {
      record.write(file, flush: flush);
      saved = record.have;
      savedOnDisk = flush;
    } on FileSystemException {
      // The drive is gone or full: the file's own writes fail and say so.
    }
  }
}

class _Status implements Exception {
  const _Status(this.status);
  final int status;
}
