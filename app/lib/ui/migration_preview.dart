import 'package:material_ui/material_ui.dart';

import '../core/theme.dart';
import 'local_books_widgets.dart';

/// 备份中的作品尚未关联本机书架，不能直接当成可读的 ShelfEntry。
class MigrationBook {
  MigrationBook(TransferData data)
    : id = data.label('id'),
      title = data.label('title', '未命名漫画'),
      source = data.label('sourceName', '未知来源'),
      chapters = data.count('chapters'),
      read = data.count('read'),
      bookmarks = data.count('bookmarks'),
      categories = (data['categories'] as List? ?? const [])
          .whereType<String>()
          .join('、');

  final String id, title, source, categories;
  final int chapters, read, bookmarks;

  String get details => [
    source,
    '$chapters 话 · 已读 $read · 书签 $bookmarks',
    if (categories.isNotEmpty) categories,
  ].join('\n');
}

enum _MatchStatus {
  matched('已匹配'),
  missing('缺失'),
  duplicate('重复'),
  conflict('冲突');

  const _MatchStatus(this.label);
  final String label;
}

class _ChapterMatch {
  _ChapterMatch(TransferData data)
    : title = data.label('title', '未命名章节'),
      target = data.label('targetTitle'),
      status = _MatchStatus.values.byName(data.label('status'));

  final String title, target;
  final _MatchStatus status;
}

typedef PreviewStatItem = ({
  String label,
  TransferBadgeTone tone,
  IconData? icon,
});

/// 预览页只返回确认意图，提交方始终使用打开预览时绑定的标识。
class MigrationPreview extends StatelessWidget {
  const MigrationPreview._({
    required this.title,
    required this.description,
    required this.summary,
    required this.note,
    required this.action,
    required this.count,
    required this.itemBuilder,
    this.fromBook,
    this.targetBook,
    this.stats = const <PreviewStatItem>[],
  });

  final String title, description, summary, note;
  final String? fromBook;
  final String? targetBook;
  final List<PreviewStatItem> stats;
  final String? action;
  final int count;
  final IndexedWidgetBuilder itemBuilder;

  factory MigrationPreview.backup(TransferData data, String fileTitle) {
    final books = data.records().map(MigrationBook.new).toList();
    final total = data.count('total');
    final added = data.count('added');
    final duplicates = data.count('duplicates');
    final unknown = data.count('unknown');
    if (books.length != total ||
        added + duplicates != total ||
        unknown > total) {
      throw const FormatException();
    }
    return MigrationPreview._(
      title: '迁入预览',
      description: fileTitle,
      summary: '共 $total 本 · 新增 $added · 重复 $duplicates · 来源待关联 $unknown',
      stats: <PreviewStatItem>[
        (
          label: '新增迁入 $added',
          tone: added > 0
              ? TransferBadgeTone.emerald
              : TransferBadgeTone.neutral,
          icon: Icons.add_circle_outline_rounded,
        ),
        (
          label: '跳过已有 $duplicates',
          tone: TransferBadgeTone.neutral,
          icon: null,
        ),
        (
          label: '待关联 $unknown',
          tone: unknown > 0
              ? TransferBadgeTone.warning
              : TransferBadgeTone.neutral,
          icon: unknown > 0 ? Icons.link_off_rounded : null,
        ),
      ],
      note: total == 0
          ? '备份中没有作品，请返回选择其他文件。'
          : added == 0
          ? '这些作品已迁入，无需重复添加。'
          : '只迁入作品资料和阅读记录，缺失来源的作品也会保留。请关联书架中的作品后再阅读。',
      action: added > 0 ? '确认迁入' : null,
      count: books.length,
      itemBuilder: (context, index) =>
          _BackupBookPreviewRow(book: books[index]),
    );
  }

