import Charts
import SwiftUI

/// 额度页「额度用满预估」：Codex / Claude / Antigravity（Gemini 共享池）× 5 小时 / 周的周期卡，
/// 每服务将「5 小时 + 周」成对排布，宽画布一行最多两组（四张），窄画布每行一组。
/// 区块自带标题与一句口径说明，便于单独截图分享；卡内不写解释。
/// 进度条显示服务端返回的额度已用比例，条色与「N%」统一按剩余额度着色。
struct QuotaCycleCardsSection: View {
    @Environment(AppState.self) private var appState
    /// 受侧栏服务筛选约束：全部 → 已启用的 Codex / Claude / Antigravity；单选时只含该服务。
    let apps: [UsageApp]
    let isWide: Bool
    /// 手动额度模式下点击卡片标签行齿轮按钮时回调（由额度页弹出录入 sheet）。
    var onEditManualQuota: ((QuotaApp, QuotaLimitKind) -> Void)? = nil

    /// 当前鼠标悬停在底部模型/缓存构成行上的周期卡；用于拉起自定义浮层并提升层级。
    @State private var hoveredCard: CycleCardKey?

    private struct CycleCardKey: Hashable {
        let app: UsageApp
        let kind: QuotaLimitKind
    }

    private static let cardHeight: CGFloat = 162

    /// 只有显示 Codex 卡时才需要交代其他 Agent 的口径。
    private var hasManualCard: Bool {
        apps.contains { manualModeApp(for: $0) != nil }
    }

