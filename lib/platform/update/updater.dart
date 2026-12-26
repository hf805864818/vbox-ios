/// 平台层：自更新器（批次 K · K-更1；2026-12 下载链与断点续传优化版）。
///
/// 对齐 iOS `vbox/Services/UpdateManager.swift`（2026-12 同步优化）：
/// 1. `check`：GitHub Releases `?per_page=1`（直连超时/失败自动回退公共加速代理拉 API JSON）
///    → 归一为 [UpdateManifest] → 与本地版本数值比较；5 分钟内存缓存；
/// 2. `download`：可用加速代理池（`gh-proxy.com` / `gh-proxy.org` / `ghproxy.net` 慢备胎 + 直连 GitHub），
///    生产环境默认先做**小分块并发竞速选最快源**，并记忆本会话最快源；
///    429/403 冷却跳过；流式落盘 `.part`（按版本号区分文件防跨版本拼接），支持真 Range 断点续传
///    （206 追加 / 200 覆盖重写）；15s 无数据看门狗超时切源；HTML 假包提前拦截 + SHA-256 校验；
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
  })  : _client = client ?? http.Client(),
        _enableProbe = enableProbe ?? (client == null),
        _streamIdleTimeout = streamIdleTimeout,
        _downloadProxies = List<String>.unmodifiable(
          downloadProxies ?? defaultDownloadProxies,
        ),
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

  /// 慢速源阈值：低于该速率视为「该源过慢」（10 KB/s；切换已支持真续传，损失小）。
  static const double minSpeedBps = 10240;

  /// 慢速持续多久判定该源不可用。
  static const Duration slowTolerance = Duration(seconds: 12);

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
  DateTime _lastUiEmitAt = DateTime.fromMillisecondsSinceEpoch(0);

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
    const String apiPath = '/repos/$repoOwner/$repoName/releases?per_page=1';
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

  /// 下载当前平台安装包（候选代理 + 竞速/记忆选源 + 流式落盘真续传 + 校验）。
  Future<void> download() async {
    final UpdateAsset? asset = _asset;
    final String url = asset?.url ?? '';
    if (url.isEmpty) {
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

    List<String> candidates = _orderedCandidates(url);
    if (_enableProbe && candidates.length > 1) {
      _downloadStatusHint = '正在选择最快下载源…';
      _emit();
      candidates = await _raceCandidates(candidates, token);
    }
    if (token != _downloadToken) return;

    for (int i = 0; i < candidates.length; i++) {
      if (token != _downloadToken) return;
      final String candidate = candidates[i];
      _currentSourceReset(candidate, i > 0);
      _emit();
      try {
        await _downloadTo(Uri.parse(candidate), dest, part, token);
        if (token != _downloadToken) return;
        final String expected = (asset.sha256).toLowerCase();
        if (expected.isNotEmpty) {
          final String actual = await _sha256File(dest);
          if (actual != expected) {
            if (await dest.exists()) await dest.delete();
            if (await part.exists()) await part.delete();
            throw StateError('安装包 SHA-256 校验失败');
          }
        }
        _rememberPreferredProxy(candidate);
        _downloadProgress = 1;
        _downloadedPath = dest.path;
        _isDownloading = false;
        _downloadStatusHint = '';
        _downloadSpeedBps = 0;
        _emit();
        AppLog.info(logTag, '安装包下载完成：${dest.path}');
        return;
      } catch (e) {
        if (token != _downloadToken) return;
        AppLog.warn(logTag, '下载源失败：$candidate', error: e);
      }
    }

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
        if (!name.startsWith('$baseName') || !name.endsWith('.part')) continue;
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

  /// 生成下载候选 URL 列表：可用代理（去冷却、记忆最快源优先）+ 直连兜底。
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
    if (pref != null && active.contains(pref)) {
      active = <String>[pref, ...active.where((String p) => p != pref)];
    }
    return <String>[
      for (final String proxy in active) '$proxy/$rawUrl',
      rawUrl,
    ];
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
    String? prefix = _proxyPrefixOf(uri.toString());
    if (prefix == null && uri.host == 'github.com') prefix = uri.toString();
    if (prefix != null) {
      _cooldownUntil[prefix] = DateTime.now().add(rateLimitCooldown);
      AppLog.warn(logTag, '源触发限流（429/403），冷却 10 分钟：$prefix');
    }
  }

  /// 流式下载单个候选地址到 `.part`，支持 206 续传 / 200 重写，带无数据看门狗与 HTML 拦截。
  Future<void> _downloadTo(
    Uri uri,
    File dest,
    File part,
    int token,
  ) async {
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
      DateTime lastSampleAt = DateTime.now();
      DateTime lastEmitAt = DateTime.now();
      int lastSampleBytes = received;
      DateTime? slowSince;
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

          // 每秒采样一次速度做慢速守卫。
          final int gapMs = now.difference(lastSampleAt).inMilliseconds;
          if (gapMs >= 1000) {
            final double speedBps = (received - lastSampleBytes) * 1000 / gapMs;
            lastSampleBytes = received;
            lastSampleAt = now;
            _downloadSpeedBps = speedBps;
            if (speedBps < minSpeedBps && received > (appending ? resumeFrom : 0)) {
              slowSince ??= now;
              if (now.difference(slowSince) >= slowTolerance) {
                AppLog.warn(logTag, '源持续慢速（${(speedBps / 1024).round()}KB/s），断点切换');
                throw StateError('下载速度过慢，切换源');
              }
            } else {
              slowSince = null;
            }
          }
        }
        await sink.flush();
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
