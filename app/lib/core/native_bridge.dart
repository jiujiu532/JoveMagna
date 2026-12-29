import 'dart:convert';
import 'dart:ffi' as ffi;
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

typedef _StartNative = ffi.Pointer<ffi.Uint8> Function(ffi.Pointer<ffi.Uint8>);
typedef _StartDart = ffi.Pointer<ffi.Uint8> Function(ffi.Pointer<ffi.Uint8>);
typedef _StopNative = ffi.Void Function();
typedef _StopDart = void Function();
typedef _AllocNative = ffi.Pointer<ffi.Uint8> Function(ffi.Int32);
typedef _AllocDart = ffi.Pointer<ffi.Uint8> Function(int);
typedef _FreeNative = ffi.Void Function(ffi.Pointer<ffi.Uint8>);
typedef _FreeDart = void Function(ffi.Pointer<ffi.Uint8>);

@immutable
class CoreEndpoint {
  const CoreEndpoint({required this.addr, required this.token});

  final String addr;
  final String token;
}

/// 进程内加载 `libjovecomic_core.so`（Android）并启动受随机令牌保护的 127.0.0.1 回环服务。
/// 仅依赖 Dart SDK `dart:ffi`，无需任何第三方插件或外部电脑服务。
class NativeCoreBridge {
  static const MethodChannel _storageChannel = MethodChannel(
    'app.jovecomic.app/storage',
  );

  static ffi.DynamicLibrary? _lib;
  static CoreEndpoint? _endpoint;
  static bool _channelHandlerBound = false;
  static ValueChanged<int>? _volumeStepListener;

  /// 仅供组件测试观测与注入的原生交互桩。
  @visibleForTesting
  static bool debugKeepScreenOn = false;

  @visibleForTesting
  static bool debugVolumeInterceptEnabled = false;

  @visibleForTesting
  static Future<bool> Function({
    required String fileName,
    required String mimeType,
    required Uint8List bytes,
  })?
  debugSaveImageOverride;

  @visibleForTesting
  static Future<bool> Function({
    required String fileName,
    required String mimeType,
    required Uint8List bytes,
    required String title,
  })?
  debugShareImageOverride;

  @visibleForTesting
  static bool debugSimulateVolumeKey(int step) {
    if (!debugVolumeInterceptEnabled || _volumeStepListener == null) {
      return false;
    }
    _volumeStepListener!(step < 0 ? -1 : 1);
    return true;
  }

  static void _ensureChannelHandler() {
    if (_channelHandlerBound) return;
    _channelHandlerBound = true;
    _storageChannel.setMethodCallHandler((call) async {
      if (call.method == 'onVolumeKey') {
        final args = call.arguments;
        String dir = '';
        if (args is Map) {
          dir = (args['direction'] as Object? ?? '').toString();
        } else if (args is String) {
          dir = args;
        }
        final listener = _volumeStepListener;
        if (listener != null && (dir == 'up' || dir == 'down')) {
          listener(dir == 'up' ? -1 : 1);
        }
      }
      return null;
    });
  }

  /// 控制阅读前台屏幕常亮（`FLAG_KEEP_SCREEN_ON`），退出阅读器时必须置 `false`。
  static Future<void> setKeepScreenOn(bool enabled) async {
    debugKeepScreenOn = enabled;
    if (!kIsWeb && Platform.isAndroid) {
      try {
        await _storageChannel.invokeMethod<void>(
          'setKeepScreenOn',
          <String, Object?>{'enabled': enabled},
        );
      } on MissingPluginException {
        // 测试或未挂载插件环境安全降级。
      }
    }
  }

  /// 开启或关闭 Android 硬件音量加减键翻页/滚屏拦截；抽屉打开或离开阅读器时置 `false`。
  static Future<void> setVolumeKeyIntercept({
    required bool enabled,
    ValueChanged<int>? onStep,
  }) async {
    _ensureChannelHandler();
    debugVolumeInterceptEnabled = enabled && onStep != null;
    _volumeStepListener = enabled ? onStep : null;
    if (!kIsWeb && Platform.isAndroid) {
      try {
        await _storageChannel.invokeMethod<void>(
          'setVolumeKeyIntercept',
          <String, Object?>{'enabled': debugVolumeInterceptEnabled},
        );
      } on MissingPluginException {
        // 测试环境安全降级。
      }
    }
  }