    private var includesOtherAgents: Bool {
        apps.contains(.codex) && !SettingsStore.shared.enabledCodexSubscriptionSources.isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(tr("Full-quota estimate", "额度用满预估"))
                    .font(.system(size: 13, weight: .semibold))
                Text(hasManualCard
                    ? tr(
                        "Uses manually entered quota percentages and local usage. For reference only.",
                        "使用手动填入的额度比例与本机用量估算，仅供参考。"
                    )
                    : (includesOtherAgents
                        ? tr(
                            "Estimated from local usage, including Codex subscription usage in enabled agents, and the official used percentage.",
                            "按本机用量（含已启用 Agent 的 Codex 订阅用量）和官方已用比例估算。"
                        )
                        : tr(
                            "Estimated from local usage and the official used percentage. For reference only.",
                            "按本机用量和官方已用比例估算，仅供参考。"
                        )))
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
                Spacer(minLength: 8)
                if appState.usageService.isCycleRebuilding {
                    ProgressView().controlSize(.small)
                    Text(tr("Rebuilding current cycle data…", "正在补算当前周期数据…"))
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
            }

            let columns = isWide ? min(2, max(1, apps.count)) : 1
            let rows = stride(from: 0, to: apps.count, by: columns).map {
                Array(apps[$0..<min($0 + columns, apps.count)])
            }
            // 用普通 VStack + HStack 替代 LazyVGrid（最多 3 个服务）：LazyVGrid 会忽略跨行 zIndex，
            // 会导致第一行卡片向下弹出的悬浮明细被第二行卡片盖住。
            VStack(alignment: .leading, spacing: 12) {
                ForEach(Array(rows.enumerated()), id: \.offset) { _, rowApps in
                    let rowHovered = rowApps.contains { hoveredCard?.app == $0 }
                    HStack(alignment: .top, spacing: 16) {
                        ForEach(rowApps, id: \.self) { app in
                            HStack(spacing: 8) {
                                currentCycleCard(app: app, kind: .fiveHour)
                                currentCycleCard(app: app, kind: .weekly)
                            }
                            .frame(maxWidth: .infinity)
                            .zIndex(hoveredCard?.app == app ? 10 : 0)
                        }
                        if rowApps.count < columns {
                            ForEach(0..<(columns - rowApps.count), id: \.self) { _ in
                                Color.clear
                                    .frame(maxWidth: .infinity, minHeight: 1, maxHeight: 1)
                                    .allowsHitTesting(false)
                            }
                        }
                    }
                    .zIndex(rowHovered ? 10 : 0)
                }
            }
        }
        .onDisappear { hoveredCard = nil }
    }

    private func currentCycleCard(app: UsageApp, kind: QuotaLimitKind) -> some View {
        let cardKey = CycleCardKey(app: app, kind: kind)
        let manualApp = manualModeApp(for: app)
        let summary = manualApp != nil
            ? manualSummary(app: app, kind: kind, manualApp: manualApp!)
            : currentSummary(app: app, kind: kind)
        let isHovered = hoveredCard == cardKey
        return Group {
            if let summary {
                cycleCardBody(summary, app: app, kind: kind, cardKey: cardKey, isHovered: isHovered)
            } else if let manualApp {
                manualCardEmptyState(app: app, kind: kind, manualApp: manualApp)
            } else {
                cycleCardEmptyState(app: app, kind: kind)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .frame(height: Self.cardHeight)
        .ccPanel(cornerRadius: 12)
        .overlay(alignment: .top) {
            if isHovered, let summary {
                QuotaCycleModelMixOverlay(app: app, summary: summary)
                    .offset(y: Self.cardHeight + 6)
                    .allowsHitTesting(false)
            }
        }
        .zIndex(isHovered ? 10 : 0)
    }

    /// 卡主体：标签行 → 用满预估主数字 + 说明 → 额度进度条 → 已用行 → 模型与缓存行。
    /// 间距两档：外边距与分组间 14pt，组内 8pt（主数字与说明 2pt 视为一体）。
    private func cycleCardBody(
        _ summary: CycleUsageSummary,
        app: UsageApp,
        kind: QuotaLimitKind,
        cardKey: CycleCardKey,
        isHovered: Bool
    ) -> some View {
        let manualWindowEntry = manualWindowEntry(for: app, kind: kind)
        let manualFreshness = manualWindowEntry.map {
            $0.freshness(kind: kind == .fiveHour ? .fiveHour : .weekly)
        }
        let isManualExpired = manualFreshness?.isExpired == true
        let isManualStale = manualFreshness == .stale
        // 过期时保留最后已知比例但置灰展示（避免显示 0% 像回满），右侧状态用文字标明待更新。
        let usedPercent = max(0, min(100, summary.cycle.latestUsedPercent))
        let color: Color = isManualExpired ? .secondary : officialColor(remaining: 100 - usedPercent)

        return VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 4) {
                    ServiceTile(app: app, size: 12)
                    Text(cycleCardTitle(app: app, kind: kind))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    Spacer(minLength: 4)
                    if let manualWindowEntry {
                        if isManualExpired {
                            Text(tr("Update needed", "待更新"))
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .fixedSize()
                        } else if let resetAt = manualWindowEntry.resetsAt {
                            ResetTimeText(resetsAt: resetAt)
                                .font(.system(size: 11))
                                .foregroundStyle(isManualStale ? .secondary : .tertiary)
                                .lineLimit(1)
                        } else {
                            Text(isManualStale ? tr("Older entry", "较旧") : tr("No reset time", "未填重置"))
                                .font(.system(size: 10.5))
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                                .fixedSize()
                        }
                    } else {
                        ResetTimeText(resetsAt: summary.cycle.endAt)
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                    if let manualApp = manualModeApp(for: app), let onEditManualQuota {
                        Button {
                            onEditManualQuota(manualApp, kind)
                        } label: {
                            Image(systemName: "gearshape")
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                                .frame(width: 18, height: 16)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .focusEffectDisabled()
                        .pointingHandCursor()
                        .help(tr("Edit manual quota", "设置手动额度"))
                    }
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(fullUseLine(summary))
                        .font(.system(size: 22, weight: .semibold))
                        .kerning(-0.5)
                        .monospacedDigit()
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                    HStack(spacing: 6) {
                        Text(fullUseCaption(summary))
                            .font(.system(size: 10.5))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                        if kind == .weekly, let ratio = weeklyToFiveHourRatio(app: app) {
                            Spacer(minLength: 4)
                            Text(tr(
                                String(format: "≈ %.1f× 5h", ratio.ratio),
                                String(format: "≈ %.1f× 5H", ratio.ratio)
                            ))
                            .font(.system(size: 10, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(.primary.opacity(0.06), in: Capsule())
                            .lineLimit(1)
                            .help(
                manualModeApp(for: app) != nil
                    ? tr(
                        String(format: "Estimated from your manual entries this cycle: 5h consumed %d%%, weekly consumed %d%%.", ratio.fiveHourConsumedPercent, ratio.weeklyConsumedPercent),
                        String(format: "按本周期手动录入累计估算：5H 累计消耗 %d%%，周累计消耗 %d%%。", ratio.fiveHourConsumedPercent, ratio.weeklyConsumedPercent)
                    )
                    : weeklyRatioTooltip(ratio: ratio, remainingWeeklyPercent: 100 - usedPercent)
            )
                        }
                    }
                }
            }

            Spacer(minLength: 10)

            VStack(alignment: .leading, spacing: 8) {
                ProgressBar(value: usedPercent / 100, tint: color, height: 6)

                VStack(alignment: .leading, spacing: 5) {
                    HStack(alignment: .firstTextBaseline) {
                        // 只算当前额度段：Claude 周内重置不换周期，重置前的用量不再计入，与进度条对应。
                        Text("\(StatsFormatter.compactToken(summary.currentAllowanceTotals.totalTokens)) Tokens · \(StatsFormatter.tierCostWhole(summary.currentAllowanceTotals.costUSD, hasUnpricedUsage: summary.currentAllowanceTotals.hasUnpricedUsage))")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                        Spacer(minLength: 6)
                        // 显式标出「已用」，避免与下方时间线的「剩余 %」方向混淆；颜色仍按剩余状态表达。
                        Text(isManualExpired
                             ? tr("Last known \(Int(usedPercent.rounded()))%", "上次已用 \(Int(usedPercent.rounded()))%")
                             : tr(String(format: "%.0f%% used", usedPercent), String(format: "已用 %.0f%%", usedPercent)))
                            .font(.system(size: 11, weight: .semibold))
                            .monospacedDigit()
                            .foregroundStyle(color)
                            .lineLimit(1)
                            .fixedSize()
                            .help(tr("Quota usage percentage reported officially.", "官方返回的额度已用比例。"))
                    }

                    cycleCardCompositionRow(summary, app: app, cardKey: cardKey, isHovered: isHovered)
                }
            }
        }
        .padding(14)
    }

    /// 卡片底部构成行：左侧当前额度段前 2 个模型占比（其余合并为「其他」），右侧缓存命中率。
    /// 悬停整行即时拉起下方明细浮层（不依赖系统 `.help()`，避免菜单栏 App 下不触发或延迟过长）。
    /// 固定 14pt 高度，当前额度段无本机用量时透明占位，保证同行四张卡进度条水平对齐。
    @ViewBuilder
    private func cycleCardCompositionRow(
        _ summary: CycleUsageSummary,
        app: UsageApp,
        cardKey: CycleCardKey,
        isHovered: Bool
    ) -> some View {
        let shares = summary.currentAllowanceModelShares
        let hasCache = summary.currentAllowanceTotals.inputWithCacheTokens > 0
        if !shares.isEmpty || hasCache {
            let display = CycleModelShareDisplay.summarize(shares, maxVisible: 2)
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if !display.visible.isEmpty {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        ForEach(Array(display.visible.enumerated()), id: \.element.id) { index, item in
                            if index > 0 {
                                Text("·")
                                    .fixedSize()
                            }
                            HStack(alignment: .firstTextBaseline, spacing: 3) {
                                Text(CycleModelShareDisplay.shortName(item.model, for: app))
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.85)
                                    .truncationMode(.tail)
                                Text(StatsFormatter.percent(item.share))
                                    .monospacedDigit()
                                    .fixedSize()
                            }
                        }
                        if let otherShare = display.otherShare {
                            Text("·")
                                .fixedSize()
                            Text("\(tr("Other", "其他")) \(StatsFormatter.percent(otherShare))")
                                .monospacedDigit()
                                .lineLimit(1)
                                .fixedSize()
                        }
                    }
                    .font(.system(size: 10.5))
                    .foregroundStyle(isHovered ? .secondary : .tertiary)
                }

                Spacer(minLength: 6)

                if hasCache {
                    let rate = summary.currentAllowanceTotals.cacheHitRate
                    Text(tr(
                        "Cache \(StatsFormatter.percent(rate))",
                        "缓存 \(StatsFormatter.percent(rate))"
                    ))
                    .font(.system(size: 10.5))
                    .monospacedDigit()
                    .foregroundStyle(isHovered ? .secondary : .tertiary)
                    .lineLimit(1)
                    .fixedSize()
                }
            }
            .frame(height: 14, alignment: .leading)
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(isHovered ? Color.primary.opacity(0.06) : Color.clear)
            )
            .contentShape(Rectangle())
            .onHover { hovering in
                if hovering {
                    hoveredCard = cardKey
                } else if hoveredCard == cardKey {
                    hoveredCard = nil
                }
            }
            .padding(.horizontal, -6)
            .padding(.vertical, -3)
        } else {
            Color.clear
                .frame(height: 14)
        }
    }

    private func officialColor(remaining: Double) -> Color {
        statusColor(remainingPercent: remaining, tint: .primary)
    }

    /// 空态卡：标签行固定在顶部，下方提示内容在剩余空间垂直居中。
    private func cycleCardEmptyState(app: UsageApp, kind: QuotaLimitKind) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                ServiceTile(app: app, size: 12)
                Text(cycleCardTitle(app: app, kind: kind))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }

            Spacer(minLength: 0)

            HStack(spacing: 6) {
                Image(systemName: "clock")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Text(hasAccount(app)
                     ? tr("Waiting for the current cycle", "等待当前周期")
                     : tr("Account not detected", "未检测到账号"))
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }

            Text(hasAccount(app)
                 ? tr(
                    "A successful quota refresh will establish this reset cycle.",
                    "额度刷新成功后会建立该重置周期。"
                 )
                 : tr(
                    "Connect this agent and refresh quota to start recording cycles.",
                    "连接该 Agent 并刷新额度后开始记录周期。"
                 ))
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 0)
        }
        .padding(14)
    }

    /// 手动额度模式下未填写某窗口时的卡片空态：版式与在线空态卡一致，右上角提供齿轮设置入口。
    private func manualCardEmptyState(app: UsageApp, kind: QuotaLimitKind, manualApp: QuotaApp) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                ServiceTile(app: app, size: 12)
                Text(cycleCardTitle(app: app, kind: kind))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Spacer(minLength: 4)
                if let onEditManualQuota {
                    Button {
                        onEditManualQuota(manualApp, kind)
                    } label: {
                        Image(systemName: "gearshape")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                            .frame(width: 18, height: 16)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .focusEffectDisabled()
                    .pointingHandCursor()
                    .help(tr("Edit manual quota", "设置手动额度"))
                }
            }

            Spacer(minLength: 0)

            HStack(spacing: 6) {
                Image(systemName: "square.and.pencil")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Text(tr("Manual quota not entered", "尚未填入手动额度"))
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }

            Text(tr(
                "Click the gear icon above to enter this window from the official page.",
                "点击右上角齿轮填入官方页面的该窗口额度。"
            ))
            .font(.system(size: 10.5))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 0)
        }
        .padding(14)
    }

    // MARK: - 数据

    private func currentSummary(
        app: UsageApp,
        kind: QuotaLimitKind
    ) -> CycleUsageSummary? {
        guard let accountKey = accountKey(for: app) else { return nil }
        return summaries(kind: kind, app: app)
            .filter { $0.cycle.isCurrent() && $0.cycle.accountKey == accountKey }
            .sorted { lhs, rhs in
                let lhsLastSample = lhs.cycle.lastSampleAt ?? .distantPast
                let rhsLastSample = rhs.cycle.lastSampleAt ?? .distantPast
                if lhsLastSample != rhsLastSample { return lhsLastSample > rhsLastSample }
                if lhs.cycle.boundaryQuality != rhs.cycle.boundaryQuality {
                    return lhs.cycle.boundaryQuality == .observed
                }
                return lhs.cycle.endAt > rhs.cycle.endAt
            }
            .first
    }

    private func summaries(
        kind: QuotaLimitKind,
        app: UsageApp?
    ) -> [CycleUsageSummary] {
        appState.cycleSummaries(kind: kind, app: app)
    }

    private func accountKey(for app: UsageApp) -> String? {
        appState.cycleAccountKey(for: app)
    }

    /// 当前不展示在线官方快照（纯本地、额度已暂停或在线无快照）且支持手动额度的服务返回对应 QuotaApp。
    private func manualModeApp(for usageApp: UsageApp) -> QuotaApp? {
        guard let app = QuotaApp.allCases.first(where: { $0.usageApp == usageApp }),
              ManualQuotaSupport.supports(app)
        else { return nil }
        let settings = SettingsStore.shared
        let hasOnlineSnapshot = !settings.isEffectiveLocalOnly(for: app)
            && appState.primaryQuotaStates[app]?.snapshot != nil
        return hasOnlineSnapshot ? nil : app
    }

    private func manualSummary(
        app: UsageApp,
        kind: QuotaLimitKind,
        manualApp: QuotaApp,
        now: Date = Date()
    ) -> CycleUsageSummary? {
        guard let entry = appState.manualQuotaEntry(for: manualApp),
              let windowEntry = entry.entry(for: kind == .fiveHour ? .fiveHour : .weekly)
        else { return nil }
        let windowKind: ManualQuotaWindowKind = kind == .fiveHour ? .fiveHour : .weekly
        let usedPercent = max(0, min(100, 100 - windowEntry.remainingPercent))

        let startAt = windowEntry.cycleStartAt ?? windowEntry.recordedAt
        let endAt = (windowEntry.resetsAt.map { max($0, startAt.addingTimeInterval(60)) })
            ?? startAt.addingTimeInterval(TimeInterval(windowKind.windowSeconds))
        let key = manualCycleAccountKey(for: app)
        let cycleID = "manual|\(key)|\(windowKind.rawValue)|\(Int(endAt.timeIntervalSince1970))"
        let segmentID = "\(cycleID)|seg"

        let cycle = QuotaCycleRecord(
            id: cycleID,
            accountKey: key,
            app: app,
            limitID: kind == .fiveHour ? "five-hour" : "weekly",
            limitKind: kind,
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

        let stats = localUsageTotals(app: app, from: startAt, to: min(now, endAt))
        return CycleUsageSummary(
            cycle: cycle,
            totals: stats.totals,
            currentAllowanceTotals: stats.totals,
            quality: .exact,
            modelShares: stats.modelShares,
            currentAllowanceModelShares: stats.modelShares
        )
    }

    private func hasAccount(_ app: UsageApp) -> Bool {
        accountKey(for: app) != nil
    }

    private func manualWindowEntry(for usageApp: UsageApp, kind: QuotaLimitKind) -> ManualQuotaWindowEntry? {
        guard let manualApp = manualModeApp(for: usageApp) else { return nil }
        return appState.manualQuotaEntry(for: manualApp)?.entry(for: kind == .fiveHour ? .fiveHour : .weekly)
    }

    private func localUsageTotals(
        app: UsageApp,
        from: Date,
        to: Date
    ) -> (totals: UsageTotals, modelShares: [CycleModelShare]) {
        guard to > from else { return (.zero, []) }
        let cal = Calendar.current
        // 会话桶有精确 firstAt/lastAt，可排除周期起点前、终点后的会话桶，避免把当天其他时间段的 5H 用量算进来。
        let dayStart = cal.startOfDay(for: from)
        let nextDayEnd = cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: to)) ?? to
        let allowedExternal = SettingsStore.shared.enabledCycleSubscriptionSourcesByApp[app] ?? []
        let sessionBuckets = appState.usageService.conversationAggregator
            .snapshot().buckets.filter { bucket in
                guard bucket.lastAt >= from && bucket.firstAt < to else { return false }
                guard bucket.day >= dayStart && bucket.day < nextDayEnd else { return false }
                guard bucket.app == app || (allowedExternal.contains(bucket.app) && bucket.app != app) else { return false }
                return CycleUsageAggregator.isSubscriptionUsage(app: bucket.app, model: bucket.model)
                    && !CycleUsageAggregator.isBridgedAntigravityModel(bucket.model)
            }

        var totals = UsageTotals.zero
        var byModel: [String: UsageTotals] = [:]
        for bucket in sessionBuckets {
            let model = ModelIdentity.parse(bucket.model).model
            let subTotals = UsageTotals(
                inputTokens: bucket.inputTokens,
                outputTokens: bucket.outputTokens,
                cacheReadTokens: bucket.cacheReadTokens,
                cacheCreationTokens: bucket.cacheCreationTokens,
                costUSD: bucket.costUSD,
                requestCount: bucket.requestCount,
                hasUnpricedUsage: bucket.hasUnpricedUsage
            )
            byModel[model, default: .zero].add(subTotals)
            totals.add(subTotals)
        }

        // Antigravity 插件对话库（bridge）的精确条目额外并入
        if app == .antigravity {
            let bridge = appState.usageService.antigravityBridge
            let entries = bridge.entries.filter { $0.timestamp >= from && $0.timestamp < to }
            if !entries.isEmpty {
                let agg = CycleUsageAggregator()
                let cycle = QuotaCycleRecord(
                    id: "manual-bridge", accountKey: manualCycleAccountKey(for: .antigravity),
                    app: .antigravity, limitID: "bridge", limitKind: .fiveHour,
                    startAt: from, endAt: to, scheduledEndAt: to,
                    firstSampleAt: nil, lastSampleAt: nil, latestUsedPercent: 0,
                    allowanceSegments: [], source: .manual, boundaryQuality: .observed
                )
                _ = agg.ingest(entries: entries, cycles: [cycle], accountSegments: [])
                for b in agg.snapshot() {
                    byModel[b.model, default: .zero].add(UsageTotals(
                        inputTokens: b.inputTokens, outputTokens: b.outputTokens,
                        cacheReadTokens: b.cacheReadTokens, cacheCreationTokens: b.cacheCreationTokens,
                        costUSD: b.costUSD, requestCount: b.requestCount, hasUnpricedUsage: b.hasUnpricedUsage
                    ))
                    totals.add(UsageTotals(
                        inputTokens: b.inputTokens, outputTokens: b.outputTokens,
                        cacheReadTokens: b.cacheReadTokens, cacheCreationTokens: b.cacheCreationTokens,
                        costUSD: b.costUSD, requestCount: b.requestCount, hasUnpricedUsage: b.hasUnpricedUsage
                    ))
                }
            }
        }

        return (totals, CycleUsageSummary.buildModelShares(from: byModel))
    }

    private func weeklyToFiveHourRatio(app: UsageApp) -> WeeklyToFiveHourRatio? {
        if let manualApp = manualModeApp(for: app) {
            return appState.manualQuotaEntry(for: manualApp)?.weeklyToFiveHourRatio()
        }
        guard let accountKey = accountKey(for: app) else { return nil }
        return QuotaCycleStore.weeklyToFiveHourRatio(
            payload: appState.quotaCycles,
            accountKey: accountKey
        ) ?? QuotaHistoryStore.weeklyToFiveHourRatio(
            payload: appState.quotaHistory,
            accountKey: accountKey
        )
    }

    private func weeklyRatioTooltip(
        ratio: WeeklyToFiveHourRatio,
        remainingWeeklyPercent: Double
    ) -> String {
        let remainingIn5H = max(0, remainingWeeklyPercent) / 100.0 * ratio.ratio
        return tr(
            String(
                format: "1 weekly quota ≈ %.1f× 5-hour quota (from recent official percentage deltas: 5h -%d%%, weekly -%d%%). Remaining weekly quota ≈ %.1f× 5h.",
                ratio.ratio,
                ratio.fiveHourConsumedPercent,
                ratio.weeklyConsumedPercent,
                remainingIn5H
            ),
            String(
                format: "1 周额度 ≈ %.1f 个 5 小时额度（按近期官方百分比累计消耗计算：5H 累计 -%d%%，周累计 -%d%%）。当前剩余周额度约合 %.1f 个 5 小时额度。",
                ratio.ratio,
                ratio.fiveHourConsumedPercent,
                ratio.weeklyConsumedPercent,
                remainingIn5H
            )
        )
    }
}

