import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:jovecomic_app/core/core_api.dart';
import 'package:jovecomic_app/core/native_bridge.dart';

const _limit = Duration(seconds: 5);

Future<void> _json(HttpRequest request, Object body, {int status = 200}) async {
  request.response
    ..statusCode = status
    ..headers.contentType = ContentType.json
    ..write(jsonEncode(body));
  await request.response.close();
}

Future<CoreApi> _core(Future<void> Function(HttpRequest) serve) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  // 只让本测试的回环请求直连，不继承宿主的代理设置。
  final client = HttpClient()..findProxy = (_) => 'DIRECT';
  final api = HttpOverrides.runZoned(
    () => LoopbackCoreApi(
      endpoint: CoreEndpoint(
        addr: '127.0.0.1:${server.port}',
        token: 'fixture',
      ),
    ),
    createHttpClient: (_) => client,
  );
  addTearDown(() async {
    api.dispose();
    await server.close(force: true).timeout(_limit);
  });
  server.listen((request) async {
    expect(request.headers.value('X-Jove-Token'), 'fixture');
    expect(request.uri.queryParameters, isNot(contains('token')));
    if (request.uri.path == '/v1/bootstrap') {
      expect(request.method, 'GET');
      return _json(request, {
        'capabilities': ['browseStream', 'libraryV2'],
        'settings': {},
        'sources': [],
        'shelfPreview': [],
        'recent': [],
      });
    }
    await serve(request);
  });
  await api.bootstrap().timeout(_limit);
  return api;
}

const _started = '{"type":"started","requestId":"q1"}\n';
const _fast =
    '{"type":"sourceResult","requestId":"q1","sourceId":"fast",'
    '"status":"ok","latencyMs":12,"items":[{"sourceId":"fast",'
    '"bookId":"a","bookKey":"fast::a","title":"晨光"}]}\n';
const _empty =
    '{"type":"sourceResult","requestId":"q1","sourceId":"empty",'
    '"status":"empty","items":[]}\n';
const _done = '{"type":"done","requestId":"q1"}\n';

Future<Stream<BrowseBatch>> _search(
  Future<void> Function(HttpResponse) send,
) async {
  final api = await _core((request) {
    expect(request.method, 'GET');
    expect(request.uri.path, '/v1/browse/stream');
    expect(request.uri.queryParameters, {
      'requestId': 'q1',
      'kind': 'search',
      'query': '海 & 风',
      'sourceIds': 'slow,empty,fast',
    });
    request.response
      ..bufferOutput = false
      ..headers.contentType = ContentType('application', 'x-ndjson');
    return send(request.response);
  });
  return api.browse!.stream(
    requestId: 'q1',
    kind: 'search',
    query: '海 & 风',
    sourceIds: const ['slow', 'empty', 'fast'],
  );
}

// 恰好多出一项，第二次读取必须用第一页的实际长度和修订。
List<int> _page(HttpRequest request, List<Map<String, String>> pages) {
  expect(request.method, 'GET');
  pages.add(request.uri.queryParameters);
  return switch (pages.length) {
    1 => List.generate(256, (i) => i),
    2 => const [256],
    _ => fail('重复读取书库分页'),
  };
}

Future<Map<String, Object?>> _command(HttpRequest request, String path) async {
  expect(request.method, 'POST');
  expect(request.uri.path, path);
  expect(request.uri.queryParameters, isEmpty);
  expect(request.headers.contentType?.mimeType, 'application/json');
  final text = await utf8.decoder.bind(request).join().timeout(_limit);
  final command = jsonDecode(text) as Map<String, Object?>;
  expect(
    command.remove('operationId'),
    isA<String>().having((id) => id.trim(), '操作号', isNotEmpty),
  );
  return command;
}

