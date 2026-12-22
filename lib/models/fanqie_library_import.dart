/// Credential-free projection shared by Android import and the local converter.
/// Only explicit novel records enter the reader; audio/comic identities differ.
library;

import 'media_item.dart';

bool resolveFanqieChapter(Map<String, dynamic> record, List<Chapter> chapters) {
  final chapterId = record['chapterId'];
  if (chapterId == null) return false;
  final index = chapters.indexWhere((c) => c.itemId == chapterId);
  if (index < 0) return false;
  record['episode'] = index;
  record['chapterCount'] = chapters.length;
  record['progress'] = index / chapters.length;
  record['ep'] = '第 ${index + 1} 章';
  return true;
}

class FanqieShelfCoverage {
  const FanqieShelfCoverage({
    required this.expected,
    required this.received,
    required this.problem,
  });

  final int? expected;
  final int received;
  final String? problem;

  Map<String, dynamic> toJson() => {
    'expected': ?expected,
    'received': received,
    'problem': ?problem,
  };

  static FanqieShelfCoverage? fromJson(Object? value) {
    if (value is! Map || value['received'] is! int) return null;
    return FanqieShelfCoverage(
      expected: value['expected'] as int?,
      received: value['received'] as int,
      problem: value['problem'] as String?,
    );
  }

  bool get verified => expected == received && problem == null;
  bool get incomplete => problem != null || (expected != null && !verified);
  bool get unverified => !verified && !incomplete;

  String get message {
    final counts = expected == null
        ? '上游未提供总数，实收 $received 本'
        : '应有 $expected 本，实收 $received 本';
    if (verified) return '书架对账一致：$counts。';
    if (incomplete) {
      return '书架未导入：$counts。${problem ?? '数量不一致'}，请重新采集。';
    }
    return '书架无法核对：$counts，可能不完整。';
  }
}

class FanqieLibraryImport {
  final Map<String, Map<String, dynamic>> _books = {};
  final Map<String, Map<String, dynamic>> _positions = {};
  final Set<String> _shelfIds = {};
  final Set<String> _deletedShelfIds = {};
  final Set<String> _activeShelfIds = {};
  final Map<String, int> _pendingPages = {};
  int? _expected;
  String? _shelfProblem;
  bool _hasShelfSource = false;
  bool _shelfSourceFailed = false;
  bool _observedShelf = false;
  int received = 0;
  int failed = 0;
  int incomplete = 0;
  int skipped = 0;

  static bool isShelfResource(Object? resource) =>
      resource == 'shelf_list' ||
      resource == 'shelf_info' ||
      resource == 'folder_list' ||
      resource == 'folder_detail';

  static bool _isDeleted(Map raw) =>
      raw['is_delete'] == true ||
      raw['is_delete'] == 1 ||
      raw['is_delete'] == '1';

  FanqieShelfCoverage get shelfCoverage => FanqieShelfCoverage(
    expected: _expected,
    received: _activeShelfIds.length,
    problem: _shelfProblem ?? (_pendingPages.isNotEmpty ? '书架分页未完成' : null),
  );

  FanqieShelfCoverage? get observedCoverage =>
      _observedShelf ? shelfCoverage : null;

  void markShelfIncomplete(String reason) => _shelfProblem ??= reason;

  void _recordExpected(int total) {
    if (_expected != null && _expected != total) {
      _shelfProblem ??= '上游书架总数发生变化';
    } else {
      _expected = total;
    }
  }

  static int? _listCount(Map data) {
    for (final field in [
      'book_shelf_info_all',
      'book_shelf_info',
      'book_list',
      'data_list',
    ]) {
      final value = data[field];
      if (value is List) return value.length;
    }
    return null;
  }

