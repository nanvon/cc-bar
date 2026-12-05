import Foundation
import Observation

/// OpenCode Go 订阅额度：`GET https://opencode.ai/zen/go/v1/usage`，Bearer 为 OpenCode Go 的 API key。
/// 响应 `usage.{rolling,weekly,monthly}.{status, percent, resetsAt}`，`percent` 是 0～100 的已用比例。
/// 端点没有列入官方公开 API，字段按 OpenCode 服务端源码与 CodexBar、pi-model-selector 的实现交叉核对，解析保持容错。
nonisolated enum OpenCodeGoQuotaClient {
    private static let usageURL = URL(string: "https://opencode.ai/zen/go/v1/usage")!

    static func fetch(
        apiKey: String,
        session: URLSession? = nil
    ) async -> Result<QuotaSnapshot, QuotaError> {
        var request = URLRequest(url: usageURL)
        request.httpMethod = "GET"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("cc-bar", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 10

        let data: Data
        do {
            let (body, response) = try await NetworkProxy.data(for: request, session: session)
            guard let http = response as? HTTPURLResponse else {
                return .failure(.transport("non-http response"))
            }
            guard (200...299).contains(http.statusCode) else {
                let msg = String(data: body, encoding: .utf8) ?? "status \(http.statusCode)"
                return .failure(.http(http.statusCode, msg))
            }
            data = body
        } catch {
            return .failure(.from(transport: error))
        }

        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return .failure(.decode("response is not a JSON object"))
        }
        guard let snapshot = parse(root: root) else {
            return .failure(.decode("missing usage windows"))
        }
        return .success(snapshot)
    }

    /// 三个窗口都无法解析时返回 nil；单个窗口缺失不影响其他窗口，也不伪造 0%。
    static func parse(root: [String: Any], fetchedAt: Date = Date()) -> QuotaSnapshot? {
        guard let usage = root["usage"] as? [String: Any] else { return nil }

        let rolling = parseWindow(
            usage["rolling"],
            id: "opencode-go-rolling",
            displayName: "5HOUR",
            kind: .fiveHour,
            windowSeconds: 18_000
        )
        let weekly = parseWindow(
            usage["weekly"],
            id: "opencode-go-weekly",
            displayName: "WEEKLY",
            kind: .weekly,
            windowSeconds: 604_800
        )
        let monthly = parseWindow(
            usage["monthly"],
            id: "opencode-go-monthly",
            displayName: "MONTHLY",
            kind: .unknown,
            windowSeconds: 30 * 86_400
        )
        guard rolling != nil || weekly != nil || monthly != nil else { return nil }

        return QuotaSnapshot(
            app: .opencodeGo,
            primaryLimit: rolling,
            secondaryLimit: weekly,
            auxiliaryLimits: monthly.map { [$0] } ?? [],
            modelLimits: [],
            planType: nil,
            fetchedAt: fetchedAt
        )
    }

    private static func parseWindow(
        _ value: Any?,
        id: String,
        displayName: String,
        kind: QuotaLimitKind,
        windowSeconds: Int
    ) -> QuotaLimit? {
        guard let dict = value as? [String: Any] else { return nil }
        let usedPercent: Double
        if (dict["status"] as? String)?.lowercased() == "rate-limited" {
            // 已用完的窗口照样展示为 0% 剩余，不当作接口不可用。
            usedPercent = 100
        } else {
            guard let percent = parseNumber(dict["percent"]), percent.isFinite else { return nil }
            usedPercent = min(100, max(0, percent))
        }
        return QuotaLimit(
            id: id,
            kind: kind,
            displayName: displayName,
            window: QuotaWindow(
                usedPercent: usedPercent,
                resetsAt: parseDate(dict["resetsAt"]),
                windowSeconds: windowSeconds
            )
        )
    }

    private static func parseNumber(_ value: Any?) -> Double? {
        // JSONSerialization 把 true / false 解成 NSNumber，不能当成 1 / 0。
        if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
            return number.doubleValue
        }
        if let string = value as? String { return Double(string) }
        return nil
    }

    private static func parseDate(_ value: Any?) -> Date? {
        guard let string = value as? String else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: string) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: string)
    }
}

