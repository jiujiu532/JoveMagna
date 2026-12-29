part of 'core_api.dart';

abstract interface class BrowseApi {
  Stream<BrowseBatch> stream({
    required String requestId,
    required String kind,
    required List<String> sourceIds,
    String query = '',
    String cursor = '',
  });
}

/// 可选扩展浏览契约（如 JM 排行榜 `period=day|week|month|all`），保持既有 `BrowseApi` 实现 100% 兼容。
abstract interface class PeriodBrowseApi implements BrowseApi {
  Stream<BrowseBatch> streamWithPeriod({
    required String requestId,
    required String kind,
    required List<String> sourceIds,
    String query = '',
    String cursor = '',
    String period = '',
  });
}

extension BrowseApiPeriodX on BrowseApi {
  Stream<BrowseBatch> streamEx({
    required String requestId,
    required String kind,
    required List<String> sourceIds,
    String query = '',
    String cursor = '',
    String period = '',
  }) {
    final self = this;
    if (self is PeriodBrowseApi) {
      return self.streamWithPeriod(
        requestId: requestId,
        kind: kind,
        sourceIds: sourceIds,
        query: query,
        cursor: cursor,
        period: period,
      );
    }
    return stream(
      requestId: requestId,
      kind: kind,
      sourceIds: sourceIds,
      query: query,
      cursor: cursor,
    );
  }
}

/// started 和 done 是传输边界；界面只接收已归属到本次请求的来源结果。
class BrowseBatch {
  const BrowseBatch({
    required this.sourceId,
    required this.status,
    this.items = const [],
    this.nextCursor = '',
    this.error = '',
    this.latencyMs = 0,
  });
  final String sourceId;
  final String status;
  final List<MangaSummary> items;
  final String nextCursor;
  final String error;
  final int latencyMs;
}

class _LoopbackBrowse implements PeriodBrowseApi {
  const _LoopbackBrowse(this.core);
  final LoopbackCoreApi core;

  @override
  Stream<BrowseBatch> stream({
    required String requestId,
    required String kind,
    required List<String> sourceIds,
    String query = '',
    String cursor = '',
  }) => streamWithPeriod(
    requestId: requestId,
    kind: kind,
    sourceIds: sourceIds,
    query: query,
    cursor: cursor,
  );

  @override
  Stream<BrowseBatch> streamWithPeriod({
    required String requestId,
    required String kind,
    required List<String> sourceIds,
    String query = '',
    String cursor = '',
    String period = '',
  }) {
    late StreamController<BrowseBatch> out;
    HttpClientRequest? request;
    StreamSubscription<String>? lines;
    var closed = false;
    var started = false;
    final pending = sourceIds.toSet();

    Future<void> stop() async {
      closed = true;
      if (lines == null) request?.abort();
      await lines?.cancel();
    }

    void finish([Object? error]) {
      if (closed) return;
      if (error != null) out.addError(error);
      unawaited(stop());
      unawaited(out.close());
    }

    void accept(String line) {
      if (closed || line.isEmpty) return;
      try {
        final event = jsonDecode(line) as Map<String, Object?>;
        if (event['requestId'] != requestId) throw const FormatException();
        if (!started && event['type'] == 'started') {
          started = true;
          return;
        }
        if (!started) throw const FormatException();
        if (event['type'] == 'done') {
          finish(pending.isEmpty ? null : const FormatException('来源结果不完整'));
          return;
        }
        final source = event['sourceId'] as String;
        final status = event['status'] as String;
        if (event['type'] != 'sourceResult' ||
            !pending.remove(source) ||
            !const {'ok', 'empty', 'partial', 'error'}.contains(status)) {
          throw const FormatException();
        }
        final items = (event['items'] as List? ?? const [])
            .map((item) => MangaSummary.fromJson(item as Map<String, Object?>))
            .toList();
        if (items.any((item) => item.sourceId != source)) {
          throw const FormatException();
        }
        out.add(
          BrowseBatch(
            sourceId: source,
            status: status,
            items: items,
            latencyMs: (event['latencyMs'] as num?)?.toInt() ?? 0,
            nextCursor: event['nextCursor'] as String? ?? '',
            error: event['error'] as String? ?? '',
          ),
        );
      } catch (_) {
        finish(const FormatException('来源数据格式异常'));
      }
    }

    Future<void> open() async {
      try {
        final req = await core._client.getUrl(
          core._uri('/v1/browse/stream', {
            'requestId': requestId,
            'kind': kind,
            'sourceIds': sourceIds.join(','),
            if (query.isNotEmpty) 'query': query,
            if (cursor.isNotEmpty) 'cursor': cursor,
            if (period.isNotEmpty) 'period': period,
          }),
        );
        request = req;
        if (closed) {
          req.abort();
          return;
        }
        req.headers.set('X-Jove-Token', core.endpoint.token);
        final res = await req.close();
        if (closed || res.statusCode != HttpStatus.ok) {
          await res.listen(null).cancel();
          finish(const HttpException('无法获取来源结果'));
          return;
        }
        // 字符可能跨块，一个块也可能包含多行，不能按网络块解 JSON。
        lines = utf8.decoder
            .bind(res)
            .transform(const LineSplitter())
            .listen(
              accept,
              onError: (Object _) => finish(const HttpException('来源连接中断')),
              onDone: () => finish(const HttpException('来源连接提前结束')),
            );
      } catch (_) {
        finish(const HttpException('来源连接失败'));
      }
    }

    out = StreamController<BrowseBatch>(
      onListen: () => unawaited(open()),
      onCancel: stop,
    );
    return out.stream;
  }
}
