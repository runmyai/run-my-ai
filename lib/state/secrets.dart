// Passwords and keys (design 11): the encrypted store, exact
// (program, target) matching, and the password waits the harness
// reports. The store file and the master-password key file live in
// <data>/secrets/, which the harness deny-lists in every box (a folder
// prefix), so a command can never read them.
//
// Crypto: ChaCha20-Poly1305 (the pure-Dart `cryptography` package, no
// native library) over the entries JSON; the 256-bit store key sits in
// the system keyring (lib/system/keyring.dart), or wrapped by an
// Argon2id-derived key from the master password where no keyring
// answers (parallelism 1, memory 65536 KiB, 3 iterations, 32-byte key:
// about 0.4 s on this machine, measured in the tests; the parameters
// ride the key file so they can grow later).
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../harness/harness_chat_client.dart';
import '../harness/harness_process.dart' show HarnessPhase, HarnessState;
import '../system/chime.dart';
import '../system/keyring.dart';
import 'chat_settings.dart';
import 'chats.dart';
import 'jobs.dart';
import 'notifications.dart';
import 'providers.dart';

/// One (program, target) a saved entry fills.
class SecretUse {
  const SecretUse({required this.program, required this.target, this.autoUse = true});

  final String program;
  final String target;

  /// False after the program rejected this entry's value there (one try
  /// only): the entry is not auto-used for that target again until the
  /// user types a replacement and saves it over.
  final bool autoUse;

  SecretUse copyWith({bool? autoUse}) =>
      SecretUse(program: program, target: target, autoUse: autoUse ?? this.autoUse);

  Map<String, Object?> toJson() => {'program': program, 'target': target, 'autoUse': autoUse};

  factory SecretUse.fromJson(Map<String, Object?> json) => SecretUse(
    program: json['program'] as String? ?? '',
    target: json['target'] as String? ?? '',
    autoUse: json['autoUse'] != false,
  );
}

/// One saved password or key.
class SecretEntry {
  const SecretEntry({
    required this.id,
    required this.name,
    required this.kind,
    required this.uses,
    required this.createdAt,
    this.lastUsedAt,
    required this.value,
  });

  final String id;
  final String name;

  /// 'password' or 'key'.
  final String kind;
  final List<SecretUse> uses;
  final DateTime createdAt;
  final DateTime? lastUsedAt;
  final String value;

  SecretEntry copyWith({List<SecretUse>? uses, DateTime? lastUsedAt, String? value, String? name, String? kind}) => SecretEntry(
    id: id,
    name: name ?? this.name,
    kind: kind ?? this.kind,
    uses: uses ?? this.uses,
    createdAt: createdAt,
    lastUsedAt: lastUsedAt ?? this.lastUsedAt,
    value: value ?? this.value,
  );

  Map<String, Object?> toJson() => {
    'id': id,
    'name': name,
    'kind': kind,
    'uses': [for (final u in uses) u.toJson()],
    'createdAt': createdAt.toIso8601String(),
    'lastUsedAt': lastUsedAt?.toIso8601String(),
    'value': value,
  };

  factory SecretEntry.fromJson(Map<String, Object?> json) => SecretEntry(
    id: json['id'] as String? ?? '',
    name: json['name'] as String? ?? '',
    kind: json['kind'] as String? ?? 'password',
    uses: [
      for (final u in json['uses'] as List? ?? const [])
        if (u is Map) SecretUse.fromJson(u.cast<String, Object?>()),
    ],
    createdAt: DateTime.tryParse(json['createdAt'] as String? ?? '') ?? DateTime.fromMillisecondsSinceEpoch(0),
    lastUsedAt: DateTime.tryParse(json['lastUsedAt'] as String? ?? ''),
    value: json['value'] as String? ?? '',
  );
}

final _random = Random.secure();

List<int> _randomBytes(int n) => List.generate(n, (_) => _random.nextInt(256));

String _newId() => _randomBytes(16).map((b) => b.toRadixString(16).padLeft(2, '0')).join();

/// The encrypted store on disk (<data>/secrets/). Plaintext exists only
/// in memory after [unlock]; every mutation re-encrypts and rewrites
/// the file atomically (temp + rename, flushed first).
class SecretStore {
  SecretStore({
    required this.dir,
    required this.keyring,
    this.masterPassword,
    this.newMasterPassword,
  });

  /// The app data folder; the store lives in its `secrets/` subfolder.
  final Directory dir;
  final KeyringStore keyring;

  /// Asks for the master password (unlock), or null when it cannot be asked.
  final Future<String?> Function()? masterPassword;

  /// Asks to set a new master password (first save with no keyring), or
  /// null when it cannot be asked.
  final Future<String?> Function()? newMasterPassword;

  // Argon2id parameters for the master-password wrap (see file header).
  static const _kdfParallelism = 1;
  static const _kdfMemoryKiB = 65536;
  static const _kdfIterations = 3;
  static const _kdfHashLength = 32;

  List<int>? _key;
  List<SecretEntry> _entries = const [];

  /// The store file exists but did not decrypt: entries are unreadable
  /// and nothing may overwrite the file (it stays exactly as it is).
  var _loadFailed = false;

  /// Why the last key lookup failed (keyring locked/D-Bus error), if so.
  String? lookupError;

  /// Serializes store writes (concurrent saves never share a temp file).
  Future<void> _writeChain = Future.value();
  var _tmpCounter = 0;

  bool get unlocked => _key != null;
  bool get loadFailed => _loadFailed;
  bool get hasWrappedKey => _keyFile.existsSync();
  bool get hasStoreFile => _storeFile.existsSync();
  List<SecretEntry> get entries => List.unmodifiable(_entries);

