import Foundation
import Observation

nonisolated enum CycleUsageQuality: String, Sendable, Codable, Equatable {
    case exact
    case estimated
    case incomplete

    var rank: Int {
        switch self {
        case .exact: return 0
        case .estimated: return 1
        case .incomplete: return 2
        }
    }

    static func worst(_ lhs: Self, _ rhs: Self) -> Self {
        lhs.rank >= rhs.rank ? lhs : rhs
    }
}

nonisolated struct CycleUsageBucket: Sendable, Codable, Equatable {
    var cycleID: String
    var allowanceSegmentID: String?
    var app: UsageApp
    var model: String
    var speed: UsageSpeed
    var inputTokens: Int
    var outputTokens: Int
    var cacheReadTokens: Int
    var cacheCreationTokens: Int
    var costUSD: Decimal
    var requestCount: Int
    var hasUnpricedUsage: Bool
    var quality: CycleUsageQuality
    /// 来源对话；额度页按项目拆分周期进度时用。旧版本写入的桶没有该字段（nil），拆分时计入「其他」。
    /// 不参与 `UsageHistoryConsistency.cycleVector` 的键，安全重算的周期对账口径不变。
    var conversationKey: String?

    enum CodingKeys: String, CodingKey {
        case cycleID, allowanceSegmentID, app, model, speed
        case inputTokens, outputTokens, cacheReadTokens, cacheCreationTokens
        case costUSD, requestCount, hasUnpricedUsage, quality, conversationKey
    }

    init(
        cycleID: String,
        allowanceSegmentID: String?,
        app: UsageApp,
        model: String,
        speed: UsageSpeed,
        inputTokens: Int,
        outputTokens: Int,
        cacheReadTokens: Int,
        cacheCreationTokens: Int,
        costUSD: Decimal,
        requestCount: Int,
        hasUnpricedUsage: Bool,
        quality: CycleUsageQuality,
        conversationKey: String? = nil
    ) {
        self.cycleID = cycleID
        self.allowanceSegmentID = allowanceSegmentID
        self.app = app
        self.model = model
        self.speed = speed
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cacheReadTokens = cacheReadTokens
        self.cacheCreationTokens = cacheCreationTokens
        self.costUSD = costUSD
        self.requestCount = requestCount
        self.hasUnpricedUsage = hasUnpricedUsage
        self.quality = quality
        self.conversationKey = conversationKey
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        cycleID = try c.decode(String.self, forKey: .cycleID)
        allowanceSegmentID = try c.decodeIfPresent(String.self, forKey: .allowanceSegmentID)
        app = try c.decode(UsageApp.self, forKey: .app)
        model = try c.decode(String.self, forKey: .model)
        speed = try c.decode(UsageSpeed.self, forKey: .speed)
        inputTokens = try c.decode(Int.self, forKey: .inputTokens)
        outputTokens = try c.decode(Int.self, forKey: .outputTokens)
        cacheReadTokens = try c.decode(Int.self, forKey: .cacheReadTokens)
        cacheCreationTokens = try c.decode(Int.self, forKey: .cacheCreationTokens)
        costUSD = Decimal(plainString: try c.decode(String.self, forKey: .costUSD)) ?? 0
        requestCount = try c.decode(Int.self, forKey: .requestCount)
        hasUnpricedUsage = try c.decode(Bool.self, forKey: .hasUnpricedUsage)
        quality = try c.decode(CycleUsageQuality.self, forKey: .quality)
        conversationKey = try c.decodeIfPresent(String.self, forKey: .conversationKey)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(cycleID, forKey: .cycleID)
        try c.encodeIfPresent(allowanceSegmentID, forKey: .allowanceSegmentID)
        try c.encode(app, forKey: .app)
        try c.encode(model, forKey: .model)
        try c.encode(speed, forKey: .speed)
        try c.encode(inputTokens, forKey: .inputTokens)
        try c.encode(outputTokens, forKey: .outputTokens)
        try c.encode(cacheReadTokens, forKey: .cacheReadTokens)
        try c.encode(cacheCreationTokens, forKey: .cacheCreationTokens)
        try c.encode(costUSD.asPlainString, forKey: .costUSD)
        try c.encode(requestCount, forKey: .requestCount)
        try c.encode(hasUnpricedUsage, forKey: .hasUnpricedUsage)
        try c.encode(quality, forKey: .quality)
        try c.encodeIfPresent(conversationKey, forKey: .conversationKey)
    }
}

