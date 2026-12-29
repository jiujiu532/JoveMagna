part of 'privacy_controller.dart';

enum BackupFrequency {
  off(0, '关闭'),
  daily(1, '每天'),
  threeDays(3, '每 3 天'),
  weekly(7, '每周');

  const BackupFrequency(this.days, this.label);
  final int days;
  final String label;
}

@immutable
class PrivacySnapshot {
  const PrivacySnapshot._(this._slot, this.createdAt, this.bytes);

  final int _slot;
  final DateTime createdAt;
  final int bytes;
}

/// 三个固定的本机槽位。只在新文件写完、读回并由核心校验后替换一个槽位。
class PrivacyBackups {
  PrivacyBackups._(this._owner);

  static const capacity = 3;
  static const _maxBytes = 16 * 1024 * 1024;
  final PrivacyController _owner;
  final _snapshots = <PrivacySnapshot>[];
  Timer? _timer;
  bool _awaitedBootstrap = false;
  BackupFrequency _frequency = BackupFrequency.off;
  bool _busy = false;
  bool _loadFailed = false;
  DateTime? _lastFailure;
  String? _error;

  ReliabilityApi? get reliability => _owner._api.reliability;
  BackupFrequency get frequency => _frequency;
  bool get busy => _busy;
  bool get loadFailed => _loadFailed;
  String? get error => _error;
  DateTime? get lastFailure => _lastFailure;
  DateTime? get lastSuccess => _snapshots.firstOrNull?.createdAt;
  List<PrivacySnapshot> get snapshots => List.unmodifiable(_snapshots);
  bool get _active =>
      !_owner._disposed &&
      _owner.ready &&
      _owner.foreground &&
      !_owner.obscured &&
      !_loadFailed;
  bool get _automatic =>
      _active && !_owner.incognito && _frequency != BackupFrequency.off;

  File _slot(int index) => _owner._file('snapshot-$index.json');

  Future<void> _load() async {
    try {
      final data = await _owner._read('schedule.json');
      if (data != null) {
        if (data['version'] != 1) throw const FormatException();
        _frequency = BackupFrequency.values.byName(data['frequency'] as String);
        final failed = data['failedAt'] as int?;
        _lastFailure = failed == null
            ? null
            : DateTime.fromMillisecondsSinceEpoch(failed);
      }
      final found = <PrivacySnapshot>[];
      for (var slot = 0; slot < capacity; slot++) {
        final stat = await _slot(slot).stat();
        if (stat.type == FileSystemEntityType.notFound) continue;
        if (stat.type != FileSystemEntityType.file) {
          throw const FormatException();
        }
        found.add(PrivacySnapshot._(slot, stat.modified, stat.size));
      }
      found.sort((a, b) => b.createdAt.compareTo(a.createdAt));
      _snapshots
        ..clear()
        ..addAll(found);
      _loadFailed = false;
      _error = null;
    } catch (_) {
      _loadFailed = true;
      _error = '无法读取快照或自动备份设置，请重试。';
    }
  }

  Future<void> reload() async {
    if (_busy || !_loadFailed) return;
    _busy = true;
    _owner._changed();
    await _load();
    _finish();
  }

  Future<void> _save(BackupFrequency value) => _owner._write('schedule.json', {
    'version': 1,
    'frequency': value.name,
    if (_lastFailure != null) 'failedAt': _lastFailure!.millisecondsSinceEpoch,
  });

  Future<void> setFrequency(BackupFrequency value) async {
    if (!_active || _busy || reliability == null || value == _frequency) return;
    _busy = true;
    _error = null;
    _owner._changed();
    try {
      await _save(value);
      _frequency = value;
    } catch (_) {
      _error = '自动备份设置未保存，请重试。';
    } finally {
      _finish();
    }
  }

  DateTime get _due {
    final success = lastSuccess;
    final retry = _lastFailure;
    final due = success?.add(Duration(days: _frequency.days));
    if (retry != null && (success == null || !retry.isBefore(success))) {
      final retryAt = retry.add(const Duration(hours: 1));
      if (due == null || retryAt.isAfter(due)) return retryAt;
    }
    return due ?? _owner.now;
  }

  void _schedule() {
    _timer?.cancel();
    if (!_automatic || _busy) return;
    // 隐私配置可能比 bootstrap 更早就绪。只在已开启时延迟重查能力。
    final waiting = reliability == null;
    final delay = waiting
        ? (_awaitedBootstrap
              ? const Duration(minutes: 1)
              : const Duration(seconds: 2))
        : _due.difference(_owner.now);
    _timer = Timer(delay, () {
      if (!_automatic || _busy) return;
      _awaitedBootstrap = waiting;
      if (reliability == null || _due.isAfter(_owner.now)) {
        _schedule();
        return;
      }
      unawaited(create(automatic: true));
    });
  }