  Directory get _secretsDir => Directory('${dir.path}/secrets');
  File get _storeFile => File('${_secretsDir.path}/secrets.enc.json');
  File get _keyFile => File('${_secretsDir.path}/secrets.key');

  Future<bool>? _unlocking;

  /// Unlocks with the keyring key only (never asks a master password):
  /// the interactive master dialog is the notifier's loop over
  /// [unlockWith]. False when the keyring holds no key, errors, or is
  /// locked; entries stay empty then and typed fills still work.
  Future<bool> unlock() {
    if (_unlocking != null) return _unlocking!;
    if (_key != null && !_loadFailed) return Future.value(true);
    // One unlock at a time: the app's skill-key push at start can race a
    // password wait; a second caller must not see `_key` set before the
    // entries finish loading.
    return _unlocking ??= _unlockFromKeyring().whenComplete(() => _unlocking = null);
  }

  Future<bool> _unlockFromKeyring() async {
    // A failed load is retried here (the keyring or the file may have
    // been fixed since): never latch a wrong key for the run's life.
    final key = await _keyringKey();
    if (key == null) return _key != null;
    _key = key;
    await _loadEntries();
    return true;
  }

  /// Unlocks with an already-typed master password (the dialog's retry
  /// loop): false on a wrong password, without asking again.
  Future<bool> unlockWith(String password) async {
    if (_key != null && !_loadFailed) return true;
    if (!_keyFile.existsSync()) {
      if (_key != null) {
        await _loadEntries();
        return true;
      }
      return false;
    }
    try {
      _key = await _unwrap(password);
    } catch (_) {
      if (_key != null) {
        await _loadEntries();
        return true;
      }
      return false;
    }
    await _loadEntries();
    return true;
  }

  Future<List<int>?> _keyringKey() async {
    try {
      final (value: stored, error: lookupErrorValue) = await keyring.lookupStoreKey();
      if (lookupErrorValue != null) {
        // Locked keyring / D-Bus failure: NOT "no key". Recorded so the
        // caller never mints a replacement over a hidden key.
        lookupError = lookupErrorValue;
        return null;
      }
      lookupError = null;
      if (stored == null) return null;
      final bytes = base64Decode(stored.trim());
      return bytes.length == 32 ? bytes : null;
    } catch (e) {
      lookupError = '$e';
      return null;
    }
  }

  Future<List<int>?> _existingKey() async {
    final fromKeyring = await _keyringKey();
    if (fromKeyring != null) return fromKeyring;
    if (_keyFile.existsSync()) {
      final password = await masterPassword?.call();
      if (password == null || password.isEmpty) return null;
      try {
        return await _unwrap(password);
      } catch (_) {
        return null;
      }
    }
    return null;
  }

  /// The key for saving. An existing key (keyring, else the wrapped
  /// master-password key) always wins. A FRESH key is minted only when
  /// no store file exists yet (the first save ever): while a store
  /// file exists, an unfindable key means locked/lost — refuse, never
  /// replace (that is how saved passwords were wiped after one
  /// keyring hiccup). Throws when locked out.
  Future<List<int>> _ensureKey() async {
    var pending = _unlocking;
    if (pending != null) await pending;
    if (_key != null) return _key!;
    final existing = await _existingKey();
    pending = _unlocking;
    if (pending != null) await pending;
    if (_key != null) return _key!;
    if (existing != null) {
      _key = existing;
      await _loadEntries();
      return existing;
    }
    if (_storeFile.existsSync() || _loadFailed) {
      throw StateError('the saved passwords could not be read; nothing was changed');
    }
    final fresh = _randomBytes(32);
    try {
      await keyring.storeStoreKey(base64Encode(fresh));
      _key = fresh;
      await _loadEntries();
      return fresh;
    } catch (_) {
      final password = await newMasterPassword?.call();
      if (password == null || password.isEmpty) throw StateError('no master password set');
      await _wrapAndWrite(password, fresh);
      _key = fresh;
      await _loadEntries();
      return fresh;
    }
  }

  /// Forgets everything (the "Forgot it?" path, after its confirm):
  /// deletes both files and the keyring item. The next save starts a
  /// fresh store (the only way a new key is minted over old data).
  Future<void> resetStore() async {
    await _writeChain;
    try {
      await keyring.clearStoreKey();
    } catch (_) {}
    _key = null;
    _entries = const [];
    _loadFailed = false;
    lookupError = null;
    if (_storeFile.existsSync()) _storeFile.deleteSync();
    if (_keyFile.existsSync()) _keyFile.deleteSync();
  }

  Future<void> _loadEntries() async {
    _entries = const [];
    _loadFailed = false;
    if (_key == null || !_storeFile.existsSync()) return;
    try {
      final blob = jsonDecode(await _storeFile.readAsString()) as Map<String, Object?>;
      final data = base64Decode(blob['data'] as String? ?? '');
      final plain = await _decrypt(data, _key!);
      final doc = jsonDecode(utf8.decode(plain)) as Map<String, Object?>;
      _entries = [
        for (final e in doc['entries'] as List? ?? const [])
          if (e is Map) SecretEntry.fromJson(e.cast<String, Object?>()),
      ];
    } catch (_) {
      // A store that does not decrypt: latch the failure. The file is
      // kept exactly as it is (_persist refuses below), so a later
      // unlock with the right key can still read it.
      _loadFailed = true;
      _entries = const [];
    }
  }

  /// Serialized, atomic rewrite of the store file. Refuses while the
  /// loaded store failed to decrypt (never overwrite unreadable data).
  Future<void> _persist() {
    final run = _writeChain.then((_) => _persistNow());
    _writeChain = run.catchError((Object _) {});
    return run;
  }

