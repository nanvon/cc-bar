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

        /// 时段倍率（如东八区工作日高峰 ×2）。`when` 结构复杂且只用于标注，不解析。
        struct Multiplier: Codable, Sendable, Equatable {
            let factor: Double?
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

    private enum CodingKeys: String, CodingKey {
        case id
        case name
        case type
        case canonicalId = "canonical_id"
        case limit
        case cost
        case go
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

    /// 计入高峰倍率后的有效单价：非高峰价 × 最大倍率。
    /// 用于「购买力」排序与条形长度，让 `×2` 的模型按实际可能付的钱参与比较。
    var effectiveInputPrice: Double? {
        Self.scaled(inputPrice, by: peakMultiplier)
    }

    var effectiveOutputPrice: Double? {
        Self.scaled(outputPrice, by: peakMultiplier)
    }

    private static func scaled(_ price: Double?, by multiplier: Double?) -> Double? {
        guard let price, price.isFinite, price >= 0 else { return nil }
        guard let multiplier, multiplier.isFinite, multiplier > 0 else { return price }
        return price * multiplier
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

    private(set) var models: [OpenCodeGoModel] = []
    private(set) var fetchedAt: Date?
    private(set) var isRefreshing = false
    private(set) var lastError: String?

    private var refreshTask: Task<Void, Never>?

    private init() {
        let cached = OpenCodeGoModelsCache.load()
        models = cached?.models ?? []
        fetchedAt = cached?.fetchedAt
    }

    /// 缓存缺失或已超过 `refreshInterval` 时才联网。
    func refreshIfNeeded() async {
        guard !isRefreshing else { return }
        if let fetchedAt, Date().timeIntervalSince(fetchedAt) < Self.refreshInterval, !models.isEmpty {
            return
        }
        await refresh()
    }

    /// 手动 / 定时强制刷新。并发调用复用同一个任务。
    func refresh() async {
        if let refreshTask {
            await refreshTask.value
            return
        }
        let task = Task { [weak self] in
            guard let self else { return }
            await self.performRefresh()
        }
        refreshTask = task
        await task.value
        refreshTask = nil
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
            AppLog.info(.pricing, "go models refreshed count=\(fetched.count)")
            if let fetchedAt {
                OpenCodeGoModelsCache.save(models: models, fetchedAt: fetchedAt)
            }
        case .failure(let error):
            lastError = error.description
            AppLog.warn(.pricing, "go models refresh failed: \(error.description)")
        }
    }
}

/// `opencode-go-models.json` 磁盘缓存，风格对齐 `Core/Storage/QuotaCache.swift`。
nonisolated enum OpenCodeGoModelsCache {
    private static let fileName = "opencode-go-models.json"
    private static let bundleDirectory = "CCBar"
    private static let currentVersion = 1

    private struct Payload: Codable {
        var version: Int
        var fetchedAt: Date
        var models: [OpenCodeGoModel]
    }

    static func load() -> (models: [OpenCodeGoModel], fetchedAt: Date)? {
        guard let data = try? Data(contentsOf: cacheFileURL()),
              let payload = try? JSONDecoder().decode(Payload.self, from: data),
              payload.version == currentVersion,
              !payload.models.isEmpty
        else { return nil }
        return (payload.models, payload.fetchedAt)
    }

    static func save(models: [OpenCodeGoModel], fetchedAt: Date) {
        // 编码与写盘移出主线程：37 条模型 + 原子写不值得占用 MainActor。
        let payload = Payload(version: currentVersion, fetchedAt: fetchedAt, models: models)
        let url = cacheFileURL()
        Task.detached(priority: .utility) {
            do {
                let dir = url.deletingLastPathComponent()
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys]
                encoder.dateEncodingStrategy = .iso8601
                let data = try encoder.encode(payload)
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
