import XCTest
@testable import CCBar

/// 草案 §4.1 的 Provider 开关组合矩阵：计划构造与镜像判定。
final class QuotaRefreshPlanTests: XCTestCase {
    // MARK: - Plan 组合矩阵（纯函数）

    func testAllProvidersEnabled() {
        let plan = QuotaRefreshPlan.make(
            showCodex: true,
            showClaude: true,
            showCursor: true,
            showCommandCode: true,
            hasVisibleImported: true
        )
        XCTAssertTrue(plan.refreshCodex)
        XCTAssertTrue(plan.refreshClaude)
        XCTAssertTrue(plan.refreshCursor)
        XCTAssertTrue(plan.refreshCommandCode)
        XCTAssertTrue(plan.refreshImported)
        XCTAssertTrue(plan.canMirrorPrimary)
    }

    func testAllProvidersDisabled() {
        let plan = QuotaRefreshPlan.make(
            showCodex: false,
            showClaude: false,
            showCursor: false,
            showCommandCode: false,
            hasVisibleImported: false
        )
        XCTAssertFalse(plan.refreshCodex)
        XCTAssertFalse(plan.refreshClaude)
        XCTAssertFalse(plan.refreshCursor)
        XCTAssertFalse(plan.refreshCommandCode)
        XCTAssertFalse(plan.refreshImported)
        XCTAssertFalse(plan.canMirrorPrimary)
    }

    func testCodexOnly() {
        let plan = QuotaRefreshPlan.make(
            showCodex: true, showClaude: false, showCursor: false, hasVisibleImported: false
        )
        XCTAssertTrue(plan.refreshCodex)
        XCTAssertFalse(plan.refreshClaude)
        XCTAssertFalse(plan.refreshCursor)
        XCTAssertTrue(plan.canMirrorPrimary)
    }

    func testClaudeOnly() {
        let plan = QuotaRefreshPlan.make(
            showCodex: false, showClaude: true, showCursor: false, hasVisibleImported: false
        )
        XCTAssertFalse(plan.refreshCodex)
        XCTAssertTrue(plan.refreshClaude)
        XCTAssertFalse(plan.refreshCursor)
        XCTAssertFalse(plan.canMirrorPrimary)
    }

    func testCodexPlusClaude() {
        let plan = QuotaRefreshPlan.make(
            showCodex: true, showClaude: true, showCursor: false, hasVisibleImported: false
        )
        XCTAssertTrue(plan.refreshCodex)
        XCTAssertTrue(plan.refreshClaude)
        XCTAssertFalse(plan.refreshCursor)
        XCTAssertTrue(plan.canMirrorPrimary)
    }

    /// hasVisibleImported 只影响导入调度标志，不影响主 Provider 与镜像能力。
    func testVisibleImportedIndependentFromProviders() {
        let plan = QuotaRefreshPlan.make(
            showCodex: false, showClaude: false, showCursor: false, hasVisibleImported: true
        )
        XCTAssertFalse(plan.refreshCodex)
        XCTAssertFalse(plan.canMirrorPrimary)
        XCTAssertTrue(plan.refreshImported)
    }

    func testCursorOnly() {
        let plan = QuotaRefreshPlan.make(
            showCodex: false,
            showClaude: false,
            showCursor: true,
            hasVisibleImported: false
        )

        XCTAssertFalse(plan.refreshCodex)
        XCTAssertFalse(plan.refreshClaude)
        XCTAssertTrue(plan.refreshCursor)
        XCTAssertFalse(plan.refreshImported)
        XCTAssertFalse(plan.canMirrorPrimary)
    }

    func testCursorDisplayDefaultsStayDisabledUntilItsUIIsReleased() {
        let defaults = ProviderDisplaySettings.defaults(for: .cursor)

        XCTAssertFalse(defaults.enabled)
        XCTAssertFalse(defaults.menuBar)
        XCTAssertTrue(defaults.popover)
        XCTAssertFalse(defaults.floatingHUD)
    }

    func testCommandCodeOnly() {
        let plan = QuotaRefreshPlan.make(
            showCodex: false,
            showClaude: false,
            showCursor: false,
            showCommandCode: true,
            hasVisibleImported: false
        )

        XCTAssertFalse(plan.refreshCodex)
        XCTAssertFalse(plan.refreshClaude)
        XCTAssertFalse(plan.refreshCursor)
        XCTAssertTrue(plan.refreshCommandCode)
        XCTAssertFalse(plan.refreshImported)
        XCTAssertFalse(plan.canMirrorPrimary)
    }

