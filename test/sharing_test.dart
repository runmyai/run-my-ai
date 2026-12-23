// What the app tells us (lib/sharing/sharing.dart): the days of use without an ID, the three choices, and that every
// record has exactly the fields our server takes (test/fixtures/sharing_records.json is its own list).
// Run: flutter test test/sharing_test.dart
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:runmyai/sharing/address.dart';
import 'package:runmyai/sharing/place.dart';
import 'package:runmyai/sharing/sharing.dart';

final Map<String, dynamic> _kinds =
    (jsonDecode(File('test/fixtures/sharing_records.json').readAsStringSync()) as Map<String, dynamic>)['kinds'] as Map<String, dynamic>;

/// Why our server would refuse [record]; null when it takes it.
String? whyNot(Map<String, dynamic> record) {
  final kind = _kinds[record['kind']] as Map<String, dynamic>?;
  if (kind == null) return 'unknown kind';
  final fields = kind['fields'] as Map<String, dynamic>;
  for (final name in record.keys) {
    if (name != 'kind' && name != 'n' && !fields.containsKey(name)) return 'unknown field $name';
  }
  if (!RegExp(r'^[0-9a-f]{32}$').hasMatch('${record['n']}')) return 'n';
  for (final MapEntry(key: name, value: f as Map<String, dynamic>) in fields.entries) {
    final v = record[name];
    if (v == null) {
      if (f['optional'] == true) {
        if (record.containsKey(name)) return '$name is null';
        continue;
      }
      return '$name is missing';
    }
    final ok = switch (f['type']) {
      'id' => v is String && RegExp(r'^[0-9a-f]{32}$').hasMatch(v),
      'bool' => v is bool,
      'int' => v is int && v >= (f['min'] as num) && v <= (f['max'] as num),
      'num' => v is num && v >= (f['min'] as num) && v <= (f['max'] as num),
      'text' => v is String && v.length <= (f['max'] as num) && (f['pattern'] == null || RegExp('${f['pattern']}').hasMatch(v)),
      'json' => (v is Map || v is List) && utf8.encode(jsonEncode(v)).length <= (f['max'] as num),
      _ => false,
    };
    if (!ok) return '$name: $v';
  }
  return null;
}

