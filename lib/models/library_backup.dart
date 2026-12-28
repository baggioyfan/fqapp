import 'dart:convert';
import 'dart:typed_data';

import '../services/search_history_store.dart';
import '../services/shelf_group_store.dart';
import '../services/shelf_store.dart';
import 'media_item.dart';
import 'shelf_identity.dart';
import 'sync_payload_codec.dart';

/// A portable allowlist, never a dump of Hive boxes or device preferences.
// Note: 范围、合并规则与非事务恢复见
// .agents/notes/implemented/feature/2026-10-15-library-backup.md
class LibraryBackup {
  static const maxBytes = 16 * 1024 * 1024;

  static const _maxDaySeconds = 1e9;
  static const _maxSearchTerms = 20;
  static const _maxSearchTermLength = 200;
  static const _maxRecords = 10000;
  static const _maxEpisodes = 100000;
  static const _maxCategories = 1000;
  static const _format = 'fqapp.library-backup';

  /// 2 adds `readTime` and `searchHistory`; 3 adds `shelfRemoved`;
  /// 4 replaces the (book × day) `readTime` cross-tab with `daily` + `books`,
  /// both counted per device.
  /// 5 makes `history` optional. The WebDAV snapshot leaves it out because the
  /// same records already travel in `progress.json` ([ProgressShard]); writing
  /// them twice made the cloud copy ~40 KB bigger for no benefit. A manual
  /// export still writes them, so a backup file stays self-contained.
  /// Older files stay importable: a v1–v3 `readTime` list is folded into the
  /// two new tables on read, so no export ever loses the totals.
  /// 6 才带 `groups`（书架分组）与带来源前缀的身份键（`shuqi/book:123`）。
  static const _version = 6;

  /// 没分组时仍写 5：旧版（≤5）照样读得懂，不会因为我们单方面升级就把它
  /// 挡在门外——多端同步里只要有一台还没更新，写 6 就等于让它报错。
  static const _legacyVersion = 5;
  static const _supportedVersions = {1, 2, 3, 4, 5, 6};

  /// 该写哪个版本。
  ///
  /// 判据不是「有没有分组」一件，而是**旧版读不读得动**：书旗条目的身份键是
  /// `shuqi/book:123`，v5 的读取方按首个冒号切 kind，会把它当成未知作品类型
  /// 直接抛异常——那等于用 v5 的版本号撒谎。所以只要出现非番茄来源（或任何
  /// 带来源前缀的墓碑），就必须写成 v6，让旧版按「不支持的版本」干净拒绝，
  /// 而不是解析到一半崩掉。
  static int versionFor({
    required Map<String, dynamic> groups,
    required Iterable<ShelfRecord> shelf,
    required Iterable<String> removedKeys,
  }) {
    final hasForeignSource = shelf.any(
      (record) => record.item.source != ShelfIdentity.fanqie,
    );
    final hasScopedTombstone = removedKeys.any((key) => key.contains('/'));
    return groups.isNotEmpty || hasForeignSource || hasScopedTombstone
        ? _version
        : _legacyVersion;
  }

  static const _kinds = {'book', 'audio', 'manga', 'video', 'manju'};

  /// WebDAV 同步时「已看集」只带最近这么久。
  ///
  /// 短剧/漫剧的已看记录按集累积，量起来后能占同步文件的九成以上（实测
  /// 254 部剧 2.5 万集 ≈ 990 KB，整个同步文件才 1 MB）。更早的已看集仍留在
  /// 本机，只是不再上传；5 天和短剧观看历史的同步口径一致。
  static const watchedSyncWindow = Duration(days: 5);
  static final _idPattern = RegExp(r'^[a-zA-Z0-9_-]{1,128}$');
  static final _devicePattern = RegExp(r'^[a-zA-Z0-9_~-]{1,32}$');

  /// 旧文件没有设备维度，读进来时先挂在这个哨兵下；真正合并时
  /// [ReadTimeStore.merge] 会把它换成本机 id，这样同一台设备重复导入
  /// 只会取大，不会把时长翻倍。
  static const legacyDeviceKey = '~local';

  final DateTime createdAt;
  final List<ShelfRecord> shelf;

  /// 书架里被删掉的条目：`{kind}:{id} -> 删除时刻`。
  ///
  /// 没有它，「已从书架移除」和「从来不在书架」在文件里长得一样，并集合并只能
  /// 把删掉的条目搬回来 —— 连删掉它的那台设备自己都会在合并那一步复活它。
  /// key 用 `kind:id`（不带存储前缀），[shelfTombstones] 负责还原成存储键。
  final Map<String, DateTime> shelfRemoved;

  /// IDs here are content IDs. Storage keys are reconstructed by LibraryStore.
  final List<Map<String, dynamic>> history;
  final Map<String, Map<String, int>> watched;

  /// 阅读时长按天表：`{day: {deviceId: seconds}}`。
  ///
  /// 按设备分桶而不是直接存一个总数，是因为合并只能取大（加法不幂等），
  /// 而取大会让「手机读一小时 + 平板读四十分钟」丢掉一台。分设备之后
  /// 合并取大、展示求和，两个设备都不丢，重复导入也不会翻倍。
  final Map<String, Map<String, double>> daily;

  /// 阅读时长按书表：`{id, kind, devices: {deviceId: seconds}}`。
  final List<({String id, String kind, Map<String, double> devices})> books;
  final List<String> searchHistory;
  final int excludedLocalRecords;

