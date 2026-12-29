part of 'core_api.dart';

const _readerStatuses = <String>{
  'ok',
  'end',
  'offlineRequired',
  'disabled',
  'damaged',
  'unavailable',
};

const _anchorStatuses = <String>{'none', 'exact', 'confirm', 'protected'};

class ReaderResult {
  const ReaderResult({
    required this.readerId,
    required this.windowSeq,
    required this.localOnly,
    required this.status,
    this.anchorStatus = '',
    this.anchor,
    this.manifest,
    this.previousKey = '',
    this.nextKey = '',
  });

  final String readerId;
  final int windowSeq;
  final bool localOnly;
  final String status;
  final String anchorStatus;
  final ReadingAnchor? anchor;
  final ChapterManifest? manifest;
  final String previousKey;
  final String nextKey;
}

abstract interface class ReaderApi {
  Future<ReaderResult> open(
    MangaDetail detail,
    ChapterSummary chapter, {
    bool resume = false,
    bool localOnly = false,
  });

  Future<ReaderResult> window(
    String readerId,
    int windowSeq,
    ChapterManifest base, {
    required int first,
    required int last,
    int direction = 0,
    bool? nearEdge,
    ChapterSummary? target,
    bool allowOnline = false,
  });

  Future<Uint8List> image(
    String readerId,
    String imageToken, {
    bool prefetch = false,
    Future<void>? cancel,
  });

  Future<void> commit(
    String readerId,
    int seq,
    ReadingAnchor anchor, {
    bool confirm = false,
  });

  Future<void> mark(
    String readerId,
    MangaDetail detail,
    ChapterSummary chapter,
    String mode,
  );

  Future<void> close(String readerId);
}

class _LoopbackReader implements ReaderApi {
  _LoopbackReader(this.core);

  final LoopbackCoreApi core;
  int _openSeq = 0;

  @override
  Future<ReaderResult> open(
    MangaDetail detail,
    ChapterSummary chapter, {
    bool resume = false,
    bool localOnly = false,
  }) async {
    final data = await core._jsonRequest(
      'POST',
      '/v1/reader/open',
      body: <String, Object?>{
        'sourceId': detail.sourceId,
        'bookId': detail.bookId,
        'editionKey': chapter.editionKey,
        'chapterKey': chapter.chapterKey,
        'catalogRevision': detail.catalogRevision,
        'openSeq': ++_openSeq,
        'resume': resume,
        'localOnly': localOnly,
      },
    );
    return _parseOpenResult(
      data,
      detail: detail,
      chapter: chapter,
      resume: resume,
      requestedLocalOnly: localOnly,
    );
  }

  @override
  Future<ReaderResult> window(
    String readerId,
    int windowSeq,
    ChapterManifest base, {
    required int first,
    required int last,
    int direction = 0,
    bool? nearEdge,
    ChapterSummary? target,
    bool allowOnline = false,
  }) async {
    if (readerId.trim().isEmpty || windowSeq <= 0) {
      throw const FormatException('无效的阅读窗口请求');
    }
    final explicit = target != null;
    final effectiveDirection = explicit ? 0 : direction;
    final effectiveNearEdge = explicit
        ? false
        : (nearEdge ?? (effectiveDirection != 0));
    final data = await core._jsonRequest(
      'POST',
      '/v1/reader/window',
      body: <String, Object?>{
        'readerId': readerId,
        'windowSeq': windowSeq,
        'chapterKey': base.chapterKey,
        'manifestRevision': base.revision,
        'first': first,
        'last': last,
        'direction': effectiveDirection,
        'nearEdge': effectiveNearEdge,
        'allowOnline': allowOnline,
        if (target != null) ...<String, Object?>{
          'targetEditionKey': target.editionKey,
          'targetChapterKey': target.chapterKey,
        },
      },
    );
    return _parseWindowResult(
      data,
      expectedReaderId: readerId,
      expectedWindowSeq: windowSeq,
      base: base,
      expectManifest:
          explicit || (effectiveNearEdge && effectiveDirection != 0),
      target: target,
    );
  }

  @override
  Future<Uint8List> image(
    String readerId,
    String imageToken, {
    bool prefetch = false,
    Future<void>? cancel,
  }) {
    if (readerId.trim().isEmpty || imageToken.trim().isEmpty) {
      throw const FormatException('无效的阅读图片请求');
    }
    return core._bytesRequest('/v1/image', <String, String>{
      'readerId': readerId,
      'token': imageToken,
      if (prefetch) 'prefetch': '1',
    }, cancel: cancel);
  }

