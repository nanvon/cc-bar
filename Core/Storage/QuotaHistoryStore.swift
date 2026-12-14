import CryptoKit
import Foundation

nonisolated enum QuotaHistoryAccountKind: String, Sendable, Codable {
    case codexPrimary
    case codexImported
    case claudePrimary
    case antigravityPrimary
}

nonisolated struct QuotaHistorySample: Sendable, Equatable, Codable {
    var accountKey: String
    var app: QuotaApp
    var kind: QuotaHistoryAccountKind
    var sampledAt: Date
    var limitID: String
    var limitKind: QuotaLimitKind
    var remainingPercent: Int
    var resetsAt: Date?
}

nonisolated struct QuotaChangeEvent: Sendable, Equatable, Codable, Identifiable {
    var id: String
    var accountKey: String
    var app: QuotaApp
    var kind: QuotaHistoryAccountKind
    var sampledAt: Date
    var limitID: String
    var limitKind: QuotaLimitKind
    var beforeRemainingPercent: Int
    var afterRemainingPercent: Int
    var deltaPercent: Int
    var resetsAt: Date?
}

/// 时间线的展示点。变动事件与最新采样分开建模：额度跨周期重置时不应伪造消耗事件，
/// 但最新采样仍必须出现在时间线上，避免界面停在上一周期的最后一次变动。
nonisolated struct QuotaTimelineEntry: Sendable, Equatable, Identifiable {
    enum Source: Sendable, Equatable {
        case change
        case sample
    }

    var id: String
    var source: Source
    var sampledAt: Date
    var remainingPercent: Int
    /// 仅真实变动事件有差值；普通刷新采样显示为「—」。
    var deltaPercent: Int?
    var resetsAt: Date?
    /// 同一段时间线内的额度窗口序号（5H 的一天横跨约 5 个窗口）。跨窗重置不产生变动
    /// 事件，折线必须按此分段断开，否则会画出「额度自己涨回去」的假斜线。
    var windowIndex: Int = 0
}

nonisolated enum QuotaTimelinePeriodKind: String, Sendable, Equatable, Hashable {
    case today
    case currentCycle
    case previousCycle
}

/// 固定自然日或一个真实额度周期的投影。历史文件仍只保存原始样本和变动事件，
/// 此类型仅在读取时生成，不改变持久化格式。
nonisolated struct QuotaTimelinePeriod: Sendable, Equatable, Identifiable {
    var id: String
    var kind: QuotaTimelinePeriodKind
    var start: Date
    var end: Date
    var entries: [QuotaTimelineEntry]

    var totalDelta: Int {
        entries.reduce(0) { result, entry in
            guard let delta = entry.deltaPercent, delta < 20 else { return result }
            return result + delta
        }
    }
}

nonisolated struct WeeklyToFiveHourRatio: Sendable, Equatable {
    var ratio: Double
    var fiveHourConsumedPercent: Int
    var weeklyConsumedPercent: Int
}

nonisolated struct QuotaHistoryPayload: Sendable, Equatable, Codable {
    static let currentVersion = 3

    var version: Int = Self.currentVersion
    var dayStart: Date = QuotaHistoryStore.todayStart()
    /// key = `seriesKey(accountKey:limitKind:)`，每个账号的 5H / 每周窗口各一个最新样本。
    var lastSamples: [String: QuotaHistorySample] = [:]
    var events: [QuotaChangeEvent] = []
}

enum QuotaHistoryAccountKey {
    nonisolated static func codexPrimary(accountId: String?) -> String {
        if let id = nonEmpty(accountId) {
            return "codex:primary:\(id)"
        }
        return "codex:primary"
    }

    nonisolated static func codexImported(id: String) -> String {
        "codex:imported:\(id)"
    }

    /// Claude 主账号的历史 / 周期数据 key。
    ///
    /// 邮箱优先，且**有邮箱时的取值与历史版本完全一致**——绝不能因为新增回退路径
    /// 就改变老用户的 key，那会让既有时间线与周期记录整条断裂。
    ///
    /// `accountUuid` 回退是给纯 Claude Desktop 用户的：他们从没跑过 `claude`，
    /// 没有 `~/.claude.json`，因而拿不到邮箱，但 Desktop 的凭据缓存里带着
    /// accountUuid。用独立前缀区分，避免和邮箱派生的 key 撞上。
    nonisolated static func claudePrimary(email: String?, accountUuid: String? = nil) -> String {
        if let email = nonEmpty(email)?.lowercased() {
            let digest = SHA256.hash(data: Data(email.utf8))
            return "claude:primary:\(digest.map { String(format: "%02x", $0) }.joined())"
        }
        if let uuid = nonEmpty(accountUuid)?.lowercased() {
            let digest = SHA256.hash(data: Data(uuid.utf8))
            return "claude:primary:uuid:\(digest.map { String(format: "%02x", $0) }.joined())"
        }
        return "claude:primary"
    }

