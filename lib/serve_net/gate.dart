import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

/// Whether [key] can be a key other programs send: visible ASCII signs, no spaces, and no comma or quote.
bool validApiKey(String key) => RegExp(r'^[!-~]+$').hasMatch(key) && !key.contains(',') && !key.contains('"');

/// A strong random key: 32 letters, digits, '-' and '_' (192 bits).
String generateApiKey([Random? random]) {
  const signs = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_';
  final r = random ?? Random.secure();
  return String.fromCharCodes([for (var i = 0; i < 32; i++) signs.codeUnitAt(r.nextInt(signs.length))]);
}

/// Whose requests go first: High before Normal before Low.
enum KeyPriority { high, normal, low }

/// What happens when a key is used from an address it was not used from before: let it in, or ask the host first.
enum NewDevices { allow, ask }

/// The host's answer to a new device.
enum ApprovalChoice { allow, refuse }

/// One key other programs connect with: its name, the key itself, whether it works, whose turn it gets, whether new
/// devices are asked about, its limits (null: none) and the addresses always allowed with it.
class ServeKey {
  const ServeKey({
    required this.id,
    required this.name,
    required this.key,
    this.on = true,
    this.priority = KeyPriority.normal,
    this.newDevices = NewDevices.allow,
    this.perHour,
    this.tokensPerDay,
    this.waiting,
    this.longestReply,
    this.allowed = const [],
  });

  /// A new key named [name], with no limits.
  factory ServeKey.create(String name) =>
      ServeKey(id: generateApiKey().substring(0, 12), name: name, key: generateApiKey());

  final String id;
  final String name;
  final String key;
  final bool on;
  final KeyPriority priority;
  final NewDevices newDevices;

  /// Requests per hour, prompt and reply tokens per day, requests waiting at once, and the longest reply in tokens.
  final int? perHour, tokensPerDay, waiting, longestReply;

  /// Addresses the host chose Always allow for.
  final List<String> allowed;

  /// The name to show (a name left empty shows as this).
  String get shownName => name.trim().isEmpty ? 'Unnamed key' : name.trim();

  bool get hasLimits => perHour != null || tokensPerDay != null || waiting != null || longestReply != null;

  ServeKey copyWith({
    String? name,
    String? key,
    bool? on,
    KeyPriority? priority,
    NewDevices? newDevices,
    int? Function()? perHour,
    int? Function()? tokensPerDay,
    int? Function()? waiting,
    int? Function()? longestReply,
    List<String>? allowed,
  }) => ServeKey(
    id: id,
    name: name ?? this.name,
    key: key ?? this.key,
    on: on ?? this.on,
    priority: priority ?? this.priority,
    newDevices: newDevices ?? this.newDevices,
    perHour: perHour != null ? perHour() : this.perHour,
    tokensPerDay: tokensPerDay != null ? tokensPerDay() : this.tokensPerDay,
    waiting: waiting != null ? waiting() : this.waiting,
    longestReply: longestReply != null ? longestReply() : this.longestReply,
    allowed: allowed ?? this.allowed,
  );

  Map<String, Object?> toJson() => {
    'id': id,
    'name': name,
    'key': key,
    'on': on,
    'priority': priority.name,
    'newDevices': newDevices.name,
    'perHour': ?perHour,
    'tokensPerDay': ?tokensPerDay,
    'waiting': ?waiting,
    'longestReply': ?longestReply,
    'allowed': allowed,
  };

