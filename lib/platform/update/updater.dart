/// 平台层：自更新器（批次 K · K-更1；2026-12 下载链优化：方案 A 自适应选源）。
///
/// 对齐 iOS `vbox/Services/UpdateManager.swift`（2026-12 同步优化）：
/// 1. `check`：GitHub Releases `?per_page=1`（直连超时/失败自动回退公共加速代理拉 API JSON）
///    → 归一为 [UpdateManifest] → 与本地版本数值比较；5 分钟内存缓存；
/// 2. `download`：可用加速代理池（`gh-proxy.com` / `gh-proxy.org` / `ghproxy.net` 慢备胎 + 直连 GitHub）：
///    - 启动：读跨启动持久化的源口碑（EWMA 吞吐）排序 → 可选首块竞速；
///    - 下载中（方案 A）：1s 滑动窗口测速；速度跌破绝对底线（30KB/s）持续 4s，或每下满
///      6MB「段边界」时，后台对其它候选源并发发 256KB Range 探测（只认 206），挑战者须比
///      当前源快 ≥1.3 倍且距上次切换 ≥6s 才切；切换走 `.part` + Range 断点续传，进度不回退；
///    - 429/403 冷却 10 分钟（随源口碑一起落盘）；HTML 假包拦截；15s 无数据看门狗；SHA-256 校验；
/// 3. `install`：Android 走 [UpdateInstallBridge]；桌面交给系统默认程序打开，失败回退发布页。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../core/constants/app_constants.dart';
import '../../core/utils/logger.dart';
import '../../domain/entities/update/update_manifest.dart';
import 'update_install_bridge.dart';

/// 更新包落盘目录提供者（默认走 `path_provider`；单测注入临时目录）。
typedef UpdateDirectoryProvider = Future<Directory> Function();

/// 下载被取消（内部信号，不外泄）。
class _DownloadCancelled implements Exception {
  const _DownloadCancelled();
}


/// 下载中探测到更快的候选源（内部信号，带挑战者 URL）。
class _SwitchSource implements Exception {
  const _SwitchSource(this.url);
  final String url;
}

/// 单个源的持久化口碑（EWMA 吞吐 / 冷却 / 失败计数）。
class _SourceStat {
  double bps = 0;
  int updatedAtMs = 0;
  int cooldownUntilMs = 0;
  int fails = 0;
}

/// 自更新器（[ChangeNotifier]；设置页 / 更新弹窗监听其状态）。
class Updater extends ChangeNotifier {
  /// 构造（依赖全可注入，便于单测）。
  Updater({
    http.Client? client,
    UpdateInstallBridge? bridge,
    this.repoOwner = defaultRepoOwner,
    this.repoName = defaultRepoName,
    this.localVersion = AppInfo.version,
    UpdatePlatform? platformOverride,
    bool? androidOverride,
    UpdateDirectoryProvider? directoryProvider,
    bool? enableProbe,
    Duration streamIdleTimeout = defaultStreamIdleTimeout,
    List<String>? downloadProxies,
    double? minSpeedBps,
    Duration? slowTolerance,
    Duration? minSwitchHold,
    double? challengerAdvantage,
    Duration? speedSampleInterval,
    int? epochBytes,
  })  : _client = client ?? http.Client(),
        _enableProbe = enableProbe ?? (client == null),
        _streamIdleTimeout = streamIdleTimeout,
        _downloadProxies = List<String>.unmodifiable(
          downloadProxies ?? defaultDownloadProxies,
        ),
        _minSpeedBps = minSpeedBps ?? defaultMinSpeedBps,
        _slowTolerance = slowTolerance ?? defaultSlowTolerance,
        _minSwitchHold = minSwitchHold ?? defaultMinSwitchHold,
        _challengerAdvantage = challengerAdvantage ?? defaultChallengerAdvantage,
        _speedSampleInterval = speedSampleInterval ?? defaultSpeedSampleInterval,
        _epochBytes = epochBytes ?? defaultEpochBytes,
        _bridge = bridge ?? MethodChannelUpdateInstallBridge(),
        _platformOverride = platformOverride,
        _isAndroid = androidOverride ?? Platform.isAndroid,
        _directoryProvider = directoryProvider ?? _defaultUpdateDir;

  /// 全局单例（设置页 / 弹窗共用同一状态）。
  static final Updater instance = Updater();

  /// 分发仓库属主（对齐 iOS `UpdateManager.repoOwner`）。
  static const String defaultRepoOwner = 'vbox-Ai';

  /// 分发仓库名（对齐 iOS `UpdateManager.repoName`）。
  static const String defaultRepoName = 'app';

  /// 日志标签。
  static const String logTag = 'update';

  /// 更新包目录名（落在应用支持目录下；Android FileProvider 白名单需一致）。
  static const String updateDirName = 'updates';

  /// 非强制检查的最小间隔（对齐 iOS `checkInterval = 300s`）。
  static const Duration checkInterval = Duration(minutes: 5);

  /// 慢速源绝对底线（30 KB/s；低于此值即计入慢速计时）。
  static const double defaultMinSpeedBps = 30720;

  /// 慢速持续多久判定该源「疑似不可用」，触发挑战者探测（配合滞回 [defaultMinSwitchHold]）。
  static const Duration defaultSlowTolerance = Duration(seconds: 4);

