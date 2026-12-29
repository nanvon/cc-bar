import Foundation

/// 支持手动填入额度的服务：仅限支持纯本地模式的 3 个主服务。
nonisolated enum ManualQuotaSupport {
    static let supportedApps: [QuotaApp] = [.codex, .claude, .antigravity]

    static func supports(_ app: QuotaApp) -> Bool {
        supportedApps.contains(app)
    }
}

/// 手动录入的数值口径（编辑弹窗顶部全局切换，记住上次选择）。
nonisolated enum ManualQuotaInputMode: String, Sendable, Codable, CaseIterable, Identifiable {
    case remaining
    case used

    var id: String { rawValue }
}

/// 手动额度窗口类型。
nonisolated enum ManualQuotaWindowKind: String, Sendable, Codable, CaseIterable, Identifiable {
    case fiveHour
    case weekly

    var id: String { rawValue }

    var windowSeconds: Int {
        switch self {
        case .fiveHour: return 5 * 3600
        case .weekly: return 7 * 24 * 3600
        }
    }

    var staleThresholdSeconds: TimeInterval {
        switch self {
        case .fiveHour: return 3600
        case .weekly: return 24 * 3600
        }
    }

    var expiredThresholdSeconds: TimeInterval {
        switch self {
        case .fiveHour: return 5 * 3600
        case .weekly: return 7 * 24 * 3600
        }
    }

    var limitKind: QuotaLimitKind {
        switch self {
        case .fiveHour: return .fiveHour
        case .weekly: return .weekly
        }
    }
}

/// 手动额度条目的新鲜度分档。
nonisolated enum ManualQuotaFreshness: String, Sendable, Equatable {
    /// 正常（未过重置时间，且录入时间在较旧阈值内）
    case fresh
    /// 较旧（5H 超 1 小时 / 周超 24 小时）
    case stale
    /// 已过期（5H 超 5 小时 / 周超 7 天）
    case expired
    /// 已过重置时间（resetsAt != nil && now >= resetsAt）
    case expiredReset

    var isExpired: Bool {
        self == .expired || self == .expiredReset
    }
}

