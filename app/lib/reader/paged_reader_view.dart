import 'dart:async';
import 'dart:collection';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:material_ui/material_ui.dart';

import '../core/haptics.dart';
import '../core/models.dart';
import '../core/motion_tokens.dart';
import '../core/theme.dart';
import 'paged_physics.dart';
import 'reader_page_region.dart';

/// 页漫单页稳定身份：跨前插/裁撤与句柄重签唯一定位同一张图。
typedef PagedPageId = ({
  String bookKey,
  String editionKey,
  String chapterKey,
  String revision,
  String imageId,
});

/// 生成页漫单页稳定身份；无 `chapterKey` 的旧清单回退 `chapterId`。
PagedPageId pagedPageId(ChapterManifest chapter, PageEntry page) => (
  bookKey: chapter.bookKey,
  editionKey: chapter.editionKey,
  chapterKey: chapter.chapterKey.isEmpty
      ? chapter.chapterId
      : chapter.chapterKey,
  revision: chapter.revision,
  imageId: page.imageId,
);

/// 展平后的逻辑连续页槽位。
@immutable
class PagedSlot {
  const PagedSlot({
    required this.slotIndex,
    required this.chapterIndex,
    required this.chapter,
    required this.page,
    required this.indexInChapter,
    required this.totalInChapter,
    this.region = const ReaderPageRegion(),
    this.splitPart = 0,
    this.companion,
  });

  /// 半页顺序和配对仅属于视口。原图身份、章内图号、缓存键不参与变换。
  final ReaderPageRegion region;
  final int splitPart; // 0 整幅，1 前半，2 后半
  final PagedSlot? companion;

  bool contains(PagedPageId target) => id == target || companion?.id == target;
  bool get isChapterStart => indexInChapter == 0 && splitPart != 2;
  bool get isChapterEnd =>
      splitPart != 1 &&
      (companion ?? this).indexInChapter == totalInChapter - 1;

  Iterable<PagedSlot> get images sync* {
    yield this;
    if (companion case final other?) yield other;
  }

  /// 在当前展平 `slots` 列表中的全局逻辑下标（`0..slots.length - 1`）。
  final int slotIndex;

  /// 所属章节在传入 `chapters` 列表中的下标。
  final int chapterIndex;

  /// 所属章节清单。
  final ChapterManifest chapter;

  /// 当前页条目。
  final PageEntry page;

  /// 本话内页下标（`0..totalInChapter - 1`）。
  final int indexInChapter;

  /// 本话总页数。
  final int totalInChapter;

  /// 稳定页身份。
  PagedPageId get id => pagedPageId(chapter, page);
}

/// 将有序章节清单正序展平为逻辑连续的 `List<PagedSlot>`，不因 RTL/LTR 重排逻辑页码。
List<PagedSlot> flattenPagedSlots(
  List<ChapterManifest> chapters, {
  BookReaderPrefs prefs = const BookReaderPrefs(),
  ReadingDirection direction = ReadingDirection.rtl,
  double? Function(PagedSlot)? aspectRatioOf,
}) {
  final slots = <PagedSlot>[];
  final rightFirst = (direction == ReadingDirection.rtl) != prefs.reverseSplit;
  for (var cIdx = 0; cIdx < chapters.length; cIdx++) {
    final chapter = chapters[cIdx];
    final total = chapter.pages.length;
    PagedSlot make(
      int index, {
      int part = 0,
      bool rotate = false,
      PagedSlot? companion,
    }) {
      return PagedSlot(
        slotIndex: slots.length,
        chapterIndex: cIdx,
        chapter: chapter,
        page: chapter.pages[index],
        indexInChapter: index,
        totalInChapter: total,
        splitPart: part,
        companion: companion,
        region: ReaderPageRegion.forPage(
          prefs,
          index,
          rightHalf: part == 0 ? null : (part == 1) == rightFirst,
          rotate: rotate,
        ),
      );
    }

    // 尺寸未知时先保留单图。测量后按原图身份重排，宽图和适宽长图都独占视口。
    double? ratio(PagedSlot slot) => slot.page.hasKnownSize
        ? slot.page.height / slot.page.width
        : aspectRatioOf?.call(slot);
    bool canPair(PagedSlot slot, double? raw) =>
        raw != null && raw >= 1 && slot.region.aspect(raw) < 2;
    for (var i = 0; i < total; i++) {
      final slot = make(i);
      if (!prefs.dualPage && prefs.widePage == 'whole') {
        slots.add(slot);
        continue;
      }
      final raw = ratio(slot);
      if (raw != null && raw < 1) {
        if (prefs.widePage == 'split') {
          slots.add(make(i, part: 1));
          slots.add(make(i, part: 2));
        } else {
          slots.add(prefs.widePage == 'rotate' ? make(i, rotate: true) : slot);
        }
        continue;
      }
      if (prefs.dualPage &&
          (!prefs.singleCover || i != 0) &&
          i + 1 < total &&
          canPair(slot, raw)) {
        final next = make(i + 1);
        if (canPair(next, ratio(next))) {
          slots.add(make(i, companion: next));
          i++;
          continue;
        }
      }
      slots.add(slot);
    }
  }
  return List<PagedSlot>.unmodifiable(slots);
}

/// 页漫单页字节加载签名。
typedef PagedImageLoader = Future<Uint8List> Function(
  PagedSlot slot, {
  bool forceRetry,
});

/// 长图图内位置换算：`0` 表示图顶，非 `0` 表示视口中线相对真实图高的位置。
double pagedTopForOffset(
  double imageHeight,
  double viewportHeight,
  double offset,
) => offset == 0 ? 0.0 : imageHeight * offset - viewportHeight / 2;

/// 可选页漫视口外部控制器，便于滑轨、目录或切章按钮查询与同步定位。
class PagedReaderController {
  _PagedReaderViewState? _state;

  List<PagedSlot> get slots => _state?._slots ?? const <PagedSlot>[];
  PagedSlot? get currentSlot => _state?._currentSlot;
  int get currentSlotIndex => _state?._settledSlot ?? 0;
  double get currentRelativeOffset => _state?._currentRelativeOffset ?? 0.0;
  bool get isZoomed => _state?._pageZoomed ?? false;
  bool get isMultiTouchLocked => _state?._multiTouchLock ?? false;