  void _observePage(Map<String, dynamic> source, dynamic data) {
    final resource = source['resource'];
    final snapshot = resource == 'shelf_list' || resource == 'shelf_info';
    if (data is! Map) {
      if (data is! List) _shelfProblem ??= '书架响应缺少数据';
      return;
    }
    final key = '$resource:${source['folderId'] ?? ''}';
    final offset = int.tryParse('${source['offset'] ?? 0}');
    if ((_pendingPages.remove(key) ?? 0) != offset) {
      markShelfIncomplete('书架分页不连续');
    }
    final more = data['has_more'];
    final all = data['is_all'];
    if ((more != null && more is! bool) || (all != null && all is! bool)) {
      markShelfIncomplete('书架分页标记无效');
    } else if (more == true || all == false) {
      final next = int.tryParse('${data['next_offset']}');
      if (more == false ||
          next == null ||
          offset == null ||
          next <= offset ||
          next > 100000) {
        markShelfIncomplete('书架分页未完成，缺少有效的下一页');
      } else {
        _pendingPages[key] = next;
      }
    }
    if (!snapshot) return;
    const listFields = [
      'book_shelf_info_all',
      'book_shelf_info',
      'book_list',
      'data_list',
    ];
    final present = listFields.where(data.containsKey).toList();
    if (present.isNotEmpty && !present.any((field) => data[field] is List)) {
      markShelfIncomplete('书架响应缺少有效列表');
    }
    final listCount = _listCount(data);
    final snapshotLimit = source['snapshotLimit'];
    if (snapshotLimit is int &&
        snapshotLimit > 0 &&
        listCount != null &&
        listCount < snapshotLimit &&
        more != true &&
        all != false) {
      // A snapshot shorter than the requested upstream count bound proves no
      // further rows exist even though this endpoint omits an explicit total.
      _recordExpected(listCount);
    }
    for (final field in ['total_count', 'total']) {
      if (!data.containsKey(field)) continue;
      final total = int.tryParse('${data[field]}');
      if (total == null || total < 0) {
        _shelfProblem ??= '书架总数无效';
      } else {
        _recordExpected(total);
      }
    }
  }

  void addSource(Map<String, dynamic> source) {
    final resource = source['resource'];
    final status = source['status'];
    final shelf = isShelfResource(resource);
    if (shelf) _observedShelf = true;
    if (status == 'received') {
      received++;
    } else if (status == 'incomplete') {
      // 采集层已判定这一来源没有走完（分页中断、分页标记缺失或达到上限）。
      // 已收到的条目仍可供历史导入使用，但书架不能被当作完整快照。
      incomplete++;
      if (shelf) {
        _shelfSourceFailed = true;
        _shelfProblem ??= '书架分页未完成';
      }
    } else {
      failed++;
      if (shelf) {
        _shelfSourceFailed = true;
        _shelfProblem ??= '书架接口读取失败';
      }
      return;
    }
    final payload = source['payload'];
    if (payload is! Map || !const [0, '0'].contains(payload['code'])) {
      if (shelf) {
        _shelfSourceFailed = true;
        _shelfProblem ??= status == 'incomplete' ? '书架分页未完成' : '书架接口响应无效';
      }
      return;
    }
    final data = payload['data'];
    if (resource == 'book_detail') {
      if (data is Map) _metadata(data);
      return;
    }
    if (resource == 'history' && data is Map) {
      for (final raw in data['data_list'] as List? ?? const []) {
        if (raw is! Map) continue;
        if (!_novel(raw) || _isDeleted(raw)) {
          skipped++;
          continue;
        }
        final record = _include(raw);
        if (record == null) continue;
        final time = _time(raw);
        if (time > (record['time'] as int)) record['time'] = time;
      }
    } else if (shelf) {
      _observePage(source, data);
      if (resource == 'folder_list') return;
      _hasShelfSource = true;
      void visit(dynamic value) {
        if (value is List) {
          for (final item in value) {
            visit(item);
          }
        } else if (value is Map) {
          final id = _id(value['book_id_str']) ?? _id(value['book_id']);
          if (value.containsKey('book_type') ||
              value.containsKey('book_id') ||
              value.containsKey('book_id_str')) {
            if (id == null || int.tryParse('${value['book_type']}') == null) {
              skipped++;
              _shelfProblem ??= '书架条目缺少有效 ID 或类型';
              return;
            }
            if (_isDeleted(value)) {
              skipped++;
              _deletedShelfIds.add(id);
              _activeShelfIds.remove(id);
              _shelfIds.remove(id);
              return;
            }
            if (!_deletedShelfIds.contains(id)) _activeShelfIds.add(id);
            if (!_novel(value)) {
              skipped++;
              return;
            }
            // A book record's nested maps/lists are its own fields
            // (author info, nested recommendations), not more shelf
            // entries. Recursing into them would import recommendations
            // and related books as if the user had shelved them.
            final record = _include(value);
            if (record != null) {
              if (!_deletedShelfIds.contains(id)) {
                _shelfIds.add(id);
              }
              final time = _time(value);
              if (time > (record['time'] as int)) record['time'] = time;
            }
            return;
          }
          for (final entry in value.entries) {
            final key = entry.key.toString().toLowerCase();
            if (key.contains('recommend') || key.contains('delete')) {
              continue;
            }
            final child = entry.value;
            if (child is Map || child is List) visit(child);
          }
        }
      }

      if (resource == 'folder_detail' || data is! Map) {
        visit(data);
      } else {
        for (final name in [
          'book_shelf_info_all',
          'book_shelf_info',
          'book_list',
          'data_list',
        ]) {
          if (data[name] is List) visit(data[name]);
        }
      }
    } else if ((resource == 'progress_list' || resource == 'progress_batch') &&
        data is List) {
      for (final raw in data) {
        if (raw is! Map || !_novel(raw)) continue;
        final record = _include(raw);
        final chapter = _id(raw['item_id']);
        if (record == null || chapter == null) continue;
        final id = record['id'] as String;
        final time = _time(raw);
        final previous = _positions[id];
        if (previous != null && time < (previous['time'] as int)) continue;
        _positions[id] = {
          'time': time,
          'chapterId': chapter,
          // Preserve evidence, never reinterpret paragraph offsets as UTF-16.
          'officialAnchor': {
            for (final key in [
              'order',
              'real_chapter_order',
              'paragraph_id',
              'paragraph_offset',
              'item_progress_rate',
              'progress_rate',
            ])
              if (raw[key] is num || raw[key] is String) key: raw[key],
          },
        };
      }
    }
  }

