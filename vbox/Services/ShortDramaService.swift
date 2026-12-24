import Foundation
import SwiftUI

/// 短剧源信息
struct ShortDramaSource: Identifiable, Equatable {
    let id: String
    let name: String
    let api: String
    let categoryId: String
    let categoryName: String
    var totalCount: Int = 0
    let sourceType: SourceCategory       // .api 或 .jsSpider（JS/Python 蜘蛛统一走引擎）
    let engineKey: String?               // 蜘蛛源的引擎 key
    /// 子分类 id（CMS `type_pid == 当前 categoryId`）：父分类接口返回空时聚合子分类
    /// （对齐 Flutter `_mergeChildCategories`；如黄河资源「短剧」38 是父分类空壳）。
    var childCategoryIds: [String] = []

    static func == (lhs: ShortDramaSource, rhs: ShortDramaSource) -> Bool {
        lhs.id == rhs.id
    }
}

/// 短剧聚合数据服务 - 自动识别所有VOD源中的短剧分类
@MainActor
class ShortDramaService: ObservableObject {
    
    static let shared = ShortDramaService()
    
    @Published var shortDramaSources: [ShortDramaSource] = []
    @Published var dramas: [VodItem] = []
    @Published var isLoading = false
    @Published var currentPage = 1
    @Published var hasMore = true
    @Published var selectedSourceId: String?  // nil = 全部源
    
    private let dramaKeywords = ["短剧", "剧场", "网剧", "微短剧", "爽文短剧", "擦边短剧", "短剧大全", "竖屏剧", "小剧场", "迷你剧", "微剧", "短视频剧", "短片剧"]
    private var isInitialLoading = false
    /// 标记扫描期间收到了重新扫描请求（如 Python 引擎就绪通知），当前扫描完成后自动重扫
    private var pendingRescan = false
    
    private init() {}
    
    // MARK: - 扫描所有 VOD 源中的短剧分类
    
    func loadInitialIfNeeded(from sites: [SiteConfig], forceRescan: Bool = false) async {
        guard !isInitialLoading else {
            // 扫描进行中时收到重新扫描请求（如 Python 引擎就绪），标记待重扫
            if forceRescan { pendingRescan = true }
            return
        }
        if !forceRescan, !shortDramaSources.isEmpty, !dramas.isEmpty { return }

        isInitialLoading = true

        if forceRescan {
            currentPage = 1
            hasMore = true
            dramas = []
        }

        if forceRescan || shortDramaSources.isEmpty {
            await scanShortDramaSources(from: sites)
        }

        // scanShortDramaSources 内部会在第一个源出现时自动触发 fetchDramas
        // 这里仅在扫描未触发加载时补充（如已缓存源但无数据的情况）
        if dramas.isEmpty, !shortDramaSources.isEmpty {
            if selectedSourceId == nil {
                selectedSourceId = shortDramaSources.first?.id
            }
            await fetchDramas(refresh: true)
        }

        isInitialLoading = false

        // 扫描期间收到了重新扫描请求（如 Python 引擎延迟就绪），自动重扫一次
        if pendingRescan {
            pendingRescan = false
            await loadInitialIfNeeded(from: sites, forceRescan: true)
        }
    }