nonisolated struct CycleUsageRollupPayload: Sendable, Codable {
    static let currentVersion = 4

    var version: Int = Self.currentVersion
    var generationID: String = ""
    var pricingFingerprint: String = ""
    var buckets: [CycleUsageBucket] = []
    var initialRebuildCompletedAt: Date?
    /// nil 表示旧 v4 payload；此时用 `initialRebuildCompletedAt` 兼容推导。
    var initialRebuildCompletedApps: Set<UsageApp>?
    var updatedAt: Date = Date()

    var effectiveInitialRebuildCompletedApps: Set<UsageApp> {
        if let initialRebuildCompletedApps { return initialRebuildCompletedApps }
        return initialRebuildCompletedAt == nil ? [] : [.codex, .claude]
    }
}

nonisolated enum CycleForecastConfidence: Sendable, Equatable {
    case early
    case rough
    case reference
    case reliable
}

/// 周期内按归一化模型归并的占比口径：优先按费用，总费用为 0 时回退 Tokens。
nonisolated enum CycleModelShareBasis: Sendable, Equatable {
    case cost
    case tokens
}

/// 单个归一化模型在周期或当前额度段内的用量与占比。
nonisolated struct CycleModelShare: Sendable, Equatable, Identifiable {
    var model: String
    var totals: UsageTotals
    /// 占比，0...1。
    var share: Double

    var id: String { model }
}

