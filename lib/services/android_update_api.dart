import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import 'android_update_release.dart';

const _maxMetadata = 1024 * 1024;

class AndroidRateLimited implements Exception {
  const AndroidRateLimited(this.retryAt);
  final DateTime? retryAt;
}

DateTime? _retryTime(Map<String, String> headers) {
  final now = DateTime.now();
  final retry = headers['retry-after'];
  if (retry != null) {
    final seconds = int.tryParse(retry);
    if (seconds != null && seconds >= 0 && seconds < 86400) {
      return now.add(Duration(seconds: seconds));
    }
    try {
      return HttpDate.parse(retry).toLocal();
    } on HttpException {
      return null;
    }
  }
  final reset = int.tryParse(headers['x-ratelimit-reset'] ?? '');
  if (reset == null || reset < 1 || reset > 9999999999) return null;
  return DateTime.fromMillisecondsSinceEpoch(reset * 1000);
}

T _decode<T>(Uint8List bytes, T Function(Map<String, dynamic>) parse) {
  final data = jsonDecode(utf8.decode(bytes));
  if (data is! Map<String, dynamic>) throw const FormatException();
  return parse(data);
}

Future<T> _decodeLarge<T>(
  Uint8List bytes,
  T Function(Map<String, dynamic>) parse,
) => Isolate.run(() => _decode(bytes, parse));

class AndroidUpdateApi {
  AndroidUpdateApi(this.client, this.stop, this.direct);
  final bool direct;
  final http.Client client;
  final Completer<void> stop;
  final _elapsed = Stopwatch()..start();
  Future<({T data, bool fromProxy})> get<T>(
    String path,
    T Function(Map<String, dynamic>) parse, {
    bool reserveCompare = false,
    bool release = false,
  }) async {
    // Only GitHub can confirm a release. A proxy fallback supplies a label
    // for diagnostics only; Compare for immutable commit pairs can use either.
    final routes = direct
        ? ['']
        : release
        ? ['', androidProxy]
        : [androidProxy, ''];
    for (final prefix in routes) {
      if (stop.isCompleted) throw const HttpException('cancelled');
      final abort = Completer<void>();
      try {
        final request =
            http.AbortableRequest(
                'GET',
                Uri.parse(
                  '${prefix}https://api.github.com/repos/$androidRepository/$path',
                ),
                abortTrigger: Future.any([stop.future, abort.future]),
              )
              ..headers.addAll({
                'Accept': 'application/vnd.github+json',
                'Cache-Control': 'no-cache',
                'User-Agent': 'fqapp-update',
              });
        final remaining = const Duration(seconds: 15) - _elapsed.elapsed;
        if (remaining <= Duration.zero) {
          throw TimeoutException('Update deadline');
        }
        var budget = reserveCompare && prefix.isEmpty
            ? remaining ~/ 2
            : remaining;
        if (release &&
            !direct &&
            prefix.isEmpty &&
            !reserveCompare &&
            budget > const Duration(seconds: 4)) {
          budget -= const Duration(seconds: 3);
        }
        if (prefix.isNotEmpty && budget > const Duration(seconds: 5)) {
          budget = const Duration(seconds: 5);
        }
        final bytes = await _read(request).timeout(budget);
        final value = bytes.length > 32768
            ? await _decodeLarge(bytes, parse)
            : _decode(bytes, parse);
        return (data: value, fromProxy: prefix.isNotEmpty);
      } on Exception catch (error) {
        if (stop.isCompleted ||
            prefix == routes.last ||
            (release && error is AndroidRateLimited)) {
          rethrow;
        }
      } finally {
        abort.complete();
      }
    }
    throw const FormatException();
  }

  Future<Uint8List> _read(http.Request request) async {
    final response = await client.send(request);
    final buffer = BytesBuilder(copy: false);
    await for (final chunk in response.stream) {
      if (buffer.length + chunk.length > _maxMetadata) {
        throw const FormatException();
      }
      buffer.add(chunk);
    }
    final bytes = buffer.takeBytes();
    if (response.statusCode == 200) return bytes;
    final headers = response.headers;
    if (response.statusCode == 429 ||
        (response.statusCode == 403 &&
            (headers['x-ratelimit-remaining'] == '0' ||
                headers.containsKey('retry-after') ||
                utf8
                    .decode(bytes, allowMalformed: true)
                    .toLowerCase()
                    .contains('rate limit')))) {
      throw AndroidRateLimited(_retryTime(headers));
    }
    throw HttpException('HTTP ${response.statusCode}');
  }
}