  void _finish() {
    _busy = false;
    _schedule();
    _owner._changed();
  }

  Future<BackupPreview> _validate(ReliabilityApi api, Uint8List bytes) async {
    if (bytes.isEmpty || bytes.length > _maxBytes) {
      throw const FormatException();
    }
    final result = await api
        .previewBackup(bytes)
        .timeout(const Duration(seconds: 30));
    if (result.previewId.isEmpty || result.digest.isEmpty) {
      throw const FormatException();
    }
    return result;
  }

  Future<bool> create({bool automatic = false}) async {
    final api = reliability;
    if (!_active || _busy || api == null || (automatic && !_automatic)) {
      return false;
    }
    _busy = true;
    _error = null;
    _owner._changed();
    File? staged;
    try {
      final bytes = await api.exportBackupBytes().timeout(
        const Duration(seconds: 30),
      );
      if (bytes.isEmpty || bytes.length > _maxBytes) {
        throw const FormatException();
      }
      staged = _owner._file('snapshot.next');
      await staged.writeAsBytes(bytes, flush: true);
      final persisted = await staged.readAsBytes();
      if (!listEquals(bytes, persisted)) throw const FormatException();
      await _validate(api, persisted);
      final previous = lastSuccess;
      var stamp = _owner.now;
      if (previous != null && !stamp.isAfter(previous)) {
        stamp = previous.add(const Duration(milliseconds: 1));
      }
      await staged.setLastModified(stamp);
      final createdAt = await staged.lastModified();
      final slot = _snapshots.length == capacity
          ? _snapshots.last._slot
          : List.generate(capacity, (i) => i).firstWhere(
              (i) => !_snapshots.any((snapshot) => snapshot._slot == i),
            );
      if (!_active || (automatic && !_automatic)) return false;
      await staged.rename(_slot(slot).path);
      staged = null;
      _snapshots.removeWhere((snapshot) => snapshot._slot == slot);
      _snapshots.insert(0, PrivacySnapshot._(slot, createdAt, bytes.length));
      return true;
    } catch (_) {
      _lastFailure = _owner.now;
      _error = '快照未保存，原有备份已保留。请检查剩余空间后重试。';
      try {
        await _save(_frequency);
      } catch (_) {
        _error = '快照和失败时间均未能保存，请检查剩余空间。';
      }
      return false;
    } finally {
      if (staged != null) {
        try {
          await staged.delete();
        } on FileSystemException {
          // 仅清理本次未发布的临时文件，下一次写入仍复用同一路径。
        }
      }
      _finish();
    }
  }

  Future<Uint8List> _readSnapshot(PrivacySnapshot snapshot) async {
    if (!_snapshots.contains(snapshot)) throw const FormatException();
    final file = _slot(snapshot._slot);
    final stat = await file.stat();
    if (stat.size < 1 ||
        stat.size > _maxBytes ||
        stat.size != snapshot.bytes ||
        stat.modified != snapshot.createdAt) {
      throw const FormatException();
    }
    return file.readAsBytes();
  }

  /// 每次恢复重新预览。交给现有恢复界面的只有本次预览令牌与摘要。
  Future<BackupPreview> preview(PrivacySnapshot snapshot) async {
    final api = reliability;
    if (!_active || api == null || _busy) throw StateError('无法预览');
    _busy = true;
    _error = null;
    _owner._changed();
    try {
      return await _validate(api, await _readSnapshot(snapshot));
    } finally {
      _finish();
    }
  }

  /// SAF 只接收经核心校验的原始备份字节，私有目录、应用锁和统计文件均不参与。
  Future<bool> export(
    PrivacySnapshot snapshot, {
    bool Function()? canOpenPicker,
  }) async {
    final api = reliability;
    if (!_active || api == null || _busy) throw StateError('无法导出');
    _busy = true;
    _error = null;
    _owner._changed();
    try {
      final raw = await _readSnapshot(snapshot);
      await _validate(api, raw);
      if (!_active || canOpenPicker?.call() == false) return false;
      return await _owner._exportDocument(
        fileName: 'jovecomic-${snapshot.createdAt.millisecondsSinceEpoch}.json',
        bytes: raw,
      );
    } finally {
      _finish();
    }
  }
}
