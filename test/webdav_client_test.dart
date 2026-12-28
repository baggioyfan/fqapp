import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import 'package:fqapp/services/webdav_client.dart';
import 'package:fqapp/services/webdav_config.dart';

/// A WebDAV server with only the four methods the client uses.
///
/// It records what it was asked for, so the headers and bodies the client sends
/// can be asserted, and it can be told to misbehave the ways real servers do.
class _FakeServer {
  late final HttpServer _server;
  final methods = <String>[];
  final headers = <String, Map<String, String>>{};
  final files = <String, List<int>>{};
  final errors = <String>[];

  bool collectionExists = true;
  bool allowCreate = true;
  bool allowCreateFile = true;
  bool requireCredentials = true;
  int? forcedStatus;
  String? forcedBody;
  String? redirectLocation;
  int largeBodyBytes = 0;
  String? propfindBody;
  Uint8List lastPutBody = Uint8List(0);

  /// 每个路径当前的 ETag。真实服务端（坚果云）把它当内容指纹：同一内容
  /// 同一个值，内容变了值就变了。这里用递增计数模拟同样的事实。
  final etags = <String, String>{};
  var _etagCounter = 0;

  String _nextEtag() => 'etag-${++_etagCounter}';

  /// PUT 是否因为 `If-Match` 不匹配被拒 —— 用来断言「条件写真的发出去了」。
  int rejectedByIfMatch = 0;

  /// 让某个方法的前 [failTimes] 次请求回 503，模拟上游抖一下就好。
  /// [failMethod] 为 null 时对所有方法生效。
  String? failMethod;
  int failTimes = 0;

  /// 真实坚果云在 PUT 响应里不给 ETag；打开这个开关才模拟「会回 ETag」的服务端。
  bool sendEtagOnPut = false;

  static final credentials =
      'Basic ${base64Encode(utf8.encode('reader:secret'))}';

  Future<void> start() async {
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server.listen((request) async {
      try {
        await _handle(request);
      } catch (error) {
        // Refusing an oversized response closes the socket mid-write, which
        // the server sees as an error; that is the expected path there.
        errors.add('$error');
      }
    });
  }

  Future<void> stop() => _server.close(force: true);

  String get origin => 'http://127.0.0.1:${_server.port}';

  /// 当前打开着的 TCP 连接数。用来验证「复用一个 client 不会重复握手」。
  int get connections => _server.connectionsInfo().total;

  String get path => '/dav/fqapp-sync.json';

