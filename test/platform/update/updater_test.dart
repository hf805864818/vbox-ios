/// 平台层单测：自更新器（批次 K · K-更1）。
///
/// 用 `MockClient` 模拟 GitHub Releases API 与安装包下载，用 fake 安装桥
/// 验证分平台安装分派；目录提供者注入临时目录，全程无真实网络 / 文件插件 / 原生通道。
library;

import 'dart:async';

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vbox/domain/entities/update/update_manifest.dart';
import 'package:vbox/platform/update/update.dart';

/// 假安装桥：记录调用，返回可控状态。
class _FakeBridge implements UpdateInstallBridge {
  bool canInstallValue = true;
  int canInstallCalls = 0;
  int openSettingsCalls = 0;
  final List<String> installedPaths = <String>[];
  String result = UpdateInstallStatus.started;

  @override
  Future<bool> canInstall() async {
    canInstallCalls++;
    return canInstallValue;
  }

  @override
  Future<void> openInstallPermissionSettings() async {
    openSettingsCalls++;
  }

  @override
  Future<String> installApk(String path) async {
    installedPaths.add(path);
    return result;
  }
}

const String _apkUrl =
    'https://github.com/vbox-Ai/app/releases/download/v3.9999.0/vbox-arm64.apk';

/// 构造 GitHub Releases `?per_page=1` 回包（单条 release，含一个 arm64 APK）。
String _releaseJson({
  required String tag,
  String apkUrl = _apkUrl,
  String digest = '',
}) {
  return jsonEncode(<Object>[
    <String, Object?>{
      'tag_name': tag,
      'body': '## 更新\n1、修复崩溃\n- 新增倍速',
      'html_url': 'https://github.com/vbox-Ai/app/releases/tag/$tag',
      'published_at': '2026-10-05T10:00:00Z',
      'assets': <Object>[
        <String, Object?>{
          'name': 'vbox-arm64.apk',
          'browser_download_url': apkUrl,
          'size': 12,
          if (digest.isNotEmpty) 'digest': 'sha256:$digest',
        },
      ],
    },
  ]);
}

http.Response _json(String body) => http.Response(
      body,
      200,
      headers: <String, String>{'content-type': 'application/json; charset=utf-8'},
    );

