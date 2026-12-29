import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../core/core_api.dart';
import '../core/theme.dart';

/// M4-4 备份恢复预览确认抽屉：未点确认前零磁盘改动，支持偏好同步与冲突合并策略切换。
class BackupPreviewSheet extends StatefulWidget {
  const BackupPreviewSheet({
    super.key,
    required this.reliability,
    required this.preview,
    this.onBackupRestored,
  });

  final ReliabilityApi reliability;
  final BackupPreview preview;
  final Future<void> Function()? onBackupRestored;

  static Future<BackupApplyResult?> show(
    BuildContext context, {
    required ReliabilityApi reliability,
    required BackupPreview preview,
    Future<void> Function()? onBackupRestored,
  }) {
    return showModalBottomSheet<BackupApplyResult>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: Colors.transparent,
      builder: (_) => BackupPreviewSheet(
        reliability: reliability,
        preview: preview,
        onBackupRestored: onBackupRestored,
      ),
    );
  }

  @override
  State<BackupPreviewSheet> createState() => _BackupPreviewSheetState();
}

class _BackupPreviewSheetState extends State<BackupPreviewSheet> {
  late bool _includeSettings = widget.preview.hasSettings;
  bool _preferBackup = false;
  bool _applying = false;
  String? _errorMessage;

  String _formatExportedAt(int ms) {
    if (ms <= 0) return '未知导出时间';
    final dt = DateTime.fromMillisecondsSinceEpoch(ms);
    final y = dt.year.toString().padLeft(4, '0');
    final m = dt.month.toString().padLeft(2, '0');
    final d = dt.day.toString().padLeft(2, '0');
    final hh = dt.hour.toString().padLeft(2, '0');
    final mm = dt.minute.toString().padLeft(2, '0');
    return '$y-$m-$d $hh:$mm';
  }