  /// 当前页是否已完全落定（非拖拽、非越界、非多指接管中且精确对齐当前槽位）。
  bool get isSettled => _state?._isControllerSettled ?? false;

  /// 立即跳转到指定全局槽位（无动画，不触发手势翻页震动，可选是否通知落页）。
  bool jumpToSlot(
    int slotIndex, {
    double relativeOffset = 0.0,
    bool notifySlotChanged = false,
  }) =>
      _state?._jumpToSlotExternal(
        slotIndex,
        relativeOffset: relativeOffset,
        notifySlotChanged: notifySlotChanged,
      ) ??
      false;

  /// 双页放大后按场景坐标选择长按的原图。
  PagedSlot? imageAt(Offset point, Size viewport) {
    final state = _state;
    final slot = currentSlot;
    if (state == null || slot == null || slot.companion == null) return slot;
    final matrix = state._activePageTransform;
    final inverse = matrix == null ? null : Matrix4.tryInvert(matrix);
    final scene = inverse == null
        ? point
        : MatrixUtils.transformPoint(inverse, point);
    final right = scene.dx >= viewport.width / 2;
    return right == (state.widget.direction == ReadingDirection.rtl)
        ? slot
        : slot.companion;
  }

  /// 按稳定页身份立即跳转定位。
  bool jumpToPageId(
    PagedPageId id, {
    double relativeOffset = 0.0,
    bool notifySlotChanged = false,
  }) {
    final state = _state;
    if (state == null) return false;
    final idx = state._slots.indexWhere((s) => s.contains(id));
    if (idx < 0) return false;
    return state._jumpToSlotExternal(
      idx,
      focus: id,
      relativeOffset: relativeOffset,
      notifySlotChanged: notifySlotChanged,
    );
  }

  /// 按逻辑前后步进（`+1` 下一逻辑页，`-1` 上一逻辑页；越界触发 `onBoundaryAttempt`）。
  Future<void> step(int delta) async {
    await _state?._stepBy(delta);
  }
}

/// 独立可复用的跟手页漫视口组件（M3-4 / A3）：
/// - 支持单章或多章有序清单展平连读（`8 -> 1 -> 8` 不重不漏）及前插/裁撤无跳变保持；
/// - 左右起（RTL / LTR）仅映射物理滚动与点击方向，不重排逻辑页序；
/// - 绑定 `PagedDragTracker` + `BoundedPagePhysics`（`pageSnapping: false` 单一吸附控制器），
///   支持对称 `±30%` 位移阈值、快甩单步限制、过半反拖平滑撤回；
/// - 外层多指追踪：第二指中途介入立即撤回未落定翻页并锁定视口，全部抬起前屏蔽误触点击与落页；
/// - 横跨双页 `BoxFit.contain` 完整展示、双击 `2.4x` / 双指 `4.0x` 放大平移、页内长图适宽纵读；
/// - 唯有真正落定到新逻辑页时才触发一次 `JoveHaptics.play(..., pageTurn)` 与 `onSlotChanged`。
class PagedReaderView extends StatefulWidget {
  const PagedReaderView({
    super.key,
    required this.chapters,
    required this.imageLoader,
    this.direction = ReadingDirection.rtl,
    this.prefs = const BookReaderPrefs(),
    this.initialPageId,
    this.initialSlotIndex = 0,
    this.initialRelativeOffset = 0.0,
    this.tapZoneMode = 'classic',
    this.doubleTapScale = 2.4,
    this.maxScale = 4.0,
    this.backgroundColor,
    this.colorFilter,
    this.controller,
    this.onSlotChanged,
    this.onRelativeOffsetChanged,
    this.onBoundaryAttempt,
    this.onCenterTap,
    this.onInterceptSingleTap,
    this.onPageFrame,
    this.onZoomChanged,
    this.onHapticFeedback,
    this.onTransform,
    this.peekCachedBytes,
    this.aspectRatioOf,
    this.retryButtonKeyBuilder,
    this.pageDecorator,
    this.reloadEpochOf,
  });

  final List<ChapterManifest> chapters;
  final PagedImageLoader imageLoader;
  final ReadingDirection direction;
  final BookReaderPrefs prefs;
  final PagedPageId? initialPageId;
  final int initialSlotIndex;
  final double initialRelativeOffset;
  final String tapZoneMode;
  final double doubleTapScale;
  final double maxScale;
  final Color? backgroundColor;
  final ColorFilter? colorFilter;
  final PagedReaderController? controller;

  /// 真正落定到新逻辑页时回调（每次落页仅触发一次；反拖撤回或第二指取消不触发）。
  final ValueChanged<PagedSlot>? onSlotChanged;

  /// 页内竖长图纵向移动更新图内相对中线比例时回调。
  final void Function(PagedSlot slot, double relativeOffset)?
  onRelativeOffsetChanged;

  /// 在当前 `slots` 首尾边界继续尝试翻页时回调（`-1` 上一话方向，`+1` 下一话方向）。
  final ValueChanged<int>? onBoundaryAttempt;

  /// 单击中央菜单区（或放大态单击）时回调。
  final VoidCallback? onCenterTap;

  /// 单击手势前置拦截回调（返回 `true` 表示已被外层消费，如自动阅读首触停读，不再触发翻页或中央点击）。
  final bool Function()? onInterceptSingleTap;

  /// 单页真实解码出首帧后回调。
  final ValueChanged<PagedSlot>? onPageFrame;

  /// 当前页放大锁定状态变化时回调。
  final ValueChanged<bool>? onZoomChanged;

  /// 确认落页发出触觉反馈时的可选观察回调。
  final ValueChanged<JoveHapticCue>? onHapticFeedback;

  /// 单页缩放或平移变换变化时的可选回调（供阅读取证重新计时）。
  final VoidCallback? onTransform;

  /// 外部统一字节缓存查询（提供时不再维护内部重复字节缓存，确保内存预算与淘汰标记一致）。
  final Uint8List? Function(PagedSlot slot)? peekCachedBytes;

  /// 外部已测量的高宽比（`height / width`）查询。
  final double? Function(PagedSlot slot)? aspectRatioOf;

  /// 自定义单图失败重试按钮的 Key（默认 `paged-image-retry-<chapterIndex>-<indexInChapter>`）。
  final Key Function(PagedSlot slot)? retryButtonKeyBuilder;

