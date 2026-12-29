import SwiftUI

// MARK: - Services Section View

struct SettingsServicesView: View {
    @Environment(AppState.self) private var appState
    let settings: SettingsStore
    let highlightedSection: String?
    let onOpenDisplaySettings: () -> Void
    let onOpenAlertsSettings: () -> Void
    let onShowCodexResetCredits: () -> Void
    let onShowCommandCodeSheet: () -> Void
    let onShowOpenCodeGoSheet: () -> Void

    @State private var showUndetected = true

    var body: some View {
        let entries = serviceEntries(settings: settings)
        let inUse = entries.filter(\.isDetected)
        let others = entries.filter { !$0.isDetected }
        let enabledCount = inUse.filter(\.isActive).count

        VStack(alignment: .leading, spacing: SettingsLayout.sectionSpacing) {
            SettingsPageHeader(category: .services) {
                Text(tr("\(enabledCount) of \(inUse.count) active", "已启用 \(enabledCount) / \(inUse.count)"))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }

            localOnlyModeCard(settings: settings)
                .id("services-local-only")

            // 已检测 Agent 分组
            ServiceListCard(
                title: tr("Detected on this Mac", "正在使用"),
                subtitle: tr("Drag rows to reorder", "拖动行可调整显示顺序"),
                count: inUse.count,
                isHighlighted: highlightedSection == "services-detected",
                showColumnHeader: !inUse.isEmpty
            ) {
                if inUse.isEmpty {
                    emptyDetectedState
                } else {
                    serviceRows(inUse)
                }
            }
            .id("services-detected")

            // 未检测服务分组（可折叠）
            if !others.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(alignment: .center, spacing: 8) {
                        Button {
                            withAnimation(.easeInOut(duration: 0.18)) {
                                showUndetected.toggle()
                            }
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: showUndetected ? "chevron.down" : "chevron.right")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 10)
                                Text(tr("Not Detected", "未检测到"))
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(.primary.opacity(0.9))
                                    .kerning(-0.1)
                                Text("\(others.count)")
                                    .font(.system(size: 11))
                                    .monospacedDigit()
                                    .foregroundStyle(.tertiary)
                                Text("· \(tr("Moves up automatically after sign-in or usage", "登录或使用后自动移至上方"))")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .focusEffectDisabled()
                        .pointingHandCursor()

                        Spacer()
                    }
                    .padding(.horizontal, SettingsLayout.cardHorizontalPadding)
                    .padding(.bottom, showUndetected ? 8 : 0)

                    if showUndetected {
                        VStack(spacing: 0) {
                            serviceRows(others)
                        }
                        .ccPanel(cornerRadius: 12)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                }
            }
        }
    }

    private var emptyDetectedState: some View {
        VStack(spacing: 8) {
            Image(systemName: "magnifyingglass.circle")
                .font(.system(size: 24))
                .foregroundStyle(.tertiary)
            Text(tr("No agents detected on this Mac yet", "暂未在这台 Mac 上检测到 Agent"))
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.secondary)
            Text(tr("Sign in to Codex, Claude Code, Cursor or Antigravity, or start a session in Pi / OpenCode / DSH.",
                    "登录 Codex、Claude Code、Cursor 或 Antigravity，或在 Pi / OpenCode / DSH 中开始对话后会自动显示。"))
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 28)
        .padding(.horizontal, 16)
    }

    // MARK: - Rows & Reorder

    @ViewBuilder
    private func serviceRows(_ entries: [ServiceEntry]) -> some View {
        let byID = Dictionary(entries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        ReorderableStack(
            ids: entries.map(\.id),
            movableCount: entries.count,
            dividerLeading: ServiceRowMetrics.textLeading,
            onMove: commitServiceMove
        ) { id, reorder in
            if let entry = byID[id] {
                serviceBlock(entry, reorder: reorder)
            }
        }
    }

    private func orderItem(of id: ServiceEntry.ID) -> ServiceOrderItem {
        switch id {
        case .quota(let app): return .quota(app)
        case .usage(let app): return .usage(app)
        }
    }

    private func commitServiceMove(_ moved: ServiceEntry.ID, _ newOrder: [ServiceEntry.ID]) {
        let items = newOrder.map(orderItem(of:))
        let source = orderItem(of: moved)
        guard let index = items.firstIndex(of: source) else { return }
        if index + 1 < items.count {
            SettingsStore.shared.moveService(source, before: items[index + 1])
        } else if index > 0 {
            SettingsStore.shared.moveService(source, after: items[index - 1])
        }
    }

    @ViewBuilder
    private func serviceBlock(
        _ entry: ServiceEntry,
        reorder: ReorderRowState
    ) -> some View {
        VStack(spacing: 0) {
            ServiceRowView(
                entry: entry,
                floatingHUDGloballyEnabled: settings.floatingEnabled,
                alertsGloballyEnabled: settings.quotaAlertsEnabled,
                isReorderLifted: reorder.isLifted,
                onOpenDisplaySettings: onOpenDisplaySettings,
                onOpenAlertsSettings: onOpenAlertsSettings
            )
            .reorderDragSource(reorder)

            if entry.id == .quota(.codex), !settings.isEffectiveLocalOnly(for: .codex) {
                ImportedCodexAccountsView()
            }
        }
    }

    // MARK: - Local-Only Mode Card

    private func localOnlyModeCard(settings: SettingsStore) -> some View {
        let isOn = settings.localOnlyMode
        let isHighlighted = highlightedSection == "services-local-only"

        return HStack(alignment: .center, spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                    .fill(isOn ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.055))
                Image(systemName: isOn ? "lock.shield.fill" : "lock.shield")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(isOn ? Color.accentColor : Color.secondary)
            }
            .frame(width: 34, height: 34)

            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(tr("Local-only mode", "纯本地模式"))
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.primary)
                    if isOn {
                        Text(tr("Active", "已开启"))
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(Color.accentColor)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(Capsule().fill(Color.accentColor.opacity(0.12)))
                    }
                }
                Text(
                    isOn
                        ? tr(
                            "No automatic credential reads, quota queries, remote usage, or status checks. Only local conversation logs are scanned; your saved display preferences are kept. Manual update and price catalog actions still use the network.",
                            "不会自动读取账号凭据、查询在线额度、拉取远程用量或服务状态，仅扫描本机对话记录；原有显示偏好已保留，关闭后自动恢复。手动检查更新和更新价格目录仍会联网。"
                        )
                        : tr(
                            "Pause all online quota checks, account credential reads, remote usage, and status polling across every agent, and scan local conversation logs only.",
                            "一键暂停所有 Agent 的在线额度查询、账号凭据读取、远程用量与服务状态轮询，仅扫描本机对话记录。"
                        )
                )
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Toggle(tr("Local-only mode", "纯本地模式"), isOn: localOnlyModeBinding(settings: settings))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .tint(.accentColor)
                .fixedSize()
        }
        .padding(.horizontal, SettingsLayout.cardHorizontalPadding)
        .padding(.vertical, 12)
        .ccPanel(cornerRadius: 12)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(
                    isHighlighted ? Color.accentColor.opacity(0.65) : (isOn ? Color.accentColor.opacity(0.28) : Color.clear),
                    lineWidth: isHighlighted ? 1.5 : 1
                )
                .animation(.easeInOut(duration: 0.25), value: isHighlighted)
        )
    }

    // MARK: - Bindings

    private func localOnlyModeBinding(settings: SettingsStore) -> Binding<Bool> {
        Binding(
            get: { settings.localOnlyMode },
            set: { newValue in
                let previousActive = Dictionary(
                    uniqueKeysWithValues: QuotaApp.allCases.map { ($0, settings.isQuotaActive(for: $0)) }
                )
                settings.localOnlyMode = newValue
                appState.handleLocalOnlyModeChange(previousActive: previousActive)
                usageSettingsDidChange(.cursor, quotaRefreshHandled: settings.isQuotaActive(for: .cursor))
            }
        )
    }

    private func localOnlyBinding(for app: QuotaApp, settings: SettingsStore) -> Binding<Bool> {
        Binding(
            get: { settings.isProviderLocalOnly(app) },
            set: { newValue in
                let previousActive = Dictionary(
                    uniqueKeysWithValues: QuotaApp.allCases.map { ($0, settings.isQuotaActive(for: $0)) }
                )
                settings.setProviderLocalOnly(newValue, for: app)
                appState.handleLocalOnlyModeChange(previousActive: previousActive)
            }
        )
    }

    /// 额度服务的总开关：同时决定在线额度和「统计页」用量是否生效。
    private func serviceEnabledBinding(for app: QuotaApp, settings: SettingsStore) -> Binding<Bool> {
        Binding(
            get: { settings.isProviderEnabled(app) },
            set: { newValue in
                let wasActive = settings.isQuotaActive(for: app)
                settings.setProviderEnabled(newValue, for: app)
                FloatingPanelController.shared.sync()
                appState.handleQuotaActivityChange(for: app, wasActive: wasActive)
                if let usageApp = app.usageApp {
                    usageSettingsDidChange(usageApp, quotaRefreshHandled: settings.isQuotaActive(for: app))
                }
            }
        )
    }

    /// 用量生效状态变化后通知采集：本机服务续扫或停扫；Cursor 打开时拉一次远端用量
    /// （额度同时变为活跃时 `handleQuotaActivityChange` 已经刷新过，不重复）。
    private func usageSettingsDidChange(_ usageApp: UsageApp, quotaRefreshHandled: Bool = false) {
        let enabled = settings.isUsageServiceVisible(usageApp)
        if usageApp == .cursor {
            if enabled, !quotaRefreshHandled { Task { await appState.refreshQuotas(reason: .userInitiated) } }
        } else {
            Task { await appState.usageService.localUsageSettingsDidChange(app: usageApp, enabled: enabled) }
        }
    }

    private func menuBarBinding(for app: QuotaApp, settings: SettingsStore) -> Binding<Bool> {
        Binding(
            get: { settings.isProviderShownInMenuBar(app) },
            set: { newValue in
                let wasActive = settings.isQuotaActive(for: app)
                settings.setProviderShownInMenuBar(newValue, for: app)
                appState.handleQuotaActivityChange(for: app, wasActive: wasActive)
            }
        )
    }

    private func popoverBinding(for app: QuotaApp, settings: SettingsStore) -> Binding<Bool> {
        Binding(
            get: { settings.isProviderShownInPopover(app) },
            set: { newValue in
                let wasActive = settings.isQuotaActive(for: app)
                settings.setProviderShownInPopover(newValue, for: app)
                appState.handleQuotaActivityChange(for: app, wasActive: wasActive)
            }
        )
    }

    private func floatingBinding(for app: QuotaApp, settings: SettingsStore) -> Binding<Bool> {
        Binding(
            get: { settings.isProviderShownInFloatingHUD(app) },
            set: { newValue in
                let wasActive = settings.isQuotaActive(for: app)
                settings.setProviderShownInFloatingHUD(newValue, for: app)
                FloatingPanelController.shared.sync()
                appState.handleQuotaActivityChange(for: app, wasActive: wasActive)
            }
        )
    }

    private func quotaPageBinding(for app: QuotaApp, settings: SettingsStore) -> Binding<Bool> {
        Binding(
            get: { settings.isProviderShownInQuotaPage(app) },
            set: { newValue in
                let wasActive = settings.isQuotaActive(for: app)
                settings.setProviderShownInQuotaPage(newValue, for: app)
                appState.handleQuotaActivityChange(for: app, wasActive: wasActive)
            }
        )
    }

    private func alertBinding(for app: QuotaApp, settings: SettingsStore) -> Binding<Bool> {
        Binding(
            get: { settings.isQuotaAlertEnabled(for: app) },
            set: { newValue in
                settings.setQuotaAlertEnabled(newValue, for: app)
                if !newValue {
                    appState.quotaNotifications.removeNotifications(
                        accountKey: QuotaAlertIdentity.digest(["primary:\(app.rawValue)"])
                    )
                }
            }
        )
    }

    /// 「统计页」展示位；对只有用量的服务（Pi / OpenCode / DSH）就是总开关。
    private func statsBinding(for usageApp: UsageApp, settings: SettingsStore) -> Binding<Bool> {
        Binding(
            get: { settings.isUsageShownInStats(usageApp) },
            set: { shown in
                settings.setUsageShownInStats(shown, for: usageApp)
                usageSettingsDidChange(usageApp)
            }
        )
    }

    // MARK: - Service Entry Construction

    private func accountInfo(for app: QuotaApp) -> (email: String?, plan: String?, signedIn: Bool) {
        switch app {
        case .codex:
            return (appState.codexAccount?.email, appState.codexPlanName, appState.codexAccount != nil)
        case .claude:
            return (appState.claudeDisplayEmail, appState.claudePlanName, appState.claudeAccount != nil)
        case .antigravity:
            return (
                appState.antigravityAccount?.email,
                (appState.antigravityAccount?.planType ?? appState.antigravityQuota?.planType)?.capitalized,
                appState.antigravityAccount != nil
            )
        case .cursor:
            return (appState.cursorAccount?.email, appState.cursorQuota?.planType, appState.cursorAccount != nil)
        case .commandCode:
            return (appState.commandCodeAccount?.email, nil, appState.commandCodeAccount != nil)
        case .opencodeGo:
            return (nil, nil, appState.opencodeGoAccount != nil)
        }
    }

    private func localRecordState(for app: UsageApp) -> LocalRecordState {
        let fileManager = FileManager.default
        let home = fileManager.homeDirectoryForCurrentUser
        func exists(_ path: String) -> Bool {
            fileManager.fileExists(atPath: home.appendingPathComponent(path).path)
        }
        func directoryExists(_ path: String) -> Bool {
            var isDirectory: ObjCBool = false
            return fileManager.fileExists(atPath: home.appendingPathComponent(path).path, isDirectory: &isDirectory)
                && isDirectory.boolValue
        }

        let hasRecords: Bool
        let installed: Bool
        switch app {
        case .codex:
            hasRecords = exists(".codex/sessions") || exists(".codex/archived_sessions")
            installed = exists(".codex")
        case .claude:
            hasRecords = exists(".claude/projects")
            installed = exists(".claude")
        case .pi:
            hasRecords = exists(".pi/agent/sessions")
            installed = exists(".pi")
        case .opencode:
            hasRecords = exists(".local/share/opencode/opencode.db")
            installed = exists(".config/opencode") || exists(".local/share/opencode")
        case .dsh:
            hasRecords = directoryExists(".dsh/sessions") || directoryExists(".ds-bot/sessions")
            installed = exists(".dsh") || exists(".ds-bot")
        case .antigravity:
            let expanded = AntigravityScanner.expandedRoots(AntigravityScanner.defaultRoots())
            hasRecords = expanded.contains {
                var isDir: ObjCBool = false
                return fileManager.fileExists(atPath: $0.appendingPathComponent("conversations").path, isDirectory: &isDir)
                    && isDir.boolValue
            }
            installed = expanded.contains { fileManager.fileExists(atPath: $0.path) }
        case .cursor:
            return .missing
        }
        if hasRecords { return .found }
        return installed ? .installedOnly : .missing
    }

    private func serviceEntries(settings: SettingsStore) -> [ServiceEntry] {
        let providers = Dictionary(uniqueKeysWithValues: settings.orderedProviders.map { ($0.app, $0) })
        return settings.orderedServices.compactMap { item -> ServiceEntry? in
            switch item {
            case .quota(let app): return providers[app].map { quotaServiceEntry($0, settings: settings) }
            case .usage(let app): return localUsageServiceEntry(app, settings: settings)
            }
        }
    }

    private func quotaServiceEntry(_ provider: QuotaProviderDescriptor, settings: SettingsStore) -> ServiceEntry {
        let app = provider.app
        let info = accountInfo(for: app)
        let email = PrivacyDisplay.isEnabled ? nil : info.email
        let plan = info.plan.flatMap { $0.isEmpty ? nil : $0 }

        let supportsLocalOnly = settings.supportsLocalOnlyMode(app)
        let globalLocalOnly = settings.localOnlyMode
        let effectiveLocalOnly = supportsLocalOnly && settings.isEffectiveLocalOnly(for: app)
        let isOnlineOnlyPaused = globalLocalOnly && !supportsLocalOnly

        var sourceLines: [String] = effectiveLocalOnly
            ? [tr(
                "Local-only mode is on: account sign-in is not read, and no online quota or status requests are sent for this service.",
                "已开启纯本地模式：不会读取账号登录状态，也不会向该服务发送任何在线额度或状态请求。"
            )]
            : [quotaSourceHelp(for: app)]
        let claudeDesktopDenied = !effectiveLocalOnly && app == .claude && appState.claudeDesktopAccessDenied
        let authorizeClaudeDesktop = ServiceAction(title: tr("Authorize…", "授权…")) {
            appState.authorizeClaudeDesktopAccess()
        }
        let cursorKeychainRequired = !isOnlineOnlyPaused && app == .cursor && appState.cursorKeychainAccessRequired
        var isDetected: Bool
        switch app {
        case .codex, .claude:
            let records = localRecordState(for: app == .codex ? .codex : .claude)
            sourceLines.append(app == .codex
                ? tr("Usage: reads conversation records in ~/.codex/sessions and calculates tokens and cost on this Mac.",
                     "用量：读取 ~/.codex/sessions 中的对话记录，在本机计算 Token 和费用。")
                : tr("Usage: reads conversation records in ~/.claude/projects and calculates tokens and cost on this Mac.",
                     "用量：读取 ~/.claude/projects 中的对话记录，在本机计算 Token 和费用。"))
            isDetected = info.signedIn
                || records != .missing
                || (!effectiveLocalOnly && app == .codex && !appState.importedCodexAccounts.isEmpty)
        case .cursor:
            sourceLines.append(tr("Usage: fetches usage records from your Cursor account online.",
                                  "用量：联网读取 Cursor 账号的用量记录。"))
            isDetected = info.signedIn || cursorKeychainRequired
        case .antigravity:
            sourceLines.append(tr(
                "Usage: reads conversation records of the Antigravity app, IDE and CLI in ~/.gemini and calculates tokens and cost on this Mac. Model names in the app's records are partly inferred, so costs are estimates. Quota estimates and popover spend also read the Magpie agy plugin's conversation records in ~/.local/state/magpie-agy-bridge.",
                "用量：读取 ~/.gemini 中 Antigravity App、IDE 和 CLI 的对话记录，在本机计算 Token 和费用。App 记录里的模型名部分靠推断，费用为估算。额度预估和弹出面板花费还读取 ~/.local/state/magpie-agy-bridge 中 Magpie agy 插件的对话记录。"
            ))
            isDetected = info.signedIn || localRecordState(for: .antigravity) != .missing
        case .commandCode:
            sourceLines.append(tr("\(provider.title) does not provide usage data.", "\(provider.title) 不提供用量数据。"))
            isDetected = info.signedIn
        case .opencodeGo:
            sourceLines.append(tr(
                "Usage: conversations that use OpenCode Go models are counted under OpenCode or Pi.",
                "用量：使用 OpenCode Go 模型的对话计入 OpenCode 或 Pi 的统计。"
            ))
            isDetected = info.signedIn
        }
        if (effectiveLocalOnly || isOnlineOnlyPaused), settings.isProviderEnabled(app) {
            isDetected = true
        }
        if isOnlineOnlyPaused {
            sourceLines.append(tr(
                "Requires network access and is paused while Local-only mode is turned on.",
                "该服务需要联网，全局纯本地模式下已暂停。"
            ))
        } else if !effectiveLocalOnly, let offHint = offHint(for: app), !settings.isProviderEnabled(app) {
            sourceLines.append(offHint)
        } else if !effectiveLocalOnly, settings.isProviderEnabled(app) && !settings.isQuotaActive(for: app) {
            sourceLines.append(tr(
                "Quota isn't shown anywhere, so online quota refresh and alerts are paused.",
                "额度没有在任何位置显示，已暂停在线额度刷新与提醒。"
            ))
        }
        // 总开关开着、但额度展示位全关：行内直接说明额度已暂停，用户不用打开数据来源弹窗才知道。
        let statusNote: String?
        if isOnlineOnlyPaused {
            statusNote = tr("Requires network · paused", "需要联网 · 已暂停")
        } else if effectiveLocalOnly {
            statusNote = globalLocalOnly ? tr("Controlled globally", "由全局控制") : nil
        } else if settings.isProviderEnabled(app) && !settings.isQuotaActive(for: app) {
            statusNote = tr("Quota paused", "额度已暂停")
        } else {
            statusNote = nil
        }
        if claudeDesktopDenied {
            isDetected = true
            if info.signedIn {
                sourceLines.append(tr(
                    "Not allowed to read Claude Desktop's sign-in. When the Claude Code sign-in expires, quota can't fall back to Claude Desktop.",
                    "未授权读取 Claude 桌面版登录：Claude Code 登录过期后，无法改用桌面版的登录状态查询额度。"
                ))
            }
        }

        let badge: String?
        let subtitle: String
        if isOnlineOnlyPaused {
            badge = nil
            subtitle = tr("No local statistics · online service paused", "无本机统计 · 在线服务已暂停")
        } else if effectiveLocalOnly {
            badge = nil
            subtitle = localOnlySubtitle(for: app)
        } else if claudeDesktopDenied, !info.signedIn {
            badge = nil
            subtitle = tr("Not allowed to read Claude Desktop's sign-in", "未授权读取 Claude 桌面版登录")
        } else if cursorKeychainRequired {
            badge = nil
            subtitle = tr("Not allowed to read Cursor's sign-in", "未授权读取 Cursor 登录")
        } else if !isDetected {
            badge = nil
            subtitle = connectHint(for: app)
        } else if !info.signedIn {
            badge = tr("Usage only", "仅用量")
            subtitle = tr("Not signed in · local records only", "未登录 · 仅统计本机用量")
        } else {
            badge = plan
            if let email {
                subtitle = email
            } else {
                subtitle = tr("Signed in", "已登录")
            }
        }

        let error = !effectiveLocalOnly && !isOnlineOnlyPaused && settings.isQuotaActive(for: app) && info.signedIn
            ? appState.quotaError(for: app)
            : nil

        var actions: [ServiceAction] = []
        if !effectiveLocalOnly && !isOnlineOnlyPaused {
            if app == .codex, info.signedIn {
                actions.append(ServiceAction(title: tr("Reset Credits…", "额度重置次数…"), action: onShowCodexResetCredits))
            }
            if app == .commandCode {
                actions.append(ServiceAction(title: tr("Enter Credentials…", "填写凭据…"), action: onShowCommandCodeSheet))
            }
            if app == .opencodeGo {
                actions.append(ServiceAction(title: tr("Enter Credentials…", "填写凭据…"), action: onShowOpenCodeGoSheet))
            }
            if claudeDesktopDenied, info.signedIn {
                actions.append(authorizeClaudeDesktop)
            }
        }

        let connectAction: ServiceAction?
        if effectiveLocalOnly || isOnlineOnlyPaused {
            connectAction = nil
        } else if claudeDesktopDenied {
            connectAction = authorizeClaudeDesktop
        } else if cursorKeychainRequired {
            connectAction = ServiceAction(title: tr("Authorize…", "授权…")) {
                appState.authorizeCursorAccess()
            }
        } else if !isDetected, app == .commandCode {
            connectAction = ServiceAction(title: tr("Enter Credentials…", "填写凭据…"), action: onShowCommandCodeSheet)
        } else if !isDetected, app == .opencodeGo {
            connectAction = ServiceAction(title: tr("Enter Credentials…", "填写凭据…"), action: onShowOpenCodeGoSheet)
        } else {
            connectAction = nil
        }

        return ServiceEntry(
            id: .quota(app),
            logoName: provider.logoName,
            fallback: provider.fallback,
            tint: app.tintColor,
            title: provider.title,
            badge: badge,
            subtitle: subtitle,
            footnote: app == .antigravity && !effectiveLocalOnly
                ? tr(
                    "Quota uses official agy CLI (≥5m); chats read locally. Without agy, local usage only.",
                    "额度仅通过官方 agy CLI 低频查询（最短 5 分钟），本地对话只读；未装 agy 只计用量。"
                )
                : nil,
            errorDetail: error,
            isDetected: isDetected,
            connectAction: connectAction,
            sourceLines: sourceLines,
            actions: actions,
            statusNote: statusNote,
            supportsLocalOnly: supportsLocalOnly,
            isLocalOnly: supportsLocalOnly ? localOnlyBinding(for: app, settings: settings) : nil,
            globalLocalOnly: globalLocalOnly,
            isOnlineOnlyPaused: isOnlineOnlyPaused,
            isEnabled: serviceEnabledBinding(for: app, settings: settings),
            toggleHelp: toggleHelp(for: app),
            showInMenuBar: provider.supportsMenuBar ? menuBarBinding(for: app, settings: settings) : nil,
            showInPopover: provider.supportsPopover ? popoverBinding(for: app, settings: settings) : nil,
            showInFloatingHUD: provider.supportsFloatingHUD ? floatingBinding(for: app, settings: settings) : nil,
            showInQuotaPage: provider.supportsQuotaPage ? quotaPageBinding(for: app, settings: settings) : nil,
            showInStats: app.usageApp.map { statsBinding(for: $0, settings: settings) },
            statsHelp: app.usageApp.map(statsHelp(for:)),
            alertsEnabled: alertBinding(for: app, settings: settings)
        )
    }

    private func localUsageServiceEntry(_ app: UsageApp, settings: SettingsStore) -> ServiceEntry {
        let records = localRecordState(for: app)
        let (logoName, fallback, title, source, connectHint): (String, String, String, String, String) = switch app {
        case .pi:
            (
                "pi", "P", "Pi",
                tr("Usage: reads conversation records in ~/.pi/agent/sessions and calculates tokens and cost on this Mac. Pi has no subscription quota.",
                   "用量：读取 ~/.pi/agent/sessions 中的对话记录，在本机计算 Token 和费用。Pi 没有订阅额度。"),
                tr("Start a conversation in Pi to detect it", "用 Pi 产生对话后自动识别")
            )
        case .opencode:
            (
                "opencode", "O", "OpenCode",
                tr("Usage: reads conversation records in ~/.local/share/opencode and calculates tokens and cost on this Mac. OpenCode has no subscription quota.",
                   "用量：读取 ~/.local/share/opencode 中的对话记录，在本机计算 Token 和费用。OpenCode 没有订阅额度。"),
                tr("Start a conversation in OpenCode to detect it", "用 OpenCode 产生对话后自动识别")
            )
        default:
            (
                "dsh", "D", "DSH",
                tr("Usage: reads conversation records in ~/.dsh/sessions and ~/.ds-bot/sessions (DS Bot model Bots) and calculates tokens and cost on this Mac. Only the default locations are checked. DSH has no subscription quota.",
                   "用量：读取 ~/.dsh/sessions 与 ~/.ds-bot/sessions（DS Bot 模型类 Bot）中的对话记录，在本机计算 Token 和费用。只查找这两个默认位置。DSH 没有订阅额度。"),
                tr("Start a conversation in DSH or DS Bot to detect it (only default locations are checked)", "用 DSH 或 DS Bot 产生对话后自动识别，只查找默认位置")
            )
        }

        let subtitle: String = switch records {
        case .found:
            tr("Local records found", "已找到本机记录")
        case .installedOnly where app == .dsh:
            tr("No conversations in the default location", "默认位置没有对话记录")
        case .installedOnly:
            tr("No local records yet", "暂无本机记录")
        case .missing:
            connectHint
        }

        return ServiceEntry(
            id: .usage(app),
            logoName: logoName,
            fallback: fallback,
            tint: app.tintColor,
            title: title,
            badge: records != .missing ? tr("Usage only", "仅用量") : nil,
            subtitle: subtitle,
            footnote: nil,
            errorDetail: nil,
            isDetected: records != .missing,
            connectAction: nil,
            sourceLines: [source],
            actions: [],
            statusNote: nil,
            supportsLocalOnly: false,
            isLocalOnly: nil,
            globalLocalOnly: settings.localOnlyMode,
            isOnlineOnlyPaused: false,
            isEnabled: statsBinding(for: app, settings: settings),
            toggleHelp: defaultToggleHelp,
            showInMenuBar: nil,
            showInPopover: nil,
            showInFloatingHUD: nil,
            showInQuotaPage: nil,
            showInStats: nil,
            statsHelp: nil,
            alertsEnabled: nil
        )
    }

    private var defaultToggleHelp: String {
        tr(
            "Turning off stops updates and hides this agent's data. Saved usage is kept.",
            "关闭后停止更新并隐藏该 Agent 的数据，已保存的用量会保留"
        )
    }

    private func toggleHelp(for app: QuotaApp) -> String {
        guard app == .antigravity else { return defaultToggleHelp }
        return tr(
            "When on, checks quota via the official agy CLI (/usage, at least 5 min apart) and reads local chats only—no direct Google API calls or token renewal. Turning off stops updates and hides data; saved usage is kept.",
            "开启后仅通过官方 agy CLI（/usage，最短间隔 5 分钟）低频查额度，并只读本地对话统计（不直连 Google、不自刷令牌）；关闭后停止更新并隐藏数据，已保存用量会保留。"
        )
    }

    private func localOnlySubtitle(for app: QuotaApp) -> String {
        guard let usageApp = app.usageApp else {
            return tr("Local-only mode · no online requests", "纯本地模式 · 不联网")
        }
        let records = localRecordState(for: usageApp)
        let path: String = switch app {
        case .codex: "~/.codex/sessions"
        case .claude: "~/.claude/projects"
        case .antigravity: "~/.gemini"
        default: ""
        }
        if records == .missing {
            return tr("No local records found · no online requests", "暂未找到本机记录 · 不联网")
        }
        return path.isEmpty
            ? tr("Local logs only", "仅扫描本机")
            : tr("Local logs only · \(path)", "仅扫描本机 · \(path)")
    }

    private func statsHelp(for app: UsageApp) -> String {
        if app == .cursor {
            return tr(
                "Fetches Cursor usage online and shows it in Statistics and Popover spend. Turning off stops fetching; saved usage is kept.",
                "联网读取 Cursor 用量，显示在统计页和弹出面板费用中；关闭后停止读取，已保存的用量会保留"
            )
        }
        return tr(
            "Reads local conversation records and shows usage in Statistics, Popover spend and quota estimates. Turning off stops reading; saved usage is kept.",
            "读取本机对话记录，用量显示在统计页、弹出面板费用和额度用满预估中；关闭后停止读取，已保存的用量会保留"
        )
    }

    private func quotaSourceHelp(for app: QuotaApp) -> String {
        switch app {
        case .codex:
            tr("Quota: reads the sign-in in ~/.codex/auth.json and asks OpenAI for remaining quota. Read-only; your sign-in is not changed.",
               "额度：读取 ~/.codex/auth.json 的登录状态，向 OpenAI 查询剩余额度。只读取，不改动登录。")
        case .claude:
            tr("Quota: reads the sign-in from Claude Code CLI or Claude Desktop and asks Anthropic for remaining quota. Read-only; your sign-in is not changed.",
               "额度：读取 Claude Code CLI 或 Claude 桌面版的登录状态，向 Anthropic 查询剩余额度。只读取，不改动登录。")
        case .antigravity:
            tr("Quota: runs the official agy CLI (/usage) to check quota using your local sign-in. Read-only; CCBar does not renew tokens or call Google directly. Requires agy installed.",
               "额度：调用官方 agy CLI（/usage）读取剩余额度。只读本地登录态，不自行续期或直连 Google；需本机已安装 agy CLI。")
        case .cursor:
            tr("Quota: reads the sign-in from the Cursor app (decrypted with the Cursor Safe Storage key in Keychain when Cursor encrypts it) and asks Cursor for remaining quota. Read-only; your sign-in is not changed.",
               "额度：读取 Cursor 应用的登录状态（Cursor 加密保存时，用钥匙串里的 Cursor Safe Storage 密钥解密），向 Cursor 查询剩余额度。只读取，不改动登录。")
        case .commandCode:
            tr("Quota: reads Command Code's local credentials or the ones you entered (stored in Keychain), and asks Command Code for remaining quota.",
               "额度：读取 Command Code 的本机凭据或手动填写的凭据（保存在钥匙串），向 Command Code 查询剩余额度。")
        case .opencodeGo:
            tr("Quota: reads the OpenCode Go API key from OpenCode, Pi, the OPENCODE_API_KEY environment variable, or the one you entered (stored in Keychain), and asks OpenCode for remaining quota.",
               "额度：读取 OpenCode、Pi 中的 OpenCode Go API Key、环境变量 OPENCODE_API_KEY 或手动填写的 Key（保存在钥匙串），向 OpenCode 查询剩余额度。")
        }
    }

    private func connectHint(for app: QuotaApp) -> String {
        switch app {
        case .codex:
            tr("Sign in with the Codex CLI to detect it", "用 Codex CLI 登录后自动识别")
        case .claude:
            tr("Sign in to Claude Code CLI or Claude Desktop to detect it", "登录 Claude Code CLI 或 Claude 桌面版后自动识别")
        case .antigravity:
            tr("Sign in to Antigravity or agy to detect it", "登录 Antigravity 或 agy 后自动识别")
        case .cursor:
            tr("Sign in to the Cursor app to detect it", "登录 Cursor 应用后自动识别")
        case .commandCode:
            tr("Sign in with the Command Code CLI to detect it, or", "登录 Command Code CLI 后自动识别，或")
        case .opencodeGo:
            tr("Connect OpenCode Go in OpenCode or Pi to detect it, or", "在 OpenCode 或 Pi 中连接 OpenCode Go 后自动识别，或")
        }
    }

    private func offHint(for app: QuotaApp) -> String? {
        switch app {
        case .antigravity:
            tr("Turning on checks quota via the official agy CLI (/usage, at least 5 min apart) and reads local Antigravity conversation records.",
               "开启后将通过官方 agy CLI（/usage，间隔不少于 5 分钟）低频查询额度，并只读统计本机 Antigravity 对话用量。")
        case .cursor:
            tr("Turning on reads Cursor's sign-in to fetch quota online; with Statistics on, usage records are fetched online too.",
               "开启后会读取 Cursor 的登录状态，联网查询额度；打开「统计页」时也会联网读取用量记录。")
        case .commandCode:
            tr("Turning on fetches Command Code quota online.", "开启后会联网查询 Command Code 额度。")
        case .opencodeGo:
            tr("Turning on fetches OpenCode Go quota online.", "开启后会联网查询 OpenCode Go 额度。")
        default:
            nil
        }
    }
}

