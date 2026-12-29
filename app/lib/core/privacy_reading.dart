part of 'privacy_controller.dart';

typedef ReadingDay = ({DateTime day, Duration time});
typedef ReadingBook = ({String key, String title, Duration time});

/// 只保留按本地自然日和作品的累计值，不保存逐次出入阅读器的时间线。
class ReadingStatistics {
  ReadingStatistics._();

  final _days = <String, int>{};
  final _books = <String, ReadingBook>{};
  int _totalUs = 0;

  Duration get total => Duration(microseconds: _totalUs);
  int get bookCount => _books.length;

  static String _key(DateTime day) => day.toIso8601String().split('T').first;

  Duration forDay(DateTime day) =>
      Duration(microseconds: _days[_key(day.toLocal())] ?? 0);

  List<ReadingDay> week(DateTime now) {
    final today = now.toLocal();
    return List.generate(7, (i) {
      final day = DateTime(today.year, today.month, today.day - 6 + i);
      return (day: day, time: forDay(day));
    });
  }

  /// 今天还没开始阅读时，保留截至昨天的连续天数。
  int streak(DateTime now) {
    final today = now.toLocal();
    final offset = forDay(today) == Duration.zero ? 1 : 0;
    var count = 0;
    while (_days.containsKey(
      _key(DateTime(today.year, today.month, today.day - offset - count)),
    )) {
      count++;
    }
    return count;
  }

  List<ReadingBook> get ranking => _books.values.toList()
    ..sort((a, b) {
      final byTime = b.time.compareTo(a.time);
      return byTime != 0 ? byTime : a.key.compareTo(b.key);
    });

  void _add(String key, String title, DateTime start, DateTime end) {
    var cursor = start.toLocal();
    while (cursor.isBefore(end)) {
      // 下一天的零点可能距今天的零点只有 23 小时，不能固定加 24 小时。
      final midnight = DateTime(cursor.year, cursor.month, cursor.day + 1);
      final stop = midnight.isBefore(end) ? midnight : end;
      final day = _key(cursor);
      _days[day] = (_days[day] ?? 0) + stop.difference(cursor).inMicroseconds;
      cursor = stop;
    }
    final old = _books[key];
    final elapsed = end.difference(start);
    _totalUs += elapsed.inMicroseconds;
    _books[key] = (
      key: key,
      title: title.isNotEmpty ? title : old?.title ?? key,
      time: (old?.time ?? Duration.zero) + elapsed,
    );
  }

  Map<String, Object> _encode() => {
    'version': 1,
    'daysUs': _days,
    'books': {
      for (final book in _books.values)
        book.key: {'title': book.title, 'timeUs': book.time.inMicroseconds},
    },
  };

  factory ReadingStatistics._decode(Map<String, dynamic> data) {
    if (data['version'] != 1) throw const FormatException();
    final result = ReadingStatistics._();
    final days = data['daysUs'] as Map<String, dynamic>;
    final books = data['books'] as Map<String, dynamic>;
    var sum = 0;
    for (final entry in days.entries) {
      final us = entry.value as int;
      if (us <= 0 || _key(DateTime.parse(entry.key)) != entry.key) {
        throw const FormatException();
      }
      result._days[entry.key] = us;
      sum += us;
    }
    for (final entry in books.entries) {
      final item = entry.value as Map<String, dynamic>;
      final us = item['timeUs'] as int;
      if (us <= 0 || entry.key.trim().isEmpty) throw const FormatException();
      result._books[entry.key] = (
        key: entry.key,
        title: item['title'] as String,
        time: Duration(microseconds: us),
      );
      result._totalUs += us;
    }
    if (sum != result._totalUs) throw const FormatException();
    return result;
  }
}
