import SwiftUI

private enum ManualResetInputMode: String, CaseIterable, Identifiable {
    case duration
    case exactDate

    var id: String { rawValue }
}

private struct ManualWindowDraft {
    var percentText: String = ""
    var resetMode: ManualResetInputMode = .duration
    /// 5H 窗口使用小时 / 分钟；周窗口使用天 / 小时。
    var primaryDurationText: String = ""
    var secondaryDurationText: String = ""
    var exactDate: Date = Date().addingTimeInterval(3600)
    var hasExactDate = false

    var hasPercentInput: Bool {
        !percentText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var parsedPercent: Double? {
        let trimmed = percentText
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "%", with: "")
            .replacingOccurrences(of: ",", with: ".")
        guard !trimmed.isEmpty, let value = Double(trimmed), value.isFinite else { return nil }
        return value
    }

    var hasDurationInput: Bool {
        !primaryDurationText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !secondaryDurationText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func remainingPercent(inputMode: ManualQuotaInputMode) -> Double? {
        guard let raw = parsedPercent, raw >= 0, raw <= 100 else { return nil }
        switch inputMode {
        case .remaining: return raw
        case .used: return 100 - raw
        }
    }

    func resolvedResetDate(kind: ManualQuotaWindowKind, now: Date) -> Date? {
        switch resetMode {
        case .exactDate:
            return hasExactDate ? exactDate : nil
        case .duration:
            guard hasDurationInput else { return nil }
            let primaryRaw = primaryDurationText.trimmingCharacters(in: .whitespacesAndNewlines)
            let secondaryRaw = secondaryDurationText.trimmingCharacters(in: .whitespacesAndNewlines)
            let p = primaryRaw.isEmpty ? 0 : (Int(primaryRaw) ?? -1)
            let s = secondaryRaw.isEmpty ? 0 : (Int(secondaryRaw) ?? -1)
            guard p >= 0, s >= 0 else { return nil }
            let maxPrimary = kind == .fiveHour ? 120 : 30
            let maxSecondary = kind == .fiveHour ? 59 : 23
            guard p <= maxPrimary, s <= maxSecondary else { return nil }
            let seconds: TimeInterval
            switch kind {
            case .fiveHour:
                seconds = TimeInterval(p * 3600 + s * 60)
            case .weekly:
                seconds = TimeInterval(p * 86400 + s * 3600)
            }
            guard seconds > 0 else { return nil }
            return now.addingTimeInterval(seconds)
        }
    }

    mutating func convertPercent(from oldMode: ManualQuotaInputMode, to newMode: ManualQuotaInputMode) {
        guard oldMode != newMode, let raw = parsedPercent, raw >= 0, raw <= 100 else { return }
        let converted = max(0, min(100, 100 - raw))
        percentText = Self.formatPercentNumber(converted)
    }

    static func formatPercentNumber(_ value: Double) -> String {
        let rounded = (value * 10).rounded() / 10
        if rounded == rounded.rounded() {
            return String(Int(rounded))
        }
        return String(format: "%.1f", rounded)
    }
}

struct ManualQuotaSheetTarget: Identifiable {
    let app: QuotaApp
    var id: QuotaApp { app }
}

struct ManualQuotaSheet: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss

    let app: QuotaApp
    var onDone: (() -> Void)? = nil

    @State private var inputMode: ManualQuotaInputMode = SettingsStore.shared.manualQuotaInputMode
    @State private var fiveHourDraft = ManualWindowDraft()
    @State private var weeklyDraft = ManualWindowDraft()
    @State private var hasExistingData = false
    @State private var referenceNow = Date()

    private var descriptor: QuotaProviderDescriptor? {
        QuotaProviderDescriptor.descriptor(for: app)
    }