  /// 通过 Android SAF 系统文件选择器保存单张漫画原图；用户取消时返回 `false`。
  static Future<bool> saveImageDocument({
    required String fileName,
    required String mimeType,
    required Uint8List bytes,
  }) async {
    final override = debugSaveImageOverride;
    if (override != null) {
      return override(fileName: fileName, mimeType: mimeType, bytes: bytes);
    }
    if (!kIsWeb && Platform.isAndroid) {
      final ok = await _storageChannel.invokeMethod<bool>(
        'saveImageDocument',
        <String, Object?>{
          'fileName': fileName,
          'mimeType': mimeType,
          'bytes': bytes,
        },
      );
      return ok ?? false;
    }
    final dir = await resolvePrivateDirectory();
    final out = File('$dir${Platform.pathSeparator}$fileName');
    await out.writeAsBytes(bytes, flush: true);
    return true;
  }

  /// 通过应用私有缓存与临时授权 ContentProvider 调用系统分享单张图片（零外部存储权限）。
  static Future<bool> shareImageBytes({
    required String fileName,
    required String mimeType,
    required Uint8List bytes,
    String title = '',
  }) async {
    final override = debugShareImageOverride;
    if (override != null) {
      return override(
        fileName: fileName,
        mimeType: mimeType,
        bytes: bytes,
        title: title,
      );
    }
    if (!kIsWeb && Platform.isAndroid) {
      final ok = await _storageChannel.invokeMethod<bool>(
        'shareImageBytes',
        <String, Object?>{
          'fileName': fileName,
          'mimeType': mimeType,
          'bytes': bytes,
          'title': title,
        },
      );
      return ok ?? false;
    }
    return false;
  }

  @visibleForTesting
  static bool? debugUnmeteredWifiOverride;

  /// 查询当前是否处于非计费 Wi-Fi / 以太网环境（桌面或插件缺失时默认返回 `true` 不阻断）。
  static Future<bool> isUnmeteredWifi() async {
    if (debugUnmeteredWifiOverride != null) {
      return debugUnmeteredWifiOverride!;
    }
    if (!kIsWeb && Platform.isAndroid) {
      try {
        final ok = await _storageChannel.invokeMethod<bool>('isUnmeteredWifi');
        return ok ?? false;
      } on MissingPluginException {
        return true;
      }
    }
    return true;
  }

  /// 更新或清除合规系统状态栏下载/追更通知（用户未授予通知权限时静默跳过，不报错不弹窗）。
  static Future<void> updateProgressNotification({
    required int id,
    required String title,
    required String body,
    int progress = -1,
    int maxProgress = 0,
    bool ongoing = false,
    bool dismiss = false,
  }) async {
    if (!kIsWeb && Platform.isAndroid) {
      try {
        await _storageChannel.invokeMethod<void>(
          'updateProgressNotification',
          <String, Object?>{
            'id': id,
            'title': title,
            'body': body,
            'progress': progress,
            'maxProgress': maxProgress,
            'ongoing': ongoing,
            'dismiss': dismiss,
          },
        );
      } on MissingPluginException {
        // 测试或未挂载环境静默跳过。
      }
    }
  }

  static Future<String> resolvePrivateDirectory() async {
    if (!kIsWeb && Platform.isAndroid) {
      final path = await _storageChannel.invokeMethod<String>(
        'privateDirectory',
      );
      if (path != null && path.trim().isNotEmpty) {
        final dir = Directory(
          '${path.trim()}${Platform.pathSeparator}jovecomic_v2',
        );
        await dir.create(recursive: true);
        return dir.path;
      }
    }
    final dir = Directory(
      '${Directory.systemTemp.path}${Platform.pathSeparator}jovecomic_app_data',
    );
    await dir.create(recursive: true);
    return dir.path;
  }