  /// A saved key; null when it is not one.
  static ServeKey? fromJson(Object? json) {
    if (json is! Map) return null;
    final id = json['id'], name = json['name'], key = json['key'];
    if (id is! String || id.isEmpty || name is! String || key is! String || !validApiKey(key)) return null;
    int? limit(Object? v) => v is int && v > 0 ? v : null;
    return ServeKey(
      id: id,
      name: name,
      key: key,
      on: json['on'] != false,
      priority: KeyPriority.values.asNameMap()[json['priority']] ?? KeyPriority.normal,
      newDevices: NewDevices.values.asNameMap()[json['newDevices']] ?? NewDevices.allow,
      perHour: limit(json['perHour']),
      tokensPerDay: limit(json['tokensPerDay']),
      waiting: limit(json['waiting']),
      longestReply: limit(json['longestReply']),
      allowed: [
        for (final a in json['allowed'] is List ? json['allowed'] as List : const []) ?(a is String ? a : null),
      ],
    );
  }
}

/// Why a request is turned away: the HTTP status, the OpenAI-style error, and when to try again.
typedef Refusal = ({int status, String message, String type, String? code, Duration? retryAfter});

/// One address using one key, for the "Who's using it" list.
typedef CallerView = ({String address, String keyId, DateTime lastSeen, int requestsToday, bool running, int waiting});

/// A new device waiting for the host's answer.
typedef ApprovalView = ({String keyId, String address, DateTime since});

/// A request that uses the model: it waits for its turn ([turn] gives null) or is turned away ([turn] gives why).
class Ticket {
  Ticket._(this.keyId, this._secret, this.address);

  final String keyId, _secret, address;
  final _turn = Completer<Refusal?>();
  var _state = _TicketState.waiting;

  Future<Refusal?> get turn => _turn.future;

  void _end(Refusal? refusal) {
    _state = _TicketState.finished;
    if (!_turn.isCompleted) _turn.complete(refusal);
  }
}

enum _TicketState { waiting, running, finished }

class _Caller {
  _Caller(this.lastSeen);

  DateTime lastSeen;
  DateTime? day;
  int today = 0;
}

class _Approval {
  _Approval(this.since, this.timer);

  final DateTime since;
  final Timer timer;
  final decided = Completer<bool>();
}

/// Who may use the hosted model and in what order, for one front door or several in a row: the keys, the new
/// devices waiting for the host, the queue that lets one request at a time reach the model, each key's limits, and
/// the list of who is using it. [onChange] is called whenever the list or the waiting devices change.
class ServeGate {
  ServeGate({this.approvalWait = const Duration(minutes: 2), DateTime Function()? now, this.maxCallers = 200})
    : _now = now ?? DateTime.now;

  /// How long a request from a new device waits for the host's answer.
  final Duration approvalWait;

  /// The most rows the list keeps; the one seen longest ago goes first.
  final int maxCallers;

  final DateTime Function() _now;
  void Function()? onChange;

  var _keys = const <ServeKey>[];
  ServeKey? _keyById(String id) => _keys.where((k) => k.id == id).firstOrNull;

  /// When the host did not allow an address ("key id|address"), lately; and the addresses turned away without asking
  /// any more, with until when.
  final _refusals = <String, List<DateTime>>{};
  final _refused = <String, DateTime>{};

  /// A device the host did not allow [refusalsToBlock] times within [refusalsWithin] is blocked for [blockedFor]:
  /// turned away without asking, so the host is not asked about it over and over. The host sees it ([blocked]) and
  /// can [unblock] it.
  static const refusalsToBlock = 3, refusalsWithin = Duration(minutes: 10), blockedFor = Duration(hours: 1);
  final _approvals = <String, _Approval>{};
  final _callers = <String, _Caller>{}; // in the order last seen

  /// Requests waiting, per key in arrival order, and the keys with requests waiting in the order they get their turn.
  final _waiting = <String, Queue<Ticket>>{};
  final _turns = <String>[];
  Ticket? _running;

  /// Each key's requests in the last hour, and its tokens on one day.
  final _recent = <String, Queue<DateTime>>{};
  final _tokens = <String, ({DateTime day, int tokens})>{};

  List<ServeKey> get keys => _keys;

