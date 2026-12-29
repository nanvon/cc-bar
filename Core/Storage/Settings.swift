import CoreGraphics
import Foundation
import Observation
import ServiceManagement

/// Token 大数的显示单位（设置项，默认跟随界面语言）。
enum TokenUnitStyle: String, CaseIterable, Identifiable {
    case automatic
    case chinese
    case western

    var id: String { rawValue }
}

enum QuotaIntervalChoice: String, CaseIterable, Identifiable {
    case m1
    case m2
    case m3
    case m5
    case m10

    var id: String { rawValue }

    var seconds: TimeInterval? {
        switch self {
        case .m1: return 60
        case .m2: return 2 * 60
        case .m3: return 3 * 60
        case .m5: return 5 * 60
        case .m10: return 10 * 60
        }
    }

    var displayName: String {
        switch self {
        case .m1: return "1 分钟"
        case .m2: return "2 分钟"
        case .m3: return "3 分钟"
        case .m5: return "5 分钟"
        case .m10: return "10 分钟"
        }
    }
}

enum UsageIntervalChoice: String, CaseIterable, Identifiable {
    case m1
    case m2
    case m3
    case m5
    case m10

    var id: String { rawValue }

    var seconds: TimeInterval {
        switch self {
        case .m1: return 60
        case .m2: return 2 * 60
        case .m3: return 3 * 60
        case .m5: return 5 * 60
        case .m10: return 10 * 60
        }
    }

    var displayName: String {
        switch self {
        case .m1: return "1 分钟"
        case .m2: return "2 分钟"
        case .m3: return "3 分钟"
        case .m5: return "5 分钟"
        case .m10: return "10 分钟"
        }
    }
}

enum ResetTimeDisplay: String, CaseIterable, Identifiable {
    case relative
    case absolute

    var id: String { rawValue }
}

enum MenuBarWindowChoice: String, CaseIterable, Identifiable {
    case primary
    case weekly
    case both

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .primary: return "主要额度"
        case .weekly: return "WK 窗口"
        case .both: return "两者都显示"
        }
    }
}

struct ProviderDisplaySettings: Sendable, Codable, Equatable {
    var enabled: Bool
    var menuBar: Bool
    var popover: Bool
    var floatingHUD: Bool
    /// 主窗口「额度」页。只有提供额度周期的服务（`QuotaProviderDescriptor.supportsQuotaPage`）读它。
    var quotaPage: Bool
    /// 该服务的低额度提醒；全局「开启额度提醒」打开时才生效。
    var alerts: Bool
    /// 单服务纯本地模式：开启后仅扫描本机对话记录，不读取登录凭据或发出在线请求；
    /// 保留原有展示位与提醒偏好，关闭后原样恢复。
    var localOnly: Bool

    init(
        enabled: Bool,
        menuBar: Bool,
        popover: Bool = true,
        floatingHUD: Bool,
        quotaPage: Bool = true,
        alerts: Bool = true,
        localOnly: Bool = false
    ) {
        self.enabled = enabled
        self.menuBar = menuBar
        self.popover = popover
        self.floatingHUD = floatingHUD
        self.quotaPage = quotaPage
        self.alerts = alerts
        self.localOnly = localOnly
    }

    private enum CodingKeys: String, CodingKey {
        case enabled
        case menuBar
        case popover
        case floatingHUD
        case quotaPage
        case alerts
        case localOnly
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try container.decode(Bool.self, forKey: .enabled)
        menuBar = try container.decode(Bool.self, forKey: .menuBar)
        popover = try container.decodeIfPresent(Bool.self, forKey: .popover) ?? true
        floatingHUD = try container.decode(Bool.self, forKey: .floatingHUD)
        quotaPage = try container.decodeIfPresent(Bool.self, forKey: .quotaPage) ?? true
        alerts = try container.decodeIfPresent(Bool.self, forKey: .alerts) ?? true
        localOnly = try container.decodeIfPresent(Bool.self, forKey: .localOnly) ?? false
    }

    static let enabledByDefault = ProviderDisplaySettings(
        enabled: true,
        menuBar: true,
        popover: true,
        floatingHUD: true
    )

    /// Cursor、Command Code 与 OpenCode Go 首次出现时保持关闭；只有用户主动开启后，
    /// 才会进入远端刷新链路，避免未配置的机器产生后台失败状态。
    /// Antigravity 默认开启（云端凭据直连，无本地进程依赖）。
    ///
    /// Command Code 与 OpenCode Go 的 `menuBar` / `floatingHUD` 刻意留 true，与 Cursor 不同：
    /// 子开关只在 `enabled` 为真时才生效（见 `effectiveMenuBarVisibility` / `effectivePopoverVisibility` /
    /// `effectiveFloatingVisibility`），所以关闭状态下三者行为完全一致；差别在用户后来打开
    /// 总开关的那一刻——Command Code 直接出现在菜单栏、弹出面板和悬浮窗，Cursor 的 `popover` 默认留 true（打开总开关即能在弹出面板看到），但 `menuBar` / `floatingHUD` 留 false，不替用户决定菜单栏和悬浮窗展示位。
    /// 改这几个默认值会改变已装机用户开启 Provider 后的首屏，不要当成笔误「对齐」掉。
    static func defaults(for app: QuotaApp) -> ProviderDisplaySettings {
        switch app {
        case .codex, .claude, .antigravity:
            enabledByDefault
        case .cursor:
            ProviderDisplaySettings(enabled: false, menuBar: false, popover: true, floatingHUD: false)
        case .commandCode, .opencodeGo:
            ProviderDisplaySettings(enabled: false, menuBar: true, popover: true, floatingHUD: true)
        }
    }
}

/// 服务顺序里的一项：额度服务，或只有用量的服务（Pi / OpenCode / DSH）。
/// Codex / Claude Code / Cursor 在额度和用量里是同一个服务，只记 `.quota` 一项。
/// 持久化用 rawValue，与 `QuotaApp` / `UsageApp` 的 rawValue 相同。
nonisolated enum ServiceOrderItem: Hashable, Sendable {
    case quota(QuotaApp)
    case usage(UsageApp)

    /// 没有对应额度服务的用量数据源，按 `UsageApp` 声明顺序。
    static var usageOnlyApps: [UsageApp] {
        let mapped = Set(QuotaApp.allCases.compactMap(\.usageApp))
        return UsageApp.allCases.filter { !mapped.contains($0) }
    }

    init?(rawValue: String) {
        if let app = QuotaApp(rawValue: rawValue) {
            self = .quota(app)
        } else if let app = UsageApp(rawValue: rawValue), Self.usageOnlyApps.contains(app) {
            self = .usage(app)
        } else {
            return nil
        }
    }

    var rawValue: String {
        switch self {
        case .quota(let app): return app.rawValue
        case .usage(let app): return app.rawValue
        }
    }

    /// 主窗口统计用的数据源；没有用量的额度服务为 nil。
    var usageApp: UsageApp? {
        switch self {
        case .quota(let app): return app.usageApp
        case .usage(let app): return app
        }
    }
}