// MARK: - Service List Card

private struct ServiceListCard<Content: View>: View {
    let title: String
    let subtitle: String?
    let count: Int
    var isHighlighted: Bool = false
    var showColumnHeader: Bool = true
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 0) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.primary.opacity(0.9))
                        .kerning(-0.1)
                    if count > 0 {
                        Text("\(count)")
                            .font(.system(size: 11))
                            .monospacedDigit()
                            .foregroundStyle(.tertiary)
                    }
                    if let subtitle {
                        Text("· \(subtitle)")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                if showColumnHeader {
                    columnHeader(tr("Display in", "展示位置"), width: ServiceRowMetrics.destinationsWidth)
                    columnHeader(tr("Alerts", "提醒"), width: ServiceRowMetrics.alert)
                    Color.clear.frame(width: ServiceRowMetrics.info, height: 1)
                    columnHeader(tr("Active", "启用"), width: ServiceRowMetrics.toggle)
                    columnHeader(tr("Mode", "模式"), width: ServiceRowMetrics.mode)
                }
            }
            .padding(.leading, SettingsLayout.cardHorizontalPadding)
            .padding(.trailing, ServiceRowMetrics.trailingPadding)
            .padding(.bottom, 8)

            VStack(spacing: 0) {
                content()
            }
            .ccPanel(cornerRadius: 12)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(
                        isHighlighted ? Color.accentColor.opacity(0.65) : Color.clear,
                        lineWidth: 1.5
                    )
                    .animation(.easeInOut(duration: 0.25), value: isHighlighted)
            )
        }
    }

    private func columnHeader(_ text: String, width: CGFloat) -> some View {
        Text(text)
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(.tertiary)
            .lineLimit(1)
            .minimumScaleFactor(0.85)
            .frame(width: width, alignment: .center)
    }
}

