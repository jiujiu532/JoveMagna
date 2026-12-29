import 'package:flutter/foundation.dart';

enum ReadingMode {
  webtoon,
  paged;

  String get wire => name;

  String get label => this == ReadingMode.webtoon ? '条漫' : '页漫';

  static ReadingMode fromWire(String? value) =>
      value == 'paged' ? ReadingMode.paged : ReadingMode.webtoon;
}

enum ReadingDirection {
  vertical,
  rtl,
  ltr;

  String get wire => name;

  String get label => switch (this) {
    ReadingDirection.vertical => '纵向连续',
    ReadingDirection.rtl => '从右到左',
    ReadingDirection.ltr => '从左到右',
  };

  static ReadingDirection fromWire(String? value) => switch (value) {
    'rtl' => ReadingDirection.rtl,
    'ltr' => ReadingDirection.ltr,
    _ => ReadingDirection.vertical,
  };
}

@immutable
class SourceDescriptor {
  const SourceDescriptor({
    required this.id,
    required this.name,
    required this.baseUrl,
    required this.icon,
    required this.enabled,
    required this.kind,
    required this.defaultMode,
    this.operations = const {},
  });

  final Set<String> operations;
  final String id;
  final String name;
  final String baseUrl;
  final String icon;
  final bool enabled;
  final String kind;
  final ReadingMode defaultMode;

  factory SourceDescriptor.fromJson(Map<String, Object?> json) =>
      SourceDescriptor(
        id: json['id'] as String? ?? '',
        name: json['name'] as String? ?? '',
        baseUrl: json['baseUrl'] as String? ?? '',
        icon: json['icon'] as String? ?? '',
        enabled: json['enabled'] as bool? ?? true,
        kind: json['kind'] as String? ?? 'general',
        operations: _stringList(json['operations']).toSet(),
        defaultMode: ReadingMode.fromWire(json['defaultMode'] as String?),
      );
}

@immutable
class SourceProbeResult {
  const SourceProbeResult({
    required this.sourceId,
    required this.ok,
    required this.latencyMs,
    this.status = 0,
    this.error = '',
  });

  final String sourceId;
  final bool ok;
  final int latencyMs;
  final int status;
  final String error;

  factory SourceProbeResult.fromJson(Map<String, Object?> json) =>
      SourceProbeResult(
        sourceId: json['sourceId'] as String? ?? '',
        ok: json['ok'] as bool? ?? false,
        latencyMs: (json['latencyMs'] as num?)?.toInt() ?? 0,
        status: (json['status'] as num?)?.toInt() ?? 0,
        error: json['error'] as String? ?? '',
      );
}

@immutable
class MangaSummary {
  const MangaSummary({
    required this.sourceId,
    required this.bookId,
    required this.bookKey,
    required this.title,
    required this.coverUrl,
    this.altCoverUrl = '',
    this.authors = const <String>[],
    this.tags = const <String>[],
    required this.defaultMode,
  });

  final String sourceId;
  final String bookId;
  final String bookKey;
  final String title;
  final String coverUrl;
  final String altCoverUrl;
  final List<String> authors;
  final List<String> tags;
  final ReadingMode defaultMode;

  factory MangaSummary.fromJson(Map<String, Object?> json) => MangaSummary(
    sourceId: json['sourceId'] as String? ?? '',
    bookId: json['bookId'] as String? ?? '',
    bookKey: json['bookKey'] as String? ?? '',
    title: json['title'] as String? ?? '',
    coverUrl: json['coverUrl'] as String? ?? '',
    altCoverUrl: json['altCoverUrl'] as String? ?? '',
    authors: _stringList(json['authors']),
    tags: _stringList(json['tags']),
    defaultMode: ReadingMode.fromWire(json['defaultMode'] as String?),
  );
}

@immutable
class SourceSearchStatus {
  const SourceSearchStatus({
    required this.sourceId,
    required this.ok,
    required this.count,
    required this.latencyMs,
    this.error = '',
  });

  final String sourceId;
  final bool ok;
  final int count;
  final int latencyMs;
  final String error;

  factory SourceSearchStatus.fromJson(Map<String, Object?> json) =>
      SourceSearchStatus(
        sourceId: json['sourceId'] as String? ?? '',
        ok: json['ok'] as bool? ?? false,
        count: (json['count'] as num?)?.toInt() ?? 0,
        latencyMs: (json['latencyMs'] as num?)?.toInt() ?? 0,
        error: json['error'] as String? ?? '',
      );
}

@immutable
class DiscoverResponse {
  const DiscoverResponse({
    required this.sourceId,
    required this.kind,
    required this.page,
    required this.items,
    this.errors = const <String>[],
  });

  final String sourceId;
  final String kind;
  final int page;
  final List<MangaSummary> items;
  final List<String> errors;

  factory DiscoverResponse.fromJson(Map<String, Object?> json) =>
      DiscoverResponse(
        sourceId: json['sourceId'] as String? ?? 'all',
        kind: json['kind'] as String? ?? 'popular',
        page: (json['page'] as num?)?.toInt() ?? 1,
        items: _objectList(json['items']).map(MangaSummary.fromJson).toList(),
        errors: _stringList(json['errors']),
      );
}

@immutable
class SearchResponse {
  const SearchResponse({
    required this.query,
    required this.page,
    required this.items,
    required this.sourceResults,
  });

  final String query;
  final int page;
  final List<MangaSummary> items;
  final List<SourceSearchStatus> sourceResults;

  factory SearchResponse.fromJson(Map<String, Object?> json) => SearchResponse(
    query: json['query'] as String? ?? '',
    page: (json['page'] as num?)?.toInt() ?? 1,
    items: _objectList(json['items']).map(MangaSummary.fromJson).toList(),
    sourceResults: _objectList(json['sourceResults'])
        .map(SourceSearchStatus.fromJson)
        .toList(),
  );
}

@immutable
class ChapterSummary {
  const ChapterSummary({
    required this.id,
    required this.index,
    required this.title,
    this.date = '',
    this.downloaded = false,
    this.offlinePages = 0,
    this.chapterKey = '',
    this.editionKey = '',
    this.readState = 'unread',
    this.bookmarked = false,
    this.missing = false,
    this.damaged = false,
    this.markRevision = 0,
  });

  final String id;
  final int index;
  final String title;
  final String date;
  final bool downloaded;
  final int offlinePages;
  final String chapterKey;
  final String editionKey;
  final String readState;
  final bool bookmarked;
  final bool missing;
  final bool damaged;
  final int markRevision;

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'index': index,
    'title': title,
    'date': date,
    if (chapterKey.isNotEmpty) 'chapterKey': chapterKey,
    if (editionKey.isNotEmpty) 'editionKey': editionKey,
  };

  factory ChapterSummary.fromJson(
    Map<String, Object?> json, {
    bool marksUnavailable = false,
  }) => ChapterSummary(
    id: json['id'] as String? ?? '',
    index: (json['index'] as num?)?.toInt() ?? 0,
    title: json['title'] as String? ?? '',
    date: json['date'] as String? ?? '',
    downloaded: json['downloaded'] as bool? ?? false,
    offlinePages: (json['offlinePages'] as num?)?.toInt() ?? 0,
    chapterKey: json['chapterKey'] as String? ?? '',
    editionKey: json['editionKey'] as String? ?? '',
    readState: marksUnavailable ? '' : json['readState'] as String? ?? 'unread',
    bookmarked: json['bookmarked'] as bool? ?? false,
    missing: json['missing'] as bool? ?? false,
    damaged: json['damaged'] as bool? ?? false,
    markRevision: (json['markRevision'] as num?)?.toInt() ?? 0,
  );
}

@immutable
class ReadingAnchor {
  const ReadingAnchor({
    this.schemaVersion = 1,
    this.manifestRevision = '',
    required this.bookKey,
    required this.sourceId,
    required this.bookId,
    required this.chapterId,
    required this.chapterTitle,
    this.editionKey = '',
    this.chapterKey = '',
    required this.imageId,
    required this.imageIndex,
    required this.totalInChapter,
    required this.relativeOffset,
    this.viewportAnchor = 0.5,
    required this.readingMode,
    required this.direction,
    required this.updatedAtMs,
  });

  final int schemaVersion;
  final String manifestRevision;
  final String bookKey;
  final String sourceId;
  final String bookId;
  final String chapterId;
  final String chapterTitle;
  final String editionKey;
  final String chapterKey;
  final String imageId;
  final int imageIndex;
  final int totalInChapter;
  final double relativeOffset;
  final double viewportAnchor;
  final ReadingMode readingMode;
  final ReadingDirection direction;
  final int updatedAtMs;

  // 与 Go 的 editionLabel 一致。旧锚点只允许唯一可读、且未改变明示版本的章节。
  static final _raw = RegExp(
    r'(?:^|[^a-z])raws?(?:$|[^a-z])',
    caseSensitive: false,
  );
  static final _chapterNumber = RegExp(r'第?\d+(?:\.\d+)?\s*[话話章回卷]');
  static final _translation = RegExp(
    r'([^\s\[\]【】()（）:：/]*(?:汉化组|漢化組|翻译组|翻譯組|译本|譯本|译组|譯組|汉化版|漢化版|简中版|繁中版))'
    r'(?:\s*[:：]\s*)?([^\s\[\]【】()（）:：/]*)',
  );
  String _edition(String title) {
    if (_raw.hasMatch(chapterId) || _raw.hasMatch(title)) return 'raw';
    final label = title.replaceAll(_chapterNumber, ' ');
    final parts = _translation.firstMatch(label);
    return parts == null ? '' : '${parts[1]}${parts[2]}'.toLowerCase();
  }

