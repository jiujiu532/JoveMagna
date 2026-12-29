import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:jovecomic_app/core/core_api.dart';
import 'package:jovecomic_app/core/models.dart';
import 'package:jovecomic_app/core/settings_writer.dart';
import 'package:jovecomic_app/core/theme.dart';
import 'package:jovecomic_app/ui/shelf_tab.dart';
import 'package:material_ui/material_ui.dart';

import 'fake_core_api.dart';

class _Library extends Fake implements LibraryApi {
  int reads = 0;
  final checks = <List<String>>[];
  List<LibraryUpdate> records = [];
  RefreshReport report = const RefreshReport();
  Completer<RefreshReport>? pending;
  Future<List<LibraryUpdate>> Function()? readOverride;
  bool failRead = false;

  @override
  Future<List<LibraryUpdate>> updates() async {
    reads++;
    if (failRead) throw StateError('read failed');
    if (readOverride case final read?) return read();
    return List.of(records);
  }

  @override
  Future<RefreshReport> refresh(List<String> bookKeys) async {
    checks.add(bookKeys);
    if (pending != null) return pending!.future;
    return report;
  }
}

class _Api extends FakeCoreApi {
  _Api(this.library);

  @override
  final _Library? library;
}

ShelfEntry _book(
  String source,
  String id, {
  bool following = false,
  int? unread,
  int added = 0,
  String category = '默认',
}) => ShelfEntry.fromJson({
  'bookKey': '$source::$id',
  'sourceId': source,
  'bookId': id,
  'title': '作品$id',
  'category': category,
  if (following) 'following': true,
  'unreadCount': ?unread,
  if (added != 0) 'newlyAddedCount': added,
});

const _bonus = LibraryUpdate(
  bookKey: 'A::1',
  chapterKey: 'edition:bonus',
  chapterId: 'raw-51',
  title: '新增番外',
  addedAtMs: 1700000000000,
);

const _next = LibraryUpdate(
  bookKey: 'B::2',
  chapterKey: 'edition:next',
  chapterId: 'raw-12',
  title: '新一话',
  addedAtMs: 1700000001000,
);

Finder _key(String key) => find.byKey(Key(key));

Future<void> _tap(WidgetTester tester, String key) async {
  final button = _key(key);
  if (button.hitTestable().evaluate().isEmpty) {
    await tester.ensureVisible(button);
  }
  await tester.tap(button);
  await tester.pumpAndSettle();
}

class _Shelf {
  _Shelf({bool legacy = false}) : api = _Api(legacy ? null : _Library());

  final _Api api;
  _Library get library => api.library!;
  int localRefreshes = 0;
  late ValueNotifier<List<ShelfEntry>> shelf;
  VoidCallback? onRefresh;
  final opens = <(String, String)>[];
  final writes = <(String, List<String>)>[];
  Future<void> Function()? submit;

  Future<void> _write(String action, List<String> keys) async {
    writes.add((action, keys));
    await submit?.call();
  }