  /// 可选单页图像包装器（例如接入读完取证 frame 标记）。
  final Widget Function(PagedSlot slot, Widget image)? pageDecorator;

  /// 单页外部强制重载代数（递增时触发该页重新拉取字节）。
  final int Function(PagedSlot slot)? reloadEpochOf;

  @override
  State<PagedReaderView> createState() => _PagedReaderViewState();
}

class _PagedReaderViewState extends State<PagedReaderView> {
  static const int _maxCachedPages = 24;
  static const int _maxMeasuredRatios = 512;
  static const double _boundaryOverscrollThreshold = 24.0;

  late List<PagedSlot> _slots;
  late int _settledSlot;
  PagedPageId? _currentPageId;
  late double _currentRelativeOffset;
  Matrix4? _activePageTransform;

  late PageController _pageController;
  late final PagedDragTracker _dragTracker;

  bool _pageZoomed = false;
  bool _multiTouchLock = false;
  bool _gesturePoisonedByMultiTouch = false;
  bool _suppressSlotNotification = false;
  bool _boundaryAttemptedInGesture = false;
  double _overscrollAccum = 0.0;

  final Map<int, Offset> _pointers = <int, Offset>{};
  _ActiveZoomBridge? _activeZoomBridge;
  final LinkedHashMap<String, Uint8List> _byteCache =
      LinkedHashMap<String, Uint8List>();
  final LinkedHashMap<String, double> _measuredRatios =
      LinkedHashMap<String, double>();

  PagedSlot? get _currentSlot =>
      (_slots.isNotEmpty && _settledSlot >= 0 && _settledSlot < _slots.length)
      ? _slots[_settledSlot]
      : null;

  bool get _isControllerSettled {
    if (_slots.isEmpty || _multiTouchLock) return false;
    if (_pageController.positions.length != 1) return false;
    final pos = _pageController.position;
    if (!pos.hasContentDimensions ||
        pos.isScrollingNotifier.value ||
        pos.outOfRange) {
      return false;
    }
    final page = _pageController.page;
    return page != null && (page - _settledSlot).abs() <= 0.01;
  }

  @override
  void initState() {
    super.initState();
    _slots = _composeSlots();
    _settledSlot = _resolveInitialIndex(_slots);
    _currentPageId = _initialFocus();
    _currentRelativeOffset = widget.initialRelativeOffset.clamp(0.0, 1.0);
    _dragTracker = PagedDragTracker(initialPage: _settledSlot);
    _pageController = PageController(
      initialPage: _settledSlot,
      keepPage: false,
    );
    widget.controller?._state = this;
  }

  List<PagedSlot> _composeSlots() => flattenPagedSlots(
    widget.chapters,
    prefs: widget.prefs,
    direction: widget.direction,
    aspectRatioOf: _rawAspect,
  );

  PagedPageId? _initialFocus() {
    final id = widget.initialPageId;
    final slot = _currentSlot;
    return id != null && slot != null && slot.contains(id) ? id : slot?.id;
  }

  int _resolveInitialIndex(List<PagedSlot> slots) {
    if (slots.isEmpty) return 0;
    final targetId = widget.initialPageId;
    if (targetId != null) {
      final idx = slots.indexWhere((s) => s.contains(targetId));
      if (idx >= 0) return idx;
    }
    return widget.initialSlotIndex.clamp(0, slots.length - 1);
  }

  @override
  void didUpdateWidget(PagedReaderView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller?._state = null;
      widget.controller?._state = this;
    }

