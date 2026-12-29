import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:jovecomic_app/core/models.dart';
import 'package:material_ui/material_ui.dart';

import 'local_books_fixture.dart';

const _books = '/v1/migration/books';
const _preview = '/v1/migration/preview';
const _apply = '/v1/migration/apply';
const _match = '/v1/migration/match';
const _merge = '/v1/migration/merge';
const _book = {
  'id': 'unmapped-1',
  'title': '夜航日记',
  'sourceName': '未知来源 · 42',
  'chapters': 9,
  'read': 2,
  'bookmarks': 1,
  'categories': ['旅行', '短篇'],
};
final _backup = {
  'previewId': 'preview-1',
  'total': 2,
  'added': 1,
  'duplicates': 1,
  'unknown': 2,
  'items': [
    _book,
    {..._book, 'id': 'old', 'title': '旧书', 'categories': <String>[]},
  ],
};
const _matchData = {
  'previewId': 'match-1',
  'matched': 1,
  'missing': 1,
  'conflicts': 2,
  'read': 1,
  'bookmarks': 1,
  'items': [
    {'title': '第九话', 'targetTitle': '夜航 9', 'status': 'matched'},
    {'title': '番外', 'targetTitle': '', 'status': 'missing'},
    {'title': '第五话', 'targetTitle': '', 'status': 'conflict'},
    {'title': '第六话', 'targetTitle': '', 'status': 'duplicate'},
  ],
};
const _target = ShelfEntry(
  bookKey: 'local::target',
  bookId: 'target',
  sourceId: 'local',
  title: '夜航日记',
  coverUrl: '',
  defaultMode: ReadingMode.paged,
);

TransferFixture _fixture() {
  final api = TransferFixture()
    ..file = (fileId: 'backup', title: '迁移.tachibk', format: 'migration');
  api.responses[_books] = () => {
    'items': [_book],
  };
  api.responses[_preview] = () => _backup;
  api.responses[_apply] = () => {'added': 1, 'duplicates': 1};
  api.responses[_match] = () => _matchData;
  api.responses[_merge] = () => {'read': 1, 'bookmarks': 1, 'matched': 1};
  return api;
}

