/// 豆瓣首页（批次 D · D-03）。
///
/// 轮播横幅（11 栏目合集随机 6~8 条 + 逐条横版剧照回填，对齐 iOS HomeView）+ 区块横向列表。
/// 数据通路：[DoubanUseCases.homeFeed]（用例层并发拉取）。仅浏览，点击不跳转。
///
/// 结构：`DoubanHomePage`（独立页 = AppBar「豆瓣」+ [DoubanHomeView]）与
/// `VboxHomePage`（首页默认内容）**共用**同一 [DoubanHomeView]。
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../../core/errors/failures.dart';
import '../../../core/utils/result.dart';
import '../../../domain/entities/douban/douban_models.dart';
import '../../../domain/usecases/douban_usecases.dart';
import '../../shell/splash_gate_monitor.dart';
import '../../theme/tokens/spacing.dart';
import '../../theme/tokens/typography.dart';
import '../../ui_mode/ui_mode.dart';
import '../../widgets/platform_async_image.dart';
import '../search/search_page.dart';
import 'douban_banner_metrics.dart';
import 'douban_category_page.dart';
import 'douban_quick_categories.dart';
import 'douban_widgets.dart';
import '../../widgets/input/input.dart';

/// 读取可选的 [UiFormController]（部分测试宿主未提供该 Provider）。
///
/// `listen: true` 保持响应：设置页切换「显示模式」后大封面立即重算。
/// 未提供时返回 null（按「非桌面」处理，保持 iOS 基线 200）。
UiFormController? _watchForm(BuildContext context) {
  try {
    return Provider.of<UiFormController>(context, listen: true);
  } catch (_) {
    return null;
  }
}

/// 豆瓣独立页（AppBar「豆瓣」+ [DoubanHomeView]）。
class DoubanHomePage extends StatelessWidget {
  /// 构造。
  const DoubanHomePage({super.key});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('豆瓣')),
      // 对齐 iOS `DoubanHomeView`：条目点击 `triggerSearch(title)` 进入搜索页。
      body: DoubanHomeView(
        onSubjectTap: (DoubanSubject subject) {
          final String kw = subject.title.trim();
          if (kw.isEmpty) return;
          Navigator.of(context).push(
            MaterialPageRoute<void>(
              builder: (BuildContext context) =>
                  SearchPage(initialKeyword: kw),
            ),
          );
        },
      ),
    );
  }
}

/// 豆瓣首页内容视图（**不含** Scaffold / AppBar，供首页默认内容与独立页复用）。
class DoubanHomeView extends StatefulWidget {
  /// 构造。
  const DoubanHomeView({super.key, this.onSubjectTap});

  /// 条目点击回调（对齐 iOS `settings.triggerSearch(subject.title)`；
  /// 空则仅浏览）。
  final void Function(DoubanSubject subject)? onSubjectTap;

  /// 测试隔离钩子：清空进程级首页缓存（`_DoubanHomeViewState._cachedFeed`）。
  ///
  /// @visibleForTesting，仅供 widget 测试 setUp 复位——static 缓存跨用例残留
  /// 会让「重组后不重新拉取」等断言失真（同 library 访问 private State 静态成员）。
  @visibleForTesting
  static void resetHomeFeedCacheForTest() =>
      _DoubanHomeViewState._cachedFeed = null;

  @override
  State<DoubanHomeView> createState() => _DoubanHomeViewState();
}

class _DoubanHomeViewState extends State<DoubanHomeView> {
  /// 首页豆瓣数据进程级缓存（对齐 iOS `MainViews.swift` 的静态 `cachedBannerItems`
  /// / `cachedHotMovies` 等 + `hasHomeCache`）：UI-A1 后豆瓣态在首页经
  /// `IndexedStack` 常驻，本视图通常只创建一次；命中缓存时直接复用、不再发起
  /// 网络请求（独立页 `DoubanHomePage` 等重建场景仍走缓存恢复）。
  static DoubanHomeFeed? _cachedFeed;

  late final DoubanUseCases _uc;

  DoubanHomeFeed? _feed;
  Failure? _error;
  bool _loading = true;