    private var serviceTitle: String {
        descriptor?.title ?? app.rawValue
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(tr("Manual \(serviceTitle) Quota", "手动填入 \(serviceTitle) 额度"))
                    .font(.system(size: 14, weight: .semibold))
                Spacer()
                Button { dismiss() } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 16))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
            }
            .padding(.horizontal, 18)
            .padding(.top, 16)
            .padding(.bottom, 12)

            Divider()

            formBody
                .padding(18)
        }
        .frame(width: 480)
        .onAppear {
            loadInitialDrafts()
        }
    }

    private var formBody: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                if let descriptor {
                    ServiceTile(
                        logoName: descriptor.logoName,
                        fallback: descriptor.fallback,
                        tint: app.tintColor,
                        size: 22,
                        logoSize: 13,
                        cornerRadius: 6
                    )
                }
                Text(tr("Enter \(serviceTitle) quota", "填入 \(serviceTitle) 额度"))
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                Text(tr("Format", "口径"))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Picker("", selection: inputModeBinding) {
                    Text(tr("Remaining %", "剩余 %")).tag(ManualQuotaInputMode.remaining)
                    Text(tr("Used %", "已用 %")).tag(ManualQuotaInputMode.used)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .controlSize(.small)
                .frame(width: 150)
            }

            Text(serviceHint)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: 12) {
                    windowCard(kind: .fiveHour, draft: $fiveHourDraft)
                    windowCard(kind: .weekly, draft: $weeklyDraft)
                }
                VStack(alignment: .leading, spacing: 10) {
                    windowCard(kind: .fiveHour, draft: $fiveHourDraft)
                    windowCard(kind: .weekly, draft: $weeklyDraft)
                }
            }

            if let validationMessage {
                HStack(spacing: 5) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(.system(size: 11))
                    Text(validationMessage)
                        .font(.system(size: 11))
                }
                .foregroundStyle(.red)
            }

            footer
        }
    }

    private var inputModeBinding: Binding<ManualQuotaInputMode> {
        Binding(
            get: { inputMode },
            set: { newMode in
                let oldMode = inputMode
                guard newMode != oldMode else { return }
                fiveHourDraft.convertPercent(from: oldMode, to: newMode)
                weeklyDraft.convertPercent(from: oldMode, to: newMode)
                inputMode = newMode
                SettingsStore.shared.manualQuotaInputMode = newMode
            }
        )
    }

    private func windowCard(kind: ManualQuotaWindowKind, draft: Binding<ManualWindowDraft>) -> some View {
        let remaining = draft.wrappedValue.remainingPercent(inputMode: inputMode)
        let color = remaining.map { statusColor(remainingPercent: $0, tint: app.tintColor) } ?? Color.secondary
        let previewReset = draft.wrappedValue.resolvedResetDate(kind: kind, now: referenceNow)

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(windowTitle(for: kind))
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
                TextField(tr("Empty", "未填"), text: draft.percentText)
                    .textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.trailing)
                    .monospacedDigit()
                    .frame(width: 60)
                    .controlSize(.small)
                Text("%")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 6) {
                if let remaining {
                    Text(tr("Remaining \(ManualWindowDraft.formatPercentNumber(remaining))%",
                            "剩余 \(ManualWindowDraft.formatPercentNumber(remaining))%"))
                        .font(.system(size: 11, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(color)
                        .fixedSize()
                    ProgressBar(value: remaining / 100, tint: color, height: 4)
                } else {
                    Text(tr("Leave blank to hide this window", "留空则不展示此窗口"))
                        .font(.system(size: 10.5))
                        .foregroundStyle(.tertiary)
                    Spacer(minLength: 0)
                }
            }
            .frame(minHeight: 16)

            HStack(spacing: 6) {
                Text(tr("Reset", "重置"))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Picker("", selection: draft.resetMode) {
                    Text(tr("Remaining", "剩余时长")).tag(ManualResetInputMode.duration)
                    Text(tr("Exact time", "具体时刻")).tag(ManualResetInputMode.exactDate)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .controlSize(.mini)
                .frame(width: 132)
            }

            if draft.wrappedValue.resetMode == .duration {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 5) {
                        TextField("—", text: draft.primaryDurationText)
                            .onChange(of: draft.wrappedValue.primaryDurationText) { _, _ in
                                referenceNow = Date()
                            }
                            .textFieldStyle(.roundedBorder)
                            .multilineTextAlignment(.trailing)
                            .monospacedDigit()
                            .frame(width: 38)
                            .controlSize(.small)
                        Text(kind == .fiveHour ? tr("h", "时") : tr("d", "天"))
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)

                        TextField("—", text: draft.secondaryDurationText)
                            .onChange(of: draft.wrappedValue.secondaryDurationText) { _, _ in
                                referenceNow = Date()
                            }
                            .textFieldStyle(.roundedBorder)
                            .multilineTextAlignment(.trailing)
                            .monospacedDigit()
                            .frame(width: 38)
                            .controlSize(.small)
                        Text(kind == .fiveHour ? tr("m", "分") : tr("h", "时"))
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)

                        Spacer(minLength: 2)
                        if let previewReset {
                            Text("≈ \(formatPreviewTime(previewReset, now: referenceNow))")
                                .font(.system(size: 10.5))
                                .monospacedDigit()
                                .foregroundStyle(.tertiary)
                        } else {
                            Text(tr("Optional", "可留空"))
                                .font(.system(size: 10.5))
                                .foregroundStyle(.tertiary)
                        }
                    }

                    HStack(spacing: 4) {
                        if kind == .fiveHour {
                            ForEach([1, 2, 3, 4, 5], id: \.self) { hour in
                                quickChip(label: "\(hour)h") {
                                    referenceNow = Date()
                                    draft.wrappedValue.primaryDurationText = "\(hour)"
                                    draft.wrappedValue.secondaryDurationText = "0"
                                }
                            }
                        } else {
                            ForEach([1, 2, 3, 4, 5, 6, 7], id: \.self) { day in
                                quickChip(label: tr("\(day)d", "\(day)天")) {
                                    referenceNow = Date()
                                    draft.wrappedValue.primaryDurationText = "\(day)"
                                    draft.wrappedValue.secondaryDurationText = "0"
                                }
                            }
                        }
                        Spacer(minLength: 0)
                    }
                }
            } else {
                HStack(spacing: 8) {
                    Toggle(tr("Set", "指定"), isOn: Binding(
                        get: { draft.wrappedValue.hasExactDate },
                        set: { isOn in
                            draft.wrappedValue.hasExactDate = isOn
                            if isOn, draft.wrappedValue.exactDate <= referenceNow {
                                draft.wrappedValue.exactDate = referenceNow.addingTimeInterval(3600)
                            }
                        }
                    ))
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)

                    DatePicker(
                        tr("Resets at", "重置时刻"),
                        selection: draft.exactDate,
                        displayedComponents: [.date, .hourAndMinute]
                    )
                    .labelsHidden()
                    .datePickerStyle(.compact)
                    .controlSize(.small)
                    .disabled(!draft.wrappedValue.hasExactDate)
                    Spacer(minLength: 0)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .ccPanel(cornerRadius: 10)
    }

    private func quickChip(label: String, action: @escaping () -> Void) -> some View {
        Button(label, action: action)
            .buttonStyle(.bordered)
            .controlSize(.mini)
            .monospacedDigit()
            .focusEffectDisabled()
            .pointingHandCursor()
    }

    private var footer: some View {
        HStack(spacing: 8) {
            if hasExistingData {
                Button(tr("Clear manual", "清除手动值")) {
                    appState.clearManualQuota(for: app)
                    dismiss()
                    onDone?()
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.red)
                .font(.system(size: 12))
                .pointingHandCursor()
            }

            Spacer()

            Button(tr("Cancel", "取消")) {
                dismiss()
            }
            .keyboardShortcut(.cancelAction)

            Button(tr("Save", "保存")) {
                save()
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(validationMessage != nil)
        }
    }

    private var serviceHint: String {
        switch app {
        case .claude:
            return tr(
                "Claude's official usage page usually shows used % and reset countdown. Leave unused windows blank.",
                "Claude 官网用量页通常显示已用百分比和重置倒计时；不用的窗口可留空。"
            )
        case .codex:
            return tr(
                "Enter the 5-hour and weekly numbers from the Codex / ChatGPT usage page.",
                "填入 Codex / ChatGPT 用量页显示的 5 小时和周额度数值。"
            )
        case .antigravity:
            return tr(
                "Maps to the Gemini shared pool (5-hour and weekly windows).",
                "对应 Antigravity 的 Gemini 共享池（5 小时和周额度）。"
            )
        default:
            return ""
        }
    }

    private func windowTitle(for kind: ManualQuotaWindowKind) -> String {
        switch (app, kind) {
        case (.antigravity, .fiveHour): return tr("Gemini 5-hour", "Gemini 5 小时")
        case (.antigravity, .weekly): return tr("Gemini weekly", "Gemini 周额度")
        case (_, .fiveHour): return tr("5-hour quota", "5 小时额度")
        case (_, .weekly): return tr("Weekly quota", "周额度")
        }
    }

    private var validationMessage: String? {
        validationMessage(now: Date())
    }

    private func validationMessage(now: Date) -> String? {
        let has5h = fiveHourDraft.hasPercentInput
        let hasWeek = weeklyDraft.hasPercentInput
        if !has5h && !hasWeek {
            return tr("Enter at least one quota window.", "请至少填写一个额度窗口。")
        }
        if has5h {
            guard let raw = fiveHourDraft.parsedPercent, raw >= 0, raw <= 100 else {
                return tr("5-hour percentage must be between 0 and 100.", "5 小时百分比需在 0–100 之间。")
            }
            if let msg = resetValidationMessage(draft: fiveHourDraft, kind: .fiveHour, label: tr("5-hour", "5 小时"), now: now) {
                return msg
            }
        }
        if hasWeek {
            guard let raw = weeklyDraft.parsedPercent, raw >= 0, raw <= 100 else {
                return tr("Weekly percentage must be between 0 and 100.", "周额度百分比需在 0–100 之间。")
            }
            if let msg = resetValidationMessage(draft: weeklyDraft, kind: .weekly, label: tr("weekly", "周额度"), now: now) {
                return msg
            }
        }
        return nil
    }

    private func resetValidationMessage(
        draft: ManualWindowDraft,
        kind: ManualQuotaWindowKind,
        label: String,
        now: Date
    ) -> String? {
        if draft.resetMode == .exactDate {
            guard draft.hasExactDate else { return nil }
            return draft.exactDate <= now
                ? tr("\(label) reset time must be in the future.", "\(label)重置时间须晚于当前时间。")
                : nil
        }
        guard draft.hasDurationInput else { return nil }
        guard draft.resolvedResetDate(kind: kind, now: now) != nil else {
            return kind == .fiveHour
                ? tr("Enter a valid 5-hour duration (0–120 h, 0–59 min).", "请输入有效的 5 小时剩余时长（小时 0–120，分钟 0–59）。")
                : tr("Enter a valid weekly duration (0–30 d, 0–23 h).", "请输入有效的周剩余时长（天 0–30，小时 0–23）。")
        }
        return nil
    }

    private func loadInitialDrafts() {
        let now = Date()
        referenceNow = now
        inputMode = SettingsStore.shared.manualQuotaInputMode

        guard let existing = appState.manualQuotaEntry(for: app) else {
            hasExistingData = false
            fiveHourDraft = ManualWindowDraft()
            weeklyDraft = ManualWindowDraft()
            return
        }

        hasExistingData = true
        fiveHourDraft = makeDraft(from: existing.fiveHour, defaultOffset: 3600, now: now)
        weeklyDraft = makeDraft(from: existing.weekly, defaultOffset: 86400, now: now)
    }

    private func makeDraft(
        from entry: ManualQuotaWindowEntry?,
        defaultOffset: TimeInterval,
        now: Date
    ) -> ManualWindowDraft {
        var draft = ManualWindowDraft(exactDate: now.addingTimeInterval(defaultOffset))
        guard let entry else { return draft }
        let displayedValue = inputMode == .remaining ? entry.remainingPercent : (100 - entry.remainingPercent)
        draft.percentText = ManualWindowDraft.formatPercentNumber(displayedValue)
        if let reset = entry.resetsAt, reset > now {
            draft.resetMode = .exactDate
            draft.exactDate = reset
            draft.hasExactDate = true
        } else {
            draft.resetMode = .duration
            draft.hasExactDate = false
        }
        return draft
    }

    private func save() {
        let now = Date()
        guard validationMessage(now: now) == nil else { return }
        let fiveHourPayload: (remainingPercent: Double, resetsAt: Date?)? = {
            guard fiveHourDraft.hasPercentInput,
                  let rem = fiveHourDraft.remainingPercent(inputMode: inputMode)
            else { return nil }
            return (rem, fiveHourDraft.resolvedResetDate(kind: .fiveHour, now: now))
        }()
        let weeklyPayload: (remainingPercent: Double, resetsAt: Date?)? = {
            guard weeklyDraft.hasPercentInput,
                  let rem = weeklyDraft.remainingPercent(inputMode: inputMode)
            else { return nil }
            return (rem, weeklyDraft.resolvedResetDate(kind: .weekly, now: now))
        }()
        appState.saveManualQuota(for: app, fiveHour: fiveHourPayload, weekly: weeklyPayload, now: now)
        dismiss()
        onDone?()
    }

    private func formatPreviewTime(_ date: Date, now: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = Calendar.current.isDate(date, inSameDayAs: now) ? "HH:mm" : "MM-dd HH:mm"
        return formatter.string(from: date)
    }
}
