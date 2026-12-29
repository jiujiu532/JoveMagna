part of 'core_api.dart';

/// 0.9.0+10 智能书架与下载自动化协议（`smartShelfV1` 能力协商后暴露）：
/// 覆盖多分类差量批处理与分类重构、更新收件箱三态水位线与智能追更、
/// 每本接下来 N 话 / 未读 / 书签智能批量入队、仅 Wi-Fi 下载门控与读后清理预览执行。
abstract interface class SmartShelfApi {
  Future<void> setCategories(
    String revision,
    List<String> bookKeys, {
    List<String> addCategories = const <String>[],
    List<String> removeCategories = const <String>[],
  });

  Future<void> setBookAutoDownload(
    String revision,
    List<String> bookKeys, {
    required bool enabled,
  });

  Future<List<String>> manageCategory(
    String revision, {
    required String mode,
    String name = '',
    String newName = '',
    List<String> order = const <String>[],
  });

  Future<({List<LibraryUpdate> items, int lastViewedAtMs, int unviewedCount})>
  listUpdatesInbox();

  Future<int> ackUpdates({int seenThroughMs = 0});

  Future<RefreshReport> smartRefresh(
    List<String> bookKeys, {
    bool smart = true,
    bool force = false,
  });

  Future<SmartEnqueueResult> smartEnqueue({
    required List<String> bookKeys,
    required String mode,
    int limit = 0,
    String editionKey = '',
  });

  Future<DownloadSummary> setDownloadNetworkState({
    bool? unmeteredWifi,
    bool? allowCellularOnce,
  });

  Future<ReadCleanupResult> cleanupReadChapters({
    bool dryRun = true,
    int keepRecentPerBook = 0,
    bool protectBookmarked = true,
    List<String> bookKeys = const <String>[],
  });
}

class _LoopbackSmartShelf implements SmartShelfApi {
  _LoopbackSmartShelf(this._api);

  final LoopbackCoreApi _api;
  final _pending = <String, _PendingRefresh>{};
  int _seq = 0;

  String _operation() =>
      'smart-${DateTime.now().microsecondsSinceEpoch}-${++_seq}';

  @override
  Future<void> setCategories(
    String revision,
    List<String> bookKeys, {
    List<String> addCategories = const <String>[],
    List<String> removeCategories = const <String>[],
  }) async {
    await _api._jsonRequest(
      'POST',
      '/v1/library/batch',
      body: <String, Object?>{
        'operationId': _operation(),
        'baseRevision': revision,
        'action': 'set_categories',
        'bookKeys': bookKeys,
        if (addCategories.isNotEmpty) 'addCategories': addCategories,
        if (removeCategories.isNotEmpty) 'removeCategories': removeCategories,
      },
    );
  }

  @override
  Future<void> setBookAutoDownload(
    String revision,
    List<String> bookKeys, {
    required bool enabled,
  }) async {
    await _api._jsonRequest(
      'POST',
      '/v1/library/batch',
      body: <String, Object?>{
        'operationId': _operation(),
        'baseRevision': revision,
        'action': 'auto_download',
        'bookKeys': bookKeys,
        'autoDownload': enabled,
      },
    );
  }

  @override
  Future<List<String>> manageCategory(
    String revision, {
    required String mode,
    String name = '',
    String newName = '',
    List<String> order = const <String>[],
  }) async {
    final data = await _api._jsonRequest(
      'POST',
      '/v1/library/categories',
      body: <String, Object?>{
        'operationId': _operation(),
        if (revision.isNotEmpty) 'baseRevision': revision,
        'mode': mode,
        if (name.isNotEmpty) 'name': name,
        if (newName.isNotEmpty) 'newName': newName,
        if (order.isNotEmpty) 'order': order,
      },
    );
    final raw = data['categories'];
    if (raw is! List) return const <String>[];
    return raw.map((e) => e.toString()).where((s) => s.isNotEmpty).toList();
  }

  @override
  Future<({List<LibraryUpdate> items, int lastViewedAtMs, int unviewedCount})>
  listUpdatesInbox() async {
    final data = await _api._jsonRequest('GET', '/v1/library/updates');
    final rawItems = data['items'];
    final items = rawItems is List
        ? rawItems
              .whereType<Map<Object?, Object?>>()
              .map((m) => LibraryUpdate.fromJson(m.cast<String, Object?>()))
              .toList()
        : const <LibraryUpdate>[];
    final lastViewedAtMs = (data['lastViewedAtMs'] as num?)?.toInt() ?? 0;
    final unviewedCount =
        (data['unviewedCount'] as num?)?.toInt() ??
        items.where((u) => u.unviewed).length;
    return (
      items: items,
      lastViewedAtMs: lastViewedAtMs,
      unviewedCount: unviewedCount,
    );
  }