// MARK: - Service Entry Models

private struct ServiceEntry: Identifiable {
    enum ID: Hashable {
        case quota(QuotaApp)
        case usage(UsageApp)
    }

    let id: ID
    let logoName: String
    let fallback: String
    let tint: Color
    let title: String
    let badge: String?
    let subtitle: String
    let footnote: String?
    let errorDetail: String?
    let isDetected: Bool
    let connectAction: ServiceAction?
    let sourceLines: [String]
    let actions: [ServiceAction]
    /// 名称后的状态说明，如总开关开着但额度展示位全关时的「额度已暂停」。
    let statusNote: String?
    let supportsLocalOnly: Bool
    let isLocalOnly: Binding<Bool>?
    let globalLocalOnly: Bool
    let isOnlineOnlyPaused: Bool
    /// 每个服务一个总开关：额度服务对应 `ProviderDisplaySettings.enabled`，只有用量的服务对应统计页偏好。
    let isEnabled: Binding<Bool>
    let toggleHelp: String
    let showInMenuBar: Binding<Bool>?
    let showInPopover: Binding<Bool>?
    let showInFloatingHUD: Binding<Bool>?
    let showInQuotaPage: Binding<Bool>?
    /// 「统计页」展示位，即用量；只有额度服务里有用量数据的才有。
    let showInStats: Binding<Bool>?
    let statsHelp: String?
    let alertsEnabled: Binding<Bool>?