nonisolated struct CycleUsageSummary: Sendable, Equatable, Identifiable {
    var cycle: QuotaCycleRecord
    var totals: UsageTotals
    var currentAllowanceTotals: UsageTotals
    var quality: CycleUsageQuality
    /// 整个周期内按归一化模型归并的用量与占比（按占比降序）。
    var modelShares: [CycleModelShare]
    /// 当前额度段内按归一化模型归并的用量与占比（按占比降序，与 `currentAllowanceTotals` 对应）。
    var currentAllowanceModelShares: [CycleModelShare]

    init(
        cycle: QuotaCycleRecord,
        totals: UsageTotals,
        currentAllowanceTotals: UsageTotals = .zero,
        quality: CycleUsageQuality,
        modelShares: [CycleModelShare] = [],
        currentAllowanceModelShares: [CycleModelShare] = []
    ) {
        self.cycle = cycle
        self.totals = totals
        self.currentAllowanceTotals = currentAllowanceTotals
        self.quality = quality
        self.modelShares = modelShares
        self.currentAllowanceModelShares = currentAllowanceModelShares
    }

    var id: String { cycle.id }

    /// 当前额度段模型占比的计算口径：有费用依据时按费用，否则按 Tokens。
    var currentAllowanceModelShareBasis: CycleModelShareBasis {
        currentAllowanceTotals.costUSD > 0 ? .cost : .tokens
    }

    /// 整周期模型占比的计算口径：有费用依据时按费用，否则按 Tokens。
    var modelShareBasis: CycleModelShareBasis {
        totals.costUSD > 0 ? .cost : .tokens
    }

    /// 按归一化模型表生成占比列表：优先按费用占比，总费用为 0 时回退 Tokens。
    nonisolated static func buildModelShares(from byModel: [String: UsageTotals]) -> [CycleModelShare] {
        let nonEmpty = byModel.filter { $0.value.totalTokens > 0 || $0.value.costUSD > 0 }
        guard !nonEmpty.isEmpty else { return [] }
        let totalCost = nonEmpty.values.reduce(Decimal(0)) { $0 + $1.costUSD }
        if totalCost > 0 {
            return nonEmpty
                .map { model, totals in
                    let ratio = NSDecimalNumber(decimal: totals.costUSD / totalCost).doubleValue
                    return CycleModelShare(
                        model: model,
                        totals: totals,
                        share: min(1, max(0, ratio.isFinite ? ratio : 0))
                    )
                }
                .sorted { lhs, rhs in
                    if lhs.totals.costUSD != rhs.totals.costUSD {
                        return lhs.totals.costUSD > rhs.totals.costUSD
                    }
                    if lhs.totals.totalTokens != rhs.totals.totalTokens {
                        return lhs.totals.totalTokens > rhs.totals.totalTokens
                    }
                    return lhs.model < rhs.model
                }
        }
        let totalTokens = nonEmpty.values.reduce(0) { $0 + $1.totalTokens }
        guard totalTokens > 0 else { return [] }
        return nonEmpty
            .map { model, totals in
                let ratio = Double(totals.totalTokens) / Double(totalTokens)
                return CycleModelShare(
                    model: model,
                    totals: totals,
                    share: min(1, max(0, ratio.isFinite ? ratio : 0))
                )
            }
            .sorted { lhs, rhs in
                if lhs.totals.totalTokens != rhs.totals.totalTokens {
                    return lhs.totals.totalTokens > rhs.totals.totalTokens
                }
                return lhs.model < rhs.model
            }
    }

    var hasLocalUsage: Bool {
        totals.requestCount > 0
            || totals.totalTokens > 0
            || totals.costUSD > 0
            || totals.hasUnpricedUsage
    }

    var forecastObservedPercent: Double {
        cycle.latestAllowanceSegment?.observedUsedPercent ?? 0
    }

    var forecastConfidence: CycleForecastConfidence? {
        guard forecastObservedPercent > 0,
              currentAllowanceTotals.totalTokens > 0 || currentAllowanceTotals.costUSD > 0
        else { return nil }
        switch forecastObservedPercent {
        case 80...: return .reliable
        case 30..<80: return .reference
        case 10..<30: return .rough
        default: return .early
        }
    }

    var estimatedFullAllowanceTokens: Int? {
        guard forecastObservedPercent > 0,
              currentAllowanceTotals.totalTokens > 0
        else { return nil }
        let estimate = Double(currentAllowanceTotals.totalTokens) * 100 / forecastObservedPercent
        guard estimate.isFinite, estimate <= Double(Int.max) else { return nil }
        return Int(estimate.rounded())
    }

    var estimatedFullAllowanceCostUSD: Decimal? {
        guard forecastObservedPercent > 0,
              currentAllowanceTotals.costUSD > 0
        else { return nil }
        return currentAllowanceTotals.costUSD * 100 / Decimal(forecastObservedPercent)
    }

    /// 整个周期观察到的官方已用比例：各额度段增量之和，Claude 周内重置后可超过 100%。
    var cycleObservedPercent: Double {
        cycle.totalObservedUsedPercent
    }

    /// 历史周期的用满预估：整个周期的用量 ÷ 观察到的已用比例之和，即一份完整额度对应的 Tokens。
    var cycleEstimatedFullAllowanceTokens: Int? {
        guard cycleObservedPercent > 0, totals.totalTokens > 0 else { return nil }
        let estimate = Double(totals.totalTokens) * 100 / cycleObservedPercent
        guard estimate.isFinite, estimate <= Double(Int.max) else { return nil }
        return Int(estimate.rounded())
    }

    var cycleEstimatedFullAllowanceCostUSD: Decimal? {
        guard cycleObservedPercent > 0, totals.costUSD > 0 else { return nil }
        return totals.costUSD * 100 / Decimal(cycleObservedPercent)
    }
}

enum CycleUsageRollupCache {
    nonisolated private static let fileName = "cycle-usage-rollup.json"
    nonisolated private static let bundleDirectory = "CCBar"

    nonisolated static func load(in directory: URL? = nil) -> CycleUsageRollupPayload {
        let url = fileURL(in: directory)
        guard let data = try? Data(contentsOf: url),
              let payload = decode(data)
        else {
            return CycleUsageRollupPayload()
        }
        return payload
    }

    /// 版本不匹配时拒绝恢复派生 rollup，让启动流程按现有机制自动完整重建。
    nonisolated static func decode(_ data: Data) -> CycleUsageRollupPayload? {
        guard let payload = try? JSONDecoder().decode(CycleUsageRollupPayload.self, from: data),
              payload.version == CycleUsageRollupPayload.currentVersion
        else { return nil }
        return payload
    }

