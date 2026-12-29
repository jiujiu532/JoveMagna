import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'models.dart';
import 'native_bridge.dart';
import 'reading_activity.dart';
import 'transfer_api.dart';

export 'transfer_api.dart' show TransferApi, ExchangeFile;

export 'models.dart'
    show
        BackupApplyResult,
        BackupPreview,
        BookReaderPrefs,
        ChapterManifest,
        ChapterSummary,
        ImageFavorite,
        KeywordBlockRule,
        MangaDetail,
        ReadCleanupBookItem,
        ReadCleanupResult,
        ReadLaterEntry,
        ReadingAnchor,
        SearchHistoryItem,
        SearchShortcut,
        SmartEnqueueResult;

part 'browse_api.dart';
part 'discover_fav_api.dart';
part 'library_api.dart';
part 'reader_api.dart';
part 'reader_pro_api.dart';
part 'reliability_api.dart';
part 'smart_shelf_api.dart';

/// 正式端核心服务抽象：生产环境走进程内 Go 回环引擎，测试环境注入纯内存假实现。
abstract interface class CoreApi {
  /// 完成能力协商才暴露新操作，旧核心不回退为不安全的写入。
  BrowseApi? get browse;
  DiscoverFavApi? get discoverFav;
  LibraryApi? get library;
  ReaderApi? get reader;
  ReaderProApi? get readerPro;
  ReliabilityApi? get reliability;
  SmartShelfApi? get smartShelf;

  /// 旧版内核没有启动摘要，显式回退旧读接口。
  Future<BootstrapData?> bootstrap();

  Future<MangaDetail?> offlineDetail(
    String sourceId,
    String bookId,
    String chapterId,
  );

  Future<DownloadSummary> downloadSummary({DownloadSummary? after});
  void cancelDownloadWait();

  Future<AppSettings> patchSettings(
    int baseRevision,
    Map<String, Object?> changes,
  );

  Future<List<SourceDescriptor>> listSources();

  Future<List<SourceDescriptor>> setSourceEnabled(
    String sourceId,
    bool enabled,
  );

  Future<SourceProbeResult> probeSource(String sourceId);

  Future<DiscoverResponse> discover({
    required String sourceId,
    required String kind,
    int page = 1,
  });

  Future<SearchResponse> search({
    required String query,
    String sourceId = 'all',
    int page = 1,
  });

  Future<MangaDetail> getDetail(String sourceId, String bookId);

  Future<ChapterManifest> getChapterManifest({
    required String sourceId,
    required String bookId,
    required String chapterId,
    required String chapterTitle,
    String editionKey = '',
    String chapterKey = '',
  });

  Future<Uint8List> fetchImageBytes(String imageToken);

  Future<Uint8List> fetchCoverBytes({
    required String sourceId,
    required String bookId,
    required String coverUrl,
    String altCoverUrl = '',
    bool localOnly = false,
  });

  Future<List<ShelfEntry>> listShelf();

  Future<List<ShelfEntry>> saveToShelf(ShelfEntry entry);

  Future<List<ShelfEntry>> removeFromShelf(String bookKey);

  Future<List<HistoryEntry>> listHistory();

  Future<void> saveProgress({
    required ReadingAnchor anchor,
    required String title,
    required String coverUrl,
    String altCoverUrl = '',
  });

  Future<DownloadsOverview> getDownloadsOverview();

  Future<List<DownloadTask>> enqueueDownload({
    required MangaDetail detail,
    required List<ChapterSummary> chapters,
  });

  Future<DownloadsOverview> downloadAction({
    required String action,
    String taskId = '',
    String bookKey = '',
    String chapterId = '',
  });

  Future<void> clearCache();

  Future<AppSettings> getSettings();

  Future<AppSettings> saveSettings(AppSettings settings);

  void dispose();
}

class _CoreHttpError extends HttpException {
  _CoreHttpError(super.message, this.status);
  final int status;
}

class SettingsConflict implements Exception {
  const SettingsConflict(this.current);
  final AppSettings current;
}

