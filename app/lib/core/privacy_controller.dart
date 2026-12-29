import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'core_api.dart';
import 'native_bridge.dart';

part 'privacy_backups.dart';
part 'privacy_reading.dart';

/// 私有数据与核心可导出的 settings、书库完全分开。无痕只属于持有此 API 的会话。
class PrivacyController extends ChangeNotifier {
  PrivacyController(
    this._api, {
    this._directory,
    DateTime Function()? now,
    this._exportDocument = NativeCoreBridge.exportBackupDocument,
  }) : _now = now ?? DateTime.now {
    _instances[_api] = this;
  }

  static final _instances = Expando<PrivacyController>();
  static PrivacyController? forApi(CoreApi api) => _instances[api];
  static const _storage = MethodChannel('app.jovecomic.app/storage');

  final CoreApi _api;
  final DateTime Function() _now;
  final Future<bool> Function({
    required String fileName,
    required Uint8List bytes,
  })
  _exportDocument;
  Directory? _directory;
  bool _disposed = false;
  bool _ready = false;
  bool _loading = false;
  bool _loadFailed = false;
  bool _foreground = true;
  bool _incognito = false;
  bool _privacyScreen = false;
  bool _deviceLock = false;
  bool _locked = false;
  bool _authenticating = false;
  bool _saving = false;
  Completer<void>? _resume;
  String? _error;
  DateTime? _readSince;
  DateTime? _readUntil;
  DateTime? _lastReadingEnd;
  ReadingStatistics _statistics = ReadingStatistics._();
  bool _statisticsUnreadable = false;
  bool _statisticsUnsaved = false;
  bool _dirty = false;
  Future<void>? _writing;

  late final backups = PrivacyBackups._(this);
  bool get ready => _ready;
  bool get loadFailed => _loadFailed;
  bool get foreground => _foreground;
  bool get incognito => _incognito;
  bool get privacyScreen => _privacyScreen;
  bool get deviceLock => _deviceLock;
  bool get locked => _locked;
  bool get authenticating => _authenticating;
  bool get saving => _saving;
  String? get error => _error;
  bool get obscured =>
      !_ready ||
      _locked ||
      _authenticating ||
      (!_foreground && (_privacyScreen || _deviceLock));
  bool get canRead => _foreground && !obscured && !_incognito;
  ReadingStatistics get statistics => _statistics;
  bool get statisticsUnreadable => _statisticsUnreadable;
  bool get statisticsUnsaved => _statisticsUnsaved;
  DateTime get now => _now().toLocal();

  File _file(String name) =>
      File('${_directory!.path}${Platform.pathSeparator}$name');

  void _changed() {
    if (!_disposed) notifyListeners();
  }

  Future<Map<String, dynamic>?> _read(String name) async {
    if (_directory == null) return null;
    final file = _file(name);
    try {
      return jsonDecode(await file.readAsString()) as Map<String, dynamic>;
    } on PathNotFoundException {
      return null;
    }
  }

  Future<void> _write(String name, Map<String, Object> data) async {
    if (_directory == null) return;
    final target = _file(name);
    final staged = File('${target.path}.next');
    await staged.writeAsString(jsonEncode(data), flush: true);
    await staged.rename(target.path);
  }

  Future<void> initialize() async {
    if (_disposed || _ready || _loading) return;
    _loading = true;
    _loadFailed = false;
    try {
      // 宿主控件测试不共用系统临时目录。文件测试可注入独立目录。
      if (_directory == null && Platform.isAndroid) {
        final root = await NativeCoreBridge.resolvePrivateDirectory();
        _directory = Directory('$root${Platform.pathSeparator}privacy');
      }
      if (_directory != null) {
        await _directory!.create(recursive: true);
        final data = await _read('protection.json');
        if (data != null) {
          if (data['version'] != 1) throw const FormatException();
          _deviceLock = data['deviceLock'] as bool;
          _privacyScreen = data['privacyScreen'] as bool;
          _locked = _deviceLock;
          if (_privacyScreen || _deviceLock) await _secure(true);
        }
        await Future.wait([_loadStatistics(), backups._load()]);
      }
      if (_disposed) return;
      _ready = true;
      if (canRead) {
        _readUntil = null;
      } else {
        _readSince = _readUntil = now;
      }
      backups._schedule();
    } catch (_) {
      // 读不出原有保护设置时保持遮挡，不能当成新安装放行。
      _loadFailed = true;
    } finally {
      _loading = false;
      _changed();
    }
  }

  void setIncognito(bool enabled) {
    if (!_ready || _incognito == enabled || obscured) return;
    _incognito = enabled;
    _syncReadingWindow();
    backups._schedule();
    _changed();
  }