    func scanShortDramaSources(from sites: [SiteConfig]) async {
        shortDramaSources = []
        var seenSourceIds = Set<String>()

        // 收集所有 VOD API 站点
        var checkSites: [(name: String, api: String)] = []
        var seenAPIs = Set<String>()

        for site in sites {
            guard let api = site.api, !api.isEmpty else { continue }
            if api.contains("provide/vod") || api.contains("api.php") {
                guard !seenAPIs.contains(api) else { continue }
                seenAPIs.insert(api)
                checkSites.append((site.name, api))
            }
        }

        // 加上内置兜底源（受 bundleSourcesEnabled 开关控制）
        for fallback in SpiderManager.shared.allFallbackSites {
            guard !seenAPIs.contains(fallback.api) else { continue }
            seenAPIs.insert(fallback.api)
            checkSites.append(fallback)
        }

        // 收集已就绪的蜘蛛源（type:3），与 API 源并行扫描
        let spiderManager = SpiderManager.shared
        var spiderEngines: [(site: SiteConfig, engineKey: String, engine: any SpiderEngineProtocol)] = []
        for site in sites where site.type == 3 {
            let engineKey = site.key.isEmpty ? site.name : site.key
            guard let engine = spiderManager.getEngine(forKey: engineKey) else {
                print("[ShortDrama] 蜘蛛引擎未加载: \(site.name) (\(engineKey))")
                continue
            }
            if !engine.isSpiderReady {
                print("[ShortDrama] 蜘蛛引擎未就绪: \(site.name) (\(engineKey))，跳过（等待就绪通知后重扫）")
                continue
            }
            spiderEngines.append((site, engineKey, engine))
        }

        let keywords = dramaKeywords
        let maxConcurrent = 12

        isLoading = true
        defer { isLoading = false }

        // 标记是否已自动触发首批数据加载
        var hasTriggeredFirstLoad = false

        // ★ 优化: API 源和蜘蛛源在同一个 TaskGroup 中并行扫描
        // 之前: 先扫描完所有 API 源，再逐一扫描蜘蛛源（串行等待）
        // 现在: 蜘蛛源和 API 源同时开始扫描，大幅缩短总等待时间
        await withTaskGroup(of: [ShortDramaSource].self) { group in
            var running = 0

            // 添加 API 源扫描任务
            for site in checkSites {
                if running >= maxConcurrent {
                    if let batch = await group.next() {
                        appendShortDramaSources(batch, seenSourceIds: &seenSourceIds)
                        if !hasTriggeredFirstLoad, let firstSource = shortDramaSources.first {
                            hasTriggeredFirstLoad = true
                            selectedSourceId = firstSource.id
                            Task { await fetchDramas(refresh: true) }
                        }
                    }
                    running -= 1
                }

                running += 1
                group.addTask {
                    await Self.scanAPISource(site: site, dramaKeywords: keywords)
                }
            }

            // 添加蜘蛛源扫描任务（与 API 源并行）
            for (site, engineKey, engine) in spiderEngines {
                if running >= maxConcurrent {
                    if let batch = await group.next() {
                        appendShortDramaSources(batch, seenSourceIds: &seenSourceIds)
                        if !hasTriggeredFirstLoad, let firstSource = shortDramaSources.first {
                            hasTriggeredFirstLoad = true
                            selectedSourceId = firstSource.id
                            Task { await fetchDramas(refresh: true) }
                        }
                    }
                    running -= 1
                }

                running += 1
                let sourceId = "spider_\(engineKey)_shortdrama"
                if seenSourceIds.contains(sourceId) { continue }
                seenSourceIds.insert(sourceId)

                let dramaKw = self.dramaKeywords
                group.addTask {
                    await Self.scanSpiderSource(site: site, engineKey: engineKey, engine: engine, dramaKeywords: dramaKw)
                }
            }

            for await batch in group {
                appendShortDramaSources(batch, seenSourceIds: &seenSourceIds)
                if !hasTriggeredFirstLoad, let firstSource = shortDramaSources.first {
                    hasTriggeredFirstLoad = true
                    selectedSourceId = firstSource.id
                    Task { await fetchDramas(refresh: true) }
                }
            }
        }

        if !shortDramaSources.isEmpty {
            print("[ShortDrama] ✅ 识别到 \(shortDramaSources.count) 个短剧源:")
            for s in shortDramaSources {
                let typeTag = s.sourceType == .jsSpider ? "[蜘蛛]" : "[API]"
                print("  - \(typeTag) \(s.name): \(s.categoryName)(ID=\(s.categoryId)) \(s.totalCount)部")
            }
        }
    }

    // MARK: - 并行扫描单个蜘蛛源
    private nonisolated static func scanSpiderSource(
        site: SiteConfig, engineKey: String, engine: any SpiderEngineProtocol, dramaKeywords: [String]
    ) async -> [ShortDramaSource] {
        // 后台线程执行 callHomeContent，带 10 秒超时
        let scanResult: [ShortDramaSource] = await withCheckedContinuation { continuation in
            let lock = NSLock()
            var hasResumed = false

            func resumeOnce(_ result: [ShortDramaSource]) {
                lock.lock()
                if !hasResumed {
                    hasResumed = true
                    lock.unlock()
                    continuation.resume(returning: result)
                } else {
                    lock.unlock()
                }
            }

            // 超时保护 (10 秒)
            DispatchQueue.global().asyncAfter(deadline: .now() + 10) {
                resumeOnce([])
            }

            DispatchQueue.global().async {
                do {
                    let result = try engine.callHomeContent()
                    let categories = result.class ?? []
                    var batch: [ShortDramaSource] = []

                    for cat in categories {
                        let catName = cat.typeName
                        guard dramaKeywords.contains(where: { catName.contains($0) }) else { continue }

                        batch.append(ShortDramaSource(
                            id: "spider_\(engineKey)_\(cat.typeId)",
                            name: site.name,
                            api: site.api ?? "",
                            categoryId: cat.typeId,
                            categoryName: catName,
                            totalCount: 0,
                            sourceType: .jsSpider,
                            engineKey: engineKey
                        ))
                        print("[ShortDrama] 蜘蛛源发现短剧分类: \(site.name) → \(catName)(ID=\(cat.typeId))")
                    }
                    resumeOnce(batch)
                } catch {
                    print("[ShortDrama] 蜘蛛扫描失败 \(site.name): \(error.localizedDescription)")
                    resumeOnce([])
                }
            }
        }
        return scanResult
    }

