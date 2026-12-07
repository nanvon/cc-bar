import Foundation

/// 一轮额度刷新计划的声明式描述（草案-性能与功耗等价优化方案 §4.1）。
/// 由当前设置与账号可见性一次性构造，供 `AppState.refreshQuotas` 裁剪链路，
/// 也便于测试矩阵直接验证各开关组合，不把开关判断散落到各 Client。
struct QuotaRefreshPlan: Equatable, Sendable {
    var refreshCodex: Bool
    var refreshClaude: Bool
    var refreshAntigravity: Bool
    var refreshCursor: Bool
    var refreshCursorUsage: Bool
    var refreshCommandCode: Bool
    var refreshOpenCodeGo: Bool
    /// 有可见导入 Codex 账号时需要调度导入刷新（是否真正刷新仍按各账号
    /// 自身 `visibleInPopover` 过滤；此处只表达"存在可见项"）。
    var refreshImported: Bool
    /// 主 Codex 活跃时，导入账号与主账号同身份可镜像（同一身份只请求一次额度）；
    /// 主 Codex 停刷时即使内存还留有旧身份，可见导入账号也必须用自己的
    /// Keychain 凭据独立刷新，不能复制可能过期的主账号快照。
    var canMirrorPrimary: Bool

    var needsCursorAuth: Bool {
        refreshCursor || refreshCursorUsage
    }

    static func make(
        showCodex: Bool,
        showClaude: Bool,
        showAntigravity: Bool = false,
        showCursor: Bool,
        showCursorUsage: Bool = false,
        showCommandCode: Bool = false,
        showOpenCodeGo: Bool = false,
        hasVisibleImported: Bool
    ) -> QuotaRefreshPlan {
        QuotaRefreshPlan(
            refreshCodex: showCodex,
            refreshClaude: showClaude,
            refreshAntigravity: showAntigravity,
            refreshCursor: showCursor,
            refreshCursorUsage: showCursorUsage,
            refreshCommandCode: showCommandCode,
            refreshOpenCodeGo: showOpenCodeGo,
            refreshImported: hasVisibleImported,
            canMirrorPrimary: showCodex
        )
    }
}

/// 单个服务这一轮能否开始请求额度。纯函数，主账号和导入账号共用，便于单测。
/// 判断顺序与原各服务的 `beginXxxRefresh` 一致：请求中 → 退避中 → 定时刷新的最短成功间隔 → 定时刷新的失败冷却。
/// 手动刷新不受最短间隔限制，但同样遵守 429 退避。
nonisolated enum QuotaRefreshGate {
    enum Decision: Equatable, Sendable {
        case start
        case skip
        /// 仍在 429 退避期内；调用方据此显示「请求过于频繁 · x 后重试」。
        case backingOff(until: Date)
    }

    static func decide(
        state: QuotaRefreshState,
        reason: QuotaRefreshReason,
        now: Date,
        minSuccessInterval: TimeInterval
    ) -> Decision {
        guard !state.inFlight else { return .skip }
        if let backoffUntil = state.backoffUntil, backoffUntil > now {
            return .backingOff(until: backoffUntil)
        }
        if reason == .periodic,
           let lastSuccessAt = state.lastSuccessAt,
           now.timeIntervalSince(lastSuccessAt) < minSuccessInterval
        {
            return .skip
        }
        if reason == .periodic, let cooldownUntil = state.failureCooldownUntil, cooldownUntil > now {
            return .skip
        }
        return .start
    }
}

/// 各额度服务刷新状态机里真正不同的部分，集中在这里，参数化后的 `AppState` 按 `QuotaApp` 查表。
/// 新增服务时先看这里要不要加分支，不要把差异写回各服务的复制代码里。
nonisolated enum QuotaRefreshPolicy {
    /// 定时刷新的最短成功间隔。导入的 Codex 账号与主 Codex 相同。
    static let defaultMinSuccessInterval: TimeInterval = 60

    static func minSuccessInterval(for app: QuotaApp) -> TimeInterval {
        switch app {
        // 仅通过官方 agy CLI 低频查额度，跟随全局刷新间隔但至少隔 5 分钟，避免高频冷启动子进程或触发风控。
        case .antigravity: return 5 * 60
        case .codex, .claude, .cursor, .commandCode, .opencodeGo: return defaultMinSuccessInterval
        }
    }

    /// 连续非 429 失败后定时刷新的冷却时长；nil 表示不冷却（沿用原行为）。
    /// Antigravity 失败时按 15 → 30 → 60 分钟递增，避免重复拉起失败的 agy 子进程。
    static func failureCooldown(for app: QuotaApp, consecutiveFailures: Int) -> TimeInterval? {
        switch app {
        case .antigravity:
            guard consecutiveFailures > 0 else { return nil }
            let exponent = Double(min(consecutiveFailures - 1, 2))
            return min(15 * 60 * pow(2, exponent), 60 * 60)
        case .codex, .claude, .cursor, .commandCode, .opencodeGo: return nil
        }
    }

    /// Claude 只有本轮官方 API 取数成功时清除 429 退避。
    static func clearsBackoffOnSuccess(_ app: QuotaApp, source: QuotaSnapshotSource) -> Bool {
        switch app {
        case .claude: return source == .api
        case .codex, .antigravity, .cursor, .commandCode, .opencodeGo: return true
        }
    }
}

/// 额度重置次数（Reset Credits）的低频同步策略。
/// 常规周期刷新按 30 分钟（成功）/ 15 分钟（失败）节流；当观测到已用额度大幅回落时提前同步，及时扣减次数。
nonisolated enum ResetCreditsRefreshPolicy {
    static let successInterval: TimeInterval = 30 * 60
    static let failureRetryInterval: TimeInterval = 15 * 60
    static let manualMinInterval: TimeInterval = 15
    static let quotaDropTriggerThreshold: Double = 20

    struct Attempt: Sendable, Equatable {
        var at: Date
        var succeeded: Bool
    }

    static func didQuotaDropSignificantly(previous: QuotaSnapshot?, current: QuotaSnapshot) -> Bool {
        guard let previous else { return false }
        if let prevPrimary = previous.primaryWindow,
           let currPrimary = current.primaryWindow,
           prevPrimary.usedPercent - currPrimary.usedPercent >= quotaDropTriggerThreshold
        {
            return true
        }
        if let prevSecondary = previous.secondaryWindow,
           let currSecondary = current.secondaryWindow,
           prevSecondary.usedPercent - currSecondary.usedPercent >= quotaDropTriggerThreshold
        {
            return true
        }
        return false
    }

    static func shouldRefresh(
        attempt: Attempt?,
        currentCredits: ResetCreditsSnapshot?,
        previousQuota: QuotaSnapshot?,
        currentQuota: QuotaSnapshot,
        reason: QuotaRefreshReason,
        now: Date
    ) -> Bool {
        guard let attempt else { return true }
        let elapsed = now.timeIntervalSince(attempt.at)
        switch reason {
        case .userInitiated:
            return elapsed >= manualMinInterval
        case .periodic:
            if !attempt.succeeded {
                return elapsed >= failureRetryInterval
            }
            if elapsed >= successInterval {
                return true
            }
            return (currentCredits?.effectiveAvailableCount(at: now) ?? 0) > 0
                && didQuotaDropSignificantly(previous: previousQuota, current: currentQuota)
        }
    }
}
