import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:path/path.dart' as p;

/// AES-256-GCM encrypted key-value vault for Linux and Windows desktops.
///
/// Stores the full secret payloads inside `<supportDir>/secrets.vault.json` so
/// Windows Credential Manager's 2560-byte `CRED_MAX_CREDENTIAL_BLOB_SIZE` limit
/// is never hit (only a 44-char base64 32-byte master key is stored in the OS
/// keyring).
///
/// All platform keyring calls are guarded with a strict timeout
/// ([keyringTimeout], default `1200ms`). If the keyring errors or times out
/// (for example when `org.freedesktop.secrets` is locked or unavailable on
/// Linux), the vault permanently marks [isKeyringDegraded] for this instance
/// and seamlessly persists the master key in `<supportDir>/.vault_master.key`
/// (best-effort `chmod 0600` on POSIX) so startup never blocks and secrets
/// survive restarts.
class DesktopSecretVault {
  DesktopSecretVault({
    required this.supportDir,
    Future<String?> Function(String key)? readKeyring,
    Future<void> Function(String key, String value)? writeKeyring,
    this.keyringTimeout = const Duration(milliseconds: 1200),
    this._legacyKeys = defaultLegacyKeys,
  }) : _readKeyring = readKeyring ?? _defaultReadKeyring,
       _writeKeyring = writeKeyring ?? _defaultWriteKeyring;

  static const String masterKeyName = 'mewhub.vault.mk.v1';
  static const String vaultFileName = 'secrets.vault.json';
  static const String fallbackMasterKeyFileName = '.vault_master.key';
  static const List<String> defaultLegacyKeys = ['mewhub.secrets.v1', 'mewhub.work.secrets.v1'];

  static const int _vaultVersion = 1;
  static const int _keyLengthBytes = 32;
  static const int _nonceLengthBytes = 12;
  static final List<int> _aad = utf8.encode('mewhub.desktop.vault.v1');
  static final AesGcm _aesGcm = AesGcm.with256bits();
  static const FlutterSecureStorage _defaultStorage = FlutterSecureStorage();

  final String supportDir;
  final Future<String?> Function(String key) _readKeyring;
  final Future<void> Function(String key, String value) _writeKeyring;
  final Duration keyringTimeout;
  final List<String> _legacyKeys;

  bool _keyringDegraded = false;
  bool _loaded = false;
  Uint8List? _masterKey;
  Map<String, String> _entries = <String, String>{};
  Future<void> _queue = Future<void>.value();

  /// True once any platform keyring operation threw or exceeded [keyringTimeout].
  bool get isKeyringDegraded => _keyringDegraded;

  File get vaultFile => File(p.join(supportDir, vaultFileName));
  File get fallbackMasterKeyFile => File(p.join(supportDir, fallbackMasterKeyFileName));

  static Future<String?> _defaultReadKeyring(String key) => _defaultStorage.read(key: key);

  static Future<void> _defaultWriteKeyring(String key, String value) => _defaultStorage.write(key: key, value: value);

  static final Random _tmpRng = Random();

  Future<T> _serialized<T>(Future<T> Function() action) {
    final completer = Completer<T>();
    _queue = _queue.then((_) async {
      try {
        completer.complete(await action());
      } catch (e, st) {
        completer.completeError(e, st);
      }
    });
    return completer.future;
  }

  /// Reads the value associated with [key], or `null` if absent.
  Future<String?> read(String key) => _serialized(() async {
    await _ensureLoadedLocked();
    return _entries[key];
  });

  /// Writes [value] under [key] and persists the encrypted vault atomically.
  Future<void> write(String key, String value) => _serialized(() async {
    await _ensureLoadedLocked();
    _entries[key] = value;
    await _persistVaultLocked();
  });

  /// Removes [key] from the vault and persists the encrypted vault atomically.
  Future<void> delete(String key) => _serialized(() async {
    await _ensureLoadedLocked();
    if (_entries.remove(key) != null) {
      await _persistVaultLocked();
    }
  });

  Future<String?> _readKeyringWithTimeout(String key) async {
    if (_keyringDegraded) return null;
    try {
      return await _readKeyring(key).timeout(keyringTimeout);
    } catch (e) {
      _keyringDegraded = true;
      debugPrint('desktop secret vault keyring read degraded: $e');
      return null;
    }
  }

  Future<bool> _writeKeyringWithTimeout(String key, String value) async {
    if (_keyringDegraded) return false;
    try {
      await _writeKeyring(key, value).timeout(keyringTimeout);
      return true;
    } catch (e) {
      _keyringDegraded = true;
      debugPrint('desktop secret vault keyring write degraded: $e');
      return false;
    }
  }

  Uint8List? _tryDecodeKey(String? raw) {
    if (raw == null || raw.trim().isEmpty) return null;
    try {
      final bytes = base64Decode(raw.trim());
      if (bytes.length == _keyLengthBytes) return bytes;
    } catch (_) {}
    return null;
  }

  Uint8List _randomBytes(int length) {
    final rng = Random.secure();
    return Uint8List.fromList(List<int>.generate(length, (_) => rng.nextInt(256)));
  }

  Future<Uint8List?> _readFallbackMasterKeyLocked() async {
    final file = fallbackMasterKeyFile;
    try {
      if (!await file.exists()) return null;
      return _tryDecodeKey(await file.readAsString());
    } catch (e) {
      debugPrint('desktop secret vault fallback key read failed: $e');
      return null;
    }
  }

