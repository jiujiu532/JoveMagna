import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:jovecomic_app/core/core_api.dart';
import 'package:jovecomic_app/core/download_feed.dart';
import 'package:jovecomic_app/core/models.dart';
import 'package:jovecomic_app/core/native_bridge.dart';
import 'package:jovecomic_app/core/settings_writer.dart';
import 'package:jovecomic_app/core/theme.dart';
import 'package:jovecomic_app/main.dart';
import 'package:jovecomic_app/ui/downloads_tab.dart';
import 'package:jovecomic_app/ui/profile_tab.dart';
import 'package:jovecomic_app/ui/read_cleanup_sheet.dart';
import 'package:material_ui/material_ui.dart';

import 'fake_core_api.dart';

class _NotificationRecord {
  const _NotificationRecord({
    required this.id,
    required this.title,
    required this.body,
    required this.progress,
    required this.max,
    required this.ongoing,
    required this.cancel,
  });

  final int id;
  final String title;
  final String body;
  final int progress;
  final int max;
  final bool ongoing;
  final bool cancel;
}

class _ControlledFeedApi extends FakeCoreApi {
  _ControlledFeedApi({required this.current});

  DownloadSummary current;
  final List<Completer<DownloadSummary>> waits = <Completer<DownloadSummary>>[];
  final List<(bool?, bool?)> networkStateCalls = <(bool?, bool?)>[];
  int activeSessionProtectedCount = 0;
  final List<(bool, int, bool)> cleanupCalls = <(bool, int, bool)>[];

  late final SmartShelfApi _wrappedSmart = _InterceptSmartShelfApi(
    this,
    super.smartShelf!,
  );

  @override
  SmartShelfApi? get smartShelf => smartShelfEnabled ? _wrappedSmart : null;

  @override
  Future<DownloadSummary> downloadSummary({DownloadSummary? after}) {
    if (after == null) {
      return Future<DownloadSummary>.value(current);
    }
    final c = Completer<DownloadSummary>();
    waits.add(c);
    return c.future;
  }
}

class _InterceptSmartShelfApi implements SmartShelfApi {
  _InterceptSmartShelfApi(this._host, this._delegate);

  final _ControlledFeedApi _host;
  final SmartShelfApi _delegate;

  @override
  Future<DownloadSummary> setDownloadNetworkState({
    bool? unmeteredWifi,
    bool? allowCellularOnce,
  }) async {
    _host.networkStateCalls.add((unmeteredWifi, allowCellularOnce));
    await _delegate.setDownloadNetworkState(
      unmeteredWifi: unmeteredWifi,
      allowCellularOnce: allowCellularOnce,
    );
    final settings = await _host.getSettings();
    final hasActive = _host.current.active > 0;
    final next = DownloadSummary(
      epoch: _host.current.epoch,
      cursor: _host.current.cursor + 1,
      offlineRevision: _host.current.offlineRevision,
      active: _host.current.active,
      tasks: _host.current.tasks,
      waitingForWifi:
          settings.downloadWifiOnly &&
          !_host.unmeteredWifiState &&
          !_host.allowCellularOnceState &&
          hasActive,
      unmeteredWifi: _host.unmeteredWifiState,
      allowCellularOnce: _host.allowCellularOnceState,
    );
    _host.current = next;
    return next;
  }

  @override
  Future<ReadCleanupResult> cleanupReadChapters({
    bool dryRun = true,
    int keepRecentPerBook = 0,
    bool protectBookmarked = true,
    List<String> bookKeys = const <String>[],
  }) async {
    _host.cleanupCalls.add((dryRun, keepRecentPerBook, protectBookmarked));
    final res = await _delegate.cleanupReadChapters(
      dryRun: dryRun,
      keepRecentPerBook: keepRecentPerBook,
      protectBookmarked: protectBookmarked,
      bookKeys: bookKeys,
    );
    return ReadCleanupResult(
      dryRun: res.dryRun,
      candidateChapters: res.candidateChapters,
      affectedBooks: res.affectedBooks,
      freedBytes: res.freedBytes,
      protectedUnread: res.protectedUnread,
      protectedBookmarked: res.protectedBookmarked,
      protectedRecent: res.protectedRecent,
      protectedActiveSession: _host.activeSessionProtectedCount,
      items: res.items,
    );
  }

