import 'package:material_ui/material_ui.dart';

import '../core/core_api.dart';
import '../core/privacy_controller.dart';
import '../core/theme.dart';
import 'cover_image.dart';
import 'glass_surface.dart';
import 'local_books_widgets.dart';

class LocalBooksPage extends StatefulWidget {
  const LocalBooksPage({
    super.key,
    required this.transfer,
    required this.api,
    required this.onChanged,
    required this.onOpen,
  });

  final TransferApi transfer;
  final CoreApi api;
  final Future<void> Function() onChanged;
  final void Function(String sourceId, String bookId, String title) onOpen;

  @override
  State<LocalBooksPage> createState() => _LocalBooksPageState();
}

typedef _Chapter = ({String id, String title});

class _OfflineBook {
  _OfflineBook(TransferData data)
    : key = data.identifier('bookKey'),
      id = data.identifier('bookId'),
      source = data.identifier('sourceId'),
      title = data.label('title', '未命名漫画'),
      chapters = [
        for (final chapter in data.records('chapters'))
          (
            id: chapter.identifier('id'),
            title: chapter.label('title', '未命名章节'),
          ),
      ];

  final String key, id, source, title;
  final List<_Chapter> chapters;
}

class _LocalBooksPageState extends State<LocalBooksPage> {
  Future<List<_OfflineBook>>? _books;
  String? _progress;
  String? _message;
  String? _importedId;
  String _importedTitle = '';
  String? _exportKey;
  bool _error = false;
  bool _success = false;

  Future<List<_OfflineBook>> _load() async {
    final result = await widget.transfer.request('/v1/local/books');
    return result.records().map(_OfflineBook.new).toList();
  }

  void _refresh() => setState(() => _books = null);

  void _begin(String progress, {String? exportKey}) {
    setState(() {
      _progress = progress;
      _message = null;
      _importedId = null;
      _exportKey = exportKey;
      _error = false;
      _success = false;
    });
  }

  void _finish(
    String? message, {
    bool error = false,
    bool success = false,
    String? id,
  }) {
    if (!mounted) return;
    setState(() {
      _progress = null;
      _message = message;
      _error = error;
      _success = success;
      _importedId = id;
    });
  }

  Future<void> _import(String kind) async {
    if (_progress != null) return;
    final transfer = widget.transfer;
    final notify = widget.onChanged;
    _begin(kind == 'folder' ? '正在读取图片目录…' : '正在读取漫画文件…');
    String? fileId, message, bookId;
    var error = false;
    var success = false;
    try {
      final file = await transfer.pick(kind);
      if (file == null) return;
      fileId = file.fileId;
      if (!mounted) return;
      setState(() => _progress = '正在导入《${file.title}》…');
      final result = await transfer.request('/v1/local/import', {
        'fileId': fileId,
        'title': file.title,
        'format': file.format,
      });
      final title = result.label('title', file.title);
      final duplicate = result['duplicate'] == true;
      final action = result['repaired'] == true
          ? '已修复'
          : duplicate
          ? '已存在'
          : '已导入';
      message =
          '《$title》$action，${result.count('chapterCount')} 话，共 ${result.count('pageCount')} 页';
      bookId = result.identifier('bookId');
      _importedTitle = title;
      success = !duplicate;
      try {
        await notify();
      } catch (_) {
        message += '。书架刷新失败，请重新载入书架';
      }
      if (mounted) _refresh();
    } catch (_) {
      error = true;
      message = '导入失败，请检查文件是否完整、是否包含图片，以及设备剩余空间后重试。';
    } finally {
      if (fileId != null) {
        await discardTransferFile(transfer, fileId, () {
          message = '${message ?? ''}。未能清理临时文件';
        });
      }
      _finish(message, error: error, success: success, id: bookId);
    }
  }

