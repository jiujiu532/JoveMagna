import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../core/core_api.dart';
import '../core/haptics.dart';
import '../core/keyword_blocker.dart';
import '../core/models.dart';
import '../core/motion_tokens.dart';
import '../core/tag_translations.dart';
import '../core/theme.dart';

/// 0.8.0 关键词 / 独立词 / 精确标签屏蔽规则管理抽屉（纯本地判定，零额外上游请求）。
class KeywordBlockSheet extends StatefulWidget {
  const KeywordBlockSheet({
    super.key,
    required this.discoverFav,
    required this.initialRules,
    required this.onRulesChanged,
    this.initialPattern = '',
    this.initialMatchType = 'contains',
    this.initialScope = 'all',
  });

  final DiscoverFavApi discoverFav;
  final List<KeywordBlockRule> initialRules;
  final ValueChanged<List<KeywordBlockRule>> onRulesChanged;
  final String initialPattern;
  final String initialMatchType;
  final String initialScope;

  static Future<void> show(
    BuildContext context, {
    required DiscoverFavApi discoverFav,
    required List<KeywordBlockRule> initialRules,
    required ValueChanged<List<KeywordBlockRule>> onRulesChanged,
    String initialPattern = '',
    String initialMatchType = 'contains',
    String initialScope = 'all',
  }) {
    return showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: Colors.transparent,
      builder: (_) => KeywordBlockSheet(
        discoverFav: discoverFav,
        initialRules: initialRules,
        onRulesChanged: onRulesChanged,
        initialPattern: initialPattern,
        initialMatchType: initialMatchType,
        initialScope: initialScope,
      ),
    );
  }

  @override
  State<KeywordBlockSheet> createState() => _KeywordBlockSheetState();
}

