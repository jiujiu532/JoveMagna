import 'package:material_ui/material_ui.dart';

import '../core/core_api.dart';
import '../core/models.dart';
import '../core/theme.dart';
import 'glass_surface.dart';
import 'local_books_widgets.dart';
import 'migration_preview.dart';

class MigrationPage extends StatefulWidget {
  const MigrationPage({
    super.key,
    required this.transfer,
    required this.api,
    required this.onChanged,
    required this.onOpen,
  });

  final TransferApi transfer;
  final CoreApi api;
  final Future<void> Function() onChanged;
  final void Function(String sourceId, String bookId) onOpen;

  @override
  State<MigrationPage> createState() => _MigrationPageState();
}

class _MigrationPageState extends State<MigrationPage> {
  Future<List<MigrationBook>>? _books;
  final _scroll = ScrollController();
  String? _progress;
  String? _message;
  ShelfEntry? _target;
  bool _error = false;
  bool _success = false;

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  Future<List<MigrationBook>> _load() async {
    final result = await widget.transfer.request('/v1/migration/books');
    final books = result.records().map(MigrationBook.new).toList();
    if (books.any((book) => book.id.isEmpty)) throw const FormatException();
    return books;
  }

  void _refresh() => setState(() => _books = null);

  void _begin(String progress) {
    setState(() {
      _progress = progress;
      _message = null;
      _error = false;
      _success = false;
      _target = null;
    });
  }

  void _finish(
    String? message, {
    bool error = false,
    bool success = false,
    ShelfEntry? target,
  }) {
    if (!mounted) return;
    setState(() {
      _progress = null;
      _message = message;
      _error = error;
      _success = success;
      _target = target;
    });
    if (message != null && _scroll.hasClients) _scroll.jumpTo(0);
  }

  Future<String> _commit(String previewId, {ShelfEntry? target}) async {
    final transfer = widget.transfer;
    final notify = widget.onChanged;
    final importing = target == null;
    setState(() => _progress = importing ? '正在迁入作品…' : '正在合并阅读记录…');
    final result = await transfer.request(
      importing ? '/v1/migration/apply' : '/v1/migration/merge',
      {'previewId': previewId},
    );
    var message = importing
        ? '已迁入 ${result.count('added')} 本，跳过重复 ${result.count('duplicates')} 本'
        : '已合并到《${target.title}》，匹配 ${result.count('matched')} 话，已读 ${result.count('read')}，书签 ${result.count('bookmarks')}';
    // 即使用户在提交后返回，主壳也需要同步这次写入。
    try {
      await notify();
    } catch (_) {
      message += '。书架刷新失败，请重新载入书架';
    }
    if (mounted) _refresh();
    return message;
  }

  Future<void> _import() async {
    if (_progress != null) return;
    final transfer = widget.transfer;
    _begin('正在读取备份…');
    String? fileId, message;
    var error = false;
    var success = false;
    var confirmed = false;
    try {
      final file = await transfer.pick('migration');
      if (file == null) return;
      fileId = file.fileId;
      if (!mounted) return;
      final result = await transfer.request('/v1/migration/preview', {
        'fileId': fileId,
      });
      if (!mounted) return;
      final preview = MigrationPreview.backup(result, file.title);
      final previewId = preview.action == null
          ? ''
          : result.identifier('previewId');
      confirmed = await preview.confirm(context);
      if (!mounted || !confirmed || previewId.isEmpty) return;
      message = await _commit(previewId);
      success = true;
    } catch (_) {
      error = true;
      message = confirmed
          ? '迁入未能确认，请刷新列表后重新选择备份。重复作品会跳过。'
          : '无法预览，请重新选择完整的 Mihon 或 Tachiyomi 备份。';
    } finally {
      if (fileId != null) {
        await discardTransferFile(transfer, fileId, () {
          message = '${message == null ? '' : '$message。'}未能清理临时文件';
        });
      }
      _finish(message, error: error, success: success);
    }
  }

  String _shelfTitle(ShelfEntry entry) =>
      '${entry.title}（${transferSource(entry.sourceId)}）';

  Future<ShelfEntry?> _choose(List<ShelfEntry> books, {String? from}) {
    return pickTransferItem<ShelfEntry>(
      context,
      title: from == null ? '选择原书' : '选择目标作品',
      description: from == null
          ? '从书架选择要换源的作品，原书和离线文件会保留。'
          : '为《$from》选择书架中的另一版本，下一步预览章节匹配。',
      items: books,
      label: (entry) => entry.title,
      subtitle: (entry) =>
          '${transferSource(entry.sourceId)} · ${entry.bookId}',
    );
  }

