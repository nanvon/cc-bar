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

    func testAntigravityBoundedFailureCooldownAndOtherProvidersUnchanged() {
        // 临时失败按 2 -> 5 -> 15 -> 30 -> 60 分钟递增并封顶。
        XCTAssertEqual(QuotaRefreshPolicy.failureCooldown(for: .antigravity, consecutiveFailures: 0), nil)
        XCTAssertEqual(QuotaRefreshPolicy.failureCooldown(for: .antigravity, consecutiveFailures: 1, error: .transport("err")), 2 * 60)
        XCTAssertEqual(QuotaRefreshPolicy.failureCooldown(for: .antigravity, consecutiveFailures: 2, error: .network(.cannotConnect)), 5 * 60)
        XCTAssertEqual(QuotaRefreshPolicy.failureCooldown(for: .antigravity, consecutiveFailures: 3, error: .transport("err")), 15 * 60)
        XCTAssertEqual(QuotaRefreshPolicy.failureCooldown(for: .antigravity, consecutiveFailures: 4, error: .transport("err")), 30 * 60)
        XCTAssertEqual(QuotaRefreshPolicy.failureCooldown(for: .antigravity, consecutiveFailures: 5, error: .transport("err")), 60 * 60)
        XCTAssertEqual(QuotaRefreshPolicy.failureCooldown(for: .antigravity, consecutiveFailures: 9, error: .transport("err")), 60 * 60)

        // 已确认登出按 15 -> 30 -> 60 分钟低频退避并封顶。
        XCTAssertEqual(QuotaRefreshPolicy.failureCooldown(for: .antigravity, consecutiveFailures: 1, error: .antigravitySignedOut), 15 * 60)
        XCTAssertEqual(QuotaRefreshPolicy.failureCooldown(for: .antigravity, consecutiveFailures: 2, error: .antigravitySignedOut), 30 * 60)
        XCTAssertEqual(QuotaRefreshPolicy.failureCooldown(for: .antigravity, consecutiveFailures: 3, error: .antigravitySignedOut), 60 * 60)
        XCTAssertEqual(QuotaRefreshPolicy.failureCooldown(for: .antigravity, consecutiveFailures: 6, error: .antigravitySignedOut), 60 * 60)

        // 其他共享 Provider 行为不受影响。
        for app in QuotaApp.allCases where app != .antigravity {
            XCTAssertNil(QuotaRefreshPolicy.failureCooldown(for: app, consecutiveFailures: 1), "\(app)")
            XCTAssertNil(QuotaRefreshPolicy.failureCooldown(for: app, consecutiveFailures: 5, error: .transport("err")), "\(app)")
        }
    }

    func testWakeClearsOnlyTransientCooldownAfterMinElapsed() {
        var state = QuotaRefreshState()
        state.failureCooldownUntil = now.addingTimeInterval(30 * 60)
        state.lastAttemptAt = now.addingTimeInterval(-120)
        XCTAssertTrue(QuotaRefreshGate.shouldClearTransientCooldownOnWake(state: state, now: now))

        // 刚尝试过（<60s）不解除，避免快速唤醒风暴。
        state.lastAttemptAt = now.addingTimeInterval(-30)
        XCTAssertFalse(QuotaRefreshGate.shouldClearTransientCooldownOnWake(state: state, now: now))

        // 已确认登出、429 退避、在途请求均不解除。
        state.lastAttemptAt = now.addingTimeInterval(-120)
        state.lastErrorIsSignedOut = true
        XCTAssertFalse(QuotaRefreshGate.shouldClearTransientCooldownOnWake(state: state, now: now))

        state.lastErrorIsSignedOut = false
        state.backoffUntil = now.addingTimeInterval(300)
        XCTAssertFalse(QuotaRefreshGate.shouldClearTransientCooldownOnWake(state: state, now: now))

        state.backoffUntil = nil
        state.inFlight = true
        XCTAssertFalse(QuotaRefreshGate.shouldClearTransientCooldownOnWake(state: state, now: now))
    }

    @MainActor
    func testAppStateAntigravityPreservesCacheOnFailureAndRecoversOnWakeCredentialChangeOrRefresh() async {
        let appState = AppState()
        let accountV1 = AntigravityAccount(
            email: "user@example.com",
            accessToken: "tok-1",
            refreshToken: "ref-1",
            expiryDate: Date().addingTimeInterval(3600),
            credentialSignature: "sig-1",
            source: .keychain
        )
        let accountV2 = AntigravityAccount(
            email: "user@example.com",
            accessToken: "tok-2",
            refreshToken: "ref-1",
            expiryDate: Date().addingTimeInterval(3600),
            credentialSignature: "sig-2",
            source: .keychain
        )
        let initialSnapshot = QuotaSnapshot(
            app: .antigravity,
            primaryLimit: QuotaLimit(
                id: "gemini-5h",
                kind: .fiveHour,
                displayName: "Gemini 5H",
                window: QuotaWindow(usedPercent: 26, resetsAt: Date().addingTimeInterval(7200), windowSeconds: 5 * 3600),
                isActive: nil
            ),
            secondaryLimit: QuotaLimit(
                id: "gemini-weekly",
                kind: .weekly,
                displayName: "Gemini WK",
                window: QuotaWindow(usedPercent: 52.2, resetsAt: Date().addingTimeInterval(86400 * 3), windowSeconds: 7 * 24 * 3600),
                isActive: nil
            ),
            planType: nil,
            fetchedAt: Date().addingTimeInterval(-600)
        )

        appState.applyAntigravityCredentialReload(accountV1)
        appState.applyAntigravityQuotaResult(.success(initialSnapshot), for: accountV1, alertEntryVersion: 0, alertSettingsVersion: 0)
        XCTAssertEqual(appState.antigravityQuota?.primaryWindow?.remainingPercent ?? 0, 74, accuracy: 0.01)
        XCTAssertEqual(appState.antigravityQuota?.weeklyLimit?.window.remainingPercent ?? 0, 47.8, accuracy: 0.01)
        XCTAssertNil(appState.antigravityQuotaError)

        // 1. 临时网络失败：保留已有 5h / 周额度缓存，清晰标记错误与网络状态，并进入 2 分钟冷却。
        appState.applyAntigravityQuotaResult(.failure(.network(.cannotConnect)), for: accountV1, alertEntryVersion: 0, alertSettingsVersion: 0)
        XCTAssertEqual(appState.antigravityQuota?.primaryWindow?.remainingPercent ?? 0, 74, accuracy: 0.01)
        XCTAssertEqual(appState.antigravityQuota?.weeklyLimit?.window.remainingPercent ?? 0, 47.8, accuracy: 0.01)
        XCTAssertNotNil(appState.antigravityQuotaError)
        XCTAssertTrue(appState.antigravityRefreshState.lastErrorIsNetwork)
        XCTAssertFalse(appState.antigravityRefreshState.lastErrorIsSignedOut)
        XCTAssertEqual(appState.antigravityRefreshState.consecutiveFailures, 1)
        XCTAssertNotNil(appState.antigravityRefreshState.failureCooldownUntil)

        // 2. 睡眠唤醒（距上次尝试 >60s）解除临时失败冷却。
        appState.antigravityRefreshState.lastAttemptAt = Date().addingTimeInterval(-120)
        await appState.prepareForSystemWake()
        XCTAssertNil(appState.antigravityRefreshState.failureCooldownUntil)

        // 3. 真实登出标记 lastErrorIsSignedOut 并保留缓存；同一账号凭据更新后解除冷却且保留缓存。
        appState.applyAntigravityQuotaResult(.signedOut, for: accountV1, alertEntryVersion: 0, alertSettingsVersion: 0)
        XCTAssertTrue(appState.antigravityRefreshState.lastErrorIsSignedOut)
        XCTAssertNotNil(appState.antigravityRefreshState.failureCooldownUntil)
        XCTAssertNotNil(appState.antigravityQuota)

        appState.applyAntigravityCredentialReload(accountV2)
        XCTAssertNil(appState.antigravityRefreshState.failureCooldownUntil)
        XCTAssertEqual(appState.antigravityRefreshState.consecutiveFailures, 0)
        XCTAssertFalse(appState.antigravityRefreshState.lastErrorIsSignedOut)
        XCTAssertNotNil(appState.antigravityQuota, "same-account token rotation must keep cached quota")
        appState.applyAntigravityQuotaResult(.signedOut, for: accountV1, alertEntryVersion: 0, alertSettingsVersion: 0)
        XCTAssertFalse(appState.antigravityRefreshState.lastErrorIsSignedOut)
        XCTAssertNil(appState.antigravityRefreshState.failureCooldownUntil)

        // 4. 在途刷新期间同一账号 token 轮换（accountV1 -> accountV2），成功结果不应被静默丢弃。
        let recoveredSnapshot = QuotaSnapshot(
            app: .antigravity,
            primaryLimit: QuotaLimit(
                id: "gemini-5h",
                kind: .fiveHour,
                displayName: "Gemini 5H",
                window: QuotaWindow(usedPercent: 20, resetsAt: Date().addingTimeInterval(7200), windowSeconds: 5 * 3600),
                isActive: nil
            ),
            secondaryLimit: QuotaLimit(
                id: "gemini-weekly",
                kind: .weekly,
                displayName: "Gemini WK",
                window: QuotaWindow(usedPercent: 40, resetsAt: Date().addingTimeInterval(86400 * 3), windowSeconds: 7 * 24 * 3600),
                isActive: nil
            ),
            planType: nil,
            fetchedAt: Date()
        )
        appState.applyAntigravityQuotaResult(.success(recoveredSnapshot), for: accountV1, alertEntryVersion: 0, alertSettingsVersion: 0)
        XCTAssertNil(appState.antigravityQuotaError)
        XCTAssertEqual(appState.antigravityQuota?.primaryWindow?.remainingPercent ?? 0, 80, accuracy: 0.01)
        XCTAssertEqual(appState.antigravityQuota?.weeklyLimit?.window.remainingPercent ?? 0, 60, accuracy: 0.01)

        // 5. 429 限流退避不会被睡眠唤醒或凭据变化绕过，同时保留已有快照。
        appState.applyAntigravityQuotaResult(.failure(.http(429, "rate limited")), for: accountV2, alertEntryVersion: 0, alertSettingsVersion: 0)
        let backoffUntil = try? XCTUnwrap(appState.antigravityRefreshState.backoffUntil)
        XCTAssertNotNil(backoffUntil)
        XCTAssertEqual(appState.antigravityQuota?.primaryWindow?.remainingPercent ?? 0, 80, accuracy: 0.01)
        appState.antigravityRefreshState.lastAttemptAt = Date().addingTimeInterval(-120)
        await appState.prepareForSystemWake()
        XCTAssertEqual(appState.antigravityRefreshState.backoffUntil, backoffUntil)
        appState.applyAntigravityCredentialReload(accountV1)
        XCTAssertEqual(appState.antigravityRefreshState.backoffUntil, backoffUntil)
    }
}
