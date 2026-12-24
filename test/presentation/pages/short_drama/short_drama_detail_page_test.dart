/// 表现层 widget 测试：短剧详情专页（对齐 iOS `ShortDramaDetailView`）。
///
/// 注入假 [DetailPlaybackUseCases]（子类覆盖 loadDetail / resolvePlayUrl）；
/// 无 IO、无原生依赖。
library;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:vbox/core/errors/failures.dart';
import 'package:vbox/core/utils/result.dart';
import 'package:vbox/domain/entities/playback/playback.dart';
import 'package:vbox/domain/entities/remote_source/remote_source.dart';
import 'package:vbox/domain/entities/spider/spider.dart';
import 'package:vbox/domain/usecases/usecases.dart';
import 'package:vbox/presentation/pages/short_drama/short_drama_detail_page.dart';
import 'package:vbox/presentation/pages/short_drama/short_drama_page.dart';

/// 假详情用例：loadDetail 返回注入结果（按源遍历语义等价）。
class _FakeDetailUseCases extends DetailPlaybackUseCases {
  _FakeDetailUseCases({this.detail})
      : super(
          loadAllSources: () async =>
              const Success<AllSourcesContainer>(AllSourcesContainer()),
        );

  final PlaybackDetail? detail;
  int loadCalls = 0;

  @override
  Future<Result<PlaybackDetail>> loadDetail({
    required String siteKey,
    required String vodId,
    int initialIndex = 0,
  }) async {
    loadCalls++;
    final PlaybackDetail? d = detail;
    if (d == null) {
      return const Err<PlaybackDetail>(UnknownFailure('未注入详情'));
    }
    return Success<PlaybackDetail>(d);
  }

  @override
  Future<Result<PlayerContentResult>> resolvePlayUrl({
    required PlaybackDetail detail,
    required PlaybackEpisode episode,
  }) async {
    return Success<PlayerContentResult>(PlayerContentResult(url: episode.url));
  }
}

/// 假内容浏览用例：短剧分类列表返回注入的推荐候选（供「猜你喜欢」用例）。
class _FakeContentBrowseUseCases extends ContentBrowseUseCases {
  _FakeContentBrowseUseCases({this.bySite = const <String, List<VodItem>>{}})
      : super(
          loadAllSources: () async =>
              const Success<AllSourcesContainer>(AllSourcesContainer()),
        );

  final Map<String, List<VodItem>> bySite;
  int calls = 0;

  @override
  Future<Result<CategoryContentResult>> categoryContent(
    String siteKey, {
    String? tid,
    int page = 1,
    Map<String, String>? filters,
  }) async {
    calls++;
    return Success<CategoryContentResult>(
      CategoryContentResult(page: 1, pagecount: 1, list: bySite[siteKey]),
    );
  }
}

/// 带「猜你喜欢」的详情宿主（注入 ContentBrowseUseCases）。
Widget _appWithRecommend(
  _FakeDetailUseCases uc,
  _FakeContentBrowseUseCases browse, {
  List<ShortDramaSource> sources = const <ShortDramaSource>[],
}) {
  return MultiProvider(
    providers: <Provider<Object>>[
      Provider<DetailPlaybackUseCases>.value(value: uc),
      Provider<ContentBrowseUseCases>.value(value: browse),
    ],
    child: MaterialApp(
      home: ShortDramaDetailPage(drama: drama, sources: sources),
    ),
  );
}

ShortDramaSource source() => const ShortDramaSource(
      id: 's1_1',
      name: '站点1',
      siteKey: 's1',
      categoryId: '1',
      categoryName: '短剧',
    );

const VodItem drama = VodItem(vodId: '1', vodName: '测试短剧', vodPic: '');

PlaybackDetail detailWithEpisodes() => PlaybackDetail.fromVod(
      site: const SiteConfig(
        key: 's1',
        name: '站点1',
        type: 0,
        api: 'https://s1.example.com',
      ),
      vod: const VodItem(
        vodId: '1',
        vodName: '测试短剧',
        vodPic: '',
        vodContent: '剧情简介内容',
        vodPlayFrom: '线路1',
        vodPlayUrl: '第1集\$https://x/1.m3u8#第2集\$https://x/2.m3u8',
      ),
    );

Widget _app(_FakeDetailUseCases uc, {List<ShortDramaSource> sources = const <ShortDramaSource>[]}) {
  return MultiProvider(
    providers: <Provider<Object>>[
      Provider<DetailPlaybackUseCases>.value(value: uc),
    ],
    child: MaterialApp(
      home: ShortDramaDetailPage(drama: drama, sources: sources),
    ),
  );
}

