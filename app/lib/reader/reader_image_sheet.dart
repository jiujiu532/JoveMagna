import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui';

import 'package:material_ui/material_ui.dart';

import '../core/haptics.dart';
import '../core/models.dart';
import '../core/theme.dart';

/// 长按单图精准命中的原话与原图上下文。
@immutable
class ReaderImageTarget {
  const ReaderImageTarget({
    required this.chapter,
    required this.page,
    required this.relativeOffset,
  });

  final ChapterManifest chapter;
  final PageEntry page;
  final double relativeOffset;

  int get indexInChapter => page.index;
  int get totalInChapter => math.max(1, chapter.pages.length);
}

/// 根据图片头部魔数识别真实文件扩展名与 MIME 类型（零外部依赖）。
({String ext, String mimeType}) detectReaderImageFormat(Uint8List bytes) {
  if (bytes.length >= 8 &&
      bytes[0] == 0x89 &&
      bytes[1] == 0x50 &&
      bytes[2] == 0x4E &&
      bytes[3] == 0x47 &&
      bytes[4] == 0x0D &&
      bytes[5] == 0x0A &&
      bytes[6] == 0x1A &&
      bytes[7] == 0x0A) {
    return (ext: 'png', mimeType: 'image/png');
  }
  if (bytes.length >= 3 &&
      bytes[0] == 0xFF &&
      bytes[1] == 0xD8 &&
      bytes[2] == 0xFF) {
    return (ext: 'jpg', mimeType: 'image/jpeg');
  }
  if (bytes.length >= 12 &&
      bytes[0] == 0x52 &&
      bytes[1] == 0x49 &&
      bytes[2] == 0x46 &&
      bytes[3] == 0x46 &&
      bytes[8] == 0x57 &&
      bytes[9] == 0x45 &&
      bytes[10] == 0x42 &&
      bytes[11] == 0x50) {
    return (ext: 'webp', mimeType: 'image/webp');
  }
  if (bytes.length >= 6 &&
      bytes[0] == 0x47 &&
      bytes[1] == 0x49 &&
      bytes[2] == 0x46 &&
      bytes[3] == 0x38) {
    return (ext: 'gif', mimeType: 'image/gif');
  }
  return (ext: 'png', mimeType: 'image/png');
}

/// 生成跨平台文件系统安全的单图导出文件名。
String buildSafeReaderImageFileName({
  required String bookTitle,
  required String chapterTitle,
  required int pageNumber,
  required String ext,
}) {
  String sanitize(String input, String fallback) {
    final cleaned = input
        .replaceAll(RegExp(r'[\\/:*?"<>|\r\n\t]+'), '_')
        .trim();
    if (cleaned.isEmpty) return fallback;
    return cleaned.length > 32 ? cleaned.substring(0, 32) : cleaned;
  }

  final safeBook = sanitize(bookTitle, 'JoveComic');
  final safeChapter = sanitize(chapterTitle, 'chapter');
  final paddedPage = pageNumber.toString().padLeft(3, '0');
  return '${safeBook}_${safeChapter}_P$paddedPage.$ext';
}

/// 长按单图底部液态玻璃操作菜单：
/// - 展示所属章节标题、`第 X / N 页` 与已缓存原图缩略预览；
/// - 未完成或失败时提供「重新加载此图」；
/// - 已加载完成时提供：收藏此页 / 保存原图 / 分享图片 / 设为本书封面。
class ReaderImageActionSheet extends StatelessWidget {
  const ReaderImageActionSheet({
    super.key,
    required this.target,
    required this.imageBytes,
    required this.isFailed,
    required this.busy,
    required this.onClose,
    required this.onReload,
    required this.onSave,
    required this.onShare,
    this.onFavorite,
    this.onSetCover,
  });

  final ReaderImageTarget target;
  final Uint8List? imageBytes;
  final bool isFailed;
  final bool busy;
  final VoidCallback onClose;
  final VoidCallback onReload;
  final VoidCallback onSave;
  final VoidCallback onShare;
  final VoidCallback? onFavorite;
  final VoidCallback? onSetCover;