  factory MigrationPreview.match(
    TransferData data,
    String from,
    String target,
  ) {
    final chapters = data.records().map(_ChapterMatch.new).toList();
    final matched = data.count('matched');
    final missing = data.count('missing');
    final conflicts = data.count('conflicts');
    final read = data.count('read');
    final bookmarks = data.count('bookmarks');
    int count(_MatchStatus status) =>
        chapters.where((item) => item.status == status).length;
    // 核心已将重号计入冲突。逐项核对后才能按这份预览确认。
    final duplicates = count(_MatchStatus.duplicate);
    if (matched != count(_MatchStatus.matched) ||
        missing != count(_MatchStatus.missing) ||
        conflicts != duplicates + count(_MatchStatus.conflict) ||
        read > matched ||
        bookmarks > matched) {
      throw const FormatException();
    }
    return MigrationPreview._(
      title: '匹配预览',
      description: '原书　$from\n目标　$target',
      fromBook: from,
      targetBook: target,
      summary: '匹配 $matched · 缺失 $missing · 冲突 $conflicts（含重复 $duplicates）',
      stats: <PreviewStatItem>[
        (
          label: '已匹配 $matched 话',
          tone: matched > 0
              ? TransferBadgeTone.emerald
              : TransferBadgeTone.neutral,
          icon: Icons.check_circle_outline_rounded,
        ),
        (label: '未收录 $missing 话', tone: TransferBadgeTone.neutral, icon: null),
        (
          label: '存在冲突 $conflicts',
          tone: conflicts > 0
              ? TransferBadgeTone.warning
              : TransferBadgeTone.neutral,
          icon: conflicts > 0 ? Icons.warning_amber_rounded : null,
        ),
        (
          label: '新增已读 $read',
          tone: TransferBadgeTone.amber,
          icon: Icons.done_all_rounded,
        ),
        (
          label: '新增书签 $bookmarks',
          tone: TransferBadgeTone.amber,
          icon: Icons.bookmark_outline_rounded,
        ),
      ],
      note: matched == 0
          ? '没有可合并的章节。请返回选择其他作品，或打开目标作品更新目录。'
          : '只合并匹配章节的记录，跳过的章节不会补为已读。保留原书、离线文件和较新的阅读位置。',
      action: matched > 0 ? '确认合并' : null,
      count: chapters.length,
      itemBuilder: (context, index) =>
          _ChapterMatchPreviewRow(chapter: chapters[index]),
    );
  }

  Future<bool> confirm(BuildContext context) async {
    return await Navigator.push<bool>(
          context,
          MaterialPageRoute(builder: (_) => this),
        ) ==
        true;
  }