  /// 切换后至少保持多久才允许再次切换（防抖动）。
  static const Duration defaultMinSwitchHold = Duration(seconds: 6);

  /// 挑战者必须比当前源快多少倍才切换（滞回，防两个源来回摇摆）。
  static const double defaultChallengerAdvantage = 1.3;

  /// 速度采样间隔（每次采样计算实时速度并更新 EWMA）。
  static const Duration defaultSpeedSampleInterval = Duration(seconds: 1);

  /// 每下载这么多新字节做一次「段边界」重新评估（探测挑战者）。
  static const int defaultEpochBytes = 6 * 1024 * 1024;

  /// 挑战者探测窗口（Range 请求字节数）与单次探测超时。
  static const int probeWindowBytes = 256 * 1024;
  static const Duration probeTimeout = Duration(seconds: 3);

  /// 源口碑落盘文件名（与安装包同目录；不碰 UserDefaults / PrefsManager 契约键）。
  static const String sourceStatsFileName = 'source_stats.json';

  /// 响应体流无数据看门狗超时（连续无 chunk 到达即切源；治代理回响应头后挂死）。
  static const Duration defaultStreamIdleTimeout = Duration(seconds: 15);

  /// 下载候选代理池（2026-12 实测可用池；剔除 NXDOMAIN 的 ghfast.top 与返回 HTML 的 ghproxy.link）。
  /// 慢备胎 `ghproxy.net` 放最后。
  static const List<String> defaultDownloadProxies = <String>[
    'https://gh-proxy.com',
    'https://gh-proxy.org',
    'https://ghproxy.net',
  ];

  /// 本会话记忆的最快加速源前缀（如 `https://gh-proxy.org`；进程内共享，跨冷启动不持久化）。
  static String? sessionPreferredProxy;

  /// 429 / 403 限流冷却时长。
  static const Duration rateLimitCooldown = Duration(minutes: 10);

  /// 期望 `.part` 路径（带版本号，避免不同版本残留包拼字节）。供实现与单测共用。
  @visibleForTesting
  static String partFilePath(String destPath, String version) {
    final String safe = version.trim().isEmpty
        ? 'latest'
        : version.trim().replaceAll(RegExp(r'[^0-9A-Za-z._-]'), '_');
    return '$destPath.$safe.part';
  }

  final http.Client _client;
  final bool _enableProbe;
  final Duration _streamIdleTimeout;
  final List<String> _downloadProxies;
  final double _minSpeedBps;
  final Duration _slowTolerance;
  final Duration _minSwitchHold;
  final double _challengerAdvantage;
  final Duration _speedSampleInterval;
  final int _epochBytes;
  /// 源口碑（key = 代理前缀 `https://gh-proxy.com` 或 `direct`）。
  final Map<String, _SourceStat> _sourceStats = <String, _SourceStat>{};
  final Map<String, DateTime> _cooldownUntil = <String, DateTime>{};
  final UpdateInstallBridge _bridge;

  /// 分发仓库属主。
  final String repoOwner;

  /// 分发仓库名。
  final String repoName;

  /// 本地版本（默认 [AppInfo.version]；单测注入）。
  final String localVersion;

  final UpdatePlatform? _platformOverride;
  final bool _isAndroid;
  final UpdateDirectoryProvider _directoryProvider;

  // ─────────────── 检查状态 ───────────────
  bool _isChecking = false;
  bool _hasUpdate = false;
  String _latestVersion = '';
  int _latestBuild = 0;
  String? _downloadUrl;
  String? _releasePageUrl;
  List<String> _releaseNotes = const <String>[];
  String? _updateError;

  // ─────────────── 下载 / 安装状态 ───────────────
  bool _isDownloading = false;
  double _downloadProgress = 0;
  String? _downloadedPath;
  String? _downloadError;
  String? _installMessage;
  String _downloadSourceLabel = '';
  String _downloadStatusHint = '';
  double _downloadSpeedBps = 0;
  int _downloadedBytes = 0;
  int _totalBytes = 0;

  /// 是否已缩小为悬浮气泡（对齐 iOS `isMinimized`）。
  bool _isMinimized = false;

  UpdatePlatform? _platform;
  UpdateAsset? _asset;

  DateTime? _lastCheckAt;
  int _downloadToken = 0;
  bool _disposed = false;

  // ─────────────── 只读状态 ───────────────

  /// 是否正在检查。
  bool get isChecking => _isChecking;

  /// 是否有可用更新。
  bool get hasUpdate => _hasUpdate;

  /// 最新版本号（已清洗）。
  String get latestVersion => _latestVersion;

  /// 最新构建号（0 = 未知）。
  int get latestBuild => _latestBuild;

  /// 当前平台安装包下载地址（无则 null）。
  String? get downloadUrl => _downloadUrl;

  /// 分享用的下载地址（主代理前缀 + 原始地址；未检查出下载地址时回退最新 IPA 直链）。
  String get shareUrl {
    final String fallback =
        'https://github.com/$repoOwner/$repoName/releases/latest/download/vbox.ipa';
    final String raw = _downloadUrl ?? fallback;
    if (_isGitHubAssetHost(Uri.tryParse(raw)?.host ?? '')) {
      final String proxy = sessionPreferredProxy ?? _downloadProxies.first;
      return '$proxy/$raw';
    }
    return raw;
  }