  Future<void> _persistNow() async {
    if (_loadFailed) throw StateError('the saved passwords could not be read; nothing was changed');
    final key = _key;
    if (key == null) return;
    final doc = {
      'version': 1,
      'entries': [for (final e in _entries) e.toJson()],
    };
    final data = await _encrypt(utf8.encode(jsonEncode(doc)), key);
    _secretsDir.createSync(recursive: true);
    final tmp = File('${_storeFile.path}.$pid.${_tmpCounter++}.tmp');
    await tmp.writeAsString(jsonEncode({'version': 1, 'data': base64Encode(data)}), flush: true);
    await tmp.rename(_storeFile.path);
  }

  /// _persist for the quiet mutators: a load-failed store refuses, and
  /// that refusal must not crash a fill/report path. On failure the
  /// in-memory entries roll back to [previous], so memory never claims
  /// a change the disk does not hold.
  Future<void> _persistQuiet(List<SecretEntry> previous, List<SecretEntry> mutated) async {
    try {
      await _persist();
    } catch (e) {
      // Roll back only if no later mutator superseded this change:
      // restoring unconditionally could clobber a change that persisted.
      if (identical(_entries, mutated)) _entries = previous;
      debugPrint('Run My AI: the password store was not written: $e');
    }
  }

  Future<List<int>> _encrypt(List<int> plain, List<int> key) async {
    final nonce = _randomBytes(12);
    final box = await Chacha20.poly1305Aead().encrypt(plain, secretKey: SecretKey(key), nonce: nonce);
    return [...box.nonce, ...box.cipherText, ...box.mac.bytes];
  }

  Future<List<int>> _decrypt(List<int> data, List<int> key) async {
    final nonce = data.sublist(0, 12);
    final mac = Mac(data.sublist(data.length - 16));
    final cipherText = data.sublist(12, data.length - 16);
    return Chacha20.poly1305Aead().decrypt(
      SecretBox(cipherText, nonce: nonce, mac: mac),
      secretKey: SecretKey(key),
    );
  }

  /// Argon2id on a worker isolate (tens of MB and hundreds of ms: never
  /// on the UI isolate).
  Future<List<int>> _deriveKey(String password, List<int> salt, Map<String, Object?> params) =>
      Isolate.run(() async {
        final derived = await Argon2id(
          parallelism: params['parallelism'] as int? ?? _kdfParallelism,
          memory: params['memory'] as int? ?? _kdfMemoryKiB,
          iterations: params['iterations'] as int? ?? _kdfIterations,
          hashLength: params['hashLength'] as int? ?? _kdfHashLength,
        ).deriveKey(secretKey: SecretKey(utf8.encode(password)), nonce: salt);
        return derived.extractBytes();
      });

  Future<void> _wrapAndWrite(String password, List<int> key) async {
    final salt = _randomBytes(16);
    final derived = await _deriveKey(password, salt, const {});
    final wrapped = await _encrypt(key, derived);
    _secretsDir.createSync(recursive: true);
    final tmp = File('${_keyFile.path}.$pid.${_tmpCounter++}.tmp');
    await tmp.writeAsString(
      jsonEncode({
        'version': 1,
        'salt': base64Encode(salt),
        'wrapped': base64Encode(wrapped),
        'params': {
          'parallelism': _kdfParallelism,
          'memory': _kdfMemoryKiB,
          'iterations': _kdfIterations,
          'hashLength': _kdfHashLength,
        },
      }),
      flush: true,
    );
    await tmp.rename(_keyFile.path);
  }

  Future<List<int>> _unwrap(String password) async {
    final doc = jsonDecode(await _keyFile.readAsString()) as Map<String, Object?>;
    final salt = base64Decode(doc['salt'] as String? ?? '');
    final wrapped = base64Decode(doc['wrapped'] as String? ?? '');
    final params = (doc['params'] as Map?)?.cast<String, Object?>() ?? const {};
    final derived = await _deriveKey(password, salt, params);
    final key = await _decrypt(wrapped, derived);
    if (key.length != 32) throw StateError('bad wrapped key');
    return key;
  }

  /// The entry saved under exactly [name] (a `$NAME` fill or a job-tool
  /// secret write resolves by name), if any.
  SecretEntry? findByName(String name) {
    for (final e in _entries) {
      if (e.name == name) return e;
    }
    return null;
  }

  /// Records that [entryId] was accepted for (program, target) (a hidden
  /// pick the model chose): the use joins the entry, auto-used there.
  Future<void> addUse(String entryId, String program, String target) async {
    if (_key == null || program.isEmpty) return;
    var changed = false;
    final next = <SecretEntry>[];
    for (final e in _entries) {
      if (e.id != entryId) {
        next.add(e);
        continue;
      }
      if (e.uses.any((u) => u.program == program && u.target == target)) {
        next.add(
          e.copyWith(
            uses: [
              for (final u in e.uses)
                u.program == program && u.target == target && !u.autoUse ? u.copyWith(autoUse: true) : u,
            ],
            lastUsedAt: DateTime.now(),
          ),
        );
        changed = true;
      } else {
        next.add(e.copyWith(uses: [...e.uses, SecretUse(program: program, target: target)], lastUsedAt: DateTime.now()));
        changed = true;
      }
    }
    if (!changed) return;
    final previous = _entries;
    _entries = next;
    await _persistQuiet(previous, next);
  }