  ChapterSummary? resolveChapter(MangaDetail detail) {
    if ((schemaVersion != 1 && schemaVersion != 2) ||
        (schemaVersion == 2 && (chapterKey.isEmpty || editionKey.isEmpty)) ||
        bookKey != detail.bookKey ||
        sourceId != detail.sourceId ||
        bookId != detail.bookId ||
        chapterId.isEmpty) {
      return null;
    }
    return detail.chapters.where((c) {
      if (c.id != chapterId || (c.missing && !c.downloaded)) return false;
      if (chapterKey.isNotEmpty || editionKey.isNotEmpty) {
        return chapterKey.isNotEmpty &&
            editionKey.isNotEmpty &&
            c.chapterKey == chapterKey &&
            c.editionKey == editionKey;
      }
      // 新核心只在旧副本能证明位置时补齐双键；未经证明的旧位置不能认领新版。
      return c.chapterKey.isEmpty &&
          c.editionKey.isEmpty &&
          _edition(chapterTitle) == _edition(c.title);
    }).singleOrNull;
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'schemaVersion': schemaVersion,
    if (manifestRevision.isNotEmpty) 'manifestRevision': manifestRevision,
    'bookKey': bookKey,
    'sourceId': sourceId,
    'bookId': bookId,
    'chapterId': chapterId,
    'chapterTitle': chapterTitle,
    if (editionKey.isNotEmpty) 'editionKey': editionKey,
    if (chapterKey.isNotEmpty) 'chapterKey': chapterKey,
    'imageId': imageId,
    'imageIndex': imageIndex,
    'totalInChapter': totalInChapter,
    'relativeOffset': relativeOffset.clamp(0.0, 1.0),
    'viewportAnchor': viewportAnchor.clamp(0.0, 1.0),
    'readingMode': readingMode.wire,
    'direction': direction.wire,
    'updatedAtMs': updatedAtMs,
  };

  factory ReadingAnchor.fromJson(Map<String, Object?> json) => ReadingAnchor(
    schemaVersion: json['schemaVersion'] as int? ?? 1,
    manifestRevision: json['manifestRevision'] as String? ?? '',
    bookKey: json['bookKey'] as String? ?? '',
    sourceId: json['sourceId'] as String? ?? '',
    bookId: json['bookId'] as String? ?? '',
    chapterId: json['chapterId'] as String? ?? '',
    chapterTitle: json['chapterTitle'] as String? ?? '',
    editionKey: json['editionKey'] as String? ?? '',
    chapterKey: json['chapterKey'] as String? ?? '',
    imageId: json['imageId'] as String? ?? '',
    imageIndex: (json['imageIndex'] as num?)?.toInt() ?? 0,
    totalInChapter: (json['totalInChapter'] as num?)?.toInt() ?? 0,
    relativeOffset: ((json['relativeOffset'] as num?)?.toDouble() ?? 0.0).clamp(
      0.0,
      1.0,
    ),
    viewportAnchor: ((json['viewportAnchor'] as num?)?.toDouble() ?? 0.5).clamp(
      0.0,
      1.0,
    ),
    readingMode: ReadingMode.fromWire(json['readingMode'] as String?),
    direction: ReadingDirection.fromWire(json['direction'] as String?),
    updatedAtMs: (json['updatedAtMs'] as num?)?.toInt() ?? 0,
  );
}

@immutable
class MangaDetail {
  const MangaDetail({
    required this.sourceId,
    required this.bookId,
    required this.bookKey,
    required this.title,
    required this.coverUrl,
    this.altCoverUrl = '',
    this.description = '',
    this.authors = const <String>[],
    this.tags = const <String>[],
    required this.defaultMode,
    required this.chapters,
    this.inShelf = false,
    this.shelfCategory = '',
    this.fromOffline = false,
    this.warning = '',
    this.anchor,
    this.categories = const [],
    this.catalogRevision = '',
    this.stateRevision = 0,
    this.marksUnavailable = false,
    this.readerPrefs,
    this.originals = const <String>[],
    this.characters = const <String>[],
    this.likes = '',
    this.views = '',
    this.pubDate = '',
    this.updateDate = '',
    this.pageCount = 0,
    this.commentCount = 0,
  });

  final bool marksUnavailable;
  final List<String> categories;
  final String catalogRevision;
  final int stateRevision;

  final String sourceId;
  final String bookId;
  final String bookKey;
  final String title;
  final String coverUrl;
  final String altCoverUrl;
  final String description;
  final List<String> authors;
  final List<String> tags;
  final List<String> originals;
  final List<String> characters;
  final String likes;
  final String views;
  final String pubDate;
  final String updateDate;
  final int pageCount;
  final int commentCount;
  final ReadingMode defaultMode;
  final List<ChapterSummary> chapters;
  final bool inShelf;
  final String shelfCategory;
  final bool fromOffline;
  final String warning;
  final ReadingAnchor? anchor;
  final BookReaderPrefs? readerPrefs;

  MangaDetail copyWith({
    bool? inShelf,
    String? shelfCategory,
    ReadingAnchor? anchor,
    List<ChapterSummary>? chapters,
    bool? fromOffline,
    String? warning,
    BookReaderPrefs? readerPrefs,
  }) => MangaDetail(
    categories: categories,
    catalogRevision: catalogRevision,
    stateRevision: stateRevision,
    marksUnavailable: marksUnavailable,
    sourceId: sourceId,
    bookId: bookId,
    bookKey: bookKey,
    title: title,
    coverUrl: coverUrl,
    altCoverUrl: altCoverUrl,
    description: description,
    authors: authors,
    tags: tags,
    originals: originals,
    characters: characters,
    likes: likes,
    views: views,
    pubDate: pubDate,
    updateDate: updateDate,
    pageCount: pageCount,
    commentCount: commentCount,
    defaultMode: defaultMode,
    chapters: chapters ?? this.chapters,
    inShelf: inShelf ?? this.inShelf,
    shelfCategory: shelfCategory ?? this.shelfCategory,
    fromOffline: fromOffline ?? this.fromOffline,
    warning: warning ?? this.warning,
    anchor: anchor ?? this.anchor,
    readerPrefs: readerPrefs ?? this.readerPrefs,
  );

  factory MangaDetail.fromJson(Map<String, Object?> json) => MangaDetail(
    categories: _stringList(json['categories']),
    catalogRevision: json['catalogRevision'] as String? ?? '',
    stateRevision: (json['stateRevision'] as num?)?.toInt() ?? 0,
    marksUnavailable: json['marksUnavailable'] as bool? ?? false,
    sourceId: json['sourceId'] as String? ?? '',
    bookId: json['bookId'] as String? ?? '',
    bookKey: json['bookKey'] as String? ?? '',
    title: json['title'] as String? ?? '',
    coverUrl: json['coverUrl'] as String? ?? '',
    altCoverUrl: json['altCoverUrl'] as String? ?? '',
    description: json['description'] as String? ?? '',
    authors: _stringList(json['authors']),
    tags: _stringList(json['tags']),
    originals: _stringList(json['originals']),
    characters: _stringList(json['characters']),
    likes: json['likes'] as String? ?? '',
    views: json['views'] as String? ?? '',
    pubDate: json['pubDate'] as String? ?? '',
    updateDate: json['updateDate'] as String? ?? '',
    pageCount: (json['pageCount'] as num?)?.toInt() ?? 0,
    commentCount: (json['commentCount'] as num?)?.toInt() ?? 0,
    defaultMode: ReadingMode.fromWire(json['defaultMode'] as String?),
    chapters: _objectList(json['chapters'])
        .map(
          (row) => ChapterSummary.fromJson(
            row,
            marksUnavailable: json['marksUnavailable'] == true,
          ),
        )
        .toList(),
    inShelf: json['inShelf'] as bool? ?? false,
    shelfCategory: json['shelfCategory'] as String? ?? '',
    fromOffline: json['fromOffline'] as bool? ?? false,
    warning: json['warning'] as String? ?? '',
    anchor: json['anchor'] is Map<String, Object?>
        ? ReadingAnchor.fromJson(json['anchor']! as Map<String, Object?>)
        : null,
    readerPrefs: json['readerPrefs'] is Map
        ? BookReaderPrefs.fromJson(
            (json['readerPrefs']! as Map).cast<String, Object?>(),
          )
        : null,
  );
}

@immutable
class PageEntry {
  const PageEntry({
    required this.imageId,
    required this.index,
    required this.width,
    required this.height,
    required this.imageToken,
    required this.offlineReady,
  });

  final String imageId;
  final int index;
  final int width;
  final int height;
  final String imageToken;
  final bool offlineReady;

  bool get hasKnownSize => width > 0 && height > 0;

  factory PageEntry.fromJson(Map<String, Object?> json) => PageEntry(
    imageId: json['imageId'] as String? ?? '',
    index: (json['index'] as num?)?.toInt() ?? 0,
    width: (json['width'] as num?)?.toInt() ?? 0,
    height: (json['height'] as num?)?.toInt() ?? 0,
    imageToken: json['imageToken'] as String? ?? '',
    offlineReady: json['offlineReady'] as bool? ?? false,
  );
}

@immutable
class ChapterManifest {
  const ChapterManifest({
    required this.sourceId,
    required this.bookId,
    required this.bookKey,
    required this.chapterId,
    required this.chapterTitle,
    this.editionKey = '',
    this.chapterKey = '',
    required this.revision,
    required this.offline,
    required this.pages,
  });

  final String sourceId;
  final String bookId;
  final String bookKey;
  final String chapterId;
  final String chapterTitle;
  final String editionKey;
  final String chapterKey;
  final String revision;
  final bool offline;
  final List<PageEntry> pages;

  factory ChapterManifest.fromJson(Map<String, Object?> json) =>
      ChapterManifest(
        sourceId: json['sourceId'] as String? ?? '',
        bookId: json['bookId'] as String? ?? '',
        bookKey: json['bookKey'] as String? ?? '',
        chapterId: json['chapterId'] as String? ?? '',
        chapterTitle: json['chapterTitle'] as String? ?? '',
        editionKey: json['editionKey'] as String? ?? '',
        chapterKey: json['chapterKey'] as String? ?? '',
        revision: json['revision'] as String? ?? '',
        offline: json['offline'] as bool? ?? false,
        pages: _objectList(json['pages']).map(PageEntry.fromJson).toList(),
      );
}