    private func appendShortDramaSources(_ batch: [ShortDramaSource], seenSourceIds: inout Set<String>) {
        guard !batch.isEmpty else { return }

        var newSources: [ShortDramaSource] = []
        for source in batch {
            guard !seenSourceIds.contains(source.id) else { continue }
            seenSourceIds.insert(source.id)
            newSources.append(source)
        }
        guard !newSources.isEmpty else { return }

        shortDramaSources.append(contentsOf: newSources)
        shortDramaSources.sort { $0.name < $1.name }
    }

    private nonisolated static func scanAPISource(
        site: (name: String, api: String),
        dramaKeywords: [String]
    ) async -> [ShortDramaSource] {
        let baseAPI = site.api.hasSuffix("/") ? String(site.api.dropLast()) : site.api
        let listUrl = "\(baseAPI)?ac=list&pg=1"

        guard let url = URL(string: listUrl) else { return [] }

        do {
            let (data, _) = try await URLSession.shared.data(from: url)
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let classes = json["class"] as? [[String: Any]] else { return [] }

            var sources: [ShortDramaSource] = []
            // 先按 type_pid 归组：父分类 → 子分类 id 列表（父分类空壳时聚合子分类用）。
            var childrenByParent: [String: [String]] = [:]
            for cls in classes {
                guard let pid = Self.stringId(cls["type_pid"]), pid != "0",
                      let cid = Self.stringId(cls["type_id"]) else { continue }
                childrenByParent[pid, default: []].append(cid)
            }
            for cls in classes {
                let name = cls["type_name"] as? String ?? ""
                guard let typeId = Self.stringId(cls["type_id"]) else { continue }
                guard dramaKeywords.contains(where: { name.contains($0) }) else { continue }

                sources.append(ShortDramaSource(
                    id: "\(site.name)_\(typeId)",
                    name: site.name,
                    api: site.api,
                    categoryId: typeId,
                    categoryName: name,
                    // 顶层 total 是**站点全站影片数**（如 77672），不是该短剧分类条数 →
                    // 不再拿来充数；分类真实条数在 fetchDramas 后由 refreshTotalCounts 回填。
                    totalCount: 0,
                    sourceType: .api,
                    engineKey: nil,
                    childCategoryIds: childrenByParent[typeId] ?? []
                ))
            }
            return sources
        } catch {
            print("[ShortDrama] 扫描失败 \(site.name): \(error.localizedDescription)")
            return []
        }
    }
    
    // MARK: - 获取短剧列表（聚合所有选中源）
    
    func fetchDramas(page: Int = 1, refresh: Bool = false) async {
        let shouldReset = refresh || page <= 1
        if shouldReset {
            currentPage = 1
            hasMore = true
            dramas = []
        }
        
        isLoading = true
        defer { isLoading = false }
        
        let targets: [ShortDramaSource]
        
        if let sourceId = selectedSourceId {
            targets = shortDramaSources.filter { $0.id == sourceId }
        } else {
            targets = shortDramaSources
        }

        guard !targets.isEmpty else {
            hasMore = false
            return
        }

        var seen = Set(dramas.map { $0.vodName })
        var receivedCount = 0

        await withTaskGroup(of: [VodItem].self) { group in
            for source in targets {
                group.addTask {
                    return await self.fetchSourceDramas(source: source, page: page)
                }
            }
            
            for await items in group {
                receivedCount += items.count
                appendDramaItems(items, seenNames: &seen)
                // 让主线程有机会刷新 UI，实现"先加载先显示"的增量展示
                await Task.yield()
            }
        }
        
        hasMore = receivedCount >= targets.count * 20
        currentPage = page

        // 第一页回填真实条数（分类 total；父分类空壳 → 子分类 total 之和）。
        if page == 1 {
            await refreshTotalCounts()
        }
        
        // 拉取缺失的封面图
        fetchMissingCovers()
    }