  Future<void> _writeFallbackMasterKeyLocked(String encodedKey) async {
    await _atomicWriteString(fallbackMasterKeyFile, encodedKey, restrictPermissions: true);
  }

  Future<Uint8List> _resolveMasterKeyLocked() async {
    final cached = _masterKey;
    if (cached != null) return cached;

    final fromKeyring = _tryDecodeKey(await _readKeyringWithTimeout(masterKeyName));
    if (fromKeyring != null) {
      _masterKey = fromKeyring;
      return fromKeyring;
    }

    final fromFallback = await _readFallbackMasterKeyLocked();
    if (fromFallback != null) {
      _masterKey = fromFallback;
      return fromFallback;
    }

    final generated = _randomBytes(_keyLengthBytes);
    final encoded = base64Encode(generated);
    final storedInKeyring = await _writeKeyringWithTimeout(masterKeyName, encoded);
    if (!storedInKeyring) {
      await _writeFallbackMasterKeyLocked(encoded);
    }
    _masterKey = generated;
    return generated;
  }

  Future<void> _ensureLoadedLocked() async {
    if (_loaded) return;
    _loaded = true;

    final file = vaultFile;
    final exists = await file.exists();
    final key = await _resolveMasterKeyLocked();

    if (!exists) {
      final migrated = await _migrateLegacyKeysLocked();
      _entries = migrated;
      if (migrated.isNotEmpty) {
        await _persistVaultLocked();
      }
      return;
    }

    try {
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map<String, dynamic>) {
        throw const FormatException('Vault root is not a JSON object');
      }
      final nonceRaw = decoded['nonce'];
      final ctRaw = decoded['ct'];
      final macRaw = decoded['mac'];
      if (nonceRaw is! String || ctRaw is! String || macRaw is! String) {
        throw const FormatException('Vault payload missing required cipher fields');
      }
      final secretBox = SecretBox(base64Decode(ctRaw), nonce: base64Decode(nonceRaw), mac: Mac(base64Decode(macRaw)));
      final clearBytes = await _aesGcm.decrypt(secretBox, secretKey: SecretKey(key), aad: _aad);
      final entriesRaw = jsonDecode(utf8.decode(clearBytes));
      if (entriesRaw is! Map<String, dynamic>) {
        throw const FormatException('Decrypted vault entries must be a JSON object');
      }
      _entries = <String, String>{
        for (final entry in entriesRaw.entries)
          if (entry.value is String) entry.key: entry.value as String,
      };
    } catch (e) {
      debugPrint('desktop secret vault decrypt/load failed: $e');
      await _backupCorruptVaultLocked(file);
      _entries = <String, String>{};
    }
  }

  Future<Map<String, String>> _migrateLegacyKeysLocked() async {
    if (_keyringDegraded || _legacyKeys.isEmpty) return <String, String>{};
    final migrated = <String, String>{};
    for (final legacyKey in _legacyKeys) {
      if (_keyringDegraded) break;
      final raw = await _readKeyringWithTimeout(legacyKey);
      if (raw != null && raw.trim().isNotEmpty) {
        migrated[legacyKey] = raw;
      }
    }
    return migrated;
  }

  Future<void> _persistVaultLocked() async {
    final key = await _resolveMasterKeyLocked();
    final nonce = _randomBytes(_nonceLengthBytes);
    final plaintext = utf8.encode(jsonEncode(_entries));
    final box = await _aesGcm.encrypt(plaintext, secretKey: SecretKey(key), nonce: nonce, aad: _aad);
    final payload = jsonEncode({
      'v': _vaultVersion,
      'alg': 'aes-256-gcm',
      'nonce': base64Encode(nonce),
      'ct': base64Encode(box.cipherText),
      'mac': base64Encode(box.mac.bytes),
    });
    await _atomicWriteString(vaultFile, payload, restrictPermissions: true);
  }

  Future<void> _backupCorruptVaultLocked(File file) async {
    try {
      if (await file.exists()) {
        await file.rename('${file.path}.corrupt-${DateTime.now().millisecondsSinceEpoch}');
      }
    } catch (e) {
      debugPrint('desktop secret vault backup failed: $e');
    }
  }

  Future<void> _atomicWriteString(File target, String content, {bool restrictPermissions = false}) async {
    final dir = target.parent;
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    final tmp = File('${target.path}.$pid.${DateTime.now().microsecondsSinceEpoch}.${_tmpRng.nextInt(1 << 20)}.tmp');
    try {
      await tmp.writeAsString(content, flush: true);
      if (restrictPermissions) {
        await _bestEffortChmod600(tmp);
      }
      await tmp.rename(target.path);
    } catch (_) {
      try {
        if (await tmp.exists()) {
          await tmp.delete();
        }
      } catch (_) {}
      rethrow;
    }
  }

  Future<void> _bestEffortChmod600(File file) async {
    if (Platform.isWindows) return;
    try {
      final stat = await file.stat();
      if (stat.type != FileSystemEntityType.file || (stat.mode & 0x3f) == 0) {
        return;
      }
      // Run outside caller zones so FakeAsync in widget tests cannot stall
      // Process.run completion or its timeout timer, and catch inside Zone.root
      // so timeouts never escape as cross-zone unhandled errors.
      await Zone.root.run(() async {
        try {
          await Process.run('chmod', ['600', file.path]).timeout(const Duration(milliseconds: 500));
        } catch (_) {}
      });
    } catch (_) {}
  }
}
