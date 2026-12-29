import Foundation

/// 独立存储纯本地模式下的手动额度记录（`~/Library/Application Support/CCBar/manual-quota.json`）。
/// 与 `quota-cache.json`、`quota-history-today.json`、`quota-cycle-history.json` 完全隔离，
/// 不污染官方采样历史与周期统计。
enum ManualQuotaStorage {
    nonisolated private static let fileName = "manual-quota.json"
    nonisolated private static let bundleDirectory = "CCBar"

    nonisolated static func load() -> ManualQuotaPayload {
        guard !AppRuntime.isRunningUnitTests else { return ManualQuotaPayload() }
        return load(from: fileURL())
    }

    nonisolated static func load(from url: URL) -> ManualQuotaPayload {
        guard let data = try? Data(contentsOf: url) else {
            return ManualQuotaPayload()
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let payload = try? decoder.decode(ManualQuotaPayload.self, from: data) else {
            return ManualQuotaPayload()
        }
        return payload
    }

    nonisolated static func save(_ payload: ManualQuotaPayload) throws {
        guard !AppRuntime.isRunningUnitTests else { return }
        try save(payload, to: fileURL())
    }

    nonisolated static func save(_ payload: ManualQuotaPayload, to url: URL) throws {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(payload)
        try data.write(to: url, options: [.atomic])
    }

    nonisolated static func fileURL() -> URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support", isDirectory: true)
        return support
            .appendingPathComponent(bundleDirectory, isDirectory: true)
            .appendingPathComponent(fileName, isDirectory: false)
    }
}
