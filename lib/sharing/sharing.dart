import 'dart:convert';
import 'dart:io';
import 'dart:math';

// What the app tells us, in one place (the window app and the terminal program use it alike):
//
// - Everyone: a check on each day the app is used, together with the look for updates. It has no name and no ID; it says
//   since when and how often lately the app was used, its version and system, and which choices are on.
// - With "Performance data", "Usage data" or "Crash reports" on: that data, under a random ID that is used for nothing
//   else. What is off is not even noted on this PC, and what still waits is deleted when a choice is turned off.
//
// Records wait as files until our server has taken them, so nothing is lost without internet. The fields of each kind are
// listed on runmyai.org/data.

/// Writes [text] so that a stop in the middle leaves the old file or the new one, never half of one.
void _writeWhole(File file, String text) {
  final tmp = File('${file.path}.tmp')..writeAsStringSync(text, flush: true);
  tmp.renameSync(file.path);
}

/// The three things a user can share, each on its own.
enum ShareChoice { performance, usage, crashes }

/// Sends [body] to [url]; the answer's status code. Throws when it cannot be reached.
typedef SharePost = Future<int> Function(Uri url, List<int> body);

class Sharing {
  Sharing(
    Directory data, {
    required this.version,
    required this.choices,
    this.url,
    SharePost? post,
    DateTime Function()? now,
    Random? random,
  }) : folder = Directory('${data.path}${Platform.pathSeparator}sharing'),
       _post = post ?? _httpPost,
       _now = now ?? DateTime.now,
       _random = random ?? Random.secure();

  final Directory folder;
  final String version;

  /// The choices that are on now.
  final Set<ShareChoice> Function() choices;

  /// Where records go; null: nowhere (they are noted all the same).
  final Uri? url;
  final SharePost _post;
  final DateTime Function() _now;
  final Random _random;

  /// The address everything is sent to.
  static final address = Uri.parse('https://data.runmyai.org/v1/send');

  /// Records older than this are of no use any more.
  static const keepDays = 40;
  static const _keepBytes = 8 << 20;
  static const _bodyBytes = 900 << 10;

  String _path(String name) => '${folder.path}${Platform.pathSeparator}$name';
  Directory get _waiting => Directory(_path('waiting'));

  String get today => dayOf(_now());

  /// The date of [t] in UTC, as yyyy-mm-dd.
  static String dayOf(DateTime t) => t.toUtc().toIso8601String().substring(0, 10);
  static int daysBetween(String from, String to) => DateTime.parse('${to}T00:00:00Z').difference(DateTime.parse('${from}T00:00:00Z')).inDays;

  String _hex() => [for (var i = 0; i < 16; i++) _random.nextInt(256).toRadixString(16).padLeft(2, '0')].join();

  /// The random ID the shared data carries: made once, kept here, in no chat and nowhere else.
  String get id {
    final file = File(_path('id'));
    if (file.existsSync()) {
      final kept = file.readAsStringSync().trim();
      if (RegExp(r'^[0-9a-f]{32}$').hasMatch(kept)) return kept;
    }
    final made = _hex();
    _write('id', made);
    return made;
  }

  void _write(String name, String text) {
    folder.createSync(recursive: true);
    _writeWhole(File(_path(name)), text);
  }

  Map<String, Object?> _read(String name) {
    try {
      final json = jsonDecode(File(_path(name)).readAsStringSync());
      return json is Map ? json.cast<String, Object?>() : {};
    } on Exception {
      return {};
    }
  }

  // ---- everyone: the days of use ----

  /// The app is used today: noted, and told once. [fromBefore04]: this install was there before version 0.4 (asked only
  /// the first time). True when it is the day's first.
  bool used({
    required String system,
    required String opened,
    required String place,
    String? engineVersion,
    bool Function()? fromBefore04,
  }) {
    final day = today;
    final kept = _read('days.json');
    final days = [
      if (kept['days'] case final List list)
        for (final d in list)
          if (d is String && RegExp(r'^\d{4}-\d\d-\d\d$').hasMatch(d)) d,
    ];
    if (days.contains(day)) return false;
    // (a clock that was set back: the days after today are forgotten)
    final before = [for (final d in days) if (d.compareTo(day) < 0) d]..sort();
    final keptFirst = kept['first'];
    final first = keptFirst is String && keptFirst.compareTo(day) <= 0 && before.isNotEmpty ? keptFirst : before.firstOrNull ?? day;
    final updated = kept['fromBefore04'] as bool? ?? fromBefore04?.call() ?? false;
    final all = [...before, day];
    final last = before.lastOrNull;
    int within(int count) => all.where((d) => daysBetween(d, day) < count).length;
    final versionBefore = kept['version'];
    _write('days.json', jsonEncode({
      'first': first,
      'days': all.sublist(max(0, all.length - 60)),
      'version': version,
      'fromBefore04': updated,
    }));
    final on = choices();
    _note(null, 'daily_check', day, {
      'age': daysBetween(first, day),
      if (last != null) 'gap': daysBetween(last, day),
      'used7': within(7),
      'used30': within(30),
      'version': version,
      if (versionBefore is String && versionBefore != version) 'version_before': versionBefore,
      'engine_version': ?_cut(engineVersion, 80),
      'system': system,
      'opened': opened,
      'place': place,
      'from_before_04': updated,
      'performance': on.contains(ShareChoice.performance),
      'usage': on.contains(ShareChoice.usage),
      'crashes': on.contains(ShareChoice.crashes),
    });
    return true;
  }