    var isActive: Bool { isEnabled.wrappedValue }
    var isEffectiveLocalOnly: Bool { supportsLocalOnly && (globalLocalOnly || (isLocalOnly?.wrappedValue ?? false)) }
}

private struct ServiceAction {
    let title: String
    let action: () -> Void
}

private enum LocalRecordState: Equatable {
    case found
    case installedOnly
    case missing
}

// MARK: - Service Row View

private struct ServiceRowView: View {
    let entry: ServiceEntry
    let floatingHUDGloballyEnabled: Bool
    let alertsGloballyEnabled: Bool
    var isReorderLifted = false
    let onOpenDisplaySettings: () -> Void
    let onOpenAlertsSettings: () -> Void

    @State private var showInfoPopover = false

    private var isEnabled: Bool { entry.isEnabled.wrappedValue }

    var body: some View {
        HStack(spacing: 0) {
            ReorderGrip(isLifted: isReorderLifted)
                .frame(width: ServiceRowMetrics.handleWidth)
                .padding(.trailing, ServiceRowMetrics.handleGap)

            ServiceTile(
                logoName: entry.logoName,
                fallback: entry.fallback,
                tint: entry.tint,
                size: ServiceRowMetrics.tileSize,
                logoSize: 19,
                cornerRadius: 8.5
            )
            .opacity(entry.isDetected ? (entry.isActive ? 1 : 0.6) : 0.42)
            .padding(.trailing, ServiceRowMetrics.tileGap)

            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(entry.title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(entry.isDetected ? Color.primary : Color.secondary)
                        .lineLimit(1)

                    if let badge = entry.badge {
                        Text(badge)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .fixedSize()
                    }

                    if let statusNote = entry.statusNote {
                        Text("· \(statusNote)")
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                            .fixedSize()
                    }

                    if let errorDetail = entry.errorDetail {
                        Button {
                            showInfoPopover = true
                        } label: {
                            HStack(spacing: 3) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .font(.system(size: 9.5))
                                Text(tr("Failed", "刷新失败"))
                                    .font(.system(size: 11, weight: .medium))
                            }
                            .foregroundStyle(SettingsSemanticTone.warning.foreground)
                        }
                        .buttonStyle(.plain)
                        .focusEffectDisabled()
                        .pointingHandCursor()
                        .help(errorDetail)
                    }
                }

                HStack(alignment: .center, spacing: 6) {
                    Text(entry.subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help(entry.subtitle)

                    if let connectAction = entry.connectAction {
                        Button(connectAction.title, action: connectAction.action)
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .focusEffectDisabled()
                            .fixedSize()
                    }
                }

                if let footnote = entry.footnote {
                    Text(footnote)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.tertiary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.trailing, 8)

            // 菜单栏、弹出面板、悬浮窗、额度页与统计页展示位按钮（等宽对齐列头）
            HStack(spacing: ServiceRowMetrics.destinationItemGap) {
                if entry.isOnlineOnlyPaused {
                    localOnlyDestinationsPlaceholder
                } else {
                    destinationToggle(
                        binding: entry.showInMenuBar,
                        label: tr("Menu Bar", "菜单栏"),
                        accessibilityName: tr("Menu Bar", "菜单栏"),
                        unavailable: entry.isOnlineOnlyPaused || entry.isEffectiveLocalOnly,
                        unavailableMessage: localOnlyDisplayHelp(entry.isOnlineOnlyPaused)
                    )
                    destinationToggle(
                        binding: entry.showInPopover,
                        label: tr("Popover", "弹出面板"),
                        accessibilityName: tr("Popover", "弹出面板"),
                        unavailable: entry.isOnlineOnlyPaused || entry.isEffectiveLocalOnly,
                        unavailableMessage: localOnlyDisplayHelp(entry.isOnlineOnlyPaused)
                    )
                    destinationToggle(
                        binding: entry.showInFloatingHUD,
                        label: tr("HUD", "悬浮窗"),
                        accessibilityName: tr("Floating HUD", "悬浮窗"),
                        unavailable: entry.isOnlineOnlyPaused || entry.isEffectiveLocalOnly || !floatingHUDGloballyEnabled,
                        unavailableMessage: entry.isOnlineOnlyPaused || entry.isEffectiveLocalOnly
                            ? localOnlyDisplayHelp(entry.isOnlineOnlyPaused)
                            : floatingDisabledHelp
                    )
                    destinationToggle(
                        binding: entry.showInQuotaPage,
                        label: tr("Quota", "额度页"),
                        accessibilityName: tr("Quota page", "额度页"),
                        unavailable: entry.isOnlineOnlyPaused,
                        unavailableMessage: onlineOnlyPausedHelp
                    )
                }
                destinationToggle(
                    binding: entry.showInStats,
                    label: tr("Stats", "统计页"),
                    accessibilityName: tr("Statistics", "统计页"),
                    unavailable: entry.isOnlineOnlyPaused,
                    unavailableMessage: onlineOnlyPausedHelp,
                    help: entry.statsHelp
                )
            }
            .frame(width: ServiceRowMetrics.destinationsWidth, alignment: .center)
            .opacity(isEnabled && !entry.isOnlineOnlyPaused ? 1 : 0.38)

            Group {
                if let alerts = entry.alertsEnabled {
                    AlertBellToggle(
                        title: entry.title,
                        isOn: alerts,
                        disabled: !isEnabled || entry.isEffectiveLocalOnly || entry.isOnlineOnlyPaused,
                        globallyEnabled: alertsGloballyEnabled,
                        onOpenAlertsSettings: onOpenAlertsSettings
                    )
                    .opacity(isEnabled && !entry.isEffectiveLocalOnly && !entry.isOnlineOnlyPaused ? 1 : 0.38)
                } else {
                    Color.clear.frame(height: 22)
                }
            }
            .frame(width: ServiceRowMetrics.alert, alignment: .center)

            ServiceInfoButton(entry: entry, isPresented: $showInfoPopover)
                .frame(width: ServiceRowMetrics.info, alignment: .center)

            Toggle(entry.title, isOn: entry.isEnabled)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .tint(.green)
                .fixedSize()
                .help(entry.toggleHelp)
                .frame(width: ServiceRowMetrics.toggle, alignment: .center)

            Group {
                if entry.supportsLocalOnly {
                    serviceModeControl
                } else {
                    Color.clear.frame(height: 22)
                }
            }
            .frame(width: ServiceRowMetrics.mode, alignment: .center)
        }
        .padding(.leading, ServiceRowMetrics.leadingPadding)
        .padding(.trailing, ServiceRowMetrics.trailingPadding)
        .padding(.vertical, 12)
        .frame(minHeight: 58)
    }