  /// The optional shelf-group organization (visible groups and assignments).
  /// Empty means this backup carries no groups; such a file is still written as
  /// v5 so builds without the group feature keep reading it. A non-empty
  /// organization is what pushes the file to v6.
  final Map<String, dynamic> groups;

  LibraryBackup._({
    required this.createdAt,
    required this.shelf,
    required this.shelfRemoved,
    required this.history,
    required this.watched,
    required this.daily,
    required this.books,
    required this.searchHistory,
    required this.excludedLocalRecords,
    this.groups = const {},
  });

  /// 这台设备上导入的本地书籍（`local_<时间戳>_<盐>`）。它们只存在于本机：
  /// 换一台设备根本打不开，写进云端只会让对端拿到一条读不懂的记录。
  ///
  /// [id] 可以是裸 id，也可以带 `audio:` / `manga:` 前缀。
  static bool isDeviceLocalId(String id) => _bareId(id).startsWith('local_');

  /// 删除记录还原成存储键，交给 `ShelfStore.mergeBackup` 的 `removed`。
  Map<String, DateTime> get shelfTombstones {
    final result = <String, DateTime>{};
    for (final entry in shelfRemoved.entries) {
      final parts = _splitBare(entry.key);
      if (parts == null) continue;
      result[ShelfStore.keyFor(parts.kind, parts.id, source: parts.source)] =
          entry.value;
    }
    return result;
  }

  int get episodeCount =>
      watched.values.fold(0, (total, episodes) => total + episodes.length);

  bool get groupsIncluded => groups.isNotEmpty;

  int get groupCount =>
      groups['groups'] is Map ? (groups['groups'] as Map).length : 0;

  int get assignmentCount =>
      groups['assignments'] is Map ? (groups['assignments'] as Map).length : 0;

  /// 除书架、历史、已看这三项外，其余部分（墓碑、阅读时长两张表、搜索历史）
  /// 都给了空默认值：上游的备份测试只关心它自己那几项，调用方漏传一份空表
  /// 与传一份空表等价，不该让构造失败。
  factory LibraryBackup.capture({
    required List<ShelfRecord> shelf,
    Map<String, DateTime> shelfRemoved = const {},
    required List<Map<String, dynamic>> history,
    required Map<String, Map<String, int>> watched,
    Map<String, Map<String, double>> daily = const {},
    List<({String id, String kind, Map<String, double> devices})> books =
        const [],
    Iterable<String> searchHistory = const [],
    Map<String, dynamic> groups = const {},
  }) {
    var excluded = 0;
    bool include(String id) {
      if (!isDeviceLocalId(id)) return true;
      excluded++;
      return false;
    }

    bool includeShelf(ShelfRecord record) {
      final item = record.item;
      // Keep the pre-migration rule: any record whose raw id (or series id)
      // carries the local prefix is device-local, even when the id is
      // malformed and no longer matches the strict `local_<millis>_<hex>`
      // shape. Such a record would otherwise be exported and then rejected by
      // `_id`, failing the whole export.
      final local =
          item.id.startsWith('local_') ||
          (item.seriesId?.startsWith('local_') ?? false) ||
          ShelfIdentity.isLocalContentKey(ShelfIdentity.contentKeyOf(item));
      if (!local) return true;
      excluded++;
      return false;
    }

    // Never export tombstones, local-book assignments, or assignments whose
    // group is gone. Validation happens before the document is embedded.
    // A ready store with no visible groups still yields the three-key
    // document; normalize that to "no groups" so the field is omitted (D-B1).
    var portableGroups = const <String, dynamic>{};
    if (groups.isNotEmpty) {
      final candidate = ShelfGroupStore.portableOrganization(groups);
      final hasGroups = (candidate['groups'] as Map).isNotEmpty;
      final hasAssignments = (candidate['assignments'] as Map).isNotEmpty;
      if (hasGroups || hasAssignments) portableGroups = candidate;
    }

    // The same validation is used before export and before any restore writes.
    final removedJson = <Map<String, dynamic>>[];
    for (final entry in shelfRemoved.entries) {
      final parts = _splitBare(ShelfStore.bareKey(entry.key));
      if (parts == null || !include(parts.id)) continue;
      removedJson.add({
        'kind': parts.kind,
        if (parts.source != ShelfIdentity.fanqie) 'source': parts.source,
        'id': parts.id,
        'removedAt': entry.value.millisecondsSinceEpoch,
      });
    }
    // 阅读时长图的两处归一化，必须在写出去之前做完。
    //
    // 本机可能同时存着同一本书的两种键（`123` 与 `audio:123`：看书、听书记的
    // 是同一个作品），也可能存着同一天的两处写法（`2026-10-7` 与
    // `2026-10-07`）。`_bareId` / `_parseDayKey` 一归一，它们就撞成同一条，
    // 而下面的 `_fromJson` 自校验会把重复的 books 判成「重复的阅读时长」直接
    // 抛异常 —— 整包从此再也打不出来，同步、「用本机覆盖云端」全部作废，界面
    // 上只表现为「点了没反应」。
    //
    // 合并规则：同一天的同一设备取较大的那个值。两份本来就是同一天的两次
    // 快照，相加会把时长翻倍。
    final dailyJson = <String, Map<String, double>>{};
    for (final day in daily.entries) {
      final parsed = _parseDayKey(day.key);
      if (parsed == null || day.value.isEmpty) continue;
      final key = '${parsed.year}-${parsed.month}-${parsed.day}';
      final bucket = dailyJson.putIfAbsent(key, () => <String, double>{});
      for (final device in day.value.entries) {
        if (!device.value.isFinite || device.value <= 0) continue;
        final previous = bucket[device.key];
        if (previous == null || device.value > previous) {
          bucket[device.key] = device.value;
        }
      }
    }
    final booksJson = <String, ({String kind, Map<String, double> devices})>{};
    for (final book in books) {
      if (book.devices.isEmpty) continue;
      final id = _bareId(book.id);
      if (!include(id)) continue;
      final bucket = booksJson.putIfAbsent(
        id,
        () => (kind: book.kind, devices: <String, double>{}),
      );
      for (final device in book.devices.entries) {
        if (!device.value.isFinite || device.value <= 0) continue;
        final previous = bucket.devices[device.key];
        if (previous == null || device.value > previous) {
          bucket.devices[device.key] = device.value;
        }
      }
    }
    return LibraryBackup._fromJson({
      'format': _format,
      'version': versionFor(
        groups: groups,
        shelf: shelf,
        removedKeys: shelfRemoved.keys,
      ),
      'createdAt': DateTime.now().millisecondsSinceEpoch,
      'shelf': [
        for (final record in shelf)
          if (includeShelf(record))
            {..._shelfJson(record), 'cover': _portableCover(record.item.cover)},
      ],
      'shelfRemoved': removedJson,
      'history': [
        for (final record in history)
          if (include((record['contentId'] ?? record['id']).toString()))
            ?wireHistoryRecord(record),
      ],
      'watched': [
        for (final entry in watched.entries)
          if (include(entry.key)) {'id': entry.key, 'episodes': entry.value},
      ],
      'daily': {
        for (final day in dailyJson.entries)
          if (day.value.isNotEmpty) day.key: day.value,
      },
      'books': [
        for (final book in booksJson.entries)
          if (book.value.devices.isNotEmpty)
            {
              // Stored by content ID, like history: the store rebuilds the
              // `kind:id` key for scoped media on restore.
              'id': book.key,
              'kind': book.value.kind,
              'devs': book.value.devices,
            },
      ],
      'searchHistory': normalizeSearchHistory(searchHistory).toList(),
      'excludedLocalRecords': excluded,
      if (portableGroups.isNotEmpty) 'groups': portableGroups,
    });
  }

