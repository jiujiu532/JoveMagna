import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:jovecomic_app/core/core_api.dart';
import 'package:jovecomic_app/core/models.dart';
import 'package:jovecomic_app/core/theme.dart';
import 'package:jovecomic_app/ui/shell_page.dart';
import 'package:material_ui/material_ui.dart';

import 'fake_core_api.dart';

class _BackupFakeApi extends FakeCoreApi implements ReliabilityApi {
  _BackupFakeApi() {
    fakeReliability = this;
  }

  int exportCalls = 0;
  int previewCalls = 0;
  final List<
    ({String previewId, String digest, String mode, bool includeSettings})
  >
  applyCalls =
      <
        ({String previewId, String digest, String mode, bool includeSettings})
      >[];

  Uint8List exportedPayload = Uint8List.fromList(
    utf8.encode('{"format":"jovecomic.backup","schemaVersion":1}'),
  );

  BackupPreview nextPreview = const BackupPreview(
    previewId: 'prev-001',
    digest: 'sha256-abc123',
    schemaVersion: 1,
    exportedAtMs: 1765872000000,
    coreVersion: '1.4',
    shelfTotal: 12,
    shelfNew: 5,
    shelfConflicts: 2,
    anchorsTotal: 9,
    anchorsNewer: 4,
    anchorsConflicts: 1,
    marksBooks: 7,
    bookmarksTotal: 16,
    historyCount: 28,
    searchHistoryCount: 6,
    hasSettings: true,
    unknownSources: ['LegacyMangaX', 'OldSourceY'],
    warnings: ['备份中 2 个章节在本机无离线文件，将按在线未下载处理'],
  );

  void Function(String mode, bool includeSettings)? onAppliedMutation;

  @override
  Future<BootstrapData?> bootstrap() async {
    final base = await super.bootstrap();
    return BootstrapData(
      capabilities: {...base!.capabilities, 'reliabilityV1'},
      sources: base.sources,
      settings: base.settings,
      shelfPreview: base.shelfPreview,
      recent: base.recent,
      downloads: base.downloads,
    );
  }

  @override
  Future<List<HistoryEntry>> clearHistory({
    String eventId = '',
    String bookKey = '',
    bool all = false,
  }) async => listHistory();

  @override
  Future<List<SearchHistoryItem>> listSearchHistory() async =>
      List<SearchHistoryItem>.of(searchHistory);

  @override
  Future<List<SearchHistoryItem>> recordSearchHistory({
    required String query,
    String kind = 'search',
    String sourceId = '',
  }) async => List<SearchHistoryItem>.of(searchHistory);

  @override
  Future<List<SearchHistoryItem>> deleteSearchHistory({
    String query = '',
    String kind = '',
    String? sourceId,
    bool all = false,
  }) async => List<SearchHistoryItem>.of(searchHistory);

  @override
  Future<Uint8List> exportBackupBytes() async {
    exportCalls++;
    return exportedPayload;
  }

  @override
  Future<BackupPreview> previewBackup(Uint8List bytes) async {
    previewCalls++;
    return nextPreview;
  }

  @override
  Future<BackupApplyResult> applyBackup({
    required String previewId,
    required String digest,
    String mode = 'merge',
    bool includeSettings = true,
  }) async {
    applyCalls.add((
      previewId: previewId,
      digest: digest,
      mode: mode,
      includeSettings: includeSettings,
    ));
    onAppliedMutation?.call(mode, includeSettings);
    return BackupApplyResult(
      appliedShelf: nextPreview.shelfTotal,
      appliedAnchors: nextPreview.anchorsTotal,
      appliedMarkBooks: nextPreview.marksBooks,
      appliedHistory: nextPreview.historyCount,
      appliedSettings: includeSettings,
    );
  }
}

class _TestShellHost extends StatefulWidget {
  const _TestShellHost({
    required this.api,
    required this.exportFile,
    required this.importFile,
    this.textScale = 1.0,
  });

  final CoreApi api;
  final Future<bool> Function({
    required String fileName,
    required Uint8List bytes,
  })
  exportFile;
  final Future<Uint8List?> Function() importFile;
  final double textScale;

  @override
  State<_TestShellHost> createState() => _TestShellHostState();
}

