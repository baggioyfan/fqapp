import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/android_apk_cache.dart';
import 'package:fqapp/services/android_apk_download.dart';
import 'package:fqapp/services/android_update_check.dart';
import 'package:fqapp/services/android_update_platform.dart';
import 'package:fqapp/services/app_update_models.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

const proxy = 'https://v6.gh-proxy.org/';
const releases = 'https://github.com/baggioyfan/fqapp/releases/download';
const local = (version: '1.0.9', code: 2009, official: true);
final bytes = utf8.encode('fixture');

http.Response response(Object data) =>
    http.Response.bytes(utf8.encode(jsonEncode(data)), 200);

final remote = '1234567${'b' * 33}';
Map<String, dynamic> release(
  String tag, {
  String? body,
  String? version,
  String? revision,
  int code = 2009,
  List<String> parents = const [],
}) {
  final meta = {
    'version': version ?? (tag == 'preview' ? '1.0.9' : tag.substring(1)),
    'tag': tag,
    'revision': revision ?? remote,
    'run': '42',
    'parents': parents,
    'assets': {
      for (final abi in ['arm64-v8a', 'armeabi-v7a'])
        abi: {'code': code, 'sha256': sha256.convert(bytes).toString()},
    },
  };
  return {
    'tag_name': tag,
    'draft': false,
    'prerelease': tag == 'preview',
    'name': 'Release',
    'body': body ?? '<!-- fqapp-android-v2 ${jsonEncode(meta)} -->',
    'assets': [
      for (final arch in ['arm64-v8a', 'armeabi-v7a'])
        {
          'name': 'fqapp-$tag-$arch.apk',
          'state': 'uploaded',
          'size': bytes.length,
          'digest': 'sha256:${sha256.convert(bytes)}',
          'browser_download_url': '$releases/$tag/fqapp-$tag-$arch.apk',
        },
    ],
  };
}

AndroidUpdateCheck checker(
  Future<http.Response> Function(http.Request) handler, {
  Abi abi = Abi.androidArm64,
  String channel = 'release',
  String repo = 'baggioyfan/fqapp',
  String? revision,
  AndroidInstallation identity = local,
}) => AndroidUpdateCheck(
  abi: abi,
  revision: revision ?? 'a' * 40,
  channel: channel,
  repository: repo,
  installation: identity,
  clientFactory: () => MockClient(handler),
);

Future<List<String>> _pythonCommand() async {
  for (final command in [
    if (Platform.isWindows) ['py', '-3'],
    ['python3'],
    ['python'],
  ]) {
    try {
      final result = await Process.run(command.first, [
        ...command.skip(1),
        '--version',
      ]);
      if (result.exitCode == 0 &&
          result.stdout.toString().startsWith('Python 3.')) {
        return command;
      }
    } on ProcessException {
      continue;
    }
  }
  fail('发布清单测试需要 Python 3，请将 python3、python 或 py 加入 PATH。');
}

