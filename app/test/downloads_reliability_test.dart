import 'package:flutter_test/flutter_test.dart';
import 'package:jovecomic_app/core/models.dart';
import 'package:jovecomic_app/core/theme.dart';
import 'package:jovecomic_app/ui/detail_page.dart';
import 'package:jovecomic_app/ui/downloads_tab.dart';
import 'package:material_ui/material_ui.dart';

import 'fake_core_api.dart';

class _RepairDetailApi extends FakeCoreApi {
  _RepairDetailApi({required this.damagedChapterIds});

  final Set<String> damagedChapterIds;
  final List<(String, String, String)> actions = <(String, String, String)>[];

  @override
  Future<MangaDetail> getDetail(String sourceId, String bookId) async {
    final base = await super.getDetail(sourceId, bookId);
    return base.copyWith(
      chapters: [
        for (final ch in base.chapters)
          ChapterSummary(
            id: ch.id,
            index: ch.index,
            title: ch.title,
            downloaded: true,
            offlinePages: 12,
            damaged: damagedChapterIds.contains(ch.id),
          ),
      ],
    );
  }

  @override
  Future<DownloadsOverview> downloadAction({
    required String action,
    String taskId = '',
    String bookKey = '',
    String chapterId = '',
  }) async {
    actions.add((action, bookKey, chapterId));
    if (action == 'repairChapter') {
      damagedChapterIds.remove(chapterId);
    }
    return super.downloadAction(
      action: action,
      taskId: taskId,
      bookKey: bookKey,
      chapterId: chapterId,
    );
  }
}

DownloadTask _task({
  required String id,
  required String status,
  int completed = 0,
  int total = 20,
  int bytes = 524288,
  bool pendingResume = false,
  bool repairOnly = false,
  String title = '夜行漫游录',
  String chapterTitle = '第 1 话',
  String error = '',
}) => DownloadTask(
  taskId: id,
  bookKey: 'ManhwaClub::solo-arc',
  sourceId: 'ManhwaClub',
  bookId: 'solo-arc',
  bookTitle: title,
  coverUrl: '',
  chapterId: id,
  chapterTitle: chapterTitle,
  status: status,
  completedPages: completed,
  totalPages: total,
  bytesWritten: bytes,
  pendingResume: pendingResume,
  repairOnly: repairOnly,
  error: error,
);

Widget _wrapDownloads({
  required FakeCoreApi api,
  required ValueNotifier<DownloadsOverview> state,
  required Future<void> Function(
    String action, {
    String taskId,
    String bookKey,
    String chapterId,
  })
  onAction,
  void Function(OfflineBookSummary)? onOpenBook,
  double textScale = 1.0,
}) {
  return MaterialApp(
    theme: buildJoveTheme(),
    builder: (context, child) => MediaQuery(
      data: MediaQuery.of(context)
          .copyWith(textScaler: TextScaler.linear(textScale)),
      child: child!,
    ),
    home: Scaffold(
      body: ValueListenableBuilder<DownloadsOverview>(
        valueListenable: state,
        builder: (_, overview, _) => DownloadsTab(
          api: api,
          overview: overview,
          onRefresh: () async {},
          onAction: onAction,
          onClearCache: () async {},
          onOpenOfflineBook: onOpenBook ?? (_) {},
        ),
      ),
    ),
  );
}

