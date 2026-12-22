import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/media_item.dart';
import 'package:fqapp/services/cover_url_expiry.dart';
import 'package:fqapp/services/shelf_store.dart';

String _signedUrl(String path, DateTime expiresUtc, {String sig = 's'}) {
  final secs = expiresUtc.millisecondsSinceEpoch ~/ 1000;
  return 'https://p3-reading-sign.fqnovelpic.com/$path'
      '?x-expires=$secs&x-signature=$sig';
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory directory;
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    directory = await Directory.systemTemp.createTemp('fqapp-cover-refresh-');
    Hive.init(directory.path);
    await ShelfStore.instance.init();
  });
  tearDown(() async {
    await Hive.close();
    await directory.delete(recursive: true);
  });

  final now = DateTime.utc(2026, 12, 22);
  final expiredCover = _signedUrl(
    'book/1.heic',
    now.subtract(const Duration(days: 10)),
    sig: 'old',
  );
  final freshCover = _signedUrl(
    'book/1.heic',
    now.add(const Duration(days: 60)),
    sig: 'fresh',
  );

  test('signed cover expiry parser', () {
    expect(parseCoverUrlExpiry(expiredCover), isNotNull);
    expect(isCoverUrlExpiredOrExpiring(expiredCover, now: now), isTrue);
    expect(isCoverUrlExpiredOrExpiring(freshCover, now: now), isFalse);
    expect(isCoverUrlExpiredOrExpiring('https://x/y.jpg', now: now), isFalse);
  });

  test('backfill refreshes expired cover and protects user-edited cover',
      () async {
    final item = MediaItem(
      id: '100',
      title: '测试书',
      cover: expiredCover,
      author: '作者',
      badge: '',
      ep: '',
      kind: 'book',
    );
    await ShelfStore.instance.add(item);

    final refreshed = await ShelfStore.instance.backfillMetadata(
      item,
      cover: freshCover,
      now: now,
    );
    expect(refreshed, isTrue);
    expect(ShelfStore.instance.recordOf(item)!.item.cover, freshCover);

    const manualCover = 'https://user-custom.example/cover.png';
    final existing = ShelfStore.instance.recordOf(item)!;
    await ShelfStore.instance.updateRecord(
      existing.copyWith(
        item: MediaItem(
          id: item.id,
          title: item.title,
          cover: manualCover,
          author: item.author,
          badge: item.badge,
          ep: item.ep,
          kind: item.kind,
        ),
        editedFields: const {'cover'},
      ),
    );
    final blocked = await ShelfStore.instance.backfillMetadata(
      item,
      cover: _signedUrl('book/2.heic', now.add(const Duration(days: 90))),
      refreshCover: true,
      now: now,
    );
    expect(blocked, isFalse);
    expect(ShelfStore.instance.recordOf(item)!.item.cover, manualCover);
  });
}
