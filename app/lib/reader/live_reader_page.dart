import 'dart:async';
import 'dart:collection';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../core/core_api.dart';
import '../core/haptics.dart';
import '../core/models.dart';
import '../core/motion_tokens.dart';
import '../core/native_bridge.dart';
import '../core/privacy_controller.dart';
import '../core/reading_activity.dart';
import '../core/settings_writer.dart';
import '../core/theme.dart';
import '../ui/glass_surface.dart';
import 'paged_reader_view.dart';
import 'reader_controls.dart';
import 'reader_image_sheet.dart';
import 'reader_menu_lock.dart';
import 'reader_page_region.dart';
import 'strip_window.dart';

part 'read_evidence.dart';

// 按 CoreApi 实例隔离的单书页漫左右起方向记忆：同一会话跨重开保留，跨测试用例零串扰。
final Expando<Map<String, ReadingDirection>> _bookPagedDirections =
    Expando<Map<String, ReadingDirection>>('bookPagedDirections');

// 按 CoreApi 实例隔离的单书阅读偏好内存缓存：既加速同进程重开，又为无 readerProV1 的旧核心提供内存回退。
final Expando<Map<String, BookReaderPrefs>> _memoryBookPrefsStore =
    Expando<Map<String, BookReaderPrefs>>('memoryBookPrefsStore');

// 旧页漫记录及整图跳转的 0 表示图顶；非零值是屏幕中线在图中的相对位置。
double _topForOffset(
  double imageHeight,
  double viewportHeight,
  double offset,
) => offset == 0 ? 0 : imageHeight * offset - viewportHeight / 2;

class _PrefetchTask {
  _PrefetchTask(this.token) : _cancel = Completer<void>();

  final String token;
  final Completer<void> _cancel;
  bool canceled = false;

  Future<void> get signal => _cancel.future;

  void cancel() {
    if (canceled) return;
    canceled = true;
    if (!_cancel.isCompleted) _cancel.complete();
  }
}

class _EdgeState {
  _EdgeState({
    required this.baseChapterKey,
    required this.direction,
    required this.expectedNeighborKey,
  });

  final String baseChapterKey;
  final int direction; // -1 前一话，1 下一话
  String expectedNeighborKey;
  bool loading = false;
  String status = '';
  String errorMessage = '';
  int requestSeq = 0;
}

/// 正式端在线 + 离线双模式阅读器：
/// - 条漫连续长条（StripWindow 连续多话单视口、真实解码尺寸稳锚、零跳帧、离线边界确认）
/// - 页漫翻页（RTL/LTR 不重排编号、跟手取消物理、双击/双指缩放与多指防误翻、跨页完整展示）
/// - 精确持久化 v2 `ReadingAnchor`（支持旧进度试读确认与受保护记录只读浏览）。
class LiveReaderPage extends StatefulWidget {
  const LiveReaderPage({
    super.key,
    required this.api,
    required this.detail,
    required this.initialChapter,
    this.initialAnchor,
    this.returnOriginAnchor,
    this.resume = false,
    this.resumeOnServer,
    this.localOnly = false,
    this.settingsWriter,
    this.onDownloadsChanged,
    this.onClosing,
    required this.onToggleTheme,
  });

  final CoreApi api;
  final MangaDetail detail;
  final ChapterSummary initialChapter;
  final ReadingAnchor? initialAnchor;
  final ReadingAnchor? returnOriginAnchor;
  final bool resume;
  final bool? resumeOnServer;
  final bool localOnly;
  final SettingsWriter? settingsWriter;
  final VoidCallback? onDownloadsChanged;
  // 等位置与读标都落定；仅最后一笔位置写入失败时返回 false。
  final ValueChanged<Future<bool>>? onClosing;
  final VoidCallback onToggleTheme;

  @override
  State<LiveReaderPage> createState() => _LiveReaderPageState();
}

