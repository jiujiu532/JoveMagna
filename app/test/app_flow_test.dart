import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:jovecomic_app/core/models.dart';
import 'package:jovecomic_app/main.dart';
import 'package:material_ui/material_ui.dart';

import 'fake_core_api.dart';

Future<void> _openApp(WidgetTester tester, FakeCoreApi api) async {
  await tester.pumpWidget(
    JoveComicApp(injectedApi: api, initialThemeMode: ThemeMode.light),
  );
  // 首帧由引擎异步解码，测试的虚拟时钟不能推进原生图片解码。
  final context = tester.element(find.byType(JoveComicApp));
  await tester.runAsync(
    () => precacheImage(MemoryImage(kValidPngBytes), context),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('正式端核心全链路：发现多源状态 -> 详情收藏与离线下载 -> 双模式阅读器与进度保存 -> 书架与下载页回显', (
    WidgetTester tester,
  ) async {
    final api = FakeCoreApi();
    await _openApp(tester, api);

    // 1. 初始在书架页，顶部显示 JoveComic 与悬浮玻璃四栏底栏。
    expect(find.text('JoveComic'), findsOneWidget);
    expect(find.byKey(const ValueKey('app-glass-dock')), findsOneWidget);

    // 2. 切换至「发现」Tab 并执行搜索，验证逐源状态条（成功源 + 失败源隔离）。
    await tester.tap(find.byKey(const Key('nav-tab-discover')));
    await tester.pumpAndSettle();

    await tester.enterText(
      find.byKey(const Key('discover-search-input')),
      '夜行',
    );
    await tester.tap(find.byKey(const Key('discover-search-submit')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('search-status-ManhwaClub')), findsOneWidget);
    expect(find.byKey(const Key('search-status-MangaRead')), findsOneWidget);
    expect(find.text('MangaRead: 失败'), findsOneWidget);

    // 3. 点击进入详情页，加入书架并批量选中第 1 话加入离线下载。
    await tester.tap(
      find.byKey(const Key('discover-card-ManhwaClub::solo-arc')),
    );
    await tester.pumpAndSettle();

    expect(find.text('夜行漫游录'), findsAtLeastNWidgets(1));

    await tester.tap(find.byKey(const Key('detail-shelf-button')));
    await tester.pumpAndSettle();
    expect(find.text('已在书架'), findsOneWidget);

    await tester.tap(find.byKey(const Key('detail-download-mode-button')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('detail-chapter-ch-1')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('detail-enqueue-download')));
    await tester.pumpAndSettle();

    // 4. 点击开始阅读进入双模式阅读器（条漫 -> 切页漫 -> 切右起/左起 -> 打开目录切第 2 话）。
    await tester.tap(find.byKey(const Key('detail-read-button')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('reader-webtoon-canvas')), findsOneWidget);
    expect(find.text('离线'), findsOneWidget);

    // 切换至页漫模式。
    await tester.tap(find.byKey(const Key('reader-mode-button')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('reader-paged-canvas-rtl')), findsOneWidget);

    // 切换阅读方向（右起 -> 左起）。
    await tester.tap(find.byKey(const Key('reader-direction-button')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('reader-paged-canvas-ltr')), findsOneWidget);

    // 打开悬浮目录并跳转到第 2 话。
    await tester.tap(find.byKey(const Key('reader-toc-button')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('reader-toc-drawer')), findsOneWidget);

    await tester.tap(find.byKey(const Key('toc-chapter-ch-2')));
    await tester.pumpAndSettle();
    expect(find.text('第 2 话 · 夜航'), findsOneWidget);

    // 返回详情页 -> 返回主壳，验证进度持久化已落盘且书架/下载页正确展示。
    await tester.tap(find.byKey(const Key('reader-back-button')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('detail-back-button')));
    await tester.pumpAndSettle();

    expect(api.savedAnchorsLog, isNotEmpty);
    expect(api.savedAnchorsLog.last.chapterId, 'ch-2');
    expect(api.savedAnchorsLog.last.readingMode, ReadingMode.paged);
    expect(api.savedAnchorsLog.last.direction, ReadingDirection.ltr);

    // 切回书架验证藏书和离线标识。
    await tester.tap(find.byKey(const Key('nav-tab-shelf')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const Key('shelf-card-ManhwaClub::solo-arc')),
      findsOneWidget,
    );
    expect(find.text('离线 1 话'), findsOneWidget);

    // 切到「下载」Tab 验证已完成任务与可断网读条目。
    await tester.tap(find.byKey(const Key('nav-tab-downloads')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const Key('offline-book-ManhwaClub::solo-arc')),
      findsOneWidget,
    );

    // 切到「我的」Tab 验证来源开关与测速。
    await tester.tap(find.byKey(const Key('nav-tab-profile')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('source-probe-JM')));
    await tester.pumpAndSettle();
    expect(find.textContaining('连通正常 · 42 ms'), findsOneWidget);

    // 切换主题为深炭并验证已持久化至 settings。
    await tester.tap(find.byKey(const Key('profile-theme-dark')));
    await tester.pumpAndSettle();
    expect((await api.getSettings()).themeMode, 'dark');
  });

  testWidgets('阅读器单图失败单张重试与深浅主题切换无崩坏', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(412, 915);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    final api = FakeCoreApi()..failNextImageOnce = true;
    await _openApp(tester, api);

    await tester.tap(find.byKey(const Key('nav-tab-discover')));
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const Key('discover-card-ManhwaClub::solo-arc')),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('detail-read-button')));
    await tester.pumpAndSettle();

    // 首张图故意失败一次，验证出现“重试此图”按钮并可单图恢复。
    final retryBtn = find.byKey(const Key('reader-image-retry-0'));
    expect(retryBtn, findsOneWidget);
    await tester.tap(retryBtn);
    await tester.pumpAndSettle();
    expect(retryBtn, findsNothing);

    // 阅读器内打开 Mihon 3-Tab 阅读设置面板，切换滤镜并持久化设置。
    await tester.tap(find.byKey(const Key('reader-settings-button')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('reader-settings-sheet')), findsOneWidget);

    await tester.tap(find.byKey(const Key('reader-settings-tab-2')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('护眼暖黄'));
    await tester.pumpAndSettle();
    expect((await api.getSettings()).colorFilter, 'warm');

    // 关闭设置面板并切换主题。
    await tester.tap(find.byKey(const Key('reader-settings-scrim')));
    await tester.pumpAndSettle();

    // 阅读器内一键切换浅纸/深炭主题。
    await tester.tap(find.byKey(const Key('reader-theme-button')));
    await tester.pumpAndSettle();
    expect((await api.getSettings()).themeMode, 'dark');
  });

  test('Android 宿主隔离与安全配置审计（包名、仅 127.0.0.1 明文、零外部存储权限）', () {
    final gradle = File('android/app/build.gradle.kts').readAsStringSync();
    expect(gradle, contains('applicationId = "app.jovecomic.app"'));
    expect(gradle, isNot(contains('app.jovecomic.reader')));

    final manifest = File('android/app/src/main/AndroidManifest.xml')
        .readAsStringSync();
    expect(manifest, contains('android:usesCleartextTraffic="false"'));
    expect(
      manifest,
      contains('android:networkSecurityConfig="@xml/network_security_config"'),
    );
    expect(manifest, isNot(contains('READ_EXTERNAL_STORAGE')));
    expect(manifest, isNot(contains('WRITE_EXTERNAL_STORAGE')));
    expect(manifest, isNot(contains('MANAGE_EXTERNAL_STORAGE')));

    final netSec = File(
      'android/app/src/main/res/xml/network_security_config.xml',
    ).readAsStringSync();
    expect(netSec, contains('cleartextTrafficPermitted="false"'));
    expect(netSec, contains('127.0.0.1'));
  });
}