    nonisolated static func save(_ payload: CycleUsageRollupPayload, in directory: URL? = nil) throws {
        let url = fileURL(in: directory)
        let fileDirectory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: fileDirectory, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(payload)
        try data.write(to: url, options: [.atomic])
    }

    nonisolated static func fileURL(in directory: URL? = nil) -> URL {
        if let directory {
            return directory.appendingPathComponent(fileName, isDirectory: false)
        }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support", isDirectory: true)
        return support
            .appendingPathComponent(bundleDirectory, isDirectory: true)
            .appendingPathComponent(fileName, isDirectory: false)
    }
}

@MainActor
@Observable
final class CycleUsageAggregator {
    private struct BucketKey: Hashable {
        var cycleID: String
        var allowanceSegmentID: String?
        var app: UsageApp
        var model: String
        var speed: UsageSpeed
        var quality: CycleUsageQuality
        var conversationKey: String?
    }

    private var buckets: [BucketKey: CycleUsageBucket] = [:]

    /// 可归入 Codex / Antigravity 周期的其他 Agent。桶的 `app` 记来源 Agent，展示层按设置决定是否计入。
    nonisolated static let otherAgentSourceApps: Set<UsageApp> = [.pi, .opencode, .dsh]

    /// 识别为 Antigravity 订阅渠道的路由段（小写）。
    nonisolated static let antigravityRouteSegments: Set<String> = [
        "antigravity", "antigravity-acp", "agy", "agy-cli", "google-antigravity"
    ]

    /// 请求归属的额度周期服务；nil 表示不进入周期统计。
    /// Pi / DSH 只认订阅渠道 `openai-codex/`（Pi 的 `openai/` 是 API Key）；OpenCode 的订阅和 API Key
    /// 都记作 `openai/`，日志无法区分，一律视为订阅。
    /// 三个 Agent 中带 Antigravity 路由段（含 `magpie/agy-cli/...` 多段路由）且属于 Gemini 共享池的模型归入 `.antigravity`。
    nonisolated static func cycleApp(for entry: UsageEntry) -> UsageApp? {
        cycleApp(app: entry.app, model: entry.model)
    }

    /// 同 `cycleApp(for:)`，供只有 (app, model) 的日桶复用（弹出面板的订阅花费）。
    nonisolated static func cycleApp(
        app: UsageApp,
        model: String,
        includesAntigravityCarbon: Bool = true
    ) -> UsageApp? {
        switch app {
        case .codex, .claude:
            return app
        case .pi, .dsh:
            if model.lowercased().hasPrefix("openai-codex/") { return .codex }
            return isAntigravitySubscriptionModel(model, includesCarbon: includesAntigravityCarbon) ? .antigravity : nil
        case .opencode:
            if model.lowercased().hasPrefix("openai/") { return .codex }
            return isAntigravitySubscriptionModel(model, includesCarbon: includesAntigravityCarbon) ? .antigravity : nil
        case .antigravity:
            return countsTowardAntigravityGeminiPool(model: model, includesCarbon: includesAntigravityCarbon)
                ? .antigravity
                : nil
        case .cursor:
            return nil
        }
    }

    /// 其他 Agent 日志里带 Antigravity 路由段、且去除路由前缀后属于 Gemini 共享池的模型。
    nonisolated static func isAntigravitySubscriptionModel(
        _ model: String,
        includesCarbon: Bool = true
    ) -> Bool {
        let identity = ModelIdentity.parse(model)
        guard !identity.route.isEmpty,
              identity.route.contains(where: { antigravityRouteSegments.contains($0) })
        else { return false }
        return countsTowardAntigravityGeminiPool(model: identity.name, includesCarbon: includesCarbon)
    }

    /// 经 Magpie 的 agy 插件转发的用量：插件对话库（`AntigravityBridgeUsage`）已覆盖时不再计日志里的这一份。
    nonisolated static func isBridgedAntigravityModel(_ model: String) -> Bool {
        let route = ModelIdentity.parse(model).route
        return route.first?.hasPrefix("magpie") == true && route.contains("agy-cli")
    }

