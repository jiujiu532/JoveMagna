part of 'core_api.dart';

/// 0.8.0 发现专区、稍后阅读、搜索快捷方式与关键词屏蔽协议（`discoverFavV1` 能力协商后暴露）。
abstract interface class DiscoverFavApi {
  Future<List<ReadLaterEntry>> listReadLater();

  Future<List<ReadLaterEntry>> upsertReadLater(List<ReadLaterEntry> items);

  Future<List<ReadLaterEntry>> removeReadLater(
    List<String> bookKeys, {
    bool clearAll = false,
  });

  Future<List<ReadLaterEntry>> moveReadLaterToShelf(
    List<String> bookKeys, {
    String category = '默认',
  });

  Future<List<SearchShortcut>> listSearchShortcuts();

  Future<SearchShortcut> saveSearchShortcut(SearchShortcut draft);

  Future<List<SearchShortcut>> deleteSearchShortcut(
    String id, {
    bool clearAll = false,
  });

  Future<List<KeywordBlockRule>> listBlockRules();

  Future<KeywordBlockRule> saveBlockRule(KeywordBlockRule draft);

  Future<List<KeywordBlockRule>> deleteBlockRule(String id);
}

class _LoopbackDiscoverFav implements DiscoverFavApi {
  const _LoopbackDiscoverFav(this._api);

  final LoopbackCoreApi _api;

  List<ReadLaterEntry> _decodeReadLater(Map<String, Object?> data) {
    final raw = data['items'];
    if (raw is! List) return const <ReadLaterEntry>[];
    return raw
        .whereType<Map<Object?, Object?>>()
        .map((m) => ReadLaterEntry.fromJson(m.cast<String, Object?>()))
        .toList();
  }

  List<SearchShortcut> _decodeShortcuts(Map<String, Object?> data) {
    final raw = data['items'];
    if (raw is! List) return const <SearchShortcut>[];
    return raw
        .whereType<Map<Object?, Object?>>()
        .map((m) => SearchShortcut.fromJson(m.cast<String, Object?>()))
        .toList();
  }

  List<KeywordBlockRule> _decodeBlocks(Map<String, Object?> data) {
    final raw = data['items'];
    if (raw is! List) return const <KeywordBlockRule>[];
    return raw
        .whereType<Map<Object?, Object?>>()
        .map((m) => KeywordBlockRule.fromJson(m.cast<String, Object?>()))
        .toList();
  }

  @override
  Future<List<ReadLaterEntry>> listReadLater() async {
    final data = await _api._jsonRequest('GET', '/v1/read-later');
    return _decodeReadLater(data);
  }

  @override
  Future<List<ReadLaterEntry>> upsertReadLater(
    List<ReadLaterEntry> items,
  ) async {
    final data = await _api._jsonRequest(
      'POST',
      '/v1/read-later',
      body: <String, Object?>{
        'action': 'upsert',
        'items': items.map((e) => e.toJson()).toList(),
      },
    );
    return _decodeReadLater(data);
  }

  @override
  Future<List<ReadLaterEntry>> removeReadLater(
    List<String> bookKeys, {
    bool clearAll = false,
  }) async {
    final data = await _api._jsonRequest(
      'POST',
      '/v1/read-later',
      body: <String, Object?>{
        'action': clearAll ? 'clear' : 'remove',
        if (!clearAll) 'bookKeys': bookKeys,
      },
    );
    return _decodeReadLater(data);
  }

  @override
  Future<List<ReadLaterEntry>> moveReadLaterToShelf(
    List<String> bookKeys, {
    String category = '默认',
  }) async {
    final data = await _api._jsonRequest(
      'POST',
      '/v1/read-later',
      body: <String, Object?>{
        'action': 'move_to_shelf',
        'bookKeys': bookKeys,
        'category': category,
      },
    );
    return _decodeReadLater(data);
  }

  @override
  Future<List<SearchShortcut>> listSearchShortcuts() async {
    final data = await _api._jsonRequest('GET', '/v1/search/shortcuts');
    return _decodeShortcuts(data);
  }

  @override
  Future<SearchShortcut> saveSearchShortcut(SearchShortcut draft) async {
    final data = await _api._jsonRequest(
      'POST',
      '/v1/search/shortcuts',
      body: draft.toJson(),
    );
    if (data['item'] is Map) {
      return SearchShortcut.fromJson(
        (data['item']! as Map).cast<String, Object?>(),
      );
    }
    return draft;
  }

  @override
  Future<List<SearchShortcut>> deleteSearchShortcut(
    String id, {
    bool clearAll = false,
  }) async {
    final data = await _api._jsonRequest(
      'DELETE',
      '/v1/search/shortcuts',
      query: clearAll
          ? const <String, String>{'all': '1'}
          : <String, String>{'id': id},
    );
    return _decodeShortcuts(data);
  }

  @override
  Future<List<KeywordBlockRule>> listBlockRules() async {
    final data = await _api._jsonRequest('GET', '/v1/blocks');
    return _decodeBlocks(data);
  }

  @override
  Future<KeywordBlockRule> saveBlockRule(KeywordBlockRule draft) async {
    final data = await _api._jsonRequest(
      'POST',
      '/v1/blocks',
      body: draft.toJson(),
    );
    if (data['item'] is Map) {
      return KeywordBlockRule.fromJson(
        (data['item']! as Map).cast<String, Object?>(),
      );
    }
    return draft;
  }

  @override
  Future<List<KeywordBlockRule>> deleteBlockRule(String id) async {
    final data = await _api._jsonRequest(
      'DELETE',
      '/v1/blocks',
      query: <String, String>{'id': id},
    );
    return _decodeBlocks(data);
  }
}
