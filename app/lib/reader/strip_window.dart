import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../core/models.dart';

/// 句柄可重签，同一话的页号也会在别话重用；两者都不是布局身份。
typedef StripPageId = ({
  String bookKey,
  String editionKey,
  String chapterKey,
  String revision,
  String imageId,
});

typedef StripTarget = ({StripPageId id, double relativeOffset});

StripPageId stripPageId(ChapterManifest chapter, PageEntry page) => (
  bookKey: chapter.bookKey,
  editionKey: chapter.editionKey,
  chapterKey: chapter.chapterKey.isEmpty
      ? chapter.chapterId
      : chapter.chapterKey,
  revision: chapter.revision,
  imageId: page.imageId,
);

/// 同屏话全部保留，两侧各留一话。无双键的旧清单仅可单话阅读。
class StripWindow {
  StripWindow(ChapterManifest first)
    : _chapters = [first],
      _firstVisible = first,
      _lastVisible = first {
    if (!_validPages(first)) throw ArgumentError('条漫清单缺页或页身份冲突');
  }

  final List<ChapterManifest> _chapters;
  ChapterManifest _firstVisible;
  ChapterManifest _lastVisible;

  List<ChapterManifest> get chapters => List.unmodifiable(_chapters);

  static bool _validPages(ChapterManifest chapter) {
    final ids = <String>{};
    for (final page in chapter.pages) {
      if (page.index != ids.length ||
          page.imageId.isEmpty ||
          !ids.add(page.imageId)) {
        return false;
      }
    }
    return ids.isNotEmpty;
  }

  /// [expectedKey] 必须来自核心对 [from] 的邻接判定，不能从下载列表猜测。
  /// 只允许从仍可见的那一端扩展一步，重复、迟到和越过缺章的结果不接入。
  bool attach(
    ChapterManifest chapter, {
    required ChapterManifest from,
    required int direction,
    required String expectedKey,
  }) {
    final before = direction == -1;
    if ((!before && direction != 1) ||
        from != (before ? _chapters.first : _chapters.last) ||
        from != (before ? _firstVisible : _lastVisible) ||
        from.bookKey.isEmpty ||
        from.bookKey != chapter.bookKey ||
        from.editionKey.isEmpty ||
        from.editionKey != chapter.editionKey ||
        from.chapterKey.isEmpty ||
        from.revision.isEmpty ||
        chapter.revision.isEmpty ||
        expectedKey.isEmpty ||
        chapter.chapterKey != expectedKey ||
        _chapters.any((c) => c.chapterKey == chapter.chapterKey) ||
        !_validPages(chapter)) {
      return false;
    }
    _chapters.insert(before ? 0 : _chapters.length, chapter);
    return true;
  }

  /// 每次视口变化传入 layout.visible(offset)。仅裁撤了离屏话才需要重建。
  bool retainVisible(Iterable<StripSpan> visible) {
    final spans = visible.iterator;
    if (!spans.moveNext()) return false;
    final first = _chapters.indexOf(spans.current.chapter);
    var lastChapter = spans.current.chapter;
    while (spans.moveNext()) {
      lastChapter = spans.current.chapter;
    }
    final last = _chapters.indexOf(lastChapter);
    if (first < 0 || last < first) return false;
    _firstVisible = _chapters[first];
    _lastVisible = _chapters[last];
    if (first <= 1 && last >= _chapters.length - 2) return false;
    if (last + 2 < _chapters.length) {
      _chapters.removeRange(last + 2, _chapters.length);
    }
    if (first > 1) _chapters.removeRange(0, first - 1);
    return true;
  }

  /// [width] 为扣除左右边距后的适宽宽度；[aspectOf] 返回已实测的高宽比。
  /// [hasPrevious]、[hasNext] 表示窗口外还有邻话，区别于真正的书首书尾。
  StripLayout layout({
    required double width,
    required double viewportHeight,
    double gap = 0,
    double? Function(PageEntry)? aspectOf,
    bool hasPrevious = false,
    bool hasNext = false,
  }) => StripLayout._(
    _chapters,
    width,
    viewportHeight,
    gap,
    aspectOf,
    hasPrevious,
    hasNext,
  );
}

class StripSpan {
  const StripSpan._(
    this.chapter,
    this.page,
    this.top,
    this.height,
    this.measured,
  );

  final ChapterManifest chapter;
  final PageEntry page;
  final double top;
  final double height;
  final bool measured;

  StripPageId get id => stripPageId(chapter, page);
  double get bottom => top + height;
  StripTarget target([double relativeOffset = 0]) =>
      (id: id, relativeOffset: relativeOffset);
}