  Future<void> _confirmApply() async {
    if (_applying) return;
    setState(() {
      _applying = true;
      _errorMessage = null;
    });
    try {
      final result = await widget.reliability.applyBackup(
        previewId: widget.preview.previewId,
        digest: widget.preview.digest,
        mode: _preferBackup ? 'prefer_backup' : 'merge',
        includeSettings: widget.preview.hasSettings && _includeSettings,
      );
      if (widget.onBackupRestored != null) {
        await widget.onBackupRestored!();
      }
      if (!mounted) return;
      Navigator.of(context).pop(result);
    } on LibraryConflict {
      if (mounted) {
        setState(() {
          _applying = false;
          _errorMessage = '当前有活跃阅读会话或书库正在写入，请先退出阅读后重试';
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          _applying = false;
          _errorMessage = '备份恢复未能完成，请重新选择备份文件再试';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = JoveColors.of(context);
    final p = widget.preview;
    final maxHeight = MediaQuery.sizeOf(context).height * 0.90;
    final bottomInset = MediaQuery.viewInsetsOf(context).bottom;
    final sheetBg = colors.isAmoled
        ? colors.surfaceContainerHigh
        : colors.surface;
    final versionText = p.coreVersion.isNotEmpty
        ? '核心 v${p.coreVersion} · 格式 v${p.schemaVersion}'
        : '格式 v${p.schemaVersion}';

    return ConstrainedBox(
      constraints: BoxConstraints(maxHeight: maxHeight),
      child: Material(
        key: const Key('backup-preview-sheet'),
        color: sheetBg,
        shape: RoundedRectangleBorder(
          borderRadius: const BorderRadius.vertical(top: Radius.circular(22)),
          side: BorderSide(color: colors.hairline, width: 0.9),
        ),
        clipBehavior: Clip.antiAlias,
        child: SafeArea(
          top: false,
          child: Padding(
            padding: EdgeInsets.only(bottom: bottomInset),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const SizedBox(height: 10),
                Center(
                  child: Container(
                    width: 34,
                    height: 4,
                    decoration: BoxDecoration(
                      color: colors.subtle.withValues(alpha: 0.42),
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                ),
                Flexible(
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.fromLTRB(18, 14, 18, 12),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Container(
                              width: 32,
                              height: 32,
                              decoration: BoxDecoration(
                                color: colors.accentContainer,
                                borderRadius: BorderRadius.circular(10),
                              ),
                              child: Icon(
                                Icons.restore_page_outlined,
                                size: 18,
                                color: colors.onAccentContainer,
                              ),
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Text(
                                '备份预览与确认恢复',
                                style: TextStyle(
                                  fontSize: 16.5,
                                  fontWeight: FontWeight.w800,
                                  letterSpacing: -0.2,
                                  color: colors.ink,
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 10),
                        Wrap(
                          spacing: 8,
                          runSpacing: 6,
                          children: [
                            _MetaPill(
                              icon: Icons.schedule_rounded,
                              label: _formatExportedAt(p.exportedAtMs),
                              colors: colors,
                            ),
                            _MetaPill(
                              icon: Icons.verified_outlined,
                              label: versionText,
                              colors: colors,
                            ),
                          ],
                        ),
                        const SizedBox(height: 12),
                        LayoutBuilder(
                          builder: (context, constraints) {
                            final scaledFont = MediaQuery.textScalerOf(context)
                                .scale(12);
                            final twoCols =
                                constraints.maxWidth >= 340 &&
                                scaledFont <= 17.5;
                            final tileWidth = twoCols
                                ? (constraints.maxWidth - 8) / 2
                                : constraints.maxWidth;
                            return Wrap(
                              spacing: 8,
                              runSpacing: 8,
                              children: [
                                _StatCard(
                                  width: tileWidth,
                                  colors: colors,
                                  title: '书架藏书',
                                  primary: '共 ${p.shelfTotal} 本',
                                  secondary:
                                      '新增 ${p.shelfNew} · 冲突 ${p.shelfConflicts}',
                                ),
                                _StatCard(
                                  width: tileWidth,
                                  colors: colors,
                                  title: '续读锚点',
                                  primary: '共 ${p.anchorsTotal} 项',
                                  secondary:
                                      '较新 ${p.anchorsNewer} · 冲突 ${p.anchorsConflicts}',
                                ),
                                _StatCard(
                                  width: tileWidth,
                                  colors: colors,
                                  title: '章节读标与书签',
                                  primary: '读标 ${p.marksBooks} 本',
                                  secondary: '书签共 ${p.bookmarksTotal} 个',
                                ),
                                _StatCard(
                                  width: tileWidth,
                                  colors: colors,
                                  title: '历史轨迹',
                                  primary: '阅读 ${p.historyCount} 条',
                                  secondary: '搜索词 ${p.searchHistoryCount} 条',
                                ),
                              ],
                            );
                          },
                        ),
                        if (p.unknownSources.isNotEmpty ||
                            p.warnings.isNotEmpty) ...[
                          const SizedBox(height: 10),
                          JoveSurfaceCard(
                            key: const Key('backup-preview-warnings'),
                            color: colors.warning.withValues(
                              alpha: colors.isDark ? 0.12 : 0.08,
                            ),
                            borderColor: colors.warning.withValues(alpha: 0.35),
                            radius: 12,
                            padding: const EdgeInsets.all(11),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  children: [
                                    Icon(
                                      Icons.warning_amber_rounded,
                                      size: 16,
                                      color: colors.warning,
                                    ),
                                    const SizedBox(width: 6),
                                    Expanded(
                                      child: Text(
                                        '恢复前请注意',
                                        style: TextStyle(
                                          fontSize: 12.5,
                                          fontWeight: FontWeight.w700,
                                          color: colors.warning,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                                if (p.unknownSources.isNotEmpty) ...[
                                  const SizedBox(height: 5),
                                  Text(
                                    '未知来源：${p.unknownSources.join('、')}（当前版本未内置，藏书与记录仍会保留）',
                                    style: TextStyle(
                                      fontSize: 12,
                                      height: 1.35,
                                      color: colors.ink,
                                    ),
                                  ),
                                ],
                                for (final w in p.warnings) ...[
                                  const SizedBox(height: 4),
                                  Text(
                                    '• $w',
                                    style: TextStyle(
                                      fontSize: 12,
                                      height: 1.35,
                                      color: colors.ink,
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          ),
                        ],
                        const SizedBox(height: 10),
                        Material(
                          color: colors.surfaceContainerLow,
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(12),
                            side: BorderSide(
                              color: colors.hairline,
                              width: 0.85,
                            ),
                          ),
                          clipBehavior: Clip.antiAlias,
                          child: Column(
                            children: [
                              SwitchListTile(
                                key: const Key('backup-toggle-settings'),
                                dense: true,
                                contentPadding: const EdgeInsets.symmetric(
                                  horizontal: 12,
                                  vertical: 2,
                                ),
                                title: Text(
                                  '同步外观与阅读偏好（不含网络代理）',
                                  style: TextStyle(
                                    fontSize: 13,
                                    fontWeight: FontWeight.w600,
                                    color: p.hasSettings
                                        ? colors.ink
                                        : colors.subtle,
                                  ),
                                ),
                                subtitle: Text(
                                  p.hasSettings
                                      ? '恢复主题、书架布局与阅读偏好，不影响本机网络代理'
                                      : '此备份不包含外观与阅读偏好设置',
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    color: colors.muted,
                                  ),
                                ),
                                value: p.hasSettings && _includeSettings,
                                onChanged: !p.hasSettings || _applying
                                    ? null
                                    : (val) => setState(
                                        () => _includeSettings = val,
                                      ),
                              ),
                              Divider(
                                height: 1,
                                thickness: 0.7,
                                indent: 12,
                                endIndent: 12,
                                color: colors.hairline,
                              ),
                              SwitchListTile(
                                key: const Key('backup-toggle-prefer-backup'),
                                dense: true,
                                contentPadding: const EdgeInsets.symmetric(
                                  horizontal: 12,
                                  vertical: 2,
                                ),
                                title: Text(
                                  '冲突项以备份为准覆盖',
                                  style: TextStyle(
                                    fontSize: 13,
                                    fontWeight: FontWeight.w600,
                                    color: colors.ink,
                                  ),
                                ),
                                subtitle: Text(
                                  _preferBackup
                                      ? '同书冲突时以备份覆盖，不删除本机独有藏书与离线漫画'
                                      : '默认智能无损合并：书架与书签取并集，进度保留较新记录',
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    color: colors.muted,
                                  ),
                                ),
                                value: _preferBackup,
                                onChanged: _applying
                                    ? null
                                    : (val) =>
                                          setState(() => _preferBackup = val),
                              ),
                            ],
                          ),
                        ),
                        if (_errorMessage != null) ...[
                          const SizedBox(height: 10),
                          Text(
                            _errorMessage!,
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                              color: colors.danger,
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
                Divider(height: 1, thickness: 0.7, color: colors.hairline),
                Padding(
                  padding: const EdgeInsets.fromLTRB(18, 10, 18, 12),
                  child: Align(
                    alignment: Alignment.centerRight,
                    child: Wrap(
                      alignment: WrapAlignment.end,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      spacing: 10,
                      runSpacing: 8,
                      children: [
                        TextButton(
                          key: const Key('backup-cancel-apply'),
                          onPressed: _applying
                              ? null
                              : () => Navigator.of(context).pop(),
                          style: TextButton.styleFrom(
                            minimumSize: const Size(76, 44),
                            foregroundColor: colors.muted,
                          ),
                          child: const Text('取消'),
                        ),
                        FilledButton.icon(
                          key: const Key('backup-confirm-apply'),
                          onPressed: _applying
                              ? null
                              : () => unawaited(_confirmApply()),
                          style: FilledButton.styleFrom(
                            minimumSize: const Size(116, 44),
                          ),
                          icon: _applying
                              ? SizedBox(
                                  width: 15,
                                  height: 15,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                    color: colors.onAccent,
                                  ),
                                )
                              : const Icon(Icons.restore_rounded, size: 18),
                          label: Text(_applying ? '正在恢复…' : '确认恢复'),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _MetaPill extends StatelessWidget {
  const _MetaPill({
    required this.icon,
    required this.label,
    required this.colors,
  });

  final IconData icon;
  final String label;
  final JoveColors colors;

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: ShapeDecoration(
        color: colors.surfaceContainerLow,
        shape: StadiumBorder(
          side: BorderSide(color: colors.hairline, width: 0.85),
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4.5),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 13.5, color: colors.accent),
            const SizedBox(width: 5),
            Flexible(
              child: Text(
                label,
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
      ),
    );
  }
}

class _StatCard extends StatelessWidget {
  const _StatCard({
    required this.width,
    required this.colors,
    required this.title,
    required this.primary,
    required this.secondary,
  });

  final double width;
  final JoveColors colors;
  final String title;
  final String primary;
  final String secondary;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: width,
      child: JoveSurfaceCard(
        color: colors.surfaceContainerLow,
        radius: 12,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              title,
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w600,
                color: colors.muted,
              ),
            ),
            const SizedBox(height: 3),
            Text(
              primary,
              style: TextStyle(
                fontSize: 14.5,
                fontWeight: FontWeight.w800,
                color: colors.ink,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
            const SizedBox(height: 2),
            Text(
              secondary,
              style: TextStyle(
                fontSize: 11.5,
                color: colors.subtle,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