/// 手动额度模式下内存展示使用的合成账号键（不写入磁盘周期或历史存储）。
func manualCycleAccountKey(for usageApp: UsageApp) -> String {
    "manual-primary|\(usageApp.rawValue)"
}

private extension AppState {
    /// 周期卡与历史周期共用的汇总，含 agy 插件对话库归入 Antigravity 周期的用量。
    func cycleSummaries(kind: QuotaLimitKind, app: UsageApp?, now: Date = Date()) -> [CycleUsageSummary] {
        let bridge = usageService.antigravityBridge
        return usageService.cycleAggregator.summaries(
            cycles: quotaCycles.records,
            kind: kind,
            app: app,
            otherAgentSourcesByApp: SettingsStore.shared.enabledCycleSubscriptionSourcesByApp,
            bridgeBuckets: app == nil || app == .antigravity
                ? bridge.cycleBuckets(
                    cycles: quotaCycles.records, kind: kind, accountSegments: quotaCycles.accountSegments
                )
                : [],
            bridgeCoverageStart: bridge.coverageStart,
            antigravityHasIndependentCarbonQuota: quotaSnapshot(for: .antigravity)?
                .hasIndependentAntigravityCarbonQuota ?? false,
            now: now
        )
    }

    /// 额度周期归属的主账号；未登录或该服务没有额度周期时为 nil。周期卡与历史周期共用。
    func cycleAccountKey(for app: UsageApp) -> String? {
        switch app {
        case .codex:
            guard codexAccount != nil else { return nil }
            return QuotaHistoryAccountKey.codexPrimary(accountId: codexAccount?.accountId)
        case .claude:
            guard claudeAccount != nil else { return nil }
            return QuotaHistoryAccountKey.claudePrimary(
                email: claudeAccount?.email,
                accountUuid: claudeAccount?.accountUuid
            )
        case .cursor:
            return nil
        case .pi, .opencode:
            return nil
        case .dsh:
            // DSH 没有额度周期，额度页不出现该服务。
            return nil
        case .antigravity:
            guard antigravityAccount != nil else { return nil }
            return QuotaHistoryAccountKey.antigravityPrimary(email: antigravityAccount?.email)
        }
    }
}

