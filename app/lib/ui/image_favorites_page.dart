import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';

import '../core/core_api.dart';
import '../core/haptics.dart';
import '../core/models.dart';
import '../core/motion_tokens.dart';
import '../core/native_bridge.dart';
import '../core/theme.dart';
import '../reader/live_reader_page.dart';
import '../reader/reader_image_sheet.dart';
import 'cover_image.dart';
import 'glass_surface.dart';

typedef ImageFavoriteJumpHandler = Future<void> Function(
  BuildContext context,
  ImageFavorite favorite,
);

typedef ImageDocumentSaver = Future<bool> Function({
  required String fileName,
  required String mimeType,
  required Uint8List bytes,
});

typedef ImageBytesSharer = Future<bool> Function({
  required String fileName,
  required String mimeType,
  required Uint8List bytes,
  String title,
});

/// 根据收藏记录在作品目录中定位目标章节。
ChapterSummary? resolveFavoriteTargetChapter(
  MangaDetail detail,
  ImageFavorite fav,
) {
  bool readable(ChapterSummary c) => !c.missing || c.downloaded;

  if (fav.chapterKey.isNotEmpty) {
    final byKey = detail.chapters
        .where(
          (c) =>
              readable(c) &&
              c.chapterKey == fav.chapterKey &&
              (fav.editionKey.isEmpty ||
                  c.editionKey.isEmpty ||
                  c.editionKey == fav.editionKey),
        )
        .firstOrNull;
    if (byKey != null) return byKey;
  }
  if (fav.chapterId.isNotEmpty) {
    final byIdAndEdition = detail.chapters
        .where(
          (c) =>
              readable(c) &&
              c.id == fav.chapterId &&
              (fav.editionKey.isEmpty ||
                  c.editionKey.isEmpty ||
                  c.editionKey == fav.editionKey),
        )
        .firstOrNull;
    if (byIdAndEdition != null) return byIdAndEdition;

    final byIdOnly = detail.chapters
        .where((c) => readable(c) && c.id == fav.chapterId)
        .firstOrNull;
    if (byIdOnly != null) return byIdOnly;
  }
  return null;
}

/// 构造收藏名场面对应的目标定位锚点。
ReadingAnchor buildFavoriteTargetAnchor({
  required MangaDetail detail,
  required ChapterSummary targetChapter,
  required ImageFavorite favorite,
  ReadingAnchor? existingMainAnchor,
}) {
  final mode = favorite.readingMode.isNotEmpty
      ? ReadingMode.fromWire(favorite.readingMode)
      : detail.defaultMode;
  final pagedDir =
      existingMainAnchor != null &&
          (existingMainAnchor.direction == ReadingDirection.ltr ||
              existingMainAnchor.direction == ReadingDirection.rtl)
      ? existingMainAnchor.direction
      : ReadingDirection.rtl;
  final direction = mode == ReadingMode.paged
      ? pagedDir
      : ReadingDirection.vertical;
  final hasDualKeys =
      targetChapter.chapterKey.isNotEmpty &&
      targetChapter.editionKey.isNotEmpty;

  return ReadingAnchor(
    schemaVersion: hasDualKeys && favorite.manifestRevision.isNotEmpty ? 2 : 1,
    manifestRevision: favorite.manifestRevision,
    bookKey: detail.bookKey,
    sourceId: detail.sourceId,
    bookId: detail.bookId,
    chapterId: targetChapter.id,
    chapterTitle: targetChapter.title.isNotEmpty
        ? targetChapter.title
        : favorite.chapterTitle,
    editionKey: hasDualKeys ? targetChapter.editionKey : '',
    chapterKey: hasDualKeys ? targetChapter.chapterKey : '',
    imageId: favorite.imageId,
    imageIndex: math.max(0, favorite.imageIndex),
    totalInChapter: math.max(0, favorite.totalInChapter),
    relativeOffset: favorite.relativeOffset.clamp(0.0, 1.0),
    readingMode: mode,
    direction: direction,
    updatedAtMs: favorite.createdAtMs > 0
        ? favorite.createdAtMs
        : DateTime.now().millisecondsSinceEpoch,
  );
}

/// 判断原有主线续读锚点是否与本次回看的目标收藏锚点处于不同位置。
bool isDistinctReturnOriginAnchor(
  ReadingAnchor? mainAnchor,
  ReadingAnchor targetAnchor,
) {
  if (mainAnchor == null) return false;
  if (mainAnchor.chapterId.isEmpty && mainAnchor.chapterKey.isEmpty) {
    return false;
  }
  final sameChapter =
      (mainAnchor.chapterKey.isNotEmpty && targetAnchor.chapterKey.isNotEmpty)
      ? (mainAnchor.chapterKey == targetAnchor.chapterKey &&
            mainAnchor.editionKey == targetAnchor.editionKey)
      : (mainAnchor.chapterId == targetAnchor.chapterId);
  if (!sameChapter) return true;
  if (mainAnchor.imageIndex != targetAnchor.imageIndex) return true;
  if (targetAnchor.readingMode == ReadingMode.webtoon ||
      mainAnchor.readingMode == ReadingMode.webtoon) {
    return (mainAnchor.relativeOffset - targetAnchor.relativeOffset).abs() >=
        0.04;
  }
  return false;
}