  Future<void> _export(_OfflineBook book) async {
    if (_progress != null) return;
    final transfer = widget.transfer;
    _begin('请选择导出范围', exportKey: book.key);
    String? fileId, message;
    var error = false;
    var success = false;
    try {
      final chapter = await pickTransferItem<_Chapter>(
        context,
        title: '导出为 CBZ',
        description:
            '《${book.title}》共 ${book.chapters.length} 话已离线。可导出全部离线章节，或选择下方单章。',
        items: book.chapters,
        label: (chapter) => chapter.title,
        firstAction: (context) {
          final sheetColors = JoveColors.of(context);
          return DecoratedBox(
            decoration: BoxDecoration(
              color: sheetColors.accentContainer.withValues(
                alpha: sheetColors.isDark ? 0.55 : 0.76,
              ),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(
                color: sheetColors.accent.withValues(
                  alpha: sheetColors.isDark ? 0.48 : 0.34,
                ),
                width: 0.9,
              ),
            ),
            child: Material(
              type: MaterialType.transparency,
              child: InkWell(
                borderRadius: BorderRadius.circular(12),
                onTap: () {
                  if (ModalRoute.of(context)?.isCurrent == true) {
                    Navigator.pop(context, (id: '', title: ''));
                  }
                },
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 12,
                  ),
                  child: Row(
                    children: [
                      Container(
                        width: 36,
                        height: 36,
                        decoration: BoxDecoration(
                          color: sheetColors.accent.withValues(
                            alpha: sheetColors.isDark ? 0.18 : 0.12,
                          ),
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: Icon(
                          Icons.collections_bookmark_outlined,
                          size: 19,
                          color: sheetColors.accent,
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              '导出整书',
                              style: TextStyle(
                                fontSize: 14.5,
                                fontWeight: FontWeight.w700,
                                color: sheetColors.onAccentContainer,
                              ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              '打包全部 ${book.chapters.length} 话离线章节为单个 CBZ',
                              style: TextStyle(
                                fontSize: 12,
                                color: sheetColors.onAccentContainer.withValues(
                                  alpha: 0.78,
                                ),
                                fontFeatures: const <FontFeature>[
                                  FontFeature.tabularFigures(),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 8),
                      Icon(
                        Icons.chevron_right_rounded,
                        size: 20,
                        color: sheetColors.accent,
                      ),
                    ],
                  ),
                ),
              ),
            ),
          );
        },
      );
      if (!mounted || chapter == null) return;
      setState(() => _progress = '正在打包离线章节…');
      final result = await transfer.request('/v1/local/export', {
        'bookKey': book.key,
        'chapterId': chapter.id,
        if (chapter.id.isEmpty)
          'chapterIds': book.chapters.map((c) => c.id).toList(),
      });
      fileId = result.identifier('fileId');
      if (!mounted) return;
      final chapterCount = result.count('chapterCount');
      final pageCount = result.count('pageCount');
      if (chapterCount != (chapter.id.isEmpty ? book.chapters.length : 1) ||
          pageCount == 0) {
        throw const FormatException();
      }
      var title = result
          .label('title', book.title)
          .replaceFirst(RegExp(r'\.cbz$', caseSensitive: false), '');
      if (chapter.id.isNotEmpty && title == book.title) {
        title += ' - ${chapter.title}';
      }
      final name = title
          .replaceAll(RegExp(r'[\\/:*?"<>|\x00-\x1f]'), '_')
          .trim();
      setState(() => _progress = '请选择保存位置…');
      final privacy = PrivacyController.forApi(widget.api);
      // 选择面板刚弹出时，继承的 isCurrent 快照可能还没刷新。读取路由自身的即时状态。
      final lifecycle = WidgetsBinding.instance.lifecycleState;
      if (privacy?.obscured == true ||
          privacy?.foreground == false ||
          ModalRoute.of(context)?.isCurrent != true ||
          (lifecycle != null && lifecycle != AppLifecycleState.resumed)) {
        message = '已暂停另存，回到本页后请重新导出。';
        return;
      }
      final saved = await transfer.save(
        fileId,
        '${name.isEmpty ? '漫画' : name}.cbz',
      );
      success = saved;
      message = saved ? '已保存 CBZ，$chapterCount 话，共 $pageCount 页' : '已取消保存';
    } catch (_) {
      error = true;
      message = '导出失败，请检查离线章节是否完整，或换个保存位置重试。';
    } finally {
      if (fileId != null) {
        await discardTransferFile(transfer, fileId, () {
          message = '${message ?? ''}。未能清理临时文件';
        });
      }
      _finish(message, error: error, success: success);
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = JoveColors.of(context);
    final busy = _progress != null;
    final notice = _progress ?? _message;
    final importedId = _importedId;
    return Scaffold(
      backgroundColor: colors.background,
      appBar: AppBar(
        title: const Text('本地漫画'),
        actions: [
          IconButton(
            tooltip: '刷新离线列表',
            icon: const Icon(Icons.refresh_rounded),
            onPressed: busy ? null : _refresh,
          ),
        ],
      ),
      body: SafeArea(
        child: FutureBuilder<List<_OfflineBook>>(
          future: _books ??= _load(),
          builder: (context, snapshot) {
            final books = snapshot.data ?? const <_OfflineBook>[];
            final ready =
                snapshot.connectionState != ConnectionState.waiting &&
                !snapshot.hasError;
            return ListView.builder(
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
                                    Icons.library_add_outlined,
                                    size: 18,
                                    color: colors.accent,
                                  ),
                                ),
                                const SizedBox(width: 10),
                                Expanded(
                                  child: Text(
                                    '导入漫画',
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
                              '支持 CBZ、ZIP、PDF、图片型 EPUB 和图片目录。导入后可离线阅读。',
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
                                  onPressed: busy
                                      ? null
                                      : () => _import('comic'),
                                  icon: const Icon(
                                    Icons.note_add_outlined,
                                    size: 18,
                                  ),
                                  label: const Text('选择文件'),
                                ),
                                OutlinedButton.icon(
                                  onPressed: busy
                                      ? null
                                      : () => _import('folder'),
                                  icon: Icon(
                                    Icons.folder_open_rounded,
                                    size: 18,
                                    color: busy ? colors.subtle : colors.muted,
                                  ),
                                  label: const Text('图片目录'),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                      if (_exportKey == null && notice != null)
                        TransferNotice(
                          notice,
                          error: _error,
                          success: _success,
                          busy: busy,
                          onOpen: importedId == null
                              ? null
                              : () => widget.onOpen(
                                  'local',
                                  importedId,
                                  _importedTitle,
                                ),
                        ),
                      const SizedBox(height: 24),
                      JoveSectionHeader(
                        title: '离线作品',
                        subtitle: ready && books.isNotEmpty
                            ? '点书名打开作品，或导出单章、整书为 CBZ。'
                            : '',
                        trailing: ready && books.isNotEmpty
                            ? TransferMetaBadge(
                                label: '${books.length} 本',
                                tone: TransferBadgeTone.amber,
                              )
                            : null,
                      ),
                      const SizedBox(height: 10),
                      if (snapshot.connectionState == ConnectionState.waiting)
                        const Padding(
                          padding: EdgeInsets.symmetric(vertical: 8),
                          child: LinearProgressIndicator(
                            semanticsLabel: '正在读取离线作品',
                          ),
                        )
                      else if (snapshot.hasError) ...[
                        const TransferNotice('离线列表加载失败', error: true),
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
                                  Icons.inventory_2_outlined,
                                  size: 20,
                                  color: colors.muted,
                                ),
                              ),
                              const SizedBox(width: 12),
                              Expanded(
                                child: Text(
                                  '还没有离线作品。导入漫画或下载章节后，就能从这里导出。',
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
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      _OfflineBookCard(
                        api: widget.api,
                        book: book,
                        busy: busy,
                        onOpen: () =>
                            widget.onOpen(book.source, book.id, book.title),
                        onExport: book.chapters.isEmpty
                            ? null
                            : () => _export(book),
                      ),
                      if (notice != null && _exportKey == book.key)
                        TransferNotice(
                          notice,
                          error: _error,
                          success: _success,
                          busy: busy,
                        ),
                    ],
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

class _OfflineBookCard extends StatelessWidget {
  const _OfflineBookCard({
    required this.api,
    required this.book,
    required this.busy,
    required this.onOpen,
    required this.onExport,
  });

  final CoreApi api;
  final _OfflineBook book;
  final bool busy;
  final VoidCallback onOpen;
  final VoidCallback? onExport;

  @override
  Widget build(BuildContext context) {
    final colors = JoveColors.of(context);
    final isLocal = book.source == 'local';
    final exportEnabled = !busy && onExport != null;

    final exportButton = OutlinedButton(
      onPressed: exportEnabled ? onExport : null,
      style: OutlinedButton.styleFrom(
        foregroundColor: colors.isDark
            ? colors.accent
            : colors.onAccentContainer,
        backgroundColor: exportEnabled
            ? colors.accentContainer.withValues(
                alpha: colors.isDark ? 0.34 : 0.56,
              )
            : Colors.transparent,
        side: BorderSide(
          color: exportEnabled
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
      child: const Text('导出'),
    );

    return JoveSurfaceCard(
      padding: EdgeInsets.zero,
      child: Material(
        type: MaterialType.transparency,
        child: InkWell(
          borderRadius: BorderRadius.circular(14),
          onTap: busy ? null : onOpen,
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: LayoutBuilder(
              builder: (context, bounds) {
                final scaledFont = MediaQuery.textScalerOf(context).scale(14);
                final stackTrailing = bounds.maxWidth < 290 && scaledFont >= 20;
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.center,
                      children: [
                        JoveCoverImage(
                          api: api,
                          sourceId: book.source,
                          bookId: book.id,
                          coverUrl: '',
                          localOnly: true,
                          title: '',
                          width: stackTrailing ? 36 : 42,
                          height: stackTrailing ? 50 : 58,
                          radius: 8,
                          showShadow: false,
                        ),
                        const SizedBox(width: 12),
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
                                  height: 1.3,
                                  color: colors.ink,
                                ),
                              ),
                              const SizedBox(height: 6),
                              Wrap(
                                spacing: 6,
                                runSpacing: 5,
                                children: [
                                  TransferMetaBadge(
                                    label: transferSource(book.source),
                                    icon: isLocal
                                        ? Icons.folder_special_outlined
                                        : Icons.public_rounded,
                                    tone: isLocal
                                        ? TransferBadgeTone.amber
                                        : TransferBadgeTone.neutral,
                                  ),
                                  TransferMetaBadge(
                                    label: '已离线 ${book.chapters.length} 话',
                                    tone: TransferBadgeTone.emerald,
                                  ),
                                ],
                              ),
                            ],
                          ),
                        ),
                        if (!stackTrailing) ...[
                          const SizedBox(width: 10),
                          exportButton,
                        ],
                      ],
                    ),
                    if (stackTrailing) ...[
                      const SizedBox(height: 8),
                      Align(
                        alignment: Alignment.centerRight,
                        child: exportButton,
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
