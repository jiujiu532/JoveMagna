import 'dart:async';

import 'package:flutter/foundation.dart';

import 'core_api.dart';
import 'models.dart';
import 'native_bridge.dart';

typedef DownloadNotificationSink = Future<void> Function({
  required int id,
  required String title,
  required String body,
  required int progress,
  required int max,
  required bool ongoing,
  required bool cancel,
});

Future<void> _defaultNotificationSink({
  required int id,
  required String title,
  required String body,
  required int progress,
  required int max,
  required bool ongoing,
  required bool cancel,
}) => NativeCoreBridge.updateProgressNotification(
  id: id,
  title: title,
  body: body,
  progress: progress,
  maxProgress: max,
  ongoing: ongoing,
  dismiss: cancel,
);

/// 轻量通知只含任务，不含文件列表。后台断开；回到前台直接对账，不回放过期进度。
class DownloadFeed extends ChangeNotifier {
  static const int notificationId = 1090;

  DownloadFeed(
    this.api,
    this._summary,
    this.onLibraryChanged,
    this.onError, {
    this.settingsProvider,
    Future<bool> Function()? wifiProbe,
    DownloadNotificationSink? notificationSink,
  }) : _wifiProbe = wifiProbe ?? NativeCoreBridge.isUnmeteredWifi,
       _notificationSink = notificationSink ?? _defaultNotificationSink,
       _knownUnmeteredWifi = _summary?.unmeteredWifi ?? true,
       _hadActiveDownloads = (_summary?.active ?? 0) > 0;

  final CoreApi api;
  final VoidCallback onLibraryChanged;
  final VoidCallback onError;
  final AppSettings Function()? settingsProvider;
  final Future<bool> Function() _wifiProbe;
  final DownloadNotificationSink _notificationSink;

  DownloadSummary? _summary;
  DownloadsOverview? overview;
  bool failed = false;
  bool _visible = false;
  bool _foreground = true;
  bool _dirty = true;
  bool _closed = false;
  bool _knownUnmeteredWifi;
  bool _hadActiveDownloads;
  bool _following = false;
  bool _networkSyncQueued = false;
  Future<void>? _networkSyncing;
  DateTime? _lastNotificationAt;
  int? _lastNotifiedActive;
  bool? _lastNotifiedWaitingWifi;
  Timer? _retry;
  int _generation = 0;
  int _detailTicket = 0;
  Future<void>? _loading;

  AppSettings get _settings => settingsProvider?.call() ?? const AppSettings();

  int get active =>
      _summary?.active ??
      overview?.tasks
          .where(
            (task) => task.status == 'queued' || task.status == 'downloading',
          )
          .length ??
      0;

  void start() {
    if (active > 0) {
      sync();
    }
  }

  void show(bool visible) {
    _visible = visible;
    if (visible && _dirty) unawaited(refresh());
  }

  void foreground(bool value) {
    if (_foreground == value) return;
    _foreground = value;
    sync();
    if (value && _visible && _dirty) {
      unawaited(refresh());
    }
  }

  /// 按需探测非计费 Wi-Fi 并同步至核心：默认冷启动（`!downloadWifiOnly && active == 0`）零探测零请求。
  Future<void> syncNetworkPolicy() {
    if (_closed) return Future<void>.value();
    if (_networkSyncing != null) {
      _networkSyncQueued = true;
      return _networkSyncing!;
    }
    Future<void> loop() async {
      do {
        _networkSyncQueued = false;
        await _syncNetworkPolicyOnce();
      } while (_networkSyncQueued && !_closed);
    }

    return _networkSyncing = loop().whenComplete(() {
      _networkSyncing = null;
    });
  }