  @override
  Widget build(BuildContext context) {
    final colors = JoveColors.of(context);
    void close(bool confirmed) {
      if (ModalRoute.of(context)?.isCurrent == true) {
        Navigator.pop(context, confirmed);
      }
    }

    final isMatchCompare = fromBook != null && targetBook != null;

    return Scaffold(
      backgroundColor: colors.background,
      appBar: AppBar(title: Text(title)),
      body: SafeArea(
        child: ListView.builder(
          padding: const EdgeInsets.fromLTRB(16, 10, 16, 24),
          itemCount: count + 1,
          itemBuilder: (context, index) {
            if (index == 0) {
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  JoveSurfaceCard(
                    padding: const EdgeInsets.all(15),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if (isMatchCompare) ...[
                          Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Padding(
                                padding: const EdgeInsets.only(top: 5),
                                child: Container(
                                  width: 8,
                                  height: 8,
                                  decoration: BoxDecoration(
                                    shape: BoxShape.circle,
                                    border: Border.all(
                                      color: colors.muted,
                                      width: 1.6,
                                    ),
                                  ),
                                ),
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: Text(
                                  '原书　$fromBook',
                                  style: TextStyle(
                                    fontSize: 13.5,
                                    height: 1.38,
                                    fontWeight: FontWeight.w500,
                                    color: colors.muted,
                                  ),
                                ),
                              ),
                            ],
                          ),
                          Padding(
                            padding: const EdgeInsets.symmetric(vertical: 6),
                            child: Row(
                              children: [
                                Icon(
                                  Icons.south_rounded,
                                  size: 14,
                                  color: colors.accent,
                                ),
                                const SizedBox(width: 6),
                                Expanded(
                                  child: Divider(
                                    color: colors.hairline,
                                    height: 1,
                                    thickness: 0.8,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Padding(
                                padding: const EdgeInsets.only(top: 5),
                                child: Container(
                                  width: 8,
                                  height: 8,
                                  decoration: BoxDecoration(
                                    color: colors.accent,
                                    shape: BoxShape.circle,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: Text(
                                  '目标　$targetBook',
                                  style: TextStyle(
                                    fontSize: 14.5,
                                    height: 1.38,
                                    fontWeight: FontWeight.w700,
                                    color: colors.ink,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ] else
                          Row(
                            children: [
                              Container(
                                width: 32,
                                height: 32,
                                decoration: BoxDecoration(
                                  color: colors.accentContainer,
                                  borderRadius: BorderRadius.circular(9),
                                ),
                                child: Icon(
                                  Icons.inventory_2_outlined,
                                  size: 17,
                                  color: colors.accent,
                                ),
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: Text(
                                  description,
                                  style: TextStyle(
                                    fontSize: 15,
                                    fontWeight: FontWeight.w700,
                                    color: colors.ink,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        const SizedBox(height: 12),
                        Divider(
                          color: colors.hairline,
                          height: 1,
                          thickness: 0.8,
                        ),
                        const SizedBox(height: 12),
                        if (stats.isNotEmpty) ...[
                          Wrap(
                            spacing: 6,
                            runSpacing: 6,
                            children: [
                              for (final stat in stats)
                                TransferMetaBadge(
                                  label: stat.label,
                                  icon: stat.icon,
                                  tone: stat.tone,
                                ),
                            ],
                          ),
                          const SizedBox(height: 8),
                        ],
                        Text(
                          summary,
                          style: TextStyle(
                            fontSize: 12,
                            height: 1.4,
                            fontWeight: FontWeight.w600,
                            color: colors.muted,
                            fontFeatures: const <FontFeature>[
                              FontFeature.tabularFigures(),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 10),
                  DecoratedBox(
                    decoration: BoxDecoration(
                      color: action == null
                          ? colors.accentContainer.withValues(
                              alpha: colors.isDark ? 0.42 : 0.65,
                            )
                          : colors.surfaceContainerLow,
                      borderRadius: BorderRadius.circular(11),
                      border: Border.all(
                        color: action == null
                            ? colors.accent.withValues(
                                alpha: colors.isDark ? 0.40 : 0.26,
                              )
                            : colors.hairline,
                        width: 0.85,
                      ),
                    ),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 10,
                      ),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Padding(
                            padding: const EdgeInsets.only(top: 1),
                            child: Icon(
                              action == null
                                  ? Icons.info_outline_rounded
                                  : Icons.verified_outlined,
                              size: 16,
                              color: action == null
                                  ? colors.accent
                                  : colors.muted,
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              note,
                              style: TextStyle(
                                fontSize: 12.5,
                                height: 1.42,
                                color: action == null
                                    ? colors.onAccentContainer
                                    : colors.muted,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(height: 14),
                ],
              );
            }
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Divider(color: colors.hairline, height: 1, thickness: 0.8),
                itemBuilder(context, index - 1),
                if (index == count)
                  Divider(color: colors.hairline, height: 1, thickness: 0.8),
              ],
            );
          },
        ),
      ),
      bottomNavigationBar: DecoratedBox(
        decoration: BoxDecoration(
          color: colors.isAmoled ? colors.surfaceContainerLow : colors.surface,
          border: Border(top: BorderSide(color: colors.hairline, width: 0.8)),
        ),
        child: SafeArea(
          top: false,
          minimum: const EdgeInsets.fromLTRB(16, 8, 16, 8),
          child: Row(
            children: [
              OutlinedButton(
                onPressed: () => close(false),
                style: OutlinedButton.styleFrom(
                  foregroundColor: colors.ink,
                  side: BorderSide(color: colors.hairline, width: 1),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 18,
                    vertical: 10,
                  ),
                  minimumSize: const Size(64, 40),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12),
                  ),
                ),
                child: Text(action == null ? '返回' : '取消'),
              ),
              if (action != null) ...[
                const SizedBox(width: 12),
                Expanded(
                  child: FilledButton(
                    onPressed: () => close(true),
                    style: FilledButton.styleFrom(
                      backgroundColor: colors.accent,
                      foregroundColor: colors.onAccent,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 10,
                      ),
                      minimumSize: const Size(88, 40),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(12),
                      ),
                    ),
                    child: Text(action!, textAlign: TextAlign.center),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _BackupBookPreviewRow extends StatelessWidget {
  const _BackupBookPreviewRow({required this.book});

  final MigrationBook book;

  @override
  Widget build(BuildContext context) {
    final colors = JoveColors.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 11),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            book.title,
            style: TextStyle(
              fontSize: 14,
              fontWeight: FontWeight.w700,
              color: colors.ink,
            ),
          ),
          const SizedBox(height: 6),
          Wrap(
            spacing: 6,
            runSpacing: 5,
            children: [
              TransferMetaBadge(
                label: book.source,
                tone: TransferBadgeTone.neutral,
              ),
              TransferMetaBadge(
                label:
                    '${book.chapters} 话 · 已读 ${book.read} · 书签 ${book.bookmarks}',
                tone: TransferBadgeTone.amber,
              ),
              if (book.categories.isNotEmpty)
                TransferMetaBadge(
                  label: book.categories,
                  icon: Icons.label_outline_rounded,
                  tone: TransferBadgeTone.neutral,
                ),
            ],
          ),
        ],
      ),
    );
  }
}

class _ChapterMatchPreviewRow extends StatelessWidget {
  const _ChapterMatchPreviewRow({required this.chapter});

  final _ChapterMatch chapter;

  @override
  Widget build(BuildContext context) {
    final colors = JoveColors.of(context);
    final statusText = chapter.target.isEmpty
        ? chapter.status.label
        : '${chapter.status.label} · ${chapter.target}';
    final isMatched = chapter.status == _MatchStatus.matched;
    final isMissing = chapter.status == _MatchStatus.missing;

    final Widget indicator;
    final Color statusColor;
    if (isMatched) {
      statusColor = colors.ok;
      indicator = Container(
        width: 14,
        height: 14,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: colors.ok.withValues(alpha: colors.isDark ? 0.18 : 0.14),
          shape: BoxShape.circle,
        ),
        child: Container(
          width: 7,
          height: 7,
          decoration: BoxDecoration(color: colors.ok, shape: BoxShape.circle),
        ),
      );
    } else if (isMissing) {
      statusColor = colors.muted;
      indicator = Container(
        width: 14,
        height: 14,
        alignment: Alignment.center,
        child: Container(
          width: 6.5,
          height: 6.5,
          decoration: BoxDecoration(
            color: colors.subtle.withValues(alpha: 0.7),
            shape: BoxShape.circle,
          ),
        ),
      );
    } else {
      statusColor = colors.warning;
      indicator = Icon(
        Icons.warning_amber_rounded,
        size: 15,
        color: colors.warning,
      );
    }

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 10),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(padding: const EdgeInsets.only(top: 3), child: indicator),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  chapter.title,
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: isMissing ? FontWeight.w500 : FontWeight.w600,
                    color: isMissing ? colors.muted : colors.ink,
                    fontFeatures: const <FontFeature>[
                      FontFeature.tabularFigures(),
                    ],
                  ),
                ),
                const SizedBox(height: 4),
                if (isMatched || isMissing)
                  Text(
                    statusText,
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: isMatched ? FontWeight.w600 : FontWeight.w500,
                      color: statusColor,
                      fontFeatures: const <FontFeature>[
                        FontFeature.tabularFigures(),
                      ],
                    ),
                  )
                else
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 7,
                      vertical: 2,
                    ),
                    decoration: ShapeDecoration(
                      color: colors.warning.withValues(
                        alpha: colors.isDark ? 0.14 : 0.11,
                      ),
                      shape: StadiumBorder(
                        side: BorderSide(
                          color: colors.warning.withValues(
                            alpha: colors.isDark ? 0.42 : 0.30,
                          ),
                          width: 0.8,
                        ),
                      ),
                    ),
                    child: Text(
                      statusText,
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w700,
                        color: statusColor,
                        fontFeatures: const <FontFeature>[
                          FontFeature.tabularFigures(),
                        ],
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