    nonisolated static func antigravityPrimary(email: String?) -> String {
        guard let email = nonEmpty(email)?.lowercased() else {
            return "antigravity:primary"
        }
        let digest = SHA256.hash(data: Data(email.utf8))
        return "antigravity:primary:\(digest.map { String(format: "%02x", $0) }.joined())"
    }

    nonisolated private static func nonEmpty(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else {
            return nil
        }
        return value
    }
}

enum QuotaHistoryStore {
    nonisolated private static let fileName = "quota-history-today.json"
    nonisolated private static let bundleDirectory = "CCBar"
    /// 保留天数：覆盖完整滚动周窗口（7 天）+ 上一轮周窗口对比 + 5H 重叠缓冲。
    /// 老版本事件只存在「当天」，升级后只能从当天开始积累，不回补历史。
    nonisolated private static let retentionDays = 15
    /// 同窗对齐容差：服务端每次返回的 resets_at 都有亚秒~秒级抖动（实测 Claude
    /// 0.2~0.4 秒、Codex 1~3 秒），同窗口的相邻采样差在容差量级；差出半小时以上
    /// 必须视为窗口已滚动（跨周 / 制式换档）。与 `QuotaCycleStore`
    /// 的 `windowAlignmentTolerance` 语义一致。
    nonisolated private static let windowAlignmentTolerance: TimeInterval = 30 * 60
    /// 5 小时额度窗口长度，用于由 `resets_at` 反推窗口起点。
    nonisolated private static let fiveHourWindowSeconds: TimeInterval = 5 * 60 * 60
    /// 周额度窗口长度，用于由 `resets_at` 反推周期起点。
    nonisolated private static let weeklyWindowSeconds: TimeInterval = 7 * 24 * 60 * 60

    nonisolated static func seriesKey(accountKey: String, limitKind: QuotaLimitKind) -> String {
        "\(accountKey)|\(limitKind.rawValue)"
    }

    /// 按最近保留的官方百分比变动事件，估算 1 个周额度相当于多少个 5 小时额度。
    /// 按同窗且未重置的连续段累加净消耗（`max(0, segmentConsumed - delta)`）：既抵消
    /// Antigravity 等服务在周期内的小幅回升，又在跨窗重置、满额重置或同窗 extraReset 时
    /// 自动分段而不跨段抵消；当周额度累计消耗不足 `minimumWeeklyConsumedPercent` 时返回 nil。
    nonisolated static func weeklyToFiveHourRatio(
        payload: QuotaHistoryPayload,
        accountKey: String,
        minimumWeeklyConsumedPercent: Int = 5
    ) -> WeeklyToFiveHourRatio? {
        let fiveHourEvents = payload.events
            .filter { $0.accountKey == accountKey && $0.limitKind == .fiveHour }
            .sorted { $0.sampledAt < $1.sampledAt }
        let weeklyEvents = payload.events
            .filter { $0.accountKey == accountKey && $0.limitKind == .weekly }
            .sorted { $0.sampledAt < $1.sampledAt }
        guard let firstFiveHour = fiveHourEvents.first(where: { $0.deltaPercent < 0 })?.sampledAt,
              let firstWeekly = weeklyEvents.first(where: { $0.deltaPercent < 0 })?.sampledAt
        else { return nil }

        // 若某侧数据显著晚于另一侧才开始积累（超过 1 天），从较晚一侧前 5 小时起算，
        // 既避免历史单侧数据拉偏比值，也保留周额度首个 1% 掉额对应的 5H 消耗。
        let overlapCutoff: Date
        if abs(firstFiveHour.timeIntervalSince(firstWeekly)) > 24 * 60 * 60 {
            overlapCutoff = max(firstFiveHour, firstWeekly).addingTimeInterval(-5 * 60 * 60)
        } else {
            overlapCutoff = .distantPast
        }

        let fiveHourConsumed = netConsumedPercent(
            events: fiveHourEvents.filter { $0.sampledAt >= overlapCutoff }
        )
        let weeklyConsumed = netConsumedPercent(
            events: weeklyEvents.filter { $0.sampledAt >= overlapCutoff }
        )

        guard fiveHourConsumed > 0, weeklyConsumed >= minimumWeeklyConsumedPercent else {
            return nil
        }

        let ratio = Double(fiveHourConsumed) / Double(weeklyConsumed)
        guard ratio > 0.5, ratio < 100 else { return nil }

        return WeeklyToFiveHourRatio(
            ratio: ratio,
            fiveHourConsumedPercent: fiveHourConsumed,
            weeklyConsumedPercent: weeklyConsumed
        )
    }

