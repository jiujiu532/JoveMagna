import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:jovecomic_app/core/core_api.dart';
import 'package:jovecomic_app/core/models.dart'
    show ReadingDirection, ReadingMode;
import 'package:jovecomic_app/core/native_bridge.dart';
import 'package:jovecomic_app/core/reading_activity.dart';

import 'fake_core_api.dart';

const _limit = Duration(seconds: 5);
const _chapter = ChapterSummary(
  id: 'chapter',
  index: 0,
  title: '第一话',
  editionKey: 'e',
  chapterKey: 'k',
  markRevision: 7,
);
const _next = ChapterSummary(
  id: 'next',
  index: 1,
  title: '第二话',
  editionKey: 'e',
  chapterKey: 'n',
);
const _detail = MangaDetail(
  sourceId: 's',
  bookId: 'b',
  bookKey: 's::b',
  title: '样书',
  coverUrl: '',
  defaultMode: ReadingMode.webtoon,
  chapters: [_chapter, _next],
  catalogRevision: 'cat',
  stateRevision: 4,
);
const _position = ReadingAnchor(
  schemaVersion: 2,
  manifestRevision: 'rev',
  bookKey: 's::b',
  sourceId: 's',
  bookId: 'b',
  chapterId: 'chapter',
  chapterTitle: '第一话',
  editionKey: 'e',
  chapterKey: 'k',
  imageId: 'p001',
  imageIndex: 0,
  totalInChapter: 1,
  relativeOffset: .62,
  readingMode: ReadingMode.webtoon,
  direction: ReadingDirection.vertical,
  updatedAtMs: 11,
);

Map<String, Object?> _manifest({
  ChapterSummary chapter = _chapter,
  bool offline = true,
}) => {
  'sourceId': 's',
  'bookId': 'b',
  'bookKey': 's::b',
  'chapterId': chapter.id,
  'chapterTitle': chapter.title,
  'editionKey': chapter.editionKey,
  'chapterKey': chapter.chapterKey,
  'revision': 'rev',
  'offline': offline,
  'pages': [
    {
      'imageId': 'p001',
      'index': 0,
      'imageToken': 'img/1?',
      'width': 0,
      'height': 0,
      'offlineReady': offline,
    },
  ],
};

Map<String, Object?> _result([int seq = 0]) => {
  'readerId': 'r',
  'windowSeq': seq,
  'status': 'ok',
  'localOnly': true,
  if (seq == 0) ...{
    'anchorStatus': 'none',
    'manifest': _manifest(),
    'nextKey': 'n',
  },
};

Future<void> _reply(
  HttpRequest request,
  Object value, {
  int status = 200,
}) async {
  request.response
    ..statusCode = status
    ..headers.contentType = ContentType.json
    ..write(jsonEncode(value));
  await request.response.close();
}

Future<CoreApi> _core(
  Future<void> Function(HttpRequest) serve, {
  List<String> capabilities = const ['readerWindow', 'libraryV2'],
}) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  final client = HttpClient()..findProxy = (_) => 'DIRECT';
  final core = HttpOverrides.runZoned(
    () => LoopbackCoreApi(
      endpoint: CoreEndpoint(
        addr: '127.0.0.1:${server.port}',
        token: 'fixture',
      ),
    ),
    createHttpClient: (_) => client,
  );
  addTearDown(() async {
    core.dispose();
    await server.close(force: true).timeout(_limit);
  });
  server.listen((request) async {
    expect(request.headers.value('X-Jove-Token'), 'fixture');
    expect(request.uri.queryParameters.values, isNot(contains('fixture')));
    if (request.uri.path == '/v1/bootstrap') {
      return _reply(request, {'capabilities': capabilities, 'settings': {}});
    }
    await serve(request);
  });
  expect(core.reader, isNull);
  await core.bootstrap().timeout(_limit);
  return core;
}

Future<Map<String, Object?>> _command(HttpRequest request) async {
  expect(request.method, 'POST');
  expect(request.headers.contentType?.mimeType, 'application/json');
  return jsonDecode(await utf8.decoder.bind(request).join())
      as Map<String, Object?>;
}

Future<ReaderResult> _open(CoreApi api, {bool resume = false}) => api.reader!
    .open(_detail, _chapter, resume: resume, localOnly: true)
    .timeout(_limit);

