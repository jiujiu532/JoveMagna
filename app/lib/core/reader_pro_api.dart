part of 'core_api.dart';

/// 0.7.0 专业阅读器扩展协议（`readerProV1` 能力协商后暴露）：
/// 覆盖单书独立阅读偏好、自定义本地封面与单图原图收藏夹。
abstract interface class ReaderProApi {
  Future<BookReaderPrefs?> getBookPrefs(String sourceId, String bookId);

  Future<BookReaderPrefs?> saveBookPrefs(
    String sourceId,
    String bookId,
    BookReaderPrefs prefs, {
    bool reset = false,
    bool clearCustomCover = false,
  });

  Future<BookReaderPrefs> setCustomCover(
    String sourceId,
    String bookId,
    Uint8List bytes,
  );

  Future<BookReaderPrefs?> clearCustomCover(String sourceId, String bookId);

  Future<({List<ImageFavorite> items, int totalBytes})> listImageFavorites({
    String bookKey = '',
  });

  Future<Uint8List> fetchImageFavoriteBytes(String id);

  Future<ImageFavorite> addImageFavorite({
    required ImageFavorite draft,
    Uint8List? imageBytes,
  });

  Future<void> deleteImageFavorite(String id);
}

class _LoopbackReaderPro implements ReaderProApi {
  const _LoopbackReaderPro(this._api);

  final LoopbackCoreApi _api;

  @override
  Future<BookReaderPrefs?> getBookPrefs(String sourceId, String bookId) async {
    final data = await _api._jsonRequest(
      'GET',
      '/v1/books/prefs',
      query: <String, String>{'source': sourceId, 'id': bookId},
    );
    return _decodeNullablePrefs(data);
  }

  @override
  Future<BookReaderPrefs?> saveBookPrefs(
    String sourceId,
    String bookId,
    BookReaderPrefs prefs, {
    bool reset = false,
    bool clearCustomCover = false,
  }) async {
    // 旧版核心严格校验字段，扁平和嵌套请求必须一起降级。
    final prefsJson = prefs.toJson(includeLayout: _api.supportsReaderLayout);
    final data = await _api._jsonRequest(
      'PUT',
      '/v1/books/prefs',
      query: <String, String>{'source': sourceId, 'id': bookId},
      body: <String, Object?>{
        'sourceId': sourceId,
        'bookId': bookId,
        ...prefsJson,
        'prefs': prefsJson,
        'reset': reset,
        'clearCustomCover': clearCustomCover,
      },
    );
    return _decodeNullablePrefs(data);
  }

  @override
  Future<BookReaderPrefs> setCustomCover(
    String sourceId,
    String bookId,
    Uint8List bytes,
  ) async {
    if (bytes.isEmpty || bytes.length > 16 * 1024 * 1024) {
      throw const FormatException('自定义封面图片为空或超出 16 MiB 大小上限');
    }
    final req = await _api._client.openUrl(
      'POST',
      _api._uri('/v1/books/custom-cover', <String, String>{
        'source': sourceId,
        'id': bookId,
      }),
    );
    req.followRedirects = false;
    req.headers.set('X-Jove-Token', _api.endpoint.token);
    req.headers.contentType = ContentType.parse(_detectImageMime(bytes));
    req.contentLength = bytes.length;
    req.add(bytes);
    final res = await req.close();
    final rawText = await utf8.decoder.bind(res).join();
    if (res.statusCode < 200 || res.statusCode >= 300) {
      var message = '设置本书封面失败 (${res.statusCode})';
      try {
        final errObj = jsonDecode(rawText);
        if (errObj is Map && errObj['error'] != null) {
          message = errObj['error'].toString();
        }
      } on FormatException {
        // 忽略非 JSON 错误体。
      }
      throw _CoreHttpError(message, res.statusCode);
    }
    if (rawText.trim().isEmpty) {
      return BookReaderPrefs(bookKey: '$sourceId::$bookId');
    }
    final decoded = jsonDecode(rawText);
    if (decoded is! Map) {
      throw const FormatException('自定义封面返回格式异常');
    }
    final map = decoded.cast<String, Object?>();
    return _decodeNullablePrefs(map) ??
        BookReaderPrefs(bookKey: '$sourceId::$bookId');
  }

