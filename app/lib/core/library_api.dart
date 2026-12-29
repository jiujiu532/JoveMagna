part of 'core_api.dart';

class LibraryConflict implements Exception {
  const LibraryConflict();
}

class LibrarySnapshot {
  const LibrarySnapshot(this.revision, this.items);
  final String revision;
  final List<ShelfEntry> items;
}

class LibraryUpdate {
  const LibraryUpdate({
    required this.bookKey,
    required this.chapterKey,
    required this.chapterId,
    required this.title,
    required this.addedAtMs,
    this.editionKey = '',
    this.readState = '',
    this.downloaded = false,
    this.unviewed = false,
  });
  final String bookKey;
  final String chapterKey;
  final String chapterId;
  final String title;
  final int addedAtMs;
  final String editionKey;
  final String readState;
  final bool downloaded;
  final bool unviewed;

  factory LibraryUpdate.fromJson(Map<String, Object?> m) => LibraryUpdate(
    bookKey: m['bookKey'] as String? ?? '',
    chapterKey: m['chapterKey'] as String? ?? '',
    chapterId: m['chapterId'] as String? ?? '',
    title: m['title'] as String? ?? '',
    addedAtMs: (m['addedAtMs'] as num?)?.toInt() ?? 0,
    editionKey: m['editionKey'] as String? ?? '',
    readState: m['readState'] as String? ?? '',
    downloaded: m['downloaded'] == true,
    unviewed: m['unviewed'] == true,
  );
}

class RefreshReport {
  const RefreshReport({
    this.checked = 0,
    this.added = 0,
    this.failures = const {},
    this.skipped = const {},
    this.autoEnqueued = 0,
  });
  final int checked;
  final int added;

  /// 仅返回失败的书籍及可展示原因，按来源重试不能把成功的书再查一次。
  final Map<String, String> failures;

  /// 智能追更跳过的书籍及原因（如尚有未读、冷却期内已查），不计入失败重试。
  final Map<String, String> skipped;

  /// 本次检查发现新话后自动入队下载的章节数。
  final int autoEnqueued;
}

abstract interface class LibraryApi {
  Future<LibrarySnapshot> summary();
  Future<void> batch(
    String revision,
    List<String> bookKeys, {
    required String action,
    String category = '',
    bool? following,
  });
  Future<List<LibraryUpdate>> updates();
  Future<RefreshReport> refresh(List<String> bookKeys);
  Future<MangaDetail?> cachedDetail(String sourceId, String bookId);
  Future<void> mark(
    MangaDetail detail,
    List<ChapterSummary> chapters,
    String mode, {
    String beforeKey = '',
    Set<String> filters = const {},
    bool allMatching = false,
  });
}

class _PendingRefresh {
  _PendingRefresh(this.operationId, this.bookKeys);

  final String operationId;
  final List<String> bookKeys;
  String? taskId;
  Future<RefreshReport>? running;
}

class _LoopbackLibrary implements LibraryApi {
  _LoopbackLibrary(this.core);
  final LoopbackCoreApi core;

  final _pending = <String, _PendingRefresh>{};

  int _seq = 0;
  String _operation() => '${DateTime.now().microsecondsSinceEpoch}-${++_seq}';

  @override
  Future<LibrarySnapshot> summary() async {
    final items = <ShelfEntry>[];
    String? revision;
    while (true) {
      final data = await core._jsonRequest(
        'GET',
        '/v1/library/summary',
        query: {
          'offset': '${items.length}',
          'limit': '256',
          'revision': ?revision,
        },
      );
      revision ??= data['revision'] as String;
      if (revision != data['revision']) throw const LibraryConflict();
      final page = data['items'] as List;
      items.addAll(
        page.map((entry) => ShelfEntry.fromJson(entry as Map<String, Object?>)),
      );
      if (items.length == (data['total'] as int)) {
        return LibrarySnapshot(revision, items);
      }
      if (items.length > (data['total'] as int)) throw const LibraryConflict();
      if (page.isEmpty) throw const FormatException('书架数据不完整');
    }
  }

  @override
  Future<void> batch(
    String revision,
    List<String> bookKeys, {
    required String action,
    String category = '',
    bool? following,
  }) async {
    await core._jsonRequest(
      'POST',
      '/v1/library/batch',
      body: {
        'operationId': _operation(),
        'baseRevision': revision,
        'action': action,
        'bookKeys': bookKeys,
        if (category.isNotEmpty) 'category': category,
        'following': ?following,
      },
    );
  }

  @override
  Future<List<LibraryUpdate>> updates() async {
    final data = await core._jsonRequest('GET', '/v1/library/updates');
    return (data['items'] as List)
        .map((item) => LibraryUpdate.fromJson(item as Map<String, Object?>))
        .toList();
  }

  @override
  Future<RefreshReport> refresh(List<String> bookKeys) {
    // 排序仅用于识别同一书集。Go 的幂等指纹包含原顺序，丢失回执时必须原样重发。
    final key = jsonEncode(bookKeys.toList()..sort());
    final task = _pending.putIfAbsent(
      key,
      () => _PendingRefresh(_operation(), List.unmodifiable(bookKeys)),
    );
    return task.running ??= _runRefresh(key, task).whenComplete(() {
      task.running = null;
    });
  }

