import 'dart:async';
import 'dart:collection';

import 'package:flutter/foundation.dart';

import 'core_api.dart';
import 'models.dart';

/// 主壳与阅读器共用一个写入队列。界面先预览，确认或回滚只处理队首那次改动。
class SettingsWriter extends ChangeNotifier {
  SettingsWriter(this._api, this._saved, this.onFailure, {this.writable = true})
    : value = _saved;

  final bool writable;

  final CoreApi _api;
  final void Function(String, VoidCallback?) onFailure;
  final _pending = Queue<Map<String, Object?>>();
  Future<void> _tail = Future.value();
  AppSettings _saved;
  AppSettings value;
  bool _closed = false;

  Future<bool> save(Map<String, Object?> changes) {
    if (_closed || changes.isEmpty) return Future.value(!_closed);
    if (!writable) {
      onFailure('内核版本过旧，无法分项保存设置', null);
      return Future.value(false);
    }
    _pending.add(changes);
    final result = _tail.then((_) => _write(changes));
    _tail = result.then<void>((_) {});
    _publish();
    return result;
  }

  void _publish() {
    if (_closed) return;
    value = _pending.fold(_saved, (settings, patch) => settings.merge(patch));
    notifyListeners();
  }

  /// 核心独立接口（如多分类管理）已在服务端推进设置修订时，直接采纳最新权威快照避免无谓 PATCH。
  void adoptExternal(AppSettings latest) {
    if (_closed || latest.revision < _saved.revision) return;
    _saved = latest;
    _publish();
  }

  Future<bool> _write(Map<String, Object?> changes) async {
    String? error;
    try {
      try {
        _saved = await _api.patchSettings(_saved.revision, changes);
      } on SettingsConflict catch (conflict) {
        // 另一入口只改了无关字段（例如来源开关），可在最新版本上重放一次。
        final before = _saved.toJson();
        _saved = conflict.current;
        final current = _saved.toJson();
        if (changes.keys.any(
          (k) => !AppSettings.sameSetting(before[k], current[k]),
        )) {
          rethrow;
        }
        _saved = await _api.patchSettings(_saved.revision, changes);
      }
    } on SettingsConflict catch (conflict) {
      _saved = conflict.current;
      error = '设置已在别处更改，已载入最新值';
    } catch (_) {
      error = '设置未保存，请检查本机存储后重试';
    } finally {
      _pending.removeFirst();
      _publish();
    }
    if (error != null && !_closed) {
      final baseline = _saved.toJson();
      onFailure(error, () {
        if (_closed) return;
        final latest = value.toJson();
        if (changes.keys.any(
          (k) => !AppSettings.sameSetting(baseline[k], latest[k]),
        )) {
          onFailure('选项已更新，请重新选择', null);
          return;
        }
        unawaited(save(changes));
      });
    }
    return error == null;
  }

  @override
  void dispose() {
    _closed = true;
    super.dispose();
  }
}