  @override
  Widget build(BuildContext context) {
    final colors = JoveColors.of(context);
    final highContrast = MediaQuery.highContrastOf(context);
    final bottomInset = MediaQuery.paddingOf(context).bottom;
    final bytes = imageBytes;
    final hasBytes = bytes != null && bytes.isNotEmpty;
    final pageLabel =
        '第 ${target.indexInChapter + 1} / ${target.totalInChapter} 页';
    final sizeHint = hasBytes
        ? ' · ${math.max(1, (bytes.length / 1024).round())} KB'
        : '';
    final sheetFill = highContrast
        ? (colors.isAmoled ? colors.surfaceContainerHigh : colors.surface)
        : (colors.isAmoled
              ? colors.surfaceContainerHigh.withValues(alpha: 0.96)
              : colors.surface.withValues(alpha: colors.isDark ? 0.94 : 0.97));

    return LayoutBuilder(
      builder: (context, constraints) {
        final maxSheetHeight = math.max(
          200.0,
          math.min(constraints.maxHeight * 0.84, 436.0),
        );
        final sheetBody = Container(
          key: const Key('reader-image-action-sheet'),
          width: double.infinity,
          decoration: BoxDecoration(
            color: sheetFill,
            borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
            border: Border(
              top: BorderSide(color: colors.hairline, width: 0.85),
            ),
          ),
          child: Material(
            type: MaterialType.transparency,
            child: SingleChildScrollView(
              padding: EdgeInsets.fromLTRB(16, 10, 16, bottomInset + 16),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Center(
                    child: Container(
                      width: 36,
                      height: 4,
                      decoration: BoxDecoration(
                        color: colors.subtle.withValues(alpha: 0.42),
                        borderRadius: BorderRadius.circular(2),
                      ),
                    ),
                  ),
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      _buildThumbnail(colors, bytes, hasBytes),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              target.chapter.chapterTitle.isNotEmpty
                                  ? target.chapter.chapterTitle
                                  : '当前章节',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 15,
                                fontWeight: FontWeight.w700,
                                letterSpacing: -0.2,
                                color: colors.ink,
                              ),
                            ),
                            const SizedBox(height: 5),
                            Row(
                              children: [
                                Flexible(
                                  child: Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 8,
                                      vertical: 2.5,
                                    ),
                                    decoration: ShapeDecoration(
                                      color: colors.accentContainer.withValues(
                                        alpha: colors.isDark ? 0.65 : 0.78,
                                      ),
                                      shape: StadiumBorder(
                                        side: BorderSide(
                                          color: colors.accent.withValues(
                                            alpha: colors.isDark ? 0.36 : 0.24,
                                          ),
                                          width: 0.75,
                                        ),
                                      ),
                                    ),
                                    child: Text(
                                      '$pageLabel$sizeHint',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 11.5,
                                        fontWeight: FontWeight.w600,
                                        color: colors.onAccentContainer,
                                        fontFeatures: const <FontFeature>[
                                          FontFeature.tabularFigures(),
                                        ],
                                      ),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                      Semantics(
                        label: '关闭单图菜单',
                        child: IconButton(
                          key: const Key('reader-image-sheet-close'),
                          onPressed: busy ? null : onClose,
                          icon: Icon(
                            Icons.close_rounded,
                            size: 21,
                            color: colors.muted,
                          ),
                          tooltip: '关闭',
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  Divider(height: 1, thickness: 0.7, color: colors.hairline),
                  const SizedBox(height: 8),
                  if (!hasBytes) ...[
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 6),
                      child: Text(
                        isFailed
                            ? '该页图片加载失败，重新加载后可收藏、保存或分享。'
                            : '该页图片尚未完成加载，可点击重新加载。',
                        style: TextStyle(fontSize: 12.5, color: colors.muted),
                      ),
                    ),
                    const SizedBox(height: 6),
                    FilledButton.icon(
                      key: const Key('reader-img-action-reload'),
                      onPressed: busy ? null : onReload,
                      style: FilledButton.styleFrom(
                        backgroundColor: colors.accent,
                        foregroundColor: colors.onAccent,
                        shape: const StadiumBorder(),
                      ),
                      icon: const Icon(Icons.refresh_rounded, size: 18),
                      label: const Text('重新加载此图'),
                    ),
                  ] else ...[
                    _ImageSheetActionTile(
                      tileKey: const Key('reader-img-action-favorite'),
                      icon: Icons.bookmark_add_outlined,
                      title: '收藏此页',
                      subtitle: onFavorite == null
                          ? '当前核心不支持图片收藏夹'
                          : '保存原图与当前阅读落点至收藏夹',
                      enabled: !busy && onFavorite != null,
                      onTap: onFavorite,
                    ),
                    _ImageSheetActionTile(
                      tileKey: const Key('reader-img-action-save'),
                      icon: Icons.download_rounded,
                      title: '保存原图',
                      subtitle: '导出无损原始图片至系统存储',
                      enabled: !busy,
                      onTap: onSave,
                    ),
                    _ImageSheetActionTile(
                      tileKey: const Key('reader-img-action-share'),
                      icon: Icons.share_outlined,
                      title: '分享图片',
                      subtitle: '通过系统分享面板发送单张原图',
                      enabled: !busy,
                      onTap: onShare,
                    ),
                    _ImageSheetActionTile(
                      tileKey: const Key('reader-img-action-cover'),
                      icon: Icons.photo_album_outlined,
                      title: '设为本书封面',
                      subtitle: onSetCover == null
                          ? '当前核心不支持自定义封面'
                          : '使用当前画面替换本书本地封面',
                      enabled: !busy && onSetCover != null,
                      onTap: onSetCover,
                    ),
                  ],
                ],
              ),
            ),
          ),
        );
        return Stack(
          fit: StackFit.expand,
          children: [
            GestureDetector(
              key: const Key('reader-image-sheet-scrim'),
              behavior: HitTestBehavior.opaque,
              onTap: busy ? null : onClose,
              child: ColoredBox(color: Colors.black.withValues(alpha: 0.48)),
            ),
            Align(
              alignment: Alignment.bottomCenter,
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  maxWidth: 500,
                  maxHeight: maxSheetHeight,
                ),
                child: ClipRRect(
                  borderRadius: const BorderRadius.vertical(
                    top: Radius.circular(24),
                  ),
                  child: highContrast
                      ? sheetBody
                      : BackdropFilter(
                          filter: ImageFilter.blur(sigmaX: 18, sigmaY: 18),
                          child: sheetBody,
                        ),
                ),
              ),
            ),
          ],
        );
      },
    );
  }

  Widget _buildThumbnail(JoveColors colors, Uint8List? bytes, bool hasBytes) {
    return Container(
      width: 52,
      height: 74,
      decoration: BoxDecoration(
        color: colors.surfaceContainerLow,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: colors.hairline, width: 0.85),
      ),
      clipBehavior: Clip.antiAlias,
      child: hasBytes
          ? Image.memory(
              bytes!,
              fit: BoxFit.cover,
              gaplessPlayback: true,
              filterQuality: FilterQuality.low,
              errorBuilder: (_, _, _) => Icon(
                Icons.broken_image_outlined,
                size: 22,
                color: colors.subtle,
              ),
            )
          : Icon(
              isFailed
                  ? Icons.broken_image_outlined
                  : Icons.hourglass_top_rounded,
              size: 22,
              color: colors.subtle,
            ),
    );
  }
}

