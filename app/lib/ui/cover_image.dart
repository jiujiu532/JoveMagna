import 'dart:async';
import 'dart:collection';
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';

import '../core/core_api.dart';
import '../core/theme.dart';

/// 共享封面内存 LRU 缓存，同时暴露只读查询供详情页背景模糊头图零延迟复用。
class JoveCoverCache {
  static const int _maxEntries = 120;
  static final LinkedHashMap<String, Uint8List> _entries =
      LinkedHashMap<String, Uint8List>();

  static String keyOf(String sourceId, String bookId, String coverUrl) =>
      '$sourceId::$bookId::$coverUrl';

  static Uint8List? get(String key) {
    final val = _entries.remove(key);
    if (val != null) _entries[key] = val;
    return val;
  }

  static void put(String key, Uint8List bytes) {
    _entries.remove(key);
    _entries[key] = bytes;
    while (_entries.length > _maxEntries) {
      _entries.remove(_entries.keys.first);
    }
  }
}

/// 无框感画廊漫画书封组件（12dp 纯净圆角、单次高度声明的 0.8px 微弱边缘细边或柔和阴影、温润画廊占位图）。
class JoveCoverImage extends StatefulWidget {
  const JoveCoverImage({
    super.key,
    required this.api,
    required this.sourceId,
    required this.bookId,
    required this.coverUrl,
    this.altCoverUrl = '',
    this.localOnly = false,
    required this.title,
    this.width,
    this.height,
    this.radius = 12.0,
    this.heroTag,
    this.showShadow = true,
    this.showBorder = true,
  });

  final CoreApi api;
  final String sourceId;
  final String bookId;
  final String coverUrl;
  final String altCoverUrl;
  final bool localOnly;
  final String title;
  final double? width;
  final double? height;
  final double radius;
  final String? heroTag;
  final bool showShadow;
  final bool showBorder;

  @override
  State<JoveCoverImage> createState() => _JoveCoverImageState();
}

class _JoveCoverImageState extends State<JoveCoverImage> {
  Uint8List? _bytes;
  bool _failed = false;
  int _ticket = 0;

  String get _cacheKey =>
      JoveCoverCache.keyOf(widget.sourceId, widget.bookId, widget.coverUrl);

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(covariant JoveCoverImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.coverUrl != widget.coverUrl ||
        oldWidget.localOnly != widget.localOnly ||
        oldWidget.bookId != widget.bookId ||
        oldWidget.sourceId != widget.sourceId) {
      _load();
    }
  }

  void _load() {
    final ticket = ++_ticket;
    final cached = JoveCoverCache.get(_cacheKey);
    if (cached != null) {
      _bytes = cached;
      _failed = false;
      return;
    }
    _bytes = null;
    _failed = false;
    if (widget.coverUrl.isEmpty && widget.sourceId != 'JM') {
      _failed = true;
      return;
    }
    unawaited(
      widget.api
          .fetchCoverBytes(
            sourceId: widget.sourceId,
            bookId: widget.bookId,
            coverUrl: widget.coverUrl,
            altCoverUrl: widget.altCoverUrl,
            localOnly: widget.localOnly,
          )
          .then((data) {
            if (!mounted || ticket != _ticket) return;
            JoveCoverCache.put(_cacheKey, data);
            setState(() {
              _bytes = data;
              _failed = false;
            });
          })
          .catchError((_) {
            if (!mounted || ticket != _ticket) return;
            setState(() => _failed = true);
          }),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = JoveColors.of(context);

    Widget inner;
    if (_bytes != null) {
      inner = Image.memory(
        _bytes!,
        fit: BoxFit.cover,
        width: widget.width ?? double.infinity,
        height: widget.height ?? double.infinity,
        cacheWidth: 420,
        gaplessPlayback: true,
        errorBuilder: (_, _, _) => _placeholder(colors, failed: true),
      );
    } else {
      inner = _placeholder(colors, failed: _failed);
    }

    final borderRadius = BorderRadius.circular(widget.radius);
    final frame = Container(
      width: widget.width,
      height: widget.height,
      decoration: BoxDecoration(
        color: colors.surfaceContainerLow,
        borderRadius: borderRadius,
        boxShadow: widget.showShadow
            ? <BoxShadow>[
                BoxShadow(
                  color: Colors.black.withValues(
                    alpha: colors.isDark ? 0.36 : 0.10,
                  ),
                  blurRadius: 12,
                  offset: const Offset(0, 4),
                ),
              ]
            : null,
      ),
      foregroundDecoration: !widget.showShadow && widget.showBorder
          ? BoxDecoration(
              borderRadius: borderRadius,
              border: Border.all(
                color: colors.ink.withValues(
                  alpha: colors.isDark ? 0.11 : 0.08,
                ),
                width: 0.8,
              ),
            )
          : null,
      clipBehavior: Clip.antiAlias,
      child: inner,
    );

    if (widget.heroTag != null) {
      return Hero(tag: widget.heroTag!, child: frame);
    }
    return frame;
  }

  Widget _placeholder(JoveColors colors, {required bool failed}) {
    final seed = widget.title.hashCode.abs() % 4;
    final tint = switch (seed) {
      0 => colors.accent.withValues(alpha: colors.isDark ? 0.12 : 0.08),
      1 => colors.ok.withValues(alpha: colors.isDark ? 0.10 : 0.07),
      2 => colors.secondary.withValues(alpha: colors.isDark ? 0.12 : 0.08),
      _ => colors.surfaceContainer,
    };
    return DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: <Color>[colors.surfaceContainerLow, tint],
        ),
      ),
      child: LayoutBuilder(
        builder: (context, bounds) {
          final compact = bounds.maxHeight < 88 || bounds.maxWidth < 64;
          final iconSize = compact
              ? (bounds.biggest.shortestSide * 0.40).clamp(14.0, 20.0)
              : 21.0;
          return Center(
            child: Padding(
              padding: EdgeInsets.all(compact ? 4 : 10),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    failed ? Icons.auto_stories_outlined : Icons.image_outlined,
                    size: iconSize,
                    color: colors.subtle.withValues(alpha: 0.65),
                  ),
                  if (!compact && failed && widget.title.isNotEmpty) ...[
                    const SizedBox(height: 6),
                    Flexible(
                      child: Text(
                        widget.title,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          fontSize: 10.5,
                          fontWeight: FontWeight.w600,
                          letterSpacing: -0.1,
                          color: colors.muted,
                          height: 1.28,
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          );
        },
      ),
    );
  }
}