// MARK: - 历史周期

/// 额度页「历史周期」：每服务一个面板，柱状图看各已结束周期的用满预估费用（深色为实际费用），
/// 下方列最近 4 个周期的预估与实际 Tokens · 费用。5 小时 / 周在区块标题行切换。
struct QuotaCycleHistorySection: View {
    @Environment(AppState.self) private var appState
    /// 受侧栏服务筛选约束，规则同周期卡。
    let apps: [UsageApp]
    let isWide: Bool

    private var kind: QuotaLimitKind { appState.mainWindowSession.historyWindow }

    var body: some View {
        @Bindable var session = appState.mainWindowSession
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(tr("Past cycles", "历史周期"))
                    .font(.system(size: 13, weight: .semibold))
                Spacer(minLength: 8)
                Picker(tr("Cycle", "周期"), selection: $session.historyWindow) {
                    Text(tr("5-hour", "5 小时")).tag(QuotaLimitKind.fiveHour)
                    Text(tr("Weekly", "周")).tag(QuotaLimitKind.weekly)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 160)
            }

            LazyVGrid(
                columns: Array(
                    repeating: GridItem(.flexible(), spacing: 12, alignment: .top),
                    count: isWide ? min(2, max(1, apps.count)) : 1
                ),
                alignment: .leading,
                spacing: 12
            ) {
                ForEach(apps, id: \.self) { app in
                    QuotaCycleHistoryPanel(app: app, kind: kind, summaries: completedSummaries(app: app))
                }
            }
        }
    }

    /// 当前主账号已结束、有本机用量的周期，按结束时间升序，只取最近 `maxCycles` 个。
    private func completedSummaries(app: UsageApp) -> [CycleUsageSummary] {
        guard let accountKey = appState.cycleAccountKey(for: app) else { return [] }
        let now = Date()
        let summaries = appState.cycleSummaries(kind: kind, app: app, now: now)
        return Array(
            summaries
                .filter { $0.cycle.accountKey == accountKey && $0.cycle.isComplete(at: now) && $0.hasLocalUsage }
                .sorted { $0.cycle.endAt < $1.cycle.endAt }
                .suffix(Self.maxCycles)
        )
    }

    static let maxCycles = 12
}