@immutable
class ShelfEntry {
  const ShelfEntry({
    required this.bookKey,
    required this.sourceId,
    required this.bookId,
    required this.title,
    required this.coverUrl,
    this.altCoverUrl = '',
    this.authors = const <String>[],
    this.tags = const <String>[],
    required this.defaultMode,
    this.category = '默认',
    this.categories = const <String>[],
    this.addedAtMs = 0,
    this.downloadedChapters = 0,
    this.following = false,
    this.autoDownload = false,
    this.unreadCount,
    this.newlyAddedCount = 0,
    this.unviewedAddedCount = 0,
    this.anchor,
  });

  final bool following;
  final bool autoDownload;
  final int? unreadCount;
  final int newlyAddedCount;
  final int unviewedAddedCount;
  final String bookKey;
  final String sourceId;
  final String bookId;
  final String title;
  final String coverUrl;
  final String altCoverUrl;
  final List<String> authors;
  final List<String> tags;
  final ReadingMode defaultMode;
  final String category;
  final List<String> categories;
  final int addedAtMs;
  final int downloadedChapters;
  final ReadingAnchor? anchor;

  /// 归一化有效分类列表：多分类非空时取 `categories`，否则回退单值 `category`（空值兜底「默认」）。
  List<String> get effectiveCategories {
    if (categories.isNotEmpty) return categories;
    final primary = category.trim().isEmpty ? '默认' : category.trim();
    return <String>[primary];
  }

  bool belongsToCategory(String target) => effectiveCategories.contains(target);

  ShelfEntry copyWith({
    String? bookKey,
    String? sourceId,
    String? bookId,
    String? title,
    String? coverUrl,
    String? altCoverUrl,
    List<String>? authors,
    List<String>? tags,
    ReadingMode? defaultMode,
    String? category,
    List<String>? categories,
    int? addedAtMs,
    int? downloadedChapters,
    bool? following,
    bool? autoDownload,
    int? unreadCount,
    int? newlyAddedCount,
    int? unviewedAddedCount,
    ReadingAnchor? anchor,
  }) {
    final nextCategories = categories ?? this.categories;
    final nextPrimary =
        category ??
        (nextCategories.isNotEmpty ? nextCategories.first : this.category);
    return ShelfEntry(
      bookKey: bookKey ?? this.bookKey,
      sourceId: sourceId ?? this.sourceId,
      bookId: bookId ?? this.bookId,
      title: title ?? this.title,
      coverUrl: coverUrl ?? this.coverUrl,
      altCoverUrl: altCoverUrl ?? this.altCoverUrl,
      authors: authors ?? this.authors,
      tags: tags ?? this.tags,
      defaultMode: defaultMode ?? this.defaultMode,
      category: nextPrimary,
      categories: nextCategories,
      addedAtMs: addedAtMs ?? this.addedAtMs,
      downloadedChapters: downloadedChapters ?? this.downloadedChapters,
      following: following ?? this.following,
      autoDownload: autoDownload ?? this.autoDownload,
      unreadCount: unreadCount ?? this.unreadCount,
      newlyAddedCount: newlyAddedCount ?? this.newlyAddedCount,
      unviewedAddedCount: unviewedAddedCount ?? this.unviewedAddedCount,
      anchor: anchor ?? this.anchor,
    );
  }

  Map<String, Object?> toJson() {
    final cats = effectiveCategories;
    return <String, Object?>{
      'bookKey': bookKey,
      'sourceId': sourceId,
      'bookId': bookId,
      'title': title,
      'coverUrl': coverUrl,
      'altCoverUrl': altCoverUrl,
      'authors': authors,
      'tags': tags,
      'defaultMode': defaultMode.wire,
      'category': cats.first,
      'categories': cats,
      'addedAtMs': addedAtMs,
      if (autoDownload) 'autoDownload': true,
    };
  }

  MangaSummary get summary => MangaSummary(
    sourceId: sourceId,
    bookId: bookId,
    bookKey: bookKey,
    title: title,
    coverUrl: coverUrl,
    altCoverUrl: altCoverUrl,
    authors: authors,
    tags: tags,
    defaultMode: defaultMode,
  );

  static List<String> normalizeCategories(
    Iterable<String> raw, {
    String fallback = '',
  }) {
    final out = <String>[];
    final seen = <String>{};
    for (final item in raw) {
      final clean = item.trim();
      if (clean.isNotEmpty && seen.add(clean)) {
        out.add(clean);
      }
    }
    if (out.isEmpty) {
      final fb = fallback.trim();
      out.add(fb.isEmpty ? '默认' : fb);
    }
    return List<String>.unmodifiable(out);
  }

  factory ShelfEntry.fromJson(Map<String, Object?> json) {
    final rawCat = (json['category'] as String?)?.trim() ?? '';
    final normalizedCats = normalizeCategories(
      _stringList(json['categories']),
      fallback: rawCat.isEmpty ? '默认' : rawCat,
    );
    return ShelfEntry(
      bookKey: json['bookKey'] as String? ?? '',
      sourceId: json['sourceId'] as String? ?? '',
      bookId: json['bookId'] as String? ?? '',
      title: json['title'] as String? ?? '',
      coverUrl: json['coverUrl'] as String? ?? '',
      altCoverUrl: json['altCoverUrl'] as String? ?? '',
      authors: _stringList(json['authors']),
      tags: _stringList(json['tags']),
      defaultMode: ReadingMode.fromWire(json['defaultMode'] as String?),
      category: normalizedCats.first,
      categories: normalizedCats,
      addedAtMs: (json['addedAtMs'] as num?)?.toInt() ?? 0,
      downloadedChapters: (json['downloadedChapters'] as num?)?.toInt() ?? 0,
      following: json['following'] as bool? ?? false,
      autoDownload: json['autoDownload'] as bool? ?? false,
      unreadCount: (json['unreadCount'] as num?)?.toInt(),
      newlyAddedCount: (json['newlyAddedCount'] as num?)?.toInt() ?? 0,
      unviewedAddedCount:
          (json['unviewedAddedCount'] as num?)?.toInt() ??
          ((json['newlyAddedCount'] as num?)?.toInt() ?? 0),
      anchor: json['anchor'] is Map<String, Object?>
          ? ReadingAnchor.fromJson(json['anchor']! as Map<String, Object?>)
          : null,
    );
  }
}

@immutable
class HistoryEntry {
  const HistoryEntry({
    this.eventId = '',
    this.readAtMs = 0,
    required this.bookKey,
    required this.sourceId,
    required this.bookId,
    required this.title,
    required this.coverUrl,
    this.altCoverUrl = '',
    required this.defaultMode,
    required this.anchor,
  });

  final String eventId;
  final int readAtMs;
  final String bookKey;
  final String sourceId;
  final String bookId;
  final String title;
  final String coverUrl;
  final String altCoverUrl;
  final ReadingMode defaultMode;
  final ReadingAnchor anchor;

  int get effectiveReadAtMs => readAtMs > 0 ? readAtMs : anchor.updatedAtMs;

  factory HistoryEntry.fromJson(Map<String, Object?> json) {
    final anchor = ReadingAnchor.fromJson(
      json['anchor']! as Map<String, Object?>,
    );
    return HistoryEntry(
      eventId: json['eventId'] as String? ?? '',
      readAtMs: (json['readAtMs'] as num?)?.toInt() ?? anchor.updatedAtMs,
      bookKey: json['bookKey'] as String? ?? '',
      sourceId: json['sourceId'] as String? ?? '',
      bookId: json['bookId'] as String? ?? '',
      title: json['title'] as String? ?? '',
      coverUrl: json['coverUrl'] as String? ?? '',
      altCoverUrl: json['altCoverUrl'] as String? ?? '',
      defaultMode: ReadingMode.fromWire(json['defaultMode'] as String?),
      anchor: anchor,
    );
  }
}

@immutable
class DownloadTask {
  const DownloadTask({
    required this.taskId,
    required this.bookKey,
    required this.sourceId,
    required this.bookId,
    required this.bookTitle,
    required this.coverUrl,
    required this.chapterId,
    required this.chapterTitle,
    this.editionKey = '',
    this.chapterKey = '',
    required this.status,
    required this.completedPages,
    required this.totalPages,
    required this.bytesWritten,
    this.pendingResume = false,
    this.repairOnly = false,
    this.error = '',
    this.updatedAtMs = 0,
  });

  final String taskId;
  final String bookKey;
  final String sourceId;
  final String bookId;
  final String bookTitle;
  final String coverUrl;
  final String chapterId;
  final String chapterTitle;
  final String editionKey;
  final String chapterKey;
  final String status;
  final int completedPages;
  final int totalPages;
  final int bytesWritten;
  final bool pendingResume;
  final bool repairOnly;
  final String error;
  final int updatedAtMs;

  double get progress =>
      totalPages <= 0 ? 0.0 : (completedPages / totalPages).clamp(0.0, 1.0);