  @override
  Future<int> ackUpdates({int seenThroughMs = 0}) async {
    final data = await _api._jsonRequest(
      'POST',
      '/v1/library/updates/ack',
      body: <String, Object?>{
        if (seenThroughMs > 0) 'seenThroughMs': seenThroughMs,
      },
    );
    return (data['lastViewedAtMs'] as num?)?.toInt() ?? seenThroughMs;
  }

  @override
  Future<RefreshReport> smartRefresh(
    List<String> bookKeys, {
    bool smart = true,
    bool force = false,
  }) {
    // 排序仅用于合并同参在途请求；重发时保留原始顺序以匹配核心幂等指纹。
    final key = '$smart|$force|${jsonEncode(bookKeys.toList()..sort())}';
    final task = _pending.putIfAbsent(
      key,
      () => _PendingRefresh(_operation(), List.unmodifiable(bookKeys)),
    );
    return task.running ??=
        _runSmartRefresh(key, task, smart: smart, force: force).whenComplete(
          () {
            task.running = null;
          },
        );
  }

  Future<RefreshReport> _runSmartRefresh(
    String key,
    _PendingRefresh task, {
    required bool smart,
    required bool force,
  }) async {
    const path = '/v1/library/refresh';
    const timeout = Duration(seconds: 30);
    try {
      if (task.taskId == null) {
        final start = await _api
            ._jsonRequest(
              'POST',
              path,
              body: <String, Object?>{
                'operationId': task.operationId,
                'bookKeys': task.bookKeys,
                'smart': smart,
                'force': force,
              },
            )
            .timeout(timeout);
        final id = start['taskId'];
        if (id is! String || id.trim().isEmpty) {
          throw const FormatException('缺少追更任务号');
        }
        task.taskId = id;
      }

      final idle = Stopwatch()..start();
      var completed = 0;
      Map<String, Object?> data;
      do {
        await Future<void>.delayed(const Duration(milliseconds: 450));
        data = await _api
            ._jsonRequest(
              'GET',
              path,
              query: <String, String>{'taskId': task.taskId!},
            )
            .timeout(timeout);
        if (data['taskId'] != task.taskId || data['done'] is! bool) {
          throw const FormatException('追更任务号或状态不符');
        }
        final count =
            ((data['checked'] as num?)?.toInt() ?? 0) +
            (data['failures'] as Map? ?? const <Object?, Object?>{}).length +
            (data['skipped'] as Map? ?? const <Object?, Object?>{}).length;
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
            : const <String, String>{},
        skipped: rawSkipped is Map
            ? rawSkipped.map((k, v) => MapEntry(k.toString(), v.toString()))
            : const <String, String>{},
        autoEnqueued: (data['autoEnqueued'] as num?)?.toInt() ?? 0,
      );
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
  Future<SmartEnqueueResult> smartEnqueue({
    required List<String> bookKeys,
    required String mode,
    int limit = 0,
    String editionKey = '',
  }) async {
    final data = await _api._jsonRequest(
      'POST',
      '/v1/downloads/smart-enqueue',
      body: <String, Object?>{
        'bookKeys': bookKeys,
        'mode': mode,
        if (limit > 0) 'limit': limit,
        if (editionKey.isNotEmpty) 'editionKey': editionKey,
      },
    );
    return SmartEnqueueResult.fromJson(data);
  }

  @override
  Future<DownloadSummary> setDownloadNetworkState({
    bool? unmeteredWifi,
    bool? allowCellularOnce,
  }) async {
    final data = await _api._jsonRequest(
      'POST',
      '/v1/downloads/network-state',
      body: <String, Object?>{
        'unmeteredWifi': ?unmeteredWifi,
        'allowCellularOnce': ?allowCellularOnce,
      },
    );
    return DownloadSummary.fromJson(data);
  }

  @override
  Future<ReadCleanupResult> cleanupReadChapters({
    bool dryRun = true,
    int keepRecentPerBook = 0,
    bool protectBookmarked = true,
    List<String> bookKeys = const <String>[],
  }) async {
    final data = await _api._jsonRequest(
      'POST',
      '/v1/downloads/cleanup-read',
      body: <String, Object?>{
        'dryRun': dryRun,
        'keepRecentPerBook': keepRecentPerBook.clamp(0, 50),
        'protectBookmarked': protectBookmarked,
        if (bookKeys.isNotEmpty) 'bookKeys': bookKeys,
      },
    );
    return ReadCleanupResult.fromJson(data);
  }
}
