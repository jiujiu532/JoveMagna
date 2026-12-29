import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../core/core_api.dart';
import '../core/haptics.dart';
import '../core/models.dart';
import '../core/motion_tokens.dart';
import '../core/settings_writer.dart';
import '../core/theme.dart';
import 'cover_image.dart';
import 'glass_surface.dart';
import 'read_cleanup_sheet.dart';

/// Tab 3：离线下载队列、断点续传、坏页修复与私有存储管理（暗幕画廊 / 暖棉纸单层细边风）。
class DownloadsTab extends StatelessWidget {
  const DownloadsTab({
    super.key,
    required this.api,
    required this.overview,
    required this.onRefresh,
    required this.onAction,
    required this.onClearCache,
    required this.onOpenOfflineBook,
    this.settings,
    this.writer,
    this.onAllowCellularOnce,
    this.onCleanupCompleted,
  });

  final CoreApi api;
  final DownloadsOverview overview;
  final Future<void> Function() onRefresh;
  final Future<void> Function(
    String action, {
    String taskId,
    String bookKey,
    String chapterId,
  })
  onAction;
  final Future<void> Function() onClearCache;
  final void Function(OfflineBookSummary book) onOpenOfflineBook;
  final AppSettings? settings;
  final SettingsWriter? writer;
  final Future<void> Function()? onAllowCellularOnce;
  final Future<void> Function()? onCleanupCompleted;