void main() {
  testWidgets('本地书原件损坏只提示重新导入，不提供联网修复', (tester) async {
    final state = ValueNotifier(
      const DownloadsOverview(
        tasks: [],
        offlineBooks: [
          OfflineBookSummary(
            bookKey: 'local::book',
            sourceId: 'local',
            bookId: 'book',
            title: '本机漫画',
            coverUrl: '',
            defaultMode: ReadingMode.paged,
            totalBytes: 0,
            chapterCount: 1,
            chapters: [
              ChapterSummary(
                id: 'c',
                index: 0,
                title: '损坏',
                downloaded: true,
                damaged: true,
              ),
            ],
          ),
        ],
        storage: StorageStats(offlineBytes: 0, cacheBytes: 0, offlineBooks: 1),
      ),
    );
    addTearDown(state.dispose);
    await tester.pumpWidget(
      _wrapDownloads(
        api: FakeCoreApi(),
        state: state,
        onAction: (action, {taskId = '', bookKey = '', chapterId = ''}) async =>
            fail('不可联网修复'),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('重新导入原文件'), findsOneWidget);
    expect(find.text('修复坏页'), findsNothing);
  });

  testWidgets('冷开待续传横幅展示待继续项数与已保存页数，一键继续触发 resumePending 且不唤醒手动暂停项', (
    tester,
  ) async {
    final api = FakeCoreApi();
    final actions = <String>[];
    final state = ValueNotifier<DownloadsOverview>(
      DownloadsOverview(
        tasks: [
          _task(
            id: 't-1',
            status: 'paused',
            completed: 63,
            total: 100,
            pendingResume: true,
            chapterTitle: '第 1 话',
          ),
          _task(
            id: 't-2',
            status: 'paused',
            completed: 12,
            total: 40,
            pendingResume: true,
            chapterTitle: '第 2 话',
          ),
          _task(
            id: 't-manual',
            status: 'paused',
            completed: 5,
            total: 20,
            pendingResume: false,
            chapterTitle: '第 3 话（手动暂停）',
          ),
        ],
        offlineBooks: const [],
        storage: const StorageStats(
          offlineBytes: 1024 * 1024,
          cacheBytes: 2048,
          offlineBooks: 0,
        ),
      ),
    );
    addTearDown(state.dispose);

    await tester.pumpWidget(
      _wrapDownloads(
        api: api,
        state: state,
        onAction: (action, {taskId = '', bookKey = '', chapterId = ''}) async {
          actions.add(action);
          if (action == 'resumePending') {
            state.value = DownloadsOverview(
              tasks: [
                for (final t in state.value.tasks)
                  t.pendingResume
                      ? _task(
                          id: t.taskId,
                          status: 'queued',
                          completed: t.completedPages,
                          total: t.totalPages,
                          pendingResume: false,
                          chapterTitle: t.chapterTitle,
                        )
                      : t,
              ],
              offlineBooks: state.value.offlineBooks,
              storage: state.value.storage,
            );
          }
        },
      ),
    );
    await tester.pumpAndSettle();

    expect(
      find.byKey(const Key('downloads-pending-resume-banner')),
      findsOneWidget,
    );
    expect(find.textContaining('2 项下载待继续'), findsOneWidget);
    expect(find.textContaining('已保存 75 页'), findsOneWidget);
    expect(find.textContaining('上次未完成 · 已存 63/100 页'), findsOneWidget);

    await tester.tap(find.byKey(const Key('downloads-resume-pending')));
    await tester.pumpAndSettle();

    expect(actions, ['resumePending']);
    expect(
      find.byKey(const Key('downloads-pending-resume-banner')),
      findsNothing,
    );
    expect(
      state.value.tasks.singleWhere((t) => t.taskId == 't-manual').status,
      'paused',
    );
    expect(find.byKey(const Key('downloads-action-pause-all')), findsOneWidget);
  });

  testWidgets('批量队列控制栏按任务状态显隐并准确触发全部暂停、全部继续、重试失败与清理已完成', (tester) async {
    final api = FakeCoreApi();
    final calls = <String>[];
    final state = ValueNotifier<DownloadsOverview>(
      DownloadsOverview(
        tasks: [
          _task(id: 'active-1', status: 'downloading', completed: 4, total: 10),
          _task(
            id: 'failed-1',
            status: 'failed',
            completed: 2,
            total: 10,
            error: '连接中断',
          ),
          _task(id: 'done-1', status: 'completed', completed: 10, total: 10),
        ],
        offlineBooks: const [],
        storage: const StorageStats(
          offlineBytes: 0,
          cacheBytes: 0,
          offlineBooks: 0,
        ),
      ),
    );
    addTearDown(state.dispose);

    await tester.pumpWidget(
      _wrapDownloads(
        api: api,
        state: state,
        onAction: (action, {taskId = '', bookKey = '', chapterId = ''}) async {
          calls.add(action);
          final cur = state.value.tasks;
          switch (action) {
            case 'pauseAll':
              state.value = DownloadsOverview(
                tasks: [
                  for (final t in cur)
                    t.status == 'downloading' || t.status == 'queued'
                        ? _task(
                            id: t.taskId,
                            status: 'paused',
                            completed: t.completedPages,
                            total: t.totalPages,
                          )
                        : t,
                ],
                offlineBooks: const [],
                storage: state.value.storage,
              );
            case 'resumeAll':
              state.value = DownloadsOverview(
                tasks: [
                  for (final t in cur)
                    t.status == 'paused'
                        ? _task(
                            id: t.taskId,
                            status: 'queued',
                            completed: t.completedPages,
                            total: t.totalPages,
                          )
                        : t,
                ],
                offlineBooks: const [],
                storage: state.value.storage,
              );
            case 'retryFailed':
              state.value = DownloadsOverview(
                tasks: [
                  for (final t in cur)
                    t.status == 'failed'
                        ? _task(
                            id: t.taskId,
                            status: 'queued',
                            completed: t.completedPages,
                            total: t.totalPages,
                          )
                        : t,
                ],
                offlineBooks: const [],
                storage: state.value.storage,
              );
            case 'clearFinished':
              state.value = DownloadsOverview(
                tasks: [
                  for (final t in cur)
                    if (t.status != 'completed' && t.status != 'cancelled') t,
                ],
                offlineBooks: const [],
                storage: state.value.storage,
              );
          }
        },
      ),
    );
    await tester.pumpAndSettle();

    // 初始无 paused，有 downloading / failed / completed
    expect(find.byKey(const Key('downloads-action-resume-all')), findsNothing);
    expect(find.byKey(const Key('downloads-action-pause-all')), findsOneWidget);
    expect(
      find.byKey(const Key('downloads-action-retry-failed')),
      findsOneWidget,
    );
    expect(
      find.byKey(const Key('downloads-action-clear-finished')),
      findsOneWidget,
    );

    await tester.tap(find.byKey(const Key('downloads-action-pause-all')));
    await tester.pumpAndSettle();
    expect(calls.last, 'pauseAll');
    expect(find.byKey(const Key('downloads-action-pause-all')), findsNothing);
    expect(
      find.byKey(const Key('downloads-action-resume-all')),
      findsOneWidget,
    );

    await tester.tap(find.byKey(const Key('downloads-action-resume-all')));
    await tester.pumpAndSettle();
    expect(calls.last, 'resumeAll');

    await tester.tap(find.byKey(const Key('downloads-action-retry-failed')));
    await tester.pumpAndSettle();
    expect(calls.last, 'retryFailed');
    expect(
      find.byKey(const Key('downloads-action-retry-failed')),
      findsNothing,
    );

    await tester.tap(find.byKey(const Key('downloads-action-clear-finished')));
    await tester.pumpAndSettle();
    expect(calls.last, 'clearFinished');
    expect(
      find.byKey(const Key('downloads-action-clear-finished')),
      findsNothing,
    );
  });

  testWidgets('离线损坏章节显示需修复角标与修复坏页按钮，下载页与详情页均可触发 repairChapter', (tester) async {
    final api = FakeCoreApi();
    final repairCalls = <(String, String, String)>[];
    var openedBooks = 0;
    const bookKey = 'ManhwaClub::solo-arc';
    final state = ValueNotifier<DownloadsOverview>(
      DownloadsOverview(
        tasks: [
          _task(
            id: 'repair-1',
            status: 'downloading',
            completed: 2,
            total: 12,
            repairOnly: true,
            chapterTitle: '第 1 话',
          ),
        ],
        offlineBooks: const [
          OfflineBookSummary(
            bookKey: bookKey,
            sourceId: 'ManhwaClub',
            bookId: 'solo-arc',
            title: '夜行漫游录',
            coverUrl: '',
            defaultMode: ReadingMode.webtoon,
            totalBytes: 2 * 1024 * 1024,
            chapterCount: 2,
            chapters: [
              ChapterSummary(
                id: 'ch-1',
                index: 0,
                title: '第 1 话 · 完好',
                downloaded: true,
                offlinePages: 12,
                damaged: false,
              ),
              ChapterSummary(
                id: 'ch-2',
                index: 1,
                title: '第 2 话 · 缺页',
                downloaded: true,
                offlinePages: 11,
                damaged: true,
              ),
            ],
          ),
        ],
        storage: const StorageStats(
          offlineBytes: 2 * 1024 * 1024,
          cacheBytes: 0,
          offlineBooks: 1,
        ),
      ),
    );
    addTearDown(state.dispose);

    await tester.pumpWidget(
      _wrapDownloads(
        api: api,
        state: state,
        onOpenBook: (_) => openedBooks++,
        onAction: (action, {taskId = '', bookKey = '', chapterId = ''}) async {
          repairCalls.add((action, bookKey, chapterId));
          state.value = DownloadsOverview(
            tasks: [
              _task(
                id: '$bookKey::$chapterId',
                status: 'queued',
                completed: 11,
                total: 12,
                repairOnly: true,
                chapterTitle: '第 2 话 · 缺页',
              ),
            ],
            offlineBooks: state.value.offlineBooks,
            storage: state.value.storage,
          );
        },
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('坏页修复中'), findsOneWidget);
    expect(find.text('需修复 1 话'), findsOneWidget);
    expect(
      find.byKey(const Key('downloads-repair-ManhwaClub::solo-arc-ch-1')),
      findsNothing,
    );
    final repairBtn = find.byKey(
      const Key('downloads-repair-ManhwaClub::solo-arc-ch-2'),
    );
    expect(repairBtn, findsOneWidget);

    await tester.ensureVisible(repairBtn);
    await tester.pumpAndSettle();
    await tester.tap(repairBtn);
    await tester.pumpAndSettle();

    expect(repairCalls, [('repairChapter', bookKey, 'ch-2')]);
    expect(openedBooks, 0, reason: '点击修复坏页不应误触打开离线书籍卡片');
    expect(find.text('待修复'), findsOneWidget);

    // 验证详情页章节行坏页提示与点击修复
    final detailApi = _RepairDetailApi(damagedChapterIds: {'ch-2'});
    var downloadsChanged = 0;
    await tester.pumpWidget(
      MaterialApp(
        theme: buildJoveTheme(),
        home: DetailPage(
          api: detailApi,
          summary: FakeCoreApi.sampleStripBook,
          onOpenReader: (_, _, {resumeAnchor}) async {},
          onShelfChanged: () {},
          onDownloadsChanged: () => downloadsChanged++,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.textContaining('副本损坏 · 点此修复'), findsOneWidget);
    final detailRepairBtn = find.byKey(const Key('detail-repair-ch-2'));
    expect(detailRepairBtn, findsOneWidget);
    await tester.ensureVisible(detailRepairBtn);
    await tester.pumpAndSettle();
    await tester.tap(detailRepairBtn);
    await tester.pumpAndSettle();

    expect(detailApi.actions, [('repairChapter', bookKey, 'ch-2')]);
    expect(downloadsChanged, 1);
    expect(find.textContaining('副本损坏 · 点此修复'), findsNothing);
  });

  testWidgets('320x640 @ 1.6x 窄屏大字与 800x390 横屏下队列横幅、批量按钮与损坏卡片零溢出', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(320, 640);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);

    final api = FakeCoreApi();
    final state = ValueNotifier<DownloadsOverview>(
      DownloadsOverview(
        tasks: [
          _task(
            id: 'p-1',
            status: 'paused',
            completed: 63,
            total: 100,
            pendingResume: true,
            title: '超长漫画标题用于检验窄屏大字折行与防溢出表现',
            chapterTitle: '第 108 话 · 漫长的夜航与黎明前夕',
          ),
          _task(id: 'd-1', status: 'downloading', completed: 5, total: 20),
          _task(
            id: 'f-1',
            status: 'failed',
            completed: 1,
            total: 20,
            repairOnly: true,
            error: '上游响应超时',
          ),
          _task(id: 'c-1', status: 'completed', completed: 20, total: 20),
        ],
        offlineBooks: const [
          OfflineBookSummary(
            bookKey: 'ManhwaClub::solo-arc',
            sourceId: 'ManhwaClub',
            bookId: 'solo-arc',
            title: '超长离线作品标题用于验证窄屏大字下需修复角标不溢出',
            coverUrl: '',
            defaultMode: ReadingMode.webtoon,
            totalBytes: 15 * 1024 * 1024,
            chapterCount: 3,
            chapters: [
              ChapterSummary(
                id: 'ch-1',
                index: 0,
                title: '第 1 话 · 非常长的损坏章节名称测试',
                downloaded: true,
                damaged: true,
              ),
              ChapterSummary(
                id: 'ch-2',
                index: 1,
                title: '第 2 话 · 第二处缺页损坏',
                downloaded: true,
                damaged: true,
              ),
            ],
          ),
        ],
        storage: const StorageStats(
          offlineBytes: 15 * 1024 * 1024,
          cacheBytes: 512 * 1024,
          offlineBooks: 1,
        ),
      ),
    );
    addTearDown(state.dispose);

    await tester.pumpWidget(
      _wrapDownloads(
        api: api,
        state: state,
        textScale: 1.6,
        onAction: (_, {taskId = '', bookKey = '', chapterId = ''}) async {},
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);

    await tester.drag(find.byType(CustomScrollView), const Offset(0, -360));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);

    tester.view.physicalSize = const Size(800, 390);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });
}
