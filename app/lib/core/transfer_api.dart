import 'package:flutter/services.dart';

typedef ExchangeFile = ({String fileId, String title, String format});

/// 仅传递本次系统选择器创建的短期句柄。大文件不会经平台通道复制到 Dart 堆。
abstract interface class TransferApi {
  Future<Map<String, Object?>> request(
    String path, [
    Map<String, Object?>? body,
  ]);
  Future<ExchangeFile?> pick(String kind);
  Future<bool> save(String fileId, String fileName);
  Future<void> discard(String fileId);
}

class DocumentTransfer implements TransferApi {
  const DocumentTransfer(this._send);

  final Future<Map<String, Object?>> Function(String, Map<String, Object?>?)
  _send;
  static const _channel = MethodChannel('app.jovecomic.app/storage');
  static final _handle = RegExp(r'^[0-9a-f]{32}$');
  static const _read = {'/v1/local/books', '/v1/migration/books'};
  static const _write = {
    '/v1/local/import',
    '/v1/local/export',
    '/v1/migration/preview',
    '/v1/migration/apply',
    '/v1/migration/match',
    '/v1/migration/merge',
  };

  @override
  Future<Map<String, Object?>> request(
    String path, [
    Map<String, Object?>? body,
  ]) {
    if (!(body == null ? _read : _write).contains(path)) {
      throw ArgumentError.value(path, 'path', '不支持的文件操作');
    }
    return _send(path, body);
  }

  @override
  Future<ExchangeFile?> pick(String kind) async {
    if (!const {'comic', 'folder', 'migration'}.contains(kind)) {
      throw ArgumentError.value(kind, 'kind');
    }
    final data = await _channel.invokeMapMethod<String, Object?>(
      'pickExchangeFile',
      {'kind': kind},
    );
    if (data == null) return null;
    final id = data['fileId'];
    final title = data['title'];
    final format = data['format'];
    if (id is! String || !_handle.hasMatch(id)) {
      throw const FormatException('未能取得本机文档，请重新选择');
    }
    if (title is! String ||
        format is! String ||
        !(kind == 'migration'
            ? format == 'migration'
            : const {'zip', 'cbz', 'epub'}.contains(format))) {
      await discard(id);
      throw const FormatException('文档格式无法识别');
    }
    return (fileId: id, title: title, format: format);
  }

  @override
  Future<bool> save(String fileId, String fileName) async {
    if (!_handle.hasMatch(fileId)) throw const FormatException('导出文件已失效');
    return await _channel.invokeMethod<bool>('saveExchangeFile', {
          'fileId': fileId,
          'fileName': fileName,
        }) ??
        false;
  }

  @override
  Future<void> discard(String fileId) async {
    if (!_handle.hasMatch(fileId)) return;
    await _channel.invokeMethod<void>('discardExchangeFile', {
      'fileId': fileId,
    });
  }
}