// MARK: - Go 模型与价格目录
//
// `GET https://opencode.ai/inference/go/v1/models`，**无需鉴权**，公开元数据。
// 只有这一个端点和上面的额度端点同属 OpenCode Go，因此一并放在本文件，避免新增
// 源文件去改 `ccbar.xcodeproj/project.pbxproj`（上游更新时最容易冲突的文件）。
//
// 响应 `{ object: "list", data: [Model] }`，每个模型带 token 单价、上下文上限和
// 分套餐的月额度（`go.monthly_usage.{go,go-plus,go-teams}`）。端点没有列入官方
// 公开 API，字段按实测响应建模，全部可选、容错解析；缺字段只丢该字段，不丢整个模型。

/// OpenCode Go 的一个模型及其公开定价元数据。
nonisolated struct OpenCodeGoModel: Codable, Identifiable, Sendable, Equatable {
    /// 每百万 token 的美元单价。字段层级与响应一致，全部可缺省。
    struct Cost: Codable, Sendable, Equatable {
        struct Text: Codable, Sendable, Equatable {
            struct Input: Codable, Sendable, Equatable {
                struct Cache: Codable, Sendable, Equatable {
                    /// 缓存命中的读取单价；免费 / 未标注的模型可能没有这一项。
                    let read: Double?
                }

                let price: Double?
                let cache: Cache?
            }

            struct Output: Codable, Sendable, Equatable {
                let price: Double?
            }

            let input: Input?
            let output: Output?
        }

        /// 时段倍率。`when` 用声明式条件描述生效时段（星期几 + UTC 小时区间），
        /// 结构如下，`any` / `all` 可嵌套：
        ///
        ///     { "utc_days": { "in": ["mon", ...] },
        ///       "any": [ { "all": [ {"utc_hours": {"gte": "01:00"}},
        ///                           {"utc_hours": {"lt": "04:00"}} ] }, ... ] }
        ///
        /// 完整解析见 `OpenCodeGoMultiplierSchedule`；这里保留原始结构，
        /// 保证将来出现新的条件键时也不至于整条解析失败。
        struct Multiplier: Codable, Sendable, Equatable {
            let factor: Double?
            let when: When?

            struct When: Codable, Sendable, Equatable {
                let utcDays: DayCondition?
                let any: [Clause]?
                let all: [Clause]?

                private enum CodingKeys: String, CodingKey {
                    case utcDays = "utc_days"
                    case any
                    case all
                }
            }

            /// 一个条件节点：既可能是叶子（`utc_days` / `utc_hours`），
            /// 也可能是 `any` / `all` 的嵌套组合。
            struct Clause: Codable, Sendable, Equatable {
                let utcDays: DayCondition?
                let utcHours: HourCondition?
                let any: [Clause]?
                let all: [Clause]?

                private enum CodingKeys: String, CodingKey {
                    case utcDays = "utc_days"
                    case utcHours = "utc_hours"
                    case any
                    case all
                }
            }

            struct DayCondition: Codable, Sendable, Equatable {
                let `in`: [String]?
            }

            struct HourCondition: Codable, Sendable, Equatable {
                let gte: String?
                let lt: String?
            }
        }

        let text: Text?
        let multipliers: [Multiplier]?
    }

    struct Limit: Codable, Sendable, Equatable {
        let context: Int?
        let output: Int?
    }

    struct Go: Codable, Sendable, Equatable {
        /// 按套餐的月额度（美元）。三种档位用连字符键名，需要显式 CodingKeys。
        struct MonthlyUsage: Codable, Sendable, Equatable {
            let go: Double?
            let goPlus: Double?
            let goTeams: Double?

            private enum CodingKeys: String, CodingKey {
                case go
                case goPlus = "go-plus"
                case goTeams = "go-teams"
            }
        }

        let monthlyUsage: MonthlyUsage?
        let featured: Bool?

        private enum CodingKeys: String, CodingKey {
            case monthlyUsage = "monthly_usage"
            case featured
        }
    }

    let id: String
    let name: String?
    /// `chat` / `decision` / `embedding`。
    let type: String?
    let canonicalId: String?
    let limit: Limit?
    let cost: Cost?
    let go: Go?
    /// 以下为详情面板用的描述性字段，全部可选。
    let family: String?
    let knowledge: String?
    let releaseDate: String?
    let lastUpdated: String?
    let description: String?
    let openWeights: Bool?

    private enum CodingKeys: String, CodingKey {
        case id
        case name
        case type
        case canonicalId = "canonical_id"
        case limit
        case cost
        case go
        case family
        case knowledge
        case releaseDate = "release_date"
        case lastUpdated = "last_updated"
        case description
        case openWeights = "open_weights"
    }

    /// 界面展示名；`name` 缺失时退回 `id`。
    var displayName: String {
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? id : trimmed
    }

    var inputPrice: Double? { cost?.text?.input?.price }
    var outputPrice: Double? { cost?.text?.output?.price }
    var cacheReadPrice: Double? { cost?.text?.input?.cache?.read }

    /// 存在时段倍率时返回最大的那个倍率，用于行内 `×N` 角标。
    var peakMultiplier: Double? {
        cost?.multipliers?.compactMap(\.factor).max()
    }

    var hasPeakMultiplier: Bool {
        guard let peakMultiplier else { return false }
        return peakMultiplier != 1
    }

    /// 是否免费：输入与输出单价都明确为 0（不是缺失）。
    var isFree: Bool {
        inputPrice == 0 && outputPrice == 0
    }

    /// 是否参与「购买力」排名的 LLM。
    /// 只有 chat 类才按对话量消耗 token，decision / embedding 的用法完全不同，
    /// 混在一起排名会误导；它们单独成区、只列参数。
    var isRankedLLM: Bool {
        type == "chat"
    }

    /// 基准单价。API 返回的是**低谷价**，倍率是加价（例：DeepSeek 高峰 ×2）。
    /// 页面排序与条形默认都用这个基准价，保证视觉上与其他模型同口径。
    var effectiveInputPrice: Double? {
        Self.sanitized(inputPrice)
    }

    var effectiveOutputPrice: Double? {
        Self.sanitized(outputPrice)
    }

    private static func sanitized(_ price: Double?) -> Double? {
        guard let price, price.isFinite, price >= 0 else { return nil }
        return price
    }

    /// 高峰时段的周占比（0...1），用于详情面板展示「每周高峰多少小时」。
    var peakHoursShare: Double {
        OpenCodeGoMultiplierSchedule.peakShare(for: cost?.multipliers)
    }

    /// 高峰时段的最大倍率，用于行内角标（如 `↑×2`）。
    var peakFactor: Double? {
        OpenCodeGoMultiplierSchedule.maxFactor(for: cost?.multipliers)
    }
}