  /// Release 页面地址（浏览器兜底）。
  String? get releasePageUrl => _releasePageUrl;

  /// 更新说明条目（已拆条去前缀）。
  List<String> get releaseNotes => _releaseNotes;

  /// 检查失败信息。
  String? get updateError => _updateError;

  /// 下载进度 0.0 ~ 1.0。
  double get downloadProgress => _downloadProgress;

  /// 是否正在下载。
  bool get isDownloading => _isDownloading;

  /// 已下载安装包路径（null = 未完成）。
  String? get downloadedPath => _downloadedPath;

  /// 是否已有可安装的安装包。
  bool get hasDownloaded => _downloadedPath != null;

  /// 下载失败信息。
  String? get downloadError => _downloadError;

  /// 当前下载源标签（如「加速源 gh-proxy.com」/「GitHub 直连」；测速阶段为空）。
  String get downloadSourceLabel => _downloadSourceLabel;

  /// 阶段提示（如「正在选择最快下载源…」/「正在切换加速源…」）。
  String get downloadStatusHint => _downloadStatusHint;

  /// 实时速度（字节/秒）。
  double get downloadSpeedBps => _downloadSpeedBps;

  /// 当前已下载字节数（含续传已落盘部分）。
  int get downloadedBytes => _downloadedBytes;

  /// 完整安装包总字节数（未知为 0）。
  int get totalBytes => _totalBytes;

  /// 安装引导信息。
  String? get installMessage => _installMessage;

  /// 是否已缩小为悬浮气泡。
  bool get isMinimized => _isMinimized;

  /// 当前检查命中的平台（null = 非三端 / 未检查）。
  UpdatePlatform? get platform => _platform;

  // ─────────────── 检查更新 ───────────────

  /// 检查更新（[force] = true 跳过 5 分钟内存缓存）。
  Future<void> check({bool force = false}) async {
    if (!force &&
        _lastCheckAt != null &&
        DateTime.now().difference(_lastCheckAt!) < checkInterval) {
      AppLog.debug(logTag, '距上次检查不足 5 分钟，跳过');
      return;
    }
    _lastCheckAt = DateTime.now();
    _isChecking = true;
    _updateError = null;
    _emit();

    try {
      final UpdateManifest? manifest = await _fetchManifest();
      if (manifest == null) {
        _updateError = '检查更新失败：未获取到版本信息';
      } else {
        _latestVersion = manifest.version;
        _latestBuild = manifest.build;
        _releaseNotes = manifest.notes;
        _releasePageUrl = manifest.releasePageUrl;
        _platform = _platformOverride ?? UpdatePlatform.current();
        _asset = _platform == null ? null : manifest.assetFor(_platform!);
        _downloadUrl = _asset?.url;
        _hasUpdate = manifest.isNewerThan(localVersion);
        if (_hasUpdate && _asset == null) {
          _updateError = '发现新版本，但当前平台暂无可用安装包';
        }
        AppLog.info(
          logTag,
          '检查完成：本地 $localVersion，远程 ${manifest.version}，'
          'hasUpdate=$_hasUpdate',
        );
      }
    } catch (e) {
      _updateError = '检查更新失败：$e';
      AppLog.warn(logTag, '检查更新异常', error: e);
    }

    _isChecking = false;
    _emit();
  }

  /// 拉取 GitHub Releases 最新一条：直连优先，失败/超时/非 200 回退加速代理拉 API JSON。
  Future<UpdateManifest?> _fetchManifest() async {
    final String apiPath = '/repos/$repoOwner/$repoName/releases?per_page=1';
    final List<Uri> uris = <Uri>[
      Uri.parse('https://api.github.com$apiPath'),
      Uri.parse('https://gh-proxy.com/https://api.github.com$apiPath'),
      Uri.parse('https://gh-proxy.org/https://api.github.com$apiPath'),
    ];
    Object? lastError;
    for (final Uri uri in uris) {
      try {
        final http.Response res = await _client.get(uri, headers: <String, String>{
          'user-agent': 'Mozilla/5.0',
          'accept': 'application/vnd.github+json',
        }).timeout(const Duration(seconds: 8));
        if (res.statusCode != 200) {
          throw HttpException('HTTP ${res.statusCode}');
        }
        final Object? decoded = jsonDecode(utf8.decode(res.bodyBytes));
        if (decoded is List && decoded.isNotEmpty) {
          return UpdateManifest.fromGitHubRelease(decoded.first);
        }
      } catch (e) {
        lastError = e;
        AppLog.warn(logTag, '版本检查通道失败：${uri.host}', error: e);
      }
    }
    if (lastError != null) throw lastError;
    return null;
  }

  // ─────────────── 下载安装包 ───────────────