/// 独立打开收藏图所在原书原话原页（组件单测或无主壳包裹时的默认回退实现）。
Future<void> openImageFavoriteInReaderFallback({
  required BuildContext context,
  required CoreApi api,
  required ImageFavorite favorite,
}) async {
  MangaDetail? detail;
  if (api.library != null) {
    try {
      detail = await api.library!.cachedDetail(
        favorite.sourceId,
        favorite.bookId,
      );
    } catch (_) {
      detail = null;
    }
  }
  if (detail == null ||
      resolveFavoriteTargetChapter(detail, favorite) == null) {
    try {
      detail = await api.offlineDetail(
        favorite.sourceId,
        favorite.bookId,
        favorite.chapterId,
      );
    } catch (_) {
      detail = null;
    }
  }
  if (detail == null ||
      resolveFavoriteTargetChapter(detail, favorite) == null) {
    detail = await api.getDetail(favorite.sourceId, favorite.bookId);
  }
  if (!context.mounted) return;
  final targetChapter = resolveFavoriteTargetChapter(detail, favorite);
  if (targetChapter == null) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(const SnackBar(content: Text('找不到收藏页所在章节，请从目录查看')));
    return;
  }
  final mainAnchor = detail.anchor;
  final favAnchor = buildFavoriteTargetAnchor(
    detail: detail,
    targetChapter: targetChapter,
    favorite: favorite,
    existingMainAnchor: mainAnchor,
  );
  final returnOrigin = isDistinctReturnOriginAnchor(mainAnchor, favAnchor)
      ? mainAnchor
      : null;

  await Navigator.of(context).push<void>(
    MaterialPageRoute<void>(
      builder: (_) => LiveReaderPage(
        api: api,
        detail: detail!,
        initialChapter: targetChapter,
        initialAnchor: favAnchor,
        resume: false,
        resumeOnServer: false,
        localOnly: targetChapter.downloaded || detail.fromOffline,
        returnOriginAnchor: returnOrigin,
        onToggleTheme: () {},
      ),
    ),
  );
}

/// 0.8.0 独立图片收藏夹页面：
/// - 支持「按作品归类 / 全部时间序」双视图切换；
/// - 清晰区分本地原图副本占用空间与跨机同步仅定位书签项；
/// - 点击打开双指缩放灯箱（保存/分享/删除/一键跳回原书此页）。
class ImageFavoritesPage extends StatefulWidget {
  const ImageFavoritesPage({
    super.key,
    required this.api,
    this.onJumpToBook,
    this.saveImage = NativeCoreBridge.saveImageDocument,
    this.shareImage = NativeCoreBridge.shareImageBytes,
  });

  final CoreApi api;
  final ImageFavoriteJumpHandler? onJumpToBook;
  final ImageDocumentSaver saveImage;
  final ImageBytesSharer shareImage;

  @override
  State<ImageFavoritesPage> createState() => _ImageFavoritesPageState();
}

class _ImageFavoritesPageState extends State<ImageFavoritesPage> {
  bool _loading = true;
  String? _error;
  bool _groupByBook = true;
  List<ImageFavorite> _items = const <ImageFavorite>[];
  int _reportedTotalBytes = 0;
  bool _jumping = false;
  final GlobalKey<ScaffoldMessengerState> _messengerKey =
      GlobalKey<ScaffoldMessengerState>();

  final Map<String, Uint8List> _bytesCache = <String, Uint8List>{};
  final Map<String, Future<Uint8List>> _inflightBytes =
      <String, Future<Uint8List>>{};
  final Set<String> _failedByteIds = <String>{};

  @override
  void initState() {
    super.initState();
    unawaited(_loadFavorites());
  }

