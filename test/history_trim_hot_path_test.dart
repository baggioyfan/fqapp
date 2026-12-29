import 'dart:collection';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/services/library_store.dart';

// A flag lookup is cheap. Copying an unrelated row through _historyRecord
// visits its entries, which lets us detect a full scan without a time limit.
class _ObservedImport extends MapView<String, dynamic> {
  _ObservedImport()
    : super({'id': 'observed', 'fanqieImported': true, 'time': 1});

  int reads = 0;

  @override
  Iterable<MapEntry<String, dynamic>> get entries {
    reads++;
    return super.entries;
  }
}

Map<String, dynamic> _imported(String id, int time) => {
  'id': id,
  'kind': 'book',
  'time': time,
  'fanqieImported': true,
};

/// Regression cover for the add-history hot path: imported history is exempt
/// from the 50-entry trim, so a large import must not make every local write
/// rebuild and sort the whole history snapshot.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final store = LibraryStore.instance;
  late Directory directory;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    directory = await Directory.systemTemp.createTemp('fqapp-history-trim-');
    Hive.init(directory.path);
  });

  tearDown(() async {
    await Hive.close();
    await directory.delete(recursive: true);
  });

  test(
    'imported history does not force a snapshot rebuild on every write',
    () async {
      await store.init();
      final history = Hive.box('history');
      await history.putAll({
        for (var index = 0; index < 200; index++)
          'imported-$index': {
            'id': 'imported-$index',
            'time': index,
            'fanqieImported': true,
          },
      });
      final buildsBefore = store.historySnapshotBuilds;
      await store.addHistory({'id': 'local', 'title': '本地', 'time': 300});
      expect(store.historySnapshotBuilds, buildsBefore);
      expect(history.containsKey('imported-0'), isTrue);
      expect(await store.historyEntry('local'), isNotNull);
      expect(history.length, 201);
    },
  );

  test('local history still trims to 50 despite imported records', () async {
    await store.init();
    final history = Hive.box('history');
    await history.putAll({
      for (var index = 0; index < 200; index++)
        'imported-$index': {
          'id': 'imported-$index',
          'time': -index,
          'fanqieImported': true,
        },
      for (var index = 0; index < 100; index++)
        'local-$index': {'id': 'local-$index', 'time': index},
    });
    await store.addHistory({'id': 'local-new', 'title': '最新', 'time': 1000});
    // 49 retained local records plus the new one; every import survives.
    expect(history.length, 250);
    expect(history.containsKey('imported-0'), isTrue);
    expect(await store.historyEntry('local-new'), isNotNull);
    expect(
      store.historySnapshot().where((entry) {
        return entry['fanqieImported'] != true;
      }),
      hasLength(50),
    );
  });

  test(
    'exactly 10000 imports skip the scan until another row becomes imported',
    () async {
      await store.init();
      final history = Hive.box('history');
      final observed = _ObservedImport();
      await history.putAll({
        'observed': observed,
        for (var i = 2; i <= 10000; i++) 'i-$i': _imported('i-$i', i),
      });
      observed.reads = 0;
      await Future.wait([
        store.addHistory({'id': 'local', 'kind': 'book', 'time': 10001}),
        store.addHistory({'id': 'i-2', 'kind': 'book', 'time': 10002}),
        store.addHistory({'id': 'local', 'kind': 'book', 'time': 10003}),
      ]);
      expect(history.length, 10001);
      expect(history.get('i-2')['fanqieImported'], isTrue);
      expect(observed.reads, 0);

      // The merge changes the classification without changing the box length.
      final merge = store.mergeFanqie([_imported('local', 10004)]);
      final save = store.addHistory({'id': 'other', 'time': 10005});
      expect(await merge, 1);
      await save;
      expect(observed.reads, greaterThan(0));
      expect(history.containsKey('observed'), isFalse);
      expect(history.get('local')['fanqieImported'], isTrue);
      expect(history.containsKey('other'), isTrue);
      expect(history.length, 10001);
    },
  );

  test('replacing a damaged null row cannot hide an excess import', () async {
    await store.init();
    final history = Hive.box('history');
    await history.putAll({
      'damaged': null,
      for (var i = 1; i <= 10000; i++) 'i-$i': _imported('i-$i', i),
    });
    await store.addHistory({'id': 'local'});
    await store.addHistory({'id': 'damaged'});
    await store.addHistory(_imported('extra', 10001));
    expect(history.containsKey('i-1'), isFalse);
    expect(history.containsKey('extra'), isTrue);
    expect(history.containsKey('local'), isTrue);
    expect(history.get('damaged')['id'], 'damaged');
    expect(history.length, 10002);
  });
}