  bool _novel(Map raw) => raw['book_type']?.toString() == '0';

  Map<String, dynamic>? _include(Map raw) {
    final id = _id(raw['book_id_str']) ?? _id(raw['book_id']);
    if (id == null) return null;
    final record = _books.putIfAbsent(
      id,
      () => {
        'id': id,
        'bookId': id,
        'kind': 'book',
        'title': '',
        'cover': '',
        'author': '',
        'time': 0,
        'fanqieImported': true,
      },
    );
    _fill(record, raw);
    return record;
  }

  void _metadata(Map raw) {
    final id = _id(raw['book_id']);
    // Metadata alone is not proof of a shelf/history relationship.
    if (id == null) return;
    final record = _books[id];
    if (record != null) _fill(record, raw);
  }

  void _fill(Map<String, dynamic> record, Map raw) {
    for (final field in {
      'title': 'book_name',
      'cover': 'thumb_url',
      'author': 'author',
    }.entries) {
      final value = raw[field.value];
      if (value is String && value.isNotEmpty && value.length <= 8192) {
        if (field.key == 'cover') {
          final uri = Uri.tryParse(value);
          if (uri == null ||
              !const ['http', 'https'].contains(uri.scheme) ||
              uri.host.isEmpty ||
              uri.userInfo.isNotEmpty) {
            continue;
          }
        }
        record[field.key] = value;
      }
    }
  }

  Set<String> get shelfIds => Set<String>.unmodifiable(_shelfIds);

  bool get hasShelfSource => _hasShelfSource;

  bool get shelfSourceFailed => _shelfSourceFailed;

  List<Map<String, dynamic>> get shelfRecords => [
    for (final record in records)
      if (_shelfIds.contains(record['id'])) record,
  ];

  List<Map<String, dynamic>> get records => [
    for (final entry in _books.entries)
      {
        ...entry.value,
        if (_positions[entry.key] case final position?) ...{
          'chapterId': position['chapterId'],
          'officialAnchor': position['officialAnchor'],
          'time': (entry.value['time'] as int) > (position['time'] as int)
              ? entry.value['time']
              : position['time'],
        },
      },
  ];

  static int _time(Map raw) {
    final ms = int.tryParse('${raw['read_timestamp_ms']}') ?? 0;
    final seconds = int.tryParse('${raw['read_timestamp']}') ?? 0;
    final time = ms > 0 ? ms : seconds * 1000;
    return time >= 0 && time <= 8640000000000000 ? time : 0;
  }

  static String? _id(dynamic value) {
    final text = value?.toString() ?? '';
    return RegExp(r'^[0-9]{1,20}$').hasMatch(text) &&
            !RegExp(r'^0+$').hasMatch(text)
        ? text
        : null;
  }
}
