import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/app_log.dart';
import 'package:fqapp/services/secure_key_provider.dart';

/// The bootstrap awaits this provider during startup, so a secure-storage
/// call that never resolves must degrade (null) instead of hanging startup
/// forever — a wedged Keystore, or an unmocked platform channel in widget
/// tests, both present as a Future that never completes.
void main() {
  test('AEADBadTag read permits an Android Hive-only reset', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final storage = _FaultStorage();
    final original = await SecureKeyProvider(storage: storage).getOrCreateKey();
    final provider = SecureKeyProvider(storage: storage);
    final pool = await provider.devicePoolKey();
    final poolEntry = storage.values[SecureKeyProvider.devicePoolKeyName];
    storage.readError = PlatformException(
      code: 'KEYSTORE',
      message: 'javax.crypto.AEADBadTagException',
    );
    expect(await provider.getOrCreateKey(), isNull);
    expect(provider.isHiveKeyCorrupted, isTrue);
    expect(provider.canResetHiveKey, isTrue);
    provider.retryFailedLoads();
    expect(provider.isHiveKeyCorrupted, isFalse);
    expect(await provider.getOrCreateKey(), isNull);
    expect(provider.isHiveKeyCorrupted, isTrue);
    await provider.resetCorruptedHiveKey();
    expect(storage.deleted, [SecureKeyProvider.hiveBoxKeyName]);
    expect(
      storage.values.containsKey(SecureKeyProvider.hiveBoxKeyName),
      isFalse,
    );
    expect(provider.isHiveKeyCorrupted, isFalse);
    expect(provider.isHiveKeyResetPending, isTrue);
    storage.readError = null;
    final fresh = await provider.getOrCreateKey();
    expect(fresh, hasLength(32));
    expect(fresh, isNot(original));
    expect(provider.isHiveKeyResetPending, isFalse);
    expect(await provider.devicePoolKey(), same(pool));
    expect(storage.values[SecureKeyProvider.devicePoolKeyName], poolEntry);
  });

  for (final error in [
    TimeoutException('secure storage timed out'),
    PlatformException(code: 'KEYSTORE', message: 'temporarily unavailable'),
    MissingPluginException('no channel'),
    StateError('AEADBadTagException'),
  ]) {
    test('non-corruption read failure cannot reset: $error', () async {
      final storage = _FaultStorage()..readError = error;
      final provider = SecureKeyProvider(storage: storage);
      expect(await provider.getOrCreateKey(), isNull);
      expect(provider.isHiveKeyCorrupted, isFalse);
      expect(provider.canResetHiveKey, isFalse);
      await expectLater(provider.resetCorruptedHiveKey(), throwsStateError);
      expect(storage.deleted, isEmpty);
    });
  }

  test(
    'AEADBadTag from write or device-pool read never enables reset',
    () async {
      final storage = _FaultStorage()
        ..writeError = PlatformException(
          code: 'KEYSTORE',
          message: 'AEADBadTag',
        );
      final provider = SecureKeyProvider(storage: storage);
      expect(await provider.getOrCreateKey(), isNull);
      expect(provider.isHiveKeyCorrupted, isFalse);
      storage.readError = storage.writeError;
      expect(await provider.devicePoolKey(), isNull);
      expect(provider.isHiveKeyCorrupted, isFalse);
    },
  );

  test(
    'a later transient read clears corruption; Linux forbids reset',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final storage = _FaultStorage()
        ..readError = PlatformException(
          code: 'KEYSTORE',
          message: 'AEADBadTag',
        );
      final provider = SecureKeyProvider(storage: storage);
      expect(await provider.getOrCreateKey(), isNull);
      expect(provider.isHiveKeyCorrupted, isTrue);
      expect(provider.canResetHiveKey, isFalse);
      await expectLater(provider.resetCorruptedHiveKey(), throwsStateError);
      provider.retryFailedLoads();
      expect(provider.isHiveKeyCorrupted, isFalse);
      storage.readError = TimeoutException('temporary');
      expect(await provider.getOrCreateKey(), isNull);
      expect(provider.isHiveKeyCorrupted, isFalse);
      expect(storage.deleted, isEmpty);
    },
  );

  test('failed replacement write keeps plaintext fallback disabled', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final storage = _FaultStorage()
      ..readError = PlatformException(code: 'KEYSTORE', message: 'AEADBadTag');
    final provider = SecureKeyProvider(storage: storage);
    expect(await provider.getOrCreateKey(), isNull);
    await provider.resetCorruptedHiveKey();
    expect(provider.isHiveKeyResetPending, isTrue);
    storage.readError = null;
    storage.writeError = TimeoutException('write timed out');
    expect(await provider.getOrCreateKey(), isNull);
    expect(provider.isHiveKeyResetPending, isTrue);
    storage.writeError = null;
    provider.retryFailedLoads();
    expect(await provider.getOrCreateKey(), isNotNull);
    expect(provider.isHiveKeyResetPending, isFalse);
  });

  test('Linux never replaces a malformed persisted key', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final storage = InMemorySecureKeyStorage();
    await storage.write(SecureKeyProvider.hiveBoxKeyName, 'malformed');
    expect(await SecureKeyProvider(storage: storage).getOrCreateKey(), isNull);
    expect(await storage.read(SecureKeyProvider.hiveBoxKeyName), 'malformed');
  });

  test('a never-resolving read degrades to null after the timeout', () async {
    final provider = SecureKeyProvider(
      storage: _HangingStorage(),
      storageTimeout: const Duration(milliseconds: 100),
    );
    final stopwatch = Stopwatch()..start();
    expect(await provider.getOrCreateKey(), isNull);
    expect(stopwatch.elapsedMilliseconds, lessThan(5000));
  });

  test(
    'a failed load is cached: the next lookup returns null at once',
    () async {
      final provider = SecureKeyProvider(
        storage: _HangingStorage(),
        storageTimeout: const Duration(milliseconds: 100),
      );
      expect(await provider.getOrCreateKey(), isNull);
      final stopwatch = Stopwatch()..start();
      expect(await provider.getOrCreateKey(), isNull);
      // Would take another full timeout if the failure were not cached.
      expect(stopwatch.elapsedMilliseconds, lessThan(50));
    },
  );

  test('a throwing store degrades to null', () async {
    AppLog.instance.clear();
    final provider = SecureKeyProvider(
      storage: _ThrowingStorage(),
      storageTimeout: const Duration(milliseconds: 100),
    );
    expect(await provider.getOrCreateKey(), isNull);
    final entry = AppLog.instance.entries.singleWhere((e) => e.tag == 'keys');
    expect(entry.message, contains('no keystore'));
    expect(entry.message, contains('_ThrowingStorage.read'));
  });

  test(
    'manual retry re-reads a failed key and keeps concurrent loads shared',
    () async {
      final storage = _RecoveringStorage();
      final provider = SecureKeyProvider(storage: storage);
      final existing = await SecureKeyProvider(
        storage: storage,
      ).getOrCreateKey();
      expect(existing, isNotNull);
      storage.fail = true;
      storage.reads = 0;

      expect(await provider.getOrCreateKey(), isNull);
      expect(storage.reads, 1);
      storage.fail = false;
      expect(await provider.getOrCreateKey(), isNull);
      expect(storage.reads, 1);

      provider.retryFailedLoads();
      final retry = provider.getOrCreateKey();
      provider.retryFailedLoads();
      expect(provider.getOrCreateKey(), same(retry));
      final recovered = await retry;
      expect(recovered, existing);
      expect(storage.reads, 2);
      // Retrying keeps the persisted key and does not replace a cached success.
      expect(storage.writes, 1);
      provider.retryFailedLoads();
      expect(await provider.getOrCreateKey(), same(recovered));
      expect(storage.reads, 2);
    },
  );

  test('a working store generates once and reuses the persisted key', () async {
    final storage = _MapStorage();
    final first = SecureKeyProvider(
      storage: storage,
      storageTimeout: const Duration(milliseconds: 100),
    );
    final key = await first.getOrCreateKey();
    expect(key, isNotNull);
    expect(key!.length, 32);
    expect(await first.getOrCreateKey(), same(key));
    expect(first.isHiveKeyCorrupted, isFalse);
    expect(first.canResetHiveKey, isFalse);

    // A fresh provider reads the persisted key instead of generating anew.
    final second = SecureKeyProvider(
      storage: storage,
      storageTimeout: const Duration(milliseconds: 100),
    );
    expect(await second.getOrCreateKey(), key);
  });
}