  factory LibraryBackup.decode(Uint8List bytes) {
    // 云端同步文件是 gzip 的，旧版本留下的是明文；两种都接。
    final plain = uncompressPayload(
      bytes,
      maxBytes: maxBytes,
      tooLargeMessage: '备份文件超过 16 MB',
    );
    if (plain.length > maxBytes) {
      throw const FormatException('备份文件超过 16 MB');
    }
    dynamic raw;
    try {
      var text = utf8.decode(plain);
      if (text.startsWith('\uFEFF')) text = text.substring(1);
      raw = jsonDecode(text);
    } on FormatException {
      throw const FormatException('文件不是有效的 UTF-8 JSON 备份');
    }
    return LibraryBackup._fromJson(_map(raw));
  }

  /// WebDAV 同步用的精简副本。
  ///
  /// - 书架条目的封面地址清空：封面是带签名的长 URL，会过期，且对端拿到
  ///   也没必要（本地已有封面在合并时保留，缺的由详情/刷新补）；
  /// - 「已看集」只保留 [watchedSyncWindow] 内的条目，更早的仍在本机，
  ///   只是不再上传——不然光这一项就能把同步文件撑到将近 1 MB。
  ///
  /// 手动导出的本地备份不走这里，仍是完整内容。
  LibraryBackup forSync(DateTime now) {
    final cutoff = now.millisecondsSinceEpoch - watchedSyncWindow.inMilliseconds;
    final trimmed = <String, Map<String, int>>{};
    for (final entry in watched.entries) {
      final keep = <String, int>{
        for (final episode in entry.value.entries)
          // 时间戳 0 是更早的旧数据（早期列表形态），判断不了年龄，保留。
          if (episode.value == 0 || episode.value >= cutoff)
            episode.key: episode.value,
      };
      if (keep.isNotEmpty) trimmed[entry.key] = Map.unmodifiable(keep);
    }
    return LibraryBackup._(
      createdAt: now,
      shelf: [
        for (final record in shelf)
          ShelfRecord(
            item: record.item.copyWith(cover: ''),
            addedAt: record.addedAt,
          ),
      ],
      shelfRemoved: shelfRemoved,
      history: history,
      watched: Map.unmodifiable(trimmed),
      daily: daily,
      books: books,
      searchHistory: searchHistory,
      groups: groups,
      excludedLocalRecords: excludedLocalRecords,
    );
  }