    private func appendDramaItems(_ items: [VodItem], seenNames: inout Set<String>) {
        guard !items.isEmpty else { return }

        var newItems: [VodItem] = []
        for item in items {
            let key = item.vodName
            guard !seenNames.contains(key) else { continue }
            seenNames.insert(key)
            newItems.append(item)
        }
        guard !newItems.isEmpty else { return }

        dramas.append(contentsOf: newItems)
    }
    
    // MARK: - 封面图补全
    
    private func fetchMissingCovers() {
        let itemsToFix = dramas.enumerated().filter { $0.element.vodPic.isEmpty }
        guard !itemsToFix.isEmpty else { return }
        
        let vodIds = itemsToFix.map { $0.element.vodId }
        
        Task {
            for source in shortDramaSources {
                // 蜘蛛源跳过封面补全（homeContent/categoryContent 已返回封面；详情需走引擎）
                guard source.sourceType != .jsSpider else { continue }

                let batchSize = 30
                for batchStart in stride(from: 0, to: vodIds.count, by: batchSize) {
                    let batch = Array(vodIds[batchStart..<min(batchStart + batchSize, vodIds.count)])
                    let ids = batch.joined(separator: ",")
                    
                    let baseAPI = source.api.hasSuffix("/") ? String(source.api.dropLast()) : source.api
                    let detailUrlStr = "\(baseAPI)?ac=detail&ids=\(ids)"
                    
                    guard let url = URL(string: detailUrlStr) else { continue }
                    
                    do {
                        let (data, _) = try await URLSession.shared.data(from: url)
                        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                              let list = json["list"] as? [[String: Any]] else { continue }
                        
                        await MainActor.run {
                            for detailDict in list {
                                let vid = detailDict["vod_id"] as? String ?? "\(detailDict["vod_id"] as? Int ?? 0)"
                                let pic = self.resolveImageUrl(detailDict["vod_pic"] as? String ?? "", baseApi: source.api)
                                guard !pic.isEmpty,
                                      let idx = self.dramas.firstIndex(where: { $0.vodId == vid && $0.vodPic.isEmpty }) else { continue }
                                
                                self.dramas[idx] = VodItem(
                                    vodId: self.dramas[idx].vodId,
                                    vodName: self.dramas[idx].vodName,
                                    vodPic: pic,
                                    vodRemarks: self.dramas[idx].vodRemarks,
                                    vodYear: detailDict["vod_year"] as? String ?? self.dramas[idx].vodYear,
                                    vodArea: detailDict["vod_area"] as? String ?? self.dramas[idx].vodArea,
                                    vodDirector: detailDict["vod_director"] as? String ?? self.dramas[idx].vodDirector,
                                    vodActor: detailDict["vod_actor"] as? String ?? self.dramas[idx].vodActor,
                                    vodContent: detailDict["vod_content"] as? String ?? self.dramas[idx].vodContent,
                                    vodPlayFrom: self.dramas[idx].vodPlayFrom,
                                    vodPlayUrl: self.dramas[idx].vodPlayUrl,
                                    vodTypeName: self.dramas[idx].vodTypeName
                                )
                            }
                        }
                    } catch {
                        continue
                    }
                }
            }
        }
    }
    
    private nonisolated func resolveImageUrl(_ raw: String, baseApi: String) -> String {
        guard !raw.isEmpty else { return "" }
        if let url = URL(string: raw), url.scheme != nil { return raw }
        if raw.hasPrefix("//") { return "https:\(raw)" }
        guard let baseURL = URL(string: baseApi),
              let resolved = URL(string: raw, relativeTo: baseURL) else { return raw }
        return resolved.absoluteString
    }

