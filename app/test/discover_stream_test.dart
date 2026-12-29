import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:jovecomic_app/core/core_api.dart';
import 'package:jovecomic_app/core/models.dart';
import 'package:jovecomic_app/core/theme.dart';
import 'package:jovecomic_app/ui/discover_tab.dart';
import 'package:material_ui/material_ui.dart';

import 'fake_core_api.dart';

SourceDescriptor _source(
  String id, {
  bool enabled = true,
  Set<String> operations = const {'popular', 'latest', 'search'},
}) => SourceDescriptor(
  id: id,
  name: id,
  baseUrl: '',
  icon: '',
  kind: id == 'JM' ? 'jm' : 'general',
  defaultMode: ReadingMode.paged,
  enabled: enabled,
  operations: operations,
);

final _jm = _source(
  'JM',
  operations: {'popular', 'latest', 'search', 'searchPage', 'id', 'tag'},
);

class _Request {
  _Request(this.id, this.kind, this.sources, this.query, this.cursor);

  final String id;
  final String kind;
  final List<String> sources;
  final String query;
  final String cursor;
  final batches = StreamController<BrowseBatch>(sync: true);

  void send(
    String source,
    List<String> books, {
    String status = 'ok',
    String next = '',
    String error = '',
  }) {
    batches.add(
      BrowseBatch(
        sourceId: source,
        status: status,
        error: error,
        nextCursor: next,
        items: [
          for (final book in books)
            MangaSummary(
              sourceId: source,
              bookId: book,
              bookKey: '$source::$book',
              title: '同名作品也要按来源和作品键分开显示',
              coverUrl: '',
              defaultMode: ReadingMode.paged,
            ),
        ],
      ),
    );
  }
}

class _Api extends FakeCoreApi implements BrowseApi {
  _Api({this.legacy = false});
  final bool legacy;
  final requests = <_Request>[];
  final legacyPages = <int>[];
  final legacySearches = <String>[];
  Future<DiscoverResponse>? pendingDiscover;
  Future<SearchResponse>? pendingSearch;
  int consumed = 0;

  @override
  BrowseApi? get browse => legacy ? null : this;

  @override
  Stream<BrowseBatch> stream({
    required String requestId,
    required String kind,
    required List<String> sourceIds,
    String query = '',
    String cursor = '',
  }) {
    final request = _Request(requestId, kind, sourceIds, query, cursor);
    requests.add(request);
    return request.batches.stream;
  }

  @override
  Future<DiscoverResponse> discover({
    required String sourceId,
    required String kind,
    int page = 1,
  }) {
    legacyPages.add(page);
    return pendingDiscover ??
        super.discover(sourceId: sourceId, kind: kind, page: page);
  }

  @override
  Future<SearchResponse> search({
    required String query,
    String sourceId = 'all',
    int page = 1,
  }) {
    legacySearches.add(query);
    return pendingSearch ??
        super.search(query: query, sourceId: sourceId, page: page);
  }
}

Finder _key(String id) => find.byKey(Key(id));
Finder _card(String id) => _key('discover-card-$id');