  /// Saves a named secret with no (program, target) use (the save pop-up):
  /// it is listed in Settings and `$NAME`-resolvable, never auto-filled.
  Future<SecretEntry> saveNamedEntry({required String name, required String kind, required String value}) async {
    await _ensureKey();
    final previous = _entries;
    var mutated = previous;
    try {
      // Saving a name the store already holds replaces its value (one
      // entry per name, so `$NAME` resolution stays unambiguous).
      final existingIndex = _entries.indexWhere((e) => e.name == name);
      if (existingIndex >= 0) {
        final updated = _entries[existingIndex].copyWith(value: value, kind: kind);
        _entries = [..._entries]..[existingIndex] = updated;
        mutated = _entries;
        await _persist();
        return updated;
      }
      final entry = SecretEntry(
        id: _newId(),
        name: name,
        kind: kind,
        uses: const [],
        createdAt: DateTime.now(),
        value: value,
      );
      _entries = [..._entries, entry];
      mutated = _entries;
      await _persist();
      return entry;
    } catch (_) {
      if (identical(_entries, mutated)) _entries = previous;
      rethrow;
    }
  }

  /// The entry an exact (program, target) auto-use matches, if any.
  SecretEntry? findExact(String program, String target) {
    for (final e in _entries) {
      if (e.uses.any((u) => u.program == program && u.target == target && u.autoUse)) return e;
    }
    return null;
  }

  /// Saves [value] under [name] for (program, target): an exact-match
  /// entry (any use state) is replaced and re-enabled, else a new entry
  /// is created with this first use.
  Future<SecretEntry> saveEntry({
    required String name,
    required String kind,
    required String program,
    required String target,
    required String value,
  }) async {
    await _ensureKey();
    final previous = _entries;
    var mutated = previous;
    try {
      final now = DateTime.now();
      if (program.isNotEmpty) {
        for (var i = 0; i < _entries.length; i++) {
          final e = _entries[i];
          final useIndex = e.uses.indexWhere((u) => u.program == program && u.target == target);
          if (useIndex < 0) continue;
          final uses = List<SecretUse>.of(e.uses)..[useIndex] = e.uses[useIndex].copyWith(autoUse: true);
          final replaced = e.copyWith(uses: uses, value: value, lastUsedAt: now);
          _entries = [..._entries]..[i] = replaced;
          mutated = _entries;
          await _persist();
          return replaced;
        }
      }
      final entry = SecretEntry(
        id: _newId(),
        name: name,
        kind: kind,
        // A command-less wait (empty program) carries no use: it would
        // otherwise collide with every later command-less wait.
        uses: program.isEmpty ? const [] : [SecretUse(program: program, target: target)],
        createdAt: now,
        lastUsedAt: now,
        value: value,
      );
      _entries = [..._entries, entry];
      mutated = _entries;
      await _persist();
      return entry;
    } catch (_) {
      if (identical(_entries, mutated)) _entries = previous;
      rethrow;
    }
  }

  /// The program rejected [entryId]'s value at (program, target): stop
  /// auto-using it there.
  Future<void> markRejected(String entryId, String program, String target) async {
    if (_key == null) return;
    var changed = false;
    final next = <SecretEntry>[];
    for (final e in _entries) {
      if (e.id != entryId) {
        next.add(e);
        continue;
      }
      next.add(
        e.copyWith(
          uses: [
            for (final u in e.uses)
              if (u.program == program && u.target == target && u.autoUse) ...[
                u.copyWith(autoUse: false),
              ] else
                u,
          ],
        ),
      );
      if (e.uses.any((u) => u.program == program && u.target == target && u.autoUse)) changed = true;
    }
    final previous = _entries;
    _entries = next;
    if (changed) await _persistQuiet(previous, next);
  }

  Future<void> touchUsed(String entryId) async {
    if (_key == null) return;
    final previous = _entries;
    _entries = [for (final e in _entries) if (e.id == entryId) e.copyWith(lastUsedAt: DateTime.now()) else e];
    await _persistQuiet(previous, _entries);
  }

  Future<void> removeEntry(String id) async {
    final previous = _entries;
    _entries = [for (final e in _entries) if (e.id != id) e];
    await _persistQuiet(previous, _entries);
  }
}

/// Which saved entry a password prompt is for: the program is the
/// command's argv[0] basename (sudo/pkexec/doas normalize to `admin`
/// with the user as target); the target comes from the prompt tail
/// (an ssh key path, a git URL's host), else empty.
({String program, String target}) deriveProgramTarget({
  required String command,
  required String promptTail,
  required String userName,
}) {
  final first = command.trim().split(RegExp(r'\s+')).first.replaceAll('"', '').replaceAll("'", '');
  final base = first.split('/').last;
  final tail = promptTail.trim();
  final tailLower = tail.toLowerCase();
  String? forUser() => RegExp(r'password for ([^\s:]+)').firstMatch(tailLower)?[1];
  if (base == 'sudo' || base == 'doas' || base == 'pkexec') {
    return (program: 'admin', target: forUser() ?? userName);
  }
  final sshKey = RegExp(r"passphrase for key '?([^':]+)'?").firstMatch(tail);
  if (sshKey != null) return (program: base, target: sshKey.group(1)!.trim());
  final gitHost = RegExp(r"password for 'https?://([^'/:\s]+)").firstMatch(tailLower);
  if (gitHost != null) return (program: base, target: gitHost.group(1)!);
  final atHost = RegExp(r'password for [^\s@]+@([^\s:,]+)').firstMatch(tailLower);
  if (atHost != null) return (program: base, target: atHost.group(1)!);
  if (tailLower.contains('[sudo]')) return (program: 'admin', target: forUser() ?? userName);
  return (program: base, target: '');
}