  /// The keys from now on: requests waiting with a key that was deleted, switched off or replaced are turned away,
  /// and devices waiting for the host are let in when their key no longer asks.
  void setKeys(List<ServeKey> keys) {
    _keys = List.unmodifiable(keys);
    for (final id in _waiting.keys.toList()) {
      final list = _waiting[id]!;
      for (final t in list.toList()) {
        final refusal = _keyRefusal(t);
        if (refusal == null) continue;
        list.remove(t);
        t._end(refusal);
      }
      if (list.isEmpty) {
        _waiting.remove(id);
        _turns.remove(id);
      }
    }
    for (final id in _approvals.keys.toList()) {
      final (keyId, address) = _split(id);
      final key = _keyById(keyId);
      if (key == null || !key.on) {
        _settle(id, false);
      } else if (!_mustAsk(key, address)) {
        _settle(id, true);
      }
    }
    _changed();
  }

  /// The key [sent] is, switched on or off; null when it is none. Compared in a time that does not depend on where
  /// the keys differ, so a key cannot be guessed sign by sign.
  ServeKey? keyFor(String sent) {
    ServeKey? found;
    for (final k in _keys) {
      if (_same(sent, k.key)) found ??= k;
    }
    return found;
  }

  /// [address] used [key] now (any request with the right key).
  void seen(String address, ServeKey key) {
    final id = '${key.id}|$address';
    final c = _callers.remove(id) ?? _Caller(_now());
    c.lastSeen = _now();
    _callers[id] = c;
    while (_callers.length > maxCallers) {
      _callers.remove(_callers.keys.first);
    }
    _changed();
  }

  /// Waits, when [key] asks about new devices and [address] is new to it, until the host allows it (null) or not, or
  /// [approvalWait] passes (a 403). Several requests from the same new address wait for the same answer. A key
  /// deleted, switched off or replaced meanwhile is said instead.
  Future<Refusal?> approve(ServeKey key, String address) async {
    if (_mustAsk(key, address)) {
      final id = '${key.id}|$address';
      var a = _approvals[id];
      if (a == null) {
        final until = _refused[id];
        if (until != null && _now().isBefore(until)) return blockedByHost;
        _refused.remove(id);
        a = _approvals[id] = _Approval(_now(), Timer(approvalWait, () => _settle(id, false)));
      }
      _changed();
      if (!await a.decided.future) return _validity(key.id, key.key) ?? notApproved;
    }
    return _validity(key.id, key.key);
  }

  static const Refusal blockedByHost = (
    status: 403,
    message: 'Blocked by the host. Try again later.',
    type: 'permission_error',
    code: 'blocked',
    retryAfter: null,
  );

  /// The devices blocked now, as "key id|address", with until when.
  Map<String, DateTime> get blocked {
    final now = _now();
    return {
      for (final MapEntry(key: id, value: until) in _refused.entries)
        if (now.isBefore(until)) id: until,
    };
  }

  /// The host lets a blocked device ask again.
  void unblock(String keyId, String address) {
    _refused.remove('$keyId|$address');
    _refusals.remove('$keyId|$address');
    _changed();
  }

  static const Refusal notApproved = (
    status: 403,
    message: 'Not approved by the host. Try again.',
    type: 'permission_error',
    code: 'not_approved',
    retryAfter: null,
  );

  void _settle(String id, bool allow) {
    final a = _approvals.remove(id);
    if (a == null) return;
    a.timer.cancel();
    a.decided.complete(allow);
    _changed();
  }

  /// The devices waiting for the host's answer, oldest first.
  List<ApprovalView> get approvals => [
    for (final MapEntry(key: id, value: a) in _approvals.entries)
      if (_split(id) case (final keyId, final address)) (keyId: keyId, address: address, since: a.since),
  ];

