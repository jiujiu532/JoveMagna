import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:jovecomic_app/core/core_api.dart';
import 'package:jovecomic_app/core/download_feed.dart';
import 'package:jovecomic_app/core/models.dart';
import 'package:jovecomic_app/core/native_bridge.dart';
import 'package:jovecomic_app/core/settings_writer.dart';

import 'fake_core_api.dart';

class _PatchApi extends FakeCoreApi {
  final writes = <Map<String, Object?>>[];
  bool fail = false;

  @override
  Future<AppSettings> patchSettings(
    int baseRevision,
    Map<String, Object?> changes,
  ) async {
    writes.add(changes);
    if (fail) throw const FileSystemException('storage');
    return super.patchSettings(baseRevision, changes);
  }
}

DownloadSummary _state(
  int cursor, {
  int offline = 0,
  int active = 1,
  String epoch = 'a',
}) => DownloadSummary(
  epoch: epoch,
  cursor: cursor,
  offlineRevision: offline,
  active: active,
);

class _FeedApi extends FakeCoreApi {
  DownloadSummary current = _state(0);
  final waits = <Completer<DownloadSummary>>[];
  int overviewCalls = 0;
  int direct = 0;
  int cancelled = 0;

  @override
  Future<DownloadSummary> downloadSummary({DownloadSummary? after}) {
    if (after == null) {
      direct++;
      return Future.value(current);
    }
    final wait = Completer<DownloadSummary>();
    waits.add(wait);
    return wait.future;
  }

  @override
  void cancelDownloadWait() => cancelled++;

  @override
  Future<DownloadsOverview> getDownloadsOverview() {
    overviewCalls++;
    return super.getDownloadsOverview();
  }
}