/// 一帧只用这一份坐标，正文区间左闭右开，图高与最后一张均不含间隙。
class StripLayout {
  StripLayout._(
    List<ChapterManifest> chapters,
    double width,
    this.viewportHeight,
    this.gap,
    double? Function(PageEntry)? aspectOf,
    this.hasPrevious,
    this.hasNext,
  ) {
    assert(
      width.isFinite &&
          width > 0 &&
          viewportHeight.isFinite &&
          viewportHeight > 0,
    );
    assert(gap.isFinite && gap >= 0);
    final items = <StripSpan>[];
    var top = 0.0;
    for (final chapter in chapters) {
      for (final page in chapter.pages) {
        final aspect = page.hasKnownSize
            ? page.height / page.width
            : aspectOf?.call(page);
        final measured = aspect != null && aspect.isFinite && aspect > 0;
        final span = StripSpan._(
          chapter,
          page,
          top,
          width * (measured ? aspect : 1.45),
          measured,
        );
        _indices[span.id] = items.length;
        items.add(span);
        top = span.bottom + gap;
      }
    }
    spans = List.unmodifiable(items);
  }

  final double viewportHeight;
  final double gap;
  final bool hasPrevious;
  final bool hasNext;
  final _indices = <StripPageId, int>{};
  late final List<StripSpan> spans;

  double get extent => spans.last.bottom;
  double get maxScrollExtent => math.max(0, extent - viewportHeight);

  StripSpan? byId(StripPageId id) {
    final index = _indices[id];
    return index == null ? null : spans[index];
  }

  int _firstAfter(double y) {
    var lo = 0, hi = spans.length;
    while (lo < hi) {
      final mid = (lo + hi) ~/ 2;
      if (spans[mid].bottom <= y) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    return lo;
  }

  /// 含占位图，供请求、裁撤与同屏出帧核对；间隙不算可见。
  Iterable<StripSpan> visible(double pixels) sync* {
    final end = pixels + viewportHeight;
    for (
      var i = _firstAfter(pixels);
      i < spans.length && spans[i].top < end;
      i++
    ) {
      yield spans[i];
    }
  }

  /// 间隙或未测量的占位不抢当前话。真实出帧另由阅读页判断。
  StripSpan? center(double pixels) {
    final mid = pixels + viewportHeight / 2;
    final index = _firstAfter(mid);
    final span = index == spans.length ? spans.last : spans[index];
    if (!span.measured ||
        (mid < span.top && index > 0) ||
        span.bottom <= pixels ||
        span.top >= pixels + viewportHeight) {
      return null;
    }
    return span;
  }

  StripTarget? _sample(double pixels) {
    final span = center(pixels);
    if (span == null) return null;
    final local = pixels + viewportHeight / 2 - span.top;
    if (local < 0 || local >= span.height) {
      return span.top >= pixels && span.bottom <= pixels + viewportHeight
          ? span.target()
          : null;
    }
    // 0 专指贴屏顶。恰好压在无缝接缝时取新图首个可见像素的中点。
    final inner = local == 0 ? math.min(.5, span.height / 2) : local;
    return span.target(inner / span.height);
  }

  /// 0 读图顶，其余比例对齐正文中线。越界的旧页或其他修订不能借下标定位。
  /// 临时夹紧或目标仍是占位时可以显示，但不能据此写回位置。
  ({double pixels, bool pending})? locate(StripTarget target) {
    final index = _indices[target.id];
    final ratio = target.relativeOffset;
    if (index == null || !ratio.isFinite || ratio < 0 || ratio > 1) return null;
    final span = spans[index];
    final raw = ratio == 0
        ? span.top
        : span.top + ratio * span.height - viewportHeight / 2;
    final pending =
        !span.measured ||
        (raw < 0 &&
            (hasPrevious || spans.take(index).any((s) => !s.measured))) ||
        (raw + viewportHeight > extent &&
            (hasNext || spans.skip(index + 1).any((s) => !s.measured)));
    return (pixels: raw.clamp(0.0, maxScrollExtent), pending: pending);
  }

  // 从最后一次真实布局取样，而非从请求发出时取样。中线在缝中时固定下一图顶；
  // 占位只保留像素。旋转或改变边距时，只有真高才能按比例重排。
  double _rebase(StripLayout old, double pixels) {
    final mid = pixels + old.viewportHeight / 2;
    final index = old._firstAfter(mid);
    final before = index == old.spans.length
        ? old.spans.last
        : old.spans[index];
    final after = byId(before.id);
    if (after == null) return 0;
    var delta =
        after.top - before.top + (old.viewportHeight - viewportHeight) / 2;
    final local = mid - before.top;
    if (local >= before.height) {
      delta += after.height - before.height;
    } else if (local > 0 && before.measured && after.measured) {
      delta += local / before.height * (after.height - before.height);
    }
    // 不因无关图片回填打断正在进行的边缘回弹。
    final lower = math.min(0.0, pixels);
    final upper = maxScrollExtent + math.max(0.0, pixels - old.maxScrollExtent);
    return (pixels + delta).clamp(lower, upper);
  }

  /// 在 CustomScrollView 中作为首个 sliver。调用方只需提供不含间隙的正文。
  SliverVariedExtentList sliver(
    Widget Function(BuildContext, StripSpan) builder,
  ) => SliverVariedExtentList(
    itemExtentBuilder: (i, _) => i >= spans.length
        ? null
        : spans[i].height + (i + 1 == spans.length ? 0 : gap),
    delegate: _StripDelegate(this, (context, i) {
      final span = spans[i];
      return Padding(
        key: ValueKey(span.id),
        padding: EdgeInsets.only(bottom: i + 1 == spans.length ? 0 : gap),
        child: builder(context, span),
      );
    }),
  );
}

class _StripDelegate extends SliverChildBuilderDelegate {
  _StripDelegate(this.layout, super.builder)
    : super(
        childCount: layout.spans.length,
        findChildIndexCallback: (key) =>
            key is ValueKey<StripPageId> ? layout._indices[key.value] : null,
      );

