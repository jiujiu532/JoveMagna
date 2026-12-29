import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:jovecomic_app/core/privacy_controller.dart';
import 'package:material_ui/material_ui.dart';

import 'local_books_fixture.dart';

const _books = '/v1/local/books';
const _import = '/v1/local/import';
const _export = '/v1/local/export';
const _chapters = [
  {'id': '02', 'title': '第二话'},
  {'id': '08', 'title': '第八话'},
];
const _offline = {
  'bookKey': 'JM::456',
  'sourceId': 'JM',
  'bookId': '456',
  'title': '海边的灯塔',
  'chapters': _chapters,
};
const _imported = {
  'bookKey': 'local::book',
  'bookId': 'book',
  'title': '旅途',
  'chapterCount': 1,
  'pageCount': 42,
  'duplicate': false,
};

TransferFixture _fixture() {
  final api = TransferFixture();
  api.responses[_books] = () => {
    'items': [_offline],
  };
  api.responses[_import] = () => _imported;
  api.responses[_export] = () => {
    'fileId': 'out',
    'title': '海边的灯塔',
    'chapterCount': api.requests.last.$2?['chapterId'] == '' ? 2 : 1,
    'pageCount': 80,
  };
  return api;
}

void main() {
  testWidgets('空列表能导入文件和图片目录，保留格式和句柄，重复导入可打开原书', (tester) async {
    final api = _fixture();
    api.responses[_books] = () => {'items': []};
    await api.mount(tester);
    expect(find.textContaining('还没有离线作品'), findsOneWidget);
    await tapTransfer(tester, '选择文件');
    expect(api.requests, [(_books, null)]);
    expect(api.discarded, isEmpty);
    api.file = (fileId: 'doc', title: '旅途', format: 'epub');
    await tapTransfer(tester, '选择文件');
    expect(api.requests[1].$1, _import);
    expect(api.requests[1].$2, {
      'fileId': 'doc',
      'title': '旅途',
      'format': 'epub',
    });
    expect(api.requests.last, (_books, null));
    expect(api.changes, 1);
    expect(find.textContaining('已导入，1 话，共 42 页'), findsOneWidget);
    await tapTransfer(tester, '打开作品');
    api.file = (fileId: 'folder', title: '相册', format: 'zip');
    api.responses[_import] = () => {..._imported, 'duplicate': true};
    await tapTransfer(tester, '图片目录');
    expect(api.picks, ['comic', 'comic', 'folder']);
    expect(api.requests[3].$2, {
      'fileId': 'folder',
      'title': '相册',
      'format': 'zip',
    });
    expect(api.discarded, ['doc', 'folder']);
    expect(find.textContaining('已存在'), findsOneWidget);
    await tapTransfer(tester, '打开作品');
    expect(api.opened, [('local', 'book'), ('local', 'book')]);
  });

  testWidgets('读取失败允许重试，坏包不刷新旧书且释放临时文件', (tester) async {
    final api = _fixture();
    api.responses[_books] = () => throw StateError('读取失败');
    await api.mount(tester);
    api.responses[_books] = () => {
      'items': [_offline],
    };
    await tapTransfer(tester, '重新加载');
    api.file = (fileId: 'broken', title: '坏包', format: 'cbz');
    api.responses[_import] = () => throw const FormatException();
    await tapTransfer(tester, '选择文件');
    expect(api.discarded, ['broken']);
    expect(api.changes, 0);
    expect(find.textContaining('导入失败'), findsOneWidget);
    await tapTransfer(tester, '海边的灯塔');
    expect(api.opened, [('JM', '456')]);
  });

  testWidgets('单章用确切 ID，整书用空 ID，取消保存和另存失败均回收导出文件', (tester) async {
    final api = _fixture();
    await api.mount(tester);
    await tapTransfer(tester, '导出');
    await tapTransfer(tester, '第八话');
    expect(api.requests.last.$1, _export);
    expect(api.requests.last.$2, {'bookKey': 'JM::456', 'chapterId': '08'});
    expect(api.saves.single, ('out', '海边的灯塔 - 第八话.cbz'));
    expect(find.textContaining('已保存 CBZ'), findsOneWidget);
    api.saveResult = false;
    await tapTransfer(tester, '导出');
    await tapTransfer(tester, '导出整书');
    expect(api.requests.last.$2, {
      'bookKey': 'JM::456',
      'chapterId': '',
      'chapterIds': ['02', '08'],
    });
    expect(api.saves.last, ('out', '海边的灯塔.cbz'));
    expect(find.text('已取消保存'), findsOneWidget);
    api.saveFails = true;
    await tapTransfer(tester, '导出');
    await tapTransfer(tester, '第二话');
    expect(find.textContaining('导出失败'), findsOneWidget);
    expect(api.discarded, ['out', 'out', 'out']);
    expect(api.changes, 0);
  });

  testWidgets('窄屏深色大字按标题筛选长目录，单章标题安全另存', (tester) async {
    final api = _fixture();
    api.responses[_books] = () => {
      'items': [
        {
          ..._offline,
          'chapters': [
            for (var i = 1; i <= 100; i++) {'id': 'c$i', 'title': '夜航第 $i 话'},
          ],
        },
      ],
    };
    api.responses[_export] = () => {
      'fileId': 'single',
      'title': '海边:夜航/第88话.CBZ',
      'chapterCount': 1,
      'pageCount': 8,
    };
    await api.mount(
      tester,
      size: const Size(320, 640),
      scale: 2,
      brightness: Brightness.dark,
    );
    await tapTransfer(tester, '导出');
    await tester.enterText(find.byType(TextField), '88');
    await tester.pumpAndSettle();
    expect(find.text('导出整书'), findsNothing);
    await tapTransfer(tester, '夜航第 88 话');
    expect(api.requests.last.$2?['chapterId'], 'c88');
    expect(api.saves.single, ('single', '海边_夜航_第88话.cbz'));
    expect(tester.takeException(), isNull);
  });

  testWidgets('导入进行中拒绝重复操作，退出页面后仍通知书架并清理文件', (tester) async {
    final api = _fixture()..file = (fileId: 'late', title: '旅途', format: 'zip');
    final result = Completer<Data>();
    api.responses[_import] = () => result.future;
    await api.mount(tester);
    await tapTransfer(tester, '选择文件');
    await tapTransfer(tester, '图片目录');
    expect(api.picks, ['comic']);
    await tester.pumpWidget(const SizedBox());
    result.complete(_imported);
    await tester.pumpAndSettle();
    expect(api.changes, 1);
    expect(api.discarded, ['late']);
    expect(tester.takeException(), isNull);
  });

  testWidgets('单章导出回包数量异常时拒绝保存并回收临时文件', (tester) async {
    final api = _fixture();
    api.responses[_export] = () => {
      'fileId': 'unexpected',
      'title': '错误的导出范围',
      'chapterCount': 2,
      'pageCount': 120,
    };
    await api.mount(tester);
    await tapTransfer(tester, '导出');
    await tapTransfer(tester, '第二话');
    expect(api.saves, isEmpty);
    expect(api.discarded, ['unexpected']);
    expect(find.textContaining('导出失败'), findsOneWidget);
  });

  testWidgets('打包期间离开前台不再弹出系统窗口，整书少章也不得交付', (tester) async {
    final api = _fixture();
    final controller = PrivacyController(api);
    addTearDown(controller.dispose);
    await controller.initialize();
    final result = Completer<Data>();
    api.responses[_export] = () => result.future;
    await api.mount(tester);
    await tapTransfer(tester, '导出');
    await tapTransfer(tester, '导出整书');
    controller.setForeground(false);
    result.complete({'fileId': 'private', 'chapterCount': 2, 'pageCount': 8});
    await tester.pumpAndSettle();
    expect(api.saves, isEmpty);
    expect(api.discarded, ['private']);
    controller.setForeground(true);
    api.responses[_export] = () => {
      'fileId': 'missing',
      'chapterCount': 1,
      'pageCount': 5,
    };
    await tapTransfer(tester, '导出');
    await tapTransfer(tester, '导出整书');
    expect(api.saves, isEmpty);
    expect(api.discarded, ['private', 'missing']);
  });

  testWidgets('打包后页面已退出，不再打开另存窗口，仍回收生成的 CBZ', (tester) async {
    final api = _fixture();
    final result = Completer<Data>();
    api.responses[_export] = () => result.future;
    await api.mount(tester);
    await tapTransfer(tester, '导出');
    await tapTransfer(tester, '导出整书');
    await tester.pumpWidget(const SizedBox());
    result.complete({'fileId': 'late'});
    await tester.pumpAndSettle();
    expect(api.saves, isEmpty);
    expect(api.discarded, ['late']);
    expect(tester.takeException(), isNull);
  });
}
