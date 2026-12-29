import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import 'android_apk_cache.dart';
import 'android_update_platform.dart';
import 'android_update_release.dart';

enum _WorkerRequest { space }

enum AndroidDownloadFailure implements Exception {
  busy,
  timeout,
  network,
  assetChanged,
  integrity,
  insufficientStorage,
  fileSystem,
  cancelled,
  unexpected;

  static AndroidDownloadFailure from(Object error) => switch (error) {
    AndroidDownloadFailure failure => failure,
    AndroidCacheBusy() => busy,
    AndroidCacheFull() => insufficientStorage,
    TimeoutException() => timeout,
    FormatException() => integrity,
    FileSystemException(osError: OSError(errorCode: 28 || 112)) =>
      insufficientStorage,
    FileSystemException() => fileSystem,
    http.ClientException() || IOException() => network,
    _ => unexpected,
  };
}

class _DigestSink implements Sink<Digest> {
  late Digest value;
  @override
  void add(Digest data) => value = data;
  @override
  void close() {}
}

/// A single download, always into a private, unique staging file. A rolling
/// preview URL may change between checking and downloading: pin the digest.
class AndroidApkDownload {
  AndroidApkDownload({
    this._client,
    this.cache,
    this.deadline = const Duration(minutes: 20),
  });
  final Directory? cache;
  final Duration deadline;
  // All production downloads originate on the UI isolate. Keep the slot until
  // worker exit, including when a dialog closes before cancellation completes.
  static final _activeCaches = <Uri>{};
  final http.Client? _client;
  SendPort? _cancelPort;
  Isolate? _workerIsolate;
  Timer? _killTimer;
  final _abort = Completer<void>();

  void cancel() {
    if (_abort.isCompleted) return;
    _abort.complete();
    _client?.close();
    _cancelPort?.send(null);
    _scheduleStop();
  }

  void _scheduleStop() {
    final worker = _workerIsolate;
    if (worker == null) return;
    _killTimer ??= Timer(
      const Duration(seconds: 2),
      () => worker.kill(priority: Isolate.immediate),
    );
  }

  void _checkActive() {
    if (_abort.isCompleted) throw AndroidDownloadFailure.cancelled;
  }

  Future<File> download(
    AndroidApk apk, {
    required void Function(double) progress,
    bool direct = false,
  }) async {
    try {
      final work = _start(apk, direct, progress);
      final file = await work.timeout(
        deadline,
        onTimeout: () async {
          cancel();
          // Give the worker a chance to remove the staging file and confirm exit.
          try {
            await work.timeout(const Duration(seconds: 3));
          } on Exception {
            /* Report the original deadline. */
          }
          throw AndroidDownloadFailure.timeout;
        },
      );
      _checkActive();
      return file;
    } on Exception catch (error) {
      throw AndroidDownloadFailure.from(error);
    } finally {
      cancel();
    }
  }

  Future<File> _start(
    AndroidApk apk,
    bool direct,
    void Function(double) progress,
  ) async {
    final base = cache ?? await getTemporaryDirectory();
    _checkActive();
    final key = base.absolute.uri.normalizePath();
    if (!_activeCaches.add(key)) throw AndroidDownloadFailure.busy;
    try {
      return await _runWorker(base, apk, direct, progress);
    } finally {
      _activeCaches.remove(key);
    }
  }

  Future<File> _runWorker(
    Directory base,
    AndroidApk apk,
    bool direct,
    void Function(double) progress,
  ) async {
    // Injected clients stay in their originating isolate. Production uses a
    // worker for networking, hashing and all disk operations, including cache hits.
    if (_client != null) return _write(base, apk, direct, progress);
    final events = ReceivePort();
    try {
      _workerIsolate = await Isolate.spawn(
        _worker,
        (events.sendPort, base.path, apk, direct),
        onError: events.sendPort,
        onExit: events.sendPort,
      );
      if (_abort.isCompleted) _scheduleStop();
      Object outcome = AndroidDownloadFailure.unexpected;
      await for (final event in events) {
        if (event is SendPort) {
          _cancelPort = event;
          if (_abort.isCompleted) event.send(null);
        } else if (event == _WorkerRequest.space) {
          final bytes = await AndroidUpdatePlatform.availableBytes();
          if (!_abort.isCompleted) _cancelPort?.send(bytes ?? -1);
        } else if (event is double) {
          if (!_abort.isCompleted) progress(event);
        } else if (event == null) {
          _checkActive();
          if (outcome is String) return File(outcome);
          throw outcome as AndroidDownloadFailure;
        } else if (event is String || event is AndroidDownloadFailure) {
          outcome = event as Object;
        }
      }
      throw const HttpException('Download interrupted');
    } finally {
      _killTimer?.cancel();
      _workerIsolate = null;
      events.close();
      _cancelPort = null;
    }
  }