/// 连接进程内 Go 核心回环服务的 HTTP 客户端（全链路携带随机 X-Jove-Token）。
class LoopbackCoreApi implements CoreApi {
  LoopbackCoreApi({required this.endpoint})
    : _client = HttpClient()
        ..connectionTimeout = const Duration(seconds: 10)
        ..idleTimeout = const Duration(seconds: 60)
        ..maxConnectionsPerHost = 12;

  final CoreEndpoint endpoint;
  final HttpClient _client;
  HttpClientRequest? _downloadWait;
  int _waitGeneration = 0;
  bool _localCover = false;
  bool _readerLayout = false;
  bool get supportsReaderLayout => _readerLayout;

  // 能力重协商只改变入口可用性，不能丢失同一核心上尚未读到终态的任务。
  late final _library = _LoopbackLibrary(this);
  late final _discoverFav = _LoopbackDiscoverFav(this);
  late final _reader = _LoopbackReader(this);
  late final _readerPro = _LoopbackReaderPro(this);
  late final _reliability = _LoopbackReliability(this);
  late final _smartShelf = _LoopbackSmartShelf(this);
  late final TransferApi transfer = DocumentTransfer(
    (path, body) =>
        _jsonRequest(body == null ? 'GET' : 'POST', path, body: body),
  );
  @override
  BrowseApi? browse;
  @override
  DiscoverFavApi? discoverFav;
  @override
  LibraryApi? library;
  @override
  ReaderApi? reader;
  @override
  ReaderProApi? readerPro;
  @override
  ReliabilityApi? reliability;
  @override
  SmartShelfApi? smartShelf;

  @override
  Future<BootstrapData?> bootstrap() async {
    _localCover = false;
    _readerLayout = false;
    browse = null;
    discoverFav = null;
    library = null;
    reader = null;
    readerPro = null;
    reliability = null;
    smartShelf = null;
    try {
      final data = BootstrapData.fromJson(
        await _jsonRequest('GET', '/v1/bootstrap'),
      );
      _localCover = data.capabilities.contains('localCover');
      if (data.capabilities.contains('browseStream')) {
        browse = _LoopbackBrowse(this);
      }
      if (data.capabilities.contains('discoverFavV1')) {
        discoverFav = _discoverFav;
      }
      if (data.capabilities.contains('libraryV2')) {
        library = _library;
      }
      if (data.capabilities.contains('readerWindow')) {
        reader = _reader;
      }
      if (data.capabilities.contains('readerProV1')) {
        _readerLayout = data.capabilities.contains('readerLayoutV1');
        readerPro = _readerPro;
      }
      if (data.capabilities.contains('reliabilityV1')) {
        reliability = _reliability;
      }
      if (data.capabilities.contains('smartShelfV1')) {
        smartShelf = _smartShelf;
      }
      return data;
    } on _CoreHttpError catch (e) {
      if (e.status == HttpStatus.notFound) return null;
      rethrow;
    }
  }

  @override
  Future<MangaDetail?> offlineDetail(
    String sourceId,
    String bookId,
    String chapterId,
  ) async {
    final data = await _jsonRequest(
      'GET',
      '/v1/reader/offline',
      query: {
        'source': sourceId,
        'id': bookId,
        if (chapterId.isNotEmpty) 'chapter': chapterId,
      },
    );
    final detail = data['detail'];
    return detail == null
        ? null
        : MangaDetail.fromJson(detail as Map<String, Object?>);
  }

  @override
  Future<DownloadSummary> downloadSummary({DownloadSummary? after}) async {
    final generation = _waitGeneration;
    try {
      return DownloadSummary.fromJson(
        await _jsonRequest(
          'GET',
          '/v1/downloads/summary',
          query: after == null
              ? null
              : {'epoch': after.epoch, 'after': '${after.cursor}'},
          onRequest: after == null
              ? null
              : (request) {
                  if (generation != _waitGeneration) {
                    request.abort();
                  } else {
                    _downloadWait = request;
                  }
                },
        ),
      );
    } finally {
      if (after != null && generation == _waitGeneration) _downloadWait = null;
    }
  }