    private nonisolated func fetchSourceDramas(source: ShortDramaSource, page: Int) async -> [VodItem] {
        // 蜘蛛源：通过引擎调用 categoryContent（JS/Python 都走这里）
        if source.sourceType == .jsSpider {
            guard let engineKey = source.engineKey,
                  let engine = await SpiderManager.shared.getEngine(forKey: engineKey) else {
                print("[ShortDrama] 蜘蛛引擎不可用，跳过列表: \(source.name)")
                return []
            }
            do {
                let result = try engine.callCategoryContent(tid: source.categoryId, pg: page, extend: "{}")
                guard let list = result.list, !list.isEmpty else { return [] }

                return list.map { item in
                    var vod = item
                    if vod.vodRemarks == nil || vod.vodRemarks?.isEmpty == true {
                        vod.vodRemarks = "\(source.name)"
                    }
                    if vod.vodTypeName == nil || vod.vodTypeName?.isEmpty == true {
                        vod.vodTypeName = source.categoryName
                    }
                    vod.engineKey = engineKey
                    return vod
                }
            } catch {
                print("[ShortDrama] 蜘蛛获取失败 \(source.name): \(error.localizedDescription)")
                return []
            }
        }

        // API 源：通过 HTTP 调用完整列表接口 ac=videolist
        // （ac=list 精简项不返回 vod_pic → 短剧卡封面为空一直转圈；
        //  videolist 与 list 分页一致，但多带 vod_pic/type_name/vod_year/vod_actor）。
        let api = source.api
        let baseAPI = api.hasSuffix("/") ? String(api.dropLast()) : api

        // ① 主分类（自身）列表：ac=videolist 优先（带 vod_pic），空则回退 ac=list。
        var list = await Self.fetchAPICategoryList(
            baseAPI: baseAPI, categoryId: source.categoryId, page: page
        )
        // ② 父分类空壳兜底：自身 0 条且存在 type_pid 子分类 → 逐个拉子分类同页合并
        //    （对齐 Flutter `_mergeChildCategories`；黄河资源「短剧」38 自身 total=0，
        //     数据都在 45~53 子分类里；最多聚合 8 个子类避免请求爆炸）。
        if list.isEmpty, !source.childCategoryIds.isEmpty {
            var seenIds = Set<String>()
            var merged: [[String: Any]] = []
            for childId in source.childCategoryIds.prefix(8) {
                let rows = await Self.fetchAPICategoryList(
                    baseAPI: baseAPI, categoryId: childId, page: page
                )
                for row in rows {
                    let vid = Self.stringId(row["vod_id"]) ?? UUID().uuidString
                    if seenIds.insert(vid).inserted { merged.append(row) }
                }
            }
            if !merged.isEmpty {
                print("[ShortDrama] 父分类空 → 聚合 \(source.childCategoryIds.count) 个子分类：\(source.name) \(source.categoryName) → \(merged.count) 条")
            }
            list = merged
        }

        return list.compactMap { dict -> VodItem? in
            guard let name = dict["vod_name"] as? String else { return nil }
            let vid = dict["vod_id"] as? String ?? "\(dict["vod_id"] as? Int ?? 0)"
            let remarks = dict["vod_remarks"] as? String ?? ""
            return VodItem(
                vodId: vid,
                vodName: name,
                vodPic: resolveImageUrl(dict["vod_pic"] as? String ?? "", baseApi: api),
                vodRemarks: "\(source.name) · \(remarks)".trimmingCharacters(in: CharacterSet(charactersIn: "· ")),
                vodYear: dict["vod_year"] as? String,
                vodArea: dict["vod_area"] as? String,
                vodDirector: dict["vod_director"] as? String,
                vodActor: dict["vod_actor"] as? String,
                vodContent: dict["vod_content"] as? String,
                vodPlayFrom: dict["vod_play_from"] as? String,
                vodPlayUrl: dict["vod_play_url"] as? String,
                vodTypeName: (dict["type_name"] as? String) ?? (dict["vod_type"] as? String) ?? source.categoryName
            )
        }
    }

    // MARK: - 短剧分类取数辅助（子分类聚合 / 真实条数）

    /// 取 CMS 分类某页原始条目：`ac=videolist`（带封面）优先，空/失败回退 `ac=list`。
    private nonisolated static func fetchAPICategoryList(
        baseAPI: String, categoryId: String, page: Int
    ) async -> [[String: Any]] {
        for ac in ["videolist", "list"] {
            guard let url = URL(string: "\(baseAPI)?ac=\(ac)&t=\(categoryId)&pg=\(page)") else { continue }
            if let resp = try? await URLSession.shared.data(from: url),
               let json = try? JSONSerialization.jsonObject(with: resp.0) as? [String: Any],
               let list = json["list"] as? [[String: Any]], !list.isEmpty {
                return list
            }
        }
        return []
    }

    /// 取 CMS 分类真实条数（`ac=list&t=分类` 的 total）。
    private nonisolated static func fetchCategoryTotal(
        baseAPI: String, categoryId: String
    ) async -> Int {
        guard let url = URL(string: "\(baseAPI)?ac=list&t=\(categoryId)&pg=1") else { return 0 }
        guard let resp = try? await URLSession.shared.data(from: url),
              let json = try? JSONSerialization.jsonObject(with: resp.0) as? [String: Any] else { return 0 }
        if let n = json["total"] as? Int { return n }
        if let s = json["total"] as? String, let n = Int(s) { return n }
        return 0
    }