  /// 首页加载代数：每次 `_load()` 自增；`_fetchBackdropUrls` 回填时比对，
  /// 过期批次的结果直接丢弃（对齐 iOS loadTask.cancel 防重入）。
  int _feedGeneration = 0;

  /// 快捷分类弹层打开期间的高亮 type（对齐 iOS `CategoryTilesView.activeType`；
  /// 弹层关闭后清空）。
  String? _activeQuickType;

  @override
  void initState() {
    super.initState();
    _uc = context.read<DoubanUseCases>();
    // 对齐 iOS `init()`：`isLoading = !hasHomeCache`，有缓存先展示缓存。
    _feed = _cachedFeed;
    _loading = _cachedFeed == null;
    // 对齐 iOS `onAppear`：`guard !hasHomeCache else { restore; return }`。
    if (_cachedFeed == null) {
      _load();
    } else {
      _markReadyIfNeeded(_cachedFeed!);
    }
  }

  /// L-壳1 数据门控：首页默认内容（豆瓣）已有可展示数据 → 允许启动页淡出。
  void _markReadyIfNeeded(DoubanHomeFeed feed) {
    if (!feed.isEmpty) {
      SplashGateMonitor.instance.markHomeReady();
    }
  }

  Future<void> _load() async {
    _feedGeneration++;
    final int generation = _feedGeneration;
    setState(() {
      _loading = true;
      _error = null;
    });
    final Result<DoubanHomeFeed> result = await _uc.homeFeed();
    if (!mounted) return;
    setState(() {
      _loading = false;
      _error = result.failureOrNull;
      _feed = result.valueOrNull;
    });
    // 写入进程级缓存（对齐 iOS `loadData` 成功后回填 `cached*`）。
    final DoubanHomeFeed? feed = result.valueOrNull;
    if (feed != null && !feed.isEmpty) {
      _cachedFeed = feed;
      _markReadyIfNeeded(feed);
      // 对齐 iOS `fetchBackdropURLs()`：逐条拉横版海报替换 banner 竖版封面。
      unawaited(_fetchBackdropUrls(feed, generation));
    }
  }

  /// 逐条抓 banner 横版海报并回填（对齐 iOS `HomeView.fetchBackdropURLs`）。
  ///
  /// 先用竖版封面立即可见，拿到横版后逐条替换；单条失败保持竖版封面兜底，
  /// 不影响其余条目。banner 已被新的刷新替换时丢弃过期结果（防竞态）。
  Future<void> _fetchBackdropUrls(DoubanHomeFeed feed, int generation) async {
    final List<DoubanSubject> snapshot = feed.banner;
    for (int i = 0; i < snapshot.length; i++) {
      if (generation != _feedGeneration) return; // 过期批次（已重新加载）
      final DoubanSubject item = snapshot[i];
      if (item.id.isEmpty) continue;
      final Result<String?> r = await _uc.backdropUrl(item.id);
      if (!mounted || generation != _feedGeneration) return;
      final String? url = r.valueOrNull;
      if (url == null || url.isEmpty) continue;
      final DoubanHomeFeed? current = _feed;
      if (current == null) continue;
      final int idx =
          current.banner.indexWhere((DoubanSubject s) => s.id == item.id);
      if (idx < 0) continue;
      final List<DoubanSubject> updated = List<DoubanSubject>.of(current.banner);
      updated[idx] = updated[idx].withBackdropUrl(url);
      final DoubanHomeFeed next = DoubanHomeFeed(
        banner: updated,
        sections: current.sections,
      );
      _cachedFeed = next;
      setState(() => _feed = next);
    }
  }

  /// 栏目 → 图标（SF Symbol → Material 近似，对齐 iOS 各栏目 icon）。
  static IconData _sectionIcon(String title) => switch (title) {
        '影院热映' => Icons.movie,
        '即将上映' => Icons.event,
        '热门电影' => Icons.local_fire_department,
        '一周口碑榜' => Icons.star,
        '新片榜' => Icons.auto_awesome,
        'TOP250' => Icons.workspace_premium,
        '热门剧集' => Icons.tv,
        '华语口碑剧集' => Icons.flag,
        '值得看的英美剧' => Icons.public,
        '热门动漫' => Icons.brush,
        '热门综艺' => Icons.theater_comedy,
        _ => Icons.grid_view,
      };