  /// 下载当前平台安装包（方案 A：源口碑排序 + 竞速 + 下载中挑战者探测 + 滞回切换 + 断点续传 + 校验）。
  Future<void> download() async {
    final UpdateAsset? asset = _asset;
    final String url = asset?.url ?? '';
    if (asset == null || url.isEmpty) {
      _downloadError = '下载链接无效';
      _emit();
      return;
    }

    _isDownloading = true;
    _downloadProgress = 0;
    _downloadError = null;
    _downloadedPath = null;
    _installMessage = null;
    _downloadSourceLabel = '';
    _downloadSpeedBps = 0;
    _downloadedBytes = 0;
    _totalBytes = asset.sizeBytes;
    _emit();

    final int token = ++_downloadToken;
    final Directory dir = await _directoryProvider();
    if (!dir.existsSync()) await dir.create(recursive: true);
    final File dest = File(p.join(dir.path, 'vbox_update${_extensionFor(_platform)}'));
    final String partPath = partFilePath(dest.path, _latestVersion);
    final File part = File(partPath);

    // 清理旧版本残留 .part（防止跨版本拼字节，也释放磁盘）。
    _cleanupStaleParts(dir, dest.path, partPath);
    // 读取上次的源口碑（EWMA 速度 / 冷却），用于冷启动排序（失败不影响下载）。
    await _loadSourceStats();
    if (token != _downloadToken) return;

    List<String> candidates = _orderedCandidates(url);
    if (_enableProbe && candidates.length > 1) {
      _downloadStatusHint = '正在选择最快下载源…';
      _emit();
      candidates = await _raceCandidates(candidates, token);
    }
    if (token != _downloadToken) return;

    String? lastCandidate;
    while (candidates.isNotEmpty) {
      if (token != _downloadToken) return;
      final String candidate = candidates.removeAt(0);
      _currentSourceReset(candidate, lastCandidate != null);
      _emit();
      final Stopwatch attemptWatch = Stopwatch()..start();
      final int bytesBefore = part.existsSync() ? part.lengthSync() : 0;
      try {
        await _downloadTo(
          Uri.parse(candidate),
          dest,
          part,
          token,
          challengers: List<String>.of(candidates),
        );
        if (token != _downloadToken) return;
        final String expected = asset.sha256.toLowerCase();
        if (expected.isNotEmpty) {
          final String actual = await _sha256File(dest);
          if (actual != expected) {
            if (await dest.existsSync()) await dest.delete();
            if (await part.existsSync()) await part.delete();
            throw StateError('安装包 SHA-256 校验失败');
          }
        }
        final int bytesAfter = dest.existsSync() ? dest.lengthSync() : 0;
        final int gained = bytesAfter > bytesBefore ? bytesAfter - bytesBefore : bytesAfter;
        final double secs = attemptWatch.elapsedMicroseconds / 1e6;
        _recordSuccess(candidate, secs > 0 ? gained / secs : 0.0);
        _rememberPreferredProxy(candidate);
        await _saveSourceStats();
        _downloadProgress = 1;
        _downloadedPath = dest.path;
        _isDownloading = false;
        _downloadStatusHint = '';
        _downloadSpeedBps = 0;
        _emit();
        AppLog.info(logTag, '安装包下载完成：${dest.path}');
        return;
      } on _DownloadCancelled {
        return;
      } on _SwitchSource catch (s) {
        if (token != _downloadToken) return;
        AppLog.info(logTag, '下载中探测到更快的源，断点切换：${_sourceLabel(s.url)}');
        // 挑战者排最前；原源保留在队尾兜底（它可能只是暂时拥塞）。
        candidates = <String>[
          s.url,
          ...candidates.where((String u) => u != s.url && u != candidate),
          candidate,
        ];
        _recordFailure(candidate);
        lastCandidate = candidate;
      } catch (e) {
        if (token != _downloadToken) return;
        AppLog.warn(logTag, '下载源失败：$candidate', error: e);
        _recordFailure(candidate);
        lastCandidate = candidate;
      }
    }

    await _saveSourceStats();
    _downloadError = '所有下载源均失败，请检查网络';
    _isDownloading = false;
    _downloadStatusHint = '';
    _downloadSpeedBps = 0;
    _emit();
  }


  void _currentSourceReset(String candidate, bool isSwitch) {
    _downloadSourceLabel = _sourceLabel(candidate);
    _downloadStatusHint = isSwitch ? '已切换加速源（断点续传）…' : '';
  }

  static String _sourceLabel(String candidateUrl) {
    final Uri? u = Uri.tryParse(candidateUrl);
    final String host = u?.host ?? '';
    if (host == 'github.com') return 'GitHub 直连';
    for (final String p in defaultDownloadProxies) {
      if (candidateUrl.startsWith('$p/')) {
        final String h = Uri.parse(p).host;
        return h == 'ghproxy.net' ? '备用加速源 $h' : '加速源 $h';
      }
    }
    return '下载源 $host';
  }

  /// 清理非当前版本或旧版固定命名残留的 .part 文件（best-effort）。
  void _cleanupStaleParts(Directory dir, String destPath, String keepPartPath) {
    final String baseName = p.basename(destPath);
    try {
      for (final FileSystemEntity f in dir.listSync()) {
        if (f is! File) continue;
        final String name = p.basename(f.path);
        if (!name.startsWith(baseName) || !name.endsWith('.part')) continue;
        if (f.path == keepPartPath) continue;
        try {
          f.deleteSync();
        } catch (_) {
          // 占用中忽略。
        }
      }
    } catch (_) {
      // 目录遍历失败不影响下载。
    }
  }

  /// 源口碑 key：代理用前缀（`https://gh-proxy.com`），直连用 `direct`。
  String _statKey(String candidateUrl) => _proxyPrefixOf(candidateUrl) ?? 'direct';

