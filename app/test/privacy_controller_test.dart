import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jovecomic_app/core/core_api.dart';
import 'package:jovecomic_app/core/privacy_controller.dart';

import 'fake_core_api.dart';

class _BackupApi extends Fake implements ReliabilityApi {
  int exports = 0;
  int previews = 0;
  bool reject = false;
  Completer<void>? blocked;

  @override
  Future<Uint8List> exportBackupBytes() async {
    exports++;
    await blocked?.future;
    return utf8.encode('{"format":"jovecomic.backup","snapshot":$exports}');
  }

  @override
  Future<BackupPreview> previewBackup(Uint8List bytes) async {
    previews++;
    if (reject) throw const FormatException();
    final n = jsonDecode(utf8.decode(bytes))['snapshot'];
    return BackupPreview(previewId: 'preview-$n', digest: 'digest-$n');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('app.jovecomic.app/storage');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late Directory dir;
  late DateTime now;
  late FakeCoreApi api;
  late _BackupApi reliability;
  late PrivacyController controller;
  late List<bool> screens;
  late List<String> exported;
  late bool verified;

  PrivacyController build() => PrivacyController(
    api,
    directory: dir,
    now: () => now,
    exportDocument: ({required fileName, required bytes}) async {
      exported.add(utf8.decode(bytes));
      return false;
    },
  );

  Future<void> reopen() async {
    controller.dispose();
    controller = build();
    await controller.initialize();
  }

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('jove-privacy-test-');
    now = DateTime(2026, 12, 17, 10);
    reliability = _BackupApi();
    api = FakeCoreApi()..fakeReliability = reliability;
    screens = [];
    exported = [];
    verified = true;
    messenger.setMockMethodCallHandler(channel, (call) async {
      switch (call.method) {
        case 'authenticateDevice':
          return verified;
        case 'setPrivacyScreen':
          screens.add(call.arguments['enabled'] as bool);
          return null;
        default:
          throw MissingPluginException();
      }
    });
    controller = build();
    await controller.initialize();
  });

  tearDown(() async {
    messenger.setMockMethodCallHandler(channel, null);
    await controller.flushReading();
    controller.dispose();
    await dir.delete(recursive: true);
  });

  test('只按实际阅读段统计，按本地午夜拆分、去重、重开保留，不从书架推断', () async {
    expect(PrivacyController.forApi(api), same(controller));
    expect(PrivacyController.forApi(FakeCoreApi()), isNull);
    controller.recordReading(
      's::1',
      '甲',
      DateTime(2026, 12, 15, 23, 59).toUtc(),
      DateTime(2026, 12, 16, 0, 2),
    );
    controller.recordReading(
      's::1',
      '甲',
      DateTime(2026, 12, 16),
      DateTime(2026, 12, 16, 0, 2),
    );
    controller.recordReading('', '无作品', DateTime(2026, 12, 17), now);
    controller.recordReading('s::2', '乙', now, now);
    controller.recordReading(
      's::2',
      '乙',
      now,
      now.subtract(const Duration(minutes: 1)),
    );
    expect(controller.statistics.streak(now), 2);
    controller.recordReading(
      's::2',
      '乙',
      now.subtract(const Duration(minutes: 4)),
      now,
    );
    await controller.flushReading();
    await reopen();
    final stats = controller.statistics;
    expect(stats.total, const Duration(minutes: 7));
    expect(stats.streak(now), 3);
    expect(stats.streak(DateTime(2026, 12, 19)), 0);
    expect(stats.week(now).map((e) => e.time.inMinutes), [0, 0, 0, 0, 1, 2, 4]);
    expect(stats.ranking.map((e) => e.title), ['乙', '甲']);
    expect(stats.ranking.last.time.inMinutes, 3);
  });

  test('后台、无痕和锁屏时间不累计，冷启无痕关闭', () async {
    controller.setForeground(false);
    final paused = now;
    now = now.add(const Duration(hours: 3));
    controller.recordReading(
      's::1',
      '甲',
      paused.subtract(const Duration(seconds: 5)),
      now,
    );
    expect(controller.statistics.total.inSeconds, 5);
    controller.setForeground(true);
    now = now.add(const Duration(seconds: 3));
    controller.recordReading('s::1', '甲', paused, now);
    expect(controller.statistics.total.inSeconds, 8);
    controller.setIncognito(true);
    now = now.add(const Duration(seconds: 50));
    controller.recordReading('s::2', '私密', paused, now);
    expect(controller.statistics.total.inSeconds, 8);
    await controller.flushReading();
    await reopen();
    expect(controller.incognito, isFalse);
    expect(controller.statistics.bookCount, 1);
    expect(
      await File('${dir.path}/reading.json').readAsString(),
      isNot(contains('私密')),
    );
    await controller.setDeviceLock(true);
    controller.setForeground(false);
    controller.setForeground(true);
    now = now.add(const Duration(seconds: 4));
    controller.recordReading(
      's::1',
      '甲',
      now.subtract(const Duration(seconds: 4)),
      now,
    );
    expect(controller.statistics.total.inSeconds, 8);
    await controller.unlock();
    now = now.add(const Duration(seconds: 1));
    controller.recordReading('s::1', '甲', paused, now);
    expect(controller.statistics.total.inSeconds, 9);
  });

  test('应用锁拒绝无凭据设备，开启和解除都需验证，冷启锁定并保持防窥', () async {
    verified = false;
    await controller.setDeviceLock(true);
    expect(controller.deviceLock, isFalse);
    expect(controller.error, isNotNull);
    expect(screens, isEmpty);
    verified = true;
    await controller.setDeviceLock(true);
    expect(screens, [true]);
    await reopen();
    expect(controller.obscured, isTrue);
    expect(screens, [true, true]);
    verified = false;
    await controller.unlock();
    expect(controller.locked, isTrue);
    verified = true;
    await controller.unlock();
    expect(controller.obscured, isFalse);
    verified = false;
    await controller.setDeviceLock(false);
    expect(controller.deviceLock, isTrue);
    verified = true;
    await controller.setDeviceLock(false);
    expect(screens.last, isFalse);
    await controller.setPrivacyScreen(true);
    await reopen();
    expect(controller.deviceLock, isFalse);
    expect(controller.privacyScreen, isTrue);
    controller.setForeground(false);
    expect(controller.obscured, isTrue);
    controller.setForeground(true);
    expect(controller.obscured, isFalse);
  });

  test('损坏的保护设置不默认放行，损坏的统计不被新记录覆盖', () async {
    final file = File('${dir.path}/protection.json');
    await file.writeAsString('{');
    await reopen();
    expect(controller.loadFailed, isTrue);
    expect(controller.obscured, isTrue);
    await file.writeAsString(
      '{"version":1,"deviceLock":false,"privacyScreen":false}',
    );
    final stats = File('${dir.path}/reading.json');
    await stats.writeAsString('{"version":2}');
    await controller.initialize();
    expect(controller.ready, isTrue);
    expect(controller.statisticsUnreadable, isTrue);
    controller.recordReading(
      's::1',
      '甲',
      now.subtract(const Duration(minutes: 1)),
      now,
    );
    await controller.flushReading();
    expect(await stats.readAsString(), '{"version":2}');
  });

  test('新快照必须校验后轮换，失败保留三份，导出只交接核心原始字节', () async {
    await controller.setPrivacyScreen(true);
    controller.setIncognito(true);
    final backups = controller.backups;
    expect(backups.frequency, BackupFrequency.off);
    for (var i = 0; i < 4; i++) {
      now = now.add(const Duration(minutes: 1));
      expect(await backups.create(), isTrue);
    }
    expect(reliability.previews, 4);
    expect(backups.snapshots.length, 3);
    final last = backups.lastSuccess;
    reliability.reject = true;
    now = now.add(const Duration(seconds: 30));
    expect(await backups.create(), isFalse);
    expect(backups.lastSuccess, last);
    expect(backups.lastFailure, now);
    expect(await File('${dir.path}/snapshot.next').exists(), isFalse);
    reliability.reject = false;
    await reopen();
    expect(controller.backups.lastFailure, now);
    final retained = controller.backups.snapshots;
    expect(retained.length, 3);
    for (var i = 0; i < retained.length; i++) {
      final preview = await controller.backups.preview(retained[i]);
      expect(preview.digest, 'digest-${4 - i}');
    }
    expect(
      await controller.backups.export(
        retained.first,
        canOpenPicker: () => false,
      ),
      isFalse,
    );
    expect(exported, isEmpty);
    expect(await controller.backups.export(retained.first), isFalse);
    expect(exported, ['{"format":"jovecomic.backup","snapshot":4}']);
  });

  test('自动备份仅在前台到期触发，无痕暂停，不并发写，启动后频率保留', () async {
    final backups = controller.backups;
    final first = Completer<void>();
    void onSaved() {
      if (backups.lastSuccess != null && !first.isCompleted) first.complete();
    }

    controller.addListener(onSaved);
    await backups.setFrequency(BackupFrequency.daily);
    await first.future.timeout(const Duration(seconds: 5));
    controller.removeListener(onSaved);
    expect(reliability.exports, 1);
    await reopen();
    expect(controller.backups.frequency, BackupFrequency.daily);
    controller.setIncognito(true);
    now = now.add(const Duration(days: 2));
    controller.setForeground(false);
    controller.setForeground(true);
    await Future<void>.delayed(Duration.zero);
    expect(reliability.exports, 1);
    final second = Completer<void>();
    controller.addListener(() {
      if (controller.backups.snapshots.length == 2 && !second.isCompleted) {
        second.complete();
      }
    });
    reliability.blocked = Completer<void>();
    controller.setIncognito(false);
    await Future<void>.delayed(Duration.zero);
    expect(reliability.exports, 2);
    expect(controller.backups.busy, isTrue);
    expect(await controller.backups.create(), isFalse);
    reliability.blocked!.complete();
    await second.future.timeout(const Duration(seconds: 5));
    await controller.backups.setFrequency(BackupFrequency.off);
    expect(reliability.exports, 2);
  });
}