void main() {
  late Directory dir;
  late DateTime now;
  late Set<ShareChoice> on;
  var status = 200;
  final sent = <Map<String, dynamic>>[];
  setUp(() {
    dir = Directory.systemTemp.createTempSync('runmyai-sharing-');
    now = DateTime.utc(2026, 12, 24, 10);
    on = {};
    status = 200;
    sent.clear();
  });
  tearDown(() => dir.deleteSync(recursive: true));

  Sharing sharing({String version = '0.4.0'}) => Sharing(
    dir,
    version: version,
    choices: () => on,
    url: Uri.parse('http://x/'),
    now: () => now,
    random: Random(1 + sent.length + now.millisecondsSinceEpoch ~/ 1000 % 100000),
    post: (_, body) async {
      if (status == 0) throw const SocketException('no internet');
      if (status == 200) {
        final all = jsonDecode(utf8.decode(gzip.decode(body))) as Map<String, dynamic>;
        expect(all['from'], 'app');
        sent.addAll((all['records'] as List).cast<Map<String, dynamic>>());
      }
      return status;
    },
  );
  bool use(Sharing s, {bool old = false}) => s.used(system: 'linux-x64', opened: 'window', place: 'own', engineVersion: '0.4.0', fromBefore04: () => old);
  const run = ModelRun(model: 'Qwen4 35B A3B', quantization: 'UD-Q4_K_XL', context: 1048576, kvCache: 'q8_0', engineVersion: '0.4.0');
  Map<String, Object?> timings(int n, double ms) => {'prompt_n': 100, 'prompt_ms': 50.0, 'predicted_n': n, 'predicted_ms': ms};
  List<FileSystemEntity> kept() => dir.listSync(recursive: true).whereType<File>().toList();

  test('each day of use is told once, with counts and without an ID, whatever is off', () async {
    final s = sharing();
    expect(use(s), isTrue);
    expect(use(s), isFalse, reason: 'the same day');
    now = now.add(const Duration(days: 1));
    use(s);
    now = now.add(const Duration(days: 6));
    use(sharing(version: '0.4.1'));
    await s.send();
    expect([for (final r in sent) whyNot(r)], [null, null, null]);
    expect([for (final r in sent) (r['ago'], r['age'], r['gap'], r['used7'], r['used30'], r['version_before'])], [
      (7, 0, null, 1, 1, null),
      (6, 1, 1, 2, 2, null),
      (0, 7, 6, 2, 3, '0.4.0'),
    ]);
    expect(sent.any((r) => r.containsKey('id')), isFalse);
    expect(File('${dir.path}/sharing/id').existsSync(), isFalse, reason: 'nothing shared: no ID was needed');
    expect(sent.map((r) => r['n']).toSet(), hasLength(3));
  });

  test('an install from before 0.4 stays "updated", asked once only', () async {
    final s = sharing();
    use(s, old: true);
    now = now.add(const Duration(days: 1));
    use(s);
    await s.send();
    expect([for (final r in sent) r['from_before_04']], [true, true]);
  });

  test('a clock set back or a damaged file breaks nothing', () async {
    final s = sharing();
    use(s);
    now = now.subtract(const Duration(days: 400));
    expect(use(s), isTrue);
    File('${dir.path}/sharing/days.json').writeAsStringSync('{"days": [1, null, "x"], "first": 5}');
    now = now.add(const Duration(days: 1));
    expect(use(s), isTrue);
    await s.send();
    expect([for (final r in sent) whyNot(r)], everyElement(isNull));
  });

  test('with a choice off nothing of it is noted on the PC', () {
    final s = sharing()
      ..usage('model_loaded', 'Qwen4')
      ..crash('app', 'Bad state', system: 'linux-x64')
      ..machine(const {'cpu': 'x'})
      ..reply(run, timings(100, 2000))
      ..engineFigures(run, '1', const {'layers': 1})
      ..benchmark(run, replies: 1, read: 1, wrote: 1, details: const {});
    s.finish();
    expect(kept(), isEmpty);
  });

  test('what is shared becomes records our server takes; a day of replies is one record', () async {
    on = ShareChoice.values.toSet();
    final s = sharing()
      ..machine(const {'version': '0.4.0', 'os': 'Fedora', 'cpu': 'Ryzen', 'ram_gib': 30.5, 'gpus': [{'name': 'RTX'}], 'place': 'own'})
      ..machine(const {'version': '0.4.0', 'os': 'Fedora', 'cpu': 'Ryzen', 'ram_gib': 30.5, 'gpus': [{'name': 'RTX'}], 'place': 'own'})
      ..reply(run, timings(100, 2000))
      ..reply(run, timings(300, 10000))
      ..reply(run, timings(0, 0))
      ..engineFigures(run, 'a', const {'misses': 1})
      ..engineFigures(run, 'a', const {'misses': 2}, loadMs: 1234)
      ..usage('model_loaded', 'Qwen4')
      ..usage('model_loaded', 'Qwen4')
      ..crash('engine', 'The engine crashed', system: 'linux-x64', log: 'line')
      ..crash('engine', 'The engine crashed', system: 'linux-x64', log: 'line')
      ..crash('engine', 'The engine crashed', system: 'linux-x64', log: 'line')
      ..benchmark(run, replies: 2, read: 8000, wrote: 512, speed: double.nan, details: const {'tests': []})
      ..finish();
    await s.send();
    expect({for (final r in sent) if (whyNot(r) != null) r['kind']: whyNot(r)}, isEmpty);
    List<Map<String, dynamic>> of(String kind) => [for (final r in sent) if (r['kind'] == kind) r];
    expect(of('machine'), hasLength(1), reason: 'told again only when it changed');
    final day = of('performance').singleWhere((r) => r['source'] == 'use');
    expect((day['replies'], day['reply_tokens'], day['prompt_tokens']), (2, 400, 200));
    expect(day['tokens_per_second'], closeTo(33.33, 0.01));
    expect(day['slowest_tokens_per_second'], 30);
    expect(day['details'], {'loads': [{'misses': 2}]});
    expect(of('usage').single['times'], 2);
    expect([for (final r in of('crash')) r['times']], [1, 2]);
    expect({for (final r in sent) if (r.containsKey('id')) r['id']}, hasLength(1));
    sent.clear();
    s.finish();
    await s.send();
    expect(sent, isEmpty, reason: 'told once');
  });

  test('turned off: what waits of that choice is deleted, the others stay, the same ID is used again', () async {
    on = ShareChoice.values.toSet();
    final s = sharing();
    use(s);
    s
      ..usage('model_loaded', 'Qwen4')
      ..crash('app', 'x', system: 'linux-x64')
      ..finish()
      ..usage('model_loaded', 'Flint')
      ..reply(run, timings(100, 2000));
    final id = s.id;
    on = {ShareChoice.performance};
    s
      ..turnedOff(ShareChoice.usage)
      ..turnedOff(ShareChoice.crashes)
      ..finish();
    await s.send();
    expect([for (final r in sent) r['kind']], unorderedEquals(['daily_check', 'performance']));
    on = ShareChoice.values.toSet();
    expect(s.id, id);
  });

  test('without internet everything waits; what is refused for good goes; old records go', () async {
    on = ShareChoice.values.toSet();
    final s = sharing();
    use(s);
    s.crash('app', 'x', system: 'linux-x64');
    for (final bad in [0, 503, 429, 500]) {
      status = bad;
      await s.send();
    }
    status = 200;
    now = now.add(const Duration(days: 3));
    await s.send();
    expect([for (final r in sent) r['ago']], [3, 3]);
    s.crash('app', 'y', system: 'linux-x64');
    status = 400;
    await s.send();
    status = 200;
    sent.clear();
    await s.send();
    expect(sent, isEmpty);
    s.crash('app', 'z', system: 'linux-x64');
    now = now.add(const Duration(days: 41));
    await s.send();
    expect(sent, isEmpty);
    expect(Directory('${dir.path}/sharing/waiting').listSync(), isEmpty);
  });

  test('a stop between a record and its clean-up does not make two of it', () async {
    on = ShareChoice.values.toSet();
    final s = sharing()..reply(run, timings(100, 2000));
    final file = File('${dir.path}/sharing/performance.json'), text = file.readAsStringSync();
    s.finish();
    file.writeAsStringSync(text);
    s.finish();
    await s.send();
    expect(sent, hasLength(1));
  });

  test('years without internet stay within a few megabytes and keep the days', () async {
    on = ShareChoice.values.toSet();
    final s = sharing(), big = 'x' * 59000;
    use(s);
    for (var i = 0; i < 200; i++) {
      s.crash('app', 'error $i', system: 'linux-x64', log: big);
    }
    final size = kept().fold(0, (a, f) => a + (f as File).lengthSync());
    expect(size, lessThan(9 << 20));
    await s.send();
    expect(sent.where((r) => r['kind'] == 'daily_check'), hasLength(1));
  });

  test('a container and a rented server are told from an own PC', () {
    void put(String path, String text) => File('${dir.path}$path')
      ..createSync(recursive: true)
      ..writeAsStringSync(text);
    String place([Map<String, String> env = const {}]) => machinePlace(root: dir.path, environment: env);
    put('/sys/class/dmi/id/sys_vendor', 'ASUSTeK COMPUTER INC.\n');
    put('/proc/1/cgroup', '0::/init.scope\n');
    expect(place(), 'own');
    expect(place({'container': 'podman'}), 'container');
    put('/sys/class/dmi/id/sys_vendor', 'Amazon EC2\n');
    expect(place(), 'rented');
    put('/.dockerenv', '');
    expect(place(), 'container');
  }, skip: !Platform.isLinux);

  test('a build machine is not a user: nothing is sent from there', () {
    expect(sharingUrl({}), Sharing.address);
    expect(sharingUrl({'CI': 'false'}), Sharing.address);
    expect(sharingUrl({'CI': 'true'}), isNull);
    expect(sharingUrl({'RUNMYAI_DATA_URL': ''}), isNull);
    expect(sharingUrl({'CI': 'true', 'RUNMYAI_DATA_URL': 'http://127.0.0.1:1/x'}), Uri.parse('http://127.0.0.1:1/x'));
  });
}
