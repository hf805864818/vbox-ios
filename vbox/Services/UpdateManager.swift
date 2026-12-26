import Foundation
import SwiftUI
import UIKit
import CryptoKit

/// 自动更新管理器 — 检查GitHub Releases版本更新，支持APP内下载安装
///
/// 2026-12 下载链优化版（P0，URLSession.shared.bytes(for:) 逐字节流式落盘 → 真断点续传）：
/// 1. 候选池换成实测可用的 gh-proxy.com / gh-proxy.org / ghproxy.net（慢备胎）+ 直连 GitHub，
///    剔除解析失败的 ghfast.top；成功后记住本次会话最快源（下次优先）。
/// 2. 版本检查 API 直连失败自动回退加速代理拉 JSON。
/// 3. 改用 `.part` 临时文件（文件名带版本号）：切源/失败后已落盘字节保留，下个源带
///    Range `bytes=<.part大小>-` 续传——服务端回 206 才追加；回 200 清空重写（防拼包损坏）。
/// 4. 严格校验响应：非 200/206、Content-Type 为 text/html 直接判失败切下一源
///    （不再把 429 文本/HTML 网页当 IPA 显示“下载完成”）。
/// 5. 去掉 120s 总时长硬顶（改 3600s），慢速阈值 10KB/s 持续 12s 切源（带真续传）。
/// 6. 下完用 CryptoKit SHA256 对比 GitHub `digest`，坏包删掉换源重下。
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

        var hosts = Self.proxyHosts
        if let pref = Self.sessionPreferredHost {
            var ordered: [(name: String, host: String)] = []
            for h in hosts where h.host == pref {
                ordered.append(h)
            }
            for h in hosts where h.host != pref {
                ordered.append(h)
            }
            if !ordered.isEmpty {
                hosts = ordered
            }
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

    /// 真流式下载单个源：边收字节边写 `.part` 文件（期间失败/切源时已落盘字节保留，供下一源 Range 续传）
    /// - Returns: 本次新写入的字节数
    private func streamDownload(from url: URL, to destination: URL, resumeeOffset: Int64) async throws -> Int64 {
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
                    if speed < 10240 && received > startedWith {
                        if slowStart == nil {
                            slowStart = now
                        } else if now.timeIntervalSince(slowStart!) >= 12 {
                            print("[UpdateManager] 速度过慢(\(String(format: "%.0f", speed / 1024))KB/s)持续 12 秒，切换源（已落盘保留）")
                            throw NSError(domain: "UpdateManager", code: -409,
                                userInfo: [NSLocalizedDescriptionKey: "下载速度过慢，切换源"])
                        }
                    } else {
                        slowStart = nil
                    }
                }
            }

            if !buffer.isEmpty {
                fileHandle.write(buffer)
                buffer.removeAll(keepingCapacity: true)
            }
            try? fileHandle.close()
        } catch {
            // 异常/取消：把缓冲区里已收到的字节也落盘（续传不丢已下部分）
            if !buffer.isEmpty {
                fileHandle.write(buffer)
                buffer.removeAll(keepingCapacity: true)
            }
            try? fileHandle.close()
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

    /// 执行实际下载（加速代理池 + 直连兜底，`.part` 断点续传，SHA-256 校验）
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

        let candidates = buildCandidateURLs(githubURLString: url.absoluteString)
        print("[UpdateManager] 下载候选 \(candidates.count) 个（可用代理池 + 直连兜底）")

        var idx = 0
        for candidate in candidates {
            if Task.isCancelled { break }
            let label = candidate.label
            let downloadURL = candidate.url
            let host = hostPrefix(of: downloadURL)

            downloadSourceLabel = label
            downloadStatusHint = idx == 0 ? "" : "已切换加速源（断点续传）…"
            lastStatusCode = 0

            let resumeOffset: Int64 = fileSize(atPath: destinationURL.path)
            let resumeLabel = resumeOffset > 0 ? " [续传: \(String(format: "%.1f", Double(resumeOffset)/1048576))MB]" : ""
            print("[UpdateManager] 下载尝试 #\(idx + 1): \(label) \(downloadURL.host ?? "")\(resumeLabel)")
            idx += 1

            do {
                let newBytes = try await streamDownload(from: downloadURL, to: destinationURL, resumeeOffset: resumeOffset)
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

                downloadProgress = 1.0
                downloadedIPAPath = finalURL
                downloadStatusHint = ""
                downloadSpeedText = ""
                isDownloading = false
                print("[UpdateManager] IPA 下载完成: \(finalURL.path)")
                return
            } catch {
                if Task.isCancelled { break }
                let offile = fileSize(atPath: destinationURL.path)
                print("[UpdateManager] #\(idx) 下载源失败(\(label)): \(error.localizedDescription)，已落盘: \(String(format: "%.1f", Double(offile)/1048576))MB，状态码: \(lastStatusCode)")
            }
        }

        // 全部失败：保留当前版本 .part，方便下次再点更新时断续传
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