    func testCommandCodeDisplayDefaultsStayDisabled() {
        let defaults = ProviderDisplaySettings.defaults(for: .commandCode)

        XCTAssertFalse(defaults.enabled)
        XCTAssertTrue(defaults.menuBar)
        XCTAssertTrue(defaults.popover)
        XCTAssertTrue(defaults.floatingHUD)
    }

    func testLegacyProviderDisplaySettingsJSONDecodesPopoverAsTrue() throws {
        let legacyJSON = #"{"enabled":true,"menuBar":false,"floatingHUD":true}"#
        let decoded = try JSONDecoder().decode(
            ProviderDisplaySettings.self,
            from: Data(legacyJSON.utf8)
        )
        XCTAssertTrue(decoded.enabled)
        XCTAssertFalse(decoded.menuBar)
        XCTAssertTrue(decoded.popover)
        XCTAssertTrue(decoded.floatingHUD)
        XCTAssertFalse(decoded.localOnly)
    }

    func testCursorUsageRefreshRemainsIndependentFromQuota() {
        let plan = QuotaRefreshPlan.make(
            showCodex: false,
            showClaude: false,
            showCursor: false,
            showCursorUsage: true,
            hasVisibleImported: false
        )
        XCTAssertFalse(plan.refreshCursor)
        XCTAssertTrue(plan.refreshCursorUsage)
        XCTAssertTrue(plan.needsCursorAuth)
    }

    // MARK: - 镜像判定矩阵（AppState 展示层）

    private var appState: AppState!
    private var savedCodexDisplay: ProviderDisplaySettings?
    private var savedCursorDisplay: ProviderDisplaySettings?
    private var savedFloatingEnabled: Bool!
    private var savedGlobalLocalOnly: Bool!

    @MainActor
    override func setUp() {
        super.setUp()
        savedCodexDisplay = SettingsStore.shared.providerDisplaySettings[.codex]
        savedCursorDisplay = SettingsStore.shared.providerDisplaySettings[.cursor]
        savedGlobalLocalOnly = SettingsStore.shared.localOnlyMode
        SettingsStore.shared.localOnlyMode = false
        // 测试读共享设置；先恢复默认展示位，避免本机关掉了 Codex 展示位时镜像用例失败。
        SettingsStore.shared.providerDisplaySettings[.codex] = .defaults(for: .codex)
        savedFloatingEnabled = SettingsStore.shared.floatingEnabled
        appState = AppState()
    }

    @MainActor
    override func tearDown() {
        if let savedCodexDisplay {
            SettingsStore.shared.providerDisplaySettings[.codex] = savedCodexDisplay
        } else {
            SettingsStore.shared.providerDisplaySettings.removeValue(forKey: .codex)
        }
        if let savedCursorDisplay {
            SettingsStore.shared.providerDisplaySettings[.cursor] = savedCursorDisplay
        } else {
            SettingsStore.shared.providerDisplaySettings.removeValue(forKey: .cursor)
        }
        SettingsStore.shared.floatingEnabled = savedFloatingEnabled
        SettingsStore.shared.localOnlyMode = savedGlobalLocalOnly
        appState = nil
        super.tearDown()
    }

    @MainActor
    func testIsQuotaActiveMatrix() {
        let settings = SettingsStore.shared

        settings.floatingEnabled = false
        settings.providerDisplaySettings[.codex] = ProviderDisplaySettings(
            enabled: false, menuBar: true, popover: true, floatingHUD: true
        )
        XCTAssertFalse(settings.isQuotaActive(for: .codex))

        settings.providerDisplaySettings[.codex] = ProviderDisplaySettings(
            enabled: true, menuBar: false, popover: false, floatingHUD: true, quotaPage: false
        )
        XCTAssertFalse(settings.isQuotaActive(for: .codex), "全局悬浮窗关闭时仅开 floatingHUD 不算活跃")

        settings.floatingEnabled = true
        XCTAssertTrue(settings.isQuotaActive(for: .codex), "全局悬浮窗开启后 floatingHUD 生效")

        settings.floatingEnabled = false
        settings.providerDisplaySettings[.codex] = ProviderDisplaySettings(
            enabled: true, menuBar: true, popover: false, floatingHUD: false
        )
        XCTAssertTrue(settings.isQuotaActive(for: .codex))

        settings.providerDisplaySettings[.codex] = ProviderDisplaySettings(
            enabled: true, menuBar: false, popover: true, floatingHUD: false
        )
        XCTAssertTrue(settings.isQuotaActive(for: .codex))

        settings.providerDisplaySettings[.codex] = ProviderDisplaySettings(
            enabled: true, menuBar: false, popover: false, floatingHUD: false, quotaPage: false
        )
        XCTAssertFalse(settings.isQuotaActive(for: .codex))

        settings.providerDisplaySettings[.codex] = ProviderDisplaySettings(
            enabled: true, menuBar: false, popover: false, floatingHUD: false, quotaPage: true
        )
        XCTAssertTrue(settings.isQuotaActive(for: .codex), "只开额度页也需要在线额度")

        settings.providerDisplaySettings[.cursor] = ProviderDisplaySettings(
            enabled: true, menuBar: false, popover: false, floatingHUD: false, quotaPage: true
        )
        XCTAssertFalse(settings.isQuotaActive(for: .cursor), "Cursor 没有额度页，quotaPage 不计入")
    }

