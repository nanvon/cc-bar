import Foundation
import Observation
import os

/// LiteLLM / models.dev 远端价格目录：内存快照 + 磁盘缓存 + 后台刷新（stale-while-revalidate）。
///
/// 用锁保护的普通 class（不用 `actor`）：`rate(for:app:speed:)` 必须保持同步调用，因为它被 `Pricing.cost()`
/// 同步调用，而 `Pricing.cost()` 又被两个 JSONL Scanner 同步调用——接远端价格目录不应该把整条
/// 计价链路改成 async。刷新（网络 I/O）本身仍然是 `Task.detached` 里的 async 工作，只是读侧保持同步。
nonisolated final class PricingCatalogStore: @unchecked Sendable {
    static let shared = PricingCatalogStore()

    /// `active` 是当前扫描可读取的冻结价格快照；后台刷新只更新 `pending`，由下一次
    /// 扫描开始时统一提交，避免同一批 JSONL 前后读到不同价格。
    private struct CatalogState {
        var active: PricingCatalogCachePayload
        var pending: PricingCatalogCachePayload?
    }

    private enum Source: Sendable {
        case liteLLM
        case modelsDev

        func state(in payload: PricingCatalogCachePayload) -> PricingSourceState {
            switch self {
            case .liteLLM: payload.liteLLM
            case .modelsDev: payload.modelsDev
            }
        }

        func update(
            _ payload: inout PricingCatalogCachePayload,
            _ body: (inout PricingSourceState) -> Void
        ) {
            switch self {
            case .liteLLM: body(&payload.liteLLM)
            case .modelsDev: body(&payload.modelsDev)
            }
        }
    }

    private let refreshInterval: TimeInterval = 24 * 3600
    private let failureRetryInterval: TimeInterval = 30 * 60
    private let missingRefreshInterval: TimeInterval = 30 * 60
    private let suspiciousShrinkMinimumExistingCount = 20
    private let missingRefreshRetention: TimeInterval = 7 * 24 * 3600

    private let state: OSAllocatedUnfairLock<CatalogState>
    private let refreshRunning = OSAllocatedUnfairLock(initialState: false)

    private static let liteLLMURL = URL(
        string: "https://raw.githubusercontent.com/BerriAI/litellm/main/model_prices_and_context_window.json"
    )!
    private static let modelsDevURL = URL(string: "https://models.dev/api.json")!

    private init() {
        state = OSAllocatedUnfairLock(initialState: CatalogState(active: AppRuntime.isRunningUnitTests ? PricingCatalogCachePayload() : PricingCatalogCache.load()))
    }

    /// 快速同步读取，零 I/O，不阻塞调用方。Standard 沿用 LiteLLM 优先；
    /// Fast 统一 models.dev 优先（其官方 provider 的显式 fast mode 已核对），LiteLLM Priority 只兜底。
    func rate(for normalizedKey: String, app: UsageApp, speed: UsageSpeed) -> ModelPrice? {
        state.withLock { catalog in
            switch speed {
            case .standard:
                return catalog.active.liteLLM.standardRates[normalizedKey]
                    ?? catalog.active.modelsDev.standardRates[normalizedKey]
            case .fast:
                switch app {
                case .codex:
                    return catalog.active.modelsDev.codexFastRates[normalizedKey]
                        ?? catalog.active.liteLLM.codexFastRates[normalizedKey]
                case .claude:
                    return catalog.active.modelsDev.claudeFastRates[normalizedKey]
                        ?? catalog.active.liteLLM.claudeFastRates[normalizedKey]
                case .cursor:
                    return nil
                case .pi:
                    return nil
                case .opencode:
                    return nil
                case .dsh:
                    // DSH 没有 Fast 档位概念。
                    return nil
                case .antigravity:
                    return nil
                }
            case .unknown:
                return nil
            }
        }
    }

    /// 扫描开始前提交已完成刷新的目录。扫描进行中产生的新目录继续留在 pending，
    /// 留给下一次扫描使用，保证 `Pricing.cost()` 和最终 fingerprint 读取同一份价格表。
    @discardableResult
    func commitPending() -> Bool {
        state.withLock { catalog -> Bool in
            guard let pending = catalog.pending else { return false }
            catalog.active = pending
            catalog.pending = nil
            return true
        }
    }

    /// App 启动、以及每次用量扫描开始时调用。非阻塞：内部判断是否到期，真正到期才会
    /// 发起网络请求；已有刷新在跑则直接返回，不重复起任务。
    func refreshIfNeeded() {
        #if DEBUG
        if testOverridesStorage.withLock({ $0.networkDisabled }) { return }
        #endif
        let now = Date()
        let due = state.withLock { catalog in
            let payload = catalog.pending ?? catalog.active
            return isDue(payload.liteLLM, now: now) || isDue(payload.modelsDev, now: now)
        }
        guard due else { return }

        guard beginRefresh() else { return }

        Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            _ = await self.performRefresh(force: false)
            self.refreshRunning.withLock { $0 = false }
        }
    }

    /// 供「模型」页使用：按现有到期 / 退避规则决定是否刷新，并等到本次刷新结束。
    /// 页面需要刷新后的目录，不能像扫描链路那样只发起不等待；复用同一套
    /// `refreshIfNeeded` 判断，避免页面自己再写一份 24 小时 / 失败退避逻辑。
    ///
    /// 例外：从旧版本升上来的缓存只有计价 rates、没有 provider 目录，此时即使没到
    /// 24 小时也要补拉一次，否则页面会一直空着。
    ///
    /// 两个细节：
    /// - 补拉期间**不绕过 429 退避**：`refreshSource` 仍会检查 `failedAt`，
    ///   被限流后切 provider 不会立刻重试（`AGENTS.md` 要求）。
    /// - 补拉时忽略 ETag。目录为空说明这份缓存里没有展示数据，收到 304 只会
    ///   把「空目录」标成新鲜，永远补不上。
    func refreshIfNeededAndWait() async {
        let missingCatalogs = state.withLock { catalog in
            (catalog.pending ?? catalog.active).modelsDev.providerCatalogs.isEmpty
        }
        if missingCatalogs {
            _ = await forceRefreshModelsDevCatalog(ignoresETag: true)
        } else {
            refreshIfNeeded()
            await waitForRefreshCompletion()
        }
    }

    /// 「模型」页刷新：只刷 models.dev 源（展示目录来自它），不连带重下 LiteLLM ——
    /// 那份只服务计价，切一次页面没必要一起重拉。
    ///
    /// - Parameters:
    ///   - ignoresETag: 目录为空时传 true。空目录配 304 会一直补不上展示数据。
    ///   - isManual: 用户点「刷新 / 重试」传 true，自动触发（切 provider、升级补拉）传 false。
    ///     手动刷新不受普通失败冷却限制，但**仍然遵守 429 退避**——这与
    ///     `QuotaRefreshGate` 的既有语义一致，也是 `AGENTS.md` 的硬要求。
    func forceRefreshModelsDevCatalog(
        ignoresETag: Bool = false,
        isManual: Bool = false
    ) async -> Bool {
        #if DEBUG
        if testOverridesStorage.withLock({ $0.networkDisabled }) { return false }
        #endif
        if isModelsDevRateLimited() { return false }
        if !isManual, isModelsDevInFailureCooldown() { return false }
        while !beginRefresh() {
            await waitForRefreshCompletion()
        }
        let succeeded = await refreshSource(
            url: Self.modelsDevURL,
            source: .modelsDev,
            force: true,
            ignoresETag: ignoresETag,
            decode: ModelsDevPricingDecoder.decode
        )
        refreshRunning.withLock { $0 = false }
        return succeeded
    }

    /// 是否处于 429 退避期内。任何入口都必须检查。
    private func isModelsDevRateLimited(now: Date = Date()) -> Bool {
        state.withLock { catalog in
            let source = (catalog.pending ?? catalog.active).modelsDev
            guard let backoffUntil = source.backoffUntil else { return false }
            return backoffUntil > now
        }
    }

    /// 普通失败冷却（非 429）。自动刷新遵守，手动刷新可越过。
    private func isModelsDevInFailureCooldown(now: Date = Date()) -> Bool {
        state.withLock { catalog in
            let source = (catalog.pending ?? catalog.active).modelsDev
            guard let failedAt = source.failedAt else { return false }
            return now.timeIntervalSince(failedAt) < failureRetryInterval
        }
    }

    /// 展示目录的最新快照（pending 优先）。只读，不提交扫描边界。
    func catalogSnapshot() -> (catalogs: [String: ProviderCatalog], fetchedAt: Date?) {
        state.withLock { catalog in
            let payload = catalog.pending ?? catalog.active
            return (payload.modelsDev.providerCatalogs, payload.modelsDev.fetchedAt)
        }
    }

    #if DEBUG
    /// 单元测试只重置内存价格，不读取或写入用户价格缓存。
    func resetCatalogForTesting() {
        disableNetworkForTesting()
        installCatalogForTesting(PricingCatalogCachePayload())
    }

    /// 单元测试隔离：只改内存态，不碰用户磁盘缓存，也不发网络请求。
    func installCatalogForTesting(_ payload: PricingCatalogCachePayload) {
        state.withLock {
            $0 = CatalogState(active: payload, pending: nil)
        }
    }

    /// 单元测试隔离：关闭所有网络刷新，避免单测打真实价格源。
    func disableNetworkForTesting() {
        testOverridesStorage.withLock { $0.networkDisabled = true }
    }

    /// 单元测试隔离：`refreshForMissing` 的替身；nil 恢复真实逻辑。
    func setMissingRefreshHandlerForTesting(
        _ handler: (@Sendable (Set<PricingUsageKey>) async -> Bool)?
    ) {
        testOverridesStorage.withLock { $0.missingRefreshHandler = handler }
    }

    private struct TestOverrides: Sendable {
        var networkDisabled = false
        var missingRefreshHandler: (@Sendable (Set<PricingUsageKey>) async -> Bool)?
    }

    private var testOverridesStorage: OSAllocatedUnfairLock<TestOverrides> {
        Self.overrides
    }

    private static let overrides = OSAllocatedUnfairLock(initialState: TestOverrides())
    #endif

    /// 用户手动更新：绕过 24 小时与失败退避。若常规刷新正在进行，等它完成后再强制刷新，
    /// 避免只复用「其中一个源到期」的常规结果而漏掉另一个源。
    func forceRefresh() async -> Bool {
        #if DEBUG
        if testOverridesStorage.withLock({ $0.networkDisabled }) { return false }
        #endif
        while !beginRefresh() {
            await waitForRefreshCompletion()
        }
        let succeeded = await performRefresh(force: true)
        refreshRunning.withLock { $0 = false }
        return succeeded
    }

    /// 扫描发现缺价时触发。每个 app/model/speed 持久化冷却，避免上游尚未收录时反复下载：
    /// 手动重算用默认 30 分钟，后台自动补价传 24 小时。
    func refreshForMissing(_ keys: Set<PricingUsageKey>, minimumInterval: TimeInterval? = nil) async -> Bool {
        #if DEBUG
        if let handler = testOverridesStorage.withLock({ $0.missingRefreshHandler }) {
            return await handler(keys)
        }
        if testOverridesStorage.withLock({ $0.networkDisabled }) { return false }
        #endif
        let now = Date()
        let interval = minimumInterval ?? missingRefreshInterval
        let eligible = state.withLock { catalog -> Bool in
            var payload = catalog.pending ?? catalog.active
            payload.missingRefreshAttempts = payload.missingRefreshAttempts.filter {
                now.timeIntervalSince($0.value) < missingRefreshRetention
            }
            let dueKeys = keys.filter { key in
                guard let attemptedAt = payload.missingRefreshAttempts[key.persistedKey] else { return true }
                return now.timeIntervalSince(attemptedAt) >= interval
            }
            guard !dueKeys.isEmpty else { return false }
            for key in dueKeys {
                payload.missingRefreshAttempts[key.persistedKey] = now
            }
            catalog.pending = payload
            return true
        }
        guard eligible else { return false }
        persist()
        return await forceRefresh()
    }

    private func beginRefresh() -> Bool {
        refreshRunning.withLock { running -> Bool in
            if running { return false }
            running = true
            return true
        }
    }

    private func waitForRefreshCompletion() async {
        while refreshRunning.withLock({ $0 }) {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    private func isDue(_ source: PricingSourceState, now: Date) -> Bool {
        if let failedAt = source.failedAt, now.timeIntervalSince(failedAt) < failureRetryInterval {
            return false
        }
        guard let fetchedAt = source.fetchedAt else { return true }
        return now.timeIntervalSince(fetchedAt) >= refreshInterval
    }

    private func performRefresh(force: Bool) async -> Bool {
        let liteLLM = await refreshSource(
            url: Self.liteLLMURL,
            source: .liteLLM,
            force: force,
            decode: LiteLLMPricingDecoder.decode
        )
        let modelsDev = await refreshSource(
            url: Self.modelsDevURL,
            source: .modelsDev,
            force: force,
            decode: ModelsDevPricingDecoder.decode
        )
        return liteLLM || modelsDev
    }

    private func refreshSource(
        url: URL,
        source: Source,
        force: Bool,
        ignoresETag: Bool = false,
        decode: @Sendable (Data) throws -> DecodedPricingRates
    ) async -> Bool {
        let now = Date()
        let (due, previousSource) = state.withLock { catalog -> (Bool, PricingSourceState) in
            let payload = catalog.pending ?? catalog.active
            let sourceState = source.state(in: payload)
            return (force || isDue(sourceState, now: now), sourceState)
        }
        guard due else { return false }

        let etag = ignoresETag ? nil : previousSource.etag
        switch await PricingCatalogClient.fetch(url: url, etag: etag) {
        case .success(.notModified):
            mutatePending { payload in
                source.update(&payload) {
                    $0.fetchedAt = now
                    $0.failedAt = nil
                    $0.backoffUntil = nil
                }
            }
            persist()
            return true

        case .success(.updated(let data, let newEtag)):
            do {
                // 解码即校验；结果为空也会被 decode 抛出（emptyFeed），一并走 catch。
                let rates = try decode(data)
                guard !isSuspiciousShrink(rates.standard, comparedTo: previousSource.standardRates) else {
                    // 可疑的部分目录不能覆盖旧数据。清掉 ETag，确保退避后是一次完整拉取，
                    // 而不是对这份可疑内容收到 304 后把旧 Standard rates 误标为新鲜。
                    mutatePending { payload in
                        source.update(&payload) {
                            $0.etag = nil
                            $0.failedAt = now
                        }
                    }
                    persist()
                    AppLog.warn(.pricing, """
                        suspicious shrink, kept old cache: \(url.lastPathComponent) \
                        old=\(previousSource.standardRates.count) new=\(rates.standard.count)
                        """)
                    return false
                }
                mutatePending { payload in
                    source.update(&payload) {
                        $0.standardRates = rates.standard
                        // Fast 支持可能下线，但历史日志仍需按最后可靠价格计费；新增/改价覆盖，缺失不删除。
                        $0.codexFastRates.merge(rates.codexFast) { _, new in new }
                        $0.claudeFastRates.merge(rates.claudeFast) { _, new in new }
                        // 目录是展示用的完整快照，直接替换：上游下线的模型不应该继续留在页面上。
                        if !rates.providerCatalogs.isEmpty {
                            $0.providerCatalogs = rates.providerCatalogs
                        }
                        $0.etag = newEtag
                        $0.fetchedAt = now
                        $0.failedAt = nil
                        $0.backoffUntil = nil
                    }
                }
                persist()
                return true
            } catch {
                // 远端请求成功不等于价格正确：解析失败/结果为空一律保留旧缓存，只记退避时间戳。
                mutatePending { payload in
                    source.update(&payload) {
                        $0.etag = nil
                        $0.failedAt = now
                    }
                }
                persist()
                AppLog.warn(.pricing, "decode failed, kept old cache: \(url.lastPathComponent) \(Redact.error(error))")
                return false
            }

        case .failure(let err):
            // 页面切走会让 `.task` 被取消，`URLSession` 把取消报成 transport 失败。
            // 这不是网络故障，记进 `failedAt` 会让下一次进页面被 30 分钟冷却挡住，
            // 表现成「刚打开就报错、再打开就转圈」。只记日志，不动退避状态。
            if Task.isCancelled {
                AppLog.info(.pricing, "fetch cancelled, keeping cache: \(url.lastPathComponent)")
                return false
            }
            mutatePending { payload in
                source.update(&payload) {
                    $0.failedAt = now
                    if case .http(429) = err {
                        $0.backoffUntil = now.addingTimeInterval(self.failureRetryInterval)
                    }
                }
            }
            persist()
            AppLog.warn(.pricing, "fetch failed, kept old cache: \(url.lastPathComponent) \(Redact.error(err))")
            return false
        }
    }

    private func mutatePending(_ update: (inout PricingCatalogCachePayload) -> Void) {
        state.withLock { catalog in
            var payload = catalog.pending ?? catalog.active
            update(&payload)
            catalog.pending = payload
        }
    }

    private func isSuspiciousShrink(_ newRates: [String: ModelPrice], comparedTo oldRates: [String: ModelPrice]) -> Bool {
        oldRates.count >= suspiciousShrinkMinimumExistingCount && newRates.count * 2 < oldRates.count
    }

    private func persist() {
        // pending 是最近一次成功或失败刷新后的最新磁盘态；下次 App 启动可直接把它作为 active。
        let snapshot = state.withLock { $0.pending ?? $0.active }
        do {
            try PricingCatalogCache.save(snapshot)
        } catch {
            AppLog.error(.pricing, "price catalog save failed: \(Redact.error(error))")
        }
    }
}

/// 远端价格 JSON 的网络请求封装，风格对齐 `Core/Quota/CodexQuotaClient.swift`。
enum PricingCatalogClient {
    enum FetchOutcome: Sendable {
        case notModified
        case updated(Data, etag: String?)
    }

    enum FetchError: Error, Sendable {
        case transport(String)
        case http(Int)
    }

    nonisolated static func fetch(url: URL, etag: String?) async -> Result<FetchOutcome, FetchError> {
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if let etag, !etag.isEmpty {
            req.setValue(etag, forHTTPHeaderField: "If-None-Match")
        }

        let data: Data, resp: URLResponse
        do { (data, resp) = try await NetworkProxy.data(for: req) }
        catch { return .failure(.transport("\(error)")) }
        guard let http = resp as? HTTPURLResponse else { return .failure(.transport("non-http")) }

        switch http.statusCode {
        case 304:
            return .success(.notModified)
        case 200..<300:
            return .success(.updated(data, etag: http.value(forHTTPHeaderField: "Etag")))
        default:
            return .failure(.http(http.statusCode))
        }
    }
}

/// 供「模型」页观察的 models.dev 目录快照。
///
/// `PricingCatalogStore` 是带锁的同步 class（被计价链路同步调用），不能直接给 SwiftUI 观察。
/// 这里做一层薄的 `@Observable` 桥：页面触发刷新后，从 store 取一份快照放进可观察属性。
/// 它不持有计价逻辑，也不改 `PricingCatalogStore` 的线程模型。
@Observable
@MainActor
final class ModelsCatalogStore {
    static let shared = ModelsCatalogStore()

    /// providerID → 目录。空字典表示还没拉到数据。
    private(set) var catalogs: [String: ProviderCatalog] = [:]
    private(set) var fetchedAt: Date?
    private(set) var isRefreshing = false
    private(set) var lastError: String?

    private var refreshTask: Task<Void, Never>?

    private init() {
        reloadFromDisk()
    }

    /// 首次进入页面 / 切换数据源时调用：按现有到期规则刷新（或补拉缺失目录），然后重读快照。
    func refreshIfNeeded() async {
        guard !isRefreshing else { return }
        if !catalogs.isEmpty, let fetchedAt,
           Date().timeIntervalSince(fetchedAt) < 24 * 3600 {
            return
        }
        // 防重入：快速切换 provider 会连续触发 `.task`，没有标记时可能并发进入，
        // 把同一个 models.dev 请求发多次。底层 store 自己有 `refreshRunning` 锁，
        // 这里再挡一次，避免在等待期间重复排队。
        isRefreshing = true
        defer { isRefreshing = false }
        await PricingCatalogStore.shared.refreshIfNeededAndWait()
        reloadFromSnapshot()
    }

    /// 手动刷新。并发调用复用同一个任务。
    /// `refreshTask` 由任务自身在结束时清空，避免第二次调用拿到已完成的任务就提前返回。
    func refresh() async {
        if let refreshTask {
            await refreshTask.value
            return
        }
        let task = Task { [weak self] in
            await self?.performRefresh()
            self?.refreshTask = nil
        }
        refreshTask = task
        await task.value
    }

    /// 用户主动刷新：绕过失败冷却，并允许忽略 ETag。
    ///
    /// 目录仍为空时必须忽略 ETag —— 否则服务端返回 304，这次刷新会被当成成功，
    /// 但展示数据依然不存在，用户点多少次「重试」都补不上。
    private func performRefresh() async {
        isRefreshing = true
        defer { isRefreshing = false }

        _ = await PricingCatalogStore.shared.forceRefreshModelsDevCatalog(
            ignoresETag: catalogs.isEmpty,
            isManual: true
        )
        reloadFromSnapshot()
    }

    /// 把 `PricingCatalogStore` 的最新快照同步到可观察属性。
    private func reloadFromSnapshot() {
        let snapshot = PricingCatalogStore.shared.catalogSnapshot()
        guard !snapshot.catalogs.isEmpty else {
            // 网络失败且磁盘也没有目录：保留空态，并把原因带出去。
            lastError = tr("No catalogue available yet.", "暂时没有可用的目录数据。")
            return
        }
        catalogs = snapshot.catalogs
        fetchedAt = snapshot.fetchedAt
        lastError = nil
        AppLog.info(.pricing, "models catalog loaded providers=\(snapshot.catalogs.count)")
    }

    /// 冷启动直接用磁盘缓存，不必先联网。
    private func reloadFromDisk() {
        let snapshot = PricingCatalogStore.shared.catalogSnapshot()
        guard !snapshot.catalogs.isEmpty else { return }
        catalogs = snapshot.catalogs
        fetchedAt = snapshot.fetchedAt
    }
}

/// `pricing-catalog.json` 磁盘缓存，风格对齐 `Core/Storage/QuotaCache.swift`。
enum PricingCatalogCache {
    nonisolated private static let fileName = "pricing-catalog.json"
    nonisolated private static let bundleDirectory = "CCBar"

    nonisolated static func load() -> PricingCatalogCachePayload {
        let url = cacheFileURL()
        guard let data = try? Data(contentsOf: url) else {
            return PricingCatalogCachePayload()
        }
        if let payload = try? JSONDecoder().decode(PricingCatalogCachePayload.self, from: data),
           payload.version == PricingCatalogCachePayload.currentVersion {
            return payload
        }
        // v1 只有 Standard rates；迁移时保留离线缓存，但清掉 ETag/刷新时间，
        // 否则上游持续返回 304 会让新版永远没有机会解析 Fast 字段。
        if let legacy = try? JSONDecoder().decode(LegacyPayloadV1.self, from: data),
           legacy.version == 1 {
            return PricingCatalogCachePayload(
                liteLLM: legacy.liteLLM.migrated,
                modelsDev: legacy.modelsDev.migrated
            )
        }
        return PricingCatalogCachePayload()
    }

    nonisolated static func save(_ payload: PricingCatalogCachePayload) throws {
        let url = cacheFileURL()
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(payload)
        try data.write(to: url, options: [.atomic])
    }

    nonisolated static func cacheFileURL() -> URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support", isDirectory: true)
        return support
            .appendingPathComponent(bundleDirectory, isDirectory: true)
            .appendingPathComponent(fileName, isDirectory: false)
    }

    private struct LegacySourceV1: Codable {
        var rates: [String: ModelPrice]

        var migrated: PricingSourceState {
            PricingSourceState(
                standardRates: rates
            )
        }
    }

    private struct LegacyPayloadV1: Codable {
        var version: Int
        var liteLLM: LegacySourceV1
        var modelsDev: LegacySourceV1
    }
}