  static Future<void> _worker((SendPort, String, AndroidApk, bool) args) async {
    final (events, base, apk, direct) = args;
    final command = ReceivePort();
    final task = AndroidApkDownload(client: http.Client());
    final space = Completer<int>();
    command.listen((message) {
      if (message is int) {
        if (!space.isCompleted) space.complete(message);
      } else {
        task.cancel();
        if (!space.isCompleted) space.complete(-1);
      }
    });
    events.send(command.sendPort);
    try {
      final file = await task._write(
        Directory(base),
        apk,
        direct,
        events.send,
        available: Platform.isAndroid
            ? () {
                events.send(_WorkerRequest.space);
                return space.future;
              }
            : null,
      );
      events.send(file.path);
    } on Exception catch (error) {
      events.send(AndroidDownloadFailure.from(error));
    } finally {
      task.cancel();
      command.close();
    }
  }

  Future<File> _write(
    Directory base,
    AndroidApk apk,
    bool direct,
    void Function(double) progress, {
    Future<int> Function()? available,
  }) async {
    File? partial;
    try {
      final dir = await Directory(
        '${base.path}/apk-updates',
      ).create(recursive: true);
      final target = File('${dir.path}/${apk.digest}.apk');
      _checkActive();
      if (await AndroidApkCache(_checkActive).prepare(dir, target, apk)) {
        _checkActive();
        return target;
      }
      _checkActive();
      if (available != null) {
        final bytes = await available();
        _checkActive();
        if (bytes >= 0 && bytes < apk.bytes) {
          throw AndroidDownloadFailure.insufficientStorage;
        }
      }
      final request = http.AbortableRequest(
        'GET',
        Uri.parse(direct ? apk.direct : apk.url),
        abortTrigger: _abort.future,
      );
      final response = await Future.any<http.StreamedResponse>([
        _client!.send(request),
        _abort.future.then<http.StreamedResponse>(
          (_) => throw AndroidDownloadFailure.cancelled,
        ),
      ]).timeout(const Duration(seconds: 20));
      _checkActive();
      if (response.statusCode == 404 || response.statusCode == 410) {
        throw AndroidDownloadFailure.assetChanged;
      }
      if (response.statusCode != 200) {
        throw HttpException('HTTP ${response.statusCode}');
      }
      if (response.contentLength != null &&
          response.contentLength != apk.bytes) {
        throw const FormatException();
      }
      partial = File(
        '${target.path}.${DateTime.now().microsecondsSinceEpoch}.part',
      );
      var received = 0;
      var percent = -1;
      final digest = _DigestSink();
      final hashing = sha256.startChunkedConversion(digest);
      final sink = partial.openWrite();
      try {
        await sink.addStream(
          response.stream.timeout(const Duration(seconds: 30)).map((chunk) {
            _checkActive();
            received += chunk.length;
            if (received > apk.bytes) throw const FormatException();
            hashing.add(chunk);
            final next = received * 100 ~/ apk.bytes;
            if (next != percent) {
              percent = next;
              progress(received / apk.bytes);
            }
            return chunk;
          }),
        );
      } catch (_) {
        try {
          await sink.close();
        } on Exception {
          // Keep the original stream failure.
        }
        rethrow;
      } finally {
        hashing.close();
      }
      await sink.close();
      _checkActive();
      if (received != apk.bytes ||
          digest.value.toString() != apk.digest ||
          await partial.length() != apk.bytes) {
        throw const FormatException();
      }
      _checkActive();
      final file = await partial.rename(target.path);
      partial = null;
      return file;
    } finally {
      if (partial != null) {
        try {
          await partial.delete();
        } on FileSystemException {
          // Preserve the original failure. Maintenance retries expired parts.
        }
      }
    }
  }
}