    /// Antigravity 周期只接入 Gemini 共享池（5H / WK）：Argon 有独立周额度池，
    /// Claude / GPT 走另一组额度，未识别模型（`unknown`）无法判断归属，都不计入；
    /// `gemini-4-carbon` 统一入桶，`includesCarbon` 为 false（该周期 / 快照存在独立 Carbon 池）时在展示层排除。
    nonisolated static func countsTowardAntigravityGeminiPool(
        model: String,
        includesCarbon: Bool = true
    ) -> Bool {
        let name = model.lowercased()
        guard name.hasPrefix("gemini-"), name != "gemini-4-argon" else { return false }
        if !includesCarbon, name == "gemini-4-carbon" { return false }
        return true
    }

    /// Codex / Claude / Antigravity 日志里的请求是否计入订阅消耗，按模型名近似判断。
    /// Claude 只认 `claude-*`；Codex 只认 OpenAI 自家模型（可带 `openai/`、`openai-codex/` 前缀），
    /// 其他渠道前缀（如 `commandcode/...`）和其他厂商模型不算。第三方渠道转发的同名模型、
    /// API Key 调用在日志里分不出来，仍算订阅。其他 Agent 的归属由 `cycleApp` 决定，这里一律放行。
    /// 只在展示层使用：周期桶与日桶仍保存全部用量，规则调整无需重建。
    nonisolated static func isSubscriptionUsage(
        app: UsageApp,
        model: String,
        includesAntigravityCarbon: Bool = true
    ) -> Bool {
        let name = model.lowercased()
        switch app {
        case .claude:
            return name.hasPrefix("claude-")
        case .codex:
            let bare = ["openai-codex/", "openai/"]
                .first { name.hasPrefix($0) }
                .map { String(name.dropFirst($0.count)) } ?? name
            guard !bare.contains("/") else { return false }
            return ["gpt-", "codex-", "chatgpt-", "o1", "o3", "o4"].contains { bare.hasPrefix($0) }
        case .antigravity:
            return countsTowardAntigravityGeminiPool(model: model, includesCarbon: includesAntigravityCarbon)
        case .pi, .opencode, .dsh, .cursor:
            return true
        }
    }

    func load(from snapshot: [CycleUsageBucket]) {
        buckets.removeAll(keepingCapacity: true)
        for bucket in snapshot {
            buckets[key(for: bucket)] = bucket
        }
    }

    func snapshot() -> [CycleUsageBucket] {
        Array(buckets.values)
    }

    @discardableResult
    func ingest(
        entries: [UsageEntry],
        cycles: [QuotaCycleRecord],
        accountSegments: [QuotaCycleAccountSegment],
        quality: CycleUsageQuality = .exact
    ) -> Bool {
        var changed = false
        for entry in entries {
            guard let cycleApp = Self.cycleApp(for: entry),
                  let accountKey = accountKey(
                      for: entry.timestamp,
                      app: cycleApp,
                      segments: accountSegments
                  ) else { continue }
            for kind in [QuotaLimitKind.weekly, .fiveHour] {
                guard let cycle = bestCycle(
                    for: entry.timestamp,
                    app: cycleApp,
                    accountKey: accountKey,
                    kind: kind,
                    cycles: cycles
                ) else { continue }
                let allowanceSegmentID = bestAllowanceSegment(for: entry.timestamp, cycle: cycle)?.id
                add(
                    cycleID: cycle.id,
                    allowanceSegmentID: allowanceSegmentID,
                    app: entry.app,
                    model: entry.model,
                    speed: entry.speed,
                    inputTokens: entry.inputTokens,
                    outputTokens: entry.outputTokens,
                    cacheReadTokens: entry.cacheReadTokens,
                    cacheCreationTokens: entry.cacheCreationTokens,
                    costUSD: entry.costUSD ?? 0,
                    requestCount: entry.requestCount,
                    hasUnpricedUsage: entry.costUSD == nil,
                    quality: quality,
                    conversationKey: entry.conversationKey
                )
                changed = true
            }
        }
        return changed
    }