/// 把 `cost.multipliers` 的声明式时段条件换算成可用的统计量。
///
/// 设计目标是**不写死任何具体倍率或时段**：无论服务端将来给 ×3、×5，还是换成
/// 另一批星期 / 小时区间，只要条件仍是「星期集合 × 小时区间」这种形态，
/// 这里的算法就直接适用，cc-bar 不需要跟着改。
///
/// 做法是把一周离散成 `7 × 24 = 168` 个小时槽，逐槽求命中规则里的最大倍率，
/// 再做加权统计。一年只有 168 个槽，计算量可以忽略，也不必推导解析式。
nonisolated enum OpenCodeGoMultiplierSchedule {
    static let slotsPerWeek = 7 * 24

    /// 一周槽位的倍率表，索引 0 = 周一 00:00 UTC，依次递进。
    static func weeklyFactors(_ multipliers: [OpenCodeGoModel.Cost.Multiplier]?) -> [Double] {
        guard let multipliers, !multipliers.isEmpty else {
            return Array(repeating: 1, count: slotsPerWeek)
        }
        return (0..<slotsPerWeek).map { index in
            let weekday = index / 24      // 0 = 周一
            let hour = index % 24
            // 同一槽命中多条规则时取最大倍率：加价按最不利的那条算，
            // 与「可能最贵」的直觉一致，也不会因为规则重叠而低估。
            // 过滤掉非正数（0 / 负数无法解释为倍率），保留 <1 的折扣值。
            return multipliers
                .filter { matches($0.when, weekday: weekday, hour: hour) }
                .compactMap(\.factor)
                .filter { $0.isFinite && $0 > 0 }
                .max() ?? 1
        }
    }

    /// 存在**加价**的时段占整周的比例（0...1）。用于详情面板的时长展示。
    ///
    /// 只统计 `> 1` 的槽：倍率语义是「相对基准价的倍数」，`0.5` 表示打折而非高峰。
    /// 若将来服务端真的给出折扣型倍率，这里不会把它误算成高峰。
    static func peakShare(for multipliers: [OpenCodeGoModel.Cost.Multiplier]?) -> Double {
        let factors = weeklyFactors(multipliers)
        let peakSlots = factors.filter { $0 > 1 }.count
        return Double(peakSlots) / Double(slotsPerWeek)
    }

    /// 规则里的最大倍率，用于角标。无规则时为 nil。
    static func maxFactor(for multipliers: [OpenCodeGoModel.Cost.Multiplier]?) -> Double? {
        guard let multipliers, !multipliers.isEmpty else { return nil }
        let factors = multipliers.compactMap(\.factor).filter { $0.isFinite && $0 > 0 }
        guard let max = factors.max(), max != 1 else { return nil }
        return max
    }

    // MARK: - 条件匹配

    /// `weekday` 0 = 周一 … 6 = 周日；`hour` 取 0...23（UTC）。
    private static func matches(
        _ when: OpenCodeGoModel.Cost.Multiplier.When?,
        weekday: Int,
        hour: Int
    ) -> Bool {
        guard let when else { return false }

        if let days = when.utcDays, !matches(days: days, weekday: weekday) { return false }

        let hasTimeClause = when.any != nil || when.all != nil
        if !hasTimeClause {
            // 只给了星期条件（如「周末」），整天命中。
            return true
        }
        if let any = when.any, !any.isEmpty {
            guard any.contains(where: { matches(clause: $0, weekday: weekday, hour: hour) }) else {
                return false
            }
        }
        if let all = when.all, !all.isEmpty {
            guard all.allSatisfy({ matches(clause: $0, weekday: weekday, hour: hour) }) else {
                return false
            }
        }
        return true
    }

    private static func matches(
        clause: OpenCodeGoModel.Cost.Multiplier.Clause,
        weekday: Int,
        hour: Int
    ) -> Bool {
        if let days = clause.utcDays, !matches(days: days, weekday: weekday) { return false }
        if let hours = clause.utcHours, !matches(hours: hours, hour: hour) { return false }

        if let any = clause.any, !any.isEmpty {
            guard any.contains(where: { matches(clause: $0, weekday: weekday, hour: hour) }) else {
                return false
            }
        }
        if let all = clause.all, !all.isEmpty {
            guard all.allSatisfy({ matches(clause: $0, weekday: weekday, hour: hour) }) else {
                return false
            }
        }
        // 叶子节点既无 days 也无 hours 且无子句时视为不命中，避免空对象误配整周。
        let isLeaf = clause.utcDays == nil && clause.utcHours == nil
            && clause.any == nil && clause.all == nil
        return !isLeaf
    }

    private static func matches(days: OpenCodeGoModel.Cost.Multiplier.DayCondition, weekday: Int) -> Bool {
        guard let list = days.in, !list.isEmpty else { return true }
        let names = ["mon", "tue", "wed", "thu", "fri", "sat", "sun"]
        guard weekday >= 0, weekday < names.count else { return false }
        return list.contains { $0.lowercased() == names[weekday] }
    }

    /// 小时条件按半开区间 `[gte, lt)` 判断。支持跨午夜（如 `gte: "22:00", lt: "06:00"`）。
    private static func matches(hours: OpenCodeGoModel.Cost.Multiplier.HourCondition, hour: Int) -> Bool {
        let gte = parseHour(hours.gte)
        let lt = parseHour(hours.lt)
        switch (gte, lt) {
        case let (start?, end?):
            return start <= end
                ? (hour >= start && hour < end)
                : (hour >= start || hour < end)
        case let (start?, nil):
            return hour >= start
        case let (nil, end?):
            return hour < end
        case (nil, nil):
            return true
        }
    }

    /// `"01:00"` → 1。只取整点，忽略分钟（API 目前都是整点边界）。
    private static func parseHour(_ raw: String?) -> Int? {
        guard let raw, !raw.isEmpty else { return nil }
        let head = raw.split(separator: ":").first.map(String.init) ?? raw
        guard let value = Int(head), (0...24).contains(value) else { return nil }
        return value == 24 ? 24 : value
    }
}