  /// The host's answer to a new device. Always allow is kept in the key itself (by the caller, through [setKeys]).
  void decide(String keyId, String address, ApprovalChoice choice) {
    final id = '$keyId|$address';
    if (choice == ApprovalChoice.refuse) {
      final now = _now();
      final lately = (_refusals[id] ??= [])
        ..removeWhere((t) => now.difference(t) >= refusalsWithin)
        ..add(now);
      if (lately.length >= refusalsToBlock) {
        _refusals.remove(id);
        _refused[id] = now.add(blockedFor);
      }
    } else {
      _refusals.remove(id);
    }
    _settle('$keyId|$address', choice != ApprovalChoice.refuse);
  }

  /// A request of [key] from [address] that uses the model: it waits its turn, or is turned away at once when the key
  /// is no longer valid or over one of its limits.
  Ticket enter(ServeKey key, String address) {
    final t = Ticket._(key.id, key.key, address);
    final refusal = _keyRefusal(t) ?? _limitRefusal(_keyById(key.id)!);
    if (refusal != null) {
      t._end(refusal);
      return t;
    }
    final now = _now();
    (_recent[key.id] ??= Queue()).add(now);
    final c = _callers['${key.id}|$address'];
    if (c != null) {
      final today = _day(now);
      if (c.day != today) {
        c.day = today;
        c.today = 0;
      }
      c.today++;
    }
    (_waiting[key.id] ??= Queue()).add(t);
    if (!_turns.contains(key.id)) _turns.add(key.id);
    _next();
    return t;
  }

  /// [t] is over: it ran and its reply used [tokens] (prompt and reply), or its caller left while it waited.
  void finish(Ticket t, [int tokens = 0]) {
    switch (t._state) {
      case _TicketState.finished:
        return;
      case _TicketState.waiting:
        final list = _waiting[t.keyId];
        list?.remove(t);
        if (list != null && list.isEmpty) {
          _waiting.remove(t.keyId);
          _turns.remove(t.keyId);
        }
        t._end(null);
      case _TicketState.running:
        t._end(null);
        _addTokens(t.keyId, tokens);
        if (identical(_running, t)) _running = null;
        _next();
    }
    _changed();
  }

  /// [keyId]'s prompt and reply tokens today.
  int tokensToday(String keyId) {
    final used = _tokens[keyId];
    return used != null && used.day == _day(_now()) ? used.tokens : 0;
  }

  /// Who is using the model, the one seen last first.
  List<CallerView> get callers {
    final today = _day(_now());
    final waiting = <String, int>{};
    for (final list in _waiting.values) {
      for (final t in list) {
        waiting.update('${t.keyId}|${t.address}', (n) => n + 1, ifAbsent: () => 1);
      }
    }
    final running = _running == null ? null : '${_running!.keyId}|${_running!.address}';
    return [
      for (final MapEntry(key: id, value: c) in _callers.entries.toList().reversed)
        if (_split(id) case (final keyId, final address))
          (
            address: address,
            keyId: keyId,
            lastSeen: c.lastSeen,
            requestsToday: c.day == today ? c.today : 0,
            running: running == id,
            waiting: waiting[id] ?? 0,
          ),
    ];
  }

  /// Hosting stopped: requests and devices still waiting are turned away, devices allowed once are forgotten and the
  /// list starts empty again. The day's limits keep counting.
  void endSession() {
    for (final list in _waiting.values) {
      for (final t in list) {
        t._end(_stopped);
      }
    }
    _waiting.clear();
    _turns.clear();
    _running?._end(null);
    _running = null;
    for (final id in _approvals.keys.toList()) {
      _settle(id, false);
    }
    _refusals.clear();
    _refused.clear();
    _callers.clear();
    _changed();
  }

  static const Refusal _stopped = (
    status: 503,
    message: 'Hosting stopped.',
    type: 'server_error',
    code: null,
    retryAfter: null,
  );

