import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/library_backup.dart';
import 'package:fqapp/models/media_item.dart';
import 'package:fqapp/models/progress_shard.dart';
import 'package:fqapp/models/sync_payload_codec.dart';
import 'package:fqapp/services/library_backup_service.dart';
import 'package:fqapp/services/library_store.dart';
import 'package:fqapp/services/shelf_store.dart';
import 'package:fqapp/services/webdav_auto_sync.dart';
import 'package:fqapp/services/webdav_client.dart';
import 'package:fqapp/services/webdav_config.dart';
import 'package:fqapp/services/webdav_sync_service.dart';

/// 云同步瘦身：封面 URL 不进同步文件、已看集只带最近 5 天、gzip 压缩、
/// 上传流量用完（坚果云 403 TrafficRateExhausted）时明确提示并暂停自动同步。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const config = WebdavConfig(
    collectionUrl: 'https://dav.example.com/dav/',
    username: 'reader',
    fileName: 'fqapp-sync.json',
  );

  late Directory directory;
  final library = LibraryStore.instance;
  final shelf = ShelfStore.instance;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    directory = await Directory.systemTemp.createTemp('fqapp-sync-compact-');
    Hive.init(directory.path);
    await library.init();
    await shelf.init();
  });

  tearDown(() async {
    await Hive.close();
    await directory.delete(recursive: true);
  });

  test('同步快照剔除封面 URL，已看集只保留最近 5 天', () async {
    final now = DateTime(2026, 12, 28, 12);
    final old = now.subtract(const Duration(days: 6)).millisecondsSinceEpoch;
    final recent = now
        .subtract(const Duration(days: 1))
        .millisecondsSinceEpoch;
    final backup = LibraryBackup.capture(
      shelf: [
        ShelfRecord(
          item: _item('s1', cover: 'https://cdn.example.com/cover.jpg?sig=abc'),
          addedAt: DateTime(2026, 12, 1),
        ),
      ],
      history: const [],
      watched: {
        'drama-old': {'ep-old': old},
        'drama-mix': {'ep-old': old, 'ep-new': recent},
        'drama-legacy': {'ep-legacy': 0},
      },
      daily: const {},
      books: const [],
      searchHistory: const [],
    );

    final sync = backup.forSync(now);
    expect(sync.shelf.single.item.cover, '');
    expect(sync.watched.keys, unorderedEquals(['drama-mix', 'drama-legacy']));
    expect(sync.watched['drama-mix']!.keys, ['ep-new']);
    expect(sync.watched['drama-legacy']!.keys, ['ep-legacy']);
    // 原对象不动：手动导出仍是完整备份（封面与全部已看集都在）。
    expect(backup.shelf.single.item.cover, isNotEmpty);
    expect(backup.watched.keys, contains('drama-old'));
    final manual = backup.encode();
    expect(isGzipPayload(manual), isFalse);
    expect(String.fromCharCodes(manual), contains('cdn.example.com'));

    final bytes = sync.encode(includeHistory: false, compress: true);
    expect(isGzipPayload(bytes), isTrue);
    // 压缩后的字节里不该再出现封面地址原文。
    final packedText = String.fromCharCodes(bytes);
    expect(packedText.contains('cdn.example.com'), isFalse);

    final decoded = LibraryBackup.decode(bytes);
    expect(decoded.shelf.single.item.cover, '');
    expect(decoded.watched.keys, unorderedEquals(['drama-mix', 'drama-legacy']));
    expect(decoded.watched['drama-mix']!.keys, ['ep-new']);
    expect(decoded.watched.containsKey('drama-old'), isFalse);
  });

  test('进度分片 gzip 压缩且不带封面 URL', () {
    final shard = ProgressShard.capture([
      {
        'id': 'p1',
        'kind': 'book',
        'title': '书',
        'cover': 'https://cdn.example.com/history.jpg?sig=1',
        'time': 1000,
        'episode': 2,
        'progress': 0.3,
      },
    ]);
    final bytes = shard.encode();
    expect(isGzipPayload(bytes), isTrue);
    final plain = uncompressPayload(
      bytes,
      maxBytes: ProgressShard.maxBytes,
      tooLargeMessage: '进度文件超过 8 MB',
    );
    expect(String.fromCharCodes(plain).contains('cdn.example.com'), isFalse);

    final decoded = ProgressShard.decode(bytes);
    expect(decoded.history.single['cover'], '');
    expect(decoded.history.single['episode'], 2);
  });

  test('合并无封面的同步记录时保留本机封面', () async {
    await shelf.add(
      _item('book-1', cover: 'https://local.example.com/cover.jpg'),
    );
    final service = LibraryBackupService();
    final cloud = LibraryBackup.capture(
      shelf: [
        ShelfRecord(
          item: _item('book-1', cover: ''),
          addedAt: DateTime(2026, 12, 20),
        ),
      ],
      history: const [],
      watched: const {},
      daily: const {},
      books: const [],
      searchHistory: const [],
    );
    await service.restore(cloud);
    expect(
      shelf.records().single.item.cover,
      'https://local.example.com/cover.jpg',
    );

    await library.addHistory({
      'id': 'book-1',
      'kind': 'book',
      'title': '本机标题',
      'cover': 'https://local.example.com/history.jpg',
      'time': 1000,
      'episode': 1,
      'progress': 0.1,
    });
    await service.restoreHistory([
      {
        'id': 'book-1',
        'kind': 'book',
        'title': '云端标题',
        'cover': '',
        'time': 5000,
        'episode': 4,
        'progress': 0.5,
      },
    ]);
    final entry = await library.historyEntry('book-1');
    expect(entry!['episode'], 4);
    expect(entry['cover'], 'https://local.example.com/history.jpg');
  });

  test('解压有上限，损坏的压缩数据报格式错误', () {
    final packed = gzipPayload(
      Uint8List.fromList(List.filled(200, 0x20)),
    );
    expect(isGzipPayload(packed), isTrue);
    expect(
      () => uncompressPayload(
        packed,
        maxBytes: 16,
        tooLargeMessage: '文件超过 16 MB',
      ),
      throwsA(
        isA<FormatException>().having(
          (error) => error.message,
          'message',
          contains('16 MB'),
        ),
      ),
    );
    final corrupt = Uint8List.fromList([0x1f, 0x8b, 1, 2, 3, 4, 5]);
    expect(
      () => uncompressPayload(
        corrupt,
        maxBytes: 1024,
        tooLargeMessage: '文件超过 16 MB',
      ),
      throwsA(isA<FormatException>()),
    );
  });

  test('上传流量用完时暂停后台同步，成功同步后解除', () async {
    await WebdavConfigStore.instance.save(config);
    await library.addHistory({
      'id': 'quota-1',
      'kind': 'book',
      'title': '额度',
      'time': 1000,
      'episode': 2,
      'progress': 0.2,
    });
    final transport = _QuotaTransport();
    final auto = WebdavAutoSync(
      service: WebdavSyncService(transport: (config, password) => transport),
      transport: (config, password) => transport,
    );
    addTearDown(auto.dispose);

    expect(await auto.syncOnLeave(), isFalse);
    expect(transport.downloads, 1);
    final pausedUntil = await WebdavConfigStore.instance.quotaPausedUntil();
    expect(pausedUntil, isNotNull);
    expect(pausedUntil!.isAfter(DateTime.now()), isTrue);

    // 暂停期间后台触发不再发请求。
    expect(await auto.syncProgressNow(reason: 'pause'), isFalse);
    expect(await auto.syncOnBackground(reason: 'background'), isFalse);
    expect(transport.downloads, 1);

    // 任意一次成功同步都说明额度恢复了，清掉暂停标记。
    await WebdavConfigStore.instance.markSynced(DateTime.now());
    expect(await WebdavConfigStore.instance.quotaPausedUntil(), isNull);
  });
}

MediaItem _item(String id, {String cover = ''}) => MediaItem(
  id: id,
  title: id,
  cover: cover,
  author: '',
  badge: '',
  ep: '',
  kind: 'book',
);

class _QuotaTransport implements WebdavTransport {
  int downloads = 0;

  @override
  Future<void> ensureCollection() async {}

  @override
  Future<({Uint8List bytes, DateTime? modified, String? versionKey})?>
  download({String? name}) async {
    downloads++;
    throw const WebdavException(
      '坚果云本月上传流量已用完',
      statusCode: 403,
      kind: WebdavErrorKind.trafficQuota,
    );
  }

  @override
  Future<RemoteFile?> remoteFile({String? name}) async => null;

  @override
  Future<String?> upload(
    Uint8List bytes, {
    String? name,
    String? ifMatch,
  }) async => null;

  @override
  Future<void> move({String? from, required String? to}) async {}

  @override
  Future<void> delete({String? name}) async {}

  @override
  void close() {}
}
