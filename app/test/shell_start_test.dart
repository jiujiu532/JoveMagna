import 'package:flutter_test/flutter_test.dart';
import 'package:jovecomic_app/core/core_api.dart';
import 'package:jovecomic_app/core/models.dart';
import 'package:jovecomic_app/main.dart';
import 'package:material_ui/material_ui.dart';

import 'fake_core_api.dart';

class _CountingCoreApi extends FakeCoreApi {
  final _calls = <String, int>{};

  Map<String, int> get snapshot => Map.of(_calls);
  ({int discover, int downloads}) get onDemand => (
    discover: (_calls['discover'] ?? 0) + (_calls['browseStream'] ?? 0),
    downloads: _calls['getDownloadsOverview'] ?? 0,
  );

  T _count<T>(String name, T response) {
    _calls[name] = (_calls[name] ?? 0) + 1;
    return response;
  }

  @override
  Future<List<SourceDescriptor>> listSources() =>
      _count('listSources', super.listSources());

  @override
  Future<List<ShelfEntry>> listShelf() =>
      _count('listShelf', super.listShelf());

  @override
  Future<List<HistoryEntry>> listHistory() =>
      _count('listHistory', super.listHistory());

  @override
  Future<AppSettings> getSettings() =>
      _count('getSettings', super.getSettings());

  @override
  Future<DiscoverResponse> discover({
    required String sourceId,
    required String kind,
    int page = 1,
  }) => _count(
    'discover',
    super.discover(sourceId: sourceId, kind: kind, page: page),
  );

  @override
  Future<SearchResponse> search({
    required String query,
    String sourceId = 'all',
    int page = 1,
  }) => _count(
    'search',
    super.search(query: query, sourceId: sourceId, page: page),
  );

  @override
  Future<DownloadsOverview> getDownloadsOverview() =>
      _count('getDownloadsOverview', super.getDownloadsOverview());
}

class _V2CoreApi extends _CountingCoreApi implements BrowseApi, LibraryApi {
  final _shelf = List.generate(
    1000,
    (i) => ShelfEntry(
      sourceId: 'ManhwaClub',
      bookId: '$i',
      bookKey: 'ManhwaClub::$i',
      title: '书架条目 $i',
      coverUrl: '',
      defaultMode: ReadingMode.webtoon,
      addedAtMs: 1700000000000 - i,
      following: i == 0,
    ),
  );

  @override
  BrowseApi get browse => this;

  @override
  LibraryApi get library => this;

  @override
  Future<BootstrapData> bootstrap() async => _count(
    'bootstrap',
    BootstrapData(
      capabilities: const {
        'offlineDetail',
        'downloadSummary',
        'settingsPatch',
        'localCover',
        'browseStream',
        'libraryV2',
      },
      sources: [
        SourceDescriptor.fromJson({
          'id': 'ManhwaClub',
          'name': '测试源',
          'icon': 'M',
          'operations': ['popular', 'latest', 'search'],
        }),
      ],
      settings: const AppSettings(),
      shelfPreview: _shelf.take(48).toList(),
      recent: const [],
      downloads: const DownloadSummary(
        epoch: 'test',
        cursor: 0,
        offlineRevision: 0,
        active: 0,
      ),
    ),
  );

  @override
  Future<LibrarySnapshot> summary() async =>
      _count('summary', LibrarySnapshot('shelf-1', _shelf));

  @override
  Future<DownloadSummary> downloadSummary({DownloadSummary? after}) =>
      _count('downloadSummary', super.downloadSummary(after: after));

  final requests = <(String, String, String, String)>[];

  @override
  Stream<BrowseBatch> stream({
    required String requestId,
    required String kind,
    required List<String> sourceIds,
    String query = '',
    String cursor = '',
  }) {
    requests.add((kind, sourceIds.join(','), query, cursor));
    return _count(
      'browseStream',
      Stream.value(
        const BrowseBatch(
          sourceId: 'ManhwaClub',
          status: 'ok',
          items: [FakeCoreApi.sampleStripBook],
        ),
      ),
    );
  }

  @override
  Future<List<LibraryUpdate>> updates() async =>
      _count('updates', const <LibraryUpdate>[]);

  @override
  Future<RefreshReport> refresh(List<String> bookKeys) async =>
      _count('refresh', const RefreshReport());

  @override
  Future<MangaDetail> getDetail(String sourceId, String bookId) =>
      _count('getDetail', super.getDetail(sourceId, bookId));

  @override
  Future<MangaDetail?> cachedDetail(String sourceId, String bookId) async =>
      _count('cachedDetail', null);