  String _formatBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }

  @override
  Widget build(BuildContext context) {
    final colors = JoveColors.of(context);
    final bottomClearance = MediaQuery.paddingOf(context).bottom + 98;
    final tasks = overview.tasks;
    final pendingResumeTasks = tasks
        .where((t) => t.pendingResume && t.status == 'paused')
        .toList();
    final pendingSavedPages = pendingResumeTasks.fold<int>(
      0,
      (sum, t) => sum + t.completedPages,
    );
    final supportsBatchQueue =
        api is! LoopbackCoreApi || api.reliability != null;
    final hasPaused = tasks.any((t) => t.status == 'paused');
    final hasActive = tasks.any(
      (t) => t.status == 'queued' || t.status == 'downloading',
    );
    final hasFailed = tasks.any((t) => t.status == 'failed');
    final hasFinished = tasks.any(
      (t) => t.status == 'completed' || t.status == 'cancelled',
    );
    final settingsListenable = writer;

    Widget buildHeaderSection(AppSettings? activeSettings) {
      final showWifiWaitingBanner =
          overview.waitingForWifi ||
          ((activeSettings?.downloadWifiOnly ?? false) &&
              !overview.unmeteredWifi &&
              !overview.allowCellularOnce &&
              hasActive);

      return Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '下载与离线',
              style: TextStyle(
                fontSize: 22,
                fontWeight: FontWeight.w800,
                letterSpacing: -0.4,
                color: colors.ink,
              ),
            ),
            const SizedBox(height: 12),
            _StorageSummaryCard(
              colors: colors,
              offlineBytes: overview.storage.offlineBytes,
              cacheBytes: overview.storage.cacheBytes,
              offlineBytesText: _formatBytes(overview.storage.offlineBytes),
              cacheBytesText: _formatBytes(overview.storage.cacheBytes),
              offlineBooksCount: overview.storage.offlineBooks,
              onClearCache: () => unawaited(onClearCache()),
              onOpenReadCleanup: api.smartShelf == null
                  ? null
                  : () => unawaited(
                      ReadCleanupSheet.show(
                        context,
                        api: api,
                        onCleaned: onCleanupCompleted ?? onRefresh,
                      ),
                    ),
            ),
            if (writer != null && activeSettings != null) ...[
              const SizedBox(height: 10),
              _DownloadsAutomationCard(
                colors: colors,
                settings: activeSettings,
                writer: writer!,
              ),
            ],
            if (showWifiWaitingBanner) ...[
              const SizedBox(height: 10),
              _WifiWaitingBanner(
                colors: colors,
                onAllowCellularOnce: () {
                  if (onAllowCellularOnce != null) {
                    unawaited(onAllowCellularOnce!());
                  } else if (api.smartShelf != null) {
                    unawaited(
                      api.smartShelf!
                          .setDownloadNetworkState(allowCellularOnce: true)
                          .then((_) => onRefresh()),
                    );
                  }
                },
              ),
            ],
            if (supportsBatchQueue && pendingResumeTasks.isNotEmpty) ...[
              const SizedBox(height: 10),
              _PendingResumeBanner(
                colors: colors,
                taskCount: pendingResumeTasks.length,
                savedPages: pendingSavedPages,
                onResumeAll: () => unawaited(onAction('resumePending')),
              ),
            ],
            const SizedBox(height: 18),
            JoveSectionHeader(
              title: '下载队列',
              trailing: Text(
                '${tasks.length} 项',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: colors.subtle,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ),
            if (supportsBatchQueue &&
                tasks.isNotEmpty &&
                (hasPaused || hasActive || hasFailed || hasFinished)) ...[
              const SizedBox(height: 10),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  if (hasPaused)
                    _QueueBatchButton(
                      buttonKey: const Key('downloads-action-resume-all'),
                      icon: Icons.play_arrow_rounded,
                      label: '全部继续',
                      prominent: true,
                      onPressed: () => unawaited(onAction('resumeAll')),
                    ),
                  if (hasActive)
                    _QueueBatchButton(
                      buttonKey: const Key('downloads-action-pause-all'),
                      icon: Icons.pause_rounded,
                      label: '全部暂停',
                      onPressed: () => unawaited(onAction('pauseAll')),
                    ),
                  if (hasFailed)
                    _QueueBatchButton(
                      buttonKey: const Key('downloads-action-retry-failed'),
                      icon: Icons.refresh_rounded,
                      label: '重试失败',
                      warning: true,
                      onPressed: () => unawaited(onAction('retryFailed')),
                    ),
                  if (hasFinished)
                    _QueueBatchButton(
                      buttonKey: const Key('downloads-action-clear-finished'),
                      icon: Icons.cleaning_services_outlined,
                      label: '清理已完成',
                      onPressed: () => unawaited(onAction('clearFinished')),
                    ),
                ],
              ),
            ],
          ],
        ),
      );
    }

    return SafeArea(
      bottom: false,
      child: RefreshIndicator(
        onRefresh: onRefresh,
        color: colors.accent,
        backgroundColor: colors.surface,
        child: CustomScrollView(
          physics: const BouncingScrollPhysics(
            parent: AlwaysScrollableScrollPhysics(),
          ),
          slivers: [
            SliverToBoxAdapter(
              child: settingsListenable == null
                  ? buildHeaderSection(settings)
                  : ListenableBuilder(
                      listenable: settingsListenable,
                      builder: (_, _) =>
                          buildHeaderSection(settingsListenable.value),
                    ),
            ),
            if (tasks.isEmpty)
              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 18),
                  child: JoveSurfaceCard(
                    color: colors.surfaceContainerLow,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 14,
                    ),
                    child: Row(
                      children: [
                        Icon(
                          Icons.inbox_outlined,
                          size: 18,
                          color: colors.subtle,
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Text(
                            '当前没有进行中的下载任务',
                            style: TextStyle(
                              fontSize: 12.5,
                              color: colors.muted,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              )
            else
              SliverPadding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 18),
                sliver: SliverList.separated(
                  itemCount: tasks.length,
                  separatorBuilder: (_, _) => const SizedBox(height: 8),
                  itemBuilder: (context, index) {
                    final t = tasks[index];
                    return _DownloadTaskCard(
                      colors: colors,
                      task: t,
                      statusLabel: _taskBadgeLabel(t),
                      detailLabel: _taskDetailLabel(t),
                      onAction: onAction,
                    );
                  },
                ),
              ),
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 10),
                child: JoveSectionHeader(
                  title: '已下载离线漫画',
                  subtitle: '逐图校验完成，断网可直接点击阅读',
                  trailing: Text(
                    '${overview.offlineBooks.length} 本',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: colors.subtle,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ),
              ),
            ),
            if (overview.offlineBooks.isEmpty)
              SliverToBoxAdapter(
                child: Padding(
                  padding: EdgeInsets.fromLTRB(16, 2, 16, bottomClearance),
                  child: JoveSurfaceCard(
                    color: colors.surfaceContainerLow,
                    padding: const EdgeInsets.all(14),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Padding(
                          padding: const EdgeInsets.only(top: 1),
                          child: Icon(
                            Icons.offline_pin_outlined,
                            size: 18,
                            color: colors.subtle,
                          ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Text(
                            '还没有离线漫画，可在详情页点击章节右侧下载图标或右上角批量缓存',
                            style: TextStyle(
                              fontSize: 12.5,
                              height: 1.4,
                              color: colors.muted,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              )
            else
              SliverPadding(
                padding: EdgeInsets.fromLTRB(16, 0, 16, bottomClearance),
                sliver: SliverList.separated(
                  itemCount: overview.offlineBooks.length,
                  separatorBuilder: (_, _) => const SizedBox(height: 8),
                  itemBuilder: (context, index) {
                    final b = overview.offlineBooks[index];
                    return _OfflineBookCard(
                      api: api,
                      colors: colors,
                      book: b,
                      bytesLabel: _formatBytes(b.totalBytes),
                      onOpen: () => onOpenOfflineBook(b),
                      onRepairChapter: (chapterId) => unawaited(
                        onAction(
                          'repairChapter',
                          bookKey: b.bookKey,
                          chapterId: chapterId,
                        ),
                      ),
                    );
                  },
                ),
              ),
          ],
        ),
      ),
    );
  }

  String _taskBadgeLabel(DownloadTask t) {
    if (t.repairOnly) {
      return switch (t.status) {
        'downloading' => '坏页修复中',
        'queued' || 'paused' => '待修复',
        'completed' => '已完成',
        'failed' => '修复失败',
        'cancelled' => '已取消',
        _ => t.status,
      };
    }
    if (t.pendingResume && t.status == 'paused') {
      return '待续传';
    }
    return switch (t.status) {
      'queued' => '排队中',
      'downloading' => '下载中',
      'paused' => '已暂停',
      'completed' => '已完成',
      'failed' => '失败',
      'cancelled' => '已取消',
      _ => t.status,
    };
  }

  String _taskDetailLabel(DownloadTask t) {
    if (t.pendingResume) {
      final pages = t.totalPages > 0
          ? '${t.completedPages}/${t.totalPages}'
          : '${t.completedPages}';
      final sizeSuffix = t.bytesWritten > 0
          ? ' · ${_formatBytes(t.bytesWritten)}'
          : '';
      return '上次未完成 · 已存 $pages 页$sizeSuffix';
    }
    if (t.repairOnly) {
      final prefix = switch (t.status) {
        'downloading' => '坏页修复中',
        'queued' || 'paused' => '待修复',
        'completed' => '坏页修复完成',
        'failed' => '坏页修复失败',
        _ => '坏页修复',
      };
      if (t.error.isNotEmpty && t.status == 'failed') {
        return '$prefix · ${t.error}';
      }
      if (t.totalPages > 0) {
        return '$prefix · ${t.completedPages}/${t.totalPages} 页 · ${_formatBytes(t.bytesWritten)}';
      }
      return prefix;
    }
    if (t.totalPages > 0) {
      final base =
          '${t.completedPages}/${t.totalPages} 页 · ${_formatBytes(t.bytesWritten)}';
      return t.error.isNotEmpty ? '$base · ${t.error}' : base;
    }
    return t.error.isNotEmpty ? t.error : '正在拉取页面清单…';
  }
}

class _StorageSummaryCard extends StatelessWidget {
  const _StorageSummaryCard({
    required this.colors,
    required this.offlineBytes,
    required this.cacheBytes,
    required this.offlineBytesText,
    required this.cacheBytesText,
    required this.offlineBooksCount,
    required this.onClearCache,
    this.onOpenReadCleanup,
  });

  final JoveColors colors;
  final int offlineBytes;
  final int cacheBytes;
  final String offlineBytesText;
  final String cacheBytesText;
  final int offlineBooksCount;
  final VoidCallback onClearCache;
  final VoidCallback? onOpenReadCleanup;

  @override
  Widget build(BuildContext context) {
    final safeOffline = offlineBytes < 0 ? 0 : offlineBytes;
    final safeCache = cacheBytes < 0 ? 0 : cacheBytes;
    final totalBytes = safeOffline + safeCache;
    final offlineFlex = totalBytes <= 0
        ? 0
        : ((safeOffline / totalBytes) * 1000).round().clamp(
            safeOffline > 0 ? 45 : 0,
            safeCache > 0 ? 955 : 1000,
          );
    final cacheFlex = totalBytes <= 0 ? 0 : (1000 - offlineFlex);
    final cacheBarColor = colors.secondary.withValues(
      alpha: colors.isDark ? 0.68 : 0.72,
    );

    final actionButtons = Wrap(
      spacing: 8,
      runSpacing: 8,
      alignment: WrapAlignment.end,
      children: [
        if (onOpenReadCleanup != null)
          OutlinedButton.icon(
            key: const Key('downloads-open-read-cleanup'),
            onPressed: onOpenReadCleanup,
            icon: Icon(
              Icons.auto_delete_outlined,
              size: 15.5,
              color: colors.muted,
            ),
            label: const Text('清理已读'),
            style: OutlinedButton.styleFrom(
              foregroundColor: colors.ink,
              side: BorderSide(color: colors.hairline, width: 0.9),
              minimumSize: const Size(92, 44),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(10),
              ),
              textStyle: const TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        FilledButton.tonalIcon(
          key: const Key('downloads-clear-cache'),
          onPressed: onClearCache,
          icon: const Icon(Icons.cleaning_services_outlined, size: 15.5),
          label: const Text('清理缓存'),
          style: FilledButton.styleFrom(
            backgroundColor: colors.accentContainer,
            foregroundColor: colors.onAccentContainer,
            minimumSize: const Size(86, 44),
            padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 8),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(10),
            ),
            textStyle: const TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w700,
            ),
          ),
        ),
      ],
    );

    final metricsBlock = Wrap(
      spacing: 20,
      runSpacing: 10,
      crossAxisAlignment: WrapCrossAlignment.end,
      children: [
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 7.5,
                  height: 7.5,
                  decoration: BoxDecoration(
                    color: colors.accent,
                    shape: BoxShape.circle,
                  ),
                ),
                const SizedBox(width: 6),
                Flexible(
                  child: Text(
                    '离线漫画 · $offlineBooksCount 本',
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w600,
                      color: colors.muted,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 3),
            Text(
              offlineBytesText,
              style: TextStyle(
                fontSize: 20,
                fontWeight: FontWeight.w800,
                letterSpacing: -0.4,
                height: 1.15,
                color: colors.ink,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ],
        ),
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 7.5,
                  height: 7.5,
                  decoration: BoxDecoration(
                    color: cacheBarColor,
                    shape: BoxShape.circle,
                  ),
                ),
                const SizedBox(width: 6),
                Text(
                  '图片缓存',
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w600,
                    color: colors.muted,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 3),
            Text(
              cacheBytesText,
              style: TextStyle(
                fontSize: 16.5,
                fontWeight: FontWeight.w700,
                letterSpacing: -0.2,
                height: 1.2,
                color: colors.ink.withValues(alpha: 0.88),
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ],
        ),
      ],
    );

    final segmentBar = ClipRRect(
      borderRadius: BorderRadius.circular(999),
      child: SizedBox(
        height: 6,
        width: double.infinity,
        child: ColoredBox(
          color: colors.surfaceContainerHighest,
          child: totalBytes <= 0
              ? null
              : Row(
                  children: [
                    if (offlineFlex > 0)
                      Expanded(
                        flex: offlineFlex,
                        child: ColoredBox(color: colors.accent),
                      ),
                    if (offlineFlex > 0 && cacheFlex > 0)
                      SizedBox(
                        width: 2,
                        child: ColoredBox(color: colors.surface),
                      ),
                    if (cacheFlex > 0)
                      Expanded(
                        flex: cacheFlex,
                        child: ColoredBox(color: cacheBarColor),
                      ),
                  ],
                ),
        ),
      ),
    );

    final scaled = MediaQuery.textScalerOf(context).scale(14);
    return JoveSurfaceCard(
      padding: const EdgeInsets.all(14),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final wide = constraints.maxWidth >= 460 && scaled <= 16.5;
          if (wide) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    Expanded(child: metricsBlock),
                    const SizedBox(width: 12),
                    actionButtons,
                  ],
                ),
                const SizedBox(height: 12),
                segmentBar,
              ],
            );
          }
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              metricsBlock,
              const SizedBox(height: 11),
              segmentBar,
              const SizedBox(height: 12),
              Align(alignment: Alignment.centerRight, child: actionButtons),
            ],
          );
        },
      ),
    );
  }
}

