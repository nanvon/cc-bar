import AppKit
import Foundation
import Observation

nonisolated struct AppTerminationError: Error, LocalizedError {
    private let message: String
    var errorDescription: String? { message }

    @MainActor static var busy: Self {
        Self(message: tr("Data is still being saved. Try quitting again shortly.", "数据仍在保存，请稍后重新退出。"))
    }

    @MainActor static var timedOut: Self {
        Self(message: tr("Saving took too long. CCBar will keep running; try quitting again shortly.", "等待保存超时。CCBar 将继续运行，请稍后重新退出。"))
    }

    @MainActor static func saveFailed(_ detail: String) -> Self {
        Self(message: tr("Your data could not be saved. CCBar will keep running. \(detail)", "数据保存失败，CCBar 将继续运行。\(detail)"))
    }
}

/// 主窗口的浏览选择只在本次运行期间保留；切页和关闭窗口不清空，退出后不写盘。
@Observable
@MainActor
final class MainWindowSessionState {
    var range: StatsRange = .today
    var serviceFilter: StatsServiceFilter = .all
    var viewMode: StatsViewMode = .overview
    var customFrom: Date = Calendar.current.startOfDay(for: Date().addingTimeInterval(-7 * 86400))
    var customTo: Date = Calendar.current.startOfDay(for: Date())
    var granularity: StatsGranularity = .day
    var timelineWindow: QuotaLimitKind = .fiveHour
    var historyWindow: QuotaLimitKind = .fiveHour
    var compositionDimension: CompositionDimension = .provider
    var conversationSort: ConversationQuerySort = .recent
    var conversationProjectKey: String?
    var projectSort: ProjectListSort
    var settingsCategory: SettingsCategory = .services
    private var projectRankMetric: StatsRankMetric

    init() {
        let metric = SettingsStore.shared.statsRankMetric
        projectSort = ProjectListSort(metric)
        projectRankMetric = metric
    }

    /// 项目页未挂载时也可能修改排行设置，重新进入时同样需要同步默认排序。
    func reconcileProjectSort() {
        let metric = SettingsStore.shared.statsRankMetric
        guard metric != projectRankMetric else { return }
        projectRankMetric = metric
        projectSort = ProjectListSort(metric)
    }
}

@Observable
@MainActor
final class AppState {
    let mainWindowSession = MainWindowSessionState()
    var codexAccount: CodexAccount? {
        didSet {
            // 正常 token 续期 / 身份回填不失效；切号、退出登录及已知 user 变化则失效。
            let samePAT = oldValue?.isPersonalAccessToken == true && codexAccount?.isPersonalAccessToken == true
                && oldValue?.accessToken == codexAccount?.accessToken
            let enriched = oldValue != nil && codexAccount != nil
                && (oldValue?.accountId == nil || oldValue?.accountId == codexAccount?.accountId)
                && (oldValue?.chatgptUserId == nil || oldValue?.chatgptUserId == codexAccount?.chatgptUserId)
            let usesPAT = oldValue?.isPersonalAccessToken == true || codexAccount?.isPersonalAccessToken == true
            if (usesPAT && !samePAT) || (!usesPAT && !enriched) {
                codexAlertEntryVersion &+= 1
            }
        }
    }
    var claudeAccount: ClaudeAccount? {
        didSet {
            if oldValue?.accountUuid != claudeAccount?.accountUuid || oldValue?.organizationUuid != claudeAccount?.organizationUuid
                || oldValue?.email != claudeAccount?.email || oldValue?.accessToken != claudeAccount?.accessToken {
                primaryAlertEntryVersions[.claude, default: 0] &+= 1
            }
        }
    }
    /// `/api/oauth/profile` 的结果，按账号 + 组织挂钩；换号或换组织后不再采用。
    private var claudeProfile: (accountKey: String, profile: ClaudeQuotaClient.Profile)?
    /// 上次查 profile 用的 token 与时间。token 变化时立即重查；同一 token 成功后隔
    /// `claudeProfileRefreshInterval` 重查（Desktop token 有效期以月计，不设期限会一直
    /// 停在旧套餐），失败或认不出套餐时隔 `claudeProfileRetryInterval` 再试。仅内存，不打印。
    @ObservationIgnored private var claudeProfileAttempt: (token: String, at: Date, succeeded: Bool)?
    private let claudeProfileRefreshInterval: TimeInterval = 6 * 60 * 60
    private let claudeProfileRetryInterval: TimeInterval = 60 * 60
    /// 界面展示用的 Claude 套餐名：优先服务端 profile，失败时退回本地凭据记录。
    var claudePlanName: String? {
        guard let account = claudeAccount else { return nil }
        return currentClaudeProfile(for: account)?.planName ?? account.localPlanName
    }
    /// 界面展示用的 Codex 套餐名：优先 `wham/usage` 每次刷新返回的 `plan_type`；
    /// auth.json 里 JWT 的 `chatgpt_plan_type` 只在 token 续期时更新，仅作兜底。
    var codexPlanName: String? {
        guard let account = codexAccount else { return nil }
        return CodexAccount.planName(codexQuota?.planType ?? account.planType)
    }
    /// 界面展示用的 Claude 邮箱：本地凭据有就用本地，只用 Desktop 时退回 profile 返回的邮箱。
    /// 只用于显示——`claudeAccount.email` 不回填，否则历史账号键会从 uuid 派生改为
    /// 邮箱派生，纯 Desktop 用户的额度历史会分到新键下。
    var claudeDisplayEmail: String? {
        guard let account = claudeAccount else { return nil }
        if let email = account.email, !email.isEmpty { return email }
        return currentClaudeProfile(for: account)?.email
    }

    private func currentClaudeProfile(for account: ClaudeAccount) -> ClaudeQuotaClient.Profile? {
        guard let cached = claudeProfile, cached.accountKey == claudeProfileAccountKey(account) else { return nil }
        return cached.profile
    }
    /// 当前登录的 Antigravity 凭据（只读，不向 Google 发起 OAuth 续期）。
    var antigravityAccount: AntigravityAccount? {
        didSet {
            if oldValue?.email != antigravityAccount?.email || oldValue?.accessToken != antigravityAccount?.accessToken
                || oldValue?.refreshToken != antigravityAccount?.refreshToken {
                primaryAlertEntryVersions[.antigravity, default: 0] &+= 1
            }
        }
    }
    // 账号态同步给设置层：Cursor 未安装 / 未登录时统计页不再渲染空的 Cursor 服务行，
    // 用户的统计开关偏好本身保留，重新登录后自动恢复（见 SettingsStore.cursorAccountDetected）。
    var cursorAccount: CursorAuthSession? {
        didSet {
            SettingsStore.shared.cursorAccountDetected = cursorAccount != nil
            if oldValue?.userID != cursorAccount?.userID || oldValue?.accessToken != cursorAccount?.accessToken {
                primaryAlertEntryVersions[.cursor, default: 0] &+= 1
            }
        }
    }
    var commandCodeAccount: CommandCodeAuthSession? {
        didSet {
            SettingsStore.shared.commandCodeAccountDetected = commandCodeAccount != nil
            if oldValue?.accountKey != commandCodeAccount?.accountKey || oldValue?.userID != commandCodeAccount?.userID
                || oldValue?.accessToken != commandCodeAccount?.accessToken {
                primaryAlertEntryVersions[.commandCode, default: 0] &+= 1
            }
        }
    }
    var opencodeGoAccount: OpenCodeGoAuthSession? {
        didSet {
            if oldValue?.apiKey != opencodeGoAccount?.apiKey {
                primaryAlertEntryVersions[.opencodeGo, default: 0] &+= 1
            }
        }
    }
    var codexError: String?
    var claudeError: String?
    /// 用户拒绝过读取 Claude Desktop 登录所需的钥匙串授权，且本机有 Desktop 登录数据。
    /// 设置页据此显示「未授权」和「授权…」入口。
    var claudeDesktopAccessDenied = false
    private var isPresentingClaudeDesktopAccessAlert = false
    var antigravityError: String?
    var cursorError: String?
    /// Cursor 登录态已加密，但还没拿到读取 `Cursor Safe Storage` 的钥匙串授权（未看过说明、
    /// 拒绝过，或 Cursor 未开启时不主动读取）。设置页据此显示「未授权」和「授权…」入口。
    var cursorKeychainAccessRequired = false
    private var isPresentingCursorAccessAlert = false
    var commandCodeError: String?
    var opencodeGoError: String?

    // MARK: 导入的 Codex 副账号
    //
    // 用户手动粘贴 auth.json 添加的"其他账号"。与默认账号(`~/.codex/auth.json`)解耦,
    // 允许重复出现,token 走 Keychain (见 ImportedCodexStore)。
    // - `importedCodexAccounts` 元数据列表,保持添加顺序。
    // - `importedCodexQuotas / Sources / Errors / RefreshStates` 按 account.id 索引,
    //   只在该账号 `visibleInPopover` 为 true 时才刷新与展示。
    var importedCodexAccounts: [ImportedCodexAccount] = []
    var importedCodexQuotas: [String: QuotaSnapshot] = [:]
    var importedCodexSources: [String: QuotaSnapshotSource] = [:]
    var importedCodexErrors: [String: String] = [:]
    var importedCodexRefreshStates: [String: QuotaRefreshState] = [:]
    var importedCodexResetCredits: [String: ResetCreditsSnapshot] = [:]
    @ObservationIgnored private var codexResetCreditsAttempt: ResetCreditsRefreshPolicy.Attempt?
    @ObservationIgnored private var importedCodexResetCreditsAttempts: [String: ResetCreditsRefreshPolicy.Attempt] = [:]

    /// 主窗口当前 tab,允许 ⌘1 / ⌘, 等命令从外部驱动切换
    var mainTab: MainTab = .stats

    /// Popover「最近对话」点击后要在统计页对话视图里选中的对话；StatsView 消费后清空。
    var pendingStatsConversation: PendingStatsConversation?

    /// Popover 点击手动额度「更新」后请求主窗口额度页打开对应录入弹窗；StatsView 消费后清空。
    var pendingManualQuotaApp: QuotaApp?

    /// 首次启动时由 bootstrap 设为 true,触发 Onboarding 窗口
    var shouldShowOnboarding: Bool = false

    var primaryQuotaStates: [QuotaApp: PrimaryQuotaState] = [:]

    /// 纯本地模式下用户手动填入的额度（独立持久化在 manual-quota.json，不写入官方缓存 / 历史 / 提醒）。
    var manualQuotas: [QuotaApp: ManualQuotaProviderEntry] = [:]

    var codexQuota: QuotaSnapshot? {
        get { quotaSnapshot(for: .codex) }
        set { updatePrimaryState(.codex) { $0.snapshot = newValue } }
    }
    var claudeQuota: QuotaSnapshot? {
        get { quotaSnapshot(for: .claude) }
        set { updatePrimaryState(.claude) { $0.snapshot = newValue } }
    }
    var codexQuotaError: String? {
        get { quotaError(for: .codex) }
        set { updatePrimaryState(.codex) { $0.error = newValue } }
    }
    var claudeQuotaError: String? {
        get { quotaError(for: .claude) }
        set { updatePrimaryState(.claude) { $0.error = newValue } }
    }
    var codexQuotaSource: QuotaSnapshotSource? {
        get { quotaSource(for: .codex) }
        set { updatePrimaryState(.codex) { $0.source = newValue } }
    }
    var claudeQuotaSource: QuotaSnapshotSource? {
        get { quotaSource(for: .claude) }
        set { updatePrimaryState(.claude) { $0.source = newValue } }
    }
    var codexRefreshState: QuotaRefreshState {
        get { refreshState(for: .codex) }
        set { updatePrimaryState(.codex) { $0.refresh = newValue } }
    }
    var claudeRefreshState: QuotaRefreshState {
        get { refreshState(for: .claude) }
        set { updatePrimaryState(.claude) { $0.refresh = newValue } }
    }
    var cursorQuota: QuotaSnapshot? {
        get { quotaSnapshot(for: .cursor) }
        set { updatePrimaryState(.cursor) { $0.snapshot = newValue } }
    }
    var cursorQuotaError: String? {
        get { quotaError(for: .cursor) }
        set { updatePrimaryState(.cursor) { $0.error = newValue } }
    }
    var cursorQuotaSource: QuotaSnapshotSource? {
        get { quotaSource(for: .cursor) }
        set { updatePrimaryState(.cursor) { $0.source = newValue } }
    }
    var cursorRefreshState: QuotaRefreshState {
        get { refreshState(for: .cursor) }
        set { updatePrimaryState(.cursor) { $0.refresh = newValue } }
    }
    var antigravityQuota: QuotaSnapshot? {
        get { quotaSnapshot(for: .antigravity) }
        set { updatePrimaryState(.antigravity) { $0.snapshot = newValue } }
    }
    var antigravityQuotaError: String? {
        get { quotaError(for: .antigravity) }
        set { updatePrimaryState(.antigravity) { $0.error = newValue } }
    }
    var antigravityQuotaSource: QuotaSnapshotSource? {
        get { quotaSource(for: .antigravity) }
        set { updatePrimaryState(.antigravity) { $0.source = newValue } }
    }
    var antigravityRefreshState: QuotaRefreshState {
        get { refreshState(for: .antigravity) }
        set { updatePrimaryState(.antigravity) { $0.refresh = newValue } }
    }
    var commandCodeQuota: QuotaSnapshot? {
        get { quotaSnapshot(for: .commandCode) }
        set { updatePrimaryState(.commandCode) { $0.snapshot = newValue } }
    }
    var commandCodeQuotaError: String? {
        get { quotaError(for: .commandCode) }
        set { updatePrimaryState(.commandCode) { $0.error = newValue } }
    }
    var commandCodeQuotaSource: QuotaSnapshotSource? {
        get { quotaSource(for: .commandCode) }
        set { updatePrimaryState(.commandCode) { $0.source = newValue } }
    }
    var commandCodeRefreshState: QuotaRefreshState {
        get { refreshState(for: .commandCode) }
        set { updatePrimaryState(.commandCode) { $0.refresh = newValue } }
    }
    var opencodeGoQuota: QuotaSnapshot? {
        get { quotaSnapshot(for: .opencodeGo) }
        set { updatePrimaryState(.opencodeGo) { $0.snapshot = newValue } }
    }
    var opencodeGoQuotaError: String? {
        get { quotaError(for: .opencodeGo) }
        set { updatePrimaryState(.opencodeGo) { $0.error = newValue } }
    }
    var opencodeGoQuotaSource: QuotaSnapshotSource? {
        get { quotaSource(for: .opencodeGo) }
        set { updatePrimaryState(.opencodeGo) { $0.source = newValue } }
    }
    var opencodeGoRefreshState: QuotaRefreshState {
        get { refreshState(for: .opencodeGo) }
        set { updatePrimaryState(.opencodeGo) { $0.refresh = newValue } }
    }
    var quotaHistory = QuotaHistoryPayload()
    var quotaCycles = QuotaCyclePayload()

    var codexTodayCost: Decimal?
    var claudeTodayCost: Decimal?
    var antigravityTodayCost: Decimal?

    /// 每家独立记录官方状态。失败时降级为未知，保留上次成功时间。
    private(set) var serviceStatuses: [QuotaApp: ServiceStatus] = [:]
    private var serviceStatusRefreshGeneration = 0

    let usageService = UsageService(localUsageApps: { SettingsStore.shared.enabledLocalUsageApps })
    private let scheduler = Scheduler()
    private var codexAlertEntryVersion: UInt64 = 0
    private var primaryAlertEntryVersions: [QuotaApp: UInt64] = [:]
    private var importedAlertEntryVersions: [String: UInt64] = [:]
    private var importedAlertIdentities: [String: QuotaAlertIdentity] = [:]
    @ObservationIgnored lazy var quotaNotifications = QuotaNotificationService(
        client: SystemNotificationClient(), store: QuotaAlertStore(),
        preferences: { SettingsStore.shared.quotaAlertPreferences },
        context: { [weak self] in self?.quotaAlertContext($0) },
        activeIdentities: { [weak self] in self?.quotaAlertIdentities ?? [] },
        initialized: { SettingsStore.shared.quotaAlertStoreInitialized },
        markInitialized: { SettingsStore.shared.quotaAlertStoreInitialized = true }
    )

    var quotaAlertEntries: [String] {
        QuotaApp.allCases.map { "primary:\($0.rawValue)" } + importedCodexAccounts.map(\.id)
    }

    private func primaryQuotaAlertIdentity(for app: QuotaApp) -> QuotaAlertIdentity? {
        // 仅使用可识别的账号资料；不以凭据或 token 片段构造持久化身份。
        switch app {
        case .codex:
            return QuotaAlertIdentity(accountID: codexAccount?.accountId, userID: codexAccount?.chatgptUserId)
        case .claude:
            let account = claudeAccount
            let id = nonEmpty(account?.accountUuid).map { "uuid:" + $0.lowercased() }
            return QuotaAlertIdentity(app: app, accountID: id, userID: nonEmpty(account?.organizationUuid)?.lowercased())
        case .antigravity:
            return QuotaAlertIdentity(app: app, accountID: nonEmpty(antigravityAccount?.email)?.lowercased(), userID: nil)
        case .cursor:
            return QuotaAlertIdentity(app: app, accountID: nonEmpty(cursorAccount?.userID)?.lowercased(), userID: nil)
        case .commandCode:
            let account = commandCodeAccount
            // user.id 是稳定身份；login / name / email 的变化不重置提醒机会。
            return QuotaAlertIdentity(app: app, accountID: nonEmpty(account?.userID), userID: nonEmpty(account?.orgID))
        case .opencodeGo:
            // Go 没有账号资料，只能用 key 的完整 SHA-256 摘要区分账号；摘要不可逆，不含 key 片段。
            return QuotaAlertIdentity(app: app, accountID: opencodeGoAccount?.accountKey, userID: nil)
        }
    }

    private func primaryQuotaAlertName(for app: QuotaApp) -> String {
        let name: String?
        switch app {
        case .codex: name = codexAccount?.email
        case .claude: name = claudeAccount?.email
        case .antigravity: name = antigravityAccount?.email
        case .cursor: name = cursorAccount?.email
        case .commandCode: name = commandCodeAccount?.login ?? commandCodeAccount?.email
        case .opencodeGo: name = nil
        }
        return nonEmpty(name) ?? QuotaProviderDescriptor.descriptor(for: app)?.title ?? app.rawValue
    }

    private func primaryQuotaAlertVersion(for app: QuotaApp) -> UInt64 {
        app == .codex ? codexAlertEntryVersion : primaryAlertEntryVersions[app, default: 0]
    }

    private var quotaAlertIdentities: [QuotaAlertIdentity] {
        var result = importedCodexAccounts.compactMap { account in
            importedAlertIdentities[account.id] ?? QuotaAlertIdentity(
                accountID: account.chatgptAccountId, userID: importedCodexUserId(from: account)
            )
        }
        result.append(contentsOf: QuotaApp.allCases.compactMap { primaryQuotaAlertIdentity(for: $0) })
        return result
    }

