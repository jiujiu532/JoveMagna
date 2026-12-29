import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jovecomic_app/core/transfer_api.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('app.jovecomic.app/storage');
  const id = '0123456789abcdef0123456789abcdef';
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  test('文档交接只传句柄，取消不抛错，格式不匹配释放句柄', () async {
    final calls = <MethodCall>[];
    final transfer = DocumentTransfer((_, _) async => fail('不应调用回环'));
    Object? reply;
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return switch (call.method) {
        'pickExchangeFile' => reply,
        'saveExchangeFile' => true,
        'discardExchangeFile' => null,
        _ => fail('未知的交接方法'),
      };
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    expect(await transfer.pick('comic'), isNull);
    expect(calls.single.arguments, {'kind': 'comic'});
    reply = {'title': '样书', 'fileId': id, 'format': 'cbz'};
    expect(await transfer.pick('folder'), (
      title: '样书',
      fileId: id,
      format: 'cbz',
    ));
    expect(await transfer.save(id, '样书.cbz'), isTrue);
    expect(calls.last.arguments, {'fileId': id, 'fileName': '样书.cbz'});
    await expectLater(transfer.pick('migration'), throwsFormatException);
    expect(calls.last.method, 'discardExchangeFile');
    expect(calls.last.arguments, {'fileId': id});
    for (final invalid in ['../$id', id.toUpperCase(), '$id\n', '$id/1']) {
      reply = {'title': '样书', 'fileId': invalid, 'format': 'cbz'};
      final before = calls.length;
      await expectLater(transfer.pick('comic'), throwsFormatException);
      await expectLater(
        transfer.save(invalid, '样书.cbz'),
        throwsFormatException,
      );
      await transfer.discard(invalid);
      expect(calls.length, before + 1);
    }
  });

  test('文档请求限制读写方向，不允许调用其他核心接口', () async {
    final paths = <String>[];
    final transfer = DocumentTransfer((path, body) async {
      paths.add(path);
      return {};
    });
    await transfer.request('/v1/local/books');
    await transfer.request('/v1/migration/preview', {'fileId': id});
    expect(() => transfer.request('/v1/migration/apply'), throwsArgumentError);
    expect(() => transfer.request('/v1/local/books', {}), throwsArgumentError);
    expect(() => transfer.request('/v1/settings', {}), throwsArgumentError);
    expect(paths, ['/v1/local/books', '/v1/migration/preview']);
  });
}