/// 单个手动额度窗口记录。
nonisolated struct ManualQuotaWindowEntry: Sendable, Equatable, Codable {
    /// 内部统一存 0–100 的剩余百分比。
    var remainingPercent: Double
    /// 绝对重置时刻（可空）。
    var resetsAt: Date?
    /// 本次录入时间。
    var recordedAt: Date
    /// 当前周期起点，用于周期归属与本机用量统计。
    var cycleStartAt: Date?
    /// 本周期内按多次录入累计的净消耗百分比（只累加下降量，不抵消回升；换周期清零）。
    var netConsumedPercent: Double = 0

    private enum CodingKeys: String, CodingKey {
        case remainingPercent, resetsAt, recordedAt, cycleStartAt, netConsumedPercent
    }

    init(
        remainingPercent: Double,
        resetsAt: Date?,
        recordedAt: Date,
        cycleStartAt: Date?,
        netConsumedPercent: Double = 0
    ) {
        self.remainingPercent = remainingPercent
        self.resetsAt = resetsAt
        self.recordedAt = recordedAt
        self.cycleStartAt = cycleStartAt
        self.netConsumedPercent = netConsumedPercent
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        remainingPercent = try container.decode(Double.self, forKey: .remainingPercent)
        resetsAt = try container.decodeIfPresent(Date.self, forKey: .resetsAt)
        recordedAt = try container.decode(Date.self, forKey: .recordedAt)
        cycleStartAt = try container.decodeIfPresent(Date.self, forKey: .cycleStartAt)
        netConsumedPercent = try container.decodeIfPresent(Double.self, forKey: .netConsumedPercent) ?? 0
    }

    /// 与仓库历史周期 / 提醒逻辑一致的重置时间同周期容差（30 分钟）。
    static let sameCycleToleranceSeconds: TimeInterval = 30 * 60

    func freshness(kind: ManualQuotaWindowKind, now: Date = Date()) -> ManualQuotaFreshness {
        if let resetsAt, now >= resetsAt {
            return .expiredReset
        }
        let age = now.timeIntervalSince(recordedAt)
        if age > kind.expiredThresholdSeconds {
            return .expired
        }
        if age > kind.staleThresholdSeconds {
            return .stale
        }
        return .fresh
    }

    /// 依据周期与重填规则生成保存用的条目。
    /// - 同周期重填（新旧 `resetsAt` 相差 ≤ 30 分钟且旧周期未结束）：保留 `cycleStartAt`，覆盖剩余 %、`resetsAt`、`recordedAt`。
    /// - 重置时间变化 > 30 分钟或旧周期已结束：按新周期处理，`cycleStartAt = min(resetsAt - windowSeconds, now)`。
    /// - 清空 `resetsAt`：同周期内保留原 `cycleStartAt`，`resetsAt` 置空。
    static func resolvedForSave(
        kind: ManualQuotaWindowKind,
        remainingPercent: Double,
        resetsAt: Date?,
        previous: ManualQuotaWindowEntry?,
        now: Date = Date()
    ) -> ManualQuotaWindowEntry {
        let clampedRemaining = max(0, min(100, remainingPercent))
        let windowSeconds = TimeInterval(kind.windowSeconds)

        let computedNewStart = resetsAt.map { min($0.addingTimeInterval(-windowSeconds), now) }

        let sameCycle: Bool
        if let previous {
            let oldCycleEnded = previous.resetsAt.map { now >= $0 } ?? false
            if oldCycleEnded {
                sameCycle = false
            } else if let newReset = resetsAt {
                if let oldReset = previous.resetsAt {
                    sameCycle = abs(newReset.timeIntervalSince(oldReset)) <= sameCycleToleranceSeconds
                } else if let newStart = computedNewStart {
                    // 旧记录没填重置时间：仅当新填周期在旧记录录入前已开始，且距今未超过一个窗口长度，才算同周期
                    sameCycle = newStart <= previous.recordedAt
                        && now.timeIntervalSince(previous.recordedAt) <= windowSeconds
                } else {
                    sameCycle = false
                }
            } else if previous.resetsAt != nil {
                // 旧记录有重置时间、本次主动清空（且未传新的重置时间）：未结束周期内仍属同周期
                sameCycle = true
            } else {
                // 新旧都没填重置时间：超过一个窗口时长后视为进入新周期，避免跨多天无限累计
                sameCycle = now.timeIntervalSince(previous.recordedAt) <= windowSeconds
            }
        } else {
            sameCycle = false
        }

        let cycleStart: Date?
        let netConsumed: Double
        if sameCycle, let previous {
            cycleStart = previous.cycleStartAt ?? computedNewStart ?? previous.recordedAt
            let delta = previous.remainingPercent - clampedRemaining
            netConsumed = previous.netConsumedPercent + max(0, delta)
        } else {
            cycleStart = computedNewStart ?? now
            netConsumed = 0
        }

        return ManualQuotaWindowEntry(
            remainingPercent: clampedRemaining,
            resetsAt: resetsAt,
            recordedAt: now,
            cycleStartAt: cycleStart,
            netConsumedPercent: netConsumed
        )
    }

    func toQuotaWindow(kind: ManualQuotaWindowKind) -> QuotaWindow {
        let clampedRemaining = max(0, min(100, remainingPercent))
        return QuotaWindow(
            usedPercent: max(0, min(100, 100 - clampedRemaining)),
            resetsAt: resetsAt,
            windowSeconds: kind.windowSeconds
        )
    }
}