void main() {
  test('旧设置的独立字段串行合并：来源开关、书架、主题与亮度互不覆盖', () async {
    final api = _PatchApi();
    final base = await api.getSettings();
    final writer = SettingsWriter(api, base, (message, _) => fail(message));
    addTearDown(writer.dispose);
    await api.setSourceEnabled('JM', false);
    final results = await Future.wait([
      writer.save(base.changesTo(base.copyWith(themeMode: 'amoled'))),
      writer.save(base.changesTo(base.copyWith(shelfCategories: ['早读', '午后']))),
      writer.save(base.changesTo(base.copyWith(dimOverlay: .45))),
      writer.save({'dimOverlay': 0.0, 'showPageIndicator': false}),
    ]);
    expect(results.every((ok) => ok), isTrue);
    expect(api.writes.first, {'themeMode': 'amoled'});
    expect(api.writes.last, {'dimOverlay': 0.0, 'showPageIndicator': false});
    expect(api.writes, hasLength(5), reason: '仅首次基线过时，合并重试一次');
    final saved = await api.getSettings();
    expect(saved.revision, 5);
    expect(saved.themeMode, 'amoled');
    expect(saved.disabledSources['JM'], isTrue);
    expect(saved.shelfCategories, ['早读', '午后']);
    expect(saved.dimOverlay, 0.0);
    expect(writer.value.toJson(), saved.toJson());
  });

  test('同字段冲突不覆盖；失败回滚可重试，过期重试不能撤销后来的动作', () async {
    final api = _PatchApi();
    void Function()? retry;
    final notices = <String>[];
    final writer = SettingsWriter(api, await api.getSettings(), (
      message,
      action,
    ) {
      notices.add(message);
      retry = action;
    });
    addTearDown(writer.dispose);
    await api.patchSettings(0, {'themeMode': 'light'});
    expect(await writer.save({'themeMode': 'dark'}), isFalse);
    expect(writer.value.themeMode, 'light');
    expect(notices.single, contains('别处'));
    final old = retry!;
    await writer.save({'themeMode': 'amoled'});
    old();
    expect(notices.last, contains('重新选择'));
    api.fail = true;
    expect(await writer.save({'shelfCategories': <String>[]}), isFalse);
    expect(writer.value.shelfCategories, isNotEmpty);
    api.fail = false;
    retry!();
    await Future<void>.delayed(Duration.zero);
    expect((await api.getSettings()).shelfCategories, isEmpty);
    expect((await api.getSettings()).themeMode, 'amoled');
  });

  test('下载进度只用游标，离线终态刷新一次；后台断开并丢弃迟到结果', () async {
    final api = _FeedApi();
    var library = 0;
    final feed = DownloadFeed(
      api,
      api.current,
      () => library++,
      () => fail('明细失败'),
    );
    addTearDown(feed.dispose);
    feed.start();
    await Future<void>.delayed(Duration.zero);
    expect(api.waits, hasLength(1));
    expect(api.overviewCalls, 0);
    feed.show(true);
    await feed.refresh();
    api.waits.first.complete(_state(1));
    await Future<void>.delayed(Duration.zero);
    expect(api.overviewCalls, 1);
    expect(library, 0);
    feed.foreground(false);
    expect(api.cancelled, 2);
    api.current = _state(2, offline: 1, active: 0);
    feed.foreground(true);
    await Future<void>.delayed(Duration.zero);
    api.waits.last.complete(_state(1));
    await Future<void>.delayed(Duration.zero);
    expect(feed.active, 0);
    expect(api.direct, 2);
    expect(api.overviewCalls, 2);
    expect(library, 1);
    feed.show(false);
    api.current = _state(0, active: 0, epoch: 'b');
    feed.sync();
    await Future<void>.delayed(Duration.zero);
    expect(library, 2);
    expect(api.overviewCalls, 2, reason: '换代时隐藏页不重读下载明细');
    feed.show(true);
    await feed.refresh();
    expect(api.overviewCalls, 3);
  });

  test('Dart 回环契约：旧版只在 404 回退，游标、离线章和字段冲突均可解析', () async {
    final http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final api = LoopbackCoreApi(
      endpoint: CoreEndpoint(addr: '127.0.0.1:${http.port}', token: 'fixture'),
    );
    addTearDown(() async {
      api.dispose();
      await http.close(force: true);
    });
    final state = {
      'epoch': 'fixture',
      'cursor': 7,
      'offlineRevision': 3,
      'active': 0,
      'tasks': null,
    };
    var status = 404;
    http.listen((r) async {
      expect(r.headers.value('X-Jove-Token'), 'fixture');
      final response = r.response;
      response.headers.contentType = ContentType.json;
      switch (r.uri.path) {
        case '/v1/bootstrap':
          response.statusCode = status;
          response.write(
            status != 200
                ? 'unavailable'
                : jsonEncode({
                    'capabilities': [
                      'downloadSummary',
                      'settingsPatch',
                      'offlineDetail',
                    ],
                    'settings': {'revision': 3},
                    'taskCounts': state,
                    'shelfPreview': [],
                    'recent': [],
                    'sources': [],
                  }),
          );
        case '/v1/downloads/summary':
          expect(r.uri.queryParameters, {'epoch': 'fixture', 'after': '7'});
          response.write(jsonEncode(state));
        case '/v1/reader/offline':
          expect(r.uri.queryParameters['chapter'], '段落/1?x=1&y=2');
          response.write('{"detail":null,"code":"OFFLINE_MISSING"}');
        case '/v1/settings':
          expect(r.method, 'PATCH');
          expect(jsonDecode(await utf8.decoder.bind(r).join()), {
            'baseRevision': 3,
            'changes': {'webtoonGap': false},
          });
          response.statusCode = 409;
          response.write(
            '{"code":"REVISION_CONFLICT","settings":{"revision":4}}',
          );
        default:
          fail('未预期的接口 ${r.uri.path}');
      }
      await response.close();
    });
    expect(await api.bootstrap(), isNull);
    await expectLater(
      api.fetchCoverBytes(
        sourceId: 'fixture',
        bookId: 'book',
        coverUrl: 'fixture',
        localOnly: true,
      ),
      throwsA(isA<HttpException>()),
    );
    status = 500;
    await expectLater(api.bootstrap(), throwsA(isA<HttpException>()));
    status = 200;
    final data = (await api.bootstrap())!;
    expect(data.settings.revision, 3);
    expect(
      (await api.downloadSummary(after: data.downloads)).offlineRevision,
      3,
    );
    expect(await api.offlineDetail('fixture', 'book', '段落/1?x=1&y=2'), isNull);
    await expectLater(
      api.patchSettings(3, {'webtoonGap': false}),
      throwsA(
        isA<SettingsConflict>().having(
          (e) => e.current.revision,
          'revision',
          4,
        ),
      ),
    );
  });
}
