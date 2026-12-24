// Model downloads: a small file with one request, a large one asked at Hugging Face once and fetched in parts over
// several connections from the address it redirects to; continuing after a break or a stop with what is not written
// yet, checksums, the space check, the line of downloads in the Store. Against a small local server that answers as
// Hugging Face does.
// Run: flutter test test/downloads_test.dart
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:runmyai/backend/backend.dart';
import 'package:runmyai/data/models.dart';
import 'package:runmyai/data/storage.dart';
import 'package:runmyai/state/library.dart';
import 'package:runmyai/state/providers.dart';
import 'package:runmyai/system/chime.dart';
import 'package:runmyai/system/downloads.dart';
import 'package:runmyai/system/folders.dart';

/// A stand-in for Hugging Face: each repo's file list with sizes and checksums, and the files, redirected to another
/// address as Hugging Face does, served in the byte ranges asked.
class _Hub {
  _Hub(this.repos);

  /// Repo -> file name -> its bytes.
  final Map<String, Map<String, List<int>>> repos;

  /// The ranges asked, as "name first-last", in order.
  final asked = <String>[];

  /// The files asked for at Hugging Face's own address (each is one download there), in order.
  final requests = <String>[];

  /// Whether a request for a range gets the whole file (200), as from a server that does not do ranges.
  var ignoreRange = false;

  /// How many requests for a range get 416 (no such range).
  var refuseRange = 0;

  /// Files the list says another checksum for.
  final wrongChecksum = <String>{};

  /// How many answers to cut short (the connection ends half way).
  var cutShort = 0;

  /// How many answers send half their bytes and then hang, as a connection does when the download is paused.
  var hangHalfWay = 0;

  /// The status every file request gets instead of the file.
  int? refuse;

  /// The wait before each answer is sent.
  var delay = Duration.zero;

  /// Whether Hugging Face's address sends the file itself instead of redirecting to the file server.
  var noRedirect = false;

  /// After how many answers an address on the file server has expired (403); each redirect names a new one.
  int? expireLinkAfter;
  var _links = 0;
  final _served = <String, int>{};

  /// How many files are being sent at once now, and at most; how many were when each request came.
  var active = 0, maxActive = 0;
  final activeAtStart = <int>[];

  /// Each answer sent in pieces of this many bytes, one per [trickleEvery] on each connection, or, when [shared], one
  /// per [trickleEvery] over all connections together (a line that is full).
  int? trickle;
  var trickleEvery = const Duration(milliseconds: 10), shared = false;
  Future<void> _gate = Future.value();

  /// How many requests to the file server get 429 (too many requests).
  var busy = 0;

  /// Requests whose path starts with this are taken and never answered.
  String? silentAt;

  /// Whether every request gets a web page, as from a WiFi that wants a sign-in first.
  var signInPage = false;

  late HttpServer _server;

  Uri get uri => Uri.parse('http://127.0.0.1:${_server.port}');

  Future<void> start() async {
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server.listen(_answer);
  }

  Future<void> close() => _server.close(force: true);

  Future<void> _answer(HttpRequest request) async {
    final response = request.response;
    final path = request.uri.path;
    if (silentAt case final start? when path.startsWith(start)) return;
    if (signInPage) {
      response.write('<html>Sign in</html>');
      return response.close();
    }
    for (final MapEntry(key: repo, value: files) in repos.entries) {
      if (path == '/api/models/$repo/tree/main') {
        response.write(
          jsonEncode([
            {'type': 'directory', 'path': 'onnx', 'oid': '0', 'size': 0},
            for (final MapEntry(key: name, value: bytes) in files.entries)
              if (name.endsWith('.json'))
                {
                  'type': 'file',
                  'path': name,
                  'size': bytes.length,
                  'oid': _gitSha1(bytes, wrong: wrongChecksum.contains(name)),
                }
              else
                {
                  'type': 'file',
                  'path': name,
                  'size': bytes.length,
                  'oid': 'pointer',
                  'lfs': {'oid': _sha256(bytes, wrong: wrongChecksum.contains(name)), 'size': bytes.length},
                },
          ]),
        );
        return response.close();
      }
      if (path.startsWith('/$repo/resolve/main/')) {
        requests.add(path.split('/').last);
        if (refuse case final status?) {
          response.statusCode = status;
          return response.close();
        }
        final name = path.split('/').last;
        if (noRedirect) return request.method == 'HEAD' ? response.close() : _serve(request, name, files[name]!);
        return response.redirect(uri.resolve('/cdn/${_links++}/$repo/$name'), status: HttpStatus.found);
      }
      if (path.startsWith('/cdn/') && path.split('/').skip(3).take(2).join('/') == repo) {
        final link = path.split('/')[2];
        if (expireLinkAfter case final n? when (_served[link] = (_served[link] ?? 0) + 1) > n) {
          response.statusCode = HttpStatus.forbidden;
          return response.close();
        }
        return _serve(request, path.split('/').last, files[path.split('/').last]!);
      }
    }
    response.statusCode = 404;
    return response.close();
  }