  Future<void> show(
    WidgetTester tester,
    List<ShelfEntry> books, {
    AppSettings settings = const AppSettings(),
    Size size = const Size(390, 844),
    double scale = 1,
    bool amoled = false,
  }) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    final writer = SettingsWriter(api, settings, (_, _) {});
    addTearDown(writer.dispose);
    shelf = ValueNotifier(books);
    addTearDown(shelf.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildJoveTheme(
          brightness: amoled ? Brightness.dark : Brightness.light,
          amoled: amoled,
        ),
        home: Scaffold(
          body: ValueListenableBuilder(
            valueListenable: shelf,
            builder: (context, entries, _) => MediaQuery(
              data: MediaQuery.of(context).copyWith(
                textScaler: TextScaler.linear(scale),
                disableAnimations: true,
              ),
              child: ShelfTab(
                api: api,
                shelf: entries,
                history: const [],
                settings: settings,
                loading: false,
                writer: writer,
                onRefresh: () async {
                  localRefreshes++;
                  onRefresh?.call();
                },
                onOpenDetail: (book) => opens.add((book.bookKey, 'detail')),
                onQuickRead: (book) => opens.add((book.bookKey, 'quick')),
                onOpenUpdate: (book, key) => opens.add((book.bookKey, key)),
                onToggleTheme: () {},
                onGoDiscover: () {},
                onBatchFollow: (keys, enabled) =>
                    _write('follow:$enabled', keys),
                onBatchMoveCategory: (entries, category) => _write(
                  'move:$category',
                  entries.map((e) => e.bookKey).toList(),
                ),
                onBatchRemove: (keys) => _write('remove', keys),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }
}

void main() {
  testWidgets('追更中分类不代表开关，未读未知不补零，查看更新不联网', (tester) async {
    final ui = _Shelf();
    await ui.show(tester, [
      _book('A', '1', category: '追更中'),
      _book('B', '2', unread: 0),
      _book('C', '3', unread: 17),
    ]);
    expect(ui.library.reads, 0);
    expect(find.text('未读 0 话'), findsOneWidget);
    expect(find.text('未读 17 话'), findsOneWidget);
    expect(_key('shelf-following-A::1'), findsNothing);
    await _tap(tester, 'shelf-filter-updates');
    expect(ui.library.reads, 1);
    expect(find.text('已追更 0 本'), findsOneWidget);
    await _tap(tester, 'shelf-check-updates');
    await _tap(tester, 'shelf-filter-all');
    await _tap(tester, 'shelf-filter-updates');
    expect(ui.library.checks, isEmpty);
    expect(ui.localRefreshes, 0);
  });

  testWidgets('只查已开启的可用源，单源重试保留其他失败并按章节键打开更新', (tester) async {
    final ui = _Shelf();
    await ui.show(tester, [
      _book('A', '1', following: true),
      _book('A', '2', following: true),
      _book('A', '3', following: true),
      _book('B', '4', following: true),
      _book('B', '5', category: '追更中'),
      _book('C', '6', following: true),
    ], settings: const AppSettings(disabledSources: {'C': true}));
    expect(_key('shelf-following-A::1'), findsOneWidget);
    await _tap(tester, 'shelf-filter-updates');
    expect(ui.library.checks, isEmpty);
    ui.library.records = [_bonus];
    ui.library.report = const RefreshReport(
      checked: 4,
      added: 1,
      failures: {'A::2': '连接超时', 'A::3': '连接超时', 'B::4': '目录不完整'},
    );
    await _tap(tester, 'shelf-check-updates');
    expect(ui.library.checks.single, ['A::1', 'A::2', 'A::3', 'B::4']);
    expect(ui.localRefreshes, 1);
    expect(find.text('本次检查 4 本，新增 1 话'), findsOneWidget);
    expect(find.text('A · 2 本检查失败'), findsOneWidget);
    expect(find.text('目录不完整'), findsOneWidget);
    expect(_key('shelf-retry-C'), findsNothing);
    ui.library.report = const RefreshReport(
      checked: 2,
      failures: {'A::3': '连接超时'},
    );
    await _tap(tester, 'shelf-retry-A');
    expect(ui.library.checks.last, ['A::2', 'A::3']);
    expect(find.text('A · 1 本检查失败'), findsOneWidget);
    expect(_key('shelf-retry-B'), findsOneWidget);
    ui.library.report = const RefreshReport(checked: 1);
    await _tap(tester, 'shelf-retry-A');
    expect(ui.library.checks.last, ['A::3']);
    expect(_key('shelf-retry-A'), findsNothing);
    await _tap(tester, 'shelf-retry-B');
    expect(ui.library.checks.last, ['B::4']);
    expect(ui.localRefreshes, 4);
    expect(ui.library.reads, 5);
    expect(find.text('作品1'), findsOneWidget);
    expect(find.text('新增番外'), findsOneWidget);
    await tester.tap(find.text('新增番外'));
    await tester.pumpAndSettle();
    expect(ui.opens, [('A::1', 'edition:bonus')]);
    expect(ui.writes, isEmpty);
    expect(ui.library.checks, hasLength(4));
  });

  testWidgets('离开更新后等量换书，角标总数不变也在再次查看时重读', (tester) async {
    final ui = _Shelf();
    ui.library.records = [_bonus];
    await ui.show(tester, [_book('A', '1', added: 1)]);
    await _tap(tester, 'shelf-filter-updates');
    expect(find.text('新增番外'), findsOneWidget);
    await _tap(tester, 'shelf-filter-all');
    ui.shelf.value = [_book('B', '2', added: 1)];
    ui.library.records = [_next];
    await tester.pump();
    expect(ui.library.reads, 1);
    await _tap(tester, 'shelf-filter-updates');
    expect(ui.library.reads, 2);
    expect(find.text('新一话'), findsOneWidget);
    expect(find.text('新增番外'), findsNothing);
    expect(ui.library.checks, isEmpty);
  });

  testWidgets('同书新增角标变化立即重读，迟到的旧列表不能覆盖新记录', (tester) async {
    final ui = _Shelf();
    final old = Completer<List<LibraryUpdate>>();
    ui.library.readOverride = () => old.future;
    await ui.show(tester, [_book('A', '1', following: true)]);
    await tester.tap(_key('shelf-filter-updates'));
    await tester.pump();
    expect(ui.library.reads, 1);

    ui.library.readOverride = null;
    ui.library.records = [_bonus];
    ui.shelf.value = [_book('A', '1', following: true, added: 1)];
    await tester.pump();
    expect(ui.library.reads, 2);
    await tester.pump();
    expect(find.text('新增番外'), findsOneWidget);
    old.complete([]);
    await tester.pumpAndSettle();
    expect(find.text('新增番外'), findsOneWidget);
    expect(ui.library.checks, isEmpty);
  });

  testWidgets('主动检查后等父级应用新书架，再按新成员读取一次列表', (tester) async {
    final ui = _Shelf();
    await ui.show(tester, [_book('A', '1', following: true)]);
    await _tap(tester, 'shelf-filter-updates');
    ui.onRefresh = () {
      ui.shelf.value = [_book('B', '2', following: true, added: 1)];
    };
    // 观察读请求发出时的已挂载书架，不能仅验证最终画面。
    final reads = <List<String>>[];
    ui.library.readOverride = () async {
      final books = tester.widget<ShelfTab>(find.byType(ShelfTab)).shelf;
      reads.add([for (final book in books) book.bookKey]);
      return [_next];
    };
    await _tap(tester, 'shelf-check-updates');
    expect(ui.library.checks.single, ['A::1']);
    expect(ui.localRefreshes, 1);
    expect(reads.single, ['B::2']);
    expect(find.text('新一话'), findsOneWidget);
  });

  testWidgets('检查中切换筛选不重复提交，迟到的已移出作品不显示也不重试', (tester) async {
    final ui = _Shelf();
    final remaining = _book('B', '2', following: true);
    await ui.show(tester, [_book('A', '1', following: true), remaining]);
    await _tap(tester, 'shelf-filter-updates');
    ui.library.pending = Completer<RefreshReport>();
    await tester.tap(_key('shelf-check-updates'));
    await tester.pump();
    await _tap(tester, 'shelf-filter-all');
    expect(_key('shelf-card-B::2'), findsOneWidget);
    await ui.show(tester, [remaining]);
    await tester.tap(_key('shelf-filter-updates'));
    await tester.pump();
    await tester.tap(_key('shelf-check-updates'));
    expect(ui.library.checks, hasLength(1));
    ui.library.records = [_bonus];
    ui.library.pending!.complete(
      const RefreshReport(failures: {'A::1': '失败', 'B::2': '超时'}),
    );
    await tester.pumpAndSettle();
    expect(_key('shelf-retry-A'), findsNothing);
    expect(_key('shelf-retry-B'), findsOneWidget);
    expect(find.text('新增番外'), findsNothing);
    expect(ui.localRefreshes, 1);
  });

  testWidgets('记录读取失败保留上次内容，本地重试不再检查来源', (tester) async {
    final ui = _Shelf();
    ui.library.records = [_bonus];
    await ui.show(tester, [_book('A', '1', following: true)]);
    await _tap(tester, 'shelf-filter-updates');
    ui.library.failRead = true;
    await _tap(tester, 'shelf-check-updates');
    expect(find.text('新增番外'), findsOneWidget);
    expect(find.text('未能读取本机更新记录'), findsOneWidget);
    ui.library.failRead = false;
    await _tap(tester, 'shelf-reload-updates');
    expect(_key('shelf-reload-updates'), findsNothing);
    expect(ui.library.checks, hasLength(1));
    expect(ui.library.reads, 3);
  });

  testWidgets('多选批量开关一次提交，冲突、写入失败不清空选中，分类与移除仍可用', (tester) async {
    final ui = _Shelf();
    await ui.show(tester, [
      _book('A', '1'),
      _book('A', '2', following: true),
    ], settings: const AppSettings(shelfViewMode: 'list'));
    Future<void> select() async {
      await tester.longPress(_key('shelf-card-A::1'));
      await tester.pumpAndSettle();
      await _tap(tester, 'shelf-card-A::2');
      expect(find.text('已选 2 本'), findsOneWidget);
    }

    await select();
    ui.submit = () async => throw const LibraryConflict();
    await _tap(tester, 'shelf-batch-follow');
    expect(find.textContaining('书架已变更'), findsOneWidget);
    expect(find.text('已选 2 本'), findsOneWidget);
    ui.submit = null;
    await _tap(tester, 'shelf-batch-follow');
    expect(find.text('已选 2 本'), findsNothing);
    await select();
    await _tap(tester, 'shelf-batch-unfollow');
    await select();
    await _tap(tester, 'shelf-batch-move');
    await tester.tap(find.text('已完结'));
    await tester.pumpAndSettle();
    await select();
    ui.submit = () async => throw StateError('write failed');
    await _tap(tester, 'shelf-batch-remove');
    expect(find.textContaining('已保留选择'), findsOneWidget);
    expect(find.text('已选 2 本'), findsOneWidget);
    ui.submit = null;
    await _tap(tester, 'shelf-batch-remove');
    expect(ui.writes.map((e) => e.$1), [
      'follow:true',
      'follow:true',
      'follow:false',
      'move:已完结',
      'remove',
      'remove',
    ]);
    for (final (_, keys) in ui.writes) {
      expect(keys, ['A::1', 'A::2']);
    }
    expect(ui.library.reads, 0);
    expect(ui.library.checks, isEmpty);
    expect(ui.opens, isEmpty);
  });

  testWidgets('窄屏大字号下可选择、检查、查看失败和点进章节', (tester) async {
    final ui = _Shelf();
    ui.library.records = [_bonus];
    ui.library.report = const RefreshReport(
      failures: {'LongSourceName::2': '来源超时'},
    );
    await ui.show(
      tester,
      [
        _book('A', '1', following: true, unread: 120),
        _book('LongSourceName', '2', following: true),
      ],
      size: const Size(280, 640),
      scale: 1.5,
      amoled: true,
    );
    await tester.longPress(_key('shelf-card-A::1'));
    await tester.pumpAndSettle();
    await _tap(tester, 'shelf-batch-unfollow');
    expect(ui.writes.single.$2, ['A::1']);
    await _tap(tester, 'shelf-filter-updates');
    await _tap(tester, 'shelf-check-updates');
    await _tap(tester, 'shelf-retry-LongSourceName');
    expect(ui.library.checks.last, ['LongSourceName::2']);
    await _tap(tester, 'shelf-update-A::1-edition:bonus');
    expect(ui.opens.single, ('A::1', 'edition:bonus'));
    expect(tester.takeException(), isNull);
  });

  testWidgets('旧核不显示更新操作且拒绝不安全批量写入，原书架仍可打开', (tester) async {
    final ui = _Shelf(legacy: true);
    await ui.show(tester, [_book('A', '1')]);
    expect(_key('shelf-filter-updates'), findsNothing);
    await tester.longPress(_key('shelf-card-A::1'));
    await tester.pumpAndSettle();
    expect(find.textContaining('当前内核不支持批量操作'), findsOneWidget);
    expect(_key('shelf-batch-move'), findsNothing);
    expect(_key('shelf-batch-remove'), findsNothing);
    expect(_key('shelf-batch-follow'), findsNothing);
    await _tap(tester, 'shelf-card-A::1');
    await _tap(tester, 'shelf-resume-A::1');
    expect(ui.opens, [('A::1', 'detail'), ('A::1', 'quick')]);
    expect(ui.writes, isEmpty);
  });
}