    nonisolated private static func netConsumedPercent(events: [QuotaChangeEvent]) -> Int {
        var total = 0
        var segmentConsumed = 0
        var previous: QuotaChangeEvent?

        for event in events {
            let startsNewSegment: Bool
            if let previous {
                startsNewSegment = !isSameWindow(previous.resetsAt, event.resetsAt)
                    || isAfterUnresolvedReset(
                        previousEnd: previous.resetsAt,
                        resetsAt: event.resetsAt,
                        sampledAt: event.sampledAt
                    )
                    || event.deltaPercent >= 20
                    || (event.afterRemainingPercent == 100 && event.deltaPercent >= 5)
            } else {
                startsNewSegment = false
            }

            if startsNewSegment {
                total += segmentConsumed
                segmentConsumed = 0
            }

            if !startsNewSegment || event.deltaPercent < 0 {
                segmentConsumed = max(0, segmentConsumed - event.deltaPercent)
            }
            previous = event
        }

        return total + segmentConsumed
    }

    /// 将持久化的变动事件与该系列最新采样投影为时间线。
    ///
    /// - 5H：始终为本地自然日的 00:00–24:00，坐标轴不会跟随额度重置时间漂移。
    /// - 周：用服务返回的 `resetsAt` 划分当前额度周期与上一额度周期；这不是自然周。
    nonisolated static func timelinePeriods(
        payload: QuotaHistoryPayload,
        accountKey: String,
        limitKind: QuotaLimitKind,
        now: Date = Date()
    ) -> [QuotaTimelinePeriod] {
        let events = payload.events
            .filter { $0.accountKey == accountKey && $0.limitKind == limitKind }
            .sorted { $0.sampledAt < $1.sampledAt }
        let sample = payload.lastSamples[seriesKey(accountKey: accountKey, limitKind: limitKind)]

        switch limitKind {
        case .fiveHour:
            let start = todayStart(now: now)
            let end = Calendar.current.date(byAdding: .day, value: 1, to: start) ?? start.addingTimeInterval(86_400)
            let todayEvents = events.filter { $0.sampledAt >= start && $0.sampledAt < end }
            return [QuotaTimelinePeriod(
                id: "\(accountKey)|fiveHour|today|\(Int(start.timeIntervalSinceReferenceDate))",
                kind: .today,
                start: start,
                end: end,
                entries: timelineEntries(
                    events: todayEvents,
                    latestSample: sample,
                    accountKey: accountKey,
                    limitKind: limitKind,
                    periodStart: start,
                    includeFirstWindowStart: false,
                    includesSample: { $0.sampledAt >= start && $0.sampledAt < end }
                )
            )]

        case .weekly:
            guard let currentEnd = sample?.resetsAt ?? events.last?.resetsAt else { return [] }
            let currentStart = currentEnd.addingTimeInterval(-weeklyWindowSeconds)
            let currentEvents = events.filter {
                belongsToWindow(
                    sampledAt: $0.sampledAt,
                    resetsAt: $0.resetsAt,
                    windowStart: currentStart,
                    windowEnd: currentEnd
                )
            }
            // 上一周期的边界取事件自己的 resets_at：窗口重新起算（长时间停用、套餐变更、
            // 服务端调整重置点）后新旧周期不一定正好相差 7 天，硬按 currentStart 推导会把
            // 整段真实数据判成空态。旧窗口本就落在 currentStart 附近（秒级抖动）时归一化为
            // currentStart，两段严格衔接；没有可用旧窗口时同样退回 7 天推导。
            let observedPreviousEnd = events
                .compactMap(\.resetsAt)
                .filter { $0 < currentEnd && !isSameWindow($0, currentEnd) }
                .max()
            let previousEnd = observedPreviousEnd.flatMap {
                isSameWindow($0, currentStart) ? currentStart : $0
            } ?? currentStart
            let previousStart = previousEnd.addingTimeInterval(-weeklyWindowSeconds)
            // 当前周期先认领；resets_at 缺失的老事件只能按时间判定，认领后不再重复计入上一周期。
            let claimed = Set(currentEvents.map(\.id))
            let previousEvents = events.filter {
                !claimed.contains($0.id)
                    && belongsToWindow(
                        sampledAt: $0.sampledAt,
                        resetsAt: $0.resetsAt,
                        windowStart: previousStart,
                        windowEnd: previousEnd
                    )
            }
            return [
                QuotaTimelinePeriod(
                    id: "\(accountKey)|weekly|current|\(Int(currentEnd.timeIntervalSinceReferenceDate))",
                    kind: .currentCycle,
                    start: currentStart,
                    end: currentEnd,
                    entries: timelineEntries(
                        events: currentEvents,
                        latestSample: sample,
                        accountKey: accountKey,
                        limitKind: limitKind,
                        periodStart: currentStart,
                        includeFirstWindowStart: true,
                        includesSample: {
                            belongsToWindow(
                                sampledAt: $0.sampledAt,
                                resetsAt: $0.resetsAt,
                                windowStart: currentStart,
                                windowEnd: currentEnd
                            )
                        }
                    )
                ),
                QuotaTimelinePeriod(
                    id: "\(accountKey)|weekly|previous|\(Int(previousEnd.timeIntervalSinceReferenceDate))",
                    kind: .previousCycle,
                    start: previousStart,
                    end: previousEnd,
                    entries: timelineEntries(
                        events: previousEvents,
                        latestSample: nil,
                        accountKey: accountKey,
                        limitKind: limitKind,
                        periodStart: previousStart,
                        includeFirstWindowStart: true,
                        includesSample: { _ in false }
                    )
                ),
            ]

        case .modelWeekly, .unknown:
            return []
        }
    }

