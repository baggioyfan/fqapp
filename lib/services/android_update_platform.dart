import 'dart:async';

import 'package:flutter/services.dart';

typedef AndroidInstallation = ({String version, int code, bool official});

abstract final class AndroidUpdatePlatform {
  static const _channel = MethodChannel('fqapp/android_update');

  static Future<AndroidInstallation>? _identity;

  // Package identity cannot change without restarting the process. Concurrent
  // checks share one native call; permission is queried separately on install.
  static Future<AndroidInstallation> identity() =>
      _identity ??= _readIdentity();

  static Future<AndroidInstallation> _readIdentity() async {
    try {
      final info = await _channel
          .invokeMapMethod<String, dynamic>('identity')
          .timeout(const Duration(seconds: 10));
      if (info == null) throw PlatformException(code: 'NO_IDENTITY');
      return (
        version: info['version'] as String? ?? '',
        code: info['code'] as int? ?? 0,
        official: info['official'] == true,
      );
    } catch (_) {
      _identity = null;
      rethrow;
    }
  }

  static int _nextId = DateTime.now().microsecondsSinceEpoch;
  static Future<int?> availableBytes() async {
    try {
      return await _channel
          .invokeMethod<int>('availableBytes')
          .timeout(const Duration(seconds: 2));
    } on Exception {
      // The check is advisory. Actual write errors are handled by the worker.
      return null;
    }
  }

  static int newOperationId() => ++_nextId;

  static Future<void> cancelInstall(int operationId) async {
    try {
      await _channel.invokeMethod<void>('cancelInstall', {
        'operationId': operationId,
      });
    } on Exception {
      // Engine detached. The native deadline still prevents a late launch.
    }
  }

  static Future<bool> install(
    String path,
    String version,
    int code,
    String abi, {
    required int operationId,
  }) async {
    try {
      return await _channel
              .invokeMethod<bool>('install', {
                'operationId': operationId,
                'path': path,
                'version': version,
                'code': code,
                'abi': abi,
              })
              .timeout(const Duration(seconds: 16)) ??
          false;
    } on TimeoutException {
      unawaited(cancelInstall(operationId));
      rethrow;
    }
  }
}