/// The app-made name for a new entry (one shape for admin and ssh keys and
/// the rest).
String entryNameFor(String program, String target) {
  if (program.isEmpty) return 'Password';
  if (program == 'admin') return 'Admin password for this PC (user $target)';
  if (program == 'ssh' && target.isNotEmpty && target.contains('/')) return 'Passphrase of ssh key $target';
  if (target.isEmpty) return '$program password';
  if (!target.contains('/') && target.contains('.')) return 'Password for $target';
  return '$program password for $target';
}

/// Whether [tail] is the same prompt we already filled for: equal
/// text, the same last line (a rejection prints its line, then asks
/// again), or the new text starting with the old (the denial rides on
/// the prompt line). A different prompt is a new prompt, and the
/// earlier fill stands accepted.
bool _isSamePrompt(String filledTail, String tail) {
  final filled = filledTail.trim();
  final next = tail.trim();
  if (filled == next) return true;
  if (filled.isEmpty || next.isEmpty) return false;
  if (next.startsWith(filled)) return true;
  String lastLine(String text) => text.split('\n').lastWhere((l) => l.trim().isNotEmpty, orElse: () => '').trim();
  return lastLine(filled) == lastLine(next);
}

/// Whether the prompt tail looks like a password (tick shown) rather
/// than a one-time code (no tick).
bool promptShowsSaveTick(String promptTail) =>
    RegExp(r'password|passphrase|admin|sudo', caseSensitive: false).hasMatch(promptTail);

/// One password wait: what the box is for.
class PasswordAsk {
  const PasswordAsk({
    required this.jobId,
    this.chatId,
    required this.program,
    required this.target,
    required this.promptTail,
    this.wrongMessage,
  });

  final String jobId;
  final String? chatId;
  final String program;
  final String target;
  final String promptTail;

  /// The program's own text after a rejected fill (the second wait).
  final String? wrongMessage;

  bool get showTick => promptShowsSaveTick(promptTail);
}

class SecretsState {
  const SecretsState({
    this.entries = const [],
    this.asksByJob = const {},
    this.unlocked = false,
    this.loadFailed = false,
  });

  final List<SecretEntry> entries;
  final Map<String, PasswordAsk> asksByJob;

  final bool unlocked;

  /// The store file exists but did not decrypt (kept, never overwritten).
  final bool loadFailed;

  PasswordAsk? askForChat(String chatId) {
    for (final ask in asksByJob.values) {
      if (ask.chatId == chatId) return ask;
    }
    return null;
  }

  SecretsState copyWith({
    List<SecretEntry>? entries,
    Map<String, PasswordAsk>? asksByJob,
    bool? unlocked,
    bool? loadFailed,
  }) => SecretsState(
    entries: entries ?? this.entries,
    asksByJob: asksByJob ?? this.asksByJob,
    unlocked: unlocked ?? this.unlocked,
    loadFailed: loadFailed ?? this.loadFailed,
  );
}

class _Fill {
  const _Fill({this.entryId, required this.program, required this.target, required this.tail});
  final String? entryId;
  final String program;
  final String target;

  /// The prompt tail this fill answered (a second wait with the same
  /// tail is the program rejecting it; a different tail is a new prompt).
  final String tail;
}

/// A ticked typed value waiting for the program's acceptance before it
/// may be saved (a typo must never overwrite a correct saved password).
class _PendingSave {
  const _PendingSave({required this.name, required this.program, required this.target, required this.value});
  final String name;
  final String program;
  final String target;
  final String value;
}

/// The master-password dialog's answer: the typed password, or the
/// forgot-it reset path, or null (cancelled) at the call site.
typedef MasterPromptResult = ({String? password, bool forgot});

/// The password waits and the store, driven by the harness's
/// `job_password_wait` events: match first (Full access fills at once;
/// the Ask modes offer the saved-match card), else the box. A second
/// wait for a job we filled is a rejection: that entry+target stops
/// auto-using until the user saves a replacement over it.
class SecretsNotifier extends Notifier<SecretsState> {
  SecretStore? _store;
  HarnessChatClient? _client;
  StreamSubscription<Map<String, Object?>>? _sub;
  StreamSubscription<HarnessState>? _stateSub;
  List<String>? _lastPushedKeys;
  final _fills = <String, _Fill>{};

  /// Ticked typed values waiting for proof the program accepted them
  /// (a different next prompt, or a clean job end) before they may
  /// overwrite the store. Echo restore alone is not proof: the program
  /// restores echo before it verifies the credential.
  final _pendingSaves = <String, _PendingSave>{};

  /// Job commands as started (the jobs list refresh can drop them).
  final _commands = <String, String>{};

  /// Shows the master-password dialog (setting: a new one is being set;
  /// wrong: the last try was refused, show the wrong-password line).
  /// The chat page wires this to the dialog; null: cannot be asked.
  Future<MasterPromptResult?> Function(bool setting, bool wrong)? masterPrompt;

  /// Shows the save-secret pop-up (the model offered a name; the user
  /// types or toggles to their last message). The chat page wires this
  /// to the dialog; null (or a null answer): not saved.
  Future<({String name, String value})?> Function(String description)? saveSecretPrompt;

  /// Jobs waiting on the model's hidden pick, by job id: what the pick
  /// was for, so its answer can fill (or fall back to the empty box).
  final _pendingPicks = <String, ({String program, String target, String tail, String? chatId})>{};