    nonisolated private static func timelineEntries(
        events: [QuotaChangeEvent],
        latestSample: QuotaHistorySample?,
        accountKey: String,
        limitKind: QuotaLimitKind,
        periodStart: Date,
        includeFirstWindowStart: Bool,
        includesSample: (QuotaHistorySample) -> Bool
    ) -> [QuotaTimelineEntry] {
        var entries = events.map {
            QuotaTimelineEntry(
                id: "event|\($0.id)",
                source: .change,
                sampledAt: $0.sampledAt,
                remainingPercent: $0.afterRemainingPercent,
                deltaPercent: $0.deltaPercent,
                resetsAt: $0.resetsAt
            )
        }
        if let latestSample, includesSample(latestSample), !entries.contains(where: {
            $0.sampledAt == latestSample.sampledAt
                && $0.remainingPercent == latestSample.remainingPercent
                && isSameWindow($0.resetsAt, latestSample.resetsAt)
        }) {
            entries.append(QuotaTimelineEntry(
                id: "sample|\(latestSample.accountKey)|\(latestSample.limitKind.rawValue)|\(Int(latestSample.sampledAt.timeIntervalSinceReferenceDate))|\(latestSample.remainingPercent)",
                source: .sample,
                sampledAt: latestSample.sampledAt,
                remainingPercent: latestSample.remainingPercent,
                deltaPercent: nil,
                resetsAt: latestSample.resetsAt
            ))
        }
        let assigned = assignWindowIndexes(entries.sorted { $0.sampledAt < $1.sampledAt })
        return insertingWindowStartSamples(
            in: assigned,
            accountKey: accountKey,
            limitKind: limitKind,
            periodStart: periodStart,
            includeFirstWindow: includeFirstWindowStart
        )
    }

    /// 新额度窗口若直接以 `100% -> 剩余值` 的扣减事件开篇，在窗口起点补一个无差值的 `100%`
    /// 采样点，让折线从重置虚线处起笔而非悬空在首次扣减点。5H 日视图仅针对日内跨窗重置
    /// （`windowIndex > 0`），周周期则覆盖周期起点。
    nonisolated private static func insertingWindowStartSamples(
        in entries: [QuotaTimelineEntry],
        accountKey: String,
        limitKind: QuotaLimitKind,
        periodStart: Date,
        includeFirstWindow: Bool
    ) -> [QuotaTimelineEntry] {
        guard let windowSeconds = defaultWindowSeconds(for: limitKind) else { return entries }
        var result: [QuotaTimelineEntry] = []
        result.reserveCapacity(entries.count + 4)
        var seenWindows = Set<Int>()

        for entry in entries {
            if seenWindows.insert(entry.windowIndex).inserted,
               (entry.windowIndex > 0 || includeFirstWindow),
               entry.source == .change,
               let delta = entry.deltaPercent,
               delta < 0,
               entry.remainingPercent - delta == 100,
               let resetsAt = entry.resetsAt
            {
                let rawStart = resetsAt.addingTimeInterval(-windowSeconds)
                let anchor = max(periodStart, rawStart)
                if anchor < entry.sampledAt,
                   abs(anchor.timeIntervalSince(rawStart)) <= windowAlignmentTolerance
                {
                    result.append(QuotaTimelineEntry(
                        id: "reset|\(accountKey)|\(limitKind.rawValue)|\(Int(resetsAt.timeIntervalSinceReferenceDate))|\(entry.windowIndex)",
                        source: .sample,
                        sampledAt: anchor,
                        remainingPercent: 100,
                        deltaPercent: nil,
                        resetsAt: resetsAt,
                        windowIndex: entry.windowIndex
                    ))
                }
            }
            result.append(entry)
        }
        return result
    }

    /// 周期归属：`resets_at` 存在时按窗口对齐判定，跨周期的采样绝不混进相邻周期；
    /// 缺失时无从判定窗口，只能退回时间范围，并用半开区间避免边界样本同时落进两个周期。
    nonisolated private static func belongsToWindow(
        sampledAt: Date,
        resetsAt: Date?,
        windowStart: Date,
        windowEnd: Date
    ) -> Bool {
        guard sampledAt >= windowStart, sampledAt <= windowEnd else { return false }
        guard let resetsAt else { return sampledAt < windowEnd }
        return isSameWindow(resetsAt, windowEnd)
    }