  final StripLayout layout;

  @override
  double estimateMaxScrollOffset(
    int firstIndex,
    int lastIndex,
    double leadingScrollOffset,
    double trailingScrollOffset,
  ) => layout.extent;
}

/// 在构建 sliver 时调用 [updateLayout]；[layout] 只指向实际已布局的坐标。
/// 校正不产生滚动通知，出帧后用 [current]、[anchor] 重新核对阅读证据。
class StripScrollController extends ScrollController {
  StripScrollController() : super(keepScrollOffset: false);

  StripLayout? _next;
  StripTarget? _target;
  StripLayout? get layout =>
      hasClients ? (position as _StripPosition).layout : null;

  /// 仅打开或主动定位时传入一次 [target]。保留短话归属及待补齐的中线，
  /// 直到实际滚动、换目标或调用 [cancelTarget]，不在每次重建时重放。
  /// 返回 false 表示目标不存在或不合法，调用方应提示重选；不认领首图。
  bool updateLayout(StripLayout next, {StripTarget? target}) {
    _next = next;
    _target = target ?? _target;
    return _target == null || next.locate(_target!) != null;
  }

  void cancelTarget() => _target = null;

  StripSpan? get current {
    final frame = layout;
    if (frame == null) return null;
    final target = _target;
    if (target == null) return frame.center(offset);
    final pinned = frame.byId(target.id);
    return pinned != null &&
            pinned.measured &&
            pinned.bottom > offset &&
            pinned.top < offset + frame.viewportHeight
        ? pinned
        : null;
  }

  /// 只表示几何上可用。保存仍须等待真实出帧、落稳及会话确认。
  StripTarget? get anchor {
    final frame = layout;
    if (frame == null || !identical(frame, _next) || position.outOfRange) {
      return null;
    }
    final target = _target;
    if (target == null) return frame._sample(offset);
    final placement = frame.locate(target);
    if (placement == null ||
        placement.pending ||
        (placement.pixels - offset).abs() > .01) {
      return null;
    }
    return current == null ? null : target;
  }

  @override
  ScrollPosition createScrollPosition(
    ScrollPhysics physics,
    ScrollContext context,
    ScrollPosition? oldPosition,
  ) => _StripPosition(
    this,
    physics: physics,
    context: context,
    oldPosition: oldPosition,
  );
}

class _StripPosition extends ScrollPositionWithSingleContext {
  _StripPosition(
    this.owner, {
    required super.physics,
    required super.context,
    required super.oldPosition,
  }) : layout = oldPosition is _StripPosition ? oldPosition.layout : null,
       super(keepScrollOffset: false);

  final StripScrollController owner;
  StripLayout? layout;

  @override
  void notifyListeners() {
    owner.cancelTarget();
    super.notifyListeners();
  }

  @override
  bool applyViewportDimension(double viewportDimension) {
    final accepted = super.applyViewportDimension(viewportDimension);
    final next = owner._next;
    final old = layout;
    if (next != null && (!identical(old, next) || owner._target != null)) {
      // 自然滚动后也可能因旋转或邻图变矮而撞上临时章界。不能把夹紧后的
      // 中线当成新进度，后续接入邻话仍须按原格定位，除非用户先接管。
      if (owner._target == null && old != null && !outOfRange) {
        final sample = old._sample(pixels);
        if (sample != null && next.locate(sample)?.pending == true) {
          owner._target = sample;
        }
      }
      final target = owner._target;
      final placement = target == null ? null : next.locate(target);
      final desired =
          placement?.pixels ??
          (old == null ? pixels : next._rebase(old, pixels));
      layout = next;
      // 在首轮 sliver 布局前校正，哪怕总高没变，也让 Flutter 用当前速度续算惯性。
      if (desired != pixels) correctBy(desired - pixels);
    }
    return accepted;
  }
}