/// OpenCode Go 凭据来源偏好，取值与 `CommandCodeCredentialPreference` 相同。
/// 声明为 nonisolated：凭据读取在后台任务里比较它。
nonisolated enum OpenCodeGoCredentialPreference: String, CaseIterable, Identifiable, Codable, Sendable {
    case automatic
    case manual

    var id: String { rawValue }
}

enum CommandCodeCredentialPreference: String, CaseIterable, Identifiable, Codable {
    case automatic
    case manual

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .automatic: return "自动（推荐）"
        case .manual: return "手动 API Key"
        }
    }
}

@Observable
@MainActor
final class SettingsStore {
    static let shared = SettingsStore()

    private let defaults: UserDefaults

    // 主 Provider 的总开关、菜单栏 / 弹出面板 / 悬浮窗 / 额度页展示位与按服务提醒。
    // 统一按 QuotaApp 索引，新增 Provider 时不再扩平行字段。
    var providerDisplaySettings: [QuotaApp: ProviderDisplaySettings] {
        didSet {
            saveProviderDisplaySettings()
            if QuotaApp.allCases.contains(where: {
                let old = oldValue[$0, default: .defaults(for: $0)]
                let new = providerDisplaySettings[$0, default: .defaults(for: $0)]
                return Self.isQuotaActive(old, app: $0, floatingEnabled: floatingEnabled, localOnlyMode: localOnlyMode)
                    != Self.isQuotaActive(new, app: $0, floatingEnabled: floatingEnabled, localOnlyMode: localOnlyMode)
                    || old.alerts != new.alerts
            }) {
                quotaAlertRuntimeVersion &+= 1
            }
        }
    }

    /// 全部服务的展示顺序（设置页拖拽写入）：额度服务与只有用量的 Pi / OpenCode / DSH 混排。
    /// 默认额度服务按 `QuotaProviderDescriptor.allProviders`，再接 Pi / OpenCode / DSH。
    /// 设置列表读全部；菜单栏 / Popover / 悬浮窗只取额度服务，主窗口统计只取有用量的服务。
    var serviceOrder: [ServiceOrderItem] {
        didSet { saveServiceOrder() }
    }

    // 统计页按服务统计的显示配置；本地服务默认全开，Cursor 远端服务默认关闭。
    var usageServiceVisibility: [UsageApp: Bool] {
        didSet { saveUsageServiceVisibility() }
    }

    // 运行时 Cursor 账号可用性，由 AppState 的账号检测同步，不持久化。
    // 乐观初值 true：启动瞬间 loadCursor 还没跑完，先按上次偏好渲染，避免统计页闪一下空白。
    var cursorAccountDetected: Bool = true

    // 运行时 Command Code 账号可用性，由 AppState 的账号检测同步，不持久化。
    var commandCodeAccountDetected: Bool = true

    // 手动填入额度弹窗的数值口径偏好（剩余 % / 已用 %），默认剩余 %。
    var manualQuotaInputMode: ManualQuotaInputMode {
        didSet { defaults.set(manualQuotaInputMode.rawValue, forKey: Keys.manualQuotaInputMode) }
    }

    // Command Code 凭据来源偏好
    var commandCodeCredentialPreference: CommandCodeCredentialPreference {
        didSet { defaults.set(commandCodeCredentialPreference.rawValue, forKey: Keys.commandCodeCredentialPreference) }
    }

    // OpenCode Go 凭据来源偏好
    var opencodeGoCredentialPreference: OpenCodeGoCredentialPreference {
        didSet { defaults.set(opencodeGoCredentialPreference.rawValue, forKey: Keys.opencodeGoCredentialPreference) }
    }

    // 兼容现有调用方的语义化入口。
    var showCodex: Bool {
        get { isProviderEnabled(.codex) }
        set { setProviderEnabled(newValue, for: .codex) }
    }
    var showClaude: Bool {
        get { isProviderEnabled(.claude) }
        set { setProviderEnabled(newValue, for: .claude) }
    }
    var showAntigravity: Bool {
        get { isProviderEnabled(.antigravity) }
        set { setProviderEnabled(newValue, for: .antigravity) }
    }
    var menuBarShowCodex: Bool {
        get { isProviderShownInMenuBar(.codex) }
        set { setProviderShownInMenuBar(newValue, for: .codex) }
    }
    var menuBarShowClaude: Bool {
        get { isProviderShownInMenuBar(.claude) }
        set { setProviderShownInMenuBar(newValue, for: .claude) }
    }
    var menuBarShowAntigravity: Bool {
        get { isProviderShownInMenuBar(.antigravity) }
        set { setProviderShownInMenuBar(newValue, for: .antigravity) }
    }

    // 菜单栏
    var menuBarWindow: MenuBarWindowChoice { didSet { defaults.set(menuBarWindow.rawValue, forKey: Keys.menuBarWindow) } }

    /// 全局纯本地模式总闸门：开启后仅扫描本机对话记录，不读取登录凭据或钥匙串，
    /// 不发出在线额度、token 续期、Cursor 用量或官方服务状态请求；保留原有展示位偏好。
    var localOnlyMode: Bool {
        didSet {
            defaults.set(localOnlyMode, forKey: Keys.localOnlyMode)
            if oldValue != localOnlyMode {
                quotaAlertRuntimeVersion &+= 1
            }
        }
    }

    // 悬浮窗
    var floatingEnabled: Bool {
        didSet {
            defaults.set(floatingEnabled, forKey: Keys.floatingEnabled)
            if oldValue != floatingEnabled,
               QuotaApp.allCases.contains(where: {
                   let display = providerDisplaySettings[$0, default: .defaults(for: $0)]
                   return Self.isQuotaActive(display, app: $0, floatingEnabled: oldValue, localOnlyMode: localOnlyMode)
                       != Self.isQuotaActive(display, app: $0, floatingEnabled: floatingEnabled, localOnlyMode: localOnlyMode)
               })
            {
                quotaAlertRuntimeVersion &+= 1
            }
        }
    }
    var floatingShowCodex: Bool {
        get { isProviderShownInFloatingHUD(.codex) }
        set { setProviderShownInFloatingHUD(newValue, for: .codex) }
    }
    var floatingShowClaude: Bool {
        get { isProviderShownInFloatingHUD(.claude) }
        set { setProviderShownInFloatingHUD(newValue, for: .claude) }
    }
    var floatingShowAntigravity: Bool {
        get { isProviderShownInFloatingHUD(.antigravity) }
        set { setProviderShownInFloatingHUD(newValue, for: .antigravity) }
    }

    // 刷新
    var quotaInterval: QuotaIntervalChoice { didSet { defaults.set(quotaInterval.rawValue, forKey: Keys.quotaInterval) } }
    var usageInterval: UsageIntervalChoice { didSet { defaults.set(usageInterval.rawValue, forKey: Keys.usageInterval) } }
    var resetTimeDisplay: ResetTimeDisplay { didSet { defaults.set(resetTimeDisplay.rawValue, forKey: Keys.resetTimeDisplay) } }

    /// 统计页排行口径（默认 Tokens），见 `StatsRankMetric`。
    var statsRankMetric: StatsRankMetric { didSet { defaults.set(statsRankMetric.rawValue, forKey: Keys.statsRankMetric) } }
    /// Token 大数的显示单位，见 `TokenUnitStyle`。
    var tokenUnitStyle: TokenUnitStyle { didSet { defaults.set(tokenUnitStyle.rawValue, forKey: Keys.tokenUnitStyle) } }