  void setForeground(bool active) {
    if (_foreground == active || _disposed) return;
    _foreground = active;
    if (!active && _deviceLock) _locked = true;
    if (active) {
      _resume?.complete();
      _resume = null;
    }
    _syncReadingWindow();
    backups._schedule();
    _changed();
  }

  void _syncReadingWindow() {
    if (canRead) {
      _readSince = now;
      _readUntil = null;
    } else {
      // 失焦时阅读器的回调可能晚于门禁，允许它结算刚结束的前台片段。
      _readUntil ??= now;
    }
  }

  Future<void> _secure(bool enabled) =>
      _storage.invokeMethod<void>('setPrivacyScreen', {'enabled': enabled});

  Future<bool> _authenticate() async {
    _authenticating = true;
    _error = null;
    _syncReadingWindow();
    _changed();
    try {
      final ok = await _storage.invokeMethod<bool>('authenticateDevice');
      // Android 返回认证结果的时刻可能早于 onResume，不能提前揭开遮挡。
      if (ok == true && !_disposed && !_foreground) {
        _resume = Completer<void>();
        await _resume!.future;
      }
      if (ok == true && !_disposed && _foreground) return true;
      _error = '未通过验证。请先设置系统锁屏密码，再重新验证。';
    } catch (_) {
      _error = '无法验证设备，请检查系统锁屏设置后重试。';
    }
    return false;
  }

  void _finishAuthentication() {
    _authenticating = false;
    _syncReadingWindow();
    backups._schedule();
    _changed();
  }

  Future<void> unlock() async {
    if (!_ready || !_foreground || !_locked || _authenticating || _saving) {
      return;
    }
    if (await _authenticate()) _locked = false;
    _finishAuthentication();
  }

  Future<void> setDeviceLock(bool enabled) => _protect(enabled, _privacyScreen);
  Future<void> setPrivacyScreen(bool enabled) => _protect(_deviceLock, enabled);

  Future<void> _protect(bool lock, bool screen) async {
    if (_disposed || obscured || !_foreground || _saving) return;
    _saving = true;
    _error = null;
    final wasSecure = _privacyScreen || _deviceLock;
    final secure = lock || screen;
    _changed();
    try {
      if (lock != _deviceLock && !await _authenticate()) return;
      if (_disposed) return;
      if (secure != wasSecure) await _secure(secure);
      await _write('protection.json', {
        'version': 1,
        'deviceLock': lock,
        'privacyScreen': screen,
      });
      _deviceLock = lock;
      _privacyScreen = screen;
      _locked = lock && !_foreground;
    } catch (_) {
      _error = '保护设置未保存，请重试。';
      if (secure != wasSecure) {
        try {
          await _secure(wasSecure);
        } catch (_) {
          if (wasSecure) {
            _ready = false;
            _loadFailed = true;
          }
        }
      }
    } finally {
      _saving = false;
      if (_authenticating) {
        _finishAuthentication();
      } else {
        _changed();
      }
    }
  }

  Future<void> _loadStatistics() async {
    try {
      final data = await _read('reading.json');
      if (data != null) _statistics = ReadingStatistics._decode(data);
      _statisticsUnreadable = false;
    } catch (_) {
      _statisticsUnreadable = true;
    }
  }

  /// 阅读器只提交已出帧、可见的时间段。二次裁剪失焦、锁屏和重复提交部分。
  void recordReading(
    String bookKey,
    String title,
    DateTime start,
    DateTime end,
  ) {
    final key = bookKey.trim();
    if (_disposed ||
        !_ready ||
        _incognito ||
        _statisticsUnreadable ||
        key.isEmpty) {
      return;
    }
    final until = _readUntil ?? now;
    if (end.isAfter(until)) end = until;
    final since = _readSince;
    if (since != null && start.isBefore(since)) start = since;
    final last = _lastReadingEnd;
    if (last != null && start.isBefore(last)) start = last;
    if (!start.isBefore(end)) return;
    _lastReadingEnd = end;
    _statistics._add(key, title.trim(), start, end);
    _dirty = true;
    unawaited(flushReading());
  }

  Future<void> flushReading() => _writing ??= _drainReading();

  Future<void> _drainReading() async {
    // 同帧收尾合并写入，也避免在旧阅读器 dispose 期间通知界面重建。
    await Future<void>.value();
    try {
      while (_dirty) {
        _dirty = false;
        await _write('reading.json', _statistics._encode());
        _statisticsUnsaved = false;
      }
    } catch (_) {
      _dirty = true;
      _statisticsUnsaved = true;
    } finally {
      _writing = null;
      _changed();
    }
  }

  Future<void> retryStatistics() async {
    if (_statisticsUnreadable) {
      await _loadStatistics();
      _changed();
    } else if (_statisticsUnsaved) {
      await flushReading();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    backups._timer?.cancel();
    _resume?.complete();
    if (identical(forApi(_api), this)) _instances[_api] = null;
    super.dispose();
  }
}