    @MainActor
    func testLocalOnlyStopsQuotaAndImportedRefresh() {
        let settings = SettingsStore.shared
        let savedGlobalLocalOnly = settings.localOnlyMode
        let savedCodexDisplay = settings.providerDisplaySettings[.codex]
        let savedCursorDisplay = settings.providerDisplaySettings[.cursor]
        defer {
            settings.localOnlyMode = savedGlobalLocalOnly
            settings.providerDisplaySettings[.codex] = savedCodexDisplay
            settings.providerDisplaySettings[.cursor] = savedCursorDisplay
        }

        settings.localOnlyMode = false
        settings.providerDisplaySettings[.codex] = .defaults(for: .codex)
        XCTAssertTrue(settings.isQuotaActive(for: .codex))
        XCTAssertTrue(settings.supportsLocalOnlyMode(.codex))
        XCTAssertFalse(settings.supportsLocalOnlyMode(.cursor))

        settings.setProviderLocalOnly(true, for: .codex)
        XCTAssertTrue(settings.isEffectiveLocalOnly(for: .codex))
        XCTAssertFalse(settings.isQuotaActive(for: .codex))

        let plan = QuotaRefreshPlan.make(
            showCodex: settings.isQuotaActive(for: .codex),
            showClaude: false,
            showCursor: false,
            showCursorUsage: false,
            hasVisibleImported: !settings.isEffectiveLocalOnly(for: .codex)
        )
        XCTAssertFalse(plan.refreshCodex)
        XCTAssertFalse(plan.refreshImported)

        settings.setProviderLocalOnly(false, for: .codex)
        settings.providerDisplaySettings[.cursor] = ProviderDisplaySettings(
            enabled: true, menuBar: true, popover: true, floatingHUD: false
        )
        settings.localOnlyMode = true
        XCTAssertTrue(settings.isEffectiveLocalOnly(for: .cursor))
        XCTAssertFalse(settings.supportsLocalOnlyMode(.cursor))
        XCTAssertFalse(settings.isQuotaActive(for: .codex))
        XCTAssertFalse(settings.isQuotaActive(for: .cursor))
    }