  @override
  Widget build(BuildContext context) {
    // UI-B2：下拉刷新豆瓣首页。
    return RefreshIndicator(
      onRefresh: _load,
      child: _buildBody(),
    );
  }

  Widget _buildBody() {
    if (_loading) return const Center(child: CircularProgressIndicator());
    final Failure? error = _error;
    if (error != null) {
      return DoubanErrorRetry(message: '$error', onRetry: _load);
    }
    final DoubanHomeFeed? feed = _feed;
    if (feed == null || feed.isEmpty) {
      return const DoubanEmptyHint(text: '豆瓣暂无内容\n请稍后重试');
    }
    // 桌面端判定：消费 UiFormController 的形态基底（isDesktop 由启动时
    // resolveWithBridge 探测：桌面平台 → true；Android/iOS/TV → false）。
    // 测试宿主未注入该 Provider 时返回 null → 按非桌面处理（基线 200）。
    final UiFormController? form = _watchForm(context);
    final bool isDesktop = form?.env.isDesktop ?? false;
    return RemoteScrollable(
      axis: Axis.vertical,
      child: ListView(
      // UI-B2：允许内容不足一屏时也能下拉（配合外层 RefreshIndicator）。
      physics: const AlwaysScrollableScrollPhysics(),
      // 桌面端底部留白避开悬浮胶囊 TabBar（Android / iOS 保持原样）。
      padding: EdgeInsets.only(
        top: VboxSpacing.md,
        bottom: VboxSpacing.md +
            (isDesktop ? DoubanBannerMetrics.desktopListBottomPadding : 0),
      ),
      children: <Widget>[
        if (feed.banner.isNotEmpty) _buildBanner(feed.banner),
        // UI-A1：快捷分类胶囊（对齐 iOS `CategoryTilesView`：banner 后、区块前）。
        DoubanQuickCategories(
          activeType: _activeQuickType,
          onTileTap: _openQuickCategory,
        ),
        for (final DoubanHomeSection section in feed.sections) _buildSection(section),
      ],
      ),
    );
  }

  /// 快捷分类 → 详情弹层（对齐 iOS `CategoryTilesView` 点击弹
  /// `CategoryDetailView` sheet + 关闭清 `activeType`）。
  Future<void> _openQuickCategory(DoubanQuickTile tile) async {
    setState(() => _activeQuickType = tile.category.type);
    await showModalBottomSheet<void>(
      context: context,
      useSafeArea: true,
      isScrollControlled: true,
      showDragHandle: true,
      backgroundColor: Theme.of(context).colorScheme.surface,
      builder: (BuildContext sheetContext) => SizedBox(
        height: MediaQuery.of(sheetContext).size.height * 0.92,
        child: DoubanCategoryPage(
          initialCategory: tile.category,
          embedded: true,
        ),
      ),
    );
    if (!mounted) return;
    // 对齐 iOS `sheet(onDismiss:)`：关闭弹层后清除胶囊高亮。
    setState(() => _activeQuickType = null);
  }

  Widget _buildBanner(List<DoubanSubject> items) {
    return _DoubanBanner(items: items, onTap: widget.onSubjectTap);
  }

  Widget _buildSection(DoubanHomeSection section) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        DoubanSectionHeader(title: section.title, icon: _sectionIcon(section.title)),
        DoubanSubjectRow(
          items: section.items,
          onTap: widget.onSubjectTap,
        ),
      ],
    );
  }
}

/// 轮播横幅（批次 E · E2-1 侧卡形态，对齐 iOS `BannerCarousel`
/// DoubanHomeView.swift:170-229）：
///   · `PageView(viewportFraction: 0.88)` 露出两侧卡边；
///   · 非当前页 `Transform.scale(0.88)` + `Opacity(0.5)`；
///   · 自动轮播 Timer（周期对齐 iOS `startAutoPlay` 4s）；
///   · 8 张上限（对齐 iOS banner 取前 8）。
/// 落地差异（登记）：iOS 手动拖拽阈值 50pt 为自实现 ScrollView 行为，
/// Flutter `PageView` 物理自带分页阈值，保持框架默认。
class _DoubanBanner extends StatefulWidget {
  const _DoubanBanner({required this.items, this.onTap});