  @override
  void cancelDownloadWait() {
    _waitGeneration++;
    _downloadWait?.abort();
    _downloadWait = null;
  }

  @override
  Future<AppSettings> patchSettings(
    int baseRevision,
    Map<String, Object?> changes,
  ) async {
    final data = await _jsonRequest(
      'PATCH',
      '/v1/settings',
      body: {'baseRevision': baseRevision, 'changes': changes},
    );
    return AppSettings.fromJson(data);
  }

  Uri _uri(String path, [Map<String, String>? query]) =>
      Uri.http(endpoint.addr, path, query);

  Future<Map<String, Object?>> _jsonRequest(
    String method,
    String path, {
    Map<String, String>? query,
    Object? body,
    void Function(HttpClientRequest)? onRequest,
  }) async {
    final req = await _client.openUrl(method, _uri(path, query));
    req.followRedirects = false;
    onRequest?.call(req);
    req.headers.set('X-Jove-Token', endpoint.token);
    if (body != null) {
      final encoded = utf8.encode(jsonEncode(body));
      req.headers.contentType = ContentType.json;
      req.contentLength = encoded.length;
      req.add(encoded);
    }
    final res = await req.close();
    final text = await utf8.decoder.bind(res).join();
    if (res.statusCode < 200 || res.statusCode >= 300) {
      String message = '请求失败 (${res.statusCode})';
      try {
        final decoded = jsonDecode(text);
        if (decoded is Map && decoded['error'] != null) {
          message = decoded['error'].toString();
        }
        if (res.statusCode == HttpStatus.conflict &&
            decoded is Map &&
            decoded['code'] == 'REVISION_CONFLICT' &&
            decoded['settings'] is Map<String, Object?>) {
          throw SettingsConflict(
            AppSettings.fromJson(decoded['settings'] as Map<String, Object?>),
          );
        }
        if (res.statusCode == HttpStatus.conflict &&
            decoded is Map &&
            decoded['code'] == 'REVISION_CONFLICT') {
          throw const LibraryConflict();
        }
      } on FormatException {
        // 旧版核心用纯文本返回未注册的路由。
      }
      throw _CoreHttpError(message, res.statusCode);
    }
    if (text.trim().isEmpty) return <String, Object?>{};
    return (jsonDecode(text) as Map).cast<String, Object?>();
  }

  Future<Uint8List> _bytesRequest(
    String path,
    Map<String, String> query, {
    Future<void>? cancel,
  }) async {
    const canceled = HttpException('已取消图片请求');
    var stopped = false;
    HttpClientRequest? pending;
    StreamIterator<List<int>>? body;
    // 收到响应头后 abort 已经无效，必须取消响应流，不能关闭共用客户端。
    unawaited(
      cancel?.then((_) async {
        stopped = true;
        pending?.abort(canceled);
        await body?.cancel();
      }),
    );
    final builder = BytesBuilder(copy: false);
    final HttpClientResponse res;
    try {
      final req = await _client.getUrl(_uri(path, query));
      pending = req;
      req.followRedirects = false;
      req.headers.set('X-Jove-Token', endpoint.token);
      if (stopped) req.abort(canceled);
      res = await req.close();
      pending = null;
      if (stopped) {
        await res.listen(null).cancel();
        throw canceled;
      }
      final chunks = StreamIterator<List<int>>(res);
      body = chunks;
      while (await chunks.moveNext() && !stopped) {
        builder.add(chunks.current);
      }
      if (stopped) throw canceled;
    } finally {
      pending = null;
      body = null;
    }
    if (res.statusCode != HttpStatus.ok) {
      String message = '图片读取失败 (${res.statusCode})';
      try {
        final decoded = jsonDecode(utf8.decode(builder.takeBytes()));
        if (decoded is Map && decoded['error'] != null) {
          message = decoded['error'].toString();
        }
      } catch (_) {
        // 忽略非 JSON 错误体。
      }
      throw HttpException(message);
    }
    final bytes = builder.takeBytes();
    if (bytes.isEmpty) {
      throw const HttpException('图片数据为空');
    }
    return bytes;
  }