  factory LibraryBackup._fromJson(Map<String, dynamic> raw) {
    final version = raw['version'];
    if (raw['format'] != _format ||
        version is! int ||
        !_supportedVersions.contains(version)) {
      throw const FormatException('不是受支持的什锦铺备份，请使用兼容版本导出的文件');
    }
    final createdAt = _integer(raw['createdAt'], '备份时间', 8640000000000000);
    final shelf = <ShelfRecord>[];
    final shelfKeys = <String>{};
    for (final value in _list(raw['shelf'])) {
      final record = _map(value);
      final common = _common(record);
      final item = MediaItem(
        id: common['id'] as String,
        kind: common['kind'] as String,
        title: common['title'] as String,
        cover: common['cover'] as String,
        author: common['author'] as String,
        badge: common['badge'] as String,
        ep: common['ep'] as String,
        source: record['source'] == null
            ? ShelfIdentity.fanqie
            : _source(record['source']),
        intro: _text(record['intro'], '简介'),
        categories: _categories(record['categories']),
        creationStatus: record['creationStatus'] == null
            ? -1
            : _integer(record['creationStatus'], '连载状态', 2147483647),
        wordNumber: record['wordNumber'] == null
            ? 0
            : _integer(record['wordNumber'], '字数', 2147483647),
        seriesId: common['seriesId'] as String?,
        episodeId: common['episodeId'] as String?,
      );
      if (!shelfKeys.add(ShelfStore.keyOf(item))) {
        throw const FormatException('备份中有重复的收藏');
      }
      shelf.add(
        ShelfRecord(
          item: item,
          addedAt: DateTime.fromMillisecondsSinceEpoch(
            _integer(record['addedAt'], '收藏时间', 8640000000000000),
          ),
        ),
      );
    }
    // 删除记录。同一作品可能被删过多次，取最晚的一次。
    final shelfRemoved = <String, DateTime>{};
    for (final value in _list(raw['shelfRemoved'] ?? const <dynamic>[])) {
      final record = _map(value);
      if (!_kinds.contains(record['kind'])) {
        throw const FormatException('备份含未知作品类型');
      }
      final at = DateTime.fromMillisecondsSinceEpoch(
        _integer(record['removedAt'], '删除时间', 8640000000000000),
      );
      // 来源是身份的一部分：书旗和番茄的 bookId 同为纯数字，丢了来源
      // 就会把一本书的删除记到另一本书头上。非法的直接跳过 —— 宁可这次
      // 删除不传播，也不能往书架里写一条认不出的记录。
      final rawSource = record['source'];
      if (rawSource != null &&
          (rawSource is! String || !ShelfIdentity.isValidSource(rawSource))) {
        continue;
      }
      final key = ShelfIdentity.contentKeyFor(
        record['kind'] as String,
        _id(record['id']),
        source: rawSource is String ? rawSource : ShelfIdentity.fanqie,
      );
      final existing = shelfRemoved[key];
      if (existing == null || at.isAfter(existing)) shelfRemoved[key] = at;
    }
    // 顺手把文件里自相矛盾的部分消掉：收藏和删除只留较晚的那一个。
    final keptShelf = <ShelfRecord>[];
    for (final record in shelf) {
      final key = ShelfStore.bareKey(ShelfStore.keyOf(record.item));
      final removedAt = shelfRemoved[key];
      if (removedAt == null) {
        keptShelf.add(record);
      } else if (record.addedAt.isAfter(removedAt)) {
        // 删掉之后又加了回来，以「加回来」为准。
        shelfRemoved.remove(key);
        keptShelf.add(record);
      }
      // 其余情况：删除更晚，这条收藏不该存在。
    }
    // v5 起整包可以不带 `history`（那些记录由 `progress.json` 单独承载）。
    // 缺失按空表处理：合并空表不会改动本机进度，所以「整包瘦身后的云端
    // 文件」对合并是透明的。
    final history = sanitizeHistory(_list(raw['history'] ?? const <dynamic>[]));
    final watched = <String, Map<String, int>>{};
    var count = 0;
    for (final value in _list(raw['watched'])) {
      final record = _map(value);
      final id = _id(record['id']);
      if (watched.containsKey(id)) throw const FormatException('备份中有重复的已看记录');
      final episodes = _map(record['episodes']);
      count += episodes.length;
      if (count > _maxEpisodes) throw const FormatException('已看剧集超过 100000 条');
      watched[id] = Map.unmodifiable({
        for (final entry in episodes.entries)
          _id(entry.key): _integer(entry.value, '已看时间', 8640000000000000),
      });
    }
    // 阅读时长：v4 起是「按天表 + 按书表」，两张都按设备分桶。
    final daily = <String, Map<String, double>>{};
    final books =
        <String, ({String id, String kind, Map<String, double> devices})>{};
    final dailyJson = raw['daily'];
    final booksJson = raw['books'];
    if (dailyJson != null) {
      for (final entry in _map(dailyJson).entries) {
        if (_parseDayKey(entry.key) == null) {
          throw const FormatException('备份中的阅读时长日期无效');
        }
        final devices = _deviceSeconds(entry.value);
        if (devices.isNotEmpty) daily[entry.key] = Map.unmodifiable(devices);
      }
    }
    if (booksJson != null) {
      for (final value in _list(booksJson)) {
        final record = _map(value);
        final id = _id(record['id']);
        if (!_kinds.contains(record['kind'])) {
          throw const FormatException('阅读时长含未知作品类型');
        }
        if (books.containsKey(id)) {
          throw const FormatException('备份中有重复的阅读时长');
        }
        final devices = _deviceSeconds(record['devs']);
        if (devices.isEmpty) continue;
        books[id] = (
          id: id,
          kind: record['kind'] as String,
          devices: Map.unmodifiable(devices),
        );
      }
    }
    // v1–v3 的 (书 × 天) 交叉表：在内存里折叠一次，不写回。旧文件没有设备
    // 维度，先挂在哨兵下，合并时再换成本机 id —— 这样重复导入只取大，不翻倍。
    if (dailyJson == null && booksJson == null) {
      for (final value in _list(raw['readTime'] ?? const <dynamic>[])) {
        final record = _map(value);
        final id = _id(record['id']);
        if (!_kinds.contains(record['kind'])) {
          throw const FormatException('阅读时长含未知作品类型');
        }
        final days = <String, double>{};
        for (final day in _map(record['days']).entries) {
          final seconds = day.value;
          if (_parseDayKey(day.key) == null ||
              seconds is! num ||
              !seconds.isFinite ||
              seconds < 0 ||
              seconds > _maxDaySeconds) {
            throw const FormatException('备份中的阅读时长无效');
          }
          if (seconds <= 0) continue;
          days[day.key] = seconds.toDouble();
        }
        if (days.isEmpty) continue;
        var total = 0.0;
        for (final day in days.entries) {
          final current = daily[day.key] ?? const <String, double>{};
          daily[day.key] = Map.unmodifiable({
            ...current,
            legacyDeviceKey: (current[legacyDeviceKey] ?? 0) + day.value,
          });
          total += day.value;
        }
        books[id] = (
          id: id,
          kind: record['kind'] as String,
          devices: Map.unmodifiable({legacyDeviceKey: total}),
        );
      }
    }
    final searchHistory = <String>[];
    final searchSeen = <String>{};
    for (final value in _list(raw['searchHistory'] ?? const <dynamic>[])) {
      if (value is! String) throw const FormatException('搜索历史记录无效');
      final term = normalizeSearchQuery(value);
      if (term.isEmpty) continue;
      if (term.length > _maxSearchTermLength) {
        throw const FormatException('搜索历史记录过长');
      }
      if (!searchSeen.add(term.toLowerCase())) continue;
      if (searchHistory.length == _maxSearchTerms) break;
      searchHistory.add(term);
    }
    return LibraryBackup._(
      createdAt: DateTime.fromMillisecondsSinceEpoch(createdAt),
      shelf: List.unmodifiable(keptShelf),
      shelfRemoved: Map.unmodifiable(shelfRemoved),
      history: List.unmodifiable(history),
      watched: Map.unmodifiable(watched),
      daily: Map.unmodifiable(daily),
      books: List.unmodifiable(books.values),
      searchHistory: List.unmodifiable(searchHistory),
      groups: _groups(raw['groups']),
      excludedLocalRecords: _integer(
        raw['excludedLocalRecords'] ?? 0,
        '排除条数',
        2147483647,
      ),
    );
  }