    @ViewBuilder
    private var serviceModeControl: some View {
        if entry.globalLocalOnly {
            ServiceModeSegmentedControl(
                isLocalOnly: true,
                isInteractive: false,
                help: tr("Controlled by global Local-only mode above.", "受上方全局「纯本地模式」控制。"),
                onChange: { _ in }
            )
        } else if let binding = entry.isLocalOnly {
            let isLocal = binding.wrappedValue
            ServiceModeSegmentedControl(
                isLocalOnly: isLocal,
                isInteractive: true,
                help: isLocal
                    ? tr("Local usage only — no sign-in read or online quota requests.", "仅扫描本机对话用量，不读取登录态，不发起在线额度请求。")
                    : tr("Online quota checks enabled. Switch to Local only to stop all online requests for this service.", "当前允许联网查询额度，切换为「仅本机」可停止该服务的所有在线请求。"),
                onChange: { binding.wrappedValue = $0 }
            )
        }
    }

    private var localOnlyDestinationsPlaceholder: some View {
        let width = ServiceRowMetrics.destinationItemWidth * 4 + ServiceRowMetrics.destinationItemGap * 3
        return HStack(spacing: 6) {
            Image(systemName: "lock.fill")
                .font(.system(size: 9))
                .foregroundStyle(Color.secondary.opacity(0.7))
            Text(tr("Local stats only · no online quota", "仅本机统计 · 不查额度"))
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
        }
        .lineLimit(1)
        .frame(width: width, height: 22)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color.primary.opacity(0.03))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.5)
        )
    }

    private func localOnlyDisplayHelp(_ onlineOnlyPaused: Bool) -> String? {
        if onlineOnlyPaused { return onlineOnlyPausedHelp }
        return tr(
            "In Local-only mode, manual quota is shown on the Quota page only. Menu Bar, Popover, and HUD stay hidden.",
            "纯本地模式下手动额度仅在「额度页」展示，菜单栏、弹出面板和悬浮窗暂不显示。"
        )
    }

    private var onlineOnlyPausedHelp: String? {
        guard entry.isOnlineOnlyPaused else { return nil }
        return tr(
            "This service requires network access and is paused while Local-only mode is turned on.",
            "该服务需要联网，全局「纯本地模式」开启时已暂停。"
        )
    }

    private var floatingDisabledHelp: String? {
        guard isEnabled, !floatingHUDGloballyEnabled else { return nil }
        return tr("Floating HUD is currently turned off in Display & Privacy.", "桌面悬浮窗当前处于关闭状态，需先在「显示与隐私」中开启。")
    }

    @ViewBuilder
    private func destinationToggle(
        binding: Binding<Bool>?,
        label: String,
        accessibilityName: String,
        unavailable: Bool,
        unavailableMessage: String?,
        help: String? = nil
    ) -> some View {
        if let binding {
            DestinationChipToggle(
                label: label,
                accessibilityTitle: "\(entry.title) \(accessibilityName)",
                helpText: help,
                isOn: binding,
                disabled: !isEnabled || unavailable,
                unavailableMessage: unavailableMessage,
                onOpenDisplaySettings: unavailable && isEnabled ? onOpenDisplaySettings : nil
            )
        } else {
            Color.clear
                .frame(width: ServiceRowMetrics.destinationItemWidth, height: 22)
        }
    }
}

