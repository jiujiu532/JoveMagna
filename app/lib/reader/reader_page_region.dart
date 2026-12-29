import 'package:material_ui/material_ui.dart';

import '../core/models.dart';

/// 原图上的显示区间。只变换解码后的画布，缓存、导出和续读仍然使用原图。
@immutable
class ReaderPageRegion {
  const ReaderPageRegion({this.left = 0, this.right = 0, this.rotate = false});

  factory ReaderPageRegion.forPage(
    BookReaderPrefs prefs,
    int index, {
    bool? rightHalf,
    bool rotate = false,
  }) {
    if (rightHalf == null &&
        !rotate &&
        prefs.cropLeft == 0 &&
        prefs.cropRight == 0) {
      return const ReaderPageRegion();
    }
    final swap = prefs.alternateCrop && index.isOdd;
    final left = (swap ? prefs.cropRight : prefs.cropLeft).clamp(0, 45) / 100;
    final right = (swap ? prefs.cropLeft : prefs.cropRight).clamp(0, 45) / 100;
    // 拆页以原图中缝为界，不让不对称裁边把另一页的内容带过来。
    return ReaderPageRegion(
      left: rightHalf == true ? 0.5 : left,
      right: rightHalf == false ? 0.5 : right,
      rotate: rotate,
    );
  }

  final double left;
  final double right;
  final bool rotate;

  // 互换左右时整图缩放比例相同，按两侧之和计算避免隔页累计浮点误差。
  double get _width => 1 - (left + right);
  double get widthScale => 1 / _width;
  double aspect(double original) =>
      rotate ? _width / original : original / _width;

  Widget apply(Widget image, double? original, {Alignment? alignment}) {
    if (original == null || original <= 0 || !original.isFinite) return image;
    final cropped = left + right > 0;
    if (!cropped && !rotate && alignment == null) return image;
    if (cropped) {
      image = ClipRect(
        child: FractionallySizedBox(
          widthFactor: widthScale,
          alignment: Alignment((left - right) / (left + right), 0),
          child: image,
        ),
      );
    }
    if (rotate) image = RotatedBox(quarterTurns: 1, child: image);
    return Align(
      alignment: alignment ?? Alignment.center,
      child: AspectRatio(aspectRatio: 1 / aspect(original), child: image),
    );
  }
}