private struct QuotaCycleHistoryPanel: View {
    let app: UsageApp
    let kind: QuotaLimitKind
    let summaries: [CycleUsageSummary]

    @State private var selectedID: String?

    /// 官方已用比例低于此值时预估偏差大，柱子与明细降为弱化显示。
    private static let lowObservationPercent = 10.0
    private static let chartHeight: CGFloat = 140
    private static let recentRowCount = 4
    private static let axisLabelCount = 4

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 6) {
                ServiceTile(app: app, size: 12)
                Text(cycleServiceName(app))
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
                Spacer(minLength: 8)
                legendItem(color: estimateColor, label: tr("Full-use estimate", "用满预估"))
                legendItem(color: app.tintColor, label: tr("Actual", "实际"))
            }

            if summaries.isEmpty {
                Text(tr("No completed cycles yet", "暂无已结束周期"))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: Self.chartHeight + 96)
            } else {
                chart
                    .frame(height: Self.chartHeight)
                recentTable
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .ccPanel(cornerRadius: 12)
        .onChange(of: kind) { _, _ in selectedID = nil }
    }

    private var estimateColor: Color { app.tintColor.opacity(0.3) }

    private func legendItem(color: Color, label: String) -> some View {
        HStack(spacing: 5) {
            ServiceMark(color: color, size: 9)
            Text(label)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    // MARK: 图表

    /// 同一类别上叠两根不堆叠的柱：浅色为用满预估费用，深色为实际费用；无预估依据时只画实际。
    private var chart: some View {
        let barWidth = StatsOverviewModel.barWidth(forSampleCount: summaries.count)
        let selected = selectedID.flatMap { id in summaries.first { $0.id == id } }
        return Chart {
            ForEach(summaries) { summary in
                let opacity = barOpacity(summary, selected: selected)
                if let estimate = summary.cycleEstimatedFullAllowanceCostUSD {
                    BarMark(
                        x: .value("Cycle", summary.id),
                        y: .value("Cost", Self.double(estimate)),
                        width: .fixed(barWidth),
                        stacking: .unstacked
                    )
                    .foregroundStyle(estimateColor)
                    .opacity(opacity)
                    .cornerRadius(2)
                }
                BarMark(
                    x: .value("Cycle", summary.id),
                    y: .value("Cost", Self.double(summary.totals.costUSD)),
                    width: .fixed(barWidth),
                    stacking: .unstacked
                )
                .foregroundStyle(app.tintColor)
                .opacity(opacity)
                .cornerRadius(2)
            }

            if let selected {
                RuleMark(x: .value("Cycle", selected.id))
                    .foregroundStyle(Color.secondary.opacity(0.25))
                    .lineStyle(StrokeStyle(lineWidth: 1))
            }
        }
        .chartXSelection(value: $selectedID)
        .chartXScale(domain: summaries.map(\.id))
        .chartXAxis {
            AxisMarks(values: StatsOverviewModel.axisKeys(from: summaries.map(\.id), maxCount: Self.axisLabelCount)) { value in
                AxisValueLabel {
                    if let id = value.as(String.self), let summary = summaries.first(where: { $0.id == id }) {
                        Text(axisLabel(summary))
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.tertiary)
                    }
                }
            }
        }
        .chartYAxis {
            AxisMarks(position: .leading, values: .automatic(desiredCount: 4)) { value in
                AxisGridLine()
                    .foregroundStyle(Color.secondary.opacity(0.18))
                AxisValueLabel {
                    if let cost = value.as(Double.self) {
                        Text(StatsFormatter.axisCost(Decimal(cost)))
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.tertiary)
                    }
                }
            }
        }
        .chartOverlay(alignment: .topLeading) { proxy in
            GeometryReader { geo in
                if let selected, let plotFrame = proxy.plotFrame,
                   let x = proxy.position(forX: selected.id) {
                    let plot = geo[plotFrame]
                    let gap = barWidth / 2 + 10
                    let centerX = plot.minX + x
                    let fitsRight = centerX + gap + QuotaCycleHistoryTooltip.width <= plot.maxX
                    let left = fitsRight ? centerX + gap : max(0, centerX - gap - QuotaCycleHistoryTooltip.width)
                    QuotaCycleHistoryTooltip(app: app, summary: selected, kind: kind, lowObservation: isLowObservation(selected))
                        .offset(x: left)
                        .frame(width: geo.size.width, height: geo.size.height, alignment: .leading)
                }
            }
            .allowsHitTesting(false)
        }
    }

    /// 悬浮时非选中柱降透明；无悬浮时，已用比例过低的周期降透明。
    private func barOpacity(_ summary: CycleUsageSummary, selected: CycleUsageSummary?) -> Double {
        if let selected { return selected.id == summary.id ? 1 : 0.35 }
        return isLowObservation(summary) ? 0.35 : 1
    }

    private func isLowObservation(_ summary: CycleUsageSummary) -> Bool {
        summary.cycleObservedPercent < Self.lowObservationPercent
    }

    private func axisLabel(_ summary: CycleUsageSummary) -> String {
        kind == .fiveHour
            ? CycleHistoryFormat.dayTime(summary.cycle.startAt)
            : CycleHistoryFormat.monthDay(summary.cycle.startAt)
    }

    private static func double(_ value: Decimal) -> Double {
        NSDecimalNumber(decimal: value).doubleValue
    }

    // MARK: 明细

    /// 最近 4 个周期，新的在上：周期（左对齐） | 用满预估（右对齐） | 实际（右对齐）。
    private var recentTable: some View {
        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
            GridRow {
                headerCell(tr("Cycle", "周期"))
                    .frame(maxWidth: .infinity, alignment: .leading)
                headerCell(tr("Full-use estimate", "用满预估"))
                    .gridColumnAlignment(.trailing)
                headerCell(tr("Actual", "实际"))
                    .gridColumnAlignment(.trailing)
            }

            Divider()

            ForEach(Array(summaries.suffix(Self.recentRowCount).reversed())) { summary in
                let low = isLowObservation(summary)
                GridRow {
                    valueCell(CycleHistoryFormat.period(summary.cycle, kind: kind), weight: .regular, style: .secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    valueCell(
                        CycleHistoryFormat.estimateLine(summary),
                        weight: low ? .regular : .semibold,
                        style: low ? .secondary : .primary
                    )
                    valueCell(CycleHistoryFormat.actualLine(summary), weight: .regular, style: .secondary)
                }
            }
        }
    }

    private func headerCell(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 10.5))
            .foregroundStyle(.tertiary)
            .lineLimit(1)
    }

    private func valueCell(_ text: String, weight: Font.Weight, style: HierarchicalShapeStyle) -> some View {
        Text(text)
            .font(.system(size: 11.5, weight: weight))
            .monospacedDigit()
            .foregroundStyle(style)
            .lineLimit(1)
    }
}

