import CryptoKit
import Foundation
import SwiftUI
import UIKit

/// 自动更新管理器 — 检查GitHub Releases版本更新，支持APP内下载安装（2026-12 下载链优化版）
///
/// 2026-12 优化要点（对齐方案 P0）：
/// 1. 候选池换成实测可用的 gh-proxy.com / gh-proxy.org / ghproxy.net（慢备胎）+ 直连 GitHub，
///    剔除解析失败的 ghfast.top；下载前对主源做并发 64KB 首块竞速，优先用最快源并记忆本次会话最快源。
/// 2. 版本检查 API 直连失败自动回退加速代理拉 JSON。
/// 3. 改用流式 URLSession dataTask + OutputStream 边下边写 `.part`（文件名带版本号）→ 切源/失败
///    真正断点续传（服务端回 206 才追加，回 200 清空重写，杜绝跨包拼接）。
/// 4. 严格校验响应：非 200/206、text/html、首块 HTML 标签（如 429 文本/HTML 网页）直接判失败切下一源，
///    绝不把错误文本当成 IPA 显示“下载完成”。
/// 5. 去掉 120s 总时长硬顶，改「连续 15s 无新字节」看门狗 + 慢速（<10KB/s 持续 12s）切源（带真续传）。
/// 6. 下完核对文件大小与 GitHub `digest` SHA-256（流式哈希），坏包自动换源重下。
/// 7. 进度弹窗可展示实时速度、已下载/总 MB 与当前下载源名。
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
    /// 新增：实时速度文案（如 `1.2 MB/s` / `120 KB/s`）
    @Published var downloadSpeedText: String = ""
    /// 新增：已下载/总大小文案（如 `12.3 / 89.5 MB`）
    @Published var downloadSizeText: String = ""
    /// 新增：当前下载源标签
    @Published var downloadSourceLabel: String = ""
    /// 新增：阶段提示（「正在选择最快下载源…」/「已切换加速源（断点续传）…」）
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

    /// 会话内记忆的最快加速源 host（进程内共享，不落盘，避免契约键变动）。
    private static var sessionPreferredHost: String?

    /// 429/403 限流冷却截止时间表（key = proxy host 字符串；内存态）。
    private var rateLimitCooldown: [String: Date] = [:]

    /// 并发下载取消代次标识（取消时 +1 让下载循环退出）。
    private var downloadGeneration = 0
    private weak var currentSessionTask: URLSessionDataTask?

    /// 期望的安装包 SHA-256 与大小（从 GitHub Releases API 资产 `digest` / `size` 读取）。
    private var expectedSha256: String = ""
    private var expectedFileSize: Int64 = 0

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

    /// 上次检查更新的时间戳（5分钟内不重复检查）
    private var lastCheckTime: Date?
    private let checkInterval: TimeInterval = 300

    private var currentVersion: String {
        let raw = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.3"
        return raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private init() {
        checkTrollStoreAvailability()
    }

    // MARK: - TrollStore 检测

    func checkTrollStoreAvailability() {
        if let url = URL(string: "tsinstall://"), UIApplication.shared.canOpenURL(url) {
            hasTrollStore = true
            print("[UpdateManager] 检测到 TrollStore")
        } else {
            hasTrollStore = false
            print("[UpdateManager] 未检测到 TrollStore")
        }
    }

    // MARK: - 版本比较辅助

    private func cleanVersion(_ version: String) -> String {
        let trimmed = version.trimmingCharacters(in: .whitespacesAndNewlines)
        var cleaned = trimmed.hasPrefix("v") ? String(trimmed.dropFirst()) : trimmed
        cleaned = cleaned.components(separatedBy: "-").first ?? cleaned
        cleaned = cleaned.filter { $0.isNumber || $0 == "." }
        return cleaned
    }

    private func isNewer(remote: String, local: String) -> Bool {
        return remote.compare(local, options: .numeric) == .orderedDescending
    }

    // MARK: - 检查更新（直连 API + 代理 API 兜底）

    func checkForUpdate(force: Bool = false) async {
        if !force, let last = lastCheckTime, Date().timeIntervalSince(last) < checkInterval {
            return
        }
        lastCheckTime = Date()
        isChecking = true
        updateError = nil

        let apiPath = "/repos/\(repoOwner)/\(repoName)/releases?per_page=1"
        var urlStrings: [String] = ["https://api.github.com\(apiPath)"]
        for (_, host) in Self.proxyHosts where host != "https://ghproxy.net" {
            urlStrings.append("\(host)/https://api.github.com\(apiPath)")
        }

        for urlStr in urlStrings {
            guard let url = URL(string: urlStr) else { continue }
            var request = URLRequest(url: url, timeoutInterval: 8)
            request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                guard let httpResp = response as? HTTPURLResponse, httpResp.statusCode == 200 else {
                    print("[UpdateManager] 版本检查通道返回非 200: \(url.host ?? "")")
                    continue
                }
                guard let releases = try JSONSerialization.jsonObject(with: data) as? [[String: Any]],
                      let release = releases.first,
                      let tagName = release["tag_name"] as? String else {
                    continue
                }
                handleRelease(tagName: tagName, release: release)
                isChecking = false
                return
            } catch {
                print("[UpdateManager] 版本检查通道失败 \(url.host ?? ""): \(error.localizedDescription)")
                continue
            }
        }

        updateError = "检查更新失败，请检查网络后重试"
        isChecking = false
    }

    private func handleRelease(tagName: String, release: [String: Any]) {
        let remoteVersion = cleanVersion(tagName)
        latestVersion = remoteVersion

        if let notes = release["body"] as? String {
            releaseNotes = notes
        }
        if let htmlURL = release["html_url"] as? String {
            releasePageURL = htmlURL
        }

        if let assets = release["assets"] as? [[String: Any]] {
            for asset in assets {
                if let name = asset["name"] as? String, name.hasSuffix(".ipa"),
                   let url = asset["browser_download_url"] as? String {
                    downloadURL = url
                    if let size = asset["size"] as? NSNumber {
                        expectedFileSize = size.int64Value
                    } else if let size = asset["size"] as? Int64 {
                        expectedFileSize = size
                    }
                    if let digest = asset["digest"] as? String {
                        if digest.hasPrefix("sha256:") {
                            expectedSha256 = String(digest.dropFirst(7)).lowercased()
                        } else {
                            expectedSha256 = digest.lowercased()
                        }
                    }
                    break
                }
            }
        }

        let local = cleanVersion(currentVersion)
        if isNewer(remote: remoteVersion, local: local) {
            hasUpdate = true
            print("[UpdateManager] 发现新版本: v\(remoteVersion)，当前: v\(local)")
        } else {
            hasUpdate = false
        }
    }

    // MARK: - 下载入口

    func downloadIPA() async {
        guard let rawURLString = downloadURL, let rawURL = URL(string: rawURLString) else {
            downloadError = "未获取到下载地址"
            return
        }

        downloadGeneration += 1
        let generation = downloadGeneration

        isDownloading = true
        downloadedIPAPath = nil
        downloadError = nil
        downloadProgress = 0
        downloadSpeedText = ""
        downloadSizeText = ""
        downloadStatusHint = "正在准备下载…"
        downloadSourceLabel = ""

        // 存放目录改到 Library/Caches/Updates（比 tmp 稳定，重启不丢半截包）。
        let fm = FileManager.default
        let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? fm.temporaryDirectory
        let dir = caches.appendingPathComponent("Updates", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)

        let safeVer = cleanVersion(latestVersion).isEmpty ? "latest" : cleanVersion(latestVersion)
        let partURL = dir.appendingPathComponent("vbox_update_\(safeVer).ipa.part")
        let destURL = dir.appendingPathComponent("vbox_update.ipa")
        cleanupOldArtifacts(in: dir, keepingPart: partURL)

        // 生成候选列表：去限流冷却 + 记忆最快源优先 + 直连兜底
        var candidates = orderedCandidates(rawURL: rawURL, rawString: rawURLString)
        if generation != downloadGeneration { return }

        // 并发首块竞速（前 2 主代理 + 直连），选出首块最快的源放最前
        downloadStatusHint = "正在选择最快下载源…"
        candidates = await raceFastestCandidates(candidates)
        if generation != downloadGeneration {
            isDownloading = false
            return
        }

        var lastError: Error?
        for (index, item) in candidates.enumerated() {
            if generation != downloadGeneration { isDownloading = false; return }
            downloadSourceLabel = item.label
            downloadStatusHint = index == 0 ? "" : "已切换加速源（断点续传）…"
            do {
                try await streamDownload(from: item.url, partURL: partURL, label: item.label, generation: generation)
                if generation != downloadGeneration { isDownloading = false; return }

                // 移动到正式文件名
                try? fm.removeItem(at: destURL)
                do {
                    try fm.moveItem(at: partURL, to: destURL)
                } catch {
                    if fm.fileExists(atPath: partURL.path) {
                        try? fm.copyItem(at: partURL, to: destURL)
                        try? fm.removeItem(at: partURL)
                    } else {
                        throw error
                    }
                }

                // 校验文件大小与 SHA-256（有预期值时）
                let attrsAfter = (try? fm.attributesOfItem(atPath: destURL.path)) ?? [:]
                let actualSize: Int64 = (attrsAfter[.size] as? NSNumber)?.int64Value ?? 0
                if expectedFileSize > 0, actualSize != expectedFileSize {
                    try? fm.removeItem(at: destURL)
                    throw NSError(domain: "UpdateManager", code: -401,
                                  userInfo: [NSLocalizedDescriptionKey: "文件大小不符（\(actualSize) != \(expectedFileSize)）"])
                }
                if !expectedSha256.isEmpty {
                    let actualHash = try sha256Hex(fileURL: destURL)
                    if actualHash.lowercased() != expectedSha256.lowercased() {
                        try? fm.removeItem(at: destURL)
                        throw NSError(domain: "UpdateManager", code: -402,
                                      userInfo: [NSLocalizedDescriptionKey: "安装包校验失败"])
                    }
                }

                // 记住本次会话最快代理源（下次下载直接优先）
                for (_, host) in Self.proxyHosts where item.url.absoluteString.hasPrefix(host + "/") {
                    Self.sessionPreferredHost = host
                }

                downloadedIPAPath = destURL
                downloadProgress = 1
                downloadSizeText = "\(formatMB(Double(expectedFileSize > 0 ? expectedFileSize : actualSize)))"
                isDownloading = false
                downloadStatusHint = ""
                downloadSpeedText = ""
                print("[UpdateManager] 下载完成，耗时/校验通过: \(destURL.lastPathComponent)")
                return
            } catch {
                if generation != downloadGeneration {
                    isDownloading = false
                    return
                }
                lastError = error
                print("[UpdateManager] 下载源失败（\(item.label)）: \(error.localizedDescription)")
            }
        }

        isDownloading = false
        downloadStatusHint = ""
        downloadSpeedText = ""
        downloadError = lastError?.localizedDescription ?? "所有下载源均失败，请检查网络"
    }

    func cancelDownload() {
        downloadGeneration += 1
        currentSessionTask?.cancel()
        isDownloading = false
        downloadProgress = 0
        downloadStatusHint = ""
        downloadSpeedText = ""
        print("[UpdateManager] 用户取消下载（已保留当前版本 .part 供续传）")
    }

    private func cleanupOldArtifacts(in dir: URL, keepingPart: URL) {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return }
        for f in files {
            let name = f.lastPathComponent
            if name.hasSuffix(".part") && f != keepingPart {
                try? fm.removeItem(at: f)
            }
            // 清理超过 7 天的旧 IPA
            if name.hasSuffix(".ipa"),
               let attrs = try? fm.attributesOfItem(atPath: f.path),
               let mtime = attrs[.modificationDate] as? Date,
               Date().timeIntervalSince(mtime) > 7 * 24 * 3600 {
                try? fm.removeItem(at: f)
            }
        }
    }

    private func orderedCandidates(rawURL: URL, rawString: String) -> [(label: String, url: URL)] {
        let now = Date()
        var proxyEntries = Self.proxyHosts.filter { (_, host) in
            guard let until = rateLimitCooldown[host] else { return true }
            return until < now
        }
        if proxyEntries.isEmpty { proxyEntries = Self.proxyHosts }
        if let pref = Self.sessionPreferredHost,
           let first = proxyEntries.first(where: { $0.host == pref }) {
            proxyEntries = [first] + proxyEntries.filter { $0.host != pref }
        }

        var out: [(label: String, url: URL)] = []
        for (name, host) in proxyEntries {
            if let u = URL(string: "\(host)/\(rawString)") {
                let label = name == "ghproxy.net" ? "备用源 \(name)" : "加速源 \(name)"
                out.append((label, u))
            }
        }
        out.append(("GitHub 直连", rawURL))
        return out
    }

    /// 并发小分块竞速（前 2 主代理 + 直连，64KB，各自 3.5s 超时）：按首块到达总耗时排序。
    private func raceFastestCandidates(_ candidates: [(label: String, url: URL)]) async -> [(label: String, url: URL)] {
        var targets: [(label: String, url: URL)] = []
        for item in candidates {
            let isDirect = item.label == "GitHub 直连"
            let isMainProxy = item.label.contains("gh-proxy.com") || item.label.contains("gh-proxy.org")
            if isDirect || isMainProxy {
                if !targets.contains(where: { $0.label == item.label }) {
                    targets.append(item)
                }
            }
            if targets.count >= 3 { break }
        }
        guard !targets.isEmpty else { return candidates }

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 3.5
        config.timeoutIntervalForResource = 4.5
        let session = URLSession(configuration: config)

        let measured: [(Int, TimeInterval)] = await withTaskGroup(of: (Int, TimeInterval)?.self) { group -> [(Int, TimeInterval)] in
            for (idx, item) in targets.enumerated() {
                group.addTask {
                    var req = URLRequest(url: item.url, timeoutInterval: 3.5)
                    req.setValue("bytes=0-65535", forHTTPHeaderField: "Range")
                    req.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
                    let start = Date()
                    do {
                        let (data, resp) = try await session.data(for: req)
                        guard let httpResp = resp as? HTTPURLResponse,
                              httpResp.statusCode == 200 || httpResp.statusCode == 206,
                              !data.isEmpty else { return nil }
                        if let ct = httpResp.value(forHTTPHeaderField: "Content-Type")?.lowercased(),
                           ct.contains("text/html") { return nil }
                        if Self.isHtmlBytes(data) { return nil }
                        return (idx, Date().timeIntervalSince(start))
                    } catch {
                        return nil
                    }
                }
            }
            var collected: [(Int, TimeInterval)] = []
            for await r in group {
                if let r = r { collected.append(r) }
            }
            return collected
        }
        session.invalidateAndCancel()
        guard !measured.isEmpty else { return candidates }

        let winners = measured.sorted { $0.1 < $1.1 }.map { targets[$0.0] }
        var ordered: [(label: String, url: URL)] = winners
        for item in candidates where !ordered.contains(where: { $0.url == item.url }) {
            ordered.append(item)
        }
        print("[UpdateManager] 竞速最快源: \(ordered.first?.label ?? "")")
        return ordered
    }

    // MARK: - 流式下载单个源（落盘 .part 真续传）

    private func streamDownload(from url: URL, partURL: URL, label: String, generation: Int) async throws {
        let fm = FileManager.default
        let existingAttrs = try? fm.attributesOfItem(atPath: partURL.path)
        let resumeOffset: Int64 = (existingAttrs?[.size] as? NSNumber)?.int64Value ?? 0

        var request = URLRequest(url: url, timeoutInterval: 20)
        request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        if resumeOffset > 0 {
            request.setValue("bytes=\(resumeOffset)-", forHTTPHeaderField: "Range")
        }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let serialQueue = OperationQueue()
            serialQueue.maxConcurrentOperationCount = 1
            serialQueue.qualityOfService = .userInitiated

            let delegate = StreamingDelegate(
                partURL: partURL,
                resumeOffset: resumeOffset,
                expectedTotal: expectedFileSize,
                onProgress: { [weak self] progress, downloaded, total, bps in
                    Task { @MainActor in
                        guard let self = self, self.downloadGeneration == generation else { return }
                        self.downloadProgress = progress
                        self.downloadSizeText = total > 0
                            ? "\(self.formatMB(Double(downloaded))) / \(self.formatMB(Double(total))) MB"
                            : "已下载 \(self.formatMB(Double(downloaded))) MB"
                        self.downloadSpeedText = self.formatSpeed(bps)
                    }
                },
                onComplete: { result in
                    switch result {
                    case .success:
                        continuation.resume(returning: ())
                    case .failure(let err):
                        continuation.resume(throwing: err)
                    }
                }
            )
            let session = URLSession(configuration: Self.makeSessionConfig(),
                                     delegate: delegate,
                                     delegateQueue: serialQueue)
            delegate.bind(session: session)
            let task = session.dataTask(with: request)
            delegate.bind(task: task)
            currentSessionTask = task
            task.resume()
        }
    }

    nonisolated private static func makeSessionConfig() -> URLSessionConfiguration {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 20
        // 去掉 120s 总时长硬顶：给足时间（真正无进展由看门狗负责），允许慢速下完/续传。
        cfg.timeoutIntervalForResource = 3600
        return cfg
    }

    // MARK: - SHA-256（CryptoKit 流式 1MB 分块）

    private func sha256Hex(fileURL: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = handle.readData(ofLength: 1_048_576)
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    nonisolated private static func isHtmlBytes(_ data: Data) -> Bool {
        for byte in data.prefix(64) {
            // 跳过空白字符（空格、TAB、CR、LF）
            if byte == 0x20 || byte == 0x09 || byte == 0x0D || byte == 0x0A { continue }
            return byte == 0x3C // '<'
        }
        return false
    }

    private func formatMB(_ mb: Double) -> String {
        String(format: "%.1f MB", mb / 1_048_576)
    }

    private func formatSpeed(_ bps: Double) -> String {
        if bps >= 1_048_576 { return String(format: "%.2f MB/s", bps / 1_048_576) }
        if bps >= 1024 { return String(format: "%.0f KB/s", bps / 1024) }
        return "0 KB/s"
    }

    // MARK: - 安装

    func installIPA() {
        checkTrollStoreAvailability()
        guard let ipaPath = downloadedIPAPath else {
            downloadError = "IPA 文件不存在"
            return
        }
        if hasTrollStore {
            let fileURLString = ipaPath.absoluteString
            let encoded = fileURLString.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? fileURLString
            if let tsURL = URL(string: "tsinstall://install?url=\(encoded)") {
                UIApplication.shared.open(tsURL, options: [:]) { success in
                    if !success {
                        print("[UpdateManager] 拉起 TrollStore 失败")
                    }
                }
                return
            }
        }
        shareIPA()
    }

    private func shareIPA() {
        guard let ipaPath = downloadedIPAPath else { return }
        guard let scene = UIApplication.shared.connectedScenes.first(where: { $0.activationState == .foregroundActive }) as? UIWindowScene,
              let rootVC = scene.windows.first(where: { $0.isKeyWindow })?.rootViewController
                ?? scene.windows.first?.rootViewController else { return }

        var topVC = rootVC
        while let presented = topVC.presentedViewController { topVC = presented }

        let activityVC = UIActivityViewController(activityItems: [ipaPath], applicationActivities: nil)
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

    func openReleasePageInSafari() {
        guard let url = releasePageURL ?? downloadURL, let urlObj = URL(string: url) else { return }
        UIApplication.shared.open(urlObj)
    }
}

// MARK: - 流式下载 Delegate（串行 OperationQueue 回调 + NSLock 保护看门狗共享状态）

private final class StreamingDelegate: NSObject, URLSessionDataDelegate, URLSessionTaskDelegate {
    private let partURL: URL
    private let resumeOffset: Int64
    private let expectedTotal: Int64
    private let onProgress: (Double, Int64, Int64, Double) -> Void
    private let onComplete: (Result<Void, Error>) -> Void

    private let stateLock = NSLock()
    private var finished = false
    private var handle: OutputStream?
    private var totalBytes: Int64 = 0
    private var overallReceived: Int64 = 0
    private var lastBytesAt: Date = Date()
    private var slowSince: Date? = nil
    private var lastSampleAt: Date = Date()
    private var lastSampleBytes: Int64 = 0
    private var currentSpeedBps: Double = 0
    private var lastUICallbackAt: Date = Date.distantPast
    private var recordedError: Error? = nil
    private var appendMode = false
    private weak var session: URLSession?
    private weak var task: URLSessionDataTask?
    private var watchdogTimer: Timer?

    init(
        partURL: URL,
        resumeOffset: Int64,
        expectedTotal: Int64,
        onProgress: @escaping (Double, Int64, Int64, Double) -> Void,
        onComplete: @escaping (Result<Void, Error>) -> Void
    ) {
        self.partURL = partURL
        self.resumeOffset = resumeOffset
        self.expectedTotal = expectedTotal
        self.onProgress = onProgress
        self.onComplete = onComplete
        super.init()
    }

    func bind(session: URLSession) {
        self.session = session
        // 主线程每秒一次的看门狗（独立 Timer，不依赖是否来数据块 → 0 字节挂死也能触发）
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            let t = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
                self?.watchdogTick()
            }
            RunLoop.main.add(t, forMode: .common)
            self.watchdogTimer = t
        }
    }

    func bind(task: URLSessionDataTask) {
        self.task = task
    }

    private func watchdogTick() {
        stateLock.lock()
        if finished {
            stateLock.unlock()
            return
        }
        let now = Date()
        let idleSec = now.timeIntervalSince(lastBytesAt)
        let sampleSec = now.timeIntervalSince(lastSampleAt)
        if sampleSec >= 1.0 {
            currentSpeedBps = Double(overallReceived - lastSampleBytes) / sampleSec
            lastSampleAt = now
            lastSampleBytes = overallReceived
        }
        let curBps = currentSpeedBps
        if curBps < 10_240, overallReceived > resumeOffset {
            if slowSince == nil { slowSince = now }
        } else {
            slowSince = nil
        }
        let slowExceeded = slowSince.map { now.timeIntervalSince($0) >= 12.0 } ?? false
        stateLock.unlock()

        if idleSec >= 15.0 {
            failAndCancel(NSError(domain: "UpdateManager", code: -408,
                                  userInfo: [NSLocalizedDescriptionKey: "下载无进展超时，已切换源"]))
        } else if slowExceeded {
            failAndCancel(NSError(domain: "UpdateManager", code: -409,
                                  userInfo: [NSLocalizedDescriptionKey: "下载速度过慢，已切换源"]))
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let httpResp = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            failAndCancel(NSError(domain: "UpdateManager", code: -400,
                                  userInfo: [NSLocalizedDescriptionKey: "无效响应"]))
            return
        }
        let status = httpResp.statusCode
        guard status == 200 || status == 206 else {
            completionHandler(.cancel)
            failAndCancel(NSError(domain: "UpdateManager", code: -status,
                                  userInfo: [NSLocalizedDescriptionKey: "HTTP \(status) 错误"]))
            return
        }
        if let ct = httpResp.value(forHTTPHeaderField: "Content-Type")?.lowercased(), ct.contains("text/html") {
            completionHandler(.cancel)
            failAndCancel(NSError(domain: "UpdateManager", code: -403,
                                  userInfo: [NSLocalizedDescriptionKey: "返回网页内容，切换源"]))
            return
        }

        let shouldAppend = (resumeOffset > 0 && status == 206)
        let fm = FileManager.default
        if !shouldAppend || !fm.fileExists(atPath: partURL.path) {
            // 服务端忽略 Range 返回 200（或首次下载）→ 清空重写，绝不追加拼包
            fm.createFile(atPath: partURL.path, contents: Data(), attributes: nil)
        }

        guard let stream = OutputStream(url: partURL, append: true) else {
            completionHandler(.cancel)
            failAndCancel(NSError(domain: "UpdateManager", code: -404,
                                  userInfo: [NSLocalizedDescriptionKey: "无法写入临时文件"]))
            return
        }

        var parsedTotal: Int64 = 0
        if let cr = httpResp.value(forHTTPHeaderField: "Content-Range"),
           let slash = cr.lastIndex(of: "/") {
            parsedTotal = Int64(cr[cr.index(after: slash)...]) ?? 0
        }
        if parsedTotal <= 0 {
            let cl = Int64(httpResp.expectedContentLength)
            parsedTotal = cl > 0 ? (cl + (shouldAppend ? resumeOffset : 0)) : expectedTotal
        }

        stateLock.lock()
        handle = stream
        appendMode = shouldAppend
        totalBytes = parsedTotal
        overallReceived = shouldAppend ? resumeOffset : 0
        lastSampleBytes = overallReceived
        lastSampleAt = Date()
        lastBytesAt = Date()
        stateLock.unlock()

        stream.open()
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        stateLock.lock()
        if finished {
            stateLock.unlock()
            return
        }
        let isFirstChunk = (overallReceived == (appendMode ? resumeOffset : 0))
        let localTotal = totalBytes
        stateLock.unlock()

        if isFirstChunk, StreamingDelegate.checkHtml(data) {
            failAndCancel(NSError(domain: "UpdateManager", code: -405,
                                  userInfo: [NSLocalizedDescriptionKey: "返回网页内容而非安装包"]))
            return
        }

        guard let out = handle else { return }
        let written: Int = data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return -1 }
            return out.write(base.assumingMemoryBound(to: UInt8.self), maxLength: raw.count)
        }
        if written < 0 || written != data.count {
            failAndCancel(NSError(domain: "UpdateManager", code: -406,
                                  userInfo: [NSLocalizedDescriptionKey: "写盘失败"]))
            return
        }

        let now = Date()
        stateLock.lock()
        overallReceived += Int64(written)
        lastBytesAt = now
        let overall = overallReceived
        let shouldEmit = now.timeIntervalSince(lastUICallbackAt) >= 0.2 || overall == localTotal
        let emitBps = currentSpeedBps
        let prog: Double = localTotal > 0 ? min(1.0, Double(overall) / Double(localTotal)) : 0
        if shouldEmit { lastUICallbackAt = now }
        stateLock.unlock()

        if shouldEmit {
            onProgress(prog, overall, localTotal, emitBps)
        }
    }

    private static func checkHtml(_ data: Data) -> Bool {
        for byte in data.prefix(64) {
            if byte == 0x20 || byte == 0x09 || byte == 0x0D || byte == 0x0A { continue }
            return byte == 0x3C
        }
        return false
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error = error {
            stateLock.lock()
            let custom = recordedError
            stateLock.unlock()
            finish(error: custom ?? error)
        } else {
            finish(error: nil)
        }
    }

    private func failAndCancel(_ error: Error) {
        stateLock.lock()
        if finished || recordedError != nil {
            stateLock.unlock()
            return
        }
        recordedError = error
        stateLock.unlock()
        task?.cancel()
        finish(error: error)
    }

    private func finish(error: Error?) {
        stateLock.lock()
        if finished {
            stateLock.unlock()
            return
        }
        finished = true
        let out = handle
        handle = nil
        let t = watchdogTimer
        stateLock.unlock()

        t?.invalidate()
        if out != nil {
            out?.close()
        }
        if let error = error {
            onComplete(.failure(error))
        } else {
            onComplete(.success(()))
        }
        session?.invalidateAndCancel()
    }
}