  @override
  Future<int> ackUpdates({int seenThroughMs = 0}) =>
      _delegate.ackUpdates(seenThroughMs: seenThroughMs);

  @override
  Future<({List<LibraryUpdate> items, int lastViewedAtMs, int unviewedCount})>
  listUpdatesInbox() => _delegate.listUpdatesInbox();

  @override
  Future<List<String>> manageCategory(
    String revision, {
    required String mode,
    String name = '',
    String newName = '',
    List<String> order = const <String>[],
  }) => _delegate.manageCategory(
    revision,
    mode: mode,
    name: name,
    newName: newName,
    order: order,
  );

  @override
  Future<void> setBookAutoDownload(
    String revision,
    List<String> bookKeys, {
    required bool enabled,
  }) => _delegate.setBookAutoDownload(revision, bookKeys, enabled: enabled);

  @override
  Future<void> setCategories(
    String revision,
    List<String> bookKeys, {
    List<String> addCategories = const <String>[],
    List<String> removeCategories = const <String>[],
  }) => _delegate.setCategories(
    revision,
    bookKeys,
    addCategories: addCategories,
    removeCategories: removeCategories,
  );

  @override
  Future<SmartEnqueueResult> smartEnqueue({
    required List<String> bookKeys,
    required String mode,
    int limit = 0,
    String editionKey = '',
  }) => _delegate.smartEnqueue(
    bookKeys: bookKeys,
    mode: mode,
    limit: limit,
    editionKey: editionKey,
  );

  @override
  Future<RefreshReport> smartRefresh(
    List<String> bookKeys, {
    bool smart = true,
    bool force = false,
  }) => _delegate.smartRefresh(bookKeys, smart: smart, force: force);
}

DownloadTask _sampleTask({
  required String id,
  required String status,
  int completed = 0,
  int total = 10,
  String bookTitle = '夜行漫游录',
  String chapterTitle = '第 1 话',
}) => DownloadTask(
  taskId: id,
  bookKey: 'ManhwaClub::solo-arc',
  sourceId: 'ManhwaClub',
  bookId: 'solo-arc',
  bookTitle: bookTitle,
  coverUrl: '',
  chapterId: id,
  chapterTitle: chapterTitle,
  status: status,
  completedPages: completed,
  totalPages: total,
  bytesWritten: completed * 32768,
);