    _syncSlots();
  }

  void _syncSlots() {
    final previousPart = _currentSlot?.splitPart;
    final nextSlots = _composeSlots();
    final prevId = _currentPageId;
    _slots = nextSlots;
    final validKeys = <String>{
      for (final slot in nextSlots) _cacheKeyFor(slot),
    };
    _measuredRatios.removeWhere((k, _) => !validKeys.contains(k));

    if (nextSlots.isEmpty) {
      _settledSlot = 0;
      _currentPageId = null;
      _activePageTransform = null;
      _activeZoomBridge = null;
      _updateZoomed(false);
      _dragTracker.syncSettledPage(0);
      return;
    }

    var matchedIndex = prevId == null
        ? -1
        : nextSlots.indexWhere((s) => s.contains(prevId));
    if (matchedIndex >= 0 &&
        previousPart == 2 &&
        nextSlots[matchedIndex].splitPart == 1) {
      matchedIndex++;
    }

    if (matchedIndex >= 0) {
      // 前插上一话或裁撤远端话：保持同一逻辑页、长图位置与缩放矩阵，无闪烁同步跳页，不触发落页回调。
      if (matchedIndex != _settledSlot) {
        _settledSlot = matchedIndex;
        _dragTracker.syncSettledPage(matchedIndex);
        _jumpControllerQuietly(matchedIndex);
      }
    } else {
      // 全新章节集合：按新初始定位重置。
      final resetIndex = _resolveInitialIndex(nextSlots);
      _settledSlot = resetIndex;
      _currentPageId = _initialFocus();
      _currentRelativeOffset = widget.initialRelativeOffset.clamp(0.0, 1.0);
      _activePageTransform = null;
      _activeZoomBridge = null;
      _updateZoomed(false);
      _dragTracker.syncSettledPage(resetIndex);
      _jumpControllerQuietly(resetIndex);
    }
  }

  @override
  void dispose() {
    if (widget.controller?._state == this) {
      widget.controller?._state = null;
    }
    _pageController.dispose();
    super.dispose();
  }

  void _jumpControllerQuietly(int targetPage) {
    _suppressSlotNotification = true;
    try {
      if (_pageController.hasClients) {
        _pageController.jumpToPage(targetPage);
      } else {
        _pageController.dispose();
        _pageController = PageController(
          initialPage: targetPage,
          keepPage: false,
        );
      }
    } finally {
      _suppressSlotNotification = false;
    }
  }

  bool _jumpToSlotExternal(
    int slotIndex, {
    PagedPageId? focus,
    double relativeOffset = 0.0,
    bool notifySlotChanged = false,
  }) {
    if (_slots.isEmpty) return false;
    final target = slotIndex.clamp(0, _slots.length - 1);
    final changed = target != _settledSlot;
    if (changed) {
      _activeZoomBridge = null;
    }
    setState(() {
      _settledSlot = target;
      _currentPageId = focus ?? _slots[target].id;
      _currentRelativeOffset = relativeOffset.clamp(0.0, 1.0);
      _activePageTransform = null;
      _pageZoomed = false;
    });
    widget.onZoomChanged?.call(false);
    _dragTracker.syncSettledPage(target);
    _jumpControllerQuietly(target);
    if (changed && notifySlotChanged) {
      widget.onSlotChanged?.call(_slots[target]);
    }
    return true;
  }

  void _updateZoomed(bool zoomed) {
    if (_pageZoomed == zoomed) return;
    setState(() => _pageZoomed = zoomed);
    widget.onZoomChanged?.call(zoomed);
  }

  String _cacheKeyFor(PagedSlot slot) {
    final id = slot.id;
    return '${id.bookKey}|${id.editionKey}|${id.chapterKey}|${id.revision}|${id.imageId}|${slot.page.imageToken}';
  }

  Uint8List? _peekCachedBytes(PagedSlot slot) {
    final external = widget.peekCachedBytes;
    if (external != null) return external(slot);
    return _byteCache[_cacheKeyFor(slot)];
  }

  Future<Uint8List> _loadSlotBytes(
    PagedSlot slot, {
    bool forceRetry = false,
  }) async {
    final externalCache = widget.peekCachedBytes != null;
    final key = _cacheKeyFor(slot);
    if (!externalCache) {
      if (!forceRetry) {
        final cached = _byteCache.remove(key);
        if (cached != null) {
          _byteCache[key] = cached;
          return cached;
        }
      } else {
        _byteCache.remove(key);
      }
    }

    final bytes = await widget.imageLoader(slot, forceRetry: forceRetry);
    if (!externalCache) {
      _byteCache.remove(key);
      _byteCache[key] = bytes;
      while (_byteCache.length > _maxCachedPages) {
        _byteCache.remove(_byteCache.keys.first);
      }
    }

    if (!slot.page.hasKnownSize &&
        widget.aspectRatioOf?.call(slot) == null &&
        !_measuredRatios.containsKey(key)) {
      await _measureImageRatio(key, bytes);
    }
    return bytes;
  }

  Future<void> _measureImageRatio(String cacheKey, Uint8List bytes) async {
    ui.ImmutableBuffer? buffer;
    ui.ImageDescriptor? descriptor;
    try {
      buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
      descriptor = await ui.ImageDescriptor.encoded(buffer);
      if (descriptor.width > 0 && descriptor.height > 0) {
        final ratio = descriptor.height / descriptor.width;
        void storeRatio() {
          _measuredRatios.remove(cacheKey);
          _measuredRatios[cacheKey] = ratio;
          while (_measuredRatios.length > _maxMeasuredRatios) {
            _measuredRatios.remove(_measuredRatios.keys.first);
          }
        }

        if (mounted && _measuredRatios[cacheKey] != ratio) {
          setState(() {
            storeRatio();
            if (widget.prefs.dualPage || widget.prefs.widePage != 'whole') {
              _syncSlots();
            }
          });
        } else {
          storeRatio();
        }
      }
    } catch (_) {
      // 交由 Image.memory 的 errorBuilder 处理损坏字节。
    } finally {
      descriptor?.dispose();
      buffer?.dispose();
    }
  }

  double? _rawAspect(PagedSlot slot) => slot.page.hasKnownSize
      ? slot.page.height / slot.page.width
      : widget.aspectRatioOf?.call(slot) ?? _measuredRatios[_cacheKeyFor(slot)];

  double? _longPageHeight(PagedSlot slot, Size viewport) {
    final raw = _rawAspect(slot);
    if (raw == null || raw < 1 || slot.companion != null) return null;
    final ratio = slot.region.aspect(raw);
    if (ratio < 2.0) return null;
    final height = viewport.width * ratio;
    return height > viewport.height ? height : null;
  }

  // --- 多指接管与防误翻状态机 ---

  void _onPointerDown(PointerDownEvent event) {
    if (_pointers.isEmpty) {
      _gesturePoisonedByMultiTouch = false;
      _boundaryAttemptedInGesture = false;
      _overscrollAccum = 0.0;
    }
    _pointers[event.pointer] = event.localPosition;
    if (_pointers.length >= 2) {
      _activateMultiTouchTakeover();
      if (_pointers.length == 2) {
        final pts = _pointers.values.toList(growable: false);
        _activeZoomBridge?.onMultiTouchStart(pts[0], pts[1]);
      }
    }
  }

  void _onPointerMove(PointerMoveEvent event) {
    if (_pointers.containsKey(event.pointer)) {
      _pointers[event.pointer] = event.localPosition;
      if (_pointers.length == 2) {
        final pts = _pointers.values.toList(growable: false);
        _activeZoomBridge?.onMultiTouchUpdate(pts[0], pts[1]);
      }
    }
  }

  void _onPointerUpOrCancel(PointerEvent event) {
    _pointers.remove(event.pointer);
    if (_pointers.length < 2) {
      _activeZoomBridge?.onMultiTouchEnd(_pointers.length);
    }
    if (_pointers.isEmpty && _multiTouchLock) {
      setState(() => _multiTouchLock = false);
    }
  }

  void _activateMultiTouchTakeover() {
    _gesturePoisonedByMultiTouch = true;
    _dragTracker.syncSettledPage(_settledSlot);
    if (!_multiTouchLock) {
      setState(() => _multiTouchLock = true);
    }
    if (_slots.isNotEmpty && _pageController.hasClients) {
      // 立即撤销第一指半途横拖产生的未落定翻页位移，终止 PageView 的单指拖拽活动。
      _jumpControllerQuietly(_settledSlot);
    }
  }

  bool _isTapOrCommitBlocked() =>
      _multiTouchLock || _gesturePoisonedByMultiTouch;

  // --- 点击翻页与首尾边界处理 ---

  void _handleSingleTap(Offset localPos, Size viewport) {
    if (_isTapOrCommitBlocked() || _slots.isEmpty) return;
    if (widget.onInterceptSingleTap?.call() ?? false) return;
    if (_pageZoomed || widget.tapZoneMode == 'disabled') {
      widget.onCenterTap?.call();
      return;
    }

    final width = math.max(1.0, viewport.width);
    final height = math.max(1.0, viewport.height);
    final xRatio = localPos.dx / width;
    final yRatio = localPos.dy / height;

    if (widget.tapZoneMode == 'l_shaped') {
      if (xRatio >= 0.30 &&
          xRatio <= 0.70 &&
          yRatio >= 0.25 &&
          yRatio <= 0.70) {
        widget.onCenterTap?.call();
        return;
      }
      final isPrev = xRatio < 0.30 && yRatio < 0.70;
      unawaited(_stepBy(isPrev ? -1 : 1));
      return;
    }

    if (xRatio >= 0.30 && xRatio <= 0.70) {
      widget.onCenterTap?.call();
      return;
    }
    final isNext = widget.direction == ReadingDirection.rtl
        ? xRatio < 0.30
        : xRatio > 0.70;
    unawaited(_stepBy(isNext ? 1 : -1));
  }

  Future<void> _stepBy(int delta) async {
    if (_slots.isEmpty || !_pageController.hasClients || _multiTouchLock) {
      return;
    }
    final target = _settledSlot + delta;
    if (target < 0) {
      widget.onBoundaryAttempt?.call(-1);
      return;
    }
    if (target >= _slots.length) {
      widget.onBoundaryAttempt?.call(1);
      return;
    }

    final duration = JoveMotion.duration(context, JoveMotion.tapScroll);
    if (duration == Duration.zero) {
      _jumpControllerQuietly(target);
      _commitSettledSlot(target);
      return;
    }
    await _pageController.animateToPage(
      target,
      duration: duration,
      curve: JoveMotion.ease,
    );
  }

  void _fireBoundaryAttemptOnce(int direction) {
    if (_boundaryAttemptedInGesture || _multiTouchLock) return;
    _boundaryAttemptedInGesture = true;
    widget.onBoundaryAttempt?.call(direction);
  }

  // --- 滚动通知与单次落页确认 ---

  bool _handleScrollNotification(ScrollNotification notification) {
    if (notification.depth != 0 || _slots.isEmpty) return false;

    if (notification is ScrollStartNotification) {
      if (!_suppressSlotNotification &&
          !_multiTouchLock &&
          notification.dragDetails != null) {
        _boundaryAttemptedInGesture = false;
        _overscrollAccum = 0.0;
        _dragTracker.beginDrag(
          originPage: _settledSlot,
          startPixels: notification.metrics.pixels,
          viewportDimension: notification.metrics.viewportDimension,
        );
      }
      return false;
    }

    if (notification is ScrollUpdateNotification) {
      if (!_suppressSlotNotification &&
          !_multiTouchLock &&
          notification.dragDetails != null) {
        final metrics = notification.metrics;
        _dragTracker.updateDrag(metrics.pixels);
        if (_settledSlot == 0 &&
            metrics.pixels <=
                metrics.minScrollExtent - _boundaryOverscrollThreshold) {
          _fireBoundaryAttemptOnce(-1);
        } else if (_settledSlot == _slots.length - 1 &&
            metrics.pixels >=
                metrics.maxScrollExtent + _boundaryOverscrollThreshold) {
          _fireBoundaryAttemptOnce(1);
        }
      }
      return false;
    }

    if (notification is OverscrollNotification) {
      if (!_suppressSlotNotification &&
          !_multiTouchLock &&
          notification.dragDetails != null) {
        _overscrollAccum += notification.overscroll;
        if (_settledSlot == 0 &&
            _overscrollAccum <= -_boundaryOverscrollThreshold) {
          _fireBoundaryAttemptOnce(-1);
        } else if (_settledSlot == _slots.length - 1 &&
            _overscrollAccum >= _boundaryOverscrollThreshold) {
          _fireBoundaryAttemptOnce(1);
        }
      }
      return false;
    }

    if (notification is ScrollEndNotification) {
      _dragTracker.endDrag();
      if (_suppressSlotNotification || _multiTouchLock) return false;
      final metrics = notification.metrics;
      if (metrics is! PageMetrics) return false;
      final rawPage = metrics.page;
      if (rawPage == null) return false;
      final settled = rawPage.round().clamp(0, _slots.length - 1);
      if ((rawPage - settled).abs() > 0.05) return false;
      if (settled != _settledSlot) {
        _commitSettledSlot(settled, settledPixels: metrics.pixels);
      }
      return false;
    }

    return false;
  }

  void _commitSettledSlot(int nextSlot, {double? settledPixels}) {
    if (nextSlot == _settledSlot ||
        nextSlot < 0 ||
        nextSlot >= _slots.length ||
        _multiTouchLock) {
      return;
    }
    final slot = _slots[nextSlot];
    JoveHaptics.play(context, JoveHapticCue.pageTurn);
    widget.onHapticFeedback?.call(JoveHapticCue.pageTurn);
    final wasZoomed = _pageZoomed;
    _activeZoomBridge = null;
    setState(() {
      _settledSlot = nextSlot;
      _currentPageId = slot.id;
      _currentRelativeOffset = 0.0;
      _activePageTransform = null;
      _pageZoomed = false;
    });
    if (wasZoomed) {
      widget.onZoomChanged?.call(false);
    }
    _dragTracker.syncSettledPage(nextSlot, settledPixels: settledPixels);
    widget.onSlotChanged?.call(slot);
  }

  @override
  Widget build(BuildContext context) {
    final colors = JoveColors.of(context);
    final bgColor = widget.backgroundColor ?? colors.readerBackdrop;

    if (_slots.isEmpty) {
      return ColoredBox(color: bgColor, child: const SizedBox.expand());
    }

    return ColoredBox(
      color: bgColor,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final viewport = Size(
            math.max(1.0, constraints.maxWidth),
            math.max(1.0, constraints.maxHeight),
          );
          final isRtl = widget.direction == ReadingDirection.rtl;
          final lockScroll = _pageZoomed || _multiTouchLock;

          Widget canvas = Listener(
            behavior: HitTestBehavior.translucent,
            onPointerDown: _onPointerDown,
            onPointerMove: _onPointerMove,
            onPointerUp: _onPointerUpOrCancel,
            onPointerCancel: _onPointerUpOrCancel,
            child: NotificationListener<ScrollNotification>(
              onNotification: _handleScrollNotification,
              child: PageView.builder(
                key: Key('reader-paged-canvas-${isRtl ? 'rtl' : 'ltr'}'),
                controller: _pageController,
                reverse: isRtl,
                // 禁用内置 PageScrollPhysics 双重吸附，唯一交由 BoundedPagePhysics 决策落点。
                pageSnapping: false,
                physics: lockScroll
                    ? const NeverScrollableScrollPhysics()
                    : BoundedPagePhysics(tracker: _dragTracker),
                itemCount: _slots.length,
                itemBuilder: (context, index) {
                  final slot = _slots[index];
                  final isCurrent = index == _settledSlot;
                  final longHeight = _longPageHeight(slot, viewport);
                  final other = slot.companion;
                  bool active() =>
                      _currentSlot?.id == slot.id &&
                      _currentSlot?.splitPart == slot.splitPart;
                  Widget zoomable(Widget content) => _PagedZoomableItem(
                    key: ValueKey((_cacheKeyFor(slot), slot.splitPart)),
                    isActivePage: isCurrent,
                    onBindBridge: (bridge, {required bool active}) {
                      if (active && index == _settledSlot) {
                        _activeZoomBridge = bridge;
                      } else if (identical(_activeZoomBridge, bridge)) {
                        _activeZoomBridge = null;
                      }
                    },
                    viewport: viewport,
                    longPageHeight: longHeight,
                    initialOffset: isCurrent ? _currentRelativeOffset : 0.0,
                    restoredTransform: isCurrent ? _activePageTransform : null,
                    doubleTapScale: widget.doubleTapScale,
                    maxScale: widget.maxScale,
                    isGestureBlocked: _isTapOrCommitBlocked,
                    onRelativeOffsetChanged: (offset) {
                      if (!active()) return;
                      _currentRelativeOffset = offset;
                      widget.onRelativeOffsetChanged?.call(slot, offset);
                    },
                    onTransformChanged: (matrix) {
                      if (active()) _activePageTransform = matrix.clone();
                      widget.onTransform?.call();
                    },
                    onZoomStateChanged: (zoomed) {
                      if (active()) _updateZoomed(zoomed);
                    },
                    onSingleTap: (localPos) =>
                        _handleSingleTap(localPos, viewport),
                    child: content,
                  );

                  Widget tile(PagedSlot image, {Alignment? alignment}) {
                    return _PagedImageTile(
                      key: ValueKey((image.id, image.splitPart)),
                      slot: image,
                      reloadEpoch: widget.reloadEpochOf?.call(image) ?? 0,
                      retryButtonKey: widget.retryButtonKeyBuilder?.call(image),
                      initialCachedBytes: _peekCachedBytes(image),
                      fit: longHeight == null
                          ? BoxFit.contain
                          : BoxFit.fitWidth,
                      backgroundColor: bgColor,
                      loader: ({bool forceRetry = false}) =>
                          _loadSlotBytes(image, forceRetry: forceRetry),
                      onFrame: () => widget.onPageFrame?.call(image),
                      placeholderBuilder: (child) => other == null
                          ? GestureDetector(
                              behavior: HitTestBehavior.opaque,
                              onTapUp: (tap) =>
                                  _handleSingleTap(tap.localPosition, viewport),
                              child: child,
                            )
                          : child,
                      imageBuilder: (raw) {
                        final content = image.region.apply(
                          raw,
                          _rawAspect(image),
                          alignment: alignment,
                        );
                        // 拖动时两个半页会同时挂载，取证只绑定已落定的那一半。
                        final decorated = image.splitPart != 0 && !isCurrent
                            ? content
                            : widget.pageDecorator?.call(image, content) ??
                                  content;
                        return other == null ? zoomable(decorated) : decorated;
                      },
                    );
                  }

                  if (other == null) return tile(slot);
                  return zoomable(
                    Row(
                      textDirection: TextDirection.ltr,
                      children: [
                        Expanded(
                          child: tile(
                            isRtl ? other : slot,
                            alignment: Alignment.centerRight,
                          ),
                        ),
                        Expanded(
                          child: tile(
                            isRtl ? slot : other,
                            alignment: Alignment.centerLeft,
                          ),
                        ),
                      ],
                    ),
                  );
                },
              ),
            ),
          );

          final filter = widget.colorFilter;
          if (filter != null) {
            canvas = ColorFiltered(colorFilter: filter, child: canvas);
          }
          return canvas;
        },
      ),
    );
  }
}