  /// 只校验进度列表：整包备份与 `progress.json` 分片共用同一套规则，
  /// 免得两处对同一条记录给出不同的判断。
  static List<Map<String, dynamic>> sanitizeHistory(List<dynamic> records) {
    final history = <Map<String, dynamic>>[];
    final historyKeys = <String>{};
    for (final value in records) {
      final record = _map(value);
      final clean = _common(record);
      // 来源是进度身份的一部分：书旗书的 id 与番茄同为纯数字，只用
      // `kind:id` 判重会把两本不同的书当成重复进度整份拒收（#377）。
      final source = _historySource(record['source']);
      final identity =
          '${source ?? ShelfIdentity.fanqie}:${clean['kind']}:${clean['id']}';
      if (!historyKeys.add(identity)) {
        throw const FormatException('备份中有重复的进度');
      }
      if (source != null) clean['source'] = source;
      for (final key in ['bookId', 'chapterId', 'toneId', 'requestedToneId']) {
        if (record[key] != null && record[key] != '') {
          clean[key] = _id(record[key]);
        }
      }
      // `chapterCount` 是书架「第 N/M 章」的依据（总章数）。漏掉它，从云端
      // 合并回来的书就只剩百分比，读完与差一章也分不出来。
      for (final key in [
        'time',
        'episode',
        'positionVersion',
        'textOffset',
        'chapterCount',
      ]) {
        if (record[key] != null) {
          clean[key] = _integer(
            record[key],
            key,
            key == 'time' ? 8640000000000000 : 2147483647,
          );
        }
      }
      for (final key in [
        'position',
        'maxScroll',
        'progress',
        'duration',
        'rate',
      ]) {
        if (record[key] == null) continue;
        final value = record[key];
        final max = key == 'progress'
            ? 1
            : key == 'rate'
            ? 10
            : 1e12;
        if (value is! num || !value.isFinite || value < 0 || value > max) {
          throw FormatException('备份字段 $key 无效');
        }
        clean[key] = value.toDouble();
      }
      if (record['positionUnit'] != null) {
        if (record['positionUnit'] != 'comic-page' ||
            clean['kind'] != 'manga') {
          throw const FormatException('不支持的漫画进度单位');
        }
        clean['positionUnit'] = 'comic-page';
      }
      for (final key in [
        'autoAdvance',
        'completed',
        'fanqieImported',
        'automaticTone',
      ]) {
        if (record[key] == null) continue;
        if (record[key] is! bool) throw FormatException('备份字段 $key 无效');
        clean[key] = record[key];
      }
      history.add(Map.unmodifiable(clean));
    }
    return List.unmodifiable(history);
  }

