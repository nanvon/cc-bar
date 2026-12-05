import Foundation

/// 价格目录与缓存指纹的最小查价身份。model 在初始化时统一归一化。
nonisolated struct PricingUsageKey: Sendable, Hashable {
    let app: UsageApp
    let model: String
    let speed: UsageSpeed

    init(app: UsageApp, model: String, speed: UsageSpeed) {
        self.app = app
        self.model = Pricing.pricingKey(model: model)
        self.speed = speed
    }

    var persistedKey: String {
        "\(app.rawValue)|\(speed.rawValue)|\(model)"
    }
}

/// models.dev 目录里的一个模型，只服务「模型」页展示，不参与本地计价。
///
/// 与 `OpenCodeGoModel` 的区别：字段在这里已拍平成一层的 `Double` / `Int`，
/// 不再保留服务端的嵌套结构；两种数据源在 UI 层再归一成 `CatalogRowModel`。
nonisolated struct CatalogModel: Sendable, Codable, Equatable, Identifiable {
    var id: String
    var name: String
    /// 归一后的类型：`chat` / `embedding` / `image` / `speech` / `realtime` / `other`。
    var type: String
    var inputPrice: Double?
    var outputPrice: Double?
    var cacheReadPrice: Double?
    var contextLimit: Int?
    var outputLimit: Int?
    var family: String?
    var knowledge: String?
    var releaseDate: String?
    var lastUpdated: String?
    var description: String?
    var openWeights: Bool?
}

/// models.dev 里一个 provider 的模型目录。
nonisolated struct ProviderCatalog: Sendable, Codable, Equatable {
    var providerID: String
    var name: String
    var models: [CatalogModel]
}

/// 单次远端解码结果。Standard 与两种 App 的 Fast 必须分开保存，不能跨档位或跨 App 兜底。
nonisolated struct DecodedPricingRates: Sendable, Equatable {
    var standard: [String: ModelPrice] = [:]
    var codexFast: [String: ModelPrice] = [:]
    var claudeFast: [String: ModelPrice] = [:]
    /// provider 维度的展示目录，仅 models.dev 解码器填充；计价链路不读它。
    var providerCatalogs: [String: ProviderCatalog] = [:]
}

/// 单个远端价格源（LiteLLM / models.dev）的内存态与磁盘态。
/// 三份 rates 的 key 都是归一化后的模型名（`Pricing.normalize(model:)`），value 已换算成
/// 「USD / 百万 token」，与本地 `Pricing` 同单位，可直接比较、直接用于计价。
nonisolated struct PricingSourceState: Sendable, Codable {
    var etag: String?
    var fetchedAt: Date?
    var failedAt: Date?
    /// 429 退避截止时间。与 `failedAt` 分开：普通失败可被用户手动重试，
    /// 429 是服务端限流，任何入口都不得绕过（见 `AGENTS.md`）。
    var backoffUntil: Date?
    var standardRates: [String: ModelPrice] = [:]
    /// Fast 价格采用 last-known 合并语义：上游移除已下线型号时仍保留历史日志计价能力。
    var codexFastRates: [String: ModelPrice] = [:]
    var claudeFastRates: [String: ModelPrice] = [:]
    /// provider 维度的展示目录。只有 models.dev 有；缓存里缺这个字段时按空处理，
    /// 不需要因此升级版本号（老缓存重新拉一次就会补上，但计价不受影响）。
    var providerCatalogs: [String: ProviderCatalog] = [:]

    /// 显式解码：`providerCatalogs` 是后加字段，老缓存没有这个键。
    /// 合成的 `Decodable` 不会在缺键时使用属性默认值，会让整份缓存解码失败、
    /// 连带丢掉已缓存的计价数据；这里对新增字段用 `decodeIfPresent` 保持向后兼容。
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        etag = try container.decodeIfPresent(String.self, forKey: .etag)
        fetchedAt = try container.decodeIfPresent(Date.self, forKey: .fetchedAt)
        failedAt = try container.decodeIfPresent(Date.self, forKey: .failedAt)
        backoffUntil = try container.decodeIfPresent(Date.self, forKey: .backoffUntil)
        standardRates = try container.decodeIfPresent([String: ModelPrice].self, forKey: .standardRates) ?? [:]
        codexFastRates = try container.decodeIfPresent([String: ModelPrice].self, forKey: .codexFastRates) ?? [:]
        claudeFastRates = try container.decodeIfPresent([String: ModelPrice].self, forKey: .claudeFastRates) ?? [:]
        providerCatalogs = try container.decodeIfPresent([String: ProviderCatalog].self, forKey: .providerCatalogs) ?? [:]
    }

    init() {}

    init(
        etag: String? = nil,
        fetchedAt: Date? = nil,
        failedAt: Date? = nil,
        backoffUntil: Date? = nil,
        standardRates: [String: ModelPrice] = [:],
        codexFastRates: [String: ModelPrice] = [:],
        claudeFastRates: [String: ModelPrice] = [:],
        providerCatalogs: [String: ProviderCatalog] = [:]
    ) {
        self.etag = etag
        self.fetchedAt = fetchedAt
        self.failedAt = failedAt
        self.backoffUntil = backoffUntil
        self.standardRates = standardRates
        self.codexFastRates = codexFastRates
        self.claudeFastRates = claudeFastRates
        self.providerCatalogs = providerCatalogs
    }
}

/// `pricing-catalog.json` 的持久化结构。
nonisolated struct PricingCatalogCachePayload: Sendable, Codable {
    /// version 管结构兼容性；内容是否可信由各源自身的 etag/fetchedAt 判断，不需要额外指纹。
    static let currentVersion = 2

    var version: Int = PricingCatalogCachePayload.currentVersion
    var liteLLM: PricingSourceState = .init()
    var modelsDev: PricingSourceState = .init()
    /// 缺价触发刷新的持久化冷却，key 为 `app|speed|normalizedModel`。
    var missingRefreshAttempts: [String: Date] = [:]
}

/// 解码远端 JSON 失败或结果为空时抛出，触发调用方「不覆盖旧缓存」的保护逻辑。
nonisolated enum PricingCatalogError: Error {
    case notAnObject
    case emptyFeed
}