    /// 容错取 id/total（String 或 Int）。
    private nonisolated static func stringId(_ v: Any?) -> String? {
        if let s = v as? String { return s.isEmpty ? nil : s }
        if let i = v as? Int { return "\(i)" }
        if let n = v as? NSNumber { return n.stringValue }
        return nil
    }

    /// 回填短剧源真实条数：当前选中源（或全部源）用分类 total；
    /// 父分类空壳（自身 0）→ 累加子分类 total（最多 8 个）。
    private func refreshTotalCounts() async {
        let indices: [Int]
        if let sid = selectedSourceId {
            indices = shortDramaSources.indices.filter { shortDramaSources[$0].id == sid }
        } else {
            indices = Array(shortDramaSources.indices)
        }
        let apiSources = indices.filter { shortDramaSources[$0].sourceType != .jsSpider }
        guard !apiSources.isEmpty else { return }
        let snapshot = apiSources.map { shortDramaSources[$0] }
        var totals: [String: Int] = [:]
        await withTaskGroup(of: (String, Int).self) { group in
            for s in snapshot {
                let baseAPI = s.api.hasSuffix("/") ? String(s.api.dropLast()) : s.api
                group.addTask {
                    var total = await Self.fetchCategoryTotal(baseAPI: baseAPI, categoryId: s.categoryId)
                    if total == 0, !s.childCategoryIds.isEmpty {
                        var sum = 0
                        for cid in s.childCategoryIds.prefix(8) {
                            sum += await Self.fetchCategoryTotal(baseAPI: baseAPI, categoryId: cid)
                        }
                        total = sum
                    }
                    return (s.id, total)
                }
            }
            for await (id, total) in group { totals[id] = total }
        }
        for i in shortDramaSources.indices {
            if let n = totals[shortDramaSources[i].id] {
                shortDramaSources[i].totalCount = n
            }
        }
    }
    
    // MARK: - 猜你喜欢（详情页推荐）

    /// 供详情页「猜你喜欢」取某短剧源分类一页条目（同源 + 跨源复用）。
    /// 传 `source` 为该短剧源（含蜘蛛/API），内部与列表加载同一实现。
    ///
    /// 兜底补封面：API 源若个别条目仍缺 `vod_pic`（老 CMS videolist 也给空），
    /// 用 `ac=detail&ids=` 一次批量取完整条目回填封面，否则卡片会一直转圈。
    func fetchDramasForRecommend(source: ShortDramaSource, page: Int = 1) async -> [VodItem] {
        let items = await fetchSourceDramas(source: source, page: page)
        let missing = items.filter { $0.vodPic.isEmpty }
        guard !missing.isEmpty, source.sourceType != .jsSpider else { return items }
        let api = source.api
        let baseAPI = api.hasSuffix("/") ? String(api.dropLast()) : api
        let ids = missing.prefix(30).map { $0.vodId }.joined(separator: ",")
        guard let url = URL(string: "\(baseAPI)?ac=detail&ids=\(ids)") else { return items }
        var coverById: [String: String] = [:]
        if let resp = try? await URLSession.shared.data(from: url),
           let json = try? JSONSerialization.jsonObject(with: resp.0) as? [String: Any],
           let list = json["list"] as? [[String: Any]] {
            for d in list {
                let vid = d["vod_id"] as? String ?? "\(d["vod_id"] as? Int ?? 0)"
                let pic = resolveImageUrl(d["vod_pic"] as? String ?? "", baseApi: api)
                if !pic.isEmpty { coverById[vid] = pic }
            }
        }
        guard !coverById.isEmpty else { return items }
        return items.map { item in
            guard item.vodPic.isEmpty, let pic = coverById[item.vodId] else { return item }
            var x = item
            x.vodPic = pic
            return x
        }
    }

    // MARK: - 搜索短剧