  // ---- what is shared ----

  /// This PC, when it was not told yet or has changed.
  void machine(Map<String, Object?> fields) {
    if (!choices().any((c) => c != ShareChoice.usage)) return;
    final text = jsonEncode(fields);
    if (_read('told.json')['machine'] == text) return;
    final on = choices().contains(ShareChoice.performance) ? ShareChoice.performance : ShareChoice.crashes;
    _note(on, 'machine', today, {'id': id, ...fields});
    _write('told.json', jsonEncode({'machine': text}));
  }

  /// [name] was downloaded, loaded or hosted: added up over the day.
  void usage(String event, String name) {
    if (!choices().contains(ShareChoice.usage)) return;
    _addUp('usage.json', '$today|$event|$name', (old) => {'day': today, 'event': event, 'name': _cut(name, 160), 'times': (old?['times'] as int? ?? 0) + 1});
  }

  /// Something broke. The first time in a day it is told at once, the next times are added up.
  void crash(String part, String error, {required String system, String? log, String? engineVersion, String? model}) {
    if (!choices().contains(ShareChoice.crashes)) return;
    final text = _cut(error.trim().isEmpty ? 'unknown' : error.trim(), 2000)!;
    final fields = {
      'id': id,
      'version': version,
      'engine_version': ?_cut(engineVersion, 80),
      'system': system,
      'part': part,
      'error': text,
      'model': ?_cut(model, 120),
    };
    final key = '$today|$part|$text';
    final again = _read('crashes.json').containsKey(key);
    if (!again) _note(ShareChoice.crashes, 'crash', today, {...fields, 'log': ?_cut(log, 60000), 'times': 1});
    _addUp('crashes.json', key, (old) => {'day': today, 'fields': fields, 'times': again ? (old?['times'] as int? ?? 0) + 1 : 0});
  }

  void _addUp(String file, String key, Map<String, Object?> Function(Map? old) next) {
    final all = _read(file);
    if (!all.containsKey(key) && all.length >= 500) return;
    final old = all[key] as Map?;
    // (its one-time number is made now: a stop while it becomes a record does not make two of it)
    all[key] = {...next(old), 'n': old?['n'] ?? _hex()};
    _write(file, jsonEncode(all));
  }

  /// One finished reply of [model]: its numbers from the engine ([timings]) are added to the day's.
  void reply(ModelRun model, Map<String, Object?> timings) {
    if (!choices().contains(ShareChoice.performance)) return;
    double number(String key) => (timings[key] as num?)?.toDouble() ?? 0;
    final read = number('prompt_n'), readMs = number('prompt_ms'), wrote = number('predicted_n'), wroteMs = number('predicted_ms');
    if (wrote <= 0) return;
    _addUp('performance.json', '$today|${model.key}', (old) {
      double sum(String key, double more) => (old?[key] as num? ?? 0) + more;
      final speed = wroteMs > 0 && wrote >= 32 ? wrote * 1000 / wroteMs : null, slowest = (old?['slowest'] as num?)?.toDouble();
      return {
        ...?old?.cast<String, Object?>(),
        'day': today,
        'model': model.toJson(),
        'replies': (old?['replies'] as int? ?? 0) + 1,
        'read': sum('read', read),
        'readMs': sum('readMs', readMs),
        'wrote': sum('wrote', wrote),
        'wroteMs': sum('wroteMs', wroteMs),
        'slowest': speed == null ? slowest : slowest == null ? speed : min(slowest, speed),
        'firsts': [...?(old?['firsts'] as List?)?.take(199), readMs],
      };
    });
  }