void main() {
  tearDown(() {
    NativeCoreBridge.debugUnmeteredWifiOverride = null;
  });

  test('DownloadFeed 冷启动空队列零探测零通知；开启仅 Wi-Fi、单次放行与通知节流/终态/异常吞吐精准闭环', () async {
    var settings = const AppSettings();
    var isWifi = false;
    var probeCalls = 0;
    var throwInNotify = false;
    final notifications = <_NotificationRecord>[];

    final api = _ControlledFeedApi(
      current: const DownloadSummary(
        epoch: 'e1',
        cursor: 0,
        offlineRevision: 0,
        active: 0,
      ),
    );

    final feed = DownloadFeed(
      api,
      api.current,
      () {},
      () {},
      settingsProvider: () => settings,
      wifiProbe: () async {
        probeCalls++;
        return isWifi;
      },
      notificationSink:
          ({
            required id,
            required title,
            required body,
            required progress,
            required max,
            required ongoing,
            required cancel,
          }) async {
            if (throwInNotify) {
              throw StateError('platform notification permission denied');
            }
            notifications.add(
              _NotificationRecord(
                id: id,
                title: title,
                body: body,
                progress: progress,
                max: max,
                ongoing: ongoing,
                cancel: cancel,
              ),
            );
          },
    );
    addTearDown(feed.dispose);

    // 1. 默认冷启动（downloadWifiOnly == false 且 active == 0）：0 探测、0 网络请求、0 通知
    feed.start();
    await Future<void>.delayed(Duration.zero);
    expect(probeCalls, 0);
    expect(api.networkStateCalls, isEmpty);
    expect(notifications, isEmpty);

    // 2. 开启 downloadWifiOnly 且处于蜂窝网，存在活跃下载任务
    settings = await api.patchSettings(settings.revision, {
      'downloadWifiOnly': true,
    });
    api.current = DownloadSummary(
      epoch: 'e1',
      cursor: 1,
      offlineRevision: 0,
      active: 1,
      tasks: [_sampleTask(id: 'ch-1', status: 'queued', completed: 2)],
    );
    await feed.syncNetworkPolicy();
    await Future<void>.delayed(Duration.zero);

    expect(probeCalls, 1);
    expect(api.networkStateCalls, [(false, null)]);
    expect(notifications, hasLength(1));
    expect(notifications.last.id, 1090);
    expect(notifications.last.ongoing, isTrue);
    expect(notifications.last.title, contains('等待 Wi-Fi'));

    // 3. 单次允许流量放行
    await feed.allowCellularOnce();
    await Future<void>.delayed(Duration.zero);
    expect(api.networkStateCalls.last, (null, true));
    expect(notifications.last.title, contains('正在下载'));
    expect(notifications.last.progress, 2);
    expect(notifications.last.max, 10);

    // 4. 250ms 内高频同活跃数进度推进应被节流
    final countBeforeThrottle = notifications.length;
    api.waits.last.complete(
      DownloadSummary(
        epoch: 'e1',
        cursor: 3,
        offlineRevision: 0,
        active: 1,
        tasks: [_sampleTask(id: 'ch-1', status: 'downloading', completed: 5)],
        unmeteredWifi: false,
        allowCellularOnce: true,
      ),
    );
    await Future<void>.delayed(Duration.zero);
    expect(
      notifications.length,
      countBeforeThrottle,
      reason: '< 250ms 内相同活跃任务数的中间进度应被节流',
    );

    // 跨过 260ms 后推进进度应发送更新通知，且平台异常静默吞掉不影响状态机
    await Future<void>.delayed(const Duration(milliseconds: 270));
    throwInNotify = true;
    api.waits.last.complete(
      DownloadSummary(
        epoch: 'e1',
        cursor: 4,
        offlineRevision: 0,
        active: 1,
        tasks: [_sampleTask(id: 'ch-1', status: 'downloading', completed: 8)],
        unmeteredWifi: false,
        allowCellularOnce: true,
      ),
    );
    await Future<void>.delayed(Duration.zero);
    expect(feed.active, 1, reason: '通知异常不得破坏下载流跟踪循环');

    // 5. 下载完成转为 active == 0，立即发送 ongoing: false 完成通知
    throwInNotify = false;
    api.waits.last.complete(
      DownloadSummary(
        epoch: 'e1',
        cursor: 5,
        offlineRevision: 1,
        active: 0,
        tasks: [_sampleTask(id: 'ch-1', status: 'completed', completed: 10)],
        unmeteredWifi: false,
      ),
    );
    await Future<void>.delayed(Duration.zero);
    expect(feed.active, 0);
    expect(notifications.last.ongoing, isFalse);
    expect(notifications.last.cancel, isFalse);
    expect(notifications.last.title, contains('已完成'));

    // 6. 新一轮活跃任务全部取消（无完成项）转为 active == 0 时，发送 cancel: true 撤下通知
    isWifi = true;
    api.current = DownloadSummary(
      epoch: 'e1',
      cursor: 6,
      offlineRevision: 1,
      active: 1,
      tasks: [_sampleTask(id: 'ch-2', status: 'downloading', completed: 1)],
    );
    feed.sync();
    await Future<void>.delayed(Duration.zero);
    expect(notifications.last.ongoing, isTrue);

    api.waits.last.complete(
      const DownloadSummary(
        epoch: 'e1',
        cursor: 7,
        offlineRevision: 1,
        active: 0,
        tasks: <DownloadTask>[],
      ),
    );
    await Future<void>.delayed(Duration.zero);
    expect(notifications.last.cancel, isTrue);
    expect(notifications.last.ongoing, isFalse);
  });

  testWidgets('下载页自动化卡片、非 Wi-Fi 等待横幅与单次流量放行在主壳中完整联动', (tester) async {
    NativeCoreBridge.debugUnmeteredWifiOverride = false;
    final api = FakeCoreApi();
    api.setTasksForTest([
      _sampleTask(id: 'ch-1', status: 'queued', completed: 1, total: 12),
    ]);

    await tester.pumpWidget(JoveComicApp(injectedApi: api));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('nav-tab-downloads')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('downloads-automation-card')), findsOneWidget);
    expect(
      find.byKey(const Key('downloads-wifi-waiting-banner')),
      findsNothing,
    );

    // 开启「仅 Wi-Fi 下载」与「追更自动下载新话」
    await tester.tap(find.byKey(const Key('downloads-switch-auto-download')));
    await tester.pumpAndSettle();
    expect((await api.getSettings()).autoDownloadFollowing, isTrue);

    await tester.tap(find.byKey(const Key('downloads-switch-wifi-only')));
    await tester.pumpAndSettle();
    expect((await api.getSettings()).downloadWifiOnly, isTrue);
    expect(api.unmeteredWifiState, isFalse);

    // 非 Wi-Fi 且存在排队任务，立即展示等待 Wi-Fi 横幅
    expect(
      find.byKey(const Key('downloads-wifi-waiting-banner')),
      findsOneWidget,
    );
    expect(
      find.textContaining('当前处于非 Wi-Fi 网络，下载队列已暂停等待 Wi-Fi'),
      findsOneWidget,
    );

    // 点击「本次允许流量」单次放行，横幅立刻解除
    await tester.tap(find.byKey(const Key('downloads-allow-cellular-once')));
    await tester.pumpAndSettle();
    expect(api.allowCellularOnceState, isTrue);
    expect(
      find.byKey(const Key('downloads-wifi-waiting-banner')),
      findsNothing,
    );
  });

  testWidgets('读后清理预览抽屉：保留话数切换、书签与活跃会话保护、空态禁用与确认清理闭环', (tester) async {
    final api = _ControlledFeedApi(
      current: const DownloadSummary(
        epoch: 'e1',
        cursor: 0,
        offlineRevision: 0,
        active: 0,
      ),
    )..activeSessionProtectedCount = 1;

    await api.saveToShelf(
      const ShelfEntry(
        bookKey: 'ManhwaClub::solo-arc',
        sourceId: 'ManhwaClub',
        bookId: 'solo-arc',
        title: '夜行漫游录',
        coverUrl: '',
        defaultMode: ReadingMode.webtoon,
      ),
    );
    final detail = await api.getDetail('ManhwaClub', 'solo-arc');
    await api.enqueueDownload(
      detail: detail,
      chapters: const [
        ChapterSummary(id: 'ch-1', index: 0, title: '第 1 话'),
        ChapterSummary(id: 'ch-2', index: 1, title: '第 2 话'),
        ChapterSummary(id: 'ch-3', index: 2, title: '第 3 话'),
        ChapterSummary(id: 'ch-4', index: 3, title: '第 4 话'),
      ],
    );
    api.setTasksForTest(const <DownloadTask>[]);

    // ch-1..ch-3 已读（其中 ch-2 有书签），ch-4 未读
    api.chapterReadStates['ManhwaClub::solo-arc'] = <String, String>{
      'ch-1': 'read',
      'ch-2': 'read',
      'ch-3': 'read',
      'ch-4': 'unread',
    };
    api.bookmarkedChapters['ManhwaClub::solo-arc'] = <String>{'ch-2'};

    var cleanedCallbacks = 0;
    var overview = await api.getDownloadsOverview();

    await tester.pumpWidget(
      StatefulBuilder(
        builder: (context, setHostState) => MaterialApp(
          theme: buildJoveTheme(),
          home: Scaffold(
            body: DownloadsTab(
              api: api,
              overview: overview,
              onRefresh: () async {
                final next = await api.getDownloadsOverview();
                setHostState(() => overview = next);
              },
              onCleanupCompleted: () async {
                cleanedCallbacks++;
                final next = await api.getDownloadsOverview();
                setHostState(() => overview = next);
              },
              onAction: (
                _, {
                taskId = '',
                bookKey = '',
                chapterId = '',
              }) async {},
              onClearCache: () async {},
              onOpenOfflineBook: (_) {},
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // 打开「清理已读」抽屉，默认 keepRecent = 0, protectBookmarked = true -> 待清理 ch-1, ch-3（2 话）
    await tester.tap(find.byKey(const Key('downloads-open-read-cleanup')));
    await tester.pumpAndSettle();

    expect(find.byType(ReadCleanupSheet), findsOneWidget);
    expect(find.byKey(const Key('read-cleanup-sheet')), findsOneWidget);
    expect(api.cleanupCalls.last, (true, 0, true));
    expect(find.text('1 本 · 2 话'), findsOneWidget);
    expect(find.text('释放空间 8.0 KB'), findsOneWidget);
    expect(find.text('已保护未读/在读 1 话 · 书签 1 话 · 最近已读 0 话'), findsOneWidget);
    expect(find.text('阅读中/下载中保护 1 话'), findsOneWidget);
    expect(find.text('夜行漫游录'), findsWidgets);

    // 切换为「保留 3 话」：3 话已读全部被保留 -> candidateChapters == 0，展示空态且禁用确认按钮
    await tester.tap(find.byKey(const Key('cleanup-keep-3')));
    await tester.pumpAndSettle();
    expect(api.cleanupCalls.last, (true, 3, true));
    expect(find.byKey(const Key('read-cleanup-empty')), findsOneWidget);
    final disabledBtn = tester.widget<FilledButton>(
      find.byKey(const Key('read-cleanup-confirm')),
    );
    expect(disabledBtn.onPressed, isNull);

    // 切换为「保留 1 话」并关闭「保护带有书签的已读章节」 -> ch-3 保留，ch-1 与 ch-2 待清理（2 话）
    await tester.tap(find.byKey(const Key('cleanup-keep-1')));
    await tester.pumpAndSettle();
    expect(api.cleanupCalls.last, (true, 1, true));
    expect(find.text('1 本 · 1 话'), findsOneWidget);

    await tester.tap(find.byKey(const Key('cleanup-protect-bookmarks')));
    await tester.pumpAndSettle();
    expect(api.cleanupCalls.last, (true, 1, false));
    expect(find.text('1 本 · 2 话'), findsOneWidget);

    // 重新开启书签保护（仅清理 ch-1 共 1 话，保留书签 ch-2、最近已读 ch-3 与未读 ch-4）
    await tester.tap(find.byKey(const Key('cleanup-protect-bookmarks')));
    await tester.pumpAndSettle();
    expect(api.cleanupCalls.last, (true, 1, true));
    expect(find.text('1 本 · 1 话'), findsOneWidget);

    // 点击「确认清理」执行 dryRun: false
    await tester.tap(find.byKey(const Key('read-cleanup-confirm')));
    await tester.pumpAndSettle();

    expect(api.cleanupCalls.last, (false, 1, true));
    expect(cleanedCallbacks, 1);
    expect(find.byKey(const Key('read-cleanup-sheet')), findsNothing);
    expect(find.textContaining('释放空间 4.0 KB'), findsOneWidget);

    final afterBook = overview.offlineBooks.single;
    final remainingIds = afterBook.chapters.map((c) => c.id).toSet();
    expect(remainingIds, {'ch-2', 'ch-3', 'ch-4'});
  });

  testWidgets('我的页智能追更与下载自动化偏好卡片四个控件全部持久化生效', (tester) async {
    final api = FakeCoreApi();
    var settings = await api.getSettings();

    await tester.pumpWidget(
      StatefulBuilder(
        builder: (context, setHostState) => MaterialApp(
          theme: buildJoveTheme(brightness: Brightness.dark, amoled: true),
          home: Scaffold(
            body: ProfileTab(
              api: api,
              sources: const <SourceDescriptor>[],
              settings: settings,
              onSourcesUpdated: (_) {},
              onSettingsUpdated: (next) async {
                final saved = await api.patchSettings(
                  settings.revision,
                  settings.changesTo(next),
                );
                setHostState(() => settings = saved);
                return true;
              },
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final listFinder = find.byType(ListView);
    for (final (key, verify) in <(Key, bool Function(AppSettings))>[
      (
        const Key('profile-switch-wifi-only'),
        (AppSettings s) => s.downloadWifiOnly,
      ),
      (
        const Key('profile-switch-auto-download-following'),
        (AppSettings s) => s.autoDownloadFollowing,
      ),
      (
        const Key('profile-switch-smart-skip-unread'),
        (AppSettings s) => s.smartUpdateSkipUnread,
      ),
    ]) {
      final target = find.byKey(key);
      await tester.dragUntilVisible(target, listFinder, const Offset(0, -160));
      await tester.pumpAndSettle();
      await tester.tap(target);
      await tester.pumpAndSettle();
      expect(verify(await api.getSettings()), isTrue);
    }

    final cooldownSelector = find.byKey(
      const Key('profile-smart-cooldown-selector'),
    );
    await tester.dragUntilVisible(
      cooldownSelector,
      listFinder,
      const Offset(0, -160),
    );
    await tester.pumpAndSettle();

    for (final hours in const <int>[6, 12, 24, 0]) {
      final pill = find.byKey(Key('profile-cooldown-$hours'));
      await tester.ensureVisible(pill);
      await tester.pumpAndSettle();
      await tester.tap(pill);
      await tester.pumpAndSettle();
      expect((await api.getSettings()).smartUpdateCooldownHours, hours);
    }
  });

  testWidgets('280x640 @ 2.0x 窄屏双倍字号、640x280 横屏与 AMOLED 纯黑下零溢出且交互热区 >= 44dp', (
    tester,
  ) async {
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);

    final api = FakeCoreApi();
    await api.saveToShelf(
      const ShelfEntry(
        bookKey: 'ManhwaClub::solo-arc',
        sourceId: 'ManhwaClub',
        bookId: 'solo-arc',
        title: '超长书名用于验证极窄双倍字号下读后清理与下载自动化卡片零溢出表现',
        coverUrl: '',
        defaultMode: ReadingMode.webtoon,
      ),
    );
    final detail = await api.getDetail('ManhwaClub', 'solo-arc');
    await api.enqueueDownload(detail: detail, chapters: detail.chapters);
    api.chapterReadStates['ManhwaClub::solo-arc'] = <String, String>{
      'ch-1': 'read',
      'ch-2': 'unread',
    };

    final savedSettings = await api.patchSettings(0, {
      'downloadWifiOnly': true,
    });
    final writer = SettingsWriter(api, savedSettings, (_, _) {});
    addTearDown(writer.dispose);

    final overview = DownloadsOverview(
      tasks: [
        _sampleTask(
          id: 'ch-3',
          status: 'queued',
          completed: 3,
          total: 15,
          bookTitle: '超长队列漫画标题防溢出验证',
          chapterTitle: '第 108 话 · 夜航风雪',
        ),
      ],
      offlineBooks: (await api.getDownloadsOverview()).offlineBooks,
      storage: const StorageStats(
        offlineBytes: 12 * 1024 * 1024,
        cacheBytes: 512 * 1024,
        offlineBooks: 1,
      ),
      waitingForWifi: true,
      unmeteredWifi: false,
    );

    for (final (size, scale, theme) in <(Size, double, ThemeData)>[
      (const Size(280, 640), 2.0, buildJoveTheme(brightness: Brightness.light)),
      (
        const Size(640, 280),
        1.3,
        buildJoveTheme(brightness: Brightness.dark, amoled: true),
      ),
    ]) {
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = size;

      // 1. 验证 DownloadsTab + ReadCleanupSheet
      await tester.pumpWidget(
        MaterialApp(
          theme: theme,
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: TextScaler.linear(scale)),
            child: child!,
          ),
          home: Scaffold(
            body: DownloadsTab(
              api: api,
              overview: overview,
              settings: writer.value,
              writer: writer,
              onRefresh: () async {},
              onAction: (
                _, {
                taskId = '',
                bookKey = '',
                chapterId = '',
              }) async {},
              onClearCache: () async {},
              onOpenOfflineBook: (_) {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      expect(
        tester
            .getSize(find.byKey(const Key('downloads-open-read-cleanup')))
            .height,
        greaterThanOrEqualTo(44),
      );
      expect(
        tester
            .getSize(find.byKey(const Key('downloads-allow-cellular-once')))
            .height,
        greaterThanOrEqualTo(44),
      );

      final openCleanup = find.byKey(const Key('downloads-open-read-cleanup'));
      await tester.ensureVisible(openCleanup);
      await tester.pumpAndSettle();
      await tester.tap(openCleanup);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      for (final k in const <int>[0, 1, 3, 5]) {
        final chipSize = tester.getSize(find.byKey(Key('cleanup-keep-$k')));
        expect(chipSize.width, greaterThanOrEqualTo(44));
        expect(chipSize.height, greaterThanOrEqualTo(44));
      }
      expect(
        tester.getSize(find.byKey(const Key('read-cleanup-confirm'))).height,
        greaterThanOrEqualTo(44),
      );

      await tester.tap(find.byKey(const Key('read-cleanup-cancel')));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      // 2. 验证 ProfileTab 新增偏好区
      await tester.pumpWidget(
        MaterialApp(
          theme: theme,
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: TextScaler.linear(scale)),
            child: child!,
          ),
          home: Scaffold(
            body: ProfileTab(
              api: api,
              sources: await api.listSources(),
              settings: writer.value,
              onSourcesUpdated: (_) {},
              onSettingsUpdated: (_) async => true,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      await tester.dragUntilVisible(
        find.byKey(const Key('profile-smart-cooldown-selector')),
        find.byType(ListView),
        const Offset(0, -140),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      for (final h in const <int>[0, 6, 12, 24]) {
        final pillSize = tester.getSize(find.byKey(Key('profile-cooldown-$h')));
        expect(pillSize.width, greaterThanOrEqualTo(44));
        expect(pillSize.height, greaterThanOrEqualTo(44));
      }
    }
  });

  test(
    '持久化 downloadWifiOnly: true 空队列冷启动严格 0 探测 0 请求，探测状态未变不发冗余 POST',
    () async {
      var probeCalls = 0;
      var isWifi = true;
      final api = _ControlledFeedApi(
        current: const DownloadSummary(
          epoch: 'e-cold',
          cursor: 0,
          offlineRevision: 0,
          active: 0,
          unmeteredWifi: true,
        ),
      );
      final persisted = await api.patchSettings(0, {'downloadWifiOnly': true});

      final feed = DownloadFeed(
        api,
        api.current,
        () {},
        () {},
        settingsProvider: () => persisted,
        wifiProbe: () async {
          probeCalls++;
          return isWifi;
        },
        notificationSink: ({
          required id,
          required title,
          required body,
          required progress,
          required max,
          required ongoing,
          required cancel,
        }) async {},
      );
      addTearDown(feed.dispose);

      // 即使持久化了 downloadWifiOnly: true，active == 0 冷启动也不发任何探测或 network-state 请求。
      feed.start();
      await Future<void>.delayed(Duration.zero);
      expect(probeCalls, 0);
      expect(api.networkStateCalls, isEmpty);

      // 显式触发 syncNetworkPolicy 但当前已在 Wi-Fi（与核心已知 unmeteredWifi: true 一致）：不发冗余 POST。
      await feed.syncNetworkPolicy();
      expect(probeCalls, 1);
      expect(api.networkStateCalls, isEmpty);

      // 网络切换为蜂窝网（isWifi == false != _knownUnmeteredWifi）时才发送 1 次 POST。
      isWifi = false;
      await feed.syncNetworkPolicy();
      expect(probeCalls, 2);
      expect(api.networkStateCalls, [(false, null)]);
    },
  );

  test('活跃下载被暂停且存在历史已完成任务时，发送 cancel: true 撤下通知而非误报已完成', () async {
    final notifications = <_NotificationRecord>[];
    final api = _ControlledFeedApi(
      current: DownloadSummary(
        epoch: 'e-pause',
        cursor: 1,
        offlineRevision: 1,
        active: 1,
        tasks: [
          _sampleTask(id: 'ch-old', status: 'completed', completed: 10),
          _sampleTask(id: 'ch-active', status: 'downloading', completed: 4),
        ],
      ),
    );

    final feed = DownloadFeed(
      api,
      api.current,
      () {},
      () {},
      wifiProbe: () async => true,
      notificationSink:
          ({
            required id,
            required title,
            required body,
            required progress,
            required max,
            required ongoing,
            required cancel,
          }) async {
            notifications.add(
              _NotificationRecord(
                id: id,
                title: title,
                body: body,
                progress: progress,
                max: max,
                ongoing: ongoing,
                cancel: cancel,
              ),
            );
          },
    );
    addTearDown(feed.dispose);

    feed.start();
    await Future<void>.delayed(Duration.zero);
    expect(notifications, hasLength(1));
    expect(notifications.last.ongoing, isTrue);
    expect(notifications.last.cancel, isFalse);

    // 用户暂停活跃下载：队列中同时存在 paused 与历史 completed 任务，active 变为 0。
    api.waits.last.complete(
      DownloadSummary(
        epoch: 'e-pause',
        cursor: 2,
        offlineRevision: 1,
        active: 0,
        tasks: [
          _sampleTask(id: 'ch-old', status: 'completed', completed: 10),
          _sampleTask(id: 'ch-active', status: 'paused', completed: 4),
        ],
      ),
    );
    await Future<void>.delayed(Duration.zero);

    expect(notifications, hasLength(2));
    expect(notifications.last.cancel, isTrue);
    expect(notifications.last.ongoing, isFalse);
    expect(notifications.last.title, isNot(contains('已完成')));
  });

  test('FakeCoreApi.getDownloadsOverview 网络字段对齐且 _readDetails 在 before == _summary 时直接信任最新结果', () async {
    final api = _ControlledFeedApi(
      current: DownloadSummary(
        epoch: 'e-ov',
        cursor: 1,
        offlineRevision: 0,
        active: 1,
        tasks: [_sampleTask(id: 'ch-1', status: 'queued')],
        waitingForWifi: true,
        unmeteredWifi: false,
        allowCellularOnce: false,
      ),
    );
    await api.patchSettings(0, {'downloadWifiOnly': true});
    api.setTasksForTest([_sampleTask(id: 'ch-1', status: 'queued')]);
    api.unmeteredWifiState = false;

    final waitingOverview = await api.getDownloadsOverview();
    expect(waitingOverview.waitingForWifi, isTrue);
    expect(waitingOverview.unmeteredWifi, isFalse);
    expect(waitingOverview.allowCellularOnce, isFalse);

    final feed = DownloadFeed(
      api,
      api.current,
      () {},
      () {},
      settingsProvider: () => const AppSettings(downloadWifiOnly: true),
      wifiProbe: () async => true,
      notificationSink: ({
        required id,
        required title,
        required body,
        required progress,
        required max,
        required ongoing,
        required cancel,
      }) async {},
    );
    addTearDown(feed.dispose);

    // 核心已恢复 Wi-Fi（getDownloadsOverview 返回 waitingForWifi: false），而 feed._summary 尚未推进（before == _summary）：
    // _readDetails 必须直接信任 result，不得反向用旧 _summary 的 waitingForWifi: true 覆盖。
    api.unmeteredWifiState = true;
    await feed.refresh();
    expect(feed.overview, isNotNull);
    expect(feed.overview!.waitingForWifi, isFalse);
    expect(feed.overview!.unmeteredWifi, isTrue);
  });
}