    func search(keyword: String) async -> [VodItem] {
        var allItems: [VodItem] = []

        let targets: [ShortDramaSource]
        if let sourceId = selectedSourceId {
            targets = shortDramaSources.filter { $0.id == sourceId }
        } else {
            targets = shortDramaSources
        }

        for source in targets {
            if source.sourceType == .jsSpider {
                guard let engineKey = source.engineKey,
                      let engine = SpiderManager.shared.getEngine(forKey: engineKey) else {
                    print("[ShortDrama] 蜘蛛引擎不可用，跳过搜索: \(source.name)")
                    continue
                }
                // ★ 修复: 在后台线程执行 callSearchContent, 带超时保护
                // 原实现: 同步调用 engine.callSearchContent() → Python 脚本网络请求阻塞主线程
                let searchResult: [VodItem] = await withCheckedContinuation { continuation in
                    let lock = NSLock()
                    var hasResumed = false

                    func resumeOnce(_ result: [VodItem]) {
                        lock.lock()
                        if !hasResumed {
                            hasResumed = true
                            lock.unlock()
                            continuation.resume(returning: result)
                        } else {
                            lock.unlock()
                        }
                    }

                    // 超时保护 (15 秒)
                    DispatchQueue.global().asyncAfter(deadline: .now() + 15) {
                        resumeOnce([])
                    }

                    // 实际执行 (后台线程)
                    DispatchQueue.global().async {
                        do {
                            let result = try engine.callSearchContent(keyword: keyword, pg: 1)
                            let items = (result.list ?? []).map { item -> VodItem in
                                var vod = item
                                if vod.vodRemarks == nil || vod.vodRemarks?.isEmpty == true {
                                    vod.vodRemarks = source.name
                                }
                                vod.engineKey = engineKey
                                return vod
                            }
                            resumeOnce(items)
                        } catch {
                            print("[ShortDrama] 蜘蛛搜索失败 \(source.name): \(error.localizedDescription)")
                            resumeOnce([])
                        }
                    }
                }
                allItems.append(contentsOf: searchResult)
                continue
            }

            let encoded = keyword.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? keyword
            let baseAPI = source.api.hasSuffix("/") ? String(source.api.dropLast()) : source.api
            let searchUrlStr = "\(baseAPI)?ac=videolist&wd=\(encoded)"
            
            guard let url = URL(string: searchUrlStr) else { continue }
            
            do {
                let (data, _) = try await URLSession.shared.data(from: url)
                guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let list = json["list"] as? [[String: Any]] else { continue }
                
                let items = list.compactMap { dict -> VodItem? in
                    guard let name = dict["vod_name"] as? String else { return nil }
                    let vid = dict["vod_id"] as? String ?? "\(dict["vod_id"] as? Int ?? 0)"
                    return VodItem(
                        vodId: vid,
                        vodName: name,
                        vodPic: resolveImageUrl(dict["vod_pic"] as? String ?? "", baseApi: source.api),
                        vodRemarks: "\(source.name) · \(dict["vod_remarks"] as? String ?? "")".trimmingCharacters(in: CharacterSet(charactersIn: "· ")),
                        vodYear: dict["vod_year"] as? String,
                        vodContent: dict["vod_content"] as? String,
                        vodPlayFrom: dict["vod_play_from"] as? String,
                        vodPlayUrl: dict["vod_play_url"] as? String,
                        vodTypeName: (dict["type_name"] as? String) ?? (dict["vod_type"] as? String)
                    )
                }
                allItems.append(contentsOf: items)
            } catch {
                print("[ShortDrama] 搜索失败 \(source.name): \(error.localizedDescription)")
            }
        }
        
        return allItems
    }
    
    // MARK: - 获取短剧详情（播放地址）
    
    func fetchDetail(vodId: String, api: String, engineKey: String? = nil) async -> VodItem? {
        if let engineKey {
            return await SpiderManager.shared.getDetail(ids: vodId, engineKey: engineKey)
        }

        let baseAPI = api.hasSuffix("/") ? String(api.dropLast()) : api
        let detailUrlStr = "\(baseAPI)?ac=detail&ids=\(vodId)"
        
        guard let url = URL(string: detailUrlStr) else { return nil }
        
        do {
            let (data, _) = try await URLSession.shared.data(from: url)
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let list = json["list"] as? [[String: Any]],
                  let first = list.first else { return nil }
            
            let vid = first["vod_id"] as? String ?? "\(first["vod_id"] as? Int ?? 0)"
            return VodItem(
                vodId: vid,
                vodName: first["vod_name"] as? String ?? "",
                vodPic: resolveImageUrl(first["vod_pic"] as? String ?? "", baseApi: api),
                vodRemarks: first["vod_remarks"] as? String,
                vodYear: first["vod_year"] as? String,
                vodContent: first["vod_content"] as? String,
                vodPlayFrom: first["vod_play_from"] as? String,
                vodPlayUrl: first["vod_play_url"] as? String,
                vodTypeName: (first["type_name"] as? String) ?? (first["vod_type"] as? String)
            )
        } catch {
            print("[ShortDrama] 详情获取失败: \(error.localizedDescription)")
            return nil
        }
    }
}

// MARK: - 短剧详情「猜你喜欢」推荐算法（纯函数，与 Flutter `ShortDramaRecommend` 同口径）