    private func quotaAlertContext(_ observation: QuotaAlertObservation) -> QuotaAlertDisplayContext? {
        let settings = SettingsStore.shared
        guard !isPreparingForTermination, settings.quotaAlertRuntimeVersion == observation.settingsVersion else { return nil }
        let app = observation.raw.app
        // 设置页按服务关闭的提醒；导入的 Codex 账号跟随 Codex 的开关。
        guard settings.isQuotaAlertEnabled(for: app) else { return nil }
        if observation.entry == "primary:\(app.rawValue)" {
            guard settings.isQuotaActive(for: app), primaryQuotaAlertVersion(for: app) == observation.entryVersion,
                  primaryQuotaAlertIdentity(for: app) == observation.identity else { return nil }
            return QuotaAlertDisplayContext(name: primaryQuotaAlertName(for: app), privacyKey: observation.entry)
        }
        guard app == .codex else { return nil }
        guard let account = importedCodexAccounts.first(where: { $0.id == observation.entry }),
              account.visibleInPopover, importedAlertEntryVersions[account.id, default: 0] == observation.entryVersion,
              importedAlertIdentities[account.id] == observation.identity else { return nil }
        let alias = account.alias.trimmingCharacters(in: .whitespacesAndNewlines)
        return QuotaAlertDisplayContext(name: alias.isEmpty ? (account.email ?? "Codex") : alias, privacyKey: account.id)
    }

    private func observeQuota(
        raw: QuotaSnapshot, entry: String, identity: QuotaAlertIdentity?, entryVersion: UInt64, settingsVersion: UInt64
    ) {
        guard !AppRuntime.isRunningUnitTests, let identity else { return }
        if entry == "primary:\(raw.app.rawValue)", quotaSource(for: raw.app) == .manual { return }
        let display = entry == "primary:\(raw.app.rawValue)" ? quotaSnapshot(for: raw.app) : importedCodexQuotas[entry]
        quotaNotifications.enqueue(QuotaAlertObservation(
            id: UUID(), identity: identity, entry: entry, entryVersion: entryVersion,
            settingsVersion: settingsVersion, observedAt: raw.fetchedAt, raw: raw, display: display ?? raw
        ))
    }

    private func observePrimaryQuota(_ snapshot: QuotaSnapshot, settingsVersion: UInt64) {
        observeQuota(raw: snapshot, entry: "primary:\(snapshot.app.rawValue)",
                     identity: primaryQuotaAlertIdentity(for: snapshot.app),
                     entryVersion: primaryQuotaAlertVersion(for: snapshot.app), settingsVersion: settingsVersion)
    }

    private var didBootstrap = false

    /// Popover 窗口探针日志用：弹窗出现时 bootstrap 是否已经完成。
    var hasBootstrapped: Bool { didBootstrap }

    private var quotaCache = QuotaCachePayload()
    /// 批次 C：本轮标脏的额度持久化文件，刷新 / bootstrap / 设置操作末尾统一落盘。
    private var dirtyQuotaFiles: Set<QuotaFile> = []
    /// 已提交过的文件在正常退出时再确认一次，覆盖后台写入失败和晚到的旧提交。
    private var quotaFilesForTermination: Set<QuotaFile> = []
    /// load 时被超长自检修复的周期 ID；在启动扫描后触发受限重建。
    private var pendingCycleRepairs: Set<String> = []
    /// 进行中的额度刷新轮数。大于 0 时周期变化触发的重建请求先攒在
    /// `batchedCycleRebuildReasons`，整轮结束后一次提交，同时滚动的 Codex / Claude 只重建一次。
    private var quotaRefreshBatchDepth = 0
    /// 单服务进入纯本地后递增，让该服务切换前已开始的刷新在下一个异步边界停止继续发请求。
    private var quotaRefreshGenerationByApp: [QuotaApp: UInt64] = [:]
    private var batchedCycleRebuildReasons: [String] = []
    /// 批次 C：额度持久化 coordinator，编码与原子写移出 MainActor。
    private let quotaPersistenceCoordinator = QuotaPersistenceCoordinator()
    /// 批次 C：持久化提交的单调递增序列号。`Task.detached` 的执行顺序无语言保证，
    /// 序列号用于让 coordinator 丢弃乱序到达的过期快照，防止旧数据覆盖新数据。
    private var persistenceSequence: UInt64 = 0
    /// quota-history 的最短写盘间隔。每次采样 `sampledAt` 都会前进，快照必然不等，
    /// 因此它会跟着额度刷新频率被整份重写——本机实测 220KB，2 分钟一次就是每小时
    /// 6.6MB。它只承载历史曲线，当前额度由 quota-cache（数 KB）承载，
    /// 丢几个采样点对用户没有实质影响，所以单独限速。cache / cycles 体量小或本就不常变，
    /// 不受这里限制。
    private static let quotaHistoryWriteInterval: TimeInterval = 15 * 60
    private var lastQuotaHistoryWriteAt: Date?

    /// `refreshNow()` 的去重锁。同一时刻只允许一个真正在跑的整体刷新;
    /// 期间额外的 `refreshNow()` 调用立即返回(no-op),不再排队。
    /// UI 的"刷新按钮"依然每点必转图标,只是不会真的发起重复请求。
    private var refreshInFlight: Task<Void, Never>?

    /// 是否有一次由 `refreshNow()` 发起的整体刷新正在进行(用户点击 popover 刷新按钮或按 ⌘R)。
    /// popover 用它统一驱动刷新按钮的转圈动画,让两个入口的视觉反馈一致。
    /// 周期性后台刷新(Scheduler 的 quotaLoop/usageLoop)不走 `refreshNow()`,不会触发这个信号。
    var isRefreshing: Bool { refreshInFlight != nil }

    /// 是否有一次额度刷新批次正在进行。手动刷新和 Scheduler 定时刷新都会经过
    /// `refreshQuotas()`,批次在最后一个 Provider 的请求结束后退出。它不包含
    /// `refreshNow()` 之后的本地用量扫描和 statuspage 请求,Popover 副标题用它
    /// 判断"额度是否仍在刷新",避免把非额度请求的耗时也算进刷新中。
    var isRefreshingQuotas: Bool { quotaRefreshBatchDepth > 0 }

    private var terminationRequested = false
    private var activeStateOperations = 0
    private var terminationSaveTask: Task<Void, Never>?
    private var terminationSaveResult: Result<Void, Error>?

    /// 超时后已经开始的原子写入仍会完成，完成前继续阻止新的业务状态修改。
    var isPreparingForTermination: Bool { terminationRequested || terminationSaveTask != nil }

    private let rateLimitBackoff: TimeInterval = 10 * 60

    func bootstrap() async {
        guard beginStateOperation() else { return }
        defer { activeStateOperations -= 1 }
        guard !didBootstrap else { return }
        didBootstrap = true

        // 原子写中途被终止留下的 `*.sb-*` 临时文件，只删 24 小时以前的，不阻塞启动。
        Task.detached(priority: .utility) {
            let removed = AtomicWriteLeftoverCleaner.removeStaleLeftovers(
                in: AtomicWriteLeftoverCleaner.productionDirectories()
            )
            if !removed.isEmpty {
                AppLog.info(.persistence, "removed atomic-write leftovers count=\(removed.count)")
            }
        }

        loadQuotaCache()
        loadManualQuotas()
        loadQuotaHistory()
        loadQuotaCycles()
        reloadImportedCodexAccounts()
        let settings = SettingsStore.shared
        await usageService.bootstrap(appState: self)
        if !settings.isEffectiveLocalOnly(for: .codex) {
            await loadCodex()
        }
        if !settings.isEffectiveLocalOnly(for: .claude) {
            maybeShowKeychainPrompt()
            await loadClaude()
            handleClaudeDesktopAccessRequest()
        }
        if !settings.isEffectiveLocalOnly(for: .antigravity) {
            await loadAntigravity()
        }
        // 新安装时 Antigravity 只在检测到凭据时保持默认开启，未登录的机器不显示空卡片。
        if settings.isFreshInstall, antigravityAccount == nil {
            // 额度和用量一起关：只关额度时，下次启动的开关合并会按「任一项开着」把它重新打开。
            settings.setServiceEnabled(false, for: .antigravity)
        }
        // Cursor 只读本机 SQLite，用于账号页和 Onboarding 的登录态检测；
        // 全局纯本地模式下跳过所有登录态读取与授权弹窗。
        if !settings.localOnlyMode {
            await loadCursor()
            handleCursorAccessRequest()
            await loadCommandCode(allowDuringTermination: true)
            await loadOpenCodeGo(allowDuringTermination: true)
        }
        recordCachedQuotaCycleObservations()
        logCredentialSummary()

        if !settings.didCompleteOnboarding {
            shouldShowOnboarding = true
        }
        scheduler.start(
            appState: self,
            quotaInterval: settings.quotaInterval.seconds,
            usageInterval: settings.usageInterval.seconds
        )
        // 启动后台触发一次 JSONL 扫描，让今日 cost 立刻更新（不阻塞 bootstrap）
        Task {
            await usageService.scanNow()
            await usageService.rebuildCycleUsageIfNeeded()
            // load 时修复过超长周期记录：旧 rollup 桶按污染窗口切分过，必须重算。
            // 放在初始重建之后，避免与全量重建的桶清空互相干扰（两者都能自愈，
            // 前一置位后一幂等）。
            // 两种情况都只需要一次受限重建（最近 `rebuildWindowDays` 天）：
            // 超长周期被回写起点，或启动时丢弃过落在窗口内的孤儿周期桶。
            if !pendingCycleRepairs.isEmpty || usageService.hasPendingOrphanCycleRebuild {
                let reason = "startup repairedCycles=\(pendingCycleRepairs.count) "
                    + "orphanBuckets=\(usageService.hasPendingOrphanCycleRebuild)"
                pendingCycleRepairs = []
                AppLog.info(.usage, "cycle usage rebuild requested \(reason)")
                await usageService.rebuildCycleUsageForRecentChanges(reasons: [reason])
            }
            // 启动时若有手动额度，补算一次内存周期用量（不写入磁盘历史）。
            if !manualCycleRecords().isEmpty {
                await usageService.rebuildManualCycleUsage()
            }
        }
        // 启动后异步拉一次服务状态;后续由 Scheduler 5 分钟刷新一次
        Task { await refreshServiceStatus() }
        // 启动 7 秒后打一次官方额度请求,让 Popover 尽快有最新额度(不阻塞 bootstrap)。
        // 走 .periodic:与定时刷新同规则,60s 最小间隔与 429 退避照常生效,不绕过限流;
        // 延迟期内的手动刷新会先置 inFlight,本任务到点后自动跳过。
        Task {
            try? await Task.sleep(nanoseconds: 7_000_000_000)
            await refreshQuotas(reason: .periodic)
        }
        // 批次 C：bootstrap 期间标脏的额度文件统一落盘
        scheduleQuotaPersistenceFlush()
    }

    /// 设置变更后，把刷新间隔同步到 Scheduler
    func applySettingsChange() {
        let settings = SettingsStore.shared
        scheduler.setQuotaInterval(settings.quotaInterval.seconds)
        scheduler.setUsageInterval(settings.usageInterval.seconds)
    }

    static func snapshotQuotaActivity(settings: SettingsStore = .shared) -> [QuotaApp: Bool] {
        Dictionary(uniqueKeysWithValues: QuotaApp.allCases.map { ($0, settings.isQuotaActive(for: $0)) })
    }

    func handleQuotaActivityChanges(previousActive: [QuotaApp: Bool]) {
        let settings = SettingsStore.shared
        var needsRefresh = false
        for (app, wasActive) in previousActive {
            let isNowActive = settings.isQuotaActive(for: app)
            if !wasActive && isNowActive {
                needsRefresh = true
            } else if wasActive && !isNowActive {
                quotaNotifications.removeNotifications(
                    accountKey: QuotaAlertIdentity.digest(["primary:\(app.rawValue)"])
                )
            }
        }
        if needsRefresh {
            Task { await refreshQuotas(reason: .userInitiated) }
        }
    }

    func handleQuotaActivityChange(for app: QuotaApp, wasActive: Bool) {
        handleQuotaActivityChanges(previousActive: [app: wasActive])
    }

    /// 全局或单服务「纯本地模式」切换后同步调度、悬浮窗、提醒与服务状态。
    func handleLocalOnlyModeChange(previousActive: [QuotaApp: Bool]) {
        let settings = SettingsStore.shared
        if settings.localOnlyMode {
            serviceStatusRefreshGeneration &+= 1
        }
        for app in QuotaApp.allCases where settings.isEffectiveLocalOnly(for: app) {
            quotaRefreshGenerationByApp[app, default: 0] &+= 1
        }
        for app in [QuotaApp.codex, .claude, .cursor] where settings.isEffectiveLocalOnly(for: app) {
            serviceStatuses.removeValue(forKey: app)
        }
        if settings.isEffectiveLocalOnly(for: .codex) {
            for account in importedCodexAccounts {
                importedAlertEntryVersions[account.id, default: 0] &+= 1
                quotaNotifications.removeNotifications(
                    accountKey: QuotaAlertIdentity.digest([account.id])
                )
            }
        }
        FloatingPanelController.shared.sync()
        handleQuotaActivityChanges(previousActive: previousActive)
        let anyBecameActive = previousActive.contains { pair in
            !pair.value && settings.isQuotaActive(for: pair.key)
        }
        if anyBecameActive {
            Task { await refreshServiceStatus() }
        }
    }

    func refreshNow() async {
        guard beginStateOperation() else { return }
        defer { activeStateOperations -= 1 }
        // 去重:已有刷新在跑就直接返回,避免用户连点导致多份并发请求。
        // UI 端不依赖这里的 await 时长,按钮立刻就响应了。
        if refreshInFlight != nil { return }
        let task = Task<Void, Never> { [weak self] in
            guard let self else { return }
            await self.refreshQuotas(reason: .userInitiated)
            await self.usageService.scanNow()
            await self.refreshServiceStatus()
        }
        refreshInFlight = task
        await task.value
        refreshInFlight = nil
    }

    /// 每次刷新(手动 / Scheduler 定时)只重读已启用主 Provider 的本地凭据,
    /// 以便用户在外部(如 cc-switch)切换账号后 ccbar 能感知到。
    /// loadCodex / loadClaude 内部会比较 accountId / email,若身份变化则清掉
    /// 旧的额度缓存,避免出现"新账号 + 旧额度"的错配。
    func refreshQuotas(reason: QuotaRefreshReason = .periodic) async {
        guard beginStateOperation() else { return }
        defer { activeStateOperations -= 1 }
        quotaRefreshBatchDepth += 1
        defer { endQuotaRefreshBatch() }
        let settings = SettingsStore.shared
        let plan = QuotaRefreshPlan.make(
            showCodex: settings.isQuotaActive(for: .codex),
            showClaude: settings.isQuotaActive(for: .claude),
            showAntigravity: settings.isQuotaActive(for: .antigravity),
            showCursor: settings.isQuotaActive(for: .cursor),
            // Cursor 额度展示与远端统计可分别启用；统计开启时照常拉取远端用量，
            // 这里刻意读用户偏好而不是 isUsageServiceEffectivelyVisible：后者依赖账号检测结果，
            // 账号一旦丢失就会把刷新链路一起关掉，从而再也检测不回来。
            showCursorUsage: settings.isUsageServiceVisible(.cursor),
            showCommandCode: settings.isQuotaActive(for: .commandCode),
            showOpenCodeGo: settings.isQuotaActive(for: .opencodeGo),
            hasVisibleImported: !settings.isEffectiveLocalOnly(for: .codex)
                && importedCodexAccounts.contains(where: \.visibleInPopover)
        )
        let refreshGenerations = Dictionary(uniqueKeysWithValues: QuotaApp.allCases.map {
            ($0, quotaRefreshGenerationByApp[$0, default: 0])
        })
        AppLog.debug(.quota, """
            refresh plan reason=\(reason) codex=\(plan.refreshCodex) claude=\(plan.refreshClaude) \
            antigravity=\(plan.refreshAntigravity) cursor=\(plan.refreshCursor) \
            cursorUsage=\(plan.refreshCursorUsage) \
            commandCode=\(plan.refreshCommandCode) opencodeGo=\(plan.refreshOpenCodeGo) \
            imported=\(plan.refreshImported)
            """)
        // 第一步串行读本地凭据。读取可能弹出钥匙串授权框，串行时一次只出现一个。
        if plan.refreshCodex {
            guard isQuotaRefreshCurrent(for: .codex, generation: refreshGenerations[.codex, default: 0]) else { return }
            await loadCodex()
        }
        if plan.refreshClaude {
            guard isQuotaRefreshCurrent(for: .claude, generation: refreshGenerations[.claude, default: 0]) else { return }
            await loadClaude()
        }
        if plan.refreshAntigravity {
            guard isQuotaRefreshCurrent(for: .antigravity, generation: refreshGenerations[.antigravity, default: 0]) else { return }
            await loadAntigravity()
        }
        if plan.needsCursorAuth {
            guard isQuotaRefreshCurrent(for: .cursor, generation: refreshGenerations[.cursor, default: 0]) else { return }
            await loadCursor()
            handleCursorAccessRequest()
        }
        if plan.refreshCommandCode {
            guard isQuotaRefreshCurrent(for: .commandCode, generation: refreshGenerations[.commandCode, default: 0]) else { return }
            await loadCommandCode()
        }
        if plan.refreshOpenCodeGo {
            guard isQuotaRefreshCurrent(for: .opencodeGo, generation: refreshGenerations[.opencodeGo, default: 0]) else { return }
            await loadOpenCodeGo()
        }
        // 第二步各服务并发取数，一个服务超时不再推迟其他服务。子任务都回到 MainActor 执行，
        // 只在 await 处交错；各服务的 inFlight / 429 退避 / 最短间隔照常按服务独立判断。
        await withTaskGroup(of: Void.self) { group in
            if plan.refreshCodex || plan.refreshImported {
                group.addTask { [weak self] in
                    guard let self else { return }
                    guard await self.isQuotaRefreshCurrent(
                        for: .codex,
                        generation: refreshGenerations[.codex, default: 0]
                    ) else { return }
                    if plan.refreshCodex {
                        await self.loadCodexQuota(reason: reason)
                    }
                    // 导入账号与主账号同身份时镜像主账号本轮刚取到的快照，必须排在主 Codex 之后。
                    if plan.refreshImported {
                        guard await self.isQuotaRefreshCurrent(
                            for: .codex,
                            generation: refreshGenerations[.codex, default: 0]
                        ) else { return }
                        await self.loadAllImportedCodexQuotas(
                            reason: reason,
                            canMirrorPrimary: plan.canMirrorPrimary,
                            refreshGeneration: refreshGenerations[.codex, default: 0]
                        )
                    }
                }
            }
            if plan.refreshClaude {
                group.addTask { [weak self] in
                    guard let self else { return }
                    guard await self.isQuotaRefreshCurrent(
                        for: .claude,
                        generation: refreshGenerations[.claude, default: 0]
                    ) else { return }
                    await self.loadClaudeQuota(reason: reason)
                    await self.handleClaudeDesktopAccessRequest()
                }
            }
            if plan.refreshAntigravity {
                group.addTask { [weak self] in
                    guard let self else { return }
                    guard await self.isQuotaRefreshCurrent(
                        for: .antigravity,
                        generation: refreshGenerations[.antigravity, default: 0]
                    ) else { return }
                    await self.loadAntigravityQuota(reason: reason)
                }
            }
            if plan.needsCursorAuth {
                group.addTask { [weak self] in
                    guard let self else { return }
                    guard await self.isQuotaRefreshCurrent(
                        for: .cursor,
                        generation: refreshGenerations[.cursor, default: 0]
                    ) else { return }
                    if plan.refreshCursor {
                        await self.loadCursorQuota(reason: reason)
                    }
                    // 远端用量与额度是两个独立接口：usage-summary 失败、限流退避、停用额度或返回空额度时，
                    // get-filtered-usage-events 仍应照常拉取，否则统计页会永远停在"暂不可用"。
                    // 节流由 UsageService 自己的 inFlight / backoff 负责，不复用额度的刷新门禁。
                    if plan.refreshCursorUsage {
                        guard await self.isQuotaRefreshCurrent(
                            for: .cursor,
                            generation: refreshGenerations[.cursor, default: 0]
                        ) else { return }
                        let snapshot = await self.cursorQuota
                        await self.refreshCursorRemoteUsage(snapshot: snapshot)
                    }
                }
            }
            if plan.refreshCommandCode {
                group.addTask { [weak self] in
                    guard let self else { return }
                    guard await self.isQuotaRefreshCurrent(
                        for: .commandCode,
                        generation: refreshGenerations[.commandCode, default: 0]
                    ) else { return }
                    await self.loadCommandCodeQuota(reason: reason)
                }
            }
            if plan.refreshOpenCodeGo {
                group.addTask { [weak self] in
                    guard let self else { return }
                    guard await self.isQuotaRefreshCurrent(
                        for: .opencodeGo,
                        generation: refreshGenerations[.opencodeGo, default: 0]
                    ) else { return }
                    await self.loadOpenCodeGoQuota(reason: reason)
                }
            }
        }
        logQuotaSummary()
        // 批次 C：本轮标脏的额度文件统一落盘（每文件每轮最多写一次）
        scheduleQuotaPersistenceFlush()
    }