  /// 生成下载候选 URL 列表：可用代理（去冷却）→ 源口碑 EWMA 吞吐降序（同分保持默认顺序，
  /// 会话记忆源加权 15%）→ 直连 GitHub 永远垫底。
  List<String> _orderedCandidates(String rawUrl) {
    final String host = Uri.tryParse(rawUrl)?.host ?? '';
    if (!_isGitHubAssetHost(host)) return <String>[rawUrl];

    final DateTime now = DateTime.now();
    List<String> active = _downloadProxies.where((String p) {
      final DateTime? until = _cooldownUntil[p];
      return until == null || until.isBefore(now);
    }).toList();
    if (active.isEmpty) active = List<String>.of(_downloadProxies);

    final String? pref = sessionPreferredProxy;
    final Map<String, int> baseIndex = <String, int>{
      for (int i = 0; i < active.length; i++) active[i]: i,
    };
    double scoreOf(String prefix) {
      final double bps = _sourceStats[prefix]?.bps ?? 0;
      return prefix == pref ? bps * 1.15 : bps;
    }

    active.sort((String x, String y) {
      final int c = scoreOf(y).compareTo(scoreOf(x));
      if (c != 0) return c;
      return (baseIndex[x] ?? 0).compareTo(baseIndex[y] ?? 0);
    });
    return <String>[
      for (final String proxy in active) '$proxy/$rawUrl',
      rawUrl,
    ];
  }

  /// 读取源口碑（best-effort；损坏/缺失静默忽略）并恢复冷却表。
  Future<void> _loadSourceStats() async {
    try {
      final Directory dir = await _directoryProvider();
      final File f = File(p.join(dir.path, sourceStatsFileName));
      if (!f.existsSync()) return;
      final Object? decoded = jsonDecode(f.readAsStringSync());
      if (decoded is! Map) return;
      final int nowMs = DateTime.now().millisecondsSinceEpoch;
      for (final MapEntry<dynamic, dynamic> e in decoded.entries) {
        final Object? v = e.value;
        if (v is! Map) continue;
        final _SourceStat st = _SourceStat();
        st.bps = (v['bps'] as num?)?.toDouble() ?? 0;
        st.updatedAtMs = (v['updated_at'] as num?)?.toInt() ?? 0;
        st.cooldownUntilMs = (v['cooldown_until'] as num?)?.toInt() ?? 0;
        st.fails = (v['fails'] as num?)?.toInt() ?? 0;
        _sourceStats['${e.key}'] = st;
        if (st.cooldownUntilMs > nowMs) {
          _cooldownUntil['${e.key}'] =
              DateTime.fromMillisecondsSinceEpoch(st.cooldownUntilMs);
        }
      }
    } catch (_) {
      // 源口碑只是决策辅助，读失败按默认顺序走。
    }
  }

  /// 源口碑落盘（best-effort）。
  Future<void> _saveSourceStats() async {
    try {
      final Directory dir = await _directoryProvider();
      if (!dir.existsSync()) await dir.create(recursive: true);
      final Map<String, Object?> out = <String, Object?>{};
      _sourceStats.forEach((String k, _SourceStat st) {
        out[k] = <String, Object?>{
          'bps': st.bps,
          'updated_at': st.updatedAtMs,
          'cooldown_until': st.cooldownUntilMs,
          'fails': st.fails,
        };
      });
      File(p.join(dir.path, sourceStatsFileName)).writeAsStringSync(jsonEncode(out));
    } catch (_) {
      // 忽略写入失败。
    }
  }

  void _recordSuccess(String candidate, double bps) {
    if (bps <= 0) return;
    final _SourceStat st = _sourceStats.putIfAbsent(_statKey(candidate), () => _SourceStat());
    st.bps = st.bps <= 0 ? bps : st.bps * 0.6 + bps * 0.4;
    st.updatedAtMs = DateTime.now().millisecondsSinceEpoch;
    st.cooldownUntilMs = 0;
    st.fails = 0;
  }

  void _recordFailure(String candidate) {
    final _SourceStat st = _sourceStats.putIfAbsent(_statKey(candidate), () => _SourceStat());
    st.fails = st.fails + 1;
    st.updatedAtMs = DateTime.now().millisecondsSinceEpoch;
  }

  static bool _isGitHubAssetHost(String host) =>
      host == 'github.com' ||
      host == 'api.github.com' ||
      host == 'raw.githubusercontent.com' ||
      host.endsWith('.github.io');

  static String? _proxyPrefixOf(String candidateUrl) {
    for (final String p in defaultDownloadProxies) {
      if (candidateUrl.startsWith('$p/')) return p;
    }
    return null;
  }

  void _rememberPreferredProxy(String candidateUrl) {
    final String? prefix = _proxyPrefixOf(candidateUrl);
    if (prefix != null) sessionPreferredProxy = prefix;
  }

