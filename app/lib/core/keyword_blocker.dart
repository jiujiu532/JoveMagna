import 'package:flutter/foundation.dart';

import 'models.dart';
import 'tag_translations.dart';

/// 单条作品命中屏蔽规则的解释记录，用于发现列表「查看屏蔽原因」与规则微调。
@immutable
class KeywordBlockHit {
  const KeywordBlockHit({
    required this.rule,
    required this.fieldLabel,
    required this.matchedValue,
  });

  final KeywordBlockRule rule;
  final String fieldLabel; // '标题' | '作者' | '标签'
  final String matchedValue;

  String get summary =>
      '${rule.matchTypeLabel}「${rule.pattern}」命中$fieldLabel：$matchedValue';
}

/// Venera-Next 风格三模式关键词/作者/标签屏蔽判定器（纯本地计算，绝不逐本发起联网请求）。
class JoveKeywordBlocker {
  JoveKeywordBlocker._();

  /// 评估 `item` 命中的全部已启用屏蔽规则；返回空列表表示未被屏蔽。
  static List<KeywordBlockHit> evaluate(
    MangaSummary item,
    List<KeywordBlockRule> rules,
  ) {
    if (rules.isEmpty) return const <KeywordBlockHit>[];
    final hits = <KeywordBlockHit>[];
    for (final rule in rules) {
      if (!rule.enabled) continue;
      final pattern = rule.pattern.trim();
      if (pattern.isEmpty) continue;
      final hit = _matchSingleRule(item, rule, pattern);
      if (hit != null) {
        hits.add(hit);
      }
    }
    return hits;
  }

  static KeywordBlockHit? _matchSingleRule(
    MangaSummary item,
    KeywordBlockRule rule,
    String pattern,
  ) {
    if (rule.matchType == 'tag_exact') {
      // 标签精确匹配：仅核对作品已有的结构化标签及其汉化等价别名；无标签时不猜测、不联网。
      if (item.tags.isEmpty) return null;
      final ruleAliases = JoveTagTranslations.normalizedAliases(pattern);
      if (ruleAliases.isEmpty) return null;
      for (final tag in item.tags) {
        final tagAliases = JoveTagTranslations.normalizedAliases(tag);
        if (tagAliases.any(ruleAliases.contains)) {
          return KeywordBlockHit(
            rule: rule,
            fieldLabel: '标签',
            matchedValue: tag,
          );
        }
      }
      return null;
    }

    final checkTitle = rule.scope == 'all' || rule.scope == 'title';
    final checkAuthor = rule.scope == 'all' || rule.scope == 'author';
    final checkTag = rule.scope == 'all' || rule.scope == 'tag';

    if (checkTitle && item.title.isNotEmpty) {
      if (_matchesText(item.title, pattern, rule.matchType)) {
        return KeywordBlockHit(
          rule: rule,
          fieldLabel: '标题',
          matchedValue: item.title,
        );
      }
    }
    if (checkAuthor && item.authors.isNotEmpty) {
      for (final author in item.authors) {
        if (_matchesText(author, pattern, rule.matchType)) {
          return KeywordBlockHit(
            rule: rule,
            fieldLabel: '作者',
            matchedValue: author,
          );
        }
      }
    }
    if (checkTag && item.tags.isNotEmpty) {
      for (final tag in item.tags) {
        final zh = JoveTagTranslations.translate(tag);
        if (_matchesText(tag, pattern, rule.matchType) ||
            (zh != tag && _matchesText(zh, pattern, rule.matchType))) {
          return KeywordBlockHit(
            rule: rule,
            fieldLabel: '标签',
            matchedValue: tag,
          );
        }
      }
    }
    return null;
  }

  static bool _matchesText(String text, String pattern, String matchType) {
    if (text.isEmpty || pattern.isEmpty) return false;
    if (matchType == 'word') {
      return matchesWholeWord(text, pattern);
    }
    return text.toLowerCase().contains(pattern.toLowerCase());
  }

  /// 独立词匹配：对拉丁字母/数字采用严格词边界（如屏蔽 `BL` 命中 `BL` / `[BL]` / `BL漫`，绝不误伤 `black` / `table`）。
  static bool matchesWholeWord(String text, String pattern) {
    final p = pattern.trim();
    if (p.isEmpty) return false;
    final startsAlnum = RegExp(r'^[A-Za-z0-9_]').hasMatch(p);
    final endsAlnum = RegExp(r'[A-Za-z0-9_]$').hasMatch(p);
    final prefix = startsAlnum ? r'(?<![A-Za-z0-9_])' : '';
    final suffix = endsAlnum ? r'(?![A-Za-z0-9_])' : '';
    final regex = RegExp(
      '$prefix${RegExp.escape(p)}$suffix',
      caseSensitive: false,
    );
    return regex.hasMatch(text);
  }
}