    /// 按 `resets_at` 给相邻点分段：跨窗重置不产生变动事件，折线若把两个窗口直连，
    /// 就会画出一条「额度自己涨回去」的假斜线。`resets_at` 缺失但上一窗口已到期时，
    /// 先开始新段；后续取到新窗口时间后接入此段，不再重复断线。
    nonisolated private static func assignWindowIndexes(_ entries: [QuotaTimelineEntry]) -> [QuotaTimelineEntry] {
        var result: [QuotaTimelineEntry] = []
        result.reserveCapacity(entries.count)
        var index = 0
        var windowEnd: Date?
        for entry in entries {
            var next = entry
            if isAfterUnresolvedReset(previousEnd: windowEnd, resetsAt: entry.resetsAt, sampledAt: entry.sampledAt) {
                index += 1
                windowEnd = nil
                // Claude 到期后可能返回满额但没有 resets_at。旧版本将恢复满额记为正 delta，
                // 保留真实采样点，在展示时改为无差值的重置采样，不计入变动明细条数。
                if entry.remainingPercent == 100, let delta = entry.deltaPercent, delta > 0 {
                    next.source = .sample
                    next.deltaPercent = nil
                }
            }
            if let resetsAt = entry.resetsAt {
                if let windowEnd, !isSameWindow(windowEnd, resetsAt) { index += 1 }
                windowEnd = resetsAt
            }
            next.windowIndex = index
            result.append(next)
        }
        return result
    }

    nonisolated static func load(now: Date = Date()) -> QuotaHistoryPayload {
        let url = fileURL()
        guard let data = try? Data(contentsOf: url),
              let payload = try? JSONDecoder().decode(QuotaHistoryPayload.self, from: data)
        else {
            return QuotaHistoryPayload(dayStart: todayStart(now: now))
        }
        switch payload.version {
        case 2:
            // 老格式：lastSamples key 只有账号维度；按样本里的 limitKind 扩为窗口系列。
            return prune(migratingV2(payload), now: now)
        case QuotaHistoryPayload.currentVersion:
            return prune(payload, now: now)
        default:
            return QuotaHistoryPayload(dayStart: todayStart(now: now))
        }
    }

    nonisolated static func save(_ payload: QuotaHistoryPayload) throws {
        let url = fileURL()
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(payload)
        try data.write(to: url, options: [.atomic])
    }

    /// v2 → v3：每个账号的 lastSamples 从「主额度唯一」扩展成按窗口系列（5H / 每周）分别存储。
    nonisolated private static func migratingV2(_ payload: QuotaHistoryPayload) -> QuotaHistoryPayload {
        var next = payload
        next.version = QuotaHistoryPayload.currentVersion
        var migrated: [String: QuotaHistorySample] = [:]
        for (key, sample) in next.lastSamples {
            migrated[seriesKey(accountKey: key, limitKind: sample.limitKind)] = sample
        }
        next.lastSamples = migrated
        return next
    }

    /// 旧版 Claude 主账号恒用 `claude:primary`，历史无法再拆分。
    /// 首次取得当前邮箱后将这批当日数据一次性归入当前账号。
    nonisolated static func migratingLegacyClaudeAccountKey(
        _ payload: QuotaHistoryPayload,
        to accountKey: String
    ) -> QuotaHistoryPayload {
        migratingClaudeAccountKey(payload, from: "claude:primary", to: accountKey)
    }

    /// 将同一 Claude 账号在旧键（`claude:primary` 或回退期的 `claude:primary:uuid:...`）
    /// 下积累的事件与最新样本合并到目标键；若两边都有同一窗口的 `lastSamples`，
    /// 保留 `sampledAt` 较新的一条。
    nonisolated static func migratingClaudeAccountKey(
        _ payload: QuotaHistoryPayload,
        from sourceKey: String,
        to targetKey: String
    ) -> QuotaHistoryPayload {
        guard sourceKey != targetKey else { return payload }
        var next = payload
        var changed = false
        next.lastSamples = next.lastSamples.reduce(into: [:]) { result, entry in
            guard entry.value.accountKey == sourceKey else {
                let key = entry.key
                if let existing = result[key], existing.sampledAt >= entry.value.sampledAt {
                    return
                }
                result[key] = entry.value
                return
            }
            changed = true
            var sample = entry.value
            sample.accountKey = targetKey
            let destKey = seriesKey(accountKey: targetKey, limitKind: sample.limitKind)
            if let existing = result[destKey], existing.sampledAt >= sample.sampledAt {
                return
            }
            result[destKey] = sample
        }
        var eventsMigrated = false
        for index in next.events.indices where next.events[index].accountKey == sourceKey {
            next.events[index].accountKey = targetKey
            eventsMigrated = true
            changed = true
        }
        if eventsMigrated {
            next.events.sort { $0.sampledAt < $1.sampledAt }
        }
        return changed ? next : payload
    }