class _HangingStorage implements SecureKeyStorage {
  @override
  Future<String?> read(String key) => Completer<String?>().future;

  @override
  Future<void> write(String key, String value) => Completer<void>().future;

  @override
  Future<void> delete(String key) => Completer<void>().future;
}

class _ThrowingStorage implements SecureKeyStorage {
  @override
  Future<String?> read(String key) async => throw StateError('no keystore');

  @override
  Future<void> write(String key, String value) async =>
      throw StateError('no keystore');

  @override
  Future<void> delete(String key) async => throw StateError('no keystore');
}

class _MapStorage implements SecureKeyStorage {
  final Map<String, String> values = {};

  @override
  Future<String?> read(String key) async => values[key];

  @override
  Future<void> write(String key, String value) async {
    values[key] = value;
  }

  @override
  Future<void> delete(String key) async {
    values.remove(key);
  }
}

class _RecoveringStorage extends _MapStorage {
  bool fail = false;
  int reads = 0;
  int writes = 0;

  @override
  Future<String?> read(String key) async {
    reads++;
    if (fail) throw StateError('temporarily unavailable');
    return super.read(key);
  }

  @override
  Future<void> write(String key, String value) async {
    writes++;
    await super.write(key, value);
  }
}

class _FaultStorage extends _MapStorage {
  Object? readError;
  Object? writeError;
  final deleted = <String>[];

  @override
  Future<String?> read(String key) async {
    if (readError case final error?) throw error;
    return super.read(key);
  }

  @override
  Future<void> write(String key, String value) async {
    if (writeError case final error?) throw error;
    await super.write(key, value);
  }

  @override
  Future<void> delete(String key) async {
    deleted.add(key);
    await super.delete(key);
  }
}