  @override
  Future<List<SourceDescriptor>> listSources() async {
    final data = await _jsonRequest('GET', '/v1/sources');
    final list = (data['sources'] as List? ?? const <Object?>[])
        .whereType<Map<String, Object?>>();
    return list.map(SourceDescriptor.fromJson).toList();
  }

  @override
  Future<List<SourceDescriptor>> setSourceEnabled(
    String sourceId,
    bool enabled,
  ) async {
    final data = await _jsonRequest(
      'POST',
      '/v1/sources/toggle',
      body: <String, Object?>{'sourceId': sourceId, 'enabled': enabled},
    );
    final list = (data['sources'] as List? ?? const <Object?>[])
        .whereType<Map<String, Object?>>();
    return list.map(SourceDescriptor.fromJson).toList();
  }

  @override
  Future<SourceProbeResult> probeSource(String sourceId) async {
    final data = await _jsonRequest(
      'POST',
      '/v1/sources/probe',
      body: <String, Object?>{'sourceId': sourceId},
    );
    return SourceProbeResult.fromJson(data);
  }

  @override
  Future<DiscoverResponse> discover({
    required String sourceId,
    required String kind,
    int page = 1,
  }) async {
    final data = await _jsonRequest(
      'GET',
      '/v1/discover',
      query: <String, String>{
        'source': sourceId,
        'kind': kind,
        'page': '$page',
      },
    );
    return DiscoverResponse.fromJson(data);
  }

  @override
  Future<SearchResponse> search({
    required String query,
    String sourceId = 'all',
    int page = 1,
  }) async {
    final data = await _jsonRequest(
      'GET',
      '/v1/search',
      query: <String, String>{'q': query, 'source': sourceId, 'page': '$page'},
    );
    return SearchResponse.fromJson(data);
  }

  @override
  Future<MangaDetail> getDetail(String sourceId, String bookId) async {
    final data = await _jsonRequest(
      'GET',
      '/v1/detail',
      query: <String, String>{'source': sourceId, 'id': bookId},
    );
    return MangaDetail.fromJson(data);
  }

  @override
  Future<ChapterManifest> getChapterManifest({
    required String sourceId,
    required String bookId,
    required String chapterId,
    required String chapterTitle,
    String editionKey = '',
    String chapterKey = '',
  }) async {
    final data = await _jsonRequest(
      'GET',
      '/v1/chapter/manifest',
      query: <String, String>{
        'source': sourceId,
        'book': bookId,
        'chapter': chapterId,
        'title': chapterTitle,
        if (editionKey.isNotEmpty) 'editionKey': editionKey,
        if (chapterKey.isNotEmpty) 'chapterKey': chapterKey,
      },
    );
    return ChapterManifest.fromJson(data);
  }

  @override
  Future<Uint8List> fetchImageBytes(String imageToken) =>
      _bytesRequest('/v1/image', <String, String>{'token': imageToken});

  @override
  Future<Uint8List> fetchCoverBytes({
    required String sourceId,
    required String bookId,
    required String coverUrl,
    String altCoverUrl = '',
    bool localOnly = false,
  }) async {
    // 旧核心会忽略 localOnly 并回源，不能向它发本机封面请求。
    if (localOnly && !_localCover) throw const HttpException('无本地封面');
    return _bytesRequest('/v1/cover', <String, String>{
      'source': sourceId,
      'id': bookId,
      'url': coverUrl,
      if (localOnly) 'localOnly': '1',
      if (altCoverUrl.isNotEmpty) 'alt': altCoverUrl,
    });
  }

  @override
  Future<List<ShelfEntry>> listShelf() async {
    final data = await _jsonRequest('GET', '/v1/shelf');
    final list = (data['items'] as List? ?? const <Object?>[])
        .whereType<Map<String, Object?>>();
    return list.map(ShelfEntry.fromJson).toList();
  }