  /// The engine's own figures of the load [load] so far (the newest ones of a load count).
  void engineFigures(ModelRun model, String load, Map<String, Object?> figures, {double? loadMs}) {
    if (!choices().contains(ShareChoice.performance)) return;
    final key = '$today|${model.key}', all = _read('performance.json'), entry = all[key];
    if (entry is! Map) return;
    final loads = {...?(entry['loads'] as Map?)?.cast<String, Object?>()};
    loads[load] = figures;
    // (a day of many loads: the last ones)
    while (loads.length > 5) {
      loads.remove(loads.keys.first);
    }
    entry['loads'] = loads;
    if (loadMs != null) entry['loadMs'] = loadMs;
    _write('performance.json', jsonEncode(all));
  }

  /// A finished benchmark, with everything it measured.
  void benchmark(ModelRun model, {required int replies, required double read, required double wrote, double? speed, double? readSpeed, double? firstMs, double? loadMs, required Map<String, Object?> details}) {
    if (!choices().contains(ShareChoice.performance)) return;
    _note(ShareChoice.performance, 'performance', today, {
      'id': id,
      'source': 'benchmark',
      'version': version,
      ...model.toJson(),
      'replies': replies,
      'prompt_tokens': read.round(),
      'reply_tokens': wrote.round(),
      'tokens_per_second': ?_finite(speed),
      'prompt_tokens_per_second': ?_finite(readSpeed),
      'first_token_ms': ?_finite(firstMs),
      'load_ms': ?_finite(loadMs),
      'details': details,
    });
  }

  /// What was added up becomes records: at the app's close, at the next start for what a stop left, and when a day ends.
  void finish() {
    final on = choices();
    if (on.contains(ShareChoice.performance)) {
      for (final e in _read('performance.json').values) {
        if (e is! Map) continue;
        double n(String key) => (e[key] as num? ?? 0).toDouble();
        final firsts = [for (final x in e['firsts'] as List? ?? const []) (x as num).toDouble()]..sort();
        _note(ShareChoice.performance, 'performance', '${e['day']}', {
          'id': id,
          'source': 'use',
          'version': version,
          ...(e['model'] as Map).cast<String, Object?>(),
          'replies': e['replies'],
          'prompt_tokens': n('read').round(),
          'reply_tokens': n('wrote').round(),
          if (n('wroteMs') > 0) 'tokens_per_second': n('wrote') * 1000 / n('wroteMs'),
          'slowest_tokens_per_second': ?e['slowest'],
          if (n('readMs') > 0) 'prompt_tokens_per_second': n('read') * 1000 / n('readMs'),
          if (firsts.isNotEmpty) 'first_token_ms': firsts[firsts.length ~/ 2],
          'load_ms': ?e['loadMs'],
          if (e['loads'] case final Map loads) 'details': {'loads': loads.values.toList()},
        }, n: e['n']);
      }
    }
    _delete('performance.json');
    if (on.contains(ShareChoice.usage)) {
      for (final e in _read('usage.json').values) {
        if (e is Map) _note(ShareChoice.usage, 'usage', '${e['day']}', {'id': id, 'version': version, 'event': e['event'], 'name': e['name'], 'times': e['times']}, n: e['n']);
      }
    }
    _delete('usage.json');
    final crashes = _read('crashes.json'), left = <String, Object?>{};
    for (final e in crashes.entries) {
      final v = e.value;
      if (v is! Map) continue;
      final times = v['times'] as int? ?? 0;
      if (times > 0 && on.contains(ShareChoice.crashes)) {
        _note(ShareChoice.crashes, 'crash', '${v['day']}', {...(v['fields'] as Map).cast<String, Object?>(), 'times': times}, n: v['n']);
      }
      // (today's stay known, so the same one is not told anew)
      if (v['day'] == today) left[e.key] = {...v.cast<String, Object?>(), 'times': 0, 'n': _hex()};
    }
    left.isEmpty ? _delete('crashes.json') : _write('crashes.json', jsonEncode(left));
  }

  /// [choice] was turned off: nothing of it is kept or sent any more.
  void turnedOff(ShareChoice choice) {
    _delete(switch (choice) {
      ShareChoice.performance => 'performance.json',
      ShareChoice.usage => 'usage.json',
      ShareChoice.crashes => 'crashes.json',
    });
    if (!choices().any((c) => c != ShareChoice.usage)) _delete('told.json');
    for (final f in _files()) {
      if (_record(f)?['choice'] == choice.name) _remove(f);
    }
  }

  // ---- waiting and sending ----