    private func isQuotaRefreshCurrent(for app: QuotaApp, generation: UInt64) -> Bool {
        !SettingsStore.shared.isEffectiveLocalOnly(for: app)
            && quotaRefreshGenerationByApp[app, default: 0] == generation
    }

    /// 并发拉取 OpenAI / Anthropic / Cursor 官方状态。
    func refreshServiceStatus() async {
        let settings = SettingsStore.shared
        guard !settings.localOnlyMode else { return }
        guard beginStateOperation() else { return }
        defer { activeStateOperations -= 1 }
        serviceStatusRefreshGeneration += 1
        let generation = serviceStatusRefreshGeneration
        let fetchCodex = !settings.isEffectiveLocalOnly(for: .codex)
        let fetchClaude = !settings.isEffectiveLocalOnly(for: .claude)
        let fetchCursor = !settings.isEffectiveLocalOnly(for: .cursor)
        guard fetchCodex || fetchClaude || fetchCursor else { return }
        async let codex: ServiceStatus? = fetchCodex ? Self.fetchServiceStatus(url: ServiceStatusClient.openAIStatusURL, tag: "openai") : nil
        async let claude: ServiceStatus? = fetchClaude ? Self.fetchServiceStatus(url: ServiceStatusClient.anthropicStatusURL, tag: "anthropic") : nil
        async let cursor: ServiceStatus? = fetchCursor ? Self.fetchServiceStatus(url: ServiceStatusClient.cursorStatusURL, tag: "cursor") : nil
        let results: [(QuotaApp, ServiceStatus?)] = await [(.codex, codex), (.claude, claude), (.cursor, cursor)]
        guard generation == serviceStatusRefreshGeneration else { return }
        for (app, result) in results {
            guard !settings.isEffectiveLocalOnly(for: app) else { continue }
            if let result {
                serviceStatuses[app] = result
            } else if var previous = serviceStatuses[app] {
                previous.indicator = .unknown
                previous.description = nil
                serviceStatuses[app] = previous
            }
        }
    }

    private static func fetchServiceStatus(url: URL, tag: String) async -> ServiceStatus? {
        do {
            return try await ServiceStatusClient.fetch(from: url)
        } catch {
            AppLog.warn(.app, "service status \(tag) fetch failed: \(Redact.error(error))")
            return nil
        }
    }

    // MARK: - 正常退出与更新重启

    private func beginStateOperation(allowDuringTermination: Bool = false) -> Bool {
        guard terminationSaveTask == nil else { return false }
        guard !terminationRequested || allowDuringTermination else { return false }
        activeStateOperations += 1
        return true
    }