class _KeywordBlockSheetState extends State<KeywordBlockSheet> {
  late final TextEditingController _patternCtrl = TextEditingController(
    text: widget.initialPattern,
  );
  final TextEditingController _testCtrl = TextEditingController();
  late List<KeywordBlockRule> _rules = List<KeywordBlockRule>.of(
    widget.initialRules,
  );
  late String _matchType = widget.initialMatchType;
  late String _scope = widget.initialScope;
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _patternCtrl.dispose();
    _testCtrl.dispose();
    super.dispose();
  }

  String get _patternHint => switch (_matchType) {
    'word' => '输入独立词（如 BL，不误伤 Black）…',
    'tag_exact' => '输入精确标签（中英互通，如 恋爱 / romance）…',
    _ => '输入包含的屏蔽词…',
  };

  Future<void> _addRule() async {
    final pattern = _patternCtrl.text.trim();
    if (pattern.isEmpty || _busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final effectiveScope = _matchType == 'tag_exact' ? 'tag' : _scope;
      await widget.discoverFav.saveBlockRule(
        KeywordBlockRule(
          pattern: pattern,
          matchType: _matchType,
          scope: effectiveScope,
          enabled: true,
        ),
      );
      final fresh = await widget.discoverFav.listBlockRules();
      if (!mounted) return;
      _patternCtrl.clear();
      setState(() {
        _rules = fresh;
        _busy = false;
      });
      widget.onRulesChanged(fresh);
    } catch (_) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = '保存屏蔽规则失败，请重试';
        });
      }
    }
  }

  Future<void> _toggleRule(KeywordBlockRule rule, bool enabled) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.discoverFav.saveBlockRule(rule.copyWith(enabled: enabled));
      final fresh = await widget.discoverFav.listBlockRules();
      if (!mounted) return;
      setState(() {
        _rules = fresh;
        _busy = false;
      });
      widget.onRulesChanged(fresh);
    } catch (_) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = '更新规则状态失败，请重试';
        });
      }
    }
  }

  Future<void> _deleteRule(KeywordBlockRule rule) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final fresh = await widget.discoverFav.deleteBlockRule(rule.id);
      if (!mounted) return;
      setState(() {
        _rules = fresh;
        _busy = false;
      });
      widget.onRulesChanged(fresh);
    } catch (_) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = '删除规则失败，请重试';
        });
      }
    }
  }

  List<KeywordBlockHit> _evaluatePreview(String sample) {
    final trimmed = sample.trim();
    if (trimmed.isEmpty) return const <KeywordBlockHit>[];
    final draftPattern = _patternCtrl.text.trim();
    final activeRules = <KeywordBlockRule>[
      if (draftPattern.isNotEmpty)
        KeywordBlockRule(
          id: '__draft__',
          pattern: draftPattern,
          matchType: _matchType,
          scope: _matchType == 'tag_exact' ? 'tag' : _scope,
          enabled: true,
        ),
      ..._rules,
    ];
    final splitTags = trimmed
        .split(RegExp(r'[,，/、|]+'))
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toSet();
    splitTags.add(trimmed);
    final probeItem = MangaSummary(
      sourceId: 'preview',
      bookId: 'preview',
      bookKey: 'preview::0',
      title: trimmed,
      coverUrl: '',
      authors: <String>[trimmed],
      tags: splitTags.toList(),
      defaultMode: ReadingMode.paged,
    );
    return JoveKeywordBlocker.evaluate(probeItem, activeRules);
  }

  InputDecoration _sheetInputDecoration(
    JoveColors colors, {
    required String hintText,
    EdgeInsetsGeometry contentPadding = const EdgeInsets.symmetric(
      horizontal: 12,
      vertical: 11,
    ),
  }) {
    final fill = colors.isAmoled ? colors.surfaceContainer : colors.surface;
    return InputDecoration(
      isDense: true,
      filled: true,
      fillColor: fill,
      hintText: hintText,
      hintStyle: TextStyle(fontSize: 12.5, color: colors.subtle),
      contentPadding: contentPadding,
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(10),
        borderSide: BorderSide(color: colors.hairline, width: 0.9),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(10),
        borderSide: BorderSide(color: colors.hairline, width: 0.9),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(10),
        borderSide: BorderSide(color: colors.accent, width: 1.35),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = JoveColors.of(context);
    final sheetBg = colors.isAmoled
        ? colors.surfaceContainerHigh
        : colors.surface;
    final cardBg = colors.isAmoled
        ? colors.surfaceContainer
        : colors.surfaceContainerLow;
    final chipIdleBg = colors.isAmoled
        ? colors.surfaceContainerHigh
        : colors.surface;
    final maxHeight = MediaQuery.sizeOf(context).height * 0.88;
    final bottomInset = MediaQuery.viewInsetsOf(context).bottom;
    final testSample = _testCtrl.text;
    final previewHits = _evaluatePreview(testSample);
    final activeCount = _rules.where((r) => r.enabled).length;

    return ConstrainedBox(
      constraints: BoxConstraints(maxHeight: maxHeight),
      child: Material(
        key: const Key('keyword-block-sheet'),
        color: sheetBg,
        shape: RoundedRectangleBorder(
          borderRadius: const BorderRadius.vertical(top: Radius.circular(22)),
          side: BorderSide(color: colors.hairline, width: 0.9),
        ),
        clipBehavior: Clip.antiAlias,
        child: SafeArea(
          top: false,
          child: Padding(
            padding: EdgeInsets.only(bottom: bottomInset),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const SizedBox(height: 10),
                Center(
                  child: Container(
                    width: 36,
                    height: 4,
                    decoration: BoxDecoration(
                      color: colors.subtle.withValues(alpha: 0.36),
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                ),
                Flexible(
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.fromLTRB(16, 12, 16, 20),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Container(
                              width: 32,
                              height: 32,
                              decoration: BoxDecoration(
                                color: colors.accentContainer,
                                borderRadius: BorderRadius.circular(9),
                                border: Border.all(
                                  color: colors.accent.withValues(
                                    alpha: colors.isDark ? 0.42 : 0.28,
                                  ),
                                  width: 0.85,
                                ),
                              ),
                              child: Icon(
                                Icons.shield_outlined,
                                size: 17.5,
                                color: colors.onAccentContainer,
                              ),
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    '发现页屏蔽规则',
                                    style: TextStyle(
                                      fontSize: 16.5,
                                      fontWeight: FontWeight.w700,
                                      letterSpacing: -0.2,
                                      color: colors.ink,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            IconButton(
                              key: const Key('keyword-block-close'),
                              tooltip: '关闭',
                              onPressed: () => Navigator.of(context).pop(),
                              icon: Icon(
                                Icons.close_rounded,
                                size: 20,
                                color: colors.muted,
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 4),
                        Text(
                          '纯本机实时过滤标题、作者与标签，支持中英文等价标签识别，不产生额外联网请求。',
                          style: TextStyle(
                            fontSize: 12,
                            color: colors.muted,
                            height: 1.4,
                          ),
                        ),
                        const SizedBox(height: 14),
                        JoveSurfaceCard(
                          color: cardBg,
                          radius: 14,
                          padding: const EdgeInsets.all(14),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              TextField(
                                key: const Key('block-rule-pattern-input'),
                                controller: _patternCtrl,
                                textInputAction: TextInputAction.done,
                                onChanged: (_) => setState(() {}),
                                onSubmitted: (_) => unawaited(_addRule()),
                                style: TextStyle(
                                  fontSize: 13.5,
                                  color: colors.ink,
                                ),
                                decoration: _sheetInputDecoration(
                                  colors,
                                  hintText: _patternHint,
                                ),
                              ),
                              const SizedBox(height: 12),
                              Text(
                                '匹配方式',
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w600,
                                  color: colors.muted,
                                ),
                              ),
                              const SizedBox(height: 8),
                              Wrap(
                                spacing: 8,
                                runSpacing: 8,
                                children: [
                                  _RuleOptionChip(
                                    chipKey: const Key('block-match-contains'),
                                    label: '包含文字',
                                    icon: Icons.short_text_rounded,
                                    selected: _matchType == 'contains',
                                    idleColor: chipIdleBg,
                                    colors: colors,
                                    onTap: () =>
                                        setState(() => _matchType = 'contains'),
                                  ),
                                  _RuleOptionChip(
                                    chipKey: const Key('block-match-word'),
                                    label: '独立词',
                                    icon: Icons.space_bar_rounded,
                                    selected: _matchType == 'word',
                                    idleColor: chipIdleBg,
                                    colors: colors,
                                    onTap: () =>
                                        setState(() => _matchType = 'word'),
                                  ),
                                  _RuleOptionChip(
                                    chipKey: const Key('block-match-tag_exact'),
                                    label: '精确标签',
                                    icon: Icons.sell_outlined,
                                    selected: _matchType == 'tag_exact',
                                    idleColor: chipIdleBg,
                                    colors: colors,
                                    onTap: () => setState(() {
                                      _matchType = 'tag_exact';
                                      _scope = 'tag';
                                    }),
                                  ),
                                ],
                              ),
                              if (_matchType != 'tag_exact') ...[
                                const SizedBox(height: 12),
                                Text(
                                  '检查范围',
                                  style: TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.w600,
                                    color: colors.muted,
                                  ),
                                ),
                                const SizedBox(height: 8),
                                Wrap(
                                  spacing: 8,
                                  runSpacing: 8,
                                  children: [
                                    for (final (value, label) in const [
                                      ('all', '全部字段'),
                                      ('title', '仅标题'),
                                      ('author', '仅作者'),
                                      ('tag', '仅标签'),
                                    ])
                                      _RuleOptionChip(
                                        chipKey: Key('block-scope-$value'),
                                        label: label,
                                        selected: _scope == value,
                                        idleColor: chipIdleBg,
                                        colors: colors,
                                        compact: true,
                                        onTap: () =>
                                            setState(() => _scope = value),
                                      ),
                                  ],
                                ),
                              ] else ...[
                                const SizedBox(height: 10),
                                DecoratedBox(
                                  decoration: BoxDecoration(
                                    color: chipIdleBg,
                                    borderRadius: BorderRadius.circular(10),
                                    border: Border.all(
                                      color: colors.hairline,
                                      width: 0.85,
                                    ),
                                  ),
                                  child: Padding(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 10,
                                      vertical: 8,
                                    ),
                                    child: Row(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Icon(
                                          Icons.translate_rounded,
                                          size: 14.5,
                                          color: colors.accent,
                                        ),
                                        const SizedBox(width: 6),
                                        Expanded(
                                          child: Text(
                                            '精确标签仅匹配结构化标签及内置汉化词表等价词，无标签作品不会误判。',
                                            style: TextStyle(
                                              fontSize: 11.5,
                                              color: colors.muted,
                                              height: 1.38,
                                            ),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                              ],
                              const SizedBox(height: 14),
                              Align(
                                alignment: Alignment.centerRight,
                                child: FilledButton.icon(
                                  key: const Key('block-rule-add-button'),
                                  style: FilledButton.styleFrom(
                                    backgroundColor: colors.accent,
                                    foregroundColor: colors.onAccent,
                                    disabledBackgroundColor: colors
                                        .surfaceContainerHighest
                                        .withValues(alpha: 0.7),
                                    disabledForegroundColor: colors.subtle,
                                    minimumSize: const Size(116, 42),
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 16,
                                      vertical: 10,
                                    ),
                                    shape: RoundedRectangleBorder(
                                      borderRadius: BorderRadius.circular(10),
                                    ),
                                  ),
                                  onPressed:
                                      _busy || _patternCtrl.text.trim().isEmpty
                                      ? null
                                      : () => unawaited(_addRule()),
                                  icon: const Icon(Icons.add_rounded, size: 18),
                                  label: const Text('添加规则'),
                                ),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(height: 12),
                        JoveSurfaceCard(
                          color: cardBg,
                          radius: 14,
                          padding: const EdgeInsets.all(14),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                children: [
                                  Icon(
                                    Icons.science_outlined,
                                    size: 16,
                                    color: colors.accent,
                                  ),
                                  const SizedBox(width: 6),
                                  Expanded(
                                    child: Text(
                                      '实时测试预览',
                                      style: TextStyle(
                                        fontSize: 13,
                                        fontWeight: FontWeight.w700,
                                        color: colors.ink,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 10),
                              TextField(
                                key: const Key('block-test-input'),
                                controller: _testCtrl,
                                onChanged: (_) => setState(() {}),
                                style: TextStyle(
                                  fontSize: 13,
                                  color: colors.ink,
                                ),
                                decoration: _sheetInputDecoration(
                                  colors,
                                  hintText: '输入模拟标题、作者或标签（如 Black Clover）验证效果…',
                                  contentPadding: const EdgeInsets.symmetric(
                                    horizontal: 12,
                                    vertical: 9.5,
                                  ),
                                ),
                              ),
                              if (testSample.trim().isNotEmpty) ...[
                                const SizedBox(height: 10),
                                DecoratedBox(
                                  decoration: BoxDecoration(
                                    color: previewHits.isEmpty
                                        ? colors.okContainer.withValues(
                                            alpha: colors.isDark ? 0.55 : 0.72,
                                          )
                                        : colors.warning.withValues(
                                            alpha: colors.isDark ? 0.14 : 0.10,
                                          ),
                                    borderRadius: BorderRadius.circular(10),
                                    border: Border.all(
                                      color: previewHits.isEmpty
                                          ? colors.ok.withValues(alpha: 0.36)
                                          : colors.warning.withValues(
                                              alpha: 0.36,
                                            ),
                                      width: 0.85,
                                    ),
                                  ),
                                  child: Padding(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 10,
                                      vertical: 8,
                                    ),
                                    child: Row(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Icon(
                                          previewHits.isEmpty
                                              ? Icons
                                                    .check_circle_outline_rounded
                                              : Icons.block_rounded,
                                          size: 16,
                                          color: previewHits.isEmpty
                                              ? colors.ok
                                              : colors.warning,
                                        ),
                                        const SizedBox(width: 7),
                                        Expanded(
                                          child: Text(
                                            previewHits.isEmpty
                                                ? '未命中屏蔽规则，作品将正常显示'
                                                : '将被拦截：${previewHits.first.summary}',
                                            key: const Key('block-test-result'),
                                            style: TextStyle(
                                              fontSize: 12,
                                              fontWeight: FontWeight.w600,
                                              color: previewHits.isEmpty
                                                  ? (colors.isDark
                                                        ? colors.ok
                                                        : Theme.of(context)
                                                              .colorScheme
                                                              .onTertiaryContainer)
                                                  : colors.warning,
                                              height: 1.35,
                                            ),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ),
                        if (_error != null) ...[
                          const SizedBox(height: 10),
                          DecoratedBox(
                            decoration: BoxDecoration(
                              color: colors.danger.withValues(alpha: 0.10),
                              borderRadius: BorderRadius.circular(10),
                              border: Border.all(
                                color: colors.danger.withValues(alpha: 0.35),
                                width: 0.85,
                              ),
                            ),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 10,
                                vertical: 8,
                              ),
                              child: Row(
                                children: [
                                  Icon(
                                    Icons.error_outline_rounded,
                                    size: 16,
                                    color: colors.danger,
                                  ),
                                  const SizedBox(width: 6),
                                  Expanded(
                                    child: Text(
                                      _error!,
                                      style: TextStyle(
                                        fontSize: 12,
                                        fontWeight: FontWeight.w600,
                                        color: colors.danger,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ],
                        const SizedBox(height: 16),
                        Row(
                          children: [
                            Expanded(
                              child: Text(
                                '已保存规则（${_rules.length}）',
                                style: TextStyle(
                                  fontSize: 13.5,
                                  fontWeight: FontWeight.w700,
                                  fontFeatures: const <FontFeature>[
                                    FontFeature.tabularFigures(),
                                  ],
                                  color: colors.ink,
                                ),
                              ),
                            ),
                            if (_rules.isNotEmpty)
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 8,
                                  vertical: 3,
                                ),
                                decoration: ShapeDecoration(
                                  color: activeCount > 0
                                      ? colors.accentContainer
                                      : cardBg,
                                  shape: StadiumBorder(
                                    side: BorderSide(
                                      color: activeCount > 0
                                          ? colors.accent.withValues(
                                              alpha: colors.isDark
                                                  ? 0.42
                                                  : 0.28,
                                            )
                                          : colors.hairline,
                                      width: 0.85,
                                    ),
                                  ),
                                ),
                                child: Text(
                                  '生效 $activeCount',
                                  style: TextStyle(
                                    fontSize: 11,
                                    fontWeight: FontWeight.w600,
                                    fontFeatures: const <FontFeature>[
                                      FontFeature.tabularFigures(),
                                    ],
                                    color: activeCount > 0
                                        ? colors.onAccentContainer
                                        : colors.muted,
                                  ),
                                ),
                              ),
                          ],
                        ),
                        const SizedBox(height: 10),
                        if (_rules.isEmpty)
                          JoveSurfaceCard(
                            color: cardBg,
                            radius: 12,
                            padding: const EdgeInsets.symmetric(
                              horizontal: 16,
                              vertical: 20,
                            ),
                            child: Center(
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(
                                    Icons.shield_outlined,
                                    size: 22,
                                    color: colors.subtle,
                                  ),
                                  const SizedBox(height: 6),
                                  Text(
                                    '暂无屏蔽规则',
                                    style: TextStyle(
                                      fontSize: 12.5,
                                      fontWeight: FontWeight.w500,
                                      color: colors.muted,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          )
                        else
                          for (final rule in _rules)
                            Container(
                              key: Key('block-rule-item-${rule.id}'),
                              margin: const EdgeInsets.only(bottom: 8),
                              padding: const EdgeInsets.fromLTRB(12, 10, 6, 10),
                              decoration: BoxDecoration(
                                color: cardBg,
                                borderRadius: BorderRadius.circular(12),
                                border: Border.all(
                                  color: rule.enabled
                                      ? colors.hairline
                                      : colors.hairline.withValues(alpha: 0.6),
                                  width: 0.9,
                                ),
                              ),
                              child: Row(
                                children: [
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Text(
                                          rule.matchType == 'tag_exact' &&
                                                  JoveTagTranslations.hasTranslation(
                                                    rule.pattern,
                                                  )
                                              ? '${rule.pattern}（${JoveTagTranslations.translate(rule.pattern)}）'
                                              : rule.pattern,
                                          maxLines: 2,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontSize: 13.5,
                                            fontWeight: FontWeight.w700,
                                            color: rule.enabled
                                                ? colors.ink
                                                : colors.subtle,
                                          ),
                                        ),
                                        const SizedBox(height: 5),
                                        Wrap(
                                          spacing: 6,
                                          runSpacing: 4,
                                          crossAxisAlignment:
                                              WrapCrossAlignment.center,
                                          children: [
                                            Container(
                                              padding:
                                                  const EdgeInsets.symmetric(
                                                    horizontal: 7,
                                                    vertical: 2,
                                                  ),
                                              decoration: ShapeDecoration(
                                                color: rule.enabled
                                                    ? colors.accentContainer
                                                          .withValues(
                                                            alpha: colors.isDark
                                                                ? 0.7
                                                                : 0.85,
                                                          )
                                                    : chipIdleBg,
                                                shape: StadiumBorder(
                                                  side: BorderSide(
                                                    color: rule.enabled
                                                        ? colors.accent
                                                              .withValues(
                                                                alpha:
                                                                    colors
                                                                        .isDark
                                                                    ? 0.35
                                                                    : 0.24,
                                                              )
                                                        : colors.hairline,
                                                    width: 0.8,
                                                  ),
                                                ),
                                              ),
                                              child: Text(
                                                rule.matchType == 'tag_exact'
                                                    ? rule.matchTypeLabel
                                                    : '${rule.matchTypeLabel} · ${rule.scopeLabel}',
                                                style: TextStyle(
                                                  fontSize: 11,
                                                  fontWeight: FontWeight.w600,
                                                  color: rule.enabled
                                                      ? colors.onAccentContainer
                                                      : colors.subtle,
                                                ),
                                              ),
                                            ),
                                          ],
                                        ),
                                      ],
                                    ),
                                  ),
                                  Switch(
                                    key: Key('block-rule-toggle-${rule.id}'),
                                    value: rule.enabled,
                                    onChanged: _busy
                                        ? null
                                        : (val) {
                                            JoveHaptics.play(
                                              context,
                                              JoveHapticCue.selection,
                                            );
                                            unawaited(_toggleRule(rule, val));
                                          },
                                  ),
                                  IconButton(
                                    key: Key('block-rule-delete-${rule.id}'),
                                    tooltip: '删除规则',
                                    onPressed: _busy
                                        ? null
                                        : () => unawaited(_deleteRule(rule)),
                                    icon: Icon(
                                      Icons.delete_outline_rounded,
                                      size: 20,
                                      color: colors.danger,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 发现页「已按规则过滤 X 本 · 查看原因」命中明细抽屉：支持逐本临时显示与一键停用/删除命中规则。
class BlockedReasonsSheet extends StatefulWidget {
  const BlockedReasonsSheet({
    super.key,
    required this.allItems,
    required this.initialRules,
    required this.initialRevealedKeys,
    required this.discoverFav,
    required this.onRevealBook,
    required this.onRevealAll,
    required this.onRulesChanged,
  });

  final List<MangaSummary> allItems;
  final List<KeywordBlockRule> initialRules;
  final Set<String> initialRevealedKeys;
  final DiscoverFavApi? discoverFav;
  final ValueChanged<String> onRevealBook;
  final VoidCallback onRevealAll;
  final ValueChanged<List<KeywordBlockRule>> onRulesChanged;

  static Future<void> show(
    BuildContext context, {
    required List<MangaSummary> allItems,
    required List<KeywordBlockRule> initialRules,
    required Set<String> initialRevealedKeys,
    required DiscoverFavApi? discoverFav,
    required ValueChanged<String> onRevealBook,
    required VoidCallback onRevealAll,
    required ValueChanged<List<KeywordBlockRule>> onRulesChanged,
  }) {
    return showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: Colors.transparent,
      builder: (_) => BlockedReasonsSheet(
        allItems: allItems,
        initialRules: initialRules,
        initialRevealedKeys: initialRevealedKeys,
        discoverFav: discoverFav,
        onRevealBook: onRevealBook,
        onRevealAll: onRevealAll,
        onRulesChanged: onRulesChanged,
      ),
    );
  }

  @override
  State<BlockedReasonsSheet> createState() => _BlockedReasonsSheetState();
}

class _BlockedReasonsSheetState extends State<BlockedReasonsSheet> {
  late List<KeywordBlockRule> _rules = List<KeywordBlockRule>.of(
    widget.initialRules,
  );
  late final Set<String> _revealed = Set<String>.of(widget.initialRevealedKeys);
  bool _busy = false;

  static String _keyOf(MangaSummary item) => item.bookKey.isNotEmpty
      ? item.bookKey
      : '${item.sourceId}::${item.bookId}';

  List<({MangaSummary item, String bookKey, List<KeywordBlockHit> hits})>
  _computeBlocked() {
    final out =
        <({MangaSummary item, String bookKey, List<KeywordBlockHit> hits})>[];
    for (final item in widget.allItems) {
      final key = _keyOf(item);
      if (_revealed.contains(key)) continue;
      final hits = JoveKeywordBlocker.evaluate(item, _rules);
      if (hits.isNotEmpty) {
        out.add((item: item, bookKey: key, hits: hits));
      }
    }
    return out;
  }

  Future<void> _disableRule(KeywordBlockRule rule) async {
    final fav = widget.discoverFav;
    if (fav == null || _busy) return;
    setState(() => _busy = true);
    try {
      await fav.saveBlockRule(rule.copyWith(enabled: false));
      final fresh = await fav.listBlockRules();
      if (!mounted) return;
      setState(() {
        _rules = fresh;
        _busy = false;
      });
      widget.onRulesChanged(fresh);
      if (_computeBlocked().isEmpty && mounted) {
        Navigator.of(context).pop();
      }
    } catch (_) {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _deleteRule(KeywordBlockRule rule) async {
    final fav = widget.discoverFav;
    if (fav == null || _busy) return;
    setState(() => _busy = true);
    try {
      final fresh = await fav.deleteBlockRule(rule.id);
      if (!mounted) return;
      setState(() {
        _rules = fresh;
        _busy = false;
      });
      widget.onRulesChanged(fresh);
      if (_computeBlocked().isEmpty && mounted) {
        Navigator.of(context).pop();
      }
    } catch (_) {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = JoveColors.of(context);
    final sheetBg = colors.isAmoled
        ? colors.surfaceContainerHigh
        : colors.surface;
    final cardBg = colors.isAmoled
        ? colors.surfaceContainer
        : colors.surfaceContainerLow;
    final maxHeight = MediaQuery.sizeOf(context).height * 0.85;
    final blocked = _computeBlocked();

    return ConstrainedBox(
      constraints: BoxConstraints(maxHeight: maxHeight),
      child: Material(
        key: const Key('discover-blocked-reasons-sheet'),
        color: sheetBg,
        shape: RoundedRectangleBorder(
          borderRadius: const BorderRadius.vertical(top: Radius.circular(22)),
          side: BorderSide(color: colors.hairline, width: 0.9),
        ),
        clipBehavior: Clip.antiAlias,
        child: SafeArea(
          top: false,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const SizedBox(height: 10),
              Center(
                child: Container(
                  width: 36,
                  height: 4,
                  decoration: BoxDecoration(
                    color: colors.subtle.withValues(alpha: 0.36),
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 10, 12, 8),
                child: Wrap(
                  alignment: WrapAlignment.spaceBetween,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  spacing: 8,
                  runSpacing: 6,
                  children: [
                    Text(
                      '已过滤作品明细（${blocked.length} 本）',
                      style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w700,
                        letterSpacing: -0.2,
                        fontFeatures: const <FontFeature>[
                          FontFeature.tabularFigures(),
                        ],
                        color: colors.ink,
                      ),
                    ),
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (blocked.isNotEmpty)
                          TextButton.icon(
                            key: const Key('blocked-reveal-all-button'),
                            onPressed: () {
                              widget.onRevealAll();
                              Navigator.of(context).pop();
                            },
                            icon: const Icon(
                              Icons.visibility_outlined,
                              size: 16,
                            ),
                            label: const Text('全部临时显示'),
                          ),
                        IconButton(
                          tooltip: '关闭',
                          onPressed: () => Navigator.of(context).pop(),
                          icon: Icon(
                            Icons.close_rounded,
                            size: 20,
                            color: colors.muted,
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              Divider(height: 1, thickness: 0.8, color: colors.hairline),
              Flexible(
                child: blocked.isEmpty
                    ? Padding(
                        padding: const EdgeInsets.all(24),
                        child: Center(
                          child: Text(
                            '当前已无被过滤隐藏的作品',
                            style: TextStyle(color: colors.muted),
                          ),
                        ),
                      )
                    : ListView.separated(
                        shrinkWrap: true,
                        padding: const EdgeInsets.fromLTRB(16, 12, 16, 18),
                        itemCount: blocked.length,
                        separatorBuilder: (_, _) => const SizedBox(height: 10),
                        itemBuilder: (context, index) {
                          final entry = blocked[index];
                          final primaryRule = entry.hits.first.rule;
                          return JoveSurfaceCard(
                            key: Key('blocked-item-${entry.bookKey}'),
                            color: cardBg,
                            radius: 14,
                            padding: const EdgeInsets.all(13),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  children: [
                                    Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 7,
                                        vertical: 2.5,
                                      ),
                                      decoration: ShapeDecoration(
                                        color: colors.accentContainer,
                                        shape: StadiumBorder(
                                          side: BorderSide(
                                            color: colors.accent.withValues(
                                              alpha: colors.isDark
                                                  ? 0.42
                                                  : 0.28,
                                            ),
                                            width: 0.8,
                                          ),
                                        ),
                                      ),
                                      child: Text(
                                        entry.item.sourceId,
                                        style: TextStyle(
                                          fontSize: 10.5,
                                          fontWeight: FontWeight.w700,
                                          color: colors.onAccentContainer,
                                        ),
                                      ),
                                    ),
                                    const SizedBox(width: 8),
                                    Expanded(
                                      child: Text(
                                        entry.item.title,
                                        maxLines: 2,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 13.5,
                                          fontWeight: FontWeight.w700,
                                          color: colors.ink,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 8),
                                for (final hit in entry.hits)
                                  Padding(
                                    padding: const EdgeInsets.only(bottom: 4),
                                    child: DecoratedBox(
                                      decoration: BoxDecoration(
                                        color: colors.warning.withValues(
                                          alpha: colors.isDark ? 0.11 : 0.08,
                                        ),
                                        borderRadius: BorderRadius.circular(8),
                                      ),
                                      child: Padding(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 8,
                                          vertical: 5,
                                        ),
                                        child: Row(
                                          crossAxisAlignment:
                                              CrossAxisAlignment.start,
                                          children: [
                                            Icon(
                                              Icons.filter_alt_outlined,
                                              size: 14,
                                              color: colors.warning,
                                            ),
                                            const SizedBox(width: 5),
                                            Expanded(
                                              child: Text(
                                                hit.summary,
                                                style: TextStyle(
                                                  fontSize: 12,
                                                  color: colors.ink,
                                                  height: 1.35,
                                                ),
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                    ),
                                  ),
                                const SizedBox(height: 8),
                                Wrap(
                                  spacing: 8,
                                  runSpacing: 6,
                                  crossAxisAlignment: WrapCrossAlignment.center,
                                  children: [
                                    OutlinedButton.icon(
                                      key: Key(
                                        'blocked-reveal-${entry.bookKey}',
                                      ),
                                      style: OutlinedButton.styleFrom(
                                        backgroundColor: colors.accentContainer,
                                        foregroundColor:
                                            colors.onAccentContainer,
                                        side: BorderSide(
                                          color: colors.accent.withValues(
                                            alpha: colors.isDark ? 0.48 : 0.34,
                                          ),
                                          width: 0.9,
                                        ),
                                        minimumSize: const Size(116, 36),
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 12,
                                          vertical: 7,
                                        ),
                                        shape: const StadiumBorder(),
                                        textStyle: const TextStyle(
                                          fontSize: 12,
                                          fontWeight: FontWeight.w700,
                                        ),
                                      ),
                                      onPressed: () {
                                        setState(
                                          () => _revealed.add(entry.bookKey),
                                        );
                                        widget.onRevealBook(entry.bookKey);
                                        if (_computeBlocked().isEmpty &&
                                            mounted) {
                                          Navigator.of(context).pop();
                                        }
                                      },
                                      icon: const Icon(
                                        Icons.visibility_outlined,
                                        size: 15.5,
                                      ),
                                      label: const Text('本次临时显示'),
                                    ),
                                    if (widget.discoverFav != null &&
                                        primaryRule.id.isNotEmpty) ...[
                                      TextButton(
                                        key: Key(
                                          'blocked-disable-rule-${primaryRule.id}',
                                        ),
                                        style: TextButton.styleFrom(
                                          foregroundColor: colors.muted,
                                          minimumSize: const Size(76, 36),
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 10,
                                            vertical: 6,
                                          ),
                                        ),
                                        onPressed: _busy
                                            ? null
                                            : () => unawaited(
                                                _disableRule(primaryRule),
                                              ),
                                        child: const Text('停用该规则'),
                                      ),
                                      TextButton(
                                        key: Key(
                                          'blocked-delete-rule-${primaryRule.id}',
                                        ),
                                        onPressed: _busy
                                            ? null
                                            : () => unawaited(
                                                _deleteRule(primaryRule),
                                              ),
                                        style: TextButton.styleFrom(
                                          foregroundColor: colors.danger,
                                          minimumSize: const Size(76, 36),
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 10,
                                            vertical: 6,
                                          ),
                                        ),
                                        child: const Text('删除规则'),
                                      ),
                                    ],
                                  ],
                                ),
                              ],
                            ),
                          );
                        },
                      ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _RuleOptionChip extends StatelessWidget {
  const _RuleOptionChip({
    required this.chipKey,
    required this.label,
    required this.selected,
    required this.idleColor,
    required this.colors,
    required this.onTap,
    this.icon,
    this.compact = false,
  });

  final Key chipKey;
  final String label;
  final bool selected;
  final Color idleColor;
  final JoveColors colors;
  final VoidCallback onTap;
  final IconData? icon;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final fg = selected ? colors.onAccentContainer : colors.muted;
    final bg = selected ? colors.accentContainer : idleColor;
    final border = selected
        ? colors.accent.withValues(alpha: colors.isDark ? 0.52 : 0.36)
        : colors.hairline;
    return Semantics(
      button: true,
      selected: selected,
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          key: chipKey,
          customBorder: const StadiumBorder(),
          onTap: onTap,
          child: ConstrainedBox(
            constraints: BoxConstraints(
              minWidth: 48,
              minHeight: compact ? 34 : 36,
            ),
            child: AnimatedContainer(
              duration: JoveMotion.duration(
                context,
                const Duration(milliseconds: 160),
              ),
              curve: Curves.easeOutCubic,
              padding: EdgeInsets.symmetric(
                horizontal: compact ? 12 : 13,
                vertical: compact ? 6 : 7,
              ),
              decoration: ShapeDecoration(
                color: bg,
                shape: StadiumBorder(
                  side: BorderSide(color: border, width: 0.9),
                ),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (icon != null) ...[
                    ExcludeSemantics(child: Icon(icon, size: 14.5, color: fg)),
                    const SizedBox(width: 5),
                  ],
                  Flexible(
                    child: Text(
                      label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: compact ? 12 : 12.5,
                        fontWeight: selected
                            ? FontWeight.w700
                            : FontWeight.w500,
                        color: fg,
                        height: 1.15,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