  /// 不再有「超 8 MB 就悄悄把阅读时长裁到一年」的降级：两张表分别由
  /// 天数（365）和书数（5000）封顶，最坏也就几百 KB，够不到上限。
  /// 这一条很关键 —— 旧逻辑裁掉明细后，新设备恢复出来的累计总时长会静默变少。
  ///
  /// [includeHistory] 默认 `true`：手动导出的备份文件必须自包含（进度也在里
  /// 面），否则拿它去换机就会丢掉全部阅读/播放进度。只有 WebDAV 整包传
  /// `false` —— 那些记录已经由 `progress.json` 单独承载，再写一遍等于云端
  /// 存两份（实测 80 KB 的整包里有约 40 KB 是这份重复）。
  /// [compress] 为 true 时输出 gzip 压缩后的字节：WebDAV 同步用它，云端
  /// 文件更小；手动导出的本地备份保持明文 JSON（用户可读、可检查）。
  Uint8List encode({bool includeHistory = true, bool compress = false}) {
    final raw = Uint8List.fromList(
      utf8.encode(jsonEncode(_toJson(includeHistory: includeHistory))),
    );
    if (raw.length > maxBytes) {
      throw const FormatException('备份数据超过 16 MB');
    }
    return compress ? gzipPayload(raw) : raw;
  }

  Map<String, dynamic> _toJson({required bool includeHistory}) => {
    'format': _format,
    'version': versionFor(
      groups: groups,
      shelf: shelf,
      removedKeys: shelfRemoved.keys,
    ),
    'createdAt': createdAt.millisecondsSinceEpoch,
    'shelf': shelf.map(_shelfJson).toList(),
    'shelfRemoved': _shelfRemovedJson(),
    if (includeHistory) 'history': history,
    'watched': [
      for (final entry in watched.entries)
        {'id': entry.key, 'episodes': entry.value},
    ],
    'daily': {for (final entry in daily.entries) entry.key: entry.value},
    'books': [
      for (final book in books)
        {'id': book.id, 'kind': book.kind, 'devs': book.devices},
    ],
    'searchHistory': searchHistory,
    if (groups.isNotEmpty) 'groups': groups,
    'excludedLocalRecords': excludedLocalRecords,
  };

  /// 内容指纹：判断两份备份是不是同一份内容，不受 `createdAt` 影响。
  ///
  /// 每次 [encode] 都会写一个新的 `createdAt`，所以字节比较永远不相等；而
  /// 「要不要把这份写回云端」只取决于内容。键序也归一化 —— 本机 `capture()`
  /// 出来的 map 与云端 `decode()` 出来的插入顺序未必相同，不排序就会假性
  /// 不等，等于白做。
  ///
  /// 用在 WebDAV 整包同步：合并完发现和云端一模一样就不写回去。每次 PUT
  /// 都会换一个新 ETag，而 ETag 正是「云端有更新」的唯一判据 —— 重写一份
  /// 没变的内容会让另一台设备再弹一次提示，两台开着就互相催个不停。
  String contentFingerprint({bool includeHistory = false}) {
    final json = _toJson(includeHistory: includeHistory)..remove('createdAt');
    return canonicalJsonFingerprint(json);
  }

  static Object? _canonicalJson(Object? value) {
    if (value is Map) {
      final keys = value.keys.map((key) => key.toString()).toList()..sort();
      return {for (final key in keys) key: _canonicalJson(value[key])};
    }
    if (value is List) {
      return [for (final entry in value) _canonicalJson(entry)];
    }
    return value;
  }

  /// 恢复时用的书表：把内容 id 还原成存储键（音频/漫画带 `kind:` 前缀），
  /// 和历史的键规则保持一致。
  List<({String id, String kind, Map<String, double> devices})>
  get bookEntries => [
    for (final book in books)
      (
        id: book.kind == 'audio' || book.kind == 'manga'
            ? '${book.kind}:${book.id}'
            : book.id,
        kind: book.kind,
        devices: book.devices,
      ),
  ];

  /// `{deviceId: seconds}`，逐项校验；秒数 <= 0 的条目直接丢掉。
  static Map<String, double> _deviceSeconds(dynamic raw) {
    if (raw is! Map) throw const FormatException('备份中的阅读时长无效');
    final out = <String, double>{};
    for (final entry in raw.entries) {
      final device = entry.key.toString();
      if (!_devicePattern.hasMatch(device)) {
        throw const FormatException('备份中的设备标识无效');
      }
      final seconds = entry.value;
      if (seconds is! num ||
          !seconds.isFinite ||
          seconds < 0 ||
          seconds > _maxDaySeconds) {
        throw const FormatException('备份中的阅读时长无效');
      }
      if (seconds <= 0) continue;
      out[device] = seconds.toDouble();
    }
    return out;
  }

