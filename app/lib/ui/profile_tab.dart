import 'dart:async';
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';

import '../core/core_api.dart';
import '../core/haptics.dart';
import '../core/models.dart';
import '../core/motion_tokens.dart';
import '../core/native_bridge.dart';
import '../core/theme.dart';
import 'backup_sheet.dart';
import 'glass_surface.dart';
import 'image_favorites_page.dart';

typedef BackupFileExporter = Future<bool> Function({
  required String fileName,
  required Uint8List bytes,
});

typedef BackupFileImporter = Future<Uint8List?> Function();

/// Tab 4：我的（四态色板预览主题切换、书库工具分组入口、数据备份与恢复、内置 7 源管理与连通测速、本机网络代理）。
class ProfileTab extends StatefulWidget {
  const ProfileTab({
    super.key,
    required this.api,
    required this.sources,
    required this.settings,
    required this.onSourcesUpdated,
    required this.onSettingsUpdated,
    this.exportBackupFile = NativeCoreBridge.exportBackupDocument,
    this.importBackupFile = NativeCoreBridge.importBackupDocument,
    this.onBackupRestored,
    this.onOpenImageFavorites,
    this.onOpenLocalBooks,
    this.onOpenMigration,
    this.onOpenPrivacy,
    this.incognito = false,
  });

  final CoreApi api;
  final List<SourceDescriptor> sources;
  final AppSettings settings;
  final ValueChanged<List<SourceDescriptor>> onSourcesUpdated;
  final Future<bool> Function(AppSettings) onSettingsUpdated;
  final BackupFileExporter exportBackupFile;
  final BackupFileImporter importBackupFile;
  final Future<void> Function()? onBackupRestored;
  final VoidCallback? onOpenImageFavorites;
  final VoidCallback? onOpenLocalBooks;
  final VoidCallback? onOpenMigration;
  final VoidCallback? onOpenPrivacy;
  final bool incognito;

  @override
  State<ProfileTab> createState() => _ProfileTabState();
}

class _ProfileTabState extends State<ProfileTab> {
  final Map<String, SourceProbeResult> _probes = <String, SourceProbeResult>{};
  final Set<String> _probing = <String>{};
  late final TextEditingController _proxyHostCtrl = TextEditingController(
    text: widget.settings.proxyHost,
  );
  late final TextEditingController _proxyPortCtrl = TextEditingController(
    text: widget.settings.proxyPort > 0 ? '${widget.settings.proxyPort}' : '',
  );
  late String _proxyMode = widget.settings.proxyMode;
  String? _notice;
  bool _backupBusy = false;
  String? _backupNotice;
  bool _backupFailed = false;