  /// Sends [name]'s bytes in the range asked.
  Future<void> _serve(HttpRequest request, String name, List<int> bytes) async {
    final response = request.response;
    active++;
    maxActive = max(maxActive, active);
    activeAtStart.add(active);
    try {
      if (busy > 0) {
        busy--;
        response.statusCode = HttpStatus.tooManyRequests;
        return await response.close();
      }
      var range = RegExp(r'bytes=(\d+)-(\d*)').firstMatch(request.headers.value(HttpHeaders.rangeHeader) ?? '');
      if (range != null && refuseRange > 0) {
        refuseRange--;
        asked.add('$name ${range[1]}- refused');
        response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
        return await response.close();
      }
      if (ignoreRange) range = null;
      final first = range == null ? 0 : int.parse(range[1]!),
          last = range == null || range[2]!.isEmpty ? bytes.length - 1 : int.parse(range[2]!);
      asked.add('$name $first-$last');
      await Future<void>.delayed(delay);
      response.statusCode = range == null ? 200 : 206;
      response.headers.set(HttpHeaders.contentRangeHeader, 'bytes $first-$last/${bytes.length}');
      if (hangHalfWay > 0) {
        hangHalfWay--;
        response
          ..bufferOutput = false
          ..contentLength = last - first + 1;
        response.add(bytes.sublist(first, first + (last - first + 1) ~/ 2));
        await response.flush();
        return await Completer<void>().future;
      }
      if (cutShort > 0) {
        cutShort--;
        response.add(bytes.sublist(first, first + (last - first + 1) ~/ 2));
      } else if (trickle case final piece?) {
        for (var at = first; at <= last; at += piece) {
          await (shared
              ? (_gate = _gate.then((_) => Future<void>.delayed(trickleEvery)))
              : Future<void>.delayed(trickleEvery));
          response.add(bytes.sublist(at, min(at + piece, last + 1)));
          await response.flush();
        }
      } else {
        response.add(bytes.sublist(first, last + 1));
      }
      return await response.close();
    } finally {
      active--;
    }
  }
}

String _sha256(List<int> bytes, {bool wrong = false}) => sha256.convert(wrong ? [...bytes, 0] : bytes).toString();

String _gitSha1(List<int> bytes, {bool wrong = false}) =>
    sha1.convert([...utf8.encode('blob ${bytes.length}\x00'), ...bytes, if (wrong) 0]).toString();

List<int> _random(int n, int seed) {
  final r = Random(seed);
  return [for (var i = 0; i < n; i++) r.nextInt(256)];
}

final _weights = _random(20000, 1), _data = utf8.encode('{"experts": [1, 2, 3]}');
const _model = ModelFile(
  id: 'm/q',
  quantization: 'q',
  sizeBytes: 20022,
  repo: 'o/m',
  parts: ['m.gguf', 'm.vram-experts.json'],
);

