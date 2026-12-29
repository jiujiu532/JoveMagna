import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

/// 跟踪页漫单次横向拖拽的起始落定页与末段有效运动方向，
/// 支撑对称位移翻页阈值（±distanceThresholdFraction）与过半反拖撤回。
class PagedDragTracker {
  PagedDragTracker({this.directionEpsilonPixels = 2.0, int initialPage = 0})
    : _originPage = initialPage;

  /// 识别末段方向反转的最小回撤死区（逻辑像素），过滤手指驻留微颤。
  final double directionEpsilonPixels;

  int _originPage;
  double _originPixels = 0.0;
  double _currentPixels = 0.0;
  double _extremePixels = 0.0;
  int _lastDirectionSign = 0;
  bool _dragging = false;

  /// 本次拖拽手势起始时的已落定逻辑页下标。
  int get originPage => _originPage;

  /// 末段有效拖动方向：`+1` 向下一逻辑页（pixels 增大），`-1` 向上一逻辑页（pixels 减小），`0` 未发生有效位移。
  int get lastDirectionSign => _lastDirectionSign;

  /// 当前是否处于活跃用户拖拽阶段。
  bool get isDragging => _dragging;

  /// 当前末段有效拖动方向是否与相对起始页的位移方向相反（反向回拉）。
  bool get reversed {
    if (_lastDirectionSign == 0) return false;
    final deltaFromOrigin = _currentPixels - _originPixels;
    if (deltaFromOrigin > 0.5) return _lastDirectionSign < 0;
    if (deltaFromOrigin < -0.5) return _lastDirectionSign > 0;
    return false;
  }

  /// 同步非拖拽态下的已确认落定页（初始化、跳页、前插重映射或落页完成时调用）。
  void syncSettledPage(int page, {double? settledPixels}) {
    _originPage = page;
    if (settledPixels != null) {
      _originPixels = settledPixels;
      _currentPixels = settledPixels;
      _extremePixels = settledPixels;
    }
    _lastDirectionSign = 0;
    _dragging = false;
  }

  /// 开始一次新的横向拖拽。
  void beginDrag({
    required int originPage,
    required double startPixels,
    double? viewportDimension,
  }) {
    _originPage = originPage;
    _originPixels = (viewportDimension != null && viewportDimension > 0)
        ? originPage * viewportDimension
        : startPixels;
    _currentPixels = startPixels;
    _extremePixels = startPixels;
    _lastDirectionSign = 0;
    _dragging = true;
  }

  /// 更新拖拽过程中的滚动像素位置，采用极值回撤算法精确捕获慢速或快速反拉。
  void updateDrag(double currentPixels) {
    if (!_dragging) {
      _originPixels = currentPixels;
      _extremePixels = currentPixels;
      _lastDirectionSign = 0;
      _dragging = true;
    }
    _currentPixels = currentPixels;

    if (_lastDirectionSign == 0) {
      final delta = currentPixels - _extremePixels;
      if (delta.abs() >= directionEpsilonPixels) {
        _lastDirectionSign = delta > 0 ? 1 : -1;
        _extremePixels = currentPixels;
      }
      return;
    }

    if (_lastDirectionSign > 0) {
      if (currentPixels > _extremePixels) {
        _extremePixels = currentPixels;
      } else if (_extremePixels - currentPixels >= directionEpsilonPixels) {
        _lastDirectionSign = -1;
        _extremePixels = currentPixels;
      }
    } else {
      if (currentPixels < _extremePixels) {
        _extremePixels = currentPixels;
      } else if (currentPixels - _extremePixels >= directionEpsilonPixels) {
        _lastDirectionSign = 1;
        _extremePixels = currentPixels;
      }
    }
  }

  /// 给定相对于 [originPage] 的页位移 `page - originPage`，判断是否处于末段反拖回撤状态。
  bool isReversedFor(double displacementPages) {
    if (_lastDirectionSign == 0) return false;
    if (displacementPages > 1e-4) return _lastDirectionSign < 0;
    if (displacementPages < -1e-4) return _lastDirectionSign > 0;
    return false;
  }

  /// 标记本次用户拖拽手势已结束（在松手转入惯性/回弹后调用）。
  void endDrag() {
    _dragging = false;
  }
}

/// 跟手页漫翻页物理：
/// - 以拖拽起始落定页 `originPage` 为对称基准，前翻（`+0.30`）与回翻（`-0.30`）阈值完全一致；
/// - 支持过半反拖可撤：哪怕已拖过半看到邻页，只要末段反向回拉或松手速度反向，平滑弹回 `originPage`；
/// - 高速快甩严格单步夹紧在 `[originPage - 1, originPage + 1]`，一次最多翻 1 页；
/// - 保留 `const BoundedPagePhysics()` 无参默认构造以向后兼容既有调用点。
class BoundedPagePhysics extends ScrollPhysics {
  const BoundedPagePhysics({
    super.parent,
    this.distanceThresholdFraction = 0.30,
    this.velocityThreshold = 340.0,
    this.tracker,
  });

