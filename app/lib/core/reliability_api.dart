part of 'core_api.dart';

/// B4/M4 可靠性扩展协议（`reliabilityV1` 能力协商后暴露）：
/// 覆盖阅读历史时间线清理、发现页搜索历史持久化、本机备份导出/预览/幂等恢复。
abstract interface class ReliabilityApi {
  Future<List<HistoryEntry>> clearHistory({
    String eventId = '',
    String bookKey = '',
    bool all = false,
  });

  Future<List<SearchHistoryItem>> listSearchHistory();

  Future<List<SearchHistoryItem>> recordSearchHistory({
    required String query,
    String kind = 'search',
    String sourceId = '',
  });

  Future<List<SearchHistoryItem>> deleteSearchHistory({
    String query = '',
    String kind = '',
    String? sourceId,
    bool all = false,
  });

  Future<Uint8List> exportBackupBytes();

  Future<BackupPreview> previewBackup(Uint8List bytes);

  Future<BackupApplyResult> applyBackup({
    required String previewId,
    required String digest,
    String mode = 'merge',
    bool includeSettings = true,
  });
}

class _LoopbackReliability implements ReliabilityApi {
  const _LoopbackReliability(this._api);

  final LoopbackCoreApi _api;

  @override
  Future<List<HistoryEntry>> clearHistory({
    String eventId = '',
    String bookKey = '',
    bool all = false,
  }) async {
    final data = await _api._jsonRequest(
      'POST',
      '/v1/history/clear',
      body: <String, Object?>{
        if (eventId.isNotEmpty) 'eventId': eventId,
        if (bookKey.isNotEmpty) 'bookKey': bookKey,
        'all': all,
      },
    );
    return _decodeHistoryList(data['items']);
  }

  @override
  Future<List<SearchHistoryItem>> listSearchHistory() async {
    final data = await _api._jsonRequest('GET', '/v1/search/history');
    return _decodeSearchHistoryList(data['items']);
  }

  @override
  Future<List<SearchHistoryItem>> recordSearchHistory({
    required String query,
    String kind = 'search',
    String sourceId = '',
  }) => _mutateSearchHistory(
    action: 'record',
    query: query,
    kind: kind,
    sourceId: sourceId.isEmpty ? null : sourceId,
  );

  @override
  Future<List<SearchHistoryItem>> deleteSearchHistory({
    String query = '',
    String kind = '',
    String? sourceId,
    bool all = false,
  }) => _mutateSearchHistory(
    action: all ? 'clear' : 'delete',
    query: query,
    kind: kind,
    sourceId: all ? null : sourceId,
  );

  Future<List<SearchHistoryItem>> _mutateSearchHistory({
    required String action,
    String query = '',
    String kind = '',
    String? sourceId,
  }) async {
    if (action == 'record' && ReadingPolicy.incognito(_api)) return const [];
    final data = await _api._jsonRequest(
      'POST',
      '/v1/search/history',
      body: <String, Object?>{
        'action': action,
        if (query.isNotEmpty) 'query': query,
        if (kind.isNotEmpty) 'kind': kind,
        'sourceId': ?sourceId,
      },
    );
    return _decodeSearchHistoryList(data['items']);
  }

  @override
  Future<Uint8List> exportBackupBytes() =>
      _api._bytesRequest('/v1/backup/export', const <String, String>{});

  @override
  Future<BackupPreview> previewBackup(Uint8List bytes) async {
    if (bytes.isEmpty || bytes.length > 16 * 1024 * 1024) {
      throw const FormatException('备份文件为空或超出 16 MiB 大小上限');
    }
    final req = await _api._client.openUrl(
      'POST',
      _api._uri('/v1/backup/preview'),
    );
    req.followRedirects = false;
    req.headers.set('X-Jove-Token', _api.endpoint.token);
    req.headers.contentType = ContentType.json;
    req.contentLength = bytes.length;
    req.add(bytes);
    final res = await req.close();
    final rawText = await utf8.decoder.bind(res).join();
    if (res.statusCode < 200 || res.statusCode >= 300) {
      var message = '备份预览失败 (${res.statusCode})';
      try {
        final errObj = jsonDecode(rawText);
        if (errObj is Map && errObj['error'] != null) {
          message = errObj['error'].toString();
        }
        if (res.statusCode == HttpStatus.conflict &&
            errObj is Map &&
            errObj['code'] == 'REVISION_CONFLICT') {
          throw const LibraryConflict();
        }
      } on FormatException {
        // 忽略非 JSON 错误体
      }
      throw _CoreHttpError(message, res.statusCode);
    }
    final decoded = jsonDecode(rawText);
    if (decoded is! Map) {
      throw const FormatException('备份预览返回格式异常');
    }
    final preview = BackupPreview.fromJson(decoded.cast<String, Object?>());
    if (preview.previewId.isEmpty || preview.digest.isEmpty) {
      throw const FormatException('备份预览缺少确认令牌');
    }
    return preview;
  }

  @override
  Future<BackupApplyResult> applyBackup({
    required String previewId,
    required String digest,
    String mode = 'merge',
    bool includeSettings = true,
  }) async {
    if (previewId.trim().isEmpty || digest.trim().isEmpty) {
      throw const FormatException('缺少备份确认令牌');
    }
    final data = await _api._jsonRequest(
      'POST',
      '/v1/backup/apply',
      body: <String, Object?>{
        'previewId': previewId,
        'digest': digest,
        'mode': mode,
        'includeSettings': includeSettings,
      },
    );
    return BackupApplyResult.fromJson(data);
  }

  static List<HistoryEntry> _decodeHistoryList(Object? raw) {
    if (raw is! List) return const <HistoryEntry>[];
    return raw
        .whereType<Map<Object?, Object?>>()
        .map((m) => HistoryEntry.fromJson(m.cast<String, Object?>()))
        .toList();
  }

  static List<SearchHistoryItem> _decodeSearchHistoryList(Object? raw) {
    if (raw is! List) return const <SearchHistoryItem>[];
    return raw
        .whereType<Map<Object?, Object?>>()
        .map((m) => SearchHistoryItem.fromJson(m.cast<String, Object?>()))
        .toList();
  }
}