    /// 同时记录快照中的标准 5 小时 / 每周主次窗口，每个窗口独立成系列
    /// （各自的最新样本、变动事件与窗口边界互不影响）。
    nonisolated static func record(
        payload: QuotaHistoryPayload,
        accountKey: String,
        app: QuotaApp,
        kind: QuotaHistoryAccountKind,
        snapshot: QuotaSnapshot,
        sampledAt: Date
    ) -> QuotaHistoryPayload {
        // Antigravity 按稳定 ID 读取共享 Gemini 5h / weekly，不混入 Argon / Carbon 独立周池。
        let geminiLimits = snapshot.app == .antigravity ? snapshot.allLimits.filter {
            $0.id == "gemini-5h" || $0.id == "gemini-weekly"
        } : []
        let limits = (geminiLimits.isEmpty ? [snapshot.primaryLimit, snapshot.secondaryLimit].compactMap { $0 } : geminiLimits)
            .filter { ($0.kind == .fiveHour || $0.kind == .weekly) && $0.window.isCappedByWeeklyLimit != true }
        guard !limits.isEmpty else {
            return prune(payload, now: sampledAt)
        }

        var next = prune(payload, now: sampledAt)
        for limit in limits {
            next = recordingSeries(
                payload: next,
                accountKey: accountKey,
                app: app,
                kind: kind,
                limit: limit,
                sampledAt: sampledAt
            )
        }
        return next
    }

    nonisolated private static func recordingSeries(
        payload: QuotaHistoryPayload,
        accountKey: String,
        app: QuotaApp,
        kind: QuotaHistoryAccountKind,
        limit: QuotaLimit,
        sampledAt: Date
    ) -> QuotaHistoryPayload {
        let series = seriesKey(accountKey: accountKey, limitKind: limit.kind)
        var next = payload
        let remaining = roundedPercent(limit.window.remainingPercent)
        let previous = next.lastSamples[series]
        let sameLimitPrevious = previous.flatMap {
            $0.limitID == limit.id && $0.limitKind == limit.kind ? $0 : nil
        }

        // 服务端把该窗口重置为不同类型 / 新 ID 时不是同一条曲线，清掉该系列
        // 的旧基准与事件，从新窗口重新采样，避免制造虚假涨跌。
        if let previous,
           previous.limitID != limit.id || previous.limitKind != limit.kind
        {
            next.events.removeAll { $0.accountKey == accountKey && $0.limitKind == limit.kind }
            next.lastSamples.removeValue(forKey: series)
        }

        next.lastSamples[series] = QuotaHistorySample(
            accountKey: accountKey,
            app: app,
            kind: kind,
            sampledAt: sampledAt,
            limitID: limit.id,
            limitKind: limit.kind,
            remainingPercent: remaining,
            resetsAt: limit.window.resetsAt
        )

        guard let previous = sameLimitPrevious else { return next }

        // 断链自愈：lastSample 与同系列最后一条事件脱节（同窗、采样晚于链尾且值不同）
        // 时，基线已被旧值/残留污染（现象是链上出现连续「before 恒定」的假差值）。
        // 以链尾为有效基线，本次采样与链尾相等时不产事件，等于直接把链条接回真值；
        // 等值或后续变化采样则按链尾差分，虚假涨跌无法继续发生。
        var baseline = previous
        if let tail = next.events.last(where: { $0.accountKey == accountKey && $0.limitKind == limit.kind }),
           isSameWindow(previous.resetsAt, tail.resetsAt),
           !isAfterUnresolvedReset(previousEnd: tail.resetsAt, resetsAt: previous.resetsAt, sampledAt: previous.sampledAt),
           previous.sampledAt >= tail.sampledAt,
           previous.remainingPercent != tail.afterRemainingPercent
        {
            baseline = QuotaHistorySample(
                accountKey: tail.accountKey,
                app: tail.app,
                kind: tail.kind,
                sampledAt: tail.sampledAt,
                limitID: tail.limitID,
                limitKind: tail.limitKind,
                remainingPercent: tail.afterRemainingPercent,
                resetsAt: tail.resetsAt
            )
        }

        // 跨窗闸：基线窗口与本次采样窗口不同窗（resets_at 偏移超出抖动容差）时，
        // 绝不把旧窗口余量直接拿来和本次采样做差；仅在连续在线的正向跨窗重置且首采
        // 已不足 100% 时，补记新窗口从 100% 起算的起步扣减，否则仅更新新基线。
        if !isSameWindow(baseline.resetsAt, limit.window.resetsAt) {
            if remaining < 100,
               continuousForwardWindowStart(
                   previousSampledAt: previous.sampledAt,
                   previousResetsAt: previous.resetsAt,
                   newSampledAt: sampledAt,
                   newResetsAt: limit.window.resetsAt,
                   windowSeconds: windowDuration(for: limit)
               ) != nil
            {
                next.events.append(makeChangeEvent(
                    accountKey: accountKey,
                    app: app,
                    kind: kind,
                    limitID: limit.id,
                    limitKind: limit.kind,
                    sampledAt: sampledAt,
                    before: 100,
                    after: remaining,
                    resetsAt: limit.window.resetsAt
                ))
            }
            return next
        }

        guard baseline.remainingPercent != remaining else { return next }

        // 到期后暂缺重置时间的满额恢复也保留原始记录；投影时按上一窗口的到期时间
        // 将其识别为新段的重置采样，避免后续刷新覆盖 lastSamples 后丢失这个点。
        next.events.append(makeChangeEvent(
            accountKey: accountKey,
            app: app,
            kind: kind,
            limitID: limit.id,
            limitKind: limit.kind,
            sampledAt: sampledAt,
            before: baseline.remainingPercent,
            after: remaining,
            resetsAt: limit.window.resetsAt
        ))
        return next
    }