  final double distanceThresholdFraction;
  final double velocityThreshold;
  final PagedDragTracker? tracker;

  @override
  BoundedPagePhysics applyTo(ScrollPhysics? ancestor) => BoundedPagePhysics(
    parent: buildParent(ancestor),
    distanceThresholdFraction: distanceThresholdFraction,
    velocityThreshold: velocityThreshold,
    tracker: tracker,
  );

  @override
  bool shouldUpdate(covariant ScrollPhysics old) {
    if (old is BoundedPagePhysics &&
        (old.distanceThresholdFraction != distanceThresholdFraction ||
            old.velocityThreshold != velocityThreshold ||
            old.tracker != tracker)) {
      return true;
    }
    return super.shouldUpdate(old);
  }

  double _getPage(ScrollMetrics position) {
    if (position is PageMetrics) {
      return position.page ?? 0.0;
    }
    final extent = position.viewportDimension;
    if (extent <= 0) return 0.0;
    return position.pixels / extent;
  }

  int _resolveTargetPage(
    ScrollMetrics position,
    Tolerance tolerance,
    double velocity,
  ) {
    final extent = position.viewportDimension;
    final maxPage = extent > 0
        ? math.max(0, (position.maxScrollExtent / extent).round())
        : 0;
    final page = _getPage(position);
    final activeTracker = tracker;

    if (activeTracker != null) {
      final origin = activeTracker.originPage.clamp(0, maxPage);
      if (!activeTracker.isDragging) {
        return page.round().clamp(0, maxPage);
      }

      final displacement = page - origin;
      final velocityOpposesDisplacement =
          displacement.abs() > 1e-4 &&
          velocity.abs() > tolerance.velocity &&
          displacement * velocity < 0;
      final draggedBack =
          activeTracker.isReversedFor(displacement) ||
          activeTracker.reversed ||
          velocityOpposesDisplacement;

      if (draggedBack) {
        return origin;
      }

      int candidate;
      if (velocity.abs() >= velocityThreshold) {
        if (velocity > 0) {
          candidate = displacement >= -0.03 ? origin + 1 : origin;
        } else {
          candidate = displacement <= 0.03 ? origin - 1 : origin;
        }
      } else if (displacement >= distanceThresholdFraction) {
        candidate = origin + 1;
      } else if (displacement <= -distanceThresholdFraction) {
        candidate = origin - 1;
      } else {
        candidate = origin;
      }

      return candidate
          .clamp(math.max(0, origin - 1), math.min(maxPage, origin + 1))
          .toInt();
    }

    // 无 tracker 时的兼容路径：对称最近页与速度判定。
    final basePage = page.floor();
    final fraction = page - basePage;
    int targetPage;
    if (velocity.abs() >= velocityThreshold) {
      if (velocity > 0) {
        targetPage = fraction > 0.03 ? basePage + 1 : basePage;
      } else {
        targetPage = fraction < 0.97 ? basePage : basePage + 1;
      }
    } else {
      targetPage = page.round();
    }
    return targetPage.clamp(0, maxPage);
  }

  @override
  Simulation? createBallisticSimulation(
    ScrollMetrics position,
    double velocity,
  ) {
    if ((velocity <= 0.0 && position.pixels <= position.minScrollExtent) ||
        (velocity >= 0.0 && position.pixels >= position.maxScrollExtent)) {
      return super.createBallisticSimulation(position, velocity);
    }
    final extent = position.viewportDimension;
    if (extent <= 0) return null;

    final tolerance = toleranceFor(position);
    final targetPage = _resolveTargetPage(position, tolerance, velocity);
    final target = targetPage * extent;
    final distance = target - position.pixels;
    if (distance.abs() < tolerance.distance &&
        velocity.abs() < tolerance.velocity) {
      return null;
    }

    // 当反向回撤弹回 originPage 时，限制过大反向初速度以避免弹簧越过 originPage 闪出另一侧邻页。
    double effectiveVelocity = velocity;
    final activeTracker = tracker;
    if (activeTracker != null &&
        activeTracker.isDragging &&
        targetPage == activeTracker.originPage &&
        distance * velocity > 0) {
      final omega = math.sqrt(spring.stiffness / spring.mass);
      final maxNoOvershootSpeed = omega * distance.abs();
      if (velocity.abs() > maxNoOvershootSpeed) {
        effectiveVelocity = velocity.sign * maxNoOvershootSpeed;
      }
    }

    return ScrollSpringSimulation(
      spring,
      position.pixels,
      target,
      effectiveVelocity,
      tolerance: tolerance,
    );
  }

  @override
  bool get allowSelectionEdgeScrolling => false;

  @override
  bool get allowImplicitScrolling => false;
}