  factory DownloadTask.fromJson(Map<String, Object?> json) => DownloadTask(
    taskId: json['taskId'] as String? ?? '',
    bookKey: json['bookKey'] as String? ?? '',
    sourceId: json['sourceId'] as String? ?? '',
    bookId: json['bookId'] as String? ?? '',
    bookTitle: json['bookTitle'] as String? ?? '',
    coverUrl: json['coverUrl'] as String? ?? '',
    chapterId: json['chapterId'] as String? ?? '',
    chapterTitle: json['chapterTitle'] as String? ?? '',
    editionKey: json['editionKey'] as String? ?? '',
    chapterKey: json['chapterKey'] as String? ?? '',
    status: json['status'] as String? ?? 'queued',
    completedPages: (json['completedPages'] as num?)?.toInt() ?? 0,
    totalPages: (json['totalPages'] as num?)?.toInt() ?? 0,
    bytesWritten: (json['bytesWritten'] as num?)?.toInt() ?? 0,
    pendingResume: json['pendingResume'] as bool? ?? false,
    repairOnly: json['repairOnly'] as bool? ?? false,
    error: json['error'] as String? ?? '',
    updatedAtMs: (json['updatedAtMs'] as num?)?.toInt() ?? 0,
  );
}

@immutable
class OfflineBookSummary {
  const OfflineBookSummary({
    required this.bookKey,
    required this.sourceId,
    required this.bookId,
    required this.title,
    required this.coverUrl,
    required this.defaultMode,
    required this.chapters,
    required this.totalBytes,
    required this.chapterCount,
  });

  final String bookKey;
  final String sourceId;
  final String bookId;
  final String title;
  final String coverUrl;
  final ReadingMode defaultMode;
  final List<ChapterSummary> chapters;
  final int totalBytes;
  final int chapterCount;

  factory OfflineBookSummary.fromJson(Map<String, Object?> json) =>
      OfflineBookSummary(
        bookKey: json['bookKey'] as String? ?? '',
        sourceId: json['sourceId'] as String? ?? '',
        bookId: json['bookId'] as String? ?? '',
        title: json['title'] as String? ?? '',
        coverUrl: json['coverUrl'] as String? ?? '',
        defaultMode: ReadingMode.fromWire(json['defaultMode'] as String?),
        chapters: _objectList(json['chapters'])
            .map(ChapterSummary.fromJson)
            .toList(),
        totalBytes: (json['totalBytes'] as num?)?.toInt() ?? 0,
        chapterCount: (json['chapterCount'] as num?)?.toInt() ?? 0,
      );
}

@immutable
class StorageStats {
  const StorageStats({
    required this.offlineBytes,
    required this.cacheBytes,
    required this.offlineBooks,
  });

  final int offlineBytes;
  final int cacheBytes;
  final int offlineBooks;

  factory StorageStats.fromJson(Map<String, Object?> json) => StorageStats(
    offlineBytes: (json['offlineBytes'] as num?)?.toInt() ?? 0,
    cacheBytes: (json['cacheBytes'] as num?)?.toInt() ?? 0,
    offlineBooks: (json['offlineBooks'] as num?)?.toInt() ?? 0,
  );
}

@immutable
class DownloadsOverview {
  const DownloadsOverview({
    required this.tasks,
    required this.offlineBooks,
    required this.storage,
    this.waitingForWifi = false,
    this.unmeteredWifi = true,
    this.allowCellularOnce = false,
  });

  final List<DownloadTask> tasks;
  final List<OfflineBookSummary> offlineBooks;
  final StorageStats storage;
  final bool waitingForWifi;
  final bool unmeteredWifi;
  final bool allowCellularOnce;

  factory DownloadsOverview.fromJson(Map<String, Object?> json) =>
      DownloadsOverview(
        tasks: _objectList(json['tasks']).map(DownloadTask.fromJson).toList(),
        offlineBooks: _objectList(json['offlineBooks'])
            .map(OfflineBookSummary.fromJson)
            .toList(),
        storage: json['storage'] is Map<String, Object?>
            ? StorageStats.fromJson(json['storage']! as Map<String, Object?>)
            : const StorageStats(
                offlineBytes: 0,
                cacheBytes: 0,
                offlineBooks: 0,
              ),
        waitingForWifi: json['waitingForWifi'] == true,
        unmeteredWifi: json['unmeteredWifi'] != false,
        allowCellularOnce: json['allowCellularOnce'] == true,
      );
}

/// 下载游标只在同一进程内有序；离线副本变化才需要重读书架角标和文件明细。
@immutable
class DownloadSummary {
  const DownloadSummary({
    required this.epoch,
    required this.cursor,
    required this.offlineRevision,
    required this.active,
    this.tasks = const [],
    this.waitingForWifi = false,
    this.unmeteredWifi = true,
    this.allowCellularOnce = false,
  });

  final String epoch;
  final int cursor;
  final int offlineRevision;
  final int active;
  final List<DownloadTask> tasks;
  final bool waitingForWifi;
  final bool unmeteredWifi;
  final bool allowCellularOnce;

  factory DownloadSummary.fromJson(Map<String, Object?> json) =>
      DownloadSummary(
        epoch: json['epoch'] as String,
        cursor: (json['cursor'] as num).toInt(),
        offlineRevision: (json['offlineRevision'] as num).toInt(),
        active: (json['active'] as num).toInt(),
        tasks: _objectList(json['tasks']).map(DownloadTask.fromJson).toList(),
        waitingForWifi: json['waitingForWifi'] == true,
        unmeteredWifi: json['unmeteredWifi'] != false,
        allowCellularOnce: json['allowCellularOnce'] == true,
      );
}

@immutable
class BootstrapData {
  const BootstrapData({
    required this.capabilities,
    required this.sources,
    required this.settings,
    required this.shelfPreview,
    required this.recent,
    this.moreHistory = false,
    required this.downloads,
    this.readLaterPreview = const <ReadLaterEntry>[],
    this.moreReadLater = false,
  });

  final Set<String> capabilities;
  final List<SourceDescriptor> sources;
  final AppSettings settings;
  final List<ShelfEntry> shelfPreview;
  final List<HistoryEntry> recent;
  final bool moreHistory;
  final DownloadSummary? downloads;
  final List<ReadLaterEntry> readLaterPreview;
  final bool moreReadLater;

  factory BootstrapData.fromJson(Map<String, Object?> json) {
    final capabilities = _stringList(json['capabilities']).toSet();
    return BootstrapData(
      capabilities: capabilities,
      sources: _objectList(json['sources'])
          .map(SourceDescriptor.fromJson)
          .toList(),
      settings: AppSettings.fromJson(json['settings']! as Map<String, Object?>),
      shelfPreview: _objectList(json['shelfPreview'])
          .map(ShelfEntry.fromJson)
          .toList(),
      recent: _objectList(json['recent']).map(HistoryEntry.fromJson).toList(),
      moreHistory: json['moreHistory'] == true,
      downloads: capabilities.contains('downloadSummary')
          ? DownloadSummary.fromJson(
              json['taskCounts']! as Map<String, Object?>,
            )
          : null,
      readLaterPreview: _objectList(json['readLaterPreview'])
          .map(ReadLaterEntry.fromJson)
          .toList(),
      moreReadLater: json['moreReadLater'] == true,
    );
  }
}

@immutable
class AppSettings {
  const AppSettings({
    this.schemaVersion = 1,
    this.revision = 0,
    this.themeMode = 'system',
    this.disabledSources = const <String, bool>{},
    this.proxyMode = 'none',
    this.proxyHost = '',
    this.proxyPort = 0,
    this.readerBg = 'auto',
    this.showPageIndicator = false,
    this.webtoonPadding = 0,
    this.webtoonGap = false,
    this.tapZoneMode = 'edge',
    this.orientationLock = 'auto',
    this.dimOverlay = 0.0,
    this.colorFilter = 'none',
    this.keepScreenOn = true,
    this.volumeKeyPaging = false,
    this.autoDetectLayout = true,
    this.autoReadSkipBadSec = 0,
    this.translateTags = true,
    this.showShelfQuickBar = true,
    this.downloadWifiOnly = false,
    this.autoDownloadFollowing = false,
    this.smartUpdateSkipUnread = false,
    this.smartUpdateCooldownHours = 0,
    this.shelfColumns = 3,
    this.shelfViewMode = 'compact',
    this.shelfSortBy = 'recent',
    this.shelfCategories = const <String>['默认', '追更中', '已完结'],
  });

  final int schemaVersion;
  final int revision;
  final String themeMode;
  final Map<String, bool> disabledSources;
  final String proxyMode;
  final String proxyHost;
  final int proxyPort;
  final String readerBg;
  final bool showPageIndicator;
  final int webtoonPadding;
  final bool webtoonGap;
  final String tapZoneMode;
  final String orientationLock;
  final double dimOverlay;
  final String colorFilter;
  final bool keepScreenOn;
  final bool volumeKeyPaging;
  final bool autoDetectLayout;
  final int autoReadSkipBadSec;
  final bool translateTags;
  final bool showShelfQuickBar;
  final bool downloadWifiOnly;
  final bool autoDownloadFollowing;
  final bool smartUpdateSkipUnread;
  final int smartUpdateCooldownHours;
  final int shelfColumns;
  final String shelfViewMode;
  final String shelfSortBy;
  final List<String> shelfCategories;

  // 改动取自编辑前后的同一界面，不把旧快照里的别页设置当作本次意图。
  Map<String, Object?> changesTo(AppSettings next) {
    final before = toJson();
    return next.toJson()..removeWhere(
      (key, value) =>
          key == 'revision' ||
          key == 'schemaVersion' ||
          key == 'disabledSources' ||
          sameSetting(value, before[key]),
    );
  }

  static bool sameSetting(Object? a, Object? b) =>
      a is List && b is List ? listEquals(a, b) : a == b;

  AppSettings merge(Map<String, Object?> changes) =>
      AppSettings.fromJson({...toJson(), ...changes});

