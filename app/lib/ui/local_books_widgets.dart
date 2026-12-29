import 'package:material_ui/material_ui.dart';

import '../core/core_api.dart';
import '../core/theme.dart';

typedef TransferData = Map<String, Object?>;

extension TransferFields on TransferData {
  String label(String field, [String fallback = '']) {
    final value = (this[field] as String?)?.trim() ?? '';
    return value.isEmpty ? fallback : value;
  }

  // 空章键代表导出整本，缺键绝不能被当成合法的单章选择。
  String identifier(String field) {
    final value = this[field];
    if (value is! String || value.trim().isEmpty) throw const FormatException();
    return value;
  }

  int count(String field) {
    final value = this[field];
    if (value is! int || value < 0) throw const FormatException();
    return value;
  }

  List<TransferData> records([String field = 'items']) =>
      (this[field] as List? ?? const []).cast<TransferData>().toList();
}

String transferSource(String id) => id == 'local' ? '本地漫画' : id;

/// 释放失败不改变已经完成的导入或另存结果。
Future<void> discardTransferFile(
  TransferApi transfer,
  String fileId,
  VoidCallback onFailure,
) async {
  try {
    await transfer.discard(fileId);
  } catch (_) {
    onFailure();
  }
}

class TransferNotice extends StatelessWidget {
  const TransferNotice(
    this.message, {
    super.key,
    this.error = false,
    this.success = false,
    this.busy = false,
    this.onOpen,
  });

  final String message;
  final bool error;
  final bool success;
  final bool busy;
  final VoidCallback? onOpen;

  @override
  Widget build(BuildContext context) {
    final colors = JoveColors.of(context);
    final (Color bg, Color border, Color iconColor, IconData icon) = error
        ? (
            colors.danger.withValues(alpha: colors.isDark ? 0.12 : 0.08),
            colors.danger.withValues(alpha: colors.isDark ? 0.42 : 0.30),
            colors.danger,
            Icons.error_outline_rounded,
          )
        : success
        ? (
            colors.okContainer.withValues(alpha: colors.isDark ? 0.72 : 0.85),
            colors.ok.withValues(alpha: colors.isDark ? 0.45 : 0.30),
            colors.ok,
            Icons.check_circle_outline_rounded,
          )
        : (
            colors.accentContainer.withValues(
              alpha: colors.isDark ? 0.52 : 0.72,
            ),
            colors.accent.withValues(alpha: colors.isDark ? 0.42 : 0.28),
            colors.accent,
            busy ? Icons.hourglass_top_rounded : Icons.info_outline_rounded,
          );

    return Semantics(
      liveRegion: true,
      child: Padding(
        padding: const EdgeInsets.only(top: 12),
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: bg,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: border, width: 0.9),
          ),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 11),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.only(top: 1),
                  child: Icon(icon, color: iconColor, size: 19),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        message,
                        style: TextStyle(
                          fontSize: 13,
                          height: 1.4,
                          fontWeight: FontWeight.w500,
                          color: colors.ink,
                          fontFeatures: const <FontFeature>[
                            FontFeature.tabularFigures(),
                          ],
                        ),
                      ),
                      if (onOpen != null) ...[
                        const SizedBox(height: 6),
                        TextButton.icon(
                          onPressed: onOpen,
                          style: TextButton.styleFrom(
                            foregroundColor: colors.accent,
                            backgroundColor: colors.surface.withValues(
                              alpha: colors.isDark ? 0.55 : 0.78,
                            ),
                            side: BorderSide(
                              color: colors.accent.withValues(
                                alpha: colors.isDark ? 0.42 : 0.28,
                              ),
                              width: 0.85,
                            ),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 12,
                              vertical: 6,
                            ),
                            minimumSize: const Size(44, 34),
                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                            shape: const StadiumBorder(),
                          ),
                          icon: const Icon(
                            Icons.auto_stories_outlined,
                            size: 15,
                          ),
                          label: const Text('打开作品'),
                        ),
                      ],
                    ],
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

enum TransferBadgeTone { neutral, amber, emerald, warning }

/// 紧凑语义色微胶囊徽章（统一启用等宽数字与单行省略保护）。
class TransferMetaBadge extends StatelessWidget {
  const TransferMetaBadge({
    super.key,
    required this.label,
    this.icon,
    this.tone = TransferBadgeTone.neutral,
  });

  final String label;
  final IconData? icon;
  final TransferBadgeTone tone;