class _ImageSheetActionTile extends StatelessWidget {
  const _ImageSheetActionTile({
    required this.tileKey,
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.enabled,
    required this.onTap,
  });

  final Key tileKey;
  final IconData icon;
  final String title;
  final String subtitle;
  final bool enabled;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final colors = JoveColors.of(context);
    final fg = enabled ? colors.ink : colors.subtle;
    final subFg = enabled ? colors.muted : colors.subtle;

    return Semantics(
      button: true,
      enabled: enabled,
      label: title,
      child: InkWell(
        key: tileKey,
        borderRadius: BorderRadius.circular(12),
        onTap: !enabled || onTap == null
            ? null
            : () {
                JoveHaptics.play(context, JoveHapticCue.selection);
                onTap!();
              },
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 52),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
            child: Row(
              children: [
                Container(
                  width: 38,
                  height: 38,
                  decoration: BoxDecoration(
                    color: enabled
                        ? colors.accentContainer.withValues(
                            alpha: colors.isDark ? 0.68 : 0.80,
                          )
                        : colors.surfaceContainerLow,
                    borderRadius: BorderRadius.circular(11),
                    border: Border.all(
                      color: enabled
                          ? colors.accent.withValues(
                              alpha: colors.isDark ? 0.34 : 0.22,
                            )
                          : colors.hairline,
                      width: 0.8,
                    ),
                  ),
                  child: Icon(
                    icon,
                    size: 19,
                    color: enabled ? colors.accent : colors.subtle,
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                          color: fg,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        subtitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 11.5, color: subFg),
                      ),
                    ],
                  ),
                ),
                if (enabled) ...[
                  const SizedBox(width: 6),
                  Icon(
                    Icons.chevron_right_rounded,
                    size: 18,
                    color: colors.subtle,
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}