class _PagedImageTile extends StatefulWidget {
  const _PagedImageTile({
    super.key,
    required this.slot,
    this.reloadEpoch = 0,
    this.retryButtonKey,
    required this.initialCachedBytes,
    required this.fit,
    required this.backgroundColor,
    required this.loader,
    required this.onFrame,
    required this.placeholderBuilder,
    required this.imageBuilder,
  });

  final PagedSlot slot;
  final int reloadEpoch;
  final Key? retryButtonKey;
  final Uint8List? initialCachedBytes;
  final BoxFit fit;
  final Color backgroundColor;
  final Future<Uint8List> Function({bool forceRetry}) loader;
  final VoidCallback onFrame;
  final Widget Function(Widget child) placeholderBuilder;
  final Widget Function(Widget image) imageBuilder;

  @override
  State<_PagedImageTile> createState() => _PagedImageTileState();
}

class _PagedImageTileState extends State<_PagedImageTile> {
  Uint8List? _bytes;
  bool _hasFrame = false;
  String? _error;
  int _ticket = 0;

  @override
  void initState() {
    super.initState();
    // 命中同步内存缓存时当帧直出，保证前插/裁撤重映射 jumpToPage 零闪烁。
    final cached = widget.initialCachedBytes;
    if (cached != null) {
      _bytes = cached;
    } else {
      _fetch(forceRetry: false);
    }
  }