    /// 只保存已读取的内存状态；不为退出发请求、扫描日志或重新计算历史。
    func prepareForTermination() async throws {
        guard !isPreparingForTermination else { throw AppTerminationError.busy }
        terminationRequested = true
        quotaNotifications.suspendForTermination()
        scheduler.suspendForTermination()
        UsageLogWatcher.shared.suspendForTermination()
        usageService.suspendForTermination()
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(30))
        do {
            while activeStateOperations > 0 || usageService.hasActiveOperationsForTermination {
                guard clock.now < deadline else { throw AppTerminationError.timedOut }
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            persistenceSequence &+= 1
            let files = dirtyQuotaFiles.union(quotaFilesForTermination)
            let snapshot = QuotaPersistenceCoordinator.Snapshot(
                sequence: persistenceSequence,
                cache: files.contains(.cache) ? quotaCache : nil,
                history: files.contains(.history) ? quotaHistory : nil,
                cycles: files.contains(.cycles) ? quotaCycles : nil
            )
            let coordinator = quotaPersistenceCoordinator
            terminationSaveResult = nil
            terminationSaveTask = Task {
                defer {
                    terminationSaveTask = nil
                    if !terminationRequested { resumeAfterCancelledTermination() }
                }
                do {
                    if didBootstrap {
                        try await coordinator.persistForTermination(snapshot)
                        dirtyQuotaFiles.removeAll()
                        quotaFilesForTermination.removeAll()
                        lastQuotaHistoryWriteAt = Date()
                    }
                    try await usageService.persistPendingForTermination()
                    terminationSaveResult = .success(())
                } catch {
                    terminationSaveResult = .failure(error)
                }
            }
            while terminationSaveResult == nil {
                guard clock.now < deadline else { throw AppTerminationError.timedOut }
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            if case .some(.failure(let error)) = terminationSaveResult {
                if let preparationError = error as? AppTerminationError { throw preparationError }
                throw AppTerminationError.saveFailed(Redact.error(error))
            }
        } catch {
            terminationRequested = false
            resumeAfterCancelledTermination()
            throw error
        }
    }

    private func resumeAfterCancelledTermination() {
        // 已经开始的同步原子写入不能强杀；完成前继续暂停业务，避免与旧快照竞争。
        guard terminationSaveTask == nil else { return }
        quotaNotifications.resumeAfterCancelledTermination()
        usageService.resumeAfterCancelledTermination()
        UsageLogWatcher.shared.resumeAfterCancelledTermination()
        scheduler.resumeAfterCancelledTermination()
    }

    func quotaStatusLine(for app: QuotaApp) -> String? {
        let snapshot = quotaSnapshot(for: app)
        let source = quotaSource(for: app)
        let error = quotaError(for: app)
        let state = refreshState(for: app)

        var parts: [String] = []
        if let snapshot, !format(snapshot).isEmpty {
            parts.append(format(snapshot))
        }
        if let source {
            parts.append(source.displayName)
        }
        if let lastSuccessAt = state.lastSuccessAt {
            parts.append("更新 \(relativeAge(from: lastSuccessAt))前")
        }
        if let backoffUntil = state.backoffUntil, backoffUntil > Date() {
            parts.append("限流退避 \(relativeAge(until: backoffUntil))")
        }
        if let error, !error.isEmpty {
            parts.append("错误: \(shortError(error))")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func loadQuotaCache() {
        quotaCache = QuotaCache.load()
        for (app, record) in quotaCache.providers {
            var state = primaryQuotaStates[app] ?? PrimaryQuotaState()
            state.snapshot = app == .antigravity
                ? AntigravityQuotaClient.reorderedGroupedSnapshot(record.snapshot)
                : record.snapshot
            state.source = .cache
            state.refresh.lastSuccessAt = record.updatedAt
            state.refresh.source = .cache
            state.resetCredits = record.resetCredits
            primaryQuotaStates[app] = state
            if app == .codex, let resetCredits = record.resetCredits {
                codexResetCreditsAttempt = ResetCreditsRefreshPolicy.Attempt(at: resetCredits.fetchedAt, succeeded: true)
            }
        }
        for (id, record) in quotaCache.importedCodex ?? [:] {
            importedCodexQuotas[id] = record.snapshot
            importedCodexSources[id] = .cache
            var state = QuotaRefreshState()
            state.lastSuccessAt = record.updatedAt
            state.source = .cache
            importedCodexRefreshStates[id] = state
            if let resetCredits = record.resetCredits {
                importedCodexResetCredits[id] = resetCredits
                importedCodexResetCreditsAttempts[id] = ResetCreditsRefreshPolicy.Attempt(at: resetCredits.fetchedAt, succeeded: true)
            }
        }
    }

    private func loadManualQuotas() {
        manualQuotas = ManualQuotaStorage.load().providers
    }

    private func persistManualQuotas() {
        let payload = ManualQuotaPayload(providers: manualQuotas)
        do {
            try ManualQuotaStorage.save(payload)
        } catch {
            AppLog.error(.persistence, "manual quota write failed: \(Redact.error(error))")
        }
    }

    func manualQuotaEntry(for app: QuotaApp) -> ManualQuotaProviderEntry? {
        guard let entry = manualQuotas[app], entry.fiveHour != nil || entry.weekly != nil else { return nil }
        return entry
    }

    /// 当前不展示在线官方快照（纯本地、额度已暂停或在线无快照）且支持手动额度的服务返回对应 QuotaApp。
    func activeManualCycleApp(for usageApp: UsageApp) -> QuotaApp? {
        guard let app = QuotaApp.allCases.first(where: { $0.usageApp == usageApp }),
              ManualQuotaSupport.supports(app)
        else { return nil }
        let hasOnlineSnapshot = !SettingsStore.shared.isEffectiveLocalOnly(for: app)
            && primaryQuotaStates[app]?.snapshot != nil
        return hasOnlineSnapshot ? nil : app
    }

    /// 当前处于手动模式且已录入窗口的周期记录，仅用于内存 `CycleUsageAggregator` 计算，不落盘。
    func manualCycleRecords() -> [QuotaCycleRecord] {
        ManualQuotaSupport.supportedApps.flatMap { app -> [QuotaCycleRecord] in
            guard let usageApp = app.usageApp,
                  activeManualCycleApp(for: usageApp) == app,
                  let entry = manualQuotaEntry(for: app)
            else { return [] }
            return ManualQuotaWindowKind.allCases.compactMap { entry.manualCycleRecord(for: app, kind: $0) }
        }
    }

    /// 保存单个服务的手动额度。严格隔离，不写入 quota-cache / 折线采样 / 历史周期 / 提醒。
    func saveManualQuota(
        for app: QuotaApp,
        fiveHour: (remainingPercent: Double, resetsAt: Date?)?,
        weekly: (remainingPercent: Double, resetsAt: Date?)?,
        now: Date = Date()
    ) {
        guard ManualQuotaSupport.supports(app) else { return }
        let previous = manualQuotas[app]
        let nextFiveHour = fiveHour.map {
            ManualQuotaWindowEntry.resolvedForSave(
                kind: .fiveHour,
                remainingPercent: $0.remainingPercent,
                resetsAt: $0.resetsAt,
                previous: previous?.fiveHour,
                now: now
            )
        }
        let nextWeekly = weekly.map {
            ManualQuotaWindowEntry.resolvedForSave(
                kind: .weekly,
                remainingPercent: $0.remainingPercent,
                resetsAt: $0.resetsAt,
                previous: previous?.weekly,
                now: now
            )
        }
        let entry = ManualQuotaProviderEntry(
            fiveHour: nextFiveHour,
            weekly: nextWeekly,
            updatedAt: now
        )
        if entry.hasAnyWindow {
            manualQuotas[app] = entry
        } else {
            manualQuotas.removeValue(forKey: app)
        }
        persistManualQuotas()
        FloatingPanelController.shared.sync()
        usageService.requestManualCycleRebuild()
    }

    /// 清除单个服务的手动额度；不影响纯本地开关与官方缓存。
    func clearManualQuota(for app: QuotaApp) {
        guard manualQuotas.removeValue(forKey: app) != nil else { return }
        persistManualQuotas()
        FloatingPanelController.shared.sync()
        usageService.requestManualCycleRebuild()
    }

    /// 优先规则：
    /// - 纯本地模式下：只返回手动额度快照（不透出旧的在线缓存）。
    /// - 联网模式下：在线官方快照优先，仅当有效在线快照不存在时回退手动快照。
    func quotaSnapshot(for app: QuotaApp) -> QuotaSnapshot? {
        if SettingsStore.shared.isEffectiveLocalOnly(for: app) {
            return manualQuotas[app]?.toQuotaSnapshot(for: app)
        }
        return primaryQuotaStates[app]?.snapshot ?? manualQuotas[app]?.toQuotaSnapshot(for: app)
    }

    func quotaError(for app: QuotaApp) -> String? {
        if SettingsStore.shared.isEffectiveLocalOnly(for: app) {
            return nil
        }
        return primaryQuotaStates[app]?.error
    }

    func quotaSource(for app: QuotaApp) -> QuotaSnapshotSource? {
        if SettingsStore.shared.isEffectiveLocalOnly(for: app) {
            return manualQuotas[app] != nil ? .manual : nil
        }
        if primaryQuotaStates[app]?.snapshot != nil {
            return primaryQuotaStates[app]?.source
        }
        return manualQuotas[app] != nil ? .manual : nil
    }

    func refreshState(for app: QuotaApp) -> QuotaRefreshState {
        primaryQuotaStates[app]?.refresh ?? QuotaRefreshState()
    }

    func resetCredits(for app: QuotaApp) -> ResetCreditsSnapshot? {
        primaryQuotaStates[app]?.resetCredits
    }

    private func updatePrimaryState(_ app: QuotaApp, _ update: (inout PrimaryQuotaState) -> Void) {
        var state = primaryQuotaStates[app] ?? PrimaryQuotaState()
        update(&state)
        primaryQuotaStates[app] = state
    }

    private func loadQuotaHistory() {
        quotaHistory = QuotaHistoryStore.load()
        saveQuotaHistory()
    }

    private func loadQuotaCycles() {
        let (payload, repairedCycleIDs) = QuotaCycleStore.load()
        quotaCycles = payload
        pendingCycleRepairs = repairedCycleIDs
        if !repairedCycleIDs.isEmpty {
            dirtyQuotaFiles.insert(.cycles)
        }
    }

    /// 启动时把缓存快照补记进周期。采样时刻取缓存自身的 `updatedAt`：用启动时刻会把
    /// `lastSampleAt` 推到现在，掩盖 App 未运行期间结束的周期应有的「不完整」标记。
    /// 缓存必须属于当前账号（`accountID` 为写入时的周期账号键）；App 未运行期间切换过账号，
    /// 或旧版缓存没有账号键时跳过，等首次实时刷新再记录，避免旧账号快照记到新账号名下。
    private func recordCachedQuotaCycleObservations() {
        if let record = quotaCache.codex, codexAccount != nil {
            let accountKey = QuotaHistoryAccountKey.codexPrimary(accountId: codexAccount?.accountId)
            if record.accountID == accountKey {
                recordQuotaCycles(
                    accountKey: accountKey,
                    app: .codex,
                    snapshot: record.snapshot,
                    source: .cache,
                    sampledAt: record.updatedAt
                )
            }
        }
        if let record = quotaCache.claude, claudeAccount != nil {
            let accountKey = QuotaHistoryAccountKey.claudePrimary(
                email: claudeAccount?.email,
                accountUuid: claudeAccount?.accountUuid
            )
            if record.accountID == accountKey {
                recordQuotaCycles(
                    accountKey: accountKey,
                    app: .claude,
                    snapshot: record.snapshot,
                    source: .cache,
                    sampledAt: record.updatedAt
                )
            }
        }
        // Antigravity 缓存账号绑定存的是邮箱，与当前账号邮箱一致才补记。
        if let record = quotaCache.providers[.antigravity], let account = antigravityAccount,
           record.accountID == account.email {
            recordQuotaCycles(
                accountKey: QuotaHistoryAccountKey.antigravityPrimary(email: account.email),
                app: .antigravity,
                snapshot: record.snapshot,
                source: .cache,
                sampledAt: record.updatedAt
            )
        }
    }

    // MARK: - Imported Codex accounts

    /// 从磁盘读取元数据列表,移除内存中已经不存在的账号的运行时状态。
    /// 设置页增删账号后由调用方触发。
    func reloadImportedCodexAccounts() {
        let previous = importedCodexAccounts
        importedCodexAccounts = ImportedCodexStore.loadAll()
        for old in previous {
            let current = importedCodexAccounts.first { $0.id == old.id }
            if current == nil || current?.visibleInPopover != old.visibleInPopover {
                importedAlertEntryVersions[old.id, default: 0] &+= 1
            }
            if current == nil {
                quotaNotifications.removeNotifications(accountKey: QuotaAlertIdentity.digest([old.id]))
                importedAlertIdentities.removeValue(forKey: old.id)
            }
        }
        let alive = Set(importedCodexAccounts.map(\.id))
        importedCodexQuotas = importedCodexQuotas.filter { alive.contains($0.key) }
        importedCodexSources = importedCodexSources.filter { alive.contains($0.key) }
        importedCodexErrors = importedCodexErrors.filter { alive.contains($0.key) }
        importedCodexRefreshStates = importedCodexRefreshStates.filter { alive.contains($0.key) }
        importedCodexResetCredits = importedCodexResetCredits.filter { alive.contains($0.key) }
        importedCodexResetCreditsAttempts = importedCodexResetCreditsAttempts.filter { alive.contains($0.key) }
        var importedCache = quotaCache.importedCodex ?? [:]
        importedCache = importedCache.filter { alive.contains($0.key) }
        quotaCache.importedCodex = importedCache.isEmpty ? nil : importedCache
        saveQuotaCache()
        // 批次 C：设置操作产生的标脏立即落盘
        scheduleQuotaPersistenceFlush()
    }

    /// 增 / 改:同 account_id 静默覆盖 token,元数据按入参更新;新增时落到列表末尾。
    func upsertImportedCodexAccount(
        from parsed: ImportedCodexPaste.Parsed,
        alias: String,
        visibleInPopover: Bool
    ) throws {
        guard !isPreparingForTermination else { throw AppTerminationError.busy }
        let tokens = ImportedCodexTokens(
            accessToken: parsed.accessToken,
            refreshToken: parsed.refreshToken,
            idToken: parsed.idToken
        )
        try ImportedCodexStore.saveTokens(tokens, accountId: parsed.id)

        var list = ImportedCodexStore.loadAll()
        if let idx = list.firstIndex(where: { $0.id == parsed.id }) {
            var existing = list[idx]
            existing.alias = alias
            existing.email = parsed.email ?? existing.email
            existing.planType = parsed.planType ?? existing.planType
            existing.visibleInPopover = visibleInPopover
            list[idx] = existing
        } else {
            list.append(ImportedCodexAccount(
                id: parsed.id,
                alias: alias,
                email: parsed.email,
                planType: parsed.planType,
                visibleInPopover: visibleInPopover,
                addedAt: Date()
            ))
        }
        try ImportedCodexStore.saveAll(list)
        importedAlertEntryVersions[parsed.id, default: 0] &+= 1
        importedAlertIdentities.removeValue(forKey: parsed.id)
        reloadImportedCodexAccounts()
    }

    /// 导入 personal access token 形态的副账号。
    /// PAT 不透明、本地拿不到 account_id，先联网发一次 usage 拿身份，再组复合 id 落库。
    /// 失败（令牌无效 / 无网络 / 缺 account_id）时抛错，由调用方展示。
    func importCodexPersonalAccessToken(token: String, visibleInPopover: Bool) async throws {
        guard beginStateOperation() else { throw AppTerminationError.busy }
        defer { activeStateOperations -= 1 }
        let alertSettingsVersion = SettingsStore.shared.quotaAlertRuntimeVersion
        let result = await CodexQuotaClient.fetch(accessToken: token, accountId: nil)
        let fetched: CodexQuotaClient.Fetched
        switch result {
        case .success(let f):
            fetched = f
        case .failure(let err):
            throw ImportedCodexPATError.validation(err.description)
        }
        guard let accountId = nonEmpty(fetched.accountId) else {
            throw ImportedCodexPATError.validation("usage 响应缺少 account_id")
        }
        let compositeId: String = {
            if let userId = nonEmpty(fetched.userId) { return "\(accountId):\(userId)" }
            return accountId
        }()

        try ImportedCodexStore.saveTokens(
            ImportedCodexTokens(accessToken: token, refreshToken: nil, idToken: nil),
            accountId: compositeId
        )

        var list = ImportedCodexStore.loadAll()
        if let idx = list.firstIndex(where: { $0.id == compositeId }) {
            var existing = list[idx]
            existing.email = fetched.email ?? existing.email
            existing.planType = fetched.snapshot.planType ?? existing.planType
            existing.visibleInPopover = visibleInPopover
            existing.isPersonalAccessToken = true
            list[idx] = existing
        } else {
            list.append(ImportedCodexAccount(
                id: compositeId,
                alias: "",
                email: fetched.email,
                planType: fetched.snapshot.planType,
                visibleInPopover: visibleInPopover,
                addedAt: Date(),
                isPersonalAccessToken: true
            ))
        }
        try ImportedCodexStore.saveAll(list)
        importedAlertEntryVersions[compositeId, default: 0] &+= 1
        reloadImportedCodexAccounts()
        // 顺手存上刚拿到的快照，导入后立即可见，省一次请求。
        if visibleInPopover {
            storeImportedCodex(id: compositeId, snapshot: fetched.snapshot, source: .api)
            let identity = QuotaAlertIdentity(accountID: fetched.accountId, userID: fetched.userId)
            importedAlertIdentities[compositeId] = identity
            observeQuota(raw: fetched.snapshot, entry: compositeId, identity: identity,
                              entryVersion: importedAlertEntryVersions[compositeId, default: 0], settingsVersion: alertSettingsVersion)
        }
    }

    enum ImportedCodexPATError: Error, LocalizedError {
        case validation(String)
        var errorDescription: String? {
            switch self {
            case .validation(let msg): return msg
            }
        }
    }

    /// 仅更新元数据(别名、颜色、显示开关),不动 token。
    func updateImportedCodexMetadata(id: String, mutate: (inout ImportedCodexAccount) -> Void) {
        guard !isPreparingForTermination else { return }
        var list = ImportedCodexStore.loadAll()
        guard let idx = list.firstIndex(where: { $0.id == id }) else { return }
        mutate(&list[idx])
        do { try ImportedCodexStore.saveAll(list) } catch {
            AppLog.error(.credentials, "imported codex save metadata failed: \(Redact.error(error))")
            return
        }
        reloadImportedCodexAccounts()
    }

    /// 按给定 id 顺序重排导入账号(忽略不存在的 id,缺失的追加到末尾)。
    func reorderImportedCodexAccounts(orderedIds: [String]) {
        guard !isPreparingForTermination else { return }
        let list = ImportedCodexStore.loadAll()
        let byId = Dictionary(uniqueKeysWithValues: list.map { ($0.id, $0) })
        var seen = Set<String>()
        var reordered: [ImportedCodexAccount] = []
        for id in orderedIds {
            guard let acc = byId[id], !seen.contains(id) else { continue }
            reordered.append(acc)
            seen.insert(id)
        }
        for acc in list where !seen.contains(acc.id) {
            reordered.append(acc)
        }
        guard reordered.map(\.id) != list.map(\.id) else { return }
        do { try ImportedCodexStore.saveAll(reordered) } catch {
            AppLog.error(.credentials, "imported codex reorder failed: \(Redact.error(error))")
            return
        }
        reloadImportedCodexAccounts()
    }

    /// 删除:同步清 Keychain、元数据、运行时状态与缓存。
    func removeImportedCodexAccount(id: String) {
        guard !isPreparingForTermination else { return }
        ImportedCodexStore.deleteTokens(accountId: id)
        let list = ImportedCodexStore.loadAll().filter { $0.id != id }
        do { try ImportedCodexStore.saveAll(list) } catch {
            AppLog.error(.credentials, "imported codex delete failed: \(Redact.error(error))")
        }
        reloadImportedCodexAccounts()
    }

    func importedCodexQuota(for account: ImportedCodexAccount) -> QuotaSnapshot? {
        if importedCodexAccountMirrorsPrimary(account) { return codexQuota }
        return importedCodexQuotas[account.id]
    }

    func importedCodexError(for account: ImportedCodexAccount) -> String? {
        if importedCodexAccountMirrorsPrimary(account) { return codexQuotaError }
        return importedCodexErrors[account.id]
    }

    func importedCodexRefreshState(for account: ImportedCodexAccount) -> QuotaRefreshState {
        if importedCodexAccountMirrorsPrimary(account) { return codexRefreshState }
        return importedCodexRefreshStates[account.id] ?? QuotaRefreshState()
    }

    func importedCodexResetCredits(for account: ImportedCodexAccount) -> ResetCreditsSnapshot? {
        if importedCodexAccountMirrorsPrimary(account) { return resetCredits(for: .codex) }
        return importedCodexResetCredits[account.id]
    }

    /// 对所有 `visibleInPopover` 为 true 的导入账号并发拉一遍配额,并发上限 3。
    private func loadAllImportedCodexQuotas(
        reason: QuotaRefreshReason,
        canMirrorPrimary: Bool,
        refreshGeneration: UInt64
    ) async {
        guard isQuotaRefreshCurrent(for: .codex, generation: refreshGeneration) else { return }
        let visible = importedCodexAccounts.filter(\.visibleInPopover)
        guard !visible.isEmpty else { return }
        let maxConcurrent = 3
        var index = 0
        while index < visible.count {
            guard isQuotaRefreshCurrent(for: .codex, generation: refreshGeneration) else { return }
            let batch = Array(visible[index..<min(index + maxConcurrent, visible.count)])
            await withTaskGroup(of: Void.self) { group in
                for account in batch {
                    group.addTask { [weak self] in
                        guard let self else { return }
                        guard await self.isQuotaRefreshCurrent(
                            for: .codex,
                            generation: refreshGeneration
                        ) else { return }
                        await self.loadImportedCodexQuota(
                            account: account,
                            reason: reason,
                            canMirrorPrimary: canMirrorPrimary,
                            refreshGeneration: refreshGeneration
                        )
                    }
                }
            }
            index += maxConcurrent
        }
    }

    private func loadImportedCodexQuota(
        account: ImportedCodexAccount,
        reason: QuotaRefreshReason,
        canMirrorPrimary: Bool,
        refreshGeneration: UInt64
    ) async {
        guard isQuotaRefreshCurrent(for: .codex, generation: refreshGeneration) else { return }
        if canMirrorPrimary, importedCodexIdentityMatchesPrimary(account) {
            mirrorPrimaryCodexQuota(toImportedId: account.id)
            syncPrimaryCodexTokensToImported(id: account.id)
            return
        }

        guard beginImportedCodexRefresh(id: account.id, reason: reason) else { return }
        let alertEntryVersion = importedAlertEntryVersions[account.id, default: 0]
        let alertSettingsVersion = SettingsStore.shared.quotaAlertRuntimeVersion
        defer { importedCodexRefreshStates[account.id]?.inFlight = false }

        guard let tokens = ImportedCodexStore.loadTokens(accountId: account.id) else {
            markImportedCodexFailure(id: account.id, message: QuotaError.missingToken.userMessage)
            return
        }
        let isPAT = account.isPersonalAccessToken == true
        let activeToken: String
        if isPAT {
            // PAT 不透明、无 refresh，直接用，跳过续期。
            activeToken = tokens.accessToken
        } else {
            let refreshed = await CodexTokenRefresher.ensureFreshAccessToken(
                currentAccessToken: tokens.accessToken,
                refreshToken: tokens.refreshToken,
                writeBack: .importedAccount(id: account.id)
            )
            guard isQuotaRefreshCurrent(for: .codex, generation: refreshGeneration) else { return }
            guard importedAlertEntryVersions[account.id, default: 0] == alertEntryVersion else { return }
            switch refreshed {
            case .success(let t):
                activeToken = t
            case .failure(let err):
                markImportedCodexFailure(id: account.id, message: err.userMessage, error: err)
                return
            }
        }
        guard isQuotaRefreshCurrent(for: .codex, generation: refreshGeneration) else { return }
        let result = await CodexQuotaClient.fetch(
            accessToken: activeToken,
            accountId: isPAT ? nil : account.chatgptAccountId
        )
        guard isQuotaRefreshCurrent(for: .codex, generation: refreshGeneration) else { return }
        guard importedAlertEntryVersions[account.id, default: 0] == alertEntryVersion,
              importedCodexAccounts.contains(where: { $0.id == account.id && $0.visibleInPopover }) else { return }
        switch result {
        case .success(let fetched):
            let knownUser = importedCodexUserId(from: account)
            if let actual = fetched.accountId, actual != account.chatgptAccountId { return }
            if let knownUser, let actual = fetched.userId, knownUser != actual { return }
            let previousSnapshot = importedCodexQuotas[account.id]
            storeImportedCodex(id: account.id, snapshot: fetched.snapshot, source: .api)
            let identity = QuotaAlertIdentity(accountID: fetched.accountId ?? account.chatgptAccountId,
                                              userID: fetched.userId ?? knownUser)
            importedAlertIdentities[account.id] = identity
            observeQuota(raw: fetched.snapshot, entry: account.id, identity: identity,
                         entryVersion: alertEntryVersion, settingsVersion: alertSettingsVersion)
            await refreshImportedCodexResetCreditsIfNeeded(
                account: account,
                accessToken: activeToken,
                previousSnapshot: previousSnapshot,
                currentSnapshot: importedCodexQuotas[account.id] ?? fetched.snapshot,
                reason: reason,
                alertEntryVersion: alertEntryVersion
            )
        case .failure(let err):
            markImportedCodexFailure(id: account.id, message: err.userMessage, error: err)
        }
    }

    /// 按需拉取指定导入账号的额外「Full reset」credit(wham/rate-limit-reset-credits)。
    /// 兼供设置页弹窗与低频同步共用，成功时写回内存状态与缓存。
    func fetchImportedCodexResetCredits(account: ImportedCodexAccount) async -> Result<CodexResetCreditsClient.Fetched, QuotaError> {
        guard beginStateOperation() else { return .failure(.transport("CCBar is preparing to quit")) }
        defer { activeStateOperations -= 1 }
        let alertEntryVersion = importedAlertEntryVersions[account.id, default: 0]
        guard let tokens = ImportedCodexStore.loadTokens(accountId: account.id) else {
            return .failure(.missingToken)
        }
        let isPAT = account.isPersonalAccessToken == true
        let activeToken: String
        if isPAT {
            activeToken = tokens.accessToken
        } else {
            let refreshed = await CodexTokenRefresher.ensureFreshAccessToken(
                currentAccessToken: tokens.accessToken,
                refreshToken: tokens.refreshToken,
                writeBack: .importedAccount(id: account.id)
            )
            switch refreshed {
            case .success(let t):
                activeToken = t
            case .failure(let err):
                return .failure(err)
            }
        }
        let result = await CodexResetCreditsClient.fetch(
            accessToken: activeToken,
            accountId: isPAT ? nil : account.chatgptAccountId
        )
        if case .success(let fetched) = result,
           importedAlertEntryVersions[account.id, default: 0] == alertEntryVersion,
           importedCodexAccounts.contains(where: { $0.id == account.id }) {
            let now = Date()
            storeImportedCodexResetCredits(id: account.id, snapshot: fetched.asSnapshot(fetchedAt: now))
            importedCodexResetCreditsAttempts[account.id] = ResetCreditsRefreshPolicy.Attempt(at: now, succeeded: true)
            scheduleQuotaPersistenceFlush()
        }
        return result
    }

    /// 按需拉取当前 CLI 主账号的额外「Full reset」credit。
    /// 与 `fetchImportedCodexResetCredits` 对称，成功时写回内存状态与缓存。
    func fetchCodexResetCredits() async -> Result<CodexResetCreditsClient.Fetched, QuotaError> {
        guard beginStateOperation() else { return .failure(.transport("CCBar is preparing to quit")) }
        defer { activeStateOperations -= 1 }
        let alertEntryVersion = codexAlertEntryVersion
        guard let account = codexAccount, let token = account.accessToken else {
            return .failure(.missingToken)
        }
        let activeToken: String
        if account.isPersonalAccessToken {
            activeToken = token
        } else {
            let refreshed = await CodexTokenRefresher.ensureFreshAccessToken(
                currentAccessToken: token,
                refreshToken: account.refreshToken,
                writeBack: .codexAuthJSON
            )
            switch refreshed {
            case .success(let t):
                activeToken = t
            case .failure(let err):
                return .failure(err)
            }
        }
        let result = await CodexResetCreditsClient.fetch(
            accessToken: activeToken,
            accountId: account.isPersonalAccessToken ? nil : account.accountId
        )
        if case .success(let fetched) = result, codexAlertEntryVersion == alertEntryVersion {
            let now = Date()
            storeCodexResetCredits(fetched.asSnapshot(fetchedAt: now))
            codexResetCreditsAttempt = ResetCreditsRefreshPolicy.Attempt(at: now, succeeded: true)
            scheduleQuotaPersistenceFlush()
        }
        return result
    }

    private func refreshCodexResetCreditsIfNeeded(
        account: CodexAccount,
        accessToken: String,
        previousSnapshot: QuotaSnapshot?,
        currentSnapshot: QuotaSnapshot,
        reason: QuotaRefreshReason,
        alertEntryVersion: UInt64
    ) async {
        guard !SettingsStore.shared.isEffectiveLocalOnly(for: .codex) else { return }
        let now = Date()
        guard ResetCreditsRefreshPolicy.shouldRefresh(
            attempt: codexResetCreditsAttempt,
            currentCredits: resetCredits(for: .codex),
            previousQuota: previousSnapshot,
            currentQuota: currentSnapshot,
            reason: reason,
            now: now
        ) else { return }

        codexResetCreditsAttempt = ResetCreditsRefreshPolicy.Attempt(at: now, succeeded: false)
        let result = await CodexResetCreditsClient.fetch(
            accessToken: accessToken,
            accountId: account.isPersonalAccessToken ? nil : account.accountId
        )
        guard codexAlertEntryVersion == alertEntryVersion else { return }
        switch result {
        case .success(let fetched):
            let finishedAt = Date()
            storeCodexResetCredits(fetched.asSnapshot(fetchedAt: finishedAt))
            codexResetCreditsAttempt = ResetCreditsRefreshPolicy.Attempt(at: finishedAt, succeeded: true)
        case .failure(let err):
            AppLog.info(.quota, "codex reset credits fetch failed: \(Redact.message(err.userMessage))")
        }
    }

    private func refreshImportedCodexResetCreditsIfNeeded(
        account: ImportedCodexAccount,
        accessToken: String,
        previousSnapshot: QuotaSnapshot?,
        currentSnapshot: QuotaSnapshot,
        reason: QuotaRefreshReason,
        alertEntryVersion: UInt64
    ) async {
        guard !SettingsStore.shared.isEffectiveLocalOnly(for: .codex) else { return }
        let now = Date()
        guard ResetCreditsRefreshPolicy.shouldRefresh(
            attempt: importedCodexResetCreditsAttempts[account.id],
            currentCredits: importedCodexResetCredits[account.id],
            previousQuota: previousSnapshot,
            currentQuota: currentSnapshot,
            reason: reason,
            now: now
        ) else { return }

        importedCodexResetCreditsAttempts[account.id] = ResetCreditsRefreshPolicy.Attempt(at: now, succeeded: false)
        let isPAT = account.isPersonalAccessToken == true
        let result = await CodexResetCreditsClient.fetch(
            accessToken: accessToken,
            accountId: isPAT ? nil : account.chatgptAccountId
        )
        guard importedAlertEntryVersions[account.id, default: 0] == alertEntryVersion,
              importedCodexAccounts.contains(where: { $0.id == account.id && $0.visibleInPopover }) else { return }
        switch result {
        case .success(let fetched):
            let finishedAt = Date()
            storeImportedCodexResetCredits(id: account.id, snapshot: fetched.asSnapshot(fetchedAt: finishedAt))
            importedCodexResetCreditsAttempts[account.id] = ResetCreditsRefreshPolicy.Attempt(at: finishedAt, succeeded: true)
        case .failure(let err):
            AppLog.info(.quota, "imported codex reset credits fetch failed: \(Redact.message(err.userMessage))")
        }
    }

    private func storeCodexResetCredits(_ snapshot: ResetCreditsSnapshot) {
        updatePrimaryState(.codex) { $0.resetCredits = snapshot }
        if var record = quotaCache.providers[.codex] {
            record.resetCredits = snapshot
            quotaCache.providers[.codex] = record
            saveQuotaCache()
        }
    }

    private func storeImportedCodexResetCredits(id: String, snapshot: ResetCreditsSnapshot) {
        importedCodexResetCredits[id] = snapshot
        if var cache = quotaCache.importedCodex, var record = cache[id] {
            record.resetCredits = snapshot
            cache[id] = record
            quotaCache.importedCodex = cache
            saveQuotaCache()
        }
    }

    /// 判断某导入账号是否与当前 CLI 主账号是同一身份(accountId 相等,且 userId 相等或有一方缺失)。
    /// 展示层(Popover / 统计页)据此对同一身份去重,只显示一次;设置页作为管理界面不去重。
    func importedCodexAccountMirrorsPrimary(_ account: ImportedCodexAccount) -> Bool {
        // 主 Provider 停刷时不能镜像内存里的旧快照；可见导入账号必须用自己的凭据独立刷新。
        guard SettingsStore.shared.isQuotaActive(for: .codex) else { return false }
        return importedCodexIdentityMatchesPrimary(account)
    }

    private func importedCodexIdentityMatchesPrimary(_ account: ImportedCodexAccount) -> Bool {
        guard let primary = codexAccount,
              let primaryAccountId = nonEmpty(primary.accountId),
              let importedAccountId = nonEmpty(account.chatgptAccountId),
              primaryAccountId == importedAccountId
        else { return false }

        let primaryUserId = nonEmpty(primary.chatgptUserId)
        let importedUserId = importedCodexUserId(from: account)
        if let primaryUserId, let importedUserId {
            return primaryUserId == importedUserId
        }
        return true
    }

    private func importedCodexUserId(from account: ImportedCodexAccount) -> String? {
        guard let colon = account.id.firstIndex(of: ":") else { return nil }
        let tail = String(account.id[account.id.index(after: colon)...])
        return nonEmpty(tail)
    }

    private func mirrorPrimaryCodexQuota(toImportedId id: String) {
        let onlineState = primaryQuotaStates[.codex]
        importedCodexQuotas[id] = onlineState?.snapshot
        importedCodexSources[id] = onlineState?.source
        importedCodexErrors[id] = onlineState?.error
        importedCodexRefreshStates[id] = codexRefreshState
        importedCodexResetCredits[id] = resetCredits(for: .codex)

        if let snapshot = onlineState?.snapshot, onlineState?.source == .api {
            recordImportedCodexQuotaHistory(
                id: id,
                snapshot: snapshot,
                sampledAt: codexRefreshState.lastSuccessAt ?? Date()
            )
        }

        var cache = quotaCache.importedCodex ?? [:]
        if cache.removeValue(forKey: id) != nil {
            quotaCache.importedCodex = cache.isEmpty ? nil : cache
            saveQuotaCache()
        }
    }

    private func syncPrimaryCodexTokensToImported(id: String) {
        guard let account = codexAccount,
              let accessToken = nonEmpty(account.accessToken)
        else { return }
        let tokens = ImportedCodexTokens(
            accessToken: accessToken,
            refreshToken: nonEmpty(account.refreshToken),
            idToken: nonEmpty(account.idToken)
        )
        do {
            try ImportedCodexStore.saveTokensIfChanged(tokens, accountId: id)
        } catch {
            AppLog.error(.credentials, "imported codex sync primary tokens failed: \(Redact.error(error))")
        }
    }

    private func nonEmpty(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else {
            return nil
        }
        return value
    }

    private func beginImportedCodexRefresh(id: String, reason: QuotaRefreshReason) -> Bool {
        guard !isPreparingForTermination else { return false }
        let now = Date()
        var state = importedCodexRefreshStates[id] ?? QuotaRefreshState()
        switch QuotaRefreshGate.decide(
            state: state,
            reason: reason,
            now: now,
            minSuccessInterval: QuotaRefreshPolicy.defaultMinSuccessInterval
        ) {
        case .skip:
            return false
        case .backingOff(let until):
            state.lastError = backoffMessage(until: until)
            state.lastErrorIsNetwork = false
            importedCodexRefreshStates[id] = state
            importedCodexErrors[id] = state.lastError
            return false
        case .start:
            break
        }
        state.inFlight = true
        state.lastAttemptAt = now
        importedCodexRefreshStates[id] = state
        return true
    }

    private func storeImportedCodex(id: String, snapshot: QuotaSnapshot, source: QuotaSnapshotSource) {
        let updatedAt = Date()
        let mergedSnapshot = snapshot.preservingFutureResetDates(
            from: importedCodexQuotas[id],
            now: updatedAt
        )
        importedCodexQuotas[id] = mergedSnapshot
        importedCodexSources[id] = source
        importedCodexErrors[id] = nil
        var state = importedCodexRefreshStates[id] ?? QuotaRefreshState()
        state.lastSuccessAt = updatedAt
        state.lastError = nil
        state.lastErrorIsNetwork = false
        state.backoffUntil = nil
        state.source = source
        importedCodexRefreshStates[id] = state

        var cache = quotaCache.importedCodex ?? [:]
        cache[id] = QuotaCacheRecord(
            snapshot: mergedSnapshot,
            source: source,
            updatedAt: updatedAt,
            resetCredits: importedCodexResetCredits[id]
        )
        quotaCache.importedCodex = cache
        saveQuotaCache()
        recordImportedCodexQuotaHistory(id: id, snapshot: mergedSnapshot, sampledAt: updatedAt)
    }

    private func markImportedCodexFailure(id: String, message: String, error: QuotaError? = nil) {
        importedCodexErrors[id] = message
        var state = importedCodexRefreshStates[id] ?? QuotaRefreshState()
        state.lastError = message
        state.lastErrorIsNetwork = error?.isNetworkFailure == true
        if error?.isRateLimited == true {
            state.backoffUntil = Date().addingTimeInterval(rateLimitBackoff)
        }
        importedCodexRefreshStates[id] = state
    }

    /// 批次 C：只标记 cache 本轮有变化，实际编码与原子写由 flush 统一提交。
    private func saveQuotaCache() {
        dirtyQuotaFiles.insert(.cache)
    }

    /// 批次 C：只标记 history 本轮有变化，实际编码与原子写由 flush 统一提交。
    private func saveQuotaHistory() {
        dirtyQuotaFiles.insert(.history)
    }

    /// 批次 C：把本轮标脏的 quota 文件以不可变快照提交给持久化 coordinator。
    /// 非 async，所有写盘点（刷新 / bootstrap / 设置操作）都能直接调用；
    /// 编码与原子写在 utility 任务里执行，不再阻塞 MainActor。
    private func scheduleQuotaPersistenceFlush() {
        guard !dirtyQuotaFiles.isEmpty else { return }
        let now = Date()
        let historyDue = lastQuotaHistoryWriteAt.map {
            now.timeIntervalSince($0) >= Self.quotaHistoryWriteInterval
        } ?? true
        let writesCache = dirtyQuotaFiles.contains(.cache)
        let writesCycles = dirtyQuotaFiles.contains(.cycles)
        let writesHistory = dirtyQuotaFiles.contains(.history) && historyDue
        // 只有 history 脏、且还没到写盘间隔时，本轮什么都不用提交；脏标记留到下一轮。
        guard writesCache || writesCycles || writesHistory else { return }
        persistenceSequence &+= 1
        let snapshot = QuotaPersistenceCoordinator.Snapshot(
            sequence: persistenceSequence,
            cache: writesCache ? quotaCache : nil,
            history: writesHistory ? quotaHistory : nil,
            cycles: writesCycles ? quotaCycles : nil
        )
        if writesCache { dirtyQuotaFiles.remove(.cache) }
        if writesCycles { dirtyQuotaFiles.remove(.cycles) }
        if writesHistory {
            dirtyQuotaFiles.remove(.history)
            lastQuotaHistoryWriteAt = now
        }
        if writesCache { quotaFilesForTermination.insert(.cache) }
        if writesHistory { quotaFilesForTermination.insert(.history) }
        if writesCycles { quotaFilesForTermination.insert(.cycles) }
        let coordinator = quotaPersistenceCoordinator
        Task.detached(priority: .utility) {
            await coordinator.submit(snapshot)
        }
    }

    private func recordCodexQuotaHistory(snapshot: QuotaSnapshot, sampledAt: Date) {
        recordQuotaHistory(
            accountKey: QuotaHistoryAccountKey.codexPrimary(accountId: codexAccount?.accountId),
            app: .codex,
            kind: .codexPrimary,
            snapshot: snapshot,
            sampledAt: sampledAt
        )
    }

    private func recordClaudeQuotaHistory(snapshot: QuotaSnapshot, sampledAt: Date) {
        recordQuotaHistory(
            accountKey: QuotaHistoryAccountKey.claudePrimary(
                    email: claudeAccount?.email,
                    accountUuid: claudeAccount?.accountUuid
                ),
            app: .claude,
            kind: .claudePrimary,
            snapshot: snapshot,
            sampledAt: sampledAt
        )
    }

    private func recordAntigravityQuotaHistory(snapshot: QuotaSnapshot, sampledAt: Date) {
        recordQuotaHistory(
            accountKey: QuotaHistoryAccountKey.antigravityPrimary(email: antigravityAccount?.email),
            app: .antigravity,
            kind: .antigravityPrimary,
            snapshot: snapshot,
            sampledAt: sampledAt
        )
    }

    private func recordImportedCodexQuotaHistory(id: String, snapshot: QuotaSnapshot, sampledAt: Date) {
        recordQuotaHistory(
            accountKey: QuotaHistoryAccountKey.codexImported(id: id),
            app: .codex,
            kind: .codexImported,
            snapshot: snapshot,
            sampledAt: sampledAt
        )
    }

    private func recordQuotaHistory(
        accountKey: String,
        app: QuotaApp,
        kind: QuotaHistoryAccountKind,
        snapshot: QuotaSnapshot,
        sampledAt: Date
    ) {
        let next = QuotaHistoryStore.record(
            payload: quotaHistory,
            accountKey: accountKey,
            app: app,
            kind: kind,
            snapshot: snapshot,
            sampledAt: sampledAt
        )
        guard next != quotaHistory else { return }
        quotaHistory = next
        saveQuotaHistory()
    }

    private func recordQuotaCycles(
        accountKey: String,
        app: UsageApp,
        snapshot: QuotaSnapshot,
        source: QuotaSnapshotSource,
        sampledAt: Date
    ) {
        let next = QuotaCycleStore.record(
            payload: quotaCycles,
            accountKey: accountKey,
            app: app,
            snapshot: snapshot,
            source: source,
            sampledAt: sampledAt
        )
        guard next != quotaCycles else { return }
        let previous = quotaCycles
        let previousPartition = cycleUsagePartition(for: previous)
        quotaCycles = next
        dirtyQuotaFiles.insert(.cycles)
        let nextPartition = cycleUsagePartition(for: next)
        let accountSegmentsChanged = next.accountSegments != previous.accountSegments
        if nextPartition != previousPartition || accountSegmentsChanged {
            // 周期边界滚动后做受限重建（只重扫最近窗口），不再全量重扫历史日志。
            let reason = Self.cycleRebuildReason(
                app: app,
                previousPartition: previousPartition,
                nextPartition: nextPartition,
                accountSegmentsChanged: accountSegmentsChanged,
                accountKeys: Set((previous.records + next.records).map(\.accountKey))
            )
            AppLog.info(.usage, "cycle usage rebuild requested \(reason)")
            requestCycleUsageRebuild(reason: reason)
        }
    }

    /// 额度刷新进行中先攒着，整轮结束后合并提交；其余场景（启动补记缓存）直接提交。
    private func requestCycleUsageRebuild(reason: String) {
        if quotaRefreshBatchDepth > 0 {
            batchedCycleRebuildReasons.append(reason)
        } else {
            usageService.requestCycleUsageRebuild(reasons: [reason])
        }
    }

    private func endQuotaRefreshBatch() {
        quotaRefreshBatchDepth -= 1
        guard quotaRefreshBatchDepth == 0, !batchedCycleRebuildReasons.isEmpty else { return }
        let reasons = batchedCycleRebuildReasons
        batchedCycleRebuildReasons = []
        usageService.requestCycleUsageRebuild(reasons: reasons)
    }

    /// 重建触发原因：周期指纹里消失 / 新增的条目。用于排查重建是否由边界抖动反复触发。
    /// 条目内含账号键（cycleID 以 accountKey 开头），写日志前折成哈希。
    nonisolated static func cycleRebuildReason(
        app: UsageApp,
        previousPartition: [String],
        nextPartition: [String],
        accountSegmentsChanged: Bool,
        accountKeys: Set<String>
    ) -> String {
        func redacted(_ entry: String) -> String {
            accountKeys.reduce(entry) { text, key in
                key.isEmpty ? text : text.replacingOccurrences(of: key, with: Redact.account(key))
            }
        }
        let before = Set(previousPartition)
        let after = Set(nextPartition)
        let removed = before.subtracting(after).sorted().map(redacted)
        let added = after.subtracting(before).sorted().map(redacted)
        var parts = ["app=\(app.rawValue)"]
        if !removed.isEmpty { parts.append("removed=[\(removed.joined(separator: ", "))]") }
        if !added.isEmpty { parts.append("added=[\(added.joined(separator: ", "))]") }
        if accountSegmentsChanged { parts.append("accountSegmentsChanged=true") }
        return Redact.oneLine(parts.joined(separator: " "), limit: 800)
    }

    private func cycleUsagePartition(for payload: QuotaCyclePayload) -> [String] {
        let now = Date()
        return payload.records.flatMap { cycle in
            // 活跃周期的右边界排除在指纹之外：服务端 resets_at 会持续漂移（实测 Codex
            // five-hour 近 1:1 跟随墙钟，39 分钟漂 2279 秒），任何有限容差都会被周期性
            // 击穿。而活跃周期的 endAt 只决定它还能容纳多少后续用量，不改变已归集用量的
            // 切分方式——新条目本来就由常规增量扫描持续灌入。把它计入指纹会让几乎每次
            // 额度采样都触发一次受限重建。周期结束后边界固定，指纹此时变化一次，
            // 那才是真正需要重灌的时刻。
            let boundary = cycle.isComplete(at: now)
                ? "\(cycle.endAt.timeIntervalSince1970)"
                : "active"
            let cycleBoundary = [
                "cycle|\(cycle.id)|\(cycle.startAt.timeIntervalSince1970)|\(boundary)",
            ]
            let allowanceBoundaries = cycle.allowanceSegments.map { segment in
                "allowance|\(segment.id)|\(segment.startAt.timeIntervalSince1970)|\(segment.endAt?.timeIntervalSince1970 ?? -1)"
            }
            return cycleBoundary + allowanceBoundaries
        }
        .sorted()
    }

    private func loadCodex() async {
        guard !SettingsStore.shared.isEffectiveLocalOnly(for: .codex) else { return }
        guard beginStateOperation(allowDuringTermination: true) else { return }
        defer { activeStateOperations -= 1 }
        do {
            var next = try await Task.detached(priority: .utility) {
                try CodexAuth.load()
            }.value
            if codexIdentityChanged(previous: codexAccount, next: next)
                || (next.accountId != nil && cachedQuotaBelongsToAnotherAccount(
                    .codex, accountKey: QuotaHistoryAccountKey.codexPrimary(accountId: next.accountId)
                )) {
                resetCodexQuotaState()
            } else if next.isPersonalAccessToken, let prev = codexAccount {
                // PAT 身份靠首次取数回填，重读 auth.json 时这些字段为空。
                // 同一令牌未变则沿用上次回填的身份，避免 UI 抖动 / 误判账号切换。
                next.email = next.email ?? prev.email
                next.planType = next.planType ?? prev.planType
                next.accountId = next.accountId ?? prev.accountId
                next.chatgptUserId = next.chatgptUserId ?? prev.chatgptUserId
            }
            self.codexAccount = next
            self.codexError = nil
        } catch {
            self.codexAccount = nil
            self.codexError = "\(error)"
        }
    }

    /// 比较 accountId 优先,缺失时回退到 email。仅当能确认"前后是不同账号"
    /// 时返回 true;previous 为 nil(首次加载)不算变化,避免误清启动缓存。
    private func codexIdentityChanged(previous: CodexAccount?, next: CodexAccount) -> Bool {
        guard let previous else { return false }
        // PAT 账号 email/account_id 由取数回填，重载时为空，不能据此判定切换；
        // 任一侧为 PAT 时以令牌本身判定身份。
        if previous.isPersonalAccessToken || next.isPersonalAccessToken {
            return previous.accessToken != next.accessToken
        }
        if let previousUser = nonEmpty(previous.chatgptUserId), let nextUser = nonEmpty(next.chatgptUserId),
           previousUser != nextUser {
            return true
        }
        if let a = previous.accountId, let b = next.accountId, !a.isEmpty, !b.isEmpty {
            return a != b
        }
        return previous.email != next.email
    }

    private func resetCodexQuotaState() {
        codexQuota = nil
        codexQuotaSource = nil
        codexQuotaError = nil
        updatePrimaryState(.codex) { $0.resetCredits = nil }
        codexResetCreditsAttempt = nil
        resetPrimaryQuotaRefreshState(.codex)
        quotaCache.codex = nil
        saveQuotaCache()
    }

    /// 没有本地凭据文件、且尚未提示过时,先用一个模态 alert 告诉用户
    /// 接下来会弹出系统 Keychain 授权窗口,避免一上来就被系统弹窗吓到。
    private func maybeShowKeychainPrompt() {
        guard !SettingsStore.shared.isEffectiveLocalOnly(for: .claude) else { return }
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude/.credentials.json")
        let hasFile = FileManager.default.fileExists(atPath: url.path)
        let settings = SettingsStore.shared
        guard !hasFile, !settings.didShowKeychainPrompt else { return }

        let alert = NSAlert()
        alert.messageText = tr("Allow Keychain Access", "允许访问 Keychain")
        alert.informativeText = tr(
            "CCBar reads the Claude credential stored in your macOS Keychain to query your quota. After you continue, macOS will ask for permission — choose \"Always Allow\".",
            "CCBar 需要读取 macOS 钥匙串里的 Claude 凭据来查询额度。点击「继续」后会弹出系统授权窗口,请选择「始终允许」。"
        )
        alert.alertStyle = .informational
        alert.addButton(withTitle: tr("Continue", "继续"))
        alert.runModal()
        settings.didShowKeychainPrompt = true
    }

    /// `ClaudeDesktopAuth` 第一次需要读钥匙串时只登记请求、不弹系统授权框；这里先弹
    /// CCBar 自己的说明，用户选「继续」后再刷新一次，系统授权框随之出现。
    /// 说明框异步弹出，不阻塞本轮刷新。
    private func handleClaudeDesktopAccessRequest() {
        guard !SettingsStore.shared.isEffectiveLocalOnly(for: .claude) else { return }
        claudeDesktopAccessDenied = ClaudeDesktopAuth.hasUserDeniedAccess
            && ClaudeDesktopAuth.hasCredentialMaterial
        guard ClaudeDesktopAuth.takeExplanationRequest() else { return }
        Task { @MainActor [weak self] in
            self?.presentClaudeDesktopAccessExplanation()
        }
    }

    /// 设置页「授权…」：清掉拒绝标记，重新走说明 → 系统授权。
    func authorizeClaudeDesktopAccess() {
        ClaudeDesktopAuth.clearDenial()
        claudeDesktopAccessDenied = false
        presentClaudeDesktopAccessExplanation()
    }

    private func presentClaudeDesktopAccessExplanation() {
        guard !isPresentingClaudeDesktopAccessAlert, !isPreparingForTermination else { return }
        isPresentingClaudeDesktopAccessAlert = true
        defer { isPresentingClaudeDesktopAccessAlert = false }

        let alert = NSAlert()
        alert.messageText = tr("Allow Reading Claude Desktop Sign-in", "允许读取 Claude 桌面版登录")
        alert.informativeText = tr(
            "CCBar reads Claude Desktop's sign-in through the system's security tool to query your quota. macOS will then ask whether \"security\" can access \"Claude Safe Storage\" — choose \"Always Allow\" and CCBar updates won't ask again.",
            "CCBar 通过系统自带的 security 工具读取 Claude 桌面版的登录状态来查询额度。接下来系统会询问「security」能否访问「Claude Safe Storage」，请选「始终允许」，之后更新 CCBar 不再询问。"
        )
        alert.alertStyle = .informational
        alert.addButton(withTitle: tr("Continue", "继续"))
        alert.addButton(withTitle: tr("Not Now", "暂不"))
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else {
            ClaudeDesktopAuth.recordDenial()
            claudeDesktopAccessDenied = ClaudeDesktopAuth.hasCredentialMaterial
            AppLog.info(.credentials, "user postponed Claude Desktop keychain access")
            return
        }
        ClaudeDesktopAuth.markAccessExplained()
        Task { [weak self] in
            await self?.refreshQuotas(reason: .userInitiated)
        }
    }

    /// 读取 Claude 账号。Claude Code CLI 与 Claude Desktop 是两个平等的凭据源：
    /// 有 CLI 凭据就用它（邮箱等身份信息更全），完全没有时改从 Claude Desktop 认
    /// 账号——只用 Desktop、从没跑过 `claude` 的用户不该被判成"未配置 Claude"。
    private func loadClaude() async {
        guard !SettingsStore.shared.isEffectiveLocalOnly(for: .claude) else { return }
        guard beginStateOperation(allowDuringTermination: true) else { return }
        defer { activeStateOperations -= 1 }
        do {
            let next = try await Task.detached(priority: .utility) {
                try ClaudeAuth.load()
            }.value
            adoptClaudeAccount(next)
        } catch {
            // CLI 侧没有可用凭据，再问 Claude Desktop。
            let desktop = await Task.detached(priority: .utility) {
                ClaudeDesktopAuth.discoverAccount()
            }.value
            guard let desktop else {
                self.claudeAccount = nil
                self.claudeError = "\(error)"
                return
            }
            adoptClaudeAccount(desktop)
        }
    }

    private func adoptClaudeAccount(_ next: ClaudeAccount) {
        let accountKey = QuotaHistoryAccountKey.claudePrimary(email: next.email, accountUuid: next.accountUuid)
        if claudeIdentityChanged(previous: claudeAccount, next: next)
            || (claudeAccount == nil && (next.email != nil || next.accountUuid != nil)
                && cachedQuotaBelongsToAnotherAccount(.claude, accountKey: accountKey)) {
            resetClaudeQuotaState()
        }
        self.claudeAccount = next
        migrateLegacyClaudeAccountData(to: accountKey, accountUuid: next.accountUuid)
        self.claudeError = nil
    }

    /// 账号是否真的换人了。`accountUuid` 优先于邮箱：同一个账号在 CLI 源能读到邮箱、
    /// 在 Desktop 源读不到，若按邮箱比较会把"CLI 凭据被清理后改走 Desktop"误判成
    /// 换号，进而清空既有额度快照与缓存。两边信息都不足时保守认为没变——错判成
    /// "没变"只是多留一份旧快照，错判成"变了"会抹掉用户的数据。
    private func claudeIdentityChanged(previous: ClaudeAccount?, next: ClaudeAccount) -> Bool {
        guard let previous else { return false }
        if let previousOrg = nonEmpty(previous.organizationUuid)?.lowercased(),
           let nextOrg = nonEmpty(next.organizationUuid)?.lowercased(), previousOrg != nextOrg {
            return true
        }
        if let previousUuid = previous.accountUuid?.lowercased(),
           let nextUuid = next.accountUuid?.lowercased()
        {
            return previousUuid != nextUuid
        }
        if let previousEmail = previous.email, let nextEmail = next.email {
            return previousEmail != nextEmail
        }
        return false
    }

    private func migrateLegacyClaudeAccountData(to accountKey: String, accountUuid: String? = nil) {
        var sourceKeys = ["claude:primary"]
        if let accountUuid, !accountUuid.isEmpty {
            let uuidKey = QuotaHistoryAccountKey.claudePrimary(email: nil, accountUuid: accountUuid)
            if uuidKey != accountKey {
                sourceKeys.append(uuidKey)
            }
        }

        var nextHistory = quotaHistory
        for sourceKey in sourceKeys {
            nextHistory = QuotaHistoryStore.migratingClaudeAccountKey(
                nextHistory,
                from: sourceKey,
                to: accountKey
            )
        }
        if nextHistory != quotaHistory {
            quotaHistory = nextHistory
            dirtyQuotaFiles.insert(.history)
        }

        var nextCycles = quotaCycles
        for sourceKey in sourceKeys {
            nextCycles = QuotaCycleStore.migratingClaudeAccountKey(
                nextCycles,
                from: sourceKey,
                to: accountKey,
                cleanupOverlap: sourceKey != "claude:primary"
            )
        }
        if nextCycles != quotaCycles {
            quotaCycles = nextCycles
            dirtyQuotaFiles.insert(.cycles)
        }
    }

    private func resetClaudeQuotaState() {
        claudeQuota = nil
        claudeQuotaSource = nil
        claudeQuotaError = nil
        updatePrimaryState(.claude) { $0.resetCredits = nil }
        resetPrimaryQuotaRefreshState(.claude)
        quotaCache.claude = nil
        saveQuotaCache()
    }

    private func loadAntigravity() async {
        guard !SettingsStore.shared.isEffectiveLocalOnly(for: .antigravity) else { return }
        guard beginStateOperation(allowDuringTermination: true) else { return }
        defer { activeStateOperations -= 1 }
        do {
            var next = try await Task.detached(priority: .utility) {
                try AntigravityCredentials.load()
            }.value
            guard var next else {
                if antigravityQuota != nil || quotaCache.antigravity != nil { resetAntigravityQuotaState() }
                antigravityAccount = nil
                antigravityError = tr("Sign in to Antigravity or agy, then refresh", "请先登录 Antigravity 或 agy，然后刷新")
                return
            }
            if antigravityIdentityChanged(previous: antigravityAccount, next: next) {
                resetAntigravityQuotaState()
            } else if let prev = antigravityAccount {
                // 邮箱/plan 靠首次取数回填，重读 jetski 时这些字段为空。
                // 同一凭据未变则沿用上次回填的身份，避免 UI 抖动 / 误判账号切换。
                next.email = next.email ?? prev.email
                next.displayName = next.displayName ?? prev.displayName
                next.planType = next.planType ?? prev.planType
            }
            antigravityAccount = next
            antigravityError = nil
        } catch {
            // 钥匙串临时锁定 / 读取被拒时保留已有展示，但阻止用旧登录发请求。
            antigravityError = (error as? QuotaError)?.userMessage ?? "\(error)"
        }
    }

    private func antigravityIdentityChanged(previous: AntigravityAccount?, next: AntigravityAccount) -> Bool {
        guard let previous else { return false }
        if let a = previous.email, let b = next.email, !a.isEmpty, !b.isEmpty {
            return a != b
        }
        return !previous.belongsToSameLogin(as: next)
    }

    private func resetAntigravityQuotaState() {
        antigravityQuota = nil
        antigravityQuotaSource = nil
        antigravityQuotaError = nil
        resetPrimaryQuotaRefreshState(.antigravity)
        quotaCache.antigravity = nil
        saveQuotaCache()
        usageService.refreshAntigravityTodayCost()
    }

    private func loadCursor() async {
        guard !SettingsStore.shared.localOnlyMode else { return }
        guard beginStateOperation(allowDuringTermination: true) else { return }
        defer { activeStateOperations -= 1 }
        // 登录态加密时要读钥匙串：Cursor 开着，或用户已走过授权说明时才读；
        // 否则启动时的登录态检测会为一个没开启的服务弹授权框。
        let settings = SettingsStore.shared
        let allowKeychainRead = settings.isQuotaActive(for: .cursor)
            || settings.isUsageServiceVisible(.cursor)
            || CursorAuth.hasExplainedAccess
        do {
            let next = try await Task.detached(priority: .utility) {
                try CursorAuth.load(allowKeychainRead: allowKeychainRead)
            }.value
            cursorKeychainAccessRequired = false
            guard let next else {
                cursorAccount = nil
                usageService.deactivateCursorRemoteUsage()
                cursorError = "Cursor is not installed or is not signed in"
                return
            }

            let changedFromRuntime = cursorAccount.map {
                !$0.belongsToSameAccount(as: next)
            } ?? false
            let changedFromCache: Bool = {
                guard cursorAccount == nil,
                      let cachedID = quotaCache.cursor?.accountID?.trimmingCharacters(
                        in: .whitespacesAndNewlines
                      ),
                      !cachedID.isEmpty
                else { return false }
                return cachedID.caseInsensitiveCompare(next.userID) != .orderedSame
            }()
            if changedFromRuntime || changedFromCache {
                resetCursorQuotaState()
            }

            cursorAccount = next
            usageService.activateCursorRemoteUsage(accountID: next.userID)
            cursorError = nil
        } catch {
            if case .keychainAccessRequired = error as? CursorAuthError {
                cursorKeychainAccessRequired = true
            } else {
                cursorKeychainAccessRequired = false
            }
            cursorAccount = nil
            usageService.deactivateCursorRemoteUsage()
            cursorError = String(describing: error)
        }
    }

    /// `CursorAuth` 第一次需要读钥匙串时只登记请求、不弹系统授权框；这里先弹
    /// CCBar 自己的说明，用户选「继续」后再读一次，系统授权框随之出现。
    /// 说明框异步弹出，不阻塞本轮刷新。
    private func handleCursorAccessRequest() {
        guard !SettingsStore.shared.localOnlyMode else { return }
        guard CursorAuth.takeExplanationRequest() else { return }
        Task { @MainActor [weak self] in
            self?.presentCursorAccessExplanation()
        }
    }

    /// 设置页「授权…」：清掉拒绝标记，重新走说明 → 系统授权。
    func authorizeCursorAccess() {
        CursorAuth.clearDenial()
        presentCursorAccessExplanation()
    }

    private func presentCursorAccessExplanation() {
        guard !isPresentingCursorAccessAlert, !isPreparingForTermination else { return }
        isPresentingCursorAccessAlert = true
        defer { isPresentingCursorAccessAlert = false }

        let alert = NSAlert()
        alert.messageText = tr("Allow Reading Cursor Sign-in", "允许读取 Cursor 登录")
        alert.informativeText = tr(
            "Cursor encrypts its sign-in. CCBar reads it through the system's security tool to query your quota and usage. macOS will then ask whether \"security\" can access \"Cursor Safe Storage\" — choose \"Always Allow\" and CCBar updates won't ask again.",
            "Cursor 会加密保存登录状态，CCBar 通过系统自带的 security 工具读取它来查询额度和用量。接下来系统会询问「security」能否访问「Cursor Safe Storage」，请选「始终允许」，之后更新 CCBar 不再询问。"
        )
        alert.alertStyle = .informational
        alert.addButton(withTitle: tr("Continue", "继续"))
        alert.addButton(withTitle: tr("Not Now", "暂不"))
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else {
            CursorAuth.recordDenial()
            cursorKeychainAccessRequired = true
            AppLog.info(.credentials, "user postponed Cursor keychain access")
            return
        }
        CursorAuth.markAccessExplained()
        Task { [weak self] in
            // Cursor 未开启时刷新计划会跳过它，先单独读一次，设置页的登录态随之更新。
            await self?.loadCursor()
            await self?.refreshQuotas(reason: .userInitiated)
        }
    }

    private func resetCursorQuotaState() {
        cursorQuota = nil
        cursorQuotaSource = nil
        cursorQuotaError = nil
        resetPrimaryQuotaRefreshState(.cursor)
        quotaCache.cursor = nil
        saveQuotaCache()
    }

    func loadCommandCode(allowDuringTermination: Bool = false) async {
        guard !SettingsStore.shared.localOnlyMode else { return }
        guard beginStateOperation(allowDuringTermination: allowDuringTermination) else { return }
        defer { activeStateOperations -= 1 }
        let pref = SettingsStore.shared.commandCodeCredentialPreference
        let next = await Task.detached(priority: .utility) {
            CommandCodeAuth.load(preference: pref)
        }.value

        guard var next else {
            commandCodeAccount = nil
            commandCodeError = "未检测到 Command Code 登录态或 API Key"
            return
        }

        // 同一令牌未变时沿用上次回填的身份，避免 UI 抖动 / 误判账号切换
        if let prev = commandCodeAccount, prev.accessToken == next.accessToken {
            next.login = next.login ?? prev.login
            next.name = next.name ?? prev.name
            next.email = next.email ?? prev.email
            next.orgID = next.orgID ?? prev.orgID
            next.planType = next.planType ?? prev.planType
            next.userID = next.userID ?? prev.userID
        }

        let changedFromRuntime = commandCodeAccount.map {
            $0.accountKey != next.accountKey
        } ?? false
        let changedFromCache: Bool = {
            guard commandCodeAccount == nil,
                  let cachedID = quotaCache.commandCode?.accountID?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !cachedID.isEmpty
            else { return false }
            return cachedID != next.accountKey
        }()
        if changedFromRuntime || changedFromCache {
            resetCommandCodeQuotaState()
        }

        commandCodeAccount = next
        commandCodeError = nil
    }

    private func resetCommandCodeQuotaState() {
        commandCodeQuota = nil
        commandCodeQuotaSource = nil
        commandCodeQuotaError = nil
        resetPrimaryQuotaRefreshState(.commandCode)
        quotaCache.commandCode = nil
        saveQuotaCache()
    }

    /// 只读 OpenCode / Pi 的 auth.json、环境变量或 cc-bar 钥匙串里的手动 key。
    /// key 变化（含启动时与缓存的账号键不一致）先清掉旧快照，避免新 key 显示旧额度。
    func loadOpenCodeGo(allowDuringTermination: Bool = false) async {
        guard !SettingsStore.shared.localOnlyMode else { return }
        guard beginStateOperation(allowDuringTermination: allowDuringTermination) else { return }
        defer { activeStateOperations -= 1 }
        let pref = SettingsStore.shared.opencodeGoCredentialPreference
        let next = await Task.detached(priority: .utility) {
            OpenCodeGoAuth.load(preference: pref)
        }.value

        guard let next else {
            opencodeGoAccount = nil
            opencodeGoError = "未检测到 OpenCode Go API Key"
            return
        }

        let changedFromRuntime = opencodeGoAccount.map { $0.apiKey != next.apiKey } ?? false
        let changedFromCache: Bool = {
            guard opencodeGoAccount == nil,
                  let cachedID = quotaCache.opencodeGo?.accountID?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !cachedID.isEmpty
            else { return false }
            return cachedID != next.accountKey
        }()
        if changedFromRuntime || changedFromCache {
            resetOpenCodeGoQuotaState()
        }

        opencodeGoAccount = next
        opencodeGoError = nil
    }

    private func resetOpenCodeGoQuotaState() {
        opencodeGoQuota = nil
        opencodeGoQuotaSource = nil
        opencodeGoQuotaError = nil
        resetPrimaryQuotaRefreshState(.opencodeGo)
        quotaCache.opencodeGo = nil
        saveQuotaCache()
    }

    private func loadCodexQuota(reason: QuotaRefreshReason) async {
        guard !SettingsStore.shared.isEffectiveLocalOnly(for: .codex) else { return }
        guard beginQuotaRefresh(.codex, reason: reason) else { return }
        let alertEntryVersion = codexAlertEntryVersion
        let alertSettingsVersion = SettingsStore.shared.quotaAlertRuntimeVersion
        defer { codexRefreshState.inFlight = false }

        guard var account = codexAccount else {
            markQuotaFailure(.codex, noAccountMessage)
            return
        }
        guard let token = account.accessToken else {
            markQuotaFailure(.codex, QuotaError.missingToken.userMessage)
            return
        }

        let activeToken: String
        if account.isPersonalAccessToken {
            // personal access token 不透明、无 exp / refresh，直接用，跳过 OAuth 续期。
            activeToken = token
        } else {
            let refreshed = await CodexTokenRefresher.ensureFreshTokens(
                currentAccessToken: token,
                refreshToken: account.refreshToken,
                idToken: account.idToken
            )
            guard !SettingsStore.shared.isEffectiveLocalOnly(for: .codex) else { return }
            guard codexAlertEntryVersion == alertEntryVersion else { return }
            switch refreshed {
            case .success(let t):
                activeToken = t.accessToken
                account.accessToken = t.accessToken
                account.refreshToken = nonEmpty(t.refreshToken)
                account.idToken = t.idToken
                codexAccount = account
            case .failure(let err):
                markQuotaFailure(.codex, err.userMessage, error: err)
                return
            }
        }

        // PAT 令牌已绑定账号，无需（也无法）带 JWT 解析出的 account_id header。
        let result = await CodexQuotaClient.fetch(
            accessToken: activeToken,
            accountId: account.isPersonalAccessToken ? nil : account.accountId
        )
        guard codexAlertEntryVersion == alertEntryVersion else { return }
        switch result {
        case .success(let fetched):
            if let expected = account.accountId, let actual = fetched.accountId, expected != actual {
                markQuotaFailure(.codex, QuotaError.decode("quota account mismatch").userMessage)
                return
            }
            if let expected = account.chatgptUserId, let actual = fetched.userId, expected != actual {
                markQuotaFailure(.codex, QuotaError.decode("quota user mismatch").userMessage)
                return
            }
            if account.isPersonalAccessToken {
                // 用 wham/usage 响应回填身份，供 UI 展示与额度历史 key 使用。
                account.email = account.email ?? fetched.email
                account.planType = account.planType ?? fetched.snapshot.planType
                account.accountId = account.accountId ?? fetched.accountId
                account.chatgptUserId = account.chatgptUserId ?? fetched.userId
                if account.accountId != nil, cachedQuotaBelongsToAnotherAccount(
                    .codex, accountKey: QuotaHistoryAccountKey.codexPrimary(accountId: account.accountId)
                ) {
                    resetCodexQuotaState()
                }
                codexAccount = account
            }
            let previousSnapshot = primaryQuotaStates[.codex]?.snapshot
            storeQuota(.codex, snapshot: fetched.snapshot, source: .api)
            // OAuth 缺少 user 时也采用接口回填；已知身份冲突则不产生提醒。
            if nonEmpty(fetched.accountId).map({ $0 == account.accountId }) ?? true,
               account.chatgptUserId == nil || fetched.userId == nil || account.chatgptUserId == nonEmpty(fetched.userId) {
                account.chatgptUserId = account.chatgptUserId ?? nonEmpty(fetched.userId)
                codexAccount = account
                observeQuota(raw: fetched.snapshot, entry: "primary:codex",
                                  identity: QuotaAlertIdentity(accountID: account.accountId, userID: account.chatgptUserId),
                                  entryVersion: codexAlertEntryVersion, settingsVersion: alertSettingsVersion)
            }
            await refreshCodexResetCreditsIfNeeded(
                account: account,
                accessToken: activeToken,
                previousSnapshot: previousSnapshot,
                currentSnapshot: primaryQuotaStates[.codex]?.snapshot ?? fetched.snapshot,
                reason: reason,
                alertEntryVersion: alertEntryVersion
            )
        case .failure(let err):
            markQuotaFailure(.codex, err.userMessage, error: err)
        }
    }

    private func loadClaudeQuota(reason: QuotaRefreshReason) async {
        guard !SettingsStore.shared.isEffectiveLocalOnly(for: .claude) else { return }
        guard beginQuotaRefresh(.claude, reason: reason) else { return }
        let initialVersion = primaryQuotaAlertVersion(for: .claude)
        let alertSettingsVersion = SettingsStore.shared.quotaAlertRuntimeVersion
        defer { claudeRefreshState.inFlight = false }

        let proxy = NetworkProxy.resolveClaude()
        if case .unavailable = proxy {
            let error = QuotaError.network(.proxyUnavailable)
            markQuotaFailure(.claude, error.userMessage(using: proxy))
            return
        }
        guard var account = claudeAccount else {
            markQuotaFailure(.claude, noAccountMessage)
            return
        }
        guard account.accessToken != nil else {
            markQuotaFailure(.claude, QuotaError.missingToken.userMessage)
            return
        }
        let refreshed = await ClaudeTokenRefresher.ensureFreshAccessToken(account: &account)
        guard !SettingsStore.shared.isEffectiveLocalOnly(for: .claude) else { return }
        guard primaryQuotaAlertVersion(for: .claude) == initialVersion else { return }
        let activeToken: String
        switch refreshed {
        case .success(let t):
            activeToken = t
            if t != claudeAccount?.accessToken {
                claudeAccount = account
            }
        case .failure(let err):
            markQuotaFailure(.claude, err.userMessage, error: err)
            return
        }
        let alertEntryVersion = primaryQuotaAlertVersion(for: .claude)
        let requestProxy = NetworkProxy.resolveClaude()
        let result = await ClaudeQuotaClient.fetch(accessToken: activeToken, using: requestProxy)
        guard primaryQuotaAlertVersion(for: .claude) == alertEntryVersion else { return }
        switch result {
        case .success(let snapshot):
            storeQuota(.claude, snapshot: snapshot, source: .api)
            observePrimaryQuota(snapshot, settingsVersion: alertSettingsVersion)
            await refreshClaudeProfileIfNeeded(account: account, accessToken: activeToken)
        case .failure(let err):
            markQuotaFailure(.claude, err.userMessage(using: requestProxy), error: err)
        }
    }

    /// 额度取数成功后按需查一次 profile（套餐与邮箱）。失败只记日志，不影响额度状态，也不参与 429 退避。
    private func refreshClaudeProfileIfNeeded(account: ClaudeAccount, accessToken: String) async {
        guard !SettingsStore.shared.isEffectiveLocalOnly(for: .claude) else { return }
        if let attempt = claudeProfileAttempt, attempt.token == accessToken {
            let interval = attempt.succeeded ? claudeProfileRefreshInterval : claudeProfileRetryInterval
            if Date().timeIntervalSince(attempt.at) < interval { return }
        }
        claudeProfileAttempt = (accessToken, Date(), false)
        let accountKey = claudeProfileAccountKey(account)
        let result = await ClaudeQuotaClient.fetchProfile(accessToken: accessToken)
        // 请求期间换了号或组织就丢弃结果。
        guard let current = claudeAccount, claudeProfileAccountKey(current) == accountKey else { return }
        switch result {
        case .success(let profile):
            claudeProfile = (accountKey, profile)
            if let name = profile.planName {
                claudeProfileAttempt = (accessToken, Date(), true)
                if name != current.localPlanName {
                    AppLog.info(.credentials, "claude plan from profile=\(name) local=\(current.localPlanName ?? "—")")
                }
            } else {
                AppLog.info(.credentials, "claude profile returned no recognizable plan")
            }
        case .failure(let err):
            AppLog.info(.credentials, "claude profile fetch failed: \(Redact.message(err.userMessage))")
        }
    }

    /// 套餐按组织计，同一账号切到另一组织（如 Max 个人 → Team）要视为不同的键。
    private func claudeProfileAccountKey(_ account: ClaudeAccount) -> String {
        let accountID = account.accountUuid?.lowercased() ?? account.email?.lowercased() ?? ""
        return "\(accountID)|\(account.organizationUuid?.lowercased() ?? "")"
    }

    private func loadAntigravityQuota(reason: QuotaRefreshReason) async {
        guard !SettingsStore.shared.isEffectiveLocalOnly(for: .antigravity) else { return }
        guard beginQuotaRefresh(.antigravity, reason: reason) else { return }
        let alertSettingsVersion = SettingsStore.shared.quotaAlertRuntimeVersion
        defer { antigravityRefreshState.inFlight = false }

        guard var account = antigravityAccount else {
            markQuotaFailure(.antigravity, antigravityError ?? noAccountMessage)
            return
        }
        if let error = antigravityError {
            markQuotaFailure(.antigravity, error)
            return
        }
        let initialLoginKey = account.refreshKey
        let alertEntryVersion = primaryQuotaAlertVersion(for: .antigravity)
        let sessionKey = account.refreshToken ?? account.accessToken ?? account.source.rawValue
        let cliResult = await AntigravityQuotaClient.fetchCLIQuota(
            sessionKey: sessionKey,
            force: reason == .userInitiated
        )
        guard antigravityAccount?.refreshKey == initialLoginKey, antigravityError == nil else { return }

        switch cliResult {
        case .success(var snapshot):
            guard let current = antigravityAccount,
                  !antigravityIdentityChanged(previous: current, next: account) else { return }
            account = current
            account.planType = account.planType ?? antigravityQuota?.planType
            antigravityAccount = account
            snapshot.planType = account.planType
            storeQuota(.antigravity, snapshot: snapshot, source: .antigravityCLI)
            if primaryQuotaAlertVersion(for: .antigravity) == alertEntryVersion, account.email != nil {
                observePrimaryQuota(snapshot, settingsVersion: alertSettingsVersion)
            }
        case .cliMissing:
            markQuotaFailure(.antigravity, QuotaError.antigravityCLIMissing.userMessage, error: .antigravityCLIMissing)
        case .signedOut:
            markQuotaFailure(.antigravity, QuotaError.antigravitySignedOut.userMessage, error: .antigravitySignedOut)
        case .failure(let error):
            markQuotaFailure(.antigravity, error.userMessage, error: error)
        }
    }

    private func loadCursorQuota(reason: QuotaRefreshReason) async {
        guard !SettingsStore.shared.isEffectiveLocalOnly(for: .cursor) else { return }
        guard beginQuotaRefresh(.cursor, reason: reason) else { return }
        let alertEntryVersion = primaryQuotaAlertVersion(for: .cursor)
        let alertSettingsVersion = SettingsStore.shared.quotaAlertRuntimeVersion
        defer { cursorRefreshState.inFlight = false }

        guard let session = cursorAccount else {
            markQuotaFailure(.cursor, cursorKeychainAccessRequired ? cursorKeychainAccessMessage : noAccountMessage)
            return
        }

        func apply(_ snapshot: QuotaSnapshot) {
            storeQuota(.cursor, snapshot: snapshot, source: .api)
            observePrimaryQuota(snapshot, settingsVersion: alertSettingsVersion)
        }

        let result = await CursorQuotaClient.fetch(cookieHeader: session.cookieHeader)
        guard primaryQuotaAlertVersion(for: .cursor) == alertEntryVersion else { return }
        switch result {
        case .success(let snapshot):
            apply(snapshot)
        case .failure(let error):
            // Cursor token 由 Cursor.app 持有。只认 401，只重读一次本地登录态，绝不调用 OAuth refresh。
            let reload = await reloadCredentialAfterRejection(
                error,
                rejectedStatusCodes: [401],
                current: session,
                key: \.accessToken,
                reload: { await self.loadCursor(); return self.cursorAccount }
            )
            guard case .changed(let reloaded) = reload else {
                guard primaryQuotaAlertVersion(for: .cursor) == alertEntryVersion else { return }
                markQuotaFailure(.cursor, error.userMessage, error: error)
                return
            }
            let retryEntryVersion = primaryQuotaAlertVersion(for: .cursor)
            let retry = await CursorQuotaClient.fetch(cookieHeader: reloaded.cookieHeader)
            guard primaryQuotaAlertVersion(for: .cursor) == retryEntryVersion else { return }
            switch retry {
            case .success(let snapshot):
                apply(snapshot)
            case .failure(let retryError):
                markQuotaFailure(.cursor, retryError.userMessage, error: retryError)
            }
        }
    }

    private func loadCommandCodeQuota(reason: QuotaRefreshReason) async {
        guard !SettingsStore.shared.isEffectiveLocalOnly(for: .commandCode) else { return }
        guard beginQuotaRefresh(.commandCode, reason: reason) else { return }
        let alertEntryVersion = primaryQuotaAlertVersion(for: .commandCode)
        let alertSettingsVersion = SettingsStore.shared.quotaAlertRuntimeVersion
        defer { commandCodeRefreshState.inFlight = false }

        guard let session = commandCodeAccount else {
            markQuotaFailure(.commandCode, noAccountMessage)
            return
        }

        func apply(_ response: CommandCodeQuotaClient.FetchResult) {
            if var current = commandCodeAccount {
                current.login = response.accountDetails.login
                current.name = response.accountDetails.name
                current.email = response.accountDetails.email
                current.orgID = response.accountDetails.orgID
                current.planType = response.accountDetails.planType
                current.userID = response.accountDetails.userID
                commandCodeAccount = current
            }
            storeQuota(.commandCode, snapshot: response.snapshot, source: .api)
            observePrimaryQuota(response.snapshot, settingsVersion: alertSettingsVersion)
        }

        let result = await CommandCodeQuotaClient.fetch(accessToken: session.accessToken)
        guard primaryQuotaAlertVersion(for: .commandCode) == alertEntryVersion else { return }
        switch result {
        case .success(let response):
            apply(response)
        case .failure(let error):
            let reload = await reloadCredentialAfterRejection(
                error,
                rejectedStatusCodes: [401, 403],
                current: session,
                key: \.accessToken,
                reload: { await self.loadCommandCode(); return self.commandCodeAccount }
            )
            switch reload {
            case .notRejected:
                markQuotaFailure(.commandCode, error.userMessage, error: error)
            case .unchanged:
                guard primaryQuotaAlertVersion(for: .commandCode) == alertEntryVersion else { return }
                markQuotaFailure(
                    .commandCode,
                    tr("Sign-in is no longer valid — sign in again", "登录已失效,请重新登录"),
                    error: error
                )
            case .changed(let reloaded):
                let retryEntryVersion = primaryQuotaAlertVersion(for: .commandCode)
                let retry = await CommandCodeQuotaClient.fetch(accessToken: reloaded.accessToken)
                guard primaryQuotaAlertVersion(for: .commandCode) == retryEntryVersion else { return }
                switch retry {
                case .success(let response):
                    apply(response)
                case .failure(let retryError):
                    markQuotaFailure(.commandCode, retryError.userMessage, error: retryError)
                }
            }
        }
    }

    private func loadOpenCodeGoQuota(reason: QuotaRefreshReason) async {
        guard !SettingsStore.shared.isEffectiveLocalOnly(for: .opencodeGo) else { return }
        guard beginQuotaRefresh(.opencodeGo, reason: reason) else { return }
        let alertEntryVersion = primaryQuotaAlertVersion(for: .opencodeGo)
        let alertSettingsVersion = SettingsStore.shared.quotaAlertRuntimeVersion
        defer { opencodeGoRefreshState.inFlight = false }

        guard let session = opencodeGoAccount else {
            markQuotaFailure(.opencodeGo, noAccountMessage)
            return
        }

        func apply(_ snapshot: QuotaSnapshot) {
            storeQuota(.opencodeGo, snapshot: snapshot, source: .api)
            observePrimaryQuota(snapshot, settingsVersion: alertSettingsVersion)
        }

        let result = await OpenCodeGoQuotaClient.fetch(apiKey: session.apiKey)
        guard primaryQuotaAlertVersion(for: .opencodeGo) == alertEntryVersion else { return }
        switch result {
        case .success(let snapshot):
            apply(snapshot)
        case .failure(let error):
            // key 可能已在 OpenCode / Pi 里更换，重读一次，变了才用新 key 重试。
            let reload = await reloadCredentialAfterRejection(
                error,
                rejectedStatusCodes: [401, 403],
                current: session,
                key: \.apiKey,
                reload: { await self.loadOpenCodeGo(); return self.opencodeGoAccount }
            )
            switch reload {
            case .notRejected:
                markQuotaFailure(.opencodeGo, error.userMessage, error: error)
            case .unchanged:
                guard primaryQuotaAlertVersion(for: .opencodeGo) == alertEntryVersion else { return }
                markQuotaFailure(.opencodeGo, openCodeGoAuthFailureMessage(error), error: error)
            case .changed(let reloaded):
                let retryEntryVersion = primaryQuotaAlertVersion(for: .opencodeGo)
                let retry = await OpenCodeGoQuotaClient.fetch(apiKey: reloaded.apiKey)
                guard primaryQuotaAlertVersion(for: .opencodeGo) == retryEntryVersion else { return }
                switch retry {
                case .success(let snapshot):
                    apply(snapshot)
                case .failure(let retryError):
                    markQuotaFailure(.opencodeGo, openCodeGoAuthFailureMessage(retryError), error: retryError)
                }
            }
        }
    }

    /// `reloadCredentialAfterRejection` 的结果。
    private enum CredentialReload<Credential> {
        /// 不是凭据被拒（状态码不符，或被代理 / 网关拦截），按普通失败处理。
        case notRejected
        /// 重读后凭据没变或已读不到，不重试。
        case unchanged
        /// 凭据已在原应用里更换，用它重试一次。
        case changed(Credential)
    }

    /// 凭据由其他应用持有的服务（Cursor、Command Code、OpenCode Go）被服务端拒绝后：
    /// 重读一次本地凭据，确实换了才让调用方重试一次；不做 OAuth 续期。
    /// 代理 / 网关返回的 401 / 403 说明请求没到 API，不能据此判断凭据失效，也不重读。
    private func reloadCredentialAfterRejection<Credential, Key: Equatable>(
        _ error: QuotaError,
        rejectedStatusCodes: Set<Int>,
        current: Credential,
        key: (Credential) -> Key,
        reload: () async -> Credential?
    ) async -> CredentialReload<Credential> {
        guard let status = error.httpStatusCode,
              rejectedStatusCodes.contains(status),
              !error.looksLikeInterceptedResponse
        else { return .notRejected }
        let previousKey = key(current)
        guard let reloaded = await reload(), key(reloaded) != previousKey else { return .unchanged }
        return .changed(reloaded)
    }

    /// 403 且响应含 `EntitlementError` 表示 key 有效但没有 Go 订阅（例如只开通了 Zen），
    /// 此时提示「重新登录」没有用。
    private func openCodeGoAuthFailureMessage(_ error: QuotaError) -> String {
        if case .http(403, let body) = error, body.localizedCaseInsensitiveContains("entitlement") {
            return tr("This API key has no OpenCode Go subscription", "该 API Key 没有 OpenCode Go 订阅")
        }
        return error.userMessage
    }

    /// Cursor 用量接口同样使用 Cursor.app 的只读登录态。401 时只重读一次 SQLite，
    /// 且 token 必须实际变化才重试；不调用 OAuth refresh，也不影响已成功的额度快照。
    ///
    /// `snapshot` 只用来推首次拉取的起点，允许为 nil：额度失败时用量仍要刷新，
    /// 此时退化成"最近三天"窗口。
    private func refreshCursorRemoteUsage(snapshot: QuotaSnapshot?) async {
        guard SettingsStore.shared.isUsageServiceVisible(.cursor) else { return }
        guard let session = cursorAccount else { return }
        let billingWindow = snapshot?.billingCycleWindow
        let initial = await usageService.refreshCursorRemoteUsage(
            session: session,
            billingWindow: billingWindow
        )
        guard initial?.httpStatusCode == 401, SettingsStore.shared.isUsageServiceVisible(.cursor) else { return }

        let previousToken = session.accessToken
        await loadCursor()
        guard SettingsStore.shared.isUsageServiceVisible(.cursor),
              let reloaded = cursorAccount, reloaded.accessToken != previousToken else { return }
        _ = await usageService.refreshCursorRemoteUsage(
            session: reloaded,
            billingWindow: session.belongsToSameAccount(as: reloaded) ? billingWindow : nil
        )
    }

    /// 统计页选中 Cursor 尚未缓存的有限日期范围时按月补拉。仅重读当前 Cursor.app
    /// 登录态来处理 401，不触发 OAuth 刷新，也不影响已成功的额度快照。
    func loadCursorUsageHistory(for range: Range<Date>) async {
        guard SettingsStore.shared.isUsageServiceVisible(.cursor) else { return }
        guard beginStateOperation() else { return }
        defer { activeStateOperations -= 1 }
        guard let session = cursorAccount else { return }
        let initial = await usageService.loadCursorRemoteUsageHistory(session: session, range: range)
        guard initial?.httpStatusCode == 401, SettingsStore.shared.isUsageServiceVisible(.cursor) else { return }

        let previousToken = session.accessToken
        await loadCursor()
        guard SettingsStore.shared.isUsageServiceVisible(.cursor),
              let reloaded = cursorAccount, reloaded.accessToken != previousToken else { return }
        _ = await usageService.loadCursorRemoteUsageHistory(session: reloaded, range: range)
    }

    // MARK: - 主服务额度刷新状态机
    //
    // 六个主服务共用。各服务真正不同的行为集中在 `QuotaRefreshPolicy`（最短间隔、成功后是否清退避）
    // 和 `quotaCacheAccountID(for:)`、`storeQuota` 里的历史 / 周期分支；导入的 Codex 账号状态按
    // account.id 另存，仍用自己的 begin / store / markFailure，只共用 `QuotaRefreshGate` 的判断。

    private func beginQuotaRefresh(_ app: QuotaApp, reason: QuotaRefreshReason) -> Bool {
        guard !isPreparingForTermination else { return false }
        let now = Date()
        switch QuotaRefreshGate.decide(
            state: refreshState(for: app),
            reason: reason,
            now: now,
            minSuccessInterval: QuotaRefreshPolicy.minSuccessInterval(for: app)
        ) {
        case .skip:
            return false
        case .backingOff(let until):
            markQuotaFailure(app, backoffMessage(until: until))
            return false
        case .start:
            updatePrimaryState(app) { state in
                state.refresh.inFlight = true
                state.refresh.lastAttemptAt = now
            }
            return true
        }
    }

    private func resetPrimaryQuotaRefreshState(_ app: QuotaApp) {
        updatePrimaryState(app) { state in
            // 在途请求仍持有刷新槽，直到它结束并释放；切号后结果由各调用方校验。
            let inFlight = state.refresh.inFlight
            state.refresh = QuotaRefreshState()
            state.refresh.inFlight = inFlight
        }
    }

    private func cachedQuotaBelongsToAnotherAccount(_ app: QuotaApp, accountKey: String) -> Bool {
        guard let cached = nonEmpty(quotaCache.providers[app]?.accountID) else { return false }
        if cached == QuotaHistoryAccountKey.codexPrimary(accountId: nil)
            || cached == QuotaHistoryAccountKey.claudePrimary(email: nil) { return false }
        return cached != accountKey
    }

    private func storeQuota(_ app: QuotaApp, snapshot: QuotaSnapshot, source: QuotaSnapshotSource) {
        guard source != .manual else { return }
        let updatedAt = Date()
        let mergedSnapshot = snapshot.preservingFutureResetDates(from: primaryQuotaStates[app]?.snapshot, now: updatedAt)
        updatePrimaryState(app) { state in
            state.snapshot = mergedSnapshot
            state.source = source
            state.error = nil
            state.refresh.lastSuccessAt = updatedAt
            state.refresh.lastError = nil
            state.refresh.lastErrorIsNetwork = false
            state.refresh.consecutiveFailures = 0
            state.refresh.failureCooldownUntil = nil
            if QuotaRefreshPolicy.clearsBackoffOnSuccess(app, source: source) {
                state.refresh.backoffUntil = nil
            }
            state.refresh.source = source
        }
        let accountID = quotaCacheAccountID(for: app)
        quotaCache.providers[app] = QuotaCacheRecord(
            snapshot: mergedSnapshot,
            source: source,
            updatedAt: updatedAt,
            accountID: accountID,
            resetCredits: primaryQuotaStates[app]?.resetCredits
        )
        saveQuotaCache()
        // 额度历史与周期记录都只记 Codex、Claude、Antigravity（周期只取 Gemini 共享池）。
        switch app {
        case .codex:
            recordCodexQuotaHistory(snapshot: mergedSnapshot, sampledAt: updatedAt)
        case .claude:
            recordClaudeQuotaHistory(snapshot: mergedSnapshot, sampledAt: updatedAt)
        case .antigravity:
            recordAntigravityQuotaHistory(snapshot: mergedSnapshot, sampledAt: updatedAt)
            usageService.refreshAntigravityTodayCost()
        case .cursor, .commandCode, .opencodeGo:
            break
        }
        let cycleApp: UsageApp?
        let cycleAccountKey: String?
        switch app {
        case .codex:
            cycleApp = .codex
            cycleAccountKey = accountID
        case .claude:
            cycleApp = .claude
            cycleAccountKey = accountID
        case .antigravity:
            // 缓存账号绑定存的是邮箱，周期账号键与额度历史一致。
            cycleApp = .antigravity
            cycleAccountKey = antigravityAccount == nil
                ? nil
                : QuotaHistoryAccountKey.antigravityPrimary(email: antigravityAccount?.email)
        case .cursor, .commandCode, .opencodeGo:
            cycleApp = nil
            cycleAccountKey = nil
        }
        if let cycleApp, let cycleAccountKey {
            recordQuotaCycles(
                accountKey: cycleAccountKey,
                app: cycleApp,
                snapshot: mergedSnapshot,
                source: source,
                sampledAt: updatedAt
            )
        }
    }

    /// 写入额度缓存的账号绑定。Codex / Claude 用周期账号键（同时用于周期记录），
    /// 其余服务用各自能核对账号的字段；启动和换号时据此判断缓存是否属于当前账号。
    private func quotaCacheAccountID(for app: QuotaApp) -> String? {
        switch app {
        case .codex:
            return QuotaHistoryAccountKey.codexPrimary(accountId: codexAccount?.accountId)
        case .claude:
            return QuotaHistoryAccountKey.claudePrimary(
                email: claudeAccount?.email,
                accountUuid: claudeAccount?.accountUuid
            )
        case .antigravity:
            return antigravityAccount?.email
        case .cursor:
            return cursorAccount?.userID
        case .commandCode:
            return commandCodeAccount?.accountKey
        case .opencodeGo:
            return opencodeGoAccount?.accountKey
        }
    }

    /// 取数失败：保留已有快照，只记错误；429 进入退避。
    private func markQuotaFailure(_ app: QuotaApp, _ message: String, error: QuotaError? = nil) {
        if let error, error.isRateLimited {
            AppLog.warn(
                .quota,
                "\(app.rawValue) rate limited (429), backing off \(Int(rateLimitBackoff))s: \(Redact.message(error.description))"
            )
        }
        updatePrimaryState(app) { state in
            state.error = message
            state.refresh.lastError = message
            state.refresh.lastErrorIsNetwork = error?.isNetworkFailure == true
            if error?.isRateLimited == true {
                state.refresh.backoffUntil = Date().addingTimeInterval(rateLimitBackoff)
            } else if error != nil {
                // 只统计真实发出过请求的失败；退避提示、未登录等不带 error 的调用不计数。
                state.refresh.consecutiveFailures += 1
                state.refresh.failureCooldownUntil = QuotaRefreshPolicy.failureCooldown(
                    for: app, consecutiveFailures: state.refresh.consecutiveFailures
                ).map { Date().addingTimeInterval($0) }
            }
        }
    }

    private func backoffMessage(until: Date) -> String {
        let remaining = relativeAge(until: until)
        // 不说"限流":那是服务端视角的词。用户看到的事实是请求太频繁、正在等。
        return tr(
            "Too many requests · retrying in \(remaining)",
            "请求过于频繁 · \(remaining) 后重试"
        )
    }

    /// 未检测到该服务的本地登录态。凭据加载的具体技术原因(文件缺失 / JSON 损坏 /
    /// 钥匙串不可用)留在 `xxxError` 与日志里,设置页才展开,Popover 只说结论。
    /// 说"未找到登录信息"而不是"未登录":用户可能确实在那个 CLI 里登录过,
    /// 只是 cc-bar 这边读不到,前者才是准确的描述。
    private var noAccountMessage: String {
        tr("No sign-in found", "未找到登录信息")
    }

    /// Cursor 登录态已加密、还没授权读取钥匙串。登录信息其实在，只差授权，
    /// 不能说成"未找到登录信息"。
    private var cursorKeychainAccessMessage: String {
        tr(
            "Not allowed to read Cursor's sign-in — authorize in Settings → Agents & Accounts",
            "未授权读取 Cursor 登录，请到「设置 → Agent 与账号」授权"
        )
    }

    /// 整机凭据状态快照,凭据加载后记一次。
    ///
    /// 邮箱 / account_id / userID 一律折成 `acct#xxxxxxxx`(见 `Redact.account`):这份日志
    /// 用户会导出发给开发者,不能带明文 PII。token 任何形态都不写,只写 `hasAccess` /
    /// `hasRefresh` 布尔值——它们足以区分"没读到凭据"和"读到了但拉取失败"。
    private func logCredentialSummary() {
        if let c = codexAccount {
            AppLog.info(.credentials, """
                codex account=\(Redact.account(c.email)) id=\(Redact.account(c.accountId)) \
                plan=\(c.planType ?? "—") expiredGuess=\(c.expiredGuess) \
                hasAccess=\(c.accessToken != nil) hasRefresh=\(c.refreshToken != nil)
                """)
        } else {
            AppLog.info(.credentials, "codex not loaded: \(Redact.message(codexError))")
        }
        if let c = claudeAccount {
            AppLog.info(.credentials, """
                claude source=\(c.source.rawValue) account=\(Redact.account(c.email)) \
                plan=\(c.subscriptionType ?? "—") expiresAt=\(logStamp(c.expiresAt)) \
                expiredGuess=\(c.expiredGuess) hasAccess=\(c.accessToken != nil)
                """)
        } else {
            AppLog.info(.credentials, "claude not loaded: \(Redact.message(claudeError))")
        }
        if let c = antigravityAccount {
            AppLog.info(.credentials, """
                antigravity account=\(Redact.account(c.email)) plan=\(c.planType ?? "—") \
                expiry=\(logStamp(c.expiryDate)) hasAccess=\(c.accessToken != nil)
                """)
        } else {
            AppLog.info(.credentials, "antigravity not loaded: \(Redact.message(antigravityError))")
        }
        if let c = cursorAccount {
            AppLog.info(.credentials, """
                cursor account=\(Redact.account(c.email)) id=\(Redact.account(c.userID)) \
                expiresAt=\(logStamp(c.expiresAt)) hasAccess=true
                """)
        } else {
            AppLog.info(.credentials, "cursor not loaded: \(Redact.message(cursorError))")
        }
        if let c = commandCodeAccount {
            AppLog.info(.credentials, """
                command code account=\(Redact.account(c.login)) source=\(c.source.displayName) \
                plan=\(c.planType ?? "—")
                """)
        } else {
            AppLog.info(.credentials, "command code not loaded: \(Redact.message(commandCodeError))")
        }
        if let c = opencodeGoAccount {
            AppLog.info(.credentials, "opencode go source=\(c.source.rawValue)")
        } else {
            AppLog.info(.credentials, "opencode go not loaded: \(Redact.message(opencodeGoError))")
        }
    }

    /// 上一轮已写进日志的额度行，key 见 `logQuotaSummary` 里的分配。
    /// 稳态下额度几小时不变，逐轮重记同样的内容只会把真正的错误埋进几千行噪声里，
    /// 也白白唤醒磁盘；因此只有内容变化才写。
    private var lastQuotaLogLines: [String: String] = [:]
    /// 上一次无条件全量记录的时刻。没有它，长期无变化时日志会完全静默，
    /// 开发者分不清"一切正常"和"采样早就停了"。
    private var lastQuotaLogHeartbeatAt: Date?
    private static let quotaLogHeartbeatInterval: TimeInterval = 60 * 60

    /// 整机额度状态快照,每轮额度刷新后评估一次。全部是聚合数值与失败原因,不含账号标识。
    ///
    /// 两条约束：
    /// - **未启用的 Provider 不记失败行**。没开 Cursor 却每轮记一条 `cursor fetch failed`,
    ///   既是噪声也会误导开发者以为真的有故障。
    /// - **内容不变就不写**,只在变化、出错或到达心跳间隔时落盘。
    private func logQuotaSummary() {
        let settings = SettingsStore.shared
        var lines: [(key: String, level: AppLogLevel, text: String)] = []

        if settings.isQuotaActive(for: .codex) {
            if let q = codexQuota {
                lines.append((
                    "codex", .info,
                    "codex source=\(codexQuotaSource?.rawValue ?? "—") plan=\(q.planType ?? "—") \(format(q))"
                ))
            } else {
                lines.append(("codex", .warn, "codex fetch failed: \(Redact.message(codexQuotaError))"))
            }
        }
        if settings.isQuotaActive(for: .claude) {
            if let q = claudeQuota {
                lines.append((
                    "claude", .info,
                    "claude source=\(claudeQuotaSource?.rawValue ?? "—") \(format(q))"
                ))
                for limit in q.modelLimits {
                    lines.append((
                        "claude.model.\(limit.id)", .info,
                        "claude model \(limit.displayName ?? limit.id)=\(format(window: limit.window))"
                    ))
                }
            } else {
                lines.append(("claude", .warn, "claude fetch failed: \(Redact.message(claudeQuotaError))"))
            }
        }
        if settings.isQuotaActive(for: .antigravity) {
            if let q = antigravityQuota {
                var extra = ""
                if let gw = q.geminiWindow { extra += " GM=\(format(window: gw))" }
                if let gw = q.geminiWeekly { extra += " GW=\(format(window: gw))" }
                lines.append((
                    "antigravity", .info,
                    "antigravity source=\(antigravityQuotaSource?.rawValue ?? "—") plan=\(q.planType ?? "—") \(format(q))\(extra)"
                ))
                let isBackingOff = antigravityRefreshState.backoffUntil.map { $0 > Date() } ?? false
                if !isBackingOff, let err = antigravityQuotaError ?? antigravityError {
                    lines.append((
                        "antigravity.error", .warn,
                        "antigravity refresh error: \(Redact.message(err))"
                    ))
                }
            } else {
                lines.append((
                    "antigravity", .warn,
                    "antigravity fetch failed: \(Redact.message(antigravityQuotaError ?? antigravityError))"
                ))
            }
        }
        if settings.isQuotaActive(for: .cursor) {
            if let q = cursorQuota {
                lines.append((
                    "cursor", .info,
                    "cursor source=\(cursorQuotaSource?.rawValue ?? "—") plan=\(q.planType ?? "—") \(format(q))"
                ))
            } else {
                lines.append((
                    "cursor", .warn,
                    "cursor fetch failed: \(Redact.message(cursorQuotaError ?? cursorError))"
                ))
            }
        }
        if settings.isQuotaActive(for: .commandCode) {
            if let q = commandCodeQuota {
                lines.append((
                    "commandCode", .info,
                    "command code source=\(commandCodeQuotaSource?.rawValue ?? "—") plan=\(q.planType ?? "—") \(format(q))"
                ))
            } else {
                lines.append((
                    "commandCode", .warn,
                    "command code fetch failed: \(Redact.message(commandCodeQuotaError ?? commandCodeError))"
                ))
            }
        }
        if settings.isQuotaActive(for: .opencodeGo) {
            if let q = opencodeGoQuota {
                lines.append((
                    "opencodeGo", .info,
                    "opencode go source=\(opencodeGoQuotaSource?.rawValue ?? "—") \(format(q))"
                ))
            } else {
                lines.append((
                    "opencodeGo", .warn,
                    "opencode go fetch failed: \(Redact.message(opencodeGoQuotaError ?? opencodeGoError))"
                ))
            }
        }
        // 远端用量和额度是两个独立接口，失败原因必须单独可见，
        // 否则统计页只剩一句"暂不可用"，无法区分未登录和拉取失败。
        if settings.isUsageServiceVisible(.cursor) {
            if let error = usageService.cursorRemoteUsageError {
                lines.append((
                    "cursor.usage", .warn,
                    "cursor remote usage fetch failed: \(Redact.message(error))"
                ))
            } else {
                lines.append((
                    "cursor.usage", .info,
                    "cursor remote usage covers \(usageService.cursorUsageCoveredDayRanges.count) day range(s)"
                ))
            }
        }

        let now = Date()
        let heartbeatDue = lastQuotaLogHeartbeatAt
            .map { now.timeIntervalSince($0) >= Self.quotaLogHeartbeatInterval } ?? true
        var written: [String: String] = [:]
        for line in lines {
            written[line.key] = line.text
            if !heartbeatDue, lastQuotaLogLines[line.key] == line.text { continue }
            AppLog.log(line.level, .quota, line.text)
        }
        lastQuotaLogLines = written
        if heartbeatDue { lastQuotaLogHeartbeatAt = now }
    }

    /// 日志与诊断摘要里的绝对时间戳,与日志行时间戳同一格式。
    private func logStamp(_ date: Date?) -> String {
        guard let date else { return "—" }
        return AppLog.timestamp(date)
    }

    private func format(_ q: QuotaSnapshot) -> String {
        let parts = [
            q.primaryLimit.map { "primary[\($0.kind.rawValue)]=\(format(window: $0.window))" },
            q.secondaryLimit.map { "secondary[\($0.kind.rawValue)]=\(format(window: $0.window))" },
            q.isUnlimited == true ? "unlimited" : nil,
        ].compactMap { $0 } + q.auxiliaryLimits.map {
            "auxiliary[\($0.id)]=\(format(window: $0.window))"
        }
        return parts.joined(separator: " ")
    }

    /// 日志用的窗口描述。重置时间写**绝对时间戳**而不是"还剩几分钟"：相对值每轮都在变，
    /// 会让 `logQuotaSummary` 的按内容去重彻底失效；绝对时间也更容易和用户说的
    /// "大概几点出的问题"对上。
    private func format(window w: QuotaWindow) -> String {
        let pct = String(format: "%.1f%% left", w.remainingPercent)
        if w.isCappedByWeeklyLimit == true {
            return "\(pct) (weekly cap)"
        }
        return "\(pct) (resets \(logStamp(w.resetsAt)))"
    }

    private func relativeAge(from date: Date) -> String {
        let seconds = max(0, Int(Date().timeIntervalSince(date)))
        if seconds < 60 { return "\(seconds)s" }
        let minutes = seconds / 60
        if minutes < 60 { return "\(minutes)m" }
        return "\(minutes / 60)h"
    }

    private func relativeAge(until date: Date) -> String {
        let seconds = max(0, Int(date.timeIntervalSince(Date())))
        if seconds < 60 { return "\(seconds)s" }
        let minutes = seconds / 60
        if minutes < 60 { return "\(minutes)m" }
        return "\(minutes / 60)h"
    }

    private func shortError(_ error: String) -> String {
        let oneLine = error.replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if oneLine.count <= 120 { return oneLine }
        return String(oneLine.prefix(117)) + "..."
    }
}