  Future<void> _handle(HttpRequest request) async {
    final response = request.response;
    methods.add(request.method);
    final recorded = <String, String>{};
    for (final name in [
      'authorization',
      'depth',
      'content-type',
      'if-match',
      'destination',
      // 传输层压缩会把强 ETag 弱化，条件写靠这条头保住版本判断。
      'accept-encoding',
    ]) {
      final value = request.headers.value(name);
      if (value != null) recorded[name] = value;
    }
    headers[request.method] = recorded;
    if (redirectLocation case final location?) {
      response.statusCode = 301;
      response.headers.set('location', location);
      await response.close();
      return;
    }
    if (requireCredentials &&
        request.headers.value('authorization') != credentials) {
      response.statusCode = 401;
      await response.close();
      return;
    }
    if (forcedStatus case final status?) {
      response.statusCode = status;
      final body = forcedBody;
      if (body != null) response.write(body);
      await response.close();
      return;
    }
    if (failTimes > 0 && (failMethod == null || failMethod == request.method)) {
      failTimes--;
      response.statusCode = 503;
      await response.close();
      return;
    }
    if (request.method == 'PROPFIND') {
      propfindBody = await utf8.decoder.bind(request).join();
      if (request.uri.path == path) {
        // 针对快照文件本身的 PROPFIND：时间戳 + ETag + 大小，正文里给全。
        final bytes = files[request.uri.path];
        if (bytes == null) {
          response.statusCode = 404;
        } else {
          final tag = etags[request.uri.path] ??= _nextEtag();
          response.statusCode = 207;
          response.headers.contentType = ContentType(
            'application',
            'xml',
            charset: 'utf-8',
          );
          response.write(
            '<?xml version="1.0" encoding="utf-8"?>'
            '<d:multistatus xmlns:d="DAV:"><d:response><d:propstat><d:prop>'
            '<d:getetag>$tag</d:getetag>'
            '<d:getlastmodified>'
            '${HttpDate.format(DateTime.utc(2026, 1, 2, 3, 4, 5))}'
            '</d:getlastmodified>'
            '<d:getcontentlength>${bytes.length}</d:getcontentlength>'
            '<d:resourcetype/>'
            '</d:prop></d:propstat></d:response></d:multistatus>',
          );
        }
      } else if (largeBodyBytes > 0) {
        response.statusCode = 207;
        response.add(Uint8List(largeBodyBytes));
      } else {
        response.statusCode = collectionExists ? 207 : 404;
      }
    } else if (request.method == 'MKCOL') {
      if (allowCreate) {
        collectionExists = true;
        response.statusCode = 201;
      } else {
        response.statusCode = 403;
      }
    } else if (request.method == 'GET') {
      final bytes = files[request.uri.path];
      if (bytes == null) {
        response.statusCode = 404;
      } else {
        response.statusCode = 200;
        response.headers.set(
          'last-modified',
          HttpDate.format(DateTime.utc(2026, 1, 2, 3, 4, 5)),
        );
        response.add(bytes);
      }
    } else if (request.method == 'PUT') {
      final builder = BytesBuilder(copy: false);
      await for (final chunk in request) {
        builder.add(chunk);
      }
      lastPutBody = builder.takeBytes();
      final ifMatch = request.headers.value('if-match');
      final current = etags[request.uri.path];
      if (!allowCreateFile) {
        // What Nutstore answers for a PUT that would create a file at its
        // WebDAV root: the collection exists, the file is still refused.
        response.statusCode = 404;
      } else if (ifMatch != null && current != null && ifMatch != current) {
        // 条件写被拒：客户端读到的版本已经不是最新。目标文件保持原样，
        // 这正是「另一台设备的改动不会被盖掉」的全部机制。
        rejectedByIfMatch++;
        response.statusCode = 412;
      } else {
        files[request.uri.path] = lastPutBody;
        final tag = _nextEtag();
        etags[request.uri.path] = tag;
        response.statusCode = 201;
        // 坚果云不回 ETag 头；默认也不回，只有显式打开时才给，用来覆盖
        // 「服务端主动告知新版本」那条分支。
        if (sendEtagOnPut) response.headers.set('etag', tag);
      }
    } else if (request.method == 'MOVE') {
      final source = files[request.uri.path];
      final destination = request.headers.value('destination');
      if (source == null) {
        response.statusCode = 404;
      } else if (destination == null) {
        response.statusCode = 400;
      } else {
        final target = Uri.parse(destination).path;
        // 坚果云的真实行为：目标已存在一律 409，`Overwrite: T` 不认。
        // 三步替换之所以是「先删 .bak、再把主文件挪过去」，就是因为这一点。
        if (files[target] != null) {
          response.statusCode = 409;
        } else {
          files[target] = source;
          etags[target] = _nextEtag();
          files.remove(request.uri.path);
          etags.remove(request.uri.path);
          response.statusCode = 201;
        }
      }
    } else if (request.method == 'DELETE') {
      if (files.remove(request.uri.path) == null) {
        response.statusCode = 404;
      } else {
        etags.remove(request.uri.path);
        response.statusCode = 204;
      }
    } else {
      response.statusCode = 405;
    }
    await response.close();
  }
}

