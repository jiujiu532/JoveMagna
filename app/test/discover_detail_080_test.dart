import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jovecomic_app/core/core_api.dart';
import 'package:jovecomic_app/core/keyword_blocker.dart';
import 'package:jovecomic_app/core/models.dart';
import 'package:jovecomic_app/core/theme.dart';
import 'package:jovecomic_app/ui/detail_page.dart';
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

final SourceDescriptor _jmFull = _source(
  'JM',
  operations: const {
    'popular',
    'latest',
    'search',
    'searchPage',
    'id',
    'tag',
    'ranking',
    'category',
    'weekly',
  },
);

class _PeriodRequest {
  _PeriodRequest({
    required this.id,
    required this.kind,
    required this.sources,
    required this.query,
    required this.cursor,
    required this.period,
  });

  final String id;
  final String kind;
  final List<String> sources;
  final String query;
  final String cursor;
  final String period;
  final StreamController<BrowseBatch> batches = StreamController<BrowseBatch>(
    sync: true,
  );

  void sendItems(
    String source,
    List<MangaSummary> items, {
    String status = 'ok',
    String nextCursor = '',
    String error = '',
  }) {
    batches.add(
      BrowseBatch(
        sourceId: source,
        status: status,
        items: items,
        nextCursor: nextCursor,
        error: error,
      ),
    );
  }
}

class _PeriodTestApi extends FakeCoreApi implements PeriodBrowseApi {
  final List<_PeriodRequest> requests = <_PeriodRequest>[];
  MangaDetail? customDetail;
  int detailCalls = 0;

  @override
  BrowseApi? get browse => this;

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
    final req = _PeriodRequest(
      id: requestId,
      kind: kind,
      sources: sourceIds,
      query: query,
      cursor: cursor,
      period: period,
    );
    requests.add(req);
    return req.batches.stream;
  }

  @override
  Future<MangaDetail> getDetail(String sourceId, String bookId) async {
    detailCalls++;
    if (customDetail != null) return customDetail!;
    return super.getDetail(sourceId, bookId);
  }
}

MangaSummary _book(
  String sourceId,
  String bookId, {
  String? title,
  List<String> authors = const <String>[],
  List<String> tags = const <String>[],
}) => MangaSummary(
  sourceId: sourceId,
  bookId: bookId,
  bookKey: '$sourceId::$bookId',
  title: title ?? '作品 $sourceId-$bookId',
  coverUrl: '',
  authors: authors,
  tags: tags,
  defaultMode: ReadingMode.paged,
);