  @override
  void didUpdateWidget(ProfileTab oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.settings != widget.settings) {
      if (oldWidget.settings.proxyMode != widget.settings.proxyMode) {
        _proxyMode = widget.settings.proxyMode;
      }
      if (oldWidget.settings.proxyHost != widget.settings.proxyHost) {
        _proxyHostCtrl.text = widget.settings.proxyHost;
      }
      if (oldWidget.settings.proxyPort != widget.settings.proxyPort) {
        _proxyPortCtrl.text = widget.settings.proxyPort > 0
            ? '${widget.settings.proxyPort}'
            : '';
      }
    }
  }

  @override
  void dispose() {
    _proxyHostCtrl.dispose();
    _proxyPortCtrl.dispose();
    super.dispose();
  }

  Future<void> _probeAll() async {
    await Future.wait(
      widget.sources.where((s) => s.enabled).map((s) => _probe(s.id)),
    );
  }

  Future<void> _probe(String sourceId) async {
    if (_probing.contains(sourceId)) return;
    setState(() => _probing.add(sourceId));
    try {
      final res = await widget.api.probeSource(sourceId);
      if (!mounted) return;
      setState(() => _probes[sourceId] = res);
    } finally {
      if (mounted) setState(() => _probing.remove(sourceId));
    }
  }

  Future<void> _saveProxy() async {
    final port = int.tryParse(_proxyPortCtrl.text.trim()) ?? 0;
    final host = _proxyHostCtrl.text.trim();
    if (_proxyMode != 'none' && (host.isEmpty || port < 1 || port > 65535)) {
      setState(() => _notice = null);
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('请填写代理地址和 1–65535 之间的端口')));
      return;
    }
    final next = widget.settings.copyWith(
      proxyMode: _proxyMode,
      proxyHost: host,
      proxyPort: _proxyMode == 'none' ? 0 : port,
    );
    setState(() => _notice = null);
    final saved = await widget.onSettingsUpdated(next);
    if (mounted && saved) setState(() => _notice = '网络代理已保存并生效');
  }

  Future<void> _setTheme(String mode) async {
    await widget.onSettingsUpdated(widget.settings.copyWith(themeMode: mode));
  }

  void _openImageFavorites() {
    if (widget.onOpenImageFavorites != null) {
      widget.onOpenImageFavorites!();
      return;
    }
    unawaited(
      Navigator.of(context).push<void>(
        MaterialPageRoute<void>(
          builder: (_) => ImageFavoritesPage(api: widget.api),
        ),
      ),
    );
  }

  String _backupFileName() {
    final now = DateTime.now();
    final y = now.year.toString().padLeft(4, '0');
    final m = now.month.toString().padLeft(2, '0');
    final d = now.day.toString().padLeft(2, '0');
    return 'jovecomic-backup-$y$m$d.json';
  }

  void _showSnack(String message) {
    if (!mounted) return;
    final bottomMargin = MediaQuery.paddingOf(context).bottom + 88;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          behavior: SnackBarBehavior.floating,
          margin: EdgeInsets.fromLTRB(16, 0, 16, bottomMargin),
          content: Text(message),
        ),
      );
  }

  Future<void> _handleExportBackup() async {
    final rel = widget.api.reliability;
    if (rel == null || _backupBusy) return;
    setState(() {
      _backupBusy = true;
      _backupNotice = null;
      _backupFailed = false;
    });
    try {
      final bytes = await rel.exportBackupBytes();
      if (!mounted) return;
      final fileName = _backupFileName();
      final exported = await widget.exportBackupFile(
        fileName: fileName,
        bytes: bytes,
      );
      if (!mounted) return;
      if (exported) {
        setState(() {
          _backupFailed = false;
          _backupNotice = '备份已导出';
        });
        _showSnack('备份已导出');
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          _backupFailed = true;
          _backupNotice = '备份导出失败，请重试';
        });
        _showSnack('备份导出失败，请重试');
      }
    } finally {
      if (mounted) setState(() => _backupBusy = false);
    }
  }

  Future<void> _handleImportBackup() async {
    final rel = widget.api.reliability;
    if (rel == null || _backupBusy) return;
    setState(() {
      _backupBusy = true;
      _backupNotice = null;
      _backupFailed = false;
    });
    BackupPreview? preview;
    try {
      final bytes = await widget.importBackupFile();
      if (bytes == null || !mounted) return;
      preview = await rel.previewBackup(bytes);
    } catch (_) {
      if (mounted) {
        setState(() {
          _backupFailed = true;
          _backupNotice = '无法读取该备份文件，请检查格式与版本';
        });
        _showSnack('无法读取该备份文件，请检查格式与版本');
      }
      return;
    } finally {
      if (mounted) setState(() => _backupBusy = false);
    }
    if (!mounted) return;
    final result = await BackupPreviewSheet.show(
      context,
      reliability: rel,
      preview: preview,
      onBackupRestored: widget.onBackupRestored,
    );
    if (!mounted || result == null) return;
    final summary =
        '已恢复备份：书架 ${result.appliedShelf} 本 · 进度 ${result.appliedAnchors} 项';
    setState(() {
      _backupFailed = false;
      _backupNotice = summary;
    });
    _showSnack(summary);
  }

  @override
  Widget build(BuildContext context) {
    final colors = JoveColors.of(context);
    final bottomClearance = MediaQuery.paddingOf(context).bottom + 98;
    final showImageFavorites =
        widget.api.readerPro != null || widget.onOpenImageFavorites != null;

    final tools = <_ToolEntry>[
      if (widget.onOpenLocalBooks != null)
        _ToolEntry(
          id: 'local-books',
          icon: Icons.folder_open_rounded,
          title: '本地漫画',
          subtitle: '导入漫画或导出离线章节',
          onTap: widget.onOpenLocalBooks!,
        ),
      if (widget.onOpenMigration != null)
        _ToolEntry(
          id: 'migration',
          icon: Icons.swap_horiz_rounded,
          title: '书库迁移',
          subtitle: '从 Mihon、Tachiyomi 迁入或更换来源',
          onTap: widget.onOpenMigration!,
        ),
      if (showImageFavorites)
        _ToolEntry(
          id: 'image-favorites',
          icon: Icons.collections_bookmark_rounded,
          title: '图片收藏夹',
          subtitle: '按作品查看名场面原图或一键跳回原书落点',
          onTap: _openImageFavorites,
        ),
      if (widget.onOpenPrivacy != null)
        _ToolEntry(
          id: 'privacy',
          icon: widget.incognito
              ? Icons.visibility_off_outlined
              : Icons.shield_outlined,
          title: widget.incognito ? '隐私与数据 · 无痕已开启' : '隐私与数据',
          subtitle: '应用锁、阅读统计与自动备份',
          highlighted: widget.incognito,
          onTap: widget.onOpenPrivacy!,
        ),
    ];

    return SafeArea(
      bottom: false,
      child: ListView(
        physics: const BouncingScrollPhysics(
          parent: AlwaysScrollableScrollPhysics(),
        ),
        padding: EdgeInsets.fromLTRB(16, 12, 16, bottomClearance),
        children: [
          Text(
            '更多与设置',
            style: TextStyle(
              fontSize: 22,
              fontWeight: FontWeight.w800,
              letterSpacing: -0.4,
              color: colors.ink,
            ),
          ),
          const SizedBox(height: 14),
          const JoveSectionHeader(title: '外观主题'),
          const SizedBox(height: 8),
          _ThemePaletteSelector(
            selectedMode: widget.settings.themeMode,
            colors: colors,
            onSelect: (mode) => unawaited(_setTheme(mode)),
          ),
          if (tools.isNotEmpty) ...[
            const SizedBox(height: 16),
            const JoveSectionHeader(title: '书库工具'),
            const SizedBox(height: 8),
            _LibraryToolsCard(tools: tools, colors: colors),
          ],
          if (widget.api.reliability != null) ...[
            const SizedBox(height: 16),
            const JoveSectionHeader(
              title: '数据备份与恢复',
              subtitle: '导出书架、续读进度与书签历史（不含代理与账号私密项）',
            ),
            const SizedBox(height: 8),
            _BackupActionCard(
              colors: colors,
              busy: _backupBusy,
              notice: _backupNotice,
              failed: _backupFailed,
              onExport: () => unawaited(_handleExportBackup()),
              onImport: () => unawaited(_handleImportBackup()),
            ),
          ],
          const SizedBox(height: 18),
          JoveSectionHeader(
            title: '内置漫画源',
            subtitle: '手机本机独立直连运行，无需电脑或服务端',
            trailing: TextButton(
              onPressed: _probing.isNotEmpty
                  ? null
                  : () => unawaited(_probeAll()),
              style: TextButton.styleFrom(
                visualDensity: VisualDensity.compact,
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 6,
                ),
              ),
              child: Text(_probing.isNotEmpty ? '测速中…' : '一键测速'),
            ),
          ),
          const SizedBox(height: 8),
          JoveSurfaceCard(
            padding: EdgeInsets.zero,
            child: Column(
              children: [
                for (var i = 0; i < widget.sources.length; i++) ...[
                  if (i > 0)
                    Divider(
                      height: 1,
                      thickness: 0.7,
                      indent: 14,
                      endIndent: 14,
                      color: colors.hairline,
                    ),
                  _SourceRow(
                    source: widget.sources[i],
                    probe: _probes[widget.sources[i].id],
                    probing: _probing.contains(widget.sources[i].id),
                    onToggle: (val) async {
                      try {
                        final updated = await widget.api.setSourceEnabled(
                          widget.sources[i].id,
                          val,
                        );
                        if (mounted) widget.onSourcesUpdated(updated);
                      } catch (_) {
                        if (context.mounted) {
                          ScaffoldMessenger.of(context).showSnackBar(
                            const SnackBar(content: Text('来源开关未保存，请重试')),
                          );
                        }
                      }
                    },
                    onProbe: () => unawaited(_probe(widget.sources[i].id)),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(height: 20),
          const JoveSectionHeader(
            title: '阅读与界面偏好',
            subtitle: '控制书架速览区与多源标签显示方式',
          ),
          const SizedBox(height: 8),
          JoveSurfaceCard(
            padding: EdgeInsets.zero,
            child: Column(
              children: [
                _PreferenceSwitchRow(
                  rowKey: const Key('profile-pref-translate-tags'),
                  switchKey: const Key('profile-switch-translate-tags'),
                  icon: Icons.translate_rounded,
                  title: '标签自动汉化',
                  subtitle: '在发现与作品详情页将常见英文标签译为简体中文',
                  value: widget.settings.translateTags,
                  onChanged: (val) => unawaited(
                    widget.onSettingsUpdated(
                      widget.settings.copyWith(translateTags: val),
                    ),
                  ),
                ),
                Divider(
                  height: 1,
                  thickness: 0.7,
                  indent: 14,
                  endIndent: 14,
                  color: colors.hairline,
                ),
                _PreferenceSwitchRow(
                  rowKey: const Key('profile-pref-shelf-quick-bar'),
                  switchKey: const Key('profile-switch-shelf-quick-bar'),
                  icon: Icons.dashboard_customize_outlined,
                  title: '书架顶部速览栏',
                  subtitle: '在书架上方展示继续阅读与稍后阅读折叠区，关闭不删除数据',
                  value: widget.settings.showShelfQuickBar,
                  onChanged: (val) => unawaited(
                    widget.onSettingsUpdated(
                      widget.settings.copyWith(showShelfQuickBar: val),
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 20),
          const JoveSectionHeader(
            title: '智能追更与下载自动化',
            subtitle: '省流网络门控、追更新话自动缓存与按阅读进度排期',
          ),
          const SizedBox(height: 8),
          JoveSurfaceCard(
            padding: EdgeInsets.zero,
            child: Column(
              children: [
                _PreferenceSwitchRow(
                  rowKey: const Key('profile-pref-wifi-only'),
                  switchKey: const Key('profile-switch-wifi-only'),
                  icon: Icons.wifi_lock_rounded,
                  title: '仅在 Wi-Fi 下下载',
                  subtitle: '非 Wi-Fi 网络下自动暂停离线下载，支持在下载页单次放行流量',
                  value: widget.settings.downloadWifiOnly,
                  onChanged: (val) => unawaited(
                    widget.onSettingsUpdated(
                      widget.settings.copyWith(downloadWifiOnly: val),
                    ),
                  ),
                ),
                Divider(
                  height: 1,
                  thickness: 0.7,
                  indent: 14,
                  endIndent: 14,
                  color: colors.hairline,
                ),
                _PreferenceSwitchRow(
                  rowKey: const Key('profile-pref-auto-download-following'),
                  switchKey: const Key(
                    'profile-switch-auto-download-following',
                  ),
                  icon: Icons.downloading_rounded,
                  title: '追更发现新话自动下载',
                  subtitle: '追更检查发现新章节时自动加入离线下载队列',
                  value: widget.settings.autoDownloadFollowing,
                  onChanged: (val) => unawaited(
                    widget.onSettingsUpdated(
                      widget.settings.copyWith(autoDownloadFollowing: val),
                    ),
                  ),
                ),
                Divider(
                  height: 1,
                  thickness: 0.7,
                  indent: 14,
                  endIndent: 14,
                  color: colors.hairline,
                ),
                _PreferenceSwitchRow(
                  rowKey: const Key('profile-pref-smart-skip-unread'),
                  switchKey: const Key('profile-switch-smart-skip-unread'),
                  icon: Icons.filter_alt_outlined,
                  title: '智能追更：跳过尚有未读的作品',
                  subtitle: '常规追更优先检查已读完追平的藏书，手动强制刷新不受限制',
                  value: widget.settings.smartUpdateSkipUnread,
                  onChanged: (val) => unawaited(
                    widget.onSettingsUpdated(
                      widget.settings.copyWith(smartUpdateSkipUnread: val),
                    ),
                  ),
                ),
                Divider(
                  height: 1,
                  thickness: 0.7,
                  indent: 14,
                  endIndent: 14,
                  color: colors.hairline,
                ),
                _SmartCooldownSelectorRow(
                  colors: colors,
                  selectedHours: widget.settings.smartUpdateCooldownHours,
                  onChanged: (hours) => unawaited(
                    widget.onSettingsUpdated(
                      widget.settings.copyWith(smartUpdateCooldownHours: hours),
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 20),
          const JoveSectionHeader(
            title: '网络代理',
            subtitle: '直接作用于内置 HTTP/2 与 JMGo 抓取引擎',
          ),
          const SizedBox(height: 8),
          JoveSurfaceCard(
            padding: const EdgeInsets.all(14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                DecoratedBox(
                  decoration: BoxDecoration(
                    color: colors.surfaceContainerLow,
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: colors.hairline, width: 0.85),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.all(3),
                    child: Row(
                      children: [
                        for (final mode in const <(String, String)>[
                          ('none', '直连'),
                          ('http', 'HTTP'),
                          ('socks5', 'SOCKS5'),
                        ])
                          Expanded(
                            child: Semantics(
                              button: true,
                              selected: _proxyMode == mode.$1,
                              label: mode.$2,
                              child: GestureDetector(
                                behavior: HitTestBehavior.opaque,
                                onTap: () {
                                  if (_proxyMode == mode.$1) return;
                                  JoveHaptics.play(
                                    context,
                                    JoveHapticCue.selection,
                                  );
                                  setState(() => _proxyMode = mode.$1);
                                },
                                child: AnimatedContainer(
                                  duration: JoveMotion.duration(
                                    context,
                                    const Duration(milliseconds: 150),
                                  ),
                                  curve: Curves.easeOutCubic,
                                  constraints: const BoxConstraints(
                                    minHeight: 42,
                                  ),
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 6,
                                    vertical: 5,
                                  ),
                                  alignment: Alignment.center,
                                  decoration: BoxDecoration(
                                    color: _proxyMode == mode.$1
                                        ? colors.accentContainer
                                        : Colors.transparent,
                                    borderRadius: BorderRadius.circular(8),
                                    border: _proxyMode == mode.$1
                                        ? Border.all(
                                            color: colors.accent.withValues(
                                              alpha: 0.36,
                                            ),
                                            width: 0.8,
                                          )
                                        : null,
                                  ),
                                  child: ExcludeSemantics(
                                    child: FittedBox(
                                      fit: BoxFit.scaleDown,
                                      child: Text(
                                        mode.$2,
                                        maxLines: 1,
                                        style: TextStyle(
                                          fontSize: 12.5,
                                          fontWeight: _proxyMode == mode.$1
                                              ? FontWeight.w700
                                              : FontWeight.w500,
                                          color: _proxyMode == mode.$1
                                              ? colors.onAccentContainer
                                              : colors.muted,
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
                if (_proxyMode != 'none') ...[
                  const SizedBox(height: 12),
                  LayoutBuilder(
                    builder: (context, constraints) {
                      final scaled = MediaQuery.textScalerOf(context).scale(13);
                      final stackFields =
                          constraints.maxWidth < 290 || scaled > 18;
                      if (stackFields) {
                        return Column(
                          children: [
                            TextField(
                              controller: _proxyHostCtrl,
                              decoration: const InputDecoration(
                                labelText: '代理地址',
                                hintText: '127.0.0.1',
                                isDense: true,
                              ),
                            ),
                            const SizedBox(height: 10),
                            TextField(
                              controller: _proxyPortCtrl,
                              keyboardType: TextInputType.number,
                              decoration: const InputDecoration(
                                labelText: '端口',
                                hintText: '7890',
                                isDense: true,
                              ),
                            ),
                          ],
                        );
                      }
                      return Row(
                        children: [
                          Expanded(
                            flex: 3,
                            child: TextField(
                              controller: _proxyHostCtrl,
                              decoration: const InputDecoration(
                                labelText: '代理地址',
                                hintText: '127.0.0.1',
                                isDense: true,
                              ),
                            ),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            flex: 2,
                            child: TextField(
                              controller: _proxyPortCtrl,
                              keyboardType: TextInputType.number,
                              decoration: const InputDecoration(
                                labelText: '端口',
                                hintText: '7890',
                                isDense: true,
                              ),
                            ),
                          ),
                        ],
                      );
                    },
                  ),
                ],
                const SizedBox(height: 12),
                Wrap(
                  spacing: 10,
                  runSpacing: 8,
                  alignment: WrapAlignment.spaceBetween,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    if (_notice != null)
                      Text(
                        _notice!,
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: colors.ok,
                        ),
                      )
                    else
                      const SizedBox.shrink(),
                    FilledButton(
                      onPressed: () => unawaited(_saveProxy()),
                      style: FilledButton.styleFrom(
                        backgroundColor: colors.accent,
                        foregroundColor: colors.onAccent,
                      ),
                      child: const Text('保存设置'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _ThemeOptionSpec {
  const _ThemeOptionSpec({
    required this.mode,
    required this.label,
    required this.icon,
    required this.swatches,
  });

  final String mode;
  final String label;
  final IconData icon;
  final List<Color> swatches;
}

class _ThemePaletteSelector extends StatelessWidget {
  const _ThemePaletteSelector({
    required this.selectedMode,
    required this.colors,
    required this.onSelect,
  });

  static const List<_ThemeOptionSpec> _specs = <_ThemeOptionSpec>[
    _ThemeOptionSpec(
      mode: 'system',
      label: '跟随系统',
      icon: Icons.brightness_auto_outlined,
      swatches: <Color>[
        JovePalette.lightBackground,
        JovePalette.darkBackground,
        JovePalette.darkPrimary,
      ],
    ),
    _ThemeOptionSpec(
      mode: 'light',
      label: '暖棉纸',
      icon: Icons.light_mode_outlined,
      swatches: <Color>[
        JovePalette.lightBackground,
        JovePalette.lightContainerHigh,
        JovePalette.lightPrimary,
      ],
    ),
    _ThemeOptionSpec(
      mode: 'dark',
      label: '暗幕画廊',
      icon: Icons.dark_mode_outlined,
      swatches: <Color>[
        JovePalette.darkBackground,
        JovePalette.darkContainerHigh,
        JovePalette.darkPrimary,
      ],
    ),
    _ThemeOptionSpec(
      mode: 'amoled',
      label: '纯黑夜读',
      icon: Icons.brightness_2,
      swatches: <Color>[
        Colors.black,
        JovePalette.amoledContainerHighest,
        JovePalette.darkPrimary,
      ],
    ),
  ];

  final String selectedMode;
  final JoveColors colors;
  final ValueChanged<String> onSelect;

  @override
  Widget build(BuildContext context) {
    final scaled = MediaQuery.textScalerOf(context).scale(12);
    return LayoutBuilder(
      builder: (context, constraints) {
        final fourCols = constraints.maxWidth >= 320 && scaled <= 17.5;
        final tileWidth = fourCols
            ? (constraints.maxWidth - 24) / 4
            : (constraints.maxWidth - 8) / 2;

        return Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            for (final spec in _specs)
              SizedBox(
                width: tileWidth,
                child: _ThemePreviewCard(
                  spec: spec,
                  selected: selectedMode == spec.mode,
                  colors: colors,
                  onTap: () => onSelect(spec.mode),
                ),
              ),
          ],
        );
      },
    );
  }
}

class _ThemePreviewCard extends StatelessWidget {
  const _ThemePreviewCard({
    required this.spec,
    required this.selected,
    required this.colors,
    required this.onTap,
  });

  final _ThemeOptionSpec spec;
  final bool selected;
  final JoveColors colors;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final bg = selected
        ? colors.accentContainer.withValues(alpha: colors.isDark ? 0.55 : 0.72)
        : (colors.isAmoled ? colors.surfaceContainerLow : colors.surface);
    final border = selected
        ? colors.accent.withValues(alpha: colors.isDark ? 0.72 : 0.55)
        : colors.hairline;
    final fg = selected ? colors.onAccentContainer : colors.ink;
    final iconColor = selected ? colors.accent : colors.muted;

    return Semantics(
      button: true,
      selected: selected,
      label: '${spec.label}主题',
      child: JoveSpringTap(
        key: Key('profile-theme-${spec.mode}'),
        onTap: onTap,
        pressedScale: 0.96,
        haptic: JoveHapticCue.selection,
        child: AnimatedContainer(
          duration: JoveMotion.duration(
            context,
            const Duration(milliseconds: 160),
          ),
          curve: Curves.easeOutCubic,
          constraints: const BoxConstraints(minHeight: 62),
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
          decoration: BoxDecoration(
            color: bg,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: border, width: selected ? 1.2 : 0.85),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(spec.icon, size: 15.5, color: iconColor),
                  const SizedBox(width: 6),
                  _PaletteSwatchDots(
                    swatches: spec.swatches,
                    rimColor: colors.ink.withValues(
                      alpha: colors.isDark ? 0.24 : 0.18,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(
                  spec.label,
                  maxLines: 1,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: selected ? FontWeight.w700 : FontWeight.w600,
                    color: selected ? fg : colors.muted,
                    height: 1.15,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _PaletteSwatchDots extends StatelessWidget {
  const _PaletteSwatchDots({required this.swatches, required this.rimColor});

  final List<Color> swatches;
  final Color rimColor;

  @override
  Widget build(BuildContext context) {
    final width = swatches.isEmpty ? 0.0 : 10.0 + (swatches.length - 1) * 6.5;
    return SizedBox(
      width: width,
      height: 10,
      child: Stack(
        children: [
          for (var i = 0; i < swatches.length; i++)
            Positioned(
              left: i * 6.5,
              child: Container(
                width: 10,
                height: 10,
                decoration: BoxDecoration(
                  color: swatches[i],
                  shape: BoxShape.circle,
                  border: Border.all(color: rimColor, width: 0.8),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _ToolEntry {
  const _ToolEntry({
    required this.id,
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.onTap,
    this.highlighted = false,
  });

  final String id;
  final IconData icon;
  final String title;
  final String subtitle;
  final VoidCallback onTap;
  final bool highlighted;
}

class _LibraryToolsCard extends StatelessWidget {
  const _LibraryToolsCard({required this.tools, required this.colors});

  final List<_ToolEntry> tools;
  final JoveColors colors;

  @override
  Widget build(BuildContext context) {
    final scaled = MediaQuery.textScalerOf(context).scale(14);
    return JoveSurfaceCard(
      padding: EdgeInsets.zero,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final twoCols =
              tools.length >= 2 && constraints.maxWidth >= 560 && scaled <= 17;
          if (!twoCols) {
            return Column(
              children: [
                for (var i = 0; i < tools.length; i++) ...[
                  if (i > 0)
                    Divider(
                      height: 1,
                      thickness: 0.7,
                      indent: 58,
                      endIndent: 14,
                      color: colors.hairline,
                    ),
                  _ToolTile(entry: tools[i], colors: colors),
                ],
              ],
            );
          }

          final rows = (tools.length + 1) ~/ 2;
          return Column(
            children: [
              for (var r = 0; r < rows; r++) ...[
                if (r > 0)
                  Divider(
                    height: 1,
                    thickness: 0.7,
                    indent: 14,
                    endIndent: 14,
                    color: colors.hairline,
                  ),
                IntrinsicHeight(
                  child: Row(
                    children: [
                      Expanded(
                        child: _ToolTile(entry: tools[r * 2], colors: colors),
                      ),
                      VerticalDivider(
                        width: 1,
                        thickness: 0.7,
                        indent: 10,
                        endIndent: 10,
                        color: colors.hairline,
                      ),
                      Expanded(
                        child: r * 2 + 1 < tools.length
                            ? _ToolTile(entry: tools[r * 2 + 1], colors: colors)
                            : const SizedBox.shrink(),
                      ),
                    ],
                  ),
                ),
              ],
            ],
          );
        },
      ),
    );
  }
}

class _ToolTile extends StatelessWidget {
  const _ToolTile({required this.entry, required this.colors});

  final _ToolEntry entry;
  final JoveColors colors;

  @override
  Widget build(BuildContext context) {
    return Material(
      type: MaterialType.transparency,
      child: InkWell(
        key: Key('profile-open-${entry.id}'),
        borderRadius: BorderRadius.circular(14),
        onTap: () {
          JoveHaptics.play(context, JoveHapticCue.selection);
          entry.onTap();
        },
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 56),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            child: Row(
              children: [
                Container(
                  width: 34,
                  height: 34,
                  decoration: BoxDecoration(
                    color: entry.highlighted
                        ? colors.accentContainer
                        : colors.surfaceContainerLow,
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(
                      color: entry.highlighted
                          ? colors.accent.withValues(alpha: 0.4)
                          : colors.hairline,
                      width: 0.8,
                    ),
                  ),
                  child: Icon(
                    entry.icon,
                    size: 18,
                    color: entry.highlighted
                        ? colors.onAccentContainer
                        : colors.accent,
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        entry.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w700,
                          color: colors.ink,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        entry.subtitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11.5,
                          color: colors.muted,
                          height: 1.25,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 6),
                Icon(
                  Icons.chevron_right_rounded,
                  color: colors.subtle,
                  size: 20,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _PreferenceSwitchRow extends StatelessWidget {
  const _PreferenceSwitchRow({
    required this.rowKey,
    required this.switchKey,
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.value,
    required this.onChanged,
  });

  final Key rowKey;
  final Key switchKey;
  final IconData icon;
  final String title;
  final String subtitle;
  final bool value;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    final colors = JoveColors.of(context);
    return Material(
      type: MaterialType.transparency,
      child: InkWell(
        key: rowKey,
        borderRadius: BorderRadius.circular(14),
        onTap: () {
          JoveHaptics.play(context, JoveHapticCue.selection);
          onChanged(!value);
        },
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 56),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            child: Row(
              children: [
                Icon(icon, size: 19, color: colors.accent),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        title,
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                          color: colors.ink,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        subtitle,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11.5,
                          color: colors.muted,
                          height: 1.32,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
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
}

class _SmartCooldownSelectorRow extends StatelessWidget {
  const _SmartCooldownSelectorRow({
    required this.colors,
    required this.selectedHours,
    required this.onChanged,
  });

  static const List<(int, String)> _options = <(int, String)>[
    (0, '关闭'),
    (6, '6 小时'),
    (12, '12 小时'),
    (24, '24 小时'),
  ];

  final JoveColors colors;
  final int selectedHours;
  final ValueChanged<int> onChanged;

  @override
  Widget build(BuildContext context) {
    final scaled = MediaQuery.textScalerOf(context).scale(12.5);
    return Padding(
      key: const Key('profile-smart-cooldown-selector'),
      padding: const EdgeInsets.fromLTRB(14, 11, 14, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.schedule_rounded, size: 19, color: colors.accent),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '智能追更冷却间隔',
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                        color: colors.ink,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '跳过冷却期内刚检查过的作品，降低多源并发频控风险',
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11.5,
                        color: colors.muted,
                        height: 1.32,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          LayoutBuilder(
            builder: (context, constraints) {
              final fourCols = constraints.maxWidth >= 310 && scaled <= 16.5;
              final itemWidth = fourCols
                  ? (constraints.maxWidth - 24) / 4
                  : (constraints.maxWidth - 8) / 2;

              return Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (final opt in _options)
                    SizedBox(
                      width: itemWidth,
                      child: _CooldownPill(
                        pillKey: Key('profile-cooldown-${opt.$1}'),
                        label: opt.$2,
                        selected: selectedHours == opt.$1,
                        colors: colors,
                        onTap: () {
                          if (selectedHours == opt.$1) return;
                          JoveHaptics.play(context, JoveHapticCue.selection);
                          onChanged(opt.$1);
                        },
                      ),
                    ),
                ],
              );
            },
          ),
        ],
      ),
    );
  }
}

class _CooldownPill extends StatelessWidget {
  const _CooldownPill({
    required this.pillKey,
    required this.label,
    required this.selected,
    required this.colors,
    required this.onTap,
  });

  final Key pillKey;
  final String label;
  final bool selected;
  final JoveColors colors;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final bg = selected ? colors.accentContainer : colors.surfaceContainerLow;
    final fg = selected ? colors.onAccentContainer : colors.ink;
    final border = selected
        ? colors.accent.withValues(alpha: colors.isDark ? 0.52 : 0.38)
        : colors.hairline;

    return Semantics(
      button: true,
      selected: selected,
      label: label,
      child: Material(
        color: bg,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(10),
          side: BorderSide(color: border, width: selected ? 1.1 : 0.85),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          key: pillKey,
          onTap: onTap,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minWidth: 56, minHeight: 44),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
              child: Center(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: selected ? FontWeight.w700 : FontWeight.w600,
                    color: fg,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _SourceRow extends StatelessWidget {
  const _SourceRow({
    required this.source,
    required this.probe,
    required this.probing,
    required this.onToggle,
    required this.onProbe,
  });

  final SourceDescriptor source;
  final SourceProbeResult? probe;
  final bool probing;
  final ValueChanged<bool> onToggle;
  final VoidCallback onProbe;

  @override
  Widget build(BuildContext context) {
    final colors = JoveColors.of(context);
    final hasProbe = !probing && probe != null;
    final isOk = hasProbe && probe!.ok;
    final isSlow = isOk && probe!.latencyMs > 380;

    final Color dotColor;
    final Color? badgeBg;
    final Color textColor;
    final String statusText;

    if (probing) {
      dotColor = colors.accent;
      badgeBg = colors.accentContainer.withValues(alpha: 0.65);
      textColor = colors.onAccentContainer;
      statusText = '测速中…';
    } else if (hasProbe) {
      if (isOk) {
        dotColor = isSlow ? colors.warning : colors.ok;
        badgeBg = isSlow
            ? colors.warning.withValues(alpha: 0.14)
            : colors.okContainer;
        textColor = isSlow ? colors.warning : colors.ok;
        statusText = '连通正常 · ${probe!.latencyMs} ms';
      } else {
        dotColor = colors.danger;
        badgeBg = colors.danger.withValues(alpha: 0.12);
        textColor = colors.danger;
        statusText = probe!.error.isNotEmpty ? probe!.error : '连通失败';
      }
    } else {
      dotColor = source.enabled
          ? colors.ok.withValues(alpha: 0.72)
          : colors.subtle;
      badgeBg = null;
      textColor = colors.subtle;
      statusText = source.baseUrl;
    }

    final statusLine = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 6,
          height: 6,
          decoration: BoxDecoration(color: dotColor, shape: BoxShape.circle),
        ),
        const SizedBox(width: 5),
        Flexible(
          child: Text(
            statusText,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 11,
              fontWeight: badgeBg != null ? FontWeight.w700 : FontWeight.w500,
              color: textColor,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        ),
      ],
    );

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  source.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w600,
                    color: source.enabled ? colors.ink : colors.muted,
                  ),
                ),
                const SizedBox(height: 3),
                if (badgeBg != null)
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 7,
                      vertical: 2,
                    ),
                    decoration: ShapeDecoration(
                      color: badgeBg,
                      shape: const StadiumBorder(),
                    ),
                    child: statusLine,
                  )
                else
                  statusLine,
              ],
            ),
          ),
          TextButton(
            key: Key('source-probe-${source.id}'),
            onPressed: probing || !source.enabled ? null : onProbe,
            style: TextButton.styleFrom(
              visualDensity: VisualDensity.compact,
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            ),
            child: const Text('测速'),
          ),
          Switch(
            key: Key('source-switch-${source.id}'),
            value: source.enabled,
            onChanged: onToggle,
          ),
        ],
      ),
    );
  }
}

class _BackupActionCard extends StatelessWidget {
  const _BackupActionCard({
    required this.colors,
    required this.busy,
    required this.notice,
    required this.failed,
    required this.onExport,
    required this.onImport,
  });

  final JoveColors colors;
  final bool busy;
  final String? notice;
  final bool failed;
  final VoidCallback onExport;
  final VoidCallback onImport;

  @override
  Widget build(BuildContext context) {
    final scaled = MediaQuery.textScalerOf(context).scale(13);
    return JoveSurfaceCard(
      padding: const EdgeInsets.all(12),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final sideBySide = constraints.maxWidth >= 260 && scaled <= 17.5;
          final exportBtn = FilledButton.tonalIcon(
            key: const Key('profile-backup-export'),
            onPressed: busy ? null : onExport,
            icon: const Icon(Icons.upload_file_rounded, size: 17),
            label: const Text('导出备份'),
            style: FilledButton.styleFrom(
              backgroundColor: colors.accentContainer,
              foregroundColor: colors.onAccentContainer,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(10),
              ),
              textStyle: const TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w700,
              ),
            ),
          );
          final importBtn = OutlinedButton.icon(
            key: const Key('profile-backup-import'),
            onPressed: busy ? null : onImport,
            icon: const Icon(Icons.restore_page_outlined, size: 17),
            label: const Text('恢复备份'),
            style: OutlinedButton.styleFrom(
              foregroundColor: colors.ink,
              side: BorderSide(color: colors.hairline, width: 0.9),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(10),
              ),
              textStyle: const TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w700,
              ),
            ),
          );

          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (sideBySide)
                Row(
                  children: [
                    Expanded(child: exportBtn),
                    const SizedBox(width: 10),
                    Expanded(child: importBtn),
                  ],
                )
              else ...[
                exportBtn,
                const SizedBox(height: 8),
                importBtn,
              ],
              if (notice != null) ...[
                const SizedBox(height: 8),
                Text(
                  notice!,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: failed ? colors.danger : colors.ok,
                  ),
                ),
              ],
            ],
          );
        },
      ),
    );
  }
}