  final List<DoubanSubject> items;
  final void Function(DoubanSubject subject)? onTap;

  @override
  State<_DoubanBanner> createState() => _DoubanBannerState();
}

class _DoubanBannerState extends State<_DoubanBanner> {
  /// 自动轮播间隔（对齐 iOS `startAutoPlay` 4s）。
  static const Duration _autoPlayInterval = Duration(seconds: 4);

  /// 侧卡张数上限（对齐 iOS `BannerCarousel` 8 张）。
  static const int _maxItems = 8;

  /// 侧卡缩放（非当前页 0.88，对齐 iOS）。
  static const double _sideScale = 0.88;

  /// 侧卡透明度（非当前页 0.5，对齐 iOS）。
  static const double _sideOpacity = 0.5;

  late List<DoubanSubject> _items =
      widget.items.take(_maxItems).toList(growable: false);
  final PageController _controller = PageController(viewportFraction: 0.88);
  Timer? _timer;
  int _page = 0;

  @override
  void initState() {
    super.initState();
    if (_items.length > 1) {
      _timer = Timer.periodic(_autoPlayInterval, (_) => _advance());
    }
  }

  @override
  void didUpdateWidget(covariant _DoubanBanner oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 横版海报回填 / 下拉刷新重新随机后，同步 items（保持当前页不跳）。
    final List<DoubanSubject> next =
        widget.items.take(_maxItems).toList(growable: false);
    bool same = next.length == _items.length;
    if (same) {
      for (int i = 0; i < next.length; i++) {
        if (!identical(next[i], _items[i])) {
          same = false;
          break;
        }
      }
    }
    if (same) return;
    _items = next;
    if (_page >= _items.length) {
      _page = _items.isEmpty ? 0 : _items.length - 1;
    }
    _timer?.cancel();
    _timer = null;
    if (_items.length > 1) {
      _timer = Timer.periodic(_autoPlayInterval, (_) => _advance());
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    _controller.dispose();
    super.dispose();
  }

  void _advance() {
    if (!mounted || !_controller.hasClients) return;
    final int next = (_page + 1) % _items.length;
    _controller.animateToPage(
      next,
      duration: const Duration(milliseconds: 350),
      curve: Curves.easeOut,
    );
  }

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    // 仅桌面平台启用自适应大封面（Android / iOS / TV 恒 200，与 iOS 基线一致）。
    final UiFormController? form = _watchForm(context);
    final bool isDesktop = form?.env.isDesktop ?? false;
    // 桌面端跟随「显示模式」：强制「手机（竖屏）」时高度上限收紧。
    final bool portraitMode =
        isDesktop && form?.override == UiFormOverride.portrait;
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        final double width = constraints.hasBoundedWidth
            ? constraints.maxWidth
            : MediaQuery.sizeOf(context).width;
        final double height = DoubanBannerMetrics.heightFor(
          isDesktop: isDesktop,
          viewportW: width,
          portraitMode: portraitMode,
        );
        final double cardWidth = width * DoubanBannerMetrics.viewportFraction -
            VboxSpacing.xs * 2;
        final bool wide = isDesktop &&
            cardWidth >= DoubanBannerMetrics.wideInfoBreakpoint;
        final double radius = wide ? 16 : 12;
        return Column(
          children: <Widget>[
            SizedBox(
              height: height,
              child: RemoteScrollable(
                axis: Axis.horizontal,
                pageController: _controller,
                child: PageView.builder(
                controller: _controller,
                itemCount: _items.length,
                onPageChanged: (int i) => setState(() => _page = i),
                itemBuilder: (BuildContext context, int i) {
                  final DoubanSubject subject = _items[i];
                  final bool current = i == _page;
                  // 非当前页侧卡：缩放 + 半透明（对齐 iOS 侧卡形态）。
                  return AnimatedOpacity(
                    duration: const Duration(milliseconds: 250),
                    opacity: current ? 1 : _sideOpacity,
                    child: Transform.scale(
                      scale: current ? 1 : _sideScale,
                      child: Padding(
                        padding: VboxSpacing.symmetric(
                          horizontal: VboxSpacing.xs,
                        ),
                        child: FocusableTap(
                          onTap: () => widget.onTap?.call(subject),
                          borderRadius: BorderRadius.circular(radius),
                          semanticLabel: subject.title,
                          strokeWidth: TvFocusStyle.stroke,
                          scaleOnFocus: TvFocusStyle.scaleLarge,
                          child: ClipRRect(
                            borderRadius: BorderRadius.circular(radius),
                            child: Stack(
                              fit: StackFit.expand,
                              children: <Widget>[
                                // 对齐 iOS `BannerCard3D.imageLayer`：
                                // 优先横版海报 backdropUrl，未回填/失败时回退竖版封面。
                                PlatformAsyncImage(
                                  url: subject.backdropUrl ?? subject.coverUrl,
                                  fit: BoxFit.cover,
                                ),
                                Align(
                                  alignment: Alignment.bottomLeft,
                                  child: Container(
                                    width: double.infinity,
                                    padding: EdgeInsets.all(
                                      wide ? VboxSpacing.lg : VboxSpacing.md,
                                    ),
                                    decoration: BoxDecoration(
                                      gradient: LinearGradient(
                                        begin: Alignment.topCenter,
                                        end: Alignment.bottomCenter,
                                        colors: wide
                                            ? <Color>[
                                                Colors.transparent,
                                                Colors.black
                                                    .withValues(alpha: 0.35),
                                                Colors.black
                                                    .withValues(alpha: 0.82),
                                              ]
                                            : <Color>[
                                                Colors.transparent,
                                                Colors.black
                                                    .withValues(alpha: 0.72),
                                              ],
                                        stops: wide
                                            ? <double>[0.30, 0.66, 1.0]
                                            : null,
                                      ),
                                    ),
                                    child: Column(
                                      mainAxisSize: MainAxisSize.min,
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: <Widget>[
                                        if (wide) ..._buildMeta(subject),
                                        Text(
                                          subject.title,
                                          maxLines: wide ? 1 : 2,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontSize: wide
                                                ? VboxTypography.s18
                                                : VboxTypography.s16,
                                            fontWeight: FontWeight.w600,
                                            color: Colors.white,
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
                    ),
                  );
                },
              ),
              ),
            ),
            const SizedBox(height: VboxSpacing.sm),
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: <Widget>[
                for (int i = 0; i < _items.length; i++)
                  if (wide)
                    Container(
                      width: i == _page ? 16 : 4,
                      height: 4,
                      margin: const EdgeInsets.symmetric(
                        horizontal: VboxSpacing.xs,
                      ),
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(4),
                        color: i == _page
                            ? scheme.primary
                            : scheme.outlineVariant,
                      ),
                    )
                  else
                    Container(
                      width: 8,
                      height: 8,
                      margin: const EdgeInsets.symmetric(horizontal: 3),
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: i == _page
                            ? scheme.primary
                            : scheme.outlineVariant,
                      ),
                    ),
              ],
            ),
          ],
        );
      },
    );
  }

  /// 桌面宽卡片信息行：评分 · 年份 · 类型（对齐 iOS `BannerItem` 的
  /// `ratingValue / year / genres`；无任何字段时返回空列表不占位）。
  List<Widget> _buildMeta(DoubanSubject subject) {
    final List<String> parts = <String>[];
    if (subject.rating > 0) {
      parts.add('★ ${subject.rating.toStringAsFixed(1)}');
    }
    final String? year = subject.year;
    if (year != null && year.isNotEmpty) parts.add(year);
    if (subject.genres.isNotEmpty) {
      parts.add(subject.genres.take(2).join(' / '));
    }
    if (parts.isEmpty) return const <Widget>[];
    return <Widget>[
      Text(
        parts.join('  ·  '),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          fontSize: VboxTypography.s13,
          fontWeight: FontWeight.w500,
          color: Colors.white.withValues(alpha: 0.78),
        ),
      ),
      const SizedBox(height: VboxSpacing.xs),
    ];
  }
}