class _DownloadsAutomationCard extends StatelessWidget {
  const _DownloadsAutomationCard({
    required this.colors,
    required this.settings,
    required this.writer,
  });

  final JoveColors colors;
  final AppSettings settings;
  final SettingsWriter writer;

  @override
  Widget build(BuildContext context) {
    final scaled = MediaQuery.textScalerOf(context).scale(13);

    Widget buildToggle({
      required IconData icon,
      required String label,
      required Key switchKey,
      required bool value,
      required ValueChanged<bool> onChanged,
    }) {
      return Material(
        type: MaterialType.transparency,
        child: InkWell(
          borderRadius: BorderRadius.circular(12),
          onTap: () {
            JoveHaptics.play(context, JoveHapticCue.selection);
            onChanged(!value);
          },
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 48),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              child: Row(
                children: [
                  Icon(icon, size: 18, color: colors.accent),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      label,
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: colors.ink,
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  Switch(
                    key: switchKey,
                    value: value,
                    onChanged: (next) {
                      JoveHaptics.play(context, JoveHapticCue.selection);
                      onChanged(next);
                    },
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    }

    final wifiTile = buildToggle(
      icon: Icons.wifi_lock_rounded,
      label: '仅 Wi-Fi 下载',
      switchKey: const Key('downloads-switch-wifi-only'),
      value: settings.downloadWifiOnly,
      onChanged: (val) => unawaited(writer.save({'downloadWifiOnly': val})),
    );
    final autoDlTile = buildToggle(
      icon: Icons.downloading_rounded,
      label: '追更自动下载新话',
      switchKey: const Key('downloads-switch-auto-download'),
      value: settings.autoDownloadFollowing,
      onChanged: (val) =>
          unawaited(writer.save({'autoDownloadFollowing': val})),
    );

    return JoveSurfaceCard(
      key: const Key('downloads-automation-card'),
      padding: EdgeInsets.zero,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final twoCols = constraints.maxWidth >= 460 && scaled <= 16;
          if (twoCols) {
            return IntrinsicHeight(
              child: Row(
                children: [
                  Expanded(child: wifiTile),
                  VerticalDivider(
                    width: 1,
                    thickness: 0.7,
                    indent: 10,
                    endIndent: 10,
                    color: colors.hairline,
                  ),
                  Expanded(child: autoDlTile),
                ],
              ),
            );
          }
          return Column(
            children: [
              wifiTile,
              Divider(
                height: 1,
                thickness: 0.7,
                indent: 12,
                endIndent: 12,
                color: colors.hairline,
              ),
              autoDlTile,
            ],
          );
        },
      ),
    );
  }
}

class _WifiWaitingBanner extends StatelessWidget {
  const _WifiWaitingBanner({
    required this.colors,
    required this.onAllowCellularOnce,
  });

  final JoveColors colors;
  final VoidCallback onAllowCellularOnce;

  @override
  Widget build(BuildContext context) {
    final scaled = MediaQuery.textScalerOf(context).scale(13);
    final allowButton = FilledButton.tonalIcon(
      key: const Key('downloads-allow-cellular-once'),
      onPressed: onAllowCellularOnce,
      icon: const Icon(Icons.cell_tower_rounded, size: 16.5),
      label: const Text('本次允许流量'),
      style: FilledButton.styleFrom(
        backgroundColor: colors.accentContainer,
        foregroundColor: colors.onAccentContainer,
        minimumSize: const Size(112, 44),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
        textStyle: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700),
      ),
    );

    final messageInfo = Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: 1.5),
          child: Icon(Icons.wifi_off_rounded, size: 19, color: colors.warning),
        ),
        const SizedBox(width: 9),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '当前处于非 Wi-Fi 网络，下载队列已暂停等待 Wi-Fi',
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w700,
                  height: 1.32,
                  color: colors.ink,
                ),
              ),
              const SizedBox(height: 3),
              Text(
                '连接非计费 Wi-Fi 后将自动恢复，或单次授权使用移动数据',
                style: TextStyle(
                  fontSize: 11.5,
                  height: 1.32,
                  color: colors.muted,
                ),
              ),
            ],
          ),
        ),
      ],
    );

    return JoveSurfaceCard(
      key: const Key('downloads-wifi-waiting-banner'),
      padding: const EdgeInsets.all(12),
      color: colors.warning.withValues(alpha: colors.isDark ? 0.11 : 0.08),
      borderColor: colors.warning.withValues(alpha: 0.34),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final horizontal = constraints.maxWidth >= 420 && scaled <= 16.5;
          if (horizontal) {
            return Row(
              children: [
                Expanded(child: messageInfo),
                const SizedBox(width: 12),
                allowButton,
              ],
            );
          }
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              messageInfo,
              const SizedBox(height: 10),
              Align(alignment: Alignment.centerRight, child: allowButton),
            ],
          );
        },
      ),
    );
  }
}