  @override
  Future<BookReaderPrefs?> clearCustomCover(
    String sourceId,
    String bookId,
  ) async {
    final data = await _api._jsonRequest(
      'DELETE',
      '/v1/books/custom-cover',
      query: <String, String>{'source': sourceId, 'id': bookId},
    );
    return _decodeNullablePrefs(data);
  }

  @override
  Future<({List<ImageFavorite> items, int totalBytes})> listImageFavorites({
    String bookKey = '',
  }) async {
    final trimmed = bookKey.trim();
    final data = await _api._jsonRequest(
      'GET',
      '/v1/image-favorites',
      query: trimmed.isEmpty ? null : <String, String>{'bookKey': trimmed},
    );
    final rawList = data['items'];
    final items = rawList is List
        ? rawList
              .whereType<Map<Object?, Object?>>()
              .map((m) => ImageFavorite.fromJson(m.cast<String, Object?>()))
              .toList()
        : const <ImageFavorite>[];
    final totalBytes =
        (data['totalBytes'] as num?)?.toInt() ??
        items.fold<int>(0, (sum, item) => sum + item.byteSize);
    return (items: items, totalBytes: totalBytes);
  }

  @override
  Future<Uint8List> fetchImageFavoriteBytes(String id) {
    if (id.trim().isEmpty) {
      throw const FormatException('无效的图片收藏标识');
    }
    return _api._bytesRequest('/v1/image-favorites/raw', <String, String>{
      'id': id,
    });
  }

  @override
  Future<ImageFavorite> addImageFavorite({
    required ImageFavorite draft,
    Uint8List? imageBytes,
  }) async {
    final data = await _api._jsonRequest(
      'POST',
      '/v1/image-favorites',
      body: <String, Object?>{
        ...draft.toJson(),
        if (imageBytes != null && imageBytes.isNotEmpty)
          'imageBase64': base64Encode(imageBytes),
      },
    );
    if (data['item'] is Map) {
      return ImageFavorite.fromJson(
        (data['item']! as Map).cast<String, Object?>(),
      );
    }
    if (data['favorite'] is Map) {
      return ImageFavorite.fromJson(
        (data['favorite']! as Map).cast<String, Object?>(),
      );
    }
    return ImageFavorite.fromJson(data);
  }

  @override
  Future<void> deleteImageFavorite(String id) async {
    if (id.trim().isEmpty) {
      throw const FormatException('无效的图片收藏标识');
    }
    await _api._jsonRequest(
      'DELETE',
      '/v1/image-favorites',
      query: <String, String>{'id': id},
    );
  }

  static BookReaderPrefs? _decodeNullablePrefs(Map<String, Object?> data) {
    if (data.isEmpty) return null;
    if (data.containsKey('prefs')) {
      final raw = data['prefs'];
      if (raw == null) return null;
      if (raw is Map) {
        return BookReaderPrefs.fromJson(raw.cast<String, Object?>());
      }
      return null;
    }
    return BookReaderPrefs.fromJson(data);
  }

  static String _detectImageMime(Uint8List bytes) {
    if (bytes.length >= 8 &&
        bytes[0] == 0x89 &&
        bytes[1] == 0x50 &&
        bytes[2] == 0x4E &&
        bytes[3] == 0x47) {
      return 'image/png';
    }
    if (bytes.length >= 3 &&
        bytes[0] == 0xFF &&
        bytes[1] == 0xD8 &&
        bytes[2] == 0xFF) {
      return 'image/jpeg';
    }
    if (bytes.length >= 12 &&
        bytes[0] == 0x52 &&
        bytes[1] == 0x49 &&
        bytes[2] == 0x46 &&
        bytes[3] == 0x46 &&
        bytes[8] == 0x57 &&
        bytes[9] == 0x45 &&
        bytes[10] == 0x42 &&
        bytes[11] == 0x50) {
      return 'image/webp';
    }
    return 'application/octet-stream';
  }
}