  @override
  void didUpdateWidget(covariant _PagedImageTile oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.reloadEpoch != oldWidget.reloadEpoch) {
      _fetch(forceRetry: true);
    }
  }

  void _fetch({required bool forceRetry}) {
    final ticket = ++_ticket;
    setState(() {
      if (forceRetry) _bytes = null;
      _hasFrame = false;
      _error = null;
    });
    unawaited(
      widget
          .loader(forceRetry: forceRetry)
          .then((data) {
            if (!mounted || ticket != _ticket) return;
            setState(() => _bytes = data);
          })
          .catchError((Object e) {
            if (!mounted || ticket != _ticket) return;
            setState(() => _error = e.toString());
          }),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = JoveColors.of(context);
    final bytes = _bytes;
    if (bytes != null) {
      return Image.memory(
        bytes,
        fit: widget.fit,
        gaplessPlayback: true,
        filterQuality: FilterQuality.medium,
        frameBuilder: (_, child, frame, _) {
          if (frame == null) {
            return widget.placeholderBuilder(_loadingPlaceholder(colors));
          }
          if (!_hasFrame) {
            _hasFrame = true;
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (mounted && _hasFrame) widget.onFrame();
            });
          }
          return widget.imageBuilder(child);
        },
        errorBuilder: (_, _, _) =>
            widget.placeholderBuilder(_errorPlaceholder(colors, '图片解码失败')),
      );
    }
    return widget.placeholderBuilder(
      _error == null
          ? _loadingPlaceholder(colors)
          : _errorPlaceholder(colors, _error!),
    );
  }

  Widget _loadingPlaceholder(JoveColors colors) {
    return ColoredBox(
      color: widget.backgroundColor,
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              '${widget.slot.indexInChapter + 1}',
              style: TextStyle(
                fontSize: 22,
                fontWeight: FontWeight.w700,
                color: colors.subtle.withValues(alpha: 0.45),
              ),
            ),
            const SizedBox(height: 8),
            SizedBox(
              width: 18,
              height: 18,
              child: CircularProgressIndicator(
                strokeWidth: 1.8,
                color: colors.subtle,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _errorPlaceholder(JoveColors colors, String reason) {
    return ColoredBox(
      color: widget.backgroundColor,
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.broken_image_outlined, size: 28, color: colors.subtle),
            const SizedBox(height: 6),
            Text(
              '第 ${widget.slot.indexInChapter + 1} 图加载失败',
              style: TextStyle(fontSize: 12.5, color: colors.muted),
            ),
            if (reason.isNotEmpty) ...[
              const SizedBox(height: 4),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 24),
                child: Text(
                  reason,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 11, color: colors.subtle),
                ),
              ),
            ],
            const SizedBox(height: 8),
            OutlinedButton(
              key:
                  widget.retryButtonKey ??
                  Key(
                    'paged-image-retry-${widget.slot.chapterIndex}-${widget.slot.indexInChapter}',
                  ),
              onPressed: () => _fetch(forceRetry: true),
              child: const Text('重试此图'),
            ),
          ],
        ),
      ),
    );
  }
}