  /// Lets the next request reach the model when none is running: High before Normal before Low; inside a level the
  /// keys take turns; inside a key first come, first served.
  void _next() {
    while (_running == null && _turns.isNotEmpty) {
      var pick = _turns.first;
      var best = _priorityOf(pick);
      for (final id in _turns) {
        final p = _priorityOf(id);
        if (p.index < best.index) {
          best = p;
          pick = id;
        }
      }
      final list = _waiting[pick]!;
      final t = list.removeFirst();
      _turns.remove(pick);
      if (list.isEmpty) {
        _waiting.remove(pick);
      } else {
        _turns.add(pick);
      }
      final refusal = _keyRefusal(t) ?? _tokensRefusal(_keyById(t.keyId)!);
      if (refusal != null) {
        t._end(refusal);
        continue;
      }
      t._state = _TicketState.running;
      _running = t;
      t._turn.complete(null);
    }
    _changed();
  }

  KeyPriority _priorityOf(String keyId) => _keyById(keyId)?.priority ?? KeyPriority.low;

  /// Why [t]'s key no longer works: deleted, switched off or replaced by a new key.
  Refusal? _keyRefusal(Ticket t) => _validity(t.keyId, t._secret);

  Refusal? _validity(String keyId, String secret) {
    final key = _keyById(keyId);
    if (key == null || key.key != secret) return invalidKey;
    if (!key.on) return switchedOff;
    return null;
  }

  static const Refusal invalidKey = (
    status: 401,
    message: 'Invalid API key',
    type: 'invalid_request_error',
    code: null,
    retryAfter: null,
  );

  static const Refusal switchedOff = (
    status: 401,
    message: 'This key is switched off by the host.',
    type: 'invalid_request_error',
    code: null,
    retryAfter: null,
  );

  Refusal? _limitRefusal(ServeKey key) {
    final now = _now();
    final perHour = key.perHour;
    final recent = _recent[key.id];
    if (recent != null) {
      while (recent.isNotEmpty && now.difference(recent.first) >= const Duration(hours: 1)) {
        recent.removeFirst();
      }
    }
    if (perHour != null && recent != null && recent.length >= perHour) {
      // The request that has to drop out of the hour before another one fits.
      final frees = recent.elementAt(recent.length - perHour).add(const Duration(hours: 1));
      return _limit(
        'this key may send $perHour ${perHour == 1 ? 'request' : 'requests'} per hour.',
        frees.difference(now),
      );
    }
    final tokens = _tokensRefusal(key);
    if (tokens != null) return tokens;
    final waiting = key.waiting;
    if (waiting != null && (_waiting[key.id]?.length ?? 0) >= waiting) {
      return _limit(
        'this key may have $waiting ${waiting == 1 ? 'request' : 'requests'} waiting at once. Try again when one has '
        'started.',
        const Duration(seconds: 5),
        sayWhen: false,
      );
    }
    return null;
  }

  Refusal? _tokensRefusal(ServeKey key) {
    final limit = key.tokensPerDay;
    if (limit == null || tokensToday(key.id) < limit) return null;
    final now = _now();
    final midnight = DateTime(now.year, now.month, now.day + 1);
    return _limit('this key may use ${_count(limit)} tokens per day.', midnight.difference(now));
  }

  static Refusal _limit(String what, Duration wait, {bool sayWhen = true}) {
    final retry = wait < const Duration(seconds: 1) ? const Duration(seconds: 1) : wait;
    return (
      status: 429,
      message: 'Limit reached: $what${sayWhen ? ' Try again in ${_inWords(retry)}.' : ''}',
      type: 'rate_limit_error',
      code: 'rate_limit_exceeded',
      retryAfter: retry,
    );
  }

  void _addTokens(String keyId, int tokens) {
    final today = _day(_now());
    final used = _tokens[keyId];
    _tokens[keyId] = (day: today, tokens: (used != null && used.day == today ? used.tokens : 0) + tokens);
  }

  bool _mustAsk(ServeKey key, String address) => key.newDevices == NewDevices.ask && !key.allowed.contains(address);