class _TestShellHostState extends State<_TestShellHost> {
  ThemeMode themeMode = ThemeMode.light;
  bool amoled = false;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      theme: buildJoveTheme(brightness: Brightness.light),
      darkTheme: buildJoveTheme(brightness: Brightness.dark, amoled: amoled),
      themeMode: themeMode,
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context)
            .copyWith(textScaler: TextScaler.linear(widget.textScale)),
        child: child!,
      ),
      home: ShellPage(
        api: widget.api,
        themeMode: themeMode,
        onThemeModeChanged: (next) => setState(() => themeMode = next),
        onAmoledChanged: (next) => setState(() => amoled = next),
        exportBackupFile: widget.exportFile,
        importBackupFile: widget.importFile,
      ),
    );
  }
}

void main() {
  testWidgets('注入式导出备份、取消导出不报错、取消文件选择导入时严格零核心请求', (tester) async {
    final api = _BackupFakeApi();
    final exportedFiles = <(String, Uint8List)>[];
    var allowExportSave = true;
    Uint8List? nextImportBytes;

    await tester.pumpWidget(
      _TestShellHost(
        api: api,
        exportFile: ({required fileName, required bytes}) async {
          if (allowExportSave) exportedFiles.add((fileName, bytes));
          return allowExportSave;
        },
        importFile: () async => nextImportBytes,
      ),
    );
    final ctx = tester.element(find.byType(_TestShellHost));
    await tester.runAsync(
      () => precacheImage(MemoryImage(kValidPngBytes), ctx),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('nav-tab-profile')));
    await tester.pumpAndSettle();

    // 1. 正常导出备份
    await tester.tap(find.byKey(const Key('profile-backup-export')));
    await tester.pumpAndSettle();
    expect(api.exportCalls, 1);
    expect(exportedFiles, hasLength(1));
    expect(
      RegExp(r'^jovecomic-backup-\d{8}\.json$')
          .hasMatch(exportedFiles.single.$1),
      isTrue,
    );
    expect(exportedFiles.single.$2, api.exportedPayload);
    expect(find.text('备份已导出'), findsAtLeastNWidgets(1));

    // 2. 用户在系统文件选择器取消保存：不报错
    allowExportSave = false;
    await tester.tap(find.byKey(const Key('profile-backup-export')));
    await tester.pumpAndSettle();
    expect(api.exportCalls, 2);
    expect(find.textContaining('失败'), findsNothing);

    // 3. 用户取消导入文件选择（返回 null）：0 次 previewBackup / applyBackup 请求
    nextImportBytes = null;
    await tester.tap(find.byKey(const Key('profile-backup-import')));
    await tester.pumpAndSettle();
    expect(api.previewCalls, 0);
    expect(api.applyCalls, isEmpty);
    expect(find.byKey(const Key('backup-preview-sheet')), findsNothing);
    expect(find.textContaining('无法读取'), findsNothing);
  });

  testWidgets('预览摘要含未知来源告警，切换 includeSettings 与 prefer_backup 提交并触发主壳全量刷新', (
    tester,
  ) async {
    final api = _BackupFakeApi();
    final sampleBackupBytes = Uint8List.fromList(
      utf8.encode('{"format":"jovecomic.backup","schemaVersion":1}'),
    );

    api.onAppliedMutation = (mode, includeSettings) {
      if (includeSettings) {
        unawaited(api.saveSettings(const AppSettings(themeMode: 'dark')));
      }
      unawaited(
        api.saveToShelf(
          const ShelfEntry(
            bookKey: 'JM::422866',
            sourceId: 'JM',
            bookId: '422866',
            title: '恢复入架的海港画集',
            coverUrl: '',
            defaultMode: ReadingMode.paged,
          ),
        ),
      );
      api.clearHistoryForTest(eventId: 'restored-evt-1');
      api.addHistoryForTest(
        HistoryEntry(
          eventId: 'restored-evt-1',
          readAtMs: DateTime.now().millisecondsSinceEpoch,
          bookKey: 'JM::422866',
          sourceId: 'JM',
          bookId: '422866',
          title: '恢复入架的海港画集',
          coverUrl: '',
          defaultMode: ReadingMode.paged,
          anchor: const ReadingAnchor(
            bookKey: 'JM::422866',
            sourceId: 'JM',
            bookId: '422866',
            chapterId: 'ch-1',
            chapterTitle: '第 1 话',
            imageId: 'img-0',
            imageIndex: 0,
            totalInChapter: 10,
            relativeOffset: 0,
            readingMode: ReadingMode.paged,
            direction: ReadingDirection.rtl,
            updatedAtMs: 1765872000000,
          ),
        ),
      );
      api.searchHistory
        ..clear()
        ..add(const SearchHistoryItem(query: '恢复的搜索词', kind: 'search'));
      api.setTasksForTest(const [
        DownloadTask(
          taskId: 'restored-task',
          bookKey: 'JM::422866',
          sourceId: 'JM',
          bookId: '422866',
          bookTitle: '恢复入架的海港画集',
          coverUrl: '',
          chapterId: 'ch-1',
          chapterTitle: '第 1 话',
          status: 'paused',
          completedPages: 8,
          totalPages: 20,
          bytesWritten: 102400,
          pendingResume: true,
        ),
      ]);
    };

    await tester.pumpWidget(
      _TestShellHost(
        api: api,
        exportFile: ({required fileName, required bytes}) async => true,
        importFile: () async => sampleBackupBytes,
      ),
    );
    final ctx = tester.element(find.byType(_TestShellHost));
    await tester.runAsync(
      () => precacheImage(MemoryImage(kValidPngBytes), ctx),
    );
    await tester.pumpAndSettle();

    // 先访问发现页使其保活，便于验证恢复后发现页搜索历史同步刷新
    await tester.tap(find.byKey(const Key('nav-tab-discover')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('nav-tab-profile')));
    await tester.pumpAndSettle();

    // 打开预览抽屉，核对统计与未知来源警告，先点击取消验证零写入
    await tester.tap(find.byKey(const Key('profile-backup-import')));
    await tester.pumpAndSettle();
    expect(api.previewCalls, 1);
    expect(find.byKey(const Key('backup-preview-sheet')), findsOneWidget);
    expect(find.textContaining('核心 v1.4'), findsOneWidget);
    expect(find.text('共 12 本'), findsOneWidget);
    expect(find.text('新增 5 · 冲突 2'), findsOneWidget);
    expect(find.text('共 9 项'), findsOneWidget);
    expect(find.text('书签共 16 个'), findsOneWidget);
    expect(find.text('阅读 28 条'), findsOneWidget);
    expect(find.byKey(const Key('backup-preview-warnings')), findsOneWidget);
    expect(find.textContaining('LegacyMangaX、OldSourceY'), findsOneWidget);

    await tester.tap(find.byKey(const Key('backup-cancel-apply')));
    await tester.pumpAndSettle();
    expect(api.applyCalls, isEmpty);
    expect(find.byKey(const Key('backup-preview-sheet')), findsNothing);

    // 再次打开抽屉：切换 includeSettings（关闭 -> 再开启）与 prefer_backup（开启）后确认恢复
    await tester.tap(find.byKey(const Key('profile-backup-import')));
    await tester.pumpAndSettle();

    final settingsSwitch = find.byKey(const Key('backup-toggle-settings'));
    final preferSwitch = find.byKey(const Key('backup-toggle-prefer-backup'));
    expect(tester.widget<SwitchListTile>(settingsSwitch).value, isTrue);
    expect(tester.widget<SwitchListTile>(preferSwitch).value, isFalse);

    // 切换关闭 includeSettings，开启 prefer_backup
    await tester.ensureVisible(settingsSwitch);
    await tester.tap(settingsSwitch);
    await tester.pumpAndSettle();
    await tester.ensureVisible(preferSwitch);
    await tester.tap(preferSwitch);
    await tester.pumpAndSettle();
    expect(tester.widget<SwitchListTile>(settingsSwitch).value, isFalse);
    expect(tester.widget<SwitchListTile>(preferSwitch).value, isTrue);

    final confirmBtn = find.byKey(const Key('backup-confirm-apply'));
    await tester.ensureVisible(confirmBtn);
    await tester.tap(confirmBtn);
    await tester.pumpAndSettle();

    expect(api.applyCalls.single, (
      previewId: 'prev-001',
      digest: 'sha256-abc123',
      mode: 'prefer_backup',
      includeSettings: false,
    ));
    expect(find.textContaining('已恢复备份：书架 12 本'), findsAtLeastNWidgets(1));

    // 第二轮验证 includeSettings=true 同步刷新主题设置，并核对书架/历史/发现/下载主壳全量刷新
    await tester.tap(find.byKey(const Key('profile-backup-import')));
    await tester.pumpAndSettle();
    final confirmBtn2 = find.byKey(const Key('backup-confirm-apply'));
    await tester.ensureVisible(confirmBtn2);
    await tester.tap(confirmBtn2);
    await tester.pumpAndSettle();

    expect(api.applyCalls.last.mode, 'merge');
    expect(api.applyCalls.last.includeSettings, isTrue);
    final hostState = tester.state<_TestShellHostState>(
      find.byType(_TestShellHost),
    );
    expect(hostState.themeMode, ThemeMode.dark);

    // 切回书架验证恢复的藏书与阅读历史已刷新
    await tester.tap(find.byKey(const Key('nav-tab-shelf')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('shelf-card-JM::422866')), findsOneWidget);
    await tester.tap(find.byKey(const Key('shelf-filter-history')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('history-row-restored-evt-1')), findsOneWidget);
    expect(find.text('恢复入架的海港画集'), findsOneWidget);

    // 切到发现页验证保活面板已重读恢复后的搜索历史
    await tester.tap(find.byKey(const Key('nav-tab-discover')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('search-history-chip-恢复的搜索词')), findsOneWidget);

    // 切到下载页验证恢复后的下载队列状态已刷新
    await tester.tap(find.byKey(const Key('nav-tab-downloads')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const Key('downloads-pending-resume-banner')),
      findsOneWidget,
    );
  });

  testWidgets('320x640 @ 1.6x 大字与 800x390 横屏下备份设置卡及预览抽屉零溢出（含无偏好禁用态）', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(320, 640);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);

    final api = _BackupFakeApi()
      ..nextPreview = const BackupPreview(
        previewId: 'prev-no-settings',
        digest: 'sha256-def456',
        schemaVersion: 1,
        exportedAtMs: 1765872000000,
        coreVersion: '1.4',
        shelfTotal: 128,
        shelfNew: 64,
        shelfConflicts: 12,
        anchorsTotal: 96,
        anchorsNewer: 30,
        anchorsConflicts: 8,
        marksBooks: 80,
        bookmarksTotal: 240,
        historyCount: 500,
        searchHistoryCount: 20,
        hasSettings: false,
        unknownSources: ['VeryLongUnknownSourceAlpha', 'UnknownSourceBeta'],
        warnings: [
          '第一条长风险提示：用于验证 320x640 窄屏 1.6 倍大字号下多行琥珀色提示框不产生溢出',
          '第二条提示：离线标记已按本机真实目录重新核验',
        ],
      );

    await tester.pumpWidget(
      _TestShellHost(
        api: api,
        textScale: 1.6,
        exportFile: ({required fileName, required bytes}) async => true,
        importFile: () async => Uint8List.fromList(utf8.encode('{}')),
      ),
    );
    final ctx = tester.element(find.byType(_TestShellHost));
    await tester.runAsync(
      () => precacheImage(MemoryImage(kValidPngBytes), ctx),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);

    await tester.tap(find.byKey(const Key('nav-tab-profile')));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);

    final importBtn = find.byKey(const Key('profile-backup-import'));
    await tester.ensureVisible(importBtn);
    await tester.pumpAndSettle();
    await tester.tap(importBtn);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);

    // 验证 !preview.hasSettings 时同步偏好开关禁用
    final settingsTile = tester.widget<SwitchListTile>(
      find.byKey(const Key('backup-toggle-settings')),
    );
    expect(settingsTile.value, isFalse);
    expect(settingsTile.onChanged, isNull);

    // 滚动抽屉内部并切换至 800x390 横屏验证 0 像素溢出
    await tester.drag(
      find.byKey(const Key('backup-preview-sheet')),
      const Offset(0, -220),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);

    tester.view.physicalSize = const Size(800, 390);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });
}