void main() {
  late Directory tempDir;
  late List<String> hosts;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('vbox_upd_');
    hosts = <String>[];
    Updater.sessionPreferredProxy = null;
  });

  tearDown(() {
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  Updater build({
    required http.Client client,
    _FakeBridge? bridge,
    UpdatePlatform platform = UpdatePlatform.androidArm64,
    bool android = true,
    String local = '3.1621.0',
    UpdateDirectoryProvider? directoryProvider,
    bool? enableProbe,
    Duration? streamIdleTimeout,
    double? minSpeedBps,
    Duration? slowTolerance,
    Duration? minSwitchHold,
    Duration? speedSampleInterval,
    double? challengerAdvantage,
    int? epochBytes,
  }) {
    return Updater(
      client: client,
      bridge: bridge ?? _FakeBridge(),
      platformOverride: platform,
      androidOverride: android,
      localVersion: local,
      directoryProvider: directoryProvider ?? () async => tempDir,
      enableProbe: enableProbe ?? false,
      streamIdleTimeout: streamIdleTimeout ?? const Duration(seconds: 2),
      minSpeedBps: minSpeedBps,
      slowTolerance: slowTolerance,
      minSwitchHold: minSwitchHold,
      speedSampleInterval: speedSampleInterval,
      challengerAdvantage: challengerAdvantage,
      epochBytes: epochBytes,
    );
  }

  group('check：检查更新', () {
    test('发现新版本：解析版本 / 下载地址 / 说明', () async {
      final http.Client client = MockClient((http.Request req) async {
        hosts.add(req.url.host);
        return _json(_releaseJson(tag: 'v3.9999.0'));
      });
      final Updater u = build(client: client);

      await u.check(force: true);

      expect(hosts, contains('api.github.com'));
      expect(u.isChecking, isFalse);
      expect(u.hasUpdate, isTrue);
      expect(u.latestVersion, '3.9999.0');
      expect(u.downloadUrl, contains('vbox-arm64.apk'));
      expect(u.releaseNotes, contains('修复崩溃'));
      expect(u.updateError, isNull);
    });

    test('已是最新版本：hasUpdate 为 false', () async {
      final http.Client client = MockClient(
        (http.Request _) async => _json(_releaseJson(tag: 'v3.1000.0')),
      );
      final Updater u = build(client: client);
      await u.check(force: true);
      expect(u.hasUpdate, isFalse);
      expect(u.latestVersion, '3.1000.0');
    });

    test('5 分钟内非强制检查短路（不再发请求）', () async {
      final http.Client client = MockClient((http.Request req) async {
        hosts.add(req.url.host);
        return _json(_releaseJson(tag: 'v3.9999.0'));
      });
      final Updater u = build(client: client);
      await u.check(force: true);
      final int first = hosts.length;
      await u.check();
      expect(hosts.length, first);
    });

    test('HTTP 非 200 → updateError 有值', () async {
      final http.Client client = MockClient(
        (http.Request _) async => http.Response('nope', 500),
      );
      final Updater u = build(client: client);
      await u.check(force: true);
      expect(u.updateError, isNotNull);
      expect(u.hasUpdate, isFalse);
    });

    test('有新版本但当前平台无资产 → 有更新且提示无安装包', () async {
      final http.Client client = MockClient(
        (http.Request _) async => _json(_releaseJson(tag: 'v3.9999.0')),
      );
      final Updater u = build(client: client, platform: UpdatePlatform.windows);
      await u.check(force: true);
      expect(u.hasUpdate, isTrue);
      expect(u.downloadUrl, isNull);
      expect(u.updateError, contains('暂无可用安装包'));
    });
  });

  group('download：代理链下载 + 校验', () {
    test('走主代理下载成功并落盘（进度归 1）', () async {
      final List<int> bytes = utf8.encode('apk-bytes-1234');
      final http.Client client = MockClient((http.Request req) async {
        hosts.add(req.url.host);
        if (req.url.host == 'api.github.com') {
          return _json(_releaseJson(
            tag: 'v3.9999.0',
            digest: sha256.convert(bytes).toString(),
          ));
        }
        return http.Response.bytes(bytes, 200);
      });
      final Updater u = build(client: client);
      await u.check(force: true);
      hosts.clear();

      await u.download();

      expect(hosts.first, 'gh-proxy.com'); // 默认下载候选首位
      expect(u.isDownloading, isFalse);
      expect(u.hasDownloaded, isTrue);
      expect(u.downloadProgress, 1);
      expect(File(u.downloadedPath!).readAsBytesSync(), bytes);
      expect(u.downloadError, isNull);
    });

    test('主代理失败 → 回退备用代理', () async {
      final List<int> bytes = utf8.encode('fallback-ok');
      final http.Client client = MockClient((http.Request req) async {
        if (req.url.host == 'api.github.com') {
          return _json(_releaseJson(tag: 'v3.9999.0'));
        }
        hosts.add(req.url.host);
        if (req.url.host == 'gh-proxy.com') {
          return http.Response('busy', 503);
        }
        return http.Response.bytes(bytes, 200);
      });
      final Updater u = build(client: client);
      await u.check(force: true);

      await u.download();

      expect(hosts, <String>['gh-proxy.com', 'gh-proxy.org']);
      expect(u.hasDownloaded, isTrue);
    });

    test('SHA-256 校验失败 → 不落盘并报错', () async {
      final List<int> bytes = utf8.encode('tampered-bytes');
      final http.Client client = MockClient((http.Request req) async {
        if (req.url.host == 'api.github.com') {
          return _json(_releaseJson(
            tag: 'v3.9999.0',
            digest: sha256.convert(utf8.encode('expected')).toString(),
          ));
        }
        return http.Response.bytes(bytes, 200);
      });
      final Updater u = build(client: client);
      await u.check(force: true);

      await u.download();

      expect(u.hasDownloaded, isFalse);
      expect(u.downloadError, isNotNull);
    });

    test('无下载地址 → 直接报错', () async {
      // Windows 平台但 release 只含 APK → 无可用资产 → 无下载地址。
      final Updater u = build(
        client: MockClient((http.Request _) async => _json(_releaseJson(tag: 'v3.9999.0'))),
        platform: UpdatePlatform.windows,
        android: false,
      );
      await u.check(force: true);
      await u.download();
      expect(u.downloadError, '下载链接无效');
    });

    test('取消下载：状态复位', () async {
      final http.Client client = MockClient(
        (http.Request _) async => _json(_releaseJson(tag: 'v3.9999.0')),
      );
      final Updater u = build(client: client);
      await u.check(force: true);
      u.cancelDownload();
      expect(u.isDownloading, isFalse);
      expect(u.downloadProgress, 0);
    });

    test('断点续传：.part 残留 → Range 请求 → 206 追加完成', () async {
      final List<int> head = utf8.encode('first-half-');
      final List<int> tail = utf8.encode('second-half');
      final List<int> all = <int>[...head, ...tail];
      final List<String?> rangeHeaders = <String?>[];
      final Directory dir = await Directory.systemTemp.createTemp('vbox_update_resume');
      addTearDown(() => dir.delete(recursive: true));
      final File part =
          File(Updater.partFilePath('${dir.path}/vbox_update.apk', '3.9999.0'))
            ..createSync(recursive: true);
      part.writeAsBytesSync(head);

      final http.Client client = MockClient((http.Request req) async {
        if (req.url.host == 'api.github.com') {
          return _json(_releaseJson(
            tag: 'v3.9999.0',
            digest: sha256.convert(all).toString(),
          ));
        }
        rangeHeaders.add(req.headers['range']);
        return http.Response.bytes(tail, 206, headers: <String, String>{
          'content-length': '${tail.length}',
        });
      });
      final Updater u = build(
        client: client,
        directoryProvider: () async => dir,
      );
      await u.check(force: true);
      await u.download();

      expect(rangeHeaders, <String?>['bytes=${head.length}-']);
      expect(File(u.downloadedPath!).readAsBytesSync(), all);
      expect(File('${u.downloadedPath}.part').existsSync(), isFalse);
    });

    test('断点续传：服务端不支持 Range（200 全量）→ 重头写', () async {
      final List<int> all = utf8.encode('full-body-redownload');
      final Directory dir =
          await Directory.systemTemp.createTemp('vbox_update_full');
      addTearDown(() => dir.delete(recursive: true));
      final File part =
          File(Updater.partFilePath('${dir.path}/vbox_update.apk', '3.9999.0'))
            ..createSync(recursive: true);
      part.writeAsBytesSync(utf8.encode('stale-stale'));

      final http.Client client = MockClient((http.Request req) async {
        if (req.url.host == 'api.github.com') {
          return _json(_releaseJson(
            tag: 'v3.9999.0',
            digest: sha256.convert(all).toString(),
          ));
        }
        return http.Response.bytes(all, 200);
      });
      final Updater u = build(
        client: client,
        directoryProvider: () async => dir,
      );
      await u.check(force: true);
      await u.download();

      expect(File(u.downloadedPath!).readAsBytesSync(), all,
          reason: '200 全量响应必须覆盖旧 .part，而不是追加');
    });
  });

    test('候选池不含已下线的 ghfast.top 或假包 ghproxy.link', () async {
      final http.Client client = MockClient((http.Request req) async {
        if (req.url.host == 'api.github.com') {
          return _json(_releaseJson(tag: 'v3.9999.0'));
        }
        hosts.add(req.url.host);
        return http.Response('busy', 503);
      });
      final Updater u = build(client: client);
      await u.check(force: true);
      await u.download();
      expect(u.downloadError, isNotNull);
      expect(hosts, <String>['gh-proxy.com', 'gh-proxy.org', 'ghproxy.net', 'github.com']);
      expect(hosts, isNot(contains('ghfast.top')));
      expect(hosts, isNot(contains('ghproxy.link')));
    });

    test('HTTP 429 限流 → 跳过该源继续下一源下载成功', () async {
      final List<int> bytes = utf8.encode('rate-limit-fallback-ok');
      final http.Client client = MockClient((http.Request req) async {
        if (req.url.host == 'api.github.com') {
          return _json(_releaseJson(
            tag: 'v3.9999.0',
            digest: sha256.convert(bytes).toString(),
          ));
        }
        hosts.add(req.url.host);
        if (req.url.host == 'gh-proxy.com') {
          return http.Response('Too Many Requests', 429);
        }
        return http.Response.bytes(bytes, 200);
      });
      final Updater u = build(client: client);
      await u.check(force: true);
      await u.download();
      expect(hosts, <String>['gh-proxy.com', 'gh-proxy.org']);
      expect(u.hasDownloaded, isTrue);
      expect(File(u.downloadedPath!).readAsBytesSync(), bytes);
    });

    test('Content-Type 为 HTML 的源 → 直接判假包切下一源（不闪假完成）', () async {
      final List<int> bytes = utf8.encode('real-binary-bytes');
      final http.Client client = MockClient((http.Request req) async {
        if (req.url.host == 'api.github.com') {
          return _json(_releaseJson(
            tag: 'v3.9999.0',
            digest: sha256.convert(bytes).toString(),
          ));
        }
        hosts.add(req.url.host);
        if (req.url.host == 'gh-proxy.com') {
          return http.Response('<!DOCTYPE html><html>proxy</html>', 200, headers: <String, String>{
            'content-type': 'text/html; charset=utf-8',
          });
        }
        return http.Response.bytes(bytes, 200);
      });
      final Updater u = build(client: client);
      await u.check(force: true);
      await u.download();
      expect(hosts, <String>['gh-proxy.com', 'gh-proxy.org']);
      expect(u.hasDownloaded, isTrue);
      expect(File(u.downloadedPath!).readAsBytesSync(), bytes);
    });

    test('跨版本残留旧版本 .part 不被误拼（清理并按新版本从头下）', () async {
      final List<int> fresh = utf8.encode('brand-new-version-binary');
      final Directory dir = await Directory.systemTemp.createTemp('vbox_stale_part');
      addTearDown(() => dir.delete(recursive: true));
      // 模拟 3.9998.0 遗留的半截文件（旧代码固定命名与带旧版本命名都测）。
      File('${dir.path}/vbox_update.apk.part').writeAsBytesSync(utf8.encode('old-version-half'));
      File(Updater.partFilePath('${dir.path}/vbox_update.apk', '3.9998.0'))
          .writeAsBytesSync(utf8.encode('old-version-half-2'));

      final List<String?> ranges = <String?>[];
      final http.Client client = MockClient((http.Request req) async {
        if (req.url.host == 'api.github.com') {
          return _json(_releaseJson(
            tag: 'v3.9999.0',
            digest: sha256.convert(fresh).toString(),
          ));
        }
        ranges.add(req.headers['range']);
        return http.Response.bytes(fresh, 200);
      });
      final Updater u = build(client: client, directoryProvider: () async => dir);
      await u.check(force: true);
      await u.download();
      expect(u.hasDownloaded, isTrue);
      expect(ranges, <String?>[null], reason: '跨版本旧 .part 已清理，不带旧 Range');
      expect(File(u.downloadedPath!).readAsBytesSync(), fresh);
    });

    test('响应体挂起无数据 → 无数据看门狗超时切下一源成功', () async {
      final List<int> bytes = utf8.encode('after-hang-success');
      final List<String> hosts2 = <String>[];
      final http.Client client = _StreamFakeClient((http.BaseRequest req) {
        hosts2.add(req.url.host);
        if (req.url.host == 'api.github.com') {
          final List<int> j = utf8.encode(_releaseJson(
            tag: 'v3.9999.0',
            digest: sha256.convert(bytes).toString(),
          ));
          return http.StreamedResponse(Stream<List<int>>.value(j), 200,
              contentLength: j.length,
              headers: <String, String>{'content-type': 'application/json'});
        }
        if (req.url.host == 'gh-proxy.com') {
          // 返回一个发出首块后永不结束的流（模拟代理回响应头后挂死）。
          final StreamController<List<int>> ctrl = StreamController<List<int>>();
          ctrl.add(utf8.encode('partial'));
          addTearDown(() => ctrl.close());
          return http.StreamedResponse(ctrl.stream, 200);
        }
        return http.StreamedResponse(Stream<List<int>>.value(bytes), 200,
            contentLength: bytes.length);
      });
      final Updater u = build(
        client: client,
        streamIdleTimeout: const Duration(milliseconds: 300),
      );
      await u.check(force: true);
      await u.download();
      expect(hosts2, containsAllInOrder(<String>['gh-proxy.com', 'gh-proxy.org']));
      expect(u.hasDownloaded, isTrue, reason: '挂死源超时后切到 gh-proxy.org 成功');
      expect(File(u.downloadedPath!).readAsBytesSync(), bytes);
    });

    test('enableProbe 竞速选源开启时仍可正常下载完成', () async {
      final List<int> bytes = utf8.encode('probe-enabled-download');
      final http.Client client = MockClient((http.Request req) async {
        if (req.url.host == 'api.github.com') {
          return _json(_releaseJson(tag: 'v3.9999.0'));
        }
        return http.Response.bytes(bytes, 200);
      });
      final Updater u = build(client: client, enableProbe: true);
      await u.check(force: true);
      await u.download();
      expect(u.hasDownloaded, isTrue);
      expect(u.downloadSourceLabel.isNotEmpty, isTrue);
    });

  group('方案 A：下载中探测挑战者 + 滞回切换 + 源口碑持久化', () {
    test('源口碑：上次更快的 gh-proxy.org 冷启动排最前', () async {
      final List<int> bytes = utf8.encode('stats-order-bytes');
      final Directory dir = await Directory.systemTemp.createTemp('vbox_stats');
      addTearDown(() => dir.delete(recursive: true));
      File('${dir.path}/${Updater.sourceStatsFileName}').writeAsStringSync(
        jsonEncode(<String, Object?>{
          'https://gh-proxy.org': <String, Object?>{
            'bps': 800000.0,
            'updated_at': 1,
            'cooldown_until': 0,
            'fails': 0,
          },
        }),
      );
      final List<String> order = <String>[];
      final http.Client client = MockClient((http.Request req) async {
        if (req.url.host == 'api.github.com') {
          return _json(_releaseJson(
            tag: 'v3.9999.0',
            digest: sha256.convert(bytes).toString(),
          ));
        }
        order.add(req.url.host);
        return http.Response.bytes(bytes, 200);
      });
      final Updater u = build(client: client, directoryProvider: () async => dir);
      await u.check(force: true);
      await u.download();
      expect(order.first, 'gh-proxy.org', reason: '源口碑 bps 高的代理排在默认顺序之前');
      expect(u.hasDownloaded, isTrue);
      expect(File(u.downloadedPath!).readAsBytesSync(), bytes);
    });

    test('下载中挑战者更快 → 断点切换（.part 续传）并完成', () async {
      final List<int> all = List<int>.generate(4000, (int i) => i % 251);
      final String digest = sha256.convert(all).toString();
      final List<String> mainHosts = <String>[];
      final List<String> resumeRanges = <String>[];
      final int probeWindow = Updater.probeWindowBytes;

      Stream<List<int>> slowCom() async* {
        int sent = 0;
        while (sent < all.length) {
          final int n = sent == 0 ? 200 : 100;
          final int take = (sent + n > all.length) ? all.length - sent : n;
          yield all.sublist(sent, sent + take);
          sent += take;
          await Future<void>.delayed(const Duration(milliseconds: 40));
        }
      }

      final http.Client client = _PlanAClient((http.BaseRequest req) {
        final String host = req.url.host;
        if (host == 'api.github.com') {
          final List<int> j = utf8.encode(_releaseJson(tag: 'v3.9999.0', digest: digest));
          return Future<http.StreamedResponse>.value(http.StreamedResponse(
            Stream<List<int>>.value(j), 200,
            contentLength: j.length,
            headers: <String, String>{'content-type': 'application/json'},
          ));
        }
        final String range = req.headers['range'] ?? '';
        final RegExpMatch? m = RegExp(r'bytes=(\d+)-(\d*)').firstMatch(range);
        final int start = m == null ? 0 : int.parse(m.group(1)!);
        final int? end = (m == null || m.group(2)!.isEmpty) ? null : int.parse(m.group(2)!);
        final bool isProbe = end != null;
        if (isProbe) {
          if (host == 'gh-proxy.org') {
            // 探测响应：206 + 快速吐满 256KB（远快于当前的慢源）
            final List<int> probeBytes = List<int>.filled(probeWindow, 7);
            return Future<http.StreamedResponse>.value(http.StreamedResponse(
              Stream<List<int>>.value(probeBytes), 206,
              contentLength: probeBytes.length,
              headers: <String, String>{
                'content-type': 'application/octet-stream',
                'content-range': 'bytes ${start}-${start + probeWindow - 1}/${all.length}',
              },
            ));
          }
          return Future<http.StreamedResponse>.value(
            http.StreamedResponse(Stream<List<int>>.value(<int>[1, 2, 3]), 200),
          );
        }
        mainHosts.add(host);
        if (host == 'gh-proxy.com') {
          return Future<http.StreamedResponse>.value(http.StreamedResponse(
            slowCom(), 200,
            contentLength: all.length,
          ));
        }
        if (host == 'gh-proxy.org') {
          resumeRanges.add(range);
          final List<int> tail = all.sublist(start);
          return Future<http.StreamedResponse>.value(http.StreamedResponse(
            Stream<List<int>>.value(tail), 206,
            contentLength: tail.length,
            headers: <String, String>{
              'content-type': 'application/octet-stream',
              'content-range': 'bytes $start-${all.length - 1}/${all.length}',
            },
          ));
        }
        return Future<http.StreamedResponse>.value(
          http.StreamedResponse(Stream<List<int>>.value(<int>[9, 9, 9]), 200),
        );
      });

      final Updater u = build(
        client: client,
        minSpeedBps: 50000,
        slowTolerance: const Duration(milliseconds: 250),
        minSwitchHold: const Duration(milliseconds: 250),
        speedSampleInterval: const Duration(milliseconds: 50),
      );
      await u.check(force: true);
      await u.download();

      expect(mainHosts, <String>['gh-proxy.com', 'gh-proxy.org'],
          reason: 'gh-proxy.com 慢速被挑战者 gh-proxy.org 取代');
      expect(resumeRanges.single, startsWith('bytes='));
      final String startStr = resumeRanges.single.split('-').first.replaceAll('bytes=', '');
      expect(int.parse(startStr), greaterThan(0), reason: '切换走 .part 断点续传，非从 0 重下');
      expect(resumeRanges.single.contains('-'), isTrue);
      expect(File(u.downloadedPath!).readAsBytesSync(), all);
      expect(u.downloadError, isNull);
    });

    test('挑战者忽略 Range（回 200）→ 滞回不切换，原源下完', () async {
      final List<int> all = List<int>.generate(3000, (int i) => (i * 7) % 253);
      final String digest = sha256.convert(all).toString();
      final List<String> mainHosts = <String>[];

      Stream<List<int>> mediumCom() async* {
        int sent = 0;
        while (sent < all.length) {
          final int n = sent == 0 ? 200 : 100;
          final int take = (sent + n > all.length) ? all.length - sent : n;
          yield all.sublist(sent, sent + take);
          sent += take;
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
      }

      final http.Client client = _PlanAClient((http.BaseRequest req) {
        final String host = req.url.host;
        if (host == 'api.github.com') {
          final List<int> j = utf8.encode(_releaseJson(tag: 'v3.9999.0', digest: digest));
          return Future<http.StreamedResponse>.value(http.StreamedResponse(
            Stream<List<int>>.value(j), 200,
            contentLength: j.length,
            headers: <String, String>{'content-type': 'application/json'},
          ));
        }
        final String range = req.headers['range'] ?? '';
        final RegExpMatch? rm = RegExp(r'bytes=(\d+)-(\d+)').firstMatch(range);
        final bool isProbe = rm != null &&
            (int.parse(rm.group(2)!) - int.parse(rm.group(1)!)) ==
                Updater.probeWindowBytes - 1;
        if (isProbe) {
          // 挑战者对 Range 回 200（忽略 Range）→ 必须判不可用，不得触发切换
          return Future<http.StreamedResponse>.value(
            http.StreamedResponse(Stream<List<int>>.value(<int>[1, 2, 3, 4]), 200),
          );
        }
        mainHosts.add(host);
        return Future<http.StreamedResponse>.value(http.StreamedResponse(
          mediumCom(), 200,
          contentLength: all.length,
        ));
      });

      final Updater u = build(
        client: client,
        minSpeedBps: 50000,
        slowTolerance: const Duration(milliseconds: 200),
        minSwitchHold: const Duration(milliseconds: 200),
        speedSampleInterval: const Duration(milliseconds: 50),
      );
      await u.check(force: true);
      await u.download();

      expect(mainHosts, <String>['gh-proxy.com'], reason: '挑战者回 200 不算有效候选，不切换');
      expect(u.hasDownloaded, isTrue);
      expect(File(u.downloadedPath!).readAsBytesSync(), all);
    });
  });

  group('install：分平台安装分派', () {
    Future<Updater> downloaded(_FakeBridge bridge) async {
      final List<int> bytes = utf8.encode('apk-for-install');
      final http.Client client = MockClient((http.Request req) async {
        if (req.url.host == 'api.github.com') {
          return _json(_releaseJson(tag: 'v3.9999.0'));
        }
        return http.Response.bytes(bytes, 200);
      });
      final Updater u = build(client: client, bridge: bridge);
      await u.check(force: true);
      await u.download();
      return u;
    }

    test('Android：拉起安装器返回 started', () async {
      final _FakeBridge bridge = _FakeBridge();
      final Updater u = await downloaded(bridge);

      final String status = await u.install();

      expect(status, UpdateInstallStatus.started);
      expect(bridge.installedPaths.single, u.downloadedPath);
    });

    test('Android：未授权 → 引导授权页并提示', () async {
      final _FakeBridge bridge = _FakeBridge()
        ..result = UpdateInstallStatus.needPermission;
      final Updater u = await downloaded(bridge);

      final String status = await u.install();

      expect(status, UpdateInstallStatus.needPermission);
      expect(bridge.openSettingsCalls, 1);
      expect(u.installMessage, isNotNull);
    });

    test('无已下载安装包 → failed', () async {
      final Updater u = build(
        client: MockClient((http.Request _) async => _json(_releaseJson(tag: 'v3.1000.0'))),
      );
      expect(await u.install(), UpdateInstallStatus.failed);
    });
  });

  group('悬浮态', () {
    test('minimize / restore 切换', () {
      final Updater u = build(
        client: MockClient((http.Request _) async => _json(_releaseJson(tag: 'v3.9999.0'))),
      );
      expect(u.isMinimized, isFalse);
      u.minimize();
      expect(u.isMinimized, isTrue);
      u.restore();
      expect(u.isMinimized, isFalse);
    });
  });
}

/// 支持自定义 `StreamedResponse` 的假 http.Client（用于测试挂起流超时）。
class _StreamFakeClient extends http.BaseClient {
  _StreamFakeClient(this._handler);

  final http.StreamedResponse Function(http.BaseRequest) _handler;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async =>
      _handler(request);
}

/// 方案 A 单测用：支持按 host/Range 分流返回 StreamedResponse 的假 Client。
class _PlanAClient extends http.BaseClient {
  _PlanAClient(this._handler);

  final Future<http.StreamedResponse> Function(http.BaseRequest) _handler;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) => _handler(request);
}