void main() {
  late Directory dir;
  late _Hub hub;
  setUp(() async {
    dir = Directory.systemTemp.createTempSync('runmyai-dl-');
    hub = _Hub({
      'o/m': {'m.gguf': _weights, 'm.vram-experts.json': _data, 'm.mmproj.gguf': _data},
    });
    await hub.start();
  });
  tearDown(() async {
    await hub.close();
    dir.deleteSync(recursive: true);
  });

  ModelDownload download({
    Future<int?> Function(String)? free,
    void Function(DownloadProgress)? onProgress,
    Duration idleTimeout = const Duration(seconds: 30),
    int partBytes = 32 << 20,
    int connections = 8,
    Duration rampEvery = const Duration(seconds: 3),
  }) => ModelDownload(
    _model,
    '${dir.path}/models',
    server: hub.uri,
    free: free ?? (_) async => 1 << 40,
    onProgress: onProgress,
    retryDelay: Duration.zero,
    idleTimeout: idleTimeout,
    partBytes: partBytes,
    connections: connections,
    rampEvery: rampEvery,
  );

  /// A download stopped when half of the weights came (the connection hangs there), as a pause or a closed app does;
  /// the progress it told.
  Future<List<int>> stoppedHalfWay() async {
    hub.hangHalfWay = 1;
    final seen = <int>[];
    final first = download(onProgress: (p) => seen.add(p.done));
    final going = first.run();
    for (var i = 0; i < 200 && (seen.isEmpty || seen.last < 10000); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(seen.last, 10000, reason: 'the half that came counts');
    first.stop();
    expect(await going, isFalse);
    return seen;
  }

  List<String> weightsAsked() => hub.asked.where((a) => a.startsWith('m.gguf')).toList();

  /// Writes an unfinished download of the weights: [good] right bytes, then [junk] wrong ones, and [record].
  void unfinished(int good, int junk, Map<String, Object?> record) {
    final models = Directory('${dir.path}/models')..createSync();
    File('${models.path}/m.gguf.part').writeAsBytesSync([..._weights.sublist(0, good), ...List.filled(junk, 7)]);
    File('${models.path}/m.gguf.part.json').writeAsStringSync(jsonEncode(record));
  }

  test('a record keeps the bytes written; an older version\'s parts record keeps its stretch from the start', () {
    final file = File('${dir.path}/r.json');
    PartRecord(size: 2500, sha256: 'abc', written: 1300).write(file);
    expect(jsonDecode(file.readAsStringSync()), {'size': 2500, 'sha256': 'abc', 'gitSha1': null, 'written': 1300});
    final back = PartRecord.read(file)!;
    expect(back.written, 1300);
    expect(back.isFor(const RemoteFile('x', 2500, sha256: 'abc')), isTrue);
    expect(back.isFor(const RemoteFile('x', 2500, sha256: 'abd')), isFalse);
    expect(back.isFor(const RemoteFile('x', 2501, sha256: 'abc')), isFalse);
    int? old(Map<String, Object?> json) {
      file.writeAsStringSync(jsonEncode({'size': 2500, 'sha256': 'abc', ...json}));
      return PartRecord.read(file)?.written;
    }

    expect(
      old({
        'partBytes': 1000,
        'done': [0, 2],
        'started': {'1': 300},
      }),
      1300,
    );
    expect(
      old({
        'partBytes': 1000,
        'done': [0, 2],
      }),
      1000,
    );
    expect(
      old({
        'partBytes': 1000,
        'done': [1, 2],
        'started': {'0': 5},
      }),
      5,
    );
    expect(
      old({
        'partBytes': 1000,
        'done': [0, 1, 2],
      }),
      2500,
    );
    // a started count that does not fit its part is not kept
    expect(
      old({
        'partBytes': 1000,
        'done': [0],
        'started': {'1': 1000, '2': 7},
      }),
      1000,
    );
    expect(
      old({
        'partBytes': 0,
        'done': [0],
      }),
      isNull,
    );
    expect(old({'written': 9999}), 2500);
    file.writeAsStringSync('not json');
    expect(PartRecord.read(file), isNull);
  });

  test('a model of many files: several come at once, each checked; one that fails stops the download', () async {
    final names = [for (var i = 0; i < 6; i++) 'part$i.bin'];
    hub.repos['many/files'] = {for (final (i, n) in names.indexed) n: List<int>.generate(3000 + i, (b) => (b * 7 + i) & 255)};
    hub.delay = const Duration(milliseconds: 300);
    ModelDownload many() => ModelDownload(
      ModelFile(id: 'many/files', quantization: '', sizeBytes: 0, repo: 'many/files', parts: names),
      '${dir.path}/many',
      server: hub.uri,
      free: (_) async => 1 << 40,
      retryDelay: Duration.zero,
    );
    final watch = Stopwatch()..start();
    expect(await many().run(), isTrue);
    for (final (i, n) in names.indexed) {
      expect(File('${dir.path}/many/$n').lengthSync(), 3000 + i);
    }
    expect(hub.maxActive, greaterThan(1), reason: 'files at the same time, not one after another');
    expect(watch.elapsed, lessThan(const Duration(milliseconds: 6 * 300)), reason: 'faster than one after another');

    // one file damaged on the way: the download stops with its failure
    Directory('${dir.path}/many').deleteSync(recursive: true);
    hub.wrongChecksum.add('part3.bin');
    await expectLater(many().run(), throwsA(isA<DownloadFailure>()));
  });

  test('one file of a download is also counted on its own, over a pause too', () async {
    hub
      ..repos['two/files'] = {'big.bin': List.filled(300000, 1), 'own.bin': List.filled(200000, 2)}
      ..trickle = 2000;
    final seen = <DownloadProgress>[];
    ModelDownload two() => ModelDownload(
      const ModelFile(id: 'two/files', quantization: '', sizeBytes: 0, repo: 'two/files', parts: ['big.bin', 'own.bin']),
      '${dir.path}/two',
      server: hub.uri,
      free: (_) async => 1 << 40,
      retryDelay: Duration.zero,
      apart: const ['own.bin'],
      onProgress: seen.add,
    );
    final first = two();
    final stopped = first.run();
    while (seen.isEmpty || seen.last.apart['own.bin']!.done == 0) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    first.stop();
    expect(await stopped, isFalse);
    expect(seen.last.apart['own.bin']!.done, lessThan(200000));
    seen.clear();
    expect(await two().run(), isTrue);
    expect(seen.first.apart['own.bin']!.done, greaterThan(0), reason: 'what the first run wrote');
    var before = 0;
    for (final p in seen) {
      final own = p.apart['own.bin']!;
      expect(own.total, 200000);
      expect(own.done, inInclusiveRange(before, own.total));
      expect(p.done - own.done, inInclusiveRange(0, 300000), reason: 'the rest is the other file');
      before = own.done;
    }
    expect(seen.last.apart['own.bin']!.done, 200000);
  });

  test('every file comes with one request, is checked, and only then gets its name', () async {
    var checked = false;
    expect(await download(onProgress: (p) => checked |= p.checking).run(), isTrue);
    expect(File('${dir.path}/models/m.gguf').readAsBytesSync(), _weights);
    expect(File('${dir.path}/models/m.vram-experts.json').readAsBytesSync(), _data);
    expect(Directory('${dir.path}/models').listSync().map((e) => e.path.split(RegExp(r'[/\\]')).last).toSet(), {
      'm.gguf',
      'm.vram-experts.json',
    });
    expect(hub.requests, ['m.gguf', 'm.vram-experts.json']);
    expect(weightsAsked(), ['m.gguf 0-19999']);
    expect(checked, isTrue);
    expect(dir.listSync().length, 1);
    // A second run finds it all there.
    hub.requests.clear();
    expect(await download().run(), isTrue);
    expect(hub.requests, isEmpty);
  });

  test('a connection that breaks off continues with one request from the last byte written', () async {
    hub.cutShort = 3;
    expect(await download().run(), isTrue);
    final whole = File('${dir.path}/models/m.gguf');
    expect(sha256.convert(whole.readAsBytesSync()).toString(), _sha256(_weights));
    expect(weightsAsked(), ['m.gguf 0-19999', 'm.gguf 10000-19999', 'm.gguf 15000-19999', 'm.gguf 17500-19999']);
    expect(hub.requests, ['m.gguf', 'm.gguf', 'm.gguf', 'm.gguf', 'm.vram-experts.json']);
  });

  test(
    'a connection that stops sending without closing is dropped after the idle time, and the file continues',
    () async {
      hub.hangHalfWay = 2;
      expect(await download(idleTimeout: const Duration(milliseconds: 200)).run(), isTrue);
      expect(File('${dir.path}/models/m.gguf').readAsBytesSync(), _weights);
      expect(weightsAsked(), ['m.gguf 0-19999', 'm.gguf 10000-19999', 'm.gguf 15000-19999']);
    },
  );

  test('a server that takes a request and never answers is given up on, at each of the requests', () async {
    for (final silentAt in ['/api/', '/o/m/resolve/', '/cdn/']) {
      hub.silentAt = silentAt;
      final going = download(idleTimeout: const Duration(milliseconds: 50), partBytes: 5000).run();
      await expectLater(
        going.timeout(const Duration(seconds: 10)),
        throwsA(isA<DownloadFailure>().having((e) => e.message, 'message', contains('Check the internet connection'))),
        reason: silentAt,
      );
    }
    hub.silentAt = null;
    expect(await download(partBytes: 5000).run(), isTrue);
  });

  test('a web page in place of the file list (a WiFi sign-in page) is said in plain words', () async {
    hub.signInPage = true;
    await expectLater(
      download().run(),
      throwsA(isA<DownloadFailure>().having((e) => e.message, 'message', contains('sign-in page'))),
    );
  });

  test('paused half way, Resume continues with one request from the last byte; the progress never goes back', () async {
    final seen = await stoppedHalfWay();
    expect(PartRecord.read(File('${dir.path}/models/m.gguf.part.json'))!.written, 10000);
    expect(File('${dir.path}/models/m.gguf.part').lengthSync(), 10000);
    expect(downloadedBytes('${dir.path}/models', _model), 10000);
    expect(File('${dir.path}/models/m.gguf').existsSync(), isFalse);

    hub.asked.clear();
    hub.requests.clear();
    final again = <int>[];
    expect(await download(onProgress: (p) => again.add(p.done)).run(), isTrue);
    expect(weightsAsked(), ['m.gguf 10000-19999']);
    expect(hub.requests, ['m.gguf', 'm.vram-experts.json']);
    for (final (a, b) in [for (var i = 1; i < seen.length; i++) (seen[i - 1], seen[i])]) {
      expect(b, greaterThanOrEqualTo(a));
    }
    expect(again.first, greaterThanOrEqualTo(seen.last));
    for (final (a, b) in [for (var i = 1; i < again.length; i++) (again[i - 1], again[i])]) {
      expect(b, greaterThanOrEqualTo(a));
    }
    final whole = File('${dir.path}/models/m.gguf');
    expect(sha256.convert(whole.readAsBytesSync()).toString(), _sha256(_weights));
    expect(downloadedBytes('${dir.path}/models', _model), isNull);
  });

  test('an extra file comes with the download and goes with the delete', () async {
    const withExtra = ModelFile(
      id: 'm/q',
      quantization: 'q',
      sizeBytes: 20044,
      repo: 'o/m',
      parts: ['m.gguf', 'm.vram-experts.json'],
      extraParts: ['m.mmproj.gguf'],
    );
    final models = '${dir.path}/models';
    final download = ModelDownload(
      withExtra,
      models,
      server: hub.uri,
      free: (_) async => 1 << 40,
      retryDelay: Duration.zero,
    );
    expect(await download.run(), isTrue);
    expect(File('$models/m.mmproj.gguf').readAsBytesSync(), _data);
    await deleteModelFiles(models, withExtra);
    expect(Directory(models).listSync(), isEmpty);
  });

  test('a record ahead of its file continues from the end of the file', () async {
    unfinished(6000, 0, {'size': 20000, 'sha256': _sha256(_weights), 'gitSha1': null, 'written': 9000});
    expect(await download().run(), isTrue);
    expect(weightsAsked(), ['m.gguf 6000-19999']);
    expect(File('${dir.path}/models/m.gguf').readAsBytesSync(), _weights);
  });

  test('a server that answers a range with the whole file (200) or with 416 starts the file over', () async {
    for (final refuse in [false, true]) {
      // the bytes past the first 1000 are wrong, so only a real start from byte 0 ends with the right file
      unfinished(1000, 7000, {'size': 20000, 'sha256': _sha256(_weights), 'gitSha1': null, 'written': 8000});
      hub.ignoreRange = !refuse;
      hub.refuseRange = refuse ? 1 : 0;
      expect(await download().run(), isTrue);
      expect(File('${dir.path}/models/m.gguf').readAsBytesSync(), _weights, reason: 'refuse $refuse');
      // (the whole file sent for a range is dropped unread; the file then comes with one request without a range)
      expect(
        weightsAsked(),
        refuse ? ['m.gguf 8000- refused', 'm.gguf 0-19999'] : ['m.gguf 0-19999', 'm.gguf 0-19999'],
      );
      await deleteModelFiles('${dir.path}/models', _model);
      hub.asked.clear();
    }
  });

  test(
    'a download paused by an older version of the app (in parts) continues from its stretch written from the start',
    () async {
      // parts of 8000: the first done, the second partly written but not tracked; the rest is fetched with one request
      unfinished(8000, 3000, {
        'size': 20000,
        'partBytes': 8000,
        'sha256': _sha256(_weights),
        'gitSha1': null,
        'done': [0],
      });
      expect(downloadedBytes('${dir.path}/models', _model), 8000);
      expect(await download().run(), isTrue);
      expect(File('${dir.path}/models/m.gguf').readAsBytesSync(), _weights);
      expect(weightsAsked(), ['m.gguf 8000-19999']);
      await deleteModelFiles('${dir.path}/models', _model);
      hub.asked.clear();

      // parts of 1000 over several connections: 0, 1 and 3 done, 400 bytes of 2 written; part 3 is fetched again
      unfinished(2400, 1600, {
        'size': 20000,
        'partBytes': 1000,
        'sha256': _sha256(_weights),
        'done': [0, 1, 3],
        'started': {'2': 400, '4': 10},
      });
      expect(await download().run(), isTrue);
      expect(File('${dir.path}/models/m.gguf').readAsBytesSync(), _weights);
      expect(weightsAsked(), ['m.gguf 2400-19999']);
      await deleteModelFiles('${dir.path}/models', _model);
      hub.asked.clear();

      // every part written, the app closed before the check: nothing is fetched again
      unfinished(20000, 0, {
        'size': 20000,
        'partBytes': 8000,
        'sha256': _sha256(_weights),
        'done': [0, 1, 2],
      });
      expect(await download().run(), isTrue);
      expect(File('${dir.path}/models/m.gguf').readAsBytesSync(), _weights);
      expect(weightsAsked(), isEmpty);
    },
  );

  test('a file that does not match its checksum is deleted and reported as damaged', () async {
    hub.wrongChecksum.add('m.gguf');
    await expectLater(download().run(), throwsA(isA<DownloadFailure>().having((e) => e.broken, 'broken', isTrue)));
    expect(File('${dir.path}/models/m.gguf').existsSync(), isFalse);
    expect(File('${dir.path}/models/m.gguf.part').existsSync(), isFalse);
    expect(File('${dir.path}/models/m.gguf.part.json').existsSync(), isFalse);
  });

  test('a small file is checked with git\'s checksum', () async {
    hub.wrongChecksum.add('m.vram-experts.json');
    await expectLater(download().run(), throwsA(isA<DownloadFailure>().having((e) => e.broken, 'broken', isTrue)));
    // The weights before it are kept.
    expect(File('${dir.path}/models/m.gguf').readAsBytesSync(), _weights);
  });

  test(
    'without the room for the files and 0.5 GB to spare, nothing is downloaded and the user is told how much to free',
    () async {
      await expectLater(
        download(free: (_) async => spareBytes).run(),
        throwsA(isA<DownloadFailure>().having((e) => e.message, 'message', contains('Free 0.0 GB'))),
      );
      await expectLater(
        download(free: (_) async => 1000).run(),
        throwsA(isA<DownloadFailure>().having((e) => e.message, 'message', contains('Not enough free space'))),
      );
      expect(hub.asked, isEmpty);
      // What is already there counts: the space needed shrinks.
      expect(await download(free: (_) async => spareBytes + 20022).run(), isTrue);
    },
  );

  test('a refusal (a private repo) is said plainly, not retried', () async {
    hub.refuse = 401;
    await expectLater(
      download().run(),
      throwsA(isA<DownloadFailure>().having((e) => e.message, 'message', contains('did not allow'))),
    );
  });

  test('a record joins the stretches written; what is missing is the rest', () {
    final r = PartRecord(size: 100)
      ..add(30, 40)
      ..add(60, 70);
    expect(
      [r.written, r.ahead, r.have, r.end],
      [
        0,
        [(30, 40), (60, 70)],
        20,
        70,
      ],
    );
    expect(r.missing(), [(0, 30), (40, 60), (70, 100)]);
    r
      ..add(0, 30)
      ..add(40, 60);
    expect([r.written, r.ahead], [70, isEmpty]);
    r
      ..add(80, 90)
      ..add(85, 95)
      ..add(10, 20);
    expect(
      [r.written, r.ahead, r.end],
      [
        70,
        [(80, 95)],
        95,
      ],
    );
    r.cut(88);
    expect(
      [r.written, r.ahead, r.have],
      [
        70,
        [(80, 88)],
        78,
      ],
    );
    final file = File('${dir.path}/r.json');
    r.write(file);
    final back = PartRecord.read(file)!;
    expect(
      [back.written, back.ahead],
      [
        70,
        [(80, 88)],
      ],
    );
    // a stretch that does not make sense is left out (its bytes are fetched again)
    file.writeAsStringSync(
      jsonEncode({
        'size': 100,
        'written': 10,
        'ahead': [
          [50, 40],
          [90, 120],
          'x',
          [20, 30],
        ],
      }),
    );
    expect(PartRecord.read(file)!.ahead, [(20, 30)]);
  });

  test('a large file is asked at Hugging Face once and comes in parts over several connections', () async {
    hub.delay = const Duration(milliseconds: 20);
    expect(await download(partBytes: 3000, connections: 4).run(), isTrue);
    expect(File('${dir.path}/models/m.gguf').readAsBytesSync(), _weights);
    expect(hub.requests, ['m.gguf', 'm.vram-experts.json']);
    expect(weightsAsked().toSet(), {for (var a = 0; a < 20000; a += 3000) 'm.gguf $a-${min(a + 3000, 20000) - 1}'});
    expect(weightsAsked(), hasLength(7));
    expect(hub.maxActive, inInclusiveRange(2, 4));
    expect(File('${dir.path}/models/m.gguf.part.json').existsSync(), isFalse);
  });

  test('a part whose connection breaks off continues from its last byte written, not counted again', () async {
    hub.cutShort = 3;
    expect(await download(partBytes: 3000, connections: 4).run(), isTrue);
    expect(File('${dir.path}/models/m.gguf').readAsBytesSync(), _weights);
    expect(hub.requests, ['m.gguf', 'm.vram-experts.json']);
    expect(weightsAsked(), hasLength(10));
  });

  test('paused with parts written out of order, Resume fetches only what is missing and asks once', () async {
    hub.hangHalfWay = 1;
    final seen = <int>[];
    final first = download(partBytes: 4000, connections: 4, onProgress: (p) => seen.add(p.done));
    final going = first.run();
    // four parts come whole, one sends half and hangs
    for (var i = 0; i < 300 && (seen.isEmpty || seen.last < 18000); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(seen.last, 18000);
    first.stop();
    expect(await going, isFalse);
    final record = PartRecord.read(File('${dir.path}/models/m.gguf.part.json'))!;
    expect(record.have, 18000);
    expect(downloadedBytes('${dir.path}/models', _model), 18000);

    hub.asked.clear();
    hub.requests.clear();
    expect(await download(partBytes: 4000, connections: 4).run(), isTrue);
    expect(hub.requests, ['m.gguf', 'm.vram-experts.json']);
    final again = RegExp(r'm\.gguf (\d+)-(\d+)').firstMatch(weightsAsked().single)!;
    expect(int.parse(again[2]!) - int.parse(again[1]!) + 1, 2000);
    expect(File('${dir.path}/models/m.gguf').readAsBytesSync(), _weights);
  });

  test('when the file server\'s address expires, Hugging Face is asked once more and the file continues', () async {
    hub.expireLinkAfter = 2;
    expect(await download(partBytes: 3000, connections: 2).run(), isTrue);
    expect(File('${dir.path}/models/m.gguf').readAsBytesSync(), _weights);
    // seven parts, two per address
    expect(hub.requests.where((r) => r == 'm.gguf'), hasLength(4));
  });

  test('a large file Hugging Face sends itself comes over one connection (each request there counts)', () async {
    hub
      ..noRedirect = true
      ..delay = const Duration(milliseconds: 5);
    expect(await download(partBytes: 3000, connections: 4).run(), isTrue);
    expect(File('${dir.path}/models/m.gguf').readAsBytesSync(), _weights);
    expect(hub.maxActive, 1);
    expect(weightsAsked(), hasLength(7));
  });

  test('a large file\'s refusal is said plainly, not retried', () async {
    hub.refuse = 403;
    await expectLater(
      download(partBytes: 3000).run(),
      throwsA(isA<DownloadFailure>().having((e) => e.message, 'message', contains('did not allow'))),
    );
    expect(hub.requests, ['m.gguf']);
  });

  test('while each connection is slow, the connections double up to the most', () async {
    hub.trickle = 50;
    expect(await download(partBytes: 500, connections: 16, rampEvery: const Duration(milliseconds: 150)).run(), isTrue);
    expect(File('${dir.path}/models/m.gguf').readAsBytesSync(), _weights);
    expect(hub.maxActive, 16);
    expect(hub.requests, ['m.gguf', 'm.vram-experts.json']);
  });

  test('when more connections bring no more speed (the line is full), it goes back to the count before', () async {
    hub
      ..trickle = 100
      ..shared = true;
    expect(await download(partBytes: 500, connections: 16, rampEvery: const Duration(milliseconds: 150)).run(), isTrue);
    expect(File('${dir.path}/models/m.gguf').readAsBytesSync(), _weights);
    // 4, then 8 tried: no faster, so 4 again
    expect(hub.maxActive, 8);
    expect(hub.activeAtStart.reversed.skip(1).take(5), everyElement(lessThanOrEqualTo(4)));
  });

  test('a server that says it is busy gets half the connections each time', () async {
    hub
      ..busy = 2
      ..delay = const Duration(milliseconds: 5);
    expect(await download(partBytes: 500, connections: 4).run(), isTrue);
    expect(File('${dir.path}/models/m.gguf').readAsBytesSync(), _weights);
    // 4, then 2, then 1: the last parts come one at a time
    expect(hub.activeAtStart.reversed.skip(1).take(10), everyElement(1));
  });

  group('the Store', () {
    late ProviderContainer container;
    late _Chime chime;
    late _Backend backend;
    const second = ModelFile(id: 'n/q', quantization: 'q', sizeBytes: 5000, repo: 'o/n', parts: ['n.gguf']);
    final secondBytes = _random(5000, 2);

    ProviderContainer open() {
      final c = ProviderContainer(
        overrides: [
          storageProvider.overrideWithValue(Storage(Directory('${dir.path}/data'))),
          backendProvider.overrideWithValue(backend = _Backend([_model, second])),
          downloadServerProvider.overrideWithValue(hub.uri),
          chimeProvider.overrideWith((ref) => chime = _Chime(ref)),
        ],
      );
      c.read(libraryProvider);
      c.read(chimeProvider);
      return c;
    }

    setUp(() {
      hub.repos['o/n'] = {'n.gguf': secondBytes};
      FolderSet(
        main: dir.path,
        models: '${dir.path}/models',
        chats: '${dir.path}/chats',
        cache: '${dir.path}/cache',
      ).save(Directory('${dir.path}/data'));
    });

    LibraryState library() => container.read(libraryProvider);

    Future<void> until(bool Function() done) async {
      for (var i = 0; i < 500 && !done(); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(done(), isTrue);
    }

    test('one download at a time, the next waiting in line; a finished one does not ring', () async {
      container = open();
      addTearDown(container.dispose);
      await container.read(catalogProvider.future);
      final notifier = container.read(libraryProvider.notifier);
      notifier.download(_model);
      notifier.download(second);
      expect(library().downloads['n/q']?.phase, DownloadPhase.queued);
      expect(library().downloads['m/q']?.phase, isNot(DownloadPhase.queued));
      await until(() => library().downloaded.containsAll(['m/q', 'n/q']));
      expect(library().downloads, isEmpty);
      expect(library().picked, 'm/q');
      // All of the first came before any of the second.
      final firstOfSecond = hub.asked.indexWhere((a) => a.startsWith('n.gguf'));
      expect(hub.asked.skip(firstOfSecond).where((a) => a.startsWith('m.')), isEmpty);
      expect(chime.rings, 0, reason: 'a finished download is silent');
      expect(File('${dir.path}/models/n.gguf').readAsBytesSync(), secondBytes);
    });

    test('a waiting download paused stays out of line; Resume puts it back; Cancel deletes what was written', () async {
      container = open();
      addTearDown(container.dispose);
      await container.read(catalogProvider.future);
      final notifier = container.read(libraryProvider.notifier);
      hub.delay = const Duration(milliseconds: 10);
      notifier.download(_model);
      notifier.download(second);
      notifier.pause('n/q');
      expect(library().downloads['n/q']?.phase, DownloadPhase.paused);
      await until(() => library().downloaded.contains('m/q'));
      expect(hub.asked.any((a) => a.startsWith('n.gguf')), isFalse);

      hub.delay = const Duration(seconds: 1);
      notifier.download(second);
      await until(() => hub.asked.any((a) => a.startsWith('n.gguf')));
      await notifier.cancel('n/q');
      expect(library().downloads.containsKey('n/q'), isFalse);
      expect(Directory('${dir.path}/models').listSync().where((e) => e.path.contains('n.gguf')), isEmpty);
    });

    test(
      'an unfinished download shows as paused after the app was closed, and a model in the folder as downloaded',
      () async {
        // A download stopped part way, as when the app is closed.
        await stoppedHalfWay();
        File('${dir.path}/models/n.gguf').writeAsBytesSync(secondBytes);

        container = open();
        addTearDown(container.dispose);
        await container.read(catalogProvider.future);
        await until(() => library().downloads['m/q'] != null);
        final status = library().downloads['m/q']!;
        expect(status.phase, DownloadPhase.paused);
        expect(status.done, greaterThan(0));
        expect(library().downloaded, {'n/q'});
        container.read(libraryProvider.notifier).download(_model);
        await until(() => library().downloaded.contains('m/q'));
        expect(File('${dir.path}/models/m.gguf').readAsBytesSync(), _weights);
      },
    );

    test(
      'Delete: the model leaves the app at once while its files go; a failed delete brings it back and says why',
      () async {
        final file = File('${dir.path}/models/n.gguf')
          ..createSync(recursive: true)
          ..writeAsBytesSync(secondBytes);
        container = open();
        addTearDown(container.dispose);
        await container.read(catalogProvider.future);
        await until(() => library().downloaded.contains('n/q'));
        final notifier = container.read(libraryProvider.notifier);

        // The files cannot be deleted: downloaded again, with the reason.
        backend.deleting = (_) async => throw FileSystemException('Access is denied', file.path);
        await notifier.delete(second);
        expect(library().downloaded, contains('n/q'));
        expect(library().removeFailed['n/q'], 'Access is denied');
        expect(library().removing, isEmpty);

        // Deleting takes a while: gone from the app at once, no download of it meanwhile.
        final release = Completer<void>();
        backend.deleting = (_) async {
          await release.future;
          file.deleteSync();
        };
        final deleting = notifier.delete(second);
        expect(library().downloaded, isNot(contains('n/q')));
        expect(library().removing, {'n/q'});
        expect(library().removeFailed, isEmpty, reason: 'a new try clears the old reason');
        notifier.download(second);
        expect(library().downloads.containsKey('n/q'), isFalse, reason: 'not downloaded again while it is removed');
        release.complete();
        await deleting;
        expect(library().removing, isEmpty);
        expect(library().downloaded, isNot(contains('n/q')));
        expect(file.existsSync(), isFalse);
      },
    );

    test('a failed download says why and can be resumed', () async {
      container = open();
      addTearDown(container.dispose);
      await container.read(catalogProvider.future);
      hub.refuse = 403;
      container.read(libraryProvider.notifier).download(second);
      await until(() => library().downloads['n/q']?.phase == DownloadPhase.failed);
      expect(library().downloads['n/q']?.message, contains('did not allow'));
      hub.refuse = null;
      container.read(libraryProvider.notifier).download(second);
      await until(() => library().downloaded.contains('n/q'));
    });
  });

  test('a public Hugging Face model downloads and passes its checksums', () async {
    // Small files of a public repo (no token): the real redirects and both kinds of checksum.
    const tiny = ModelFile(
      id: 'tiny/gpt2',
      quantization: '',
      sizeBytes: 454671,
      repo: 'hf-internal-testing/tiny-random-gpt2',
      parts: ['model.safetensors', 'config.json'],
    );
    try {
      final ok = await ModelDownload(tiny, '${dir.path}/hf', free: (_) async => 1 << 40).run();
      expect(ok, isTrue);
      expect(File('${dir.path}/hf/model.safetensors').lengthSync(), 453864);
      expect(jsonDecode(File('${dir.path}/hf/config.json').readAsStringSync())['model_type'], 'gpt2');
    } on DownloadFailure catch (e) {
      if (e.message.startsWith('Could not reach')) return markTestSkipped('no internet');
      rethrow;
    }
  });
}

/// Counts the sounds instead of playing them.
class _Chime extends Chime {
  _Chime(Ref ref) : super(ref, null, Duration.zero);

  int rings = 0;

  @override
  Future<void> play() async => rings++;
}

class _Backend implements Backend {
  _Backend(this.files);

  final List<ModelFile> files;

  @override
  Future<List<CatalogModel>> loadCatalog() async => [
    for (final f in files)
      CatalogModel(
        id: f.id,
        name: f.id,
        lab: 'L',
        madeBy: '',
        country: '',
        released: '',
        type: '',
        input: '',
        output: '',
        maxContext: '',
        parameters: '1B',
        activeParameters: '1B',
        files: [f],
      ),
  ];

  @override
  Stream<double> download(ModelFile file) => const Stream.empty();

  /// What a delete does; nothing by default.
  Future<void> Function(ModelFile file)? deleting;

  @override
  Future<void> deleteDownload(ModelFile file) async => deleting?.call(file);

  @override
  Stream<ReplyEvent> reply({
    required String chatId,
    required ModelFile model,
    required List<ChatMessage> messages,
    required EngineRun run,
    bool thinking = false,
    String? effort,
    int? maxTokens,
  }) => const Stream.empty();

  @override
  Map<int, String> autoCommands(ModelFile file) => const {65536: '-c 65536'};

  @override
  int maxContext(ModelFile file) => 65536;
}
