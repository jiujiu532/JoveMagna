part of 'live_reader_page.dart';

typedef _MarkSender = Future<void> Function(
  MangaDetail detail,
  ChapterSummary chapter,
  String mode,
);

// 只观察正文的实际出帧和位置，不用锚点中线、预取结果或页数推断读完。
class _ReadEvidence {
  _ReadEvidence(this.detail, this._onSettled);

  final MangaDetail detail;
  final VoidCallback _onSettled;
  final _viewport = GlobalKey();
  final _frames = <StripPageId, GlobalKey>{};
  final _pointers = <int>{};
  final _marks = <(String, String), _ChapterMarks>{};
  Timer? _idle;

  bool get hasActivePointers => _pointers.isNotEmpty;

  void resetFrames() {
    _idle?.cancel();
    _frames.clear();
  }

  void cancelIdle() {
    _idle?.cancel();
  }

  void evictChapter(ChapterManifest chapter) {
    final key = chapter.chapterKey.isEmpty
        ? chapter.chapterId
        : chapter.chapterKey;
    _frames.removeWhere(
      (id, _) =>
          id.bookKey == chapter.bookKey &&
          id.editionKey == chapter.editionKey &&
          id.chapterKey == key &&
          id.revision == chapter.revision,
    );
  }

  void schedule() {
    _idle?.cancel();
    if (_pointers.isEmpty) {
      _idle = Timer(const Duration(milliseconds: 400), _onSettled);
    }
  }

  void _release(PointerEvent event) {
    _pointers.remove(event.pointer);
    schedule();
  }

  Widget viewport(Widget content) {
    // 旋转、切模式或收起预览后也需按新布局重新取证。
    schedule();
    return Listener(
      key: _viewport,
      onPointerDown: (event) {
        _pointers.add(event.pointer);
        _idle?.cancel();
      },
      onPointerUp: _release,
      onPointerCancel: _release,
      child: NotificationListener<ScrollEndNotification>(
        onNotification: (_) {
          schedule();
          return false;
        },
        child: content,
      ),
    );
  }

  // 仅在 frameBuilder 返回正文时挂载。占位、失败或已卸载的旧图没有可用坐标。
  Widget frame(StripPageId id, Widget image) =>
      KeyedSubtree(key: _frames.putIfAbsent(id, GlobalKey.new), child: image);

  bool visible(StripPageId id, double aspect, {required bool bottom}) {
    final viewport = _viewport.currentContext?.findRenderObject();
    final image = _frames[id]?.currentContext?.findRenderObject();
    if (viewport is! RenderBox ||
        image is! RenderBox ||
        !viewport.hasSize ||
        !image.hasSize ||
        !image.attached) {
      return false;
    }
    // 普通页的画布可能有留白；适宽长图及条漫画布本身就是图片比例。
    final size = applyBoxFit(
      BoxFit.contain,
      Size(1, aspect),
      image.size,
    ).destination;
    final rect = Alignment.center.inscribe(size, Offset.zero & image.size);
    final painted = Rect.fromPoints(
      image.localToGlobal(rect.topLeft, ancestor: viewport),
      image.localToGlobal(rect.bottomRight, ancestor: viewport),
    );
    return painted.overlaps(Offset.zero & viewport.size) &&
        (!bottom || painted.bottom <= viewport.size.height + 0.01);
  }

  // 返回详情前等所有已发出的读标落定；退出本身不产生新的读完证据。
  Future<void> flush() async {
    _idle?.cancel();
    await Future.wait(_marks.values.map((mark) => mark.pending));
  }

  void report(_MarkSender send, ChapterSummary chapter, bool read) {
    final key = (chapter.editionKey, chapter.chapterKey);
    _marks
        .putIfAbsent(key, () => _ChapterMarks(detail, chapter))
        .report(send, read);
  }
}

// 同一阅读会话每章最多两次写入。进度先发时，读完须等它返回，且沿用打开时的修订。
class _ChapterMarks {
  _ChapterMarks(this.detail, this.chapter);

  final MangaDetail detail;
  final ChapterSummary chapter;
  Future<void>? _progress;
  Future<void>? _read;
  bool _conflict = false;

  Future<void> get pending => _read ?? _progress ?? Future<void>.value();

  void report(_MarkSender send, bool read) {
    if (_read != null || _conflict || chapter.readState == 'read') return;
    if (read) {
      _read = _send(send, 'autoRead');
    } else if (chapter.readState != 'inProgress') {
      _progress ??= _send(send, 'autoProgress');
    }
  }

  Future<void> _send(_MarkSender send, String mode) async {
    if (mode == 'autoRead' && _progress != null) await _progress;
    if (_conflict) return;
    try {
      await send(detail, chapter, mode);
    } on LibraryConflict {
      // 手动设未读等显式操作优先；不换用新修订重试，也不继续发送排队中的读完。
      _conflict = true;
    } catch (_) {
      // 自动标记失败不阻断正文和独立的续读位置保存。
    }
  }
}