    func rebuild(
        exactEntries: [UsageEntry],
        cycles: [QuotaCycleRecord],
        accountSegments: [QuotaCycleAccountSegment]
    ) {
        buckets.removeAll(keepingCapacity: true)
        _ = ingest(entries: exactEntries, cycles: cycles, accountSegments: accountSegments)
    }

    /// 受限重建：只重算 `affectedCycleIDs` 内的桶，其余历史桶原样保留。
    /// 用于周期窗口滚动后的增量修正——窗口外的历史归属早已固化，不需要重扫，
    /// 只需把受影响周期内已聚合的数据清掉，用最近窗口扫描出的 entries 重新灌入。
    /// 注意：`exactEntries` 只应包含能归属到受影响周期的条目（调用方按时间范围过滤扫描）。
    /// - Parameter sourceApps: 非 nil 时只清除并重灌这些来源 Agent 的桶；本轮没有重扫的来源原样保留。
    /// - Parameter preservingConversationKeys: 日志未被读到的对话沿用已保存的周期用量。
    func rebuildRange(
        exactEntries: [UsageEntry],
        cycles: [QuotaCycleRecord],
        accountSegments: [QuotaCycleAccountSegment],
        affectedCycleIDs: Set<String>,
        sourceApps: Set<UsageApp>? = nil,
        preservingConversationKeys: Set<String> = []
    ) {
        guard !affectedCycleIDs.isEmpty else { return }
        buckets = buckets.filter {
            !affectedCycleIDs.contains($0.value.cycleID)
                || !(sourceApps?.contains($0.value.app) ?? true)
                || $0.value.conversationKey.map(preservingConversationKeys.contains) == true
        }
        let affectedCycles = cycles.filter { affectedCycleIDs.contains($0.id) }
        _ = ingest(
            entries: sourceApps.map { apps in exactEntries.filter { apps.contains($0.app) } } ?? exactEntries,
            cycles: affectedCycles,
            accountSegments: accountSegments
        )
    }

    /// 按会话整体替换某个来源的周期桶（OpenCode 每轮给出刷新会话的完整用量，不能累加；
    /// DSH 换 generation、文件被替换或截断时同理）。
    @discardableResult
    func replaceConversations(
        app: UsageApp,
        conversationKeys: Set<String>,
        entries: [UsageEntry],
        cycles: [QuotaCycleRecord],
        accountSegments: [QuotaCycleAccountSegment]
    ) -> Bool {
        guard !conversationKeys.isEmpty else { return false }
        let before = buckets
        buckets = buckets.filter {
            $0.value.app != app || !conversationKeys.contains($0.value.conversationKey ?? "")
        }
        _ = ingest(
            entries: entries.filter { $0.app == app && conversationKeys.contains($0.conversationKey) },
            cycles: cycles,
            accountSegments: accountSegments
        )
        return buckets != before
    }