  Future<void> _syncNetworkPolicyOnce() async {
    if (_closed) return;
    final smart = api.smartShelf;
    final wifiOnly = _settings.downloadWifiOnly;
    final wasWaitingWifi =
        (_summary?.waitingForWifi ?? false) ||
        (overview?.waitingForWifi ?? false);
    if (!wifiOnly) {
      if (wasWaitingWifi) {
        if (_summary case final prevSummary? when prevSummary.waitingForWifi) {
          _summary = DownloadSummary(
            epoch: prevSummary.epoch,
            cursor: prevSummary.cursor,
            offlineRevision: prevSummary.offlineRevision,
            active: prevSummary.active,
            tasks: prevSummary.tasks,
            waitingForWifi: false,
            unmeteredWifi: prevSummary.unmeteredWifi,
            allowCellularOnce: prevSummary.allowCellularOnce,
          );
        }
        if (overview case final old? when old.waitingForWifi) {
          overview = DownloadsOverview(
            tasks: old.tasks,
            offlineBooks: old.offlineBooks,
            storage: old.storage,
            waitingForWifi: false,
            unmeteredWifi: old.unmeteredWifi,
            allowCellularOnce: old.allowCellularOnce,
          );
          notifyListeners();
        }
        if (!_following && _summary != null && _foreground) {
          unawaited(_follow(++_generation));
        }
      }
    }
    if (smart == null || !_foreground) return;
    if (!wifiOnly && active <= 0 && !wasWaitingWifi) return;

    bool isWifi;
    try {
      isWifi = await _wifiProbe();
    } catch (_) {
      return;
    }
    if (_closed || !_foreground) return;

    final changed = _knownUnmeteredWifi != isWifi;
    if (!changed) {
      if (wifiOnly && active > 0 && !isWifi) {
        final allowOnce =
            _summary?.allowCellularOnce ?? overview?.allowCellularOnce ?? false;
        if (!allowOnce) {
          if (_summary case final prevSummary?
              when !prevSummary.waitingForWifi) {
            _applyNetworkSummary(
              DownloadSummary(
                epoch: prevSummary.epoch,
                cursor: prevSummary.cursor,
                offlineRevision: prevSummary.offlineRevision,
                active: prevSummary.active,
                tasks: prevSummary.tasks,
                waitingForWifi: true,
                unmeteredWifi: isWifi,
                allowCellularOnce: prevSummary.allowCellularOnce,
              ),
            );
          } else if (overview case final old? when !old.waitingForWifi) {
            overview = DownloadsOverview(
              tasks: old.tasks,
              offlineBooks: old.offlineBooks,
              storage: old.storage,
              waitingForWifi: true,
              unmeteredWifi: isWifi,
              allowCellularOnce: old.allowCellularOnce,
            );
            notifyListeners();
          }
        }
      }
      return;
    }

    _knownUnmeteredWifi = isWifi;
    try {
      final next = await smart.setDownloadNetworkState(unmeteredWifi: isWifi);
      if (_closed) return;
      _applyNetworkSummary(next);
      if (next.active > 0 && !_following && _foreground) {
        unawaited(_follow(++_generation));
      }
      if (_visible && _dirty) {
        unawaited(refresh());
      }
    } catch (_) {
      // 平台或回环异常不阻断主下载状态机。
    }
  }

  /// 单次授权移动数据网络继续当前下载队列（切回 Wi-Fi 后由核心自动复位）。
  Future<void> allowCellularOnce() async {
    if (_closed) return;
    final smart = api.smartShelf;
    if (smart == null) return;
    final next = await smart.setDownloadNetworkState(allowCellularOnce: true);
    if (_closed) return;
    _applyNetworkSummary(next);
    sync();
    if (_visible) {
      await refresh();
    }
  }

  void _applyNetworkSummary(DownloadSummary next) {
    final previous = _summary;
    _summary = next;
    _knownUnmeteredWifi = next.unmeteredWifi;
    if (previous != null &&
        (previous.epoch != next.epoch ||
            previous.offlineRevision != next.offlineRevision)) {
      _dirty = true;
      _detailTicket++;
      onLibraryChanged();
    }
    if (overview case final old?) {
      overview = DownloadsOverview(
        tasks: next.tasks,
        offlineBooks: old.offlineBooks,
        storage: old.storage,
        waitingForWifi: next.waitingForWifi,
        unmeteredWifi: next.unmeteredWifi,
        allowCellularOnce: next.allowCellularOnce,
      );
    }
    _emitProgressNotification(next);
    notifyListeners();
  }