  @override
  Future<void> commit(
    String readerId,
    int seq,
    ReadingAnchor anchor, {
    bool confirm = false,
  }) async {
    if (ReadingPolicy.incognito(core)) return;
    if (readerId.trim().isEmpty ||
        seq <= 0 ||
        anchor.schemaVersion != 2 ||
        anchor.manifestRevision.trim().isEmpty ||
        anchor.imageId.trim().isEmpty ||
        anchor.imageIndex < 0 ||
        anchor.imageIndex >= anchor.totalInChapter ||
        !anchor.relativeOffset.isFinite ||
        anchor.relativeOffset < 0 ||
        anchor.relativeOffset > 1) {
      throw const FormatException('无效的阅读位置提交');
    }
    final receipt = await core._jsonRequest(
      'POST',
      '/v1/reader/commit',
      body: <String, Object?>{
        'readerId': readerId,
        'seq': seq,
        'manifestRevision': anchor.manifestRevision,
        'anchor': anchor.toJson(),
        'confirm': confirm,
      },
    );
    if (receipt['readerId'] != readerId ||
        receipt['seq'] is! int ||
        receipt['seq'] != seq) {
      throw const FormatException('阅读进度保存回执不符');
    }
  }

  @override
  Future<void> mark(
    String readerId,
    MangaDetail detail,
    ChapterSummary chapter,
    String mode,
  ) {
    if (readerId.trim().isEmpty ||
        (mode != 'autoProgress' && mode != 'autoRead')) {
      throw const FormatException('无效的自动读标请求');
    }
    if (core.library == null) {
      return Future<void>.error(const LibraryConflict());
    }
    return core._library.mark(
      detail,
      <ChapterSummary>[chapter],
      mode,
      readerId: readerId,
    );
  }

  @override
  Future<void> close(String readerId) async {
    if (readerId.trim().isEmpty) {
      throw const FormatException('无效的阅读关闭请求');
    }
    final receipt = await core._jsonRequest(
      'POST',
      '/v1/reader/close',
      body: <String, Object?>{'readerId': readerId},
    );
    if (receipt['ok'] != true) {
      throw const FormatException('关闭阅读会话回执无效');
    }
  }

  ReaderResult _parseOpenResult(
    Map<String, Object?> data, {
    required MangaDetail detail,
    required ChapterSummary chapter,
    required bool resume,
    required bool requestedLocalOnly,
  }) {
    final readerId = data['readerId'];
    final windowSeq = data['windowSeq'];
    final localOnly = data['localOnly'];
    final status = data['status'];
    if (readerId is! String ||
        windowSeq is! int ||
        windowSeq != 0 ||
        localOnly is! bool ||
        status is! String ||
        !_readerStatuses.contains(status)) {
      throw const FormatException('打开阅读会话回包格式错误');
    }
    if (requestedLocalOnly && !localOnly) {
      throw const FormatException('离线阅读会话不得擅自解除离线约束');
    }
    final rawAnchorStatus = data['anchorStatus'];
    final anchorStatus = rawAnchorStatus is String ? rawAnchorStatus : '';
    if (rawAnchorStatus != null && rawAnchorStatus is! String) {
      throw const FormatException('续读状态字段类型错误');
    }

    if (status != 'ok') {
      if (readerId.isNotEmpty || data['manifest'] != null) {
        throw const FormatException('未成功打开的阅读会话不得签发句柄或清单');
      }
      if (anchorStatus.isNotEmpty && !_anchorStatuses.contains(anchorStatus)) {
        throw const FormatException('未知的续读保护状态');
      }
      return ReaderResult(
        readerId: '',
        windowSeq: 0,
        localOnly: localOnly,
        status: status,
        anchorStatus: anchorStatus,
      );
    }

    if (readerId.trim().isEmpty ||
        !_anchorStatuses.contains(anchorStatus) ||
        data['manifest'] is! Map<String, Object?>) {
      throw const FormatException('打开阅读会话缺少会话号、保护状态或清单');
    }
    final manifest = ChapterManifest.fromJson(
      data['manifest']! as Map<String, Object?>,
    );
    _validateManifest(
      manifest,
      sourceId: detail.sourceId,
      bookId: detail.bookId,
      bookKey: detail.bookKey,
      editionKey: chapter.editionKey,
      chapterKey: chapter.chapterKey,
      localOnly: localOnly,
    );

    final rawAnchor = data['anchor'];
    ReadingAnchor? anchor;
    if (rawAnchor != null) {
      if (rawAnchor is! Map<String, Object?>) {
        throw const FormatException('续读位置格式错误');
      }
      anchor = _parseCheckedAnchor(rawAnchor);
    }

    switch (anchorStatus) {
      case 'none':
      case 'protected':
        if (anchor != null) {
          throw const FormatException('无续读或受保护状态不应附带锚点');
        }
      case 'confirm':
        if (anchor == null ||
            anchor.resolveChapter(detail)?.chapterKey != chapter.chapterKey ||
            anchor.resolveChapter(detail)?.editionKey != chapter.editionKey) {
          throw const FormatException('待确认位置与目标版本或章节不符');
        }
      case 'exact':
        if (!resume ||
            anchor == null ||
            anchor.schemaVersion != 2 ||
            anchor.manifestRevision != manifest.revision ||
            anchor.resolveChapter(detail)?.chapterKey != chapter.chapterKey ||
            anchor.resolveChapter(detail)?.editionKey != chapter.editionKey ||
            anchor.totalInChapter != manifest.pages.length ||
            anchor.imageIndex < 0 ||
            anchor.imageIndex >= manifest.pages.length ||
            anchor.imageId != manifest.pages[anchor.imageIndex].imageId) {
          throw const FormatException('精确续读位置未能通过清单身份核验');
        }
    }

    return ReaderResult(
      readerId: readerId,
      windowSeq: 0,
      localOnly: localOnly,
      status: status,
      anchorStatus: anchorStatus,
      anchor: anchor,
      manifest: manifest,
      previousKey: _optionalString(data, 'previousKey'),
      nextKey: _optionalString(data, 'nextKey'),
    );
  }