  /// 并发小分块竞速（前 2 个主代理 + 直连）选出最快首块源，放在候选列表最前。
  Future<List<String>> _raceCandidates(List<String> candidates, int token) async {
    final List<String> probeTargets = <String>[];
    for (final String c in candidates) {
      final String? prefix = _proxyPrefixOf(c);
      if (prefix != null && !probeTargets.any((String u) => _proxyPrefixOf(u) == prefix)) {
        // 只竞速前两个主代理（.net 慢备胎不浪费 64KB 探测流量）。
        if (!prefix.contains('ghproxy.net') && probeTargets.length < 2) {
          probeTargets.add(c);
        }
      } else if (prefix == null && !probeTargets.contains(c) && probeTargets.length < 3) {
        probeTargets.add(c);
      }
    }
    if (probeTargets.isEmpty) return candidates;

    final List<Future<MapEntry<String, Duration>?>> tasks =
        <Future<MapEntry<String, Duration>?>>[
      for (final String u in probeTargets) _probeOne(u),
    ];
    List<MapEntry<String, Duration>?> results;
    try {
      results = await Future.wait(tasks).timeout(const Duration(seconds: 5));
    } catch (_) {
      return candidates;
    }
    if (token != _downloadToken) return candidates;

    final List<MapEntry<String, Duration>> ok = results
        .whereType<MapEntry<String, Duration>>()
        .toList()
      ..sort((MapEntry<String, Duration> a, MapEntry<String, Duration> b) =>
          a.value.compareTo(b.value));
    if (ok.isEmpty) return candidates;

    final Set<String> ordered = <String>{
      for (final MapEntry<String, Duration> e in ok) e.key,
      ...candidates,
    };
    final List<String> out = ordered.toList();
    AppLog.info(logTag, '竞速选源结果：$out');
    return out;
  }

  Future<MapEntry<String, Duration>?> _probeOne(String url) async {
    final Stopwatch sw = Stopwatch()..start();
    try {
      final http.Request req = http.Request('GET', Uri.parse(url))
        ..headers['user-agent'] = 'Mozilla/5.0'
        ..headers['range'] = 'bytes=0-65535';
      final http.StreamedResponse res =
          await _client.send(req).timeout(const Duration(milliseconds: 3500));
      if (res.statusCode < 200 || res.statusCode >= 300) {
        await res.stream.drain<void>();
        return null;
      }
      final StreamIterator<List<int>> it = StreamIterator<List<int>>(res.stream);
      try {
        final bool has = await it.moveNext().timeout(
              const Duration(milliseconds: 3500),
            );
        if (!has || it.current.isEmpty ||
            _looksLikeHtml(it.current, res.headers['content-type'])) {
          return null;
        }
        sw.stop();
        return MapEntry<String, Duration>(url, sw.elapsed);
      } finally {
        await it.cancel();
      }
    } catch (_) {
      return null;
    }
  }

  void _markCooldown(Uri uri) {
    final String key = _statKey(uri.toString());
    final DateTime until = DateTime.now().add(rateLimitCooldown);
    _cooldownUntil[key] = until;
    final _SourceStat st = _sourceStats.putIfAbsent(key, () => _SourceStat());
    st.cooldownUntilMs = until.millisecondsSinceEpoch;
    AppLog.warn(logTag, '源触发限流（429/403），冷却 10 分钟：$key');
  }

  /// 在下载进行中并发探测其它候选源：对当前偏移发 256KB Range 请求（只认 206 且非 HTML），
  /// 按 ≤900ms 窗口内的实际吞吐估算速度；挑战者须明显快于当前源（≥[_challengerAdvantage] 倍），
  /// 或当前源低于绝对底线时挑战者更快，才返回该候选 URL。
  Future<String?> _pickChallenger({
    required List<String> challengers,
    required int offset,
    required double currentBps,
    required int token,
  }) async {
    final DateTime now = DateTime.now();
    final List<String> targets = <String>[];
    for (final String c in challengers) {
      final DateTime? until = _cooldownUntil[_statKey(c)];
      if (until != null && until.isAfter(now)) continue;
      targets.add(c);
    }
    if (targets.isEmpty) return null;
    final List<Future<MapEntry<String, double>?>> tasks =
        <Future<MapEntry<String, double>?>>[
      for (final String c in targets) _probeChallenger(c, offset),
    ];
    List<MapEntry<String, double>?> results;
    try {
      results = await Future.wait(tasks)
          .timeout(probeTimeout + const Duration(seconds: 1));
    } catch (_) {
      return null;
    }
    if (token != _downloadToken) return null;
    final List<MapEntry<String, double>> ok =
        results.whereType<MapEntry<String, double>>().toList()
          ..sort((MapEntry<String, double> x, MapEntry<String, double> y) =>
              y.value.compareTo(x.value));
    if (ok.isEmpty) return null;
    final MapEntry<String, double> best = ok.first;
    final double bestBps = best.value;
    if (bestBps <= 0) return null;
    final bool clearlyFaster =
        currentBps <= 0 || bestBps >= currentBps * _challengerAdvantage;
    final bool belowFloor = currentBps < _minSpeedBps && bestBps > currentBps;
    if (!clearlyFaster && !belowFloor) return null;
    AppLog.info(
      logTag,
      '挑战者 ${_sourceLabel(best.key)} 更快：${(bestBps / 1024).round()}KB/s '
          'vs 当前 ${(currentBps / 1024).round()}KB/s',
    );
    return best.key;
  }