    /// 额度用满预估的 Codex 卡与弹出面板的 Codex 花费是否计入 Pi / OpenCode / DSH 里使用 Codex 订阅的用量
    /// （默认只算 Codex 自己的日志）。
    /// 只影响展示：周期桶始终按来源 Agent 分别归集，切换不需要重建。
    var cycleIncludesOtherAgents: Bool {
        didSet { defaults.set(cycleIncludesOtherAgents, forKey: Keys.cycleIncludesOtherAgents) }
    }

    /// 额度页用满预估和 Popover 花费中，Antigravity 是否计入 Pi / OpenCode / DSH 里的 Antigravity 订阅用量
    /// （默认关）。经 Magpie agy 插件的用量由 `AntigravityBridgeUsage` 提供，不受此开关影响。
    /// 只影响展示：周期桶始终按来源 Agent 分别归集，切换不需要重建。
    var cycleIncludesOtherAgentsForAntigravity: Bool {
        didSet { defaults.set(cycleIncludesOtherAgentsForAntigravity, forKey: Keys.cycleIncludesOtherAgentsForAntigravity) }
    }

    /// Pi 没有计时插件记录时，是否用请求总耗时（含首字等待）近似计算输出速度（默认关闭）。
    /// 只影响展示：精确与近似计时在桶里分开累计，切换不需要重建；插件记录的精确计时始终计入。
    var piEstimatedOutputSpeed: Bool {
        didSet { defaults.set(piEstimatedOutputSpeed, forKey: Keys.piEstimatedOutputSpeed) }
    }

    /// 是否在 Popover 中显示 OpenAI / Anthropic 服务状态圆点
    var showServiceStatus: Bool { didSet { defaults.set(showServiceStatus, forKey: Keys.showServiceStatus) } }

    /// 是否在 Popover 底部显示「最近对话」（今天有活动的本机对话）
    var showRecentConversations: Bool {
        didSet { defaults.set(showRecentConversations, forKey: Keys.showRecentConversations) }
    }

    static let recentConversationLimitRange = 3...10

    /// Popover「最近对话」最多显示几条，3～10，默认 5
    var recentConversationLimit: Int {
        didSet { defaults.set(recentConversationLimit, forKey: Keys.recentConversationLimit) }
    }

    // 网络代理。key 与 `NetworkProxy.Keys` 共用：取数在后台直接读 UserDefaults，改完下一次请求即生效。
    var proxyMode: ProxyMode { didSet { defaults.set(proxyMode.rawValue, forKey: NetworkProxy.Keys.mode) } }
    var proxyType: ProxyType { didSet { defaults.set(proxyType.rawValue, forKey: NetworkProxy.Keys.type) } }
    var proxyHost: String { didSet { defaults.set(proxyHost, forKey: NetworkProxy.Keys.host) } }
    /// 0 表示未填写。
    var proxyPort: Int { didSet { defaults.set(proxyPort, forKey: NetworkProxy.Keys.port) } }
    /// 同时写旧版 Bool，回退到旧版本时「单独配置」仍保留；直连在旧版按沿用全局处理。
    var claudeProxyMode: ClaudeProxyMode {
        didSet {
            defaults.set(claudeProxyMode.rawValue, forKey: NetworkProxy.Keys.claudeMode)
            defaults.set(claudeProxyMode == .dedicated, forKey: NetworkProxy.Keys.useDedicatedClaudeProxy)
        }
    }
    var claudeProxyType: ProxyType {
        didSet { defaults.set(claudeProxyType.rawValue, forKey: NetworkProxy.Keys.claudeType) }
    }
    var claudeProxyHost: String {
        didSet { defaults.set(claudeProxyHost, forKey: NetworkProxy.Keys.claudeHost) }
    }
    var claudeProxyPort: Int {
        didSet { defaults.set(claudeProxyPort, forKey: NetworkProxy.Keys.claudePort) }
    }

    var proxyResolution: ProxyResolution {
        guard proxyMode == .manual else { return .system }
        return NetworkProxy.manualResolution(type: proxyType, host: proxyHost, port: proxyPort)
    }

    var claudeProxyResolution: ProxyResolution {
        switch claudeProxyMode {
        case .global:
            return NetworkProxy.claudeUsingGlobal(proxyResolution)
        case .dedicated:
            return NetworkProxy.manualResolution(type: claudeProxyType, host: claudeProxyHost, port: claudeProxyPort)
        case .direct:
            return .direct
        }
    }

    // 通用
    var appLanguage: AppLanguage { didSet { defaults.set(appLanguage.rawValue, forKey: Keys.appLanguage) } }
    var launchAtLogin: Bool { didSet { defaults.set(launchAtLogin, forKey: Keys.launchAtLogin) } }

    /// 截图隐私模式：全局隐藏账号、项目及对话身份；保留真实用量统计。
    var privacyMode: Bool { didSet { defaults.set(privacyMode, forKey: Keys.privacyMode) } }

    /// Popover 账号副标题是否显示邮箱；隐私模式开启时始终不显示。
    var popoverShowsEmail: Bool { didSet { defaults.set(popoverShowsEmail, forKey: Keys.popoverShowsEmail) } }

    // 系统授权状态不持久化；此版本号仅用于丢弃设置变化前开始的额度请求。
    private(set) var quotaAlertRuntimeVersion: UInt64 = 0
    var quotaAlertsEnabled: Bool {
        didSet { saveQuotaAlertPreference(quotaAlertsEnabled, key: "quotaAlertsEnabled") }
    }
    var quotaAlertThresholdPercent: Int {
        didSet { saveQuotaAlertPreference(quotaAlertThresholdPercent, key: "quotaAlertThresholdPercent") }
    }
    var quotaAlertFiveHourEnabled: Bool {
        didSet { saveQuotaAlertPreference(quotaAlertFiveHourEnabled, key: "quotaAlertFiveHourEnabled") }
    }
    var quotaAlertWeeklyEnabled: Bool {
        didSet { saveQuotaAlertPreference(quotaAlertWeeklyEnabled, key: "quotaAlertWeeklyEnabled") }
    }
    var quotaAlertBillingCycleEnabled: Bool {
        didSet { saveQuotaAlertPreference(quotaAlertBillingCycleEnabled, key: "quotaAlertBillingCycleEnabled") }
    }
    var quotaAlertSoundEnabled: Bool {
        didSet { saveQuotaAlertPreference(quotaAlertSoundEnabled, key: "quotaAlertSoundEnabled") }
    }
    var quotaAlertStoreInitialized: Bool {
        get { defaults.bool(forKey: "ccbar.settings.quotaAlertStoreInitialized.v1") }
        set { defaults.set(newValue, forKey: "ccbar.settings.quotaAlertStoreInitialized.v1") }
    }

    var quotaAlertPreferences: QuotaAlertPreferences {
        QuotaAlertPreferences(
            enabled: quotaAlertsEnabled,
            threshold: QuotaAlertPreferences.validThreshold(quotaAlertThresholdPercent),
            fiveHour: quotaAlertFiveHourEnabled, weekly: quotaAlertWeeklyEnabled,
            billingCycle: quotaAlertBillingCycleEnabled, sound: quotaAlertSoundEnabled
        )
    }

