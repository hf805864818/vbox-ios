import Foundation
import SwiftUI
import UIKit
import CryptoKit

/// 自动更新管理器 — 检查GitHub Releases版本更新，支持APP内下载安装
///
/// 2026-12 下载链优化（方案 A 自适应选源）：
/// 1. 下载中 1s 滑动窗口测速；速度跌破底线(30KB/s)持续 4s，或每下满 6MB「段边界」时，
///    后台并发探测其它候选源（256KB Range，只认 206 且非 HTML 安装包）；
/// 2. 挑战者须比当前源快 ≥1.3 倍（或当前源低于底线时更快）才切；距上次切换 ≥6s 才允许再切；
///    切换走 `.part` + `Range: bytes=<offset>-` 断点续传，进度不回退；挑战者回 200/失败则该轮不动；
/// 3. 源口碑（EWMA 吞吐 / 冷却 / 失败次数）落盘 `source_stats.json`（临时目录），冷启动按口碑排序，
///    不再每次从 gh-proxy.com 开头；429/403 冷却 10 分钟；
/// 4. 新增 8s 零字节看门狗（治代理回响应头后挂死）；响应提前结束判失败并切源续传；
/// 5. 原有 2026-12 优化说明（仍生效）：
/// 5.1 改用 `.part` 临时文件（文件名带版本号）：切源/失败后已落盘字节保留，下个源带
///    Range `bytes=<.part大小>-` 续传——服务端回 206 才追加；回 200 清空重写（防拼包损坏）。
/// 5.2 严格校验响应：非 200/206、Content-Type 为 text/html 直接判失败切下一源
///    （不再把 429 文本/HTML 网页当 IPA 显示“下载完成”）。
/// 5.3 去掉 120s 总时长硬顶（改 3600s）；旧 10KB/s 12s 的慢速切源阈值已被方案 A 取代（见上）。
/// 5.4 下完用 CryptoKit SHA256 对比 GitHub `digest`，坏包删掉换源重下。
/// 5.5 进度弹窗可展示实时速度、已下载/总 MB 与当前下载源名。
@MainActor
class UpdateManager: ObservableObject {

    static let shared = UpdateManager()

    // MARK: - 检查更新状态
    @Published var isChecking = false
    @Published var hasUpdate = false
    @Published var latestVersion = ""
    @Published var latestBuild = ""
    @Published var downloadURL: String?
    @Published var releasePageURL: String?
    @Published var releaseNotes = ""
    @Published var updateError: String?

    // MARK: - 下载安装状态
    /// 下载进度 0.0 ~ 1.0
    @Published var downloadProgress: Double = 0
    /// 是否正在下载
    @Published var isDownloading = false
    /// 下载完成后的本地 IPA 文件路径
    @Published var downloadedIPAPath: URL?
    /// 下载错误信息
    @Published var downloadError: String?
    /// 是否安装了 TrollStore
    @Published var hasTrollStore = false
    /// 下载弹窗是否已缩小为悬浮图标
    @Published var isMinimized = false
    /// 实时速度文案（如 `1.2 MB/s` / `120 KB/s`）
    @Published var downloadSpeedText: String = ""
    /// 已下载/总大小文案（如 `12.3 / 89.5 MB`）
    @Published var downloadSizeText: String = ""
    /// 当前下载源标签
    @Published var downloadSourceLabel: String = ""
    /// 阶段提示（「已切换加速源（断点续传）…」）
    @Published var downloadStatusHint: String = ""

    // B 仓库配置 — APP 从这里检查更新和下载 IPA
    private let repoOwner = "vbox-Ai"
    private let repoName = "app"

    /// 可用加速源（2026-12 实测：gh-proxy.com / gh-proxy.org 可用；ghproxy.net 慢速放最后备胎）。
    static let proxyHosts: [(name: String, host: String)] = [
        ("gh-proxy.com", "https://gh-proxy.com"),
        ("gh-proxy.org", "https://gh-proxy.org"),
        ("ghproxy.net", "https://ghproxy.net"),
    ]

    /// 会话内记忆的曾经成功加速源 host（不落盘，避免契约键变动）。
    private static var sessionPreferredHost: String?

    /// 当前正在使用的对接状态码（delegate 回报，用于 429/403 判断）。
    private var lastStatusCode: Int = 0

    /// 期望的安装包 SHA-256（GitHub `digest` 原串，`sha256:<hex>`）。
    private var expectedSha256: String = ""

