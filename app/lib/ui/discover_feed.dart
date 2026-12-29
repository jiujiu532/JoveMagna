part of 'discover_tab.dart';

enum _SourceStatusTone { loading, ok, empty, partial, error }

/// 游标属于单源的当前页。重试沿用它，只有主动翻页才前进。
class _SourcePage {
  _SourcePage(this.source);

  final SourceDescriptor source;
  String cursor = '';
  BrowseBatch? result;

  bool get retryable =>
      result?.status == 'error' || result?.status == 'partial';

  _SourceStatusTone toneOf(int count) => switch (result?.status) {
    null => _SourceStatusTone.loading,
    'partial' => _SourceStatusTone.partial,
    'error' => _SourceStatusTone.error,
    _ => count == 0 ? _SourceStatusTone.empty : _SourceStatusTone.ok,
  };

  bool canAdvance(String kind) {
    final next = result?.nextCursor ?? '';
    return result?.status == 'ok' &&
        next.isNotEmpty &&
        next != cursor &&
        kind != 'id' &&
        kind != 'weekly' &&
        (kind != 'search' || source.operations.contains('searchPage'));
  }

  String label(int count) {
    final error = result?.error ?? '';
    return switch (result?.status) {
      null => '加载中',
      'partial' => '部分返回 · $count 本',
      'error' when error == '连接中断' => error,
      'error'
          when RegExp(
            r'超时|timeout|timed out|deadline exceeded',
            caseSensitive: false,
          ).hasMatch(error) =>
        '超时',
      'error' => '失败',
      _ => count == 0 ? '无匹配' : '$count 本',
    };
  }
}

/// 一次已提交的查询。分源、混排与「仅看此源」共用同一批数据，不读取输入框草稿。
class _DiscoverFeed {
  _DiscoverFeed(
    this.api,
    this.kind,
    this.query,
    this.notify, {
    this.period = '',
  });

  final BrowseApi api;
  final String kind;
  final String query;
  final String period;
  final VoidCallback notify;
  static int _serial = 0;
  final pages = <String, _SourcePage>{};
  final _pending = <StreamIterator<BrowseBatch>, Set<String>>{};
  final _cards = <(String, String), ({String cursor, MangaSummary item})>{};

  Iterable<MangaSummary> get items => _cards.values.map((card) => card.item);

  Future<void> include(Iterable<SourceDescriptor> sources) {
    final missing = <String>[];
    for (final source in sources) {
      if (pages.containsKey(source.id)) continue;
      pages[source.id] = _SourcePage(source);
      missing.add(source.id);
    }
    return _fetch(missing, '');
  }

  Future<void> loadPage(_SourcePage page) {
    if (pages[page.source.id] != page || page.result == null) {
      return Future.value();
    }
    if (page.canAdvance(kind)) {
      page.cursor = page.result!.nextCursor;
    } else if (!page.retryable) {
      return Future.value();
    }
    page.result = null;
    return _fetch([page.source.id], page.cursor);
  }

  Future<void> _fetch(List<String> ids, String cursor) async {
    if (ids.isEmpty) return;
    final remaining = ids.toSet();
    StreamIterator<BrowseBatch>? reader;
    try {
      reader = StreamIterator(
        api.streamEx(
          requestId: 'discover-${++_serial}',
          kind: kind,
          query: query,
          sourceIds: ids,
          cursor: cursor,
          period: period,
        ),
      );
      _pending[reader] = remaining;
      while (await reader.moveNext()) {
        // 取消可能恰好发生在 moveNext 完成与本次回调之间。
        if (!_pending.containsKey(reader)) return;
        final batch = reader.current;
        if (!remaining.remove(batch.sourceId)) continue;
        final page = pages[batch.sourceId]!;
        page.result = batch;
        if (batch.status != 'error') _replacePage(batch, cursor);
        notify();
      }
    } catch (_) {
      // 断流只影响尚未返回的来源，不把底层异常或请求地址展示给用户。
    } finally {
      if ((reader == null || _pending.remove(reader) != null) &&
          remaining.isNotEmpty) {
        _interrupt(remaining);
        notify();
      }
    }
  }

  void _replacePage(BrowseBatch batch, String cursor) {
    // 保留首次出现的位置。重试部分结果时只移除该页缺失项，不覆盖前页的重复作品。
    final incoming = {
      for (final item in batch.items)
        (item.sourceId, item.bookKey.isEmpty ? item.bookId : item.bookKey):
            item,
    };
    _cards.removeWhere(
      (key, card) =>
          key.$1 == batch.sourceId &&
          card.cursor == cursor &&
          !incoming.containsKey(key),
    );
    for (final entry in incoming.entries) {
      final previous = _cards[entry.key];
      if (previous == null || previous.cursor == cursor) {
        _cards[entry.key] = (cursor: cursor, item: entry.value);
      }
    }
  }

  void _interrupt(Iterable<String> ids) {
    for (final id in ids) {
      pages[id]?.result = BrowseBatch(
        sourceId: id,
        status: 'error',
        error: '连接中断',
      );
    }
  }

  void retainSources(Set<String> enabled) {
    if (pages.keys.every(enabled.contains)) return;
    pages.removeWhere((id, _) => !enabled.contains(id));
    _cards.removeWhere((key, _) => !enabled.contains(key.$1));
    for (final reader in _pending.keys.toList()) {
      final ids = _pending[reader]!;
      // 同一条流里仍可能有可用来源。核心负责中止停用源，界面只丢弃它的迟到结果。
      ids.retainAll(enabled);
      if (ids.isNotEmpty) continue;
      _pending.remove(reader);
      unawaited(reader.cancel());
    }
  }

  void dispose() {
    for (final reader in _pending.keys) {
      unawaited(reader.cancel());
    }
    _pending.clear();
  }
}