    private func saveQuotaAlertPreference(_ value: Any, key: String) {
        defaults.set(value, forKey: "ccbar.settings.\(key)")
        quotaAlertRuntimeVersion &+= 1
    }

    /// Sparkle 管理检查偏好；旧版开关只作为首次迁移的兜底，保留用户关闭的选择。
    var autoCheckForUpdates: Bool {
        defaults.object(forKey: "SUEnableAutomaticChecks") as? Bool
            ?? defaults.object(forKey: Keys.autoCheckForUpdates) as? Bool
            ?? true
    }

    /// 详细日志(默认关)。打开后 `AppLog` 的 debug 级别才落盘,排查完建议关掉。
    /// 与 `privacyMode` 无关——那是界面打码,日志脱敏始终无条件生效。
    var verboseLogging: Bool {
        didSet {
            defaults.set(verboseLogging, forKey: Keys.verboseLogging)
            AppLog.shared.setVerbose(verboseLogging)
        }
    }

    /// 是否已经向用户解释过"接下来会出现 Keychain 授权弹窗"
    var didShowKeychainPrompt: Bool {
        didSet { defaults.set(didShowKeychainPrompt, forKey: Keys.didShowKeychainPrompt) }
    }

    /// 是否已经完成首次启动引导
    var didCompleteOnboarding: Bool {
        didSet { defaults.set(didCompleteOnboarding, forKey: Keys.didCompleteOnboarding) }
    }

    /// 本次启动前从未保存过 Provider 显示设置（新安装）。只在内存里判断，不持久化；
    /// 用于首次启动按凭据检测结果收敛默认开关，已装机用户不受影响。
    let isFreshInstall: Bool