  Future<RefreshReport> _runRefresh(String key, _PendingRefresh task) async {
    const path = '/v1/library/refresh';
    const timeout = Duration(seconds: 30);
    try {
      if (task.taskId == null) {
        final data = await core
            ._jsonRequest(
              'POST',
              path,
              body: {
                'operationId': task.operationId,
                'bookKeys': task.bookKeys,
              },
            )
            .timeout(timeout);
        final id = data['taskId'];
        if (id is! String || id.trim().isEmpty) {
          throw const FormatException('缺少追更任务号');
        }
        task.taskId = id;
      }

      // 单书检查最多 30 秒。只限制无进展的等待，长书单可持续完成。
      final idle = Stopwatch()..start();
      var completed = 0;
      Map<String, Object?> data;
      do {
        await Future<void>.delayed(const Duration(milliseconds: 450));
        data = await core
            ._jsonRequest('GET', path, query: {'taskId': task.taskId!})
            .timeout(timeout);
        if (data['taskId'] != task.taskId || data['done'] is! bool) {
          throw const FormatException('追更任务号或状态不符');
        }
        final count =
            ((data['checked'] as num?)?.toInt() ?? 0) +
            (data['failures'] as Map? ?? const {}).length +
            (data['skipped'] as Map? ?? const {}).length;
        if (count > completed) {
          completed = count;
          idle.reset();
        } else if (data['done'] != true &&
            idle.elapsed >= const Duration(minutes: 1)) {
          throw TimeoutException('追更检查暂未完成，请重试');
        }
      } while (data['done'] != true);
      final rawFailures = data['failures'];
      final rawSkipped = data['skipped'];
      final report = RefreshReport(
        checked: (data['checked'] as num?)?.toInt() ?? 0,
        added: (data['added'] as num?)?.toInt() ?? 0,
        failures: rawFailures is Map
            ? rawFailures.map((k, v) => MapEntry(k.toString(), v.toString()))
            : const {},
        skipped: rawSkipped is Map
            ? rawSkipped.map((k, v) => MapEntry(k.toString(), v.toString()))
            : const {},
        autoEnqueued: (data['autoEnqueued'] as num?)?.toInt() ?? 0,
      );
      // Go 在发布终态时将每本目标恰好归入成功、失败或跳过；不完整的回包仍可按原任务重读。
      final targetSet = task.bookKeys.toSet();
      if (report.checked < 0 ||
          report.added < 0 ||
          report.checked + report.failures.length + report.skipped.length !=
              task.bookKeys.length ||
          !targetSet.containsAll(report.failures.keys) ||
          !targetSet.containsAll(report.skipped.keys) ||
          report.failures.keys.any(report.skipped.containsKey)) {
        throw const FormatException('追更结果与本轮书目不符');
      }
      _pending.remove(key);
      return report;
    } on _CoreHttpError catch (error) {
      // 当前核心 GET 仅在查无任务时返回 400 INVALID_TARGET。读失败不自动重发。
      if (error.status == HttpStatus.badRequest ||
          error.status == HttpStatus.notFound ||
          error.status == HttpStatus.gone) {
        _pending.remove(key);
      }
      rethrow;
    } on LibraryConflict {
      if (task.taskId == null) _pending.remove(key);
      rethrow;
    }
  }

  @override
  Future<MangaDetail?> cachedDetail(String sourceId, String bookId) async {
    MangaDetail? detail;
    final chapters = <ChapterSummary>[];
    while (true) {
      final data = await core._jsonRequest(
        'GET',
        '/v1/books/chapters',
        query: {
          'source': sourceId,
          'id': bookId,
          'offset': '${chapters.length}',
          'limit': '256',
          if (detail != null) ...{
            'catalogRevision': detail.catalogRevision,
            'stateRevision': '${detail.stateRevision}',
          },
        },
      );
      if (data['detail'] == null) {
        if (detail != null) throw const LibraryConflict();
        return null;
      }
      final page = MangaDetail.fromJson(data['detail'] as Map<String, Object?>);
      detail ??= page;
      if (page.sourceId != sourceId ||
          page.bookId != bookId ||
          page.catalogRevision != detail.catalogRevision ||
          page.stateRevision != detail.stateRevision) {
        throw const LibraryConflict();
      }
      chapters.addAll(page.chapters);
      if (chapters.length == (data['total'] as int)) {
        return detail.copyWith(chapters: chapters);
      }
      if (chapters.length > (data['total'] as int)) {
        throw const LibraryConflict();
      }
      if (page.chapters.isEmpty) throw const FormatException('目录数据不完整');
    }
  }

  @override
  Future<void> mark(
    MangaDetail detail,
    List<ChapterSummary> chapters,
    String mode, {
    String beforeKey = '',
    Set<String> filters = const {},
    bool allMatching = false,
    String? readerId,
  }) async {
    final automatic = mode == 'autoRead' || mode == 'autoProgress';
    if (automatic && ReadingPolicy.incognito(core)) return;
    if (automatic && core.reader != null && readerId == null) {
      throw const LibraryConflict();
    }
    final receipt = await core._jsonRequest(
      'POST',
      '/v1/library/batch',
      body: {
        'operationId': _operation(),
        'action': 'chapters',
        'mode': mode,
        'sourceId': detail.sourceId,
        'bookId': detail.bookId,
        'catalogRevision': detail.catalogRevision,
        'stateRevision': detail.stateRevision,
        'editionKey': chapters.first.editionKey,
        'chapterKeys': chapters.map((c) => c.chapterKey).toList(),
        'readerId': ?readerId,
        if (automatic) 'markRevision': chapters.single.markRevision,
        if (beforeKey.isNotEmpty) 'beforeKey': beforeKey,
        if (filters.isNotEmpty) 'filters': filters.toList(),
        'allMatching': allMatching,
      },
    );
    if (receipt['ok'] != true) throw const FormatException('章节操作回执无效');
  }
}