void main() {
  test('同一清单入口：新目录带双键，旧目录不发送空键', () async {
    final requests = <Map<String, String>>[];
    final api = await _core((request) async {
      expect(request.uri.path, '/v1/chapter/manifest');
      requests.add(request.uri.queryParameters);
      await _json(request, {
        'chapterId': 'link',
        if (requests.length == 1) 'editionKey': 'translation',
        if (requests.length == 1) 'chapterKey': 'episode',
        'pages': [],
      });
    });
    for (final keyed in [true, false]) {
      final manifest = await api
          .getChapterManifest(
            sourceId: 'fast',
            bookId: 'a',
            chapterId: 'link',
            chapterTitle: '番外',
            editionKey: keyed ? 'translation' : '',
            chapterKey: keyed ? 'episode' : '',
          )
          .timeout(_limit);
      expect(manifest.editionKey, keyed ? 'translation' : '');
      expect(manifest.chapterKey, keyed ? 'episode' : '');
    }
    expect(requests.first['editionKey'], 'translation');
    expect(requests.first['chapterKey'], 'episode');
    expect(requests.last, {
      'source': 'fast',
      'book': 'a',
      'chapter': 'link',
      'title': '番外',
    });
  });

  test('浏览按到达顺序交付：首批不等 done，跨块汉字和同块多行不重不漏', () async {
    const text =
        '$_started$_fast'
        '{"type":"sourceResult","requestId":"q1","sourceId":"slow",'
        '"status":"partial","error":"部分结果","items":[{"sourceId":"slow",'
        '"bookId":"b","bookKey":"slow::b","title":"雪线"}]}\n'
        '$_empty$_done';
    final bytes = utf8.encode(text);
    final cut = utf8.encode(text.substring(0, text.indexOf('雪'))).length + 1;
    final pending = Completer<HttpResponse>();
    final stream = await _search((response) async {
      response.add(bytes.sublist(0, cut));
      await response.flush();
      pending.complete(response);
    });
    final batches = StreamIterator(stream);
    addTearDown(() => batches.cancel().timeout(_limit));
    expect(await batches.moveNext().timeout(_limit), isTrue);
    final first = batches.current;
    expect(first.sourceId, 'fast');
    expect(first.status, 'ok');
    expect(first.latencyMs, 12);
    expect(first.items.single.title, '晨光');

    // 只有客户端交付首批后才续写「雪」的余下两个字节和后续各行。
    final response = await pending.future.timeout(_limit);
    response.add(bytes.sublist(cut));
    await response.close().timeout(_limit);
    expect(await batches.moveNext().timeout(_limit), isTrue);
    expect(batches.current.sourceId, 'slow');
    expect(batches.current.status, 'partial');
    expect(batches.current.error, '部分结果');
    expect(batches.current.items.single.title, '雪线');
    expect(await batches.moveNext().timeout(_limit), isTrue);
    expect(batches.current.sourceId, 'empty');
    expect(batches.current.status, 'empty');
    expect(batches.current.items, isEmpty);
    expect(await batches.moveNext().timeout(_limit), isFalse);
  });

  for (final (name, suffix, error) in [
    ('缺少 done 时报告断流', '', isA<HttpException>()),
    ('来源未齐就收到 done 时拒绝成功', _done, isA<FormatException>()),
    ('不接收其他查询的回包', _empty.replaceFirst('q1', 'old'), isA<FormatException>()),
  ]) {
    test('浏览保留已到首批，$name', () async {
      final stream = await _search((response) async {
        response.add(utf8.encode('$_started$_fast$suffix'));
        await response.close();
      });
      await expectLater(
        stream,
        emitsInOrder([
          isA<BrowseBatch>().having(
            (b) => b.items.single.bookKey,
            '书键',
            'fast::a',
          ),
          emitsError(error),
          emitsDone,
        ]),
      ).timeout(_limit);
    });
  }

  test('取消浏览订阅会关闭服务端连接，不依赖销毁整个客户端', () async {
    final disconnected = Completer<void>();
    final stream = await _search((response) async {
      // 接管服务端套接字，保持响应未结束，直接观察对端断开而非自行 close。
      final socket = await response.detachSocket(writeHeaders: false);
      addTearDown(socket.destroy);
      socket.listen(
        null,
        onError: (Object error) => expect(error, isA<SocketException>()),
        onDone: disconnected.complete,
      );
      const chunk = '$_started$_fast';
      final size = utf8.encode(chunk).length.toRadixString(16);
      socket.add(
        utf8.encode(
          'HTTP/1.1 200 OK\r\nContent-Type: application/x-ndjson\r\n'
          'Transfer-Encoding: chunked\r\n\r\n$size\r\n$chunk\r\n',
        ),
      );
      await socket.flush();
    });
    final batches = StreamIterator(stream);
    expect(await batches.moveNext().timeout(_limit), isTrue);
    expect(batches.current.sourceId, 'fast');
    expect(disconnected.isCompleted, isFalse);
    await batches.cancel().timeout(_limit);
    await disconnected.future.timeout(_limit);
  });

  for (final key in ['revision', 'catalogRevision', 'stateRevision']) {
    test('即使返回 200，续页的 $key 变化也不能拼接成同一份快照', () async {
      final shelf = key == 'revision';
      var reads = 0;
      final api = await _core((request) {
        final page = ++reads;
        expect(page, lessThanOrEqualTo(2));
        if (shelf) {
          return _json(request, {
            'total': 2,
            'revision': 'shelf-$page',
            'items': [
              {'sourceId': 's', 'bookId': '$page', 'bookKey': 's::$page'},
            ],
          });
        }
        return _json(request, {
          'total': 2,
          'detail': {
            'sourceId': 's',
            'bookId': 'a',
            'bookKey': 's::a',
            'catalogRevision': key == 'catalogRevision' ? 'c-$page' : 'c-1',
            'stateRevision': key == 'stateRevision' ? page : 1,
            'chapters': [
              {
                'id': 'link-$page',
                'chapterKey': 'key-$page',
                'editionKey': 'ed-1',
              },
            ],
          },
        });
      });
      final result = shelf
          ? api.library!.summary()
          : api.library!.cachedDetail('s', 'a');
      await expectLater(
        result.timeout(_limit),
        throwsA(isA<LibraryConflict>()),
      );
      expect(reads, 2);
    });
  }

  test('书架续页绑定首屏修订，批量移动遇到 409 只报告冲突、不重放', () async {
    final pages = <Map<String, String>>[];
    final writes = <Map<String, Object?>>[];
    final api = await _core((request) async {
      if (request.uri.path == '/v1/library/summary') {
        return _json(request, {
          'revision': 'shelf-3',
          'total': 257,
          'items': [
            for (final i in _page(request, pages))
              {'sourceId': 's', 'bookId': '$i', 'bookKey': 's::$i'},
          ],
        });
      }
      writes.add(await _command(request, '/v1/library/batch'));
      await _json(request, {
        'code': 'REVISION_CONFLICT',
        'error': '书架已更新',
      }, status: 409);
    });
    final library = api.library!;
    final shelf = await library.summary().timeout(_limit);
    expect(pages, [
      {'offset': '0', 'limit': '256'},
      {'offset': '256', 'limit': '256', 'revision': 'shelf-3'},
    ]);
    expect(
      shelf.items.map((book) => book.bookKey),
      List.generate(257, (i) => 's::$i'),
    );
    await expectLater(
      library
          .batch(
            shelf.revision,
            [shelf.items.first.bookKey, shelf.items.last.bookKey],
            action: 'move',
            category: '待看',
          )
          .timeout(_limit),
      throwsA(isA<LibraryConflict>()),
    );
    expect(writes.single, {
      'action': 'move',
      'baseRevision': 'shelf-3',
      'bookKeys': ['s::0', 's::256'],
      'category': '待看',
    });
  });

  test('追更只提交一次明确书键，沿用同一任务号轮询到终态并保留逐书失败', () async {
    const path = '/v1/library/refresh';
    const targets = ['fast::a', 'slow::a'];
    const taskId = 'refresh-27';
    const failures = {'slow::a': '未能取得在线目录，请重试'};
    final methods = <String>[];
    final api = await _core((request) async {
      methods.add(request.method);
      if (methods.length == 1) {
        expect(await _command(request, path), {'bookKeys': targets});
        return _json(request, {'taskId': taskId});
      }
      expect(request.method, 'GET');
      expect(request.uri.path, path);
      expect(request.uri.queryParametersAll, {
        'taskId': [taskId],
      });
      expect(methods.length, lessThanOrEqualTo(3), reason: '收到终态后应停止轮询');
      final done = methods.length == 3;
      return _json(request, {
        'taskId': taskId,
        'done': done,
        'checked': done ? 1 : 0,
        'added': done ? 2 : 0,
        'failures': done ? failures : <String, String>{},
      });
    });

    final report = await api.library!.refresh(targets).timeout(_limit);
    expect(methods, ['POST', 'GET', 'GET']);
    expect((report.checked, report.added), (1, 2));
    expect(report.failures, failures);
  });

  test('追更读取中断后换序重试只查原任务，不串其他书集，完成后可重新检查', () async {
    const path = '/v1/library/refresh';
    const books = ['slow::a', 'fast::a'];
    final posts = <Object?>[];
    final reads = <String>[];
    final api = await _core((request) async {
      if (request.method == 'POST') {
        posts.add((await _command(request, path))['bookKeys']);
        return _json(request, {'taskId': 'task-${posts.length}'});
      }
      expect(request.uri.path, path);
      final id = request.uri.queryParameters['taskId']!;
      reads.add(id);
      if (reads.length == 1) {
        return _json(request, {'error': '暂时无法读取'}, status: 503);
      }
      return _json(request, {
        'taskId': id,
        'done': true,
        'checked': id == 'task-2' ? 1 : 2,
        'added': id == 'task-1' ? 3 : 0,
      });
    });
    await expectLater(
      api.library!.refresh(books).timeout(_limit),
      throwsA(isA<HttpException>()),
    );
    expect(reads, ['task-1']);
    await api.library!.refresh(['fast::a']).timeout(_limit);
    // 同一个核心重新协商能力后，两个同时到来的重试也只需一轮查询。
    await api.bootstrap().timeout(_limit);
    final retry = await Future.wait([
      api.library!.refresh(books.reversed.toList()),
      api.library!.refresh(books),
    ]).timeout(_limit);
    expect(posts, [
      books,
      ['fast::a'],
    ]);
    expect(reads, ['task-1', 'task-2', 'task-1']);
    expect(retry.map((r) => r.added), [3, 3]);
    await api.library!.refresh(books).timeout(_limit);
    expect(posts.last, books);
    expect(reads.last, 'task-3');
  });

  test('追更提交回包丢失，换序重试沿用操作号和首次书键顺序', () async {
    final posts = <Map<String, Object?>>[];
    final api = await _core((request) async {
      if (request.method == 'POST') {
        final text = await utf8.decoder.bind(request).join().timeout(_limit);
        posts.add(jsonDecode(text) as Map<String, Object?>);
        if (posts.length == 1) {
          request.response.write('{"taskId":');
          await request.response.close();
          return;
        }
        return _json(request, {'taskId': 'accepted'});
      }
      expect(request.uri.queryParameters, {'taskId': 'accepted'});
      return _json(request, {
        'taskId': 'accepted',
        'done': true,
        'checked': 2,
        'added': 0,
      });
    });
    final books = ['slow::a', 'fast::a'];
    await expectLater(
      api.library!.refresh(books).timeout(_limit),
      throwsA(isA<FormatException>()),
    );
    books.sort();
    await api.library!.refresh(books).timeout(_limit);
    expect(posts.first['bookKeys'], ['slow::a', 'fast::a']);
    expect(posts[1], posts.first);
    await api.library!.refresh(books).timeout(_limit);
    expect(posts, hasLength(3));
    expect(posts.last['operationId'], isNot(posts.first['operationId']));
  });

  test('追更拒绝串号和缺少完成标志的回包，手动重试仍读原任务', () async {
    var posts = 0;
    var reads = 0;
    final api = await _core((request) async {
      if (request.method == 'POST') {
        await _command(request, '/v1/library/refresh');
        posts++;
        return _json(request, {'taskId': 'expected'});
      }
      expect(request.uri.queryParameters, {'taskId': 'expected'});
      reads++;
      return _json(request, {
        'taskId': reads == 1 ? 'other' : 'expected',
        if (reads != 2) 'done': true,
        'checked': 1,
        'added': 1,
      });
    });
    Future<RefreshReport> check() =>
        api.library!.refresh(['s::a']).timeout(_limit);
    await expectLater(check(), throwsA(isA<FormatException>()));
    await expectLater(check(), throwsA(isA<FormatException>()));
    expect((await check()).added, 1);
    expect((posts, reads), (1, 3));
  });

  test('追更终态须覆盖原书集，串入其他书或漏报时仍能恢复同一任务', () async {
    var posts = 0;
    var reads = 0;
    final api = await _core((request) async {
      if (request.method == 'POST') {
        await _command(request, '/v1/library/refresh');
        posts++;
        return _json(request, {'taskId': 'original'});
      }
      expect(request.uri.queryParameters, {'taskId': 'original'});
      reads++;
      return _json(request, {
        'taskId': 'original',
        'done': true,
        'checked': 1,
        'added': 0,
        'failures': switch (reads) {
          1 => {'other::a': '不在本轮'},
          2 => <String, String>{},
          _ => {'s::b': '来源超时'},
        },
      });
    });
    Future<RefreshReport> check() =>
        api.library!.refresh(['s::a', 's::b']).timeout(_limit);
    await expectLater(check(), throwsA(isA<FormatException>()));
    await expectLater(check(), throwsA(isA<FormatException>()));
    expect((await check()).failures, {'s::b': '来源超时'});
    expect((posts, reads), (1, 3));
  });

  test('追更任务被核心淘汰后结束本轮，下一次主动检查才重建', () async {
    var posts = 0;
    final reads = <String>[];
    final api = await _core((request) async {
      if (request.method == 'POST') {
        await _command(request, '/v1/library/refresh');
        return _json(request, {'taskId': 'task-${++posts}'});
      }
      final id = request.uri.queryParameters['taskId']!;
      reads.add(id);
      if (id == 'task-1') {
        return _json(request, {
          'code': 'INVALID_TARGET',
          'error': '无效的书库操作或目标',
        }, status: 400);
      }
      return _json(request, {
        'taskId': id,
        'done': true,
        'checked': 1,
        'added': 0,
      });
    });
    Future<RefreshReport> check() =>
        api.library!.refresh(['s::a']).timeout(_limit);
    await expectLater(check(), throwsA(isA<HttpException>()));
    expect(posts, 1);
    expect((await check()).checked, 1);
    expect(reads, ['task-1', 'task-2']);
  });

  test('更新列表只读本机记录，同名番外保留版本章键、入口和毫秒时间', () async {
    var reads = 0;
    final api = await _core((request) {
      reads++;
      expect(request.method, 'GET');
      expect(request.uri.path, '/v1/library/updates');
      expect(request.uri.queryParameters, isEmpty);
      return _json(request, {
        'items': [
          for (final edition in ['cn', 'raw'])
            {
              'bookKey': 'fast::a',
              'chapterKey': '$edition:bonus',
              'chapterId': '$edition-51',
              'title': '番外 · 雪',
              'addedAtMs': 1700000000123,
            },
        ],
      });
    });

    final items = await api.library!.updates().timeout(_limit);
    expect(reads, 1);
    expect(
      items.map(
        (u) => (u.bookKey, u.chapterKey, u.chapterId, u.title, u.addedAtMs),
      ),
      [
        ('fast::a', 'cn:bonus', 'cn-51', '番外 · 雪', 1700000000123),
        ('fast::a', 'raw:bonus', 'raw-51', '番外 · 雪', 1700000000123),
      ],
    );
  });

  for (final (mode, revision) in [('autoProgress', 0), ('autoRead', 3)]) {
    test('$mode 只提交打开章节的标记修订 $revision，冲突不换修订重试', () async {
      final writes = <Map<String, Object?>>[];
      var reads = 0;
      final api = await _core((request) async {
        if (request.uri.path == '/v1/books/chapters') {
          reads++;
          expect(request.method, 'GET');
          expect(request.uri.queryParameters, {
            'source': 's',
            'id': 'a',
            'offset': '0',
            'limit': '256',
          });
          return _json(request, {
            'total': 1,
            'detail': {
              'sourceId': 's',
              'bookId': 'a',
              'bookKey': 's::a',
              'catalogRevision': 'catalog-9',
              'stateRevision': 7,
              'chapters': [
                {
                  'id': 'link-51',
                  'editionKey': 'raw',
                  'chapterKey': 'raw:bonus',
                  // Go 在零值时省略该字段，自动读标命令仍须显式回传 0。
                  if (revision != 0) 'markRevision': revision,
                },
              ],
            },
          });
        }
        writes.add(await _command(request, '/v1/library/batch'));
        return _json(request, {
          'code': 'REVISION_CONFLICT',
          'error': '记录已变化，请刷新后重新确认',
        }, status: 409);
      });
      final library = api.library!;
      final detail = (await library.cachedDetail('s', 'a').timeout(_limit))!;
      await expectLater(
        library.mark(detail, [detail.chapters.single], mode).timeout(_limit),
        throwsA(isA<LibraryConflict>()),
      );
      expect(reads, 1);
      expect(writes.single, {
        'action': 'chapters',
        'mode': mode,
        'sourceId': 's',
        'bookId': 'a',
        'catalogRevision': 'catalog-9',
        'stateRevision': 7,
        'editionKey': 'raw',
        'chapterKeys': ['raw:bonus'],
        'markRevision': revision,
        'allMatching': false,
      });
    });
  }

  test('目录续页绑定目录与状态修订，跨页下载只提交一次带版本和章节键的批次', () async {
    final pages = <Map<String, String>>[];
    final writes = <Map<String, Object?>>[];
    final api = await _core((request) async {
      if (request.uri.path == '/v1/books/chapters') {
        return _json(request, {
          'total': 257,
          'detail': {
            'sourceId': 's',
            'bookId': 'a',
            'bookKey': 's::a',
            'catalogRevision': 'catalog-9',
            'stateRevision': 7,
            'chapters': [
              for (final i in _page(request, pages))
                {
                  'id': 'link-$i',
                  'index': i,
                  'chapterKey': 'key-$i',
                  'editionKey': 'ed-1',
                  'bookmarked': i == 0 || i == 256,
                },
            ],
          },
        });
      }
      writes.add(await _command(request, '/v1/library/batch'));
      await _json(request, {'ok': true});
    });
    final library = api.library!;
    final detail = (await library.cachedDetail('s', 'a').timeout(_limit))!;
    const book = {'source': 's', 'id': 'a', 'limit': '256'};
    expect(pages, [
      {...book, 'offset': '0'},
      {
        ...book,
        'offset': '256',
        'catalogRevision': 'catalog-9',
        'stateRevision': '7',
      },
    ]);
    expect(detail.chapters, hasLength(257));
    await library
        .mark(
          detail,
          detail.chapters.where((c) => c.bookmarked).toList(),
          'download',
          filters: {'bookmarked'},
          allMatching: true,
        )
        .timeout(_limit);
    expect(writes.single, {
      'action': 'chapters',
      'mode': 'download',
      'sourceId': 's',
      'bookId': 'a',
      'catalogRevision': 'catalog-9',
      'stateRevision': 7,
      'editionKey': 'ed-1',
      'chapterKeys': ['key-0', 'key-256'],
      'filters': ['bookmarked'],
      'allMatching': true,
    });
  });
}