  void _changed() => onChange?.call();

  static DateTime _day(DateTime t) => DateTime(t.year, t.month, t.day);

  static (String, String) _split(String id) {
    final i = id.indexOf('|');
    return (id.substring(0, i), id.substring(i + 1));
  }

  static bool _same(String sent, String key) {
    final a = utf8.encode(sent), b = utf8.encode(key);
    if (b.isEmpty) return false;
    var diff = a.length ^ b.length;
    for (var i = 0; i < a.length; i++) {
      diff |= a[i] ^ b[i % b.length];
    }
    return diff == 0;
  }
}

/// "45 seconds", "1 minute", "12 minutes", "3 hours".
String _inWords(Duration d) {
  final s = (d.inMilliseconds / 1000).ceil();
  if (s < 60) return '$s ${s == 1 ? 'second' : 'seconds'}';
  final m = (s / 60).ceil();
  if (m < 60) return '$m ${m == 1 ? 'minute' : 'minutes'}';
  final h = (m / 60).round();
  return '$h ${h == 1 ? 'hour' : 'hours'}';
}

/// 500000 as "500,000".
String _count(int n) => n.toString().replaceAllMapped(RegExp(r'\B(?=(\d{3})+$)'), (_) => ',');

/// The fields a request may ask its reply's length with (llama-server reads the first three as one; the Responses
/// API's is turned into them).
const _lengthFields = ['n_predict', 'max_completion_tokens', 'max_tokens', 'max_output_tokens'];

/// [body] with its reply length brought down to [cap] tokens where it asks for more, for none, or for no limit; with
/// no length asked on a path that writes a reply, [cap] is added. Null: unchanged (nothing to change, or not a JSON
/// object: the engine refuses that itself).
List<int>? capReply(List<int> body, int cap, String path) {
  final Object? json;
  try {
    json = jsonDecode(utf8.decode(body));
  } on FormatException {
    return null;
  }
  if (json is! Map<String, dynamic>) return null;
  var changed = false;
  var asked = false;
  for (final field in _lengthFields) {
    if (!json.containsKey(field)) continue;
    asked = true;
    final v = json[field];
    if (v is num && v == v.roundToDouble() && v >= 0 && v <= cap) continue;
    json[field] = cap;
    changed = true;
  }
  // The paths that write a reply (the engine's own names for them too, reachable on this PC).
  const writes = [
    '/v1/chat/completions',
    '/v1/completions',
    '/v1/messages',
    '/v1/responses',
    '/chat/completions',
    '/completions',
    '/completion',
    '/infill',
    '/responses',
  ];
  if (!asked && writes.contains(path)) {
    json[path.endsWith('/responses') ? 'max_output_tokens' : 'max_tokens'] = cap;
    changed = true;
  }
  return changed ? utf8.encode(jsonEncode(json)) : null;
}

/// [capReply] for a body of any size: a large one (a prompt with images) is read on another thread, so the app's
/// window does not stall meanwhile.
Future<List<int>?> capReplyOf(List<int> body, int cap, String path) async =>
    body.length < _readHere ? capReply(body, cap, path) : Isolate.run(() => capReply(body, cap, path));

const _readHere = 256 << 10;

/// Counts a reply's prompt and reply tokens from what the engine reports in it, without changing it: `timings` (or
/// `usage`) in a JSON reply, or in a streamed reply's events (the last one carries the totals). A request with several
/// prompts reports each one's on its own: they are added up. Where the engine reported nothing (the reply was cut
/// short, was too long to read, or is of a kind without a report), the count is estimated from the sizes: about four
/// bytes per token, so a key's daily limit cannot be got around by replies without a report.
class ReplyTokens {
  ReplyTokens(String? contentType, {this.promptBytes = 0})
    : _stream = contentType?.toLowerCase().startsWith('text/event-stream') ?? false;