void main() {
  test('无痕拦截自动进度、读标和搜索记录，不拦主动书签，切回后恢复', () async {
    final writes = <String>[];
    final api = await _core((request) async {
      final cmd = await _command(request);
      writes.add('${request.uri.path}:${cmd['mode'] ?? cmd['action']}');
      await _reply(request, {'ok': true, 'items': []});
    }, capabilities: const ['libraryV2', 'readerWindow', 'reliabilityV1']);
    var enabled = true;
    ReadingPolicy.bind(
      api,
      ReadingPolicy(
        isPrivate: () => enabled,
        record: (_, _, _, _) => fail('无痕不应计时'),
      ),
    );
    addTearDown(() => ReadingPolicy.bind(api, null));
    final reader = api.reader!;
    await reader.commit('r', 1, _position);
    await reader.mark('r', _detail, _chapter, 'autoRead');
    await api.library!.mark(_detail, [_chapter], 'autoProgress');
    await api.saveProgress(anchor: _position, title: '样书', coverUrl: '');
    expect(await api.reliability!.recordSearchHistory(query: '测试'), isEmpty);
    expect(writes, isEmpty);
    await api.library!.mark(_detail, [_chapter], 'bookmark');
    enabled = false;
    await reader.mark('r', _detail, _chapter, 'autoProgress');
    await api.reliability!.recordSearchHistory(query: '正常');
    expect(writes, [
      '/v1/library/batch:bookmark',
      '/v1/library/batch:autoProgress',
      '/v1/search/history:record',
    ]);
  });

  test('旧版单书设置不携带新字段，重新协商后再发送原图版式', () async {
    final capabilities = ['readerProV1'];
    final commands = <Map<String, dynamic>>[];
    final api = await _core((request) async {
      expect(request.method, 'PUT');
      final data = jsonDecode(
        await utf8.decoder.bind(request).join(),
      ) as Map<String, dynamic>;
      commands.add(data);
      await _reply(request, {'prefs': data['prefs']});
    }, capabilities: capabilities);
    const prefs = BookReaderPrefs(
      bookKey: 's::b',
      readingMode: 'paged',
      cropLeft: 10,
      dualPage: true,
    );
    final old = await api.readerPro!.saveBookPrefs('s', 'b', prefs);
    expect(old?.readingMode, 'paged');
    expect(old?.dualPage, isFalse);
    for (final data in [commands.single, commands.single['prefs'] as Map]) {
      expect(data.containsKey('cropLeft'), isFalse);
      expect(data.containsKey('widePage'), isFalse);
    }
    capabilities.add('readerLayoutV1');
    await api.bootstrap();
    expect(await api.readerPro!.saveBookPrefs('s', 'b', prefs), prefs);
    expect(commands.last['cropLeft'], 10);
    expect(commands.last['prefs']['dualPage'], isTrue);
  });

  test('按核心计时，遮挡、休眠、无痕与退出不多算', () {
    final a = FakeCoreApi();
    final b = FakeCoreApi();
    var now = DateTime(2026, 12, 17);
    var hidden = false;
    final durations = <int>[];
    ReadingPolicy.bind(
      a,
      ReadingPolicy(
        isPrivate: () => hidden,
        record: (key, title, start, end) {
          expect((key, title), (_detail.bookKey, _detail.title));
          durations.add(end.difference(start).inSeconds);
        },
      ),
    );
    addTearDown(() => ReadingPolicy.bind(a, null));
    final activity = ReadingActivity(a, _detail, clock: () => now);
    void step(int seconds, bool visible) {
      now = now.add(Duration(seconds: seconds));
      activity.update(visible);
    }

    step(0, true);
    step(45, true);
    step(15, true);
    step(5, false);
    step(100, true);
    step(120, true);
    hidden = true;
    expect(ReadingPolicy.incognito(b), isFalse);
    step(3, true);
    hidden = false;
    step(50, true);
    now = now.add(const Duration(seconds: 9));
    activity.dispose();
    step(20, true);
    step(10, false);
    expect(durations, [60, 5, 9]);
  });

  test('未协商不开放会话；旧核心不能接收新版位置，缺书库能力不写读标', () async {
    final capabilities = <String>['libraryV2'];
    final api = await _core(
      (request) async => fail('意外请求 ${request.uri.path}'),
      capabilities: capabilities,
    );
    expect(api.reader, isNull);
    expect(FakeCoreApi().reader, isNull);
    await expectLater(
      api.saveProgress(anchor: _position, title: '样书', coverUrl: ''),
      throwsA(isA<LibraryConflict>()),
    );
    capabilities
      ..clear()
      ..add('readerWindow');
    await api.bootstrap();
    expect(api.reader, isNotNull);
    await expectLater(
      api.reader!.mark('r', _detail, _chapter, 'autoRead'),
      throwsA(isA<LibraryConflict>()),
    );
    capabilities.clear();
    await api.bootstrap();
    expect(api.reader, isNull);
  });

  test('同一核心重协商不重置打开序号，精确锚点按双键与清单修订往返', () async {
    final requests = <Map<String, Object?>>[];
    final api = await _core((request) async {
      expect(request.uri.path, '/v1/reader/open');
      requests.add(await _command(request));
      await _reply(request, {
        ..._result(),
        'anchorStatus': 'exact',
        'anchor': _position.toJson(),
      });
    });
    final entry = await _open(api, resume: true);
    expect(entry.readerId, 'r');
    expect(entry.localOnly, isTrue);
    expect(entry.nextKey, 'n');
    expect(entry.previousKey, isEmpty);
    expect(entry.anchor!.resolveChapter(_detail), _chapter);
    expect(entry.anchor!.schemaVersion, 2);
    expect(entry.anchor!.manifestRevision, 'rev');
    expect(entry.anchor!.relativeOffset, .62);
    expect(entry.anchor!.toJson(), _position.toJson());
    await api.bootstrap();
    await _open(api, resume: true);
    expect(requests, [
      for (final seq in [1, 2])
        {
          'sourceId': 's',
          'bookId': 'b',
          'editionKey': 'e',
          'chapterKey': 'k',
          'catalogRevision': 'cat',
          'openSeq': seq,
          'resume': true,
          'localOnly': true,
        },
    ]);
  });

  test('旧位置超出新清单仍保留原页号；未知版本和同址异版不认领', () async {
    final old = _position.toJson()
      ..remove('manifestRevision')
      ..['schemaVersion'] = 1
      ..['imageIndex'] = 7
      ..['totalInChapter'] = 8;
    final api = await _core(
      (request) => _reply(request, {
        ..._result(),
        'anchorStatus': 'confirm',
        'anchor': old,
      }),
    );
    final result = await _open(api, resume: true);
    expect(result.anchorStatus, 'confirm');
    expect(result.anchor!.imageIndex, 7);
    expect(result.anchor!.resolveChapter(_detail), _chapter);
    expect(result.anchor!.toJson(), old);
    for (final patch in [
      {'schemaVersion': 3},
      {'editionKey': 'raw'},
    ]) {
      expect(
        ReadingAnchor.fromJson({...old, ...patch}).resolveChapter(_detail),
        isNull,
      );
    }
  });

  test('打开失败不发会话号；损坏记录的显式选章只读', () async {
    final replies = [
      {
        'status': 'unavailable',
        'readerId': '',
        'windowSeq': 0,
        'localOnly': true,
        'anchorStatus': 'protected',
      },
      {..._result(), 'anchorStatus': 'protected'},
    ];
    final api = await _core((request) => _reply(request, replies.removeAt(0)));
    final refused = await _open(api, resume: true);
    expect(refused.status, 'unavailable');
    expect(refused.readerId, isEmpty);
    expect(refused.manifest, isNull);
    final readOnly = await _open(api);
    expect(readOnly.anchorStatus, 'protected');
    expect(readOnly.anchor, isNull);
  });

  test('不接受错版清单、伪造精确位置、缺少保护状态或擅自解除离线', () async {
    final bad = <Map<String, Object?>>[
      {
        'manifest': {..._manifest(), 'editionKey': 'raw'},
      },
      {
        'manifest': {..._manifest(), 'chapterKey': 'n'},
      },
      {
        'manifest': {..._manifest(), 'revision': ''},
      },
      {'manifest': _manifest(offline: false), 'localOnly': false},
      {
        'anchorStatus': 'exact',
        'anchor': {..._position.toJson(), 'manifestRevision': 'other'},
      },
      {
        'anchorStatus': 'exact',
        'anchor': {..._position.toJson(), 'imageId': 'other'},
      },
      {
        'anchorStatus': 'exact',
        'anchor': {..._position.toJson(), 'relativeOffset': 1.1},
      },
      {'anchorStatus': 'confirm'},
      {'anchorStatus': ''},
    ];
    final api = await _core(
      (request) => _reply(request, {..._result(), ...bad.removeAt(0)}),
    );
    for (final patch in bad.toList()) {
      await expectLater(
        _open(api, resume: patch['anchorStatus'] == 'exact'),
        throwsFormatException,
        reason: '$patch',
      );
    }
  });

  test('窗口携带基准修订与近边方向，只有显式许可才联网，普通更新可无清单', () async {
    final commands = <Map<String, Object?>>[];
    final replies = [
      _result(1),
      {..._result(2), 'status': 'offlineRequired'},
      {
        ..._result(3),
        'manifest': _manifest(chapter: _next, offline: false),
        'previousKey': 'k',
        'localOnly': false,
      },
      {..._result(4), 'status': 'end', 'localOnly': false},
    ];
    final api = await _core((request) async {
      expect(request.uri.path, '/v1/reader/window');
      commands.add(await _command(request));
      await _reply(request, replies.removeAt(0));
    });
    final reader = api.reader!;
    final base = ChapterManifest.fromJson(_manifest());
    expect(
      (await reader.window('r', 1, base, first: 0, last: 0)).manifest,
      isNull,
    );
    expect(
      (await reader.window(
        'r',
        2,
        base,
        first: 0,
        last: 0,
        direction: 1,
      )).status,
      'offlineRequired',
    );
    final next = await reader.window(
      'r',
      3,
      base,
      first: 0,
      last: 0,
      target: _next,
      allowOnline: true,
    );
    expect(next.manifest!.chapterKey, 'n');
    expect(next.localOnly, isFalse);
    expect(
      (await reader.window(
        'r',
        4,
        base,
        first: 0,
        last: 0,
        direction: -1,
      )).status,
      'end',
    );
    expect(commands, [
      for (final (seq, direction) in [(1, 0), (2, 1), (3, 0), (4, -1)])
        {
          'readerId': 'r',
          'windowSeq': seq,
          'chapterKey': 'k',
          'manifestRevision': 'rev',
          'first': 0,
          'last': 0,
          'direction': direction,
          'nearEdge': direction != 0,
          'allowOnline': seq == 3,
          if (seq == 3) ...{'targetEditionKey': 'e', 'targetChapterKey': 'n'},
        },
    ]);
  });

  test('窗口拒收串会话、错序、非整序号、缺目标或错目标', () async {
    final patches = <Map<String, Object?>>[
      {'readerId': 'old'},
      {'windowSeq': 0},
      {'windowSeq': 1.0},
      {'manifest': null},
      {'manifest': _manifest()},
      {'status': 'unknown'},
    ];
    final api = await _core(
      (request) => _reply(request, {
        ..._result(1),
        'manifest': _manifest(chapter: _next),
        ...patches.removeAt(0),
      }),
    );
    for (final patch in patches.toList()) {
      await expectLater(
        api.reader!.window(
          'r',
          1,
          ChapterManifest.fromJson(_manifest()),
          first: 0,
          last: 0,
          target: _next,
        ),
        throwsFormatException,
        reason: '$patch',
      );
    }
  });

  test('确认与提交只认本次会话和序号；冲突不重放、不改发旧写入', () async {
    final commands = <Map<String, Object?>>[];
    final api = await _core((request) async {
      expect(request.uri.path, '/v1/reader/commit');
      commands.add(await _command(request));
      switch (commands.length) {
        case 1:
          return _reply(request, {'readerId': 'r', 'seq': 1});
        case 2:
          return _reply(request, {'readerId': 'old', 'seq': 2});
        case 3:
          return _reply(request, {'readerId': 'r', 'seq': 2});
        case 4:
          return _reply(request, {'readerId': 'r', 'seq': 4.0});
        default:
          return _reply(request, {'code': 'REVISION_CONFLICT'}, status: 409);
      }
    });
    final reader = api.reader!;
    await reader.commit('r', 1, _position, confirm: true);
    expect(commands.single, {
      'readerId': 'r',
      'seq': 1,
      'manifestRevision': 'rev',
      'anchor': _position.toJson(),
      'confirm': true,
    });
    for (final seq in [2, 3, 4]) {
      await expectLater(
        reader.commit('r', seq, _position),
        throwsFormatException,
      );
    }
    await expectLater(
      reader.commit('r', 5, _position),
      throwsA(isA<LibraryConflict>()),
    );
    final old = ReadingAnchor.fromJson(
      _position.toJson()
        ..remove('manifestRevision')
        ..['schemaVersion'] = 1,
    );
    await expectLater(reader.commit('r', 6, old), throwsFormatException);
    await expectLater(
      api.saveProgress(anchor: old, title: '样书', coverUrl: ''),
      throwsA(isA<LibraryConflict>()),
    );
    expect(commands, hasLength(5));
  });

  test('自动读标复用书库批量命令并附会话；手动不附会话；关闭与读标严格检查 ok', () async {
    final commands = <Map<String, Object?>>[];
    final api = await _core((request) async {
      final body = await _command(request);
      commands.add(body);
      expect(
        request.uri.path,
        commands.length <= 3 ? '/v1/library/batch' : '/v1/reader/close',
      );
      await _reply(request, {
        'ok': commands.length == 3 || commands.length == 4 ? 1 : true,
      });
    });
    final reader = api.reader!;
    await reader.mark('r', _detail, _chapter, 'autoProgress');
    final auto = commands.single;
    expect(auto['operationId'], isNotEmpty);
    expect(auto['action'], 'chapters');
    expect(auto['readerId'], 'r');
    expect(auto['mode'], 'autoProgress');
    expect(auto['chapterKeys'], ['k']);
    expect(auto['markRevision'], 7);
    await api.library!.mark(_detail, [_chapter], 'unread');
    expect(commands.last, isNot(contains('readerId')));
    expect(commands.last, isNot(contains('markRevision')));
    await expectLater(
      reader.mark('r', _detail, _chapter, 'autoRead'),
      throwsFormatException,
    );
    await expectLater(reader.close('r'), throwsFormatException);
    await reader.close('r');
    expect(commands.last, {'readerId': 'r'});
  });

  for (final started in [false, true]) {
    test('取消${started ? '传输中' : '响应前'}的预取使服务端真实断连，不影响同客户端可见页', () async {
      final connected = Completer<void>();
      final disconnected = Completer<void>();
      final api = await _core((request) async {
        expect(request.method, 'GET');
        expect(request.uri.path, '/v1/image');
        final query = request.uri.queryParameters;
        if (query['token'] == 'visible') {
          expect(query, {'readerId': 'r', 'token': 'visible'});
          request.response
            ..headers.contentType = ContentType('image', 'png')
            ..add(kValidPngBytes);
          return request.response.close();
        }
        expect(query, {'readerId': 'r', 'token': 'img/1?', 'prefetch': '1'});
        final socket = await request.response.detachSocket(writeHeaders: false);
        addTearDown(socket.destroy);
        socket.listen(
          null,
          onError: (Object error) => expect(error, isA<SocketException>()),
          onDone: disconnected.complete,
        );
        if (started) {
          socket.add(
            ascii.encode(
              'HTTP/1.1 200 OK\r\nContent-Type: image/png\r\nContent-Length: 999\r\n\r\npart',
            ),
          );
          await socket.flush();
        }
        connected.complete();
      });
      final cancel = Completer<void>();
      final reader = api.reader!;
      final pending = reader.image(
        'r',
        'img/1?',
        prefetch: true,
        cancel: cancel.future,
      );
      await connected.future.timeout(_limit);
      expect(
        await reader.image('r', 'visible').timeout(_limit),
        kValidPngBytes,
      );
      final rejected = expectLater(
        pending.timeout(_limit),
        throwsA(isA<HttpException>()),
      );
      cancel.complete();
      await rejected;
      await disconnected.future.timeout(_limit);
      expect(
        await reader.image('r', 'visible').timeout(_limit),
        kValidPngBytes,
      );
    });
  }
}