class _ActiveZoomBridge {
  _ActiveZoomBridge({
    required this.onMultiTouchStart,
    required this.onMultiTouchUpdate,
    required this.onMultiTouchEnd,
  });

  final void Function(Offset p1, Offset p2) onMultiTouchStart;
  final void Function(Offset p1, Offset p2) onMultiTouchUpdate;
  final void Function(int remainingPointers) onMultiTouchEnd;
}

/// 页漫单页缩放与长图纵读容器：
/// - 支持双击定点放大（默认 `2.4x`）与再次双击复原；
/// - 支持双指捏合缩放（最高 `4.0x`），含第一指横拖半页后第二指中途按下的无缝缩放接管；
/// - 放大态锁定外层 `PageView` 横向滚动，优先页内四向平移；
/// - 页内长图（`height / width >= 2` 且适宽高度超过视口）支持适宽满宽纵读与中线 `relativeOffset` 报告。
class _PagedZoomableItem extends StatefulWidget {
  const _PagedZoomableItem({
    super.key,
    required this.isActivePage,
    required this.onBindBridge,
    required this.viewport,
    required this.longPageHeight,
    required this.initialOffset,
    this.restoredTransform,
    required this.doubleTapScale,
    required this.maxScale,
    required this.isGestureBlocked,
    required this.onRelativeOffsetChanged,
    required this.onTransformChanged,
    required this.onZoomStateChanged,
    required this.onSingleTap,
    required this.child,
  });

  final bool isActivePage;
  final void Function(_ActiveZoomBridge bridge, {required bool active})
  onBindBridge;
  final Size viewport;
  final double? longPageHeight;
  final double initialOffset;
  final Matrix4? restoredTransform;
  final double doubleTapScale;
  final double maxScale;
  final bool Function() isGestureBlocked;
  final ValueChanged<double> onRelativeOffsetChanged;
  final ValueChanged<Matrix4> onTransformChanged;
  final ValueChanged<bool> onZoomStateChanged;
  final ValueChanged<Offset> onSingleTap;
  final Widget child;

  @override
  State<_PagedZoomableItem> createState() => _PagedZoomableItemState();
}

class _PagedZoomableItemState extends State<_PagedZoomableItem> {
  late final TransformationController _transform;
  late final _ActiveZoomBridge _bridge;
  Offset _lastTapPos = Offset.zero;
  bool _suppressReport = false;

  // 接收外层完整视口双指触点（即使第二指按在刚露出的邻页区域也能无缝接管当前页缩放）。
  int _externalPointerCount = 0;
  bool _viewerHandlingMultiTouch = false;
  Matrix4? _fallbackBaseMatrix;
  Offset? _fallbackInitialFocal;
  double? _fallbackInitialSpan;