    private init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        isFreshInstall = defaults.data(forKey: Keys.providerDisplaySettings) == nil
            && defaults.object(forKey: Keys.showCodex) == nil
        providerDisplaySettings = Self.loadProviderDisplaySettings(defaults: defaults)
        serviceOrder = Self.loadServiceOrder(defaults: defaults)
        usageServiceVisibility = Self.loadUsageServiceVisibility(defaults: defaults)
        // 菜单栏
        let mbWindowRaw = defaults.string(forKey: Keys.menuBarWindow) ?? MenuBarWindowChoice.primary.rawValue
        if mbWindowRaw == "fiveHour" {
            menuBarWindow = .primary
            defaults.set(MenuBarWindowChoice.primary.rawValue, forKey: Keys.menuBarWindow)
        } else {
            menuBarWindow = MenuBarWindowChoice(rawValue: mbWindowRaw) ?? .primary
        }
        // 全局纯本地模式
        localOnlyMode = defaults.object(forKey: Keys.localOnlyMode) as? Bool ?? false
        // 悬浮窗
        floatingEnabled = defaults.object(forKey: Keys.floatingEnabled) as? Bool ?? false
        // 刷新
        let qiRaw = defaults.string(forKey: Keys.quotaInterval) ?? QuotaIntervalChoice.m2.rawValue
        quotaInterval = QuotaIntervalChoice(rawValue: qiRaw) ?? .m2
        let uiRaw = defaults.string(forKey: Keys.usageInterval) ?? UsageIntervalChoice.m5.rawValue
        usageInterval = UsageIntervalChoice(rawValue: uiRaw) ?? .m5
        let rtdRaw = defaults.string(forKey: Keys.resetTimeDisplay) ?? ResetTimeDisplay.relative.rawValue
        resetTimeDisplay = ResetTimeDisplay(rawValue: rtdRaw) ?? .relative
        let srmRaw = defaults.string(forKey: Keys.statsRankMetric) ?? StatsRankMetric.tokens.rawValue
        statsRankMetric = StatsRankMetric(rawValue: srmRaw) ?? .tokens
        let tusRaw = defaults.string(forKey: Keys.tokenUnitStyle) ?? TokenUnitStyle.automatic.rawValue
        tokenUnitStyle = TokenUnitStyle(rawValue: tusRaw) ?? .automatic
        cycleIncludesOtherAgents = defaults.object(forKey: Keys.cycleIncludesOtherAgents) as? Bool ?? false
        cycleIncludesOtherAgentsForAntigravity = defaults.object(forKey: Keys.cycleIncludesOtherAgentsForAntigravity) as? Bool ?? false
        piEstimatedOutputSpeed = defaults.object(forKey: Keys.piEstimatedOutputSpeed) as? Bool ?? false
        showServiceStatus = defaults.object(forKey: Keys.showServiceStatus) as? Bool ?? true
        showRecentConversations = defaults.object(forKey: Keys.showRecentConversations) as? Bool ?? true
        let storedRecentLimit = defaults.object(forKey: Keys.recentConversationLimit) as? Int ?? 5
        recentConversationLimit = min(
            max(storedRecentLimit, Self.recentConversationLimitRange.lowerBound),
            Self.recentConversationLimitRange.upperBound
        )
        proxyMode = defaults.string(forKey: NetworkProxy.Keys.mode).flatMap(ProxyMode.init(rawValue:)) ?? .system
        proxyType = defaults.string(forKey: NetworkProxy.Keys.type).flatMap(ProxyType.init(rawValue:)) ?? .http
        proxyHost = defaults.string(forKey: NetworkProxy.Keys.host) ?? ""
        proxyPort = defaults.integer(forKey: NetworkProxy.Keys.port)
        claudeProxyMode = NetworkProxy.claudeMode(defaults: defaults)
        claudeProxyType = defaults.string(forKey: NetworkProxy.Keys.claudeType).flatMap(ProxyType.init(rawValue:)) ?? .http
        claudeProxyHost = defaults.string(forKey: NetworkProxy.Keys.claudeHost) ?? ""
        claudeProxyPort = defaults.integer(forKey: NetworkProxy.Keys.claudePort)
        // 通用：launchAtLogin 以系统当前注册状态为准
        let langRaw = defaults.string(forKey: Keys.appLanguage) ?? AppLanguage.system.rawValue
        appLanguage = AppLanguage(rawValue: langRaw) ?? .system
        launchAtLogin = Self.isLaunchAtLoginOn(SMAppService.mainApp.status)
        privacyMode = defaults.object(forKey: Keys.privacyMode) as? Bool ?? false
        popoverShowsEmail = defaults.object(forKey: Keys.popoverShowsEmail) as? Bool ?? true
        quotaAlertsEnabled = defaults.object(forKey: "ccbar.settings.quotaAlertsEnabled") as? Bool
            ?? defaults.object(forKey: "ccbar.settings.codexQuotaAlertsEnabled") as? Bool ?? false
        quotaAlertThresholdPercent = QuotaAlertPreferences.validThreshold(
            defaults.object(forKey: "ccbar.settings.quotaAlertThresholdPercent") as? Int ?? 20
        )
        let alertFiveHour = defaults.object(forKey: "ccbar.settings.quotaAlertFiveHourEnabled") as? Bool ?? true
        let alertWeekly = defaults.object(forKey: "ccbar.settings.quotaAlertWeeklyEnabled") as? Bool ?? true
        let alertBillingCycle = defaults.object(forKey: "ccbar.settings.quotaAlertBillingCycleEnabled") as? Bool ?? true
        quotaAlertFiveHourEnabled = alertFiveHour || (!alertWeekly && !alertBillingCycle)
        quotaAlertWeeklyEnabled = alertWeekly
        quotaAlertBillingCycleEnabled = alertBillingCycle
        quotaAlertSoundEnabled = defaults.object(forKey: "ccbar.settings.quotaAlertSoundEnabled") as? Bool ?? false
        verboseLogging = defaults.object(forKey: Keys.verboseLogging) as? Bool ?? false
        didShowKeychainPrompt = defaults.object(forKey: Keys.didShowKeychainPrompt) as? Bool ?? false
        didCompleteOnboarding = defaults.object(forKey: Keys.didCompleteOnboarding) as? Bool ?? false
        let ccpRaw = defaults.string(forKey: Keys.commandCodeCredentialPreference) ?? CommandCodeCredentialPreference.automatic.rawValue
        commandCodeCredentialPreference = CommandCodeCredentialPreference(rawValue: ccpRaw) ?? .automatic
        let ogpRaw = defaults.string(forKey: Keys.opencodeGoCredentialPreference) ?? OpenCodeGoCredentialPreference.automatic.rawValue
        opencodeGoCredentialPreference = OpenCodeGoCredentialPreference(rawValue: ogpRaw) ?? .automatic
        let mqmRaw = defaults.string(forKey: Keys.manualQuotaInputMode) ?? ManualQuotaInputMode.remaining.rawValue
        manualQuotaInputMode = ManualQuotaInputMode(rawValue: mqmRaw) ?? .remaining
        Self.reconcileServiceSwitches(
            providers: &providerDisplaySettings,
            usage: &usageServiceVisibility,
            floatingEnabled: floatingEnabled,
            defaults: defaults
        )
        saveProviderDisplaySettings()
        saveServiceOrder()
        saveUsageServiceVisibility()
    }

    /// 默认顺序：额度服务与 `QuotaProviderDescriptor.allProviders` 一致，再接只有用量的服务。
    static var defaultServiceOrder: [ServiceOrderItem] {
        QuotaProviderDescriptor.allProviders.map { .quota($0.app) }
            + ServiceOrderItem.usageOnlyApps.map { .usage($0) }
    }

    /// 补齐后的全部服务顺序；设置页服务列表按这里排。
    var orderedServices: [ServiceOrderItem] {
        Self.normalizedServiceOrder(serviceOrder)
    }

    /// 按 `serviceOrder` 返回额度 Provider 描述符；未知 / 缺失项按默认序补齐。
    var orderedProviders: [QuotaProviderDescriptor] {
        let byApp = Dictionary(uniqueKeysWithValues: QuotaProviderDescriptor.allProviders.map { ($0.app, $0) })
        return orderedServices.compactMap { item in
            if case .quota(let app) = item { return byApp[app] }
            return nil
        }
    }

    var orderedMenuBarProviders: [QuotaProviderDescriptor] {
        orderedProviders.filter(\.supportsMenuBar)
    }

    var orderedPopoverProviders: [QuotaProviderDescriptor] {
        orderedProviders.filter(\.supportsPopover)
    }

    var orderedFloatingProviders: [QuotaProviderDescriptor] {
        orderedProviders.filter(\.supportsFloatingHUD)
    }

    /// 按给定顺序重排；忽略非法值，缺省服务追加到末尾。
    func reorderServices(_ ordered: [ServiceOrderItem]) {
        let next = Self.normalizedServiceOrder(ordered)
        guard next != serviceOrder else { return }
        serviceOrder = next
    }

    /// 将 `source` 挪到 `target` 之前。
    func moveService(_ source: ServiceOrderItem, before target: ServiceOrderItem) {
        moveService(source, target: target, after: false)
    }

    /// 将 `source` 挪到 `target` 之后。
    func moveService(_ source: ServiceOrderItem, after target: ServiceOrderItem) {
        moveService(source, target: target, after: true)
    }

    private func moveService(_ source: ServiceOrderItem, target: ServiceOrderItem, after: Bool) {
        var order = orderedServices
        guard let from = order.firstIndex(of: source),
              let to = order.firstIndex(of: target),
              from != to else { return }
        order.remove(at: from)
        let targetIndex = order.firstIndex(of: target) ?? min(to, order.count)
        let insertAt = min(targetIndex + (after ? 1 : 0), order.count)
        order.insert(source, at: insertAt)
        reorderServices(order)
    }

    static func normalizedServiceOrder(_ preferred: [ServiceOrderItem]) -> [ServiceOrderItem] {
        let defaults = defaultServiceOrder
        var seen = Set<ServiceOrderItem>()
        var result: [ServiceOrderItem] = []
        for item in preferred where defaults.contains(item) && !seen.contains(item) {
            result.append(item)
            seen.insert(item)
        }
        for item in defaults where !seen.contains(item) {
            result.append(item)
        }
        return result
    }

    private static func loadServiceOrder(defaults: UserDefaults) -> [ServiceOrderItem] {
        if let raw = defaults.array(forKey: Keys.serviceOrder) as? [String] {
            return normalizedServiceOrder(raw.compactMap(ServiceOrderItem.init(rawValue:)))
        }
        return defaultServiceOrder
    }

    private func saveServiceOrder() {
        defaults.set(serviceOrder.map(\.rawValue), forKey: Keys.serviceOrder)
    }

    func isProviderEnabled(_ app: QuotaApp) -> Bool {
        providerDisplaySettings[app, default: .defaults(for: app)].enabled
    }

    /// 引导页和首次启动收敛默认值用的「整体开 / 关一个服务」。打开时顺带打开「统计页」展示位，
    /// 与改版前一个开关同时开启额度和用量的行为一致；关闭只关总开关，保留统计页偏好，
    /// 用户之后在设置页打开总开关即可恢复。
    func setServiceEnabled(_ enabled: Bool, for app: QuotaApp) {
        setProviderEnabled(enabled, for: app)
        if enabled, let usageApp = app.usageApp {
            setUsageShownInStats(true, for: usageApp)
        }
    }

    /// 服务开关与展示位的启动整理。设置页每个服务一个总开关（额度服务存 `enabled`，
    /// 只有用量的服务存 `usageServiceVisibility`），额度服务的用量是展示位里的「统计页」，受总开关约束。
    ///
    /// - 统计页偏好缺记录时默认开（Cursor 默认关）；它受总开关约束，不会把已关闭的服务重新打开。
    /// - 更早的版本额度开关和统计开关可分开设置，后来合并成一个开关并在每次启动按「任一项开着就算开启」对齐；
    ///   从那一版升级的第一次启动（`Keys.serviceSwitchesSplit` 未置位）再对齐一次，保证总开关和统计页与原来一致。
    /// - 同一次升级新增了「额度页」展示位（默认开，且计入 `isQuotaActive`）。升级前把菜单栏、弹出面板、
    ///   悬浮窗都关掉的服务处于「暂停在线额度」状态，这里把它的额度页也关掉，避免升级后额度刷新被悄悄恢复。
    /// - 开发期间曾短暂把额度和用量做成两个开关（未发布）。那时只开用量、关掉额度的服务，
    ///   在 `Keys.serviceSwitchesUnified` 未置位时改为总开关开、额度展示位全关，保持只统计用量。
    private static func reconcileServiceSwitches(
        providers: inout [QuotaApp: ProviderDisplaySettings],
        usage: inout [UsageApp: Bool],
        floatingEnabled: Bool,
        defaults: UserDefaults
    ) {
        let alreadySplit = defaults.bool(forKey: Keys.serviceSwitchesSplit)
        let alreadyUnified = defaults.bool(forKey: Keys.serviceSwitchesUnified)
        for app in QuotaApp.allCases {
            var settings = providers[app, default: .defaults(for: app)]
            if !alreadySplit, !settings.menuBar, !settings.popover, !(floatingEnabled && settings.floatingHUD) {
                settings.quotaPage = false
            }
            if let usageApp = app.usageApp {
                if let visible = usage[usageApp] {
                    if !alreadySplit {
                        let merged = settings.enabled || visible
                        settings.enabled = merged
                        usage[usageApp] = merged
                    } else if !alreadyUnified, visible, !settings.enabled {
                        settings.enabled = true
                        settings.menuBar = false
                        settings.popover = false
                        settings.floatingHUD = false
                        settings.quotaPage = false
                    }
                } else {
                    usage[usageApp] = usageApp != .cursor
                }
            }
            providers[app] = settings
        }
        defaults.set(true, forKey: Keys.serviceSwitchesSplit)
        defaults.set(true, forKey: Keys.serviceSwitchesUnified)
    }

    func setProviderEnabled(_ enabled: Bool, for app: QuotaApp) {
        var settings = providerDisplaySettings[app, default: .defaults(for: app)]
        settings.enabled = enabled
        providerDisplaySettings[app] = settings
    }

    func isProviderShownInMenuBar(_ app: QuotaApp) -> Bool {
        providerDisplaySettings[app, default: .defaults(for: app)].menuBar
    }

    func setProviderShownInMenuBar(_ shown: Bool, for app: QuotaApp) {
        var settings = providerDisplaySettings[app, default: .defaults(for: app)]
        settings.menuBar = shown
        providerDisplaySettings[app] = settings
    }

    func isProviderShownInPopover(_ app: QuotaApp) -> Bool {
        providerDisplaySettings[app, default: .defaults(for: app)].popover
    }

    func setProviderShownInPopover(_ shown: Bool, for app: QuotaApp) {
        var settings = providerDisplaySettings[app, default: .defaults(for: app)]
        settings.popover = shown
        providerDisplaySettings[app] = settings
    }

    func isProviderShownInFloatingHUD(_ app: QuotaApp) -> Bool {
        providerDisplaySettings[app, default: .defaults(for: app)].floatingHUD
    }

    func setProviderShownInFloatingHUD(_ shown: Bool, for app: QuotaApp) {
        var settings = providerDisplaySettings[app, default: .defaults(for: app)]
        settings.floatingHUD = shown
        providerDisplaySettings[app] = settings
    }

    func isProviderShownInQuotaPage(_ app: QuotaApp) -> Bool {
        providerDisplaySettings[app, default: .defaults(for: app)].quotaPage
    }

    func setProviderShownInQuotaPage(_ shown: Bool, for app: QuotaApp) {
        var settings = providerDisplaySettings[app, default: .defaults(for: app)]
        settings.quotaPage = shown
        providerDisplaySettings[app] = settings
    }

    /// 该服务自己的低额度提醒开关；最终是否提醒还要看全局开关和 `isQuotaActive`。
    func isQuotaAlertEnabled(for app: QuotaApp) -> Bool {
        providerDisplaySettings[app, default: .defaults(for: app)].alerts
    }

    func setQuotaAlertEnabled(_ enabled: Bool, for app: QuotaApp) {
        var settings = providerDisplaySettings[app, default: .defaults(for: app)]
        settings.alerts = enabled
        providerDisplaySettings[app] = settings
    }

    /// 该额度服务是否支持「纯本地用量扫描」模式（有本机对话日志）。
    func supportsLocalOnlyMode(_ app: QuotaApp) -> Bool {
        Self.supportsLocalOnlyMode(app)
    }

    private static func supportsLocalOnlyMode(_ app: QuotaApp) -> Bool {
        guard let usageApp = app.usageApp else { return false }
        return UsageApp.localApps.contains(usageApp)
    }

    /// 单服务「纯本地」偏好原值。
    func isProviderLocalOnly(_ app: QuotaApp) -> Bool {
        guard supportsLocalOnlyMode(app) else { return false }
        return providerDisplaySettings[app, default: .defaults(for: app)].localOnly
    }

    func setProviderLocalOnly(_ localOnly: Bool, for app: QuotaApp) {
        guard supportsLocalOnlyMode(app) else { return }
        var settings = providerDisplaySettings[app, default: .defaults(for: app)]
        settings.localOnly = localOnly
        providerDisplaySettings[app] = settings
    }

    /// 该服务当前是否因纯本地模式而停用在线请求（受全局闸门或单服务开关任一触发）。
    /// 全局模式下，不支持本地扫描的服务也会返回 true，界面应把它呈现为“需要联网已暂停”。
    func isEffectiveLocalOnly(for app: QuotaApp) -> Bool {
        localOnlyMode || isProviderLocalOnly(app)
    }

    /// 主窗口额度页是否展示该服务：总开关开着、服务提供额度周期、额度页展示位开着。
    /// 纯本地模式不查询在线额度，但「额度页」开关照常生效，页面内展示手动填入的数据。
    func effectiveQuotaPageVisibility(for app: QuotaApp) -> Bool {
        isProviderEnabled(app) && QuotaProviderDescriptor.supportsQuotaPage(app) && isProviderShownInQuotaPage(app)
    }

    /// 菜单栏 / 弹出面板 / 悬浮窗：纯本地模式下不展示手动额度，仅由「额度页」承载手动数据。
    func effectiveMenuBarVisibility(for app: QuotaApp) -> Bool {
        isProviderEnabled(app) && !isEffectiveLocalOnly(for: app) && isProviderShownInMenuBar(app)
    }

    func effectivePopoverVisibility(for app: QuotaApp) -> Bool {
        isProviderEnabled(app) && !isEffectiveLocalOnly(for: app) && isProviderShownInPopover(app)
    }

    func effectiveFloatingVisibility(for app: QuotaApp) -> Bool {
        isProviderEnabled(app) && !isEffectiveLocalOnly(for: app) && isProviderShownInFloatingHUD(app)
    }

    /// 桌面悬浮窗当前是否有可展示的在线 Agent。
    var hasVisibleFloatingProvider: Bool {
        orderedFloatingProviders.contains { effectiveFloatingVisibility(for: $0.app) }
    }

    /// 桌面悬浮窗是否应实际显示：总开关开着，且不是因纯本地模式而没有可展示的在线 Agent。
    /// 非纯本地状态下全部取消悬浮窗勾选时仍保留原来的「未启用任何 Agent」空态。
    var shouldShowFloatingHUD: Bool {
        guard floatingEnabled else { return false }
        if hasVisibleFloatingProvider { return true }
        return !QuotaApp.allCases.contains { isEffectiveLocalOnly(for: $0) }
    }

    /// 只要菜单栏、弹出面板、已开启的桌面悬浮窗或主窗口额度页中至少有一个展示该 Agent，且未开启纯本地模式，
    /// 在线额度即处于活跃状态；否则停止凭据读取、后台额度刷新与低额度提醒，仅保留本地用量统计与历史记录。
    func isQuotaActive(for app: QuotaApp) -> Bool {
        Self.isQuotaActive(
            providerDisplaySettings[app, default: .defaults(for: app)],
            app: app,
            floatingEnabled: floatingEnabled,
            localOnlyMode: localOnlyMode
        )
    }

    private static func isQuotaActive(
        _ display: ProviderDisplaySettings,
        app: QuotaApp,
        floatingEnabled: Bool,
        localOnlyMode: Bool
    ) -> Bool {
        guard !localOnlyMode, display.enabled else { return false }
        if supportsLocalOnlyMode(app), display.localOnly { return false }
        return display.menuBar || display.popover || (floatingEnabled && display.floatingHUD)
            || (QuotaProviderDescriptor.supportsQuotaPage(app) && display.quotaPage)
    }

    private static func loadProviderDisplaySettings(
        defaults: UserDefaults
    ) -> [QuotaApp: ProviderDisplaySettings] {
        if let data = defaults.data(forKey: Keys.providerDisplaySettings),
           let stored = try? JSONDecoder().decode([String: ProviderDisplaySettings].self, from: data)
        {
            var result: [QuotaApp: ProviderDisplaySettings] = [:]
            for (raw, settings) in stored {
                if let app = QuotaApp(rawValue: raw) {
                    result[app] = settings
                }
            }
            for app in QuotaApp.allCases where result[app] == nil {
                result[app] = .defaults(for: app)
            }
            return result
        }

        // 第一次升级到统一结构时读取旧 key。
        return [
            .codex: ProviderDisplaySettings(
                enabled: defaults.object(forKey: Keys.showCodex) as? Bool ?? true,
                menuBar: defaults.object(forKey: Keys.menuBarShowCodex) as? Bool ?? true,
                floatingHUD: defaults.object(forKey: Keys.floatingShowCodex) as? Bool ?? true
            ),
            .claude: ProviderDisplaySettings(
                enabled: defaults.object(forKey: Keys.showClaude) as? Bool ?? true,
                menuBar: defaults.object(forKey: Keys.menuBarShowClaude) as? Bool ?? true,
                floatingHUD: defaults.object(forKey: Keys.floatingShowClaude) as? Bool ?? true
            ),
            .cursor: .defaults(for: .cursor),
        ]
    }

    private func saveProviderDisplaySettings() {
        let stored = Dictionary(uniqueKeysWithValues: providerDisplaySettings.map {
            ($0.key.rawValue, $0.value)
        })
        if let data = try? JSONEncoder().encode(stored) {
            defaults.set(data, forKey: Keys.providerDisplaySettings)
        }
    }

    // MARK: - Usage service visibility (Stats by-service)

    /// 「统计页」展示位的偏好原值（只有用量的服务就是它的总开关）。设置页按钮读它。
    func isUsageShownInStats(_ app: UsageApp) -> Bool {
        usageServiceVisibility[app, default: app == .cursor ? false : true]
    }

    func setUsageShownInStats(_ shown: Bool, for app: UsageApp) {
        usageServiceVisibility[app] = shown
    }

    /// 该服务的用量是否采集并计入统计页(全站过滤:KPI / Token 拆分 / 按服务 / 按模型 / 每日用量 / 对话页)、
    /// 弹出面板费用和额度用满预估：「统计页」展示位开着，且有额度服务的还要总开关开着。
    /// 只由用户偏好决定，不叠加运行时账号状态，保证卸载 / 退出 Cursor 后偏好不被静默改写。
    func isUsageServiceVisible(_ app: UsageApp) -> Bool {
        if localOnlyMode && !UsageApp.localApps.contains(app) { return false }
        guard isUsageShownInStats(app) else { return false }
        guard let quotaApp = QuotaApp.allCases.first(where: { $0.usageApp == app }) else { return true }
        return isProviderEnabled(quotaApp)
    }

    var enabledLocalUsageApps: Set<UsageApp> {
        Set(UsageApp.localApps.filter { isUsageServiceVisible($0) })
    }

    /// 额度页和 Popover 对其他 Agent 的订阅用量使用同一份来源清单。
    var enabledCodexSubscriptionSources: Set<UsageApp> {
        guard cycleIncludesOtherAgents else { return [] }
        return CycleUsageAggregator.otherAgentSourceApps.intersection(enabledLocalUsageApps)
    }

    var enabledAntigravitySubscriptionSources: Set<UsageApp> {
        guard cycleIncludesOtherAgentsForAntigravity else { return [] }
        return CycleUsageAggregator.otherAgentSourceApps.intersection(enabledLocalUsageApps)
    }

    var enabledCycleSubscriptionSourcesByApp: [UsageApp: Set<UsageApp>] {
        [
            .codex: enabledCodexSubscriptionSources,
            .antigravity: enabledAntigravitySubscriptionSources
        ]
    }

    /// 统计页实际采用的可见性：在用户偏好之上叠加运行时账号可用性。
    /// Cursor 没有本地日志，账号消失后远端缓存不会再更新，继续展示只会留下一条空服务行；
    /// 但偏好本身保留，用户重新登录 Cursor 后自动恢复，不需要再去设置页打开一次。
    func isUsageServiceEffectivelyVisible(_ app: UsageApp) -> Bool {
        guard isUsageServiceVisible(app) else { return false }
        return app == .cursor ? cursorAccountDetected : true
    }

    /// 按全部服务的顺序返回可见统计服务；没有用量的额度服务（Command Code）跳过。
    /// Cursor 默认关闭；用户在设置页开启 Cursor 后，才会读取其远端用量缓存并进入统计页。
    var visibleUsageApps: [UsageApp] {
        orderedServices.compactMap(\.usageApp).filter { isUsageServiceEffectivelyVisible($0) }
    }

    private static func loadUsageServiceVisibility(
        defaults: UserDefaults
    ) -> [UsageApp: Bool] {
        var result: [UsageApp: Bool] = [:]
        if let data = defaults.data(forKey: Keys.usageServiceVisibility),
           let stored = try? JSONDecoder().decode([String: Bool].self, from: data)
        {
            for (raw, visible) in stored {
                if let app = UsageApp(rawValue: raw) {
                    result[app] = visible
                }
            }
        }
        // 有额度服务的用量不在这里补默认值，由 `reconcileServiceSwitches` 补齐。
        let quotaBacked = Set(QuotaApp.allCases.compactMap(\.usageApp))
        for app in UsageApp.allCases where result[app] == nil && !quotaBacked.contains(app) {
            result[app] = true
        }
        return result
    }

    private func saveUsageServiceVisibility() {
        let stored = Dictionary(uniqueKeysWithValues: usageServiceVisibility.map {
            ($0.key.rawValue, $0.value)
        })
        if let data = try? JSONEncoder().encode(stored) {
            defaults.set(data, forKey: Keys.usageServiceVisibility)
        }
    }

    /// 把 `appLanguage` 解析为最终渲染语言。`.system` 看系统首选语言是否以 `zh` 开头。
    /// 不用 `Locale.current`:它返回的是 App 当前生效的本地化语言,工程未添加中文资源时会回退到开发语言 `en`,
    /// 导致即便系统设为中文也判定为英文。`Locale.preferredLanguages.first` 反映用户在系统设置中排首位的语言,
    /// 与 App 本地化无关,例如 `zh-Hans-CN` / `zh-Hant-TW`,前缀判断对简繁均成立。
    var resolvedLanguage: ResolvedLanguage {
        switch appLanguage {
        case .system:
            let code = Locale.preferredLanguages.first ?? "en"
            return code.hasPrefix("zh") ? .zh : .en
        case .zh: return .zh
        case .en: return .en
        }
    }

    /// Token 大数是否用 万 / 亿；否则用 k / M / B。
    var usesChineseTokenUnits: Bool {
        switch tokenUnitStyle {
        case .automatic: return resolvedLanguage == .zh
        case .chinese: return true
        case .western: return false
        }
    }

    // MARK: - Floating panel frame

    /// 悬浮窗 frame，nil 表示尚未拖动过；启动时由 controller 还原
    var floatingPanelFrame: CGRect? {
        get {
            guard
                let x = defaults.object(forKey: Keys.floatingFrameX) as? Double,
                let y = defaults.object(forKey: Keys.floatingFrameY) as? Double,
                let w = defaults.object(forKey: Keys.floatingFrameW) as? Double,
                let h = defaults.object(forKey: Keys.floatingFrameH) as? Double,
                w > 0, h > 0
            else { return nil }
            return CGRect(x: x, y: y, width: w, height: h)
        }
        set {
            if let r = newValue {
                defaults.set(Double(r.origin.x), forKey: Keys.floatingFrameX)
                defaults.set(Double(r.origin.y), forKey: Keys.floatingFrameY)
                defaults.set(Double(r.size.width), forKey: Keys.floatingFrameW)
                defaults.set(Double(r.size.height), forKey: Keys.floatingFrameH)
            } else {
                defaults.removeObject(forKey: Keys.floatingFrameX)
                defaults.removeObject(forKey: Keys.floatingFrameY)
                defaults.removeObject(forKey: Keys.floatingFrameW)
                defaults.removeObject(forKey: Keys.floatingFrameH)
            }
        }
    }

    // MARK: - Launch at login

    /// 当前系统记录的注册状态
    var launchAtLoginRegistered: Bool {
        Self.isLaunchAtLoginOn(SMAppService.mainApp.status)
    }

    /// 切换开机自启；失败时抛出原始错误
    func setLaunchAtLogin(_ enabled: Bool) throws {
        if enabled == launchAtLoginRegistered {
            launchAtLogin = enabled
            return
        }

        if enabled {
            try SMAppService.mainApp.register()
        } else {
            try SMAppService.mainApp.unregister()
        }
        syncLaunchAtLoginStatus()
    }

    /// 重新读取系统注册状态，避免 UserDefaults 与系统 Login Item 状态错位。
    func syncLaunchAtLoginStatus() {
        launchAtLogin = launchAtLoginRegistered
    }

    var launchAtLoginRequiresApproval: Bool {
        SMAppService.mainApp.status == .requiresApproval
    }

    private static func isLaunchAtLoginOn(_ status: SMAppService.Status) -> Bool {
        switch status {
        case .enabled, .requiresApproval:
            return true
        case .notRegistered, .notFound:
            return false
        @unknown default:
            return false
        }
    }

    private enum Keys {
        static let providerDisplaySettings = "ccbar.settings.providerDisplaySettings.v1"
        static let serviceOrder = "ccbar.settings.serviceOrder.v1"
        static let usageServiceVisibility = "ccbar.settings.usageServiceVisibility.v1"
        static let serviceSwitchesSplit = "ccbar.settings.serviceSwitchesSplit.v1"
        static let serviceSwitchesUnified = "ccbar.settings.serviceSwitchesUnified.v1"
        // 旧 key 仅用于首次迁移，后续不再写入。
        static let showCodex = "ccbar.settings.showCodex"
        static let showClaude = "ccbar.settings.showClaude"
        static let menuBarShowCodex = "ccbar.settings.menuBarShowCodex"
        static let menuBarShowClaude = "ccbar.settings.menuBarShowClaude"
        static let menuBarWindow = "ccbar.settings.menuBarWindow"
        static let localOnlyMode = "ccbar.settings.localOnlyMode"
        static let floatingEnabled = "ccbar.settings.floatingEnabled"
        static let floatingShowCodex = "ccbar.settings.floatingShowCodex"
        static let floatingShowClaude = "ccbar.settings.floatingShowClaude"
        static let quotaInterval = "ccbar.settings.quotaInterval"
        static let usageInterval = "ccbar.settings.usageInterval"
        static let resetTimeDisplay = "ccbar.settings.resetTimeDisplay"
        static let statsRankMetric = "ccbar.settings.statsRankMetric"
        static let tokenUnitStyle = "ccbar.settings.tokenUnitStyle"
        static let cycleIncludesOtherAgents = "ccbar.settings.cycleIncludesOtherAgents"
        static let cycleIncludesOtherAgentsForAntigravity = "ccbar.settings.cycleIncludesOtherAgentsForAntigravity"
        static let piEstimatedOutputSpeed = "ccbar.settings.piEstimatedOutputSpeed"
        static let showServiceStatus = "ccbar.settings.showServiceStatus"
        static let showRecentConversations = "ccbar.settings.showRecentConversations"
        static let recentConversationLimit = "ccbar.settings.recentConversationLimit"
        static let launchAtLogin = "ccbar.settings.launchAtLogin"
        static let appLanguage = "ccbar.settings.appLanguage"
        static let privacyMode = "ccbar.settings.privacyMode"
        static let popoverShowsEmail = "ccbar.settings.popoverShowsEmail"
        static let autoCheckForUpdates = "ccbar.settings.autoCheckForUpdates"
        /// 与 `AppLog` 共用同一个 key:门面在 init 时直接读 UserDefaults,不能等 SettingsStore 建好。
        static let verboseLogging = AppLog.verboseLoggingDefaultsKey
        static let didShowKeychainPrompt = "ccbar.settings.didShowKeychainPrompt"
        static let didCompleteOnboarding = "ccbar.settings.didCompleteOnboarding"
        static let floatingFrameX = "ccbar.settings.floatingFrame.x"
        static let floatingFrameY = "ccbar.settings.floatingFrame.y"
        static let floatingFrameW = "ccbar.settings.floatingFrame.w"
        static let floatingFrameH = "ccbar.settings.floatingFrame.h"
        static let commandCodeCredentialPreference = "ccbar.settings.commandCodeCredentialPreference"
        static let opencodeGoCredentialPreference = "ccbar.settings.opencodeGoCredentialPreference"
        static let manualQuotaInputMode = "ccbar.settings.manualQuotaInputMode"
    }
}