class _LiveReaderPageState extends State<LiveReaderPage>
    with WidgetsBindingObserver {
  static const double _defaultStripAspect = 1.45; // height / width
  static const int _maxMemoryImages = 28;
  static const int _maxMeasuredRatios = 2048;
  static const double _boundaryHintThreshold = 160.0;
  static const Duration _kLongPressTimeout = Duration(milliseconds: 480);
  static const double _kLongPressMoveSlop = 12.0;
  static const Set<String> _offlineBoundaryStatuses = <String>{
    'offlineRequired',
    'disabled',
    'damaged',
  };

  late final ReadingActivity _activity;
  late final Timer _activityTimer;
  late ReadingMode _mode;
  late ReadingDirection _direction;
  late int _chapterIdx;

  ChapterManifest? _manifest;
  bool _loadingManifest = true;
  String? _manifestError;

  // readerWindow 会话模式专用状态
  String _readerId = '';
  String _openBlockStatus = '';
  String _anchorStatus = 'none'; // 'none' | 'exact' | 'confirm' | 'protected'
  ReadingAnchor? _unverifiedAnchor;
  ChapterManifest? _initialSessionManifest;
  bool _confirmSubmitting = false;
  int _windowSeq = 0;
  int _commitSeq = 0;
  int _sessionOpenTicket = 0;
  ReadingAnchor? _lastCommittedAnchor;

  StripWindow? _stripWindow;
  ChapterManifest? _activeStripChapter;
  StripTarget? _pendingStripTarget;
  final StripScrollController _stripController = StripScrollController();
  final Map<String, ({String prev, String next})> _chapterNeighbors =
      <String, ({String prev, String next})>{};
  final Map<(String, int), _EdgeState> _edgeStates =
      <(String, int), _EdgeState>{};
  ChapterSummary? _pendingExplicitOnlineTarget;
  ReadingAnchor? _pendingExplicitOnlineAnchor;
  bool _pendingExplicitOnlineClearReturnOrigin = false;
  bool _nearTopEdge = true;
  bool _nearBottomEdge = false;
  double _lastStripOffset = 0.0;
  int _stripScrollDir = 1;
  int _pagedScrollDir = 1;
  int _scrubCancelToken = 0;
  ReaderScrubTarget? _previewTarget;

  String? _chapterFloatingTitle;
  Timer? _chapterPillTimer;

  bool _chromeVisible = true;
  bool _tocOpen = false;
  bool _settingsOpen = false;
  bool _downloadingChapter = false;
  bool _autoScrolling = false;
  int _autoScrollSpeed = 2; // 1 慢 / 2 中 / 3 快
  int _pagedAutoReadElapsedMs = 0;
  int _badImageWaitMs = 0;
  String _badImageWaitSignature = '';
  final Set<String> _skippedFailedTokens = <String>{};
  Timer? _autoScrollTimer;
  Timer? _noticeTimer;
  String? _readerNotice;
  AppSettings _settings = const AppSettings();
  BookReaderPrefs _bookPrefs = const BookReaderPrefs();
  bool _bookPrefsMutatedInSession = false;
  Future<void>? _initialBookPrefsFuture;
  SettingsWriter? _writer;
  int? _previewIndex;
  AppLifecycleState _appLifecycleState = AppLifecycleState.resumed;
  final Set<int> _activePointers = <int>{};

  // 0.7.0 专业阅读器交互状态：防误触悬浮小锁、智能版式建议、长按单图菜单、原生常亮/音量键守卫
  bool _menuLocked = false;
  ReaderLockDockSpot _portraitLockSpot = const ReaderLockDockSpot(
    dockRight: true,
    yRatio: 0.52,
  );
  ReaderLockDockSpot _landscapeLockSpot = const ReaderLockDockSpot(
    dockRight: true,
    yRatio: 0.52,
  );
  bool _hasInitialHistoryProgress = false;
  bool _userHasScrolledOrPaged = false;
  bool _layoutSuggestionDismissed = false;
  ReadingMode? _suggestedLayoutMode;
  final Set<String> _confirmedChapterEndKeys = <String>{};
  ReadingAnchor? _pendingReturnOrigin;

  ReaderImageTarget? _imageActionTarget;
  bool _imageActionBusy = false;
  final Map<String, int> _tokenReloadEpochs = <String, int>{};
  final Map<int, Offset> _canvasPointers = <int, Offset>{};
  Timer? _longPressTimer;
  int? _longPressPointer;
  int? _activeHoldGesturePointer;
  Offset _longPressOriginLocal = Offset.zero;
  bool _longPressFired = false;
  bool _multiTouchSuppressTap = false;
  bool _stripBallisticActive = false;
  ValueNotifier<bool>? _observedScrollingNotifier;

  bool? _lastKeepScreenOn;
  bool? _lastVolumeIntercept;

  int _currentImageIndex = 0;
  double _currentRelativeOffset = 0.0;
  bool _pageZoomed = false;
  int _manifestTicket = 0;
  int _stripLayoutTicket = 0;
  bool _positioningStrip = false;
  // 旧兼容单章模式的图顶坐标（末项为总高）。会话模式改用 StripLayout。
  List<double> _stripEdges = const [];
  double? _pendingStripPixels;
  final _paintedTokens = <String>{};
  final _paintedPages = <StripPageId>{};
  final _bottomReachedPages = <StripPageId>{};
  bool _bottomCheckScheduled = false;
  final _tokenToPageId = <String, StripPageId>{};
  _ReadEvidence? _evidence;

  // 旧单章兼容滚动控制器；会话模式使用 _stripController。
  final ScrollController _stripScroll = ScrollController(
    keepScrollOffset: false,
  );
  final PagedReaderController _pagedController = PagedReaderController();
  Timer? _saveDebounce;
  Future<bool> _saving = Future.value(true);
  Future<bool>? _shutdownFuture;
  bool _closing = false;

  final LinkedHashMap<String, Uint8List> _imageCache =
      LinkedHashMap<String, Uint8List>();
  final Map<String, Future<Uint8List>> _inflightImages =
      <String, Future<Uint8List>>{};
  final Map<String, Completer<void>> _foregroundCancels =
      <String, Completer<void>>{};
  final Map<String, _PrefetchTask> _prefetchTasks = <String, _PrefetchTask>{};
  final LinkedHashMap<String, double> _measuredRatios =
      LinkedHashMap<String, double>();
  final Set<String> _failedTokens = <String>{};

  double _lastViewportWidth = 390.0;
  double _lastViewportHeight = 800.0;

  bool get _useReaderSession =>
      widget.api.reader != null &&
      widget.initialChapter.editionKey.trim().isNotEmpty &&
      widget.initialChapter.chapterKey.trim().isNotEmpty;

  bool get _effectiveResume =>
      widget.resumeOnServer ?? (widget.resume || widget.initialAnchor != null);

  bool get _effectiveLocalOnly =>
      widget.localOnly ||
      widget.initialChapter.downloaded ||
      widget.detail.fromOffline;

  ScrollController get _activeStripScroll =>
      _useReaderSession ? _stripController : _stripScroll;

  ChapterSummary get _currentChapter => _chapterIdx < 0
      ? widget.initialChapter
      : widget.detail.chapters[_chapterIdx];

  List<ChapterSummary> get _sameEditionChapters {
    final activeEdition = (_activeStripChapter?.editionKey.isNotEmpty ?? false)
        ? _activeStripChapter!.editionKey
        : _currentChapter.editionKey;
    return widget.detail.chapters
        .where((c) => c.editionKey == activeEdition)
        .toList();
  }

  bool get _canWriteSessionProgress =>
      !_obscured &&
      !_activity.incognito &&
      _pendingReturnOrigin == null &&
      (!_useReaderSession ||
          (_readerId.isNotEmpty &&
              (_anchorStatus == 'none' || _anchorStatus == 'exact')));

  bool get _canSendSessionMarks => _canWriteSessionProgress;

  late final _privacy = PrivacyController.forApi(widget.api);
  bool get _obscured => _privacy?.obscured ?? false;
  bool _lastObscured = false;

  void _onProtectionChanged() {
    if (!mounted || _closing || _lastObscured == _obscured) return;
    _lastObscured = _obscured;
    _syncNativePlatformStates();
    _syncActivity();
    if (_obscured) {
      _saveDebounce?.cancel();
      _evidence?.cancelIdle();
      _cancelLongPressTimer();
    } else if (_appLifecycleState == AppLifecycleState.resumed) {
      _evidence?.schedule();
      _scheduleCurrentBottomCheck();
    }
  }

  bool get _hasInterceptableOverlay =>
      _obscured ||
      _settingsOpen ||
      _tocOpen ||
      _imageActionTarget != null ||
      _pendingExplicitOnlineTarget != null ||
      _previewIndex != null ||
      _previewTarget != null;

  String get _bookPreferenceKey {
    final key = widget.detail.bookKey.trim();
    if (key.isNotEmpty) return key;
    return '${widget.detail.sourceId}::${widget.detail.bookId}';
  }

  BookReaderPrefs? _readMemoryBookPrefs() =>
      _memoryBookPrefsStore[widget.api]?[_bookPreferenceKey];

  void _writeMemoryBookPrefs(BookReaderPrefs prefs) {
    final map = _memoryBookPrefsStore[widget.api] ??=
        <String, BookReaderPrefs>{};
    map[_bookPreferenceKey] = prefs;
  }

  int get _effectiveWebtoonPadding =>
      (_bookPrefs.webtoonPadding ?? _settings.webtoonPadding).clamp(0, 20);

  bool get _effectiveWebtoonGap =>
      _bookPrefs.webtoonGap ?? _settings.webtoonGap;

  String get _effectiveReaderBg =>
      _bookPrefs.readerBg.isNotEmpty ? _bookPrefs.readerBg : _settings.readerBg;

  String get _effectiveTapZoneMode => _bookPrefs.tapZoneMode.isNotEmpty
      ? _bookPrefs.tapZoneMode
      : _settings.tapZoneMode;

  bool get _effectiveStopAtChapterEnd => _bookPrefs.stopAtChapterEnd ?? false;

  ReadingMode? get _explicitBookReadingMode => switch (_bookPrefs.readingMode) {
    'paged' => ReadingMode.paged,
    'webtoon' => ReadingMode.webtoon,
    _ => null,
  };

  ReadingDirection? get _explicitBookPagedDirection =>
      switch (_bookPrefs.pagedDirection) {
        'ltr' => ReadingDirection.ltr,
        'rtl' => ReadingDirection.rtl,
        _ => null,
      };

  ReadingMode _resolvePreferredMode({ReadingAnchor? anchor}) {
    if (_explicitBookReadingMode case final explicit?) return explicit;
    if (anchor != null) return anchor.readingMode;
    if (_bookPrefs.detectedMode == 'paged' ||
        _bookPrefs.detectedMode == 'webtoon') {
      return ReadingMode.fromWire(_bookPrefs.detectedMode);
    }
    return widget.detail.defaultMode;
  }

  ReadingDirection _resolvePreferredPagedDirection({ReadingAnchor? anchor}) {
    if (_explicitBookPagedDirection case final explicitDir?) {
      return explicitDir;
    }
    if (_readRememberedPagedDirection() case final remembered?) {
      return remembered;
    }
    if (anchor != null &&
        (anchor.direction == ReadingDirection.ltr ||
            anchor.direction == ReadingDirection.rtl)) {
      return anchor.direction;
    }
    if (widget.detail.anchor case final detailAnchor?
        when detailAnchor.direction == ReadingDirection.ltr ||
            detailAnchor.direction == ReadingDirection.rtl) {
      return detailAnchor.direction;
    }
    return ReadingDirection.rtl;
  }

  ReadingDirection? _readRememberedPagedDirection() =>
      _bookPagedDirections[widget.api]?[_bookPreferenceKey];

  void _rememberPagedDirection(ReadingDirection dir) {
    if (dir != ReadingDirection.ltr && dir != ReadingDirection.rtl) return;
    final map = _bookPagedDirections[widget.api] ??=
        <String, ReadingDirection>{};
    map[_bookPreferenceKey] = dir;
  }

  Future<void> _loadInitialBookPrefs() async {
    final readerPro = widget.api.readerPro;
    if (readerPro == null) return;
    try {
      final loaded = await readerPro.getBookPrefs(
        widget.detail.sourceId,
        widget.detail.bookId,
      );
      if (!mounted || _closing || loaded == null) return;
      if (_bookPrefsMutatedInSession) return;
      _bookPrefs = loaded.bookKey.isEmpty
          ? loaded.copyWith(bookKey: _bookPreferenceKey)
          : loaded;
      _writeMemoryBookPrefs(_bookPrefs);
      if (_explicitBookPagedDirection case final dir?) {
        _direction = dir;
        _rememberPagedDirection(dir);
      }
      if (_explicitBookReadingMode case final mode?) {
        _mode = mode;
      } else if (!_hasInitialHistoryProgress &&
          (loaded.detectedMode == 'paged' ||
              loaded.detectedMode == 'webtoon')) {
        _mode = ReadingMode.fromWire(loaded.detectedMode);
      }
    } catch (_) {
      // 单书偏好读取异常时优雅降级使用现有内存与默认配置。
    }
  }

  void _commitBookPrefs(BookReaderPrefs next) {
    _bookPrefsMutatedInSession = true;
    final normalized = next.bookKey.isEmpty
        ? next.copyWith(bookKey: _bookPreferenceKey)
        : next;
    _writeMemoryBookPrefs(normalized);
    setState(() {
      _bookPrefs = normalized;
      if (normalized.readingMode.isNotEmpty) {
        _suggestedLayoutMode = null;
      }
    });
    final readerPro = widget.api.readerPro;
    if (readerPro != null) {
      unawaited(
        readerPro
            .saveBookPrefs(
              widget.detail.sourceId,
              widget.detail.bookId,
              normalized,
            )
            .then((saved) {
              if (!mounted || _closing || saved == null) return;
              _writeMemoryBookPrefs(saved);
            })
            .catchError((Object _) {}),
      );
    }
  }

  void _persistDetectedModeOnly(ReadingMode detected) {
    if (_activity.incognito || _bookPrefs.detectedMode == detected.wire) return;
    final next = _bookPrefs.copyWith(
      bookKey: _bookPreferenceKey,
      detectedMode: detected.wire,
    );
    _bookPrefs = next;
    _writeMemoryBookPrefs(next);
    final readerPro = widget.api.readerPro;
    if (readerPro != null) {
      unawaited(
        readerPro
            .saveBookPrefs(widget.detail.sourceId, widget.detail.bookId, next)
            .catchError((Object _) => null),
      );
    }
  }

  void _resetBookPrefsToDefault() {
    _bookPrefsMutatedInSession = true;
    final cleared = BookReaderPrefs(
      bookKey: _bookPreferenceKey,
      customCoverUrl: _bookPrefs.customCoverUrl,
    );
    _bookPagedDirections[widget.api]?.remove(_bookPreferenceKey);
    _writeMemoryBookPrefs(cleared);
    _confirmedChapterEndKeys.clear();

    final readerPro = widget.api.readerPro;
    if (readerPro != null) {
      unawaited(
        readerPro
            .saveBookPrefs(
              widget.detail.sourceId,
              widget.detail.bookId,
              cleared,
              reset: true,
            )
            .catchError((Object _) => null),
      );
    }

    final defaultMode = widget.detail.defaultMode;
    const defaultDir = ReadingDirection.rtl;
    final modeChanged = _mode != defaultMode;
    _previewIndex = null;
    _previewTarget = null;
    _scrubCancelToken++;
    if (modeChanged) {
      _syncAnchorBeforeModeSwitch(defaultMode);
    }
    setState(() {
      _bookPrefs = cleared;
      _mode = defaultMode;
      _direction = defaultDir;
      _pageZoomed = false;
    });
    _persistAnchorNow(modeOverride: defaultMode);
    if (defaultMode == ReadingMode.webtoon) {
      if (_useReaderSession) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && !_closing) {
            _syncSessionStripViewport(fromScroll: false);
          }
        });
      } else {
        _restoreStripAfterLayout();
      }
    } else if (_useReaderSession) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && !_closing) _syncPagedSessionWindow();
      });
    }
    _showReaderNotice('已恢复默认阅读设置');
  }

  bool _anchorMatchesChapter(ReadingAnchor anchor, ChapterSummary chapter) {
    if (anchor.resolveChapter(widget.detail) == chapter) return true;
    if (widget.resumeOnServer != false &&
        widget.returnOriginAnchor == null &&
        _pendingReturnOrigin == null) {
      return false;
    }
    if (anchor.bookKey.isNotEmpty &&
        widget.detail.bookKey.isNotEmpty &&
        anchor.bookKey != widget.detail.bookKey) {
      return false;
    }
    if (anchor.chapterKey.isNotEmpty && chapter.chapterKey.isNotEmpty) {
      return anchor.chapterKey == chapter.chapterKey &&
          (anchor.editionKey.isEmpty ||
              chapter.editionKey.isEmpty ||
              anchor.editionKey == chapter.editionKey);
    }
    return anchor.chapterId.isNotEmpty && anchor.chapterId == chapter.id;
  }

  bool _anchorMatchesManifest(ReadingAnchor anchor, ChapterManifest manifest) {
    if (anchor.bookKey.isNotEmpty &&
        manifest.bookKey.isNotEmpty &&
        anchor.bookKey != manifest.bookKey) {
      return false;
    }
    if (anchor.chapterKey.isNotEmpty && manifest.chapterKey.isNotEmpty) {
      return anchor.chapterKey == manifest.chapterKey &&
          (anchor.editionKey.isEmpty ||
              manifest.editionKey.isEmpty ||
              anchor.editionKey == manifest.editionKey);
    }
    return anchor.chapterId.isNotEmpty &&
        anchor.chapterId == manifest.chapterId;
  }

  int _resolveAnchorPageIndex(ChapterManifest manifest, ReadingAnchor anchor) {
    if (manifest.pages.isEmpty) return 0;
    if (anchor.imageId.isNotEmpty) {
      final byId = manifest.pages.indexWhere(
        (p) => p.imageId == anchor.imageId,
      );
      if (byId >= 0) return byId;
    }
    return anchor.imageIndex.clamp(0, manifest.pages.length - 1);
  }

  int _findChapterIndexForAnchor(ReadingAnchor anchor) {
    final resolved = anchor.resolveChapter(widget.detail);
    if (resolved != null) {
      final idx = widget.detail.chapters.indexOf(resolved);
      if (idx >= 0) return idx;
    }
    if (anchor.chapterKey.isNotEmpty) {
      final byKey = widget.detail.chapters.indexWhere(
        (c) =>
            (!c.missing || c.downloaded) &&
            c.chapterKey == anchor.chapterKey &&
            (anchor.editionKey.isEmpty ||
                c.editionKey.isEmpty ||
                c.editionKey == anchor.editionKey),
      );
      if (byKey >= 0) return byKey;
    }
    if (anchor.chapterId.isNotEmpty) {
      return widget.detail.chapters.indexWhere(
        (c) => (!c.missing || c.downloaded) && c.id == anchor.chapterId,
      );
    }
    return -1;
  }

  @override
  void initState() {
    super.initState();
    _activity = ReadingActivity(widget.api, widget.detail);
    _lastObscured = _obscured;
    _privacy?.addListener(_onProtectionChanged);
    _activityTimer = Timer.periodic(
      const Duration(seconds: 1),
      (_) => _syncActivity(),
    );
    WidgetsBinding.instance.addObserver(this);
    _pendingReturnOrigin = widget.returnOriginAnchor;
    _appLifecycleState =
        WidgetsBinding.instance.lifecycleState ?? AppLifecycleState.resumed;
    if (widget.api.library != null &&
        !widget.detail.marksUnavailable &&
        widget.detail.catalogRevision.trim().isNotEmpty) {
      _evidence = _ReadEvidence(widget.detail, _observeReading);
    }
    _chapterIdx = widget.detail.chapters.indexWhere(
      (c) =>
          (!c.missing || c.downloaded) &&
          c.id == widget.initialChapter.id &&
          c.chapterKey == widget.initialChapter.chapterKey &&
          c.editionKey == widget.initialChapter.editionKey,
    );
    final anchor = widget.initialAnchor;
    final matchInitial =
        _chapterIdx >= 0 &&
        anchor != null &&
        _anchorMatchesChapter(anchor, _currentChapter);
    final preference = anchor ?? widget.detail.anchor;
    _hasInitialHistoryProgress =
        preference != null || widget.resume || _pendingReturnOrigin != null;

    final initialPrefs =
        _readMemoryBookPrefs() ??
        widget.detail.readerPrefs ??
        BookReaderPrefs(bookKey: _bookPreferenceKey);
    _bookPrefs = initialPrefs.bookKey.isEmpty
        ? initialPrefs.copyWith(bookKey: _bookPreferenceKey)
        : initialPrefs;
    if (widget.detail.readerPrefs != null) {
      _writeMemoryBookPrefs(_bookPrefs);
    }

    _mode = _resolvePreferredMode(anchor: preference);
    _direction = _resolvePreferredPagedDirection(anchor: preference);
    if (_explicitBookPagedDirection != null ||
        (preference != null &&
            (preference.direction == ReadingDirection.ltr ||
                preference.direction == ReadingDirection.rtl))) {
      _rememberPagedDirection(_direction);
    }

    if (matchInitial && !_useReaderSession) {
      _currentImageIndex = anchor.imageIndex;
      _currentRelativeOffset = anchor.relativeOffset;
    }

    _stripScroll.addListener(_onStripScroll);
    _stripController.addListener(_onStripSessionScroll);
    _writer = widget.settingsWriter;
    if (_writer != null) {
      _settings = _writer!.value;
      _writer!.addListener(_syncReaderSettings);
      _applyOrientation(_settings.orientationLock);
    } else {
      unawaited(_loadReaderSettings());
    }
    _syncNativePlatformStates();
    if (widget.api.readerPro != null) {
      _initialBookPrefsFuture = _loadInitialBookPrefs();
    }
    if (_chapterIdx < 0) {
      _loadingManifest = false;
      if (_useReaderSession) {
        _openBlockStatus = 'unavailable';
      } else {
        _manifestError = '原章节不可用，请返回目录重新选章';
      }
    } else if (_useReaderSession) {
      unawaited(_openReaderSession());
    } else {
      unawaited(_loadChapter(_chapterIdx, restoreAnchor: matchInitial));
    }
  }

  Future<void> _loadReaderSettings() async {
    try {
      final loaded = await widget.api.getSettings();
      if (!mounted) return;
      _writer = SettingsWriter(
        widget.api,
        loaded,
        (error, _) => _showReaderNotice(error),
      )..addListener(_syncReaderSettings);
      _syncReaderSettings();
    } catch (_) {
      if (mounted) _showReaderNotice('未能载入阅读设置');
    }
  }

  void _syncReaderSettings() {
    final previous = _settings.orientationLock;
    final prevAutoDetect = _settings.autoDetectLayout;
    setState(() => _settings = _writer!.value);
    if (previous != _settings.orientationLock) {
      _applyOrientation(_settings.orientationLock);
    }
    if (!prevAutoDetect && _settings.autoDetectLayout) {
      _evaluateSmartLayoutSuggestion();
    } else if (!_settings.autoDetectLayout && _suggestedLayoutMode != null) {
      setState(() => _suggestedLayoutMode = null);
    }
    _syncNativePlatformStates();
  }

  void _syncNativePlatformStates() {
    final wantKeepOn =
        !_closing &&
        !_obscured &&
        _appLifecycleState == AppLifecycleState.resumed &&
        (_settings.keepScreenOn || _autoScrolling);
    if (_lastKeepScreenOn != wantKeepOn) {
      _lastKeepScreenOn = wantKeepOn;
      unawaited(NativeCoreBridge.setKeepScreenOn(wantKeepOn));
    }

    final wantVolume =
        !_closing &&
        _settings.volumeKeyPaging &&
        _appLifecycleState == AppLifecycleState.resumed &&
        !_hasInterceptableOverlay;
    if (_lastVolumeIntercept != wantVolume) {
      _lastVolumeIntercept = wantVolume;
      unawaited(
        NativeCoreBridge.setVolumeKeyIntercept(
          enabled: wantVolume,
          onStep: wantVolume ? _handleVolumeStep : null,
        ),
      );
    }
  }

  void _handleVolumeStep(int step) {
    if (!mounted ||
        _closing ||
        _loadingManifest ||
        _manifestError != null ||
        _openBlockStatus.isNotEmpty ||
        _hasInterceptableOverlay) {
      return;
    }
    _markUserScrolledOrPaged();
    final dir = step < 0 ? -1 : 1;
    if (_mode == ReadingMode.paged) {
      _pagedAutoReadElapsedMs = 0;
      _stepPaged(dir);
      return;
    }
    final stripScroll = _activeStripScroll;
    if (!stripScroll.hasClients || !stripScroll.position.hasContentDimensions) {
      return;
    }
    final delta = dir * (_lastViewportHeight * 0.72);
    final target = (stripScroll.offset + delta).clamp(
      0.0,
      stripScroll.position.maxScrollExtent,
    );
    final dur = JoveMotion.duration(context, JoveMotion.tapScroll);
    if (dur == Duration.zero) {
      stripScroll.jumpTo(target);
    } else {
      unawaited(
        stripScroll.animateTo(target, duration: dur, curve: JoveMotion.ease),
      );
    }
  }

  void _markUserScrolledOrPaged() {
    if (_userHasScrolledOrPaged && _suggestedLayoutMode == null) return;
    _userHasScrolledOrPaged = true;
    if (_suggestedLayoutMode != null && mounted && !_closing) {
      setState(() => _suggestedLayoutMode = null);
    }
  }

  void _evaluateSmartLayoutSuggestion() {
    if (_closing ||
        _activity.incognito ||
        !_settings.autoDetectLayout ||
        _layoutSuggestionDismissed ||
        _userHasScrolledOrPaged ||
        _hasInitialHistoryProgress ||
        _explicitBookReadingMode != null) {
      return;
    }
    final activeManifest = _useReaderSession && _mode == ReadingMode.webtoon
        ? (_activeStripChapter ?? _manifest)
        : _manifest;
    final pages = activeManifest?.pages;
    if (pages == null || pages.length < 4) return;

    // 跳过首图（index 0 常为封面），采样后续已知真实高宽比的图片。
    final ratios = <double>[];
    for (var i = 1; i < pages.length && ratios.length < 10; i++) {
      final r = _aspectOf(pages[i]);
      if (r != null && r.isFinite && r > 0) {
        ratios.add(r);
      }
    }
    if (ratios.length < 3) return;

    final sorted = List<double>.of(ratios)..sort();
    final mid = sorted.length ~/ 2;
    final median = sorted.length.isOdd
        ? sorted[mid]
        : (sorted[mid - 1] + sorted[mid]) * 0.5;
    final mean = ratios.reduce((a, b) => a + b) / ratios.length;

    ReadingMode? suggested;
    if (_mode == ReadingMode.paged && (median >= 2.1 || mean >= 2.1)) {
      suggested = ReadingMode.webtoon;
    } else if (_mode == ReadingMode.webtoon &&
        pages.length >= 4 &&
        ratios.every((r) => r <= 1.65)) {
      suggested = ReadingMode.paged;
    }

    if (suggested == null || suggested == _suggestedLayoutMode) return;
    _persistDetectedModeOnly(suggested);
    if (mounted && !_closing) {
      setState(() => _suggestedLayoutMode = suggested);
    } else {
      _suggestedLayoutMode = suggested;
    }
  }

  void _acceptLayoutSuggestion() {
    final targetMode = _suggestedLayoutMode;
    if (targetMode == null) return;
    setState(() {
      _suggestedLayoutMode = null;
      _layoutSuggestionDismissed = true;
    });
    if (targetMode != _mode) {
      _selectModeAndDirection(
        targetMode,
        targetMode == ReadingMode.paged
            ? _direction
            : ReadingDirection.vertical,
      );
    } else {
      _commitBookPrefs(_bookPrefs.copyWith(readingMode: targetMode.wire));
    }
  }

  void _updateReaderSettings(AppSettings next) {
    final writer = _writer;
    if (writer == null) {
      _showReaderNotice('阅读设置尚未载入，请稍后重试');
      return;
    }
    // 拖动时 _settings 仅为预览；相对上次已提交意图计算补丁。
    final changes = writer.value.changesTo(next);
    if (changes.isEmpty) {
      _syncReaderSettings();
    } else {
      unawaited(writer.save(changes));
    }
  }

  void _applyOrientation(String lock) {
    final orientations = switch (lock) {
      'portrait' => const <DeviceOrientation>[
        DeviceOrientation.portraitUp,
        DeviceOrientation.portraitDown,
      ],
      'landscape' => const <DeviceOrientation>[
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ],
      _ => const <DeviceOrientation>[],
    };
    unawaited(SystemChrome.setPreferredOrientations(orientations));
  }

  void _cycleOrientation() {
    final next = switch (_settings.orientationLock) {
      'auto' => 'portrait',
      'portrait' => 'landscape',
      _ => 'auto',
    };
    _updateReaderSettings(_settings.copyWith(orientationLock: next));
    _showReaderNotice(switch (next) {
      'portrait' => '已锁定竖屏',
      'landscape' => '已锁定横屏',
      _ => '已恢复自动旋转',
    });
  }

  bool get _hasOfflineBoundaryAtEnd {
    if (_offlineBoundaryStatuses.contains(_openBlockStatus)) return true;
    if (!_useReaderSession) return false;
    final chapters = _stripWindow?.chapters;
    if (chapters == null || chapters.isEmpty) return false;
    final bottomEdge = _edgeStates[(chapters.last.chapterKey, 1)];
    if (bottomEdge == null ||
        !_offlineBoundaryStatuses.contains(bottomEdge.status)) {
      return false;
    }
    if (_mode == ReadingMode.webtoon) {
      if (!_stripController.hasClients) return false;
      final pos = _stripController.position;
      if (!pos.hasContentDimensions) return false;
      return _stripController.offset >= pos.maxScrollExtent - 0.5;
    }
    return _manifest?.chapterKey == chapters.last.chapterKey && _atPagedEnd;
  }

  bool get _atPagedEnd =>
      _pagedController.currentSlot?.isChapterEnd ??
      _currentImageIndex >= (_manifest?.pages.length ?? 1) - 1;

  bool get _isBottomNeighborLoading {
    if (!_useReaderSession) return false;
    final chapters = _stripWindow?.chapters;
    if (chapters == null || chapters.isEmpty) return false;
    final bottomEdge = _edgeStates[(chapters.last.chapterKey, 1)];
    return bottomEdge != null && bottomEdge.loading;
  }

  void _syncActivity() {
    if (!mounted || _closing) return;
    final blocked =
        _activity.incognito ||
        _pendingReturnOrigin != null ||
        ModalRoute.isCurrentOf(context) == false;
    if (blocked) {
      _activity.update(false);
      return;
    }
    final state = _evaluateAutoReadBlockState(forActivity: true);
    _activity.update(!state.hardBlocked && state.failedTokens.isEmpty);
  }

  ({bool hardBlocked, Set<String> failedTokens}) _evaluateAutoReadBlockState({
    bool forActivity = false,
  }) {
    if (_closing ||
        _loadingManifest ||
        _manifestError != null ||
        _openBlockStatus.isNotEmpty) {
      return (hardBlocked: true, failedTokens: const <String>{});
    }
    if (_appLifecycleState != AppLifecycleState.resumed ||
        _hasInterceptableOverlay) {
      return (hardBlocked: true, failedTokens: const <String>{});
    }
    if (!forActivity &&
        (_activePointers.isNotEmpty ||
            (_evidence?.hasActivePointers ?? false))) {
      return (hardBlocked: true, failedTokens: const <String>{});
    }
    if (!forActivity &&
        _mode == ReadingMode.paged &&
        (_pageZoomed ||
            _pagedController.isZoomed ||
            _pagedController.isMultiTouchLocked)) {
      return (hardBlocked: true, failedTokens: const <String>{});
    }
    if (_hasOfflineBoundaryAtEnd) {
      return (hardBlocked: true, failedTokens: const <String>{});
    }

    bool isWholeChapterFailed(ChapterManifest ch) =>
        ch.pages.isNotEmpty &&
        ch.pages.every((p) => _failedTokens.contains(p.imageToken));

    if (_mode == ReadingMode.webtoon) {
      if (_useReaderSession) {
        final layout = _stripController.layout;
        if (layout == null ||
            !_stripController.hasClients ||
            !_stripController.position.hasContentDimensions) {
          return (hardBlocked: true, failedTokens: const <String>{});
        }
        final visibleSpans = layout.visible(_stripController.offset).toList();
        if (visibleSpans.isEmpty) {
          return (hardBlocked: true, failedTokens: const <String>{});
        }
        final blockingFailed = <String>{};
        for (final span in visibleSpans) {
          final token = span.page.imageToken;
          if (_failedTokens.contains(token)) {
            if (isWholeChapterFailed(span.chapter)) {
              return (hardBlocked: true, failedTokens: const <String>{});
            }
            if (forActivity || !_skippedFailedTokens.contains(token)) {
              blockingFailed.add(token);
            }
            continue;
          }
          if (!_paintedTokens.contains(token) ||
              !_paintedPages.contains(span.id)) {
            return (hardBlocked: true, failedTokens: const <String>{});
          }
        }
        return (hardBlocked: false, failedTokens: blockingFailed);
      }

      final manifest = _manifest;
      if (manifest == null ||
          manifest.pages.isEmpty ||
          !_stripScroll.hasClients ||
          !_stripScroll.position.hasContentDimensions ||
          _stripEdges.length != manifest.pages.length + 1) {
        return (hardBlocked: true, failedTokens: const <String>{});
      }
      final offset = _stripScroll.offset;
      final end = offset + _lastViewportHeight;
      var hasVisible = false;
      final blockingFailed = <String>{};
      for (var i = 0; i < manifest.pages.length; i++) {
        final top = _stripEdges[i];
        final bottom = _stripEdges[i + 1] - _stripGap;
        if (bottom <= offset) continue;
        if (top >= end) break;
        hasVisible = true;
        final token = manifest.pages[i].imageToken;
        if (_failedTokens.contains(token)) {
          if (isWholeChapterFailed(manifest)) {
            return (hardBlocked: true, failedTokens: const <String>{});
          }
          if (forActivity || !_skippedFailedTokens.contains(token)) {
            blockingFailed.add(token);
          }
          continue;
        }
        if (!_paintedTokens.contains(token)) {
          return (hardBlocked: true, failedTokens: const <String>{});
        }
      }
      if (!hasVisible) {
        return (hardBlocked: true, failedTokens: const <String>{});
      }
      return (hardBlocked: false, failedTokens: blockingFailed);
    }

    final manifest = _manifest;
    if (manifest == null || manifest.pages.isEmpty) {
      return (hardBlocked: true, failedTokens: const <String>{});
    }
    if (!_pagedController.isSettled) {
      return (hardBlocked: true, failedTokens: const <String>{});
    }
    final slot = _pagedController.currentSlot;
    if (slot == null) {
      return (hardBlocked: true, failedTokens: const <String>{});
    }
    final blockingFailed = <String>{};
    for (final image in slot.images) {
      final token = image.page.imageToken;
      if (_failedTokens.contains(token)) {
        if (isWholeChapterFailed(image.chapter)) {
          return (hardBlocked: true, failedTokens: const <String>{});
        }
        if (forActivity || !_skippedFailedTokens.contains(token)) {
          blockingFailed.add(token);
        }
      } else if (!_paintedTokens.contains(token)) {
        return (hardBlocked: true, failedTokens: const <String>{});
      }
    }
    return (hardBlocked: false, failedTokens: blockingFailed);
  }

  bool _shouldBlockAutoReadAndTickSkip(int tickMs) {
    final state = _evaluateAutoReadBlockState();
    if (state.hardBlocked) {
      _badImageWaitMs = 0;
      _badImageWaitSignature = '';
      return true;
    }
    if (state.failedTokens.isEmpty) {
      _badImageWaitMs = 0;
      _badImageWaitSignature = '';
      return false;
    }
    final skipSec = _settings.autoReadSkipBadSec;
    if (skipSec <= 0) {
      _badImageWaitMs = 0;
      _badImageWaitSignature = '';
      return true;
    }
    final sigList = state.failedTokens.toList()..sort();
    final sig = sigList.join('|');
    if (sig != _badImageWaitSignature) {
      _badImageWaitSignature = sig;
      _badImageWaitMs = 0;
    }
    _badImageWaitMs += tickMs;
    if (_badImageWaitMs >= skipSec * 1000) {
      _skippedFailedTokens.addAll(state.failedTokens);
      _badImageWaitMs = 0;
      _badImageWaitSignature = '';
      _showReaderNotice('已自动跳过加载失败图片');
      return false;
    }
    return true;
  }

  void _toggleAutoScroll() {
    if (_autoScrolling) {
      _autoScrollTimer?.cancel();
      _autoScrollTimer = null;
      _pagedAutoReadElapsedMs = 0;
      _badImageWaitMs = 0;
      _badImageWaitSignature = '';
      _skippedFailedTokens.clear();
      setState(() => _autoScrolling = false);
      _syncNativePlatformStates();
      return;
    }
    _markUserScrolledOrPaged();
    _pagedAutoReadElapsedMs = 0;
    _badImageWaitMs = 0;
    _badImageWaitSignature = '';
    _skippedFailedTokens.clear();
    setState(() => _autoScrolling = true);
    _syncNativePlatformStates();
    _startAutoScrollTimer();
  }

  void _startAutoScrollTimer() {
    _autoScrollTimer?.cancel();
    _pagedAutoReadElapsedMs = 0;
    _badImageWaitMs = 0;
    _badImageWaitSignature = '';
    if (!_autoScrolling) return;
    if (_mode == ReadingMode.webtoon) {
      final stepPx = switch (_autoScrollSpeed) {
        1 => 1.6,
        3 => 4.8,
        _ => 3.0,
      };
      _autoScrollTimer = Timer.periodic(const Duration(milliseconds: 24), (_) {
        final scroll = _activeStripScroll;
        if (!mounted ||
            !_autoScrolling ||
            !scroll.hasClients ||
            _mode != ReadingMode.webtoon) {
          return;
        }
        if (_shouldBlockAutoReadAndTickSkip(24)) return;
        final maxExtent = scroll.position.maxScrollExtent;
        final next = scroll.offset + stepPx;
        if (next >= maxExtent) {
          if (scroll.offset < maxExtent) scroll.jumpTo(maxExtent);
          if (_effectiveStopAtChapterEnd) {
            _toggleAutoScroll();
            _showReaderNotice('已到本话末尾，自动阅读已暂停');
          } else if (!_isBottomNeighborLoading && !_hasOfflineBoundaryAtEnd) {
            _toggleAutoScroll();
          }
        } else {
          scroll.jumpTo(next);
        }
      });
    } else {
      final targetMs = switch (_autoScrollSpeed) {
        1 => 6000,
        3 => 2000,
        _ => 4000,
      };
      _autoScrollTimer = Timer.periodic(const Duration(milliseconds: 100), (_) {
        if (!mounted || !_autoScrolling || _mode != ReadingMode.paged) return;
        final wasWaitingBad = _badImageWaitMs > 0;
        if (_shouldBlockAutoReadAndTickSkip(100)) return;
        if (wasWaitingBad && _badImageWaitMs == 0) {
          // 刚到达坏图超时跳过阈值：立即翻过当前失败页。
          _pagedAutoReadElapsedMs = 0;
          _stepPaged(1);
          return;
        }
        _pagedAutoReadElapsedMs += 100;
        if (_pagedAutoReadElapsedMs >= targetMs) {
          _pagedAutoReadElapsedMs = 0;
          final pages = _manifest?.pages;
          if (_effectiveStopAtChapterEnd && pages != null && _atPagedEnd) {
            _toggleAutoScroll();
            _showReaderNotice('已到本话末尾，自动阅读已暂停');
            return;
          }
          _stepPaged(1);
        }
      });
    }
  }

  void _showReaderNotice(String text) {
    if (_closing) return;
    _noticeTimer?.cancel();
    setState(() => _readerNotice = text);
    _noticeTimer = Timer(const Duration(seconds: 2), () {
      if (mounted && _readerNotice == text) {
        setState(() => _readerNotice = null);
      }
    });
  }

  void _showChapterFloatingPill(String title) {
    if (_closing || title.trim().isEmpty) return;
    _chapterPillTimer?.cancel();
    _chapterFloatingTitle = title;
    _chapterPillTimer = Timer(const Duration(milliseconds: 1400), () {
      if (mounted && _chapterFloatingTitle == title) {
        setState(() => _chapterFloatingTitle = null);
      }
    });
  }

  Future<void> _downloadCurrentChapter() async {
    if (_downloadingChapter || _chapterIdx < 0) return;
    setState(() => _downloadingChapter = true);
    try {
      final notify = widget.onDownloadsChanged;
      final detail = widget.detail;
      final selected = _currentChapter;
      final library = widget.api.library;
      if (library == null) {
        await widget.api.enqueueDownload(detail: detail, chapters: [selected]);
      } else {
        // 本次会话的自动读标也会推进状态修订。只刷新本机状态，绝不改投新目录或同名章。
        final latest = await library.cachedDetail(
          detail.sourceId,
          detail.bookId,
        );
        if (latest == null ||
            latest.bookKey != detail.bookKey ||
            latest.marksUnavailable ||
            latest.catalogRevision.isEmpty ||
            latest.catalogRevision != detail.catalogRevision) {
          throw const LibraryConflict();
        }
        final target = latest.chapters
            .where(
              (ch) =>
                  !ch.missing &&
                  ch.id == selected.id &&
                  ch.chapterKey == selected.chapterKey &&
                  ch.editionKey == selected.editionKey,
            )
            .singleOrNull;
        if (target == null || target.downloaded) throw const LibraryConflict();
        await library.mark(latest, [target], 'download');
      }
      notify?.call();
      if (mounted) _showReaderNotice('已加入本话离线缓存队列');
    } on LibraryConflict {
      if (mounted) _showReaderNotice('章节状态已变化，请返回目录确认');
    } catch (_) {
      if (mounted) _showReaderNotice('加入下载队列失败');
    } finally {
      if (mounted) setState(() => _downloadingChapter = false);
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _privacy?.removeListener(_onProtectionChanged);
    _activityTimer.cancel();
    _activity.dispose();
    _evidence?.resetFrames();
    _writer?.removeListener(_syncReaderSettings);
    if (widget.settingsWriter == null) _writer?.dispose();
    _autoScrollTimer?.cancel();
    _noticeTimer?.cancel();
    _chapterPillTimer?.cancel();
    _saveDebounce?.cancel();
    _cancelLongPressTimer();
    _lastKeepScreenOn = false;
    _lastVolumeIntercept = false;
    unawaited(NativeCoreBridge.setKeepScreenOn(false));
    unawaited(NativeCoreBridge.setVolumeKeyIntercept(enabled: false));
    if (!_closing) {
      unawaited(_shutdownSession());
    }
    _cancelAllForegroundImages();
    if (_settings.orientationLock != 'auto') {
      unawaited(
        SystemChrome.setPreferredOrientations(const <DeviceOrientation>[]),
      );
    }
    _stripScroll.removeListener(_onStripScroll);
    _stripScroll.dispose();
    _stripController.removeListener(_onStripSessionScroll);
    _stripController.dispose();
    _activePointers.clear();
    _canvasPointers.clear();
    _observedScrollingNotifier?.removeListener(_onObservedScrollingChanged);
    _observedScrollingNotifier = null;
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _appLifecycleState = state;
    _syncActivity();
    _syncNativePlatformStates();
    if (state == AppLifecycleState.resumed) {
      _evidence?.schedule();
      _scheduleCurrentBottomCheck();
    }
    if (state != AppLifecycleState.resumed) {
      _activePointers.clear();
      _canvasPointers.clear();
      _cancelLongPressTimer();
    }
    if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.paused) {
      _evidence?.cancelIdle();
      if (_previewIndex != null || _previewTarget != null) {
        _previewIndex = null;
        _previewTarget = null;
        _scrubCancelToken++;
      }
      _persistAnchorNow();
    }
  }

  // ===========================================================================
  // B3/M3 readerWindow 会话生命周期（打开、连续窗口、离线确认、旧记录核实与关闭）
  // ===========================================================================

  Future<void> _openReaderSession({bool allowOnlineOverride = false}) async {
    final reader = widget.api.reader;
    if (reader == null || _chapterIdx < 0) return;
    final ticket = ++_sessionOpenTicket;
    final ch = _currentChapter;
    _cancelAllPrefetch();
    _cancelAllForegroundImages();
    _evidence?.resetFrames();
    _paintedTokens.clear();
    _paintedPages.clear();
    _bottomReachedPages.clear();
    _tokenToPageId.clear();
    _measuredRatios.clear();
    setState(() {
      _loadingManifest = true;
      _manifestError = null;
      _openBlockStatus = '';
      _pendingExplicitOnlineTarget = null;
      _previewIndex = null;
      _previewTarget = null;
      _scrubCancelToken++;
      _pageZoomed = false;
    });

    try {
      if (_initialBookPrefsFuture != null) {
        await _initialBookPrefsFuture;
        _initialBookPrefsFuture = null;
      }
      final result = await reader.open(
        widget.detail,
        ch,
        resume: _effectiveResume,
        localOnly: allowOnlineOverride ? false : _effectiveLocalOnly,
      );
      if (!mounted || _closing || ticket != _sessionOpenTicket) return;

      if (result.status != 'ok') {
        setState(() {
          _readerId = '';
          _openBlockStatus = result.status;
          _anchorStatus = result.anchorStatus;
          _loadingManifest = false;
        });
        return;
      }

      final manifest = result.manifest!;
      _readerId = result.readerId;
      _anchorStatus = result.anchorStatus;
      if (result.anchorStatus != 'none') {
        _hasInitialHistoryProgress = true;
      }
      _initialSessionManifest = manifest;
      _stripWindow = StripWindow(manifest);
      _activeStripChapter = manifest;
      _chapterNeighbors
        ..clear()
        ..[manifest.chapterKey] = (
          prev: result.previousKey,
          next: result.nextKey,
        );
      _edgeStates.clear();
      _windowSeq = 0;
      _commitSeq = 0;
      _lastCommittedAnchor = null;

      final hint = widget.initialAnchor;
      final explicitTargetMatch =
          !_effectiveResume &&
          hint != null &&
          manifest.pages.isNotEmpty &&
          (widget.resumeOnServer == false || _pendingReturnOrigin != null) &&
          _anchorMatchesManifest(hint, manifest);

      switch (result.anchorStatus) {
        case 'exact':
          final exact = result.anchor!;
          _unverifiedAnchor = null;
          _mode = _explicitBookReadingMode ?? exact.readingMode;
          if (_explicitBookPagedDirection case final explicitDir?) {
            _direction = explicitDir;
            _rememberPagedDirection(_direction);
          } else if (exact.readingMode == ReadingMode.paged) {
            if (exact.direction == ReadingDirection.ltr ||
                exact.direction == ReadingDirection.rtl) {
              _direction = exact.direction;
            } else {
              _direction =
                  _readRememberedPagedDirection() ?? ReadingDirection.rtl;
            }
            _rememberPagedDirection(_direction);
          } else {
            _direction = _readRememberedPagedDirection() ?? _direction;
          }
          _currentImageIndex = exact.imageIndex.clamp(
            0,
            manifest.pages.length - 1,
          );
          _currentRelativeOffset = exact.relativeOffset;
        case 'confirm':
          _unverifiedAnchor = result.anchor;
          if (explicitTargetMatch) {
            final targetHint = hint;
            _mode = _explicitBookReadingMode ?? targetHint.readingMode;
            if (_explicitBookPagedDirection case final explicitDir?) {
              _direction = explicitDir;
              _rememberPagedDirection(_direction);
            } else if (targetHint.readingMode == ReadingMode.paged) {
              _direction = targetHint.direction == ReadingDirection.ltr
                  ? ReadingDirection.ltr
                  : ReadingDirection.rtl;
              _rememberPagedDirection(_direction);
            } else {
              _direction = _readRememberedPagedDirection() ?? _direction;
            }
            _currentImageIndex = _resolveAnchorPageIndex(manifest, targetHint);
            _currentRelativeOffset = targetHint.relativeOffset.clamp(0.0, 1.0);
          } else {
            if (_explicitBookPagedDirection case final explicitDir?) {
              _direction = explicitDir;
              _rememberPagedDirection(_direction);
            } else if (result.anchor case final unverified?
                when (unverified.direction == ReadingDirection.ltr ||
                        unverified.direction == ReadingDirection.rtl) &&
                    _readRememberedPagedDirection() == null) {
              _direction = unverified.direction;
              _rememberPagedDirection(_direction);
            }
            // 旧记录未经核实前，初始安全停在本话顶部，绝不盲跳或跳末页。
            _currentImageIndex = 0;
            _currentRelativeOffset = 0.0;
          }
        case 'protected':
        case 'none':
        default:
          _unverifiedAnchor = null;
          _currentImageIndex = 0;
          _currentRelativeOffset = 0.0;
          final strictHintMatch =
              result.anchorStatus == 'none' &&
              !_effectiveResume &&
              hint != null &&
              hint.schemaVersion == 2 &&
              hint.manifestRevision == manifest.revision &&
              hint.imageIndex >= 0 &&
              hint.imageIndex < manifest.pages.length &&
              manifest.pages[hint.imageIndex].imageId == hint.imageId;
          if (strictHintMatch || explicitTargetMatch) {
            final targetHint = hint;
            _mode = _explicitBookReadingMode ?? targetHint.readingMode;
            if (_explicitBookPagedDirection case final explicitDir?) {
              _direction = explicitDir;
              _rememberPagedDirection(_direction);
            } else if (targetHint.readingMode == ReadingMode.paged) {
              _direction = targetHint.direction == ReadingDirection.ltr
                  ? ReadingDirection.ltr
                  : ReadingDirection.rtl;
              _rememberPagedDirection(_direction);
            } else {
              _direction = _readRememberedPagedDirection() ?? _direction;
            }
            _currentImageIndex = strictHintMatch
                ? targetHint.imageIndex
                : _resolveAnchorPageIndex(manifest, targetHint);
            _currentRelativeOffset = targetHint.relativeOffset.clamp(0.0, 1.0);
          }
      }

      final targetPage = manifest.pages[_currentImageIndex];
      _pendingStripTarget = (
        id: stripPageId(manifest, targetPage),
        relativeOffset: _currentRelativeOffset,
      );

      setState(() {
        _manifest = manifest;
        _openBlockStatus = '';
        _loadingManifest = false;
      });
      _evaluateSmartLayoutSuggestion();

      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || _closing || ticket != _sessionOpenTicket) return;
        if (_mode == ReadingMode.webtoon) {
          _syncSessionStripViewport(fromScroll: false);
        } else {
          if (_currentImageIndex > 0 || _currentRelativeOffset > 0.0) {
            _pagedController.jumpToPageId(
              pagedPageId(manifest, targetPage),
              relativeOffset: _currentRelativeOffset,
            );
          }
          _syncPagedSessionWindow();
        }
        if (_canWriteSessionProgress) _scheduleSave();
      });
    } catch (e) {
      if (!mounted || _closing || ticket != _sessionOpenTicket) return;
      setState(() {
        _readerId = '';
        if (e is LibraryConflict || e is FormatException) {
          _openBlockStatus = 'unavailable';
        } else {
          _manifestError = e.toString();
        }
        _loadingManifest = false;
      });
    }
  }

  void _onStripSessionScroll() {
    if (!_useReaderSession ||
        _closing ||
        _mode != ReadingMode.webtoon ||
        !_stripController.hasClients) {
      return;
    }
    if (_previewIndex != null || _previewTarget != null) {
      _previewIndex = null;
      _previewTarget = null;
      _scrubCancelToken++;
    }
    if (!_stripController.hasClients) return;
    final offset = _stripController.offset;
    if (offset > 12.0) {
      _markUserScrolledOrPaged();
    }
    if ((offset - _lastStripOffset).abs() > 0.5) {
      if (_canvasPointers.isEmpty &&
          _stripController.position.isScrollingNotifier.value) {
        _trackBallisticScrolling(_stripController.position.isScrollingNotifier);
      }
      _stripScrollDir = offset >= _lastStripOffset ? 1 : -1;
      _lastStripOffset = offset;
    }
    _syncSessionStripViewport(fromScroll: true);
  }

  void _syncSessionStripViewport({required bool fromScroll}) {
    if (!_useReaderSession || _closing || _mode != ReadingMode.webtoon) return;
    final window = _stripWindow;
    final layout = _stripController.layout;
    if (window == null || layout == null || !_stripController.hasClients) {
      return;
    }
    final offset = _stripController.offset;
    final visibleSpans = layout.visible(offset).toList();
    var needRebuild = false;

    if (visibleSpans.isNotEmpty) {
      final before = Set<ChapterManifest>.of(window.chapters);
      final trimmed = window.retainVisible(visibleSpans);
      if (trimmed) {
        final kept = Set<ChapterManifest>.of(window.chapters);
        for (final removed in before.difference(kept)) {
          _evictChapterResources(removed);
        }
        needRebuild = true;
      }
    }

    final currentSpan = _stripController.current;
    if (currentSpan != null) {
      final prevChapter = _activeStripChapter;
      final chapterChanged =
          prevChapter != null &&
          prevChapter.chapterKey != currentSpan.chapter.chapterKey;
      if (chapterChanged) {
        final isForwardNeighbor =
            _chapterNeighbors[prevChapter.chapterKey]?.next ==
            currentSpan.chapter.chapterKey;
        if (fromScroll && !_autoScrolling && isForwardNeighbor) {
          _reportChapterReadIfProven(prevChapter, layout, visibleSpans);
        }
        _activeStripChapter = currentSpan.chapter;
        _manifest = currentSpan.chapter;
        final idx = widget.detail.chapters.indexWhere(
          (c) =>
              c.chapterKey == currentSpan.chapter.chapterKey &&
              c.editionKey == currentSpan.chapter.editionKey,
        );
        if (idx >= 0) _chapterIdx = idx;
        _showChapterFloatingPill(currentSpan.chapter.chapterTitle);
        needRebuild = true;
      }
      if (_currentImageIndex != currentSpan.page.index) {
        _currentImageIndex = currentSpan.page.index;
        needRebuild = true;
      }
      if (_stripController.anchor case final a? when a.id == currentSpan.id) {
        _currentRelativeOffset = a.relativeOffset;
      }
    }

    final nearTop = offset <= _boundaryHintThreshold;
    final nearBottom =
        layout.maxScrollExtent <= 0 ||
        offset >= layout.maxScrollExtent - _boundaryHintThreshold;
    if (nearTop != _nearTopEdge || nearBottom != _nearBottomEdge) {
      _nearTopEdge = nearTop;
      _nearBottomEdge = nearBottom;
      needRebuild = true;
    }

    _syncStripPrefetch(layout, visibleSpans);
    if (_previewIndex == null && _previewTarget == null) {
      _checkStripEdges(layout, offset, visibleSpans);
    }

    if (needRebuild && mounted) {
      setState(() {});
    }
    if (fromScroll && _canWriteSessionProgress) {
      _scheduleSave();
    }
  }

  void _checkStripEdges(
    StripLayout layout,
    double offset,
    List<StripSpan> visibleSpans,
  ) {
    final window = _stripWindow;
    if (window == null || _readerId.isEmpty || _closing) return;
    final chapters = window.chapters;
    if (chapters.isEmpty) return;

    // 1. 检查末章底部边界（下一话 direction = 1）
    final lastCh = chapters.last;
    final nextKey = _chapterNeighbors[lastCh.chapterKey]?.next ?? '';
    final gateNextByStopPref =
        _effectiveStopAtChapterEnd &&
        !_confirmedChapterEndKeys.contains(lastCh.chapterKey);
    if (nextKey.isNotEmpty && !gateNextByStopPref) {
      final lastChVisible = visibleSpans
          .where((s) => s.chapter.chapterKey == lastCh.chapterKey)
          .toList();
      final remainingBottom = layout.extent - (offset + layout.viewportHeight);
      final nearNext =
          remainingBottom <= layout.viewportHeight * 1.5 ||
          (lastChVisible.isNotEmpty &&
              lastChVisible.last.page.index >= lastCh.pages.length - 2);
      if (nearNext) {
        final firstIdx = lastChVisible.isEmpty
            ? math.max(0, lastCh.pages.length - 1)
            : lastChVisible.first.page.index;
        final lastIdx = lastChVisible.isEmpty
            ? math.max(0, lastCh.pages.length - 1)
            : lastChVisible.last.page.index;
        _requestStripEdgeWindow(
          edgeChapter: lastCh,
          direction: 1,
          expectedNeighborKey: nextKey,
          firstIdx: firstIdx,
          lastIdx: lastIdx,
          allowOnline: false,
        );
      }
    }

    // 2. 检查首章顶部边界（上一话 direction = -1）
    final firstCh = chapters.first;
    final prevKey = _chapterNeighbors[firstCh.chapterKey]?.prev ?? '';
    if (prevKey.isNotEmpty) {
      final firstChVisible = visibleSpans
          .where((s) => s.chapter.chapterKey == firstCh.chapterKey)
          .toList();
      final nearPrev =
          offset <= layout.viewportHeight * 1.5 ||
          (firstChVisible.isNotEmpty && firstChVisible.first.page.index <= 1);
      if (nearPrev) {
        final firstIdx = firstChVisible.isEmpty
            ? 0
            : firstChVisible.first.page.index;
        final lastIdx = firstChVisible.isEmpty
            ? 0
            : firstChVisible.last.page.index;
        _requestStripEdgeWindow(
          edgeChapter: firstCh,
          direction: -1,
          expectedNeighborKey: prevKey,
          firstIdx: firstIdx,
          lastIdx: lastIdx,
          allowOnline: false,
        );
      }
    }
  }

  void _requestStripEdgeWindow({
    required ChapterManifest edgeChapter,
    required int direction,
    required String expectedNeighborKey,
    required int firstIdx,
    required int lastIdx,
    required bool allowOnline,
    bool manualRetry = false,
  }) {
    final reader = widget.api.reader;
    if (reader == null || _readerId.isEmpty || _closing) return;
    final edgeKey = (edgeChapter.chapterKey, direction);
    final existing = _edgeStates[edgeKey];
    if (existing != null) {
      if (existing.loading) return;
      if (!allowOnline && !manualRetry && existing.status.isNotEmpty) {
        return;
      }
    }
    final state =
        existing ??
        (_edgeStates[edgeKey] = _EdgeState(
          baseChapterKey: edgeChapter.chapterKey,
          direction: direction,
          expectedNeighborKey: expectedNeighborKey,
        ));
    state.expectedNeighborKey = expectedNeighborKey;
    state.loading = true;
    state.status = '';
    state.errorMessage = '';
    final seq = state.requestSeq = ++_windowSeq;
    final openTicket = _sessionOpenTicket;
    if (allowOnline || manualRetry) {
      setState(() {});
    }

    unawaited(
      reader
          .window(
            _readerId,
            seq,
            edgeChapter,
            first: firstIdx,
            last: lastIdx,
            direction: direction,
            nearEdge: true,
            allowOnline: allowOnline,
          )
          .then((result) {
            if (!mounted ||
                _closing ||
                openTicket != _sessionOpenTicket ||
                state.requestSeq != seq) {
              return;
            }
            if (!result.localOnly) {
              // 本会话已由用户显式解锁在线权限，清理另一端残留的 offlineRequired 拦截。
              _edgeStates.removeWhere(
                (k, v) => k != edgeKey && v.status == 'offlineRequired',
              );
            }
            final window = _stripWindow;
            if (window == null) return;

            if (result.status == 'ok' && result.manifest != null) {
              final neighbor = result.manifest!;
              final expected = state.expectedNeighborKey;
              // 再次校验同版正序目录（若目录修订可用），严防越过缺章拼接。
              if (!_verifyAdjacentInCatalog(
                edgeChapter,
                neighbor.chapterKey,
                direction,
              )) {
                state.loading = false;
                state.status = 'unavailable';
                setState(() {});
                return;
              }
              final attached = window.attach(
                neighbor,
                from: edgeChapter,
                direction: direction,
                expectedKey: expected,
              );
              _edgeStates.remove(edgeKey);
              if (attached) {
                _chapterNeighbors[neighbor.chapterKey] = (
                  prev: result.previousKey,
                  next: result.nextKey,
                );
                setState(() {});
                WidgetsBinding.instance.addPostFrameCallback((_) {
                  if (_mode == ReadingMode.webtoon) {
                    if (mounted && !_closing) {
                      _syncSessionStripViewport(fromScroll: false);
                    }
                  } else if (mounted && !_closing) {
                    _syncPagedSessionPrefetch();
                  }
                });
              }
              return;
            }

            state.loading = false;
            state.status = result.status;
            if (result.status == 'end') {
              final old = _chapterNeighbors[edgeChapter.chapterKey];
              if (old != null) {
                _chapterNeighbors[edgeChapter.chapterKey] = direction < 0
                    ? (prev: '', next: old.next)
                    : (prev: old.prev, next: '');
              }
            }
            setState(() {});
          })
          .catchError((Object err) {
            if (!mounted ||
                _closing ||
                openTicket != _sessionOpenTicket ||
                state.requestSeq != seq) {
              return;
            }
            state.loading = false;
            state.status = 'error';
            state.errorMessage = '邻章加载失败';
            setState(() {});
          }),
    );
  }

  bool _verifyAdjacentInCatalog(
    ChapterManifest from,
    String neighborKey,
    int direction,
  ) {
    if (widget.detail.catalogRevision.trim().isEmpty) return true;
    final sameEdition = widget.detail.chapters
        .where((c) => c.editionKey == from.editionKey)
        .toList();
    final idx = sameEdition.indexWhere((c) => c.chapterKey == from.chapterKey);
    if (idx < 0) return true;
    final adjIdx = idx + direction;
    if (adjIdx < 0 || adjIdx >= sameEdition.length) return false;
    final adj = sameEdition[adjIdx];
    if (adj.missing && !adj.downloaded) return false;
    return adj.chapterKey == neighborKey;
  }

  void _confirmBoundaryOnline(_EdgeState edgeState) {
    final window = _stripWindow;
    if (window == null || _closing) return;
    final edgeChapter = window.chapters
        .where((c) => c.chapterKey == edgeState.baseChapterKey)
        .firstOrNull;
    if (edgeChapter == null) return;
    final (firstIdx, lastIdx) = _visibleRangeForChapter(edgeChapter);
    _requestStripEdgeWindow(
      edgeChapter: edgeChapter,
      direction: edgeState.direction,
      expectedNeighborKey: edgeState.expectedNeighborKey,
      firstIdx: firstIdx,
      lastIdx: lastIdx,
      allowOnline: true,
    );
  }

  void _retryBoundaryNeighbor(_EdgeState edgeState) {
    final window = _stripWindow;
    if (window == null || _closing) return;
    final edgeChapter = window.chapters
        .where((c) => c.chapterKey == edgeState.baseChapterKey)
        .firstOrNull;
    if (edgeChapter == null) return;
    final (firstIdx, lastIdx) = _visibleRangeForChapter(edgeChapter);
    _requestStripEdgeWindow(
      edgeChapter: edgeChapter,
      direction: edgeState.direction,
      expectedNeighborKey: edgeState.expectedNeighborKey,
      firstIdx: firstIdx,
      lastIdx: lastIdx,
      allowOnline: false,
      manualRetry: true,
    );
  }

  (int, int) _visibleRangeForChapter(ChapterManifest chapter) {
    final layout = _stripController.layout;
    if (layout != null && _stripController.hasClients) {
      final vis = layout
          .visible(_stripController.offset)
          .where((s) => s.chapter.chapterKey == chapter.chapterKey)
          .toList();
      if (vis.isNotEmpty) {
        return (vis.first.page.index, vis.last.page.index);
      }
    }
    final int fallback = math.min(
      math.max(0, _currentImageIndex),
      math.max(0, chapter.pages.length - 1),
    );
    return (fallback, fallback);
  }

  Future<void> _jumpToSessionChapter(
    ChapterSummary target, {
    bool allowOnline = false,
    ReadingAnchor? targetAnchor,
    bool clearReturnOriginOnSuccess = false,
  }) async {
    final reader = widget.api.reader;
    final base = _activeStripChapter ?? _manifest;
    if (reader == null || _readerId.isEmpty || base == null || _closing) return;
    if (target.missing && !target.downloaded) {
      _showReaderNotice('目标章节已失效，无法打开');
      return;
    }

    // 窗口内已存在的章节直接定位，无需重拉清单或清空视口。
    if (_stripWindow != null) {
      final loaded = _stripWindow!.chapters
          .where(
            (c) =>
                c.chapterKey == target.chapterKey &&
                c.editionKey == target.editionKey,
          )
          .firstOrNull;
      if (loaded != null && loaded.pages.isNotEmpty) {
        final isNext =
            _chapterNeighbors[base.chapterKey]?.next == target.chapterKey;
        if (isNext && !_autoScrolling && targetAnchor == null) {
          _observeReading(advancing: true);
        }
        if (_canWriteSessionProgress && targetAnchor == null) {
          _persistAnchorNow();
        }
        if (clearReturnOriginOnSuccess && targetAnchor != null) {
          _applyReturnOriginModeIfUnpinned(targetAnchor);
        }
        final destIdx = targetAnchor == null
            ? 0
            : _resolveAnchorPageIndex(loaded, targetAnchor);
        final destOffset = targetAnchor == null
            ? 0.0
            : targetAnchor.relativeOffset.clamp(0.0, 1.0);
        final destPage = loaded.pages[destIdx];
        if (_mode == ReadingMode.webtoon) {
          final dest = (
            id: stripPageId(loaded, destPage),
            relativeOffset: destOffset,
          );
          final layout = _stripController.layout;
          if (layout != null && _stripController.hasClients) {
            if (layout.locate(dest) case final placement?) {
              _stripController.jumpTo(placement.pixels);
              _stripController.updateLayout(layout, target: dest);
            }
          } else {
            _pendingStripTarget = dest;
          }
        }
        setState(() {
          if (clearReturnOriginOnSuccess) _pendingReturnOrigin = null;
          _pendingExplicitOnlineTarget = null;
          _pendingExplicitOnlineAnchor = null;
          _pendingExplicitOnlineClearReturnOrigin = false;
          _activeStripChapter = loaded;
          _manifest = loaded;
          _currentImageIndex = destIdx;
          _currentRelativeOffset = destOffset;
          _previewIndex = null;
          _previewTarget = null;
          _scrubCancelToken++;
          final idx = widget.detail.chapters.indexOf(target);
          if (idx >= 0) _chapterIdx = idx;
        });
        if (_mode == ReadingMode.webtoon) {
          _syncSessionStripViewport(fromScroll: false);
        } else {
          _pagedController.jumpToPageId(
            pagedPageId(loaded, destPage),
            relativeOffset: destOffset,
          );
          _syncPagedSessionWindow();
        }
        if (clearReturnOriginOnSuccess) {
          _evidence?.schedule();
          if (_anchorStatus == 'confirm') {
            unawaited(_confirmCurrentAnchor());
          } else {
            _persistAnchorNow();
          }
        }
        if (_canWriteSessionProgress) _scheduleSave();
        return;
      }
    }

    final isNext =
        _chapterNeighbors[base.chapterKey]?.next == target.chapterKey ||
        _adjacentEditionChapter(1)?.chapterKey == target.chapterKey;
    final (firstIdx, lastIdx) = _visibleRangeForChapter(base);
    final seq = ++_windowSeq;
    final openTicket = _sessionOpenTicket;

    try {
      final result = await reader.window(
        _readerId,
        seq,
        base,
        first: firstIdx,
        last: lastIdx,
        target: target,
        allowOnline: allowOnline,
      );
      if (!mounted || _closing || openTicket != _sessionOpenTicket) return;
      if (!result.localOnly) {
        _edgeStates.removeWhere((_, v) => v.status == 'offlineRequired');
      }

      if (result.status == 'offlineRequired') {
        setState(() {
          _pendingExplicitOnlineTarget = target;
          _pendingExplicitOnlineAnchor = targetAnchor;
          _pendingExplicitOnlineClearReturnOrigin = clearReturnOriginOnSuccess;
        });
        return;
      }
      if (result.status != 'ok' || result.manifest == null) {
        setState(() {
          _pendingExplicitOnlineTarget = null;
          _pendingExplicitOnlineAnchor = null;
          _pendingExplicitOnlineClearReturnOrigin = false;
        });
        _showReaderNotice(switch (result.status) {
          'disabled' => '本话未完整下载，来源已停用',
          'damaged' => '本话离线副本已损坏，无法读取',
          _ => '目标章节暂不可用',
        });
        return;
      }

      if (isNext && !_autoScrolling && targetAnchor == null) {
        _observeReading(advancing: true);
      }
      if (_canWriteSessionProgress && targetAnchor == null) {
        _persistAnchorNow();
      }
      if (clearReturnOriginOnSuccess && targetAnchor != null) {
        _applyReturnOriginModeIfUnpinned(targetAnchor);
      }

      final nextManifest = result.manifest!;
      if (_stripWindow != null) {
        for (final oldCh in List<ChapterManifest>.of(_stripWindow!.chapters)) {
          _evictChapterResources(oldCh);
        }
      }
      _cancelAllPrefetch();
      _cancelAllForegroundImages();
      _evidence?.resetFrames();
      _paintedTokens.clear();
      _paintedPages.clear();
      _bottomReachedPages.clear();
      _tokenToPageId.clear();
      _edgeStates.clear();
      _chapterNeighbors
        ..clear()
        ..[nextManifest.chapterKey] = (
          prev: result.previousKey,
          next: result.nextKey,
        );
      _stripWindow = StripWindow(nextManifest);
      _activeStripChapter = nextManifest;
      final destIdx = targetAnchor == null
          ? 0
          : _resolveAnchorPageIndex(nextManifest, targetAnchor);
      final destOffset = targetAnchor == null
          ? 0.0
          : targetAnchor.relativeOffset.clamp(0.0, 1.0);
      final destPage = nextManifest.pages[destIdx];
      final dest = (
        id: stripPageId(nextManifest, destPage),
        relativeOffset: destOffset,
      );
      _pendingStripTarget = dest;

      final idx = widget.detail.chapters.indexWhere(
        (c) =>
            c.chapterKey == target.chapterKey &&
            c.editionKey == target.editionKey,
      );

      setState(() {
        if (clearReturnOriginOnSuccess) _pendingReturnOrigin = null;
        _pendingExplicitOnlineTarget = null;
        _pendingExplicitOnlineAnchor = null;
        _pendingExplicitOnlineClearReturnOrigin = false;
        if (idx >= 0) _chapterIdx = idx;
        _manifest = nextManifest;
        _currentImageIndex = destIdx;
        _currentRelativeOffset = destOffset;
        _previewIndex = null;
        _previewTarget = null;
        _scrubCancelToken++;
        _pageZoomed = false;
      });

      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || _closing) return;
        if (_mode == ReadingMode.webtoon) {
          if (_stripController.hasClients && _stripController.layout != null) {
            if (_stripController.layout!.locate(dest) case final placement?) {
              _stripController.jumpTo(placement.pixels);
              _stripController.updateLayout(
                _stripController.layout!,
                target: dest,
              );
            }
          }
          _syncSessionStripViewport(fromScroll: false);
        } else {
          _pagedController.jumpToPageId(
            pagedPageId(nextManifest, destPage),
            relativeOffset: destOffset,
          );
          _syncPagedSessionWindow();
        }
        if (clearReturnOriginOnSuccess) {
          _evidence?.schedule();
          if (_anchorStatus == 'confirm') {
            unawaited(_confirmCurrentAnchor());
          } else {
            _persistAnchorNow();
          }
        }
        if (_canWriteSessionProgress) _scheduleSave();
      });
    } catch (_) {
      if (!mounted || _closing) return;
      _showReaderNotice('切换章节失败，已保留当前画面');
    }
  }

  ChapterSummary? _adjacentEditionChapter(int delta) {
    final list = _sameEditionChapters;
    final activeKey =
        _activeStripChapter?.chapterKey ?? _currentChapter.chapterKey;
    final idx = list.indexWhere((c) => c.chapterKey == activeKey);
    if (idx < 0) return null;
    final nextIdx = idx + delta;
    if (nextIdx < 0 || nextIdx >= list.length) return null;
    final candidate = list[nextIdx];
    if (candidate.missing && !candidate.downloaded) return null;
    return candidate;
  }

  void _stepSessionChapter(int delta) {
    final neighbor = _adjacentEditionChapter(delta);
    if (neighbor == null) return;
    unawaited(_jumpToSessionChapter(neighbor, allowOnline: false));
  }

  void _trialOldAnchor() {
    final unverified = _unverifiedAnchor;
    final targetManifest =
        _initialSessionManifest ?? _activeStripChapter ?? _manifest;
    if (_anchorStatus != 'confirm' ||
        unverified == null ||
        targetManifest == null ||
        unverified.imageIndex < 0 ||
        unverified.imageIndex >= targetManifest.pages.length) {
      return;
    }
    final targetIdx = unverified.imageIndex;
    final targetOffset = unverified.relativeOffset.clamp(0.0, 1.0);
    final page = targetManifest.pages[targetIdx];
    final stripTarget = (
      id: stripPageId(targetManifest, page),
      relativeOffset: targetOffset,
    );

    if (_mode == ReadingMode.webtoon) {
      final layout = _stripController.layout;
      if (layout != null &&
          _stripController.hasClients &&
          layout.byId(stripTarget.id) != null) {
        if (layout.locate(stripTarget) case final placement?) {
          _stripController.jumpTo(placement.pixels);
          _stripController.updateLayout(layout, target: stripTarget);
        }
      } else {
        _pendingStripTarget = stripTarget;
      }
      setState(() {
        _activeStripChapter = targetManifest;
        _manifest = targetManifest;
        _currentImageIndex = targetIdx;
        _currentRelativeOffset = targetOffset;
      });
      _syncSessionStripViewport(fromScroll: false);
    } else {
      setState(() {
        _activeStripChapter = targetManifest;
        _manifest = targetManifest;
        _currentImageIndex = targetIdx;
        _currentRelativeOffset = targetOffset;
        _pageZoomed = false;
      });
      _pagedController.jumpToPageId(
        pagedPageId(targetManifest, page),
        relativeOffset: targetOffset,
      );
      _syncPagedSessionWindow();
    }
  }

  void _relocateOldAnchor() {
    if (_anchorStatus != 'confirm') return;
    final targetManifest = _activeStripChapter ?? _manifest;
    if (targetManifest == null || targetManifest.pages.isEmpty) return;
    final topTarget = (
      id: stripPageId(targetManifest, targetManifest.pages.first),
      relativeOffset: 0.0,
    );
    if (_mode == ReadingMode.webtoon) {
      final layout = _stripController.layout;
      if (layout != null && _stripController.hasClients) {
        if (layout.locate(topTarget) case final placement?) {
          _stripController.jumpTo(placement.pixels);
          _stripController.updateLayout(layout, target: topTarget);
        }
      } else {
        _pendingStripTarget = topTarget;
      }
    } else {
      _pagedController.jumpToPageId(
        pagedPageId(targetManifest, targetManifest.pages.first),
        relativeOffset: 0.0,
      );
    }
    setState(() {
      _currentImageIndex = 0;
      _currentRelativeOffset = 0.0;
      _chromeVisible = true;
    });
    _showReaderNotice('请滑动到目标位置后点击「确认当前位置」');
  }

  Future<void> _confirmCurrentAnchor() async {
    if (_activity.incognito) {
      _showReaderNotice('无痕阅读期间不会更新进度');
      return;
    }
    final reader = widget.api.reader;
    if (_anchorStatus != 'confirm' ||
        _confirmSubmitting ||
        reader == null ||
        _readerId.isEmpty ||
        _closing) {
      return;
    }
    final anchor = _buildCurrentSessionAnchor();
    if (anchor == null) {
      _showReaderNotice('当前页尚未显示完成，请稍后确认');
      return;
    }
    setState(() => _confirmSubmitting = true);
    final rid = _readerId;
    var confirmed = false;
    _saving = _saving.then((_) async {
      if (_activity.incognito) return true;
      try {
        final seq = ++_commitSeq;
        await reader.commit(rid, seq, anchor, confirm: true);
        _lastCommittedAnchor = anchor;
        confirmed = true;
        return true;
      } catch (_) {
        return false;
      }
    });
    await _saving;
    if (!mounted) return;
    if (confirmed) {
      setState(() {
        _confirmSubmitting = false;
        _anchorStatus = 'exact';
        _unverifiedAnchor = null;
      });
      // 确认成功后从此刻可见正文重新计时取证，绝不补记试读期间的读完事件。
      _evidence?.schedule();
    } else {
      setState(() => _confirmSubmitting = false);
      if (!_closing) _showReaderNotice('未能确认阅读位置，请重试');
    }
  }

  void _evictChapterResources(ChapterManifest removed) {
    _evidence?.evictChapter(removed);
    _edgeStates.removeWhere((k, _) => k.$1 == removed.chapterKey);
    _chapterNeighbors.remove(removed.chapterKey);
    for (final page in removed.pages) {
      final token = page.imageToken;
      _prefetchTasks.remove(token)?.cancel();
      final fgCancel = _foregroundCancels.remove(token);
      if (fgCancel != null && !fgCancel.isCompleted) {
        fgCancel.complete();
      }
      _inflightImages.remove(token);
      _imageCache.remove(token);
      _measuredRatios.remove(token);
      _failedTokens.remove(token);
      _paintedTokens.remove(token);
      _tokenToPageId.remove(token);
      final removedId = stripPageId(removed, page);
      _paintedPages.remove(removedId);
      _bottomReachedPages.remove(removedId);
    }
  }

  void _cancelAllPrefetch() {
    for (final task in _prefetchTasks.values) {
      task.cancel();
    }
    _prefetchTasks.clear();
  }

  void _cancelAllForegroundImages() {
    for (final c in _foregroundCancels.values) {
      if (!c.isCompleted) c.complete();
    }
    _foregroundCancels.clear();
  }

  Uint8List? _peekCachedImage(String token) => _imageCache[token];

  Future<Uint8List> _loadSessionPageImage(
    ChapterManifest chapter,
    PageEntry page, {
    bool forceRetry = false,
  }) {
    final reader = widget.api.reader!;
    final token = page.imageToken;
    final pageId = stripPageId(chapter, page);
    _tokenToPageId[token] = pageId;

    if (!forceRetry) {
      final cached = _imageCache.remove(token);
      if (cached != null) {
        _imageCache[token] = cached;
        return Future<Uint8List>.value(cached);
      }
      final inflight = _inflightImages[token];
      if (inflight != null) return inflight;
      if (_failedTokens.contains(token)) {
        return Future<Uint8List>.error(StateError('图片加载失败，请点击重试'));
      }
    } else {
      _failedTokens.remove(token);
      _imageCache.remove(token);
      _paintedTokens.remove(token);
      _paintedPages.remove(pageId);
      _bottomReachedPages.remove(pageId);
    }

    // 若该图正在后台低优先级预取，先撤回预取并以正文最高优先级发起请求。
    _prefetchTasks.remove(token)?.cancel();

    final cancelCompleter = Completer<void>();
    _foregroundCancels[token] = cancelCompleter;
    final rid = _readerId;
    final future = reader
        .image(rid, token, prefetch: false, cancel: cancelCompleter.future)
        .then((bytes) async {
          _inflightImages.remove(token);
          _foregroundCancels.remove(token);
          _failedTokens.remove(token);
          await _measureSessionPage(chapter, page, bytes);
          _putCache(token, bytes);
          return bytes;
        })
        .catchError((Object err) {
          _inflightImages.remove(token);
          final c = _foregroundCancels.remove(token);
          if (c == null || !c.isCompleted) {
            _failedTokens.add(token);
          }
          throw err;
        });

    _inflightImages[token] = future;
    return future;
  }

  void _syncStripPrefetch(StripLayout layout, List<StripSpan> visibleSpans) {
    if (!_useReaderSession ||
        _closing ||
        _readerId.isEmpty ||
        visibleSpans.isEmpty) {
      return;
    }
    final firstVis = layout.spans.indexOf(visibleSpans.first);
    final lastVis = layout.spans.indexOf(visibleSpans.last);
    if (firstVis < 0 || lastVis < firstVis) return;

    final start = math.max(0, firstVis - (_stripScrollDir < 0 ? 3 : 1));
    final end = math.min(
      layout.spans.length - 1,
      lastVis + (_stripScrollDir >= 0 ? 3 : 1),
    );

    final wanted = <String, StripSpan>{};
    for (var i = start; i <= end; i++) {
      if (i >= firstVis && i <= lastVis) continue;
      final span = layout.spans[i];
      final token = span.page.imageToken;
      if (_imageCache.containsKey(token) ||
          _inflightImages.containsKey(token) ||
          _failedTokens.contains(token)) {
        continue;
      }
      wanted[token] = span;
    }

    // 反向滚走或远离视口时，立即撤回不再需要的在途预取请求。
    final obsolete = _prefetchTasks.keys
        .where((token) => !wanted.containsKey(token))
        .toList();
    for (final token in obsolete) {
      _prefetchTasks.remove(token)?.cancel();
    }

    final reader = widget.api.reader!;
    final rid = _readerId;
    for (final entry in wanted.entries) {
      final token = entry.key;
      if (_prefetchTasks.containsKey(token)) continue;
      final span = entry.value;
      final task = _PrefetchTask(token);
      _prefetchTasks[token] = task;
      _tokenToPageId[token] = span.id;
      unawaited(
        reader
            .image(rid, token, prefetch: true, cancel: task.signal)
            .then((bytes) async {
              if (_prefetchTasks[token] == task) {
                _prefetchTasks.remove(token);
              }
              if (task.canceled || !mounted || _closing) return;
              await _measureSessionPage(span.chapter, span.page, bytes);
              if (!mounted || _closing) return;
              if (_stripWindow?.chapters.any(
                    (c) => c.chapterKey == span.chapter.chapterKey,
                  ) ??
                  false) {
                _putCache(token, bytes);
              }
            })
            .catchError((Object _) {
              if (_prefetchTasks[token] == task) {
                _prefetchTasks.remove(token);
              }
              // 预取失败或主动取消均不污染 _failedTokens，真正滚到时由正文请求加载。
            }),
      );
    }
  }

  void _syncPagedSessionWindow() {
    if (!_useReaderSession ||
        _closing ||
        _readerId.isEmpty ||
        _mode != ReadingMode.paged) {
      return;
    }
    _syncPagedSessionPrefetch();
    if (_previewIndex != null || _previewTarget != null) return;
    final window = _stripWindow;
    final active = _manifest;
    if (window == null || active == null || window.chapters.isEmpty) return;

    final chapters = window.chapters;
    final activePos = chapters.indexWhere(
      (c) => c.chapterKey == active.chapterKey,
    );
    if (activePos >= 0 && active.pages.isNotEmpty) {
      // 每次落页都同步 StripWindow 的当前可见章（以放行下一话/上一话 attach），并在超窗时裁撤远端话。
      final layout = window.layout(
        width: math.max(1.0, _lastViewportWidth),
        viewportHeight: math.max(1.0, _lastViewportHeight),
      );
      final curPage =
          active.pages[_currentImageIndex.clamp(0, active.pages.length - 1)];
      final span = layout.byId(stripPageId(active, curPage));
      if (span != null) {
        final before = Set<ChapterManifest>.of(window.chapters);
        if (window.retainVisible([span])) {
          final kept = Set<ChapterManifest>.of(window.chapters);
          for (final removed in before.difference(kept)) {
            _evictChapterResources(removed);
          }
          if (mounted) setState(() {});
        }
      }
    }

    final lastCh = window.chapters.last;
    final nextKey = _chapterNeighbors[lastCh.chapterKey]?.next ?? '';
    final gateNextByStopPref =
        _effectiveStopAtChapterEnd &&
        !_confirmedChapterEndKeys.contains(lastCh.chapterKey);
    if (nextKey.isNotEmpty &&
        !gateNextByStopPref &&
        active.chapterKey == lastCh.chapterKey &&
        _currentImageIndex >= math.max(0, lastCh.pages.length - 2)) {
      final idx = _currentImageIndex.clamp(0, lastCh.pages.length - 1);
      _requestStripEdgeWindow(
        edgeChapter: lastCh,
        direction: 1,
        expectedNeighborKey: nextKey,
        firstIdx: idx,
        lastIdx: idx,
        allowOnline: false,
      );
    }

    final firstCh = window.chapters.first;
    final prevKey = _chapterNeighbors[firstCh.chapterKey]?.prev ?? '';
    if (prevKey.isNotEmpty &&
        active.chapterKey == firstCh.chapterKey &&
        _currentImageIndex <= 1) {
      final idx = _currentImageIndex.clamp(0, firstCh.pages.length - 1);
      _requestStripEdgeWindow(
        edgeChapter: firstCh,
        direction: -1,
        expectedNeighborKey: prevKey,
        firstIdx: idx,
        lastIdx: idx,
        allowOnline: false,
      );
    }
  }

  void _syncPagedSessionPrefetch() {
    final manifest = _manifest;
    if (!_useReaderSession ||
        _closing ||
        _readerId.isEmpty ||
        manifest == null ||
        manifest.pages.isEmpty) {
      return;
    }
    final slots = flattenPagedSlots(
      _stripWindow?.chapters ?? <ChapterManifest>[manifest],
    );
    if (slots.isEmpty) return;
    final currentPage =
        manifest.pages[_currentImageIndex.clamp(0, manifest.pages.length - 1)];
    final currentId = pagedPageId(manifest, currentPage);
    var center = slots.indexWhere((s) => s.id == currentId);
    if (center < 0) center = 0;

    final start = math.max(0, center - (_pagedScrollDir < 0 ? 3 : 1));
    final end = math.min(
      slots.length - 1,
      center + (_pagedScrollDir >= 0 ? 3 : 1),
    );

    final wanted = <String, PagedSlot>{};
    for (var i = start; i <= end; i++) {
      if (i == center) continue;
      final slot = slots[i];
      final token = slot.page.imageToken;
      if (_imageCache.containsKey(token) ||
          _inflightImages.containsKey(token) ||
          _failedTokens.contains(token)) {
        continue;
      }
      wanted[token] = slot;
    }

    final obsolete = _prefetchTasks.keys
        .where((token) => !wanted.containsKey(token))
        .toList();
    for (final token in obsolete) {
      _prefetchTasks.remove(token)?.cancel();
    }

    final reader = widget.api.reader!;
    final rid = _readerId;
    for (final entry in wanted.entries) {
      final token = entry.key;
      if (_prefetchTasks.containsKey(token)) continue;
      final slot = entry.value;
      final task = _PrefetchTask(token);
      _prefetchTasks[token] = task;
      _tokenToPageId[token] = stripPageId(slot.chapter, slot.page);
      unawaited(
        reader
            .image(rid, token, prefetch: true, cancel: task.signal)
            .then((bytes) async {
              if (_prefetchTasks[token] == task) {
                _prefetchTasks.remove(token);
              }
              if (task.canceled || !mounted || _closing) return;
              await _measureSessionPage(slot.chapter, slot.page, bytes);
              if (!mounted || _closing) return;
              final stillActive =
                  (_stripWindow?.chapters.any(
                        (c) => c.chapterKey == slot.chapter.chapterKey,
                      ) ??
                      false) ||
                  _manifest?.chapterKey == slot.chapter.chapterKey;
              if (stillActive) {
                _putCache(token, bytes);
              }
            })
            .catchError((Object _) {
              if (_prefetchTasks[token] == task) {
                _prefetchTasks.remove(token);
              }
            }),
      );
    }
  }

  Future<void> _measureSessionPage(
    ChapterManifest chapter,
    PageEntry page,
    Uint8List bytes,
  ) async {
    if (_aspectOf(page) != null) return;
    final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
    try {
      final descriptor = await ui.ImageDescriptor.encoded(buffer);
      try {
        if (!mounted ||
            _closing ||
            descriptor.width <= 0 ||
            descriptor.height <= 0) {
          return;
        }
        _recordMeasuredRatio(
          page.imageToken,
          descriptor.height / descriptor.width,
        );
        final stillInWindow =
            (_stripWindow?.chapters.any(
                  (c) =>
                      c.chapterKey == chapter.chapterKey &&
                      c.revision == chapter.revision &&
                      page.index < c.pages.length &&
                      c.pages[page.index].imageToken == page.imageToken,
                ) ??
                false) ||
            (_manifest?.chapterKey == chapter.chapterKey &&
                _manifest?.revision == chapter.revision);
        if (!stillInWindow) return;
        // StripScrollController 在下一帧 Sliver 布局中按最新可见中线自动无跳动补偿高度。
        setState(() {});
      } finally {
        descriptor.dispose();
      }
    } finally {
      buffer.dispose();
    }
  }

  void _checkAndRecordPageBottom(ChapterManifest chapter, PageEntry page) {
    if (!mounted || _closing) return;
    final id = stripPageId(chapter, page);
    if (_mode == ReadingMode.paged) {
      final slot = _pagedController.currentSlot;
      if (slot == null ||
          slot.splitPart == 1 ||
          !_pagedController.isSettled ||
          !slot.contains(pagedPageId(chapter, page)) ||
          !slot.images.every(
            (s) => _paintedTokens.contains(s.page.imageToken),
          )) {
        return;
      }
    }
    if (_bottomReachedPages.contains(id)) return;
    if (!_paintedPages.contains(id) &&
        !_paintedTokens.contains(page.imageToken)) {
      return;
    }
    final aspect = _visibleAspect(page);
    if (aspect == null || !aspect.isFinite || aspect <= 0) return;
    final evidence = _evidence;
    if (evidence != null) {
      if (evidence.visible(id, aspect, bottom: true)) {
        _bottomReachedPages.add(id);
      }
      return;
    }
    final vw = math.max(1.0, _lastViewportWidth);
    final vh = math.max(1.0, _lastViewportHeight);
    if (_mode == ReadingMode.paged) {
      final isLong = aspect >= 2.0 && vw * aspect > vh;
      if (!isLong) {
        if (!_pageZoomed) _bottomReachedPages.add(id);
        return;
      }
      final imgH = vw * aspect;
      final top = pagedTopForOffset(
        imgH,
        vh,
        _currentRelativeOffset,
      ).clamp(0.0, math.max(0.0, imgH - vh));
      if (top + vh >= imgH - 0.5) {
        _bottomReachedPages.add(id);
      }
    }
  }

  void _checkCurrentBottom(ChapterManifest manifest) {
    final slot = _pagedController.currentSlot;
    final page = _mode == ReadingMode.paged && slot != null
        ? (slot.companion ?? slot).page
        : manifest.pages[_currentImageIndex];
    _checkAndRecordPageBottom(manifest, page);
  }

  void _scheduleCurrentBottomCheck() {
    final manifest = _manifest;
    if (manifest != null &&
        manifest.pages.isNotEmpty &&
        _currentImageIndex >= 0 &&
        _currentImageIndex < manifest.pages.length) {
      _checkCurrentBottom(manifest);
    }
    if (_bottomCheckScheduled) return;
    _bottomCheckScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _bottomCheckScheduled = false;
      if (!mounted || _closing) return;
      final m = _manifest;
      if (m != null &&
          m.pages.isNotEmpty &&
          _currentImageIndex >= 0 &&
          _currentImageIndex < m.pages.length) {
        _checkCurrentBottom(m);
      }
    });
  }

  void _onSessionFrame(ChapterManifest chapter, PageEntry page) {
    if (!mounted || _closing) return;
    final id = stripPageId(chapter, page);
    _tokenToPageId[page.imageToken] = id;
    _paintedTokens.add(page.imageToken);
    final isNew = _paintedPages.add(id);
    _checkAndRecordPageBottom(chapter, page);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && !_closing) {
        _checkAndRecordPageBottom(chapter, page);
      }
    });
    _evidence?.schedule();
    _syncActivity();
    if (_mode == ReadingMode.webtoon) {
      _syncSessionStripViewport(fromScroll: false);
    }
    if (isNew && _canWriteSessionProgress) {
      _scheduleSave();
    }
  }

  ReadingAnchor? _buildCurrentSessionAnchor({ReadingMode? modeOverride}) {
    if (!_useReaderSession ||
        _readerId.isEmpty ||
        _previewIndex != null ||
        _previewTarget != null) {
      return null;
    }
    final effectiveMode = modeOverride ?? _mode;

    if (_mode == ReadingMode.webtoon &&
        _stripController.hasClients &&
        _stripController.layout != null) {
      final target = _stripController.anchor;
      final span = _stripController.current;
      if (target == null ||
          span == null ||
          target.id != span.id ||
          !span.measured ||
          !_paintedPages.contains(span.id)) {
        return null;
      }
      return ReadingAnchor(
        schemaVersion: 2,
        manifestRevision: span.chapter.revision,
        bookKey: widget.detail.bookKey,
        sourceId: widget.detail.sourceId,
        bookId: widget.detail.bookId,
        chapterId: span.chapter.chapterId,
        chapterTitle: span.chapter.chapterTitle,
        editionKey: span.chapter.editionKey,
        chapterKey: span.chapter.chapterKey,
        imageId: span.page.imageId,
        imageIndex: span.page.index,
        totalInChapter: span.chapter.pages.length,
        relativeOffset: target.relativeOffset.clamp(0.0, 1.0),
        viewportAnchor: 0.5,
        readingMode: effectiveMode,
        direction: effectiveMode == ReadingMode.paged
            ? _direction
            : ReadingDirection.vertical,
        updatedAtMs: DateTime.now().millisecondsSinceEpoch,
      );
    }

    final manifest = _manifest;
    if (manifest == null || manifest.pages.isEmpty) return null;
    if (_mode == ReadingMode.paged && !_pagedController.isSettled) {
      return null;
    }
    final idx = _currentImageIndex.clamp(0, manifest.pages.length - 1);
    final page = manifest.pages[idx];
    final id = stripPageId(manifest, page);
    if (_aspectOf(page) == null || !_paintedPages.contains(id)) {
      return null;
    }
    return ReadingAnchor(
      schemaVersion: 2,
      manifestRevision: manifest.revision,
      bookKey: widget.detail.bookKey,
      sourceId: widget.detail.sourceId,
      bookId: widget.detail.bookId,
      chapterId: manifest.chapterId,
      chapterTitle: manifest.chapterTitle,
      editionKey: manifest.editionKey,
      chapterKey: manifest.chapterKey,
      imageId: page.imageId,
      imageIndex: idx,
      totalInChapter: manifest.pages.length,
      relativeOffset: _currentRelativeOffset.clamp(0.0, 1.0),
      viewportAnchor: 0.5,
      readingMode: effectiveMode,
      direction: effectiveMode == ReadingMode.paged
          ? _direction
          : ReadingDirection.vertical,
      updatedAtMs: DateTime.now().millisecondsSinceEpoch,
    );
  }

  bool _sameAnchorPosition(ReadingAnchor a, ReadingAnchor b) =>
      a.schemaVersion == b.schemaVersion &&
      a.manifestRevision == b.manifestRevision &&
      a.editionKey == b.editionKey &&
      a.chapterKey == b.chapterKey &&
      a.imageId == b.imageId &&
      a.imageIndex == b.imageIndex &&
      a.readingMode == b.readingMode &&
      a.direction == b.direction &&
      (a.relativeOffset - b.relativeOffset).abs() < 1e-4;

  // ===========================================================================
  // 旧核心单章兼容路径（保留既有 179 项测试零回归）
  // ===========================================================================

  Future<void> _loadChapter(
    int index, {
    bool restoreAnchor = false,
    bool landOnLastPage = false,
    ReadingAnchor? anchorOverride,
    bool clearReturnOriginOnSuccess = false,
  }) async {
    if (_useReaderSession) {
      if (index >= 0 && index < widget.detail.chapters.length) {
        final ch = widget.detail.chapters[index];
        await _jumpToSessionChapter(
          ch,
          allowOnline: clearReturnOriginOnSuccess ? !ch.downloaded : false,
          targetAnchor: anchorOverride,
          clearReturnOriginOnSuccess: clearReturnOriginOnSuccess,
        );
      }
      return;
    }
    if (index < 0 || index >= widget.detail.chapters.length) return;
    if (index == _chapterIdx + 1 && !_autoScrolling && anchorOverride == null) {
      _observeReading(advancing: true);
    }
    _evidence?.resetFrames();
    final ticket = ++_manifestTicket;
    final ch = widget.detail.chapters[index];
    _stripLayoutTicket++;
    _saveDebounce?.cancel();
    if (index != _chapterIdx && anchorOverride == null) _persistAnchorNow();
    _paintedTokens.clear();
    _paintedPages.clear();
    _bottomReachedPages.clear();
    _tokenToPageId.clear();
    _measuredRatios.clear();
    _pendingStripPixels = null;
    setState(() {
      _manifest = null;
      _chapterIdx = index;
      _loadingManifest = true;
      _manifestError = null;
      _previewIndex = null;
      _previewTarget = null;
      _scrubCancelToken++;
      _pageZoomed = false;
      if (anchorOverride != null) {
        _currentImageIndex = math.max(0, anchorOverride.imageIndex);
        _currentRelativeOffset = anchorOverride.relativeOffset.clamp(0.0, 1.0);
      } else if (!restoreAnchor) {
        _currentImageIndex = 0;
        _currentRelativeOffset = 0.0;
      }
    });

    try {
      if (_initialBookPrefsFuture != null) {
        await _initialBookPrefsFuture;
        _initialBookPrefsFuture = null;
      }
      final manifest = await widget.api.getChapterManifest(
        sourceId: widget.detail.sourceId,
        bookId: widget.detail.bookId,
        chapterId: ch.id,
        chapterTitle: ch.title,
        editionKey: ch.editionKey,
        chapterKey: ch.chapterKey,
      );
      if (!mounted || ticket != _manifestTicket) return;
      final detail = widget.detail;
      if (manifest.sourceId != detail.sourceId ||
          manifest.bookId != detail.bookId ||
          manifest.bookKey != detail.bookKey ||
          manifest.chapterId != ch.id ||
          (ch.chapterKey.isNotEmpty &&
              (manifest.chapterKey != ch.chapterKey ||
                  manifest.editionKey != ch.editionKey))) {
        throw const LibraryConflict();
      }

      final anchor = anchorOverride ?? widget.initialAnchor;
      if (restoreAnchor &&
          anchor != null &&
          (anchorOverride != null || _anchorMatchesChapter(anchor, ch))) {
        _currentImageIndex = _resolveAnchorPageIndex(manifest, anchor);
        _currentRelativeOffset = anchor.relativeOffset.clamp(0.0, 1.0);
      } else if (landOnLastPage && manifest.pages.isNotEmpty) {
        _currentImageIndex = manifest.pages.length - 1;
      }
      final clampedIdx = manifest.pages.isEmpty
          ? 0
          : _currentImageIndex.clamp(0, manifest.pages.length - 1);

      if (clearReturnOriginOnSuccess && anchorOverride != null) {
        _applyReturnOriginModeIfUnpinned(anchorOverride);
      }
      setState(() {
        if (clearReturnOriginOnSuccess) _pendingReturnOrigin = null;
        _manifest = manifest;
        _currentImageIndex = clampedIdx;
        _loadingManifest = false;
      });
      _evaluateSmartLayoutSuggestion();

      _prefetchAround(clampedIdx);
      if (_mode == ReadingMode.webtoon) _restoreStripAfterLayout();
      if (clearReturnOriginOnSuccess) {
        _evidence?.schedule();
        _persistAnchorNow();
      }
      _scheduleSave();
    } catch (e) {
      if (!mounted || ticket != _manifestTicket) return;
      setState(() {
        if (e is LibraryConflict) {
          _chapterIdx = -1;
          _manifestError = '章节身份已变化，请返回目录重新选章';
        } else {
          _manifestError = e.toString();
        }
        _loadingManifest = false;
      });
    }
  }

  double? _aspectOf(PageEntry page) => page.hasKnownSize
      ? page.height / page.width
      : _measuredRatios[page.imageToken];

  double get _cropScale => ReaderPageRegion.forPage(_bookPrefs, 0).widthScale;

  double? _stripAspect(PageEntry page) {
    final raw = _aspectOf(page);
    return raw == null ? null : raw * _cropScale;
  }

  double? _visibleAspect(PageEntry page) {
    if (_mode == ReadingMode.paged) {
      final slot = _pagedController.currentSlot;
      if (slot == null) return null;
      for (final image in slot.images) {
        if (image.page.imageToken == page.imageToken) {
          final raw = _aspectOf(page);
          return raw == null ? null : image.region.aspect(raw);
        }
      }
      return null;
    }
    return _stripAspect(page);
  }

  Widget _stripImage(StripPageId id, PageEntry page, Widget image) {
    final content = ReaderPageRegion.forPage(
      _bookPrefs,
      page.index,
    ).apply(image, _aspectOf(page));
    return _evidence?.frame(id, content) ?? content;
  }

  double _heightForPage(PageEntry page, double viewportWidth) =>
      viewportWidth * (_stripAspect(page) ?? _defaultStripAspect);

  double _lastStripWidthFactor = 1;
  double get _stripWidthFactor =>
      (1 - _effectiveWebtoonPadding / 50) * _cropScale;

  double get _stripGap => _effectiveWebtoonGap ? 8.0 : 0.0;

  double _stripHeight(int index) =>
      _stripEdges[index + 1] - _stripEdges[index] - _stripGap;

  // 同一帧可能拿到多张图片的尺寸。只校正一次，不按回包顺序叠加旧高度差。
  void _restoreStripAfterLayout() {
    if (_useReaderSession) return;
    final ticket = ++_stripLayoutTicket;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted ||
          ticket != _stripLayoutTicket ||
          _mode != ReadingMode.webtoon ||
          !_stripScroll.hasClients) {
        return;
      }
      _positionStrip();
    });
  }

  void _positionStrip() {
    if (_useReaderSession) return;
    final pages = _manifest?.pages;
    if (!_stripScroll.hasClients || pages == null || pages.isEmpty) return;
    final page = pages[_currentImageIndex];
    final top = _stripEdges[_currentImageIndex];
    final height = _stripHeight(_currentImageIndex);
    final pixels = _pendingStripPixels;
    if (pixels != null && _aspectOf(page) != null) {
      _currentRelativeOffset = (pixels / height).clamp(0.0, 1.0);
      _pendingStripPixels = null;
    }
    final inner = _pendingStripPixels != null
        ? _pendingStripPixels! - _lastViewportHeight / 2
        : _topForOffset(height, _lastViewportHeight, _currentRelativeOffset);
    final target = (top + inner).clamp(
      0.0,
      _stripScroll.position.maxScrollExtent,
    );
    // 不能用暂时被占位高度夹紧的视口覆写续读锚点，也不要打断位置未变的拖动。
    if ((_stripScroll.offset - target).abs() < 0.01) return;
    _positioningStrip = true;
    try {
      _stripScroll.jumpTo(target);
    } finally {
      _positioningStrip = false;
    }
  }

  void _onStripScroll() {
    if (_useReaderSession ||
        _positioningStrip ||
        _mode != ReadingMode.webtoon ||
        !_stripScroll.hasClients) {
      return;
    }
    if (_previewIndex != null || _previewTarget != null) {
      _previewIndex = null;
      _previewTarget = null;
      _scrubCancelToken++;
    }
    final pages = _manifest?.pages;
    if (pages == null || pages.isEmpty || !_stripScroll.hasClients) return;
    if (_canvasPointers.isEmpty &&
        _stripScroll.position.isScrollingNotifier.value) {
      _trackBallisticScrolling(_stripScroll.position.isScrollingNotifier);
    }
    if (_stripScroll.offset > 12.0) {
      _markUserScrolledOrPaged();
    }

    if (_stripEdges.length != pages.length + 1) return;
    final midline = _stripScroll.offset + _lastViewportHeight * 0.5;
    final end = _stripEdges.indexWhere((edge) => edge >= midline, 1);
    final foundIndex = end < 0 ? pages.length - 1 : end - 1;
    final changed = foundIndex != _currentImageIndex;
    _currentImageIndex = foundIndex;
    final height = _stripHeight(foundIndex);
    final pixels = (midline - _stripEdges[foundIndex]).clamp(0.0, height);
    final ratio = _stripAspect(pages[foundIndex]);
    final width = _lastViewportWidth * (1 - _effectiveWebtoonPadding / 50);
    final measured = ratio != null && (height - ratio * width).abs() < 0.01;
    _pendingStripPixels = measured ? null : pixels;
    _currentRelativeOffset = measured ? pixels / height : 0;
    if (changed) {
      _prefetchAround(foundIndex);
      if (mounted) setState(() {});
    }
    _scheduleSave();
  }

  Future<void> _measurePage(PageEntry page, Uint8List bytes) async {
    if (_aspectOf(page) != null) return;
    // 在线清单可能没有尺寸。只读图片头，避免为测量再解码一份长位图。
    final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
    try {
      final descriptor = await ui.ImageDescriptor.encoded(buffer);
      try {
        if (!mounted || descriptor.width <= 0 || descriptor.height <= 0) return;
        final ratio = descriptor.height / descriptor.width;
        _recordMeasuredRatio(page.imageToken, ratio);
        final pages = _manifest?.pages;
        if (pages == null ||
            page.index >= pages.length ||
            pages[page.index].imageToken != page.imageToken) {
          return;
        }
        setState(() {});
        if (_mode == ReadingMode.webtoon) _restoreStripAfterLayout();
      } finally {
        descriptor.dispose();
      }
    } finally {
      buffer.dispose();
    }
  }

  Future<Uint8List> _loadPageImage(PageEntry page, {bool forceRetry = false}) {
    if (_useReaderSession && _manifest != null) {
      return _loadSessionPageImage(_manifest!, page, forceRetry: forceRetry);
    }
    final token = page.imageToken;
    if (!forceRetry) {
      final cached = _imageCache.remove(token);
      if (cached != null) {
        _imageCache[token] = cached;
        return Future<Uint8List>.value(cached);
      }
      final inflight = _inflightImages[token];
      if (inflight != null) return inflight;
      if (_failedTokens.contains(token)) {
        return Future<Uint8List>.error(StateError('图片加载失败，请点击重试'));
      }
    } else {
      _failedTokens.remove(token);
      _imageCache.remove(token);
      _paintedTokens.remove(token);
      final pageId = _tokenToPageId[token];
      if (pageId != null) {
        _paintedPages.remove(pageId);
        _bottomReachedPages.remove(pageId);
      }
    }

    final future = widget.api
        .fetchImageBytes(token)
        .then((bytes) async {
          await _measurePage(page, bytes);
          _inflightImages.remove(token);
          _failedTokens.remove(token);
          _putCache(token, bytes);
          return bytes;
        })
        .catchError((Object err) {
          _inflightImages.remove(token);
          _failedTokens.add(token);
          throw err;
        });

    _inflightImages[token] = future;
    return future;
  }

  void _recordMeasuredRatio(String token, double ratio) {
    _measuredRatios.remove(token);
    _measuredRatios[token] = ratio;
    while (_measuredRatios.length > _maxMeasuredRatios) {
      _measuredRatios.remove(_measuredRatios.keys.first);
    }
    _evaluateSmartLayoutSuggestion();
  }

  void _putCache(String token, Uint8List bytes) {
    _imageCache.remove(token);
    _imageCache[token] = bytes;
    while (_imageCache.length > _maxMemoryImages) {
      final evicted = _imageCache.keys.first;
      _imageCache.remove(evicted);
      _paintedTokens.remove(evicted);
      final id = _tokenToPageId.remove(evicted);
      if (id != null) {
        _paintedPages.remove(id);
        _bottomReachedPages.remove(id);
      }
    }
  }

  void _prefetchAround(int centerIndex) {
    if (_useReaderSession) {
      if (_mode == ReadingMode.paged) _syncPagedSessionWindow();
      return;
    }
    final pages = _manifest?.pages;
    if (pages == null || pages.isEmpty) return;
    for (var delta = -1; delta <= 3; delta++) {
      final idx = centerIndex + delta;
      if (idx >= 0 && idx < pages.length) {
        unawaited(_loadPageImage(pages[idx]).catchError((_) => Uint8List(0)));
      }
    }
  }

  void _onFrame(PageEntry page) {
    if (!mounted) return;
    final manifest = _manifest;
    if (_useReaderSession && manifest != null) {
      _onSessionFrame(manifest, page);
      return;
    }
    final isNewToken = _paintedTokens.add(page.imageToken);
    if (manifest != null) {
      final id = stripPageId(manifest, page);
      _tokenToPageId[page.imageToken] = id;
      _paintedPages.add(id);
      _checkAndRecordPageBottom(manifest, page);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && !_closing) {
          _checkAndRecordPageBottom(manifest, page);
        }
      });
    }
    _evidence?.schedule();
    _syncActivity();
    if (!isNewToken) return;
    if (page.index == _currentImageIndex) _scheduleSave();
  }

  _MarkSender? _resolveMarkSender() {
    if (!_canSendSessionMarks) return null;
    if (_useReaderSession) {
      final reader = widget.api.reader;
      final rid = _readerId;
      if (reader == null || rid.isEmpty) return null;
      return (detail, chapter, mode) async {
        if (!_activity.incognito) await reader.mark(rid, detail, chapter, mode);
      };
    }
    final library = widget.api.library;
    if (library == null) return null;
    return (detail, chapter, mode) async {
      if (!_activity.incognito) await library.mark(detail, [chapter], mode);
    };
  }

  ChapterSummary? _resolveCatalogChapter(ChapterManifest manifest) {
    final detail = _evidence?.detail;
    if (detail == null ||
        detail.catalogRevision != widget.detail.catalogRevision ||
        manifest.sourceId != detail.sourceId ||
        manifest.bookId != detail.bookId ||
        manifest.bookKey != detail.bookKey) {
      return null;
    }
    return detail.chapters
        .where(
          (c) =>
              c.id == manifest.chapterId &&
              c.chapterKey.trim().isNotEmpty &&
              c.chapterKey == manifest.chapterKey &&
              c.editionKey == manifest.editionKey,
        )
        .singleOrNull;
  }

  bool _isStripChapterProvenRead(
    ChapterManifest chapter,
    List<StripSpan> visibleSpans,
  ) {
    final evidence = _evidence;
    if (evidence == null || chapter.pages.isEmpty) return false;
    final lastPage = chapter.pages.last;
    final lastAspect = _stripAspect(lastPage);
    final lastId = stripPageId(chapter, lastPage);
    if (lastAspect == null ||
        !_paintedPages.contains(lastId) ||
        !evidence.visible(lastId, lastAspect, bottom: true)) {
      return false;
    }
    _bottomReachedPages.add(lastId);
    // 跨章同屏时：本话所有处于视口内的页面都必须真实出帧，绝不用下一话首图替本话作证。
    final chapterSpans = visibleSpans.where(
      (s) =>
          s.chapter.chapterKey == chapter.chapterKey &&
          s.chapter.editionKey == chapter.editionKey &&
          s.chapter.revision == chapter.revision,
    );
    var anyVisible = false;
    for (final span in chapterSpans) {
      anyVisible = true;
      final aspect = _stripAspect(span.page);
      if (!span.measured ||
          aspect == null ||
          !_paintedPages.contains(span.id) ||
          !evidence.visible(span.id, aspect, bottom: false)) {
        return false;
      }
    }
    return anyVisible;
  }

  void _reportChapterReadIfProven(
    ChapterManifest chapterManifest,
    StripLayout layout,
    List<StripSpan> visibleSpans,
  ) {
    final evidence = _evidence;
    final sender = _resolveMarkSender();
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    if (!mounted ||
        _closing ||
        evidence == null ||
        sender == null ||
        _hasInterceptableOverlay ||
        (lifecycle != null && lifecycle != AppLifecycleState.resumed) ||
        ModalRoute.isCurrentOf(context) == false) {
      return;
    }
    final chapter = _resolveCatalogChapter(chapterManifest);
    if (chapter == null) return;
    if (_isStripChapterProvenRead(chapterManifest, visibleSpans)) {
      evidence.report(sender, chapter, true);
    }
  }

  void _observeReading({bool advancing = false}) {
    final evidence = _evidence;
    final sender = _resolveMarkSender();
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    if (!mounted ||
        _closing ||
        evidence == null ||
        sender == null ||
        _hasInterceptableOverlay ||
        (lifecycle != null && lifecycle != AppLifecycleState.resumed) ||
        ModalRoute.isCurrentOf(context) == false) {
      return;
    }

    final strip = _mode == ReadingMode.webtoon;

    // 1. 会话连续条漫模式：支持跨章同屏逐章独立取证
    if (_useReaderSession && strip) {
      final layout = _stripController.layout;
      if (layout == null ||
          _stripController.positions.length != 1 ||
          !_stripController.position.hasContentDimensions ||
          _stripController.position.outOfRange) {
        return;
      }
      if (!advancing && _stripController.position.isScrollingNotifier.value) {
        return;
      }
      final visibleSpans = layout.visible(_stripController.offset).toList();
      if (visibleSpans.isEmpty) return;

      final currentSpan = _stripController.current;
      final seenChapters = <String, ChapterManifest>{};
      for (final s in visibleSpans) {
        seenChapters.putIfAbsent(s.chapter.chapterKey, () => s.chapter);
      }

      for (final chManifest in seenChapters.values) {
        final chapter = _resolveCatalogChapter(chManifest);
        if (chapter == null) continue;
        final read = _isStripChapterProvenRead(chManifest, visibleSpans);
        if (read) {
          evidence.report(sender, chapter, true);
        } else if (!advancing &&
            currentSpan != null &&
            currentSpan.chapter.chapterKey == chManifest.chapterKey) {
          final curAspect = _stripAspect(currentSpan.page);
          if (currentSpan.measured &&
              curAspect != null &&
              _paintedPages.contains(currentSpan.id) &&
              evidence.visible(currentSpan.id, curAspect, bottom: false)) {
            evidence.report(sender, chapter, false);
          }
        }
      }
      return;
    }

    // 2. 页漫模式及旧单章兼容条漫模式
    final manifest = _manifest;
    if (manifest == null || manifest.pages.isEmpty) return;
    final detail = evidence.detail;
    if (detail.catalogRevision != widget.detail.catalogRevision ||
        manifest.sourceId != detail.sourceId ||
        manifest.bookId != detail.bookId ||
        manifest.bookKey != detail.bookKey ||
        _chapterIdx < 0 ||
        _chapterIdx >= detail.chapters.length) {
      return;
    }
    final chapter = detail.chapters[_chapterIdx];
    if (chapter.id != manifest.chapterId ||
        chapter.chapterKey.trim().isEmpty ||
        chapter.chapterKey != _currentChapter.chapterKey ||
        chapter.editionKey != _currentChapter.editionKey) {
      return;
    }

    if (strip) {
      if (_stripScroll.positions.length != 1 ||
          !_stripScroll.position.hasContentDimensions ||
          _stripScroll.position.isScrollingNotifier.value ||
          _stripScroll.position.outOfRange) {
        return;
      }
    } else {
      if (!_pagedController.isSettled) return;
      final slot = _pagedController.currentSlot;
      if (slot == null ||
          !slot.contains(
            pagedPageId(manifest, manifest.pages[_currentImageIndex]),
          ) ||
          slot.chapter.chapterId != manifest.chapterId ||
          slot.chapter.chapterKey != manifest.chapterKey) {
        return;
      }
    }

    bool visible(PageEntry page, {required bool bottom}) {
      final aspect = _visibleAspect(page);
      final id = stripPageId(manifest, page);
      return aspect != null &&
          _paintedTokens.contains(page.imageToken) &&
          evidence.visible(id, aspect, bottom: bottom);
    }

    final pages = manifest.pages;
    if (!visible(pages[_currentImageIndex], bottom: false)) return;
    final lastPage = pages.last;
    final lastId = stripPageId(manifest, lastPage);
    final lastBottomVisible =
        (strip ||
            (_atPagedEnd &&
                _pagedController.currentSlot!.images.every(
                  (s) => visible(s.page, bottom: false),
                ))) &&
        visible(lastPage, bottom: true);
    if (lastBottomVisible) {
      _bottomReachedPages.add(lastId);
    }
    var read =
        (strip || _atPagedEnd) &&
        (lastBottomVisible ||
            (!strip &&
                advancing &&
                _paintedPages.contains(lastId) &&
                _bottomReachedPages.contains(lastId)));
    if (read && strip) {
      if (_stripEdges.length != pages.length + 1) return;
      for (var i = pages.length - 2; i >= 0; i--) {
        if (_stripEdges[i + 1] - _stripGap <= _stripScroll.offset) break;
        if (!visible(pages[i], bottom: false)) {
          read = false;
          break;
        }
      }
    }
    if (read || !advancing) evidence.report(sender, chapter, read);
  }

  void _scheduleSave() {
    if (_closing || !_canWriteSessionProgress) return;
    _saveDebounce?.cancel();
    _saveDebounce = Timer(const Duration(milliseconds: 400), _persistAnchorNow);
  }

  Future<bool> _shutdownSession() {
    if (_shutdownFuture != null) return _shutdownFuture!;
    _activity.update(false);
    _saveDebounce?.cancel();
    _autoScrollTimer?.cancel();
    _cancelLongPressTimer();
    _lastKeepScreenOn = false;
    _lastVolumeIntercept = false;
    unawaited(NativeCoreBridge.setKeepScreenOn(false));
    unawaited(NativeCoreBridge.setVolumeKeyIntercept(enabled: false));
    if (_previewIndex != null || _previewTarget != null) {
      _previewIndex = null;
      _previewTarget = null;
      _scrubCancelToken++;
    }
    // 1. 先停新窗口与撤回所有在途预取
    _sessionOpenTicket++;
    _windowSeq++;
    for (final edge in _edgeStates.values) {
      edge.requestSeq = -1;
      edge.loading = false;
    }
    _cancelAllPrefetch();

    // 2. 串行排入末次有效提交（confirm/protected 状态严禁自动提交）
    _persistAnchorNow();
    _closing = true;

    // 3. 等待已排入的 commit 与已发读标 flush() 完成，最后 close(readerId)
    final marks = _evidence?.flush() ?? Future<void>.value();
    final reader = widget.api.reader;
    final rid = _readerId;
    final isSession = _useReaderSession;
    return _shutdownFuture = _saving.then((savedOk) async {
      await marks;
      if (isSession && reader != null && rid.isNotEmpty) {
        try {
          await reader.close(rid);
        } catch (_) {
          // 关闭会话清理异常不影响此前已确认持久化的位置回执。
        }
      }
      return savedOk;
    });
  }

  void _onPop(bool didPop, Object? result) {
    if (didPop) {
      final closing = _shutdownSession();
      widget.onClosing?.call(closing);
      return;
    }
    if (!mounted || _closing) return;
    if (_imageActionTarget != null) {
      if (!_imageActionBusy) {
        setState(() => _imageActionTarget = null);
      }
    } else if (_settingsOpen) {
      setState(() => _settingsOpen = false);
    } else if (_tocOpen) {
      FocusManager.instance.primaryFocus?.unfocus();
      setState(() => _tocOpen = false);
    } else if (_previewIndex != null || _previewTarget != null) {
      setState(() {
        _previewIndex = null;
        _previewTarget = null;
        _scrubCancelToken++;
      });
    } else if (_pendingExplicitOnlineTarget != null) {
      setState(() => _pendingExplicitOnlineTarget = null);
    }
  }

  void _persistAnchorNow({ReadingMode? modeOverride}) {
    if (_closing || !_canWriteSessionProgress) return;

    if (_useReaderSession) {
      final reader = widget.api.reader;
      final rid = _readerId;
      if (reader == null || rid.isEmpty) return;
      final anchor = _buildCurrentSessionAnchor(modeOverride: modeOverride);
      if (anchor == null) return;
      if (_lastCommittedAnchor != null &&
          _sameAnchorPosition(_lastCommittedAnchor!, anchor)) {
        return;
      }
      _lastCommittedAnchor = anchor;
      // 会话模式严禁在 commit 失败或冲突后回退调用旧 api.saveProgress！
      _saving = _saving.then((_) async {
        if (_activity.incognito) return true;
        try {
          final seq = ++_commitSeq;
          await reader.commit(rid, seq, anchor);
          return true;
        } catch (_) {
          if (_lastCommittedAnchor == anchor) {
            _lastCommittedAnchor = null;
          }
          if (mounted && !_closing) _showReaderNotice('未能保存阅读位置');
          return false;
        }
      });
      return;
    }

    final manifest = _manifest;
    if (manifest == null ||
        manifest.pages.isEmpty ||
        _previewIndex != null ||
        _previewTarget != null) {
      return;
    }
    if (_mode == ReadingMode.paged &&
        _pagedController.slots.isNotEmpty &&
        !_pagedController.isSettled) {
      return;
    }
    final idx = _currentImageIndex.clamp(0, manifest.pages.length - 1);
    final page = manifest.pages[idx];
    // 清单、字节到达都不等于漫画已显示。失败、占位和滑轨预览不能覆盖上次进度。
    if (_pendingStripPixels != null ||
        _aspectOf(page) == null ||
        !_paintedTokens.contains(page.imageToken)) {
      return;
    }
    final effectiveMode = modeOverride ?? _mode;
    final anchor = ReadingAnchor(
      bookKey: widget.detail.bookKey,
      sourceId: widget.detail.sourceId,
      bookId: widget.detail.bookId,
      chapterId: manifest.chapterId,
      chapterTitle: manifest.chapterTitle,
      editionKey: _currentChapter.chapterKey.isEmpty
          ? ''
          : _currentChapter.editionKey,
      chapterKey: _currentChapter.chapterKey,
      imageId: page.imageId,
      imageIndex: idx,
      totalInChapter: manifest.pages.length,
      relativeOffset: _currentRelativeOffset.clamp(0.0, 1.0),
      viewportAnchor: 0.5,
      readingMode: effectiveMode,
      direction: effectiveMode == ReadingMode.paged
          ? _direction
          : ReadingDirection.vertical,
      updatedAtMs: DateTime.now().millisecondsSinceEpoch,
    );
    // 捕获页面仍有效时的依赖，并串行写入，防止上一次保存迟到覆盖退出位置。
    final api = widget.api;
    final detail = widget.detail;
    _saving = _saving.then((_) async {
      if (_activity.incognito) return true;
      try {
        await api.saveProgress(
          anchor: anchor,
          title: detail.title,
          coverUrl: detail.coverUrl,
          altCoverUrl: detail.altCoverUrl,
        );
        return true;
      } catch (_) {
        if (mounted && !_closing) _showReaderNotice('未能保存阅读位置');
        return false;
      }
    });
  }

  void _syncAnchorBeforeModeSwitch(ReadingMode nextMode) {
    if (!_useReaderSession) return;
    if (_mode == ReadingMode.webtoon &&
        _stripController.hasClients &&
        _stripController.layout != null) {
      final span = _stripController.current;
      final anchor = _stripController.anchor;
      if (span != null) {
        _activeStripChapter = span.chapter;
        _manifest = span.chapter;
        _currentImageIndex = span.page.index;
        if (anchor != null && anchor.id == span.id) {
          _currentRelativeOffset = anchor.relativeOffset;
        }
        final idx = widget.detail.chapters.indexWhere(
          (c) =>
              c.chapterKey == span.chapter.chapterKey &&
              c.editionKey == span.chapter.editionKey,
        );
        if (idx >= 0) _chapterIdx = idx;
      }
    }
    if (nextMode == ReadingMode.webtoon && _manifest != null) {
      final m = _manifest!;
      if (m.pages.isNotEmpty) {
        final idx = _currentImageIndex.clamp(0, m.pages.length - 1);
        if (_stripWindow == null ||
            !_stripWindow!.chapters.any(
              (c) => c.chapterKey == m.chapterKey && c.revision == m.revision,
            )) {
          _stripWindow = StripWindow(m);
        }
        _activeStripChapter = m;
        _pendingStripTarget = (
          id: stripPageId(m, m.pages[idx]),
          relativeOffset: _currentRelativeOffset,
        );
      }
    }
  }

  void _toggleMode() {
    if (_mode == ReadingMode.paged) {
      _rememberPagedDirection(_direction);
    }
    final nextMode = _mode == ReadingMode.webtoon
        ? ReadingMode.paged
        : ReadingMode.webtoon;
    if (nextMode == ReadingMode.paged) {
      _direction =
          _explicitBookPagedDirection ??
          _readRememberedPagedDirection() ??
          _direction;
      _rememberPagedDirection(_direction);
    }
    final savedPagedDir = nextMode == ReadingMode.paged
        ? _direction.wire
        : (_bookPrefs.pagedDirection.isNotEmpty
              ? _bookPrefs.pagedDirection
              : (_direction == ReadingDirection.ltr ||
                        _direction == ReadingDirection.rtl
                    ? _direction.wire
                    : ''));
    _commitBookPrefs(
      _bookPrefs.copyWith(
        readingMode: nextMode.wire,
        pagedDirection: savedPagedDir,
      ),
    );
    _previewIndex = null;
    _previewTarget = null;
    _scrubCancelToken++;
    _syncAnchorBeforeModeSwitch(nextMode);
    _persistAnchorNow(modeOverride: nextMode);
    _stripLayoutTicket++;
    _pendingStripPixels = null;
    setState(() {
      _mode = nextMode;
      _pageZoomed = false;
    });
    if (nextMode == ReadingMode.webtoon) {
      if (_useReaderSession) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && !_closing) {
            _syncSessionStripViewport(fromScroll: false);
          }
        });
      } else {
        _restoreStripAfterLayout();
      }
    } else if (_useReaderSession) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && !_closing) _syncPagedSessionWindow();
      });
    }
    if (_autoScrolling) _startAutoScrollTimer();
    if (!_useReaderSession) _persistAnchorNow();
    _scheduleCurrentBottomCheck();
  }

  void _toggleDirection() {
    if (_mode != ReadingMode.paged) return;
    final nextDir = _direction == ReadingDirection.rtl
        ? ReadingDirection.ltr
        : ReadingDirection.rtl;
    _rememberPagedDirection(nextDir);
    _commitBookPrefs(
      _bookPrefs.copyWith(
        readingMode: ReadingMode.paged.wire,
        pagedDirection: nextDir.wire,
      ),
    );
    setState(() {
      _previewIndex = null;
      _previewTarget = null;
      _scrubCancelToken++;
      _direction = nextDir;
      _pageZoomed = false;
    });
    _persistAnchorNow();
  }

  void _commitScrubTarget(ReaderScrubTarget scrub) {
    _markUserScrolledOrPaged();
    final activeManifest = _useReaderSession && _mode == ReadingMode.webtoon
        ? (_activeStripChapter ?? _manifest)
        : _manifest;
    final pages = activeManifest?.pages;
    if (activeManifest == null || pages == null || pages.isEmpty) return;
    final target = scrub.imageIndex.clamp(0, pages.length - 1);
    final offset = _mode == ReadingMode.webtoon
        ? scrub.relativeOffset.clamp(0.0, 1.0)
        : 0.0;
    if (_mode == ReadingMode.paged && target == _currentImageIndex) return;
    _pagedScrollDir = target >= _currentImageIndex ? 1 : -1;
    setState(() {
      _previewIndex = null;
      _previewTarget = null;
      _currentImageIndex = target;
      _currentRelativeOffset = offset;
      _pendingStripPixels = null;
      _pageZoomed = false;
    });
    if (_mode == ReadingMode.webtoon) {
      if (_useReaderSession) {
        final stripTarget = (
          id: stripPageId(activeManifest, pages[target]),
          relativeOffset: offset,
        );
        final layout = _stripController.layout;
        if (layout != null && _stripController.hasClients) {
          if (layout.locate(stripTarget) case final placement?) {
            _stripController.jumpTo(placement.pixels);
            _stripController.updateLayout(layout, target: stripTarget);
          }
        } else {
          _pendingStripTarget = stripTarget;
        }
        _syncSessionStripViewport(fromScroll: false);
      } else {
        _stripLayoutTicket++;
        _positionStrip();
      }
    } else {
      _pagedController.jumpToPageId(pagedPageId(activeManifest, pages[target]));
      if (_useReaderSession) _syncPagedSessionWindow();
    }
    _prefetchAround(target);
    _persistAnchorNow();
  }

  void _handleTapAt(Offset localPos, Size viewport) {
    if (_longPressFired ||
        _multiTouchSuppressTap ||
        _imageActionTarget != null) {
      _longPressFired = false;
      return;
    }
    if (_menuLocked) return;
    if (_tocOpen) {
      setState(() => _tocOpen = false);
      return;
    }
    if (_settingsOpen) {
      setState(() => _settingsOpen = false);
      return;
    }
    if (_autoScrolling && !_chromeVisible) {
      _toggleAutoScroll();
      _showReaderNotice('已暂停自动阅读');
      return;
    }
    final tapZone = _effectiveTapZoneMode;
    if (tapZone == 'disabled') {
      setState(() => _chromeVisible = !_chromeVisible);
      return;
    }
    final stripScroll = _activeStripScroll;
    if (tapZone == 'l_shaped') {
      final xRatio = localPos.dx / math.max(1.0, viewport.width);
      final yRatio = localPos.dy / math.max(1.0, viewport.height);
      if (xRatio >= 0.30 &&
          xRatio <= 0.70 &&
          yRatio >= 0.25 &&
          yRatio <= 0.70) {
        setState(() => _chromeVisible = !_chromeVisible);
        return;
      }
      _markUserScrolledOrPaged();
      final isPrev = xRatio < 0.30 && yRatio < 0.70;
      if (_mode == ReadingMode.webtoon && stripScroll.hasClients) {
        final delta = isPrev ? -viewport.height * 0.72 : viewport.height * 0.72;
        final target = (stripScroll.offset + delta).clamp(
          0.0,
          stripScroll.position.maxScrollExtent,
        );
        unawaited(
          stripScroll.animateTo(
            target,
            duration: JoveMotion.duration(context, JoveMotion.tapScroll),
            curve: JoveMotion.ease,
          ),
        );
      } else {
        _stepPaged(isPrev ? -1 : 1);
      }
      return;
    }
    if (_mode == ReadingMode.webtoon) {
      final yRatio = localPos.dy / math.max(1.0, viewport.height);
      if (yRatio < 0.25 && stripScroll.hasClients) {
        _markUserScrolledOrPaged();
        final target = math.max(
          0.0,
          stripScroll.offset - viewport.height * 0.72,
        );
        unawaited(
          stripScroll.animateTo(
            target,
            duration: JoveMotion.duration(context, JoveMotion.tapScroll),
            curve: JoveMotion.ease,
          ),
        );
      } else if (yRatio > 0.75 && stripScroll.hasClients) {
        _markUserScrolledOrPaged();
        final target = math.min(
          stripScroll.position.maxScrollExtent,
          stripScroll.offset + viewport.height * 0.72,
        );
        unawaited(
          stripScroll.animateTo(
            target,
            duration: JoveMotion.duration(context, JoveMotion.tapScroll),
            curve: JoveMotion.ease,
          ),
        );
      } else {
        setState(() => _chromeVisible = !_chromeVisible);
      }
      return;
    }

    final xRatio = localPos.dx / math.max(1.0, viewport.width);
    if (xRatio >= 0.30 && xRatio <= 0.70) {
      setState(() => _chromeVisible = !_chromeVisible);
      return;
    }
    _markUserScrolledOrPaged();
    final isNext = _direction == ReadingDirection.rtl
        ? xRatio < 0.30
        : xRatio > 0.70;
    _stepPaged(isNext ? 1 : -1);
  }

  void _stepPaged(int delta) {
    final manifest = _manifest;
    final pages = manifest?.pages;
    if (manifest == null || pages == null || pages.isEmpty) return;
    if (delta > 0 && _effectiveStopAtChapterEnd && _atPagedEnd) {
      final chId = manifest.chapterKey.isNotEmpty
          ? manifest.chapterKey
          : manifest.chapterId;
      final hasNext = _useReaderSession
          ? ((_chapterNeighbors[manifest.chapterKey]?.next.isNotEmpty ??
                    false) ||
                _adjacentEditionChapter(1) != null)
          : (_chapterIdx >= 0 &&
                _chapterIdx + 1 < widget.detail.chapters.length);
      if (hasNext && !_confirmedChapterEndKeys.contains(chId)) {
        _confirmedChapterEndKeys.add(chId);
        if (_useReaderSession) _syncPagedSessionWindow();
        _showReaderNotice('已到本话末尾，再翻一次进入下一话');
        return;
      }
    }
    unawaited(_pagedController.step(delta));
  }

  void _handlePagedBoundaryAttempt(int direction) {
    if (_closing || direction == 0) return;
    if (_useReaderSession) {
      final chapters = _stripWindow?.chapters;
      final active = _manifest;
      if (chapters == null || chapters.isEmpty || active == null) return;
      final edgeCh = direction > 0 ? chapters.last : chapters.first;
      final neighborKey = direction > 0
          ? (_chapterNeighbors[edgeCh.chapterKey]?.next ?? '')
          : (_chapterNeighbors[edgeCh.chapterKey]?.prev ?? '');
      if (neighborKey.isEmpty) return;
      final edgeState = _edgeStates[(edgeCh.chapterKey, direction)];
      if (edgeState == null) {
        final idx = _currentImageIndex.clamp(0, edgeCh.pages.length - 1);
        _requestStripEdgeWindow(
          edgeChapter: edgeCh,
          direction: direction,
          expectedNeighborKey: neighborKey,
          firstIdx: idx,
          lastIdx: idx,
          allowOnline: false,
        );
      } else if (mounted) {
        setState(() {});
      }
      return;
    }
    if (direction < 0 && _chapterIdx > 0) {
      unawaited(_loadChapter(_chapterIdx - 1, landOnLastPage: true));
    } else if (direction > 0 &&
        _chapterIdx + 1 < widget.detail.chapters.length) {
      unawaited(_loadChapter(_chapterIdx + 1));
    }
  }

  Color _resolveReaderBg(JoveColors colors) => switch (_effectiveReaderBg) {
    'black' => const Color(0xFF000000),
    'gray' => const Color(0xFF202125),
    'paper' => const Color(0xFFF3EFE6),
    'white' => const Color(0xFFFFFFFF),
    _ => colors.readerBackdrop,
  };

  ColorFilter? _resolveColorFilter() => switch (_settings.colorFilter) {
    'warm' => const ColorFilter.matrix(<double>[
      1.0,
      0.0,
      0.0,
      0.0,
      12.0,
      0.0,
      0.94,
      0.0,
      0.0,
      4.0,
      0.0,
      0.0,
      0.78,
      0.0,
      0.0,
      0.0,
      0.0,
      0.0,
      1.0,
      0.0,
    ]),
    'grayscale' => const ColorFilter.matrix(<double>[
      0.2126,
      0.7152,
      0.0722,
      0.0,
      0.0,
      0.2126,
      0.7152,
      0.0722,
      0.0,
      0.0,
      0.2126,
      0.7152,
      0.0722,
      0.0,
      0.0,
      0.0,
      0.0,
      0.0,
      1.0,
      0.0,
    ]),
    'invert' => const ColorFilter.matrix(<double>[
      -1.0,
      0.0,
      0.0,
      0.0,
      255.0,
      0.0,
      -1.0,
      0.0,
      0.0,
      255.0,
      0.0,
      0.0,
      -1.0,
      0.0,
      255.0,
      0.0,
      0.0,
      0.0,
      1.0,
      0.0,
    ]),
    _ => null,
  };

  void _selectModeAndDirection(
    ReadingMode nextMode,
    ReadingDirection nextDir, {
    bool? gap,
  }) {
    final modeChanged = nextMode != _mode;
    final dirChanged = nextMode == ReadingMode.paged && nextDir != _direction;
    final gapChanged = gap != null && gap != _effectiveWebtoonGap;
    final savedPagedDir = nextMode == ReadingMode.paged
        ? (nextDir == ReadingDirection.ltr ? 'ltr' : 'rtl')
        : (_bookPrefs.pagedDirection.isNotEmpty
              ? _bookPrefs.pagedDirection
              : (_direction == ReadingDirection.ltr ||
                        _direction == ReadingDirection.rtl
                    ? _direction.wire
                    : ''));
    _commitBookPrefs(
      _bookPrefs.copyWith(
        readingMode: nextMode.wire,
        pagedDirection: savedPagedDir,
        webtoonGap: gap ?? _bookPrefs.webtoonGap,
      ),
    );
    if (modeChanged || dirChanged || gapChanged) {
      if (_mode == ReadingMode.paged) {
        _rememberPagedDirection(_direction);
      }
      _previewIndex = null;
      _previewTarget = null;
      _scrubCancelToken++;
      if (modeChanged) _syncAnchorBeforeModeSwitch(nextMode);
      if (nextMode == ReadingMode.paged) {
        _direction = nextDir == ReadingDirection.ltr
            ? ReadingDirection.ltr
            : ReadingDirection.rtl;
        _rememberPagedDirection(_direction);
      }
      _persistAnchorNow(modeOverride: nextMode);
      setState(() {
        _mode = nextMode;
        _pageZoomed = false;
      });
      if (nextMode == ReadingMode.webtoon) {
        if (_useReaderSession) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted && !_closing) {
              _syncSessionStripViewport(fromScroll: false);
            }
          });
        } else {
          _restoreStripAfterLayout();
        }
      } else if (_useReaderSession) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && !_closing) _syncPagedSessionWindow();
        });
      }
      if (_autoScrolling) _startAutoScrollTimer();
      if (!_useReaderSession) _persistAnchorNow();
      _scheduleCurrentBottomCheck();
    }
  }

  // ===========================================================================
  // 0.7.0 单指长按命中与单图操作菜单（收藏 / 保存 / 分享 / 设为封面）
  // ===========================================================================

  void _trackBallisticScrolling(ValueNotifier<bool> notifier) {
    _stripBallisticActive = true;
    if (identical(_observedScrollingNotifier, notifier)) return;
    _observedScrollingNotifier?.removeListener(_onObservedScrollingChanged);
    _observedScrollingNotifier = notifier;
    notifier.addListener(_onObservedScrollingChanged);
  }

  void _onObservedScrollingChanged() {
    final notifier = _observedScrollingNotifier;
    if (notifier == null || notifier.value) return;
    notifier.removeListener(_onObservedScrollingChanged);
    _observedScrollingNotifier = null;
    scheduleMicrotask(() {
      _stripBallisticActive = false;
    });
  }

  void _cancelLongPressTimer() {
    _longPressTimer?.cancel();
    _longPressTimer = null;
    _longPressPointer = null;
  }

  void _onCanvasPointerDown(PointerDownEvent event, Size viewport) {
    _canvasPointers[event.pointer] = event.localPosition;
    if (_canvasPointers.length >= 2) {
      _multiTouchSuppressTap = true;
      _activeHoldGesturePointer = null;
    }
    if (_canvasPointers.length >= 2 ||
        _stripBallisticActive ||
        _autoScrolling ||
        _menuLocked ||
        _hasInterceptableOverlay ||
        _loadingManifest ||
        _manifestError != null ||
        _openBlockStatus.isNotEmpty) {
      _cancelLongPressTimer();
      return;
    }
    _cancelLongPressTimer();
    final pointerId = event.pointer;
    _longPressPointer = pointerId;
    _activeHoldGesturePointer = pointerId;
    _longPressOriginLocal = event.localPosition;
    _longPressFired = false;
    _longPressTimer = Timer(_kLongPressTimeout, () {
      if (!mounted ||
          _closing ||
          _autoScrolling ||
          _menuLocked ||
          _hasInterceptableOverlay ||
          _canvasPointers.length != 1 ||
          _longPressPointer != pointerId) {
        return;
      }
      final hit = _hitTestImageAt(_longPressOriginLocal, viewport);
      if (hit == null) return;
      _longPressFired = true;
      JoveHaptics.play(context, JoveHapticCue.action);
      setState(() {
        _imageActionTarget = hit;
        _imageActionBusy = false;
      });
    });
  }

  void _onCanvasPointerMove(PointerMoveEvent event) {
    if (_canvasPointers.containsKey(event.pointer)) {
      _canvasPointers[event.pointer] = event.localPosition;
    }
    if (event.pointer == _longPressPointer ||
        event.pointer == _activeHoldGesturePointer) {
      final travel = (event.localPosition - _longPressOriginLocal).distance;
      if (travel > _kLongPressMoveSlop) {
        _cancelLongPressTimer();
        _activeHoldGesturePointer = null;
        if (_imageActionTarget != null && !_imageActionBusy) {
          _longPressFired = false;
          setState(() => _imageActionTarget = null);
        }
      }
    }
  }

  void _onCanvasPointerUpOrCancel(PointerEvent event) {
    _canvasPointers.remove(event.pointer);
    if (event.pointer == _activeHoldGesturePointer) {
      _activeHoldGesturePointer = null;
    }
    _cancelLongPressTimer();
    if (_canvasPointers.isEmpty &&
        (_longPressFired || _multiTouchSuppressTap)) {
      scheduleMicrotask(() {
        _longPressFired = false;
        if (_canvasPointers.isEmpty) {
          _multiTouchSuppressTap = false;
        }
      });
    }
  }

  ReaderImageTarget? _hitTestImageAt(Offset localPos, Size viewport) {
    if (localPos.dx < 0 ||
        localPos.dy < 0 ||
        localPos.dx > viewport.width ||
        localPos.dy > viewport.height) {
      return null;
    }

    if (_mode == ReadingMode.webtoon) {
      if (_useReaderSession) {
        final layout = _stripController.layout;
        if (layout == null ||
            !_stripController.hasClients ||
            layout.spans.isEmpty) {
          return null;
        }
        final contentY = _stripController.offset + localPos.dy;
        if (contentY < 0 || contentY > layout.extent + 4.0) return null;
        for (final span in layout.spans) {
          if (contentY >= span.top &&
              contentY <= span.bottom + layout.gap + 0.5) {
            final rel = span.height > 0
                ? ((contentY - span.top) / span.height).clamp(0.0, 1.0)
                : 0.0;
            return ReaderImageTarget(
              chapter: span.chapter,
              page: span.page,
              relativeOffset: rel,
            );
          }
        }
        return null;
      }

      final manifest = _manifest;
      if (manifest == null ||
          manifest.pages.isEmpty ||
          !_stripScroll.hasClients ||
          _stripEdges.length != manifest.pages.length + 1) {
        return null;
      }
      final contentY = _stripScroll.offset + localPos.dy;
      if (contentY < 0 || contentY > _stripEdges.last) return null;
      for (var i = 0; i < manifest.pages.length; i++) {
        if (contentY >= _stripEdges[i] && contentY <= _stripEdges[i + 1]) {
          final imgH = math.max(
            1.0,
            _stripEdges[i + 1] - _stripEdges[i] - _stripGap,
          );
          final rel = ((contentY - _stripEdges[i]) / imgH).clamp(0.0, 1.0);
          return ReaderImageTarget(
            chapter: manifest,
            page: manifest.pages[i],
            relativeOffset: rel,
          );
        }
      }
      return null;
    }

    if (_pagedController.slots.isNotEmpty && !_pagedController.isSettled) {
      return null;
    }
    final slot = _pagedController.imageAt(localPos, viewport);
    if (slot != null) {
      return ReaderImageTarget(
        chapter: slot.chapter,
        page: slot.page,
        relativeOffset: _currentRelativeOffset.clamp(0.0, 1.0),
      );
    }
    final manifest = _manifest;
    if (manifest == null || manifest.pages.isEmpty) return null;
    final idx = _currentImageIndex.clamp(0, manifest.pages.length - 1);
    return ReaderImageTarget(
      chapter: manifest,
      page: manifest.pages[idx],
      relativeOffset: _currentRelativeOffset.clamp(0.0, 1.0),
    );
  }

  void _reloadImageTarget(ReaderImageTarget target) {
    final token = target.page.imageToken;
    _failedTokens.remove(token);
    _skippedFailedTokens.remove(token);
    setState(() {
      _tokenReloadEpochs[token] = (_tokenReloadEpochs[token] ?? 0) + 1;
      _imageActionTarget = null;
      _imageActionBusy = false;
    });
  }

  Future<void> _favoriteTargetImage(
    ReaderImageTarget target,
    Uint8List bytes,
  ) async {
    final readerPro = widget.api.readerPro;
    if (readerPro == null || _imageActionBusy) return;
    setState(() => _imageActionBusy = true);
    try {
      final fmt = detectReaderImageFormat(bytes);
      final draft = ImageFavorite(
        bookKey: _bookPreferenceKey,
        sourceId: widget.detail.sourceId,
        bookId: widget.detail.bookId,
        bookTitle: widget.detail.title,
        coverUrl: _bookPrefs.customCoverUrl.isNotEmpty
            ? _bookPrefs.customCoverUrl
            : widget.detail.coverUrl,
        chapterId: target.chapter.chapterId,
        chapterTitle: target.chapter.chapterTitle,
        editionKey: target.chapter.editionKey,
        chapterKey: target.chapter.chapterKey,
        manifestRevision: target.chapter.revision,
        imageId: target.page.imageId,
        imageIndex: target.page.index,
        totalInChapter: target.totalInChapter,
        relativeOffset: target.relativeOffset.clamp(0.0, 1.0),
        readingMode: _mode.wire,
        hasLocalImage: true,
        imageToken: target.page.imageToken,
        width: target.page.width,
        height: target.page.height,
        mimeType: fmt.mimeType,
        byteSize: bytes.length,
        createdAtMs: DateTime.now().millisecondsSinceEpoch,
      );
      await readerPro.addImageFavorite(draft: draft, imageBytes: bytes);
      if (!mounted) return;
      setState(() {
        _imageActionBusy = false;
        _imageActionTarget = null;
      });
      _showReaderNotice('已加入图片收藏夹');
    } catch (_) {
      if (!mounted) return;
      setState(() => _imageActionBusy = false);
      _showReaderNotice('收藏图片失败，请稍后重试');
    }
  }

  Future<void> _saveTargetImage(
    ReaderImageTarget target,
    Uint8List bytes,
  ) async {
    if (_imageActionBusy) return;
    setState(() => _imageActionBusy = true);
    try {
      final fmt = detectReaderImageFormat(bytes);
      final fileName = buildSafeReaderImageFileName(
        bookTitle: widget.detail.title,
        chapterTitle: target.chapter.chapterTitle,
        pageNumber: target.indexInChapter + 1,
        ext: fmt.ext,
      );
      final ok = await NativeCoreBridge.saveImageDocument(
        fileName: fileName,
        mimeType: fmt.mimeType,
        bytes: bytes,
      );
      if (!mounted) return;
      setState(() {
        _imageActionBusy = false;
        _imageActionTarget = null;
      });
      if (ok) {
        _showReaderNotice('已保存原图');
      }
    } catch (_) {
      if (!mounted) return;
      setState(() => _imageActionBusy = false);
      _showReaderNotice('保存原图失败');
    }
  }

  Future<void> _shareTargetImage(
    ReaderImageTarget target,
    Uint8List bytes,
  ) async {
    if (_imageActionBusy) return;
    setState(() => _imageActionBusy = true);
    try {
      final fmt = detectReaderImageFormat(bytes);
      final fileName = buildSafeReaderImageFileName(
        bookTitle: widget.detail.title,
        chapterTitle: target.chapter.chapterTitle,
        pageNumber: target.indexInChapter + 1,
        ext: fmt.ext,
      );
      final ok = await NativeCoreBridge.shareImageBytes(
        fileName: fileName,
        mimeType: fmt.mimeType,
        bytes: bytes,
        title: '${widget.detail.title} · ${target.chapter.chapterTitle}',
      );
      if (!mounted) return;
      setState(() {
        _imageActionBusy = false;
        _imageActionTarget = null;
      });
      if (!ok) {
        _showReaderNotice('当前环境暂不支持系统分享');
      }
    } catch (_) {
      if (!mounted) return;
      setState(() => _imageActionBusy = false);
      _showReaderNotice('分享图片失败');
    }
  }

  Future<void> _setTargetImageAsCover(
    ReaderImageTarget target,
    Uint8List bytes,
  ) async {
    final readerPro = widget.api.readerPro;
    if (readerPro == null || _imageActionBusy) return;
    setState(() => _imageActionBusy = true);
    try {
      final updated = await readerPro.setCustomCover(
        widget.detail.sourceId,
        widget.detail.bookId,
        bytes,
      );
      if (!mounted) return;
      final merged = _bookPrefs.copyWith(
        customCoverUrl: updated.customCoverUrl.isNotEmpty
            ? updated.customCoverUrl
            : _bookPrefs.customCoverUrl,
        updatedAtMs: updated.updatedAtMs > 0
            ? updated.updatedAtMs
            : DateTime.now().millisecondsSinceEpoch,
      );
      _writeMemoryBookPrefs(merged);
      setState(() {
        _bookPrefs = merged;
        _imageActionBusy = false;
        _imageActionTarget = null;
      });
      _showReaderNotice('已设为本书封面');
    } catch (_) {
      if (!mounted) return;
      setState(() => _imageActionBusy = false);
      _showReaderNotice('设置封面失败，请稍后重试');
    }
  }

  @override
  Widget build(BuildContext context) => PopScope<void>(
    canPop: !_hasInterceptableOverlay,
    onPopInvokedWithResult: _onPop,
    child: Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: (event) => _activePointers.add(event.pointer),
      onPointerUp: (event) => _activePointers.remove(event.pointer),
      onPointerCancel: (event) => _activePointers.remove(event.pointer),
      child: _buildReader(context),
    ),
  );

  Widget _buildReader(BuildContext context) {
    _syncNativePlatformStates();
    WidgetsBinding.instance.addPostFrameCallback((_) => _syncActivity());
    final colors = JoveColors.of(context);
    final activeManifest = _useReaderSession && _mode == ReadingMode.webtoon
        ? (_activeStripChapter ?? _manifest)
        : _manifest;
    final pages = activeManifest?.pages ?? const <PageEntry>[];
    final bool canPrev;
    final bool canNext;
    if (_useReaderSession) {
      final neighbors = _chapterNeighbors[activeManifest?.chapterKey ?? ''];
      canPrev =
          (neighbors?.prev.isNotEmpty ?? false) ||
          _adjacentEditionChapter(-1) != null;
      canNext =
          (neighbors?.next.isNotEmpty ?? false) ||
          _adjacentEditionChapter(1) != null;
    } else {
      canPrev = _chapterIdx > 0;
      canNext =
          _chapterIdx >= 0 && _chapterIdx + 1 < widget.detail.chapters.length;
    }
    final readerBg = _resolveReaderBg(colors);
    final colorFilter = _resolveColorFilter();

    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: joveSystemUiStyle(colors.brightness),
      child: Scaffold(
        backgroundColor: readerBg,
        body: LayoutBuilder(
          builder: (context, constraints) {
            if (!_useReaderSession &&
                _mode == ReadingMode.webtoon &&
                _stripScroll.hasClients &&
                (_lastViewportWidth != constraints.maxWidth ||
                    _lastViewportHeight != constraints.maxHeight ||
                    _lastStripWidthFactor != _stripWidthFactor)) {
              _restoreStripAfterLayout();
            }
            _lastStripWidthFactor = _stripWidthFactor;
            _lastViewportWidth = math.max(1.0, constraints.maxWidth);
            _lastViewportHeight = math.max(1.0, constraints.maxHeight);
            final viewportSize = Size(_lastViewportWidth, _lastViewportHeight);

            if (_openBlockStatus.isNotEmpty) {
              return _buildSessionBlockedView(colors);
            }
            if (_chapterIdx < 0) return _buildManifestError(colors);

            Widget content;
            if (_loadingManifest) {
              content = Center(
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 20,
                    vertical: 16,
                  ),
                  decoration: BoxDecoration(
                    color: colors.raised.withValues(alpha: 0.72),
                    borderRadius: BorderRadius.circular(16),
                    border: Border.all(
                      color: colors.hairline.withValues(alpha: 0.6),
                      width: 0.7,
                    ),
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      SizedBox(
                        width: 24,
                        height: 24,
                        child: CircularProgressIndicator(
                          strokeWidth: 2.2,
                          color: colors.accent,
                        ),
                      ),
                      const SizedBox(height: 10),
                      Text(
                        '正在加载 · ${_currentChapter.title}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                          color: colors.muted,
                        ),
                      ),
                    ],
                  ),
                ),
              );
            } else if (_manifestError != null) {
              content = _buildManifestError(colors);
            } else if (pages.isEmpty) {
              content = Center(
                child: Text(
                  '本章节暂无可加载图片',
                  style: TextStyle(color: colors.muted),
                ),
              );
            } else if (_mode == ReadingMode.webtoon) {
              content = _useReaderSession
                  ? _buildSessionWebtoonCanvas(colors, viewportSize)
                  : _buildWebtoonCanvas(
                      colors,
                      pages,
                      viewportSize,
                      canPrev,
                      canNext,
                    );
            } else {
              content = _buildPagedCanvas(colors, pages, viewportSize);
            }

            if (colorFilter != null) {
              content = ColorFiltered(colorFilter: colorFilter, child: content);
            }

            final tocChapters = _useReaderSession
                ? _sameEditionChapters
                : widget.detail.chapters;
            final sidePad =
                viewportSize.width * (_effectiveWebtoonPadding / 100.0);
            final fitWidth = math.max(1.0, viewportSize.width - sidePad * 2);
            final stripMetrics = _mode == ReadingMode.webtoon
                ? <ReaderStripPageMetric>[
                    for (final page in pages)
                      switch (_stripAspect(page)) {
                        final ratio? => (
                          height: fitWidth * ratio,
                          measured: true,
                        ),
                        null => (
                          height: fitWidth * _defaultStripAspect,
                          measured: false,
                        ),
                      },
                  ]
                : const <ReaderStripPageMetric>[];
            final chapterIdentity = activeManifest == null
                ? _currentChapter.id
                : '${activeManifest.editionKey}:${activeManifest.chapterKey}:${activeManifest.revision}:${activeManifest.chapterId}';

            final canvasWithLongPress = Listener(
              behavior: HitTestBehavior.translucent,
              onPointerDown: (e) => _onCanvasPointerDown(e, viewportSize),
              onPointerMove: _onCanvasPointerMove,
              onPointerUp: _onCanvasPointerUpOrCancel,
              onPointerCancel: _onCanvasPointerUpOrCancel,
              child: _evidence?.viewport(content) ?? content,
            );

            return Stack(
              fit: StackFit.expand,
              children: [
                canvasWithLongPress,
                if (_settings.dimOverlay > 0.01)
                  IgnorePointer(
                    child: ColoredBox(
                      color: Colors.black.withValues(
                        alpha: _settings.dimOverlay.clamp(0.0, 0.75),
                      ),
                    ),
                  ),
                if (!_chromeVisible &&
                    !_tocOpen &&
                    !_settingsOpen &&
                    _imageActionTarget == null &&
                    _settings.showPageIndicator &&
                    pages.isNotEmpty)
                  ReaderPersistentPageBadge(
                    currentIndex: _currentImageIndex,
                    totalCount: pages.length,
                  ),
                if (_suggestedLayoutMode != null &&
                    !_layoutSuggestionDismissed &&
                    !_userHasScrolledOrPaged &&
                    !_menuLocked &&
                    !_tocOpen &&
                    !_settingsOpen &&
                    _imageActionTarget == null)
                  _buildLayoutSuggestionPill(colors, viewportSize),
                if (_chapterFloatingTitle != null &&
                    !_tocOpen &&
                    !_settingsOpen)
                  Positioned(
                    top:
                        MediaQuery.paddingOf(context).top +
                        (_chromeVisible ? 64 : 14),
                    left: 24,
                    right: 24,
                    child: IgnorePointer(
                      child: Center(
                        child: Container(
                          key: const Key('reader-floating-chapter-pill'),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 5,
                          ),
                          decoration: BoxDecoration(
                            color: Colors.black.withValues(alpha: 0.62),
                            borderRadius: BorderRadius.circular(14),
                          ),
                          child: Text(
                            _chapterFloatingTitle!,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                              color: Colors.white,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ReaderChromeOverlay(
                  visible:
                      _chromeVisible &&
                      !_menuLocked &&
                      !_tocOpen &&
                      !_settingsOpen &&
                      _imageActionTarget == null,
                  bookTitle: widget.detail.title,
                  chapterTitle:
                      activeManifest?.chapterTitle ?? _currentChapter.title,
                  offlineReady:
                      activeManifest?.offline ?? _currentChapter.downloaded,
                  downloadingChapter: _downloadingChapter,
                  currentIndex: _currentImageIndex,
                  totalCount: pages.length,
                  previewIndex: _previewIndex,
                  mode: _mode,
                  direction: _direction,
                  orientationLock: _settings.orientationLock,
                  autoScrolling: _autoScrolling,
                  autoScrollSpeed: _autoScrollSpeed,
                  canGoPrevChapter: canPrev,
                  canGoNextChapter: canNext,
                  chapterIdentity: chapterIdentity,
                  currentRelativeOffset: _currentRelativeOffset,
                  stripPages: stripMetrics,
                  previewTarget: _previewTarget,
                  scrubCancelToken: _scrubCancelToken,
                  previewImageOf: (pageIndex) {
                    if (pageIndex < 0 || pageIndex >= pages.length) {
                      return null;
                    }
                    return _peekCachedImage(pages[pageIndex].imageToken);
                  },
                  onLockMenu: () {
                    JoveHaptics.play(context, JoveHapticCue.action);
                    setState(() {
                      _menuLocked = true;
                      _chromeVisible = false;
                      _tocOpen = false;
                      _settingsOpen = false;
                      _imageActionTarget = null;
                      _previewIndex = null;
                      _previewTarget = null;
                      _scrubCancelToken++;
                    });
                  },
                  onBack: () => Navigator.of(context).pop(),
                  onDownloadChapter: () => unawaited(_downloadCurrentChapter()),
                  onToggleTheme: widget.onToggleTheme,
                  onOpenToc: () => setState(() {
                    _previewIndex = null;
                    _previewTarget = null;
                    _scrubCancelToken++;
                    _tocOpen = true;
                  }),
                  onToggleMode: _toggleMode,
                  onToggleDirection: _toggleDirection,
                  onToggleAutoScroll: _toggleAutoScroll,
                  onChangeAutoScrollSpeed: (lvl) {
                    setState(() => _autoScrollSpeed = lvl);
                    if (_autoScrolling) _startAutoScrollTimer();
                  },
                  onCycleOrientation: _cycleOrientation,
                  onOpenSettings: () => setState(() {
                    _previewIndex = null;
                    _previewTarget = null;
                    _scrubCancelToken++;
                    _settingsOpen = true;
                  }),
                  onPrevChapter: () {
                    _markUserScrolledOrPaged();
                    if (_useReaderSession) {
                      _stepSessionChapter(-1);
                    } else {
                      unawaited(_loadChapter(_chapterIdx - 1));
                    }
                  },
                  onNextChapter: () {
                    _markUserScrolledOrPaged();
                    if (_useReaderSession) {
                      _stepSessionChapter(1);
                    } else {
                      unawaited(_loadChapter(_chapterIdx + 1));
                    }
                  },
                  onPreviewChanged: (idx) =>
                      setState(() => _previewIndex = idx),
                  onPreviewTargetChanged: (target) =>
                      setState(() => _previewTarget = target),
                  onCommitIndex: (_) {},
                  onCommitTarget: _commitScrubTarget,
                  onCancelScrub: () {
                    if (_previewIndex != null || _previewTarget != null) {
                      setState(() {
                        _previewIndex = null;
                        _previewTarget = null;
                      });
                    }
                  },
                ),
                ReaderMenuLockButton(
                  visible: _menuLocked,
                  viewport: viewportSize,
                  portraitSpot: _portraitLockSpot,
                  landscapeSpot: _landscapeLockSpot,
                  onSpotChanged: (spot, {required isLandscape}) {
                    setState(() {
                      if (isLandscape) {
                        _landscapeLockSpot = spot;
                      } else {
                        _portraitLockSpot = spot;
                      }
                    });
                  },
                  onUnlock: () {
                    setState(() => _menuLocked = false);
                    _showReaderNotice('已解除菜单锁定');
                  },
                ),
                if (_pendingReturnOrigin != null &&
                    !_loadingManifest &&
                    _manifestError == null &&
                    _openBlockStatus.isEmpty &&
                    !_tocOpen &&
                    !_settingsOpen &&
                    _imageActionTarget == null)
                  _buildReturnOriginBanner(colors, viewportSize),
                if (_useReaderSession &&
                    !_loadingManifest &&
                    !_tocOpen &&
                    !_settingsOpen &&
                    _imageActionTarget == null) ...[
                  if (_anchorStatus == 'protected')
                    _buildProtectedAnchorBanner(colors, viewportSize),
                  if (_anchorStatus == 'confirm' &&
                      _unverifiedAnchor != null &&
                      _pendingReturnOrigin == null)
                    _buildConfirmAnchorBanner(colors, viewportSize),
                  _buildBoundaryOverlay(colors, viewportSize),
                ],
                if (_settingsOpen)
                  ReaderSettingsSheet(
                    mode: _mode,
                    direction: _direction,
                    settings: _settings,
                    bookPrefs: _bookPrefs,
                    supportsLayout: switch (widget.api) {
                      LoopbackCoreApi api => api.supportsReaderLayout,
                      _ => true,
                    },
                    onSelectModeAndDirection: _selectModeAndDirection,
                    onSettingsChanged: _updateReaderSettings,
                    onPreview: (preview) => setState(() => _settings = preview),
                    onBookPrefsPreview: (preview) =>
                        setState(() => _bookPrefs = preview),
                    onBookPrefsChanged: _commitBookPrefs,
                    onResetBookPrefs: _resetBookPrefsToDefault,
                    onClose: () => setState(() => _settingsOpen = false),
                  ),
                if (_tocOpen)
                  ReaderTocDrawer(
                    chapters: tocChapters,
                    currentChapterId:
                        activeManifest?.chapterId ?? _currentChapter.id,
                    currentChapterKey:
                        activeManifest?.chapterKey ??
                        _currentChapter.chapterKey,
                    onClose: () => setState(() => _tocOpen = false),
                    onSelect: (ch) {
                      _markUserScrolledOrPaged();
                      setState(() => _tocOpen = false);
                      if (_useReaderSession) {
                        if (ch.chapterKey != activeManifest?.chapterKey ||
                            ch.editionKey != activeManifest?.editionKey) {
                          unawaited(
                            _jumpToSessionChapter(ch, allowOnline: false),
                          );
                        }
                      } else {
                        final idx = widget.detail.chapters.indexOf(ch);
                        if (idx >= 0 && idx != _chapterIdx) {
                          unawaited(_loadChapter(idx));
                        }
                      }
                    },
                  ),
                if (_imageActionTarget case final imgTarget?)
                  Builder(
                    builder: (context) {
                      final token = imgTarget.page.imageToken;
                      final bytes = _peekCachedImage(token);
                      final readerPro = widget.api.readerPro;
                      return ReaderImageActionSheet(
                        target: imgTarget,
                        imageBytes: bytes,
                        isFailed: _failedTokens.contains(token),
                        busy: _imageActionBusy,
                        onClose: () =>
                            setState(() => _imageActionTarget = null),
                        onReload: () => _reloadImageTarget(imgTarget),
                        onFavorite: readerPro == null || bytes == null
                            ? null
                            : () => unawaited(
                                _favoriteTargetImage(imgTarget, bytes),
                              ),
                        onSave: () {
                          if (bytes != null) {
                            unawaited(_saveTargetImage(imgTarget, bytes));
                          }
                        },
                        onShare: () {
                          if (bytes != null) {
                            unawaited(_shareTargetImage(imgTarget, bytes));
                          }
                        },
                        onSetCover: readerPro == null || bytes == null
                            ? null
                            : () => unawaited(
                                _setTargetImageAsCover(imgTarget, bytes),
                              ),
                      );
                    },
                  ),
                if (_readerNotice != null)
                  Positioned(
                    top: MediaQuery.paddingOf(context).top + 68,
                    left: 24,
                    right: 24,
                    child: IgnorePointer(
                      child: Center(
                        child: JoveGlassSurface(
                          radius: 18,
                          padding: const EdgeInsets.symmetric(
                            horizontal: 14,
                            vertical: 8,
                          ),
                          child: Text(
                            _readerNotice!,
                            style: TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w600,
                              color: colors.ink,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _buildSessionBlockedView(JoveColors colors) {
    final (icon, title, subtitle) = switch (_openBlockStatus) {
      'offlineRequired' => (
        Icons.cloud_off_rounded,
        '本话尚未离线下载',
        '当前从离线模式打开，继续阅读将使用网络加载在线章节。',
      ),
      'damaged' => (
        Icons.broken_image_outlined,
        '离线副本已损坏',
        '本话离线文件校验未通过，为保护数据不会自动当作未下载联网覆盖，请返回目录清理或重新下载。',
      ),
      'disabled' => (
        Icons.block_rounded,
        '来源已停用',
        '本话未完整下载且对应漫画源已停用，无法发起在线请求。',
      ),
      _ => (
        Icons.error_outline_rounded,
        '原章节不可用',
        '无法确认目标章节版本或原章节已失效，请返回目录重新选章。',
      ),
    };

    return Center(
      child: Padding(
        padding: const EdgeInsets.all(28),
        child: JoveGlassSurface(
          radius: 20,
          padding: const EdgeInsets.all(20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 32, color: colors.warning),
              const SizedBox(height: 10),
              Text(
                title,
                style: TextStyle(
                  fontSize: 15.5,
                  fontWeight: FontWeight.w700,
                  color: colors.ink,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                subtitle,
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 12.5, color: colors.muted),
              ),
              const SizedBox(height: 14),
              Wrap(
                spacing: 10,
                runSpacing: 8,
                alignment: WrapAlignment.center,
                children: [
                  OutlinedButton(
                    key: const Key('reader-back-button'),
                    onPressed: () => Navigator.of(context).pop(),
                    child: const Text('返回目录'),
                  ),
                  if (_openBlockStatus == 'offlineRequired')
                    FilledButton(
                      key: const Key('reader-continue-online'),
                      onPressed: () => unawaited(
                        _openReaderSession(allowOnlineOverride: true),
                      ),
                      child: const Text('继续在线阅读'),
                    ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _applyReturnOriginModeIfUnpinned(ReadingAnchor origin) {
    if (_explicitBookReadingMode == null && origin.readingMode != _mode) {
      _mode = origin.readingMode;
      if (_mode == ReadingMode.paged &&
          (origin.direction == ReadingDirection.ltr ||
              origin.direction == ReadingDirection.rtl)) {
        _direction = origin.direction;
        _rememberPagedDirection(_direction);
      }
    }
  }

  void _jumpBackToReturnOrigin() {
    final origin = _pendingReturnOrigin;
    if (origin == null || _closing) return;
    JoveHaptics.play(context, JoveHapticCue.action);

    final active = _useReaderSession && _mode == ReadingMode.webtoon
        ? (_activeStripChapter ?? _manifest)
        : _manifest;
    if (active != null &&
        active.pages.isNotEmpty &&
        _anchorMatchesManifest(origin, active)) {
      _applyReturnOriginModeIfUnpinned(origin);
      final targetIdx = _resolveAnchorPageIndex(active, origin);
      final targetOffset = origin.relativeOffset.clamp(0.0, 1.0);
      setState(() {
        _pendingReturnOrigin = null;
        _previewIndex = null;
        _previewTarget = null;
        _scrubCancelToken++;
        _currentImageIndex = targetIdx;
        _currentRelativeOffset = targetOffset;
        _pendingStripPixels = null;
        _pageZoomed = false;
      });
      if (_mode == ReadingMode.webtoon) {
        if (_useReaderSession) {
          final dest = (
            id: stripPageId(active, active.pages[targetIdx]),
            relativeOffset: targetOffset,
          );
          final layout = _stripController.layout;
          if (layout != null && _stripController.hasClients) {
            if (layout.locate(dest) case final placement?) {
              _stripController.jumpTo(placement.pixels);
              _stripController.updateLayout(layout, target: dest);
            }
          } else {
            _pendingStripTarget = dest;
          }
          _syncSessionStripViewport(fromScroll: false);
        } else {
          _stripLayoutTicket++;
          _positionStrip();
          _restoreStripAfterLayout();
        }
      } else {
        _pagedController.jumpToPageId(
          pagedPageId(active, active.pages[targetIdx]),
          relativeOffset: targetOffset,
        );
        if (_useReaderSession) _syncPagedSessionWindow();
      }
      _prefetchAround(targetIdx);
      _evidence?.schedule();
      if (_useReaderSession && _anchorStatus == 'confirm') {
        unawaited(_confirmCurrentAnchor());
      } else {
        _persistAnchorNow();
        _scheduleSave();
      }
      return;
    }

    final chIdx = _findChapterIndexForAnchor(origin);
    if (chIdx < 0) {
      _showReaderNotice('找不到原进度所在章节');
      return;
    }
    final targetChapter = widget.detail.chapters[chIdx];
    setState(() {
      _previewIndex = null;
      _previewTarget = null;
      _scrubCancelToken++;
    });
    if (_useReaderSession) {
      unawaited(
        _jumpToSessionChapter(
          targetChapter,
          allowOnline: !targetChapter.downloaded,
          targetAnchor: origin,
          clearReturnOriginOnSuccess: true,
        ),
      );
    } else {
      unawaited(
        _loadChapter(
          chIdx,
          restoreAnchor: true,
          anchorOverride: origin,
          clearReturnOriginOnSuccess: true,
        ),
      );
    }
  }

  void _adoptCurrentAsMainProgress() {
    unawaited(_adoptCurrentAsMainProgressAsync());
  }

  Future<void> _adoptCurrentAsMainProgressAsync() async {
    if (_activity.incognito) {
      _showReaderNotice('无痕阅读期间不会更新进度');
      return;
    }
    final origin = _pendingReturnOrigin;
    if (origin == null || _closing) return;
    JoveHaptics.play(context, JoveHapticCue.action);
    if (_useReaderSession && _anchorStatus == 'protected') {
      _showReaderNotice('当前处于旧进度保护状态，无法直接覆盖主进度');
      return;
    }
    if (_useReaderSession && _anchorStatus == 'confirm') {
      if (_confirmSubmitting) return;
      if (_buildCurrentSessionAnchor() == null) {
        _showReaderNotice('当前页尚未显示完成，请稍后确认');
        return;
      }
      setState(() => _pendingReturnOrigin = null);
      await _confirmCurrentAnchor();
      if (!mounted || _closing) return;
      if (_anchorStatus == 'exact') {
        _scheduleSave();
        _showReaderNotice('已从当前位置接续阅读');
      } else {
        setState(() => _pendingReturnOrigin = origin);
      }
      return;
    }
    setState(() => _pendingReturnOrigin = null);
    _evidence?.schedule();
    _persistAnchorNow();
    _scheduleSave();
    _showReaderNotice('已从当前位置接续阅读');
  }

  Widget _buildReturnOriginBanner(JoveColors colors, Size viewport) {
    final origin = _pendingReturnOrigin;
    if (origin == null) return const SizedBox.shrink();
    final bottomInset = MediaQuery.paddingOf(context).bottom;
    final bottomOffset = math.min(
      math.max(12.0, viewport.height - 136),
      bottomInset + (_chromeVisible && !_menuLocked ? 146.0 : 16.0),
    );
    final chapterLabel = origin.chapterTitle.isNotEmpty
        ? origin.chapterTitle
        : origin.chapterId;

    return Positioned(
      left: 12,
      right: 12,
      bottom: bottomOffset,
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 460),
          child: JoveGlassSurface(
            key: const Key('reader-return-origin-banner'),
            radius: 18,
            tintOverride: colors.surface.withValues(
              alpha: colors.isDark ? 0.94 : 0.97,
            ),
            padding: const EdgeInsets.fromLTRB(14, 10, 14, 10),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Icon(
                      Icons.history_edu_rounded,
                      size: 17,
                      color: colors.accent,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        '正在回看收藏页 · 原进度：$chapterLabel 第 ${origin.imageIndex + 1} 页',
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w700,
                          color: colors.ink,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  alignment: WrapAlignment.end,
                  children: [
                    FilledButton.tonalIcon(
                      key: const Key('reader-return-origin-jump'),
                      onPressed: _jumpBackToReturnOrigin,
                      style: FilledButton.styleFrom(
                        minimumSize: const Size(44, 44),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 8,
                        ),
                        tapTargetSize: MaterialTapTargetSize.padded,
                        textStyle: const TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      icon: const Icon(Icons.undo_rounded, size: 16),
                      label: const Text('回到原进度'),
                    ),
                    FilledButton.icon(
                      key: const Key('reader-return-origin-adopt'),
                      onPressed: _adoptCurrentAsMainProgress,
                      style: FilledButton.styleFrom(
                        minimumSize: const Size(44, 44),
                        backgroundColor: colors.accent,
                        foregroundColor: colors.onAccent,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 8,
                        ),
                        tapTargetSize: MaterialTapTargetSize.padded,
                        textStyle: const TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      icon: const Icon(Icons.play_arrow_rounded, size: 17),
                      label: const Text('从此处接续'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildProtectedAnchorBanner(JoveColors colors, Size viewport) {
    final topInset = MediaQuery.paddingOf(context).top;
    final topOffset = math.min(
      viewport.height - 64,
      topInset + (_chromeVisible ? 64.0 : 12.0),
    );
    return Positioned(
      top: math.max(8.0, topOffset),
      left: 14,
      right: 14,
      child: IgnorePointer(
        child: Center(
          child: JoveGlassSurface(
            key: const Key('reader-protected-banner'),
            radius: 16,
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  Icons.lock_outline_rounded,
                  size: 16,
                  color: colors.accent,
                ),
                const SizedBox(width: 8),
                Flexible(
                  child: Text(
                    '原阅读记录受保护，本次阅读不覆盖原位置',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: colors.ink,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildLayoutSuggestionPill(JoveColors colors, Size viewport) {
    final suggested = _suggestedLayoutMode;
    if (suggested == null) return const SizedBox.shrink();
    final topInset = MediaQuery.paddingOf(context).top;
    final topOffset = math.min(
      math.max(8.0, viewport.height - 72),
      topInset + (_chromeVisible ? 64.0 : 12.0),
    );
    final isWebtoon = suggested == ReadingMode.webtoon;
    final label = isWebtoon ? '检测到条漫版式 · 切换条漫' : '检测到页漫版式 · 切换页漫';

    return Positioned(
      top: topOffset,
      left: 12,
      right: 12,
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420),
          child: JoveGlassSurface(
            key: const Key('reader-layout-suggestion-pill'),
            radius: 22,
            shadowStrength: 0.65,
            tintOverride: colors.surface.withValues(
              alpha: colors.isDark ? 0.92 : 0.96,
            ),
            padding: const EdgeInsets.fromLTRB(12, 4, 4, 4),
            child: Material(
              type: MaterialType.transparency,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    isWebtoon
                        ? Icons.view_day_outlined
                        : Icons.menu_book_outlined,
                    size: 17,
                    color: colors.accent,
                  ),
                  const SizedBox(width: 8),
                  Flexible(
                    child: Semantics(
                      button: true,
                      label: label,
                      child: InkWell(
                        key: const Key('reader-layout-suggestion-accept'),
                        borderRadius: BorderRadius.circular(14),
                        onTap: () {
                          JoveHaptics.play(context, JoveHapticCue.selection);
                          _acceptLayoutSuggestion();
                        },
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(
                            minWidth: 44,
                            minHeight: 44,
                          ),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 6),
                            child: Align(
                              alignment: Alignment.centerLeft,
                              widthFactor: 1.0,
                              child: Text(
                                label,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 12.5,
                                  fontWeight: FontWeight.w700,
                                  color: colors.ink,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 2),
                  Semantics(
                    button: true,
                    label: '关闭版式建议',
                    child: InkWell(
                      key: const Key('reader-layout-suggestion-dismiss'),
                      customBorder: const CircleBorder(),
                      onTap: () => setState(() {
                        _layoutSuggestionDismissed = true;
                        _suggestedLayoutMode = null;
                      }),
                      child: SizedBox(
                        width: 44,
                        height: 44,
                        child: Icon(
                          Icons.close_rounded,
                          size: 17,
                          color: colors.muted,
                        ),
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

  Widget _buildConfirmAnchorBanner(JoveColors colors, Size viewport) {
    final unverified = _unverifiedAnchor!;
    final targetManifest =
        _initialSessionManifest ?? _activeStripChapter ?? _manifest;
    final total = targetManifest?.pages.length ?? 0;
    final inRange = unverified.imageIndex >= 0 && unverified.imageIndex < total;
    final pageNum = unverified.imageIndex + 1;
    final pct = (unverified.relativeOffset * 100).round();
    final summaryText = inRange
        ? '上次读到第 $pageNum 张 · 图内 $pct%'
        : '上次读到第 $pageNum 张 · 图内 $pct%（超出当前总页数 $total 张）';

    final topInset = MediaQuery.paddingOf(context).top;
    final topOffset = math.min(
      math.max(8.0, viewport.height - 140),
      topInset + (_chromeVisible ? 62.0 : 12.0),
    );

    return Positioned(
      top: topOffset,
      left: 12,
      right: 12,
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 460),
          child: JoveGlassSurface(
            key: const Key('reader-confirm-banner'),
            radius: 18,
            padding: const EdgeInsets.fromLTRB(14, 10, 14, 10),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  summaryText,
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w700,
                    color: colors.ink,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  '章节图片清单已变更，确认前不会覆盖原记录或标记已读。',
                  style: TextStyle(fontSize: 11.5, color: colors.muted),
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  children: [
                    if (inRange)
                      OutlinedButton(
                        key: const Key('reader-trial-old-anchor'),
                        style: OutlinedButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                          padding: const EdgeInsets.symmetric(horizontal: 10),
                        ),
                        onPressed: _confirmSubmitting ? null : _trialOldAnchor,
                        child: const Text('按旧位置试读'),
                      ),
                    TextButton(
                      key: const Key('reader-relocate-anchor'),
                      style: TextButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(horizontal: 10),
                      ),
                      onPressed: _confirmSubmitting ? null : _relocateOldAnchor,
                      child: const Text('重新定位'),
                    ),
                    FilledButton(
                      key: const Key('reader-confirm-anchor'),
                      style: FilledButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(horizontal: 12),
                      ),
                      onPressed: _confirmSubmitting
                          ? null
                          : () => unawaited(_confirmCurrentAnchor()),
                      child: const Text('确认当前位置'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildBoundaryOverlay(JoveColors colors, Size viewport) {
    final bottomInset = MediaQuery.paddingOf(context).bottom;
    final topInset = MediaQuery.paddingOf(context).top;

    // 1. 显式切章（目录或上下话按钮）选了未下载目标时的确认浮层
    if (_pendingExplicitOnlineTarget != null) {
      final target = _pendingExplicitOnlineTarget!;
      final bottomOffset = math.min(
        math.max(12.0, viewport.height - 120),
        bottomInset + (_chromeVisible ? 132.0 : 20.0),
      );
      return Positioned(
        left: 14,
        right: 14,
        bottom: bottomOffset,
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 420),
            child: JoveGlassSurface(
              key: const Key('reader-explicit-online-prompt'),
              radius: 18,
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      '「${target.title}」尚未离线下载',
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                        color: colors.ink,
                      ),
                    ),
                  ),
                  TextButton(
                    key: const Key('reader-cancel-online'),
                    onPressed: () => setState(() {
                      _pendingExplicitOnlineTarget = null;
                      _pendingExplicitOnlineAnchor = null;
                      _pendingExplicitOnlineClearReturnOrigin = false;
                    }),
                    child: const Text('取消'),
                  ),
                  const SizedBox(width: 4),
                  FilledButton(
                    key: const Key('reader-continue-online'),
                    onPressed: () => unawaited(
                      _jumpToSessionChapter(
                        target,
                        allowOnline: true,
                        targetAnchor: _pendingExplicitOnlineAnchor,
                        clearReturnOriginOnSuccess:
                            _pendingExplicitOnlineClearReturnOrigin,
                      ),
                    ),
                    child: const Text('继续在线阅读'),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    }

    // 2. 滚动或翻页到窗口首尾边界时的非占高提示与动作
    if (_stripWindow == null) {
      return const SizedBox.shrink();
    }
    final chapters = _stripWindow!.chapters;
    if (chapters.isEmpty) return const SizedBox.shrink();

    final bool nearEnd = _mode == ReadingMode.webtoon
        ? _nearBottomEdge
        : (_manifest?.chapterKey == chapters.last.chapterKey && _atPagedEnd);
    final bool nearStart = _mode == ReadingMode.webtoon
        ? _nearTopEdge
        : (_manifest?.chapterKey == chapters.first.chapterKey &&
              (_pagedController.currentSlot?.isChapterStart ??
                  _currentImageIndex <= 0));

    _EdgeState? activeEdge;
    bool atBottom = true;
    final bottomState = _edgeStates[(chapters.last.chapterKey, 1)];
    final topState = _edgeStates[(chapters.first.chapterKey, -1)];
    if (nearEnd &&
        bottomState != null &&
        bottomState.status.isNotEmpty &&
        bottomState.status != 'end') {
      activeEdge = bottomState;
      atBottom = true;
    } else if (nearStart &&
        topState != null &&
        topState.status.isNotEmpty &&
        topState.status != 'end') {
      activeEdge = topState;
      atBottom = false;
    }

    if (activeEdge == null) {
      final lastCh = chapters.last;
      final nextKey = _chapterNeighbors[lastCh.chapterKey]?.next ?? '';
      if (nearEnd &&
          nextKey.isNotEmpty &&
          _effectiveStopAtChapterEnd &&
          !_confirmedChapterEndKeys.contains(lastCh.chapterKey)) {
        final bottomOffset = math.min(
          math.max(12.0, viewport.height - 110),
          bottomInset + (_chromeVisible ? 132.0 : 20.0),
        );
        return Positioned(
          left: 14,
          right: 14,
          bottom: bottomOffset,
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 440),
              child: JoveGlassSurface(
                key: const Key('reader-chapter-end-banner'),
                radius: 18,
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 10,
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        '本话完 · ${lastCh.chapterTitle}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                          color: colors.ink,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    FilledButton(
                      key: const Key('reader-chapter-end-continue'),
                      onPressed: () {
                        _confirmedChapterEndKeys.add(lastCh.chapterKey);
                        final (firstIdx, lastIdx) = _visibleRangeForChapter(
                          lastCh,
                        );
                        _requestStripEdgeWindow(
                          edgeChapter: lastCh,
                          direction: 1,
                          expectedNeighborKey: nextKey,
                          firstIdx: firstIdx,
                          lastIdx: lastIdx,
                          allowOnline: false,
                        );
                      },
                      child: const Text('继续下一话'),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      }
      return const SizedBox.shrink();
    }
    final edge = activeEdge;
    final dirLabel = edge.direction > 0 ? '下一话' : '上一话';
    final label = switch (edge.status) {
      'offlineRequired' => '$dirLabel尚未离线下载，点按后本次会话可在线连读',
      'disabled' => '$dirLabel未完整下载，当前来源已停用',
      'damaged' => '$dirLabel离线副本已损坏，不会自动联网覆盖',
      'unavailable' => '$dirLabel暂不可用或已缺失',
      _ => edge.errorMessage.isNotEmpty ? edge.errorMessage : '$dirLabel加载失败',
    };

    final bottomOffset = math.min(
      math.max(12.0, viewport.height - 110),
      bottomInset + (_chromeVisible ? 132.0 : 20.0),
    );
    final topOffset = math.min(
      math.max(12.0, viewport.height - 110),
      topInset + (_chromeVisible ? 64.0 : 14.0),
    );

    return Positioned(
      left: 14,
      right: 14,
      bottom: atBottom ? bottomOffset : null,
      top: atBottom ? null : topOffset,
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 440),
          child: JoveGlassSurface(
            key: const Key('reader-boundary-banner'),
            radius: 18,
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    label,
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                      color: colors.ink,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                if (edge.status == 'offlineRequired')
                  FilledButton(
                    key: const Key('reader-continue-online'),
                    onPressed: edge.loading
                        ? null
                        : () => _confirmBoundaryOnline(edge),
                    child: const Text('继续在线阅读'),
                  )
                else if (edge.status == 'error' || edge.status == 'unavailable')
                  OutlinedButton(
                    key: const Key('reader-retry-neighbor'),
                    onPressed: edge.loading
                        ? null
                        : () => _retryBoundaryNeighbor(edge),
                    child: const Text('重试'),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildManifestError(JoveColors colors) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(28),
        child: JoveGlassSurface(
          radius: 20,
          padding: const EdgeInsets.all(20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.error_outline_rounded, size: 32, color: colors.danger),
              const SizedBox(height: 10),
              Text(
                '章节加载失败',
                style: TextStyle(
                  fontSize: 15.5,
                  fontWeight: FontWeight.w700,
                  color: colors.ink,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                _manifestError ?? '',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 12.5, color: colors.muted),
              ),
              const SizedBox(height: 14),
              if (_chapterIdx < 0)
                FilledButton(
                  key: const Key('reader-back-button'),
                  onPressed: () => Navigator.of(context).pop(),
                  child: const Text('返回目录'),
                )
              else
                FilledButton(
                  key: const Key('reader-manifest-retry'),
                  onPressed: () => unawaited(
                    _useReaderSession
                        ? _openReaderSession()
                        : _loadChapter(_chapterIdx, restoreAnchor: true),
                  ),
                  child: const Text('重试本话'),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildSessionWebtoonCanvas(JoveColors colors, Size viewport) {
    final window = _stripWindow!;
    final sidePad = viewport.width * (_effectiveWebtoonPadding / 100.0);
    final imgWidth = math.max(1.0, viewport.width - sidePad * 2);
    final gapHeight = _stripGap;
    final firstCh = window.chapters.first;
    final lastCh = window.chapters.last;
    final hasPrev =
        (_chapterNeighbors[firstCh.chapterKey]?.prev ?? '').isNotEmpty;
    final hasNext =
        (_chapterNeighbors[lastCh.chapterKey]?.next ?? '').isNotEmpty;

    final layout = window.layout(
      // 将裁后可见宽度还原成整图画布宽度。未知尺寸仍由清单和测量缓存回填。
      width: imgWidth * _cropScale,
      viewportHeight: viewport.height,
      gap: gapHeight,
      aspectOf: _aspectOf,
      hasPrevious: hasPrev,
      hasNext: hasNext,
    );
    final target = _pendingStripTarget;
    _pendingStripTarget = null;
    _stripController.updateLayout(layout, target: target);

    return GestureDetector(
      key: const Key('reader-webtoon-canvas'),
      behavior: HitTestBehavior.translucent,
      onTapUp: (details) => _handleTapAt(details.localPosition, viewport),
      child: CustomScrollView(
        controller: _stripController,
        physics: const BouncingScrollPhysics(
          parent: AlwaysScrollableScrollPhysics(),
        ),
        slivers: [
          layout.sliver((context, span) {
            Widget tile = _ReaderImageTile(
              key: ValueKey(('session-strip', span.id)),
              page: span.page,
              reloadEpoch: _tokenReloadEpochs[span.page.imageToken] ?? 0,
              initialBytes: _peekCachedImage(span.page.imageToken),
              fit: BoxFit.fitWidth,
              onFrame: (_) => _onSessionFrame(span.chapter, span.page),
              imageBuilder: (image) => _stripImage(span.id, span.page, image),
              placeholderBuilder: (child) =>
                  _sessionStripPlaceholder(span, viewport, child),
              loader: ({bool forceRetry = false}) => _loadSessionPageImage(
                span.chapter,
                span.page,
                forceRetry: forceRetry,
              ),
            );
            if (sidePad > 0) {
              tile = Padding(
                padding: EdgeInsets.symmetric(horizontal: sidePad),
                child: tile,
              );
            }
            return tile;
          }),
        ],
      ),
    );
  }

  Widget _sessionStripPlaceholder(StripSpan span, Size viewport, Widget child) {
    if (span.height <= viewport.height) return child;
    return AnimatedBuilder(
      animation: _stripController,
      child: child,
      builder: (context, child) {
        final offset = _stripController.hasClients
            ? _stripController.offset
            : 0.0;
        return Stack(
          children: [
            Positioned(
              left: 0,
              right: 0,
              height: viewport.height,
              top: (offset - span.top).clamp(
                0.0,
                span.height - viewport.height,
              ),
              child: child!,
            ),
          ],
        );
      },
    );
  }

  Widget _buildWebtoonCanvas(
    JoveColors colors,
    List<PageEntry> pages,
    Size viewport,
    bool canPrev,
    bool canNext,
  ) {
    final manifest = _manifest!;
    final sidePad = viewport.width * (_effectiveWebtoonPadding / 100.0);
    final imgWidth = math.max(1.0, viewport.width - sidePad * 2);
    final gapHeight = _stripGap;
    final edges = <double>[0];
    for (final page in pages) {
      edges.add(edges.last + _heightForPage(page, imgWidth) + gapHeight);
    }
    _stripEdges = edges;
    return GestureDetector(
      key: const Key('reader-webtoon-canvas'),
      behavior: HitTestBehavior.translucent,
      onTapUp: (details) => _handleTapAt(details.localPosition, viewport),
      child: CustomScrollView(
        controller: _stripScroll,
        physics: const BouncingScrollPhysics(
          parent: AlwaysScrollableScrollPhysics(),
        ),
        slivers: [
          SliverVariedExtentList(
            itemExtentBuilder: (index, _) =>
                index < pages.length ? edges[index + 1] - edges[index] : null,
            delegate: _StripDelegate(edges, (context, index) {
              final page = pages[index];
              final id = stripPageId(manifest, page);
              Widget tile = _ReaderImageTile(
                key: ValueKey('strip-${page.imageToken}'),
                page: page,
                reloadEpoch: _tokenReloadEpochs[page.imageToken] ?? 0,
                fit: BoxFit.fitWidth,
                onFrame: _onFrame,
                imageBuilder: (image) => _stripImage(id, page, image),
                placeholderBuilder: (child) =>
                    _stripPlaceholder(page, viewport, child),
                loader: ({bool forceRetry = false}) =>
                    _loadPageImage(page, forceRetry: forceRetry),
              );
              if (sidePad > 0 || gapHeight > 0) {
                tile = Padding(
                  padding: EdgeInsets.fromLTRB(sidePad, 0, sidePad, gapHeight),
                  child: tile,
                );
              }
              return tile;
            }),
          ),
          SliverToBoxAdapter(
            child: _buildStripFooter(colors, canPrev, canNext),
          ),
        ],
      ),
    );
  }

  // 保留长图的真实占位高度，加载与重试控件只在当前可见的一屏内居中。
  Widget _stripPlaceholder(PageEntry page, Size viewport, Widget child) {
    final height = _stripHeight(page.index);
    if (height <= viewport.height) return child;
    final top = _stripEdges[page.index];
    return AnimatedBuilder(
      animation: _stripScroll,
      child: child,
      builder: (context, child) {
        final offset = _stripScroll.hasClients ? _stripScroll.offset : 0.0;
        return Stack(
          children: [
            Positioned(
              left: 0,
              right: 0,
              height: viewport.height,
              top: (offset - top).clamp(0.0, height - viewport.height),
              child: child!,
            ),
          ],
        );
      },
    );
  }

  Widget _buildStripFooter(JoveColors colors, bool canPrev, bool canNext) {
    return Padding(
      padding: EdgeInsets.fromLTRB(
        24,
        28,
        24,
        MediaQuery.paddingOf(context).bottom + 120,
      ),
      child: Column(
        children: [
          Text(
            '本话完 · ${_manifest?.chapterTitle ?? _currentChapter.title}',
            style: colors.badgeStyle(),
          ),
          const SizedBox(height: 14),
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              if (canPrev)
                FilledButton.tonal(
                  onPressed: () => unawaited(_loadChapter(_chapterIdx - 1)),
                  child: const Text('上一话'),
                ),
              if (canPrev && canNext) const SizedBox(width: 12),
              if (canNext)
                FilledButton(
                  key: const Key('reader-strip-next-chapter'),
                  onPressed: () => unawaited(_loadChapter(_chapterIdx + 1)),
                  style: FilledButton.styleFrom(
                    backgroundColor: colors.accent,
                    foregroundColor: colors.onAccent,
                  ),
                  child: const Text('继续下一话'),
                ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildPagedCanvas(
    JoveColors colors,
    List<PageEntry> pages,
    Size viewport,
  ) {
    final manifest = _manifest!;
    final chapters = _useReaderSession && _stripWindow != null
        ? _stripWindow!.chapters
        : <ChapterManifest>[manifest];
    final clampedIndex = _currentImageIndex.clamp(0, pages.length - 1);
    final initialPage = pages[clampedIndex];

    return PagedReaderView(
      controller: _pagedController,
      prefs: _bookPrefs,
      chapters: chapters,
      direction: _direction,
      initialPageId: pagedPageId(manifest, initialPage),
      initialSlotIndex: clampedIndex,
      initialRelativeOffset: _currentRelativeOffset,
      tapZoneMode: _effectiveTapZoneMode,
      doubleTapScale: 2.2,
      maxScale: 4.0,
      backgroundColor: _resolveReaderBg(colors),
      peekCachedBytes: (slot) => _peekCachedImage(slot.page.imageToken),
      aspectRatioOf: (slot) => _aspectOf(slot.page),
      reloadEpochOf: (slot) => _tokenReloadEpochs[slot.page.imageToken] ?? 0,
      retryButtonKeyBuilder: (slot) =>
          Key('reader-image-retry-${slot.indexInChapter}'),
      imageLoader: (slot, {bool forceRetry = false}) => _useReaderSession
          ? _loadSessionPageImage(
              slot.chapter,
              slot.page,
              forceRetry: forceRetry,
            )
          : _loadPageImage(slot.page, forceRetry: forceRetry),
      onPageFrame: (slot) {
        if (_useReaderSession) {
          _onSessionFrame(slot.chapter, slot.page);
        } else {
          _onFrame(slot.page);
        }
      },
      onSlotChanged: (slot) {
        _markUserScrolledOrPaged();
        _pagedAutoReadElapsedMs = 0;
        final prevManifest = _manifest;
        final chapterChanged =
            _useReaderSession &&
            prevManifest != null &&
            prevManifest.chapterKey != slot.chapter.chapterKey;
        if (chapterChanged) {
          final isForward =
              _chapterNeighbors[prevManifest.chapterKey]?.next ==
              slot.chapter.chapterKey;
          _pagedScrollDir = isForward ? 1 : -1;
          final lastId = prevManifest.pages.isEmpty
              ? null
              : stripPageId(prevManifest, prevManifest.pages.last);
          if (isForward &&
              !_autoScrolling &&
              lastId != null &&
              !_tocOpen &&
              !_settingsOpen &&
              _previewIndex == null &&
              _previewTarget == null &&
              _appLifecycleState == AppLifecycleState.resumed &&
              _paintedPages.contains(lastId) &&
              _bottomReachedPages.contains(lastId)) {
            final sender = _resolveMarkSender();
            final catalogCh = _resolveCatalogChapter(prevManifest);
            if (sender != null && catalogCh != null) {
              _evidence?.report(sender, catalogCh, true);
            }
          }
          final idx = widget.detail.chapters.indexWhere(
            (c) =>
                c.chapterKey == slot.chapter.chapterKey &&
                c.editionKey == slot.chapter.editionKey,
          );
          _showChapterFloatingPill(slot.chapter.chapterTitle);
          setState(() {
            if (idx >= 0) _chapterIdx = idx;
            _activeStripChapter = slot.chapter;
            _manifest = slot.chapter;
            _currentImageIndex = slot.indexInChapter;
            _currentRelativeOffset = 0.0;
            _pageZoomed = false;
            if (_previewIndex != null || _previewTarget != null) {
              _previewIndex = null;
              _previewTarget = null;
              _scrubCancelToken++;
            }
          });
        } else {
          _pagedScrollDir = slot.indexInChapter >= _currentImageIndex ? 1 : -1;
          setState(() {
            _currentImageIndex = slot.indexInChapter;
            _currentRelativeOffset = 0.0;
            _pageZoomed = false;
            if (_previewIndex != null || _previewTarget != null) {
              _previewIndex = null;
              _previewTarget = null;
              _scrubCancelToken++;
            }
          });
        }
        _scheduleCurrentBottomCheck();
        if (_useReaderSession) {
          _syncPagedSessionWindow();
        } else {
          _prefetchAround(slot.indexInChapter);
        }
        _scheduleSave();
      },
      onRelativeOffsetChanged: (slot, offset) {
        final activeManifest = _manifest;
        if (activeManifest == null ||
            slot.chapter.chapterKey != activeManifest.chapterKey ||
            slot.indexInChapter != _currentImageIndex ||
            _mode != ReadingMode.paged) {
          return;
        }
        if (offset > 0.02) {
          _markUserScrolledOrPaged();
        }
        _currentRelativeOffset = offset;
        _checkAndRecordPageBottom(slot.chapter, slot.page);
        _scheduleCurrentBottomCheck();
        _scheduleSave();
      },
      onZoomChanged: (zoomed) {
        if (_pageZoomed != zoomed) {
          setState(() => _pageZoomed = zoomed);
        }
      },
      onInterceptSingleTap: () {
        if (_longPressFired || _imageActionTarget != null) {
          _longPressFired = false;
          return true;
        }
        if (_menuLocked) return true;
        if (_tocOpen) {
          setState(() => _tocOpen = false);
          return true;
        }
        if (_settingsOpen) {
          setState(() => _settingsOpen = false);
          return true;
        }
        if (_autoScrolling && !_chromeVisible) {
          _toggleAutoScroll();
          _showReaderNotice('已暂停自动阅读');
          return true;
        }
        return false;
      },
      onCenterTap: () {
        if (_menuLocked || _imageActionTarget != null) return;
        if (_tocOpen) {
          setState(() => _tocOpen = false);
        } else if (_settingsOpen) {
          setState(() => _settingsOpen = false);
        } else if (_autoScrolling && !_chromeVisible) {
          _toggleAutoScroll();
          _showReaderNotice('已暂停自动阅读');
        } else {
          setState(() => _chromeVisible = !_chromeVisible);
        }
      },
      onBoundaryAttempt: _handlePagedBoundaryAttempt,
      onTransform: () {
        _evidence?.schedule();
        _scheduleCurrentBottomCheck();
      },
      pageDecorator: (slot, image) =>
          _evidence?.frame(stripPageId(slot.chapter, slot.page), image) ??
          image,
    );
  }
}

// Flutter 默认按首屏的平均高度猜测滚动范围，混排长短图时会提前截断续读位置。
class _StripDelegate extends SliverChildBuilderDelegate {
  _StripDelegate(List<double> edges, super.builder)
    : _extent = edges.last,
      super(childCount: edges.length - 1);

  final double _extent;

  @override
  double estimateMaxScrollOffset(
    int firstIndex,
    int lastIndex,
    double leadingScrollOffset,
    double trailingScrollOffset,
  ) => _extent;
}

class _ReaderImageTile extends StatefulWidget {
  const _ReaderImageTile({
    super.key,
    required this.page,
    this.reloadEpoch = 0,
    required this.fit,
    required this.loader,
    required this.onFrame,
    required this.placeholderBuilder,
    this.initialBytes,
    this.imageBuilder,
  });

  final PageEntry page;
  final int reloadEpoch;
  final Uint8List? initialBytes;
  final BoxFit fit;
  final Future<Uint8List> Function({bool forceRetry}) loader;
  final ValueChanged<PageEntry> onFrame;
  final Widget Function(Widget) placeholderBuilder;
  final Widget Function(Widget)? imageBuilder;

  @override
  State<_ReaderImageTile> createState() => _ReaderImageTileState();
}

class _ReaderImageTileState extends State<_ReaderImageTile> {
  Uint8List? _bytes;
  bool _hasFrame = false;
  String? _error;
  int _ticket = 0;

  @override
  void initState() {
    super.initState();
    if (widget.initialBytes != null) {
      _bytes = widget.initialBytes;
    } else {
      _fetch(forceRetry: false);
    }
  }

  @override
  void didUpdateWidget(covariant _ReaderImageTile oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.reloadEpoch != oldWidget.reloadEpoch) {
      _fetch(forceRetry: true);
    }
  }

  void _fetch({required bool forceRetry}) {
    final ticket = ++_ticket;
    setState(() {
      _bytes = null;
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
    if (_bytes != null) {
      return Image.memory(
        _bytes!,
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
              if (mounted && _hasFrame) widget.onFrame(widget.page);
            });
          }
          return widget.imageBuilder?.call(child) ?? child;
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
      color: colors.readerBackdrop,
      child: Center(
        child: Container(
          width: 76,
          height: 92,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: colors.raised.withValues(alpha: 0.28),
            borderRadius: BorderRadius.circular(14),
            border: Border.all(
              color: colors.hairline.withValues(alpha: 0.35),
              width: 0.8,
            ),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                '${widget.page.index + 1}',
                style: TextStyle(
                  fontSize: 20,
                  fontWeight: FontWeight.w700,
                  color: colors.subtle.withValues(alpha: 0.65),
                  fontFeatures: const <FontFeature>[
                    FontFeature.tabularFigures(),
                  ],
                ),
              ),
              const SizedBox(height: 8),
              SizedBox(
                width: 16,
                height: 16,
                child: CircularProgressIndicator(
                  strokeWidth: 1.8,
                  color: colors.subtle,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _errorPlaceholder(JoveColors colors, String reason) {
    return ColoredBox(
      color: colors.readerBackdrop,
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.broken_image_outlined, size: 28, color: colors.subtle),
            const SizedBox(height: 6),
            Text(
              '第 ${widget.page.index + 1} 图加载失败',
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
              key: Key('reader-image-retry-${widget.page.index}'),
              onPressed: () => _fetch(forceRetry: true),
              child: const Text('重试此图'),
            ),
          ],
        ),
      ),
    );
  }
}