void main() {
  testWidgets('原生身份查询失败后可重试，并发和后续调用共用身份', (tester) async {
    const channel = MethodChannel('fqapp/android_update');
    final messenger = tester.binding.defaultBinaryMessenger;
    var calls = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (++calls == 1) throw PlatformException(code: 'BUSY');
      return {'official': true, 'version': local.version, 'code': local.code};
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await expectLater(
      AndroidUpdatePlatform.identity(),
      throwsA(isA<PlatformException>()),
    );
    final first = AndroidUpdatePlatform.identity();
    expect(identical(first, AndroidUpdatePlatform.identity()), isTrue);
    expect(await first, local);
    expect(await AndroidUpdatePlatform.identity(), local);
    expect(calls, 2);
  });
  test('超长发布说明保留摘要并截去其他平台说明', () async {
    final data = release('v1.0.10');
    data['body'] =
        "${data['body']}\n## 更新日志\n修复问题 by @someone in #12\n## 其他平台\n${'x' * 40000}";
    final result = await checker((_) async => response(data)).check(false);
    expect(result.notes, '修复问题');
  });
  test('真实 Git 历史生成两种渠道的发布清单，拒绝跨构建 APK', () async {
    final dir = await Directory.systemTemp.createTemp('android-contract');
    addTearDown(() => dir.delete(recursive: true));
    Future<String> run(String command, List<String> args) async {
      final result = await Process.run(
        command,
        args,
        workingDirectory: dir.path,
      );
      expect(result.exitCode, 0, reason: '${result.stderr}');
      return result.stdout.toString().trim();
    }

    Future<String> git(List<String> args) => run('git', args);
    final python = await _pythonCommand();
    try {
      await git(['init', '--quiet']);
    } on ProcessException {
      fail('发布清单测试需要 Git，请将 git 加入 PATH。');
    }
    Future<String> snapshot(String name) async {
      await git([
        '-c',
        'user.name=Fixture',
        '-c',
        'user.email=fixture@example.invalid',
        'commit',
        '--allow-empty',
        '--no-gpg-sign',
        '-m',
        name,
      ]);
      return git(['rev-parse', 'HEAD']);
    }

    final localSha = await snapshot('stable');
    await git(['tag', 'v1.0.9']);
    final apkSha = await snapshot('Android APK');
    final head = await snapshot('other platform');
    await Directory('${dir.path}/out').create();
    for (final abi in ['arm64-v8a', 'armeabi-v7a']) {
      await File(
        '${dir.path}/android-code-$abi',
      ).writeAsString(abi == 'arm64-v8a' ? '2009' : '1010');
      await File('${dir.path}/out/app-$abi-release.apk').writeAsBytes(bytes);
    }
    for (final tag in ['preview', 'v1.0.9']) {
      final body = await run(python.first, [
        ...python.skip(1),
        File('scripts/android_update_metadata.py').absolute.path,
        '1.0.9',
        tag,
        tag == 'preview' ? apkSha : localSha,
        '42',
      ]);
      expect(body, isNot(contains(head)));
      final data = release(
        tag,
        body:
            "发布基准提交：$head\n$body\n### 更新内容：\n## What's Changed\n[新功能](https://example.org)\n## 贡献者\n作者",
      );
      final arm64 = await checker(
        (_) async => response(data),
        revision: localSha,
      ).check(tag == 'preview');
      expect(
        arm64.status,
        tag == 'preview' ? UpdateStatus.available : UpdateStatus.current,
      );
      expect(arm64.notes, '新功能');
      // fork 适配：只发 arm64，armeabi 不在交付面（上游在此校验 armeabi 更新路径）
      data['assets'][0]['digest'] = 'sha256:${'0' * 64}';
      expect(
        (await checker(
          (_) async => response(data),
        ).check(tag == 'preview')).status,
        UpdateStatus.unverified,
      );
    }
  });
  test('更高预览版本码仍然检查提交方向', () async {
    final data = release('preview', version: '1.0.10', code: 2010);
    final result = await checker(
      (req) async => response(
        req.url.path.contains('/compare/') ? {'status': 'behind'} : data,
      ),
    ).check(true);
    expect(result.status, UpdateStatus.behind);
    expect(result.apk, isNull);
  });
  test('正式版与预览版都必须有唯一的 V2 清单，缺失时直连且不降级', () async {
    for (final tag in ['preview', 'v1.0.10']) {
      final valid = release(tag, parents: ['a' * 40]);
      for (final body in [
        '',
        '<!-- fqapp-android-v1 1.0.10 $remote 12 2010 1010 -->',
        '${valid['body']} ${valid['body']}',
        '<!-- fqapp-android-v2 {} -->',
      ]) {
        final calls = <String>[];
        final result = await checker((req) async {
          calls.add(req.url.host);
          return response(release(tag, body: body));
        }).check(tag == 'preview');
        expect(calls, ['api.github.com', 'v6.gh-proxy.org']);
        expect(result.status, UpdateStatus.unverified);
        expect(result.apk, isNull);
      }
      final result = await checker(
        (req) async => response(
          req.url.host == 'api.github.com' ? valid : release(tag, body: ''),
        ),
      ).check(tag == 'preview');
      expect(result.apk, isNotNull);
    }
  });
  test('预览切换正式版即使版本码更高也不能推荐旧提交', () async {
    for (final item in {
      'ahead': UpdateStatus.available,
      'behind': UpdateStatus.behind,
      'diverged': UpdateStatus.unverified,
    }.entries) {
      final result = await checker(
        (req) async => response(
          req.url.path.contains('/compare/')
              ? {'status': item.key}
              : release('v1.0.10', code: 2011),
        ),
        channel: 'preview',
      ).check(false);
      expect(result.status, item.value);
    }
  });
  test('后台下载使用真实 HTTP、哈希和缓存淘汰，安装中的文件受保护', () async {
    final root = await Directory.systemTemp.createTemp('apk-isolate');
    addTearDown(() => root.delete(recursive: true));
    final dir = await Directory('${root.path}/apk-updates').create();
    final keep = await File('${dir.path}/keep.apk').writeAsBytes(bytes);
    await File('${keep.path}.leases/123.lease').create(recursive: true);
    final old = await File('${dir.path}/old.apk').writeAsBytes(bytes);
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    var calls = 0;
    server.listen((request) {
      calls++;
      request.response.add(bytes);
      unawaited(request.response.close());
    });
    final apk = AndroidApk(
      direct: 'http://127.0.0.1:${server.port}/fixture',
      digest: sha256.convert(bytes).toString(),
      bytes: bytes.length,
      version: '1.0.9',
      code: 2009,
      abi: 'arm64-v8a',
    );
    for (final direct in [true, false, true]) {
      final file = await AndroidApkDownload(
        cache: root,
      ).download(apk, direct: direct, progress: (_) {});
      expect(await file.readAsBytes(), bytes);
      final stale = File('${file.path}.leases/999.lease');
      final part = File('${file.path}.999.part');
      if (!direct) {
        expect(await stale.exists(), isFalse);
        expect(await part.exists(), isFalse);
      }
      for (final expired in [stale, part]) {
        await expired.create(recursive: true);
        await expired.setLastModified(
          DateTime.now().subtract(const Duration(days: 1)),
        );
      }
    }
    expect(calls, 1);
    expect(await old.exists(), isFalse);
    expect(await keep.exists(), isTrue);
    expect(await AndroidApkCache.invalidate(keep), ApkInvalidation.protected);
    expect(await keep.exists(), isTrue);
    final hung = AndroidApkDownload(
      cache: root,
      deadline: const Duration(milliseconds: 50),
      client: MockClient((_) => Completer<http.Response>().future),
    );
    await expectLater(
      hung.download(
        AndroidApk(
          direct: apk.direct,
          digest: 'b' * 64,
          bytes: apk.bytes,
          version: apk.version,
          code: apk.code,
          abi: apk.abi,
        ),
        direct: true,
        progress: (_) {},
      ),
      throwsA(AndroidDownloadFailure.timeout),
    );
  });
  test('后台写入时取消，退出后没有半包或可安装文件', () async {
    final root = await Directory.systemTemp.createTemp('cancel-worker');
    addTearDown(() => root.delete(recursive: true));
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) {
      request.response.bufferOutput = false;
      request.response.contentLength = 256 * 1024;
      request.response.add(List.filled(128 * 1024, 1));
      unawaited(request.response.flush());
    });
    final apk = AndroidApk(
      direct: 'http://127.0.0.1:${server.port}/partial',
      digest: sha256.convert(bytes).toString(),
      bytes: 256 * 1024,
      version: '1.0.9',
      code: 2009,
      abi: 'arm64-v8a',
    );
    final task = AndroidApkDownload(
      cache: root,
      deadline: const Duration(seconds: 8),
    );
    final started = Completer<void>();
    final first = task.download(
      apk,
      direct: true,
      progress: (_) {
        if (!started.isCompleted) started.complete();
      },
    );
    final cancelled = expectLater(
      first,
      throwsA(AndroidDownloadFailure.cancelled),
    );
    await started.future.timeout(const Duration(seconds: 5));
    await expectLater(
      AndroidApkDownload(
        cache: root,
      ).download(apk, direct: true, progress: (_) {}),
      throwsA(AndroidDownloadFailure.busy),
    );
    task.cancel();
    await cancelled;
    expect(
      await Directory('${root.path}/apk-updates').list().toList(),
      isEmpty,
    );
  });
  test('后台下载保留资源变更、网络和摘要错误类型', () async {
    final root = await Directory.systemTemp.createTemp('worker-errors');
    addTearDown(() => root.delete(recursive: true));
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((req) {
      req.response.statusCode = int.parse(req.uri.pathSegments.last);
      req.response.add(bytes.reversed.toList());
      unawaited(req.response.close());
    });
    for (final item in {
      404: AndroidDownloadFailure.assetChanged,
      500: AndroidDownloadFailure.network,
      200: AndroidDownloadFailure.integrity,
    }.entries) {
      final apk = AndroidApk(
        direct: 'http://127.0.0.1:${server.port}/${item.key}',
        digest: sha256.convert(bytes).toString(),
        bytes: bytes.length,
        version: '1.0.9',
        code: 2009,
        abi: 'arm64-v8a',
      );
      await expectLater(
        AndroidApkDownload(
          cache: root,
        ).download(apk, direct: true, progress: (_) {}),
        throwsA(item.value),
      );
    }
  });
  test('清理标记与安装占用互斥，异常历史目录不影响正常下载', () async {
    final dir = await Directory.systemTemp.createTemp('apk-lease');
    addTearDown(() => dir.delete(recursive: true));
    final file = await File('${dir.path}/target.apk').writeAsBytes(bytes);
    final marker = await File('${file.path}.deleting').create();
    expect(await AndroidApkCache.invalidate(file), ApkInvalidation.protected);
    expect(await marker.exists(), isTrue);
    await marker.setLastModified(
      DateTime.now().subtract(const Duration(hours: 1)),
    );
    await File('${dir.path}/old.apk.leases/unknown').create(recursive: true);
    final apk = AndroidApk(
      direct: 'https://example.invalid',
      digest: sha256.convert(bytes).toString(),
      bytes: bytes.length,
      version: '1.0.9',
      code: 2009,
      abi: 'arm64-v8a',
    );
    expect(await AndroidApkCache(() {}).prepare(dir, file, apk), isTrue);
    expect(await marker.exists(), isFalse);
    final lease = await File(
      '${file.path}.leases/1.lease',
    ).create(recursive: true);
    expect(await AndroidApkCache.invalidate(file), ApkInvalidation.protected);
    expect(await marker.exists(), isFalse);
    await lease.delete();
    expect(await AndroidApkCache.invalidate(file), ApkInvalidation.removed);
  });
  test('缓存预算同时计算临时文件和受保护的安装包', () async {
    final root = await Directory.systemTemp.createTemp('quota');
    addTearDown(() => root.delete(recursive: true));
    final dir = await Directory('${root.path}/apk-updates').create();
    final keep = await File('${dir.path}/keep.apk').writeAsBytes([1]);
    await File('${keep.path}.leases/123.lease').create(recursive: true);
    await File('${dir.path}/other.part').writeAsBytes([1]);
    final apk = AndroidApk(
      direct: 'https://example.invalid',
      digest: '0' * 64,
      bytes: 512 * 1024 * 1024 - 1,
      version: '1.0.9',
      code: 2009,
      abi: 'arm64-v8a',
    );
    await expectLater(
      AndroidApkDownload(cache: root).download(apk, progress: (_) {}),
      throwsA(AndroidDownloadFailure.insufficientStorage),
    );
    expect(await keep.exists(), isTrue);
  });
  for (final entry in {
    Abi.androidArm64: 'arm64-v8a',
  }.entries) {
    test('数字比较与代理链接 ${entry.value}', () async {
      final calls = <String>[];
      final result = await checker((req) async {
        calls.add('${req.url}');
        return response(release('v1.0.10'));
      }, abi: entry.key).check(false);
      expect(calls, [
        'https://api.github.com/repos/baggioyfan/fqapp/releases/latest',
      ]);
      expect(result.status, UpdateStatus.available);
      expect(
        result.apk?.url,
        '$proxy$releases/v1.0.10/fqapp-v1.0.10-${entry.value}.apk',
      );
    });
  }
  test('相同版本、旧版本和异常标签不提供安装包', () async {
    for (final entry in {
      'v1.0.9': UpdateStatus.current,
      'v1.0.8': UpdateStatus.behind,
      'nightly': UpdateStatus.unverified,
    }.entries) {
      final result = await checker(
        (_) async => response(release(entry.key)),
      ).check(false);
      expect(result.status, entry.value);
      expect(result.apk, isNull);
    }
  });
  test('非官方、非发布渠道或不支持的架构不访问网络', () async {
    var calls = 0;
    Future<http.Response> fetch(http.Request _) async {
      calls++;
      return response({});
    }

    for (final check in [
      checker(fetch, repo: 'fork/fqapp'),
      checker(fetch, identity: (version: '1.0.9', code: 9, official: false)),
      checker(fetch, abi: Abi.androidX64),
      for (final c in ['ci', 'local', 'experimental'])
        checker(fetch, channel: c),
    ]) {
      expect((await check.check(true)).status, UpdateStatus.unsupported);
    }
    expect(calls, 0);
  });
  test('拒绝缺失、重复、未上传、地址错误或无摘要的资产', () async {
    for (final change in [
      'empty',
      'duplicate',
      'state',
      'size',
      'browser_download_url',
      'digest',
    ]) {
      final data = release('v1.0.10');
      final files = data['assets'] as List;
      if (change == 'empty') {
        files.clear();
      } else if (change == 'duplicate') {
        files.add(files.first);
      } else {
        files.first[change] = change == 'size' ? 0 : 'bad';
      }
      final result = await checker((_) async => response(data)).check(false);
      expect(result.apk, isNull, reason: change);
    }
  });
  test('官方响应无效时代理只提供目标提示', () async {
    for (final invalid in [
      http.Response('', 502),
      http.Response('<html>', 200),
      response({}),
      response({...release('v1.0.10'), 'draft': true}),
      response({...release('v1.0.10'), 'prerelease': true}),
      http.Response('x' * 1048577, 200),
    ]) {
      final calls = <String>[];
      final result = await checker((req) async {
        calls.add(req.url.host);
        return calls.length == 1 ? invalid : response(release('v1.0.10'));
      }).check(false);
      expect(calls, ['api.github.com', 'v6.gh-proxy.org']);
      expect(result.apk, isNull);
      expect(result.freshnessUnknown, isTrue);
    }
  });
  test('Compare 结构错误时用直连结果', () async {
    final hosts = <String>[];
    final result = await checker((req) async {
      hosts.add(req.url.host);
      final direct = req.url.host == 'api.github.com';
      if (req.url.path.contains('/compare/')) {
        return response(direct ? {'status': 'ahead'} : {'message': 'invalid'});
      }
      return response({...release('preview'), if (!direct) 'assets': []});
    }).check(true);
    expect(hosts, ['api.github.com', 'v6.gh-proxy.org', 'api.github.com']);
    expect(result.apk, isNotNull);
  });
  test('403 普通拦截、限流和重试时间分开处理', () async {
    for (final status in [403, 429]) {
      final result = await checker(
        (_) async => http.Response('', status, headers: {'retry-after': '30'}),
      ).check(false);
      expect(result.status, UpdateStatus.rateLimited);
      expect(result.retryAt, isNotNull);
    }
    final result = await checker(
      (_) async => http.Response('Cloudflare', 403),
    ).check(false);
    expect(result.status, UpdateStatus.unavailable);
  });
  test('新预览元数据按实际构建比较，无需 Compare 或中文标题', () async {
    for (final item in [
      (101, 2008, UpdateStatus.behind),
      (101, 2010, UpdateStatus.available),
    ]) {
      var calls = 0;
      final result = await checker((_) async {
        calls++;
        return response(release('preview', code: item.$2, parents: ['a' * 40]));
      }, channel: 'preview').check(true);
      expect(result.status, item.$3);
      expect(result.notes, isEmpty);
      expect(calls, 1);
    }
  });
  test('同版本预览只依据实际父提交或 Compare，运行 ID 不能决定方向', () async {
    for (final history in [true, false]) {
      final result = await checker((req) async {
        if (req.url.path.contains('/compare/')) {
          return response({'status': 'behind'});
        }
        return response(
          release('preview', parents: history ? ['c' * 40, 'a' * 40] : []),
        );
      }, channel: 'preview').check(true);
      expect(
        result.status,
        history ? UpdateStatus.available : UpdateStatus.behind,
      );
    }
  });
  test('直连重新检查绕过代理，Compare 限流保留目标和时间', () async {
    final calls = <String>[];
    final result = await checker((req) async {
      calls.add(req.url.host);
      if (calls.length == 1) return response(release('preview'));
      return http.Response('', 429, headers: {'retry-after': '60'});
    }).check(true, direct: true);
    expect(calls, ['api.github.com', 'api.github.com']);
    expect(result.status, UpdateStatus.rateLimited);
    expect(result.retryAt, isNotNull);
    expect(result.target, contains('1234567'));
  });
  test('正式版开启预览后可凭 CI 验证的祖先提交判断同版本更新', () async {
    var calls = 0;
    final result = await checker((_) async {
      calls++;
      return response(release('preview', parents: ['a' * 40]));
    }).check(true);
    expect(result.status, UpdateStatus.available);
    expect(calls, 1);
    expect(result.apk?.url, contains('/preview/'));
  });
  testWidgets('官方请求超过五秒仍可确认更新，整个检查受截止时间限制', (tester) async {
    final calls = <String>[];
    final check = checker((req) async {
      calls.add(req.url.host);
      if (calls.length == 1) {
        await Future<void>.delayed(const Duration(seconds: 6));
        return response(release('preview'));
      }
      return Completer<http.Response>().future;
    });
    final operation = check.check(true);
    await tester.pump();
    await tester.pump(const Duration(seconds: 6));
    expect(calls, ['api.github.com', 'v6.gh-proxy.org']);
    await tester.pump(const Duration(seconds: 5));
    expect(calls.length, 3);
    await tester.pump(const Duration(seconds: 4));
    final result = await operation;
    expect(result.status, UpdateStatus.unverified);
    expect(result.target, contains('1234567'));
    await tester.pump(const Duration(seconds: 15));
  });
  test('正式版相同版本名按 ABI 独立比较 versionCode', () async {
    final result = await checker(
      (_) async => response(release('v1.0.9', code: 2010)),
    ).check(false);
    expect(result.apk?.code, 2010);
  });
  test('复用当前 Android 构建时不误报', () async {
    var calls = 0;
    final result = await checker((_) async {
      calls++;
      return response(release('preview', revision: 'a' * 40));
    }, channel: 'preview').check(true);
    expect(result.status, UpdateStatus.current);
    expect(calls, 1);
  });
  test('两种渠道直连成功时跳过代理清单', () async {
    for (final preview in [true, false]) {
      final result = await checker((req) async {
        expect(req.headers['Cache-Control'], 'no-cache');
        final proxy = req.url.host != 'api.github.com';
        return response(
          release(
            preview
                ? 'preview'
                : proxy
                ? 'v1.0.9'
                : 'v1.0.10',
            revision: proxy ? 'a' * 40 : remote,
            parents: proxy ? [] : ['a' * 40],
          ),
        );
      }).check(preview);
      expect(result.status, UpdateStatus.available);
    }
  });
  test('官方元数据优先，失败时保留代理目标但不提供过期下载', () async {
    for (final valid in [true, false]) {
      final result = await checker((req) async {
        if (req.url.host != 'api.github.com') {
          return response(release('v1.0.10'));
        }
        return valid
            ? response(release('v1.0.11'))
            : http.Response('invalid', 200);
      }).check(false);
      expect(result.target, contains(valid ? '1.0.11' : '1.0.10'));
      expect(result.freshnessUnknown, !valid);
      expect(result.apk?.version, valid ? '1.0.11' : null);
    }
  });
  test('长校验报告之后仍能显示更新日志', () async {
    final data = release('v1.0.10');
    data['body'] =
        "${data['body']}\nSHA256SUMS ${'x' * 20000}\n## What's Changed\n修复播放";
    final result = await checker((_) async => response(data)).check(false);
    expect(result.notes, '修复播放');
  });
  test('代理无法确认新鲜度时不显示最新，同提交更高版本码可更新', () async {
    final stale = await checker(
      (req) async => req.url.host == 'api.github.com'
          ? http.Response('', 503)
          : response(release('v1.0.9')),
    ).check(false);
    expect(stale.freshnessUnknown, isTrue);
    final rebuilt = await checker(
      (_) async => response(release('preview', revision: 'a' * 40, code: 2010)),
    ).check(true);
    expect(rebuilt.status, UpdateStatus.available);
  });
  test('预览使用完整 Android 提交，Compare 异常时保留目标但不自动升级', () async {
    for (final item in {
      'ahead': UpdateStatus.available,
      'behind': UpdateStatus.behind,
      'identical': UpdateStatus.current,
      'diverged': UpdateStatus.unverified,
      'blocked': UpdateStatus.unverified,
    }.entries) {
      final paths = <String>[];
      final result = await checker((req) async {
        paths.add(req.url.path);
        if (req.url.path.endsWith('/tags/preview')) {
          return response(release('preview'));
        }
        if (item.key == 'blocked') return http.Response('Cloudflare', 403);
        return response({'status': item.key});
      }).check(true);
      expect(paths.first, endsWith('/tags/preview'));
      expect(paths.last, endsWith('...$remote'));
      expect(result.status, item.value);
      expect(result.target, contains('1234567'));
      expect(result.apk != null, item.key == 'ahead');
    }
  });
  test('检查中合并重复请求，取消后不启动回退', () async {
    var calls = 0;
    final pending = Completer<http.Response>();
    final check = checker((_) async {
      calls++;
      return pending.future;
    });
    final first = check.check(false);
    expect(identical(first, check.check(false)), isTrue);
    await Future<void>.delayed(Duration.zero);
    check.cancel();
    pending.complete(http.Response('', 502));
    await first;
    expect(calls, 1);
  });
  test('代理下载、直连、摘要不符和取消均不留下半包', () async {
    final dir = await Directory.systemTemp.createTemp('fq-update');
    addTearDown(() => dir.delete(recursive: true));
    final apk = (await checker(
      (_) async => response(release('v1.0.10')),
    ).check(false)).apk!;
    for (final mode in ['bad', 'cancel', 'proxy', 'direct']) {
      late String url;
      final task = AndroidApkDownload(
        cache: dir,
        client: MockClient((req) async {
          url = req.url.toString();
          return http.Response.bytes(
            mode == 'bad' ? bytes.reversed.toList() : bytes,
            200,
          );
        }),
      );
      final operation = task.download(
        apk,
        direct: mode == 'direct',
        progress: (_) {
          if (mode == 'cancel') task.cancel();
        },
      );
      if (mode == 'bad' || mode == 'cancel') {
        await expectLater(operation, throwsA(isA<Exception>()));
      } else {
        final file = await operation;
        expect(await file.readAsBytes(), bytes);
        await file.delete();
      }
      expect(url, mode == 'direct' ? apk.direct : apk.url);
      expect(dir.listSync(recursive: true).whereType<File>(), isEmpty);
    }
  });
}
