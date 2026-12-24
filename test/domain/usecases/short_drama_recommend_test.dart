/// 单测：短剧详情「猜你喜欢」推荐纯函数（ShortDramaRecommend）。
library;

import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:vbox/domain/entities/spider/spider.dart';
import 'package:vbox/domain/usecases/short_drama_recommend.dart';

VodItem drama(
  String id, {
  String? name,
  String? type,
  String? area,
  String? year,
  String? actor,
}) =>
    VodItem(
      vodId: id,
      vodName: name ?? '短剧$id',
      vodPic: 'https://img.example/$id.jpg',
      vodTypeName: type,
      vodArea: area,
      vodYear: year,
      vodActor: actor,
    );

void main() {
  group('同类判定：仅具体类型加分，泛型短剧词不加分', () {
    final VodItem current = drama('1', name: '霍总夫人', type: '都市爱情');

    test('同具体类型 +6', () {
      expect(
        ShortDramaRecommend.score(
          current: current,
          candidate: drama('2', type: '都市爱情'),
          currentType: '都市爱情',
        ),
        6,
      );
    });

    test('类型包含 +4', () {
      expect(
        ShortDramaRecommend.score(
          current: current,
          candidate: drama('2', type: '都市爱情甜宠'),
          currentType: '都市爱情',
        ),
        4,
      );
    });

    test('泛化短剧类型（"短剧"）不参与类型加分', () {
      expect(ShortDramaRecommend.isGenericType('短剧'), isTrue);
      expect(ShortDramaRecommend.isGenericType('微短剧'), isTrue);
      expect(ShortDramaRecommend.isGenericType('都市爱情'), isFalse);
      expect(
        ShortDramaRecommend.score(
          current: current,
          candidate: drama('2', type: '短剧'),
          currentType: '短剧',
        ),
        0,
      );
    });

    test('地区 / 年份 / 演员 / 标题加分', () {
      final VodItem c = drama('2', name: '夫人她套路', type: '古装', area: '大陆', year: '2026', actor: '金佳遇,程琳淼');
      expect(
        ShortDramaRecommend.score(
          current: drama('1', name: '霍总夫人', type: '都市爱情', area: '大陆', year: '2026', actor: '金佳遇,张三'),
          candidate: c,
          currentType: '都市爱情',
        ),
        // area 2 + year 2 + 演员交集 1 个(3) + 标题公共子串「夫人」1 = 8
        8,
      );
    });
  });

  group('rank：排除自身 + 去重 + 按分排序', () {
    test('排除自身 id / 同名，去重，按同类型优先', () {
      final VodItem cur = drama('1', name: '霍总夫人', type: '都市爱情');
      final Random rnd = Random(42);
      final List<VodItem> ranked = ShortDramaRecommend.rank(
        current: cur,
        candidates: <VodItem>[
          cur, // 自身
          drama('1', type: '都市爱情'), // 同 id
          drama('9', name: '霍总夫人', type: '都市爱情'), // 同名
          drama('2', type: '都市爱情'),
          drama('2', type: '都市爱情'), // 重复 id
          drama('3', type: '古装'),
        ],
        currentType: '都市爱情',
        random: rnd,
      );
      expect(ranked.map((VodItem e) => e.vodId).toList(), <String>['2', '3']);
    });

    test('空候选 → 空', () {
      expect(
        ShortDramaRecommend.rank(current: drama('1'), candidates: const <VodItem>[]),
        isEmpty,
      );
    });
  });

  group('pick：每批 6 条；换一批优先避开上一批', () {
    final List<VodItem> pool = <VodItem>[
      for (int i = 1; i <= 10; i++) drama('$i', type: '都市爱情'),
    ];

    test('空池 → 空', () {
      expect(ShortDramaRecommend.pick(ranked: const <VodItem>[]), isEmpty);
    });

    test('候选 ≥ 6 时取 6 条', () {
      final List<VodItem> picked = ShortDramaRecommend.pick(
        ranked: pool,
        random: Random(1),
      );
      expect(picked, hasLength(6));
      expect(picked.map((VodItem e) => e.vodId).toSet().length, 6);
    });

    test('候选不足 6 时取全部', () {
      final List<VodItem> picked = ShortDramaRecommend.pick(
        ranked: pool.take(4).toList(),
        random: Random(1),
      );
      expect(picked, hasLength(4));
    });

    test('换一批优先避开已展示的 6 条（池 10 条 → 剩余 4 条都进下一批）', () {
      final List<VodItem> first = ShortDramaRecommend.pick(
        ranked: pool,
        random: Random(1),
      );
      final Set<String> shown = first.map((VodItem e) => e.vodId).toSet();
      final List<VodItem> next = ShortDramaRecommend.pick(
        ranked: pool,
        count: 6,
        excludeIds: shown,
        random: Random(2),
      );
      expect(next, hasLength(6));
      final List<String> remaining =
          pool.map((VodItem e) => e.vodId).where((String id) => !shown.contains(id)).toList();
      // 前 4 个应全部是未展示过的；剩余 2 个才从已展示里补。
      expect(next.take(4).map((VodItem e) => e.vodId).toSet(), remaining.toSet());
    });
  });
}