    nonisolated private static func defaultWindowSeconds(for kind: QuotaLimitKind) -> TimeInterval? {
        switch kind {
        case .fiveHour: return fiveHourWindowSeconds
        case .weekly: return weeklyWindowSeconds
        case .modelWeekly, .unknown: return nil
        }
    }

    nonisolated private static func windowDuration(for limit: QuotaLimit) -> TimeInterval? {
        if let seconds = limit.window.windowSeconds, seconds > 0 {
            return TimeInterval(seconds)
        }
        return defaultWindowSeconds(for: limit.kind)
    }

    /// 判定前后两次观察是否构成「连续跟踪下的正向跨窗重置」，用于区分真正刚重置完
    /// 就有消耗的场景与长时间离线后中途接入的场景。
    nonisolated private static func continuousForwardWindowStart(
        previousSampledAt: Date,
        previousResetsAt: Date?,
        newSampledAt: Date,
        newResetsAt: Date?,
        windowSeconds: TimeInterval?
    ) -> Date? {
        guard let previousResetsAt,
              let newResetsAt,
              let windowSeconds,
              windowSeconds > 0,
              newResetsAt.timeIntervalSince(previousResetsAt) > windowAlignmentTolerance
        else { return nil }

        let pollGap = newSampledAt.timeIntervalSince(previousSampledAt)
        guard pollGap >= 0, pollGap <= windowAlignmentTolerance else { return nil }

        let windowStart = newResetsAt.addingTimeInterval(-windowSeconds)
        guard windowStart <= newSampledAt else { return nil }
        return windowStart
    }

    nonisolated private static func makeChangeEvent(
        accountKey: String,
        app: QuotaApp,
        kind: QuotaHistoryAccountKind,
        limitID: String,
        limitKind: QuotaLimitKind,
        sampledAt: Date,
        before: Int,
        after: Int,
        resetsAt: Date?
    ) -> QuotaChangeEvent {
        QuotaChangeEvent(
            id: eventId(
                accountKey: accountKey,
                limitID: limitID,
                sampledAt: sampledAt,
                before: before,
                after: after
            ),
            accountKey: accountKey,
            app: app,
            kind: kind,
            sampledAt: sampledAt,
            limitID: limitID,
            limitKind: limitKind,
            beforeRemainingPercent: before,
            afterRemainingPercent: after,
            deltaPercent: after - before,
            resetsAt: resetsAt
        )
    }

    /// 同窗判定：两端 resets_at 都给定时差在 `windowAlignmentTolerance`（半小时）内；
    /// 任一端缺失时无从判定，按同窗处理（断链自愈规则仍兜底异常值）。
    nonisolated private static func isSameWindow(_ a: Date?, _ b: Date?) -> Bool {
        guard let a, let b else { return true }
        return abs(a.timeIntervalSince(b)) <= windowAlignmentTolerance
    }

    /// 缺失新重置时间不能否定已知的旧窗口到期，尤其不能据此把新采样回滚成旧窗口的值。
    nonisolated private static func isAfterUnresolvedReset(
        previousEnd: Date?,
        resetsAt: Date?,
        sampledAt: Date
    ) -> Bool {
        guard resetsAt == nil, let previousEnd else { return false }
        return sampledAt >= previousEnd
    }

    nonisolated static func todayStart(now: Date = Date()) -> Date {
        Calendar.current.startOfDay(for: now)
    }