/// OpenCode Go 的套餐档位。API 不返回用户实际属于哪档，只能由用户手选。
nonisolated enum OpenCodeGoTier: String, CaseIterable, Identifiable, Sendable {
    case go
    case goPlus
    case goTeams

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .go: return "Go"
        case .goPlus: return "Go Plus"
        case .goTeams: return "Go Teams"
        }
    }

    /// 该档位下这个模型的月额度（美元）；模型没有对应字段时为 nil。
    func monthlyAllowance(_ model: OpenCodeGoModel) -> Double? {
        guard let usage = model.go?.monthlyUsage else { return nil }
        switch self {
        case .go: return usage.go
        case .goPlus: return usage.goPlus
        case .goTeams: return usage.goTeams
        }
    }
}

/// `inference/go/v1/models` 的取数与解析。无需 API key。
nonisolated enum OpenCodeGoModelsClient {
    private static let modelsURL = URL(string: "https://opencode.ai/inference/go/v1/models")!

    static func fetch(session: URLSession? = nil) async -> Result<[OpenCodeGoModel], QuotaError> {
        var request = URLRequest(url: modelsURL)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("cc-bar", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 15

        let data: Data
        do {
            let (body, response) = try await NetworkProxy.data(for: request, session: session)
            guard let http = response as? HTTPURLResponse else {
                return .failure(.transport("non-http response"))
            }
            guard (200...299).contains(http.statusCode) else {
                let msg = String(data: body, encoding: .utf8) ?? "status \(http.statusCode)"
                return .failure(.http(http.statusCode, msg))
            }
            data = body
        } catch {
            return .failure(.from(transport: error))
        }

        switch parse(data: data) {
        case .success(let models):
            return .success(models)
        case .failure(let error):
            return .failure(error)
        }
    }

    /// 单独拆出来便于单测：只关心 JSON 到模型的映射。
    static func parse(data: Data) -> Result<[OpenCodeGoModel], QuotaError> {
        let root: ModelsResponse
        do {
            root = try JSONDecoder().decode(ModelsResponse.self, from: data)
        } catch {
            return .failure(.decode("models response is not decodable: \(error.localizedDescription)"))
        }
        // `id` 是行身份，缺了就没法展示；其余字段缺失都保留该行。
        let models = root.data.filter { !$0.id.isEmpty }
        guard !models.isEmpty else {
            return .failure(.decode("models response has no usable entries"))
        }
        return .success(models)
    }

    private struct ModelsResponse: Decodable {
        let data: [OpenCodeGoModel]
    }
}

/// Go 模型目录的内存状态与磁盘缓存。
///
/// 自动刷新间隔取 5 小时：价格变动远慢于额度，没必要跟着额度刷新链路走；
/// 手动刷新随时可用，不受间隔限制。失败保留上次成功的数据，不清空页面。
@Observable
@MainActor
final class OpenCodeGoModelsStore {
    static let shared = OpenCodeGoModelsStore()

    /// 自动刷新间隔。进入页面或页面可见期间到点才拉取，退出 App 不后台轮询。
    static let refreshInterval: TimeInterval = 5 * 3600

    /// 429 退避时长。与 `PricingCatalogStore.failureRetryInterval` 保持一致：
    /// 被限流后先等一段时间，不因为切页面或点刷新就立刻重试。
    static let rateLimitBackoff: TimeInterval = 30 * 60

    private(set) var models: [OpenCodeGoModel] = []
    private(set) var fetchedAt: Date?
    private(set) var isRefreshing = false
    private(set) var lastError: String?
    /// 429 退避截止时间。`AGENTS.md` 要求手动刷新也不得绕过限流。
    private(set) var backoffUntil: Date?

    private var refreshTask: Task<Void, Never>?

    private init() {
        let cached = OpenCodeGoModelsCache.load()
        models = cached?.models ?? []
        fetchedAt = cached?.fetchedAt
    }

    /// 缓存缺失或已超过 `refreshInterval` 时才联网。退避期内直接跳过。
    func refreshIfNeeded() async {
        guard !isRefreshing, !isBackingOff else { return }
        if let fetchedAt, Date().timeIntervalSince(fetchedAt) < Self.refreshInterval, !models.isEmpty {
            return
        }
        await refresh()
    }

    /// 手动刷新是否被 429 退避挡住。视图据此禁用按钮并显示剩余时间。
    var isBackingOff: Bool {
        guard let backoffUntil else { return false }
        return backoffUntil > Date()
    }

    /// 手动 / 定时强制刷新。并发调用复用同一个任务。
    ///
    /// 注意不要把 `refreshTask = nil` 放在 `await` 之后：那段时间窗口里
    /// 第二次调用会拿到一个**已完成**的 task 就直接返回，等于漏掉这次刷新。
    /// 这里让任务自己在结束时清空引用，`await` 只负责等结果。
    func refresh() async {
        // 退避期内连手动刷新也不放行：429 是服务端限流，重试只会延长封禁。
        guard !isBackingOff else { return }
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

    private func performRefresh() async {
        isRefreshing = true
        defer { isRefreshing = false }

        switch await OpenCodeGoModelsClient.fetch() {
        case .success(let fetched):
            models = fetched.sorted { lhs, rhs in
                let left = lhs.outputPrice ?? -.infinity
                let right = rhs.outputPrice ?? -.infinity
                if left != right { return left > right }
                return lhs.displayName.localizedStandardCompare(rhs.displayName) == .orderedAscending
            }
            fetchedAt = Date()
            lastError = nil
            backoffUntil = nil
            AppLog.info(.pricing, "go models refreshed count=\(fetched.count)")
            if let fetchedAt {
                OpenCodeGoModelsCache.save(models: models, fetchedAt: fetchedAt)
            }
        case .failure(let error):
            // UI 存 `userMessage`（短、可读、带下一步），技术串只进日志。
            // 规则见 `QuotaModels.swift` 的「用户可见文案」：`description` 是诊断串，
            // 直接展示会变成 `network: proxyUnavailable` 或原始响应体。
            lastError = error.userMessage
            if error.isRateLimited {
                backoffUntil = Date().addingTimeInterval(Self.rateLimitBackoff)
                AppLog.warn(.pricing, "go models rate limited, backing off")
            } else {
                AppLog.warn(.pricing, "go models refresh failed: \(Redact.message(error.description))")
            }
        }
    }
}

/// `opencode-go-models.json` 磁盘缓存，风格对齐 `Core/Storage/QuotaCache.swift`。
nonisolated enum OpenCodeGoModelsCache {
    private static let fileName = "opencode-go-models.json"
    private static let bundleDirectory = "CCBar"
    /// v2：`Multiplier` 增加 `when` 条件树。v1 缓存只存了 `factor`，
    /// 缺 `when` 就没法算高峰占比，必须作废重拉（判断见 `load`）。
    private static let currentVersion = 2

    private struct Payload: Codable {
        var version: Int
        var fetchedAt: Date
        var models: [OpenCodeGoModel]
    }

    /// 编解码策略。`save` / `load` 必须共用这一对，否则自己写出的缓存解不回来：
    /// 只用默认 `JSONDecoder` 会期望数字时间戳，在 `fetchedAt` 处报 typeMismatch，
    /// 被 `try?` 静默当成「没有缓存」——重启后 5 小时刷新策略失效，离线时页面为空。
    private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    private static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    /// 编解码往返，单测直接验证两边策略一致。
    static func encodeForTesting(_ models: [OpenCodeGoModel], fetchedAt: Date) throws -> Data {
        try makeEncoder().encode(Payload(version: currentVersion, fetchedAt: fetchedAt, models: models))
    }

    static func decodeForTesting(_ data: Data) throws -> (models: [OpenCodeGoModel], fetchedAt: Date)? {
        guard let payload = try? makeDecoder().decode(Payload.self, from: data),
              payload.version == currentVersion,
              !payload.models.isEmpty
        else { return nil }
        return (payload.models, payload.fetchedAt)
    }

    static func load() -> (models: [OpenCodeGoModel], fetchedAt: Date)? {
        guard let data = try? Data(contentsOf: cacheFileURL()) else { return nil }
        return try? decodeForTesting(data)
    }

    static func save(models: [OpenCodeGoModel], fetchedAt: Date) {
        // 编码与写盘移出主线程：37 条模型 + 原子写不值得占用 MainActor。
        let payload = Payload(version: currentVersion, fetchedAt: fetchedAt, models: models)
        let url = cacheFileURL()
        Task.detached(priority: .utility) {
            do {
                let dir = url.deletingLastPathComponent()
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let data = try makeEncoder().encode(payload)
                try data.write(to: url, options: [.atomic])
            } catch {
                AppLog.warn(.pricing, "go models cache write failed: \(error.localizedDescription)")
            }
        }
    }

    static func cacheFileURL() -> URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support", isDirectory: true)
        return support
            .appendingPathComponent(bundleDirectory, isDirectory: true)
            .appendingPathComponent(fileName, isDirectory: false)
    }
}