/// 周期卡底部模型/缓存行悬停时展示的即时浮层：列出当前额度段全部模型的占比、Tokens、费用和缓存命中率。
private struct QuotaCycleModelMixOverlay: View {
    let app: UsageApp
    let summary: CycleUsageSummary

    var body: some View {
        let shares = summary.currentAllowanceModelShares
        let hasTotalCache = summary.currentAllowanceTotals.inputWithCacheTokens > 0
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(CycleModelShareDisplay.headerTitle(for: summary.currentAllowanceModelShareBasis))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Spacer(minLength: 6)
                if hasTotalCache {
                    let rate = StatsFormatter.sharePercent(summary.currentAllowanceTotals.cacheHitRate)
                    Text(tr("Cache \(rate)", "缓存 \(rate)"))
                        .font(.system(size: 10.5))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .fixedSize()
                }
            }

            if !shares.isEmpty {
                Divider()
                ForEach(shares) { item in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(CycleModelShareDisplay.shortName(item.model, for: app))
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer(minLength: 6)
                            Text(StatsFormatter.sharePercent(item.share))
                                .font(.system(size: 11, weight: .semibold))
                                .monospacedDigit()
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                                .fixedSize()
                        }
                        Text(modelDetailLine(item))
                            .font(.system(size: 10))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .ccPanelStroke(cornerRadius: 8)
        .shadow(color: Color.black.opacity(0.12), radius: 8, y: 4)
    }