// MARK: - Service Mode Segmented Control

private struct ServiceModeSegmentedControl: View {
    let isLocalOnly: Bool
    let isInteractive: Bool
    let help: String
    let onChange: (Bool) -> Void

    var body: some View {
        HStack(spacing: 2) {
            segment(
                title: tr("Online", "联网"),
                systemImage: "globe",
                selected: !isLocalOnly,
                selectedFill: Color.primary.opacity(0.10),
                selectedForeground: Color.primary,
                action: { onChange(false) }
            )
            segment(
                title: tr("Local", "仅本机"),
                systemImage: "lock.fill",
                selected: isLocalOnly,
                selectedFill: Color.accentColor.opacity(0.16),
                selectedForeground: Color.accentColor,
                action: { onChange(true) }
            )
        }
        .padding(2)
        .fixedSize()
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color.primary.opacity(0.055))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
        )
        .opacity(isInteractive ? 1 : 0.7)
        .help(help)
    }

    private func segment(
        title: String,
        systemImage: String,
        selected: Bool,
        selectedFill: Color,
        selectedForeground: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 3) {
                Image(systemName: systemImage)
                    .font(.system(size: 9, weight: .semibold))
                Text(title)
                    .font(.system(size: 11, weight: selected ? .semibold : .medium))
                    .lineLimit(1)
                    .fixedSize()
            }
            .foregroundStyle(selected ? selectedForeground : Color.secondary)
            .padding(.horizontal, 5)
            .frame(height: 22)
            .background(
                RoundedRectangle(cornerRadius: 5.5, style: .continuous)
                    .fill(selected ? selectedFill : Color.clear)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 5.5, style: .continuous)
                    .strokeBorder(selected ? selectedForeground.opacity(0.28) : Color.clear, lineWidth: 0.5)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!isInteractive)
        .focusEffectDisabled()
        .pointingHandCursor()
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