    /// 只计订阅消耗：Codex / Claude 自己日志里非订阅模型的桶不计入（见 `isSubscriptionUsage`）。
    /// - Parameter otherAgentSourcesByApp: 按目标服务（`.codex` / `.antigravity`）指定额外计入周期的来源；未指定时只计服务自己的日志。
    /// - Parameter bridgeBuckets: agy 插件对话库归入 Antigravity 周期的用量，始终计入。
    /// - Parameter bridgeCoverageStart: 对话库最早用量时间；之后结束的周期不再计日志里经 Magpie 转发的 agy 用量。
    /// - Parameter antigravityHasIndependentCarbonQuota: 旧周期未记录独立池状态时，按当前账号快照回退判定 Carbon 是否独立。
    func summaries(
        cycles: [QuotaCycleRecord],
        kind: QuotaLimitKind,
        app: UsageApp?,
        otherAgentSourcesByApp: [UsageApp: Set<UsageApp>],
        bridgeBuckets: [CycleUsageBucket] = [],
        bridgeCoverageStart: Date? = nil,
        antigravityHasIndependentCarbonQuota: Bool = false,
        now: Date = Date()
    ) -> [CycleUsageSummary] {
        let grouped = Dictionary(grouping: Array(buckets.values) + bridgeBuckets, by: \.cycleID)
        return cycles
            .filter { $0.limitKind == kind }
            .filter { app == nil || $0.app == app }
            .map { cycle in
                var totals = UsageTotals.zero
                var currentAllowanceTotals = UsageTotals.zero
                var cycleByModel: [String: UsageTotals] = [:]
                var currentAllowanceByModel: [String: UsageTotals] = [:]
                var quality: CycleUsageQuality = cycle.boundaryQuality == .observed ? .exact : .estimated
                let allowedExternal = otherAgentSourcesByApp[cycle.app] ?? []
                let excludesBridged = cycle.app == .antigravity
                    && (bridgeCoverageStart.map { $0 < cycle.endAt } ?? false)
                let antigravityIncludesCarbon = !(cycle.hasIndependentCarbonQuota ?? antigravityHasIndependentCarbonQuota)
                for bucket in grouped[cycle.id] ?? []
                    where (bucket.app == cycle.app || allowedExternal.contains(bucket.app))
                        && Self.includesBucket(
                            bucket,
                            in: cycle,
                            antigravityIncludesCarbon: antigravityIncludesCarbon
                        )
                        && !(excludesBridged && bucket.app != .antigravity
                            && Self.isBridgedAntigravityModel(bucket.model)) {
                    let bucketTotals = bucket.usageTotals
                    let normalizedModel = ModelIdentity.parse(bucket.model).model
                    totals.add(bucketTotals)
                    cycleByModel[normalizedModel, default: .zero].add(bucketTotals)
                    if bucket.allowanceSegmentID == cycle.latestAllowanceSegment?.id {
                        currentAllowanceTotals.add(bucketTotals)
                        currentAllowanceByModel[normalizedModel, default: .zero].add(bucketTotals)
                    }
                    quality = .worst(quality, bucket.quality)
                }
                if cycle.extraResetCount > 0 {
                    quality = .worst(quality, .estimated)
                }
                // Antigravity 周期在首次消耗后才建立，起点之前没有用量，首个采样晚于起点不算缺数据。
                if cycle.boundaryQuality == .observed,
                   cycle.app != .antigravity,
                   let firstSampleAt = cycle.firstSampleAt,
                   firstSampleAt.timeIntervalSince(cycle.startAt) > 10 * 60 {
                    quality = .incomplete
                }
                if cycle.isComplete(at: now),
                   let lastSampleAt = cycle.lastSampleAt,
                   cycle.endAt.timeIntervalSince(lastSampleAt) > 10 * 60 {
                    quality = .incomplete
                }
                return CycleUsageSummary(
                    cycle: cycle,
                    totals: totals,
                    currentAllowanceTotals: currentAllowanceTotals,
                    quality: quality,
                    modelShares: CycleUsageSummary.buildModelShares(from: cycleByModel),
                    currentAllowanceModelShares: CycleUsageSummary.buildModelShares(from: currentAllowanceByModel)
                )
            }
            .sorted { $0.cycle.endAt > $1.cycle.endAt }
    }

    /// 兼容旧调用点：只额外计入 Codex 周期的便捷重载。
    func summaries(
        cycles: [QuotaCycleRecord],
        kind: QuotaLimitKind,
        app: UsageApp?,
        otherAgentSources: Set<UsageApp> = [],
        now: Date = Date()
    ) -> [CycleUsageSummary] {
        summaries(
            cycles: cycles,
            kind: kind,
            app: app,
            otherAgentSourcesByApp: otherAgentSources.isEmpty ? [:] : [.codex: otherAgentSources],
            now: now
        )
    }

    private func bestAllowanceSegment(
        for date: Date,
        cycle: QuotaCycleRecord
    ) -> QuotaCycleAllowanceSegment? {
        cycle.allowanceSegments
            .filter { $0.contains(date) }
            .max { $0.startAt < $1.startAt }
    }