  void _note(ShareChoice? choice, String kind, String day, Map<String, Object?> fields, {Object? n}) =>
      _keep({'choice': choice?.name, 'day': day, 'kind': kind, 'n': n ?? _hex(), 'fields': fields});

  void _keep(Map<String, Object?> record) {
    final dir = _waiting..createSync(recursive: true);
    _writeWhole(File('${dir.path}${Platform.pathSeparator}${record['day']}-${record['n']}.json'), jsonEncode(record));
    // Never more than a few megabytes: the oldest large ones go first, a daily check never does.
    var size = 0;
    for (final f in _files().reversed) {
      size += f.lengthSync();
      if (size > _keepBytes && _record(f)?['kind'] != 'daily_check') _remove(f);
    }
  }

  List<File> _files() => _waiting.existsSync()
      ? ([for (final f in _waiting.listSync()) if (f is File && f.path.endsWith('.json')) f]..sort((a, b) => a.path.compareTo(b.path)))
      : const [];

  Map<String, Object?>? _record(File file) {
    try {
      final json = jsonDecode(file.readAsStringSync());
      return json is Map ? json.cast<String, Object?>() : null;
    } on Exception {
      return null;
    }
  }

  void _remove(File file) {
    try {
      file.deleteSync();
    } on FileSystemException {
      // gone already
    }
  }

  void _delete(String name) => _remove(File(_path(name)));

  Future<void>? _sending;

  /// Sends what waits. What our server took is deleted here; what it could not take now stays for the next time. Never
  /// throws.
  Future<void> send() => _sending ??= _send().whenComplete(() => _sending = null);

  Future<void> _send() async {
    final to = url;
    if (to == null) return;
    try {
      var records = <Object>[], files = <File>[], size = 0;
      Future<bool> go() async {
        if (files.isEmpty) return true;
        final status = await _post(to, gzip.encode(utf8.encode(jsonEncode({'from': 'app', 'records': records}))));
        // (refused for good: it would be refused every time)
        final over = status == 200 || status == 400 || status == 413;
        if (over) files.forEach(_remove);
        records = [];
        files = [];
        size = 0;
        return over;
      }

      for (final f in _files()) {
        final r = _record(f), day = r?['day'], fields = r?['fields'];
        final ago = day is String ? daysBetween(day, today) : -1;
        if (r == null || fields is! Map || ago < 0 || ago > keepDays) {
          _remove(f);
          continue;
        }
        final choice = r['choice'];
        // (turned off while it waited)
        if (choice != null && !choices().any((c) => c.name == choice)) {
          _remove(f);
          continue;
        }
        final length = f.lengthSync();
        if (records.isNotEmpty && (size + length > _bodyBytes || records.length >= 100)) {
          if (!await go()) return;
        }
        records.add({'kind': r['kind'], 'n': r['n'], if (r['kind'] != 'machine') 'ago': ago, ...fields});
        files.add(f);
        size += length;
      }
      await go();
    } on Object {
      // no internet: the next time
    }
  }

  /// Sends one record at once, for something the user waits for; throws when it did not arrive.
  Future<void> sendNow(String kind, Map<String, Object?> fields) async {
    final to = url;
    if (to == null) throw const SocketException('no address');
    final record = {'kind': kind, 'n': _hex(), ...fields};
    final status = await _post(to, gzip.encode(utf8.encode(jsonEncode({'from': 'app', 'records': [record]}))));
    if (status != 200) throw HttpException('HTTP $status');
  }

  static Future<int> _httpPost(Uri url, List<int> body) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 10);
    try {
      final request = await client.postUrl(url);
      request.headers
        ..contentType = ContentType.json
        ..set(HttpHeaders.contentEncodingHeader, 'gzip');
      request.add(body);
      final response = await request.close().timeout(const Duration(seconds: 30));
      await response.drain<void>().timeout(const Duration(seconds: 30));
      return response.statusCode;
    } finally {
      client.close(force: true);
    }
  }

  static double? _finite(double? n) => n != null && n.isFinite ? n : null;
  static String? _cut(String? text, int max) => text == null || text.length <= max ? text : text.substring(0, max);
}

/// A model as it is run: what a day's numbers are added up for.
class ModelRun {
  const ModelRun({required this.model, this.quantization, this.context, this.kvCache, this.engineVersion});

  final String model;
  final String? quantization;
  final int? context;
  final String? kvCache;
  final String? engineVersion;

  String get key => '$model|$quantization|$context|$kvCache|$engineVersion';

  Map<String, Object?> toJson() => {
    'model': model,
    'quantization': ?quantization,
    'context': ?context,
    'kv_cache': ?kvCache,
    'engine_version': ?engineVersion,
  };
}