  Future<void> _loadFavorites() async {
    final readerPro = widget.api.readerPro;
    if (readerPro == null) {
      setState(() {
        _loading = false;
        _items = const <ImageFavorite>[];
        _reportedTotalBytes = 0;
      });
      return;
    }
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final res = await readerPro.listImageFavorites();
      if (!mounted) return;
      final sorted = List<ImageFavorite>.of(res.items)
        ..sort((a, b) => b.createdAtMs.compareTo(a.createdAtMs));
      setState(() {
        _items = sorted;
        _reportedTotalBytes = res.totalBytes;
        _loading = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _error = '读取图片收藏夹失败，请重试';
        _loading = false;
      });
    }
  }

  Future<Uint8List?> _ensureFavoriteBytes(ImageFavorite fav) {
    if (!fav.hasLocalImage || fav.id.isEmpty) {
      return Future<Uint8List?>.value(null);
    }
    final cached = _bytesCache[fav.id];
    if (cached != null) return Future<Uint8List?>.value(cached);
    if (_failedByteIds.contains(fav.id)) {
      return Future<Uint8List?>.value(null);
    }
    final readerPro = widget.api.readerPro;
    if (readerPro == null) return Future<Uint8List?>.value(null);

    final inflight = _inflightBytes[fav.id];
    if (inflight != null) {
      return inflight.then<Uint8List?>((b) => b).catchError((Object _) => null);
    }

    final future = readerPro.fetchImageFavoriteBytes(fav.id);
    _inflightBytes[fav.id] = future;
    return future
        .then<Uint8List?>((bytes) {
          _inflightBytes.remove(fav.id);
          if (mounted) {
            setState(() {
              _bytesCache[fav.id] = bytes;
              _failedByteIds.remove(fav.id);
            });
          } else {
            _bytesCache[fav.id] = bytes;
          }
          return bytes;
        })
        .catchError((Object _) {
          _inflightBytes.remove(fav.id);
          if (mounted) {
            setState(() => _failedByteIds.add(fav.id));
          } else {
            _failedByteIds.add(fav.id);
          }
          return null;
        });
  }

  int get _effectiveLocalBytes {
    if (_items.isEmpty || _items.every((e) => !e.hasLocalImage)) return 0;
    final localSum = _items
        .where((e) => e.hasLocalImage)
        .fold<int>(0, (sum, e) => sum + math.max(0, e.byteSize));
    final hasNonLocalWithSize = _items.any(
      (e) => !e.hasLocalImage && e.byteSize > 0,
    );
    if (!hasNonLocalWithSize && _reportedTotalBytes > 0) {
      return _reportedTotalBytes;
    }
    return localSum;
  }

  static String _formatMegabytes(int bytes) {
    if (bytes <= 0) return '0.00';
    final mb = bytes / (1024 * 1024);
    return math.max(0.01, mb).toStringAsFixed(2);
  }

  static String _formatLocationLabel(ImageFavorite fav) {
    final pagePart = fav.totalInChapter > 0
        ? '第 ${fav.imageIndex + 1}/${fav.totalInChapter} 页'
        : '第 ${fav.imageIndex + 1} 页';
    final isWebtoon = fav.readingMode.isNotEmpty
        ? ReadingMode.fromWire(fav.readingMode) == ReadingMode.webtoon
        : fav.relativeOffset > 0.0;
    if (isWebtoon) {
      final pct = (fav.relativeOffset.clamp(0.0, 1.0) * 100).round();
      return '$pagePart · 图内 $pct%';
    }
    return pagePart;
  }

  void _showSnack(String message) {
    if (!mounted) return;
    final messenger =
        _messengerKey.currentState ?? ScaffoldMessenger.maybeOf(context);
    messenger
      ?..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(behavior: SnackBarBehavior.floating, content: Text(message)),
      );
  }

  Future<void> _deleteFavorite(ImageFavorite fav) async {
    final readerPro = widget.api.readerPro;
    if (readerPro == null) return;
    try {
      await readerPro.deleteImageFavorite(fav.id);
      if (!mounted) return;
      setState(() {
        _items = _items.where((e) => e.id != fav.id).toList();
        _bytesCache.remove(fav.id);
        _failedByteIds.remove(fav.id);
        if (fav.hasLocalImage && fav.byteSize > 0) {
          _reportedTotalBytes = math.max(0, _reportedTotalBytes - fav.byteSize);
        }
      });
      _showSnack('已移除该收藏页');
    } catch (_) {
      _showSnack('移除收藏失败，请重试');
    }
  }

  Future<void> _handleJumpToBook(ImageFavorite fav) async {
    if (_jumping) return;
    _jumping = true;
    try {
      JoveHaptics.play(context, JoveHapticCue.action);
      if (widget.onJumpToBook != null) {
        await widget.onJumpToBook!(context, fav);
      } else {
        await openImageFavoriteInReaderFallback(
          context: context,
          api: widget.api,
          favorite: fav,
        );
      }
    } catch (_) {
      if (mounted) _showSnack('暂时无法打开原书对应章节');
    } finally {
      _jumping = false;
    }
  }

  Future<void> _openLightbox(ImageFavorite fav) async {
    JoveHaptics.play(context, JoveHapticCue.selection);
    final action = await Navigator.of(context).push<_LightboxOutcome>(
      PageRouteBuilder<_LightboxOutcome>(
        opaque: false,
        barrierDismissible: true,
        pageBuilder: (ctx, animation, secondaryAnimation) => FadeTransition(
          opacity: animation,
          child: _ImageFavoriteLightbox(
            favorite: fav,
            initialBytes: _bytesCache[fav.id],
            loadBytes: () => _ensureFavoriteBytes(fav),
            saveImage: widget.saveImage,
            shareImage: widget.shareImage,
          ),
        ),
      ),
    );
    if (!mounted || action == null) return;
    switch (action) {
      case _LightboxOutcome.jumpToBook:
        await _handleJumpToBook(fav);
      case _LightboxOutcome.deleteFavorite:
        await _deleteFavorite(fav);
    }
  }

  List<_FavoriteBookGroup> _buildBookGroups() {
    final map = <String, List<ImageFavorite>>{};
    for (final item in _items) {
      final key = item.bookKey.isNotEmpty
          ? item.bookKey
          : '${item.sourceId}::${item.bookId}';
      map.putIfAbsent(key, () => <ImageFavorite>[]).add(item);
    }
    final groups = <_FavoriteBookGroup>[];
    for (final entry in map.entries) {
      final list = entry.value;
      final head = list.first;
      groups.add(
        _FavoriteBookGroup(
          bookKey: entry.key,
          sourceId: head.sourceId,
          bookId: head.bookId,
          bookTitle: head.bookTitle.isNotEmpty ? head.bookTitle : entry.key,
          coverUrl: head.coverUrl,
          latestAtMs: list.fold<int>(0, (m, e) => math.max(m, e.createdAtMs)),
          items: list,
        ),
      );
    }
    groups.sort((a, b) => b.latestAtMs.compareTo(a.latestAtMs));
    return groups;
  }

  @override
  Widget build(BuildContext context) {
    final colors = JoveColors.of(context);
    final bottomInset = MediaQuery.paddingOf(context).bottom;
    final bookmarkOnlyCount = _items.where((e) => !e.hasLocalImage).length;
    final mbLabel = _formatMegabytes(_effectiveLocalBytes);

    return ScaffoldMessenger(
      key: _messengerKey,
      child: Scaffold(
        backgroundColor: colors.background,
        appBar: AppBar(
          backgroundColor: colors.background,
          surfaceTintColor: Colors.transparent,
          elevation: 0,
          leading: IconButton(
            key: const Key('img-fav-back'),
            tooltip: '返回',
            onPressed: () => Navigator.of(context).maybePop(),
            icon: Icon(Icons.arrow_back_rounded, color: colors.ink),
          ),
          title: Text(
            '图片收藏夹',
            style: TextStyle(
              fontSize: 18.5,
              fontWeight: FontWeight.w700,
              letterSpacing: -0.3,
              color: colors.ink,
            ),
          ),
          actions: [
            IconButton(
              key: const Key('img-fav-refresh'),
              tooltip: '刷新列表',
              onPressed: _loading ? null : () => unawaited(_loadFavorites()),
              icon: Icon(Icons.refresh_rounded, color: colors.ink, size: 20),
            ),
            const SizedBox(width: 4),
          ],
        ),
        body: _loading
            ? const Center(child: CircularProgressIndicator())
            : _error != null
            ? Center(
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        Icons.error_outline_rounded,
                        size: 34,
                        color: colors.danger,
                      ),
                      const SizedBox(height: 10),
                      Text(
                        _error!,
                        textAlign: TextAlign.center,
                        style: TextStyle(fontSize: 13.5, color: colors.muted),
                      ),
                      const SizedBox(height: 14),
                      FilledButton.icon(
                        onPressed: () => unawaited(_loadFavorites()),
                        icon: const Icon(Icons.refresh_rounded, size: 18),
                        label: const Text('重新加载'),
                      ),
                    ],
                  ),
                ),
              )
            : CustomScrollView(
                physics: const BouncingScrollPhysics(
                  parent: AlwaysScrollableScrollPhysics(),
                ),
                slivers: [
                  SliverToBoxAdapter(
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          JoveSurfaceCard(
                            key: const Key('img-fav-stats-bar'),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 14,
                              vertical: 12,
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  crossAxisAlignment: CrossAxisAlignment.center,
                                  children: [
                                    Container(
                                      width: 32,
                                      height: 32,
                                      decoration: BoxDecoration(
                                        color: colors.accentContainer,
                                        borderRadius: BorderRadius.circular(9),
                                      ),
                                      child: Icon(
                                        Icons.photo_library_outlined,
                                        size: 17,
                                        color: colors.accent,
                                      ),
                                    ),
                                    const SizedBox(width: 10),
                                    Expanded(
                                      child: Text(
                                        '共收藏 ${_items.length} 张名场面 · 本地原图副本占用 $mbLabel MB（不含定位书签）',
                                        style: TextStyle(
                                          fontSize: 12.5,
                                          fontWeight: FontWeight.w700,
                                          color: colors.ink,
                                          height: 1.38,
                                          fontFeatures: const [
                                            FontFeature.tabularFigures(),
                                          ],
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                                if (bookmarkOnlyCount > 0) ...[
                                  const SizedBox(height: 8),
                                  Divider(
                                    color: colors.hairline,
                                    height: 1,
                                    thickness: 0.8,
                                  ),
                                  const SizedBox(height: 8),
                                  Row(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Padding(
                                        padding: const EdgeInsets.only(top: 5),
                                        child: Container(
                                          width: 5.5,
                                          height: 5.5,
                                          decoration: BoxDecoration(
                                            color: colors.warning,
                                            shape: BoxShape.circle,
                                          ),
                                        ),
                                      ),
                                      const SizedBox(width: 7),
                                      Expanded(
                                        child: Text(
                                          '含 $bookmarkOnlyCount 条跨设备恢复的定位书签（无本地原图副本，仍可一键跳回原书）',
                                          style: TextStyle(
                                            fontSize: 11.5,
                                            height: 1.35,
                                            color: colors.muted,
                                            fontFeatures: const [
                                              FontFeature.tabularFigures(),
                                            ],
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ],
                              ],
                            ),
                          ),
                          if (_items.isNotEmpty) ...[
                            const SizedBox(height: 10),
                            Row(
                              children: [
                                Expanded(
                                  child: _ViewModeButton(
                                    buttonKey: const Key(
                                      'img-fav-view-grouped',
                                    ),
                                    icon: Icons.folder_copy_outlined,
                                    label: '按作品归类',
                                    selected: _groupByBook,
                                    onTap: () =>
                                        setState(() => _groupByBook = true),
                                  ),
                                ),
                                const SizedBox(width: 8),
                                Expanded(
                                  child: _ViewModeButton(
                                    buttonKey: const Key(
                                      'img-fav-view-timeline',
                                    ),
                                    icon: Icons.schedule_rounded,
                                    label: '全部时间序',
                                    selected: !_groupByBook,
                                    onTap: () =>
                                        setState(() => _groupByBook = false),
                                  ),
                                ),
                              ],
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                  if (_items.isEmpty)
                    SliverFillRemaining(
                      hasScrollBody: false,
                      child: _EmptyImageFavoritesCard(colors: colors),
                    )
                  else if (_groupByBook)
                    ..._buildGroupedSlivers(colors, bottomInset)
                  else
                    SliverPadding(
                      padding: EdgeInsets.fromLTRB(16, 0, 16, bottomInset + 24),
                      sliver: _buildResponsiveCardsSliver(
                        _items,
                        showBookTitle: true,
                      ),
                    ),
                ],
              ),
      ),
    );
  }

  List<Widget> _buildGroupedSlivers(JoveColors colors, double bottomInset) {
    final groups = _buildBookGroups();
    final slivers = <Widget>[];
    for (var i = 0; i < groups.length; i++) {
      final group = groups[i];
      final isLast = i == groups.length - 1;
      slivers.add(
        SliverToBoxAdapter(
          child: Padding(
            key: Key('img-fav-group-${group.bookKey}'),
            padding: EdgeInsets.fromLTRB(16, i == 0 ? 4 : 18, 16, 10),
            child: Row(
              children: [
                JoveCoverImage(
                  api: widget.api,
                  sourceId: group.sourceId,
                  bookId: group.bookId,
                  coverUrl: group.coverUrl,
                  localOnly: true,
                  title: '',
                  width: 36,
                  height: 50,
                  radius: 8,
                  showShadow: false,
                ),
                const SizedBox(width: 11),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        group.bookTitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w700,
                          letterSpacing: -0.2,
                          color: colors.ink,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Row(
                        children: [
                          Flexible(
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 7,
                                vertical: 2,
                              ),
                              decoration: ShapeDecoration(
                                color: colors.surfaceContainerLow,
                                shape: StadiumBorder(
                                  side: BorderSide(
                                    color: colors.hairline,
                                    width: 0.8,
                                  ),
                                ),
                              ),
                              child: Text(
                                '${group.sourceId} · 收藏 ${group.items.length} 页',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w600,
                                  color: colors.muted,
                                  fontFeatures: const [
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
              ],
            ),
          ),
        ),
      );
      slivers.add(
        SliverPadding(
          padding: EdgeInsets.fromLTRB(
            16,
            0,
            16,
            isLast ? bottomInset + 24 : 4,
          ),
          sliver: _buildResponsiveCardsSliver(group.items, showBookTitle: true),
        ),
      );
    }
    return slivers;
  }

  Widget _buildResponsiveCardsSliver(
    List<ImageFavorite> list, {
    required bool showBookTitle,
  }) {
    return SliverLayoutBuilder(
      builder: (context, constraints) {
        final textScale = MediaQuery.textScalerOf(context).scale(14.0) / 14.0;
        final twoCols = constraints.crossAxisExtent >= 620 && textScale <= 1.35;
        if (!twoCols) {
          return SliverList.separated(
            itemCount: list.length,
            separatorBuilder: (_, _) => const SizedBox(height: 10),
            itemBuilder: (context, index) =>
                _buildCard(list[index], showBookTitle: showBookTitle),
          );
        }
        final rowCount = (list.length + 1) ~/ 2;
        return SliverList.separated(
          itemCount: rowCount,
          separatorBuilder: (_, _) => const SizedBox(height: 10),
          itemBuilder: (context, rowIdx) {
            final left = list[rowIdx * 2];
            final rightIdx = rowIdx * 2 + 1;
            final right = rightIdx < list.length ? list[rightIdx] : null;
            return Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(child: _buildCard(left, showBookTitle: showBookTitle)),
                const SizedBox(width: 10),
                Expanded(
                  child: right == null
                      ? const SizedBox.shrink()
                      : _buildCard(right, showBookTitle: showBookTitle),
                ),
              ],
            );
          },
        );
      },
    );
  }

  Widget _buildCard(ImageFavorite fav, {required bool showBookTitle}) {
    return _ImageFavoriteCard(
      key: Key('img-fav-card-${fav.id}'),
      favorite: fav,
      showBookTitle: showBookTitle,
      cachedBytes: _bytesCache[fav.id],
      loadFailed: _failedByteIds.contains(fav.id),
      locationLabel: _formatLocationLabel(fav),
      onRequestLoad: () => unawaited(_ensureFavoriteBytes(fav)),
      onTapCard: () => unawaited(_openLightbox(fav)),
      onTapJump: () => unawaited(_handleJumpToBook(fav)),
    );
  }
}

class _FavoriteBookGroup {
  const _FavoriteBookGroup({
    required this.bookKey,
    required this.sourceId,
    required this.bookId,
    required this.bookTitle,
    required this.coverUrl,
    required this.latestAtMs,
    required this.items,
  });

  final String bookKey;
  final String sourceId;
  final String bookId;
  final String bookTitle;
  final String coverUrl;
  final int latestAtMs;
  final List<ImageFavorite> items;
}

class _ViewModeButton extends StatelessWidget {
  const _ViewModeButton({
    required this.buttonKey,
    required this.icon,
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final Key buttonKey;
  final IconData icon;
  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = JoveColors.of(context);
    final fg = selected ? colors.onAccentContainer : colors.muted;
    final bg = selected ? colors.accentContainer : colors.surfaceContainerLow;
    final border = selected
        ? colors.accent.withValues(alpha: colors.isDark ? 0.52 : 0.36)
        : colors.hairline;
    return Semantics(
      button: true,
      selected: selected,
      label: label,
      child: JoveSpringTap(
        key: buttonKey,
        onTap: onTap,
        pressedScale: 0.975,
        haptic: JoveHapticCue.selection,
        child: AnimatedContainer(
          duration: JoveMotion.duration(
            context,
            const Duration(milliseconds: 160),
          ),
          curve: Curves.easeOutCubic,
          constraints: const BoxConstraints(minHeight: 42),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          decoration: ShapeDecoration(
            color: bg,
            shape: StadiumBorder(side: BorderSide(color: border, width: 0.9)),
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(
                icon,
                size: 16,
                color: selected ? colors.accent : colors.muted,
              ),
              const SizedBox(width: 6),
              Flexible(
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Text(
                    label,
                    maxLines: 1,
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                      color: fg,
                      height: 1.15,
                    ),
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

class _ImageFavoriteCard extends StatefulWidget {
  const _ImageFavoriteCard({
    super.key,
    required this.favorite,
    required this.showBookTitle,
    required this.cachedBytes,
    required this.loadFailed,
    required this.locationLabel,
    required this.onRequestLoad,
    required this.onTapCard,
    required this.onTapJump,
  });

  final ImageFavorite favorite;
  final bool showBookTitle;
  final Uint8List? cachedBytes;
  final bool loadFailed;
  final String locationLabel;
  final VoidCallback onRequestLoad;
  final VoidCallback onTapCard;
  final VoidCallback onTapJump;

  @override
  State<_ImageFavoriteCard> createState() => _ImageFavoriteCardState();
}

class _ImageFavoriteCardState extends State<_ImageFavoriteCard> {
  @override
  void initState() {
    super.initState();
    if (widget.favorite.hasLocalImage &&
        widget.cachedBytes == null &&
        !widget.loadFailed) {
      widget.onRequestLoad();
    }
  }

  @override
  void didUpdateWidget(covariant _ImageFavoriteCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.favorite.id != widget.favorite.id &&
        widget.favorite.hasLocalImage &&
        widget.cachedBytes == null &&
        !widget.loadFailed) {
      widget.onRequestLoad();
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = JoveColors.of(context);
    final fav = widget.favorite;
    final chapterName = fav.chapterTitle.isNotEmpty
        ? fav.chapterTitle
        : fav.chapterId;

    return JoveSurfaceCard(
      padding: EdgeInsets.zero,
      radius: 14,
      child: Material(
        type: MaterialType.transparency,
        child: InkWell(
          borderRadius: BorderRadius.circular(14),
          onTap: widget.onTapCard,
          child: Padding(
            padding: const EdgeInsets.all(11),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _buildThumbnail(colors, fav),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (widget.showBookTitle && fav.bookTitle.isNotEmpty) ...[
                        Text(
                          fav.bookTitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w700,
                            letterSpacing: -0.1,
                            color: colors.ink,
                          ),
                        ),
                        const SizedBox(height: 3),
                      ],
                      Text(
                        chapterName,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w500,
                          color: colors.muted,
                        ),
                      ),
                      const SizedBox(height: 6),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 3,
                        ),
                        decoration: ShapeDecoration(
                          color: colors.accentContainer.withValues(
                            alpha: colors.isDark ? 0.62 : 0.78,
                          ),
                          shape: StadiumBorder(
                            side: BorderSide(
                              color: colors.accent.withValues(
                                alpha: colors.isDark ? 0.42 : 0.28,
                              ),
                              width: 0.8,
                            ),
                          ),
                        ),
                        child: Text(
                          widget.locationLabel,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w700,
                            color: colors.onAccentContainer,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                      ),
                      const SizedBox(height: 6),
                      if (!fav.hasLocalImage)
                        Text(
                          '仅定位书签 · 无本地原图副本',
                          key: Key('img-fav-bookmark-only-${fav.id}'),
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w600,
                            color: colors.warning,
                          ),
                        )
                      else if (fav.byteSize > 0)
                        Text(
                          '本地原图 · ${math.max(1, (fav.byteSize / 1024).round())} KB',
                          style: TextStyle(
                            fontSize: 11,
                            color: colors.subtle,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                      const SizedBox(height: 6),
                      Align(
                        alignment: Alignment.centerRight,
                        child: FilledButton.tonalIcon(
                          key: Key('img-fav-card-jump-${fav.id}'),
                          onPressed: widget.onTapJump,
                          style: FilledButton.styleFrom(
                            elevation: 0,
                            minimumSize: const Size(44, 38),
                            backgroundColor: colors.accentContainer.withValues(
                              alpha: colors.isDark ? 0.46 : 0.68,
                            ),
                            foregroundColor: colors.onAccentContainer,
                            side: BorderSide(
                              color: colors.accent.withValues(
                                alpha: colors.isDark ? 0.46 : 0.32,
                              ),
                              width: 0.85,
                            ),
                            shape: const StadiumBorder(),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 12,
                              vertical: 7,
                            ),
                            tapTargetSize: MaterialTapTargetSize.padded,
                            textStyle: const TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                          icon: Icon(
                            Icons.menu_book_rounded,
                            size: 15,
                            color: colors.accent,
                          ),
                          label: const Text('跳回原书'),
                        ),
                      ),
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

  Widget _buildThumbnail(JoveColors colors, ImageFavorite fav) {
    final pageBadge = fav.totalInChapter > 0
        ? 'P${fav.imageIndex + 1}/${fav.totalInChapter}'
        : 'P${fav.imageIndex + 1}';

    Widget media;
    if (!fav.hasLocalImage) {
      media = DecoratedBox(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: <Color>[
              colors.surfaceContainerLow,
              colors.accentContainer.withValues(
                alpha: colors.isDark ? 0.48 : 0.62,
              ),
            ],
          ),
        ),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(8, 8, 8, 22),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(
                Icons.bookmark_added_outlined,
                size: 25,
                color: colors.accent,
              ),
              const SizedBox(height: 5),
              Text(
                '定位书签',
                textAlign: TextAlign.center,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 10.5,
                  fontWeight: FontWeight.w700,
                  color: colors.muted,
                ),
              ),
            ],
          ),
        ),
      );
    } else if (widget.cachedBytes != null) {
      media = Image.memory(
        widget.cachedBytes!,
        fit: BoxFit.cover,
        width: 90,
        height: 126,
        gaplessPlayback: true,
        cacheWidth: 360,
        errorBuilder: (_, _, _) => Center(
          child: Icon(
            Icons.broken_image_outlined,
            size: 24,
            color: colors.subtle,
          ),
        ),
      );
    } else if (widget.loadFailed) {
      media = Center(
        child: Icon(
          Icons.broken_image_outlined,
          size: 24,
          color: colors.subtle,
        ),
      );
    } else {
      media = Center(
        child: SizedBox(
          width: 18,
          height: 18,
          child: CircularProgressIndicator(
            strokeWidth: 2,
            color: colors.accent,
          ),
        ),
      );
    }

    return Container(
      width: 90,
      height: 126,
      decoration: BoxDecoration(
        color: colors.surfaceContainerLow,
        borderRadius: BorderRadius.circular(12),
      ),
      foregroundDecoration: BoxDecoration(
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: colors.ink.withValues(alpha: colors.isDark ? 0.12 : 0.08),
          width: 0.8,
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: Stack(
        fit: StackFit.expand,
        children: [
          media,
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            height: 36,
            child: IgnorePointer(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: <Color>[
                      Colors.transparent,
                      JovePalette.darkReaderCanvas.withValues(alpha: 0.88),
                    ],
                  ),
                ),
                child: Align(
                  alignment: Alignment.bottomLeft,
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(7, 0, 7, 5),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Container(
                          width: 4.5,
                          height: 4.5,
                          decoration: const BoxDecoration(
                            color: JovePalette.darkPrimary,
                            shape: BoxShape.circle,
                          ),
                        ),
                        const SizedBox(width: 4),
                        Flexible(
                          child: Text(
                            pageBadge,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 10.5,
                              height: 1.1,
                              fontWeight: FontWeight.w700,
                              color: JovePalette.darkInk,
                              fontFeatures: [FontFeature.tabularFigures()],
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _EmptyImageFavoritesCard extends StatelessWidget {
  const _EmptyImageFavoritesCard({required this.colors});

  final JoveColors colors;

  @override
  Widget build(BuildContext context) {
    return Padding(
      key: const Key('img-fav-empty'),
      padding: const EdgeInsets.fromLTRB(32, 24, 32, 80),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Container(
            width: 60,
            height: 60,
            decoration: BoxDecoration(
              color: colors.accentContainer,
              borderRadius: BorderRadius.circular(18),
              border: Border.all(
                color: colors.accent.withValues(
                  alpha: colors.isDark ? 0.38 : 0.24,
                ),
                width: 0.9,
              ),
            ),
            child: Icon(
              Icons.collections_bookmark_outlined,
              size: 27,
              color: colors.accent,
            ),
          ),
          const SizedBox(height: 14),
          Text(
            '还没有收藏的名场面',
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 16,
              fontWeight: FontWeight.w700,
              color: colors.ink,
            ),
          ),
          const SizedBox(height: 6),
          Text(
            '阅读漫画时单指长按画面，选择「收藏此页」即可保存原图与精确图内位置，随时一键回看。',
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 12.5, color: colors.muted, height: 1.45),
          ),
        ],
      ),
    );
  }
}

enum _LightboxOutcome { jumpToBook, deleteFavorite }

class _ImageFavoriteLightbox extends StatefulWidget {
  const _ImageFavoriteLightbox({
    required this.favorite,
    required this.initialBytes,
    required this.loadBytes,
    required this.saveImage,
    required this.shareImage,
  });

  final ImageFavorite favorite;
  final Uint8List? initialBytes;
  final Future<Uint8List?> Function() loadBytes;
  final ImageDocumentSaver saveImage;
  final ImageBytesSharer shareImage;

  @override
  State<_ImageFavoriteLightbox> createState() => _ImageFavoriteLightboxState();
}

class _ImageFavoriteLightboxState extends State<_ImageFavoriteLightbox> {
  Uint8List? _bytes;
  bool _loading = false;
  bool _busy = false;
  String? _notice;

  @override
  void initState() {
    super.initState();
    _bytes = widget.initialBytes;
    if (_bytes == null && widget.favorite.hasLocalImage) {
      _loading = true;
      unawaited(
        widget.loadBytes().then((loaded) {
          if (!mounted) return;
          setState(() {
            _bytes = loaded;
            _loading = false;
          });
        }),
      );
    }
  }

  void _showNotice(String text) {
    if (!mounted) return;
    setState(() => _notice = text);
  }

  Future<void> _handleSave() async {
    final bytes = _bytes;
    if (bytes == null || bytes.isEmpty || _busy) return;
    setState(() => _busy = true);
    try {
      final fmt = detectReaderImageFormat(bytes);
      final fileName = buildSafeReaderImageFileName(
        bookTitle: widget.favorite.bookTitle,
        chapterTitle: widget.favorite.chapterTitle.isNotEmpty
            ? widget.favorite.chapterTitle
            : widget.favorite.chapterId,
        pageNumber: widget.favorite.imageIndex + 1,
        ext: fmt.ext,
      );
      final ok = await widget.saveImage(
        fileName: fileName,
        mimeType: fmt.mimeType,
        bytes: bytes,
      );
      if (mounted && ok) _showNotice('已保存原图至设备');
    } catch (_) {
      _showNotice('保存原图失败');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _handleShare() async {
    final bytes = _bytes;
    if (bytes == null || bytes.isEmpty || _busy) return;
    setState(() => _busy = true);
    try {
      final fmt = detectReaderImageFormat(bytes);
      final fileName = buildSafeReaderImageFileName(
        bookTitle: widget.favorite.bookTitle,
        chapterTitle: widget.favorite.chapterTitle.isNotEmpty
            ? widget.favorite.chapterTitle
            : widget.favorite.chapterId,
        pageNumber: widget.favorite.imageIndex + 1,
        ext: fmt.ext,
      );
      final ok = await widget.shareImage(
        fileName: fileName,
        mimeType: fmt.mimeType,
        bytes: bytes,
        title: '${widget.favorite.bookTitle} · ${widget.favorite.chapterTitle}',
      );
      if (mounted && !ok) _showNotice('当前环境暂不支持系统分享');
    } catch (_) {
      _showNotice('分享图片失败');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final fav = widget.favorite;
    final hasBytes = _bytes != null && _bytes!.isNotEmpty;
    final location = _ImageFavoritesPageState._formatLocationLabel(fav);
    final chapterTitle = fav.chapterTitle.isNotEmpty
        ? fav.chapterTitle
        : fav.chapterId;

    return Scaffold(
      key: const Key('img-fav-lightbox'),
      backgroundColor: JovePalette.darkReaderCanvas.withValues(alpha: 0.96),
      body: SafeArea(
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(8, 6, 8, 6),
              child: Row(
                children: [
                  IconButton(
                    key: const Key('img-fav-lightbox-close'),
                    tooltip: '关闭预览',
                    onPressed: _busy ? null : () => Navigator.of(context).pop(),
                    icon: const Icon(
                      Icons.close_rounded,
                      color: JovePalette.darkInk,
                    ),
                  ),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          fav.bookTitle.isNotEmpty ? fav.bookTitle : '收藏名场面',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 14.5,
                            fontWeight: FontWeight.w700,
                            color: JovePalette.darkInk,
                          ),
                        ),
                        Text(
                          '$chapterTitle · $location',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 12,
                            color: JovePalette.darkMuted,
                            fontFeatures: [FontFeature.tabularFigures()],
                          ),
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    key: const Key('img-fav-delete'),
                    tooltip: '删除收藏',
                    onPressed: _busy
                        ? null
                        : () =>
                              Navigator.of(context)
                                  .pop(_LightboxOutcome.deleteFavorite),
                    icon: const Icon(
                      Icons.delete_outline_rounded,
                      color: JovePalette.dangerDark,
                    ),
                  ),
                ],
              ),
            ),
            if (_notice != null)
              Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 4,
                ),
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 11,
                    vertical: 4,
                  ),
                  decoration: ShapeDecoration(
                    color: JovePalette.darkPrimaryContainer.withValues(
                      alpha: 0.78,
                    ),
                    shape: StadiumBorder(
                      side: BorderSide(
                        color: JovePalette.darkPrimary.withValues(alpha: 0.45),
                        width: 0.85,
                      ),
                    ),
                  ),
                  child: Text(
                    _notice!,
                    style: const TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: JovePalette.darkPrimary,
                    ),
                  ),
                ),
              ),
            Expanded(
              child: _loading
                  ? const Center(
                      child: CircularProgressIndicator(
                        color: JovePalette.darkPrimary,
                      ),
                    )
                  : hasBytes
                  ? InteractiveViewer(
                      minScale: 1.0,
                      maxScale: 4.5,
                      child: Center(
                        child: Image.memory(
                          _bytes!,
                          fit: BoxFit.contain,
                          gaplessPlayback: true,
                        ),
                      ),
                    )
                  : Center(
                      child: Padding(
                        padding: const EdgeInsets.all(24),
                        child: Container(
                          constraints: const BoxConstraints(maxWidth: 360),
                          padding: const EdgeInsets.all(20),
                          decoration: BoxDecoration(
                            color: JovePalette.darkSurface,
                            borderRadius: BorderRadius.circular(16),
                            border: Border.all(
                              color: JovePalette.darkHairline,
                              width: 0.9,
                            ),
                          ),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Container(
                                width: 48,
                                height: 48,
                                decoration: BoxDecoration(
                                  color: JovePalette.darkPrimaryContainer,
                                  borderRadius: BorderRadius.circular(14),
                                ),
                                child: const Icon(
                                  Icons.bookmark_added_outlined,
                                  size: 26,
                                  color: JovePalette.darkPrimary,
                                ),
                              ),
                              const SizedBox(height: 12),
                              Text(
                                fav.hasLocalImage
                                    ? '本地原图副本暂不可读'
                                    : '仅跨设备同步了定位书签',
                                textAlign: TextAlign.center,
                                style: const TextStyle(
                                  fontSize: 15,
                                  fontWeight: FontWeight.w700,
                                  color: JovePalette.darkInk,
                                ),
                              ),
                              const SizedBox(height: 6),
                              Text(
                                '$chapterTitle · $location\n本地未保存原图副本，仍可点击下方按钮精准跳回原书该位置。',
                                textAlign: TextAlign.center,
                                style: const TextStyle(
                                  fontSize: 12.5,
                                  color: JovePalette.darkMuted,
                                  height: 1.45,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 10, 16, 14),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 500),
                child: Wrap(
                  spacing: 10,
                  runSpacing: 8,
                  alignment: WrapAlignment.center,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    OutlinedButton.icon(
                      key: const Key('img-fav-save'),
                      onPressed: hasBytes && !_busy
                          ? () => unawaited(_handleSave())
                          : null,
                      style: OutlinedButton.styleFrom(
                        minimumSize: const Size(44, 44),
                        backgroundColor: JovePalette.darkSurface.withValues(
                          alpha: 0.72,
                        ),
                        foregroundColor: JovePalette.darkInk,
                        disabledForegroundColor: JovePalette.darkMuted
                            .withValues(alpha: 0.42),
                        side: BorderSide(
                          color: hasBytes
                              ? JovePalette.darkHairline
                              : JovePalette.darkHairline.withValues(
                                  alpha: 0.45,
                                ),
                        ),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(12),
                        ),
                      ),
                      icon: const Icon(Icons.download_rounded, size: 18),
                      label: const Text('保存原图'),
                    ),
                    OutlinedButton.icon(
                      key: const Key('img-fav-share'),
                      onPressed: hasBytes && !_busy
                          ? () => unawaited(_handleShare())
                          : null,
                      style: OutlinedButton.styleFrom(
                        minimumSize: const Size(44, 44),
                        backgroundColor: JovePalette.darkSurface.withValues(
                          alpha: 0.72,
                        ),
                        foregroundColor: JovePalette.darkInk,
                        disabledForegroundColor: JovePalette.darkMuted
                            .withValues(alpha: 0.42),
                        side: BorderSide(
                          color: hasBytes
                              ? JovePalette.darkHairline
                              : JovePalette.darkHairline.withValues(
                                  alpha: 0.45,
                                ),
                        ),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(12),
                        ),
                      ),
                      icon: const Icon(Icons.share_outlined, size: 18),
                      label: const Text('分享'),
                    ),
                    FilledButton.icon(
                      key: const Key('img-fav-jump-to-book'),
                      onPressed: _busy
                          ? null
                          : () =>
                                Navigator.of(context)
                                    .pop(_LightboxOutcome.jumpToBook),
                      style: FilledButton.styleFrom(
                        minimumSize: const Size(44, 44),
                        backgroundColor: JovePalette.darkPrimary,
                        foregroundColor: JovePalette.darkOnPrimary,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(12),
                        ),
                      ),
                      icon: const Icon(Icons.menu_book_rounded, size: 18),
                      label: const Text('跳回原书此页'),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
