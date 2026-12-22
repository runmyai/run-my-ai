// The OS layer for the password store's key: the 256-bit
// store key lives in the system keyring under
// `org.runmyai.store` / `store-key-v1`. Linux talks to the Secret
// Service through libsecret's CLI (`secret-tool`, present on
// GNOME/KDE/Fedora-class desktops); the value travels on stdin/stdout
// only, never on a command line. Where no keyring answers, callers fall
// back to the master-password wrap (lib/state/secrets.dart).
// Windows/macOS are stubs for now: they report no keyring, so the
// fallback carries those platforms until their credential stores are
// wired (docs/other-machines.md, OS layer table).
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';

/// The store key's home in the system keyring.
abstract class KeyringStore {
  /// Looks the store key up. Exactly one outcome: [value] set when
  /// found; [error] set when the keyring could not answer (locked,
  /// D-Bus down — never read as "no key"); both null when the keyring
  /// answered and holds no key.
  Future<({String? value, String? error})> lookupStoreKey();

  /// Stores [value] (base64) as the store key, replacing any old one.
  /// Throws when no keyring answers.
  Future<void> storeStoreKey(String value);

  /// Removes the store key, if there is one.
  Future<void> clearStoreKey();
}

/// Linux: the Secret Service through `secret-tool`.
class LinuxKeyringStore implements KeyringStore {
  static const _attrs = ['org.runmyai.store', 'store-key-v1'];
  static const _label = 'Run My AI store key';

  @override
  Future<({String? value, String? error})> lookupStoreKey() async {
    try {
      final result = await Process.run('secret-tool', ['lookup', ..._attrs]);
      if (result.exitCode == 0) {
        final value = (result.stdout as String).trim();
        return value.isEmpty ? (value: null, error: null) : (value: value, error: null);
      }
      // Verified against a real gnome-keyring: a miss on an unlocked
      // keyring exits 1 with nothing on stderr; a locked collection
      // also fails silently on lookup, while D-Bus/connection failures
      // and locked stores say so on stderr. Silent therefore means
      // "not found (or locked)" — callers must not mint over an
      // existing store on this alone (secrets.dart guards that).
      final stderr = (result.stderr as String).trim();
      return stderr.isEmpty ? (value: null, error: null) : (value: null, error: stderr);
    } on ProcessException catch (e) {
      return (value: null, error: '$e');
    }
  }

  @override
  Future<void> storeStoreKey(String value) async {
    final process = await Process.start('secret-tool', ['store', '--label=$_label', ..._attrs]);
    process.stdin.write('$value\n');
    await process.stdin.close();
    final code = await process.exitCode;
    if (code != 0) {
      final stderr = (await process.stderr.transform(const SystemEncoding().decoder).join()).trim();
      throw StateError(stderr.isEmpty ? 'secret-tool store failed ($code)' : stderr);
    }
  }

  @override
  Future<void> clearStoreKey() async {
    try {
      await Process.run('secret-tool', ['clear', ..._attrs]);
    } on ProcessException {
      // Nothing to clear through a missing keyring.
    }
  }
}

/// No system keyring wired on this platform yet: every lookup misses and
/// every store refuses, so callers take the master-password fallback.
class UnavailableKeyringStore implements KeyringStore {
  @override
  Future<({String? value, String? error})> lookupStoreKey() async => (value: null, error: null);

  @override
  Future<void> storeStoreKey(String value) async => throw StateError('no system keyring on this platform');

  @override
  Future<void> clearStoreKey() async {}
}

/// The keyring for this platform (Linux: Secret Service; elsewhere the
/// master-password fallback until the OS layer grows there).
KeyringStore keyringStoreForPlatform() =>
    Platform.isLinux ? LinuxKeyringStore() : UnavailableKeyringStore();

final keyringStoreProvider = Provider<KeyringStore>((ref) => keyringStoreForPlatform());