    @MainActor
    func testFloatingHUDHiddenWhenLocalOnlyLeavesNothingToShow() {
        let settings = SettingsStore.shared
        let savedGlobalLocalOnly = settings.localOnlyMode
        let savedFloatingEnabled = settings.floatingEnabled
        let savedDisplays = settings.providerDisplaySettings
        defer {
            settings.localOnlyMode = savedGlobalLocalOnly
            settings.floatingEnabled = savedFloatingEnabled
            settings.providerDisplaySettings = savedDisplays
        }

        settings.localOnlyMode = false
        settings.floatingEnabled = true
        for app in QuotaApp.allCases {
            var display = ProviderDisplaySettings.defaults(for: app)
            display.enabled = true
            display.floatingHUD = true
            display.localOnly = false
            settings.providerDisplaySettings[app] = display
        }
        XCTAssertTrue(settings.hasVisibleFloatingProvider)
        XCTAssertTrue(settings.shouldShowFloatingHUD)

        settings.localOnlyMode = true
        XCTAssertFalse(settings.hasVisibleFloatingProvider)
        XCTAssertFalse(settings.shouldShowFloatingHUD, "全局纯本地开启后悬浮窗应隐藏")

        settings.localOnlyMode = false
        settings.setProviderLocalOnly(true, for: .codex)
        settings.setProviderLocalOnly(true, for: .claude)
        settings.setProviderLocalOnly(true, for: .antigravity)
        for app in [QuotaApp.cursor, .commandCode, .opencodeGo] {
            var display = settings.providerDisplaySettings[app, default: .defaults(for: app)]
            display.enabled = false
            settings.providerDisplaySettings[app] = display
        }
        XCTAssertFalse(settings.hasVisibleFloatingProvider)
        XCTAssertFalse(settings.shouldShowFloatingHUD, "所有可本地扫描的服务切纯本地后悬浮窗应隐藏")
        XCTAssertTrue(settings.isProviderShownInFloatingHUD(.codex), "隐藏悬浮窗不改写各 Agent 的悬浮窗偏好")

        settings.setProviderLocalOnly(false, for: .codex)
        settings.setProviderLocalOnly(false, for: .claude)
        settings.setProviderLocalOnly(false, for: .antigravity)
        XCTAssertTrue(settings.shouldShowFloatingHUD, "关闭纯本地后原悬浮窗偏好恢复")
        XCTAssertTrue(settings.isProviderShownInFloatingHUD(.codex))

        for app in QuotaApp.allCases {
            var display = settings.providerDisplaySettings[app, default: .defaults(for: app)]
            display.enabled = false
            settings.providerDisplaySettings[app] = display
        }
        XCTAssertFalse(settings.hasVisibleFloatingProvider)
        XCTAssertTrue(settings.shouldShowFloatingHUD, "非纯本地且没有可见 Agent 时保留空态")
    }

    @MainActor
    func testMirrorDisabledWhenPrimaryDisplaysAllOff() {
        appState.codexAccount = makePrimary(accountId: "acc-1", userId: "user-1")
        let imported = makeAccount(id: "acc-1:user-1")
        SettingsStore.shared.floatingEnabled = false
        SettingsStore.shared.providerDisplaySettings[.codex] = ProviderDisplaySettings(
            enabled: true, menuBar: false, popover: false, floatingHUD: true, quotaPage: false
        )
        XCTAssertFalse(appState.importedCodexAccountMirrorsPrimary(imported))
    }

    private func makeAccount(id: String) -> ImportedCodexAccount {
        ImportedCodexAccount(
            id: id,
            alias: "",
            email: nil,
            planType: nil,
            visibleInPopover: true,
            addedAt: Date()
        )
    }

    private func makePrimary(accountId: String, userId: String?) -> CodexAccount {
        CodexAccount(
            email: nil,
            planType: nil,
            accountId: accountId,
            chatgptUserId: userId,
            lastRefresh: nil,
            expiredGuess: false,
            rawClaimKeys: [],
            accessToken: nil,
            refreshToken: nil,
            idToken: nil
        )
    }

    @MainActor
    func testMirrorPrimaryOnSameIdentity() {
        appState.codexAccount = makePrimary(accountId: "acc-1", userId: "user-1")
        let imported = makeAccount(id: "acc-1:user-1")
        SettingsStore.shared.showCodex = true
        XCTAssertTrue(appState.importedCodexAccountMirrorsPrimary(imported))
    }

    /// 主 Codex 关闭时，即使内存还留有旧身份，导入账号也不能镜像旧快照（草案 2.1）。
    @MainActor
    func testMirrorDisabledWhenPrimaryProviderOff() {
        appState.codexAccount = makePrimary(accountId: "acc-1", userId: "user-1")
        let imported = makeAccount(id: "acc-1:user-1")
        SettingsStore.shared.showCodex = false
        XCTAssertFalse(appState.importedCodexAccountMirrorsPrimary(imported))
    }

    @MainActor
    func testNoMirrorOnDifferentIdentity() {
        appState.codexAccount = makePrimary(accountId: "acc-1", userId: "user-1")
        let imported = makeAccount(id: "acc-2:user-2")
        SettingsStore.shared.showCodex = true
        XCTAssertFalse(appState.importedCodexAccountMirrorsPrimary(imported))
    }

    @MainActor
    func testNoMirrorWhenPrimaryMissing() {
        appState.codexAccount = nil
        let imported = makeAccount(id: "acc-1:user-1")
        SettingsStore.shared.showCodex = true
        XCTAssertFalse(appState.importedCodexAccountMirrorsPrimary(imported))
    }