/// 短剧推荐打分 / 去重 / 抽样（纯函数）。
enum ShortDramaRecommend {
    /// 每批展示数量（3 列 × 2 行 = 6）。
    static let batchSize = 6

    /// 泛化短剧类型词（命中即视为「短剧泛型」，不参与具体类型加分）。
    static let genericTypes: Set<String> = [
        "短剧", "微短剧", "爽文短剧", "擦边短剧", "短剧大全", "竖屏剧",
        "小剧场", "迷你剧", "微剧", "短视频剧", "短片剧", "网剧", "剧场"
    ]

    private static func norm(_ s: String?) -> String {
        (s ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// 是否为泛化短剧类型（空串 / 泛词）。
    static func isGenericType(_ type: String?) -> Bool {
        let t = norm(type)
        if t.isEmpty { return true }
        return genericTypes.contains { $0.lowercased() == t }
    }

    /// 当前短剧类型（详情 > 列表 > 源分类名兜底）。
    static func currentType(detail: VodItem?, drama: VodItem, sourceCategoryName: String?) -> String? {
        if norm(detail?.vodTypeName).isEmpty == false { return detail?.vodTypeName }
        if norm(drama.vodTypeName).isEmpty == false { return drama.vodTypeName }
        if norm(sourceCategoryName).isEmpty == false { return sourceCategoryName }
        return nil
    }

    /// 候选打分（类型同名/包含最高、地区、年份、演员交集、标题公共子串）。
    static func score(current: VodItem, candidate: VodItem, currentType: String?) -> Int {
        var s = 0
        let ct = norm(currentType)
        let candType = norm(candidate.vodTypeName)
        if !isGenericType(currentType) && !isGenericType(candidate.vodTypeName) {
            if ct == candType {
                s += 6
            } else if candType.contains(ct) || ct.contains(candType) {
                s += 4
            }
        }
        if !norm(current.vodArea).isEmpty && norm(current.vodArea) == norm(candidate.vodArea) { s += 2 }
        if !norm(current.vodYear).isEmpty && norm(current.vodYear) == norm(candidate.vodYear) { s += 2 }
        let curActors = actors(current.vodActor)
        if !curActors.isEmpty {
            let candActors = actors(candidate.vodActor)
            if !candActors.isEmpty && !curActors.isDisjoint(with: candActors) { s += 3 }
        }
        if hasCommonSubstring(current.vodName, candidate.vodName, minLen: 2) { s += 1 }
        return s
    }

    private static func actors(_ raw: String?) -> Set<String> {
        let s = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty { return [] }
        let parts = s.components(separatedBy: CharacterSet(charactersIn: ",，、/ "))
        return Set(parts.map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.filter { !$0.isEmpty })
    }

    private static func hasCommonSubstring(_ a: String, _ b: String, minLen: Int) -> Bool {
        let x = Array(a.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
        let y = Array(b.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
        if x.count < minLen || y.count < minLen { return false }
        let yStr = String(y)
        for i in 0...(x.count - minLen) {
            if yStr.contains(String(x[i..<(i + minLen)])) { return true }
        }
        return false
    }

    /// 过滤 + 去重 + 打分排序（排除自身；同分随机）。
    static func rank(current: VodItem, candidates: [VodItem], currentType: String?) -> [VodItem] {
        var seenIds = Set<String>()
        let selfName = norm(current.vodName)
        var filtered: [VodItem] = []
        for c in candidates {
            if c.vodId == current.vodId { continue }
            if !selfName.isEmpty && norm(c.vodName) == selfName { continue }
            if c.vodName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { continue }
            if !seenIds.insert(c.vodId).inserted { continue }
            filtered.append(c)
        }
        let scored = filtered.map { (item: $0, s: score(current: current, candidate: $0, currentType: currentType)) }
        // 同分随机：先打乱再按分数稳定排序。
        let shuffled = scored.shuffled()
        let sorted = shuffled.sorted { $0.s > $1.s }
        return sorted.map { $0.item }
    }

    /// 从候选池随机抽一批（优先避开上一批展示过的；不足时用其余补满）。
    static func pick(ranked: [VodItem], count: Int = batchSize, excludeIds: Set<String> = []) -> [VodItem] {
        if ranked.isEmpty { return [] }
        let fresh = ranked.filter { !excludeIds.contains($0.vodId) }.shuffled()
        let rest = ranked.filter { excludeIds.contains($0.vodId) }.shuffled()
        return Array((fresh + rest).prefix(count))
    }
}