  @override
  void initState() {
    super.initState();
    final initialMatrix =
        widget.restoredTransform?.clone() ?? _fitAt(widget.initialOffset);
    _transform = TransformationController(initialMatrix)
      ..addListener(_onTransformUpdated);
    _bridge = _ActiveZoomBridge(
      onMultiTouchStart: _handleExternalMultiTouchStart,
      onMultiTouchUpdate: _handleExternalMultiTouchUpdate,
      onMultiTouchEnd: _handleExternalMultiTouchEnd,
    );
    if (widget.isActivePage) {
      widget.onBindBridge(_bridge, active: true);
    }
    if (_isZoomed) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _syncZoomFlag();
      });
    }
  }

  @override
  void didUpdateWidget(_PagedZoomableItem oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.isActivePage != oldWidget.isActivePage) {
      widget.onBindBridge(_bridge, active: widget.isActivePage);
    }
    if (oldWidget.viewport != widget.viewport ||
        oldWidget.longPageHeight != widget.longPageHeight) {
      _suppressReport = true;
      try {
        _transform.value = _fitAt(widget.initialOffset);
      } finally {
        _suppressReport = false;
      }
      widget.onTransformChanged(_transform.value);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _syncZoomFlag();
      });
    }
  }

  @override
  void dispose() {
    widget.onBindBridge(_bridge, active: false);
    _transform.removeListener(_onTransformUpdated);
    _transform.dispose();
    super.dispose();
  }

  Matrix4 _fitAt(double offset) {
    final height = widget.longPageHeight;
    if (height == null) return Matrix4.identity();
    final visible = widget.viewport.height;
    final top = pagedTopForOffset(
      height,
      visible,
      offset,
    ).clamp(0.0, math.max(0.0, height - visible)).toDouble();
    return Matrix4.translationValues(0, -top, 0);
  }

  double get _centerOffset {
    final height = widget.longPageHeight;
    if (height == null || height <= 0) return 0.0;
    final center = _transform.toScene(widget.viewport.center(Offset.zero));
    return (center.dy / height).clamp(0.0, 1.0);
  }

  bool get _isZoomed => _transform.value.getMaxScaleOnAxis() > 1.04;

  void _onTransformUpdated() {
    if (_suppressReport) return;
    widget.onTransformChanged(_transform.value);
    if (widget.longPageHeight != null) {
      widget.onRelativeOffsetChanged(_centerOffset);
    }
  }

  void _syncZoomFlag() {
    final locked = _isZoomed || _externalPointerCount >= 2;
    widget.onZoomStateChanged(locked);
    if (mounted) setState(() {});
  }

  Matrix4 _buildClampedMatrix({
    required double scale,
    required Offset focalScreen,
    required Offset focalScene,
  }) {
    final clampedScale = scale.clamp(1.0, widget.maxScale);
    final contentWidth = widget.viewport.width;
    final contentHeight = widget.longPageHeight ?? widget.viewport.height;
    final minTx = math.min(
      0.0,
      widget.viewport.width - contentWidth * clampedScale,
    );
    final minTy = math.min(
      0.0,
      widget.viewport.height - contentHeight * clampedScale,
    );
    final tx = (focalScreen.dx - focalScene.dx * clampedScale).clamp(
      minTx,
      0.0,
    );
    final ty = (focalScreen.dy - focalScene.dy * clampedScale).clamp(
      minTy,
      0.0,
    );
    return Matrix4.translationValues(tx, ty, 0)
      ..scaleByDouble(clampedScale, clampedScale, 1, 1);
  }

  void _handleDoubleTap() {
    if (widget.isGestureBlocked()) return;
    if (_isZoomed) {
      _transform.value = _fitAt(
        widget.longPageHeight != null ? _centerOffset : 0.0,
      );
    } else {
      final sceneTap = _transform.toScene(_lastTapPos);
      _transform.value = _buildClampedMatrix(
        scale: widget.doubleTapScale,
        focalScreen: _lastTapPos,
        focalScene: sceneTap,
      );
    }
    _syncZoomFlag();
  }

  void _handleExternalMultiTouchStart(Offset p1, Offset p2) {
    _externalPointerCount = 2;
    final span = (p2 - p1).distance;
    if (span >= 4.0) {
      _fallbackBaseMatrix = _transform.value.clone();
      _fallbackInitialFocal = Offset(
        (p1.dx + p2.dx) * 0.5,
        (p1.dy + p2.dy) * 0.5,
      );
      _fallbackInitialSpan = span;
    }
    _syncZoomFlag();
  }

  void _handleExternalMultiTouchUpdate(Offset p1, Offset p2) {
    _externalPointerCount = 2;
    if (_viewerHandlingMultiTouch) return;
    if (_fallbackBaseMatrix == null ||
        _fallbackInitialFocal == null ||
        _fallbackInitialSpan == null ||
        _fallbackInitialSpan! < 4.0) {
      _handleExternalMultiTouchStart(p1, p2);
      return;
    }

    final currentSpan = (p2 - p1).distance;
    if (currentSpan < 2.0) return;

    final currentFocal = Offset((p1.dx + p2.dx) * 0.5, (p1.dy + p2.dy) * 0.5);
    final baseMatrix = _fallbackBaseMatrix!;
    final baseScale = baseMatrix.getMaxScaleOnAxis();
    final targetScale = (baseScale * (currentSpan / _fallbackInitialSpan!))
        .clamp(1.0, widget.maxScale);

    final inverse = Matrix4.tryInvert(baseMatrix);
    final sceneFocal = inverse != null
        ? MatrixUtils.transformPoint(inverse, _fallbackInitialFocal!)
        : _fallbackInitialFocal!;

    _transform.value = _buildClampedMatrix(
      scale: targetScale,
      focalScreen: currentFocal,
      focalScene: sceneFocal,
    );
    _syncZoomFlag();
  }

  void _handleExternalMultiTouchEnd(int remainingPointers) {
    _externalPointerCount = remainingPointers;
    _fallbackBaseMatrix = null;
    _fallbackInitialFocal = null;
    _fallbackInitialSpan = null;
    if (remainingPointers == 0) {
      _viewerHandlingMultiTouch = false;
    }
    _syncZoomFlag();
  }

  @override
  Widget build(BuildContext context) {
    final zoomed = _isZoomed;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTapDown: (d) => _lastTapPos = d.localPosition,
      onTap: () {
        if (widget.isGestureBlocked()) return;
        if (_isZoomed) {
          widget.onSingleTap(
            Offset(widget.viewport.width * 0.5, widget.viewport.height * 0.5),
          );
        } else {
          widget.onSingleTap(_lastTapPos);
        }
      },
      onDoubleTapDown: (d) => _lastTapPos = d.localPosition,
      onDoubleTap: _handleDoubleTap,
      child: InteractiveViewer(
        transformationController: _transform,
        minScale: 1.0,
        maxScale: widget.maxScale,
        constrained: widget.longPageHeight == null,
        panEnabled: widget.longPageHeight != null || zoomed,
        onInteractionStart: (details) {
          if (details.pointerCount >= 2) {
            _viewerHandlingMultiTouch = true;
          }
        },
        onInteractionEnd: (_) {
          _viewerHandlingMultiTouch = false;
          _syncZoomFlag();
        },
        child: SizedBox(
          width: widget.viewport.width,
          height: widget.longPageHeight ?? widget.viewport.height,
          child: widget.child,
        ),
      ),
    );
  }
}