  void sync() {
    if (_closed) return;
    _retry?.cancel();
    final generation = ++_generation;
    api.cancelDownloadWait();
    if (!_foreground) return;
    if (_settings.downloadWifiOnly || active > 0) {
      unawaited(syncNetworkPolicy());
    }
    if (_summary == null) {
      // 旧版仅在明细可见或有明确变更时刷新，不常驻轮询整个文件目录。
      _dirty = true;
      if (_visible) unawaited(refresh());
      return;
    }
    unawaited(_follow(generation));
  }

  Future<void> _follow(int generation) async {
    _following = true;
    DownloadSummary? after;
    var instantSameCursorSpins = 0;
    try {
      while (generation == _generation) {
        try {
          final waitWatch = Stopwatch()..start();
          final next = await api.downloadSummary(after: after);
          waitWatch.stop();
          if (generation != _generation) return;
          final unchangedCursor =
              after != null &&
              next.epoch == after.epoch &&
              next.cursor == after.cursor;
          if (unchangedCursor && waitWatch.elapsedMilliseconds < 50) {
            instantSameCursorSpins++;
          } else {
            instantSameCursorSpins = 0;
          }
          final previous = _summary!;
          _summary = next;
          if (next.active > 0 && previous.active == 0) {
            unawaited(syncNetworkPolicy());
          }
          if (previous.epoch != next.epoch ||
              previous.offlineRevision != next.offlineRevision) {
            _dirty = true;
            _detailTicket++;
            onLibraryChanged();
            if (_visible) unawaited(refresh());
          }
          if (overview case final old?) {
            overview = DownloadsOverview(
              tasks: next.tasks,
              offlineBooks: old.offlineBooks,
              storage: old.storage,
              waitingForWifi: next.waitingForWifi,
              unmeteredWifi: next.unmeteredWifi,
              allowCellularOnce: next.allowCellularOnce,
            );
          }
          _emitProgressNotification(next);
          if (after == null ||
              next.epoch != previous.epoch ||
              next.cursor != previous.cursor) {
            notifyListeners();
          }
          if (next.active == 0 || instantSameCursorSpins >= 2) return;
          after = next;
        } catch (_) {
          if (generation == _generation) {
            _retry = Timer(const Duration(seconds: 3), sync);
          }
          return;
        }
      }
    } finally {
      if (generation == _generation) {
        _following = false;
      }
    }
  }