  AppSettings copyWith({
    int? revision,
    String? themeMode,
    Map<String, bool>? disabledSources,
    String? proxyMode,
    String? proxyHost,
    int? proxyPort,
    String? readerBg,
    bool? showPageIndicator,
    int? webtoonPadding,
    bool? webtoonGap,
    String? tapZoneMode,
    String? orientationLock,
    double? dimOverlay,
    String? colorFilter,
    bool? keepScreenOn,
    bool? volumeKeyPaging,
    bool? autoDetectLayout,
    int? autoReadSkipBadSec,
    bool? translateTags,
    bool? showShelfQuickBar,
    bool? downloadWifiOnly,
    bool? autoDownloadFollowing,
    bool? smartUpdateSkipUnread,
    int? smartUpdateCooldownHours,
    int? shelfColumns,
    String? shelfViewMode,
    String? shelfSortBy,
    List<String>? shelfCategories,
  }) => AppSettings(
    schemaVersion: schemaVersion,
    revision: revision ?? this.revision,
    themeMode: themeMode ?? this.themeMode,
    disabledSources: disabledSources ?? this.disabledSources,
    proxyMode: proxyMode ?? this.proxyMode,
    proxyHost: proxyHost ?? this.proxyHost,
    proxyPort: proxyPort ?? this.proxyPort,
    readerBg: readerBg ?? this.readerBg,
    showPageIndicator: showPageIndicator ?? this.showPageIndicator,
    webtoonPadding: webtoonPadding ?? this.webtoonPadding,
    webtoonGap: webtoonGap ?? this.webtoonGap,
    tapZoneMode: tapZoneMode ?? this.tapZoneMode,
    orientationLock: orientationLock ?? this.orientationLock,
    dimOverlay: dimOverlay ?? this.dimOverlay,
    colorFilter: colorFilter ?? this.colorFilter,
    keepScreenOn: keepScreenOn ?? this.keepScreenOn,
    volumeKeyPaging: volumeKeyPaging ?? this.volumeKeyPaging,
    autoDetectLayout: autoDetectLayout ?? this.autoDetectLayout,
    autoReadSkipBadSec: autoReadSkipBadSec ?? this.autoReadSkipBadSec,
    translateTags: translateTags ?? this.translateTags,
    showShelfQuickBar: showShelfQuickBar ?? this.showShelfQuickBar,
    downloadWifiOnly: downloadWifiOnly ?? this.downloadWifiOnly,
    autoDownloadFollowing: autoDownloadFollowing ?? this.autoDownloadFollowing,
    smartUpdateSkipUnread: smartUpdateSkipUnread ?? this.smartUpdateSkipUnread,
    smartUpdateCooldownHours:
        smartUpdateCooldownHours ?? this.smartUpdateCooldownHours,
    shelfColumns: shelfColumns ?? this.shelfColumns,
    shelfViewMode: shelfViewMode ?? this.shelfViewMode,
    shelfSortBy: shelfSortBy ?? this.shelfSortBy,
    shelfCategories: shelfCategories ?? this.shelfCategories,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'schemaVersion': schemaVersion,
    'revision': revision,
    'themeMode': themeMode,
    'disabledSources': disabledSources,
    'proxyMode': proxyMode,
    'proxyHost': proxyHost,
    'proxyPort': proxyPort,
    'readerBg': readerBg,
    'showPageIndicator': showPageIndicator,
    'webtoonPadding': webtoonPadding,
    'webtoonGap': webtoonGap,
    'tapZoneMode': tapZoneMode,
    'orientationLock': orientationLock,
    'dimOverlay': dimOverlay,
    'colorFilter': colorFilter,
    'keepScreenOn': keepScreenOn,
    'volumeKeyPaging': volumeKeyPaging,
    'autoDetectLayout': autoDetectLayout,
    'autoReadSkipBadSec': autoReadSkipBadSec,
    'translateTags': translateTags,
    'showShelfQuickBar': showShelfQuickBar,
    'downloadWifiOnly': downloadWifiOnly,
    'autoDownloadFollowing': autoDownloadFollowing,
    'smartUpdateSkipUnread': smartUpdateSkipUnread,
    'smartUpdateCooldownHours': smartUpdateCooldownHours,
    'shelfColumns': shelfColumns,
    'shelfViewMode': shelfViewMode,
    'shelfSortBy': shelfSortBy,
    'shelfCategories': shelfCategories,
  };

