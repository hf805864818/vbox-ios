/// 短剧详情页「猜你喜欢」推荐算法（纯函数，iOS/Flutter 同口径）。
///
/// 同类判定（对齐需求）：
///  - 主依据：`VodItem.vodTypeName`（分类/类型名，来自 CMS `type_name` / 蜘蛛 `vod_type`；
///    缺省时由调用方回填该短剧源分类名）；
///  - 类型名若只是泛化短剧词（短剧 / 微短剧 / 剧场 …）视为「泛型」，
///    此时不参与类型加分，仅按地区 / 年份 / 演员 / 标题相似度排序；
///  - 具体类型（如「都市爱情」「甜宠」）与当前短剧相同 → 最高加分，
///    跨源结果同样按 `vodTypeName` 匹配（跨源匹配）。
///
/// 候选仅来自短剧源分类（调用方只传入短剧源 `categoryContent` 的结果）。
library;

import 'dart:math' show Random;

import '../entities/spider/spider.dart';

/// 短剧「猜你喜欢」推荐打分 / 去重 / 抽样（纯函数）。
class ShortDramaRecommend {
  const ShortDramaRecommend._();

  /// 每批展示数量（3 列 × 2 行 = 6）。
  static const int batchSize = 6;

  /// 泛化短剧类型词（命中即视为「短剧泛型」，不参与具体类型加分）。
  static const Set<String> genericTypes = <String>{
    '短剧', '微短剧', '爽文短剧', '擦边短剧', '短剧大全', '竖屏剧',
    '小剧场', '迷你剧', '微剧', '短视频剧', '短片剧', '网剧', '剧场',
  };

  /// 归一化类型名（去空白 + 小写）。
  static String _norm(String? s) => (s ?? '').trim().toLowerCase();

  /// 是否为泛化短剧类型（空串 / 泛词 / 包含「短剧」泛词的集合项）。
  static bool isGenericType(String? type) {
    final String t = _norm(type);
    if (t.isEmpty) return true;
    return genericTypes.any((String g) => t == g.toLowerCase());
  }

  /// 当前短剧的类型（偏好：详情 `vodTypeName` → 列表 `vodTypeName` → 源分类名兜底）。
  static String? currentType(VodItem? detail, VodItem drama, String? sourceCategoryName) {
    final String a = _norm(detail?.vodTypeName);
    if (a.isNotEmpty) return detail?.vodTypeName;
    final String b = _norm(drama.vodTypeName);
    if (b.isNotEmpty) return drama.vodTypeName;
    final String c = _norm(sourceCategoryName);
    if (c.isNotEmpty) return sourceCategoryName;
    return null;
  }

  /// 候选与当前短剧的相似度打分（分高优先；0 分仍保留可展示，但排在后面）。
  static int score({
    required VodItem current,
    required VodItem candidate,
    String? currentType,
  }) {
    int s = 0;
    final String ct = _norm(currentType);
    final String candType = _norm(candidate.vodTypeName);
    // 具体类型同名 / 包含 → 类型分（跨源同样按类型名匹配）。
    if (!isGenericType(currentType) && !isGenericType(candidate.vodTypeName)) {
      if (ct == candType) {
        s += 6;
      } else if (candType.contains(ct) || ct.contains(candType)) {
        s += 4;
      }
    }
    // 地区 / 年份相同。
    if (_norm(current.vodArea).isNotEmpty && _norm(current.vodArea) == _norm(candidate.vodArea)) {
      s += 2;
    }
    if (_norm(current.vodYear).isNotEmpty && _norm(current.vodYear) == _norm(candidate.vodYear)) {
      s += 2;
    }
    // 演员交集。
    final Set<String> curActors = _actors(current.vodActor);
    if (curActors.isNotEmpty) {
      final Set<String> candActors = _actors(candidate.vodActor);
      if (candActors.isNotEmpty && curActors.intersection(candActors).isNotEmpty) {
        s += 3;
      }
    }
    // 标题公共子串 ≥ 2 字。
    if (_hasCommonSubstring(current.vodName, candidate.vodName, 2)) {
      s += 1;
    }
    return s;
  }

  static Set<String> _actors(String? raw) {
    final String s = (raw ?? '').trim();
    if (s.isEmpty) return const <String>{};
    return s
        .split(RegExp(r'[,，、/\s]+'))
        .map((String e) => e.trim().toLowerCase())
        .where((String e) => e.isNotEmpty)
        .toSet();
  }

  static bool _hasCommonSubstring(String a, String b, int minLen) {
    final String x = a.trim().toLowerCase();
    final String y = b.trim().toLowerCase();
    if (x.length < minLen || y.length < minLen) return false;
    for (int i = 0; i + minLen <= x.length; i++) {
      if (y.contains(x.substring(i, i + minLen))) return true;
    }
    return false;
  }

  /// 过滤 + 去重 + 打分排序。
  ///
  /// 排除当前短剧自身（同 `vodId` 或同 `vodName`），按 `vodId` 去重；
  /// 返回按分数降序排列（同分时由 [random] 打乱以增加变化）。
  static List<VodItem> rank({
    required VodItem current,
    required List<VodItem> candidates,
    String? currentType,
    Random? random,
  }) {
    final Random rnd = random ?? Random();
    final Set<String> seenIds = <String>{};
    final String selfName = _norm(current.vodName);
    final List<VodItem> filtered = <VodItem>[];
    for (final VodItem c in candidates) {
      if (c.vodId == current.vodId) continue;
      if (_norm(c.vodName) == selfName && selfName.isNotEmpty) continue;
      if (c.vodName.trim().isEmpty) continue;
      if (!seenIds.add(c.vodId)) continue;
      filtered.add(c);
    }
    // 分数分桶：保证同分内部随机，但不同分按高→低。
    final List<int> scores = <int>[
      for (final VodItem c in filtered)
        score(current: current, candidate: c, currentType: currentType),
    ];
    final List<int> idx = List<int>.generate(filtered.length, (int i) => i)
      ..shuffle(rnd);
    idx.sort((int a, int b) => scores[b].compareTo(scores[a]));
    return <VodItem>[for (final int i in idx) filtered[i]];
  }

  /// 从已排序候选池中随机抽取一批 [count] 条：
  /// 优先避开 [excludeIds]（上一次展示过的），不足时再用其余条目补满。
  static List<VodItem> pick({
    required List<VodItem> ranked,
    int count = batchSize,
    Set<String> excludeIds = const <String>{},
    Random? random,
  }) {
    if (ranked.isEmpty) return const <VodItem>[];
    final Random rnd = random ?? Random();
    final List<VodItem> fresh =
        ranked.where((VodItem e) => !excludeIds.contains(e.vodId)).toList()
          ..shuffle(rnd);
    final List<VodItem> rest =
        ranked.where((VodItem e) => excludeIds.contains(e.vodId)).toList()
          ..shuffle(rnd);
    return <VodItem>[...fresh, ...rest].take(count).toList(growable: false);
  }
}