class _PendingResumeBanner extends StatelessWidget {
  const _PendingResumeBanner({
    required this.colors,
    required this.taskCount,
    required this.savedPages,
    required this.onResumeAll,
  });

  final JoveColors colors;
  final int taskCount;
  final int savedPages;
  final VoidCallback onResumeAll;

  @override
  Widget build(BuildContext context) {
    return JoveSurfaceCard(
      key: const Key('downloads-pending-resume-banner'),
      padding: const EdgeInsets.all(12),
      color: colors.accentContainer.withValues(
        alpha: colors.isDark ? 0.42 : 0.64,
      ),
      borderColor: colors.accent.withValues(alpha: 0.32),
      child: Wrap(
        spacing: 12,
        runSpacing: 10,
        alignment: WrapAlignment.spaceBetween,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          ConstrainedBox(
            constraints: const BoxConstraints(minWidth: 180),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  Icons.downloading_rounded,
                  size: 19,
                  color: colors.onAccentContainer,
                ),
                const SizedBox(width: 8),
                Flexible(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '$taskCount 项下载待继续',
                        style: TextStyle(
                          fontSize: 13.5,
                          fontWeight: FontWeight.w700,
                          color: colors.onAccentContainer,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        '冷开已保留进度 · 已保存 $savedPages 页，零重复拉取',
                        style: TextStyle(
                          fontSize: 11.5,
                          color: colors.onAccentContainer.withValues(
                            alpha: 0.84,
                          ),
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          FilledButton.icon(
            key: const Key('downloads-resume-pending'),
            onPressed: onResumeAll,
            icon: const Icon(Icons.play_arrow_rounded, size: 18),
            label: const Text('继续未完成下载'),
            style: FilledButton.styleFrom(
              visualDensity: VisualDensity.compact,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(10),
              ),
              textStyle: const TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _QueueBatchButton extends StatelessWidget {
  const _QueueBatchButton({
    required this.buttonKey,
    required this.icon,
    required this.label,
    required this.onPressed,
    this.prominent = false,
    this.warning = false,
  });

  final Key buttonKey;
  final IconData icon;
  final String label;
  final VoidCallback onPressed;
  final bool prominent;
  final bool warning;

  @override
  Widget build(BuildContext context) {
    final colors = JoveColors.of(context);
    final bg = warning
        ? colors.warning.withValues(alpha: 0.14)
        : (prominent ? colors.accentContainer : colors.surfaceContainerLow);
    final fg = warning
        ? colors.warning
        : (prominent ? colors.onAccentContainer : colors.ink);
    final border = warning
        ? colors.warning.withValues(alpha: 0.34)
        : (prominent ? colors.accent.withValues(alpha: 0.34) : colors.hairline);

    return FilledButton.tonalIcon(
      key: buttonKey,
      onPressed: onPressed,
      icon: Icon(icon, size: 15.5),
      label: Text(label),
      style: FilledButton.styleFrom(
        backgroundColor: bg,
        foregroundColor: fg,
        side: BorderSide(color: border, width: 0.85),
        shape: const StadiumBorder(),
        visualDensity: VisualDensity.compact,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        minimumSize: const Size(48, 36),
        textStyle: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
      ),
    );
  }
}

class _DownloadTaskCard extends StatelessWidget {
  const _DownloadTaskCard({
    required this.colors,
    required this.task,
    required this.statusLabel,
    required this.detailLabel,
    required this.onAction,
  });

  final JoveColors colors;
  final DownloadTask task;
  final String statusLabel;
  final String detailLabel;
  final Future<void> Function(
    String action, {
    String taskId,
    String bookKey,
    String chapterId,
  })
  onAction;

  @override
  Widget build(BuildContext context) {
    final isRepair = task.repairOnly;
    final isPending = task.pendingResume && task.status == 'paused';
    final isCompleted = task.status == 'completed';
    final isFailed = task.status == 'failed';
    final isActive = task.status == 'downloading';

    final badgeBg = isCompleted
        ? colors.okContainer
        : isFailed
        ? colors.danger.withValues(alpha: 0.14)
        : (isRepair || isPending)
        ? colors.warning.withValues(alpha: 0.15)
        : isActive
        ? colors.accentContainer
        : colors.surfaceContainerLow;
    final badgeFg = isFailed
        ? colors.danger
        : isCompleted
        ? colors.ok
        : (isRepair || isPending)
        ? colors.warning
        : isActive
        ? colors.onAccentContainer
        : colors.muted;
    final progressColor = isCompleted
        ? colors.tertiary
        : isFailed
        ? colors.danger
        : isRepair
        ? colors.warning
        : colors.active;

    return JoveSurfaceCard(
      key: Key('download-task-${task.taskId}'),
      padding: const EdgeInsets.all(12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  '${task.bookTitle} · ${task.chapterTitle}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w700,
                    color: colors.ink,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Flexible(
                flex: 0,
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 2.5,
                  ),
                  decoration: ShapeDecoration(
                    color: badgeBg,
                    shape: const StadiumBorder(),
                  ),
                  child: Text(
                    statusLabel,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 10.5,
                      fontWeight: FontWeight.w700,
                      color: badgeFg,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 9),
          ClipRRect(
            borderRadius: BorderRadius.circular(999),
            child: TweenAnimationBuilder<double>(
              tween: Tween<double>(end: isCompleted ? 1.0 : task.progress),
              duration: JoveMotion.duration(
                context,
                const Duration(milliseconds: 180),
              ),
              curve: Curves.easeOutCubic,
              builder: (context, value, _) => LinearProgressIndicator(
                value: value,
                minHeight: 5,
                backgroundColor: colors.surfaceContainerHighest,
                color: progressColor,
              ),
            ),
          ),
          const SizedBox(height: 6),
          Wrap(
            spacing: 6,
            runSpacing: 4,
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(
                detailLabel,
                style: TextStyle(
                  fontSize: 11.5,
                  color: task.error.isNotEmpty ? colors.danger : colors.muted,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (task.status == 'downloading' || task.status == 'queued')
                    TextButton(
                      style: TextButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                      ),
                      onPressed: () =>
                          unawaited(onAction('pause', taskId: task.taskId)),
                      child: const Text('暂停'),
                    )
                  else if (task.status == 'paused' || task.status == 'failed')
                    TextButton(
                      style: TextButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                      ),
                      onPressed: () =>
                          unawaited(onAction('resume', taskId: task.taskId)),
                      child: const Text('继续'),
                    ),
                  if (task.status != 'completed' && task.status != 'cancelled')
                    TextButton(
                      style: TextButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        foregroundColor: colors.muted,
                      ),
                      onPressed: () =>
                          unawaited(onAction('cancel', taskId: task.taskId)),
                      child: const Text('取消'),
                    ),
                ],
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _OfflineBookCard extends StatelessWidget {
  const _OfflineBookCard({
    required this.api,
    required this.colors,
    required this.book,
    required this.bytesLabel,
    required this.onOpen,
    required this.onRepairChapter,
  });

  final CoreApi api;
  final JoveColors colors;
  final OfflineBookSummary book;
  final String bytesLabel;
  final VoidCallback onOpen;
  final ValueChanged<String> onRepairChapter;

  @override
  Widget build(BuildContext context) {
    final damagedChapters = book.chapters.where((c) => c.damaged).toList();

    return JoveSurfaceCard(
      padding: EdgeInsets.zero,
      borderColor: damagedChapters.isEmpty
          ? colors.hairline
          : colors.warning.withValues(alpha: 0.45),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          JoveSpringTap(
            key: Key('offline-book-${book.bookKey}'),
            onTap: onOpen,
            pressedScale: 0.985,
            child: Padding(
              padding: const EdgeInsets.all(10),
              child: Row(
                children: [
                  JoveCoverImage(
                    localOnly: true,
                    api: api,
                    sourceId: book.sourceId,
                    bookId: book.bookId,
                    coverUrl: book.coverUrl,
                    title: book.title,
                    width: 54,
                    height: 76,
                    radius: 8,
                    showShadow: false,
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          book.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 14.5,
                            fontWeight: FontWeight.w700,
                            color: colors.ink,
                          ),
                        ),
                        const SizedBox(height: 5),
                        Wrap(
                          spacing: 6,
                          runSpacing: 4,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 7,
                                vertical: 2,
                              ),
                              decoration: ShapeDecoration(
                                color: colors.okContainer,
                                shape: const StadiumBorder(),
                              ),
                              child: Text(
                                '离线 ${book.chapterCount} 话',
                                style: TextStyle(
                                  fontSize: 10.5,
                                  fontWeight: FontWeight.w700,
                                  color: colors.ok,
                                  fontFeatures: const [
                                    FontFeature.tabularFigures(),
                                  ],
                                ),
                              ),
                            ),
                            Text(
                              '${book.sourceId} · $bytesLabel',
                              style: TextStyle(
                                fontSize: 12,
                                color: colors.muted,
                                fontFeatures: const [
                                  FontFeature.tabularFigures(),
                                ],
                              ),
                            ),
                          ],
                        ),
                        if (damagedChapters.isNotEmpty) ...[
                          const SizedBox(height: 6),
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 7,
                              vertical: 2.5,
                            ),
                            decoration: BoxDecoration(
                              color: colors.warning.withValues(alpha: 0.15),
                              borderRadius: BorderRadius.circular(6),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  Icons.warning_amber_rounded,
                                  size: 13,
                                  color: colors.warning,
                                ),
                                const SizedBox(width: 4),
                                Flexible(
                                  child: Text(
                                    book.sourceId == 'local'
                                        ? '${damagedChapters.length} 话损坏，请重新导入原文件'
                                        : '需修复 ${damagedChapters.length} 话',
                                    style: TextStyle(
                                      fontSize: 11,
                                      fontWeight: FontWeight.w700,
                                      color: colors.warning,
                                      fontFeatures: const [
                                        FontFeature.tabularFigures(),
                                      ],
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                  Icon(Icons.chevron_right_rounded, color: colors.subtle),
                ],
              ),
            ),
          ),
          if (book.sourceId != 'local' && damagedChapters.isNotEmpty) ...[
            Divider(
              height: 1,
              thickness: 0.7,
              indent: 10,
              endIndent: 10,
              color: colors.hairline,
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(10, 8, 10, 10),
              child: Wrap(
                spacing: 8,
                runSpacing: 6,
                children: [
                  for (final ch in damagedChapters)
                    _DamagedChapterChip(
                      buttonKey: Key(
                        'downloads-repair-${book.bookKey}-${ch.id}',
                      ),
                      chapterTitle: ch.title.isNotEmpty ? ch.title : ch.id,
                      colors: colors,
                      onRepair: () => onRepairChapter(ch.id),
                    ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _DamagedChapterChip extends StatelessWidget {
  const _DamagedChapterChip({
    required this.buttonKey,
    required this.chapterTitle,
    required this.colors,
    required this.onRepair,
  });

  final Key buttonKey;
  final String chapterTitle;
  final JoveColors colors;
  final VoidCallback onRepair;

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: BoxDecoration(
        color: colors.surfaceContainerLow,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: colors.hairline, width: 0.8),
      ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(9, 4, 4, 4),
        child: Wrap(
          spacing: 6,
          runSpacing: 4,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 160),
              child: Text(
                chapterTitle,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w600,
                  color: colors.ink,
                ),
              ),
            ),
            FilledButton.tonalIcon(
              key: buttonKey,
              onPressed: onRepair,
              icon: const Icon(Icons.build_circle_outlined, size: 15),
              label: const Text('修复坏页'),
              style: FilledButton.styleFrom(
                backgroundColor: colors.warning.withValues(alpha: 0.16),
                foregroundColor: colors.warning,
                visualDensity: VisualDensity.compact,
                padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
                minimumSize: const Size(48, 30),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(8),
                ),
                textStyle: const TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