/// 头发回来了、正文一个字节都不来的连接。
///
/// 用真 `HttpServer` 摆出这个状态要赌「不写正文也不关响应」能被稳定复现，
/// 而这里要测的恰恰是客户端自己有没有读超时 —— 直接给一条只发头、不发正文
/// 的流，比赌服务端行为可靠得多。
class _SilentClient extends http.BaseClient {
  final _body = StreamController<List<int>>();

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async =>
      http.StreamedResponse(
        _body.stream,
        200,
        headers: const {'content-length': '4096'},
        request: request,
      );

  Future<void> dispose() => _body.close();
}

void main() {
  late _FakeServer server;

  setUp(() async {
    server = _FakeServer();
    await server.start();
  });

  tearDown(() => server.stop());

  WebdavConfig configFor({
    String username = 'reader',
    String fileName = 'fqapp-sync.json',
  }) => WebdavConfig(
    collectionUrl: '${server.origin}/dav/',
    username: username,
    fileName: fileName,
  );

  WebdavClient clientFor({
    String password = 'secret',
    http.Client? client,
    Duration readIdleTimeout = WebdavClient.defaultReadIdleTimeout,
    Duration readDeadline = WebdavClient.defaultReadDeadline,
  }) {
    final webdav = WebdavClient(
      config: configFor(),
      password: password,
      client: client,
      timeout: const Duration(seconds: 5),
      readIdleTimeout: readIdleTimeout,
      readDeadline: readDeadline,
    );
    // Left open, an idle connection outlives the assertions it belongs to.
    addTearDown(webdav.close);
    return webdav;
  }

  group('collection', () {
    test('accepts an existing collection', () async {
      await clientFor().ensureCollection();
      expect(server.methods, ['PROPFIND']);
      expect(server.headers['PROPFIND']!['depth'], '0');
      expect(server.propfindBody, contains('propfind'));
      expect(server.propfindBody, contains('DAV:'));
      // 坚果云在 prop 里少了 resourcetype 就完全不返回 getetag，而且不报错 ——
      // 客户端只会安静地退化成无保护写入。这条断言把它钉住。
      expect(server.propfindBody, contains('getetag'));
      expect(server.propfindBody, contains('resourcetype'));
      expect(
        server.headers['PROPFIND']!['authorization'],
        _FakeServer.credentials,
      );
    });

    test('creates a collection that is not there yet', () async {
      server.collectionExists = false;
      await clientFor().ensureCollection();
      expect(server.methods, ['PROPFIND', 'MKCOL']);
      expect(server.collectionExists, isTrue);
    });

    test('reports a server that does not speak WebDAV', () async {
      server.forcedStatus = 405;
      await expectLater(
        clientFor().ensureCollection(),
        throwsA(
          isA<WebdavException>().having(
            (error) => error.message,
            'message',
            contains('不支持 WebDAV'),
          ),
        ),
      );
    });

    test('reports a refused directory creation', () async {
      server.collectionExists = false;
      server.allowCreate = false;
      await expectLater(
        clientFor().ensureCollection(),
        throwsA(
          isA<WebdavException>().having(
            (error) => error.message,
            'message',
            contains('拒绝访问'),
          ),
        ),
      );
    });

    test('sends no credentials when the account is empty', () async {
      server.requireCredentials = false;
      final client = WebdavClient(
        config: configFor(username: ''),
        password: '',
        timeout: const Duration(seconds: 5),
      );
      addTearDown(client.close);
      await client.ensureCollection();
      expect(server.headers['PROPFIND']!.containsKey('authorization'), isFalse);
    });
  });

  group('credentials', () {
    test('a wrong password is reported as an authentication failure', () async {
      await expectLater(
        clientFor(password: 'wrong').ensureCollection(),
        throwsA(
          isA<WebdavException>()
              .having((error) => error.statusCode, 'statusCode', 401)
              .having((error) => error.message, 'message', contains('认证失败')),
        ),
      );
    });
  });

  group('snapshot file', () {
    test('download reports a missing file as absent', () async {
      expect(await clientFor().download(), isNull);
      expect(server.methods, ['GET']);
    });

    test('download returns the bytes and the server timestamp', () async {
      server.files[server.path] = utf8.encode(
        '{"format":"fqapp.library-backup"}',
      );
      final remote = await clientFor().download();
      expect(remote, isNotNull);
      expect(utf8.decode(remote!.bytes), '{"format":"fqapp.library-backup"}');
      expect(remote.modified, DateTime.utc(2026, 1, 2, 3, 4, 5));
    });

    test('remoteFile reads the version without downloading the body', () async {
      // 打开应用时的检查只该问一句「是哪一版」，不该把整份备份拉下来。
      server.files[server.path] = utf8.encode('{"version":3}');
      final remote = await clientFor().remoteFile();
      expect(remote, isNotNull);
      expect(remote!.etag, 'etag-1');
      expect(remote.versionKey, 'etag-1');
      expect(remote.size, '{"version":3}'.length);
      expect(remote.modified, DateTime.utc(2026, 1, 2, 3, 4, 5));
      expect(server.methods, ['PROPFIND']);
      expect(server.methods, isNot(contains('GET')));
    });

    test('remoteFile reports a missing file as absent', () async {
      expect(await clientFor().remoteFile(), isNull);
      expect(server.methods, ['PROPFIND']);
    });

    test('upload sends the snapshot the server then stores', () async {
      final bytes = Uint8List.fromList(utf8.encode('{"version":2}'));
      await clientFor().upload(bytes);
      expect(server.lastPutBody, bytes);
      expect(server.files[server.path], bytes);
      expect(
        server.headers['PUT']!['content-type'],
        contains('application/json'),
      );
    });

    test('a server that refuses a file here points at the folder', () async {
      // The collection exists and the credentials are accepted, so the 404 is
      // about where the file would go. Nutstore answers exactly this for a PUT
      // at its WebDAV root, and the message has to name the fix rather than
      // leave the user re-checking a password that is already correct.
      server.allowCreateFile = false;
      await expectLater(
        clientFor().upload(Uint8List.fromList(utf8.encode('{"version":2}'))),
        throwsA(
          isA<WebdavException>()
              .having((error) => error.statusCode, 'statusCode', 404)
              .having((error) => error.message, 'message', contains('坚果云'))
              // The refused address travels with the advice, so the root of
              // the drive is visible as the cause without reading a log.
              .having(
                (error) => error.message,
                'message',
                contains('${server.origin}${server.path}'),
              ),
        ),
      );
    });

    test('an oversized response is refused instead of buffered', () async {
      server.largeBodyBytes = 300 * 1024;
      await expectLater(
        clientFor().ensureCollection(),
        throwsA(
          isA<WebdavException>().having(
            (error) => error.message,
            'message',
            contains('已停止读取'),
          ),
        ),
      );
    });

    test(
      'a body that stalls is abandoned instead of hanging forever',
      () async {
        // 服务器把响应头发完就沉默。没有自己的读超时，这条请求会永远挂着，
        // 而同步队列是串行的 —— 之后每一次同步都排在它后面，页面上只剩转圈。
        final silent = _SilentClient();
        addTearDown(silent.dispose);
        await expectLater(
          clientFor(
            client: silent,
            readIdleTimeout: const Duration(milliseconds: 150),
          ).remoteFile(),
          throwsA(
            isA<WebdavException>().having(
              (error) => error.message,
              'message',
              contains('没有返回数据'),
            ),
          ),
        );
      },
    );

    test('a body that drips too slowly hits the read deadline', () async {
      // 每块都不超时，但整段拖得太久：分块计时发现不了，只有总时长能。
      final silent = _SilentClient();
      addTearDown(silent.dispose);
      await expectLater(
        clientFor(
          client: silent,
          readIdleTimeout: const Duration(seconds: 30),
          readDeadline: const Duration(milliseconds: 150),
        ).remoteFile(),
        throwsA(
          isA<WebdavException>().having(
            (error) => error.message,
            'message',
            contains('仍未完成'),
          ),
        ),
      );
    });
  });

  group('transient retry', () {
    Uint8List body(String text) => Uint8List.fromList(utf8.encode(text));

    test('a 503 is retried once instead of failing the sync', () async {
      // 弱网上游抖一下就够了：不重发的话用户看到的是「同步失败」，
      // 实际下一次尝试就会成功。
      server.files[server.path] = body('{"v":1}');
      server.failTimes = 1;

      final file = await clientFor().remoteFile();

      expect(file, isNotNull);
      expect(server.methods.where((method) => method == 'PROPFIND').length, 2);
    });

    test('a 412 is not retried', () async {
      // 412 的意思是「别人先写了」，重发同一份字节只会再拿一次 412；
      // 处理它的是上层「重新读、重新合并」，不是这里。
      server.files[server.path] = body('{"v":1}');
      server.forcedStatus = 412;

      await expectLater(
        clientFor().upload(body('{"v":2}')),
        throwsA(
          isA<WebdavException>().having(
            (error) => error.statusCode,
            'statusCode',
            412,
          ),
        ),
      );
      expect(server.methods.where((method) => method == 'PUT').length, 1);
    });

    test('a 503 on MOVE is not replayed', () async {
      // MOVE 不幂等：重发一次会拿到 404（源已经挪走），把「其实成功了」
      // 报成失败。宁可让它失败一次。
      server.files[server.path] = body('{"v":1}');
      server.failMethod = 'MOVE';
      server.failTimes = 1;

      await expectLater(
        clientFor().move(to: 'fqapp-sync.json.bak'),
        throwsA(isA<WebdavException>()),
      );
      expect(server.methods.where((method) => method == 'MOVE').length, 1);
    });

    test('两个 client 共用一个连接时不会握手两次', () async {
      // 这就是 WebdavSyncService 复用一个 http.Client 的理由：热路径一共才
      // 三个往返，而每建一次 client 都要重做一次 TCP + TLS 握手。
      server.files[server.path] = body('{"v":1}');
      final shared = http.Client();
      addTearDown(shared.close);

      await WebdavClient(
        config: configFor(),
        password: 'secret',
        client: shared,
      ).remoteFile();
      await WebdavClient(
        config: configFor(),
        password: 'secret',
        client: shared,
      ).remoteFile();

      expect(server.connections, 1, reason: '第二次请求应复用同一条连接');
    });
  });

  group('error kinds', () {
    Uint8List body(String text) => Uint8List.fromList(utf8.encode(text));

    test('a 401 is an auth failure that retrying cannot fix', () async {
      // 页面靠这个决定要不要摆「重试」：密码错了，点一百次也一样。
      server.forcedStatus = 401;

      await expectLater(
        clientFor().remoteFile(),
        throwsA(
          isA<WebdavException>()
              .having((error) => error.kind, 'kind', WebdavErrorKind.auth)
              .having((error) => error.canRetry, 'canRetry', isFalse),
        ),
      );
    });

    test('a 507 is a quota failure, not a network one', () async {
      server.forcedStatus = 507;

      await expectLater(
        clientFor().upload(body('{}')),
        throwsA(
          isA<WebdavException>()
              .having((error) => error.kind, 'kind', WebdavErrorKind.quota)
              .having((error) => error.canRetry, 'canRetry', isFalse),
        ),
      );
    });

    test('a 412 is worth another manual attempt', () async {
      server.files[server.path] = body('{"v":1}');
      server.forcedStatus = 412;

      await expectLater(
        clientFor().upload(body('{"v":2}')),
        throwsA(
          isA<WebdavException>()
              .having((error) => error.kind, 'kind', WebdavErrorKind.conflict)
              .having((error) => error.canRetry, 'canRetry', isTrue),
        ),
      );
    });

    test('a plain 403 is still a permission problem', () async {
      server.forcedStatus = 403;
      server.forcedBody =
          '<d:error xmlns:d="DAV:"><s:exception xmlns:s="http://ns.example/"/>'
          '</d:error>';

      await expectLater(
        clientFor().upload(body('{}')),
        throwsA(
          isA<WebdavException>()
              .having((error) => error.kind, 'kind', WebdavErrorKind.permission)
              .having(
                (error) => error.message,
                'message',
                contains('请确认该账号对该目录有读写权限'),
              )
              .having((error) => error.canRetry, 'canRetry', isFalse),
        ),
      );
    });

    test('a 403 TrafficRateExhausted names the upload quota with its numbers', () async {
      // 坚果云上传流量用完也回 403，但正文里写了 TrafficRateExhausted 与
      // 剩余/所需字节；不能再说成「没有目录权限」。
      server.forcedStatus = 403;
      server.forcedBody =
          '<d:error xmlns:d="DAV:" xmlns:s="http://ns.example/">'
          '<s:exception>TrafficRateExhausted</s:exception>'
          '<s:message>The upstream traffic rate is exhausted. '
          'The free rate is 28862 while you want to consume 109600</s:message>'
          '</d:error>';

      await expectLater(
        clientFor().upload(body('{}')),
        throwsA(
          isA<WebdavException>()
              .having(
                (error) => error.kind,
                'kind',
                WebdavErrorKind.trafficQuota,
              )
              .having(
                (error) => error.message,
                'message',
                allOf(
                  contains('坚果云本月上传流量已用完'),
                  contains('28862'),
                  contains('109600'),
                ),
              )
              .having((error) => error.canRetry, 'canRetry', isFalse),
        ),
      );
    });

    test('a 503 that survives the replay stays retryable', () async {
      // 自动重发一次仍失败，说明上游还在抖 —— 页面上再点一次仍然有意义。
      server.failTimes = 2;

      await expectLater(
        clientFor().remoteFile(),
        throwsA(
          isA<WebdavException>()
              .having((error) => error.kind, 'kind', WebdavErrorKind.protocol)
              .having((error) => error.canRetry, 'canRetry', isTrue),
        ),
      );
    });
  });

  group('conditional write', () {
    Uint8List body(String text) => Uint8List.fromList(utf8.encode(text));

    test('sends the version it read as If-Match, verbatim', () async {
      // 原样透传：坚果云只认裸 token，按 RFC 补引号会一律 412。
      server.files[server.path] = body('{"v":1}');
      final tag = (await clientFor().remoteFile())!.versionKey!;

      await clientFor().upload(body('{"v":2}'), ifMatch: tag);

      expect(server.headers['PUT']!['if-match'], tag);
      expect(server.headers['PUT']!['if-match'], isNot(startsWith('"')));
    });

    test('asks for an uncompressed body so the ETag stays strong', () async {
      // 压缩代理会把强 ETag 弱化成 `W/"…"`，而 If-Match 只接受强校验：
      // 一旦被弱化，条件写就永远是 412。这条头是版本判断的前提。
      server.files[server.path] = body('{"v":1}');

      await clientFor().upload(body('{"v":2}'));

      expect(server.headers['PUT']!['accept-encoding'], 'identity');
    });

    test('never sends a weak validator as If-Match', () async {
      // 有些服务端天生只给弱标签。拿它去问 If-Match 会被永远拒成 412，
      // 所以宁可退成无条件写：合并是并集语义，最坏多读一次，而不是
      // 一辈子写不上去。
      server.files[server.path] = body('{"v":1}');

      await clientFor().upload(body('{"v":2}'), ifMatch: 'W/"etag-1"');

      expect(server.headers['PUT']!.containsKey('if-match'), isFalse);
      expect(server.rejectedByIfMatch, 0);
      expect(server.files[server.path], body('{"v":2}'));
    });

    test(
      'an outdated version is refused with 412 and changes nothing',
      () async {
        server.files[server.path] = body('{"v":1}');
        final stale = (await clientFor().remoteFile())!.versionKey!;

        // 另一台设备先写了一版：云端内容与版本都前进了。
        await clientFor().upload(body('{"v":2}'));
        final before = server.files[server.path]!;

        await expectLater(
          clientFor().upload(body('{"v":3}'), ifMatch: stale),
          throwsA(
            isA<WebdavException>()
                .having((error) => error.statusCode, 'statusCode', 412)
                .having(
                  (error) => error.message,
                  'message',
                  contains('已被其它设备更新'),
                ),
          ),
        );

        expect(server.rejectedByIfMatch, 1);
        expect(server.files[server.path], before, reason: '被拒的写不能落盘');
      },
    );

    test('the current version is accepted', () async {
      server.files[server.path] = body('{"v":1}');
      final tag = (await clientFor().remoteFile())!.versionKey!;

      await clientFor().upload(body('{"v":2}'), ifMatch: tag);

      expect(server.rejectedByIfMatch, 0);
      expect(server.files[server.path], body('{"v":2}'));
    });

    test('returns the new version when the server sends one', () async {
      server.sendEtagOnPut = true;

      final returned = await clientFor().upload(body('{"v":1}'));

      expect(returned, isNotNull);
      expect(returned, server.etags[server.path]);
    });

    test('returns null when the server sends no ETag on PUT', () async {
      // 坚果云就是这样：写完必须回读一次才知道新版本，调用方据此决定。
      expect(await clientFor().upload(body('{"v":1}')), isNull);
    });

    test('uploads without If-Match when the caller has no version', () async {
      await clientFor().upload(body('{"v":1}'));
      expect(server.headers['PUT']!.containsKey('if-match'), isFalse);
    });
  });

  group('rename and delete', () {
    Uint8List body(String text) => Uint8List.fromList(utf8.encode(text));

    test('move renames the file and removes the source', () async {
      server.files[server.path] = body('payload');

      await clientFor().move(from: null, to: 'fqapp-sync.json.bak');

      expect(server.files[server.path], isNull);
      expect(server.files['/dav/fqapp-sync.json.bak'], body('payload'));
      expect(
        server.headers['MOVE']!['destination'],
        endsWith('/dav/fqapp-sync.json.bak'),
      );
    });

    test(
      'move onto an existing file is refused, not silently merged',
      () async {
        // 坚果云回 409，Overwrite 头不认。三步替换必须先删掉上一轮的 .bak，
        // 否则每次同步都会在这里失败。
        server.files[server.path] = body('current');
        server.files['/dav/fqapp-sync.json.bak'] = body('stale');

        await expectLater(
          clientFor().move(from: null, to: 'fqapp-sync.json.bak'),
          throwsA(
            isA<WebdavException>().having(
              (error) => error.message,
              'message',
              contains('目标文件已存在'),
            ),
          ),
        );
        expect(server.files[server.path], body('current'), reason: '源文件不该动');
      },
    );

    test('delete removes the file and tolerates a missing one', () async {
      server.files['/dav/fqapp-sync.json.tmp'] = body('junk');

      await clientFor().delete(name: 'fqapp-sync.json.tmp');
      expect(server.files['/dav/fqapp-sync.json.tmp'], isNull);

      // 重试或另一台设备先删了：404 不该变成失败。
      await expectLater(
        clientFor().delete(name: 'fqapp-sync.json.tmp'),
        completes,
      );
    });
  });

  group('redirects', () {
    test('are reported with the target instead of being followed', () async {
      // Following a 301 replays PUT as another method, which would look like a
      // successful upload; the message has to name the address to use.
      server.redirectLocation = 'https://dav.example.com/dav/';
      await expectLater(
        clientFor().download(),
        throwsA(
          isA<WebdavException>()
              .having((error) => error.message, 'message', contains('跳转'))
              .having(
                (error) => error.message,
                'message',
                contains('https://dav.example.com/dav/'),
              ),
        ),
      );
      expect(server.methods, ['GET']);
    });
  });
}