    /// 老数据：导入账号无 user_id（单段 id），主账号有 user_id → 退化为 accountId 相同即镜像。
    @MainActor
    func testMirrorDegradesToAccountIdWhenImportedUserIdMissing() {
        appState.codexAccount = makePrimary(accountId: "acc-1", userId: "user-1")
        let imported = makeAccount(id: "acc-1")
        SettingsStore.shared.showCodex = true
        XCTAssertTrue(appState.importedCodexAccountMirrorsPrimary(imported))
    }
}

/// 「是否开始刷新」的纯函数与各服务差异表（改进建议 2026-11 第 3 条）。
final class QuotaRefreshGateTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func decide(
        _ state: QuotaRefreshState,
        reason: QuotaRefreshReason = .periodic,
        interval: TimeInterval = QuotaRefreshPolicy.defaultMinSuccessInterval
    ) -> QuotaRefreshGate.Decision {
        QuotaRefreshGate.decide(state: state, reason: reason, now: now, minSuccessInterval: interval)
    }

    func testStartsWithFreshState() {
        XCTAssertEqual(decide(QuotaRefreshState()), .start)
    }

    func testSkipsWhileInFlight() {
        var state = QuotaRefreshState()
        state.inFlight = true
        XCTAssertEqual(decide(state), .skip)
        XCTAssertEqual(decide(state, reason: .userInitiated), .skip)
    }

    func testBackoffBlocksPeriodicAndManualRefresh() {
        var state = QuotaRefreshState()
        let until = now.addingTimeInterval(300)
        state.backoffUntil = until
        XCTAssertEqual(decide(state), .backingOff(until: until))
        XCTAssertEqual(decide(state, reason: .userInitiated), .backingOff(until: until))
    }

    func testExpiredBackoffAllowsRefresh() {
        var state = QuotaRefreshState()
        state.backoffUntil = now.addingTimeInterval(-1)
        XCTAssertEqual(decide(state), .start)
    }

    func testInFlightTakesPrecedenceOverBackoff() {
        var state = QuotaRefreshState()
        state.inFlight = true
        state.backoffUntil = now.addingTimeInterval(300)
        XCTAssertEqual(decide(state), .skip)
    }

    func testMinSuccessIntervalOnlyLimitsPeriodicRefresh() {
        var state = QuotaRefreshState()
        state.lastSuccessAt = now.addingTimeInterval(-30)
        XCTAssertEqual(decide(state), .skip)
        XCTAssertEqual(decide(state, reason: .userInitiated), .start)
    }

    func testPeriodicRefreshStartsAfterMinSuccessInterval() {
        var state = QuotaRefreshState()
        state.lastSuccessAt = now.addingTimeInterval(-60)
        XCTAssertEqual(decide(state), .start)
    }

    func testAntigravityUsesLongerMinSuccessInterval() {
        XCTAssertEqual(QuotaRefreshPolicy.minSuccessInterval(for: .antigravity), 300)
        for app in QuotaApp.allCases where app != .antigravity {
            XCTAssertEqual(QuotaRefreshPolicy.minSuccessInterval(for: app), 60, "\(app)")
        }
        var state = QuotaRefreshState()
        state.lastSuccessAt = now.addingTimeInterval(-180)
        XCTAssertEqual(decide(state, interval: QuotaRefreshPolicy.minSuccessInterval(for: .antigravity)), .skip)
        XCTAssertEqual(decide(state, interval: QuotaRefreshPolicy.minSuccessInterval(for: .codex)), .start)
        state.lastSuccessAt = now.addingTimeInterval(-300)
        XCTAssertEqual(decide(state, interval: QuotaRefreshPolicy.minSuccessInterval(for: .antigravity)), .start)
    }

    func testClaudeKeepsBackoffAfterCLIFallbackSuccess() {
        XCTAssertTrue(QuotaRefreshPolicy.clearsBackoffOnSuccess(.claude, source: .api))
        XCTAssertFalse(QuotaRefreshPolicy.clearsBackoffOnSuccess(.claude, source: .cliFallback))
        for app in QuotaApp.allCases where app != .claude {
            XCTAssertTrue(QuotaRefreshPolicy.clearsBackoffOnSuccess(app, source: .api), "\(app)")
            XCTAssertTrue(QuotaRefreshPolicy.clearsBackoffOnSuccess(app, source: .antigravityCLI), "\(app)")
        }
    }
}
