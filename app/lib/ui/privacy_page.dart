import 'package:material_ui/material_ui.dart';

import '../core/privacy_controller.dart';
import '../core/theme.dart';
import 'backup_sheet.dart';
import 'glass_surface.dart';

export 'privacy_gate.dart' show PrivacyGate;

part 'privacy_statistics.dart';

class PrivacyPage extends StatefulWidget {
  const PrivacyPage({
    super.key,
    required this.controller,
    required this.onRestored,
  });

  final PrivacyController controller;
  final Future<void> Function() onRestored;

  @override
  State<PrivacyPage> createState() => _PrivacyPageState();
}

class _PrivacyPageState extends State<PrivacyPage> {
  bool _opening = false;

  void _message(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> _snapshot(
    PrivacySnapshot snapshot, {
    bool export = false,
  }) async {
    final controller = widget.controller;
    final backups = controller.backups;
    final api = backups.reliability;
    if (api == null || backups.busy || _opening) return;
    setState(() => _opening = true);
    try {
      if (export) {
        final saved = await backups.export(
          snapshot,
          canOpenPicker: () =>
              mounted && ModalRoute.of(context)?.isCurrent == true,
        );
        _message(saved ? '快照已导出' : '已取消导出');
        return;
      }
      final preview = await backups.preview(snapshot);
      if (!mounted ||
          !controller.foreground ||
          controller.obscured ||
          ModalRoute.of(context)?.isCurrent != true) {
        return;
      }
      final refresh = widget.onRestored;
      var refreshed = true;
      final result = await BackupPreviewSheet.show(
        context,
        reliability: api,
        preview: preview,
        onBackupRestored: () async {
          try {
            await refresh();
          } catch (_) {
            // 应用已成功，列表刷新异常不能诱导再次应用同一份备份。
            refreshed = false;
          }
        },
      );
      if (result != null) {
        _message(refreshed ? '快照已恢复' : '快照已恢复，请重新加载书库。');
      }
    } catch (_) {
      _message(export ? '无法导出快照，请检查文件和可用空间。' : '无法读取这份快照，请尝试其他备份。');
    } finally {
      if (mounted) setState(() => _opening = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = JoveColors.of(context);
    final controller = widget.controller;
    return Scaffold(
      backgroundColor: colors.background,
      appBar: AppBar(title: const Text('隐私与数据')),
      body: SafeArea(
        top: false,
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 680),
            child: ListenableBuilder(
              listenable: controller,
              builder: (context, _) {
                if (controller.loadFailed) {
                  return Padding(
                    padding: const EdgeInsets.all(24),
                    child: JoveSurfaceCard(
                      borderColor: colors.danger.withValues(alpha: 0.34),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.gpp_maybe_outlined,
                            color: colors.danger,
                            size: 28,
                          ),
                          const SizedBox(height: 8),
                          TextButton(
                            onPressed: controller.initialize,
                            child: const Text('保护设置加载失败，点按重试'),
                          ),
                        ],
                      ),
                    ),
                  );
                }
                if (!controller.ready) {
                  return SizedBox.square(
                    dimension: 28,
                    child: CircularProgressIndicator(
                      strokeWidth: 2.4,
                      color: colors.accent,
                    ),
                  );
                }
                final stats = controller.statistics;
                final today = controller.now;
                final backups = controller.backups;
                final incognitoOn = controller.incognito;

                return PopScope(
                  canPop: !controller.obscured,
                  child: ListView(
                    padding: const EdgeInsets.fromLTRB(16, 14, 16, 32),
                    children: [
                      const JoveSectionHeader(title: '隐私保护'),
                      const SizedBox(height: 10),
                      JoveSurfaceCard(
                        padding: EdgeInsets.zero,
                        radius: 14,
                        borderColor: incognitoOn
                            ? colors.accent.withValues(
                                alpha: colors.isDark ? 0.52 : 0.42,
                              )
                            : colors.hairline,
                        borderWidth: incognitoOn ? 1.15 : 0.9,
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(14),
                          child: Column(
                            children: [
                              _PrivacySwitchRow(
                                key: const Key('privacy-incognito'),
                                icon: Icons.visibility_off_outlined,
                                activeIcon: Icons.visibility_off_rounded,
                                title: '无痕会话',
                                subtitle: '本次使用不记录搜索、自动进度、读标、历史和阅读时长。重启后关闭。',
                                value: incognitoOn,
                                onChanged: controller.setIncognito,
                              ),
                              Divider(
                                height: 1,
                                thickness: 0.75,
                                indent: 62,
                                endIndent: 14,
                                color: colors.hairline,
                              ),
                              _PrivacySwitchRow(
                                key: const Key('privacy-screen'),
                                icon: Icons.shield_moon_outlined,
                                activeIcon: Icons.shield_moon_rounded,
                                title: '后台防窥',
                                subtitle: '切到后台时隐藏画面，同时限制截屏和录屏。',
                                value:
                                    controller.privacyScreen ||
                                    controller.deviceLock,
                                onChanged:
                                    controller.saving || controller.deviceLock
                                    ? null
                                    : controller.setPrivacyScreen,
                              ),
                              Divider(
                                height: 1,
                                thickness: 0.75,
                                indent: 62,
                                endIndent: 14,
                                color: colors.hairline,
                              ),
                              _PrivacySwitchRow(
                                key: const Key('privacy-lock'),
                                icon: Icons.lock_outline_rounded,
                                activeIcon: Icons.lock_rounded,
                                title: '应用锁',
                                subtitle: '启动或返回前台时验证系统锁屏凭据。开启后同时防窥。',
                                value: controller.deviceLock,
                                onChanged: controller.saving
                                    ? null
                                    : controller.setDeviceLock,
                              ),
                              if (controller.saving)
                                LinearProgressIndicator(
                                  minHeight: 2,
                                  color: colors.accent,
                                  backgroundColor: colors.inactiveTrack,
                                ),
                            ],
                          ),
                        ),
                      ),
                      if (controller.error != null)
                        Padding(
                          padding: const EdgeInsets.only(top: 10),
                          child: _Problem(text: controller.error!),
                        ),
                      const SizedBox(height: 12),
                      LayoutBuilder(
                        builder: (context, bounds) {
                          final scale =
                              MediaQuery.textScalerOf(context).scale(14) / 14;
                          final compact = bounds.maxWidth < 260 * scale;
                          return JoveSurfaceCard(
                            padding: EdgeInsets.zero,
                            radius: 14,
                            child: Material(
                              color: Colors.transparent,
                              child: InkWell(
                                key: const Key('privacy-reading'),
                                borderRadius: BorderRadius.circular(14),
                                onTap: () => Navigator.of(context).push<void>(
                                  MaterialPageRoute(
                                    builder: (_) =>
                                        _ReadingPage(controller: controller),
                                  ),
                                ),
                                child: Padding(
                                  padding: EdgeInsets.symmetric(
                                    horizontal: 14,
                                    vertical: compact ? 10 : 13,
                                  ),
                                  child: Row(
                                    children: [
                                      if (!compact) ...[
                                        Container(
                                          width: 38,
                                          height: 38,
                                          decoration: BoxDecoration(
                                            color: colors.accentContainer,
                                            borderRadius: BorderRadius.circular(
                                              11,
                                            ),
                                            border: Border.all(
                                              color: colors.accent.withValues(
                                                alpha: colors.isDark
                                                    ? 0.38
                                                    : 0.24,
                                              ),
                                              width: 0.85,
                                            ),
                                          ),
                                          child: Icon(
                                            Icons.auto_stories_outlined,
                                            size: 19,
                                            color: colors.isDark
                                                ? colors.accent
                                                : colors.onAccentContainer,
                                          ),
                                        ),
                                        const SizedBox(width: 12),
                                      ],
                                      Expanded(
                                        child: Column(
                                          crossAxisAlignment:
                                              CrossAxisAlignment.start,
                                          children: [
                                            Text(
                                              '阅读统计',
                                              style: TextStyle(
                                                fontSize: 15,
                                                fontWeight: FontWeight.w700,
                                                color: colors.ink,
                                                height: 1.25,
                                              ),
                                            ),
                                            const SizedBox(height: 3),
                                            Text(
                                              controller.statisticsUnreadable
                                                  ? '统计暂时无法读取，点按查看'
                                                  : stats.bookCount == 0
                                                  ? '还没有阅读时长'
                                                  : '今天 ${_time(stats.forDay(today))} · 连续 ${stats.streak(today)} 天',
                                              style: TextStyle(
                                                fontSize: 12.5,
                                                color: colors.muted,
                                                height: 1.35,
                                                fontFeatures: const [
                                                  FontFeature.tabularFigures(),
                                                ],
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                      const SizedBox(width: 8),
                                      Icon(
                                        Icons.chevron_right_rounded,
                                        size: 20,
                                        color: colors.muted,
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          );
                        },
                      ),
                      if (backups.reliability != null)
                        ..._backupSection(colors, backups),
                    ],
                  ),
                );
              },
            ),
          ),
        ),
      ),
    );
  }

  List<Widget> _backupSection(JoveColors colors, PrivacyBackups backups) {
    final busy = _opening || backups.busy;
    final enabled = !busy && !backups.loadFailed;
    final snapshots = backups.snapshots;
    return [
      const SizedBox(height: 24),
      const JoveSectionHeader(
        title: '本机备份',
        subtitle: '仅在前台到期时备份，保留最近 ${PrivacyBackups.capacity} 份。卸载前请手动导出。',
      ),
      const SizedBox(height: 10),
      JoveSurfaceCard(
        padding: const EdgeInsets.all(14),
        radius: 14,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '包含书架、阅读进度、搜索和阅读历史等，不含漫画原图、应用锁和阅读统计。',
              style: TextStyle(
                fontSize: 12.5,
                color: colors.muted,
                height: 1.4,
              ),
            ),
            const SizedBox(height: 14),
            Text(
              '自动备份',
              style: TextStyle(
                fontSize: 13.5,
                color: colors.ink,
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final frequency in BackupFrequency.values)
                  JoveFilterPill(
                    key: ValueKey('privacy-frequency-${frequency.name}'),
                    label: frequency.label,
                    selected: backups.frequency == frequency,
                    compact: true,
                    onTap: enabled
                        ? () => backups.setFrequency(frequency)
                        : null,
                  ),
              ],
            ),
            if (!backups.loadFailed) ...[
              const SizedBox(height: 14),
              Divider(height: 1, thickness: 0.75, color: colors.hairline),
              const SizedBox(height: 12),
              Text(
                '最近成功  ${_date(backups.lastSuccess)}',
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                  color: colors.ink,
                  height: 1.4,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
              const SizedBox(height: 2),
              Text(
                '最近失败  ${_date(backups.lastFailure)}',
                style: TextStyle(
                  fontSize: 12.5,
                  color: colors.muted,
                  height: 1.4,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
              const SizedBox(height: 12),
              Align(
                alignment: Alignment.centerLeft,
                child: FilledButton.icon(
                  key: const Key('privacy-create'),
                  style: FilledButton.styleFrom(
                    backgroundColor: colors.accent,
                    foregroundColor: colors.onAccent,
                    elevation: 0,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: 10,
                    ),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(11),
                    ),
                  ),
                  icon: const Icon(Icons.save_outlined, size: 17),
                  onPressed: enabled
                      ? () async {
                          if (await backups.create()) _message('已保存本机快照');
                        }
                      : null,
                  label: const Text(
                    '立即备份',
                    style: TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              ),
              if (backups.busy) ...[
                const SizedBox(height: 10),
                LinearProgressIndicator(
                  minHeight: 2,
                  color: colors.accent,
                  backgroundColor: colors.inactiveTrack,
                ),
              ],
            ],
          ],
        ),
      ),
      if (backups.error != null)
        Padding(
          padding: const EdgeInsets.only(top: 10),
          child: _Problem(
            text: backups.error!,
            onRetry: backups.loadFailed ? backups.reload : null,
          ),
        ),
      if (!backups.loadFailed) ...[
        const SizedBox(height: 12),
        if (snapshots.isEmpty)
          JoveSurfaceCard(
            color: colors.surfaceContainerLow,
            radius: 13,
            child: Row(
              children: [
                Icon(
                  Icons.inventory_2_outlined,
                  size: 18,
                  color: colors.subtle,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    '暂无快照。备份后可在这里预览、恢复或导出。',
                    style: TextStyle(
                      fontSize: 12.5,
                      color: colors.muted,
                      height: 1.38,
                    ),
                  ),
                ),
              ],
            ),
          )
        else
          JoveSurfaceCard(
            padding: EdgeInsets.zero,
            radius: 14,
            child: Column(
              children: [
                for (var i = 0; i < snapshots.length; i++) ...[
                  if (i > 0)
                    Divider(
                      height: 1,
                      thickness: 0.75,
                      indent: 14,
                      endIndent: 14,
                      color: colors.hairline,
                    ),
                  _SnapshotTile(
                    snapshot: snapshots[i],
                    latest: i == 0,
                    enabled: enabled,
                    onPreview: () => _snapshot(snapshots[i]),
                    onExport: () => _snapshot(snapshots[i], export: true),
                  ),
                ],
              ],
            ),
          ),
      ],
    ];
  }
}

class _PrivacySwitchRow extends StatelessWidget {
  const _PrivacySwitchRow({
    super.key,
    required this.icon,
    required this.activeIcon,
    required this.title,
    required this.subtitle,
    required this.value,
    required this.onChanged,
  });

  final IconData icon;
  final IconData activeIcon;
  final String title;
  final String subtitle;
  final bool value;
  final ValueChanged<bool>? onChanged;

  @override
  Widget build(BuildContext context) {
    final colors = JoveColors.of(context);
    final enabled = onChanged != null;
    return LayoutBuilder(
      builder: (context, bounds) {
        final scale = MediaQuery.textScalerOf(context).scale(14) / 14;
        final compact = bounds.maxWidth < 260 * scale;
        return MergeSemantics(
          child: Material(
            color: Colors.transparent,
            child: InkWell(
              onTap: enabled ? () => onChanged!(!value) : null,
              child: Padding(
                padding: EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: compact ? 9 : 12,
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    if (!compact) ...[
                      Container(
                        width: 36,
                        height: 36,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: value
                              ? colors.accentContainer
                              : colors.surfaceContainerLow,
                          border: Border.all(
                            color: value
                                ? colors.accent.withValues(
                                    alpha: colors.isDark ? 0.42 : 0.26,
                                  )
                                : colors.hairline,
                            width: 0.85,
                          ),
                        ),
                        child: Icon(
                          value ? activeIcon : icon,
                          size: 18,
                          color: value
                              ? (colors.isDark
                                    ? colors.accent
                                    : colors.onAccentContainer)
                              : (enabled ? colors.muted : colors.subtle),
                        ),
                      ),
                      const SizedBox(width: 12),
                    ],
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            title,
                            style: TextStyle(
                              fontSize: 14.5,
                              fontWeight: FontWeight.w600,
                              color: enabled ? colors.ink : colors.muted,
                              height: 1.25,
                            ),
                          ),
                          const SizedBox(height: 3),
                          Text(
                            subtitle,
                            style: TextStyle(
                              fontSize: 12.5,
                              color: enabled ? colors.muted : colors.subtle,
                              height: compact ? 1.3 : 1.38,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 10),
                    Switch(value: value, onChanged: onChanged),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

class _SnapshotTile extends StatelessWidget {
  const _SnapshotTile({
    required this.snapshot,
    required this.latest,
    required this.enabled,
    required this.onPreview,
    required this.onExport,
  });

  final PrivacySnapshot snapshot;
  final bool latest;
  final bool enabled;
  final VoidCallback onPreview;
  final VoidCallback onExport;

  @override
  Widget build(BuildContext context) {
    final colors = JoveColors.of(context);
    final info = Row(
      children: [
        Container(
          width: 32,
          height: 32,
          decoration: BoxDecoration(
            color: latest ? colors.accentContainer : colors.surfaceContainerLow,
            borderRadius: BorderRadius.circular(9),
            border: Border.all(
              color: latest
                  ? colors.accent.withValues(alpha: colors.isDark ? 0.38 : 0.24)
                  : colors.hairline,
              width: 0.85,
            ),
          ),
          child: Icon(
            Icons.history_rounded,
            size: 16,
            color: latest
                ? (colors.isDark ? colors.accent : colors.onAccentContainer)
                : colors.muted,
          ),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: Text(
            '${_date(snapshot.createdAt)} · ${_size(snapshot.bytes)}',
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w600,
              color: colors.ink,
              height: 1.32,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        ),
      ],
    );

    final actions = Wrap(
      spacing: 4,
      runSpacing: 4,
      alignment: WrapAlignment.end,
      children: [
        TextButton(
          onPressed: enabled ? onPreview : null,
          style: TextButton.styleFrom(
            foregroundColor: colors.accent,
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            minimumSize: const Size(64, 36),
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          ),
          child: const Text('预览恢复'),
        ),
        TextButton(
          onPressed: enabled ? onExport : null,
          style: TextButton.styleFrom(
            foregroundColor: colors.muted,
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            minimumSize: const Size(52, 36),
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          ),
          child: const Text('导出'),
        ),
      ],
    );

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      child: LayoutBuilder(
        builder: (context, bounds) {
          final scale = MediaQuery.textScalerOf(context).scale(14) / 14;
          if (bounds.maxWidth < 310 * scale) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                info,
                const SizedBox(height: 6),
                Align(alignment: Alignment.centerRight, child: actions),
              ],
            );
          }
          return Row(
            children: [
              Expanded(child: info),
              const SizedBox(width: 8),
              actions,
            ],
          );
        },
      ),
    );
  }
}

String _date(DateTime? value) {
  if (value == null) return '暂无';
  final local = value.toLocal();
  String two(int n) => n.toString().padLeft(2, '0');
  return '${local.year}-${two(local.month)}-${two(local.day)} ${two(local.hour)}:${two(local.minute)}';
}

String _size(int bytes) => bytes < 1024
    ? '$bytes B'
    : bytes < 1024 * 1024
    ? '${(bytes / 1024).toStringAsFixed(1)} KiB'
    : '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MiB';

class _Problem extends StatelessWidget {
  const _Problem({required this.text, this.onRetry});

  final String text;
  final VoidCallback? onRetry;

  @override
  Widget build(BuildContext context) {
    final colors = JoveColors.of(context);
    return Semantics(
      liveRegion: true,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: colors.danger.withValues(alpha: colors.isDark ? 0.12 : 0.08),
          borderRadius: BorderRadius.circular(11),
          border: Border.all(
            color: colors.danger.withValues(alpha: 0.32),
            width: 0.85,
          ),
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          child: Wrap(
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 8,
            runSpacing: 4,
            children: [
              Icon(Icons.info_outline_rounded, size: 16, color: colors.danger),
              Text(
                text,
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w500,
                  color: colors.danger,
                  height: 1.35,
                ),
              ),
              if (onRetry != null)
                TextButton(
                  onPressed: onRetry,
                  style: TextButton.styleFrom(
                    foregroundColor: colors.danger,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 4,
                    ),
                    minimumSize: const Size(48, 32),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  child: const Text('重试'),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
