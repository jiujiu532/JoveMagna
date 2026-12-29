import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:jovecomic_app/core/core_api.dart';
import 'package:jovecomic_app/core/models.dart';
import 'package:jovecomic_app/core/native_bridge.dart';

void main() {
  group('LoopbackCoreApi reliabilityV1 回环契约测试', () {
    late HttpServer server;
    late LoopbackCoreApi api;
    const token = 'reliability-contract-token-48hex0123456789abcdef';
    var exposeCapability = true;
    var conflictOnApply = false;
    final recordedRequests = <String>[];

    setUp(() async {
      exposeCapability = true;
      conflictOnApply = false;
      recordedRequests.clear();

      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((HttpRequest req) async {
        recordedRequests.add('${req.method} ${req.uri.path}');
        if (req.headers.value('X-Jove-Token') != token) {
          req.response.statusCode = HttpStatus.unauthorized;
          req.response.write('{"error":"unauthorized"}');
          await req.response.close();
          return;
        }

        final bodyBytes = await req.fold<BytesBuilder>(
          BytesBuilder(copy: false),
          (b, chunk) => b..add(chunk),
        );
        final bodyText = utf8.decode(bodyBytes.takeBytes());

        req.response.headers.contentType = ContentType.json;
        switch ((req.method, req.uri.path)) {
          case ('GET', '/v1/bootstrap'):
            req.response.write(
              jsonEncode(<String, Object?>{
                'coreVersion': exposeCapability ? '1.4' : '1.3',
                'capabilities': <String>[
                  'offlineDetail',
                  'downloadSummary',
                  'settingsPatch',
                  'localCover',
                  'browseStream',
                  'libraryV2',
                  'readerWindow',
                  if (exposeCapability) 'reliabilityV1',
                ],
                'settings': const AppSettings().toJson(),
                'sources': const <Object?>[],
                'shelfPreview': const <Object?>[],
                'recent': const <Object?>[],
                'moreHistory': false,
                'taskCounts': const <String, Object?>{
                  'epoch': 'e1',
                  'cursor': 1,
                  'offlineRevision': 0,
                  'active': 0,
                },
              }),
            );
          case ('POST', '/v1/history/clear'):
            final payload = jsonDecode(bodyText) as Map<String, Object?>;
            expect(payload.containsKey('all'), isTrue);
            req.response.write(
              jsonEncode(<String, Object?>{
                'ok': true,
                'items': payload['all'] == true
                    ? const <Object?>[]
                    : <Object?>[
                        <String, Object?>{
                          'eventId': 'ev-keep',
                          'readAtMs': 1700000010000,
                          'bookKey': 'JM::1001',
                          'sourceId': 'JM',
                          'bookId': '1001',
                          'title': '保留项',
                          'coverUrl': '',
                          'defaultMode': 'paged',
                          'anchor': const ReadingAnchor(
                            schemaVersion: 2,
                            manifestRevision: 'rev-1',
                            bookKey: 'JM::1001',
                            sourceId: 'JM',
                            bookId: '1001',
                            chapterId: 'c1',
                            chapterTitle: '第1话',
                            editionKey: 'ed1',
                            chapterKey: 'ck1',
                            imageId: 'p001',
                            imageIndex: 2,
                            totalInChapter: 10,
                            relativeOffset: 0.5,
                            viewportAnchor: 0.5,
                            readingMode: ReadingMode.paged,
                            direction: ReadingDirection.rtl,
                            updatedAtMs: 1700000010000,
                          ).toJson(),
                        },
                      ],
              }),
            );
          case ('GET', '/v1/search/history'):
            req.response.write(
              jsonEncode(<String, Object?>{
                'items': <Object?>[
                  <String, Object?>{
                    'query': '夜航线',
                    'kind': 'search',
                    'sourceId': '',
                    'updatedAtMs': 1700000005000,
                  },
                ],
              }),
            );
          case ('POST', '/v1/search/history'):
            final payload = jsonDecode(bodyText) as Map<String, Object?>;
            final action = payload['action'] as String? ?? '';
            req.response.write(
              jsonEncode(<String, Object?>{
                'ok': true,
                'items': action == 'clear'
                    ? const <Object?>[]
                    : <Object?>[
                        <String, Object?>{
                          'query': payload['query'] ?? '潮汐信箱',
                          'kind': payload['kind'] ?? 'search',
                          'sourceId': payload['sourceId'] ?? '',
                          'updatedAtMs': 1700000020000,
                        },
                      ],
              }),
            );
          case ('GET', '/v1/backup/export'):
            req.response.write(
              jsonEncode(<String, Object?>{
                'format': 'jovecomic.backup',
                'schemaVersion': 1,
                'coreVersion': '1.4',
              }),
            );
          case ('POST', '/v1/backup/preview'):
            final parsed = jsonDecode(bodyText) as Map<String, Object?>;
            expect(parsed['format'], 'jovecomic.backup');
            req.response.write(
              jsonEncode(<String, Object?>{
                'previewId': 'pv-001',
                'digest': 'ab' * 32,
                'schemaVersion': 1,
                'exportedAtMs': 1700000030000,
                'coreVersion': '1.4',
                'shelfTotal': 12,
                'shelfNew': 5,
                'shelfConflicts': 2,
                'anchorsTotal': 8,
                'anchorsNewer': 4,
                'anchorsConflicts': 1,
                'marksBooks': 6,
                'bookmarksTotal': 9,
                'historyCount': 20,
                'searchHistoryCount': 4,
                'hasSettings': true,
                'unknownSources': const <String>['RetiredSource'],
                'warnings': const <String>['包含 1 个当前构建未内置的漫画源'],
              }),
            );
          case ('POST', '/v1/backup/apply'):
            if (conflictOnApply) {
              req.response.statusCode = HttpStatus.conflict;
              req.response.write(
                jsonEncode(<String, Object?>{
                  'code': 'REVISION_CONFLICT',
                  'error': '请先退出阅读器再执行恢复',
                }),
              );
              break;
            }
            final payload = jsonDecode(bodyText) as Map<String, Object?>;
            expect(payload['previewId'], 'pv-001');
            expect(payload['digest'], 'ab' * 32);
            req.response.write(
              jsonEncode(<String, Object?>{
                'appliedShelf': 5,
                'appliedAnchors': 4,
                'appliedMarkBooks': 6,
                'appliedHistory': 20,
                'appliedSettings': payload['includeSettings'] == true,
              }),
            );
          default:
            req.response.statusCode = HttpStatus.notFound;
            req.response.write('not found');
        }
        await req.response.close();
      });

      api = LoopbackCoreApi(
        endpoint: CoreEndpoint(
          addr: '${server.address.address}:${server.port}',
          token: token,
        ),
      );
    });

    tearDown(() async {
      api.dispose();
      await server.close(force: true);
    });

    test(
      '仅在 bootstrap 暴露 reliabilityV1 时挂载 api.reliability，降级重协商时自动卸下',
      () async {
        final boot1 = await api.bootstrap();
        expect(boot1?.capabilities, contains('reliabilityV1'));
        expect(api.reliability, isNotNull);

        exposeCapability = false;
        final boot2 = await api.bootstrap();
        expect(boot2?.capabilities, isNot(contains('reliabilityV1')));
        expect(api.reliability, isNull);
      },
    );

    test('阅读历史清理、搜索历史读写与备份导出/预览/恢复全链路契约及 409 冲突映射', () async {
      await api.bootstrap();
      final rel = api.reliability!;

      // 1. 单条删除阅读历史与全量清空
      final kept = await rel.clearHistory(eventId: 'ev-1');
      expect(kept, hasLength(1));
      expect(kept.single.eventId, 'ev-keep');
      expect(kept.single.effectiveReadAtMs, 1700000010000);

      final cleared = await rel.clearHistory(all: true);
      expect(cleared, isEmpty);

      // 2. 搜索历史查询、记录与清空
      final initialSearch = await rel.listSearchHistory();
      expect(initialSearch.single.query, '夜航线');

      final recordedSearch = await rel.recordSearchHistory(
        query: '潮汐信箱',
        kind: 'tag',
        sourceId: 'JM',
      );
      expect(recordedSearch.single.query, '潮汐信箱');
      expect(recordedSearch.single.kind, 'tag');
      expect(recordedSearch.single.sourceId, 'JM');

      final clearedSearch = await rel.deleteSearchHistory(all: true);
      expect(clearedSearch, isEmpty);

      // 3. 备份导出 -> 预览 -> 应用及空载荷/冲突保护
      await expectLater(
        () => rel.previewBackup(Uint8List(0)),
        throwsA(isA<FormatException>()),
      );

      final exported = await rel.exportBackupBytes();
      expect(utf8.decode(exported), contains('jovecomic.backup'));

      final preview = await rel.previewBackup(exported);
      expect(preview.previewId, 'pv-001');
      expect(preview.shelfTotal, 12);
      expect(preview.shelfNew, 5);
      expect(preview.unknownSources, <String>['RetiredSource']);

      final applied = await rel.applyBackup(
        previewId: preview.previewId,
        digest: preview.digest,
        mode: 'prefer_backup',
        includeSettings: false,
      );
      expect(applied.appliedShelf, 5);
      expect(applied.appliedSettings, isFalse);

      conflictOnApply = true;
      await expectLater(
        () => rel.applyBackup(
          previewId: preview.previewId,
          digest: preview.digest,
        ),
        throwsA(isA<LibraryConflict>()),
      );
    });
  });
}