  /// `[source/]kind:123` -> `(source: 'shuqi', kind: 'book', id: '123')`。
  ///
  /// 与 [ShelfIdentity.contentKeyFor] 同构：来源省略即番茄，所以 v1–v5 的
  /// 老键（`book:123`）解析结果完全不变。这里不复用
  /// `ShelfIdentity.parseContentKey` 是因为它会按 `_kinds` 收紧 kind 白名单，
  /// 而备份读取对历史数据要宽容 —— 认不出的 kind 交给上层的校验去拒。
  static ({String source, String kind, String id})? _splitBare(String bare) {
    var source = ShelfIdentity.fanqie;
    var rest = bare;
    final slash = bare.indexOf('/');
    if (slash > 0) {
      final prefix = bare.substring(0, slash);
      if (!ShelfIdentity.isValidSource(prefix)) return null;
      source = prefix;
      rest = bare.substring(slash + 1);
    }
    final separator = rest.indexOf(':');
    if (separator <= 0 || separator == rest.length - 1) return null;
    return (
      source: source,
      kind: rest.substring(0, separator),
      id: rest.substring(separator + 1),
    );
  }

  /// `audio:123` -> `123`. Scoped-media storage keys never travel: a backup
  /// stores the content ID, and the store rebuilds the key from `kind`. It also
  /// keeps a scoped ID that points at a local book recognizable as local data.
  static String _bareId(String id) {
    final separator = id.indexOf(':');
    if (separator < 0) return id;
    final scope = id.substring(0, separator);
    return scope == 'audio' || scope == 'manga'
        ? id.substring(separator + 1)
        : id;
  }

  /// 把一条本机历史记录整理成**可传输**的形态。
  ///
  /// 本机盒子的键是作用域键（`audio:123` / `manga:123`），而 `LibraryStore`
  /// 的 `_historyRecord(raw, id: key)` 会把它写进 `id` 字段；线上契约的 `id`
  /// 却只能是作品裸 id（见 `_idPattern`，不含冒号）。整包与热路径分片两个
  /// 编码器必须共用这一处 —— 分片只要混进一条 `audio:…`，
  /// `sanitizeHistory` 就会**拒收整份文件**，所有设备的所有进度一起停摆。
  ///
  /// 返回 null 表示这条记录线上不可表示（本机导入书、id 为空或非法）。调用
  /// 方按「剔除并计数」处理，不能让一条坏记录带走整份。
  static Map<String, dynamic>? wireHistoryRecord(
    Map<String, dynamic> record, {
    bool includeCover = true,
  }) {
    // `contentId` 才是作品裸 id；它缺失或为空时退回去解析 `id`（可能带作用域）。
    final contentId = record['contentId'];
    final id = _wireId(
      contentId is String && contentId.isNotEmpty ? contentId : record['id'],
    );
    if (id.isEmpty || id.startsWith('local_') || !_idPattern.hasMatch(id)) {
      return null;
    }
    // 未知作品类型写出去也只会被拒收，索性在这里就剔掉；缺省仍按 book 算，
    // 与旧的 `record['kind'] ?? 'book'` 一致。
    final rawKind = record['kind'];
    final kind = rawKind is String ? rawKind : 'book';
    if (!_kinds.contains(kind)) return null;
    final wire = <String, dynamic>{
      for (final entry in record.entries)
        if (entry.key != 'contentId') entry.key: entry.value,
      'id': id,
      'kind': kind,
      // 同步分片不带封面 URL（签名链接会过期、又占体积）；留空字符串而不是
      // 删键，保证解码后的规范形态一致、内容指纹不会假性不等。
      'cover': includeCover
          ? _portableCover(record['cover']?.toString() ?? '')
          : '',
    };
    // 其余 id 字段读者也会逐个校验，同样一个不合格就整份拒收。这里丢一个
    // 锚点（章内位置仍由 episode/progress 承载）换整份能同步，明显划算。
    for (final key in const [
      'bookId',
      'chapterId',
      'toneId',
      'seriesId',
      'episodeId',
    ]) {
      final value = wire[key];
      if (value == null || value == '') {
        wire.remove(key);
        continue;
      }
      final bare = _wireId(value);
      if (bare.isEmpty ||
          bare.startsWith('local_') ||
          !_idPattern.hasMatch(bare)) {
        wire.remove(key);
      } else if (bare != value) {
        wire[key] = bare;
      }
    }
    return wire;
  }

  /// 线上 id：任何已知作用域的存储键都还原成裸 id。真实作品 id 里不会有冒
  /// 号（`_idPattern` 就是这条契约），所以按首个冒号切一刀是安全的。
  static String _wireId(Object? value) {
    final raw = value is String ? value : value?.toString() ?? '';
    final bare = _bareId(raw);
    if (bare != raw) return bare;
    final separator = raw.indexOf(':');
    if (separator <= 0) return raw;
    return _kinds.contains(raw.substring(0, separator))
        ? raw.substring(separator + 1)
        : raw;
  }

  /// Mirrors `LibraryStore._dayKey`, which does not zero-pad its parts.
  static DateTime? _parseDayKey(String key) {
    final parts = key.split('-');
    if (parts.length != 3) return null;
    final year = int.tryParse(parts[0]);
    final month = int.tryParse(parts[1]);
    final day = int.tryParse(parts[2]);
    if (year == null || month == null || day == null) return null;
    if (year < 1 || year > 9999) return null;
    if (month < 1 || month > 12 || day < 1 || day > 31) return null;
    return DateTime(year, month, day);
  }

  /// 删除记录的 JSON 形态。身份解析不出来的（理论上不会有）直接跳过。
  List<Map<String, dynamic>> _shelfRemovedJson() {
    final result = <Map<String, dynamic>>[];
    for (final entry in shelfRemoved.entries) {
      final parts = _splitBare(entry.key);
      if (parts == null) continue;
      result.add({
        'kind': parts.kind,
        if (parts.source != ShelfIdentity.fanqie) 'source': parts.source,
        'id': parts.id,
        'removedAt': entry.value.millisecondsSinceEpoch,
      });
    }
    return result;
  }

