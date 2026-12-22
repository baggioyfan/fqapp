import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/models/audio_extra.dart';
import 'package:fqapp/services/audio_tone_catalog.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    AudioToneCatalog.instance.resetForTest();
  });

  tearDown(() {
    AudioToneCatalog.instance.resetForTest();
  });

  test('fresh catalog exposes the known voice family offline', () async {
    final catalog = AudioToneCatalog.instance;
    await catalog.load();
    expect(
      catalog.tones.value.map((tone) => tone.id),
      containsAll(['96', '74', '64', '1', '5', '2', '6']),
    );
    final sweet = catalog.tones.value.singleWhere((tone) => tone.id == '1');
    expect(sweet.title, '甜美少女音');
    expect(sweet.description, '感染力');
    expect(catalog.tones.value.any((tone) => tone.id == '0'), isFalse);
  });

  test('recorded book tones refresh metadata and persist locally', () async {
    final catalog = AudioToneCatalog.instance;
    await catalog.recordTones(const [
      AudioTone(
        id: '96',
        title: '升级版',
        description: '自然流畅',
        badge: '升级',
        isMultiTone: true,
      ),
      AudioTone(id: '1', title: '甜美少女音'),
      AudioTone(id: '999', title: '新音色'),
      AudioTone(id: '0', title: '默认音色'),
      AudioTone(id: '', title: '无效音色'),
    ]);
    expect(catalog.tones.value.take(4).map((tone) => tone.id), [
      '96',
      '1',
      '999',
      '85',
    ]);
    expect(catalog.tones.value.first.title, '升级版');
    expect(catalog.tones.value.first.badge, '升级');
    expect(catalog.tones.value.first.isMultiTone, isTrue);
    expect(catalog.tones.value.any((tone) => tone.id == '0'), isFalse);
    expect(catalog.tones.value.any((tone) => tone.id.isEmpty), isFalse);

    final storage = await SharedPreferences.getInstance();
    expect(storage.getString(AudioToneCatalog.storageKey), isNotNull);

    catalog.resetForTest();
    expect(catalog.tones.value.first.id, '85');
    await catalog.load();
    expect(catalog.tones.value.take(3).map((tone) => tone.id), [
      '96',
      '1',
      '999',
    ]);
    expect(catalog.tones.value.first.title, '升级版');
    expect(
      catalog.tones.value.singleWhere((tone) => tone.id == '74').title,
      '成熟大叔音升级版',
    );
  });

  test('corrupt cache keeps the built-in offline catalog usable', () async {
    SharedPreferences.setMockInitialValues({
      AudioToneCatalog.storageKey: '{not-json',
    });
    final catalog = AudioToneCatalog.instance;
    await catalog.load();
    expect(catalog.tones.value.any((tone) => tone.id == '1'), isTrue);
    expect(catalog.tones.value, hasLength(12));
    expect(catalog.tones.value.first.id, '85');
  });
}