  Future<void> _match([MigrationBook? book]) async {
    if (_progress != null) return;
    _begin('正在读取书架…');
    ShelfEntry? target;
    String? message;
    var error = false;
    var success = false;
    var failure = '书架加载失败，请再试一次。';
    try {
      final shelf = await widget.api.listShelf();
      if (!mounted) return;
      if (shelf.isEmpty || (book == null && shelf.length < 2)) {
        message = book == null
            ? '换源需要两个版本。请先把原书和目标作品都加入书架。'
            : '书架还没有作品。请先把目标作品加入书架，再来关联。';
        return;
      }
      final original = book == null ? await _choose(shelf) : null;
      if (!mounted || (book == null && original == null)) return;
      final from = book == null
          ? _shelfTitle(original!)
          : '${book.title}（${book.source}）';
      final candidates = shelf
          .where((item) => item.bookKey != original?.bookKey)
          .toList();
      final chosen = await _choose(candidates, from: from);
      if (!mounted || chosen == null) return;
      target = chosen;
      failure = '无法匹配，请打开作品更新目录后重试，或选择其他目标作品。';
      setState(() => _progress = '正在逐章匹配…');
      final result = await widget.transfer.request('/v1/migration/match', {
        if (book != null) 'id': book.id else 'fromBookKey': original!.bookKey,
        'targetBookKey': chosen.bookKey,
      });
      if (!mounted) return;
      final preview = MigrationPreview.match(result, from, _shelfTitle(chosen));
      final previewId = preview.action == null
          ? ''
          : result.identifier('previewId');
      if (!await preview.confirm(context) || !mounted || previewId.isEmpty) {
        return;
      }
      failure = '合并未能确认，请刷新目录并重新匹配。';
      message = await _commit(previewId, target: chosen);
      success = true;
    } catch (_) {
      error = true;
      message = failure;
    } finally {
      _finish(message, error: error, success: success, target: target);
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = JoveColors.of(context);
    final busy = _progress != null;
    final notice = _progress ?? _message;
    final target = _target;
    return Scaffold(
      backgroundColor: colors.background,
      appBar: AppBar(
        title: const Text('迁入与换源'),
        actions: [
          IconButton(
            tooltip: '刷新迁入列表',
            icon: const Icon(Icons.refresh_rounded),
            onPressed: busy ? null : _refresh,
          ),
        ],
      ),
      body: SafeArea(
        child: FutureBuilder<List<MigrationBook>>(
          future: _books ??= _load(),
          builder: (context, snapshot) {
            final books = snapshot.data ?? const <MigrationBook>[];
            final ready =
                snapshot.connectionState != ConnectionState.waiting &&
                !snapshot.hasError;
            return ListView.builder(
              controller: _scroll,
              padding: const EdgeInsets.fromLTRB(16, 10, 16, 32),
              itemCount: 1 + books.length,
              itemBuilder: (context, index) {
                if (index == 0) {
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      JoveSurfaceCard(
                        padding: const EdgeInsets.all(16),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Container(
                                  width: 34,
                                  height: 34,
                                  decoration: BoxDecoration(
                                    color: colors.accentContainer,
                                    borderRadius: BorderRadius.circular(10),
                                  ),
                                  child: Icon(
                                    Icons.move_to_inbox_rounded,
                                    size: 18,
                                    color: colors.accent,
                                  ),
                                ),
                                const SizedBox(width: 10),
                                Expanded(
                                  child: Text(
                                    '从备份迁入',
                                    style: TextStyle(
                                      fontSize: 16,
                                      fontWeight: FontWeight.w700,
                                      color: colors.ink,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 8),
                            Text(
                              '选择 Mihon 或 Tachiyomi 备份，预览并确认后再迁入。',
                              style: TextStyle(
                                fontSize: 13,
                                height: 1.42,
                                color: colors.muted,
                              ),
                            ),
                            const SizedBox(height: 14),
                            Wrap(
                              spacing: 10,
                              runSpacing: 8,
                              children: [
                                FilledButton.icon(
                                  onPressed: busy ? null : _import,
                                  icon: const Icon(
                                    Icons.file_open_outlined,
                                    size: 18,
                                  ),
                                  label: const Text('选择备份'),
                                ),
                                OutlinedButton.icon(
                                  onPressed: busy ? null : () => _match(),
                                  icon: Icon(
                                    Icons.swap_horiz_rounded,
                                    size: 18,
                                    color: busy ? colors.subtle : colors.muted,
                                  ),
                                  label: const Text('书架换源'),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                      if (notice != null)
                        TransferNotice(
                          notice,
                          error: _error,
                          success: _success,
                          busy: busy,
                          onOpen: target == null
                              ? null
                              : () => widget.onOpen(
                                  target.sourceId,
                                  target.bookId,
                                ),
                        ),
                      const SizedBox(height: 24),
                      JoveSectionHeader(
                        title: '已迁入的作品',
                        subtitle: ready && books.isNotEmpty
                            ? '缺少来源的作品会保留在这里。关联书架中的版本后，可在目标作品中阅读。'
                            : '',
                        trailing: ready && books.isNotEmpty
                            ? TransferMetaBadge(
                                label: '待关联 ${books.length}',
                                tone: TransferBadgeTone.warning,
                              )
                            : null,
                      ),
                      const SizedBox(height: 10),
                      if (snapshot.connectionState == ConnectionState.waiting)
                        const Padding(
                          padding: EdgeInsets.symmetric(vertical: 8),
                          child: LinearProgressIndicator(
                            semanticsLabel: '正在读取迁入列表',
                          ),
                        )
                      else if (snapshot.hasError) ...[
                        const TransferNotice('迁入列表加载失败', error: true),
                        const SizedBox(height: 8),
                        Align(
                          alignment: Alignment.centerLeft,
                          child: OutlinedButton.icon(
                            onPressed: busy ? null : _refresh,
                            icon: const Icon(Icons.refresh_rounded, size: 17),
                            label: const Text('重新加载'),
                          ),
                        ),
                      ] else if (books.isEmpty)
                        JoveSurfaceCard(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 18,
                            vertical: 22,
                          ),
                          color: colors.surfaceContainerLow,
                          child: Row(
                            children: [
                              Container(
                                width: 40,
                                height: 40,
                                decoration: BoxDecoration(
                                  color: colors.surface,
                                  borderRadius: BorderRadius.circular(12),
                                  border: Border.all(
                                    color: colors.hairline,
                                    width: 0.85,
                                  ),
                                ),
                                child: Icon(
                                  Icons.collections_bookmark_outlined,
                                  size: 20,
                                  color: colors.muted,
                                ),
                              ),
                              const SizedBox(width: 12),
                              Expanded(
                                child: Text(
                                  '还没有迁入作品。已有两个版本在书架上？可直接选择「书架换源」。',
                                  style: TextStyle(
                                    fontSize: 13,
                                    height: 1.42,
                                    color: colors.muted,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                    ],
                  );
                }
                final book = books[index - 1];
                return Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: _MigrationBookCard(
                    book: book,
                    busy: busy,
                    onMatch: () => _match(book),
                  ),
                );
              },
            );
          },
        ),
      ),
    );
  }
}

class _MigrationBookCard extends StatelessWidget {
  const _MigrationBookCard({
    required this.book,
    required this.busy,
    required this.onMatch,
  });

  final MigrationBook book;
  final bool busy;
  final VoidCallback onMatch;

  @override
  Widget build(BuildContext context) {
    final colors = JoveColors.of(context);
    final linkButton = OutlinedButton(
      onPressed: busy ? null : onMatch,
      style: OutlinedButton.styleFrom(
        foregroundColor: colors.isDark
            ? colors.accent
            : colors.onAccentContainer,
        backgroundColor: !busy
            ? colors.accentContainer.withValues(
                alpha: colors.isDark ? 0.34 : 0.56,
              )
            : Colors.transparent,
        side: BorderSide(
          color: !busy
              ? colors.accent.withValues(alpha: colors.isDark ? 0.50 : 0.36)
              : colors.hairline,
          width: 0.9,
        ),
        padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 7),
        minimumSize: const Size(48, 36),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        shape: const StadiumBorder(),
        textStyle: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700),
      ),
      child: const Text('关联'),
    );

    return JoveSurfaceCard(
      padding: EdgeInsets.zero,
      child: Material(
        type: MaterialType.transparency,
        child: InkWell(
          borderRadius: BorderRadius.circular(14),
          onTap: busy ? null : onMatch,
          child: Padding(
            padding: const EdgeInsets.all(13),
            child: LayoutBuilder(
              builder: (context, bounds) {
                final scaledFont = MediaQuery.textScalerOf(context).scale(14);
                final stackTrailing = bounds.maxWidth < 290 && scaledFont >= 20;
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                book.title,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 14.5,
                                  fontWeight: FontWeight.w700,
                                  height: 1.32,
                                  color: colors.ink,
                                ),
                              ),
                              const SizedBox(height: 8),
                              Wrap(
                                spacing: 6,
                                runSpacing: 5,
                                children: [
                                  const TransferMetaBadge(
                                    label: '缺失来源 · 待关联',
                                    icon: Icons.link_off_rounded,
                                    tone: TransferBadgeTone.warning,
                                  ),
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
                        ),
                        if (!stackTrailing) ...[
                          const SizedBox(width: 10),
                          linkButton,
                        ],
                      ],
                    ),
                    if (stackTrailing) ...[
                      const SizedBox(height: 8),
                      Align(
                        alignment: Alignment.centerRight,
                        child: linkButton,
                      ),
                    ],
                  ],
                );
              },
            ),
          ),
        ),
      ),
    );
  }
}