void _setViewport(WidgetTester tester, Size size) {
  tester.view.devicePixelRatio = 1.0;
  tester.view.physicalSize = size;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

Future<void> _mountDiscover(
  WidgetTester tester,
  _PeriodTestApi api,
  List<SourceDescriptor> sources, {
  String? externalQuery,
  bool externalJMTag = false,
  bool amoled = false,
  bool translateTags = true,
  double textScale = 1.0,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      theme: buildJoveTheme(
        brightness: amoled ? Brightness.dark : Brightness.light,
        amoled: amoled,
      ),
      home: Builder(
        builder: (context) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: TextScaler.linear(textScale)),
          child: Scaffold(
            body: DiscoverTab(
              api: api,
              sources: sources,
              externalQuery: externalQuery,
              externalJMTag: externalJMTag,
              translateTags: translateTags,
              onOpenDetail: (_) {},
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  group('JoveKeywordBlocker 三模式屏蔽判定器', () {
    test('独立词 BL 精准拦截 BL / [BL] / BL恋爱，绝不误伤 Black Clover 与 Table', () {
      const blWordRule = KeywordBlockRule(
        id: 'r-word-bl',
        pattern: 'BL',
        matchType: 'word',
        scope: 'all',
      );
      final rules = <KeywordBlockRule>[blWordRule];

      for (final hitSample in <MangaSummary>[
        _book('JM', '1', title: 'BL'),
        _book('JM', '2', title: '[BL] 青春日常'),
        _book('JM', '3', title: 'BL恋爱物语'),
        _book('JM', '4', title: '普通标题', tags: const <String>['BL']),
      ]) {
        final hits = JoveKeywordBlocker.evaluate(hitSample, rules);
        expect(
          hits,
          isNotEmpty,
          reason: '${hitSample.title} / ${hitSample.tags} 应命中独立词 BL',
        );
      }

      for (final safeSample in <MangaSummary>[
        _book(
          'ManhwaClub',
          '10',
          title: 'Black Clover',
          authors: const <String>['Tabata'],
          tags: const <String>['Table', 'Blue Lock', 'fable'],
        ),
        _book('ManhwaClub', '11', title: 'Round Table Knights'),
      ]) {
        final hits = JoveKeywordBlocker.evaluate(safeSample, rules);
        expect(hits, isEmpty, reason: '${safeSample.title} 不应被独立词 BL 误伤');
      }
    });

    test('tag_exact 中英文等价标签双向命中，无标签作品不误杀且零联网调用', () {
      const blockEn = KeywordBlockRule(
        id: 'r-tag-en',
        pattern: 'romance',
        matchType: 'tag_exact',
        scope: 'tag',
      );
      const blockZh = KeywordBlockRule(
        id: 'r-tag-zh',
        pattern: '恋爱',
        matchType: 'tag_exact',
        scope: 'tag',
      );

      final zhTagged = _book(
        'JM',
        '21',
        title: '夏日物语',
        tags: const <String>['恋爱', '校园'],
      );
      final enTagged = _book(
        'ManhwaClub',
        '22',
        title: 'Summer Story',
        tags: const <String>['Romance', 'School Life'],
      );
      // 标题含有 romance 与 恋爱，但结构化 tags 为空：tag_exact 绝不能误判。
      final untagged = _book(
        'MangaRead',
        '23',
        title: 'Romance 恋爱百科',
        authors: const <String>['恋爱作者'],
        tags: const <String>[],
      );

      final hitZhByEnRule = JoveKeywordBlocker.evaluate(zhTagged, const [
        blockEn,
      ]);
      expect(hitZhByEnRule, hasLength(1));
      expect(hitZhByEnRule.single.summary, '精确标签「romance」命中标签：恋爱');

      final hitEnByZhRule = JoveKeywordBlocker.evaluate(enTagged, const [
        blockZh,
      ]);
      expect(hitEnByZhRule, hasLength(1));
      expect(hitEnByZhRule.single.summary, '精确标签「恋爱」命中标签：Romance');

      expect(
        JoveKeywordBlocker.evaluate(untagged, const [blockEn, blockZh]),
        isEmpty,
      );
    });
  });

  group('发现页 JM 专区、快捷方式、屏蔽原因与批量速藏', () {
    testWidgets('JM 排行榜日/周/月/总榜传参、八大分类翻页与每周推荐首屏无下一页', (tester) async {
      _setViewport(tester, const Size(412, 892));
      final api = _PeriodTestApi();
      await _mountDiscover(tester, api, <SourceDescriptor>[
        _source('A'),
        _jmFull,
      ]);
      // 初始 popular 请求
      expect(api.requests.last.kind, 'popular');

      // 切到排行榜：默认日榜 period = 'day'
      await tester.tap(find.byKey(const Key('discover-kind-ranking')));
      await tester.pumpAndSettle();
      expect(api.requests.last.kind, 'ranking');
      expect(api.requests.last.sources, <String>['JM']);
      expect(api.requests.last.period, 'day');

      // 依次切周榜、月榜、总榜并核对 period 与下一页
      for (final period in const <String>['week', 'month', 'all']) {
        await tester.tap(find.byKey(Key('discover-period-$period')));
        await tester.pumpAndSettle();
        expect(api.requests.last.kind, 'ranking');
        expect(api.requests.last.period, period);
      }
      api.requests.last.sendItems('JM', <MangaSummary>[
        _book('JM', '101', title: '总榜第一'),
      ], nextCursor: '2');
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('discover-next-JM')), findsOneWidget);
      await tester.tap(find.byKey(const Key('discover-next-JM')));
      await tester.pumpAndSettle();
      expect(api.requests.last.kind, 'ranking');
      expect(api.requests.last.period, 'all');
      expect(api.requests.last.cursor, '2');

      // 切到分类：默认 all，再切同人 doujin 与韩漫 hanman，支持下一页
      await tester.tap(find.byKey(const Key('discover-kind-category')));
      await tester.pumpAndSettle();
      expect(api.requests.last.kind, 'category');
      expect(api.requests.last.query, 'all');
      expect(api.requests.last.period, isEmpty);

      await tester.tap(find.byKey(const Key('discover-cat-doujin')));
      await tester.pumpAndSettle();
      expect(api.requests.last.kind, 'category');
      expect(api.requests.last.query, 'doujin');
      api.requests.last.sendItems('JM', <MangaSummary>[
        _book('JM', '202', title: '同人精选'),
      ], nextCursor: '2');
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('discover-next-JM')), findsOneWidget);

      // 切到每周推荐：kind = 'weekly', query = '', 即使返回 nextCursor 也不展示下一页按钮
      await tester.tap(find.byKey(const Key('discover-kind-weekly')));
      await tester.pumpAndSettle();
      expect(api.requests.last.kind, 'weekly');
      expect(api.requests.last.query, isEmpty);
      api.requests.last.sendItems('JM', <MangaSummary>[
        _book('JM', '303', title: '每周必看特辑'),
      ], nextCursor: '2');
      await tester.pumpAndSettle();
      expect(find.text('每周必看特辑'), findsOneWidget);
      expect(find.byKey(const Key('discover-next-JM')), findsNothing);
    });

    testWidgets('保存纯数字关键词快捷方式，清空或切走后重放仍走 search 绝不变 id 直查', (tester) async {
      _setViewport(tester, const Size(412, 892));
      final api = _PeriodTestApi();
      // 外部纯数字关键词 422866（kind == 'search'）
      await _mountDiscover(tester, api, <SourceDescriptor>[
        _source('A'),
        _jmFull,
      ], externalQuery: '422866');
      expect(api.requests.single.kind, 'search');
      expect(api.requests.single.query, '422866');
      expect(api.requests.single.sources, <String>['A', 'JM']);

      // 一键保存为搜索快捷方式
      await tester.tap(find.byKey(const Key('discover-save-shortcut-button')));
      await tester.pumpAndSettle();
      expect(api.searchShortcuts, hasLength(1));
      final sc = api.searchShortcuts.single;
      expect(sc.kind, 'search');
      expect(sc.query, '422866');

      // 清空搜索回到热门
      await tester.tap(find.byKey(const Key('discover-search-clear')));
      await tester.pumpAndSettle();
      expect(api.requests.last.kind, 'popular');

      // 点击快捷方式胶囊重放：必须依然走 search 查询 ['A', 'JM']，绝不退化为 JM id 直查
      await tester.tap(find.byKey(Key('discover-shortcut-chip-${sc.id}')));
      await tester.pumpAndSettle();
      expect(api.requests.last.kind, 'search');
      expect(api.requests.last.query, '422866');
      expect(api.requests.last.sources, <String>['A', 'JM']);

      // 点删除按钮移除快捷方式
      await tester.tap(find.byKey(Key('discover-shortcut-delete-${sc.id}')));
      await tester.pumpAndSettle();
      expect(api.searchShortcuts, isEmpty);
      expect(find.byKey(const Key('discover-shortcuts-bar')), findsNothing);
    });

    testWidgets('屏蔽规则抽屉实时预览、过滤提示条计数、查看原因明细与本次临时揭开', (tester) async {
      _setViewport(tester, const Size(412, 892));
      final api = _PeriodTestApi();
      await _mountDiscover(tester, api, <SourceDescriptor>[_jmFull]);

      api.requests.single.sendItems('JM', <MangaSummary>[
        _book('JM', '1', title: 'Black Clover', tags: const <String>['action']),
        _book('JM', '2', title: '校园纯爱', tags: const <String>['BL']),
        _book('JM', '3', title: '甜蜜日常', tags: const <String>['恋爱']),
      ]);
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('discover-card-JM::1')), findsOneWidget);
      expect(find.byKey(const Key('discover-card-JM::2')), findsOneWidget);
      expect(find.byKey(const Key('discover-card-JM::3')), findsOneWidget);

      // 打开屏蔽规则抽屉，新增独立词 BL 与精确标签 romance
      await tester.tap(find.byKey(const Key('discover-block-rules-button')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('keyword-block-sheet')), findsOneWidget);

      await tester.enterText(
        find.byKey(const Key('block-rule-pattern-input')),
        'BL',
      );
      await tester.tap(find.byKey(const Key('block-match-word')));
      await tester.pumpAndSettle();

      // 实时预览验证：输入 Black Clover 显示正常，输入 [BL] 显示被拦截
      await tester.enterText(
        find.byKey(const Key('block-test-input')),
        'Black Clover',
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('未命中屏蔽规则'), findsOneWidget);

      await tester.enterText(
        find.byKey(const Key('block-test-input')),
        '[BL] 漫',
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('将被拦截'), findsOneWidget);

      await tester.tap(find.byKey(const Key('block-rule-add-button')));
      await tester.pumpAndSettle();

      // 再加一条精确标签 romance（等价屏蔽中文「恋爱」）
      await tester.enterText(
        find.byKey(const Key('block-rule-pattern-input')),
        'romance',
      );
      await tester.tap(find.byKey(const Key('block-match-tag_exact')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('block-rule-add-button')));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('keyword-block-close')));
      await tester.pumpAndSettle();

      // Black Clover 保留可见；JM::2 (BL) 与 JM::3 (恋爱) 被过滤
      expect(find.byKey(const Key('discover-card-JM::1')), findsOneWidget);
      expect(find.byKey(const Key('discover-card-JM::2')), findsNothing);
      expect(find.byKey(const Key('discover-card-JM::3')), findsNothing);
      expect(find.byKey(const Key('discover-blocked-banner')), findsOneWidget);
      expect(find.text('已按规则过滤 2 本 · 查看原因'), findsOneWidget);

      // 点击「查看原因」验证命中解释并临时揭开 JM::2
      await tester.tap(find.byKey(const Key('discover-blocked-banner')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('discover-blocked-reasons-sheet')),
        findsOneWidget,
      );
      expect(find.text('独立词「BL」命中标签：BL'), findsOneWidget);
      expect(find.text('精确标签「romance」命中标签：恋爱'), findsOneWidget);

      await tester.tap(find.byKey(const Key('blocked-reveal-JM::2')));
      await tester.pumpAndSettle();
      Navigator.of(
        tester.element(find.byKey(const Key('discover-blocked-reasons-sheet'))),
      ).pop();
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('discover-card-JM::2')), findsOneWidget);
      expect(find.byKey(const Key('discover-card-JM::3')), findsNothing);
      expect(find.text('已按规则过滤 1 本 · 查看原因'), findsOneWidget);
      // 全程零详情请求
      expect(api.detailCalls, 0);
    });

    testWidgets('在架与稍后读角标、长按速藏及多选批量收藏（慢源后到卡片绝不混入已选集）', (tester) async {
      _setViewport(tester, const Size(412, 892));
      final api = _PeriodTestApi();
      // 预置 A::1 已在架，A::2 已在稍后读
      await api.saveToShelf(
        const ShelfEntry(
          bookKey: 'A::1',
          sourceId: 'A',
          bookId: '1',
          title: '已在架作品',
          coverUrl: '',
          defaultMode: ReadingMode.paged,
        ),
      );
      await api.discoverFav!.upsertReadLater(<ReadLaterEntry>[
        ReadLaterEntry.fromSummary(_book('A', '2', title: '稍后读作品')),
      ]);

      await _mountDiscover(tester, api, <SourceDescriptor>[
        _source('A'),
        _source('Slow'),
      ]);
      final req = api.requests.single;
      // 快源 A 先返回 3 本，慢源 Slow 尚未返回
      req.sendItems('A', <MangaSummary>[
        _book('A', '1', title: '已在架作品'),
        _book('A', '2', title: '稍后读作品'),
        _book('A', '3', title: '待速藏作品'),
      ]);
      await tester.pumpAndSettle();

      expect(
        find.byKey(const Key('discover-badge-shelf-A::1')),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('discover-badge-readlater-A::2')),
        findsOneWidget,
      );
      expect(find.byKey(const Key('discover-badge-shelf-A::3')), findsNothing);

      // 长按 A::3 打开速藏面板，一键加入稍后阅读
      await tester.longPress(find.byKey(const Key('discover-card-A::3')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('discover-card-quick-sheet')),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const Key('quick-sheet-toggle-readlater')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('discover-badge-readlater-A::3')),
        findsOneWidget,
      );

      // 再次长按 A::2 进入「多选当前结果」模式，并点击「全选可见」（此时仅 A::1, A::2, A::3 可见）
      await tester.longPress(find.byKey(const Key('discover-card-A::2')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('quick-sheet-enter-multiselect')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('discover-batch-bar')), findsOneWidget);
      expect(find.text('已选 1 本'), findsOneWidget);

      await tester.tap(find.byKey(const Key('discover-batch-select-all')));
      await tester.pumpAndSettle();
      expect(find.text('已选 3 本'), findsOneWidget);

      // 此时慢源 Slow 迟到返回 Slow::99！已选数量必须保持 3 本，Slow::99 绝不能自动混入已勾选集合
      req.sendItems('Slow', <MangaSummary>[
        _book('Slow', '99', title: '慢源迟到作品'),
      ]);
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('discover-card-Slow::99')), findsOneWidget);
      expect(find.text('已选 3 本'), findsOneWidget);

      // 执行「批量加入书架」：A::2 与 A::3 入架（A::1 原已在架），Slow::99 绝不被误加入书架
      await tester.tap(find.byKey(const Key('discover-batch-add-shelf')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('discover-batch-bar')), findsNothing);

      final shelfKeys = (await api.listShelf()).map((e) => e.bookKey).toSet();
      expect(shelfKeys, <String>{'A::1', 'A::2', 'A::3'});
      expect(shelfKeys.contains('Slow::99'), isFalse);
      expect(
        find.byKey(const Key('discover-badge-shelf-A::2')),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('discover-badge-shelf-A::3')),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('discover-badge-shelf-Slow::99')),
        findsNothing,
      );
    });
  });

  group('详情页完整资料、JM 编号复制、全量标签展开与汉化切换', () {
    testWidgets('展示原作/角色/喜欢/页数、JM 编号复制、20 标签展开、汉/原切换传原值与长按标签屏蔽', (
      tester,
    ) async {
      _setViewport(tester, const Size(412, 920));
      String? copiedText;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, (call) async {
            if (call.method == 'Clipboard.setData') {
              final args = call.arguments as Map<Object?, Object?>;
              copiedText = args['text'] as String?;
            }
            return null;
          });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(SystemChannels.platform, null);
      });

      final tags20 = <String>[
        'romance',
        'school life',
        'fantasy',
        'comedy',
        'full color',
        'action',
        'adventure',
        'mystery',
        'sci-fi',
        'drama',
        'slice of life',
        'magic',
        for (var i = 13; i <= 20; i++) 'custom_tag_$i',
      ];

      const summary = FakeCoreApi.samplePagedBook;
      final api = _PeriodTestApi()
        ..customDetail = MangaDetail(
          sourceId: 'JM',
          bookId: '422866',
          bookKey: 'JM::422866',
          title: '海港画集 422866',
          coverUrl: '',
          description: '完整作品资料测试简介',
          authors: const <String>['新海画师'],
          originals: const <String>['碧蓝航线'],
          characters: const <String>['海伦娜'],
          tags: tags20,
          likes: '9.8K',
          views: '12.4W',
          pubDate: '2026-05-01',
          updateDate: '2026-05-10',
          pageCount: 48,
          defaultMode: ReadingMode.paged,
          chapters: const <ChapterSummary>[
            ChapterSummary(id: 'ch-1', index: 0, title: '全一卷'),
          ],
        );

      final generalSearches = <String>[];
      final jmTagSearches = <String>[];

      await tester.pumpWidget(
        MaterialApp(
          theme: buildJoveTheme(),
          home: DetailPage(
            api: api,
            summary: summary,
            onOpenReader: (_, _, {resumeAnchor}) async {},
            onShelfChanged: () {},
            onDownloadsChanged: () {},
            onTagSearch: generalSearches.add,
            onJMTagSearch: jmTagSearches.add,
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 1. 核对统计行、原作、角色、作者与稍后读按钮
      expect(find.text('共 48 页'), findsOneWidget);
      expect(find.text('喜欢 9.8K'), findsOneWidget);
      expect(find.text('浏览 12.4W'), findsOneWidget);
      expect(find.text('发布 2026-05-01'), findsOneWidget);
      expect(find.text('更新 2026-05-10'), findsOneWidget);
      expect(find.text('原作'), findsOneWidget);
      expect(find.text('碧蓝航线'), findsOneWidget);
      expect(find.text('角色'), findsOneWidget);
      expect(find.text('海伦娜'), findsOneWidget);

      // 点击作者、原作、角色触发关键词搜索
      await tester.tap(find.byKey(const Key('detail-author-新海画师')));
      await tester.tap(find.byKey(const Key('detail-original-碧蓝航线')));
      await tester.tap(find.byKey(const Key('detail-character-海伦娜')));
      await tester.pumpAndSettle();
      expect(generalSearches, <String>['新海画师', '碧蓝航线', '海伦娜']);

      // 切换详情页稍后读
      await tester.tap(find.byKey(const Key('detail-read-later-button')));
      await tester.pumpAndSettle();
      expect(api.readLaterEntries.map((e) => e.bookKey), <String>[
        'JM::422866',
      ]);
      expect(find.text('已在稍后读'), findsOneWidget);

      // 2. 点击 JM 编号胶囊一键复制
      expect(find.text('JM422866'), findsOneWidget);
      await tester.tap(find.byKey(const Key('detail-copy-jm-id')));
      await tester.pumpAndSettle();
      expect(copiedText, 'JM422866');
      expect(find.text('已复制编号'), findsOneWidget);

      // 3. 默认前 10 个标签且开启汉化：romance 显示为「恋爱」，第 11 个标签 slice of life（日常）与第 20 个标签暂未展开
      expect(find.text('恋爱'), findsOneWidget);
      expect(find.text('校园生活'), findsOneWidget);
      expect(find.text('日常'), findsNothing);
      expect(find.text('custom_tag_20'), findsNothing);
      expect(find.text('展开全部 20 个标签'), findsOneWidget);

      // 在汉化态下点击「恋爱」（原词 romance），传给 onJMTagSearch 的必须是原始值 'romance'！
      await tester.tap(find.byKey(const Key('detail-tag-romance')));
      await tester.pumpAndSettle();
      expect(jmTagSearches, <String>['romance']);

      // 展开全部 20 个标签
      await tester.tap(find.byKey(const Key('detail-toggle-all-tags')));
      await tester.pumpAndSettle();
      expect(find.text('custom_tag_20'), findsOneWidget);
      expect(find.text('收起标签'), findsOneWidget);

      // 4. 点 detail-toggle-tag-lang 切换到原文显示，再点击仍传原始值
      await tester.tap(find.byKey(const Key('detail-toggle-tag-lang')));
      await tester.pumpAndSettle();
      expect(find.text('romance'), findsOneWidget);
      expect(find.text('school life'), findsOneWidget);
      await tester.tap(find.byKey(const Key('detail-tag-school life')));
      await tester.pumpAndSettle();
      expect(jmTagSearches, <String>['romance', 'school life']);

      // 5. 长按标签弹出快捷菜单，一键加入精确标签屏蔽（matchType: 'tag_exact'）
      await tester.longPress(find.byKey(const Key('detail-tag-full color')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('detail-term-menu-sheet')), findsOneWidget);
      await tester.tap(find.byKey(const Key('detail-menu-block')));
      await tester.pumpAndSettle();

      expect(api.blockRules, hasLength(1));
      expect(api.blockRules.single.pattern, 'full color');
      expect(api.blockRules.single.matchType, 'tag_exact');
      expect(api.blockRules.single.scope, 'tag');
    });

    testWidgets('280dp 双倍字号 AMOLED 纯黑与 640x280 横屏下发现专区、多选条与详情全资料零溢出', (
      tester,
    ) async {
      _setViewport(tester, const Size(280, 640));
      final api = _PeriodTestApi();
      await api.discoverFav!.saveBlockRule(
        const KeywordBlockRule(pattern: 'BL', matchType: 'word', scope: 'all'),
      );
      await api.discoverFav!.saveSearchShortcut(
        const SearchShortcut(
          label: '排行榜 · 周榜',
          kind: 'ranking',
          period: 'week',
          sourceId: 'JM',
        ),
      );
      await _mountDiscover(
        tester,
        api,
        <SourceDescriptor>[_source('A'), _jmFull],
        amoled: true,
        textScale: 2.0,
      );
      await tester.tap(find.byKey(const Key('discover-kind-ranking')));
      await tester.pumpAndSettle();
      api.requests.last.sendItems('JM', <MangaSummary>[
        _book('JM', '1', title: '长标题用于测试窄屏双倍字号显示'),
        _book('JM', '2', title: '[BL] 被过滤作品'),
      ]);
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('discover-blocked-banner')), findsOneWidget);
      await tester.longPress(find.byKey(const Key('discover-card-JM::1')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('quick-sheet-enter-multiselect')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('discover-batch-bar')), findsOneWidget);
      expect(tester.takeException(), isNull);

      // 切换横屏验证发现页零溢出
      tester.view.physicalSize = const Size(640, 280);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      // 切回 280x640 双倍字号验证详情页全资料展开零溢出
      tester.view.physicalSize = const Size(280, 640);
      api.customDetail = MangaDetail(
        sourceId: 'JM',
        bookId: '888999',
        bookKey: 'JM::888999',
        title: '超长标题在窄屏双倍字号下验证完整作品资料与二十个标签展开无任何布局溢出',
        coverUrl: '',
        authors: const <String>['超长作者名称测试不溢出'],
        originals: const <String>['超长原作名称测试'],
        characters: const <String>['超长角色名称测试'],
        tags: List<String>.generate(16, (i) => i == 0 ? 'romance' : 'tag_$i'),
        likes: '100K',
        views: '999K',
        pubDate: '2026-01-01',
        updateDate: '2026-02-02',
        pageCount: 128,
        defaultMode: ReadingMode.paged,
        chapters: const <ChapterSummary>[
          ChapterSummary(id: 'c1', index: 0, title: '第 1 话'),
        ],
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildJoveTheme(brightness: Brightness.dark, amoled: true),
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(
              textScaler: const TextScaler.linear(2.0),
              disableAnimations: true,
            ),
            child: child!,
          ),
          home: DetailPage(
            api: api,
            summary: _book('JM', '888999'),
            onOpenReader: (_, _, {resumeAnchor}) async {},
            onShelfChanged: () {},
            onDownloadsChanged: () {},
            onTagSearch: (_) {},
            onJMTagSearch: (_) {},
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      final toggleTagsFinder = find.byKey(const Key('detail-toggle-all-tags'));
      for (
        var i = 0;
        i < 8 && toggleTagsFinder.hitTestable().evaluate().isEmpty;
        i++
      ) {
        await tester.drag(find.byType(CustomScrollView), const Offset(0, -260));
        await tester.pumpAndSettle();
      }
      await tester.tap(toggleTagsFinder);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      tester.view.physicalSize = const Size(640, 280);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });

    testWidgets('DiscoverTab 关闭标签汉化时保持原文展示，且全部分类快捷方式回放重置子分类', (tester) async {
      final api = _PeriodTestApi();
      await api.discoverFav!.saveSearchShortcut(
        const SearchShortcut(
          id: 'sc-all-cat',
          label: '分类 · 全部',
          kind: 'category',
          query: '',
          sourceId: 'JM',
        ),
      );
      await _mountDiscover(tester, api, <SourceDescriptor>[
        _jmFull,
      ], translateTags: false);
      api.requests.last.sendItems('JM', <MangaSummary>[
        _book('JM', '701', title: '原文标签测试', tags: const <String>['romance']),
      ]);
      await tester.pumpAndSettle();

      // 长按卡片时标签屏蔽胶囊按 translateTags: false 保留原文 romance
      await tester.longPress(find.byKey(const Key('discover-card-JM::701')));
      await tester.pumpAndSettle();
      expect(find.text('romance'), findsOneWidget);
      expect(find.text('恋爱'), findsNothing);
      Navigator.of(tester.element(find.byType(DiscoverTab))).pop();
      await tester.pumpAndSettle();

      // 切到分类子项后再点 query 为空的「分类 · 全部」快捷方式，query 必须重置为 'all'
      await tester.tap(find.byKey(const Key('discover-kind-category')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('discover-cat-doujin')));
      await tester.pumpAndSettle();
      expect(api.requests.last.query, 'doujin');

      await tester.tap(
        find.byKey(const Key('discover-shortcut-chip-sc-all-cat')),
      );
      await tester.pumpAndSettle();
      expect(api.requests.last.kind, 'category');
      expect(api.requests.last.query, 'all');
    });
  });
}
