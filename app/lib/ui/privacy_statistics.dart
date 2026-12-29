part of 'privacy_page.dart';

String _time(Duration time) {
  if (time == Duration.zero) return '0 分钟';
  if (time.inSeconds == 0) return '不足 1 秒';
  if (time.inMinutes == 0) return '${time.inSeconds} 秒';
  final seconds = time.inSeconds.remainder(60);
  if (time.inHours == 0) {
    return '${time.inMinutes} 分钟${seconds == 0 ? '' : ' $seconds 秒'}';
  }
  final minutes = time.inMinutes.remainder(60);
  return '${time.inHours} 小时${minutes == 0 ? '' : ' $minutes 分钟'}';
}

class _ReadingPage extends StatelessWidget {
  const _ReadingPage({required this.controller});

  final PrivacyController controller;

  @override
  Widget build(BuildContext context) {
    final colors = JoveColors.of(context);
    return Scaffold(
      backgroundColor: colors.background,
      appBar: AppBar(title: const Text('阅读统计')),
      body: SafeArea(
        top: false,
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 680),
            child: ListenableBuilder(
              listenable: controller,
              builder: (context, _) {
                final unreadable = controller.statisticsUnreadable;
                final stats = controller.statistics;
                final today = controller.now;
                final week = stats.week(today);
                final ranking = stats.ranking;
                final peak = week.fold<int>(
                  0,
                  (max, item) => item.time.inMicroseconds > max
                      ? item.time.inMicroseconds
                      : max,
                );
                final weekTotal = week.fold(
                  Duration.zero,
                  (sum, item) => sum + item.time,
                );
                final topBookUs = ranking.isEmpty
                    ? 0
                    : ranking.first.time.inMicroseconds;

                return ListView.builder(
                  padding: const EdgeInsets.fromLTRB(16, 14, 16, 32),
                  itemCount: unreadable ? 1 : ranking.length + 1,
                  itemBuilder: (context, index) {
                    if (index > 0) {
                      final book = ranking[index - 1];
                      return Padding(
                        padding: EdgeInsets.only(top: index == 1 ? 12 : 8),
                        child: _RankingBookCard(
                          rank: index,
                          book: book,
                          topBookUs: topBookUs,
                        ),
                      );
                    }
                    if (unreadable) {
                      return _Problem(
                        text: '无法读取统计，已保留原文件并暂停记录。',
                        onRetry: controller.retryStatistics,
                      );
                    }
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        JoveSurfaceCard(
                          padding: const EdgeInsets.all(16),
                          borderColor: colors.accent.withValues(
                            alpha: colors.isDark ? 0.26 : 0.20,
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                crossAxisAlignment: CrossAxisAlignment.center,
                                children: [
                                  Container(
                                    width: 40,
                                    height: 40,
                                    decoration: BoxDecoration(
                                      color: colors.accentContainer,
                                      borderRadius: BorderRadius.circular(11),
                                      border: Border.all(
                                        color: colors.accent.withValues(
                                          alpha: colors.isDark ? 0.40 : 0.24,
                                        ),
                                        width: 0.85,
                                      ),
                                    ),
                                    child: Icon(
                                      Icons.auto_stories_rounded,
                                      size: 20,
                                      color: colors.isDark
                                          ? colors.accent
                                          : colors.onAccentContainer,
                                    ),
                                  ),
                                  const SizedBox(width: 12),
                                  Expanded(
                                    child: Text(
                                      '累计阅读 ${_time(stats.total)}',
                                      style: TextStyle(
                                        fontSize: 20.5,
                                        fontWeight: FontWeight.w700,
                                        letterSpacing: -0.3,
                                        height: 1.25,
                                        color: colors.ink,
                                        fontFeatures: const [
                                          FontFeature.tabularFigures(),
                                        ],
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 12),
                              DecoratedBox(
                                decoration: BoxDecoration(
                                  color: colors.isDark
                                      ? colors.accentContainer.withValues(
                                          alpha: 0.46,
                                        )
                                      : colors.raised,
                                  borderRadius: BorderRadius.circular(10),
                                ),
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 11,
                                    vertical: 7,
                                  ),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Container(
                                        width: 6.5,
                                        height: 6.5,
                                        decoration: BoxDecoration(
                                          color: colors.accent,
                                          shape: BoxShape.circle,
                                        ),
                                      ),
                                      const SizedBox(width: 8),
                                      Flexible(
                                        child: Text(
                                          '连续阅读 ${stats.streak(today)} 天 · 共 ${stats.bookCount} 本',
                                          style: TextStyle(
                                            fontSize: 13,
                                            fontWeight: FontWeight.w600,
                                            height: 1.32,
                                            color: colors.isDark
                                                ? colors.onAccentContainer
                                                : colors.muted,
                                            fontFeatures: const [
                                              FontFeature.tabularFigures(),
                                            ],
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                        if (controller.statisticsUnsaved)
                          Padding(
                            padding: const EdgeInsets.only(top: 10),
                            child: _Problem(
                              text: '最新阅读时长还未保存。',
                              onRetry: controller.retryStatistics,
                            ),
                          ),
                        const SizedBox(height: 22),
                        JoveSectionHeader(
                          title: '最近七天',
                          subtitle: '共 ${_time(weekTotal)}',
                        ),
                        const SizedBox(height: 10),
                        JoveSurfaceCard(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 14,
                            vertical: 10,
                          ),
                          child: Column(
                            children: [
                              for (var i = 0; i < week.length; i++) ...[
                                if (i > 0) const SizedBox(height: 2),
                                _DayRow(
                                  item: week[i],
                                  peak: peak,
                                  today: i == week.length - 1,
                                ),
                              ],
                            ],
                          ),
                        ),
                        const SizedBox(height: 22),
                        const JoveSectionHeader(
                          title: '作品时长排行',
                          subtitle: '只统计前台可见的阅读时间，无痕会话不计入。',
                        ),
                        if (ranking.isEmpty) ...[
                          const SizedBox(height: 12),
                          JoveSurfaceCard(
                            color: colors.surfaceContainerLow,
                            child: Row(
                              children: [
                                Icon(
                                  Icons.menu_book_outlined,
                                  size: 18,
                                  color: colors.subtle,
                                ),
                                const SizedBox(width: 10),
                                Expanded(
                                  child: Text(
                                    '暂无记录。阅读一本漫画后，就能在这里看到累计时长。',
                                    style: TextStyle(
                                      fontSize: 13,
                                      color: colors.muted,
                                      height: 1.4,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ],
                    );
                  },
                );
              },
            ),
          ),
        ),
      ),
    );
  }
}

class _RankingBookCard extends StatelessWidget {
  const _RankingBookCard({
    required this.rank,
    required this.book,
    required this.topBookUs,
  });

  final int rank;
  final ReadingBook book;
  final int topBookUs;

  @override
  Widget build(BuildContext context) {
    final colors = JoveColors.of(context);
    final isTopThree = rank <= 3;
    final ratio = topBookUs <= 0
        ? 0.0
        : (book.time.inMicroseconds / topBookUs).clamp(0.0, 1.0);

    return JoveSurfaceCard(
      radius: 13,
      padding: const EdgeInsets.fromLTRB(12, 11, 14, 11),
      borderColor: rank == 1
          ? colors.accent.withValues(alpha: colors.isDark ? 0.32 : 0.24)
          : colors.hairline,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          ConstrainedBox(
            constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: isTopThree
                    ? colors.accentContainer
                    : colors.surfaceContainerLow,
                borderRadius: BorderRadius.circular(8),
                border: isTopThree
                    ? Border.all(
                        color: colors.accent.withValues(
                          alpha: colors.isDark ? 0.42 : 0.26,
                        ),
                        width: 0.85,
                      )
                    : null,
              ),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 4),
                child: Center(
                  widthFactor: 1,
                  heightFactor: 1,
                  child: Text(
                    '$rank',
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: isTopThree
                          ? FontWeight.w800
                          : FontWeight.w600,
                      color: isTopThree
                          ? colors.onAccentContainer
                          : colors.muted,
                      height: 1.15,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Wrap(
                  alignment: WrapAlignment.spaceBetween,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  spacing: 10,
                  runSpacing: 4,
                  children: [
                    Text(
                      book.title,
                      style: TextStyle(
                        fontSize: 14,
                        color: colors.ink,
                        fontWeight: FontWeight.w600,
                        height: 1.32,
                      ),
                    ),
                    Text(
                      _time(book.time),
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: isTopThree
                            ? FontWeight.w700
                            : FontWeight.w500,
                        color: isTopThree ? colors.accent : colors.muted,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                ClipRRect(
                  borderRadius: BorderRadius.circular(999),
                  child: Container(
                    height: 4,
                    alignment: Alignment.centerLeft,
                    color: colors.raised,
                    child: FractionallySizedBox(
                      heightFactor: 1,
                      widthFactor: ratio,
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          color: isTopThree
                              ? colors.accent
                              : colors.accent.withValues(
                                  alpha: colors.isDark ? 0.50 : 0.55,
                                ),
                          borderRadius: BorderRadius.circular(999),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// 同一时间刻度，所有值直接可读。大字或窄屏把条形移到第二行。
class _DayRow extends StatelessWidget {
  const _DayRow({required this.item, required this.peak, required this.today});

  final ReadingDay item;
  final int peak;
  final bool today;

  @override
  Widget build(BuildContext context) {
    final colors = JoveColors.of(context);
    final date = today ? '今天' : '${item.day.month}/${item.day.day}';
    final time = _time(item.time);
    final factor = peak == 0
        ? 0.0
        : (item.time.inMicroseconds / peak).clamp(0.0, 1.0);

    final bar = ClipRRect(
      borderRadius: BorderRadius.circular(999),
      child: Container(
        height: 10,
        alignment: Alignment.centerLeft,
        color: colors.raised,
        child: FractionallySizedBox(
          heightFactor: 1,
          widthFactor: factor,
          child: DecoratedBox(
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(999),
              gradient: today
                  ? LinearGradient(colors: [colors.accent, colors.active])
                  : null,
              color: today ? null : colors.accent.withValues(alpha: 0.62),
            ),
          ),
        ),
      ),
    );

    final label = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (today) ...[
          Container(
            width: 5.5,
            height: 5.5,
            decoration: BoxDecoration(
              color: colors.accent,
              shape: BoxShape.circle,
            ),
          ),
          const SizedBox(width: 5),
        ],
        Flexible(
          child: Text(
            date,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 13,
              fontWeight: today ? FontWeight.w700 : FontWeight.w500,
              color: today ? colors.ink : colors.muted,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        ),
      ],
    );

    final value = Text(
      time,
      textAlign: TextAlign.end,
      style: TextStyle(
        fontSize: 12.5,
        fontWeight: today ? FontWeight.w700 : FontWeight.w500,
        color: today ? colors.accent : colors.ink,
        fontFeatures: const [FontFeature.tabularFigures()],
      ),
    );

    return Semantics(
      label: '${item.day.month} 月 ${item.day.day} 日，阅读 $time',
      excludeSemantics: true,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: LayoutBuilder(
          builder: (context, bounds) {
            final scale = MediaQuery.textScalerOf(context).scale(14) / 14;
            if (bounds.maxWidth < 300 * scale) {
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Wrap(
                    alignment: WrapAlignment.spaceBetween,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    spacing: 8,
                    runSpacing: 2,
                    children: [label, value],
                  ),
                  const SizedBox(height: 6),
                  bar,
                ],
              );
            }
            return Row(
              children: [
                SizedBox(width: 58 * scale, child: label),
                const SizedBox(width: 6),
                Expanded(child: bar),
                const SizedBox(width: 8),
                SizedBox(width: 124 * scale, child: value),
              ],
            );
          },
        ),
      ),
    );
  }
}