void main() {
  testWidgets('选择器或预览取消均不迁入，确认后只用当前预览标识并刷新缺源记录', (tester) async {
    final api = _fixture();
    api.responses[_books] = () => {
      'items': api.changes == 0 ? [] : [_book],
    };
    await api.mount(tester, migration: true);
    expect(find.textContaining('还没有迁入作品'), findsOneWidget);
    final file = api.file;
    api.file = null;
    await tapTransfer(tester, '选择备份');
    expect(api.requests, [(_books, null)]);
    api.file = file;
    await tapTransfer(tester, '选择备份');
    expect(api.picks, ['migration', 'migration']);
    expect(api.requests.last.$1, _preview);
    expect(api.requests.last.$2, {'fileId': 'backup'});
    expect(find.textContaining('新增 1 · 重复 1 · 来源待关联 2'), findsOneWidget);
    expect(find.textContaining('旅行、短篇'), findsOneWidget);
    await tapTransfer(tester, '取消');
    expect(api.discarded, ['backup']);
    expect(api.changes, 0);
    expect(api.requests.length, 2);
    api.responses[_preview] = () => {..._backup, 'previewId': 'updated'};
    await tapTransfer(tester, '选择备份');
    await tapTransfer(tester, '确认迁入');
    expect(api.requests[3].$1, _apply);
    expect(api.requests[3].$2, {'previewId': 'updated'});
    expect(api.requests.last, (_books, null));
    expect(api.discarded, ['backup', 'backup']);
    expect(api.changes, 1);
    expect(find.textContaining('已迁入 1 本，跳过重复 1 本'), findsOneWidget);
    expect(find.textContaining('未知来源 · 42'), findsOneWidget);
    expect(find.text('打开作品'), findsNothing);
  });

  testWidgets('没有新增项、空备份和损坏的预览均不可提交，失败可重新选择', (tester) async {
    final api = _fixture();
    await api.mount(tester, migration: true);
    api.responses[_preview] = () => {..._backup, 'added': 0, 'duplicates': 2};
    await tapTransfer(tester, '选择备份');
    expect(find.textContaining('无需重复添加'), findsOneWidget);
    expect(find.text('确认迁入'), findsNothing);
    await tapTransfer(tester, '返回');
    api.responses[_preview] = () => {
      'items': [],
      'total': 0,
      'unknown': 0,
      'added': 0,
      'duplicates': 0,
    };
    await tapTransfer(tester, '选择备份');
    expect(find.textContaining('备份中没有作品'), findsOneWidget);
    await tapTransfer(tester, '返回');
    api.responses[_preview] = () => {..._backup, 'previewId': ''};
    await tapTransfer(tester, '选择备份');
    expect(find.textContaining('无法预览'), findsOneWidget);
    expect(api.discarded, ['backup', 'backup', 'backup']);
    expect(api.requests.any((entry) => entry.$1 == _apply), isFalse);
    expect(api.changes, 0);
  });

  testWidgets('关联缺源记录显示逐章差异，取消零合并，确认后只打开目标作品', (tester) async {
    final api = _fixture();
    await api.saveToShelf(_target);
    await api.mount(tester, migration: true);
    await tapTransfer(tester, '关联');
    await tapTransfer(tester, '本地漫画 · target');
    expect(api.requests.last.$1, _match);
    expect(api.requests.last.$2, {
      'id': 'unmapped-1',
      'targetBookKey': 'local::target',
    });
    expect(find.textContaining('匹配 1 · 缺失 1 · 冲突 2（含重复 1）'), findsOneWidget);
    expect(find.text('重复'), findsOneWidget);
    expect(find.text('已匹配 · 夜航 9'), findsOneWidget);
    expect(find.text('缺失'), findsOneWidget);
    expect(find.text('冲突'), findsOneWidget);
    await tapTransfer(tester, '取消');
    expect(api.changes, 0);
    expect(api.requests.last.$1, _match);
    await tapTransfer(tester, '关联');
    await tapTransfer(tester, '本地漫画 · target');
    await tapTransfer(tester, '确认合并');
    expect(api.requests[3].$1, _merge);
    expect(api.requests[3].$2, {'previewId': 'match-1'});
    expect(api.changes, 1);
    expect(find.textContaining('已读 1，书签 1'), findsOneWidget);
    await tapTransfer(tester, '打开作品');
    expect(api.opened.single, ('local', 'target'));
    expect(api.discarded, isEmpty);
  });

  testWidgets('书架换源按键区分同名原书与目标，窄屏大字和旋转后仍可确认', (tester) async {
    final api = _fixture();
    await api.saveToShelf(_target);
    await api.saveToShelf(
      _target.copyWith(bookKey: 'JM::origin', sourceId: 'JM', bookId: 'origin'),
    );
    await api.mount(
      tester,
      migration: true,
      size: const Size(320, 640),
      scale: 2,
      brightness: Brightness.dark,
    );
    await tapTransfer(tester, '书架换源');
    await tapTransfer(tester, 'JM · origin');
    expect(find.text('JM · origin'), findsNothing);
    await tapTransfer(tester, '本地漫画 · target');
    expect(api.requests.last.$2, {
      'fromBookKey': 'JM::origin',
      'targetBookKey': 'local::target',
    });
    expect(find.textContaining('原书　夜航日记（JM）'), findsOneWidget);
    tester.view.physicalSize = const Size(640, 320);
    await tester.pumpAndSettle();
    await tapTransfer(tester, '确认合并');
    expect(api.changes, 1);
    expect(api.picks, isEmpty);
    expect(api.requests[2].$2, {'previewId': 'match-1'});
    expect(tester.takeException(), isNull);
  });

  testWidgets('列表错误可重试，空书架或零匹配时不提交', (tester) async {
    final api = _fixture();
    api.responses[_books] = () => throw StateError('离线列表读取失败');
    await api.mount(tester, migration: true);
    api.responses[_books] = () => {
      'items': [_book],
    };
    await tapTransfer(tester, '重新加载');
    await tapTransfer(tester, '书架换源');
    expect(find.textContaining('换源需要两个版本'), findsOneWidget);
    await tapTransfer(tester, '关联');
    expect(find.textContaining('请先把目标作品加入书架'), findsOneWidget);
    expect(api.requests.length, 2);
    await api.saveToShelf(_target);
    api.responses[_match] = () => {
      ..._matchData,
      'matched': 0,
      'missing': 0,
      'conflicts': 0,
      'read': 0,
      'bookmarks': 0,
      'items': [],
    };
    await tapTransfer(tester, '关联');
    await tapTransfer(tester, '本地漫画 · target');
    expect(find.textContaining('没有可合并的章节'), findsOneWidget);
    expect(find.text('确认合并'), findsNothing);
    await tapTransfer(tester, '返回');
    expect(api.requests.last.$1, _match);
    expect(api.changes, 0);
  });

  testWidgets('预览统计与明细不符时禁止迁入或合并，可打开目标更新目录', (tester) async {
    final api = _fixture();
    await api.saveToShelf(_target);
    api.responses[_preview] = () => {
      ..._backup,
      'items': [_book],
    };
    api.responses[_match] = () => {..._matchData, 'conflicts': 0};
    await api.mount(tester, migration: true);
    await tapTransfer(tester, '选择备份');
    expect(find.textContaining('无法预览'), findsOneWidget);
    expect(api.discarded, ['backup']);
    await tapTransfer(tester, '关联');
    await tapTransfer(tester, '本地漫画 · target');
    expect(find.textContaining('无法匹配'), findsOneWidget);
    await tapTransfer(tester, '打开作品');
    expect(api.opened.single, ('local', 'target'));
    expect(api.requests.map((entry) => entry.$1), [_books, _preview, _match]);
    expect(api.changes, 0);
  });

  testWidgets('确认回执失败可重选，不自动重放。写入成功后刷新失败保留成功信息', (tester) async {
    final api = _fixture();
    api.responses[_apply] = () => throw StateError('预览失效');
    await api.mount(tester, migration: true);
    await tapTransfer(tester, '选择备份');
    await tapTransfer(tester, '确认迁入');
    expect(find.textContaining('迁入未能确认'), findsOneWidget);
    expect(api.discarded, ['backup']);
    expect(api.changes, 0);
    api.responses[_apply] = () => {'added': 1, 'duplicates': 1};
    api.refreshFails = true;
    await tapTransfer(tester, '选择备份');
    await tapTransfer(tester, '确认迁入');
    expect(find.textContaining('已迁入 1 本，跳过重复 1 本。书架刷新失败'), findsOneWidget);
    expect(api.requests.where((entry) => entry.$1 == _apply).length, 2);
  });

  testWidgets('迁入提交中退出页面，迟到回包仍刷新书架并回收备份', (tester) async {
    final api = _fixture();
    final result = Completer<Data>();
    api.responses[_apply] = () => result.future;
    await api.mount(tester, migration: true);
    await tapTransfer(tester, '选择备份');
    await tapTransfer(tester, '确认迁入');
    await tapTransfer(tester, '选择备份');
    expect(api.picks, ['migration']);
    await tester.pumpWidget(const SizedBox());
    result.complete({'added': 1, 'duplicates': 1});
    await tester.pumpAndSettle();
    expect(api.changes, 1);
    expect(api.discarded, ['backup']);
    expect(tester.takeException(), isNull);
  });
}