Future<void> _show(
  WidgetTester tester,
  _Api api,
  List<SourceDescriptor> sources, {
  String? query,
  bool jmTag = false,
  bool largeText = false,
  bool settle = true,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      theme: largeText
          ? buildJoveTheme(brightness: Brightness.dark, amoled: true)
          : buildJoveTheme(),
      home: Builder(
        builder: (context) => MediaQuery(
          data: MediaQuery.of(context).copyWith(
            textScaler: TextScaler.linear(largeText ? 2 : 1),
            disableAnimations: largeText,
          ),
          child: Scaffold(
            body: DiscoverTab(
              api: api,
              sources: sources,
              externalQuery: query,
              externalJMTag: jmTag,
              onExternalQueryHandled: () => api.consumed++,
              onOpenDetail: (item) => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => Scaffold(
                    appBar: AppBar(title: Text('详情 ${item.bookKey}')),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    ),
  );
  if (settle) await tester.pumpAndSettle();
}

Future<void> _toggleDuringLegacyRequest(
  WidgetTester tester,
  _Api api, {
  String? query,
}) async {
  // 整包未到时进度圈一直转，不等待动画结束。
  await _show(
    tester,
    api,
    await api.listSources(),
    query: query,
    settle: false,
  );
  for (final enabled in [false, true]) {
    final sources = await api.setSourceEnabled('ManhwaClub', enabled);
    await _show(tester, api, sources, settle: false);
    expect(
      _key('source-chip-ManhwaClub'),
      enabled ? findsOneWidget : findsNothing,
    );
  }
}

Future<void> _submit(WidgetTester tester, String text) async {
  await tester.enterText(_key('discover-search-input'), text);
  await tester.tap(_key('discover-search-submit'));
  await tester.pumpAndSettle();
}

Future<void> _tap(WidgetTester tester, String id) async {
  final finder = _key(id);
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

void _size(WidgetTester tester, Size size) {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

void main() {
  testWidgets('末位快源不等慢源或结束即可点；返回保留位置，迟到分组与混排均不顶走卡片', (tester) async {
    _size(tester, const Size(390, 844));
    final api = _Api();
    await _show(tester, api, [
      _source('S'),
      _source('A'),
      _source('Q'),
    ], query: '夜行');
    final request = api.requests.single;
    expect(request.sources, ['S', 'A', 'Q']);
    expect((request.kind, request.query, api.consumed), ('search', '夜行', 1));
    request.send('Q', List.generate(24, (i) => '$i'));
    await tester.pumpAndSettle();
    expect(_card('Q::0').hitTestable(), findsOneWidget);
    expect(find.text('S: 加载中'), findsOneWidget);
    await tester.drag(_card('Q::0'), const Offset(-120, 0));
    await tester.pumpAndSettle();
    final book = _card('Q::2');
    final position = tester.getTopLeft(book);
    await tester.tap(book);
    await tester.pumpAndSettle();
    expect(find.text('详情 Q::2'), findsOneWidget);
    request.send('A', ['0']);
    await tester.pump();
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(book), position);
    expect(_card('A::0'), findsOneWidget);
    expect(find.text('夜行'), findsOneWidget);

    await _tap(tester, 'discover-view-toggle');
    await tester.drag(find.byType(CustomScrollView), const Offset(0, -260));
    await tester.pumpAndSettle();
    final visible = _card('Q::6');
    final before = tester.getTopLeft(visible);
    expect(visible.hitTestable(), findsOneWidget);
    request.send('S', ['0', '1']);
    // close 的完成回调可能在测试时钟外执行；在同一个测试时钟里验证流已关闭、订阅已释放。
    unawaited(request.batches.close());
    await tester.pumpAndSettle();
    expect(request.batches.isClosed, isTrue);
    expect(request.batches.hasListener, isFalse);
    expect(tester.getTopLeft(visible), before);
    await tester.tap(visible);
    await tester.pumpAndSettle();
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(visible), before);
    expect(api.requests, hasLength(1));
  });

  testWidgets('区分空结果、超时、部分与断流；重试只查失败源，不套用输入框草稿', (tester) async {
    _size(tester, const Size(1120, 850));
    final api = _Api();
    await _show(
      tester,
      api,
      ['A', 'B', 'C', 'D', 'E'].map((id) => _source(id)).toList(),
      query: '星海',
    );
    final first = api.requests.single;
    first.send('A', ['1']);
    first.send('B', ['2'], status: 'partial');
    first.send('C', [], status: 'error', error: '来源请求超时');
    first.send('D', [], status: 'empty');
    await tester.pumpAndSettle();
    expect(find.text('B: 部分返回 · 1 本'), findsOneWidget);
    expect(find.text('C: 超时'), findsOneWidget);
    expect(find.text('D: 无匹配'), findsOneWidget);
    expect(_key('discover-retry-D'), findsNothing);
    expect(_card('B::2'), findsOneWidget);
    await tester.enterText(_key('discover-search-input'), '还没提交');
    await _tap(tester, 'discover-retry-C');
    expect(api.requests, hasLength(2));
    final retry = api.requests.last;
    expect(retry.sources, ['C']);
    expect((retry.query, retry.kind, retry.cursor), ('星海', 'search', ''));
    first.batches.addError(const FormatException('断流测试'));
    await tester.pumpAndSettle();
    expect(find.text('E: 连接中断'), findsOneWidget);
    expect(find.text('C: 加载中'), findsOneWidget);
    expect(_key('discover-retry-A'), findsNothing);
    retry.send('C', ['1']);
    await tester.pumpAndSettle();
    await _tap(tester, 'discover-retry-B');
    expect(api.requests.last.sources, ['B']);
    expect(_card('B::2'), findsOneWidget);
    api.requests.last.send('B', ['3', '3']);
    await tester.pumpAndSettle();
    expect(_card('B::2'), findsNothing);
    expect(_card('B::3'), findsOneWidget);
    expect(_card('C::1'), findsOneWidget);
    expect(_card('A::1'), findsOneWidget);
    expect(find.text('还没提交'), findsOneWidget);
    expect(api.requests.map((r) => r.id).toSet(), hasLength(3));
    expect(api.legacySearches, isEmpty);
  });

  testWidgets('仅看此源和返回不重查；通用关键词无下一页，JM 重试只替换同游标页', (tester) async {
    final api = _Api();
    await _show(tester, api, [_source('A'), _jm], query: '回声');
    await tester.runAsync(
      () => precacheImage(
        MemoryImage(kValidPngBytes),
        tester.element(find.byType(DiscoverTab)),
      ),
    );
    final request = api.requests.single;
    request.send('A', ['1'], next: '2');
    request.send('JM', ['1'], next: '2');
    // close 的完成回调可能在测试时钟外执行；在同一个测试时钟里验证流已关闭、订阅已释放。
    unawaited(request.batches.close());
    await tester.pumpAndSettle();
    expect(request.batches.isClosed, isTrue);
    expect(request.batches.hasListener, isFalse);
    expect(_key('discover-next-A'), findsNothing);
    await _tap(tester, 'discover-only-JM');
    expect(_card('A::1'), findsNothing);
    expect(_card('JM::1'), findsOneWidget);
    await _tap(tester, 'source-chip-all');
    await _tap(tester, 'discover-view-toggle');
    expect(api.requests, hasLength(1));
    expect(_key('discover-next-A'), findsNothing);
    await _tap(tester, 'discover-next-JM');
    final page = api.requests.last;
    expect(page.sources, ['JM']);
    expect((page.kind, page.cursor), ('search', '2'));
    page.send('JM', ['1', '2'], status: 'partial');
    await tester.pumpAndSettle();
    expect(_card('JM::1'), findsOneWidget);
    expect(_card('JM::2'), findsOneWidget);
    await _tap(tester, 'discover-retry-JM');
    expect(api.requests.last.cursor, '2');
    api.requests.last.batches.addError(const FormatException());
    await tester.pumpAndSettle();
    expect(_card('JM::2'), findsOneWidget);
    await _tap(tester, 'discover-retry-JM');
    expect(api.requests.last.sources, ['JM']);
    expect(api.requests.last.cursor, '2');
    api.requests.last.send('JM', ['3'], next: '3');
    await tester.pumpAndSettle();
    expect(_card('JM::1'), findsOneWidget);
    expect(_card('JM::2'), findsNothing);
    expect(_card('JM::3'), findsOneWidget);
    expect(_card('A::1'), findsOneWidget);
    await _tap(tester, 'discover-next-JM');
    expect(api.requests.last.cursor, '3');
    expect(api.requests, hasLength(5));
  });

  testWidgets('换词、清空、停用和销毁取消订阅，迟到结果不污染当前来源', (tester) async {
    final api = _Api();
    final sources = [_source('A'), _source('B'), _source('C')];
    await _show(tester, api, sources);
    final popular = api.requests.single;
    await _submit(tester, '旧查询');
    expect(popular.batches.hasListener, isFalse);
    final old = api.requests.last;
    await _submit(tester, '新查询');
    expect(old.batches.hasListener, isFalse);
    old.send('A', ['old']);
    final current = api.requests.last;
    current.send('A', ['new']);
    await tester.pumpAndSettle();
    expect(_card('A::old'), findsNothing);
    expect(_card('A::new'), findsOneWidget);
    await _tap(tester, 'discover-search-clear');
    expect(current.batches.hasListener, isFalse);
    expect(api.requests.map((r) => r.kind), [
      'popular',
      'search',
      'search',
      'popular',
    ]);
    final list = api.requests.last;
    list.send('A', ['ready']);
    current.send('B', ['old']);
    await tester.pumpAndSettle();
    await _show(tester, api, [
      _source('A'),
      _source('B', enabled: false),
      _source('C'),
    ]);
    expect(list.batches.hasListener, isTrue);
    list.send('B', ['disabled']);
    list.send('C', ['late']);
    await tester.pumpAndSettle();
    expect(_card('A::ready'), findsOneWidget);
    expect(_card('A::new'), findsNothing);
    expect(_card('B::old'), findsNothing);
    expect(_card('B::disabled'), findsNothing);
    expect(_card('C::late'), findsOneWidget);
    expect(_key('source-chip-B'), findsNothing);
    expect(_key('discover-retry-C'), findsNothing);
    expect(api.requests, hasLength(4));
    await _submit(tester, '仅剩两个源');
    final last = api.requests.last;
    expect(last.sources, ['A', 'C']);
    await tester.pumpWidget(const SizedBox.shrink());
    expect(last.batches.hasListener, isFalse);
    last.send('C', ['late']);
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  testWidgets('JM 标签首次直达不查热门；编号、标签和数字关键词不混用', (tester) async {
    final api = _Api();
    final sources = [
      _source('A', operations: {'tag', 'search', 'popular'}),
      _jm,
    ];
    await _show(tester, api, sources, query: '1234', jmTag: true);
    final tag = api.requests.single;
    expect(tag.sources, ['JM']);
    expect((tag.kind, tag.query, api.consumed), ('tag', '1234', 1));
    await _show(tester, api, sources);
    tag.send('JM', [], status: 'error');
    await tester.pumpAndSettle();
    await _tap(tester, 'discover-retry-JM');
    expect(api.requests.last.kind, 'tag');
    await tester.tap(find.text('搜这个词'));
    await tester.pumpAndSettle();
    expect(api.requests.last.sources, ['A', 'JM']);
    expect(api.requests.last.kind, 'search');
    await _submit(tester, 'JM1234');
    expect(api.requests.last.sources, ['JM']);
    expect(api.requests.last.kind, 'id');
    await _show(tester, api, sources, query: '1234');
    expect(api.requests.last.kind, 'search');
    expect(api.consumed, 2);
    expect(api.requests, hasLength(5));
    await _show(tester, api, [_source('A')], query: '标签', jmTag: true);
    expect(find.text('JM 标签暂不可用'), findsOneWidget);
    expect(api.requests, hasLength(5));
    expect(api.legacySearches, isEmpty);
    expect(api.legacyPages, isEmpty);
  });

  testWidgets('清空后点击数字关键词历史仍搜索全部来源，直接提交才识别 JM 编号', (tester) async {
    final api = _Api();
    await _show(tester, api, [_source('A'), _jm], query: '1234');
    expect(api.requests.single.kind, 'search');
    await _tap(tester, 'discover-search-clear');
    expect(api.requests.last.kind, 'popular');
    expect(
      tester.widget<TextField>(_key('discover-search-input')).controller!.text,
      isEmpty,
    );
    await tester.tap(find.text('1234').hitTestable());
    await tester.pumpAndSettle();
    final replay = api.requests.last;
    expect(api.requests, hasLength(3));
    expect((replay.kind, replay.query), ('search', '1234'));
    expect(replay.sources, ['A', 'JM']);
    await _submit(tester, '1234');
    expect(api.requests.last.kind, 'id');
    expect(api.requests.last.sources, ['JM']);
  });

  testWidgets('停用所选来源回到全部，只用已提交的查询补齐缺失来源', (tester) async {
    final api = _Api();
    final sources = [_source('A'), _source('B'), _source('C')];
    await _show(tester, api, sources);
    await _tap(tester, 'source-chip-A');
    await _submit(tester, '原查询');
    final a = api.requests.last;
    expect(a.sources, ['A']);
    a.send('A', ['keep']);
    await tester.pumpAndSettle();
    await _tap(tester, 'source-chip-B');
    final b = api.requests.last;
    expect(b.sources, ['B']);
    await tester.enterText(_key('discover-search-input'), '草稿');
    await _show(tester, api, [
      sources.first,
      _source('B', enabled: false),
      sources.last,
    ]);
    expect(b.batches.hasListener, isFalse);
    expect(api.requests, hasLength(4));
    final c = api.requests.last;
    expect(c.sources, ['C']);
    expect((c.kind, c.query), ('search', '原查询'));
    c.send('C', ['new']);
    b.send('B', ['late']);
    await tester.pumpAndSettle();
    await _tap(tester, 'source-chip-all');
    expect(api.requests, hasLength(4));
    expect(_card('A::keep'), findsOneWidget);
    expect(_card('B::late'), findsNothing);
    expect(_card('C::new'), findsOneWidget);
  });

  testWidgets('操作能力逐项过滤；单源切回全部只补未请求的来源', (tester) async {
    final api = _Api();
    await _show(tester, api, [
      _source('X', enabled: false),
      _source('A'),
      _source('B', operations: {'latest'}),
      _source('C', operations: {'search'}),
    ]);
    expect(api.requests.single.sources, ['A']);
    expect(_key('source-chip-B'), findsNothing);
    await _tap(tester, 'source-chip-A');
    await tester.tap(find.text('最新'));
    await tester.pumpAndSettle();
    expect(api.requests.last.kind, 'latest');
    expect(api.requests.last.sources, ['A']);
    api.requests.last.send('A', ['1'], next: '2');
    await tester.pumpAndSettle();
    await _tap(tester, 'source-chip-all');
    expect(api.requests.last.sources, ['B']);
    await _tap(tester, 'discover-next-A');
    expect(api.requests.last.sources, ['A']);
    expect(api.requests.last.cursor, '2');
    await _submit(tester, '花');
    expect(api.requests.last.sources, ['A', 'C']);
    expect(api.requests, hasLength(5));
  });

  testWidgets('280dp 双倍字号、纯黑减弱动效与横屏：长来源名和重试无溢出', (tester) async {
    _size(tester, const Size(280, 680));
    const long = '长来源名称用于检查窄屏和横屏布局';
    final api = _Api();
    await _show(
      tester,
      api,
      [_source(long), _source('B')],
      query: '搜索',
      largeText: true,
    );
    final request = api.requests.single;
    request.send(long, ['1', '2', '3']);
    request.send('B', [], status: 'error', error: 'timeout');
    await tester.pumpAndSettle();
    expect(_card('$long::1').hitTestable(), findsOneWidget);
    await _tap(tester, 'discover-view-toggle');
    expect(tester.takeException(), isNull);
    tester.view.physicalSize = const Size(680, 280);
    await tester.pumpAndSettle();
    await _tap(tester, 'discover-retry-B');
    expect(api.requests.last.sources, ['B']);
    expect(tester.takeException(), isNull);
  });

  testWidgets('旧核搜索中停用再开启，只丢弃该源本轮的作品和状态', (tester) async {
    final pending = Completer<SearchResponse>();
    final api = _Api(legacy: true)..pendingSearch = pending.future;
    await _toggleDuringLegacyRequest(tester, api, query: '夜行');
    expect(api.legacySearches, ['夜行']);
    const books = [FakeCoreApi.sampleStripBook, FakeCoreApi.samplePagedBook];
    pending.complete(
      SearchResponse(
        query: '夜行',
        page: 1,
        items: books,
        sourceResults: [
          for (final book in books)
            SourceSearchStatus(
              sourceId: book.sourceId,
              ok: true,
              count: 1,
              latencyMs: 1,
            ),
        ],
      ),
    );
    await tester.pumpAndSettle();
    expect(_card('ManhwaClub::solo-arc'), findsNothing);
    expect(_key('search-status-ManhwaClub'), findsNothing);
    expect(_card('JM::422866').hitTestable(), findsOneWidget);
    expect(_key('search-status-JM'), findsOneWidget);

    api.pendingSearch = null;
    await _submit(tester, '夜行');
    expect(_card('ManhwaClub::solo-arc'), findsOneWidget);
  });

  testWidgets('旧核发现中停用再开启，迟到异常不混入其他源的提示', (tester) async {
    final pending = Completer<DiscoverResponse>();
    final api = _Api(legacy: true)..pendingDiscover = pending.future;
    await _toggleDuringLegacyRequest(tester, api);
    expect(api.legacyPages, [1]);
    pending.complete(
      const DiscoverResponse(
        sourceId: 'all',
        kind: 'popular',
        page: 1,
        items: [FakeCoreApi.samplePagedBook],
        errors: ['ManhwaClub: 连接失败', 'MangaRead: 超时'],
      ),
    );
    await tester.pumpAndSettle();
    expect(_card('JM::422866'), findsOneWidget);
    await tester.tap(find.text('1 源异常'));
    await tester.pumpAndSettle();
    expect(find.text('MangaRead: 超时'), findsOneWidget);
  });

  testWidgets('旧核心保留整包搜索、状态键、清空和发现翻页', (tester) async {
    final api = _Api(legacy: true);
    await _show(tester, api, await api.listSources(), query: '夜行');
    expect(api.legacySearches, ['夜行']);
    expect(api.legacyPages, isEmpty);
    expect(_key('search-status-ManhwaClub'), findsOneWidget);
    expect(find.text('MangaRead: 失败'), findsOneWidget);
    expect(_card('ManhwaClub::solo-arc').hitTestable(), findsOneWidget);
    await _tap(tester, 'discover-search-clear');
    await tester.tap(find.text('下一页'));
    await tester.pumpAndSettle();
    expect(api.legacyPages, [1, 2]);
    expect(api.requests, isEmpty);
  });
}