  @override
  Future<List<ShelfEntry>> saveToShelf(ShelfEntry entry) async {
    final data = await _jsonRequest('POST', '/v1/shelf', body: entry.toJson());
    final list = (data['items'] as List? ?? const <Object?>[])
        .whereType<Map<String, Object?>>();
    return list.map(ShelfEntry.fromJson).toList();
  }

  @override
  Future<List<ShelfEntry>> removeFromShelf(String bookKey) async {
    final data = await _jsonRequest(
      'DELETE',
      '/v1/shelf',
      query: <String, String>{'bookKey': bookKey},
    );
    final list = (data['items'] as List? ?? const <Object?>[])
        .whereType<Map<String, Object?>>();
    return list.map(ShelfEntry.fromJson).toList();
  }

  @override
  Future<List<HistoryEntry>> listHistory() async {
    final data = await _jsonRequest('GET', '/v1/history');
    final list = (data['items'] as List? ?? const <Object?>[])
        .whereType<Map<String, Object?>>();
    return list.map(HistoryEntry.fromJson).toList();
  }

  @override
  Future<void> saveProgress({
    required ReadingAnchor anchor,
    required String title,
    required String coverUrl,
    String altCoverUrl = '',
  }) async {
    if (ReadingPolicy.incognito(this)) return;
    // 新版位置必须由会话提交；旧核心也不能收到它不认识的新版锚点。
    if (reader != null ||
        anchor.schemaVersion != 1 ||
        anchor.manifestRevision.isNotEmpty) {
      throw const LibraryConflict();
    }
    final receipt = await _jsonRequest(
      'POST',
      '/v1/progress',
      body: <String, Object?>{
        'anchor': anchor.toJson(),
        'title': title,
        'coverUrl': coverUrl,
        'altCoverUrl': altCoverUrl,
      },
    );
    if (receipt['ok'] != true) throw const FormatException('进度保存回执无效');
  }

  @override
  Future<DownloadsOverview> getDownloadsOverview() async {
    final data = await _jsonRequest('GET', '/v1/downloads');
    return DownloadsOverview.fromJson(data);
  }

  @override
  Future<List<DownloadTask>> enqueueDownload({
    required MangaDetail detail,
    required List<ChapterSummary> chapters,
  }) async {
    final data = await _jsonRequest(
      'POST',
      '/v1/downloads',
      body: <String, Object?>{
        'sourceId': detail.sourceId,
        'bookId': detail.bookId,
        'bookTitle': detail.title,
        'coverUrl': detail.coverUrl,
        'defaultMode': detail.defaultMode.wire,
        'chapters': chapters.map((c) => c.toJson()).toList(),
      },
    );
    final list = (data['tasks'] as List? ?? const <Object?>[])
        .whereType<Map<String, Object?>>();
    return list.map(DownloadTask.fromJson).toList();
  }

  @override
  Future<DownloadsOverview> downloadAction({
    required String action,
    String taskId = '',
    String bookKey = '',
    String chapterId = '',
  }) async {
    final data = await _jsonRequest(
      'POST',
      '/v1/downloads/action',
      body: <String, Object?>{
        'action': action,
        'taskId': taskId,
        'bookKey': bookKey,
        'chapterId': chapterId,
      },
    );
    return DownloadsOverview.fromJson(data);
  }

  @override
  Future<void> clearCache() async {
    await _jsonRequest('POST', '/v1/cache/clear');
  }

  @override
  Future<AppSettings> getSettings() async {
    final data = await _jsonRequest('GET', '/v1/settings');
    return AppSettings.fromJson(data);
  }

  @override
  Future<AppSettings> saveSettings(AppSettings settings) async {
    final data = await _jsonRequest(
      'POST',
      '/v1/settings',
      body: settings.toJson(),
    );
    return AppSettings.fromJson(data);
  }

  @override
  void dispose() {
    _client.close(force: true);
  }
}