  void _emitProgressNotification(DownloadSummary next) {
    if (next.active > 0) {
      _hadActiveDownloads = true;
    }
    if (!_hadActiveDownloads) return;

    if (next.active > 0) {
      final stateChanged =
          _lastNotifiedActive != next.active ||
          _lastNotifiedWaitingWifi != next.waitingForWifi;
      final now = DateTime.now();
      if (!stateChanged &&
          _lastNotificationAt != null &&
          now.difference(_lastNotificationAt!) <
              const Duration(milliseconds: 250)) {
        return;
      }
      _lastNotificationAt = now;
      _lastNotifiedActive = next.active;
      _lastNotifiedWaitingWifi = next.waitingForWifi;

      var donePages = 0;
      var allPages = 0;
      var completedTasks = 0;
      DownloadTask? currentTask;
      for (final task in next.tasks) {
        if (task.status == 'downloading') {
          currentTask ??= task;
        }
        if (task.status == 'completed') {
          completedTasks++;
        }
        if (task.status == 'queued' ||
            task.status == 'downloading' ||
            task.status == 'completed') {
          donePages += task.completedPages;
          allPages += task.totalPages;
        }
      }
      currentTask ??= next.tasks.where((t) => t.status == 'queued').firstOrNull;

      final int progress;
      final int max;
      if (allPages > 0) {
        progress = donePages.clamp(0, allPages);
        max = allPages;
      } else {
        final totalTasks = completedTasks + next.active;
        progress = completedTasks;
        max = totalTasks > 0 ? totalTasks : next.active;
      }

      final String title;
      final String body;
      if (next.waitingForWifi) {
        title = '等待 Wi-Fi 继续下载';
        body = '剩余 ${next.active} 话待下载，连接 Wi-Fi 后自动恢复';
      } else {
        final bookTitle = currentTask?.bookTitle.trim() ?? '';
        final chapterTitle = currentTask?.chapterTitle.trim() ?? '';
        title = bookTitle.isNotEmpty ? '正在下载 · $bookTitle' : '漫画离线下载中';
        if (allPages > 0) {
          body = chapterTitle.isNotEmpty
              ? '$chapterTitle · $progress/$max 页（剩 ${next.active} 话）'
              : '已完成 $progress/$max 页 · 剩余 ${next.active} 话';
        } else {
          body = '剩余 ${next.active} 话正在准备下载…';
        }
      }

      _safeNotify(
        id: notificationId,
        title: title,
        body: body,
        progress: progress,
        max: max,
        ongoing: true,
        cancel: false,
      );
      return;
    }

    // 曾有活跃任务转为 active == 0：发送终态通知或撤下已全部取消的通知。
    _hadActiveDownloads = false;
    _lastNotificationAt = null;
    _lastNotifiedActive = 0;
    _lastNotifiedWaitingWifi = false;

    final hasPaused = next.tasks.any((t) => t.status == 'paused');
    final completedCount = next.tasks
        .where((t) => t.status == 'completed')
        .length;
    final failedCount = next.tasks.where((t) => t.status == 'failed').length;

    if (hasPaused || (completedCount == 0 && failedCount == 0)) {
      _safeNotify(
        id: notificationId,
        title: '',
        body: '',
        progress: 0,
        max: 0,
        ongoing: false,
        cancel: true,
      );
      return;
    }

    if (completedCount > 0) {
      final title = failedCount > 0 ? '下载结束（部分失败）' : '离线下载已完成';
      final body = failedCount > 0
          ? '已完成 $completedCount 话，$failedCount 话失败'
          : '已完成 $completedCount 话，断网可直接阅读';
      _safeNotify(
        id: notificationId,
        title: title,
        body: body,
        progress: completedCount,
        max: completedCount + failedCount,
        ongoing: false,
        cancel: false,
      );
      return;
    }

    _safeNotify(
      id: notificationId,
      title: '下载未完成',
      body: '$failedCount 话下载失败，请在下载页重试',
      progress: 0,
      max: failedCount,
      ongoing: false,
      cancel: false,
    );
  }

  void _safeNotify({
    required int id,
    required String title,
    required String body,
    required int progress,
    required int max,
    required bool ongoing,
    required bool cancel,
  }) {
    unawaited(
      Future<void>.sync(
        () => _notificationSink(
          id: id,
          title: title,
          body: body,
          progress: progress,
          max: max,
          ongoing: ongoing,
          cancel: cancel,
        ),
      ).catchError((Object _) {}),
    );
  }

  Future<void> refresh() => _loading ??= _readDetails().whenComplete(() {
    _loading = null;
    if (!_closed && _foreground && _visible && _dirty && !failed) {
      unawaited(refresh());
    }
  });

  Future<void> _readDetails() async {
    final ticket = ++_detailTicket;
    final before = _summary;
    try {
      final result = await api.getDownloadsOverview();
      if (_closed || ticket != _detailTicket) return;
      if (before == _summary) {
        overview = result;
      } else {
        final latest = _summary!;
        overview = DownloadsOverview(
          tasks: latest.tasks,
          offlineBooks: result.offlineBooks,
          storage: result.storage,
          waitingForWifi: latest.waitingForWifi,
          unmeteredWifi: latest.unmeteredWifi,
          allowCellularOnce: latest.allowCellularOnce,
        );
      }
      _dirty = false;
      failed = false;
    } catch (_) {
      if (_closed || ticket != _detailTicket) return;
      failed = true;
      if (overview != null) onError();
    }
    notifyListeners();
  }

  void applyAction(DownloadsOverview updated) {
    if (_closed) return;
    _detailTicket++;
    _dirty = failed = false;
    overview = updated;
    notifyListeners();
    if (_summary != null) sync();
  }

  @override
  void dispose() {
    _closed = true;
    _generation++;
    _retry?.cancel();
    api.cancelDownloadWait();
    super.dispose();
  }
}