    /// 分享/下载地址：优先上次最快加速源拼接
    var shareURL: URL {
        let fallback = "https://github.com/\(repoOwner)/\(repoName)/releases/latest/download/vbox.ipa"
        let rawURL = downloadURL ?? fallback
        if let pref = Self.sessionPreferredHost,
           let proxyURL = URL(string: "\(pref)/\(rawURL)") {
            return proxyURL
        }
        for (_, host) in Self.proxyHosts {
            if let proxyURL = URL(string: "\(host)/\(rawURL)") {
                return proxyURL
            }
        }
        return URL(string: rawURL) ?? URL(string: fallback)!
    }

    /// 下载任务
    private var downloadTask: Task<Void, Never>?
    /// 上次检查更新的时间戳（5分钟内不重复检查）
    private var lastCheckTime: Date?
    private let checkInterval: TimeInterval = 300 // 5分钟

    private var currentVersion: String {
        let raw = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.3"
        return raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var currentBuild: String {
        let raw = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0"
        return raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 把 tag/版本字符串清理成纯数字+点，例如 "v3.700-beta" -> "3.700"
    private func cleanVersion(_ version: String) -> String {
        let trimmed = version.trimmingCharacters(in: .whitespacesAndNewlines)
        var cleaned = trimmed.hasPrefix("v") ? String(trimmed.dropFirst()) : trimmed
        cleaned = cleaned.components(separatedBy: "-").first ?? cleaned
        cleaned = cleaned.filter { $0.isNumber || $0 == "." }
        return cleaned
    }

    private init() {
        // 启动时检测 TrollStore
        checkTrollStoreAvailability()
    }

    // MARK: - TrollStore 检测

    func checkTrollStoreAvailability() {
        let trollStoreSchemes = [
            "tsinstall://",        // TrollStore 安装 scheme
        ]

        for scheme in trollStoreSchemes {
            if let url = URL(string: scheme), UIApplication.shared.canOpenURL(url) {
                hasTrollStore = true
                print("[UpdateManager] 检测到 TrollStore")
                return
            }
        }
        hasTrollStore = false
        print("[UpdateManager] 未检测到 TrollStore")
    }

    // MARK: - 检查更新（带缓存，避免频繁请求）

    /// 检查更新（带5分钟缓存）；直连 API 失败/超时回退加速代理拉 API JSON。
    func checkForUpdate(force: Bool = false) async {
        // 非强制检查时，5分钟内不重复请求
        if !force, let last = lastCheckTime, Date().timeIntervalSince(last) < checkInterval {
            print("[UpdateManager] 距上次检查不足5分钟，跳过")
            return
        }
        lastCheckTime = Date()

        isChecking = true
        updateError = nil

        let apiPath = "/repos/\(repoOwner)/\(repoName)/releases?per_page=1"
        let apiURLStrings: [String] = [
            "https://api.github.com\(apiPath)",
            "https://gh-proxy.com/https://api.github.com\(apiPath)",
            "https://gh-proxy.org/https://api.github.com\(apiPath)",
        ]

        for apiURLString in apiURLStrings {
            guard let url = URL(string: apiURLString) else { continue }
            do {
                var request = URLRequest(url: url)
                request.timeoutInterval = 8
                request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")

                let (data, _) = try await URLSession.shared.data(for: request)

                if let releases = try JSONSerialization.jsonObject(with: data) as? [[String: Any]],
                   let json = releases.first {
                    applyRelease(json)
                    isChecking = false
                    return
                }
            } catch {
                print("[UpdateManager] 版本检查通道失败: \(apiURLString) \(error.localizedDescription)")
            }
        }

        updateError = "检查更新失败: 请检查网络后重试"
        print("[UpdateManager] \(updateError!)")
        isChecking = false
    }

    private func applyRelease(_ json: [String: Any]) {
        let tagName = json["tag_name"] as? String ?? ""
        let body = json["body"] as? String ?? ""
        let htmlURL = json["html_url"] as? String
        let assets = json["assets"] as? [[String: Any]] ?? []

        var ipaURL: String?
        var ipaDigest = ""
        for asset in assets {
            if (asset["name"] as? String)?.hasSuffix(".ipa") == true {
                ipaURL = asset["browser_download_url"] as? String
                ipaDigest = asset["digest"] as? String ?? ""
                break
            }
        }

        let remoteVersion = cleanVersion(tagName)
        let localVersion = cleanVersion(currentVersion)

        latestVersion = remoteVersion
        releaseNotes = body
        downloadURL = ipaURL
        releasePageURL = htmlURL
        expectedSha256 = ipaDigest.lowercased()

        if localVersion.compare(remoteVersion, options: .numeric) == .orderedAscending {
            hasUpdate = true
            print("[UpdateManager] 发现新版本: v\(remoteVersion)，当前: v\(localVersion)")
        } else {
            hasUpdate = false
            print("[UpdateManager] 已是最新版: v\(localVersion)，远程: v\(remoteVersion)")
        }
    }

    // MARK: - 下载 IPA

    /// 在 APP 内下载 IPA 安装包
    func downloadIPA() async {
        guard let urlString = downloadURL, let url = URL(string: urlString) else {
            downloadError = "下载链接无效"
            return
        }

        // 取消已有下载
        downloadTask?.cancel()

        downloadTask = Task {
            await performDownload(from: url)
        }
        await downloadTask?.value
    }

    // MARK: - 候选源顺序（可用代理 + 直连兜底，记忆上次成功源）

    private func buildCandidateURLs(githubURLString: String) -> [(label: String, url: URL)] {
        var urls: [(label: String, url: URL)] = []

        let now = Date()
        // 先剔除冷却中的代理；全部在冷却时退回完整池
        var hosts = Self.proxyHosts.filter { h in
            let u = cooldownUntil[h.host]
            return u == nil || u! <= now
        }
        if hosts.isEmpty { hosts = Self.proxyHosts }

        // 按源口碑 EWMA 吞吐降序（同分保持默认池顺序；会话记忆源加权 15%；未测过的源 bps=0 排后面）
        let pref = Self.sessionPreferredHost
        let baseIndex: [String: Int] = Dictionary(uniqueKeysWithValues: hosts.enumerated().map { ($1.host, $0) })
        func scoreOf(_ host: String) -> Double {
            let bps = sourceStats[host]?.bps ?? 0
            return host == pref ? bps * 1.15 : bps
        }
        hosts.sort { a, b in
            let sa = scoreOf(a.host), sb = scoreOf(b.host)
            if sa != sb { return sa > sb }
            return (baseIndex[a.host] ?? 0) < (baseIndex[b.host] ?? 0)
        }

        for (name, host) in hosts {
            let label = name == "ghproxy.net" ? "备用加速源 \(name)" : "加速源 \(name)"
            if let proxyURL = URL(string: "\(host)/\(githubURLString)") {
                urls.append((label: label, url: proxyURL))
            }
        }
        if let directURL = URL(string: githubURLString) {
            urls.append((label: "GitHub 直连", url: directURL))
        }
        return urls
    }

    // MARK: - 流式下载（URLSession.shared.bytes(for:) 逐字节落盘 .part → 真断点续传）

    // MARK: - 方案 A：自适应选源（下载中挑战者探测 + 滞回切换 + 跨启动源口碑）

    /// 阈值常量。
    static let minSpeedFloor: Double = 30_720         // 30 KB/s 绝对底线
    static let slowTolerance: TimeInterval = 4        // 慢速持续 4s 触发探测
    static let minSwitchHold: TimeInterval = 6        // 切换后至少保持 6s 才允许再切
    static let challengerAdvantage: Double = 1.3      // 挑战者须快 ≥1.3 倍才切
    static let epochBytes: Int64 = 6 * 1024 * 1024    // 段边界：每 6MB 重新评估一次
    static let probeWindowBytes: Int64 = 256 * 1024   // 挑战者探测窗口
    static let probeTimeout: TimeInterval = 3.0       // 单次探测超时
    static let idleWatchdog: TimeInterval = 8.0       // 零字节看门狗
    static let rateLimitCooldownSeconds: TimeInterval = 600
    static let sourceStatsFileName = "source_stats.json"

    /// 源口碑（key = 代理 host 前缀或 "direct"；内存 + 落盘）。
    private var sourceStats: [String: UpdateSourceStat] = [:]
    /// 429/403 冷却表（key 同上）。
    private var cooldownUntil: [String: Date] = [:]

    private func statKey(for url: URL) -> String {
        let hp = hostPrefix(of: url)
        return hp.isEmpty ? "direct" : hp
    }

    private var sourceStatsURL: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(Self.sourceStatsFileName)
    }

    /// 读取源口碑（best-effort）并恢复未过期的冷却。
    private func loadUpdateSourceStats() {
        guard let data = try? Data(contentsOf: sourceStatsURL),
              let decoded = try? JSONDecoder().decode([String: UpdateSourceStat].self, from: data) else { return }
        sourceStats = decoded
        let nowMs = Date().timeIntervalSince1970 * 1000.0
        for (k, v) in decoded where v.cooldownUntil > nowMs {
            cooldownUntil[k] = Date(timeIntervalSince1970: v.cooldownUntil / 1000.0)
        }
    }

    /// 写入源口碑（best-effort）。
    private func saveUpdateSourceStats() {
        if let data = try? JSONEncoder().encode(sourceStats) {
            try? data.write(to: sourceStatsURL, options: .atomic)
        }
    }

    private func recordSuccess(_ url: URL, bps: Double) {
        guard bps > 0 else { return }
        let key = statKey(for: url)
        var st = sourceStats[key] ?? UpdateSourceStat()
        st.bps = st.bps <= 0 ? bps : st.bps * 0.6 + bps * 0.4
        st.updatedAt = Date().timeIntervalSince1970 * 1000.0
        st.cooldownUntil = 0
        st.fails = 0
        sourceStats[key] = st
    }

    private func recordFailure(_ url: URL) {
        let key = statKey(for: url)
        var st = sourceStats[key] ?? UpdateSourceStat()
        st.fails += 1
        st.updatedAt = Date().timeIntervalSince1970 * 1000.0
        sourceStats[key] = st
    }

    private func markCooldown(_ url: URL) {
        let key = statKey(for: url)
        let until = Date().addingTimeInterval(Self.rateLimitCooldownSeconds)
        cooldownUntil[key] = until
        var st = sourceStats[key] ?? UpdateSourceStat()
        st.cooldownUntil = until.timeIntervalSince1970 * 1000.0
        sourceStats[key] = st
        print("[UpdateManager] 源触发限流（429/403），冷却 10 分钟：\(key)")
    }

    /// 对其它候选源发 256KB Range 探测（只认 206 且非 HTML），按 ≤0.9s 窗口估算吞吐（nil = 不可用）。
    private nonisolated static func probeChallengerSpeed(url: URL, offset: Int64) async -> Double? {
        let windowBytes: Int64 = 256 * 1024
        var request = URLRequest(url: url)
        request.timeoutInterval = 3.0
        request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        request.setValue("bytes=\(offset)-\(offset + windowBytes - 1)", forHTTPHeaderField: "Range")
        let start = Date()
        do {
            let (bytes, response) = try await URLSession.shared.bytes(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 206 else {
                bytes.task.cancel()
                return nil
            }
            if let ct = http.value(forHTTPHeaderField: "Content-Type")?.lowercased(), ct.contains("text/html") {
                bytes.task.cancel()
                return nil
            }
            var got: Int64 = 0
            let deadline = Date().addingTimeInterval(0.9)
            for try await byte in bytes {
                got += 1
                if got >= windowBytes || Date() >= deadline { break }
            }
            bytes.task.cancel()
            guard got > 0 else { return nil }
            let secs = max(Date().timeIntervalSince(start), 0.001)
            return Double(got) / secs
        } catch {
            return nil
        }
    }

    /// 在当前偏移并发探测其它候选源；滞回：挑战者须快 ≥1.3 倍（或当前源低于底线时更快）才返回。
    private func pickChallenger(challengers: [(label: String, url: URL)], offset: Int64, currentBps: Double) async -> (label: String, url: URL)? {
        let now = Date()
        let targets = challengers.filter { c in
            if let u = cooldownUntil[statKey(for: c.url)], u > now { return false }
            return true
        }
        if targets.isEmpty { return nil }
        let results = await withTaskGroup(of: (Int, Double?).self) { group -> [(Int, Double)] in
            for (i, c) in targets.enumerated() {
                group.addTask {
                    let bps = await UpdateManager.probeChallengerSpeed(url: c.url, offset: offset)
                    return (i, bps)
                }
            }
            var out: [(Int, Double)] = []
            for await (i, bps) in group {
                if let b = bps { out.append((i, b)) }
            }
            return out
        }
        guard let best = results.max(by: { $0.1 < $1.1 }) else { return nil }
        let bestBps = best.1
        guard bestBps > 0 else { return nil }
        let clearlyFaster = currentBps <= 0 || bestBps >= currentBps * Self.challengerAdvantage
        let belowFloor = currentBps < Self.minSpeedFloor && bestBps > currentBps
        guard clearlyFaster || belowFloor else { return nil }
        print("[UpdateManager] 挑战者 \(targets[best.0].label) 更快：\(Int(bestBps / 1024))KB/s vs 当前 \(Int(currentBps / 1024))KB/s")
        return targets[best.0]
    }


    /// 真流式下载单个源：边收字节边写 `.part` 文件（期间失败/切源时已落盘字节保留，供下一源 Range 续传）。
    /// 方案 A：1s 滑动窗口测速；慢速持续 4s 或每下满 6MB 段边界时探测挑战者，满足滞回即抛
    /// `UpdateSwitchSourceError`；8s 零字节看门狗；响应提前结束判失败。
    /// - Returns: 本次新写入的字节数
    private func streamDownload(
        from url: URL,
        to destination: URL,
        resumeeOffset: Int64,
        challengers: [(label: String, url: URL)] = []
    ) async throws -> Int64 {
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        if resumeeOffset > 0 {
            request.setValue("bytes=\(resumeeOffset)-", forHTTPHeaderField: "Range")
            print("[UpdateManager] 断点续传: 从 \(resumeeOffset) 字节开始 (已下载 \(String(format: "%.1f", Double(resumeeOffset)/1048576))MB)")
        }

        let (bytes, response) = try await URLSession.shared.bytes(for: request)

        let httpResp = response as? HTTPURLResponse
        let status = httpResp?.statusCode ?? 200
        lastStatusCode = status
        if status == 429 || status == 403 {
            markCooldown(url)
            throw NSError(domain: "UpdateManager", code: -403,
                userInfo: [NSLocalizedDescriptionKey: "HTTP \(status)"])
        }
        if status != 200 && status != 206 {
            throw NSError(domain: "UpdateManager", code: -403,
                userInfo: [NSLocalizedDescriptionKey: "HTTP \(status)"])
        }
        if let hd = httpResp?.allHeaderFields {
            let ctA = hd["Content-Type"] as? String
            let ctB = hd["content-type"] as? String
            let ct = (ctA ?? ctB ?? "").lowercased()
            if ct.contains("text/html") {
                throw NSError(domain: "UpdateManager", code: -404,
                    userInfo: [NSLocalizedDescriptionKey: "返回网页内容，切换源"])
            }
        }

        let expectedContentLength = Int64(response.expectedContentLength)
        var totalFileSize: Int64 = 0
        if let hd = httpResp?.allHeaderFields {
            let crA = hd["Content-Range"] as? String
            let crB = hd["content-range"] as? String
            if let cr = crA ?? crB,
               let totalStr = cr.components(separatedBy: "/").last?.trimmingCharacters(in: .whitespaces),
               let total = Int64(totalStr) {
                totalFileSize = total
            }
        }
        if totalFileSize == 0 {
            totalFileSize = status == 206 ? resumeeOffset + expectedContentLength : expectedContentLength
        }

        // 只有服务端确实回 206 时才追加到已有 .part；回 200 全量则清空重写（防拼包损坏）
        let appendMode = resumeeOffset > 0 && status == 206
        if !appendMode {
            try? FileManager.default.removeItem(at: destination)
            FileManager.default.createFile(atPath: destination.path, contents: nil)
        } else if !FileManager.default.fileExists(atPath: destination.path) {
            FileManager.default.createFile(atPath: destination.path, contents: nil)
        }

        let fileHandle = try FileHandle(forWritingTo: destination)
        if appendMode {
            try fileHandle.seekToEnd()
        }

        var buffer = Data()
        let bufferSize = 64 * 1024
        let startedWith: Int64 = appendMode ? resumeeOffset : 0
        var received: Int64 = startedWith
        var lastReportAt = Date()
        var lastSpeedAt = Date()
        var lastSpeedBytes: Int64 = startedWith
        var slowStart: Date? = nil
        var lastProbeAt: Date? = nil
        let attemptStart = Date()
        var lastEpochAt: Int64 = startedWith
        var ewmaBps: Double = 0

        // 零字节看门狗：每 0.5s 检查最近一次收到字节的时间，超 8s 无新字节就取消底层数据任务。
        let idle = UpdateIdleBox()
        idle.task = bytes.task
        let watchdog = Task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 500_000_000)
                if idle.finished { return }
                if Date().timeIntervalSince(idle.lastByteAt) >= Self.idleWatchdog {
                    idle.timedOut = true
                    idle.task?.cancel()
                    return
                }
            }
        }

