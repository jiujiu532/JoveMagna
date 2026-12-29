import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui';

import 'package:flutter/scheduler.dart';
import 'package:material_ui/material_ui.dart';

import '../core/haptics.dart';
import '../core/models.dart';
import '../core/motion_tokens.dart';
import '../core/theme.dart';
import '../ui/glass_surface.dart';

/// 章内滑轨定位目标：`imageIndex` 为本话图片序号（0-based），`relativeOffset` 为图内纵向比例 `[0.0, 1.0]`。
typedef ReaderScrubTarget = ({int imageIndex, double relativeOffset});

/// 条漫单图适宽正文高度测量值（不含图间间隙）。
typedef ReaderStripPageMetric = ({double height, bool measured});

double _sanitizeOffset(double value) {
  if (!value.isFinite) return 0.0;
  return value.clamp(0.0, 1.0);
}

String _formatScrubPreviewLabel({
  required ReadingMode mode,
  required ReaderScrubTarget target,
  required int totalCount,
}) {
  final total = math.max(1, totalCount);
  final pageNo = target.imageIndex.clamp(0, total - 1) + 1;
  if (mode == ReadingMode.paged) {
    return '第 $pageNo / $total 页';
  }
  final rel = _sanitizeOffset(target.relativeOffset);
  if (rel <= 0.005) {
    return '第 $pageNo/$total 张 · 图顶';
  }
  final pct = (rel * 100).round().clamp(1, 100);
  return '第 $pageNo/$total 张 · 图内 $pct%';
}

/// 拖动开始时冻结的本话映射快照，避免异步补高在手指移动中改变手下目标。
class _ScrubMappingSnapshot {
  const _ScrubMappingSnapshot({
    required this.mode,
    required this.reversed,
    required this.totalCount,
    required this.stripPages,
    required this.hasAllMeasuredHeights,
    required this.cumulativeHeights,
    required this.totalHeight,
  });

  factory _ScrubMappingSnapshot.capture({
    required ReadingMode mode,
    required bool reversed,
    required int totalCount,
    required List<ReaderStripPageMetric> stripPages,
  }) {
    final frozenPages = List<ReaderStripPageMetric>.unmodifiable(stripPages);
    final effectiveReversed = mode == ReadingMode.paged && reversed;
    final allMeasured =
        mode == ReadingMode.webtoon &&
        totalCount > 0 &&
        frozenPages.length == totalCount &&
        frozenPages.every(
          (p) => p.measured && p.height.isFinite && p.height > 0,
        );
    if (!allMeasured) {
      return _ScrubMappingSnapshot(
        mode: mode,
        reversed: effectiveReversed,
        totalCount: totalCount,
        stripPages: frozenPages,
        hasAllMeasuredHeights: false,
        cumulativeHeights: const <double>[],
        totalHeight: 0.0,
      );
    }
    final cumulative = List<double>.filled(totalCount + 1, 0.0);
    var sum = 0.0;
    for (var i = 0; i < totalCount; i++) {
      sum += frozenPages[i].height;
      cumulative[i + 1] = sum;
    }
    return _ScrubMappingSnapshot(
      mode: mode,
      reversed: effectiveReversed,
      totalCount: totalCount,
      stripPages: frozenPages,
      hasAllMeasuredHeights: sum > 0,
      cumulativeHeights: cumulative,
      totalHeight: sum,
    );
  }

  final ReadingMode mode;
  final bool reversed;
  final int totalCount;
  final List<ReaderStripPageMetric> stripPages;
  final bool hasAllMeasuredHeights;
  final List<double> cumulativeHeights;
  final double totalHeight;

  ReaderScrubTarget targetForVisualRatio(double visualRatio) {
    final clampedVisual = _sanitizeOffset(visualRatio);
    if (totalCount <= 0) {
      return (imageIndex: 0, relativeOffset: 0.0);
    }
    if (mode == ReadingMode.paged) {
      if (totalCount <= 1) {
        return (imageIndex: 0, relativeOffset: 0.0);
      }
      final progress = reversed ? (1.0 - clampedVisual) : clampedVisual;
      final idx = (progress * (totalCount - 1)).round().clamp(
        0,
        totalCount - 1,
      );
      return (imageIndex: idx, relativeOffset: 0.0);
    }

    // 条漫模式：仅映射当前话，绝不估算整本书。
    final progress = clampedVisual;
    if (progress <= 0.0) {
      return (imageIndex: 0, relativeOffset: 0.0);
    }
    if (progress >= 1.0) {
      return (imageIndex: totalCount - 1, relativeOffset: 1.0);
    }

    if (hasAllMeasuredHeights && totalHeight > 0) {
      final y = progress * totalHeight;
      var low = 0;
      var high = totalCount - 1;
      while (low < high) {
        final mid = (low + high) >> 1;
        if (y < cumulativeHeights[mid + 1]) {
          high = mid;
        } else {
          low = mid + 1;
        }
      }
      final idx = low.clamp(0, totalCount - 1);
      final pageHeight = stripPages[idx].height;
      final rel = pageHeight > 0
          ? ((y - cumulativeHeights[idx]) / pageHeight).clamp(0.0, 1.0)
          : 0.0;
      return (imageIndex: idx, relativeOffset: rel);
    }

    // 尺寸不全时按图序等分为 totalCount 段，每段内仍连续映射图内比例。
    final scaled = progress * totalCount;
    final idx = scaled.floor().clamp(0, totalCount - 1);
    final rel = (scaled - idx).clamp(0.0, 1.0);
    return (imageIndex: idx, relativeOffset: rel);
  }

  double visualRatioForTarget(ReaderScrubTarget target) {
    if (totalCount <= 0) return 0.0;
    if (mode == ReadingMode.paged) {
      final idx = target.imageIndex.clamp(0, totalCount - 1);
      final progress = totalCount <= 1 ? 1.0 : idx / (totalCount - 1);
      return reversed ? (1.0 - progress) : progress;
    }

    final idx = target.imageIndex.clamp(0, totalCount - 1);
    final rel = _sanitizeOffset(target.relativeOffset);
    if (hasAllMeasuredHeights && totalHeight > 0) {
      final offsetInChapter =
          cumulativeHeights[idx] + rel * stripPages[idx].height;
      return (offsetInChapter / totalHeight).clamp(0.0, 1.0);
    }
    return ((idx + rel) / totalCount).clamp(0.0, 1.0);
  }
}

class _ScrubFloatingPillState {
  const _ScrubFloatingPillState({
    required this.label,
    required this.cancelled,
    this.pageIndex,
  });

  final String label;
  final bool cancelled;
  final int? pageIndex;
}

class _ReaderOverlayScrubScope extends InheritedWidget {
  const _ReaderOverlayScrubScope({
    required this.onPillChanged,
    required super.child,
  });

  final ValueChanged<_ScrubFloatingPillState?> onPillChanged;

  static _ReaderOverlayScrubScope? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<_ReaderOverlayScrubScope>();

  @override
  bool updateShouldNotify(_ReaderOverlayScrubScope oldWidget) =>
      onPillChanged != oldWidget.onPillChanged;
}

class _ScrubPreviewPill extends StatelessWidget {
  const _ScrubPreviewPill({
    required this.label,
    required this.cancelled,
    this.thumbnailBytes,
  });

  final String label;
  final bool cancelled;
  final Uint8List? thumbnailBytes;