    nonisolated static func fileURL() -> URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support", isDirectory: true)
        return support
            .appendingPathComponent(bundleDirectory, isDirectory: true)
            .appendingPathComponent(fileName, isDirectory: false)
    }

    /// 只保留最近 `retentionDays` 个自然日（含今天）的数据；更老的样本和事件清理，
    /// 保证完整的滚动周窗口（7 天）与上一轮周窗口对比始终可用。
    /// 先做一次幂等的断链清洗（见 `cleanupInconsistentChains`），再按时间窗裁剪。
    nonisolated private static func prune(_ payload: QuotaHistoryPayload, now: Date) -> QuotaHistoryPayload {
        let cleaned = cleanupInconsistentChains(payload)
        let start = todayStart(now: now)
        let cutoff = Calendar.current.date(
            byAdding: .day,
            value: -(Self.retentionDays - 1),
            to: start
        ) ?? start
        var next = cleaned
        next.dayStart = start
        next.events = next.events.filter { $0.sampledAt >= cutoff }
        next.lastSamples = next.lastSamples.filter { $0.value.sampledAt >= cutoff }
        return next
    }

    /// 幂等清洗：跨窗差分与断链差分的事件基于「窗口边界变化」或「被旧值污染的基线」
    /// 生成，都是虚假变动。按系列保留「链首」与「与前一保留事件同窗且数值衔接」的事件，
    /// 删除其余；并把同窗内与链尾脱节的 lastSample 回滚为链尾值，保证后续采样从干净
    /// 基线继续（链首事件无法可靠判定真伪，保留）。
    nonisolated static func cleanupInconsistentChains(_ payload: QuotaHistoryPayload) -> QuotaHistoryPayload {
        var keptBySeries: [String: QuotaChangeEvent] = [:]
        var cleaned: [QuotaChangeEvent] = []
        for event in payload.events {
            let series = "\(event.accountKey)|\(event.limitKind.rawValue)"
            let keep: Bool
            if let prev = keptBySeries[series] {
                if isSameWindow(prev.resetsAt, event.resetsAt) {
                    // 同窗：必须与前一保留事件数值衔接，否则是被污染基线产生的假差值。
                    keep = prev.afterRemainingPercent == event.beforeRemainingPercent
                } else {
                    // 跨窗：判据与同窗相反。`before` 恰好衔接上一窗口链尾，说明这条 delta
                    // 是拿旧窗口的剩余值跨窗求差得来的（周期滚动时额度跳回满额），属虚假变动，删除。
                    // 不衔接，或新链从 100% 起步扣减（旧链恰好也停在 100% 时）则说明这是新链的链首，
                    // 必须保留——额度周期滚动（5H 一天约 5 个窗口、周窗每 7 天一轮）是常态，
                    // 若在此删掉，keptBySeries 会永远停在旧窗口链尾，新周期的每个事件都会被逐个删光。
                    keep = prev.afterRemainingPercent != event.beforeRemainingPercent
                        || (event.beforeRemainingPercent == 100 && event.deltaPercent < 0)
                }
            } else {
                keep = true
            }
            if keep {
                if let prev = keptBySeries[series],
                   !isSameWindow(prev.resetsAt, event.resetsAt),
                   event.beforeRemainingPercent < 100,
                   let windowStart = continuousForwardWindowStart(
                       previousSampledAt: prev.sampledAt,
                       previousResetsAt: prev.resetsAt,
                       newSampledAt: event.sampledAt,
                       newResetsAt: event.resetsAt,
                       windowSeconds: defaultWindowSeconds(for: event.limitKind)
                   )
                {
                    let backfillAt = min(
                        max(windowStart, prev.sampledAt.addingTimeInterval(1)),
                        event.sampledAt
                    )
                    cleaned.append(makeChangeEvent(
                        accountKey: event.accountKey,
                        app: event.app,
                        kind: event.kind,
                        limitID: event.limitID,
                        limitKind: event.limitKind,
                        sampledAt: backfillAt,
                        before: 100,
                        after: event.beforeRemainingPercent,
                        resetsAt: event.resetsAt
                    ))
                }
                cleaned.append(event)
                keptBySeries[series] = event
            }
        }

        var next = payload
        next.events = cleaned

        var samples = payload.lastSamples
        for sample in samples.values {
            guard sample.limitKind == .fiveHour || sample.limitKind == .weekly else { continue }
            guard let tail = cleaned.last(where: {
                $0.accountKey == sample.accountKey
                    && $0.limitKind == sample.limitKind
                    && $0.sampledAt <= sample.sampledAt
            }) else { continue }
            guard tail.limitID == sample.limitID,
                  isSameWindow(tail.resetsAt, sample.resetsAt),
                  !isAfterUnresolvedReset(previousEnd: tail.resetsAt, resetsAt: sample.resetsAt, sampledAt: sample.sampledAt),
                  sample.remainingPercent != tail.afterRemainingPercent
            else { continue }
            var fixed = sample
            fixed.remainingPercent = tail.afterRemainingPercent
            samples[seriesKey(accountKey: sample.accountKey, limitKind: sample.limitKind)] = fixed
        }
        next.lastSamples = samples
        return next
    }

    nonisolated private static func roundedPercent(_ value: Double) -> Int {
        max(0, min(100, Int(value.rounded())))
    }

    nonisolated private static func eventId(
        accountKey: String,
        limitID: String,
        sampledAt: Date,
        before: Int,
        after: Int
    ) -> String {
        "\(accountKey)|\(limitID)|\(Int(sampledAt.timeIntervalSince1970))|\(before)|\(after)"
    }
}