  final bool _stream;

  /// The size of the request this is the reply to.
  final int promptBytes;

  /// A JSON reply is read up to this size; a streamed event line too.
  static const maxRead = 8 << 20;

  final _bytes = BytesBuilder(copy: false);
  var _tooLong = false;
  int _pieces = 0, _replyBytes = 0;

  /// Prompt and reply tokens reported so far, per prompt of the request (its `index`).
  final _reported = <int, ({int prompt, int reply})>{};

  void add(List<int> piece) {
    _replyBytes += piece.length;
    if (!_stream) {
      if (_bytes.length + piece.length > maxRead) {
        _tooLong = true;
        _bytes.clear();
      } else if (!_tooLong) {
        _bytes.add(piece);
      }
      return;
    }
    var start = 0;
    for (var i = 0; i < piece.length; i++) {
      if (piece[i] != 10) continue;
      _addLinePart(piece.sublist(start, i));
      _line();
      start = i + 1;
    }
    if (start < piece.length) _addLinePart(piece.sublist(start));
  }

  void _addLinePart(List<int> part) {
    if (_tooLong) return;
    if (_bytes.length + part.length > maxRead) {
      _tooLong = true;
      _bytes.clear();
    } else {
      _bytes.add(part);
    }
  }

  void _line() {
    final bytes = _bytes.takeBytes();
    final tooLong = _tooLong;
    _tooLong = false;
    if (tooLong) return;
    final line = utf8.decode(bytes, allowMalformed: true).trim();
    if (!line.startsWith('data:')) return;
    final data = line.substring(5).trim();
    if (data == '[DONE]') return;
    _pieces++;
    if (data.contains('"timings"') || data.contains('"usage"')) _read(data);
  }

  void _read(String text) {
    try {
      _take(jsonDecode(text));
    } on FormatException {
      // Not JSON: nothing reported in it.
    }
  }

  /// Per prompt the largest numbers reported win: they are its running totals.
  void _take(Object? json, [int? index]) {
    if (json is List) {
      // Several prompts answered in one reply, each with its own report.
      for (final (i, one) in json.indexed) {
        _take(one, i);
      }
      return;
    }
    if (json is! Map) return;
    int n(Object? v) => v is num ? v.toInt() : 0;
    final at =
        index ??
        switch (json) {
          {'index': final num i} => i.toInt(),
          {'choices': [{'index': final num i}, ...]} => i.toInt(),
          _ => 0,
        };
    void report(int prompt, int reply) {
      final had = _reported[at];
      _reported[at] = (prompt: max(had?.prompt ?? 0, prompt), reply: max(had?.reply ?? 0, reply));
    }

    final timings = json['timings'];
    if (timings is Map) report(n(timings['cache_n']) + n(timings['prompt_n']), n(timings['predicted_n']));
    for (final usage in [json['usage'], ?(json['response'] is Map ? json['response']['usage'] : null)]) {
      if (usage is! Map) continue;
      report(
        usage.containsKey('prompt_tokens')
            ? n(usage['prompt_tokens'])
            : n(usage['input_tokens']) + n(usage['cache_read_input_tokens']),
        usage.containsKey('completion_tokens') ? n(usage['completion_tokens']) : n(usage['output_tokens']),
      );
    }
    final message = json['message'];
    if (message is Map) _take(message, at);
  }

  /// Prompt and reply tokens, once the reply has ended (or was cut short).
  int get total {
    if (!_stream && !_tooLong && _bytes.isNotEmpty) _read(utf8.decode(_bytes.takeBytes(), allowMalformed: true));
    if (_reported.isNotEmpty) return _reported.values.fold(0, (sum, r) => sum + r.prompt + r.reply);
    // Nothing reported: a stream's reply pieces are about a token each, anything else goes by its size.
    return promptBytes ~/ 4 + (_stream ? _pieces : _replyBytes ~/ 4);
  }
}