    private func modelDetailLine(_ item: CycleModelShare) -> String {
        var parts = [
            "\(StatsFormatter.compactToken(item.totals.totalTokens)) Tokens",
            StatsFormatter.cost(item.totals.costUSD),
        ]
        if item.totals.inputWithCacheTokens > 0 {
            let cache = StatsFormatter.sharePercent(item.totals.cacheHitRate)
            parts.append(tr("Cache \(cache)", "缓存 \(cache)"))
        }
        return parts.joined(separator: " · ")
    }
}

/// 历史周期柱的悬浮明细：周期 → 用满预估 / 实际 → 官方已用比例、缓存命中率、模型占比与数据提示。样式同用量柱状图浮层。
private struct QuotaCycleHistoryTooltip: View {
    static let width: CGFloat = 236

    let app: UsageApp
    let summary: CycleUsageSummary
    let kind: QuotaLimitKind
    let lowObservation: Bool

    var body: some View {
        let modelDisplay = CycleModelShareDisplay.summarize(summary.modelShares, maxVisible: 3)
        VStack(alignment: .leading, spacing: 6) {
            Text(CycleHistoryFormat.period(summary.cycle, kind: kind))
                .font(.system(size: 11))
                .foregroundStyle(.secondary)

            row(label: tr("Full-use estimate", "用满预估"), value: CycleHistoryFormat.estimateLine(summary), emphasized: true)
            row(label: tr("Actual", "实际"), value: CycleHistoryFormat.actualLine(summary), emphasized: true)

            Divider()

            row(
                label: tr("Officially used", "官方已用"),
                value: CycleHistoryFormat.percent(summary.cycleObservedPercent),
                emphasized: false
            )
            if summary.totals.inputWithCacheTokens > 0 {
                row(
                    label: tr("Cache hit rate", "缓存命中率"),
                    value: StatsFormatter.sharePercent(summary.totals.cacheHitRate),
                    emphasized: false
                )
            }
            if summary.cycle.extraResetCount > 0 {
                row(
                    label: tr("Mid-cycle resets", "周期内重置"),
                    value: "\(summary.cycle.extraResetCount)",
                    emphasized: false
                )
            }
            if !modelDisplay.visible.isEmpty {
                Divider()
                ForEach(modelDisplay.visible) { item in
                    modelRow(name: CycleModelShareDisplay.shortName(item.model, for: app), share: item.share)
                }
                if let otherShare = modelDisplay.otherShare {
                    modelRow(name: tr("Other", "其他"), share: otherShare)
                }
            }
            if lowObservation {
                note(tr("Low usage, estimate is rough.", "已用比例低，预估偏差大。"))
            }
            if summary.quality == .incomplete {
                note(tr("Some of this cycle wasn't recorded.", "该周期有部分时段未记录。"))
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(width: Self.width, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .ccPanelStroke(cornerRadius: 8)
    }

    private func row(label: String, value: String, emphasized: Bool) -> some View {
        HStack(spacing: 6) {
            Text(label)
                .font(.system(size: emphasized ? 12 : 10.5, weight: emphasized ? .semibold : .regular))
                .lineLimit(1)
            Spacer(minLength: 8)
            Text(value)
                .font(.system(size: emphasized ? 12 : 10.5, weight: emphasized ? .semibold : .regular))
                .monospacedDigit()
                .lineLimit(1)
        }
        .foregroundStyle(emphasized ? .primary : .secondary)
    }

    private func modelRow(name: String, share: Double) -> some View {
        HStack(spacing: 8) {
            Text(name)
                .font(.system(size: 10.5))
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 6)
            Text(StatsFormatter.percent(share))
                .font(.system(size: 10.5))
                .monospacedDigit()
                .lineLimit(1)
                .fixedSize()
        }
        .foregroundStyle(.secondary)
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 10.5))
            .foregroundStyle(.tertiary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// 周期卡与历史周期悬浮明细共用的模型占比展示归并：保留前 `maxVisible` 个模型，其余合并为「其他」。
enum CycleModelShareDisplay {
    struct Summary: Equatable {
        let visible: [CycleModelShare]
        /// 超过 `maxVisible` 且剩余占比 > 0 时的汇总占比；否则为 nil。
        let otherShare: Double?
    }

    static func summarize(_ shares: [CycleModelShare], maxVisible: Int) -> Summary {
        guard maxVisible > 0, !shares.isEmpty else {
            return Summary(visible: [], otherShare: nil)
        }
        let visible = Array(shares.prefix(maxVisible))
        guard shares.count > maxVisible else {
            return Summary(visible: visible, otherShare: nil)
        }
        let rest = shares.dropFirst(maxVisible).reduce(0.0) { $0 + $1.share }
        return Summary(visible: visible, otherShare: rest > 0 ? min(1, rest) : nil)
    }

    /// 去掉卡片标题已标明的服务模型前缀（Claude 去 `claude-`，Antigravity Gemini 去 `gemini-`），
    /// 避免在紧凑周期卡与悬浮明细中重复占用空间；去掉后为空时保留原名。
    static func shortName(_ model: String, for app: UsageApp) -> String {
        let prefix: String? = switch app {
        case .claude: "claude-"
        case .antigravity: "gemini-"
        case .codex, .cursor, .pi, .opencode, .dsh: nil
        }
        guard let prefix,
              model.count > prefix.count,
              model.lowercased().hasPrefix(prefix)
        else { return model }
        return String(model.dropFirst(prefix.count))
    }

    @MainActor
    static func headerTitle(for basis: CycleModelShareBasis) -> String {
        switch basis {
        case .cost:
            return tr("Model mix (by cost)", "模型构成（按费用占比）")
        case .tokens:
            return tr("Model mix (by tokens)", "模型构成（按 Tokens 占比）")
        }
    }
}

/// 历史周期的文字格式：`Tokens · 费用`（Tokens 在前），周期起止按本地时间。
@MainActor
private enum CycleHistoryFormat {
    static func estimateLine(_ summary: CycleUsageSummary) -> String {
        let tokens = summary.cycleEstimatedFullAllowanceTokens.map { StatsFormatter.compactToken($0) } ?? "—"
        let cost = summary.cycleEstimatedFullAllowanceCostUSD
            .map { StatsFormatter.tierCostWhole($0, hasUnpricedUsage: false) } ?? "—"
        return "\(tokens) · \(cost)"
    }

    static func actualLine(_ summary: CycleUsageSummary) -> String {
        "\(StatsFormatter.compactToken(summary.totals.totalTokens)) · \(StatsFormatter.tierCostWhole(summary.totals.costUSD, hasUnpricedUsage: summary.totals.hasUnpricedUsage))"
    }

    static func percent(_ value: Double) -> String {
        String(format: "%.0f%%", value)
    }

    /// 周：`10-26 – 11-02`；5 小时：`11-03 06:29 – 11:29`，跨天时结束端也带日期。
    static func period(_ cycle: QuotaCycleRecord, kind: QuotaLimitKind) -> String {
        guard kind == .fiveHour else {
            return "\(monthDay(cycle.startAt)) – \(monthDay(cycle.endAt))"
        }
        let sameDay = Calendar.current.isDate(cycle.startAt, inSameDayAs: cycle.endAt)
        return "\(dayTime(cycle.startAt)) – \(sameDay ? time(cycle.endAt) : dayTime(cycle.endAt))"
    }

    static func monthDay(_ date: Date) -> String { monthDayFormatter.string(from: date) }
    static func dayTime(_ date: Date) -> String { dayTimeFormatter.string(from: date) }
    static func time(_ date: Date) -> String { StatsFormatter.time(date) }

    private static let monthDayFormatter = formatter("MM-dd")
    private static let dayTimeFormatter = formatter("MM-dd HH:mm")

    private static func formatter(_ format: String) -> DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = format
        return f
    }
}

// MARK: - 周期卡共享的纯函数

/// 周期所属额度的名称。Antigravity 只接入 Gemini 共享池，名称里带上池名。
private func cycleServiceName(_ app: UsageApp) -> String {
    app == .antigravity ? "\(app.displayName) · Gemini" : app.displayName
}

/// 周期卡标签：`服务 · 5 小时`，Antigravity 为 `Antigravity · Gemini 5 小时`。
private func cycleCardTitle(app: UsageApp, kind: QuotaLimitKind) -> String {
    let separator = app == .antigravity ? " " : " · "
    return "\(cycleServiceName(app))\(separator)\(cycleKindShort(kind))"
}

/// 周期类型短标签：5 小时 / 周，用于周期卡标签。
private func cycleKindShort(_ kind: QuotaLimitKind) -> String {
    switch kind {
    case .fiveHour: return tr("5-hour", "5 小时")
    case .weekly: return tr("Weekly", "周")
    default: return tr("Cycle", "周期")
    }
}

/// 周期卡主数字：当前额度段的用满预估 `Tokens · 费用`，Tokens 在前；无依据的一侧显示 `—`。
private func fullUseLine(_ summary: CycleUsageSummary) -> String {
    let tokens = summary.estimatedFullAllowanceTokens
        .map { StatsFormatter.compactToken($0) } ?? "—"
    let cost = summary.estimatedFullAllowanceCostUSD
        .map { StatsFormatter.tierCostWhole($0, hasUnpricedUsage: false) } ?? "—"
    return "\(tokens) · \(cost)"
}

/// 主数字下方说明：`用满预估`，有可信度时追加 `· 粗略估算` 等。
private func fullUseCaption(_ summary: CycleUsageSummary) -> String {
    let title = tr("Full-use estimate", "用满预估")
    guard let confidence = summary.forecastConfidence else { return title }
    return "\(title) · \(forecastConfidenceText(confidence))"
}

private func forecastConfidenceText(_ confidence: CycleForecastConfidence) -> String {
    switch confidence {
    case .early: return tr("Early estimate", "早期估算")
    case .rough: return tr("Rough estimate", "粗略估算")
    case .reference: return tr("Reference", "参考")
    case .reliable: return tr("More reliable", "较可靠")
    }
}