  static Map<String, dynamic> _shelfJson(ShelfRecord record) => {
    'id': record.item.id,
    'kind': record.item.kind,
    'title': record.item.title,
    'cover': record.item.cover,
    'author': record.item.author,
    'badge': record.item.badge,
    'ep': record.item.ep,
    if (record.item.source != ShelfIdentity.fanqie)
      'source': record.item.source,
    if (record.item.intro.isNotEmpty) 'intro': record.item.intro,
    if (record.item.categories.isNotEmpty) 'categories': record.item.categories,
    if (record.item.creationStatus >= 0)
      'creationStatus': record.item.creationStatus,
    if (record.item.wordNumber > 0) 'wordNumber': record.item.wordNumber,
    if (record.item.seriesId != null) 'seriesId': record.item.seriesId,
    if (record.item.episodeId != null) 'episodeId': record.item.episodeId,
    'addedAt': record.addedAt.millisecondsSinceEpoch,
  };

  /// `null`/empty means "this file has no groups"; anything else must pass the
  /// store's strict structural validation before a single restore write.
  static Map<String, dynamic> _groups(dynamic value) {
    if (value == null) return const {};
    if (value is Map && value.isEmpty) return const {};
    if (value is! Map) throw const FormatException('分类数据格式有误');
    final valid = ShelfGroupStore.validateOrganization(value);
    // An explicit but empty organization is the same as no groups (D-B1):
    // never make restore require a ready group store for it.
    if ((valid['groups'] as Map).isEmpty &&
        (valid['assignments'] as Map).isEmpty) {
      return const {};
    }
    return valid;
  }

  static String _source(dynamic value) {
    if (value is! String || !ShelfIdentity.isValidSource(value)) {
      throw const FormatException('备份字段 source 无效');
    }
    return value;
  }

  static String _text(dynamic value, String label) {
    if (value == null) return '';
    if (value is! String || value.length > 8192) {
      throw FormatException('备份字段 $label 无效或过长');
    }
    return value;
  }

  static List<String> _categories(dynamic value) {
    if (value == null) return const [];
    if (value is! List || value.length > _maxCategories) {
      throw const FormatException('备份字段 categories 无效或过多');
    }
    final result = <String>[];
    for (final entry in value) {
      if (entry is! String || entry.length > 256) {
        throw const FormatException('备份字段 categories 无效或过长');
      }
      if (entry.isNotEmpty) result.add(entry);
    }
    return List.unmodifiable(result);
  }

  static Map<String, dynamic> _common(Map<String, dynamic> raw) {
    if (!_kinds.contains(raw['kind'])) throw const FormatException('备份含未知作品类型');
    final clean = <String, dynamic>{'id': _id(raw['id']), 'kind': raw['kind']};
    for (final key in ['title', 'cover', 'author', 'badge', 'ep']) {
      final value = raw[key] ?? '';
      if (value is! String || value.length > 8192) {
        throw FormatException('备份字段 $key 无效或过长');
      }
      clean[key] = key == 'cover' ? _portableCover(value) : value;
    }
    for (final key in ['seriesId', 'episodeId']) {
      if (raw[key] != null && raw[key] != '') clean[key] = _id(raw[key]);
    }
    return clean;
  }

  /// 备份里的来源标识；缺省表示番茄。非法值直接拒收，避免把一条脏记录
  /// 恢复成另一本书。
  static String? _historySource(dynamic value) {
    if (value == null) return null;
    if (value is! String ||
        !ShelfIdentity.sourcePattern.hasMatch(value) ||
        !ShelfIdentity.isValidSource(value)) {
      throw const FormatException('备份含无效来源标识');
    }
    return ShelfIdentity.normalizeSource(value);
  }

  static String _portableCover(String value) {
    final uri = Uri.tryParse(value);
    return uri != null &&
            (uri.scheme == 'https' || uri.scheme == 'http') &&
            uri.host.isNotEmpty &&
            uri.userInfo.isEmpty
        ? value
        : '';
  }

  static String _id(dynamic value) {
    if (value is! String ||
        !_idPattern.hasMatch(value) ||
        value.startsWith('local_')) {
      throw const FormatException('备份含无效作品标识或本地书籍记录');
    }
    return value;
  }

  static int _integer(dynamic value, String label, int max) {
    if (value is! int || value < 0 || value > max) {
      throw FormatException('备份字段 $label 无效');
    }
    return value;
  }

  static Map<String, dynamic> _map(dynamic value) {
    if (value is! Map<String, dynamic>) throw const FormatException('备份记录格式无效');
    return value;
  }

  static List<dynamic> _list(dynamic value) {
    if (value is! List || value.length > _maxRecords) {
      throw const FormatException('备份列表无效或超过 10000 条');
    }
    return value;
  }
}

/// 把任意 JSON 结构归一化成可比对的字符串：键排序、不掺时间戳。
///
/// 整包与进度分片都用它判断「云端那份和本机这份是不是同一份内容」。两者
/// 的 `createdAt` 每次编码都会取当前时间，直接比字节永远不相等。
String canonicalJsonFingerprint(Object? value) =>
    jsonEncode(LibraryBackup._canonicalJson(value));