  @override
  Widget build(BuildContext context) {
    final colors = JoveColors.of(context);
    final fg = cancelled
        ? colors.warning
        : (colors.isDark ? colors.onAccentContainer : colors.ink);
    final thumb =
        !cancelled && thumbnailBytes != null && thumbnailBytes!.isNotEmpty
        ? thumbnailBytes
        : null;
    return IgnorePointer(
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (thumb != null) ...[
              SizedBox(
                key: const Key('reader-scrub-thumbnail'),
                width: 76,
                height: 106,
                child: JoveGlassSurface(
                  radius: 14,
                  blurSigma: 0,
                  shadowStrength: 0.65,
                  tintOverride: colors.glassTint,
                  padding: const EdgeInsets.all(3),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(11),
                    child: Image.memory(
                      thumb,
                      fit: BoxFit.cover,
                      gaplessPlayback: true,
                      filterQuality: FilterQuality.low,
                      errorBuilder: (_, _, _) => ColoredBox(
                        color: colors.surfaceContainerLow,
                        child: Icon(
                          Icons.broken_image_outlined,
                          size: 20,
                          color: colors.subtle,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 6),
            ],
            JoveGlassSurface(
              key: const Key('reader-scrub-preview-pill'),
              radius: 20,
              blurSigma: 0,
              shadowStrength: 0.45,
              tintOverride: cancelled
                  ? colors.glassTint
                  : (colors.isDark
                        ? colors.accentContainer.withValues(alpha: 0.92)
                        : colors.glassTint),
              padding: const EdgeInsets.symmetric(
                horizontal: 13,
                vertical: 5.5,
              ),
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w700,
                  color: fg,
                  fontFeatures: const <FontFeature>[
                    FontFeature.tabularFigures(),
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

/// Mihon 风格纤细章内滑轨：支持页漫按页选择、条漫章内图高权重/图序分段连续定位、冻结快照与多路径撤销。
class ReaderPageSlider extends StatefulWidget {
  const ReaderPageSlider({
    super.key,
    required this.currentIndex,
    required this.totalCount,
    required this.reversed,
    required this.onPreviewChanged,
    required this.onCommit,
    required this.onCancel,
    this.mode = ReadingMode.paged,
    this.chapterIdentity = '',
    this.currentRelativeOffset = 0.0,
    this.stripPages = const <ReaderStripPageMetric>[],
    this.visible = true,
    this.cancelToken = 0,
    this.onPreviewTargetChanged,
    this.onCommitTarget,
  });

  final int currentIndex;
  final int totalCount;
  final bool reversed;
  final ValueChanged<int?> onPreviewChanged;
  final ValueChanged<int> onCommit;
  final VoidCallback onCancel;
  final ReadingMode mode;
  final String chapterIdentity;
  final double currentRelativeOffset;
  final List<ReaderStripPageMetric> stripPages;
  final bool visible;
  final int cancelToken;
  final ValueChanged<ReaderScrubTarget?>? onPreviewTargetChanged;
  final ValueChanged<ReaderScrubTarget>? onCommitTarget;

  @override
  State<ReaderPageSlider> createState() => _ReaderPageSliderState();
}

class _ReaderPageSliderState extends State<ReaderPageSlider>
    with WidgetsBindingObserver {
  static const double _kCancelVerticalThreshold = 56.0;
  static const double _kTrackHorizontalInset = 12.0;

  final Set<int> _activePointers = <int>{};
  final Set<int> _stalePointers = <int>{};
  int? _primaryPointer;
  bool _dragging = false;
  bool _cancelled = false;
  bool _abortedUntilAllUp = false;
  int _dragSessionId = 0;
  double _dragOriginY = 0.0;
  Offset _dragOrigin = Offset.zero;
  double _maxTravel = 0.0;
  ReaderScrubTarget? _previewTarget;
  _ScrubMappingSnapshot? _frozenSnapshot;
  ValueChanged<_ScrubFloatingPillState?>? _overlayPillCallback;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _overlayPillCallback = _ReaderOverlayScrubScope.maybeOf(context)
        ?.onPillChanged;
  }

  @override
  void didUpdateWidget(covariant ReaderPageSlider oldWidget) {
    super.didUpdateWidget(oldWidget);
    final hiddenNow = oldWidget.visible && !widget.visible;
    final tokenChanged = widget.cancelToken != oldWidget.cancelToken;
    final chapterChanged = widget.chapterIdentity != oldWidget.chapterIdentity;
    final modeChanged = widget.mode != oldWidget.mode;
    final emptied = widget.totalCount <= 0 && oldWidget.totalCount > 0;

    if (hiddenNow ||
        tokenChanged ||
        chapterChanged ||
        modeChanged ||
        emptied ||
        !widget.visible) {
      if (_activePointers.isNotEmpty) {
        _stalePointers.addAll(_activePointers);
        _activePointers.clear();
      }
      _abortedUntilAllUp = false;
      if (_dragging) {
        _abortActiveScrub(fromBuildPhase: true);
      }
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.detached) {
      if (_activePointers.isNotEmpty) {
        _stalePointers.addAll(_activePointers);
        _activePointers.clear();
      }
      _abortedUntilAllUp = false;
      if (_dragging) {
        _abortActiveScrub(fromBuildPhase: false);
      }
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  _ScrubMappingSnapshot _captureCurrentSnapshot() =>
      _ScrubMappingSnapshot.capture(
        mode: widget.mode,
        reversed: widget.reversed,
        totalCount: widget.totalCount,
        stripPages: widget.stripPages,
      );

  _ScrubFloatingPillState? _currentPillState(_ScrubMappingSnapshot snapshot) {
    if (!_dragging) return null;
    if (_cancelled) {
      return const _ScrubFloatingPillState(label: '松手取消定位', cancelled: true);
    }
    final target = _previewTarget;
    if (target == null) return null;
    return _ScrubFloatingPillState(
      label: _formatScrubPreviewLabel(
        mode: snapshot.mode,
        target: target,
        totalCount: snapshot.totalCount,
      ),
      cancelled: false,
      pageIndex: target.imageIndex,
    );
  }

  void _syncOverlayPill(_ScrubMappingSnapshot snapshot) {
    _overlayPillCallback?.call(_currentPillState(snapshot));
  }

  void _dispatchAbortCallbacks() {
    widget.onPreviewChanged(null);
    widget.onPreviewTargetChanged?.call(null);
    widget.onCancel();
  }

  void _abortActiveScrub({
    bool lockUntilAllPointersUp = false,
    bool fromBuildPhase = false,
  }) {
    final abortedSession = _dragSessionId;
    _dragging = false;
    _cancelled = false;
    _previewTarget = null;
    _frozenSnapshot = null;
    _primaryPointer = null;
    _abortedUntilAllUp = lockUntilAllPointersUp;

    final inBuildPhase =
        fromBuildPhase ||
        SchedulerBinding.instance.schedulerPhase ==
            SchedulerPhase.persistentCallbacks;
    if (inBuildPhase) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        if (_dragSessionId == abortedSession && !_dragging) {
          _overlayPillCallback?.call(null);
          _dispatchAbortCallbacks();
        }
      });
    } else {
      if (mounted) {
        setState(() {});
      }
      _overlayPillCallback?.call(null);
      _dispatchAbortCallbacks();
    }
  }

  bool _sameTarget(ReaderScrubTarget? a, ReaderScrubTarget b) {
    if (a == null) return false;
    return a.imageIndex == b.imageIndex &&
        (a.relativeOffset - b.relativeOffset).abs() <= 1e-6;
  }

  void _handlePointerDown(PointerDownEvent event, double trackWidth) {
    _stalePointers.remove(event.pointer);
    _activePointers.add(event.pointer);

    if (!widget.visible || widget.totalCount <= 0) {
      return;
    }

    // 第二指介入或上一次多指中止尚未全部抬起：立即撤销本次滑轨拖动，且全部抬起前绝不误提交。
    if (_activePointers.length >= 2 || _abortedUntilAllUp) {
      _abortedUntilAllUp = true;
      if (_dragging) {
        _abortActiveScrub(lockUntilAllPointersUp: true);
      }
      return;
    }

    final snapshot = _captureCurrentSnapshot();
    final rawRatio = trackWidth <= 0
        ? 0.0
        : ((event.localPosition.dx - _kTrackHorizontalInset) / trackWidth)
              .clamp(0.0, 1.0);
    final initialTarget = snapshot.targetForVisualRatio(rawRatio);

    _dragSessionId++;
    _primaryPointer = event.pointer;
    _dragOrigin = event.localPosition;
    _dragOriginY = event.localPosition.dy;
    _maxTravel = 0.0;
    _frozenSnapshot = snapshot;

    setState(() {
      _dragging = true;
      _cancelled = false;
      _previewTarget = initialTarget;
    });
    _syncOverlayPill(snapshot);
    widget.onPreviewChanged(initialTarget.imageIndex);
    widget.onPreviewTargetChanged?.call(initialTarget);
  }

  void _handlePointerMove(PointerMoveEvent event, double trackWidth) {
    if (_stalePointers.contains(event.pointer)) return;
    if (_abortedUntilAllUp || !_dragging || event.pointer != _primaryPointer) {
      return;
    }
    final snapshot = _frozenSnapshot;
    if (snapshot == null) return;

    _maxTravel = math.max(
      _maxTravel,
      (event.localPosition - _dragOrigin).distance,
    );
    final dy = (event.localPosition.dy - _dragOriginY).abs();
    if (dy > _kCancelVerticalThreshold) {
      if (!_cancelled) {
        setState(() {
          _cancelled = true;
          _previewTarget = null;
        });
        _syncOverlayPill(snapshot);
        widget.onPreviewChanged(null);
        widget.onPreviewTargetChanged?.call(null);
      }
      return;
    }

    final rawRatio = trackWidth <= 0
        ? 0.0
        : ((event.localPosition.dx - _kTrackHorizontalInset) / trackWidth)
              .clamp(0.0, 1.0);
    final nextTarget = snapshot.targetForVisualRatio(rawRatio);
    final prevTarget = _previewTarget;
    if (_cancelled || !_sameTarget(prevTarget, nextTarget)) {
      if (prevTarget != null &&
          prevTarget.imageIndex != nextTarget.imageIndex) {
        JoveHaptics.play(context, JoveHapticCue.detent);
      }
      setState(() {
        _cancelled = false;
        _previewTarget = nextTarget;
      });
      _syncOverlayPill(snapshot);
      widget.onPreviewChanged(nextTarget.imageIndex);
      widget.onPreviewTargetChanged?.call(nextTarget);
    }
  }

  void _handlePointerUp(PointerUpEvent event) {
    if (_stalePointers.remove(event.pointer)) {
      return;
    }
    _activePointers.remove(event.pointer);

    if (_abortedUntilAllUp) {
      if (_activePointers.isEmpty) {
        _abortedUntilAllUp = false;
      }
      return;
    }

    if (!_dragging || event.pointer != _primaryPointer) {
      return;
    }

    final commitTarget = _previewTarget;
    final wasCancelled = _cancelled;
    final wasTap = _maxTravel < 6.0;

    setState(() {
      _dragging = false;
      _cancelled = false;
      _previewTarget = null;
      _frozenSnapshot = null;
      _primaryPointer = null;
    });
    _overlayPillCallback?.call(null);
    widget.onPreviewChanged(null);
    widget.onPreviewTargetChanged?.call(null);

    if (!wasCancelled && commitTarget != null && widget.visible) {
      if (wasTap) {
        JoveHaptics.play(context, JoveHapticCue.selection);
      }
      widget.onCommit(commitTarget.imageIndex);
      widget.onCommitTarget?.call(commitTarget);
    } else {
      widget.onCancel();
    }
  }

  void _handlePointerCancel(PointerCancelEvent event) {
    if (_stalePointers.remove(event.pointer)) {
      return;
    }
    _activePointers.remove(event.pointer);

    if (_abortedUntilAllUp) {
      if (_activePointers.isEmpty) {
        _abortedUntilAllUp = false;
      }
      return;
    }

    if (_dragging) {
      _abortActiveScrub(lockUntilAllPointersUp: _activePointers.isNotEmpty);
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = JoveColors.of(context);
    final activeSnapshot =
        (_dragging ? _frozenSnapshot : null) ?? _captureCurrentSnapshot();
    final total = math.max(1, activeSnapshot.totalCount);
    final effectiveReversed = activeSnapshot.reversed;
    final activeTarget = (_dragging && !_cancelled && _previewTarget != null)
        ? _previewTarget!
        : (
            imageIndex: widget.currentIndex.clamp(0, total - 1),
            relativeOffset: widget.mode == ReadingMode.webtoon
                ? _sanitizeOffset(widget.currentRelativeOffset)
                : 0.0,
          );
    final displayIndex = activeTarget.imageIndex.clamp(0, total - 1);
    final visualRatio = activeSnapshot.visualRatioForTarget(activeTarget);

    final leftLabel = effectiveReversed ? '$total' : '${displayIndex + 1}';
    final rightLabel = effectiveReversed ? '${displayIndex + 1}' : '$total';
    final leftHighlight = !effectiveReversed && _dragging && !_cancelled;
    final rightHighlight = effectiveReversed && _dragging && !_cancelled;

    final hasOverlayHost = _ReaderOverlayScrubScope.maybeOf(context) != null;
    final localPill = hasOverlayHost ? null : _currentPillState(activeSnapshot);
    final thumbDiameter = _dragging ? 18.0 : 14.0;
    final thumbRadius = thumbDiameter / 2;

    return ExcludeSemantics(
      excluding: !widget.visible,
      child: ExcludeFocus(
        excluding: !widget.visible,
        child: IgnorePointer(
          ignoring: !widget.visible,
          child: Stack(
            clipBehavior: Clip.none,
            alignment: Alignment.center,
            children: [
              if (localPill != null)
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: 42,
                  child: _ScrubPreviewPill(
                    label: localPill.label,
                    cancelled: localPill.cancelled,
                  ),
                ),
              Row(
                children: [
                  SizedBox(
                    width: 30,
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text(
                        leftLabel,
                        maxLines: 1,
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: leftHighlight
                              ? FontWeight.w800
                              : FontWeight.w600,
                          color: leftHighlight ? colors.accent : colors.ink,
                          fontFeatures: const <FontFeature>[
                            FontFeature.tabularFigures(),
                          ],
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: LayoutBuilder(
                      builder: (context, constraints) {
                        final trackWidth = math.max(
                          1.0,
                          constraints.maxWidth - _kTrackHorizontalInset * 2,
                        );
                        return Semantics(
                          slider: true,
                          label: '章节进度滑轨',
                          value: _formatScrubPreviewLabel(
                            mode: activeSnapshot.mode,
                            target: activeTarget,
                            totalCount: total,
                          ),
                          child: Listener(
                            key: const Key('reader-lens-scrubber'),
                            behavior: HitTestBehavior.opaque,
                            onPointerDown: (e) =>
                                _handlePointerDown(e, trackWidth),
                            onPointerMove: (e) =>
                                _handlePointerMove(e, trackWidth),
                            onPointerUp: _handlePointerUp,
                            onPointerCancel: _handlePointerCancel,
                            child: SizedBox(
                              height: 36,
                              child: Center(
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: _kTrackHorizontalInset,
                                  ),
                                  child: Stack(
                                    alignment: Alignment.centerLeft,
                                    clipBehavior: Clip.none,
                                    children: [
                                      Container(
                                        height: 3.5,
                                        decoration: BoxDecoration(
                                          color: colors.inactiveTrack,
                                          borderRadius: BorderRadius.circular(
                                            999,
                                          ),
                                        ),
                                      ),
                                      Positioned(
                                        left: effectiveReversed
                                            ? trackWidth * visualRatio
                                            : 0,
                                        right: effectiveReversed
                                            ? 0
                                            : trackWidth * (1.0 - visualRatio),
                                        child: Container(
                                          height: 3.5,
                                          decoration: BoxDecoration(
                                            color: _cancelled
                                                ? colors.subtle
                                                : colors.active,
                                            borderRadius: BorderRadius.circular(
                                              999,
                                            ),
                                          ),
                                        ),
                                      ),
                                      Positioned(
                                        left:
                                            trackWidth * visualRatio -
                                            thumbRadius,
                                        child: AnimatedContainer(
                                          duration: JoveMotion.duration(
                                            context,
                                            JoveMotion.contact,
                                          ),
                                          width: thumbDiameter,
                                          height: thumbDiameter,
                                          decoration: BoxDecoration(
                                            color: _cancelled
                                                ? colors.subtle
                                                : colors.accent,
                                            shape: BoxShape.circle,
                                            border: Border.all(
                                              color: colors.thumbFill,
                                              width: 2.2,
                                            ),
                                            boxShadow: <BoxShadow>[
                                              BoxShadow(
                                                color: Colors.black.withValues(
                                                  alpha: 0.28,
                                                ),
                                                blurRadius: 6,
                                                offset: const Offset(0, 2),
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
                          ),
                        );
                      },
                    ),
                  ),
                  const SizedBox(width: 10),
                  SizedBox(
                    width: 30,
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text(
                        rightLabel,
                        maxLines: 1,
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: rightHighlight
                              ? FontWeight.w800
                              : FontWeight.w600,
                          color: rightHighlight
                              ? colors.accent
                              : colors.ink.withValues(alpha: 0.78),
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
      ),
    );
  }
}

/// 沉浸阅读常驻极简页码角标（Mihon ReaderPageIndicator 风格）。
class ReaderPersistentPageBadge extends StatelessWidget {
  const ReaderPersistentPageBadge({
    super.key,
    required this.currentIndex,
    required this.totalCount,
  });

  final int currentIndex;
  final int totalCount;

  @override
  Widget build(BuildContext context) {
    if (totalCount <= 0) return const SizedBox.shrink();
    final bottomInset = MediaQuery.paddingOf(context).bottom;
    return Positioned(
      left: 0,
      right: 0,
      bottom: bottomInset + 8,
      child: IgnorePointer(
        child: Center(
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
            decoration: ShapeDecoration(
              color: const Color(0xB3080A0F),
              shape: const StadiumBorder(
                side: BorderSide(color: Color(0x2EF4F0E6), width: 0.7),
              ),
            ),
            child: Text(
              '${currentIndex + 1} / $totalCount',
              style: const TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w600,
                color: Color(0xFFF4F0E6),
                fontFeatures: <FontFeature>[FontFeature.tabularFigures()],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Mihon 风格顶栏 + 分离式圆形切章键 + 纤细玻璃滑轨 + 全宽贴底功能栏。
class ReaderChromeOverlay extends StatefulWidget {
  const ReaderChromeOverlay({
    super.key,
    required this.visible,
    required this.bookTitle,
    required this.chapterTitle,
    required this.offlineReady,
    required this.downloadingChapter,
    required this.currentIndex,
    required this.totalCount,
    required this.previewIndex,
    required this.mode,
    required this.direction,
    required this.orientationLock,
    required this.autoScrolling,
    required this.autoScrollSpeed,
    required this.canGoPrevChapter,
    required this.canGoNextChapter,
    required this.onBack,
    required this.onDownloadChapter,
    required this.onToggleTheme,
    required this.onOpenToc,
    required this.onToggleMode,
    required this.onToggleDirection,
    required this.onToggleAutoScroll,
    required this.onChangeAutoScrollSpeed,
    required this.onCycleOrientation,
    required this.onOpenSettings,
    required this.onPrevChapter,
    required this.onNextChapter,
    required this.onPreviewChanged,
    required this.onCommitIndex,
    required this.onCancelScrub,
    this.chapterIdentity = '',
    this.currentRelativeOffset = 0.0,
    this.stripPages = const <ReaderStripPageMetric>[],
    this.previewTarget,
    this.scrubCancelToken = 0,
    this.onPreviewTargetChanged,
    this.onCommitTarget,
    this.onLockMenu,
    this.previewImageOf,
  });

  final bool visible;
  final String bookTitle;
  final String chapterTitle;
  final bool offlineReady;
  final bool downloadingChapter;
  final int currentIndex;
  final int totalCount;
  final int? previewIndex;
  final ReadingMode mode;
  final ReadingDirection direction;
  final String orientationLock;
  final bool autoScrolling;
  final int autoScrollSpeed; // 1 慢 / 2 中 / 3 快
  final bool canGoPrevChapter;
  final bool canGoNextChapter;
  final VoidCallback onBack;
  final VoidCallback onDownloadChapter;
  final VoidCallback onToggleTheme;
  final VoidCallback onOpenToc;
  final VoidCallback onToggleMode;
  final VoidCallback onToggleDirection;
  final VoidCallback onToggleAutoScroll;
  final ValueChanged<int> onChangeAutoScrollSpeed;
  final VoidCallback onCycleOrientation;
  final VoidCallback onOpenSettings;
  final VoidCallback onPrevChapter;
  final VoidCallback onNextChapter;
  final ValueChanged<int?> onPreviewChanged;
  final ValueChanged<int> onCommitIndex;
  final VoidCallback onCancelScrub;
  final String chapterIdentity;
  final double currentRelativeOffset;
  final List<ReaderStripPageMetric> stripPages;
  final ReaderScrubTarget? previewTarget;
  final int scrubCancelToken;
  final ValueChanged<ReaderScrubTarget?>? onPreviewTargetChanged;
  final ValueChanged<ReaderScrubTarget>? onCommitTarget;
  final VoidCallback? onLockMenu;
  final Uint8List? Function(int pageIndex)? previewImageOf;

  @override
  State<ReaderChromeOverlay> createState() => _ReaderChromeOverlayState();
}

class _ReaderChromeOverlayState extends State<ReaderChromeOverlay> {
  _ScrubFloatingPillState? _sliderPillState;

  @override
  void didUpdateWidget(covariant ReaderChromeOverlay oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.visible ||
        widget.chapterIdentity != oldWidget.chapterIdentity ||
        widget.scrubCancelToken != oldWidget.scrubCancelToken ||
        widget.mode != oldWidget.mode) {
      _sliderPillState = null;
    }
  }

  void _handlePillChanged(_ScrubFloatingPillState? next) {
    if (_sliderPillState?.label == next?.label &&
        _sliderPillState?.cancelled == next?.cancelled &&
        _sliderPillState?.pageIndex == next?.pageIndex) {
      return;
    }
    if (SchedulerBinding.instance.schedulerPhase ==
        SchedulerPhase.persistentCallbacks) {
      _sliderPillState = next;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) setState(() {});
      });
    } else if (mounted) {
      setState(() {
        _sliderPillState = next;
      });
    }
  }

  _ScrubFloatingPillState? _resolveEffectivePill() {
    if (!widget.visible) return null;
    if (_sliderPillState != null) return _sliderPillState;
    final externalTarget =
        widget.previewTarget ??
        (widget.previewIndex != null
            ? (imageIndex: widget.previewIndex!, relativeOffset: 0.0)
            : null);
    if (externalTarget == null) return null;
    return _ScrubFloatingPillState(
      label: _formatScrubPreviewLabel(
        mode: widget.mode,
        target: externalTarget,
        totalCount: widget.totalCount,
      ),
      cancelled: false,
      pageIndex: externalTarget.imageIndex,
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = JoveColors.of(context);
    final highContrast = MediaQuery.highContrastOf(context);
    final topInset = MediaQuery.paddingOf(context).top;
    final bottomInset = MediaQuery.paddingOf(context).bottom;
    final animDur = JoveMotion.duration(
      context,
      widget.visible
          ? const Duration(milliseconds: 220)
          : const Duration(milliseconds: 170),
    );
    final isRtl =
        widget.mode == ReadingMode.paged &&
        widget.direction == ReadingDirection.rtl;
    final barSurface = highContrast
        ? colors.surface
        : (colors.isAmoled
              ? colors.surfaceContainer.withValues(alpha: 0.95)
              : colors.glassTint);

    final orientationLabel = switch (widget.orientationLock) {
      'portrait' => '竖屏',
      'landscape' => '横屏',
      _ => '随屏',
    };
    final orientationIcon = switch (widget.orientationLock) {
      'portrait' => Icons.stay_current_portrait_rounded,
      'landscape' => Icons.stay_current_landscape_rounded,
      _ => Icons.screen_rotation_outlined,
    };

    final effectivePill = _resolveEffectivePill();
    final isScrubbing =
        (_sliderPillState != null && !_sliderPillState!.cancelled) ||
        widget.previewIndex != null ||
        widget.previewTarget != null;
    final previewPageIdx =
        effectivePill?.pageIndex ??
        widget.previewTarget?.imageIndex ??
        widget.previewIndex;
    final scrubThumbBytes =
        (isScrubbing &&
            effectivePill != null &&
            !effectivePill.cancelled &&
            previewPageIdx != null)
        ? widget.previewImageOf?.call(previewPageIdx)
        : null;

    // 退场第一帧立即释放命中、焦点与语义节点，动画期间不拦手、不抢焦、不残留读屏节点。
    return ExcludeSemantics(
      excluding: !widget.visible,
      child: ExcludeFocus(
        excluding: !widget.visible,
        child: IgnorePointer(
          ignoring: !widget.visible,
          child: AnimatedOpacity(
            opacity: widget.visible ? 1.0 : 0.0,
            duration: animDur,
            curve: widget.visible ? JoveMotion.ease : JoveMotion.retract,
            child: _ReaderOverlayScrubScope(
              onPillChanged: _handlePillChanged,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  // 顶部全宽轻磨砂栏（Mihon ReaderTopBar）
                  Positioned(
                    top: 0,
                    left: 0,
                    right: 0,
                    child: AnimatedSlide(
                      offset: widget.visible
                          ? Offset.zero
                          : const Offset(0, -0.35),
                      duration: animDur,
                      curve: JoveMotion.ease,
                      child: ClipRect(
                        child: BackdropFilter(
                          filter: ImageFilter.blur(
                            sigmaX: highContrast ? 0 : 16,
                            sigmaY: highContrast ? 0 : 16,
                          ),
                          child: Container(
                            padding: EdgeInsets.fromLTRB(6, topInset + 4, 8, 8),
                            decoration: BoxDecoration(
                              color: barSurface,
                              border: Border(
                                bottom: BorderSide(
                                  color: colors.hairline.withValues(
                                    alpha: 0.85,
                                  ),
                                  width: 0.8,
                                ),
                              ),
                            ),
                            child: Row(
                              children: [
                                Semantics(
                                  label: '返回',
                                  child: IconButton(
                                    key: const Key('reader-back-button'),
                                    onPressed: widget.onBack,
                                    icon: Icon(
                                      Icons.arrow_back_rounded,
                                      size: 22,
                                      color: colors.ink,
                                    ),
                                    tooltip: '返回',
                                  ),
                                ),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Text(
                                        widget.bookTitle,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 15,
                                          fontWeight: FontWeight.w700,
                                          color: colors.ink,
                                          height: 1.2,
                                        ),
                                      ),
                                      const SizedBox(height: 2),
                                      Row(
                                        children: [
                                          Flexible(
                                            child: Text(
                                              widget.chapterTitle,
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: TextStyle(
                                                fontSize: 12,
                                                color: colors.muted,
                                              ),
                                            ),
                                          ),
                                          if (widget.offlineReady) ...[
                                            const SizedBox(width: 6),
                                            Flexible(
                                              flex: 0,
                                              child: Container(
                                                padding:
                                                    const EdgeInsets.symmetric(
                                                      horizontal: 7,
                                                      vertical: 1.5,
                                                    ),
                                                decoration: ShapeDecoration(
                                                  color: colors.okContainer,
                                                  shape: StadiumBorder(
                                                    side: BorderSide(
                                                      color: colors.ok
                                                          .withValues(
                                                            alpha: 0.32,
                                                          ),
                                                      width: 0.75,
                                                    ),
                                                  ),
                                                ),
                                                child: Text(
                                                  '离线',
                                                  maxLines: 1,
                                                  style: colors.badgeStyle(
                                                    color: colors.ok,
                                                  ),
                                                ),
                                              ),
                                            ),
                                          ],
                                        ],
                                      ),
                                    ],
                                  ),
                                ),
                                if (widget.onLockMenu != null)
                                  Semantics(
                                    label: '锁定菜单',
                                    child: IconButton(
                                      key: const Key('reader-lock-menu-button'),
                                      onPressed: widget.onLockMenu,
                                      icon: Icon(
                                        Icons.lock_open_rounded,
                                        size: 20,
                                        color: colors.ink,
                                      ),
                                      tooltip: '锁定菜单',
                                    ),
                                  ),
                                Semantics(
                                  label: widget.offlineReady ? '本话已离线' : '缓存本话',
                                  child: IconButton(
                                    key: const Key('reader-download-chapter'),
                                    onPressed:
                                        widget.offlineReady ||
                                            widget.downloadingChapter
                                        ? null
                                        : widget.onDownloadChapter,
                                    icon: Icon(
                                      widget.offlineReady
                                          ? Icons.offline_pin_rounded
                                          : Icons.download_for_offline_outlined,
                                      size: 21,
                                      color: widget.offlineReady
                                          ? colors.ok
                                          : colors.ink,
                                    ),
                                    tooltip: widget.offlineReady
                                        ? '本话已离线'
                                        : '缓存本话',
                                  ),
                                ),
                                Semantics(
                                  label: colors.isDark ? '浅色主题' : '深色主题',
                                  child: IconButton(
                                    key: const Key('reader-theme-button'),
                                    onPressed: widget.onToggleTheme,
                                    icon: Icon(
                                      colors.isDark
                                          ? Icons.light_mode_outlined
                                          : Icons.dark_mode_outlined,
                                      size: 21,
                                      color: colors.ink,
                                    ),
                                    tooltip: colors.isDark ? '浅色主题' : '深色主题',
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),

                  // 底部：自动滚动浮条（可选）+ Mihon 分离式滑条行（带悬浮预览胶囊）+ 全宽功能栏
                  Positioned(
                    left: 0,
                    right: 0,
                    bottom: 0,
                    child: AnimatedSlide(
                      offset: widget.visible
                          ? Offset.zero
                          : const Offset(0, 0.35),
                      duration: animDur,
                      curve: JoveMotion.ease,
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (widget.autoScrolling)
                            Padding(
                              padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
                              child: Align(
                                alignment: Alignment.centerRight,
                                child: FittedBox(
                                  fit: BoxFit.scaleDown,
                                  child: JoveGlassSurface(
                                    radius: 20,
                                    blurSigma: 16,
                                    shadowStrength: 0.45,
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 10,
                                      vertical: 4,
                                    ),
                                    child: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Icon(
                                          Icons.slow_motion_video_rounded,
                                          size: 16,
                                          color: colors.accent,
                                        ),
                                        const SizedBox(width: 6),
                                        for (final (lvl, text)
                                            in const <(int, String)>[
                                              (1, '慢'),
                                              (2, '中'),
                                              (3, '快'),
                                            ])
                                          GestureDetector(
                                            onTap: () => widget
                                                .onChangeAutoScrollSpeed(lvl),
                                            child: Container(
                                              margin:
                                                  const EdgeInsets.symmetric(
                                                    horizontal: 2,
                                                  ),
                                              padding:
                                                  const EdgeInsets.symmetric(
                                                    horizontal: 8,
                                                    vertical: 3,
                                                  ),
                                              decoration: BoxDecoration(
                                                color:
                                                    widget.autoScrollSpeed ==
                                                        lvl
                                                    ? colors.accentContainer
                                                    : Colors.transparent,
                                                borderRadius:
                                                    BorderRadius.circular(10),
                                              ),
                                              child: Text(
                                                text,
                                                style: TextStyle(
                                                  fontSize: 11.5,
                                                  fontWeight:
                                                      widget.autoScrollSpeed ==
                                                          lvl
                                                      ? FontWeight.w700
                                                      : FontWeight.w500,
                                                  color:
                                                      widget.autoScrollSpeed ==
                                                          lvl
                                                      ? colors.onAccentContainer
                                                      : colors.muted,
                                                ),
                                              ),
                                            ),
                                          ),
                                        const SizedBox(width: 4),
                                        GestureDetector(
                                          onTap: widget.onToggleAutoScroll,
                                          child: Icon(
                                            Icons.stop_circle_outlined,
                                            size: 19,
                                            color: colors.danger,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                            ),

                          // Mihon ChapterNavigator：左右独立圆钮 + 中间纤细磨砂滑轨胶囊 + 不占高悬浮预览胶囊
                          Padding(
                            padding: const EdgeInsets.fromLTRB(10, 0, 10, 10),
                            child: Stack(
                              clipBehavior: Clip.none,
                              alignment: Alignment.center,
                              children: [
                                if (effectivePill != null)
                                  Positioned(
                                    left: 12,
                                    right: 12,
                                    bottom: widget.autoScrolling ? 90 : 52,
                                    child: _ScrubPreviewPill(
                                      label: effectivePill.label,
                                      cancelled: effectivePill.cancelled,
                                      thumbnailBytes: scrubThumbBytes,
                                    ),
                                  ),
                                Row(
                                  children: [
                                    JoveGlassIconButton(
                                      buttonKey: const Key(
                                        'reader-prev-chapter',
                                      ),
                                      size: 40,
                                      iconSize: 20,
                                      icon: Icons.skip_previous_rounded,
                                      label: isRtl ? '下一话' : '上一话',
                                      onPressed:
                                          (isRtl
                                              ? widget.canGoNextChapter
                                              : widget.canGoPrevChapter)
                                          ? (isRtl
                                                ? widget.onNextChapter
                                                : widget.onPrevChapter)
                                          : null,
                                    ),
                                    const SizedBox(width: 8),
                                    Expanded(
                                      child: JoveGlassSurface(
                                        radius: 22,
                                        blurSigma: 14,
                                        tintOverride: colors.glassTint,
                                        shadowStrength: 0.48,
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 10,
                                          vertical: 2,
                                        ),
                                        child: ReaderPageSlider(
                                          currentIndex: widget.currentIndex,
                                          totalCount: widget.totalCount,
                                          reversed: isRtl,
                                          mode: widget.mode,
                                          chapterIdentity:
                                              widget.chapterIdentity,
                                          currentRelativeOffset:
                                              widget.currentRelativeOffset,
                                          stripPages: widget.stripPages,
                                          visible: widget.visible,
                                          cancelToken: widget.scrubCancelToken,
                                          onPreviewChanged:
                                              widget.onPreviewChanged,
                                          onPreviewTargetChanged:
                                              widget.onPreviewTargetChanged,
                                          onCommit: widget.onCommitIndex,
                                          onCommitTarget: widget.onCommitTarget,
                                          onCancel: widget.onCancelScrub,
                                        ),
                                      ),
                                    ),
                                    const SizedBox(width: 8),
                                    JoveGlassIconButton(
                                      buttonKey: const Key(
                                        'reader-next-chapter',
                                      ),
                                      size: 40,
                                      iconSize: 20,
                                      icon: Icons.skip_next_rounded,
                                      label: isRtl ? '上一话' : '下一话',
                                      onPressed:
                                          (isRtl
                                              ? widget.canGoPrevChapter
                                              : widget.canGoNextChapter)
                                          ? (isRtl
                                                ? widget.onPrevChapter
                                                : widget.onNextChapter)
                                          : null,
                                    ),
                                  ],
                                ),
                              ],
                            ),
                          ),

                          // Mihon ReaderBottomBar：全宽贴底轻磨砂功能栏（5–6 个操作均分防窄屏大字溢出）
                          ClipRect(
                            child: BackdropFilter(
                              filter: ImageFilter.blur(
                                sigmaX: highContrast ? 0 : 16,
                                sigmaY: highContrast ? 0 : 16,
                              ),
                              child: Container(
                                key: const ValueKey('reader-bottom-dock'),
                                padding: EdgeInsets.fromLTRB(
                                  6,
                                  6,
                                  6,
                                  bottomInset + 6,
                                ),
                                decoration: BoxDecoration(
                                  color: barSurface,
                                  border: Border(
                                    top: BorderSide(
                                      color: colors.hairline.withValues(
                                        alpha: 0.85,
                                      ),
                                      width: 0.8,
                                    ),
                                  ),
                                ),
                                child: Row(
                                  children: [
                                    Expanded(
                                      child: _BottomBarAction(
                                        actionKey: const Key(
                                          'reader-toc-button',
                                        ),
                                        icon:
                                            Icons.format_list_bulleted_rounded,
                                        label: '目录',
                                        onTap: widget.onOpenToc,
                                      ),
                                    ),
                                    Expanded(
                                      child: _BottomBarAction(
                                        actionKey: const Key(
                                          'reader-mode-button',
                                        ),
                                        icon: widget.mode == ReadingMode.webtoon
                                            ? Icons.view_day_outlined
                                            : Icons.menu_book_outlined,
                                        label:
                                            widget.mode == ReadingMode.webtoon
                                            ? '条漫'
                                            : '页漫',
                                        active: true,
                                        onTap: widget.onToggleMode,
                                      ),
                                    ),
                                    if (widget.mode == ReadingMode.paged)
                                      Expanded(
                                        child: _BottomBarAction(
                                          actionKey: const Key(
                                            'reader-direction-button',
                                          ),
                                          icon:
                                              widget.direction ==
                                                  ReadingDirection.rtl
                                              ? Icons.west_rounded
                                              : Icons.east_rounded,
                                          label:
                                              widget.direction ==
                                                  ReadingDirection.rtl
                                              ? '右起'
                                              : '左起',
                                          onTap: widget.onToggleDirection,
                                        ),
                                      ),
                                    Expanded(
                                      child: _BottomBarAction(
                                        actionKey: const Key(
                                          'reader-autoscroll-button',
                                        ),
                                        icon: widget.autoScrolling
                                            ? Icons.pause_circle_outline_rounded
                                            : Icons.play_circle_outline_rounded,
                                        label: widget.autoScrolling
                                            ? '暂停'
                                            : '滚屏',
                                        active: widget.autoScrolling,
                                        onTap: widget.onToggleAutoScroll,
                                      ),
                                    ),
                                    Expanded(
                                      child: _BottomBarAction(
                                        actionKey: const Key(
                                          'reader-orientation-button',
                                        ),
                                        icon: orientationIcon,
                                        label: orientationLabel,
                                        active:
                                            widget.orientationLock != 'auto',
                                        onTap: widget.onCycleOrientation,
                                      ),
                                    ),
                                    Expanded(
                                      child: _BottomBarAction(
                                        actionKey: const Key(
                                          'reader-settings-button',
                                        ),
                                        icon: Icons.tune_rounded,
                                        label: '设置',
                                        onTap: widget.onOpenSettings,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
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
      ),
    );
  }
}

class _BottomBarAction extends StatelessWidget {
  const _BottomBarAction({
    required this.actionKey,
    required this.icon,
    required this.label,
    this.active = false,
    required this.onTap,
  });

  final Key actionKey;
  final IconData icon;
  final String label;
  final bool active;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = JoveColors.of(context);
    final fg = active ? colors.accent : colors.ink.withValues(alpha: 0.88);
    final labelFg = active ? colors.accent : colors.muted;
    return Semantics(
      container: true,
      excludeSemantics: true,
      button: true,
      selected: active,
      label: label,
      onTap: onTap,
      child: JoveSpringTap(
        key: actionKey,
        onTap: onTap,
        pressedScale: 0.92,
        haptic: JoveHapticCue.selection,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 4),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 2),
                decoration: active
                    ? ShapeDecoration(
                        color: colors.accentContainer.withValues(
                          alpha: colors.isDark ? 0.62 : 0.78,
                        ),
                        shape: const StadiumBorder(),
                      )
                    : null,
                child: Icon(icon, size: 19, color: fg),
              ),
              const SizedBox(height: 2),
              FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(
                  label,
                  maxLines: 1,
                  style: TextStyle(
                    fontSize: 10.5,
                    fontWeight: active ? FontWeight.w700 : FontWeight.w500,
                    color: labelFg,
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

/// Mihon 3-Tab 阅读设置面板（阅读模式 / 通用 / 亮度与滤镜——切到滤镜 Tab 自动撤除暗背景遮罩实时预览）。
class ReaderSettingsSheet extends StatefulWidget {
  const ReaderSettingsSheet({
    super.key,
    required this.mode,
    required this.direction,
    required this.settings,
    required this.onSelectModeAndDirection,
    required this.onSettingsChanged,
    required this.onPreview,
    required this.onClose,
    this.bookPrefs,
    this.supportsLayout = true,
    this.onBookPrefsPreview,
    this.onBookPrefsChanged,
    this.onResetBookPrefs,
  });

  final ReadingMode mode;
  final ReadingDirection direction;
  final AppSettings settings;
  final BookReaderPrefs? bookPrefs;
  final bool supportsLayout;
  final void Function(ReadingMode mode, ReadingDirection direction, {bool? gap})
  onSelectModeAndDirection;
  final ValueChanged<AppSettings> onSettingsChanged;
  final ValueChanged<AppSettings> onPreview;
  final ValueChanged<BookReaderPrefs>? onBookPrefsPreview;
  final ValueChanged<BookReaderPrefs>? onBookPrefsChanged;
  final VoidCallback? onResetBookPrefs;
  final VoidCallback onClose;

  @override
  State<ReaderSettingsSheet> createState() => _ReaderSettingsSheetState();
}

class _ReaderSettingsSheetState extends State<ReaderSettingsSheet> {
  int _tab = 0;

  BookReaderPrefs get _prefs => widget.bookPrefs ?? const BookReaderPrefs();

  bool get _effectiveWebtoonGap =>
      widget.bookPrefs?.webtoonGap ?? widget.settings.webtoonGap;

  int get _effectiveWebtoonPadding =>
      (widget.bookPrefs?.webtoonPadding ?? widget.settings.webtoonPadding)
          .clamp(0, 20);

  String get _effectiveTapZoneMode {
    final override = widget.bookPrefs?.tapZoneMode ?? '';
    return override.isNotEmpty ? override : widget.settings.tapZoneMode;
  }

  String get _effectiveReaderBg {
    final override = widget.bookPrefs?.readerBg ?? '';
    return override.isNotEmpty ? override : widget.settings.readerBg;
  }

  bool get _effectiveStopAtChapterEnd =>
      widget.bookPrefs?.stopAtChapterEnd ?? false;

  void _previewPadding(int padding) {
    final clamped = padding.clamp(0, 20);
    if (widget.onBookPrefsPreview != null) {
      widget.onBookPrefsPreview!(_prefs.copyWith(webtoonPadding: clamped));
    } else {
      widget.onPreview(widget.settings.copyWith(webtoonPadding: clamped));
    }
  }

  void _commitPadding(int padding) {
    final clamped = padding.clamp(0, 20);
    if (widget.onBookPrefsChanged != null) {
      widget.onBookPrefsChanged!(_prefs.copyWith(webtoonPadding: clamped));
    } else {
      widget.onSettingsChanged(
        widget.settings.copyWith(webtoonPadding: clamped),
      );
    }
  }

  void _commitTapZone(String modeId) {
    if (widget.onBookPrefsChanged != null) {
      widget.onBookPrefsChanged!(_prefs.copyWith(tapZoneMode: modeId));
    } else {
      widget.onSettingsChanged(widget.settings.copyWith(tapZoneMode: modeId));
    }
  }

  void _commitReaderBg(String bgId) {
    if (widget.onBookPrefsChanged != null) {
      widget.onBookPrefsChanged!(_prefs.copyWith(readerBg: bgId));
    } else {
      widget.onSettingsChanged(widget.settings.copyWith(readerBg: bgId));
    }
  }

  void _commitStopAtChapterEnd(bool enabled) {
    widget.onBookPrefsChanged?.call(
      _prefs.copyWith(stopAtChapterEnd: enabled ? true : null),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = JoveColors.of(context);
    final highContrast = MediaQuery.highContrastOf(context);
    final bottomInset = MediaQuery.paddingOf(context).bottom;
    final mediaHeight = MediaQuery.sizeOf(context).height;
    final s = widget.settings;
    final hasOverrides = widget.bookPrefs?.hasOverrides ?? false;
    // Mihon 标志细节：切到「亮度与滤镜」Tab 时透明遮罩，直接看着漫画实时调亮度与色彩滤镜！
    final scrimAlpha = _tab == 2 ? 0.0 : 0.38;
    final sheetFill = highContrast
        ? (colors.isAmoled ? colors.surfaceContainerHigh : colors.surface)
        : (colors.isAmoled
              ? colors.surfaceContainerHigh.withValues(alpha: 0.96)
              : colors.surface.withValues(alpha: colors.isDark ? 0.95 : 0.97));

    return LayoutBuilder(
      builder: (context, constraints) {
        final availHeight =
            constraints.maxHeight.isFinite && constraints.maxHeight > 0
            ? constraints.maxHeight
            : mediaHeight;
        final maxSheetHeight = availHeight < 480
            ? availHeight * 0.80
            : availHeight * 0.56;
        final rawSheetHeight = availHeight < 480
            ? availHeight * 0.74
            : math.min(maxSheetHeight, math.max(276.0, availHeight * 0.48));
        final sheetHeight = math.min(availHeight, rawSheetHeight);

        return Stack(
          fit: StackFit.expand,
          children: [
            GestureDetector(
              key: const Key('reader-settings-scrim'),
              onTap: widget.onClose,
              child: AnimatedContainer(
                duration: JoveMotion.duration(
                  context,
                  const Duration(milliseconds: 180),
                ),
                color: Colors.black.withValues(alpha: scrimAlpha),
              ),
            ),
            Align(
              alignment: Alignment.bottomCenter,
              child: ClipRRect(
                borderRadius: const BorderRadius.vertical(
                  top: Radius.circular(24),
                ),
                child: BackdropFilter(
                  filter: ImageFilter.blur(
                    sigmaX: highContrast ? 0 : 18,
                    sigmaY: highContrast ? 0 : 18,
                  ),
                  child: SizedBox(
                    width: double.infinity,
                    height: sheetHeight,
                    child: Container(
                      key: const ValueKey('reader-settings-sheet'),
                      decoration: BoxDecoration(
                        color: sheetFill,
                        borderRadius: const BorderRadius.vertical(
                          top: Radius.circular(24),
                        ),
                        border: Border(
                          top: BorderSide(color: colors.hairline, width: 0.85),
                        ),
                      ),
                      child: SliderTheme(
                        data: SliderTheme.of(context).copyWith(
                          activeTrackColor: colors.active,
                          inactiveTrackColor: colors.inactiveTrack,
                          thumbColor: colors.accent,
                          overlayColor: colors.accent.withValues(alpha: 0.14),
                          valueIndicatorColor: colors.accentContainer,
                          valueIndicatorTextStyle: TextStyle(
                            color: colors.onAccentContainer,
                            fontWeight: FontWeight.w700,
                            fontSize: 12,
                          ),
                        ),
                        child: Material(
                          type: MaterialType.transparency,
                          child: Column(
                            children: [
                              const SizedBox(height: 8),
                              Container(
                                width: 36,
                                height: 4,
                                decoration: BoxDecoration(
                                  color: colors.subtle.withValues(alpha: 0.42),
                                  borderRadius: BorderRadius.circular(2),
                                ),
                              ),
                              const SizedBox(height: 6),
                              Padding(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 16,
                                ),
                                child: Container(
                                  constraints: const BoxConstraints(
                                    minHeight: 44,
                                  ),
                                  padding: const EdgeInsets.only(
                                    left: 11,
                                    right: 4,
                                  ),
                                  decoration: BoxDecoration(
                                    color: hasOverrides
                                        ? colors.accentContainer.withValues(
                                            alpha: colors.isDark ? 0.50 : 0.72,
                                          )
                                        : colors.surfaceContainerLow,
                                    borderRadius: BorderRadius.circular(12),
                                    border: Border.all(
                                      color: hasOverrides
                                          ? colors.accent.withValues(
                                              alpha: colors.isDark
                                                  ? 0.45
                                                  : 0.34,
                                            )
                                          : colors.hairline,
                                      width: 0.85,
                                    ),
                                  ),
                                  child: Row(
                                    children: [
                                      Icon(
                                        hasOverrides
                                            ? Icons.bookmark_added_outlined
                                            : Icons.layers_outlined,
                                        size: 16,
                                        color: hasOverrides
                                            ? colors.accent
                                            : colors.muted,
                                      ),
                                      const SizedBox(width: 7),
                                      Expanded(
                                        child: Text(
                                          hasOverrides
                                              ? '本书独立设置已生效'
                                              : '本书独立设置 · 跟随默认',
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontSize: 12,
                                            fontWeight: hasOverrides
                                                ? FontWeight.w700
                                                : FontWeight.w500,
                                            color: hasOverrides
                                                ? colors.onAccentContainer
                                                : colors.muted,
                                          ),
                                        ),
                                      ),
                                      const SizedBox(width: 8),
                                      Semantics(
                                        button: true,
                                        enabled:
                                            hasOverrides &&
                                            widget.onResetBookPrefs != null,
                                        label: '恢复默认',
                                        child: InkWell(
                                          key: const Key(
                                            'reader-book-prefs-reset',
                                          ),
                                          borderRadius: BorderRadius.circular(
                                            8,
                                          ),
                                          onTap:
                                              hasOverrides &&
                                                  widget.onResetBookPrefs !=
                                                      null
                                              ? () {
                                                  JoveHaptics.play(
                                                    context,
                                                    JoveHapticCue.action,
                                                  );
                                                  widget.onResetBookPrefs!();
                                                }
                                              : null,
                                          child: ConstrainedBox(
                                            constraints: const BoxConstraints(
                                              minWidth: 44,
                                              minHeight: 44,
                                            ),
                                            child: Padding(
                                              padding:
                                                  const EdgeInsets.symmetric(
                                                    horizontal: 8,
                                                  ),
                                              child: Center(
                                                child: FittedBox(
                                                  fit: BoxFit.scaleDown,
                                                  child: Text(
                                                    '恢复默认',
                                                    maxLines: 1,
                                                    style: TextStyle(
                                                      fontSize: 12,
                                                      fontWeight:
                                                          FontWeight.w700,
                                                      color:
                                                          hasOverrides &&
                                                              widget.onResetBookPrefs !=
                                                                  null
                                                          ? colors.accent
                                                          : colors.subtle,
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
                              const SizedBox(height: 8),
                              Padding(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 16,
                                ),
                                child: Container(
                                  padding: const EdgeInsets.all(4),
                                  decoration: BoxDecoration(
                                    color: colors.surfaceContainerLow,
                                    borderRadius: BorderRadius.circular(12),
                                    border: Border.all(
                                      color: colors.hairline,
                                      width: 0.85,
                                    ),
                                  ),
                                  child: SizedBox(
                                    height: 36,
                                    child: LayoutBuilder(
                                      builder: (context, tabConstraints) {
                                        final tabWidth =
                                            tabConstraints.maxWidth / 3;
                                        final alignX = _tab == 0
                                            ? -1.0
                                            : (_tab == 1 ? 0.0 : 1.0);
                                        return Stack(
                                          children: [
                                            Positioned.fill(
                                              child: AnimatedAlign(
                                                duration: JoveMotion.duration(
                                                  context,
                                                  const Duration(
                                                    milliseconds: 200,
                                                  ),
                                                ),
                                                curve: Curves.easeOutCubic,
                                                alignment: Alignment(alignX, 0),
                                                child: Container(
                                                  width: tabWidth,
                                                  decoration: BoxDecoration(
                                                    color:
                                                        colors.accentContainer,
                                                    borderRadius:
                                                        BorderRadius.circular(
                                                          9,
                                                        ),
                                                    border: Border.all(
                                                      color: colors.accent
                                                          .withValues(
                                                            alpha: colors.isDark
                                                                ? 0.48
                                                                : 0.34,
                                                          ),
                                                      width: 0.85,
                                                    ),
                                                  ),
                                                ),
                                              ),
                                            ),
                                            Row(
                                              crossAxisAlignment:
                                                  CrossAxisAlignment.stretch,
                                              children: [
                                                for (final (idx, label)
                                                    in const <(int, String)>[
                                                      (0, '阅读模式'),
                                                      (1, '通用'),
                                                      (2, '亮度与滤镜'),
                                                    ])
                                                  Expanded(
                                                    child: Semantics(
                                                      button: true,
                                                      selected: _tab == idx,
                                                      child: GestureDetector(
                                                        key: Key(
                                                          'reader-settings-tab-$idx',
                                                        ),
                                                        behavior:
                                                            HitTestBehavior
                                                                .opaque,
                                                        onTap: () => setState(
                                                          () => _tab = idx,
                                                        ),
                                                        child: Container(
                                                          padding:
                                                              const EdgeInsets.symmetric(
                                                                horizontal: 6,
                                                                vertical: 6,
                                                              ),
                                                          alignment:
                                                              Alignment.center,
                                                          child: FittedBox(
                                                            fit: BoxFit
                                                                .scaleDown,
                                                            child: Text(
                                                              label,
                                                              maxLines: 1,
                                                              style: TextStyle(
                                                                fontSize: 12.5,
                                                                fontWeight:
                                                                    _tab == idx
                                                                    ? FontWeight
                                                                          .w700
                                                                    : FontWeight
                                                                          .w500,
                                                                color:
                                                                    _tab == idx
                                                                    ? colors
                                                                          .onAccentContainer
                                                                    : colors
                                                                          .muted,
                                                              ),
                                                            ),
                                                          ),
                                                        ),
                                                      ),
                                                    ),
                                                  ),
                                              ],
                                            ),
                                          ],
                                        );
                                      },
                                    ),
                                  ),
                                ),
                              ),
                              const SizedBox(height: 10),
                              Expanded(
                                child: SingleChildScrollView(
                                  key: ValueKey<int>(_tab),
                                  padding: EdgeInsets.fromLTRB(
                                    16,
                                    4,
                                    16,
                                    bottomInset + 28,
                                  ),
                                  child: switch (_tab) {
                                    0 => _buildReadingModeTab(colors, s),
                                    1 => _buildGeneralTab(colors, s),
                                    _ => _buildFilterTab(colors, s),
                                  },
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ],
        );
      },
    );
  }

  Widget _buildReadingModeTab(JoveColors colors, AppSettings s) {
    final gapEnabled = _effectiveWebtoonGap;
    final paddingVal = _effectiveWebtoonPadding;
    final tapZone = _effectiveTapZoneMode;
    final isStripNoGap = widget.mode == ReadingMode.webtoon && !gapEnabled;
    final isStripGap = widget.mode == ReadingMode.webtoon && gapEnabled;
    final isPagedRtl =
        widget.mode == ReadingMode.paged &&
        widget.direction == ReadingDirection.rtl;
    final isPagedLtr =
        widget.mode == ReadingMode.paged &&
        widget.direction == ReadingDirection.ltr;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _sheetLabel(colors, '阅读器模式'),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            _choiceChip(
              colors,
              label: '条漫连续',
              selected: isStripNoGap,
              onTap: () => widget.onSelectModeAndDirection(
                ReadingMode.webtoon,
                ReadingDirection.vertical,
                gap: false,
              ),
            ),
            _choiceChip(
              colors,
              label: '条漫带间距',
              selected: isStripGap,
              onTap: () => widget.onSelectModeAndDirection(
                ReadingMode.webtoon,
                ReadingDirection.vertical,
                gap: true,
              ),
            ),
            _choiceChip(
              colors,
              label: '右起页漫（日漫）',
              selected: isPagedRtl,
              onTap: () => widget.onSelectModeAndDirection(
                ReadingMode.paged,
                ReadingDirection.rtl,
              ),
            ),
            _choiceChip(
              colors,
              label: '左起页漫',
              selected: isPagedLtr,
              onTap: () => widget.onSelectModeAndDirection(
                ReadingMode.paged,
                ReadingDirection.ltr,
              ),
            ),
          ],
        ),
        const SizedBox(height: 16),
        Row(
          children: [
            Expanded(child: _sheetLabel(colors, '条漫左右留白')),
            const SizedBox(width: 8),
            Text(
              '$paddingVal%',
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w700,
                color: colors.accent,
                fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
              ),
            ),
          ],
        ),
        Slider(
          key: const Key('reader-webtoon-padding-slider'),
          value: paddingVal.toDouble(),
          min: 0,
          max: 20,
          divisions: 5,
          onChanged: (v) => _previewPadding(v.round()),
          onChangeEnd: (v) => _commitPadding(v.round()),
        ),
        const SizedBox(height: 8),
        _sheetLabel(colors, '点击翻页区域'),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            for (final (id, label) in const <(String, String)>[
              ('edge', '边缘翻页'),
              ('l_shaped', 'L 型单手'),
              ('disabled', '仅唤出菜单'),
            ])
              _choiceChip(
                colors,
                label: label,
                selected: tapZone == id,
                onTap: () => _commitTapZone(id),
              ),
          ],
        ),
        if (widget.onBookPrefsChanged case final commit?
            when widget.supportsLayout) ...[
          const SizedBox(height: 16),
          _buildBookLayout(colors, commit),
        ],
      ],
    );
  }

  Widget _buildBookLayout(
    JoveColors colors,
    ValueChanged<BookReaderPrefs> commit,
  ) {
    final prefs = _prefs;
    final canRestore =
        prefs.cropLeft != 0 || prefs.cropRight != 0 || prefs.alternateCrop;
    Widget edge(bool left) {
      final label = left ? '左裁边' : '右裁边';
      final amount = (left ? prefs.cropLeft : prefs.cropRight).clamp(0, 45);
      BookReaderPrefs withAmount(double value) => left
          ? prefs.copyWith(cropLeft: value.round())
          : prefs.copyWith(cropRight: value.round());
      return Row(
        children: [
          _sheetLabel(colors, label),
          Expanded(
            child: Slider(
              key: Key(left ? 'reader-crop-left' : 'reader-crop-right'),
              value: amount.toDouble(),
              max: 45,
              divisions: 45,
              label: '$amount%',
              semanticFormatterCallback: (v) => '$label ${v.round()}%',
              onChanged: (v) => widget.onBookPrefsPreview?.call(withAmount(v)),
              onChangeEnd: (v) => commit(withAmount(v)),
            ),
          ),
          Text(
            '$amount%',
            style: TextStyle(
              color: colors.accent,
              fontWeight: FontWeight.w700,
              fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
            ),
          ),
        ],
      );
    }

    Widget toggle(
      String key,
      String title,
      bool value,
      ValueChanged<bool> change, {
      String? hint,
    }) => SwitchListTile(
      key: Key(key),
      contentPadding: EdgeInsets.zero,
      title: Text(title, style: TextStyle(fontSize: 14, color: colors.ink)),
      subtitle: hint == null
          ? null
          : Text(hint, style: TextStyle(fontSize: 12, color: colors.muted)),
      value: value,
      onChanged: change,
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(child: _sheetLabel(colors, '本书裁边')),
            TextButton(
              key: const Key('reader-crop-reset'),
              onPressed: canRestore
                  ? () => commit(
                      prefs.copyWith(
                        cropLeft: 0,
                        cropRight: 0,
                        alternateCrop: false,
                      ),
                    )
                  : null,
              child: const Text('恢复原图'),
            ),
          ],
        ),
        edge(true),
        edge(false),
        toggle(
          'reader-crop-alternate',
          '隔页互换左右裁边',
          prefs.alternateCrop,
          (v) => commit(prefs.copyWith(alternateCrop: v)),
          hint: '每话从第 2 张开始，偶数图交换左右比例',
        ),
        if (widget.mode == ReadingMode.paged) ...[
          const SizedBox(height: 16),
          _sheetLabel(colors, '宽图显示'),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final (id, label) in const [
                ('whole', '整幅'),
                ('split', '拆页'),
                ('rotate', '旋转'),
              ])
                Semantics(
                  button: true,
                  selected: prefs.widePage == id,
                  child: _choiceChip(
                    colors,
                    chipKey: Key('reader-wide-$id'),
                    minHeight: 48,
                    label: label,
                    selected: prefs.widePage == id,
                    onTap: () => commit(prefs.copyWith(widePage: id)),
                  ),
                ),
            ],
          ),
          if (prefs.widePage == 'split')
            toggle(
              'reader-reverse-split',
              '反转拆页顺序',
              prefs.reverseSplit,
              (v) => commit(prefs.copyWith(reverseSplit: v)),
              hint:
                  (widget.direction == ReadingDirection.rtl) !=
                      prefs.reverseSplit
                  ? '先看右半页'
                  : '先看左半页',
            ),
          toggle(
            'reader-dual-page',
            '双页并排',
            prefs.dualPage,
            (v) => commit(prefs.copyWith(dualPage: v)),
            hint: '只配对同一话的普通页，宽图和长图单独显示',
          ),
          if (prefs.dualPage)
            toggle(
              'reader-single-cover',
              '每话封面单独显示',
              prefs.singleCover,
              (v) => commit(prefs.copyWith(singleCover: v)),
            ),
        ],
      ],
    );
  }

  Widget _buildGeneralTab(JoveColors colors, AppSettings s) {
    final activeBg = _effectiveReaderBg;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _sheetLabel(colors, '阅读背景色'),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            for (final (id, label, swatch) in const <(String, String, Color?)>[
              ('auto', '跟随主题', null),
              ('black', '纯黑', Color(0xFF000000)),
              ('gray', '深灰', Color(0xFF202125)),
              ('paper', '暖纸', Color(0xFFF3EFE6)),
              ('white', '纯白', Color(0xFFFFFFFF)),
            ])
              _choiceChip(
                colors,
                label: label,
                swatch: swatch,
                selected: activeBg == id,
                onTap: () => _commitReaderBg(id),
              ),
          ],
        ),
        const SizedBox(height: 12),
        SwitchListTile(
          key: const Key('reader-setting-keep-screen-on'),
          contentPadding: EdgeInsets.zero,
          title: Text(
            '屏幕常亮',
            style: TextStyle(fontSize: 14, color: colors.ink),
          ),
          subtitle: Text(
            '阅读期间保持屏幕点亮不自动息屏',
            style: TextStyle(fontSize: 12, color: colors.muted),
          ),
          value: s.keepScreenOn,
          onChanged: (v) =>
              widget.onSettingsChanged(s.copyWith(keepScreenOn: v)),
        ),
        SwitchListTile(
          key: const Key('reader-setting-volume-paging'),
          contentPadding: EdgeInsets.zero,
          title: Text(
            '音量键翻页/滚屏',
            style: TextStyle(fontSize: 14, color: colors.ink),
          ),
          subtitle: Text(
            '音量加减键控制前后翻页或平滑滚屏',
            style: TextStyle(fontSize: 12, color: colors.muted),
          ),
          value: s.volumeKeyPaging,
          onChanged: (v) =>
              widget.onSettingsChanged(s.copyWith(volumeKeyPaging: v)),
        ),
        if (widget.onBookPrefsChanged != null)
          SwitchListTile(
            key: const Key('reader-setting-stop-chapter-end'),
            contentPadding: EdgeInsets.zero,
            title: Text(
              '章末停顿提示',
              style: TextStyle(fontSize: 14, color: colors.ink),
            ),
            subtitle: Text(
              '读至本话末尾时轻停确认，防止无感滑入下一话',
              style: TextStyle(fontSize: 12, color: colors.muted),
            ),
            value: _effectiveStopAtChapterEnd,
            onChanged: _commitStopAtChapterEnd,
          ),
        SwitchListTile(
          key: const Key('reader-setting-auto-detect-layout'),
          contentPadding: EdgeInsets.zero,
          title: Text(
            '智能版式建议',
            style: TextStyle(fontSize: 14, color: colors.ink),
          ),
          subtitle: Text(
            '根据图片宽高比提示条漫或页漫，不自动强切',
            style: TextStyle(fontSize: 12, color: colors.muted),
          ),
          value: s.autoDetectLayout,
          onChanged: (v) =>
              widget.onSettingsChanged(s.copyWith(autoDetectLayout: v)),
        ),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: Text(
            '常驻底部页码角标',
            style: TextStyle(fontSize: 14, color: colors.ink),
          ),
          subtitle: Text(
            '隐藏工具栏时在底部居中轻显页码',
            style: TextStyle(fontSize: 12, color: colors.muted),
          ),
          value: s.showPageIndicator,
          onChanged: (v) =>
              widget.onSettingsChanged(s.copyWith(showPageIndicator: v)),
        ),
        const SizedBox(height: 8),
        _sheetLabel(colors, '自动阅读坏图跳过等待'),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            for (final (sec, label) in const <(int, String)>[
              (0, '不跳过'),
              (3, '3秒'),
              (5, '5秒'),
              (10, '10秒'),
            ])
              _choiceChip(
                colors,
                chipKey: Key('reader-skip-bad-$sec'),
                label: label,
                selected: s.autoReadSkipBadSec == sec,
                onTap: () => widget.onSettingsChanged(
                  s.copyWith(autoReadSkipBadSec: sec),
                ),
              ),
          ],
        ),
        const SizedBox(height: 14),
        _sheetLabel(colors, '屏幕方向锁定'),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            for (final (id, label) in const <(String, String)>[
              ('auto', '跟随系统'),
              ('portrait', '锁定竖屏'),
              ('landscape', '锁定横屏'),
            ])
              _choiceChip(
                colors,
                label: label,
                selected: s.orientationLock == id,
                onTap: () =>
                    widget.onSettingsChanged(s.copyWith(orientationLock: id)),
              ),
          ],
        ),
      ],
    );
  }

  Widget _buildFilterTab(JoveColors colors, AppSettings s) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(child: _sheetLabel(colors, '夜间压暗亮度')),
            const SizedBox(width: 8),
            Text(
              '${(s.dimOverlay * 100).round()}%',
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w700,
                color: colors.accent,
                fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
              ),
            ),
          ],
        ),
        Slider(
          value: s.dimOverlay,
          min: 0.0,
          max: 0.75,
          divisions: 15,
          onChanged: (v) => widget.onPreview(s.copyWith(dimOverlay: v)),
          onChangeEnd: (v) =>
              widget.onSettingsChanged(s.copyWith(dimOverlay: v)),
        ),
        const SizedBox(height: 8),
        _sheetLabel(colors, '画面色彩滤镜（实时预览）'),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            for (final (id, label) in const <(String, String)>[
              ('none', '原色'),
              ('warm', '护眼暖黄'),
              ('grayscale', '黑白灰度'),
              ('invert', '夜间反色'),
            ])
              _choiceChip(
                colors,
                label: label,
                selected: s.colorFilter == id,
                onTap: () =>
                    widget.onSettingsChanged(s.copyWith(colorFilter: id)),
              ),
          ],
        ),
      ],
    );
  }

  Widget _sheetLabel(JoveColors colors, String text) => Text(
    text,
    style: TextStyle(
      fontSize: 12.5,
      fontWeight: FontWeight.w700,
      color: colors.muted,
    ),
  );

  Widget _choiceChip(
    JoveColors colors, {
    Key? chipKey,
    required String label,
    required bool selected,
    required VoidCallback onTap,
    Color? swatch,
    double minHeight = 0,
  }) {
    final border = selected
        ? colors.accent.withValues(alpha: colors.isDark ? 0.54 : 0.38)
        : colors.hairline;
    return Semantics(
      button: true,
      selected: selected,
      child: GestureDetector(
        key: chipKey,
        onTap: onTap,
        child: Container(
          constraints: BoxConstraints(minHeight: math.max(34.0, minHeight)),
          padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 7),
          decoration: ShapeDecoration(
            color: selected
                ? colors.accentContainer
                : colors.surfaceContainerLow,
            shape: StadiumBorder(side: BorderSide(color: border, width: 0.9)),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (swatch != null) ...[
                Container(
                  width: 12,
                  height: 12,
                  decoration: BoxDecoration(
                    color: swatch,
                    shape: BoxShape.circle,
                    border: Border.all(color: colors.hairline, width: 0.85),
                  ),
                ),
                const SizedBox(width: 6),
              ],
              Flexible(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                    color: selected ? colors.onAccentContainer : colors.ink,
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

/// 悬浮液态玻璃目录抽屉（支持章节搜索 + 正倒序 + 已离线标识 + chapterKey 优先定位与失效章节保护）。
class ReaderTocDrawer extends StatefulWidget {
  const ReaderTocDrawer({
    super.key,
    required this.chapters,
    required this.currentChapterId,
    this.currentChapterKey = '',
    required this.onSelect,
    required this.onClose,
  });

  final List<ChapterSummary> chapters;
  final String currentChapterId;
  final String currentChapterKey;
  final ValueChanged<ChapterSummary> onSelect;
  final VoidCallback onClose;

  @override
  State<ReaderTocDrawer> createState() => _ReaderTocDrawerState();
}

class _ReaderTocDrawerState extends State<ReaderTocDrawer> {
  bool _descending = false;
  final TextEditingController _searchCtrl = TextEditingController();

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colors = JoveColors.of(context);
    final q = _searchCtrl.text.trim().toLowerCase();
    final ordered = _descending
        ? widget.chapters.reversed.toList()
        : widget.chapters;
    final list = q.isEmpty
        ? ordered
        : ordered.where((c) => c.title.toLowerCase().contains(q)).toList();
    final matchByKey =
        widget.currentChapterKey.isNotEmpty &&
        widget.chapters.any((c) => c.chapterKey == widget.currentChapterKey);
    final topInset = MediaQuery.paddingOf(context).top;
    final bottomInset = MediaQuery.paddingOf(context).bottom;

    return Stack(
      fit: StackFit.expand,
      children: [
        GestureDetector(
          key: const Key('reader-toc-scrim'),
          onTap: widget.onClose,
          child: ColoredBox(color: Colors.black.withValues(alpha: 0.34)),
        ),
        Align(
          alignment: Alignment.centerLeft,
          child: Padding(
            padding: EdgeInsets.fromLTRB(
              12,
              topInset + 12,
              12,
              bottomInset + 12,
            ),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 310),
              child: JoveGlassSurface(
                key: const ValueKey('reader-toc-drawer'),
                radius: 22,
                blurSigma: 22,
                padding: const EdgeInsets.fromLTRB(14, 12, 14, 10),
                child: Material(
                  type: MaterialType.transparency,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  '章节目录',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 16,
                                    fontWeight: FontWeight.w700,
                                    color: colors.ink,
                                  ),
                                ),
                                Text(
                                  '共 ${widget.chapters.length} 话',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: colors.badgeStyle(),
                                ),
                              ],
                            ),
                          ),
                          TextButton(
                            onPressed: () =>
                                setState(() => _descending = !_descending),
                            child: Text(_descending ? '倒序' : '正序'),
                          ),
                          Semantics(
                            label: '关闭目录',
                            child: IconButton(
                              key: const Key('reader-toc-close'),
                              onPressed: widget.onClose,
                              icon: Icon(
                                Icons.close_rounded,
                                color: colors.ink,
                              ),
                              tooltip: '关闭目录',
                            ),
                          ),
                        ],
                      ),
                      TextField(
                        controller: _searchCtrl,
                        onChanged: (_) => setState(() {}),
                        style: TextStyle(fontSize: 13, color: colors.ink),
                        decoration: InputDecoration(
                          filled: true,
                          fillColor: colors.surfaceContainerLow,
                          isDense: true,
                          constraints: const BoxConstraints(minHeight: 38),
                          contentPadding: const EdgeInsets.symmetric(
                            horizontal: 11,
                            vertical: 9,
                          ),
                          prefixIcon: Icon(
                            Icons.search_rounded,
                            size: 16,
                            color: colors.subtle,
                          ),
                          prefixIconConstraints: const BoxConstraints(
                            minWidth: 34,
                            minHeight: 32,
                          ),
                          border: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(11),
                            borderSide: BorderSide(
                              color: colors.hairline,
                              width: 0.85,
                            ),
                          ),
                          enabledBorder: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(11),
                            borderSide: BorderSide(
                              color: colors.hairline,
                              width: 0.85,
                            ),
                          ),
                          focusedBorder: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(11),
                            borderSide: BorderSide(
                              color: colors.accent,
                              width: 1.4,
                            ),
                          ),
                          hintText: '快速定位章节…',
                          hintStyle: TextStyle(
                            fontSize: 12.5,
                            color: colors.subtle,
                          ),
                        ),
                      ),
                      const SizedBox(height: 8),
                      Expanded(
                        child: ListView.separated(
                          itemCount: list.length,
                          separatorBuilder: (_, _) => Divider(
                            height: 1,
                            thickness: 0.55,
                            color: colors.hairline.withValues(alpha: 0.65),
                          ),
                          itemBuilder: (context, index) {
                            final ch = list[index];
                            final current = matchByKey
                                ? ch.chapterKey == widget.currentChapterKey
                                : ch.id == widget.currentChapterId;
                            final unavailable = ch.missing && !ch.downloaded;
                            final itemKeySuffix = ch.chapterKey.isNotEmpty
                                ? '${ch.id}-${ch.chapterKey}'
                                : ch.id;
                            return Semantics(
                              button: true,
                              enabled: !unavailable,
                              selected: current,
                              label: unavailable
                                  ? '${ch.title}，来源已移除'
                                  : ch.title,
                              child: InkWell(
                                key: Key(
                                  ch.chapterKey.isNotEmpty &&
                                          widget.chapters
                                                  .where((c) => c.id == ch.id)
                                                  .length >
                                              1
                                      ? 'toc-chapter-$itemKeySuffix'
                                      : 'toc-chapter-${ch.id}',
                                ),
                                borderRadius: BorderRadius.circular(10),
                                onTap: unavailable
                                    ? null
                                    : () => widget.onSelect(ch),
                                child: Container(
                                  padding: const EdgeInsets.symmetric(
                                    vertical: 10,
                                    horizontal: 6,
                                  ),
                                  decoration: current
                                      ? BoxDecoration(
                                          color: colors.accentContainer
                                              .withValues(
                                                alpha: colors.isDark
                                                    ? 0.42
                                                    : 0.65,
                                              ),
                                          borderRadius: BorderRadius.circular(
                                            10,
                                          ),
                                        )
                                      : null,
                                  child: Row(
                                    children: [
                                      SizedBox(
                                        width: 32,
                                        child: FittedBox(
                                          fit: BoxFit.scaleDown,
                                          alignment: Alignment.centerLeft,
                                          child: Text(
                                            (ch.index + 1).toString().padLeft(
                                              2,
                                              '0',
                                            ),
                                            maxLines: 1,
                                            style: colors.badgeStyle(
                                              color: current
                                                  ? colors.accent
                                                  : colors.subtle,
                                            ),
                                          ),
                                        ),
                                      ),
                                      Expanded(
                                        child: Column(
                                          crossAxisAlignment:
                                              CrossAxisAlignment.start,
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            Text(
                                              ch.title,
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: TextStyle(
                                                fontSize: 13.5,
                                                fontWeight: current
                                                    ? FontWeight.w700
                                                    : FontWeight.w500,
                                                color: unavailable
                                                    ? colors.subtle
                                                    : (current
                                                          ? (colors.isDark
                                                                ? colors.accent
                                                                : colors
                                                                      .onAccentContainer)
                                                          : colors.ink),
                                              ),
                                            ),
                                            if (unavailable) ...[
                                              const SizedBox(height: 2),
                                              Text(
                                                '来源已移除',
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                                style: colors.badgeStyle(
                                                  color: colors.warning,
                                                ),
                                              ),
                                            ],
                                          ],
                                        ),
                                      ),
                                      if (ch.downloaded)
                                        Padding(
                                          padding: const EdgeInsets.only(
                                            left: 6,
                                          ),
                                          child: Icon(
                                            Icons.offline_pin_rounded,
                                            size: 16,
                                            color: colors.ok,
                                          ),
                                        ),
                                    ],
                                  ),
                                ),
                              ),
                            );
                          },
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
    );
  }
}