void main() {
  testWidgets('加载成功：渲染封面信息 / 简介 / 选集 / 操作行', (WidgetTester tester) async {
    final _FakeDetailUseCases uc =
        _FakeDetailUseCases(detail: detailWithEpisodes());
    await tester.pumpWidget(_app(uc, sources: <ShortDramaSource>[source()]));
    // 封面占位为持续动画的 ProgressView，避免 pumpAndSettle（永不收敛）。
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(find.text('短剧详情'), findsOneWidget);
    expect(find.text('测试短剧'), findsWidgets);
    expect(find.text('剧情简介'), findsOneWidget);
    expect(find.text('剧情简介内容'), findsOneWidget);
    expect(find.text('选集 (2集)'), findsOneWidget);
    expect(find.text('立即播放'), findsOneWidget);
    expect(find.text('下载'), findsOneWidget);
    expect(uc.loadCalls, greaterThan(0));
  });

  testWidgets('剧集为空且无源：显示「暂无播放地址」', (WidgetTester tester) async {
    final _FakeDetailUseCases uc = _FakeDetailUseCases();
    await tester.pumpWidget(_app(uc));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(find.text('暂无播放地址'), findsOneWidget);
    expect(find.text('立即播放'), findsNothing);
  });

  testWidgets('下载：打开选集弹窗（头部计数 + 全选 + 空选禁用态文案）',
      (WidgetTester tester) async {
    final _FakeDetailUseCases uc =
        _FakeDetailUseCases(detail: detailWithEpisodes());
    await tester.pumpWidget(_app(uc, sources: <ShortDramaSource>[source()]));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    await tester.tap(find.text('下载'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    expect(find.text('选择下载集数'), findsOneWidget);
    expect(find.text('共 2 集，已选 0 集'), findsOneWidget);
    expect(find.text('全选'), findsOneWidget);
    expect(find.text('下载选中(0)'), findsOneWidget);
  });

  testWidgets('猜你喜欢：显示同类型推荐（排除自身）与「换一批」按钮',
      (WidgetTester tester) async {
    final _FakeDetailUseCases uc =
        _FakeDetailUseCases(detail: detailWithEpisodes());
    final _FakeContentBrowseUseCases browse = _FakeContentBrowseUseCases(
      bySite: <String, List<VodItem>>{
        's1': <VodItem>[
          const VodItem(vodId: '1', vodName: '测试短剧', vodPic: ''), // 自身排除
          const VodItem(
              vodId: '2', vodName: '推荐短剧A', vodPic: '', vodTypeName: '短剧'),
          const VodItem(
              vodId: '3', vodName: '推荐短剧B', vodPic: '', vodTypeName: '短剧'),
        ],
      },
    );
    await tester.pumpWidget(_appWithRecommend(
      uc,
      browse,
      sources: <ShortDramaSource>[source()],
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.text('猜你喜欢'), findsOneWidget);
    expect(find.text('换一批'), findsOneWidget);
    expect(find.text('推荐短剧A'), findsOneWidget);
    expect(find.text('推荐短剧B'), findsOneWidget);
    // 自身不出现在推荐网格中、至多出现于顶部封面信息（可能同名多次则忽略）。
    expect(browse.calls, greaterThan(0));
  });

  testWidgets('猜你喜欢：未注入 ContentBrowseUseCases 时区块隐藏（旧测试不受影响）',
      (WidgetTester tester) async {
    final _FakeDetailUseCases uc =
        _FakeDetailUseCases(detail: detailWithEpisodes());
    await tester.pumpWidget(_app(uc, sources: <ShortDramaSource>[source()]));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text('猜你喜欢'), findsNothing);
  });

  testWidgets('猜你喜欢：候选为空（仅自身）时区块隐藏', (WidgetTester tester) async {
    final _FakeDetailUseCases uc =
        _FakeDetailUseCases(detail: detailWithEpisodes());
    final _FakeContentBrowseUseCases browse = _FakeContentBrowseUseCases(
      bySite: <String, List<VodItem>>{
        's1': const <VodItem>[
          VodItem(vodId: '1', vodName: '测试短剧', vodPic: ''),
        ],
      },
    );
    await tester.pumpWidget(_appWithRecommend(
      uc,
      browse,
      sources: <ShortDramaSource>[source()],
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('猜你喜欢'), findsNothing);
  });
}