  ReaderResult _parseWindowResult(
    Map<String, Object?> data, {
    required String expectedReaderId,
    required int expectedWindowSeq,
    required ChapterManifest base,
    required bool expectManifest,
    required ChapterSummary? target,
  }) {
    final readerId = data['readerId'];
    final windowSeq = data['windowSeq'];
    final localOnly = data['localOnly'];
    final status = data['status'];
    if (readerId != expectedReaderId ||
        windowSeq is! int ||
        windowSeq != expectedWindowSeq ||
        localOnly is! bool ||
        status is! String ||
        !_readerStatuses.contains(status)) {
      throw const FormatException('阅读窗口回包会话或序号不符');
    }

    ChapterManifest? manifest;
    final rawManifest = data['manifest'];
    if (status == 'ok' && expectManifest && rawManifest == null) {
      throw const FormatException('阅读窗口缺少请求的目标清单');
    }
    if (status != 'ok' && rawManifest != null) {
      throw const FormatException('非就绪窗口状态不应附带清单');
    }
    if (rawManifest != null) {
      if (rawManifest is! Map<String, Object?>) {
        throw const FormatException('阅读窗口清单格式错误');
      }
      manifest = ChapterManifest.fromJson(rawManifest);
      final expectedChapterKey = target?.chapterKey ?? '';
      if (target == null &&
          (manifest.chapterKey.isEmpty ||
              manifest.chapterKey == base.chapterKey)) {
        throw const FormatException('邻章清单不能重复当前章或缺失章键');
      }
      _validateManifest(
        manifest,
        sourceId: base.sourceId,
        bookId: base.bookId,
        bookKey: base.bookKey,
        editionKey: target?.editionKey ?? base.editionKey,
        chapterKey: expectedChapterKey,
        localOnly: localOnly,
      );
    }

    return ReaderResult(
      readerId: readerId as String,
      windowSeq: windowSeq,
      localOnly: localOnly,
      status: status,
      manifest: manifest,
      previousKey: _optionalString(data, 'previousKey'),
      nextKey: _optionalString(data, 'nextKey'),
    );
  }

  static void _validateManifest(
    ChapterManifest manifest, {
    required String sourceId,
    required String bookId,
    required String bookKey,
    required String editionKey,
    required String chapterKey,
    required bool localOnly,
  }) {
    if (manifest.sourceId != sourceId ||
        manifest.bookId != bookId ||
        (bookKey.isNotEmpty && manifest.bookKey != bookKey) ||
        manifest.editionKey != editionKey ||
        (chapterKey.isNotEmpty && manifest.chapterKey != chapterKey) ||
        manifest.revision.trim().isEmpty ||
        manifest.pages.isEmpty) {
      throw const FormatException('阅读清单版本或章节身份不符');
    }
    if (localOnly && !manifest.offline) {
      throw const FormatException('离线约束下不得返回在线清单');
    }
  }

  static ReadingAnchor _parseCheckedAnchor(Map<String, Object?> raw) {
    final offset = raw['relativeOffset'];
    final index = raw['imageIndex'];
    final total = raw['totalInChapter'];
    if (offset is! num ||
        !offset.toDouble().isFinite ||
        offset < 0 ||
        offset > 1 ||
        index is! int ||
        index < 0 ||
        total is! int ||
        total < 0) {
      throw const FormatException('续读位置数值越界');
    }
    return ReadingAnchor.fromJson(raw);
  }

  static String _optionalString(Map<String, Object?> data, String key) {
    final value = data[key];
    if (value == null) return '';
    if (value is! String) throw FormatException('字段 $key 类型错误');
    return value;
  }
}
