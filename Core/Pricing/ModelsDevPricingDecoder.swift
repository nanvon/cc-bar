import Foundation

/// 解析 models.dev 的 `api.json`。
///
/// 顶层结构是 `{providerId: {models: {modelId: {cost: {...}}}}}`。同一 modelId 会在几十个转售商
/// provider 下重复出现且价格未必相同（如某些 Claude 型号在 venice/azure/aihubmix 等渠道都有条目），
/// 必须限定只取官方 provider，不能随便取第一个匹配。用 `JSONSerialization` 而非 `Decodable`，
/// 单条脏数据跳过即可，不拖垮整个 feed。
nonisolated enum ModelsDevPricingDecoder {
    /// 同名模型跨官方 provider 出现时，保持这个显式优先级；不要使用 Set 遍历顺序。
    nonisolated private static let allowedProviders = ["anthropic", "openai", "deepseek"]

    /// 「模型」页要展示的 provider，顺序即页内切换顺序。
    /// 只保留这几个：全量 327 个 provider 解码后体积过大，而页面只需要订阅服务对应的官方目录。
    nonisolated static let catalogProviderIDs = ["anthropic", "openai", "google", "commandcode"]

    nonisolated private struct Candidate {
        let key: String
        let providerPriority: Int
        let price: ModelPrice
    }

    /// - Returns: Standard / Fast 两套归一化价格（models.dev 原生单位为 USD / 百万 token）。
    /// - Throws: `PricingCatalogError.notAnObject` 顶层不是 JSON 对象；
    ///           `PricingCatalogError.emptyFeed` 解析后一条可用条目都没有。
    nonisolated static func decode(_ data: Data) throws -> DecodedPricingRates {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw PricingCatalogError.notAnObject
        }

        var standardCandidates: [Candidate] = []
        var codexFastCandidates: [Candidate] = []
        var claudeFastCandidates: [Candidate] = []
        for (providerPriority, providerId) in allowedProviders.enumerated() {
            guard let providerEntry = root[providerId] as? [String: Any],
                  let models = providerEntry["models"] as? [String: Any]
            else { continue }
            for (modelId, value) in models {
                guard let entry = value as? [String: Any] else { continue }
                if let cost = entry["cost"] as? [String: Any],
                   let price = parseRates(cost) {
                    standardCandidates.append(.init(
                        key: modelId,
                        providerPriority: providerPriority,
                        price: price
                    ))
                }
                if let experimental = entry["experimental"] as? [String: Any],
                   let modes = experimental["modes"] as? [String: Any],
                   let fast = modes["fast"] as? [String: Any],
                   let cost = fast["cost"] as? [String: Any],
                   let price = parseRates(cost) {
                    let candidate = Candidate(
                        key: modelId,
                        providerPriority: providerPriority,
                        price: price
                    )
                    switch providerId {
                    case "openai": codexFastCandidates.append(candidate)
                    case "anthropic": claudeFastCandidates.append(candidate)
                    default: break
                    }
                }
            }
        }

        let standard = resolve(standardCandidates)
        let codexFast = resolve(codexFastCandidates)
        let claudeFast = resolve(claudeFastCandidates)
        guard !standard.isEmpty else { throw PricingCatalogError.emptyFeed }
        return DecodedPricingRates(
            standard: standard,
            codexFast: codexFast,
            claudeFast: claudeFast,
            providerCatalogs: parseCatalogs(root)
        )
    }

    /// 从同一份 `api.json` 里顺带切出展示目录，不额外请求、不额外解码。
    /// 单条脏数据跳过；`status == "deprecated"` 的已下线模型不进目录，避免拿历史价和新模型一起排名。
    nonisolated private static func parseCatalogs(_ root: [String: Any]) -> [String: ProviderCatalog] {
        var catalogs: [String: ProviderCatalog] = [:]
        for providerID in catalogProviderIDs {
            guard let providerEntry = root[providerID] as? [String: Any],
                  let models = providerEntry["models"] as? [String: Any]
            else { continue }

            let parsed: [CatalogModel] = models.compactMap { modelId, value in
                guard let entry = value as? [String: Any] else { return nil }
                if let status = entry["status"] as? String, status == "deprecated" { return nil }

                let cost = entry["cost"] as? [String: Any]
                let limit = entry["limit"] as? [String: Any]
                let modalities = entry["modalities"] as? [String: Any]
                let outputs = modalities?["output"] as? [String] ?? []
                let declaredType = entry["type"] as? String

                return CatalogModel(
                    id: modelId,
                    name: nonEmpty(entry["name"] as? String) ?? modelId,
                    type: normalizedType(declared: declaredType, outputs: outputs),
                    inputPrice: number(cost?["input"]),
                    outputPrice: number(cost?["output"]),
                    cacheReadPrice: number(cost?["cache_read"]),
                    contextLimit: integer(limit?["context"]),
                    outputLimit: integer(limit?["output"]),
                    family: nonEmpty(entry["family"] as? String),
                    knowledge: nonEmpty(entry["knowledge"] as? String),
                    releaseDate: nonEmpty(entry["release_date"] as? String),
                    lastUpdated: nonEmpty(entry["last_updated"] as? String),
                    description: nonEmpty(entry["description"] as? String),
                    openWeights: entry["open_weights"] as? Bool
                )
            }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }

            guard !parsed.isEmpty else { continue }
            let name = nonEmpty(providerEntry["name"] as? String) ?? providerID
            catalogs[providerID] = ProviderCatalog(providerID: providerID, name: name, models: parsed)
        }
        return catalogs
    }

    /// models.dev 的 `type` 只标注非对话模型；没有 `type` 且有文本输出的一律视为 chat。
    nonisolated private static func normalizedType(declared: String?, outputs: [String]) -> String {
        if let declared, !declared.isEmpty { return declared }
        return outputs.contains("text") ? "chat" : "other"
    }

    nonisolated private static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    nonisolated private static func number(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber, number.doubleValue.isFinite else { return nil }
        return number.doubleValue
    }

    nonisolated private static func integer(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, number.doubleValue.isFinite, number.doubleValue > 0 else {
            return nil
        }
        return number.intValue
    }

    private static func resolve(_ candidates: [Candidate]) -> [String: ModelPrice] {
        let orderedCandidates = candidates.sorted {
            $0.key == $1.key ? $0.providerPriority < $1.providerPriority : $0.key < $1.key
        }
        var result: [String: ModelPrice] = [:]
        // 裸名（normalize 后等于自身）优先写入。
        for candidate in orderedCandidates where Pricing.normalize(model: candidate.key) == candidate.key {
            guard result[candidate.key] == nil else { continue }
            result[candidate.key] = candidate.price
        }
        // 日期后缀等变体只在裸名缺失时兜底填坑，避免多个快照互相覆盖出不确定的价格。
        for candidate in orderedCandidates {
            let normalized = Pricing.normalize(model: candidate.key)
            guard result[normalized] == nil else { continue }
            result[normalized] = candidate.price
        }

        return result
    }

    /// `input`/`output` 必须同时存在才纳入；`cache_read`/`cache_write` 缺失按 0（不猜价格）。
    nonisolated private static func parseRates(_ cost: [String: Any]) -> ModelPrice? {
        guard let input = decimal(cost["input"]), let output = decimal(cost["output"]) else { return nil }
        let cacheRead = decimal(cost["cache_read"]) ?? 0
        let cacheCreation = decimal(cost["cache_write"]) ?? 0
        return ModelPrice(input: input, output: output, cacheRead: cacheRead, cacheCreation: cacheCreation)
    }

    nonisolated private static func decimal(_ value: Any?) -> Decimal? {
        guard let number = value as? NSNumber else { return nil }
        return Decimal(number.doubleValue)
    }
}
