import 'core_api.dart';

/// 以核心实例隔离，避免切换实例后将旧阅读器的时长计入新书库。
class ReadingPolicy {
  ReadingPolicy({required this.isPrivate, required this.record});

  final bool Function() isPrivate;
  final void Function(String key, String title, DateTime start, DateTime end)
  record;

  static final _bindings = Expando<ReadingPolicy>();
  static void bind(CoreApi api, ReadingPolicy? policy) =>
      _bindings[api] = policy;
  static bool incognito(CoreApi api) => _bindings[api]?.isPrivate() ?? false;
}

/// 短暂切后台与弹层会打断计时。每分钟结算一次，避免异常退出丢失整次阅读。
class ReadingActivity {
  ReadingActivity(CoreApi api, this._book, {DateTime Function()? clock})
    : _policy = ReadingPolicy._bindings[api],
      _clock = clock ?? DateTime.now;

  final ReadingPolicy? _policy;
  final MangaDetail _book;
  final DateTime Function() _clock;
  DateTime? _start;
  bool _disposed = false;

  bool get incognito => _policy?.isPrivate() ?? false;

  void update(bool visible) {
    final policy = _policy;
    if (_disposed || policy == null) return;
    if (incognito) {
      _start = null;
      return;
    }
    final now = _clock();
    final start = _start;
    if (start != null && now.isAfter(start)) {
      final elapsed = now.difference(start);
      if (visible && elapsed < const Duration(minutes: 1)) return;
      // 掉帧、休眠或系统校时造成的大间隔不能算作实际阅读。
      if (elapsed <= const Duration(seconds: 90)) {
        policy.record(_book.bookKey, _book.title, start, now);
      }
    }
    _start = visible ? now : null;
  }

  void dispose() {
    update(false);
    _disposed = true;
  }
}