  SecretStore get _secretStore {
    var store = _store;
    if (store == null) {
      late SecretStore created;
      created = SecretStore(
        dir: ref.read(storageProvider).dir,
        keyring: ref.read(keyringStoreProvider),
        masterPassword: () async {
          final result = await masterPrompt?.call(false, false);
          if (result?.forgot == true) {
            await created.resetStore();
            ref.invalidate(secretsStoreFileExistsProvider);
          }
          return result?.password;
        },
        newMasterPassword: () async => (await masterPrompt?.call(true, false))?.password,
      );
      store = created;
      _store = store;
    }
    return store;
  }

  @override
  SecretsState build() {
    final client = ref.read(harnessChatClientProvider);
    _client = client;
    if (client != null) {
      _sub = client.events.listen((msg) {
        if (msg['type'] == 'job_started' && msg['jobId'] is String && msg['command'] is String) {
          _commands[msg['jobId'] as String] = msg['command'] as String;
        }
        if (msg['type'] == 'job_password_wait') unawaited(_onPasswordWait(msg));
        if (msg['type'] == 'secret_pick_done' && msg['jobId'] is String) {
          unawaited(_onSecretPickDone(msg));
        }
        if (msg['type'] == 'secret_fill_request' && msg['id'] is String && msg['name'] is String) {
          unawaited(_answerSecretFill(msg['id'] as String, msg['name'] as String));
        }
        if (msg['type'] == 'secret_save_request' && msg['id'] is String && msg['description'] is String) {
          unawaited(_answerSecretSave(msg['id'] as String, msg['description'] as String));
        }
        if (msg['type'] == 'job_finished' && msg['jobId'] is String) {
          unawaited(_onJobEnd(msg['jobId'] as String, commitSave: msg['exitCode'] == 0));
        }
        if (msg['type'] == 'job_stopped' && msg['jobId'] is String) {
          unawaited(_onJobEnd(msg['jobId'] as String, commitSave: false));
        }
      });
      _stateSub = client.harnessStates.listen((s) {
        if (s.phase == HarnessPhase.running) {
          _lastPushedKeys = null;
          unawaited(_pushSkillKeys());
        }
      });
      unawaited(Future<void>.microtask(_pushSkillKeys));
      ref.onDispose(() {
        _sub?.cancel();
        _stateSub?.cancel();
      });
    }
    return const SecretsState();
  }

  /// Pushes the names of saved keys (kind `key`, never passwords) to the
  /// harness so it puts them into every model command's environment. Values
  /// still travel only on `secret_fill_request`.
  Future<void> _pushSkillKeys() async {
    final client = _client;
    if (client == null) return;
    var store = _store;
    if (store == null || !store.unlocked) {
      try {
        store = _secretStore;
        if (store.hasStoreFile) {
          final ok = await store.unlock();
          if (ok) _syncStoreState(pushKeys: false);
        }
      } catch (_) {
        return;
      }
    }
    final keys = [
      for (final e in store.entries)
        if (e.kind == 'key') e.name,
    ]..sort();
    if (_lastPushedKeys != null && listEquals(_lastPushedKeys, keys)) return;
    try {
      await client.setSkillKeys(keys);
      _lastPushedKeys = keys;
    } catch (_) {
      // The harness is not running; the next start pushes again.
    }
  }

  /// Saves a skill key (kind `key`) from the Add key flow and pushes the
  /// saved key names to the harness.
  Future<void> saveSkillKey({required String name, required String value}) async {
    final clean = name.trim();
    if (clean.isEmpty || value.isEmpty) throw StateError('A key needs a name and a value.');
    await _secretStore.saveNamedEntry(name: clean, kind: 'key', value: value);
    ref.invalidate(secretsStoreFileExistsProvider);
    _syncStoreState();
    await _pushSkillKeys();
  }

  String get _userName => Platform.environment[Platform.isWindows ? 'USERNAME' : 'USER'] ?? Platform.environment['LOGNAME'] ?? '';

  String? _chatForJob(String jobId) {
    // Only a proven session→chat mapping attributes an ask: the job row's
    // own session, or the client's session when the chat settings state
    // has noted it (a refresh row can briefly carry no session while the
    // harness is on this chat). Guessing (the open chat) would put the
    // box in the wrong chat. Unattributed asks belong to no chat: they
    // show in the jobs panel.
    try {
      final candidates = <String?>[
        ref.read(jobsProvider).jobs[jobId]?.sessionId,
        _client?.sessionId,
      ];
      final notedAll = ref.read(chatSettingsProvider).chatBySession;
      for (final sessionId in candidates) {
        if (sessionId == null || sessionId.isEmpty) continue;
        final noted = notedAll[sessionId];
        if (noted != null) return noted;
        if (ref.read(chatsProvider).byId(sessionId) != null) return sessionId;
      }
      return null;
    } catch (_) {
      // The jobs/chats state is not up in this context.
      return null;
    }
  }