        do {
            for try await byte in bytes {
                if Task.isCancelled {
                    throw NSError(domain: "UpdateManager", code: -499,
                        userInfo: [NSLocalizedDescriptionKey: "下载已取消"])
                }
                buffer.append(byte)
                received += 1

                if buffer.count >= bufferSize {
                    fileHandle.write(buffer)
                    buffer.removeAll(keepingCapacity: true)
                }

                let now = Date()
                if now.timeIntervalSince(lastReportAt) >= 0.25 {
                    lastReportAt = now
                    idle.lastByteAt = now
                    let overallTotal = totalFileSize
                    downloadProgress = overallTotal > 0 ? min(1.0, Double(received) / Double(overallTotal)) : 0
                    if overallTotal > 0 {
                        downloadSizeText = "\(formatMB(received)) / \(formatMB(overallTotal)) MB"
                    } else {
                        downloadSizeText = "已下载 \(formatMB(received)) MB"
                    }
                }

                if now.timeIntervalSince(lastSpeedAt) >= 1.0 {
                    let sec = now.timeIntervalSince(lastSpeedAt)
                    let speed = Double(received - lastSpeedBytes) / (sec > 0 ? sec : 1.0)
                    lastSpeedAt = now
                    lastSpeedBytes = received
                    if speed > 0 {
                        downloadSpeedText = formatSpeed(speed)
                    }
                    ewmaBps = ewmaBps <= 0 ? speed : ewmaBps * 0.7 + speed * 0.3
                    if speed < Self.minSpeedFloor {
                        if slowStart == nil { slowStart = now }
                    } else {
                        slowStart = nil
                    }
                    // 方案 A：慢速持续 4s 或每下满 6MB 段边界 → 探测其它候选源，满足滞回即切
                    let tooSlow = slowStart != nil && now.timeIntervalSince(slowStart!) >= Self.slowTolerance
                    let epochDone = (received - lastEpochAt) >= Self.epochBytes
                    let holdOk = now.timeIntervalSince(attemptStart) >= Self.minSwitchHold
                    let probeOk = lastProbeAt == nil || now.timeIntervalSince(lastProbeAt!) >= Self.probeTimeout + 2.0
                    if !challengers.isEmpty && (tooSlow || epochDone) && holdOk && probeOk {
                        lastProbeAt = now
                        lastEpochAt = received
                        if let better = await pickChallenger(challengers: challengers, offset: received, currentBps: ewmaBps) {
                            downloadStatusHint = "已切换加速源（断点续传）…"
                            throw UpdateSwitchSourceError(url: better.url)
                        }
                    }
                }
            }

            idle.finished = true
            watchdog.cancel()

            if totalFileSize > 0 && received < totalFileSize {
                throw NSError(domain: "UpdateManager", code: -406,
                    userInfo: [NSLocalizedDescriptionKey: "响应提前结束（\(received)/\(totalFileSize)），切换源续传"])
            }

            if !buffer.isEmpty {
                fileHandle.write(buffer)
                buffer.removeAll(keepingCapacity: true)
            }
            try? fileHandle.close()
        } catch {
            idle.finished = true
            watchdog.cancel()
            // 异常/取消：把缓冲区里已收到的字节也落盘（续传不丢已下部分）
            if !buffer.isEmpty {
                fileHandle.write(buffer)
                buffer.removeAll(keepingCapacity: true)
            }
            try? fileHandle.close()
            if idle.timedOut {
                throw NSError(domain: "UpdateManager", code: -408,
                    userInfo: [NSLocalizedDescriptionKey: "无数据超时（\(Int(Self.idleWatchdog))s），切换源"])
            }
            throw error
        }