/// 单个服务的手动额度数据。
nonisolated struct ManualQuotaProviderEntry: Sendable, Equatable, Codable {
    var fiveHour: ManualQuotaWindowEntry?
    var weekly: ManualQuotaWindowEntry?
    var updatedAt: Date

    var hasAnyWindow: Bool {
        fiveHour != nil || weekly != nil
    }

    func entry(for kind: ManualQuotaWindowKind) -> ManualQuotaWindowEntry? {
        switch kind {
        case .fiveHour: return fiveHour
        case .weekly: return weekly
        }
    }

    func freshness(for kind: ManualQuotaWindowKind, now: Date = Date()) -> ManualQuotaFreshness? {
        entry(for: kind)?.freshness(kind: kind, now: now)
    }

    func isAllExpired(now: Date = Date()) -> Bool {
        let states = ManualQuotaWindowKind.allCases.compactMap { freshness(for: $0, now: now) }
        guard !states.isEmpty else { return true }
        return states.allSatisfy(\.isExpired)
    }

    /// 是否有至少一个尚未过期（含 `.fresh` 与 `.stale`）的窗口。
    func hasUnexpiredWindow(now: Date = Date()) -> Bool {
        !isAllExpired(now: now)
    }

    /// 按本周期多次手动录入的累计净消耗估算「1 个周额度 ≈ 多少个 5H」（周累计净消耗 ≥ 5% 时给出）。
    func weeklyToFiveHourRatio() -> WeeklyToFiveHourRatio? {
        guard let fiveHour, let weekly else { return nil }
        let fiveConsumed = Int(fiveHour.netConsumedPercent.rounded())
        let weekConsumed = Int(weekly.netConsumedPercent.rounded())
        guard fiveConsumed > 0, weekConsumed >= 5 else { return nil }
        let ratio = Double(fiveConsumed) / Double(weekConsumed)
        guard ratio > 0.5, ratio < 100 else { return nil }
        return WeeklyToFiveHourRatio(
            ratio: ratio,
            fiveHourConsumedPercent: fiveConsumed,
            weeklyConsumedPercent: weekConsumed
        )
    }

    /// 手动额度模式下内存展示使用的合成账号键（不写入磁盘周期或历史存储）。
    static func manualCycleAccountKey(for usageApp: UsageApp) -> String {
        "manual-primary|\(usageApp.rawValue)"
    }

    /// 构造供内存 `CycleUsageAggregator` 使用的手动周期记录（绝不写入磁盘历史）。
    func manualCycleRecord(for app: QuotaApp, kind: ManualQuotaWindowKind) -> QuotaCycleRecord? {
        guard ManualQuotaSupport.supports(app),
              let usageApp = app.usageApp,
              let windowEntry = entry(for: kind)
        else { return nil }
        let limitKind = kind.limitKind
        let usedPercent = max(0, min(100, 100 - windowEntry.remainingPercent))
        let startAt = windowEntry.cycleStartAt ?? windowEntry.recordedAt
        let endAt = (windowEntry.resetsAt.map { max($0, startAt.addingTimeInterval(60)) })
            ?? startAt.addingTimeInterval(TimeInterval(kind.windowSeconds))
        let key = Self.manualCycleAccountKey(for: usageApp)
        let cycleID = "manual|\(key)|\(kind.rawValue)|\(Int(endAt.timeIntervalSince1970))"
        let segmentID = "\(cycleID)|seg"

        return QuotaCycleRecord(
            id: cycleID,
            accountKey: key,
            app: usageApp,
            limitID: limitKind == .fiveHour ? "five-hour" : "weekly",
            limitKind: limitKind,
            startAt: startAt,
            endAt: endAt,
            scheduledEndAt: endAt,
            firstSampleAt: windowEntry.recordedAt,
            lastSampleAt: windowEntry.recordedAt,
            latestUsedPercent: usedPercent,
            allowanceSegments: [
                QuotaCycleAllowanceSegment(
                    id: segmentID,
                    startAt: startAt,
                    endAt: nil,
                    baselineUsedPercent: 0,
                    latestUsedPercent: usedPercent,
                    maximumUsedPercent: usedPercent,
                    firstSampleAt: windowEntry.recordedAt,
                    lastSampleAt: windowEntry.recordedAt,
                    startReason: .initial
                )
            ],
            source: .manual,
            boundaryQuality: .observed
        )
    }

    /// 按服务合并手动周期的时间范围，生成供内存 `CycleUsageAggregator` 使用的合成账号段。
    static func manualAccountSegments(for cycles: [QuotaCycleRecord]) -> [QuotaCycleAccountSegment] {
        Dictionary(grouping: cycles, by: \.app)
            .compactMap { usageApp, appCycles -> QuotaCycleAccountSegment? in
                guard let startAt = appCycles.map(\.startAt).min(),
                      let endAt = appCycles.map(\.endAt).max()
                else { return nil }
                let accountKey = manualCycleAccountKey(for: usageApp)
                return QuotaCycleAccountSegment(
                    id: "manual-seg|\(accountKey)|\(Int(startAt.timeIntervalSince1970))|\(Int(endAt.timeIntervalSince1970))",
                    accountKey: accountKey,
                    app: usageApp,
                    startAt: startAt,
                    endAt: endAt
                )
            }
            .sorted { $0.app.rawValue < $1.app.rawValue }
    }

    /// 转换为 `QuotaSnapshot` 供现有 Popover / 菜单栏 / 悬浮窗复用渲染。
    /// 不写入 `quota-cache.json`、折线历史、历史周期或低额度提醒。
    func toQuotaSnapshot(for app: QuotaApp) -> QuotaSnapshot? {
        guard ManualQuotaSupport.supports(app), hasAnyWindow else { return nil }

        let fiveHourWindow = fiveHour?.toQuotaWindow(kind: .fiveHour)
        let weeklyWindow = weekly?.toQuotaWindow(kind: .weekly)

        switch app {
        case .codex, .claude:
            let fiveHourLimit = fiveHourWindow.map {
                QuotaLimit.standard(kind: .fiveHour, window: $0)
            }
            let weeklyLimit = weeklyWindow.map {
                QuotaLimit.standard(kind: .weekly, window: $0)
            }
            let primary = fiveHourLimit ?? weeklyLimit
            let secondary = (fiveHourLimit != nil) ? weeklyLimit : nil
            return QuotaSnapshot(
                app: app,
                primaryLimit: primary,
                secondaryLimit: secondary,
                planType: nil,
                fetchedAt: updatedAt
            )

        case .antigravity:
            let gemini5hLimit = fiveHourWindow.map {
                QuotaLimit(
                    id: "gemini-5h",
                    kind: .fiveHour,
                    displayName: "Gemini 5H",
                    window: $0,
                    isActive: nil
                )
            }
            let geminiWeeklyLimit = weeklyWindow.map {
                QuotaLimit(
                    id: "gemini-weekly",
                    kind: .weekly,
                    displayName: "Gemini Weekly",
                    window: $0,
                    isActive: nil
                )
            }
            let primary = gemini5hLimit ?? geminiWeeklyLimit
            let secondary = (gemini5hLimit != nil) ? geminiWeeklyLimit : nil
            return QuotaSnapshot(
                app: app,
                primaryLimit: primary,
                secondaryLimit: secondary,
                geminiWindow: fiveHourWindow,
                geminiWeekly: weeklyWindow,
                planType: nil,
                fetchedAt: updatedAt
            )

        case .cursor, .commandCode, .opencodeGo:
            return nil
        }
    }
}

