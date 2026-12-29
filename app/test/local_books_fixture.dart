import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:jovecomic_app/core/core_api.dart';
import 'package:jovecomic_app/core/theme.dart';
import 'package:jovecomic_app/ui/local_books_page.dart';
import 'package:jovecomic_app/ui/migration_page.dart';
import 'package:material_ui/material_ui.dart';

import 'fake_core_api.dart';

typedef Data = Map<String, Object?>;

class TransferFixture extends FakeCoreApi implements TransferApi {
  final responses = <String, FutureOr<Data> Function()>{};
  final requests = <(String, Data?)>[];
  final picks = <String>[];
  final discarded = <String>[];
  final saves = <(String, String)>[];
  final opened = <(String, String)>[];
  int changes = 0;
  ExchangeFile? file;
  bool saveResult = true;
  bool saveFails = false;
  bool refreshFails = false;

  @override
  Future<ExchangeFile?> pick(String kind) async {
    picks.add(kind);
    return file;
  }

  @override
  Future<Data> request(String path, [Data? body]) async {
    requests.add((path, body));
    return responses[path]!();
  }

  @override
  Future<bool> save(String fileId, String fileName) async {
    saves.add((fileId, fileName));
    if (saveFails) throw StateError('模拟存储错误');
    return saveResult;
  }

  @override
  Future<void> discard(String fileId) async => discarded.add(fileId);

  Future<void> changed() async {
    changes++;
    if (refreshFails) throw StateError('模拟书架刷新失败');
  }

  void open(String source, String id) => opened.add((source, id));

  Future<void> mount(
    WidgetTester tester, {
    bool migration = false,
    Size size = const Size(400, 800),
    double scale = 1,
    Brightness brightness = Brightness.light,
  }) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildJoveTheme(brightness: brightness),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(
            textScaler: TextScaler.linear(scale),
            disableAnimations: scale > 1,
          ),
          child: child!,
        ),
        home: migration
            ? MigrationPage(
                transfer: this,
                api: this,
                onChanged: changed,
                onOpen: open,
              )
            : LocalBooksPage(
                transfer: this,
                api: this,
                onChanged: changed,
                onOpen: (source, id, title) => open(source, id),
              ),
      ),
    );
    await tester.pumpAndSettle();
  }
}

Future<void> tapTransfer(WidgetTester tester, String label) async {
  final finder = find.text(label);
  if (finder.evaluate().isEmpty) {
    await tester.scrollUntilVisible(
      finder,
      180,
      scrollable: find.byType(Scrollable).last,
    );
  }
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  await tester.tap(finder);
  await tester.pumpAndSettle();
}