    private func bestCycle(
        for date: Date,
        app: UsageApp,
        accountKey: String,
        kind: QuotaLimitKind,
        cycles: [QuotaCycleRecord]
    ) -> QuotaCycleRecord? {
        cycles
            .filter {
                $0.app == app
                    && $0.accountKey == accountKey
                    && $0.limitKind == kind
                    && $0.contains(date)
            }
            .sorted {
                if $0.boundaryQuality == $1.boundaryQuality { return $0.startAt > $1.startAt }
                return $0.boundaryQuality == .observed
            }
            .first
    }

    private func accountKey(
        for date: Date,
        app: UsageApp,
        segments: [QuotaCycleAccountSegment]
    ) -> String? {
        segments
            .filter { $0.app == app && $0.contains(date) }
            .max { $0.startAt < $1.startAt }?
            .accountKey
    }

    private func add(
        cycleID: String,
        allowanceSegmentID: String?,
        app: UsageApp,
        model: String,
        speed: UsageSpeed,
        inputTokens: Int,
        outputTokens: Int,
        cacheReadTokens: Int,
        cacheCreationTokens: Int,
        costUSD: Decimal,
        requestCount: Int,
        hasUnpricedUsage: Bool,
        quality: CycleUsageQuality,
        conversationKey: String?
    ) {
        let key = BucketKey(
            cycleID: cycleID,
            allowanceSegmentID: allowanceSegmentID,
            app: app,
            model: model,
            speed: speed,
            quality: quality,
            conversationKey: conversationKey
        )
        if var bucket = buckets[key] {
            bucket.inputTokens += inputTokens
            bucket.outputTokens += outputTokens
            bucket.cacheReadTokens += cacheReadTokens
            bucket.cacheCreationTokens += cacheCreationTokens
            bucket.costUSD += costUSD
            bucket.requestCount += requestCount
            bucket.hasUnpricedUsage = bucket.hasUnpricedUsage || hasUnpricedUsage
            buckets[key] = bucket
        } else {
            buckets[key] = CycleUsageBucket(
                cycleID: cycleID,
                allowanceSegmentID: allowanceSegmentID,
                app: app,
                model: model,
                speed: speed,
                inputTokens: inputTokens,
                outputTokens: outputTokens,
                cacheReadTokens: cacheReadTokens,
                cacheCreationTokens: cacheCreationTokens,
                costUSD: costUSD,
                requestCount: requestCount,
                hasUnpricedUsage: hasUnpricedUsage,
                quality: quality,
                conversationKey: conversationKey
            )
        }
    }

    private func key(for bucket: CycleUsageBucket) -> BucketKey {
        BucketKey(
            cycleID: bucket.cycleID,
            allowanceSegmentID: bucket.allowanceSegmentID,
            app: bucket.app,
            model: bucket.model,
            speed: bucket.speed,
            quality: bucket.quality,
            conversationKey: bucket.conversationKey
        )
    }

    /// 某个周期内按来源对话汇总的用量；key 为 nil 的一项是旧版本写入、没有对话信息的桶。
    func usageByConversation(cycleID: String) -> [String?: UsageTotals] {
        var result: [String?: UsageTotals] = [:]
        for bucket in buckets.values where bucket.cycleID == cycleID {
            result[bucket.conversationKey, default: .zero].add(bucket.usageTotals)
        }
        return result
    }

    nonisolated private static func includesBucket(
        _ bucket: CycleUsageBucket,
        in cycle: QuotaCycleRecord,
        antigravityIncludesCarbon: Bool
    ) -> Bool {
        guard isSubscriptionUsage(
            app: bucket.app,
            model: bucket.model,
            includesAntigravityCarbon: antigravityIncludesCarbon
        ) else { return false }
        if cycle.app == .antigravity, bucket.app != .antigravity, !antigravityIncludesCarbon {
            return ModelIdentity.parse(bucket.model).name != "gemini-4-carbon"
        }
        return true
    }
}

private extension CycleUsageBucket {
    var usageTotals: UsageTotals {
        UsageTotals(
            inputTokens: inputTokens,
            outputTokens: outputTokens,
            cacheReadTokens: cacheReadTokens,
            cacheCreationTokens: cacheCreationTokens,
            costUSD: costUSD,
            requestCount: requestCount,
            hasUnpricedUsage: hasUnpricedUsage
        )
    }
}
