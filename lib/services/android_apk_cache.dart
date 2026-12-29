import 'dart:io';

import 'package:crypto/crypto.dart';

import 'android_update_release.dart';

class AndroidCacheFull implements Exception {}

class AndroidCacheBusy implements Exception {}

enum ApkInvalidation { removed, missing, protected, failed }

/// Native hand-offs use `<apk>.leases/<operation>.lease`. Checking a single
/// APK never needs to scan unrelated packages or their leases.
class AndroidApkCache {
  AndroidApkCache(this._checkActive);
  final void Function() _checkActive;
  static const grace = Duration(minutes: 10);

  static Future<bool> _protected(
    Directory leases,
    void Function()? check,
  ) async {
    try {
      return await _scan(leases, check);
    } on FileSystemException {
      // A busy or unreadable historical directory must not block other APKs.
      return true;
    }
  }

  static Future<bool> _scan(Directory leases, void Function()? check) async {
    if (!await leases.exists()) return false;
    var active = false;
    await for (final entry in leases.list(followLinks: false)) {
      check?.call();
      if (entry is! File || !entry.path.endsWith('.lease')) continue;
      if (DateTime.now().difference((await entry.stat()).modified) < grace) {
        active = true;
      } else {
        await entry.delete();
      }
    }
    if (!active) {
      // Never remove a concurrently created lease recursively.
      await leases.delete();
    }
    return active;
  }

  static Future<ApkInvalidation> invalidate(
    File file, [
    void Function()? check,
  ]) async {
    File? owned;
    try {
      if (await file.parent.exists()) {
        final marker = File('${file.path}.deleting');
        try {
          await marker.create(exclusive: true);
          owned = marker;
        } on FileSystemException {
          if (await marker.exists()) return ApkInvalidation.protected;
          rethrow;
        }
      }
      if (owned != null &&
          await _protected(Directory('${file.path}.leases'), check)) {
        return ApkInvalidation.protected;
      }
      check?.call();
      await file.delete();
      return ApkInvalidation.removed;
    } on PathNotFoundException {
      return await file.exists()
          ? ApkInvalidation.failed
          : ApkInvalidation.missing;
    } on FileSystemException {
      return ApkInvalidation.failed;
    } finally {
      if (owned != null) {
        try {
          await owned.delete();
        } on FileSystemException {
          // A later maintenance pass removes abandoned markers.
        }
      }
    }
  }

  // Reserve space for the new APK before writing. Never evict active leases
  // or fresh staging files; fail early if they exhaust the budget.
  Future<bool> prepare(Directory dir, File target, AndroidApk apk) async {
    final now = DateTime.now();
    final old = <(File, FileStat)>[];
    final protected = <String>{};
    await for (final item in dir.list(followLinks: false)) {
      _checkActive();
      if (item is Directory &&
          item.path.endsWith('.apk.leases') &&
          await _protected(item, _checkActive)) {
        protected.add(
          item.path.substring(0, item.path.length - '.leases'.length),
        );
      }
      if (item is! File || item.uri == target.uri) continue;
      final stat = await item.stat();
      if (item.path.endsWith('.apk.deleting')) {
        if (now.difference(stat.modified) >= grace) {
          try {
            await item.delete();
          } on FileSystemException {
            // The owner may already have removed it.
          }
        }
        continue;
      }
      if (stat.type == FileSystemEntityType.file) old.add((item, stat));
    }
    const capacity = 512 * 1024 * 1024;
    var reserved = apk.bytes;
    var retained = false;
    final candidates = <(File, FileStat)>[];
    final hit = await target.exists() && await _matches(target, apk);
    _checkActive();
    if (!hit && await target.exists()) {
      if (protected.contains(target.path)) {
        throw AndroidCacheBusy();
      }
      if (await invalidate(target, _checkActive) != ApkInvalidation.removed) {
        throw AndroidCacheBusy();
      }
    }
    for (final (file, stat) in old) {
      _checkActive();
      final age = now.difference(stat.modified);
      if (file.path.endsWith('.part')) {
        if (age < const Duration(hours: 1)) {
          reserved += stat.size;
          continue;
        }
      } else if (file.path.endsWith('.apk')) {
        if (protected.contains(file.path)) {
          reserved += stat.size;
          retained = true;
          continue;
        }
        candidates.add((file, stat));
        continue;
      } else {
        continue;
      }
      try {
        await file.delete();
      } on FileSystemException {
        reserved += stat.size;
      }
    }
    candidates.sort((a, b) => b.$2.modified.compareTo(a.$2.modified));
    for (final (file, stat) in candidates) {
      _checkActive();
      if (!retained &&
          now.difference(stat.modified) < const Duration(days: 1) &&
          reserved + stat.size <= capacity) {
        retained = true;
        reserved += stat.size;
      } else {
        if (await invalidate(file, _checkActive) != ApkInvalidation.removed) {
          reserved += stat.size;
        }
      }
    }
    if (!hit && reserved > capacity) throw AndroidCacheFull();
    return hit;
  }

  Future<bool> _matches(File file, AndroidApk apk) async {
    if (await file.length() != apk.bytes) return false;
    final stream = file.openRead().map((chunk) {
      _checkActive();
      return chunk;
    });
    return (await sha256.bind(stream).single).toString() == apk.digest;
  }
}
