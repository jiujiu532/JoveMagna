/// 内置离线常见漫画标签汉化词表与双向别名解析（零网络请求）。
class JoveTagTranslations {
  JoveTagTranslations._();

  static const Map<String, String> _enToZh = <String, String>{
    'action': '动作',
    'adaptation': '改编',
    'adult': '成人',
    'adventure': '冒险',
    'age gap': '年龄差',
    'aliens': '外星',
    'anthology': '合集',
    'apocalyptic': '末世',
    'award winning': '获奖作',
    'beasts': '魔物',
    'bl': '耽美',
    'boys love': '耽美',
    "boys' love": '耽美',
    'yaoi': '耽美',
    'shounen ai': '少年爱',
    'gl': '百合',
    'girls love': '百合',
    "girls' love": '百合',
    'yuri': '百合',
    'shoujo ai': '少女爱',
    'cheating': '出轨',
    'childhood friends': '青梅竹马',
    'chinese': '中文',
    'color': '彩色',
    'colored': '全彩',
    'full color': '全彩',
    'official colored': '官方全彩',
    'comedy': '喜剧',
    'cooking': '美食料理',
    'cosplay': '角色扮演',
    'crime': '犯罪',
    'crossdressing': '伪娘/女装',
    'cyberpunk': '赛博朋克',
    'dark fantasy': '暗黑奇幻',
    'delinquents': '不良',
    'demons': '恶魔',
    'detective': '侦探',
    'doujin': '同人',
    'doujinshi': '同人志',
    'drama': '剧情',
    'dungeon': '迷宫地下城',
    'dystopian': '反乌托邦',
    'ecchi': '福利',
    'elf': '精灵',
    'elves': '精灵',
    'erotica': '情色',
    'family': '家庭',
    'fan colored': '同人上色',
    'fantasy': '奇幻',
    'female protagonist': '大女主',
    'full censorship': '全修正',
    'game': '游戏',
    'gender bender': '性转',
    'genderswap': '性转',
    'ghosts': '幽灵怪谈',
    'glasses': '眼镜',
    'gore': '血腥',
    'gyaru': '辣妹',
    'hanman': '韩漫',
    'harem': '后宫',
    'reverse harem': '逆后宫',
    'historical': '历史',
    'horror': '恐怖',
    'idol': '偶像',
    'isekai': '异世界',
    'josei': '女性向',
    'kemonomimi': '兽耳',
    'long strip': '长条条漫',
    'webtoon': '条漫',
    'webtoons': '条漫',
    'web comic': '网络漫画',
    'magic': '魔法',
    'magical girls': '魔法少女',
    'maid': '女仆',
    'male protagonist': '男主视角',
    'manga': '日漫',
    'manhua': '国漫',
    'manhwa': '韩漫',
    'martial arts': '武侠格斗',
    'mature': '青年成熟',
    'mecha': '机甲',
    'medical': '医疗',
    'military': '军事',
    'monster': '怪物',
    'monster girls': '魔物娘',
    'monsters': '怪物',
    'mosaic censorship': '马赛克修正',
    'multi-work series': '系列长篇',
    'music': '音乐',
    'mystery': '悬疑推理',
    'mythology': '神话',
    'netorare': 'NTR',
    'ntr': 'NTR',
    'ninja': '忍者',
    'no censorship': '无修正',
    'uncensored': '无修正',
    'nurse': '护士',
    'office': '职场',
    'office workers': '职场日常',
    'oneshot': '短篇单篇',
    'one shot': '短篇单篇',
    'parody': '原作同人',
    'philosophical': '哲思',
    'police': '警匪',
    'post-apocalyptic': '废土末日',
    'psychological': '心理',
    'reincarnation': '转生',
    'regression': '重生回溯',
    'revenge': '复仇',
    'romance': '恋爱',
    'romantic': '恋爱',
    'royalty': '皇室贵族',
    'samurai': '武士',
    'school': '校园',
    'school life': '校园生活',
    'sci-fi': '科幻',
    'science fiction': '科幻',
    'seinen': '青年漫画',
    'short': '短篇',
    'shoujo': '少女漫画',
    'shounen': '少年漫画',
    'single': '单行本',
    'sister': '姐妹',
    'slice of life': '日常',
    'smut': '成人向',
    'space': '太空',
    'sports': '运动竞技',
    'stockings': '丝袜',
    'super power': '超能力',
    'superhero': '超级英雄',
    'supernatural': '超自然',
    'survival': '生存',
    'swimsuit': '泳装',
    'system': '系统流',
    'teacher': '教师',
    'thriller': '惊悚',
    'time travel': '时空穿越',
    'tragedy': '悲剧',
    'translated': '汉化翻译',
    'twins': '双子',
    'vampire': '吸血鬼',
    'vampires': '吸血鬼',
    'video games': '电子游戏',
    'villainess': '恶役千金',
    'virtual reality': '虚拟现实',
    'wuxia': '武侠',
    'xianxia': '仙侠修真',
    'zombies': '丧尸',
  };

  static final Map<String, Set<String>> _zhToEn = _buildReverseIndex();

  static Map<String, Set<String>> _buildReverseIndex() {
    final map = <String, Set<String>>{};
    for (final entry in _enToZh.entries) {
      map
          .putIfAbsent(entry.value.toLowerCase(), () => <String>{})
          .add(entry.key);
    }
    return map;
  }

  static String _normalize(String raw) => raw
      .trim()
      .toLowerCase()
      .replaceAll(RegExp(r'[_-]+'), ' ')
      .replaceAll(RegExp(r'\s+'), ' ');

  /// 根据 `enabled` 返回汉化标签或原始标签；无命中词条时原样返回。
  static String translate(String raw, {bool enabled = true}) {
    final trimmed = raw.trim();
    if (!enabled || trimmed.isEmpty) return trimmed;
    final zh = _enToZh[_normalize(trimmed)];
    return zh ?? trimmed;
  }

  /// 是否存在汉化映射（且汉化结果与原文不同）。
  static bool hasTranslation(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return false;
    final zh = _enToZh[_normalize(trimmed)];
    return zh != null && zh.toLowerCase() != trimmed.toLowerCase();
  }

  /// 返回某标签的全部等价归一化形式（含原文与对应中英文别名），供 `tag_exact` 精准匹配。
  static Set<String> normalizedAliases(String raw) {
    final norm = _normalize(raw);
    if (norm.isEmpty) return const <String>{};
    final out = <String>{norm};
    final zh = _enToZh[norm];
    if (zh != null) {
      final zhLower = zh.toLowerCase();
      out.add(zhLower);
      final siblings = _zhToEn[zhLower];
      if (siblings != null) out.addAll(siblings);
    }
    final reverseEn = _zhToEn[norm];
    if (reverseEn != null) {
      out.addAll(reverseEn);
    }
    return out;
  }
}