  @override
  Widget build(BuildContext context) {
    final colors = JoveColors.of(context);
    final (Color bg, Color border, Color fg) = switch (tone) {
      TransferBadgeTone.amber => (
        colors.accentContainer.withValues(alpha: colors.isDark ? 0.62 : 0.78),
        colors.accent.withValues(alpha: colors.isDark ? 0.42 : 0.28),
        colors.onAccentContainer,
      ),
      TransferBadgeTone.emerald => (
        colors.okContainer.withValues(alpha: colors.isDark ? 0.70 : 0.85),
        colors.ok.withValues(alpha: colors.isDark ? 0.42 : 0.28),
        colors.ok,
      ),
      TransferBadgeTone.warning => (
        colors.warning.withValues(alpha: colors.isDark ? 0.14 : 0.11),
        colors.warning.withValues(alpha: colors.isDark ? 0.42 : 0.30),
        colors.warning,
      ),
      TransferBadgeTone.neutral => (
        colors.surfaceContainerLow,
        colors.hairline,
        colors.muted,
      ),
    };

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: ShapeDecoration(
        color: bg,
        shape: StadiumBorder(side: BorderSide(color: border, width: 0.8)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (icon != null) ...[
            Icon(icon, size: 12, color: fg),
            const SizedBox(width: 4),
          ],
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 11.5,
                height: 1.2,
                fontWeight: FontWeight.w600,
                color: fg,
                fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 作品和章节都可能很多，列表按需构建，键盘弹起时标题和搜索框也能滚走。
Future<T?> pickTransferItem<T extends Object>(
  BuildContext context, {
  required String title,
  required String description,
  required List<T> items,
  required String Function(T) label,
  String Function(T)? subtitle,
  Widget Function(BuildContext)? firstAction,
}) {
  var query = '';
  final sheetColors = JoveColors.of(context);
  return showModalBottomSheet<T>(
    context: context,
    useSafeArea: true,
    isScrollControlled: true,
    showDragHandle: true,
    backgroundColor: sheetColors.isAmoled
        ? sheetColors.surfaceContainerHigh
        : sheetColors.surface,
    builder: (context) => SafeArea(
      top: false,
      child: Padding(
        padding: EdgeInsets.only(
          bottom: MediaQuery.viewInsetsOf(context).bottom,
        ),
        child: FractionallySizedBox(
          heightFactor: 0.82,
          child: StatefulBuilder(
            builder: (context, setState) {
              final colors = JoveColors.of(context);
              final results = query.isEmpty
                  ? items
                  : items.where((item) {
                      final text =
                          '${label(item)} ${subtitle?.call(item) ?? ''}';
                      return text.toLowerCase().contains(query);
                    }).toList();
              return ListView.builder(
                keyboardDismissBehavior:
                    ScrollViewKeyboardDismissBehavior.onDrag,
                padding: const EdgeInsets.only(bottom: 20),
                itemCount: 1 + results.length,
                itemBuilder: (context, index) {
                  if (index == 0) {
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Padding(
                          padding: const EdgeInsets.fromLTRB(18, 0, 18, 12),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                title,
                                style: TextStyle(
                                  fontSize: 18,
                                  fontWeight: FontWeight.w700,
                                  letterSpacing: -0.3,
                                  color: colors.ink,
                                ),
                              ),
                              const SizedBox(height: 6),
                              Text(
                                description,
                                style: TextStyle(
                                  fontSize: 13,
                                  height: 1.4,
                                  color: colors.muted,
                                  fontFeatures: const <FontFeature>[
                                    FontFeature.tabularFigures(),
                                  ],
                                ),
                              ),
                              if (items.length > 10) ...[
                                const SizedBox(height: 12),
                                TextField(
                                  decoration: InputDecoration(
                                    labelText: '筛选列表',
                                    prefixIcon: Icon(
                                      Icons.search_rounded,
                                      color: colors.muted,
                                      size: 20,
                                    ),
                                  ),
                                  onChanged: (value) => setState(() {
                                    query = value.trim().toLowerCase();
                                  }),
                                ),
                              ],
                              if (results.isEmpty)
                                Padding(
                                  padding: const EdgeInsets.only(top: 16),
                                  child: Text(
                                    '没有匹配项，请换个关键词',
                                    style: TextStyle(
                                      fontSize: 13,
                                      color: colors.muted,
                                    ),
                                  ),
                                ),
                            ],
                          ),
                        ),
                        if (firstAction != null && query.isEmpty)
                          Padding(
                            padding: const EdgeInsets.fromLTRB(18, 0, 18, 10),
                            child: firstAction(context),
                          ),
                      ],
                    );
                  }
                  final item = results[index - 1];
                  final sub = subtitle?.call(item);
                  return Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 18),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Divider(
                          color: colors.hairline,
                          height: 1,
                          thickness: 0.8,
                        ),
                        InkWell(
                          borderRadius: BorderRadius.circular(8),
                          onTap: () {
                            if (ModalRoute.of(context)?.isCurrent == true) {
                              Navigator.pop(context, item);
                            }
                          },
                          child: ConstrainedBox(
                            constraints: const BoxConstraints(minHeight: 48),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 4,
                                vertical: 11,
                              ),
                              child: Row(
                                children: [
                                  Container(
                                    width: 5,
                                    height: 5,
                                    decoration: BoxDecoration(
                                      color: colors.accent.withValues(
                                        alpha: 0.65,
                                      ),
                                      shape: BoxShape.circle,
                                    ),
                                  ),
                                  const SizedBox(width: 10),
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Text(
                                          label(item),
                                          style: TextStyle(
                                            fontSize: 14,
                                            fontWeight: FontWeight.w600,
                                            color: colors.ink,
                                            fontFeatures: const <FontFeature>[
                                              FontFeature.tabularFigures(),
                                            ],
                                          ),
                                        ),
                                        if (sub != null && sub.isNotEmpty) ...[
                                          const SizedBox(height: 3),
                                          Text(
                                            sub,
                                            style: TextStyle(
                                              fontSize: 12,
                                              color: colors.muted,
                                              fontFeatures: const <FontFeature>[
                                                FontFeature.tabularFigures(),
                                              ],
                                            ),
                                          ),
                                        ],
                                      ],
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  Icon(
                                    Icons.chevron_right_rounded,
                                    size: 19,
                                    color: colors.subtle,
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                        if (index == results.length)
                          Divider(
                            color: colors.hairline,
                            height: 1,
                            thickness: 0.8,
                          ),
                      ],
                    ),
                  );
                },
              );
            },
          ),
        ),
      ),
    ),
  );
}