        if received <= startedWith {
            throw NSError(domain: "UpdateManager", code: -405,
                userInfo: [NSLocalizedDescriptionKey: "未收到任何数据"])
        }
        return received - startedWith
    }


    /// 读取已存在文件大小（0 = 不存在）
    private func fileSize(atPath: String) -> Int64 {
        if let attrs = try? FileManager.default.attributesOfItem(atPath: atPath),
           let size = attrs[.size] as? Int64, size > 0 {
            return size
        }
        return 0
    }

    /// 计算文件 SHA-256（CryptoKit）
    private func sha256Hex(fileURL: URL) -> String {
        do {
            let data = try Data(contentsOf: fileURL)
            let hash = SHA256.hash(data: data)
            return hash.map { String(format: "%02x", $0) }.joined()
        } catch {
            return ""
        }
    }

    private func formatMB(_ bytes: Int64) -> String {
        return String(format: "%.1f", Double(bytes) / 1048576.0)
    }

    private func formatSpeed(_ bps: Double) -> String {
        if bps >= 1048576 {
            return String(format: "%.2f MB/s", bps / 1048576)
        }
        if bps >= 1024 {
            return String(format: "%.0f KB/s", bps / 1024)
        }
        return "0 KB/s"
    }

    private func hostPrefix(of url: URL) -> String {
        for (_, host) in Self.proxyHosts {
            if url.absoluteString.hasPrefix(host + "/") {
                return host
            }
        }
        return ""
    }

    /// 执行实际下载（方案 A：源口碑排序 + 下载中探测挑战者 + 滞回切换 + `.part` 断点续传 + SHA-256 校验）
    private func performDownload(from url: URL) async {
        isDownloading = true
        downloadProgress = 0
        downloadError = nil
        downloadedIPAPath = nil
        downloadSpeedText = ""
        downloadSizeText = ""
        downloadSourceLabel = ""
        downloadStatusHint = ""

        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory
        let safeVer = cleanVersion(latestVersion).isEmpty ? "latest" : cleanVersion(latestVersion)
        let destinationURL = tempDir.appendingPathComponent("vbox_update_\(safeVer).ipa.part")
        let finalURL = tempDir.appendingPathComponent("vbox_update.ipa")

        // 读取跨启动源口碑（EWMA 吞吐 / 冷却），用于候选排序
        loadUpdateSourceStats()
        var remaining = buildCandidateURLs(githubURLString: url.absoluteString)
        print("[UpdateManager] 下载候选 \(remaining.count) 个（源口碑排序 + 直连兜底）")

        var idx = 0
        var switchedBefore = false
        while !remaining.isEmpty {
            if Task.isCancelled { break }
            let candidate = remaining.removeFirst()
            let label = candidate.label
            let downloadURL = candidate.url
            let host = hostPrefix(of: downloadURL)

            downloadSourceLabel = label
            downloadStatusHint = switchedBefore ? "已切换加速源（断点续传）…" : ""
            lastStatusCode = 0

            let resumeOffset: Int64 = fileSize(atPath: destinationURL.path)
            let resumeLabel = resumeOffset > 0 ? " [续传: \(String(format: "%.1f", Double(resumeOffset)/1048576))MB]" : ""
            print("[UpdateManager] 下载尝试 #\(idx + 1): \(label) \(downloadURL.host ?? "")\(resumeLabel)")
            idx += 1
            let attemptStart = Date()

            do {
                let newBytes = try await streamDownload(
                    from: downloadURL,
                    to: destinationURL,
                    resumeeOffset: resumeOffset,
                    challengers: remaining
                )
                print("[UpdateManager] 本次写入: +\(String(format: "%.1f", Double(newBytes)/1048576))MB")

                // SHA-256 校验（GitHub `digest`，形如 sha256:<hex>）
                if !expectedSha256.isEmpty {
                    var expectedHash = expectedSha256
                    if expectedHash.hasPrefix("sha256:") {
                        expectedHash = String(expectedHash.dropFirst("sha256:".count))
                    }
                    let actualHash = sha256Hex(fileURL: destinationURL)
                    if actualHash != expectedHash {
                        try? fm.removeItem(at: destinationURL)
                        recordFailure(downloadURL)
                        throw NSError(domain: "UpdateManager", code: -402,
                            userInfo: [NSLocalizedDescriptionKey: "安装包校验失败（SHA-256 不符）"])
                    }
                    print("[UpdateManager] SHA-256 校验通过")
                }

                // 移到正式文件名
                try? fm.removeItem(at: finalURL)
                try fm.copyItem(at: destinationURL, to: finalURL)
                try? fm.removeItem(at: destinationURL)

                if !host.isEmpty {
                    Self.sessionPreferredHost = host
                }
                let secs = Date().timeIntervalSince(attemptStart)
                let gained = max(newBytes, 1)
                recordSuccess(downloadURL, bps: secs > 0 ? Double(gained) / secs : 0.0)
                saveUpdateSourceStats()

                downloadProgress = 1.0
                downloadedIPAPath = finalURL
                downloadStatusHint = ""
                downloadSpeedText = ""
                isDownloading = false
                print("[UpdateManager] IPA 下载完成: \(finalURL.path)")
                return
            } catch is UpdateSwitchSourceError {
                // 下载中探测到更快的源：挑战者排到队首，原源留队尾兜底（可能只是暂时拥塞）
                if Task.isCancelled { break }
                guard let betterURL = (error as? UpdateSwitchSourceError)?.url else { continue }
                recordFailure(downloadURL)
                saveUpdateSourceStats()
                switchedBefore = true
                print("[UpdateManager] 下载中探测到更快的源，断点切换：\(betterURL.host ?? "")")
                let betterLabel: String
                if betterURL.absoluteString.hasPrefix("https://github.com") {
                    betterLabel = "GitHub 直连"
                } else {
                    betterLabel = remaining.first(where: { $0.url == betterURL })?.label ?? "加速源 \(betterURL.host ?? "")"
                }
                var reordered: [(label: String, url: URL)] = [(label: betterLabel, url: betterURL)]
                for c in remaining where c.url != betterURL && c.url != downloadURL {
                    reordered.append(c)
                }
                reordered.append((label: label, url: downloadURL))
                remaining = reordered
            } catch {
                if Task.isCancelled { break }
                recordFailure(downloadURL)
                saveUpdateSourceStats()
                switchedBefore = true
                let offile = fileSize(atPath: destinationURL.path)
                print("[UpdateManager] #\(idx) 下载源失败(\(label)): \(error.localizedDescription)，已落盘: \(String(format: "%.1f", Double(offile)/1048576))MB，状态码: \(lastStatusCode)")
            }
        }

        // 全部失败：保留当前版本 .part，方便下次再点更新时断续传
        saveUpdateSourceStats()
        downloadStatusHint = ""
        downloadSpeedText = ""
        downloadError = "所有下载源均失败，请检查网络"
        isDownloading = false
    }

    /// 取消下载（保留当前版本 .part 供续传）
    func cancelDownload() {
        downloadTask?.cancel()
        downloadTask = nil
        isDownloading = false
        downloadProgress = 0
        downloadStatusHint = ""
        downloadSpeedText = ""
        print("[UpdateManager] 用户取消下载")
    }

    // MARK: - 安装 IPA

    /// 安装已下载的 IPA
    /// 优先尝试 TrollStore，没有则弹出系统分享面板
    func installIPA() {
        guard let ipaPath = downloadedIPAPath else {
            print("[UpdateManager] 没有已下载的 IPA 文件")
            return
        }

        // 重新检测 TrollStore
        checkTrollStoreAvailability()

        if hasTrollStore {
            // 方式1: 通过 TrollStore URL Scheme 安装
            installViaTrollStore(ipaPath: ipaPath)
        } else {
            // 方式2: 弹出系统分享面板（AltStore / SideStore / 文件 App）
            shareIPA(ipaPath: ipaPath)
        }
    }

    /// 通过 TrollStore 安装 IPA
    ///
    /// 只使用 TrollStore 的 `tsinstall://install?url=...`：
    /// 不再尝试 `apple-magnifier://install?url=...`（系统放大镜 App 的 scheme，
    /// 无巨魔设备上会真的打开放大镜而不是安装）。
    private func installViaTrollStore(ipaPath: URL) {
        let fileURLString = ipaPath.absoluteString
        let encodedURL = fileURLString.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? fileURLString

        let schemes = [
            "tsinstall://install?url=\(encodedURL)",
        ]

        for scheme in schemes {
            if let url = URL(string: scheme), UIApplication.shared.canOpenURL(url) {
                print("[UpdateManager] 通过 TrollStore 安装")
                UIApplication.shared.open(url)
                return
            }
        }

        // scheme 不可用，降级到分享面板
        print("[UpdateManager] TrollStore scheme 不可用，降级到分享面板")
        shareIPA(ipaPath: ipaPath)
    }

    /// 通过系统分享面板分享 IPA 文件
    /// 用户可以选择 AltStore / SideStore / 存储到文件等
    private func shareIPA(ipaPath: URL) {
        print("[UpdateManager] 弹出分享面板: \(ipaPath.path)")

        // 获取当前最顶层的 ViewController
        guard let rootVC = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .flatMap({ $0.windows })
            .first(where: { $0.isKeyWindow })?
            .rootViewController else {
            // 降级：如果无法获取 VC，直接打开 Safari
            openReleasePageInSafari()
            return
        }

        // 找到最顶层的 presented VC
        var topVC = rootVC
        while let presented = topVC.presentedViewController {
            topVC = presented
        }

        let activityVC = UIActivityViewController(
            activityItems: [ipaPath],
            applicationActivities: nil
        )

        // iPad 适配
        if let popover = activityVC.popoverPresentationController {
            popover.sourceView = topVC.view
            popover.sourceRect = CGRect(
                x: topVC.view.bounds.midX,
                y: topVC.view.bounds.midY,
                width: 0,
                height: 0
            )
            popover.permittedArrowDirections = []
        }

        topVC.present(activityVC, animated: true)
    }

    /// 打开 Release 页面（降级方案，跳转 Safari）
    func openReleasePageInSafari() {
        guard let url = releasePageURL ?? downloadURL, let urlObj = URL(string: url) else { return }
        UIApplication.shared.open(urlObj)
    }
}


/// 方案 A：下载中探测到更快的候选源（内部信号，带挑战者 URL）。
struct UpdateSwitchSourceError: Error {
    let url: URL
}

/// 方案 A：零字节看门狗共享状态（主线程 Task 与下载循环共享）。
final class UpdateIdleBox: @unchecked Sendable {
    var lastByteAt: Date = Date()
    var finished: Bool = false
    var timedOut: Bool = false
    var task: URLSessionDataTask?
}

/// 方案 A：单个源的口碑条目（EWMA 吞吐 / 最近更新毫秒 / 冷却截止毫秒 / 失败次数）。
struct UpdateSourceStat: Codable {
    var bps: Double = 0
    var updatedAt: Double = 0
    var cooldownUntil: Double = 0
    var fails: Int = 0
}