  @override
  Future<void> batch(
    String revision,
    List<String> bookKeys, {
    required String action,
    String category = '',
    bool? following,
  }) => _count('batch', Future<void>.value());

  @override
  Future<void> mark(
    MangaDetail detail,
    List<ChapterSummary> chapters,
    String mode, {
    String beforeKey = '',
    Set<String> filters = const {},
    bool allMatching = false,
  }) => _count('mark', Future<void>.value());
}

void main() {
  testWidgets('书架冷开按需加载发现和下载，切栏 20 次不重复请求且保留搜索词', (tester) async {
    await _switchTabs(tester, _CountingCoreApi());
  });

  testWidgets('browseStream 与 libraryV2 冷开仅补本机摘要，切栏 20 次不重复加载或自动追更', (
    tester,
  ) async {
    final api = _V2CoreApi();
    await _switchTabs(
      tester,
      api,
      checkShelf: () {
        expect(api.snapshot, {'bootstrap': 1, 'summary': 1});
        expect(
          find.byKey(const Key('shelf-following-ManhwaClub::0')),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: find.byKey(const Key('shelf-filter-all')),
            matching: find.text('1000'),
          ),
          findsOneWidget,
          reason: '完整摘要应替换启动预览的 48 本书',
        );
      },
    );
    expect(api.snapshot, {
      'bootstrap': 1,
      'summary': 1,
      'browseStream': 1,
      'getDownloadsOverview': 1,
    }, reason: '不得回退旧接口、重读书架、轮询空队列、读取更新或隐式发起追更');
    expect(api.requests, [('popular', 'ManhwaClub', '', '')]);
    expect(
      find.byKey(const Key('discover-card-ManhwaClub::solo-arc')),
      findsOneWidget,
    );
  });
}

Future<void> _switchTabs(
  WidgetTester tester,
  _CountingCoreApi api, {
  VoidCallback? checkShelf,
}) async {
  await tester.pumpWidget(JoveComicApp(injectedApi: api));
  final context = tester.element(find.byType(JoveComicApp));
  await tester.runAsync(
    () => precacheImage(MemoryImage(kValidPngBytes), context),
  );
  await tester.pumpAndSettle();

  const markers = {
    'shelf': 'shelf-filter-all',
    'discover': 'discover-search-input',
    'downloads': 'downloads-clear-cache',
    'profile': 'profile-theme-dark',
  };
  final missed = <String>[];
  var switches = 0;
  void recordPage(String tab) {
    if (find.byKey(Key(markers[tab]!)).hitTestable().evaluate().isEmpty) {
      missed.add('$switches:$tab');
    }
  }

  Future<void> visit(String tab) async {
    await tester.tap(find.byKey(Key('nav-tab-$tab')));
    await tester.pumpAndSettle();
    switches++;
    recordPage(tab);
  }

  recordPage('shelf');
  checkShelf?.call();
  final cold = api.onDemand;
  final initial = api.snapshot;
  await visit('discover');
  final firstDiscover = api.onDemand;
  const draft = '未提交的搜索词';
  final input = find.byKey(Key(markers['discover']!));
  await tester.enterText(input, draft);
  await tester.pumpAndSettle();
  final beforeDownloads = api.onDemand;
  await visit('downloads');
  final firstDownloads = api.onDemand;
  await visit('profile');
  // 各栏都已首次显示。只比较此后增量，不限定启动数据来自哪些接口。
  final warm = api.snapshot;
  await visit('shelf');
  for (var i = 0; i < 4; i++) {
    await visit('profile');
    await visit('shelf');
    await visit('downloads');
    await visit('discover');
  }

  // 先跑完整条路径并报告基线，避免旧版在冷开断言处提前中止。
  debugPrint(
    '冷开 $initial；首次发现 $firstDiscover；首次下载 $firstDownloads；'
    '切栏 $switches 次后 ${api.snapshot}；未到达 $missed',
  );
  expect(switches, 20);
  expect(missed, isEmpty);
  expect(
    find.descendant(of: input, matching: find.text(draft)),
    findsOneWidget,
  );
  expect(cold, (discover: 0, downloads: 0), reason: '冷开只展示书架');
  expect(firstDiscover, (discover: 1, downloads: 0), reason: '首次进入发现');
  expect(beforeDownloads, firstDiscover, reason: '输入草稿时尚未进入下载');
  expect(firstDownloads, (discover: 1, downloads: 1), reason: '首次进入下载');
  expect(api.onDemand, firstDownloads, reason: '切栏 20 次后发现和下载应各请求一次');
  expect(api.snapshot, warm, reason: '数据未变，切回已访问的栏目不应重新请求');
}