  /// 单个挑战者探测：Range 请求当前偏移起 256KB，只接受 206，按时间窗口估算吞吐（null = 不可用）。
  Future<MapEntry<String, double>?> _probeChallenger(String url, int offset) async {
    final Stopwatch sw = Stopwatch()..start();
    try {
      final http.Request req = http.Request('GET', Uri.parse(url))
        ..headers['user-agent'] = 'Mozilla/5.0'
        ..headers['range'] = 'bytes=$offset-${offset + probeWindowBytes - 1}';
      final http.StreamedResponse res =
          await _client.send(req).timeout(probeTimeout);
      if (res.statusCode != HttpStatus.partialContent) {
        await res.stream.listen(null).cancel();
        return null;
      }
      final String? ct = res.headers['content-type'];
      if (ct != null && ct.toLowerCase().contains('text/html')) {
        await res.stream.listen(null).cancel();
        return null;
      }
      final StreamIterator<List<int>> it = StreamIterator<List<int>>(res.stream);
      final DateTime t0 = DateTime.now();
      int got = 0;
      try {
        while (got < probeWindowBytes &&
            DateTime.now().difference(t0) < const Duration(milliseconds: 900)) {
          final bool has = await it.moveNext().timeout(probeTimeout);
          if (!has) break;
          got += it.current.length;
        }
      } finally {
        await it.cancel();
      }
      sw.stop();
      if (got <= 0) return null;
      final double secs = sw.elapsedMicroseconds / 1e6;
      return MapEntry<String, double>(url, got / (secs <= 0 ? 0.001 : secs));
    } catch (_) {
      return null;
    }
  }

  /// 流式下载单个候选地址到 `.part`：206 续传 / 200 重写；滑动窗口测速 + 段边界/慢速时探测
  /// 挑战者，满足滞回条件抛 [_SwitchSource] 断点换源；带无数据看门狗、HTML 拦截、提前结束检测。
  Future<void> _downloadTo(
    Uri uri,
    File dest,
    File part,
    int token, {
    List<String> challengers = const <String>[],
  }) async {
    final int resumeFrom =
        part.existsSync() && part.lengthSync() > 0 ? part.lengthSync() : 0;

    final http.Request req = http.Request('GET', uri)
      ..headers['user-agent'] = 'Mozilla/5.0';
    if (resumeFrom > 0) {
      req.headers['range'] = 'bytes=$resumeFrom-';
    }
    final http.StreamedResponse res =
        await _client.send(req).timeout(const Duration(seconds: 20));

    if (res.statusCode == 429 || res.statusCode == 403) {
      _markCooldown(uri);
      throw HttpException('HTTP ${res.statusCode}');
    }
    if (res.statusCode != 200 && res.statusCode != HttpStatus.partialContent) {
      throw HttpException('HTTP ${res.statusCode}');
    }
    final String? ct = res.headers['content-type'];
    if (ct != null && ct.toLowerCase().contains('text/html')) {
      throw StateError('源返回 HTML 网页而非安装包');
    }

    final bool appending =
        resumeFrom > 0 && res.statusCode == HttpStatus.partialContent;
    final int declared = res.contentLength ?? 0;
    final int assetSize = _asset?.sizeBytes ?? 0;
    final int total = appending
        ? (declared > 0 ? declared + resumeFrom : assetSize)
        : (declared > 0 ? declared : assetSize);

    final IOSink sink = part.openWrite(
      mode: appending ? FileMode.append : FileMode.write,
    );
    try {
      int received = appending ? resumeFrom : 0;
      bool firstChunk = true;
      final StreamIterator<List<int>> it = StreamIterator<List<int>>(res.stream);
      final DateTime attemptStart = DateTime.now();
      DateTime lastSampleAt = DateTime.now();
      DateTime lastEmitAt = DateTime.now();
      DateTime? lastProbeAt;
      int lastSampleBytes = received;
      DateTime? slowSince;
      double ewmaBps = 0;
      int lastEpochAt = appending ? resumeFrom : 0;
      try {
        while (true) {
          if (token != _downloadToken) throw const _DownloadCancelled();
          final bool hasNext = await it.moveNext().timeout(
            _streamIdleTimeout,
            onTimeout: () {
              throw StateError(
                '下载无进展超时（${_streamIdleTimeout.inSeconds}s），切换源',
              );
            },
          );
          if (!hasNext) break;
          final List<int> chunk = it.current;
          if (chunk.isEmpty) continue;
          if (firstChunk) {
            firstChunk = false;
            if (_looksLikeHtml(chunk, ct)) {
              throw StateError('源返回网页内容而非安装包，切换源');
            }
          }
          sink.add(chunk);
          received += chunk.length;

          final DateTime now = DateTime.now();
          // 节流 UI 刷新（最多每 150ms 一次，避免高频重建）。
          if (now.difference(lastEmitAt).inMilliseconds >= 150) {
            lastEmitAt = now;
            _downloadProgress = total > 0
                ? (received / total).clamp(0.0, 1.0)
                : _downloadProgress;
            _downloadedBytes = received;
            _totalBytes = total;
            _emit();
          }

          // 滑动窗口测速（每个采样间隔算一次实时速度并平滑）。
          final int gapMs = now.difference(lastSampleAt).inMilliseconds;
          if (gapMs < _speedSampleInterval.inMilliseconds) continue;
          final double speedBps = (received - lastSampleBytes) * 1000 / gapMs;
          lastSampleBytes = received;
          lastSampleAt = now;
          _downloadSpeedBps = speedBps;
          ewmaBps = ewmaBps <= 0 ? speedBps : ewmaBps * 0.7 + speedBps * 0.3;

          if (speedBps < _minSpeedBps) {
            slowSince ??= now;
          } else {
            slowSince = null;
          }
          final bool tooSlow =
              slowSince != null && now.difference(slowSince) >= _slowTolerance;
          final bool epochDone =
              (received - lastEpochAt) >= _epochBytes;
          final bool canProbe = challengers.isNotEmpty &&
              (tooSlow || epochDone) &&
              now.difference(attemptStart) >= _minSwitchHold &&
              (lastProbeAt == null ||
                  now.difference(lastProbeAt) >= probeTimeout + const Duration(seconds: 2));
          if (!canProbe) continue;
          lastProbeAt = now;
          lastEpochAt = received;
          final String? better = await _pickChallenger(
            challengers: challengers,
            offset: received,
            currentBps: ewmaBps,
            token: token,
          );
          if (token != _downloadToken) throw const _DownloadCancelled();
          if (better != null) throw _SwitchSource(better);
        }
        await sink.flush();
        if (total > 0 && received < total) {
          throw StateError('响应提前结束（$received/$total），切换源续传');
        }
      } finally {
        await it.cancel();
      }
    } finally {
      await sink.close();
    }

    if (token != _downloadToken) throw const _DownloadCancelled();
    if (dest.existsSync()) await dest.delete();
    await part.rename(dest.path);
  }