  Future<void> _onPasswordWait(Map<String, Object?> msg) async {
    final jobId = msg['jobId'] as String?;
    if (jobId == null || jobId.isEmpty || state.asksByJob.containsKey(jobId)) return;
    final tail = msg['promptTail'] as String? ?? '';
    final chatId = _chatForJob(jobId);
    var command = _commands[jobId] ?? '';
    if (command.isEmpty) {
      try {
        command = ref.read(jobsProvider).jobs[jobId]?.command ?? '';
      } catch (_) {}
    }
    final derived = deriveProgramTarget(command: command, promptTail: tail, userName: _userName);

    final store = _secretStore;
    await _unlockInteractive();

    // A second wait for a job we filled: with the SAME prompt tail it is
    // the program rejecting that fill (discard its pending save, stop
    // auto-using its entry there); with a different tail it is a new
    // prompt, and the earlier fill stands accepted.
    String? wrong;
    final fill = _fills.remove(jobId);
    final hadFill = fill != null;
    if (fill != null) {
      // The same prompt counts as a rejection only for the same
      // (program, target) we filled: a bare "Password:" line for a
      // different target is a new prompt, and the rejection is booked
      // against the fill's own pair, never the new prompt's.
      final samePrompt =
          _isSamePrompt(fill.tail, tail) && fill.program == derived.program && fill.target == derived.target;
      if (samePrompt) {
        wrong = tail;
        _pendingSaves.remove(jobId);
        if (fill.entryId != null) await store.markRejected(fill.entryId!, fill.program, fill.target);
        _syncStoreState();
      } else {
        await _commitPendingSave(jobId);
      }
    }

    final entry = store.findExact(derived.program, derived.target);
    // A saved password for this program and place is used at once (the user saved it to have it used).
    if (entry != null && wrong == null) {
      await _fill(jobId, entry.value, entryId: entry.id, program: derived.program, target: derived.target, chatId: chatId, tail: tail);
      await store.touchUsed(entry.id);
      _syncStoreState();
      return;
    }

    // No exact match but saved entries exist: the model picks hiddenly
    // (names and uses only); its answer fills, or none falls back here.
    // Only at a job's first prompt: a continuation prompt (a rejection,
    // or a new prompt after our fill) follows the box flows above.
    if (entry == null && wrong == null && !hadFill && store.entries.isNotEmpty && _client != null) {
      _pendingPicks[jobId] = (program: derived.program, target: derived.target, tail: tail, chatId: chatId);
      try {
        await _client!.secretPick(
          jobId: jobId,
          promptTail: tail,
          commandLabel: command,
          entries: [
            for (final e in store.entries)
              (
                id: e.id,
                name: e.name,
                uses: [for (final u in e.uses) (program: u.program, target: u.target)],
              ),
          ],
        );
        return;
      } catch (e) {
        debugPrint('Run My AI: the secret pick was not sent: $e');
        _pendingPicks.remove(jobId);
      }
    }

    final ask = PasswordAsk(
      jobId: jobId,
      chatId: chatId,
      program: derived.program,
      target: derived.target,
      promptTail: tail,
      wrongMessage: wrong,
    );
    state = state.copyWith(asksByJob: {...state.asksByJob, jobId: ask});
    _needsYou(ask);
  }

  /// The model's pick answered: fill the chosen entry (and record the
  /// new use), or show the empty box when it chose none.
  Future<void> _onSecretPickDone(Map<String, Object?> msg) async {
    final jobId = msg['jobId'] as String;
    final pending = _pendingPicks.remove(jobId);
    if (pending == null) return;
    final entryId = msg['entryId'] as String?;
    final store = _secretStore;
    if (entryId != null) {
      final entry = store.entries.where((e) => e.id == entryId).firstOrNull;
      if (entry != null) {
        await _fill(
          jobId,
          entry.value,
          entryId: entry.id,
          program: pending.program,
          target: pending.target,
          chatId: pending.chatId,
          tail: pending.tail,
        );
        await store.addUse(entry.id, pending.program, pending.target);
        await store.touchUsed(entry.id);
        _syncStoreState();
        return;
      }
    }
    final ask = PasswordAsk(
      jobId: jobId,
      chatId: pending.chatId,
      program: pending.program,
      target: pending.target,
      promptTail: pending.tail,
    );
    state = state.copyWith(asksByJob: {...state.asksByJob, jobId: ask});
    _needsYou(ask);
  }

  /// When the user last closed the master-password dialog a `$NAME` had opened.
  DateTime? _fillDeclined;

  /// A `$NAME` fill or job-tool secret write asks for a saved value by
  /// name; the answer stays in memory only (null: no such name).
  Future<void> _answerSecretFill(String id, String name) async {
    final store = _secretStore, declined = _fillDeclined;
    // The master password is not asked for a variable the PC sets itself ($HOME), nor again soon after a Cancel.
    if (Platform.environment.containsKey(name) ||
        (declined != null && DateTime.now().difference(declined) < const Duration(minutes: 10))) {
      await store.unlock();
    } else {
      _fillDeclined = !await _unlockInteractive() && store.hasWrappedKey ? DateTime.now() : null;
    }
    final value = _secretStore.findByName(name)?.value;
    _client?.respondSecretFill(id, value);
  }

  /// The save-secret pop-up answered: save through the pop-up only, or
  /// tell the harness the user declined.
  Future<void> _answerSecretSave(String id, String description) async {
    final result = await saveSecretPrompt?.call(description);
    if (result == null || result.name.trim().isEmpty || result.value.isEmpty) {
      _client?.respondSecretSave(id, saved: false);
      return;
    }
    try {
      final envName = RegExp(r'^[A-Z][A-Z0-9_]{2,}$');
      final kind = envName.hasMatch(result.name.trim()) || envName.hasMatch(description.trim()) ? 'key' : 'password';
      await _secretStore.saveNamedEntry(name: result.name.trim(), kind: kind, value: result.value);
      ref.invalidate(secretsStoreFileExistsProvider);
      _syncStoreState();
      _client?.respondSecretSave(id, saved: true, name: result.name.trim());
    } catch (e) {
      debugPrint('Run My AI: the offered password was not saved: $e');
      _client?.respondSecretSave(id, saved: false);
    }
  }

  void _needsYou(PasswordAsk ask) {
    final chatId = ask.chatId;
    if (chatId == null) return;
    ref.read(chimeProvider).needsYou();
    ref
        .read(notificationsProvider.notifier)
        .needsYou(chatId, NeedsYouKind.password);
  }