  /// 通过 Android SAF 系统文件选择器保存备份文件；用户取消时返回 `false`。
  static Future<bool> exportBackupDocument({
    required String fileName,
    required Uint8List bytes,
  }) async {
    if (!kIsWeb && Platform.isAndroid) {
      final ok = await _storageChannel.invokeMethod<bool>(
        'exportBackupDocument',
        <String, Object?>{'fileName': fileName, 'bytes': bytes},
      );
      return ok ?? false;
    }
    final dir = await resolvePrivateDirectory();
    final out = File('$dir${Platform.pathSeparator}$fileName');
    await out.writeAsBytes(bytes, flush: true);
    return true;
  }

  /// 通过 Android SAF 系统文件选择器读取备份文件字节；用户取消时返回 `null`。
  static Future<Uint8List?> importBackupDocument() async {
    if (!kIsWeb && Platform.isAndroid) {
      return _storageChannel.invokeMethod<Uint8List>('importBackupDocument');
    }
    return null;
  }

  static Future<CoreEndpoint> ensureStarted() async {
    if (_endpoint != null) return _endpoint!;
    final dataDir = await resolvePrivateDirectory();
    final lib = _openLibrary();
    final alloc = lib.lookupFunction<_AllocNative, _AllocDart>('JoveCoreAlloc');
    final free = lib.lookupFunction<_FreeNative, _FreeDart>('JoveCoreFree');
    final start = lib.lookupFunction<_StartNative, _StartDart>('JoveCoreStart');

    final encoded = utf8.encode(dataDir);
    final dirPtr = alloc(encoded.length + 1);
    if (dirPtr == ffi.nullptr) {
      throw StateError('无法为数据目录分配原生内存');
    }
    try {
      for (var i = 0; i < encoded.length; i++) {
        (dirPtr + i).value = encoded[i];
      }
      (dirPtr + encoded.length).value = 0;

      final resultPtr = start(dirPtr);
      if (resultPtr == ffi.nullptr) {
        throw StateError('Go 核心引擎启动返回空指针');
      }
      try {
        final raw = _readCString(resultPtr);
        final decoded = jsonDecode(raw) as Map<String, Object?>;
        final err = decoded['error'] as String?;
        if (err != null && err.isNotEmpty) {
          throw StateError('Go 核心引擎启动失败：$err');
        }
        final addr = decoded['addr'] as String? ?? '';
        final token = decoded['token'] as String? ?? '';
        if (addr.isEmpty || token.isEmpty) {
          throw StateError('Go 核心引擎未返回有效回环地址');
        }
        _endpoint = CoreEndpoint(addr: addr, token: token);
        return _endpoint!;
      } finally {
        free(resultPtr);
      }
    } finally {
      free(dirPtr);
    }
  }

  static void stop() {
    final lib = _lib;
    _endpoint = null;
    if (lib == null) return;
    try {
      final stopFn = lib.lookupFunction<_StopNative, _StopDart>('JoveCoreStop');
      stopFn();
    } catch (_) {
      // 退出阶段静默收尾。
    }
  }

  static ffi.DynamicLibrary _openLibrary() {
    if (_lib != null) return _lib!;
    if (Platform.isAndroid || Platform.isLinux) {
      _lib = ffi.DynamicLibrary.open('libjovecomic_core.so');
    } else if (Platform.isWindows) {
      _lib = ffi.DynamicLibrary.open('jovecomic_core.dll');
    } else {
      throw UnsupportedError('当前平台尚未加载原生 Go 核心库');
    }
    return _lib!;
  }

  static String _readCString(ffi.Pointer<ffi.Uint8> ptr) {
    final bytes = <int>[];
    var i = 0;
    while (true) {
      final b = (ptr + i).value;
      if (b == 0) break;
      bytes.add(b);
      i++;
    }
    return utf8.decode(bytes);
  }
}