// MARK: - Destination Chip Toggle

private struct DestinationChipToggle: View {
    let label: String
    let accessibilityTitle: String
    /// 悬停说明；为空时用无障碍标题。
    var helpText: String?
    @Binding var isOn: Bool
    var disabled: Bool
    var unavailableMessage: String?
    var onOpenDisplaySettings: (() -> Void)?

    @State private var showHintPopover = false

    var body: some View {
        let active = isOn && !disabled
        let fontWeight: Font.Weight = active ? .medium : .regular
        let foreground: Color = active ? .accentColor : .secondary.opacity(disabled ? 0.5 : 0.85)
        let fill: Color = active ? Color.accentColor.opacity(0.12) : Color.primary.opacity(0.035)
        let border: Color = active ? Color.accentColor.opacity(0.32) : Color.primary.opacity(0.08)

        let btn = Button {
            if disabled {
                if unavailableMessage != nil {
                    showHintPopover = true
                }
            } else {
                isOn.toggle()
            }
        } label: {
            Text(label)
                .font(.system(size: 11, weight: fontWeight))
                .lineLimit(1)
                .foregroundStyle(foreground)
                .frame(width: ServiceRowMetrics.destinationItemWidth, height: 22)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(fill)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(border, lineWidth: 0.5)
                )
                .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .accessibilityLabel(accessibilityTitle)
        .accessibilityValue(isOn ? tr("On", "已开启") : tr("Off", "已关闭"))
        .help(disabled ? (unavailableMessage ?? "") : (helpText ?? accessibilityTitle))
        .popover(isPresented: $showHintPopover, arrowEdge: .top) {
            VStack(alignment: .leading, spacing: 8) {
                if let unavailableMessage {
                    Text(unavailableMessage)
                        .font(.system(size: 11))
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let onOpenDisplaySettings {
                    Button(tr("Go to Display & Privacy →", "前往「显示与隐私」开启 →")) {
                        showHintPopover = false
                        onOpenDisplaySettings()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
            .padding(12)
            .frame(width: 240, alignment: .leading)
        }

        if disabled && unavailableMessage == nil {
            btn
        } else {
            btn.pointingHandCursor()
        }
    }
}

// MARK: - Alert Bell Toggle

/// 按服务的低额度提醒开关。全局提醒关闭时显示划线铃铛，点击说明并引导去「提醒」页开启。
private struct AlertBellToggle: View {
    let title: String
    @Binding var isOn: Bool
    var disabled: Bool
    var globallyEnabled: Bool
    let onOpenAlertsSettings: () -> Void

    @State private var showHintPopover = false

    var body: some View {
        let active = isOn && globallyEnabled && !disabled
        Button {
            guard !disabled else { return }
            if globallyEnabled {
                isOn.toggle()
            } else {
                showHintPopover = true
            }
        } label: {
            Image(systemName: active ? "bell.fill" : "bell.slash")
                .font(.system(size: 12))
                .foregroundStyle(active ? Color.accentColor : Color.secondary.opacity(globallyEnabled ? 0.85 : 0.5))
                .frame(width: 26, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .disabled(disabled)
        .pointingHandCursor()
        .accessibilityLabel(tr("\(title) low quota alerts", "\(title) 低额度提醒"))
        .accessibilityValue(active ? tr("On", "已开启") : tr("Off", "已关闭"))
        .help(helpText)
        .popover(isPresented: $showHintPopover, arrowEdge: .top) {
            VStack(alignment: .leading, spacing: 8) {
                Text(tr(
                    "Quota alerts are turned off. Turn them on in Alerts first.",
                    "额度提醒未开启，需先在「提醒」中开启。"
                ))
                .font(.system(size: 11))
                .fixedSize(horizontal: false, vertical: true)
                Button(tr("Go to Alerts →", "前往「提醒」开启 →")) {
                    showHintPopover = false
                    onOpenAlertsSettings()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .padding(12)
            .frame(width: 240, alignment: .leading)
        }
    }

    private var helpText: String {
        if !globallyEnabled {
            return tr("Quota alerts are turned off in Alerts.", "额度提醒未在「提醒」中开启")
        }
        return isOn
            ? tr("Low quota alerts on for \(title)", "\(title) 低额度提醒：已开启")
            : tr("Low quota alerts off for \(title)", "\(title) 低额度提醒：已关闭")
    }
}

// MARK: - Service Info Button

private struct ServiceInfoButton: View {
    let entry: ServiceEntry
    @Binding var isPresented: Bool

    var body: some View {
        Button {
            isPresented.toggle()
        } label: {
            Image(systemName: entry.errorDetail == nil ? "info.circle" : "exclamationmark.circle.fill")
                .font(.system(size: 13.5))
                .foregroundStyle(entry.errorDetail == nil ? Color.secondary : SettingsSemanticTone.warning.foreground)
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .pointingHandCursor()
        .help(tr("Data sources & actions", "数据来源与操作"))
        .accessibilityLabel(tr("\(entry.title) data sources", "\(entry.title) 数据来源"))
        .popover(isPresented: $isPresented, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    ServiceTile(
                        logoName: entry.logoName,
                        fallback: entry.fallback,
                        tint: entry.tint,
                        size: 22,
                        logoSize: 13,
                        cornerRadius: 6
                    )
                    Text(entry.title)
                        .font(.system(size: 13, weight: .semibold))
                }

                ForEach(entry.sourceLines, id: \.self) { line in
                    Text(line)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if let errorDetail = entry.errorDetail {
                    SettingsCallout(
                        tone: .warning,
                        icon: "exclamationmark.triangle.fill",
                        title: tr("Last refresh failed", "最近一次刷新失败"),
                        message: errorDetail
                    )
                }

                if !entry.actions.isEmpty {
                    Divider()
                    HStack(spacing: 8) {
                        ForEach(entry.actions, id: \.title) { item in
                            Button(item.title) {
                                isPresented = false
                                item.action()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                }
            }
            .padding(14)
            .frame(width: 320, alignment: .leading)
        }
    }
}