  Future<void> _fill(String jobId, String value, {String? entryId, required String program, required String target, String? chatId, String tail = ''}) async {
    _fills[jobId] = _Fill(entryId: entryId, program: program, target: target, tail: tail);
    state = state.copyWith(
      asksByJob: {for (final e in state.asksByJob.entries) if (e.key != jobId) e.key: e.value},
    );
    // (a saved entry is named to the harness, which tells the model which one was used; never the value)
    final savedName = entryId == null ? null : _secretStore.entries.where((e) => e.id == entryId).firstOrNull?.name;
    try {
      await _client?.passwordInput(jobId, value, savedName: savedName);
    } catch (e) {
      debugPrint('Run My AI: the password was not sent to the job: $e');
    }
  }

  /// The box's Continue: fills, and with the tick registers a pending
  /// save — saved only once the program accepts (echo restore without
  /// a second prompt, or a clean job end), so a typo never overwrites
  /// a correct saved password.
  Future<void> continueTyped(String jobId, String value, {required bool save}) async {
    final ask = state.asksByJob[jobId];
    if (ask == null) return;
    if (save && ask.showTick) {
      _pendingSaves[jobId] = _PendingSave(
        name: entryNameFor(ask.program, ask.target),
        program: ask.program,
        target: ask.target,
        value: value,
      );
    }
    await _fill(jobId, value, program: ask.program, target: ask.target, chatId: ask.chatId, tail: ask.promptTail);
  }

  /// Commits a ticked typed value the program accepted.
  Future<void> _commitPendingSave(String jobId) async {
    final pending = _pendingSaves.remove(jobId);
    if (pending == null) return;
    try {
      await _secretStore.saveEntry(
        name: pending.name,
        kind: 'password',
        program: pending.program,
        target: pending.target,
        value: pending.value,
      );
      _syncStoreState();
    } catch (e) {
      debugPrint('Run My AI: the password was not saved: $e');
    }
  }

  /// A job ended or was stopped: commit a pending save only on a clean
  /// finish, drop its ask, and clear every per-job record.
  Future<void> _onJobEnd(String jobId, {required bool commitSave}) async {
    if (commitSave) {
      await _commitPendingSave(jobId);
    } else {
      _pendingSaves.remove(jobId);
    }
    _fills.remove(jobId);
    _pendingPicks.remove(jobId);
    _commands.remove(jobId);
    if (state.asksByJob.containsKey(jobId)) {
      state = state.copyWith(
        asksByJob: {for (final e in state.asksByJob.entries) if (e.key != jobId) e.key: e.value},
      );
    }
  }

  /// The box's Cancel: the command ends, the model is told (harness side).
  Future<void> cancelAsk(String jobId) async {
    _fills.remove(jobId);
    _pendingPicks.remove(jobId);
    _pendingSaves.remove(jobId);
    state = state.copyWith(
      asksByJob: {for (final e in state.asksByJob.entries) if (e.key != jobId) e.key: e.value},
    );
    try {
      await _client?.passwordCancel(jobId);
    } catch (e) {
      debugPrint('Run My AI: the cancel was not sent: $e');
    }
  }

  /// Unlocks interactively: keyring first, then the master-password
  /// dialog (a wrong try re-asks with the wrong-password line until it
  /// unlocks or the user cancels). Returns whether the store is open.
  void _syncStoreState({bool pushKeys = true}) {
    final store = _secretStore;
    // A store file that could not be unlocked (keyring locked or
    // erroring, master cancelled) reads as failed: the file is kept
    // as it is, and Settings says so instead of hiding the section.
    final unreadable = store.loadFailed || (store.hasStoreFile && !store.unlocked);
    state = state.copyWith(entries: store.entries, unlocked: store.unlocked, loadFailed: unreadable);
    if (pushKeys) unawaited(_pushSkillKeys());
  }

  Future<bool> _unlockInteractive() async {
    final store = _secretStore;
    if (await store.unlock()) {
      _syncStoreState();
      return true;
    }
    _syncStoreState();
    // No wrapped key: nothing to unlock with a master password (fresh
    // store, or the keyring is locked/erroring) — never prompt for one.
    if (!store.hasWrappedKey) return false;
    var wrong = false;
    while (true) {
      final prompt = masterPrompt;
      if (prompt == null) return false;
      final result = await prompt(false, wrong);
      if (result == null) return false;
      if (result.forgot) {
        await store.resetStore();
        ref.invalidate(secretsStoreFileExistsProvider);
        _syncStoreState();
        return false;
      }
      final password = result.password;
      if (password == null || password.isEmpty) return false;
      if (await store.unlockWith(password)) {
        _syncStoreState();
        return true;
      }
      wrong = true;
    }
  }

  /// Settings opens the list: unlock (asking the master password if
  /// that is the fallback) and refresh.
  Future<void> ensureUnlocked() async {
    await _unlockInteractive();
  }

  Future<void> removeEntry(String id) async {
    try {
      await _secretStore.removeEntry(id);
    } catch (e) {
      debugPrint('Run My AI: the password was not removed: $e');
    }
    _syncStoreState();
  }
}

/// The saved passwords and keys and the waiting password asks.
/// ("Password entered" in the chat is a chat-file entry the harness
/// appends on a fill; the reader shows it — nothing to track here.)
final secretsProvider = NotifierProvider<SecretsNotifier, SecretsState>(SecretsNotifier.new);

/// Whether a password store file exists (cached; invalidated when the
/// store is reset). Lets Settings show its Passwords section once
/// something is saved without unlocking on the way in.
final secretsStoreFileExistsProvider = Provider<bool>((ref) {
  final dir = ref.read(storageProvider).dir;
  return File('${dir.path}/secrets/secrets.enc.json').existsSync();
});