  static bool _looksLikeHtml(List<int> chunk, String? contentType) {
    if (contentType != null && contentType.toLowerCase().contains('text/html')) {
      return true;
    }
    for (int i = 0; i < chunk.length && i < 64; i++) {
      final int b = chunk[i];
      if (b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D) continue;
      return b == 0x3C; // '<'
    }
    return false;
  }

  /// 取消下载（保留当前版本 `.part` 以便再次下载时续传）。
  void cancelDownload() {
    _downloadToken++;
    _isDownloading = false;
    _downloadProgress = 0;
    _downloadSpeedBps = 0;
    _downloadStatusHint = '';
    _emit();
    AppLog.info(logTag, '用户取消下载');
  }

  // ─────────────── 安装 ───────────────

  /// 安装已下载的安装包，返回 [UpdateInstallStatus] 之一。
  Future<String> install() async {
    final String path = _downloadedPath ?? '';
    if (path.isEmpty) {
      _installMessage = '尚无已下载的安装包';
      _emit();
      return UpdateInstallStatus.failed;
    }
    _installMessage = null;
    _emit();

    if (_isAndroid) {
      final String status = await _bridge.installApk(path);
      if (status == UpdateInstallStatus.needPermission) {
        await _bridge.openInstallPermissionSettings();
        _installMessage = '请在系统设置中允许「安装未知应用」，返回后再点安装';
        _emit();
      }
      return status;
    }

    // 桌面端（Windows / macOS）：系统默认程序打开安装包，失败回退发布页。
    if (await _launchLocalFile(path)) return UpdateInstallStatus.started;
    _installMessage = '无法自动打开安装包，请在浏览器中下载安装';
    _emit();
    await openReleasePage();
    return UpdateInstallStatus.failed;
  }

  /// 用系统默认程序打开本地安装包（桌面端）。
  Future<bool> _launchLocalFile(String path) async {
    try {
      if (Platform.isMacOS) {
        await Process.run('open', <String>[path]);
        return true;
      }
      if (Platform.isWindows) {
        await Process.run('cmd', <String>['/c', 'start', '', path]);
        return true;
      }
    } catch (e) {
      AppLog.warn(logTag, '系统打开安装包失败', error: e);
    }
    return false;
  }

  /// 浏览器打开 Release 页面（降级下载；对齐 iOS `openReleasePageInSafari`）。
  Future<void> openReleasePage() async {
    final String url = _releasePageUrl ?? _downloadUrl ?? '';
    if (url.isEmpty) return;
    try {
      await launchUrl(Uri.parse(url), mode: LaunchMode.externalApplication);
    } catch (e) {
      AppLog.warn(logTag, '拉起浏览器失败', error: e);
    }
  }

  // ─────────────── 悬浮态 ───────────────

  /// 缩小为悬浮气泡。
  void minimize() {
    _isMinimized = true;
    _emit();
  }

  /// 从悬浮气泡恢复弹窗。
  void restore() {
    _isMinimized = false;
    _emit();
  }

  // ─────────────── 内部工具 ───────────────

  /// 安装包扩展名（按平台）。
  static String _extensionFor(UpdatePlatform? platform) => switch (platform) {
        UpdatePlatform.windows => '.exe',
        UpdatePlatform.macos => '.dmg',
        UpdatePlatform.androidArm64 ||
        UpdatePlatform.androidV7a =>
          '.apk',
        null => '.bin',
      };

  /// 计算文件 SHA-256（十六进制小写）。
  Future<String> _sha256File(File file) async {
    final Digest digest = await sha256.bind(file.openRead()).first;
    return digest.toString();
  }

  /// 默认更新包目录：应用支持目录下 `updates/`。
  static Future<Directory> _defaultUpdateDir() async {
    final Directory base = await getApplicationSupportDirectory();
    final Directory dir = Directory(p.join(base.path, updateDirName));
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  /// 通知监听者（dispose 后静默）。
  void _emit() {
    if (_disposed) return;
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _downloadToken++;
    super.dispose();
  }
}
