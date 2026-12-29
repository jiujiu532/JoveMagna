import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jovecomic_app/core/core_api.dart';
import 'package:jovecomic_app/core/privacy_controller.dart';
import 'package:jovecomic_app/core/theme.dart';
import 'package:jovecomic_app/ui/privacy_page.dart';
import 'package:material_ui/material_ui.dart';

import 'fake_core_api.dart';

class _Api extends Fake implements ReliabilityApi {
  int applies = 0;

  @override
  Future<Uint8List> exportBackupBytes() async => Uint8List.fromList([1, 2]);

  @override
  Future<BackupPreview> previewBackup(Uint8List bytes) async =>
      const BackupPreview(
        previewId: 'checked',
        digest: 'digest',
        shelfTotal: 3,
        shelfNew: 1,
      );

  @override
  Future<BackupApplyResult> applyBackup({
    required String previewId,
    required String digest,
    String mode = 'merge',
    bool includeSettings = true,
  }) async {
    expect(previewId, 'checked');
    expect(digest, 'digest');
    expect(mode, 'merge');
    applies++;
    return const BackupApplyResult(appliedShelf: 1);
  }
}

void main() {
  const channel = MethodChannel('app.jovecomic.app/storage');

  testWidgets('冷启动和切回前台锁住整个导航栈，认证取消可重试，认证自己的失焦不重入', (tester) async {
    final messenger = tester.binding.defaultBinaryMessenger;
    var calls = 0;
    var verified = true;
    Completer<bool>? waiting;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'authenticateDevice') {
        calls++;
        return waiting?.future ?? Future.value(verified);
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final controller = PrivacyController(FakeCoreApi());
    addTearDown(controller.dispose);
    await controller.initialize();
    await controller.setDeviceLock(true);
    expect(calls, 1);
    controller.setForeground(false);
    verified = false;
    await tester.pumpWidget(
      MaterialApp(
        builder: (_, child) =>
            PrivacyGate(controller: controller, child: child!),
        home: const Scaffold(body: Text('受保护的内容')),
      ),
    );
    await tester.pumpAndSettle();
    expect(calls, 2);
    expect(find.text('受保护的内容'), findsNothing);
    expect(find.byKey(const Key('privacy-cover')), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('privacy-cover')), findsOneWidget);
    waiting = Completer<bool>();
    await tester.tap(find.byKey(const Key('privacy-unlock')));
    await tester.pump();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    waiting.complete(true);
    await tester.pump();
    expect(find.text('受保护的内容'), findsNothing);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(calls, 3);
    expect(find.text('受保护的内容'), findsOneWidget);
    waiting = null;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump();
    expect(find.text('受保护的内容'), findsNothing);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(calls, 4);
    expect(find.text('受保护的内容'), findsNothing);
    expect(find.byKey(const Key('privacy-unlock')), findsOneWidget);
    waiting = Completer<bool>();
    await tester.tap(find.byKey(const Key('privacy-unlock')));
    await tester.pump();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    waiting.complete(false);
    await tester.pump();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(calls, 5);
    expect(controller.locked, isTrue);
    expect(find.byKey(const Key('privacy-unlock')), findsOneWidget);
  });

  testWidgets('无锁防窥仅在离开时遮挡，回前台直接恢复', (tester) async {
    final messenger = tester.binding.defaultBinaryMessenger;
    final methods = <String>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      methods.add(call.method);
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final controller = PrivacyController(FakeCoreApi());
    addTearDown(controller.dispose);
    await controller.initialize();
    await controller.setPrivacyScreen(true);
    await tester.pumpWidget(
      MaterialApp(
        builder: (_, child) =>
            PrivacyGate(controller: controller, child: child!),
        home: const Scaffold(body: Text('私有内容')),
      ),
    );
    expect(find.text('私有内容'), findsOneWidget);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump();
    expect(find.text('私有内容'), findsNothing);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(find.text('私有内容'), findsOneWidget);
    expect(methods, ['setPrivacyScreen']);
  });

  for (final mode in ['system', 'light', 'dark', 'amoled']) {
    testWidgets('隐私和阅读统计在 $mode 窄屏大字、横屏、减弱动效下可读', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(320, 680);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      final now = DateTime(2026, 12, 17, 0, 1);
      final controller = PrivacyController(
        FakeCoreApi()..fakeReliability = _Api(),
        now: () => now,
      );
      addTearDown(controller.dispose);
      await controller.initialize();
      controller.recordReading(
        'key',
        '一部标题很长的作品，横屏与大字号仍应允许完整阅读',
        now.subtract(const Duration(minutes: 3)),
        now,
      );
      await controller.flushReading();
      await tester.pumpWidget(
        MaterialApp(
          theme: buildJoveTheme(brightness: Brightness.light),
          darkTheme: buildJoveTheme(
            brightness: Brightness.dark,
            amoled: mode == 'amoled',
          ),
          themeMode: mode == 'system'
              ? ThemeMode.system
              : mode == 'light'
              ? ThemeMode.light
              : ThemeMode.dark,
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(
              textScaler: TextScaler.linear(1.8),
              disableAnimations: true,
            ),
            child: child!,
          ),
          home: PrivacyPage(controller: controller, onRestored: () async {}),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      await tester.tap(find.byKey(const Key('privacy-incognito')));
      await tester.pumpAndSettle();
      expect(controller.incognito, isTrue);
      await tester.scrollUntilVisible(
        find.byKey(const Key('privacy-reading')),
        180,
      );
      await tester.tap(find.byKey(const Key('privacy-reading')));
      await tester.pumpAndSettle();
      expect(find.text('累计阅读 3 分钟'), findsOneWidget);
      expect(find.text('连续阅读 2 天 · 共 1 本'), findsOneWidget);
      expect(find.text('最近七天'), findsOneWidget);
      await tester.scrollUntilVisible(find.textContaining('一部标题很长'), 180);
      expect(find.text('作品时长排行'), findsOneWidget);
      tester.view.physicalSize = const Size(680, 320);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.byKey(const Key('privacy-create')),
        180,
      );
      expect(find.text('立即备份'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('恢复前必须确认，取消不应用，确认后只刷新一次书库', (tester) async {
    final api = _Api();
    final dir = Directory.systemTemp.createTempSync('jove-privacy-page-test-');
    final controller = PrivacyController(
      FakeCoreApi()..fakeReliability = api,
      directory: dir,
    );
    addTearDown(() {
      controller.dispose();
      dir.deleteSync(recursive: true);
    });
    await tester.runAsync(() async {
      await controller.initialize();
      expect(await controller.backups.create(), isTrue);
    });
    var restored = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: PrivacyPage(
          controller: controller,
          onRestored: () async {
            restored++;
          },
        ),
      ),
    );
    Future<void> preview() async {
      await tester.scrollUntilVisible(find.text('预览恢复'), 160);
      final button = tester.widget<TextButton>(
        find.widgetWithText(TextButton, '预览恢复'),
      );
      await tester.runAsync(() async {
        button.onPressed!();
        for (var i = 0; i < 100 && controller.backups.busy; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
      });
      await tester.pumpAndSettle();
      expect(find.text('确认恢复'), findsOneWidget);
      expect(api.applies, 0);
    }

    Future<void> dismiss(String action) async {
      await tester.tap(find.text(action));
      await tester.pumpAndSettle();
      // 打开预览在真实文件 I/O 的异步区，弹层退出后也要让该区收尾。
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pumpAndSettle();
    }

    await preview();
    await dismiss('取消');
    expect(api.applies, 0);
    expect(restored, 0);
    await preview();
    await dismiss('确认恢复');
    expect(api.applies, 1);
    expect(restored, 1);
    expect(find.text('快照已恢复'), findsOneWidget);
  });
}