  factory AppSettings.fromJson(Map<String, Object?> json) {
    final disabledRaw = json['disabledSources'];
    final disabled = <String, bool>{};
    if (disabledRaw is Map) {
      for (final entry in disabledRaw.entries) {
        if (entry.value == true) {
          disabled[entry.key.toString()] = true;
        }
      }
    }
    final cats = _stringList(json['shelfCategories']);
    return AppSettings(
      schemaVersion: (json['schemaVersion'] as num?)?.toInt() ?? 1,
      revision: (json['revision'] as num?)?.toInt() ?? 0,
      themeMode: json['themeMode'] as String? ?? 'system',
      disabledSources: disabled,
      proxyMode: json['proxyMode'] as String? ?? 'none',
      proxyHost: json['proxyHost'] as String? ?? '',
      proxyPort: (json['proxyPort'] as num?)?.toInt() ?? 0,
      readerBg: (json['readerBg'] as String?)?.isNotEmpty == true
          ? json['readerBg']! as String
          : 'auto',
      showPageIndicator: json['showPageIndicator'] as bool? ?? false,
      webtoonPadding: ((json['webtoonPadding'] as num?)?.toInt() ?? 0).clamp(
        0,
        20,
      ),
      webtoonGap: json['webtoonGap'] as bool? ?? false,
      tapZoneMode: (json['tapZoneMode'] as String?)?.isNotEmpty == true
          ? json['tapZoneMode']! as String
          : 'edge',
      orientationLock: (json['orientationLock'] as String?)?.isNotEmpty == true
          ? json['orientationLock']! as String
          : 'auto',
      dimOverlay: ((json['dimOverlay'] as num?)?.toDouble() ?? 0.0).clamp(
        0.0,
        0.75,
      ),
      colorFilter: (json['colorFilter'] as String?)?.isNotEmpty == true
          ? json['colorFilter']! as String
          : 'none',
      keepScreenOn: json['keepScreenOn'] as bool? ?? true,
      volumeKeyPaging: json['volumeKeyPaging'] as bool? ?? false,
      autoDetectLayout: json['autoDetectLayout'] as bool? ?? true,
      autoReadSkipBadSec: ((json['autoReadSkipBadSec'] as num?)?.toInt() ?? 0)
          .clamp(0, 30),
      translateTags: json['translateTags'] as bool? ?? true,
      showShelfQuickBar: json['showShelfQuickBar'] as bool? ?? true,
      downloadWifiOnly: json['downloadWifiOnly'] as bool? ?? false,
      autoDownloadFollowing: json['autoDownloadFollowing'] as bool? ?? false,
      smartUpdateSkipUnread: json['smartUpdateSkipUnread'] as bool? ?? false,
      smartUpdateCooldownHours:
          ((json['smartUpdateCooldownHours'] as num?)?.toInt() ?? 0).clamp(
            0,
            168,
          ),
      shelfColumns: ((json['shelfColumns'] as num?)?.toInt() ?? 3).clamp(2, 4),
      shelfViewMode: (json['shelfViewMode'] as String?)?.isNotEmpty == true
          ? json['shelfViewMode']! as String
          : 'compact',
      shelfSortBy: (json['shelfSortBy'] as String?)?.isNotEmpty == true
          ? json['shelfSortBy']! as String
          : 'recent',
      shelfCategories: json['shelfCategories'] is List
          ? cats
          : const <String>['默认', '追更中', '已完结'],
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AppSettings &&
          schemaVersion == other.schemaVersion &&
          revision == other.revision &&
          themeMode == other.themeMode &&
          mapEquals(disabledSources, other.disabledSources) &&
          proxyMode == other.proxyMode &&
          proxyHost == other.proxyHost &&
          proxyPort == other.proxyPort &&
          readerBg == other.readerBg &&
          showPageIndicator == other.showPageIndicator &&
          webtoonPadding == other.webtoonPadding &&
          webtoonGap == other.webtoonGap &&
          tapZoneMode == other.tapZoneMode &&
          orientationLock == other.orientationLock &&
          dimOverlay == other.dimOverlay &&
          colorFilter == other.colorFilter &&
          keepScreenOn == other.keepScreenOn &&
          volumeKeyPaging == other.volumeKeyPaging &&
          autoDetectLayout == other.autoDetectLayout &&
          autoReadSkipBadSec == other.autoReadSkipBadSec &&
          translateTags == other.translateTags &&
          showShelfQuickBar == other.showShelfQuickBar &&
          downloadWifiOnly == other.downloadWifiOnly &&
          autoDownloadFollowing == other.autoDownloadFollowing &&
          smartUpdateSkipUnread == other.smartUpdateSkipUnread &&
          smartUpdateCooldownHours == other.smartUpdateCooldownHours &&
          shelfColumns == other.shelfColumns &&
          shelfViewMode == other.shelfViewMode &&
          shelfSortBy == other.shelfSortBy &&
          listEquals(shelfCategories, other.shelfCategories);

  @override
  int get hashCode => Object.hashAll(<Object?>[
    schemaVersion,
    revision,
    themeMode,
    Object.hashAllUnordered(
      disabledSources.entries.map((e) => Object.hash(e.key, e.value)),
    ),
    proxyMode,
    proxyHost,
    proxyPort,
    readerBg,
    showPageIndicator,
    webtoonPadding,
    webtoonGap,
    tapZoneMode,
    orientationLock,
    dimOverlay,
    colorFilter,
    keepScreenOn,
    volumeKeyPaging,
    autoDetectLayout,
    autoReadSkipBadSec,
    translateTags,
    showShelfQuickBar,
    downloadWifiOnly,
    autoDownloadFollowing,
    smartUpdateSkipUnread,
    smartUpdateCooldownHours,
    shelfColumns,
    shelfViewMode,
    shelfSortBy,
    Object.hashAll(shelfCategories),
  ]);
}

const Object _prefsUnset = Object();

@immutable
class BookReaderPrefs {
  const BookReaderPrefs({
    this.bookKey = '',
    this.readingMode = '',
    this.pagedDirection = '',
    this.webtoonPadding,
    this.webtoonGap,
    this.stopAtChapterEnd,
    this.readerBg = '',
    this.tapZoneMode = '',
    this.detectedMode = '',
    this.cropLeft = 0,
    this.cropRight = 0,
    this.alternateCrop = false,
    this.widePage = 'whole',
    this.reverseSplit = false,
    this.dualPage = false,
    this.singleCover = true,
    this.customCoverUrl = '',
    this.updatedAtMs = 0,
  });

  final String bookKey;
  final String readingMode;
  final String pagedDirection;
  final int? webtoonPadding;
  final bool? webtoonGap;
  final bool? stopAtChapterEnd;
  final String readerBg;
  final String tapZoneMode;
  final String detectedMode;
  final int cropLeft;
  final int cropRight;
  final bool alternateCrop;
  final String widePage;
  final bool reverseSplit;
  final bool dualPage;
  final bool singleCover;
  final String customCoverUrl;
  final int updatedAtMs;

  /// 是否存在单书手动阅读设置覆盖（`detectedMode` 与 `customCoverUrl` 不计入阅读参数覆盖）。
  bool get hasOverrides =>
      readingMode.isNotEmpty ||
      cropLeft != 0 ||
      cropRight != 0 ||
      alternateCrop ||
      widePage != 'whole' ||
      reverseSplit ||
      dualPage ||
      !singleCover ||
      pagedDirection.isNotEmpty ||
      webtoonPadding != null ||
      webtoonGap != null ||
      stopAtChapterEnd != null ||
      readerBg.isNotEmpty ||
      tapZoneMode.isNotEmpty;

  BookReaderPrefs copyWith({
    String? bookKey,
    String? readingMode,
    String? pagedDirection,
    Object? webtoonPadding = _prefsUnset,
    Object? webtoonGap = _prefsUnset,
    Object? stopAtChapterEnd = _prefsUnset,
    String? readerBg,
    String? tapZoneMode,
    String? detectedMode,
    int? cropLeft,
    int? cropRight,
    bool? alternateCrop,
    String? widePage,
    bool? reverseSplit,
    bool? dualPage,
    bool? singleCover,
    String? customCoverUrl,
    int? updatedAtMs,
  }) => BookReaderPrefs(
    bookKey: bookKey ?? this.bookKey,
    readingMode: readingMode ?? this.readingMode,
    pagedDirection: pagedDirection ?? this.pagedDirection,
    webtoonPadding: identical(webtoonPadding, _prefsUnset)
        ? this.webtoonPadding
        : webtoonPadding as int?,
    webtoonGap: identical(webtoonGap, _prefsUnset)
        ? this.webtoonGap
        : webtoonGap as bool?,
    stopAtChapterEnd: identical(stopAtChapterEnd, _prefsUnset)
        ? this.stopAtChapterEnd
        : stopAtChapterEnd as bool?,
    readerBg: readerBg ?? this.readerBg,
    tapZoneMode: tapZoneMode ?? this.tapZoneMode,
    detectedMode: detectedMode ?? this.detectedMode,
    cropLeft: cropLeft ?? this.cropLeft,
    cropRight: cropRight ?? this.cropRight,
    alternateCrop: alternateCrop ?? this.alternateCrop,
    widePage: widePage ?? this.widePage,
    reverseSplit: reverseSplit ?? this.reverseSplit,
    dualPage: dualPage ?? this.dualPage,
    singleCover: singleCover ?? this.singleCover,
    customCoverUrl: customCoverUrl ?? this.customCoverUrl,
    updatedAtMs: updatedAtMs ?? this.updatedAtMs,
  );

  Map<String, Object?> toJson({bool includeLayout = true}) => <String, Object?>{
    if (bookKey.isNotEmpty) 'bookKey': bookKey,
    'readingMode': readingMode,
    'pagedDirection': pagedDirection,
    'webtoonPadding': webtoonPadding,
    'webtoonGap': webtoonGap,
    'stopAtChapterEnd': stopAtChapterEnd,
    'readerBg': readerBg,
    'tapZoneMode': tapZoneMode,
    'detectedMode': detectedMode,
    if (includeLayout) ...{
      'cropLeft': cropLeft,
      'cropRight': cropRight,
      'alternateCrop': alternateCrop,
      'widePage': widePage,
      'reverseSplit': reverseSplit,
      'dualPage': dualPage,
      'singleCover': singleCover,
    },
    if (customCoverUrl.isNotEmpty) 'customCoverUrl': customCoverUrl,
    if (updatedAtMs > 0) 'updatedAtMs': updatedAtMs,
  };

  factory BookReaderPrefs.fromJson(Map<String, Object?> json) =>
      BookReaderPrefs(
        bookKey: json['bookKey'] as String? ?? '',
        readingMode: json['readingMode'] as String? ?? '',
        pagedDirection: json['pagedDirection'] as String? ?? '',
        webtoonPadding: (json['webtoonPadding'] as num?)?.toInt(),
        webtoonGap: json['webtoonGap'] as bool?,
        stopAtChapterEnd: json['stopAtChapterEnd'] as bool?,
        readerBg: json['readerBg'] as String? ?? '',
        tapZoneMode: json['tapZoneMode'] as String? ?? '',
        detectedMode: json['detectedMode'] as String? ?? '',
        cropLeft: (json['cropLeft'] as int? ?? 0).clamp(0, 45),
        cropRight: (json['cropRight'] as int? ?? 0).clamp(0, 45),
        alternateCrop: json['alternateCrop'] as bool? ?? false,
        widePage: switch (json['widePage']) {
          'split' => 'split',
          'rotate' => 'rotate',
          _ => 'whole',
        },
        reverseSplit: json['reverseSplit'] as bool? ?? false,
        dualPage: json['dualPage'] as bool? ?? false,
        singleCover: json['singleCover'] as bool? ?? true,
        customCoverUrl: json['customCoverUrl'] as String? ?? '',
        updatedAtMs: (json['updatedAtMs'] as num?)?.toInt() ?? 0,
      );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is BookReaderPrefs &&
          bookKey == other.bookKey &&
          readingMode == other.readingMode &&
          pagedDirection == other.pagedDirection &&
          webtoonPadding == other.webtoonPadding &&
          webtoonGap == other.webtoonGap &&
          stopAtChapterEnd == other.stopAtChapterEnd &&
          readerBg == other.readerBg &&
          tapZoneMode == other.tapZoneMode &&
          detectedMode == other.detectedMode &&
          cropLeft == other.cropLeft &&
          cropRight == other.cropRight &&
          alternateCrop == other.alternateCrop &&
          widePage == other.widePage &&
          reverseSplit == other.reverseSplit &&
          dualPage == other.dualPage &&
          singleCover == other.singleCover &&
          customCoverUrl == other.customCoverUrl &&
          updatedAtMs == other.updatedAtMs;

  @override
  int get hashCode => Object.hash(
    bookKey,
    readingMode,
    pagedDirection,
    webtoonPadding,
    webtoonGap,
    stopAtChapterEnd,
    readerBg,
    tapZoneMode,
    detectedMode,
    cropLeft,
    cropRight,
    alternateCrop,
    widePage,
    reverseSplit,
    dualPage,
    singleCover,
    customCoverUrl,
    updatedAtMs,
  );
}

@immutable
class ImageFavorite {
  const ImageFavorite({
    this.id = '',
    this.bookKey = '',
    this.sourceId = '',
    this.bookId = '',
    this.bookTitle = '',
    this.coverUrl = '',
    this.chapterId = '',
    this.chapterTitle = '',
    this.editionKey = '',
    this.chapterKey = '',
    this.manifestRevision = '',
    this.imageId = '',
    this.imageIndex = 0,
    this.totalInChapter = 0,
    this.relativeOffset = 0.0,
    this.readingMode = '',
    this.hasLocalImage = false,
    this.imageToken = '',
    this.width = 0,
    this.height = 0,
    this.mimeType = '',
    this.byteSize = 0,
    this.note = '',
    this.createdAtMs = 0,
  });

  final String id;
  final String bookKey;
  final String sourceId;
  final String bookId;
  final String bookTitle;
  final String coverUrl;
  final String chapterId;
  final String chapterTitle;
  final String editionKey;
  final String chapterKey;
  final String manifestRevision;
  final String imageId;
  final int imageIndex;
  final int totalInChapter;
  final double relativeOffset;
  final String readingMode;
  final bool hasLocalImage;
  final String imageToken;
  final int width;
  final int height;
  final String mimeType;
  final int byteSize;
  final String note;
  final int createdAtMs;

  ImageFavorite copyWith({
    String? id,
    String? bookKey,
    String? sourceId,
    String? bookId,
    String? bookTitle,
    String? coverUrl,
    String? chapterId,
    String? chapterTitle,
    String? editionKey,
    String? chapterKey,
    String? manifestRevision,
    String? imageId,
    int? imageIndex,
    int? totalInChapter,
    double? relativeOffset,
    String? readingMode,
    bool? hasLocalImage,
    String? imageToken,
    int? width,
    int? height,
    String? mimeType,
    int? byteSize,
    String? note,
    int? createdAtMs,
  }) => ImageFavorite(
    id: id ?? this.id,
    bookKey: bookKey ?? this.bookKey,
    sourceId: sourceId ?? this.sourceId,
    bookId: bookId ?? this.bookId,
    bookTitle: bookTitle ?? this.bookTitle,
    coverUrl: coverUrl ?? this.coverUrl,
    chapterId: chapterId ?? this.chapterId,
    chapterTitle: chapterTitle ?? this.chapterTitle,
    editionKey: editionKey ?? this.editionKey,
    chapterKey: chapterKey ?? this.chapterKey,
    manifestRevision: manifestRevision ?? this.manifestRevision,
    imageId: imageId ?? this.imageId,
    imageIndex: imageIndex ?? this.imageIndex,
    totalInChapter: totalInChapter ?? this.totalInChapter,
    relativeOffset: relativeOffset ?? this.relativeOffset,
    readingMode: readingMode ?? this.readingMode,
    hasLocalImage: hasLocalImage ?? this.hasLocalImage,
    imageToken: imageToken ?? this.imageToken,
    width: width ?? this.width,
    height: height ?? this.height,
    mimeType: mimeType ?? this.mimeType,
    byteSize: byteSize ?? this.byteSize,
    note: note ?? this.note,
    createdAtMs: createdAtMs ?? this.createdAtMs,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    if (id.isNotEmpty) 'id': id,
    'bookKey': bookKey,
    'sourceId': sourceId,
    'bookId': bookId,
    'bookTitle': bookTitle,
    if (coverUrl.isNotEmpty) 'coverUrl': coverUrl,
    'chapterId': chapterId,
    'chapterTitle': chapterTitle,
    if (editionKey.isNotEmpty) 'editionKey': editionKey,
    if (chapterKey.isNotEmpty) 'chapterKey': chapterKey,
    if (manifestRevision.isNotEmpty) 'manifestRevision': manifestRevision,
    'imageId': imageId,
    'imageIndex': imageIndex,
    'totalInChapter': totalInChapter,
    'relativeOffset': relativeOffset.clamp(0.0, 1.0),
    if (readingMode.isNotEmpty) 'readingMode': readingMode,
    if (hasLocalImage) 'hasLocalImage': hasLocalImage,
    if (imageToken.isNotEmpty) 'imageToken': imageToken,
    if (width > 0) 'width': width,
    if (height > 0) 'height': height,
    if (mimeType.isNotEmpty) 'mimeType': mimeType,
    if (byteSize > 0) 'byteSize': byteSize,
    if (note.isNotEmpty) 'note': note,
    if (createdAtMs > 0) 'createdAtMs': createdAtMs,
  };

  factory ImageFavorite.fromJson(Map<String, Object?> json) => ImageFavorite(
    id: json['id'] as String? ?? '',
    bookKey: json['bookKey'] as String? ?? '',
    sourceId: json['sourceId'] as String? ?? '',
    bookId: json['bookId'] as String? ?? '',
    bookTitle: json['bookTitle'] as String? ?? '',
    coverUrl: json['coverUrl'] as String? ?? '',
    chapterId: json['chapterId'] as String? ?? '',
    chapterTitle: json['chapterTitle'] as String? ?? '',
    editionKey: json['editionKey'] as String? ?? '',
    chapterKey: json['chapterKey'] as String? ?? '',
    manifestRevision: json['manifestRevision'] as String? ?? '',
    imageId: json['imageId'] as String? ?? '',
    imageIndex:
        ((json['imageIndex'] ?? json['pageIndex']) as num?)?.toInt() ?? 0,
    totalInChapter: (json['totalInChapter'] as num?)?.toInt() ?? 0,
    relativeOffset: ((json['relativeOffset'] as num?)?.toDouble() ?? 0.0).clamp(
      0.0,
      1.0,
    ),
    readingMode: json['readingMode'] as String? ?? '',
    hasLocalImage: json['hasLocalImage'] as bool? ?? false,
    imageToken: json['imageToken'] as String? ?? '',
    width: (json['width'] as num?)?.toInt() ?? 0,
    height: (json['height'] as num?)?.toInt() ?? 0,
    mimeType: json['mimeType'] as String? ?? '',
    byteSize:
        ((json['byteSize'] ?? json['sizeBytes'] ?? json['bytes']) as num?)
            ?.toInt() ??
        0,
    note: json['note'] as String? ?? '',
    createdAtMs:
        ((json['createdAtMs'] ?? json['addedAtMs'] ?? json['updatedAtMs'])
                as num?)
            ?.toInt() ??
        0,
  );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ImageFavorite &&
          id == other.id &&
          bookKey == other.bookKey &&
          sourceId == other.sourceId &&
          bookId == other.bookId &&
          bookTitle == other.bookTitle &&
          coverUrl == other.coverUrl &&
          chapterId == other.chapterId &&
          chapterTitle == other.chapterTitle &&
          editionKey == other.editionKey &&
          chapterKey == other.chapterKey &&
          manifestRevision == other.manifestRevision &&
          imageId == other.imageId &&
          imageIndex == other.imageIndex &&
          totalInChapter == other.totalInChapter &&
          relativeOffset == other.relativeOffset &&
          readingMode == other.readingMode &&
          hasLocalImage == other.hasLocalImage &&
          imageToken == other.imageToken &&
          width == other.width &&
          height == other.height &&
          mimeType == other.mimeType &&
          byteSize == other.byteSize &&
          note == other.note &&
          createdAtMs == other.createdAtMs;

  @override
  int get hashCode => Object.hashAll(<Object?>[
    id,
    bookKey,
    sourceId,
    bookId,
    bookTitle,
    coverUrl,
    chapterId,
    chapterTitle,
    editionKey,
    chapterKey,
    manifestRevision,
    imageId,
    imageIndex,
    totalInChapter,
    relativeOffset,
    readingMode,
    hasLocalImage,
    imageToken,
    width,
    height,
    mimeType,
    byteSize,
    note,
    createdAtMs,
  ]);
}

@immutable
class SearchHistoryItem {
  const SearchHistoryItem({
    required this.query,
    this.kind = 'search',
    this.sourceId = '',
    this.updatedAtMs = 0,
  });

  final String query;
  final String kind;
  final String sourceId;
  final int updatedAtMs;

  factory SearchHistoryItem.fromJson(Map<String, Object?> json) =>
      SearchHistoryItem(
        query: json['query'] as String? ?? '',
        kind: json['kind'] as String? ?? 'search',
        sourceId: json['sourceId'] as String? ?? '',
        updatedAtMs: (json['updatedAtMs'] as num?)?.toInt() ?? 0,
      );
}

@immutable
class BackupPreview {
  const BackupPreview({
    required this.previewId,
    required this.digest,
    this.schemaVersion = 1,
    this.exportedAtMs = 0,
    this.coreVersion = '',
    this.shelfTotal = 0,
    this.shelfNew = 0,
    this.shelfConflicts = 0,
    this.anchorsTotal = 0,
    this.anchorsNewer = 0,
    this.anchorsConflicts = 0,
    this.marksBooks = 0,
    this.bookmarksTotal = 0,
    this.historyCount = 0,
    this.searchHistoryCount = 0,
    this.hasSettings = false,
    this.unknownSources = const <String>[],
    this.warnings = const <String>[],
  });

  final String previewId;
  final String digest;
  final int schemaVersion;
  final int exportedAtMs;
  final String coreVersion;
  final int shelfTotal;
  final int shelfNew;
  final int shelfConflicts;
  final int anchorsTotal;
  final int anchorsNewer;
  final int anchorsConflicts;
  final int marksBooks;
  final int bookmarksTotal;
  final int historyCount;
  final int searchHistoryCount;
  final bool hasSettings;
  final List<String> unknownSources;
  final List<String> warnings;

  factory BackupPreview.fromJson(Map<String, Object?> json) => BackupPreview(
    previewId: json['previewId'] as String? ?? '',
    digest: json['digest'] as String? ?? '',
    schemaVersion: (json['schemaVersion'] as num?)?.toInt() ?? 1,
    exportedAtMs: (json['exportedAtMs'] as num?)?.toInt() ?? 0,
    coreVersion: json['coreVersion'] as String? ?? '',
    shelfTotal: (json['shelfTotal'] as num?)?.toInt() ?? 0,
    shelfNew: (json['shelfNew'] as num?)?.toInt() ?? 0,
    shelfConflicts: (json['shelfConflicts'] as num?)?.toInt() ?? 0,
    anchorsTotal: (json['anchorsTotal'] as num?)?.toInt() ?? 0,
    anchorsNewer: (json['anchorsNewer'] as num?)?.toInt() ?? 0,
    anchorsConflicts: (json['anchorsConflicts'] as num?)?.toInt() ?? 0,
    marksBooks: (json['marksBooks'] as num?)?.toInt() ?? 0,
    bookmarksTotal: (json['bookmarksTotal'] as num?)?.toInt() ?? 0,
    historyCount: (json['historyCount'] as num?)?.toInt() ?? 0,
    searchHistoryCount: (json['searchHistoryCount'] as num?)?.toInt() ?? 0,
    hasSettings: json['hasSettings'] as bool? ?? false,
    unknownSources: _stringList(json['unknownSources']),
    warnings: _stringList(json['warnings']),
  );
}

@immutable
class BackupApplyResult {
  const BackupApplyResult({
    this.appliedShelf = 0,
    this.appliedAnchors = 0,
    this.appliedMarkBooks = 0,
    this.appliedHistory = 0,
    this.appliedSettings = false,
  });

  final int appliedShelf;
  final int appliedAnchors;
  final int appliedMarkBooks;
  final int appliedHistory;
  final bool appliedSettings;

  factory BackupApplyResult.fromJson(Map<String, Object?> json) =>
      BackupApplyResult(
        appliedShelf: (json['appliedShelf'] as num?)?.toInt() ?? 0,
        appliedAnchors: (json['appliedAnchors'] as num?)?.toInt() ?? 0,
        appliedMarkBooks: (json['appliedMarkBooks'] as num?)?.toInt() ?? 0,
        appliedHistory: (json['appliedHistory'] as num?)?.toInt() ?? 0,
        appliedSettings: json['appliedSettings'] as bool? ?? false,
      );
}

@immutable
class ReadLaterEntry {
  const ReadLaterEntry({
    required this.bookKey,
    required this.sourceId,
    required this.bookId,
    required this.title,
    required this.coverUrl,
    this.altCoverUrl = '',
    this.authors = const <String>[],
    this.tags = const <String>[],
    required this.defaultMode,
    this.addedAtMs = 0,
  });

  factory ReadLaterEntry.fromSummary(MangaSummary summary, {int? addedAtMs}) =>
      ReadLaterEntry(
        bookKey: summary.bookKey.isNotEmpty
            ? summary.bookKey
            : '${summary.sourceId}::${summary.bookId}',
        sourceId: summary.sourceId,
        bookId: summary.bookId,
        title: summary.title,
        coverUrl: summary.coverUrl,
        altCoverUrl: summary.altCoverUrl,
        authors: summary.authors,
        tags: summary.tags,
        defaultMode: summary.defaultMode,
        addedAtMs: addedAtMs ?? DateTime.now().millisecondsSinceEpoch,
      );

  final String bookKey;
  final String sourceId;
  final String bookId;
  final String title;
  final String coverUrl;
  final String altCoverUrl;
  final List<String> authors;
  final List<String> tags;
  final ReadingMode defaultMode;
  final int addedAtMs;

  MangaSummary get summary => MangaSummary(
    sourceId: sourceId,
    bookId: bookId,
    bookKey: bookKey,
    title: title,
    coverUrl: coverUrl,
    altCoverUrl: altCoverUrl,
    authors: authors,
    tags: tags,
    defaultMode: defaultMode,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'bookKey': bookKey,
    'sourceId': sourceId,
    'bookId': bookId,
    'title': title,
    'coverUrl': coverUrl,
    if (altCoverUrl.isNotEmpty) 'altCoverUrl': altCoverUrl,
    if (authors.isNotEmpty) 'authors': authors,
    if (tags.isNotEmpty) 'tags': tags,
    'defaultMode': defaultMode.wire,
    if (addedAtMs > 0) 'addedAtMs': addedAtMs,
  };

  factory ReadLaterEntry.fromJson(Map<String, Object?> json) {
    final sourceId = json['sourceId'] as String? ?? '';
    final bookId = json['bookId'] as String? ?? '';
    final rawKey = json['bookKey'] as String? ?? '';
    return ReadLaterEntry(
      bookKey: rawKey.isNotEmpty ? rawKey : '$sourceId::$bookId',
      sourceId: sourceId,
      bookId: bookId,
      title: json['title'] as String? ?? '',
      coverUrl: json['coverUrl'] as String? ?? '',
      altCoverUrl: json['altCoverUrl'] as String? ?? '',
      authors: _stringList(json['authors']),
      tags: _stringList(json['tags']),
      defaultMode: ReadingMode.fromWire(json['defaultMode'] as String?),
      addedAtMs: (json['addedAtMs'] as num?)?.toInt() ?? 0,
    );
  }
}

@immutable
class SearchShortcut {
  const SearchShortcut({
    this.id = '',
    required this.label,
    this.kind = 'search',
    this.query = '',
    this.period = '',
    this.sourceId = 'all',
    this.createdAtMs = 0,
  });

  final String id;
  final String label;
  final String kind; // search | tag | category | ranking | weekly | id
  final String query;
  final String period; // '' | day | week | month | all
  final String sourceId;
  final int createdAtMs;

  Map<String, Object?> toJson() => <String, Object?>{
    if (id.isNotEmpty) 'id': id,
    'label': label,
    'kind': kind,
    'query': query,
    if (period.isNotEmpty) 'period': period,
    'sourceId': sourceId,
    if (createdAtMs > 0) 'createdAtMs': createdAtMs,
  };

  factory SearchShortcut.fromJson(Map<String, Object?> json) => SearchShortcut(
    id: json['id'] as String? ?? '',
    label: json['label'] as String? ?? '',
    kind: json['kind'] as String? ?? 'search',
    query: json['query'] as String? ?? '',
    period: json['period'] as String? ?? '',
    sourceId: (json['sourceId'] as String?)?.isNotEmpty == true
        ? json['sourceId']! as String
        : 'all',
    createdAtMs: (json['createdAtMs'] as num?)?.toInt() ?? 0,
  );
}

@immutable
class KeywordBlockRule {
  const KeywordBlockRule({
    this.id = '',
    required this.pattern,
    this.matchType = 'contains',
    this.scope = 'all',
    this.enabled = true,
    this.createdAtMs = 0,
  });

  final String id;
  final String pattern;
  final String matchType; // contains | word | tag_exact
  final String scope; // all | title | author | tag
  final bool enabled;
  final int createdAtMs;

  String get matchTypeLabel => switch (matchType) {
    'word' => '独立词',
    'tag_exact' => '精确标签',
    _ => '包含文字',
  };

  String get scopeLabel => switch (scope) {
    'title' => '仅标题',
    'author' => '仅作者',
    'tag' => '仅标签',
    _ => '全部字段',
  };

  KeywordBlockRule copyWith({
    String? id,
    String? pattern,
    String? matchType,
    String? scope,
    bool? enabled,
    int? createdAtMs,
  }) => KeywordBlockRule(
    id: id ?? this.id,
    pattern: pattern ?? this.pattern,
    matchType: matchType ?? this.matchType,
    scope: scope ?? this.scope,
    enabled: enabled ?? this.enabled,
    createdAtMs: createdAtMs ?? this.createdAtMs,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    if (id.isNotEmpty) 'id': id,
    'pattern': pattern,
    'matchType': matchType,
    'scope': scope,
    'enabled': enabled,
    if (createdAtMs > 0) 'createdAtMs': createdAtMs,
  };

  factory KeywordBlockRule.fromJson(Map<String, Object?> json) =>
      KeywordBlockRule(
        id: json['id'] as String? ?? '',
        pattern: json['pattern'] as String? ?? '',
        matchType: json['matchType'] as String? ?? 'contains',
        scope: json['scope'] as String? ?? 'all',
        enabled: json['enabled'] as bool? ?? true,
        createdAtMs: (json['createdAtMs'] as num?)?.toInt() ?? 0,
      );
}

@immutable
class SmartEnqueueResult {
  const SmartEnqueueResult({
    this.enqueuedChapters = 0,
    this.affectedBooks = 0,
    this.skippedAlreadyDownloaded = 0,
    this.skippedQueued = 0,
    this.skippedNoCatalog = 0,
    this.skippedDisabledSource = 0,
  });

  final int enqueuedChapters;
  final int affectedBooks;
  final int skippedAlreadyDownloaded;
  final int skippedQueued;
  final int skippedNoCatalog;
  final int skippedDisabledSource;

  factory SmartEnqueueResult.fromJson(Map<String, Object?> json) =>
      SmartEnqueueResult(
        enqueuedChapters: (json['enqueuedChapters'] as num?)?.toInt() ?? 0,
        affectedBooks: (json['affectedBooks'] as num?)?.toInt() ?? 0,
        skippedAlreadyDownloaded:
            (json['skippedAlreadyDownloaded'] as num?)?.toInt() ?? 0,
        skippedQueued: (json['skippedQueued'] as num?)?.toInt() ?? 0,
        skippedNoCatalog: (json['skippedNoCatalog'] as num?)?.toInt() ?? 0,
        skippedDisabledSource:
            (json['skippedDisabledSource'] as num?)?.toInt() ?? 0,
      );
}

@immutable
class ReadCleanupBookItem {
  const ReadCleanupBookItem({
    required this.bookKey,
    required this.bookTitle,
    required this.chapterCount,
    required this.bytes,
  });

  final String bookKey;
  final String bookTitle;
  final int chapterCount;
  final int bytes;

  factory ReadCleanupBookItem.fromJson(Map<String, Object?> json) =>
      ReadCleanupBookItem(
        bookKey: json['bookKey'] as String? ?? '',
        bookTitle: json['bookTitle'] as String? ?? '',
        chapterCount: (json['chapterCount'] as num?)?.toInt() ?? 0,
        bytes: (json['bytes'] as num?)?.toInt() ?? 0,
      );
}

@immutable
class ReadCleanupResult {
  const ReadCleanupResult({
    this.dryRun = true,
    this.candidateChapters = 0,
    this.affectedBooks = 0,
    this.freedBytes = 0,
    this.protectedUnread = 0,
    this.protectedBookmarked = 0,
    this.protectedRecent = 0,
    this.protectedActiveSession = 0,
    this.items = const <ReadCleanupBookItem>[],
  });

  final bool dryRun;
  final int candidateChapters;
  final int affectedBooks;
  final int freedBytes;
  final int protectedUnread;
  final int protectedBookmarked;
  final int protectedRecent;
  final int protectedActiveSession;
  final List<ReadCleanupBookItem> items;

  factory ReadCleanupResult.fromJson(Map<String, Object?> json) =>
      ReadCleanupResult(
        dryRun: json['dryRun'] != false,
        candidateChapters: (json['candidateChapters'] as num?)?.toInt() ?? 0,
        affectedBooks: (json['affectedBooks'] as num?)?.toInt() ?? 0,
        freedBytes: (json['freedBytes'] as num?)?.toInt() ?? 0,
        protectedUnread: (json['protectedUnread'] as num?)?.toInt() ?? 0,
        protectedBookmarked:
            (json['protectedBookmarked'] as num?)?.toInt() ?? 0,
        protectedRecent: (json['protectedRecent'] as num?)?.toInt() ?? 0,
        protectedActiveSession:
            (json['protectedActiveSession'] as num?)?.toInt() ?? 0,
        items: _objectList(json['items'])
            .map(ReadCleanupBookItem.fromJson)
            .toList(),
      );
}

List<String> _stringList(Object? raw) {
  if (raw is! List) return const <String>[];
  return raw.map((e) => e.toString()).where((s) => s.isNotEmpty).toList();
}

List<Map<String, Object?>> _objectList(Object? raw) {
  if (raw is! List) return const <Map<String, Object?>>[];
  return raw.whereType<Map<String, Object?>>().toList();
}