/// 独立持久化的手动额度文件结构（`manual-quota.json`）。
nonisolated struct ManualQuotaPayload: Sendable, Equatable, Codable {
    static let currentVersion = 1

    var version: Int = Self.currentVersion
    var providers: [QuotaApp: ManualQuotaProviderEntry] = [:]

    private enum CodingKeys: String, CodingKey {
        case version
        case providers
    }

    init(
        version: Int = Self.currentVersion,
        providers: [QuotaApp: ManualQuotaProviderEntry] = [:]
    ) {
        self.version = version
        self.providers = providers
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decodeIfPresent(Int.self, forKey: .version) ?? Self.currentVersion
        let rawProviders = try container.decodeIfPresent(
            [String: ManualQuotaProviderEntry].self,
            forKey: .providers
        ) ?? [:]
        providers = Dictionary(
            uniqueKeysWithValues: rawProviders.compactMap { key, entry in
                guard let app = QuotaApp(rawValue: key),
                      ManualQuotaSupport.supports(app),
                      entry.hasAnyWindow
                else { return nil }
                return (app, entry)
            }
        )
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(Self.currentVersion, forKey: .version)
        let stringKeyed = Dictionary(
            uniqueKeysWithValues: providers.compactMap { app, entry -> (String, ManualQuotaProviderEntry)? in
                guard ManualQuotaSupport.supports(app), entry.hasAnyWindow else { return nil }
                return (app.rawValue, entry)
            }
        )
        try container.encode(stringKeyed, forKey: .providers)
    }
}
