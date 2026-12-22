import XCTest
@testable import CCBar

final class QuotaParsingTests: XCTestCase {
    override func setUp() {
        super.setUp()
        // 只重置内存价格并禁用网络，计价断言基于内置表，不写用户价格缓存。
        PricingCatalogStore.shared.resetCatalogForTesting()
    }

    func testCodexNormalResponseKeepsFiveHourPrimaryAndWeeklySecondary() {
        let fetched = CodexQuotaClient.parse(root: codexRoot(
            primarySeconds: 18_000,
            secondarySeconds: 604_800
        ))

        XCTAssertEqual(fetched.snapshot.primaryLimit?.kind, .fiveHour)
        XCTAssertEqual(fetched.snapshot.secondaryLimit?.kind, .weekly)
        XCTAssertEqual(fetched.snapshot.primaryWindow?.remainingPercent, 68)
    }

    // MARK: - Antigravity retrieveUserQuota buckets

    private func antigravityBucket(
        modelId: String,
        remaining: Double,
        reset: String? = nil,
        bucketId: String? = nil,
        tokenType: String? = "WTUS"
    ) -> [String: Any] {
        var b: [String: Any] = ["modelId": modelId, "remainingFraction": remaining]
        if let tokenType { b["tokenType"] = tokenType }
        if let reset { b["resetTime"] = reset }
        if let bucketId { b["bucketId"] = bucketId }
        return b
    }

    private func antigravityFetch(buckets: [[String: Any]], at time: Date = Date(timeIntervalSince1970: 1_750_000_000)) -> AntigravityQuotaClient.Fetched {
        AntigravityQuotaClient.parse(root: ["buckets": buckets], fetchedAt: time)
    }

    // MARK: - Antigravity retrieveUserQuotaSummary groups（真实 free-tier 响应）

    /// 真实 `retrieveUserQuotaSummary`（免费版账号实测，2026-09-02）：
    /// Gemini Models 组含 gemini-weekly（已用 15.6%）/ gemini-5h；
    /// Claude and GPT models 组含 3p-weekly（已用 33.8%）/ 3p-5h。
    private func antigravitySummaryGroups() -> [[String: Any]] {
        [
            [
                "description": "Models within this group: Gemini Flash, Gemini Pro",
                "displayName": "Gemini Models",
                "buckets": [
                    [
                        "bucketId": "gemini-weekly",
                        "displayName": "Weekly Limit Remaining",
                        "description": "You have used some of your weekly limit, it will fully refresh in 6 days.",
                        "remainingFraction": 0.8439504,
                        "resetTime": "2026-09-08T07:27:48Z",
                        "window": "weekly",
                    ],
                    [
                        "bucketId": "gemini-5h",
                        "displayName": "Five Hour Limit Remaining",
                        "description": "",
                        "remainingFraction": 1,
                        "resetTime": "2026-09-02T11:23:08Z",
                        "window": "5h",
                    ],
                ],
            ],
            [
                "description": "Models within this group: Claude Opus, Claude Sonnet, GPT-OSS",
                "displayName": "Claude and GPT models",
                "buckets": [
                    [
                        "bucketId": "3p-weekly",
                        "displayName": "Weekly Limit Remaining",
                        "description": "You have used some of your weekly limit, it will fully refresh in 6 days, 2 hours.",
                        "remainingFraction": 0.6616248,
                        "resetTime": "2026-09-08T09:29:14Z",
                        "window": "weekly",
                    ],
                    [
                        "bucketId": "3p-5h",
                        "displayName": "Five Hour Limit Remaining",
                        "description": "",
                        "remainingFraction": 1,
                        "resetTime": "2026-09-02T11:50:29Z",
                        "window": "5h",
                    ],
                ],
            ],
        ]
    }

    /// 真实免费版账号的 retrieveUserQuotaSummary：应解析出第三方主 5h、第三方周、
    /// Gemini 5h、Gemini 周四个窗口，且 Gemini 周与第三方周分别落到各自槽位。
    func testAntigravitySummaryGroupsParseFourWindows() {
        let fetched = AntigravityQuotaClient.parse(
            root: ["groups": antigravitySummaryGroups()],
            fetchedAt: Date(timeIntervalSince1970: 1_750_000_000)
        )
        let snap = fetched.snapshot

        // 主条 = Gemini 5h（未用，100%），标签 Gemini 5H；用量为 0 时清空服务端占位重置时间
        XCTAssertEqual(snap.primaryLimit?.kind, .fiveHour)
        XCTAssertEqual(snap.primaryLimit?.displayName, "Gemini 5H")
        XCTAssertEqual(snap.primaryWindow?.usedPercent ?? 0, 0, accuracy: 0.01)
        XCTAssertNil(snap.primaryWindow?.resetsAt)
        // 副条 = Gemini 周（15.6% 已用），标签 Gemini WK
        XCTAssertEqual(snap.secondaryLimit?.kind, .weekly)
        XCTAssertEqual(snap.secondaryLimit?.displayName, "Gemini WK")
        XCTAssertEqual(snap.secondaryWindow?.usedPercent ?? 0, 15.6, accuracy: 0.1)
        XCTAssertEqual(snap.secondaryWindow?.windowSeconds, 7 * 24 * 3600)
        XCTAssertNotNil(snap.secondaryWindow?.resetsAt)
        // 辅助两行 = Claude 5H（未用，100%）+ Claude WK（33.8% 已用）
        XCTAssertEqual(snap.auxiliaryLimits.count, 2)
        XCTAssertEqual(snap.auxiliaryLimits[0].displayName, "Claude 5H")
        XCTAssertEqual(snap.auxiliaryLimits[0].kind, .fiveHour)
        XCTAssertEqual(snap.auxiliaryLimits[0].window.usedPercent ?? 0, 0, accuracy: 0.01)
        XCTAssertNil(snap.auxiliaryLimits[0].window.resetsAt)
        XCTAssertEqual(snap.auxiliaryLimits[1].displayName, "Claude WK")
        XCTAssertEqual(snap.auxiliaryLimits[1].kind, .weekly)
        XCTAssertEqual(snap.auxiliaryLimits[1].window.usedPercent ?? 0, 33.8, accuracy: 0.1)
        XCTAssertEqual(snap.auxiliaryLimits[1].window.windowSeconds, 7 * 24 * 3600)
        // 不再使用 gemini 细行字段
        XCTAssertNil(snap.geminiWindow)
        XCTAssertNil(snap.geminiWeekly)
    }

    private func antigravityGroupsWithArgon(remaining: Double = 0.7531, disabled: Bool = false) -> [[String: Any]] {
        antigravitySummaryGroups() + [[
            "displayName": "Gemini 4 Argon",
            "buckets": [[
                "bucketId": "gemini-argon-wtu-weekly",
                "displayName": "Gemini 4 Argon Weekly Limit",
                "window": "weekly",
                "remainingFraction": remaining,
                "resetTime": "2026-10-26T03:40:17Z",
                "disabled": disabled,
            ]],
        ]]
    }

    func testAntigravityGemini5HIsPrimaryAndArgonIsLast() {
        let snapshot = AntigravityQuotaClient.parse(root: ["groups": antigravityGroupsWithArgon()]).snapshot
        XCTAssertEqual(snapshot.allLimits.map(\.id), [
            "gemini-5h", "gemini-weekly", "claude-5h", "claude-weekly", "gemini-argon-wtu-weekly",
        ])
        XCTAssertEqual(snapshot.allLimits.map(\.displayName), [
            "Gemini 5H", "Gemini WK", "Claude 5H", "Claude WK", "Gemini 4 Argon",
        ])
        XCTAssertEqual(snapshot.primaryLimit?.id, "gemini-5h")
        XCTAssertEqual(snapshot.primaryLimit?.kind, .fiveHour)
        XCTAssertEqual(snapshot.primaryWindow?.remainingPercent ?? 0, 100, accuracy: 0.001)
        XCTAssertEqual(snapshot.secondaryLimit?.id, "gemini-weekly")
        XCTAssertEqual(snapshot.secondaryWindow?.remainingPercent ?? 0, 84.39504, accuracy: 0.001)
        XCTAssertEqual(snapshot.auxiliaryLimits.last?.id, "gemini-argon-wtu-weekly")
        XCTAssertEqual(snapshot.auxiliaryLimits.last?.window.remainingPercent ?? 0, 75.31, accuracy: 0.001)
        XCTAssertEqual(snapshot.weeklyLimit?.id, "gemini-weekly")
        XCTAssertEqual(snapshot.fiveHourLimit?.id, "gemini-5h")
        XCTAssertTrue(snapshot.modelLimits.isEmpty)
        XCTAssertEqual(MenuBarQuotaSelection.limits(in: snapshot, choice: .primary).map(\.id), ["gemini-5h"])
        XCTAssertEqual(MenuBarQuotaSelection.limits(in: snapshot, choice: .weekly).map(\.id), ["gemini-weekly"])
        XCTAssertEqual(MenuBarQuotaSelection.limits(in: snapshot, choice: .both).map(\.id), ["gemini-5h", "gemini-weekly"])
    }

    func testAntigravityCarbonWeeklyStaysSeparateFromSharedGeminiWeekly() {
        let groups = antigravityGroupsWithArgon() + [[
            "displayName": "Gemini 4 Carbon",
            "buckets": [[
                "bucketId": "gemini-carbon-wtu-weekly",
                "displayName": "Gemini 4 Carbon Weekly Limit",
                "window": "weekly",
                "remainingFraction": 0.1,
                "resetTime": "2026-11-26T03:40:17Z",
            ]],
        ]]
        let snapshot = AntigravityQuotaClient.parse(root: ["groups": groups]).snapshot
        XCTAssertEqual(snapshot.allLimits.map(\.id), [
            "gemini-5h", "gemini-weekly", "gemini-carbon-wtu-weekly", "claude-5h", "claude-weekly", "gemini-argon-wtu-weekly",
        ])
        XCTAssertEqual(snapshot.primaryLimit?.id, "gemini-5h")
        let shared = snapshot.allLimits.first { $0.id == "gemini-weekly" }
        XCTAssertEqual(shared?.window.remainingPercent ?? 0, 84.39504, accuracy: 0.001, "Carbon 不应并入普通 Gemini 周额度")
        let carbon = snapshot.allLimits.first { $0.id == "gemini-carbon-wtu-weekly" }
        XCTAssertEqual(carbon?.kind, .modelWeekly)
        XCTAssertEqual(carbon?.displayName, "Gemini 4 Carbon")
        XCTAssertEqual(carbon?.window.remainingPercent ?? 0, 10, accuracy: 0.001)

        let withoutArgon = AntigravityQuotaClient.parse(root: ["groups": antigravitySummaryGroups() + [groups.last!]]).snapshot
        XCTAssertEqual(withoutArgon.primaryLimit?.id, "gemini-5h", "没有 Argon 时 Carbon 不抢主条")
        XCTAssertEqual(withoutArgon.auxiliaryLimits.first?.id, "gemini-carbon-wtu-weekly")
    }

    func testAntigravityDisabledOrInvalidArgonDoesNotReplaceSharedWeeklyQuota() {
        for groups in [
            antigravityGroupsWithArgon(disabled: true),
            antigravityGroupsWithArgon(remaining: .nan),
            antigravityGroupsWithArgon(remaining: -0.1),
            antigravityGroupsWithArgon(remaining: 1.1),
            antigravitySummaryGroups(), // Ultra 等没有独立 Argon 桶时保留四个共享窗口。
        ] {
            let snapshot = AntigravityQuotaClient.parse(root: ["groups": groups]).snapshot
            XCTAssertEqual(snapshot.allLimits.count, 4)
            XCTAssertEqual(snapshot.primaryLimit?.id, "gemini-5h")
            XCTAssertEqual(snapshot.secondaryLimit?.id, "gemini-weekly")
            XCTAssertEqual(snapshot.secondaryWindow?.remainingPercent ?? 0, 84.39504, accuracy: 0.001)
        }
    }

    func testAntigravityArgonRemainsVisibleWhenExhaustedOrMissingReset() throws {
        var groups = antigravityGroupsWithArgon(remaining: 0)
        var argon = try XCTUnwrap(groups.last?["buckets"] as? [[String: Any]])
        argon[0].removeValue(forKey: "resetTime")
        groups[groups.count - 1]["buckets"] = argon
        let snapshot = AntigravityQuotaClient.parse(root: ["groups": groups]).snapshot
        let parsedArgon = try XCTUnwrap(snapshot.allLimits.last)
        XCTAssertEqual(parsedArgon.id, "gemini-argon-wtu-weekly")
        XCTAssertEqual(parsedArgon.window.remainingPercent, 0)
        XCTAssertNil(parsedArgon.window.resetsAt)
        XCTAssertEqual(snapshot.allLimits.count, 5)
    }

    func testAntigravityReordersLegacyCachedSnapshotWithArgonPrimary() {
        let current = AntigravityQuotaClient.parse(root: ["groups": antigravityGroupsWithArgon()]).snapshot
        let argon = current.allLimits.last!
        let legacy = QuotaSnapshot(
            app: .antigravity,
            primaryLimit: argon,
            secondaryLimit: current.primaryLimit,
            auxiliaryLimits: [current.secondaryLimit!] + current.auxiliaryLimits.dropLast(),
            planType: current.planType,
            fetchedAt: current.fetchedAt
        )
        let reordered = AntigravityQuotaClient.reorderedGroupedSnapshot(legacy)
        XCTAssertEqual(reordered.allLimits.map(\.id), [
            "gemini-5h", "gemini-weekly", "claude-5h", "claude-weekly", "gemini-argon-wtu-weekly",
        ])
        XCTAssertEqual(reordered.primaryLimit?.id, "gemini-5h")
        XCTAssertEqual(reordered.secondaryLimit?.id, "gemini-weekly")
        XCTAssertEqual(reordered.auxiliaryLimits.last?.id, "gemini-argon-wtu-weekly")
    }

    func testAntigravityFiveRowsRoundTripThroughSnapshotCache() throws {
        let snapshot = AntigravityQuotaClient.parse(root: ["groups": antigravityGroupsWithArgon()]).snapshot
        let data = try JSONEncoder().encode(snapshot)
        XCTAssertEqual(try JSONDecoder().decode(QuotaSnapshot.self, from: data), snapshot)
        let source = try JSONEncoder().encode(QuotaSnapshotSource.antigravityCLI)
        XCTAssertEqual(try JSONDecoder().decode(QuotaSnapshotSource.self, from: source), .antigravityCLI)
    }

    func testAntigravityTimelineStillRecordsSharedGeminiWindowsWithArgonPrimary() {
        let now = Date(timeIntervalSince1970: 1_792_389_600)
        let snapshot = AntigravityQuotaClient.parse(root: ["groups": antigravityGroupsWithArgon()], fetchedAt: now).snapshot
        let payload = QuotaHistoryStore.record(
            payload: QuotaHistoryPayload(dayStart: QuotaHistoryStore.todayStart(now: now)), accountKey: "antigravity:test", app: .antigravity,
            kind: .antigravityPrimary, snapshot: snapshot, sampledAt: now
        )
        XCTAssertEqual(Set(payload.lastSamples.values.map(\.limitID)), ["gemini-5h", "gemini-weekly"])
    }

    func testAntigravityDisabledClaude5HShownAsWeeklyCapOnlyWhenWeeklyExhausted() throws {
        let now = Date(timeIntervalSince1970: 1_792_389_600)
        // 实测 `agy usage --json`：3p-weekly 归零时，3p-5h 会带上 disabled=true、remaining_fraction=1、reset_time=null。
        let cliGroupsExhausted: [[String: Any]] = [
            [
                "name": "Gemini Models",
                "buckets": [
                    ["id": "gemini-weekly", "name": "Weekly Limit Remaining", "window": "weekly", "remaining_fraction": 0.89, "reset_time": "2026-12-20T07:16:34Z"],
                    ["id": "gemini-5h", "name": "Five Hour Limit Remaining", "window": "5h", "remaining_fraction": 0.96, "reset_time": "2026-12-14T12:23:48Z"],
                ],
            ],
            [
                "name": "Claude and GPT models",
                "buckets": [
                    ["id": "3p-weekly", "name": "Weekly Limit Remaining", "window": "weekly", "remaining_fraction": 0, "reset_time": "2026-12-18T13:24:44Z"],
                    ["id": "3p-5h", "name": "Five Hour Limit Remaining", "window": "5h", "disabled": true, "remaining_fraction": 1, "reset_time": NSNull()],
                ],
            ],
        ]
        let cliRoot: [String: Any] = [
            "status": "SUCCESS",
            "command": ["name": "usage", "data": ["groups": cliGroupsExhausted]],
        ]
        let snapshot = try XCTUnwrap(AntigravityQuotaClient.parseCLI(root: cliRoot, fetchedAt: now))
        XCTAssertEqual(snapshot.allLimits.map(\.id), ["gemini-5h", "gemini-weekly", "claude-5h", "claude-weekly"])
        let claude5h = try XCTUnwrap(snapshot.allLimits.first { $0.id == "claude-5h" })
        XCTAssertEqual(claude5h.kind, .fiveHour)
        XCTAssertEqual(claude5h.displayName, "Claude 5H")
        XCTAssertEqual(claude5h.window.remainingPercent, 0, accuracy: 0.001)
        XCTAssertEqual(claude5h.window.usedPercent, 100, accuracy: 0.001)
        XCTAssertNil(claude5h.window.resetsAt)
        XCTAssertEqual(claude5h.window.windowSeconds, 5 * 3600)
        XCTAssertEqual(claude5h.window.isCappedByWeeklyLimit, true)

        // 桶顺序倒转（5h disabled 出现在 weekly 之前）也必须一致，并且保留旧快照时不能把过期前的 5h 重置时间带回来。
        let reversedGroups: [[String: Any]] = [
            [
                "displayName": "Claude and GPT models",
                "buckets": [
                    ["bucketId": "3p-5h", "displayName": "Five Hour Limit Remaining", "window": "5h", "disabled": true, "remainingFraction": 1],
                    ["bucketId": "3p-weekly", "displayName": "Weekly Limit Remaining", "window": "weekly", "remainingFraction": 0, "resetTime": "2026-12-18T13:24:44Z"],
                ],
            ],
        ]
        let claudeOnly = AntigravityQuotaClient.parse(root: ["groups": reversedGroups], fetchedAt: now).snapshot
        XCTAssertEqual(claudeOnly.primaryLimit?.id, "claude-5h")
        XCTAssertEqual(claudeOnly.primaryWindow?.isCappedByWeeklyLimit, true)
        let previousActive = QuotaSnapshot(
            app: .antigravity,
            primaryLimit: QuotaLimit(
                id: "claude-5h",
                kind: .fiveHour,
                displayName: "Claude 5H",
                window: QuotaWindow(usedPercent: 35, resetsAt: now.addingTimeInterval(2 * 3600), windowSeconds: 5 * 3600)
            ),
            secondaryLimit: claudeOnly.secondaryLimit,
            planType: nil,
            fetchedAt: now.addingTimeInterval(-60)
        )
        let preserved = claudeOnly.preservingFutureResetDates(from: previousActive, now: now)
        XCTAssertNil(preserved.primaryWindow?.resetsAt, "受周限停用的 5H 窗口不能继承上一个周期的重置时间")

        // Claude 作为主条进入历史记录时，受周限停用的 5H 不能记成 100->0 消耗。
        let history = QuotaHistoryStore.record(
            payload: QuotaHistoryPayload(dayStart: QuotaHistoryStore.todayStart(now: now)),
            accountKey: "antigravity:test",
            app: .antigravity,
            kind: .antigravityPrimary,
            snapshot: claudeOnly,
            sampledAt: now
        )
        XCTAssertNil(history.lastSamples[QuotaHistoryStore.seriesKey(accountKey: "antigravity:test", limitKind: .fiveHour)])
        XCTAssertEqual(history.lastSamples[QuotaHistoryStore.seriesKey(accountKey: "antigravity:test", limitKind: .weekly)]?.remainingPercent, 0)

        // Codable 兼容往返与缺省旧缓存。
        let encoded = try JSONEncoder().encode(snapshot)
        let decoded = try JSONDecoder().decode(QuotaSnapshot.self, from: encoded)
        XCTAssertEqual(decoded.allLimits.first { $0.id == "claude-5h" }?.window.isCappedByWeeklyLimit, true)

        // 周额度仍有余量（或 Gemini 周耗尽仅带 disabled Argon）时，disabled 桶保持隐藏。
        let stillHasWeekly: [[String: Any]] = [
            cliGroupsExhausted[0],
            [
                "name": "Claude and GPT models",
                "buckets": [
                    ["id": "3p-weekly", "name": "Weekly Limit Remaining", "window": "weekly", "remaining_fraction": 0.4, "reset_time": "2026-12-18T13:24:44Z"],
                    ["id": "3p-5h", "name": "Five Hour Limit Remaining", "window": "5h", "disabled": true, "remaining_fraction": 1],
                ],
            ],
        ]
        let unexhausted = try XCTUnwrap(AntigravityQuotaClient.parseCLI(
            root: ["status": "SUCCESS", "command": ["name": "usage", "data": ["groups": stillHasWeekly]]],
            fetchedAt: now
        ))
        XCTAssertEqual(unexhausted.allLimits.map(\.id), ["gemini-5h", "gemini-weekly", "claude-weekly"])

        // Gemini 对称场景 + 禁用的 Argon 依然跳过。
        let geminiExhausted: [[String: Any]] = [
            [
                "displayName": "Gemini Models",
                "buckets": [
                    ["bucketId": "gemini-weekly", "displayName": "Weekly Limit Remaining", "window": "weekly", "remainingFraction": 0, "resetTime": "2026-12-20T07:16:34Z"],
                    ["bucketId": "gemini-5h", "displayName": "Five Hour Limit Remaining", "window": "5h", "disabled": true, "remainingFraction": 1],
                ],
            ],
            [
                "displayName": "Gemini 4 Argon",
                "buckets": [
                    ["bucketId": "gemini-argon-wtu-weekly", "displayName": "Gemini 4 Argon Weekly Limit", "window": "weekly", "disabled": true, "remainingFraction": 0.5],
                ],
            ],
        ]
        let geminiSnap = AntigravityQuotaClient.parse(root: ["groups": geminiExhausted], fetchedAt: now).snapshot
        XCTAssertEqual(geminiSnap.allLimits.map(\.id), ["gemini-5h", "gemini-weekly"])
        XCTAssertEqual(geminiSnap.primaryWindow?.isCappedByWeeklyLimit, true)

        // 非 5h 的 disabled 桶（如日限桶）即使周限耗尽也必须跳过，不能误判为 5h 受周限停用。
        let nonFiveHourDisabled: [[String: Any]] = [
            [
                "displayName": "Claude and GPT models",
                "buckets": [
                    ["bucketId": "3p-weekly", "displayName": "Weekly Limit Remaining", "window": "weekly", "remainingFraction": 0, "resetTime": "2026-12-18T13:24:44Z"],
                    ["bucketId": "3p-daily", "displayName": "Daily Limit Remaining", "window": "daily", "disabled": true, "remainingFraction": 1],
                ],
            ],
        ]
        let nonFiveHourSnap = AntigravityQuotaClient.parse(root: ["groups": nonFiveHourDisabled], fetchedAt: now).snapshot
        XCTAssertEqual(nonFiveHourSnap.allLimits.map(\.id), ["claude-weekly"])
    }

    func testWeeklyToFiveHourRatioOffsetsInWindowRecoveriesWithoutCrossWindowOffset() {
        let base = Date(timeIntervalSince1970: 1_792_389_600)
        let accountKey = "antigravity:primary:test"
        let firstFiveHourReset = base.addingTimeInterval(5 * 3600)
        let secondFiveHourReset = base.addingTimeInterval(10 * 3600)
        let weeklyReset = base.addingTimeInterval(7 * 24 * 3600)

        func event(
            id: String,
            offset: TimeInterval,
            kind: QuotaLimitKind,
            before: Int,
            after: Int,
            resetsAt: Date?
        ) -> QuotaChangeEvent {
            QuotaChangeEvent(
                id: id,
                accountKey: accountKey,
                app: .antigravity,
                kind: .antigravityPrimary,
                sampledAt: base.addingTimeInterval(offset),
                limitID: kind == .fiveHour ? "gemini-5h" : "gemini-weekly",
                limitKind: kind,
                beforeRemainingPercent: before,
                afterRemainingPercent: after,
                deltaPercent: after - before,
                resetsAt: resetsAt
            )
        }

        let payload = QuotaHistoryPayload(
            dayStart: QuotaHistoryStore.todayStart(now: base),
            events: [
                // 早期单侧周消耗（超过 1 天前），用于触发对齐截断
                event(id: "w0", offset: -48 * 3600, kind: .weekly, before: 80, after: 74, resetsAt: weeklyReset),
                // 消耗前的小幅回升不应抵消后续周消耗
                event(id: "w1", offset: -180, kind: .weekly, before: 74, after: 77, resetsAt: weeklyReset),
                event(id: "f1", offset: 0, kind: .fiveHour, before: 100, after: 82, resetsAt: firstFiveHourReset),
                // 到期后重置回 100% 且 resetsAt 暂缺失，不应把 18% 跨窗恢复从 5H 消耗中扣减
                event(id: "f_reset", offset: 5 * 3600 + 30, kind: .fiveHour, before: 82, after: 100, resetsAt: nil),
                event(id: "f2", offset: 5 * 3600 + 120, kind: .fiveHour, before: 100, after: 93, resetsAt: secondFiveHourReset),
                // 同窗内从 77 -> 74 -> 75 -> 71 的净消耗应为 6%，而不是重复累计的 7%
                event(id: "w2", offset: 120, kind: .weekly, before: 77, after: 74, resetsAt: weeklyReset),
                event(id: "w3", offset: 240, kind: .weekly, before: 74, after: 75, resetsAt: weeklyReset),
                event(id: "w4", offset: 360, kind: .weekly, before: 75, after: 71, resetsAt: weeklyReset),
            ]
        )

        let ratio = QuotaHistoryStore.weeklyToFiveHourRatio(payload: payload, accountKey: accountKey)
        XCTAssertNotNil(ratio)
        XCTAssertEqual(ratio?.fiveHourConsumedPercent, 25)
        XCTAssertEqual(ratio?.weeklyConsumedPercent, 6)
        XCTAssertEqual(ratio?.ratio ?? 0, 25.0 / 6.0, accuracy: 0.001)
    }

    func testCycleStoreWeeklyToFiveHourRatioSkipsPartialTransitionAndHandlesExtraReset() {
        let base = Date(timeIntervalSince1970: 1_792_389_600)
        let accountKey = "antigravity:primary:test"

        func segment(
            id: String,
            startOffset: TimeInterval,
            baseline: Double,
            latest: Double,
            maxUsed: Double,
            reason: QuotaAllowanceSegmentStartReason = .initial
        ) -> QuotaCycleAllowanceSegment {
            let t = base.addingTimeInterval(startOffset)
            return QuotaCycleAllowanceSegment(
                id: id,
                startAt: t,
                endAt: nil,
                baselineUsedPercent: baseline,
                latestUsedPercent: latest,
                maximumUsedPercent: maxUsed,
                firstSampleAt: t,
                lastSampleAt: t,
                startReason: reason
            )
        }

        func cycle(
            id: String,
            kind: QuotaLimitKind,
            startOffset: TimeInterval,
            endOffset: TimeInterval,
            firstSampleOffset: TimeInterval,
            latest: Double,
            segments: [QuotaCycleAllowanceSegment]
        ) -> QuotaCycleRecord {
            QuotaCycleRecord(
                id: id,
                accountKey: accountKey,
                app: .antigravity,
                limitID: kind == .fiveHour ? "gemini-5h" : "gemini-weekly",
                limitKind: kind,
                startAt: base.addingTimeInterval(startOffset),
                endAt: base.addingTimeInterval(endOffset),
                scheduledEndAt: base.addingTimeInterval(endOffset),
                firstSampleAt: base.addingTimeInterval(firstSampleOffset),
                lastSampleAt: base.addingTimeInterval(firstSampleOffset + 3600),
                latestUsedPercent: latest,
                allowanceSegments: segments,
                source: .api,
                boundaryQuality: .observed
            )
        }

        let day: TimeInterval = 24 * 3600
        let hour: TimeInterval = 3600

        let payload = QuotaCyclePayload(
            trackingStartedAt: base.addingTimeInterval(-30 * day),
            records: [
                // 早期过渡周周期：0% 基线且起点早于首个 5H 采样超过 5 小时，应被跳过
                cycle(
                    id: "wk-transition",
                    kind: .weekly,
                    startOffset: -2 * day,
                    endOffset: 0,
                    firstSampleOffset: -12 * hour,
                    latest: 45,
                    segments: [segment(id: "s0", startOffset: -2 * day, baseline: 0, latest: 45, maxUsed: 48)]
                ),
                cycle(
                    id: "fh-in-transition",
                    kind: .fiveHour,
                    startOffset: -12 * hour,
                    endOffset: -7 * hour,
                    firstSampleOffset: -12 * hour,
                    latest: 50,
                    segments: [segment(id: "sf0", startOffset: -12 * hour, baseline: 0, latest: 50, maxUsed: 50)]
                ),
                // 完整覆盖周周期：含一次 extraReset（首段 40%，重置回 10% 后用至 20% -> 总净耗 50%）
                cycle(
                    id: "wk-full",
                    kind: .weekly,
                    startOffset: 0,
                    endOffset: 7 * day,
                    firstSampleOffset: 600,
                    latest: 20,
                    segments: [
                        segment(id: "s1", startOffset: 0, baseline: 0, latest: 40, maxUsed: 40, reason: .initial),
                        segment(id: "s2", startOffset: 2 * day, baseline: 10, latest: 20, maxUsed: 22, reason: .extraReset),
                    ]
                ),
                // 周期内小幅回升时，取末段 latestUsedPercent（120 + 80 = 200）
                cycle(
                    id: "fh-full-1",
                    kind: .fiveHour,
                    startOffset: 1 * hour,
                    endOffset: 6 * hour,
                    firstSampleOffset: 1 * hour,
                    latest: 120,
                    segments: [segment(id: "sf1", startOffset: 1 * hour, baseline: 0, latest: 120, maxUsed: 125)]
                ),
                cycle(
                    id: "fh-full-2",
                    kind: .fiveHour,
                    startOffset: 1 * day,
                    endOffset: 1 * day + 5 * hour,
                    firstSampleOffset: 1 * day,
                    latest: 80,
                    segments: [segment(id: "sf2", startOffset: 1 * day, baseline: 0, latest: 80, maxUsed: 80)]
                ),
            ]
        )

        let ratio = QuotaCycleStore.weeklyToFiveHourRatio(
            payload: payload,
            accountKey: accountKey,
            now: base.addingTimeInterval(3 * day)
        )
        XCTAssertNotNil(ratio)
        XCTAssertEqual(ratio?.fiveHourConsumedPercent, 200)
        XCTAssertEqual(ratio?.weeklyConsumedPercent, 50)
        XCTAssertEqual(ratio?.ratio ?? 0, 4.0, accuracy: 0.001)
    }

    /// 无前缀（缺 gemini-/3p-）的旧结构：靠组 displayName 区分 Gemini 与第三方。
    func testAntigravitySummaryGroupsFallbackToGroupNameWhenPrefixMissing() {
        let groups: [[String: Any]] = [
            ["displayName": "Gemini Models", "buckets": [
                ["bucketId": "week", "window": "weekly", "remainingFraction": 0.9],
                ["bucketId": "five_hour", "window": "5h", "remainingFraction": 0.8],
            ]],
            ["displayName": "Claude and GPT models", "buckets": [
                ["bucketId": "week", "window": "weekly", "remainingFraction": 0.7],
                ["bucketId": "five_hour", "window": "5h", "remainingFraction": 0.6],
            ]],
        ]
        let fetched = AntigravityQuotaClient.parse(root: ["groups": groups], fetchedAt: Date(timeIntervalSince1970: 1_750_000_000))
        let snap = fetched.snapshot

        // 主条 = Gemini 5h（20% used）
        XCTAssertEqual(snap.primaryWindow?.usedPercent ?? 0, 20, accuracy: 0.01)
        XCTAssertEqual(snap.primaryLimit?.displayName, "Gemini 5H")
        // 副条 = Gemini WK（10% used）
        XCTAssertEqual(snap.secondaryWindow?.usedPercent ?? 0, 10, accuracy: 0.01)
        XCTAssertEqual(snap.secondaryLimit?.displayName, "Gemini WK")
        // 辅助 = Claude 5H（40% used）+ Claude WK（30% used）
        XCTAssertEqual(snap.auxiliaryLimits.map(\.displayName), ["Claude 5H", "Claude WK"])
        XCTAssertEqual(snap.auxiliaryLimits[0].window.usedPercent ?? 0, 40, accuracy: 0.01)
        XCTAssertEqual(snap.auxiliaryLimits[1].window.usedPercent ?? 0, 30, accuracy: 0.01)
    }

    /// Pro 账号会同时返回基础 currentTier=free-tier；会员身份应取 paidTier。
    func testAntigravityLoadCodeAssistPrefersPaidTierOverCurrentTier() {
        let root: [String: Any] = [
            "currentTier": ["id": "free-tier", "name": "Antigravity"],
            "paidTier": ["id": "g1-pro-tier", "name": "Google AI Pro"],
        ]
        let fetched = AntigravityQuotaClient.parse(root: root, fetchedAt: Date(timeIntervalSince1970: 1_750_000_000))
        XCTAssertEqual(fetched.snapshot.planType, "Google AI Pro")
    }

    /// 没有付费订阅时仍保留 currentTier 作为套餐兜底；free-tier 显示为 Free。
    func testAntigravityLoadCodeAssistFallsBackToCurrentTier() {
        let root: [String: Any] = [
            "currentTier": ["id": "free-tier", "name": "Antigravity"],
        ]
        let fetched = AntigravityQuotaClient.parse(root: root, fetchedAt: Date(timeIntervalSince1970: 1_750_000_000))
        XCTAssertEqual(fetched.snapshot.planType, "Free")
    }

    /// 免费账号的 paidTier 也是 free-tier（名为 Antigravity Starter Quota），显示为 Free。
    func testAntigravityLoadCodeAssistShowsFreePaidTierAsFree() {
        let root: [String: Any] = [
            "currentTier": ["id": "free-tier", "name": "Antigravity"],
            "paidTier": ["id": "free-tier", "name": "Antigravity Starter Quota"],
        ]
        let fetched = AntigravityQuotaClient.parse(root: root, fetchedAt: Date(timeIntervalSince1970: 1_750_000_000))
        XCTAssertEqual(fetched.snapshot.planType, "Free")
    }

    /// 服务端未给 resetTime 时只展示额度，不按窗口长度虚构重置时间。
    func testAntigravitySummaryDoesNotSynthesizeMissingResetTime() {
        let groups: [[String: Any]] = [[
            "displayName": "Gemini Models",
            "buckets": [[
                "bucketId": "gemini-5h",
                "window": "5h",
                "remainingFraction": 1.0,
            ]],
        ]]
        let fetched = AntigravityQuotaClient.parse(root: ["groups": groups], fetchedAt: Date(timeIntervalSince1970: 1_750_000_000))
        XCTAssertEqual(fetched.snapshot.primaryWindow?.usedPercent, 0)
        XCTAssertNil(fetched.snapshot.primaryWindow?.resetsAt)
    }

    /// 窗口未开始时服务端仍可能返回占位 resetTime（包括「请求时刻 + 窗口时长」和旧周期结束后过渡期内的
    /// 「旧重置时刻 + 窗口时长」）：只要用量为 0，解析时统一清空，刷新合并时也不沿用旧快照里的占位值；
    /// 已有用量的窗口保留服务端重置时间。
    func testAntigravityClearsPlaceholderResetForUnstartedWindow() throws {
        let fetchedAt = Date(timeIntervalSince1970: 1_750_000_000)
        let iso = ISO8601DateFormatter()
        func groups(fiveHourRemaining: Double = 1.0, fiveHourReset: Date, weeklyRemaining: Double) -> [[String: Any]] {
            [[
                "displayName": "Gemini Models",
                "buckets": [
                    [
                        "bucketId": "gemini-5h",
                        "window": "5h",
                        "remainingFraction": fiveHourRemaining,
                        "resetTime": iso.string(from: fiveHourReset),
                    ],
                    [
                        "bucketId": "gemini-weekly",
                        "window": "weekly",
                        "remainingFraction": weeklyRemaining,
                        "resetTime": iso.string(from: fetchedAt.addingTimeInterval(7 * 24 * 3600 - 6)),
                    ],
                ],
            ]]
        }

        let fresh = AntigravityQuotaClient.parse(
            root: ["groups": groups(fiveHourReset: fetchedAt.addingTimeInterval(5 * 3600 - 6), weeklyRemaining: 0.8)],
            fetchedAt: fetchedAt
        ).snapshot
        XCTAssertNil(fresh.primaryWindow?.resetsAt)
        XCTAssertNotNil(fresh.secondaryWindow?.resetsAt)

        let unusedWeekly = AntigravityQuotaClient.parse(
            root: ["groups": groups(fiveHourReset: fetchedAt.addingTimeInterval(5 * 3600 - 6), weeklyRemaining: 1.0)],
            fetchedAt: fetchedAt
        ).snapshot
        XCTAssertNil(unusedWeekly.secondaryWindow?.resetsAt)

        // 旧周期刚结束的过渡期内，服务端在 100% 剩余时仍返回「旧重置时刻 + 5h」（差值大于 120s）：同样应清空。
        let rolloverReset = fetchedAt.addingTimeInterval(5 * 3600 - 216)
        let unusedRollover = AntigravityQuotaClient.parse(
            root: ["groups": groups(fiveHourRemaining: 1.0, fiveHourReset: rolloverReset, weeklyRemaining: 0.8)],
            fetchedAt: fetchedAt
        ).snapshot
        XCTAssertNil(unusedRollover.primaryWindow?.resetsAt)

        // 已有实际消耗时，保留服务端返回的重置时间。
        let usedRollover = AntigravityQuotaClient.parse(
            root: ["groups": groups(fiveHourRemaining: 0.98, fiveHourReset: rolloverReset, weeklyRemaining: 0.8)],
            fetchedAt: fetchedAt
        ).snapshot
        XCTAssertEqual(
            try XCTUnwrap(usedRollover.primaryWindow?.resetsAt).timeIntervalSince1970,
            rolloverReset.timeIntervalSince1970,
            accuracy: 1
        )

        // 旧版缓存中即使曾把未用窗口带上了未来的重置时间，新快照合并时也不得带回。
        let legacyCached = QuotaSnapshot(
            app: .antigravity,
            primaryLimit: QuotaLimit(
                id: "gemini-5h",
                kind: .fiveHour,
                displayName: "Gemini 5H",
                window: QuotaWindow(usedPercent: 0, resetsAt: rolloverReset, windowSeconds: 5 * 3600),
                isActive: nil
            ),
            secondaryLimit: fresh.secondaryLimit,
            planType: nil,
            fetchedAt: fetchedAt.addingTimeInterval(-300)
        )
        XCTAssertNil(fresh.preservingFutureResetDates(from: legacyCached, now: fetchedAt).primaryWindow?.resetsAt)
    }

    /// Free 账号真实响应：第三方（Claude/GPT）模型与 Gemini 模型各有 5h 轮换 reset，
    /// 内部桶（chat_/tab_ 等无 reset、remaining=1）不代表额度窗口。
    func testAntigravityRetrieveUserQuotaBucketsClassifiesThirdPartyAndGemini() {
        let fetched = antigravityFetch(buckets: [
            antigravityBucket(modelId: "chat_20706", remaining: 1),
            antigravityBucket(modelId: "chat_23310", remaining: 1),
            antigravityBucket(modelId: "claude-opus-4-6-thinking", remaining: 0.55, reset: "2026-09-02T11:04:10Z"),
            antigravityBucket(modelId: "gpt-oss-120b-medium", remaining: 0.8, reset: "2026-09-02T11:04:10Z"),
            antigravityBucket(modelId: "gemini-2.5-pro", remaining: 0.97, reset: "2026-09-02T06:23:08Z"),
            antigravityBucket(modelId: "gemini-3.5-flash-low", remaining: 0.97, reset: "2026-09-02T06:23:08Z"),
        ])

        // 第三方 5h 主条：Claude 更紧张（45% used）
        XCTAssertEqual(fetched.snapshot.primaryLimit?.kind, .fiveHour)
        XCTAssertEqual(fetched.snapshot.primaryWindow?.usedPercent ?? 0, 45, accuracy: 0.01)
        XCTAssertNotNil(fetched.snapshot.primaryWindow?.resetsAt)
        // Gemini 轮换 5h（remaining 96.7 → 3.3% used）
        XCTAssertEqual(fetched.snapshot.geminiWindow?.usedPercent ?? 0, 3, accuracy: 0.01)
        XCTAssertNotNil(fetched.snapshot.geminiWindow?.resetsAt)
        // 内部 / 未消耗桶不产生窗口
        XCTAssertNil(fetched.snapshot.geminiWeekly)
        XCTAssertNil(fetched.snapshot.secondaryLimit)
        XCTAssertNil(fetched.snapshot.weekly)
    }

    /// 未消耗（remaining=1 且无 reset）的第三方桶，不应被当成有效额度窗口。
    func testAntigravityRetrieveUserQuotaIgnoresUnconsumedPlaceholders() {
        let fetched = antigravityFetch(buckets: [
            antigravityBucket(modelId: "claude-sonnet-4-6", remaining: 1),
            antigravityBucket(modelId: "gemini-2.5-pro", remaining: 1),
        ])

        XCTAssertNil(fetched.snapshot.primaryLimit)
        XCTAssertNil(fetched.snapshot.secondaryLimit)
        XCTAssertNil(fetched.snapshot.geminiWindow)
        XCTAssertNil(fetched.snapshot.geminiWeekly)
    }

    /// 同一窗口多个模型：只取最紧张（remaining 最小）的一个作为主额度。
    func testAntigravityRetrieveUserQuotaTakesTightestBucket() {
        let fetched = antigravityFetch(buckets: [
            antigravityBucket(modelId: "claude-sonnet-4-6", remaining: 0.85, reset: "2026-09-02T11:04:10Z"),
            antigravityBucket(modelId: "claude-opus-4-6-thinking", remaining: 0.45, reset: "2026-09-02T11:04:10Z"),
        ])

        XCTAssertEqual(fetched.snapshot.primaryLimit?.kind, .fiveHour)
        XCTAssertEqual(fetched.snapshot.primaryWindow?.usedPercent ?? 0, 55, accuracy: 0.01)
    }

    /// quota 桶同时有 5h 与周额度：主条为 5h，周额度落在 secondary 而不是被丢掉。
    func testAntigravityRetrieveUserQuotaWeeklyFillsSecondarySlot() {
        let fetched = antigravityFetch(buckets: [
            antigravityBucket(modelId: "claude-opus-4-6-thinking", remaining: 0.55, reset: "2026-09-02T11:04:10Z"),
            antigravityBucket(modelId: "gemini-2.5-pro", remaining: 0.97, reset: "2026-09-02T06:23:08Z"),
            antigravityBucket(modelId: "claude-opus-4-6", remaining: 0.9, reset: "2026-09-07T00:00:00Z", bucketId: "WEEKLY"),
        ])

        XCTAssertEqual(fetched.snapshot.primaryLimit?.kind, .fiveHour)
        XCTAssertEqual(fetched.snapshot.primaryWindow?.usedPercent ?? 0, 45, accuracy: 0.01)
        XCTAssertEqual(fetched.snapshot.secondaryLimit?.kind, .weekly)
        XCTAssertEqual(fetched.snapshot.secondaryWindow?.usedPercent ?? 0, 10, accuracy: 0.01)
        XCTAssertEqual(fetched.snapshot.weekly?.usedPercent ?? 0, 10, accuracy: 0.01)
    }

    func testCodexTemporaryWeeklyOnlyResponseUsesWeeklyAsPrimary() {
        let fetched = CodexQuotaClient.parse(root: codexRoot(
            primarySeconds: 604_800,
            secondarySeconds: nil
        ))

        XCTAssertEqual(fetched.snapshot.primaryLimit?.kind, .weekly)
        XCTAssertNil(fetched.snapshot.secondaryLimit)
        XCTAssertNil(fetched.snapshot.fiveHour)
        XCTAssertEqual(fetched.snapshot.weekly?.remainingPercent, 68)
    }

    func testCodexUnknownWindowDoesNotPretendToBeFiveHour() {
        let fetched = CodexQuotaClient.parse(root: codexRoot(
            primarySeconds: 86_400,
            secondarySeconds: nil
        ))

        XCTAssertEqual(fetched.snapshot.primaryLimit?.kind, .unknown)
        XCTAssertNil(fetched.snapshot.fiveHour)
        XCTAssertNil(fetched.snapshot.weekly)
    }

    func testCursorSummaryMapsStableTotalAutoAndAPILimits() throws {
        let data = Data("""
        {
          "billingCycleStart": "2026-08-01T00:00:00Z",
          "billingCycleEnd": "2026-09-01T00:00:00Z",
          "membershipType": "pro_plus",
          "limitType": "individual",
          "isUnlimited": false,
          "individualUsage": {
            "plan": {
              "used": 2500,
              "limit": 20000,
              "totalPercentUsed": 12.5,
              "autoPercentUsed": 4.25,
              "apiPercentUsed": 8.25
            }
          }
        }
        """.utf8)

        let fetchedAt = Date(timeIntervalSince1970: 1_000)
        let snapshot = try CursorQuotaClient.parse(data: data, fetchedAt: fetchedAt)

        XCTAssertEqual(snapshot.app, .cursor)
        XCTAssertEqual(snapshot.primaryLimit?.id, "cursor-total")
        XCTAssertEqual(snapshot.secondaryLimit?.id, "cursor-auto")
        XCTAssertEqual(snapshot.auxiliaryLimits.map(\.id), ["cursor-api"])
        XCTAssertEqual(snapshot.primaryLimit?.window.usedPercent, 12.5)
        XCTAssertEqual(snapshot.secondaryLimit?.window.usedPercent, 4.25)
        XCTAssertEqual(snapshot.auxiliaryLimits.first?.window.usedPercent, 8.25)
        XCTAssertEqual(snapshot.primaryLimit?.window.windowSeconds, 31 * 24 * 60 * 60)
        XCTAssertEqual(snapshot.planType, "Pro Plus")
        XCTAssertEqual(snapshot.isUnlimited, false)
        XCTAssertEqual(snapshot.fetchedAt, fetchedAt)
    }

    func testCursorTeamPooledLimitTakesPrecedenceOverPlanTotal() throws {
        let data = Data("""
        {
          "limitType": "team",
          "individualUsage": {
            "plan": {"totalPercentUsed": 12}
          },
          "teamUsage": {
            "pooled": {"enabled": true, "used": 250, "limit": 1000, "remaining": 750}
          }
        }
        """.utf8)

        let snapshot = try CursorQuotaClient.parse(data: data)

        XCTAssertEqual(snapshot.primaryLimit?.window.usedPercent, 25)
    }

    func testCursorPlanRatioFallsBackWhenTotalPercentIsMissing() throws {
        let data = Data("""
        {
          "individualUsage": {
            "plan": {"used": "375", "limit": "1500"}
          }
        }
        """.utf8)

        let snapshot = try CursorQuotaClient.parse(data: data)

        XCTAssertEqual(snapshot.primaryLimit?.window.usedPercent, 25)
    }

    func testCursorDoesNotInferTotalFromAutoAndAPI() throws {
        let data = Data("""
        {
          "individualUsage": {
            "plan": {"autoPercentUsed": 10, "apiPercentUsed": 30}
          }
        }
        """.utf8)

        let snapshot = try CursorQuotaClient.parse(data: data)

        XCTAssertNil(snapshot.primaryLimit)
        XCTAssertEqual(snapshot.secondaryLimit?.id, "cursor-auto")
        XCTAssertEqual(snapshot.auxiliaryLimits.first?.id, "cursor-api")
    }

    /// Free 账号的真实响应里 totalPercentUsed 是 1、apiPercentUsed 是 0。
    /// JSON 数字 0 / 1 解析出的 NSNumber 会命中 `is Bool` 桥接，早期实现把这两档整个丢掉，
    /// Popover 只剩 AUTO，Total 位退化成 "--" / "CURRENT"。
    func testCursorFreePlanKeepsZeroAndOnePercentLimits() throws {
        let data = Data("""
        {
          "billingCycleStart": "2026-08-22T07:26:49.214Z",
          "billingCycleEnd": "2026-09-22T07:26:49.214Z",
          "membershipType": "free",
          "limitType": "user",
          "isUnlimited": false,
          "individualUsage": {
            "plan": {
              "enabled": true,
              "used": 0,
              "limit": 0,
              "remaining": 0,
              "autoPercentUsed": 2,
              "apiPercentUsed": 0,
              "totalPercentUsed": 1
            }
          },
          "teamUsage": {}
        }
        """.utf8)

        let snapshot = try CursorQuotaClient.parse(data: data)

        XCTAssertEqual(snapshot.primaryLimit?.id, "cursor-total")
        XCTAssertEqual(snapshot.primaryLimit?.window.usedPercent, 1)
        XCTAssertEqual(snapshot.secondaryLimit?.window.usedPercent, 2)
        XCTAssertEqual(snapshot.auxiliaryLimits.map(\.id), ["cursor-api"])
        XCTAssertEqual(snapshot.auxiliaryLimits.first?.window.usedPercent, 0)
        XCTAssertEqual(snapshot.planType, "Free")
        XCTAssertEqual(snapshot.isUnlimited, false)
    }

    func testCursorUnlimitedDoesNotFabricateZeroPercent() throws {
        let data = Data("""
        {
          "membershipType": "enterprise",
          "isUnlimited": true
        }
        """.utf8)

        let snapshot = try CursorQuotaClient.parse(data: data)

        XCTAssertNil(snapshot.primaryLimit)
        XCTAssertEqual(snapshot.isUnlimited, true)
        XCTAssertEqual(snapshot.planType, "Enterprise")
    }

    func testQuotaSnapshotWithoutCursorFieldsKeepsBackwardCompatibleDefaults() throws {
        let data = Data("""
        {
          "app": "codex",
          "primaryLimit": null,
          "secondaryLimit": null,
          "modelLimits": [],
          "planType": "plus",
          "fetchedAt": 0
        }
        """.utf8)

        let snapshot = try JSONDecoder().decode(QuotaSnapshot.self, from: data)

        XCTAssertTrue(snapshot.auxiliaryLimits.isEmpty)
        XCTAssertNil(snapshot.isUnlimited)
    }

    func testCursorQuotaCacheRoundTripsAccountBinding() throws {
        let snapshot = QuotaSnapshot(
            app: .cursor,
            primaryLimit: nil,
            secondaryLimit: nil,
            planType: "Pro",
            fetchedAt: Date(timeIntervalSince1970: 1_000)
        )
        let payload = QuotaCachePayload(providers: [
            .cursor: QuotaCacheRecord(
                snapshot: snapshot,
                source: .api,
                updatedAt: Date(timeIntervalSince1970: 1_000),
                accountID: "cursor-user"
            ),
        ])

        let data = try JSONEncoder().encode(payload)
        let decoded = try JSONDecoder().decode(QuotaCachePayload.self, from: data)

        XCTAssertEqual(decoded.version, QuotaCachePayload.currentVersion)
        XCTAssertEqual(decoded.cursor?.accountID, "cursor-user")
        XCTAssertEqual(decoded.cursor?.snapshot, snapshot)
    }

    func testLegacyCursorQuotaCacheWithoutAccountBindingStillDecodes() throws {
        let data = Data("""
        {
          "version": 3,
          "providers": {
            "cursor": {
              "snapshot": {
                "app": "cursor",
                "primaryLimit": null,
                "secondaryLimit": null,
                "modelLimits": [],
                "planType": "Pro",
                "fetchedAt": 0
              },
              "source": "api",
              "updatedAt": 0
            }
          }
        }
        """.utf8)

        let payload = try JSONDecoder().decode(QuotaCachePayload.self, from: data)

        XCTAssertEqual(payload.version, QuotaCachePayload.currentVersion)
        XCTAssertEqual(payload.cursor?.snapshot.app, .cursor)
        XCTAssertNil(payload.cursor?.accountID)
    }

    func testCursorAuxiliaryLimitCarriesForwardFutureReset() {
        let now = Date(timeIntervalSince1970: 1_000)
        let reset = Date(timeIntervalSince1970: 2_000)
        let previous = QuotaSnapshot(
            app: .cursor,
            primaryLimit: nil,
            secondaryLimit: nil,
            auxiliaryLimits: [QuotaLimit(
                id: "cursor-api",
                kind: .unknown,
                displayName: "API",
                window: QuotaWindow(usedPercent: 1, resetsAt: reset, windowSeconds: 1000),
                isActive: nil
            )],
            planType: "Pro",
            fetchedAt: now
        )
        let current = QuotaSnapshot(
            app: .cursor,
            primaryLimit: nil,
            secondaryLimit: nil,
            auxiliaryLimits: [QuotaLimit(
                id: "cursor-api",
                kind: .unknown,
                displayName: "API",
                window: QuotaWindow(usedPercent: 2, resetsAt: nil, windowSeconds: 1000),
                isActive: nil
            )],
            planType: "Pro",
            fetchedAt: now
        )

        let preserved = current.preservingFutureResetDates(from: previous, now: now)

        XCTAssertEqual(preserved.auxiliaryLimits.first?.window.resetsAt, reset)
    }

    func testClaudeMergesLegacyWindowsAndDynamicFableLimit() {
        let root: [String: Any] = [
            "five_hour": ["utilization": 2.0, "resets_at": "2026-07-13T02:30:00.424333+00:00"],
            "seven_day": ["utilization": 0.0, "resets_at": NSNull()],
            "seven_day_opus": NSNull(),
            "seven_day_sonnet": NSNull(),
            "limits": [
                [
                    "kind": "session",
                    "percent": 2,
                    "resets_at": "2026-07-13T02:30:00.424333+00:00",
                    "is_active": true,
                    "scope": NSNull(),
                ],
                [
                    "kind": "weekly_all",
                    "percent": 0,
                    "resets_at": NSNull(),
                    "is_active": false,
                    "scope": NSNull(),
                ],
                [
                    "kind": "weekly_scoped",
                    "percent": 0,
                    "resets_at": NSNull(),
                    "is_active": false,
                    "scope": [
                        "model": ["display_name": "Fable", "id": NSNull()],
                        "surface": NSNull(),
                    ],
                ],
            ],
        ]

        let snapshot = ClaudeQuotaClient.parse(root: root)

        XCTAssertEqual(snapshot.primaryLimit?.kind, .fiveHour)
        XCTAssertEqual(snapshot.secondaryLimit?.kind, .weekly)
        XCTAssertEqual(snapshot.modelLimits.count, 1)
        XCTAssertEqual(snapshot.modelLimits.first?.displayName, "Fable")
        XCTAssertEqual(snapshot.modelLimits.first?.kind, .modelWeekly)
        XCTAssertEqual(snapshot.modelLimits.first?.window.remainingPercent, 100)
    }

    func testClaudeProfilePlanNameShowsPlanFamily() {
        func plan(_ type: String?, _ tier: String?) -> String? {
            var organization: [String: Any] = [:]
            organization["organization_type"] = type
            organization["rate_limit_tier"] = tier
            return ClaudeQuotaClient.parsePlanName(root: ["organization": organization])
        }

        XCTAssertEqual(plan("claude_pro", "default_claude_ai"), "Pro")
        XCTAssertEqual(plan("claude_max", "default_claude_max_5x"), "Max")
        XCTAssertEqual(plan("claude_max", "default_claude_max_20x"), "Ultra")
        XCTAssertEqual(plan("claude_ultra", nil), "Ultra")
        XCTAssertEqual(plan("claude_team", nil), "Team")
        XCTAssertNil(plan(nil, nil))
        XCTAssertEqual(
            ClaudeQuotaClient.parsePlanName(root: ["account": ["has_claude_max": true]]),
            "Max"
        )

        let profile = ClaudeQuotaClient.parseProfile(root: [
            "account": ["email": "user@example.com", "has_claude_pro": true],
        ])
        XCTAssertEqual(profile, .init(planName: "Pro", email: "user@example.com"))
        XCTAssertNil(ClaudeQuotaClient.parseProfile(root: ["account": ["email": ""]]).email)
    }

    func testCodexPlanNameFollowsOfficialFamilies() {
        XCTAssertEqual(CodexAccount.planName("plus"), "Plus")
        XCTAssertEqual(CodexAccount.planName("prolite"), "Pro")
        XCTAssertEqual(CodexAccount.planName("pro"), "Pro")
        XCTAssertEqual(CodexAccount.planName("promax"), "Pro")
        XCTAssertEqual(CodexAccount.planName("team"), "Business")
        XCTAssertEqual(CodexAccount.planName("self_serve_business_prolite"), "Business")
        XCTAssertEqual(CodexAccount.planName("business"), "Enterprise")
        XCTAssertEqual(CodexAccount.planName("enterprise_cbp_automation"), "Enterprise")
        XCTAssertEqual(CodexAccount.planName("edu_pro"), "Edu")
        XCTAssertEqual(CodexAccount.planName("sci_plus"), "Academic")
        XCTAssertEqual(CodexAccount.planName("newplan"), "Newplan")
        XCTAssertNil(CodexAccount.planName(""))
        XCTAssertNil(CodexAccount.planName(nil))
    }

    func testMissingResetCarriesOnlyStillValidMatchingReset() {
        let now = Date(timeIntervalSince1970: 1_000)
        let old = snapshot(
            kind: .weekly,
            usedPercent: 1,
            reset: Date(timeIntervalSince1970: 2_000)
        )
        let fresh = snapshot(kind: .weekly, usedPercent: 2, reset: nil)

        XCTAssertEqual(
            fresh.preservingFutureResetDates(from: old, now: now).primaryWindow?.resetsAt,
            Date(timeIntervalSince1970: 2_000)
        )
        XCTAssertNil(
            fresh.preservingFutureResetDates(
                from: old,
                now: Date(timeIntervalSince1970: 3_000)
            ).primaryWindow?.resetsAt
        )
    }

    func testLegacyCodexCacheReclassifiesSevenDayFiveHourSlot() throws {
        let data = Data("""
        {
          "app": "codex",
          "fiveHour": {"usedPercent": 1, "resetsAt": null, "windowSeconds": 604800},
          "weekly": null,
          "weeklyOpus": null,
          "weeklySonnet": null,
          "planType": "plus",
          "fetchedAt": 0
        }
        """.utf8)

        let snapshot = try JSONDecoder().decode(QuotaSnapshot.self, from: data)

        XCTAssertEqual(snapshot.primaryLimit?.kind, .weekly)
        XCTAssertNil(snapshot.secondaryLimit)
    }

    func testMenuBarBothDoesNotDuplicateWeeklyOnlyPrimary() {
        let weeklyOnly = snapshot(kind: .weekly, usedPercent: 1, reset: nil)
        XCTAssertEqual(MenuBarQuotaSelection.limits(in: weeklyOnly, choice: .primary).count, 1)
        XCTAssertEqual(MenuBarQuotaSelection.limits(in: weeklyOnly, choice: .weekly).count, 1)
        XCTAssertEqual(MenuBarQuotaSelection.limits(in: weeklyOnly, choice: .both).count, 1)
    }

    func testMenuBarCursorUsesOnlyTotalForEveryDisplayChoice() {
        let total = QuotaLimit(
            id: "cursor-total",
            kind: .unknown,
            displayName: "Total",
            window: QuotaWindow(usedPercent: 12, resetsAt: nil, windowSeconds: nil),
            isActive: nil
        )
        let auto = QuotaLimit(
            id: "cursor-auto",
            kind: .unknown,
            displayName: "Auto",
            window: QuotaWindow(usedPercent: 34, resetsAt: nil, windowSeconds: nil),
            isActive: nil
        )
        let api = QuotaLimit(
            id: "cursor-api",
            kind: .unknown,
            displayName: "API",
            window: QuotaWindow(usedPercent: 56, resetsAt: nil, windowSeconds: nil),
            isActive: nil
        )
        let cursor = QuotaSnapshot(
            app: .cursor,
            primaryLimit: total,
            secondaryLimit: auto,
            auxiliaryLimits: [api],
            planType: "Pro",
            fetchedAt: .now
        )

        for choice in MenuBarWindowChoice.allCases {
            XCTAssertEqual(
                MenuBarQuotaSelection.limits(in: cursor, choice: choice).map(\.id),
                ["cursor-total"]
            )
        }
    }

    func testHistoryKeepsSeriesSeparatelyWhenPrimaryKindChanges() {
        let start = Date(timeIntervalSince1970: 1_000)
        var payload = QuotaHistoryPayload(dayStart: QuotaHistoryStore.todayStart(now: start))
        payload = QuotaHistoryStore.record(
            payload: payload,
            accountKey: "codex:primary",
            app: .codex,
            kind: .codexPrimary,
            snapshot: snapshot(kind: .weekly, usedPercent: 1, reset: nil),
            sampledAt: start
        )
        payload = QuotaHistoryStore.record(
            payload: payload,
            accountKey: "codex:primary",
            app: .codex,
            kind: .codexPrimary,
            snapshot: snapshot(kind: .weekly, usedPercent: 2, reset: nil),
            sampledAt: start.addingTimeInterval(60)
        )
        XCTAssertEqual(payload.events.count, 1)

        // 主额度从 WK 切成 5H：两条窗口是不同系列，仅 5H 系列重建基准，WK 系列事件保留。
        payload = QuotaHistoryStore.record(
            payload: payload,
            accountKey: "codex:primary",
            app: .codex,
            kind: .codexPrimary,
            snapshot: snapshot(kind: .fiveHour, usedPercent: 40, reset: nil),
            sampledAt: start.addingTimeInterval(120)
        )

        XCTAssertEqual(payload.events.count, 1, "仅重排基准，不抹掉其他窗口的事件")
        XCTAssertEqual(payload.events.first?.limitKind, .weekly)
        let fiveHourSeries = QuotaHistoryStore.seriesKey(accountKey: "codex:primary", limitKind: .fiveHour)
        XCTAssertEqual(payload.lastSamples[fiveHourSeries]?.limitKind, .fiveHour)
    }

    func testHistoryRecordsFiveHourAndWeeklySeriesInParallel() {
        let sampledAt = Date(timeIntervalSince1970: 1_000)
        var payload = QuotaHistoryPayload(dayStart: QuotaHistoryStore.todayStart(now: sampledAt))
        let fiveHourEnd = sampledAt.addingTimeInterval(18_000)
        let weeklyEnd = sampledAt.addingTimeInterval(604_800)
        payload = QuotaHistoryStore.record(
            payload: payload,
            accountKey: "claude:primary",
            app: .claude,
            kind: .claudePrimary,
            snapshot: snapshot(
                fiveHour: 88,
                weekly: 65,
                fiveHourEnd: fiveHourEnd,
                weeklyEnd: weeklyEnd
            ),
            sampledAt: sampledAt
        )
        payload = QuotaHistoryStore.record(
            payload: payload,
            accountKey: "claude:primary",
            app: .claude,
            kind: .claudePrimary,
            snapshot: snapshot(
                fiveHour: 80,
                weekly: 62,
                fiveHourEnd: fiveHourEnd,
                weeklyEnd: weeklyEnd
            ),
            sampledAt: sampledAt.addingTimeInterval(60)
        )

        XCTAssertEqual(payload.events.count, 2, "两个窗口各自产生一条变动事件")
        XCTAssertEqual(
            Set(payload.events.map(\.limitKind)),
            Set([.fiveHour, .weekly])
        )
        let fiveHourKey = QuotaHistoryStore.seriesKey(accountKey: "claude:primary", limitKind: .fiveHour)
        let weeklyKey = QuotaHistoryStore.seriesKey(accountKey: "claude:primary", limitKind: .weekly)
        // 样本记录的是剩余比例（remaining = 100 − used）。
        XCTAssertEqual(payload.lastSamples[fiveHourKey]?.remainingPercent, 20)
        XCTAssertEqual(payload.lastSamples[weeklyKey]?.remainingPercent, 38)
    }

    func testFiveHourTimelineUsesTodayFixedAxisAndKeepsLatestSampleAfterReset() {
        let now = Date(timeIntervalSince1970: 1_788_000_000)
        let todayStart = QuotaHistoryStore.todayStart(now: now)
        let yesterdaySample = todayStart.addingTimeInterval(-60 * 60)
        let todaySample = todayStart.addingTimeInterval(60 * 60)
        let key = "codex:primary"
        var payload = QuotaHistoryPayload(dayStart: todayStart)

        // 重置前的 0% 留在昨天；重置后的 70% 是今天的新基线，不应制造伪消耗事件。
        payload = QuotaHistoryStore.record(
            payload: payload,
            accountKey: key,
            app: .codex,
            kind: .codexPrimary,
            snapshot: snapshot(kind: .fiveHour, usedPercent: 100, reset: todayStart),
            sampledAt: yesterdaySample
        )
        payload = QuotaHistoryStore.record(
            payload: payload,
            accountKey: key,
            app: .codex,
            kind: .codexPrimary,
            snapshot: snapshot(kind: .fiveHour, usedPercent: 30, reset: todayStart.addingTimeInterval(5 * 60 * 60)),
            sampledAt: todaySample
        )

        let periods = QuotaHistoryStore.timelinePeriods(
            payload: payload,
            accountKey: key,
            limitKind: .fiveHour,
            now: now
        )

        XCTAssertEqual(periods.count, 1)
        XCTAssertEqual(periods[0].kind, .today)
        XCTAssertEqual(periods[0].start, todayStart)
        XCTAssertEqual(
            Calendar.current.dateComponents([.day], from: periods[0].start, to: periods[0].end).day,
            1
        )
        XCTAssertEqual(periods[0].entries.count, 1)
        XCTAssertEqual(periods[0].entries[0].source, .sample)
        XCTAssertEqual(periods[0].entries[0].sampledAt, todaySample)
        XCTAssertEqual(periods[0].entries[0].remainingPercent, 70)
        XCTAssertNil(periods[0].entries[0].deltaPercent)
    }

    func testFiveHourTimelineSplitsLineSeriesAtEachQuotaWindow() {
        let now = Date(timeIntervalSince1970: 1_788_000_000)
        let todayStart = QuotaHistoryStore.todayStart(now: now)
        let firstReset = todayStart.addingTimeInterval(5 * 60 * 60)
        let secondReset = firstReset.addingTimeInterval(5 * 60 * 60)
        let key = "codex:primary"
        var payload = QuotaHistoryPayload(dayStart: todayStart)

        // 第一个 5H 窗口：80% → 10%。
        for (used, offset) in [(20.0, 30.0), (90.0, 120.0)] {
            payload = QuotaHistoryStore.record(
                payload: payload,
                accountKey: key,
                app: .codex,
                kind: .codexPrimary,
                snapshot: snapshot(kind: .fiveHour, usedPercent: used, reset: firstReset),
                sampledAt: todayStart.addingTimeInterval(offset * 60)
            )
        }
        // 第二个 5H 窗口：重置回 100%，随后消耗到 60%。跨窗不产生变动事件。
        for (used, offset) in [(0.0, 310.0), (40.0, 360.0)] {
            payload = QuotaHistoryStore.record(
                payload: payload,
                accountKey: key,
                app: .codex,
                kind: .codexPrimary,
                snapshot: snapshot(kind: .fiveHour, usedPercent: used, reset: secondReset),
                sampledAt: todayStart.addingTimeInterval(offset * 60)
            )
        }

        let periods = QuotaHistoryStore.timelinePeriods(
            payload: payload,
            accountKey: key,
            limitKind: .fiveHour,
            now: now
        )

        XCTAssertEqual(periods.count, 1)
        let entries = periods[0].entries
        // 两个窗口必须落在不同的折线 series，否则图上会出现 10% → 100% 的假回升斜线。
        let indexesByReset = Dictionary(grouping: entries) { $0.windowIndex }
            .mapValues { Set($0.compactMap(\.resetsAt)) }
        XCTAssertEqual(indexesByReset.count, 2)
        XCTAssertEqual(entries.first?.windowIndex, 0)
        XCTAssertEqual(entries.last?.windowIndex, 1)
        XCTAssertTrue(entries.filter { $0.windowIndex == 0 }.allSatisfy { $0.resetsAt == firstReset })
        XCTAssertTrue(entries.filter { $0.windowIndex == 1 }.allSatisfy { $0.resetsAt == secondReset })
    }

    func testFiveHourTimelineConnectsResetWithoutDateToNewWindow() throws {
        let start = QuotaHistoryStore.todayStart(now: Date(timeIntervalSince1970: 1_788_000_000))
        let firstReset = start.addingTimeInterval(5 * 3_600)
        let secondReset = firstReset.addingTimeInterval(5 * 3_600)
        let key = "claude:primary"
        var payload = QuotaHistoryPayload(dayStart: start)
        // 重现实际采样顺序：49 → 48 → 到期后 100（无重置时间）→ 同值刷新 → 新窗 97。
        let samples: [(Double, TimeInterval, Date?)] = [
            (51, 3_600, firstReset),
            (52, 7_200, firstReset),
            (0, 18_060, nil),
            (0, 18_120, nil),
            (3, 21_600, secondReset),
        ]
        for (used, offset, reset) in samples {
            payload = QuotaHistoryStore.record(
                payload: payload, accountKey: key, app: .claude, kind: .claudePrimary,
                snapshot: snapshot(kind: .fiveHour, usedPercent: used, reset: reset),
                sampledAt: start.addingTimeInterval(offset)
            )
        }
        // 经过保存、重读与历史清洗，旧格式的满额恢复点仍应正确投影。
        let restored = try JSONDecoder().decode(QuotaHistoryPayload.self, from: JSONEncoder().encode(payload))
        let cleaned = QuotaHistoryStore.cleanupInconsistentChains(restored)
        XCTAssertEqual(cleaned, QuotaHistoryStore.cleanupInconsistentChains(cleaned))
        let period = try XCTUnwrap(QuotaHistoryStore.timelinePeriods(
            payload: cleaned, accountKey: key, limitKind: .fiveHour,
            now: start.addingTimeInterval(21_600)
        ).first)
        XCTAssertEqual(period.entries.map(\.remainingPercent), [48, 100, 97])
        XCTAssertEqual(period.entries.map(\.windowIndex), [0, 1, 1])
        XCTAssertEqual(period.entries.map(\.source), [.change, .sample, .change])
        XCTAssertNil(period.entries[1].deltaPercent)
        XCTAssertEqual(period.entries[1].sampledAt, start.addingTimeInterval(18_060))
        XCTAssertNil(period.entries[1].resetsAt, "不伪造接口未返回的重置时间")
        XCTAssertEqual(period.totalDelta, -4)
        XCTAssertEqual(cleaned.events.count, 3, "同值刷新不重复生成满额恢复记录")
        XCTAssertEqual(cleaned.events.last?.beforeRemainingPercent, 100)
        XCTAssertEqual(cleaned.events.last?.deltaPercent, -3)
    }

    func testHistoryDoesNotRollBackSampleAfterExpiredWindowWithoutResetDate() throws {
        let start = Date(timeIntervalSince1970: 1_788_000_000)
        let reset = start.addingTimeInterval(3_600)
        let key = "claude:primary"
        var payload = QuotaHistoryPayload(dayStart: QuotaHistoryStore.todayStart(now: start))
        for (used, offset) in [(51.0, 0.0), (52.0, 60.0)] {
            payload = QuotaHistoryStore.record(
                payload: payload, accountKey: key, app: .claude, kind: .claudePrimary,
                snapshot: snapshot(kind: .fiveHour, usedPercent: used, reset: reset),
                sampledAt: start.addingTimeInterval(offset)
            )
        }
        // 模拟只有 lastSamples 留下重置后满额的历史，旧链尾仍停在上一窗口 48%。
        let series = QuotaHistoryStore.seriesKey(accountKey: key, limitKind: .fiveHour)
        var sample = try XCTUnwrap(payload.lastSamples[series])
        sample.sampledAt = reset.addingTimeInterval(60)
        sample.remainingPercent = 100
        sample.resetsAt = nil
        payload.lastSamples[series] = sample
        XCTAssertEqual(QuotaHistoryStore.cleanupInconsistentChains(payload).lastSamples[series]?.remainingPercent, 100)

        payload = QuotaHistoryStore.record(
            payload: payload, accountKey: key, app: .claude, kind: .claudePrimary,
            snapshot: snapshot(kind: .fiveHour, usedPercent: 0, reset: nil),
            sampledAt: reset.addingTimeInterval(120)
        )
        XCTAssertEqual(payload.events.count, 1, "同值刷新不能以旧窗口链尾制造 +52%")
        XCTAssertEqual(payload.lastSamples[series]?.remainingPercent, 100)
    }

    func testFiveHourTimelineKeepsMissingResetDateInUnexpiredWindow() throws {
        let start = QuotaHistoryStore.todayStart(now: Date(timeIntervalSince1970: 1_788_000_000))
        let reset = start.addingTimeInterval(5 * 3_600)
        let key = "claude:primary"
        var payload = QuotaHistoryPayload(dayStart: start)
        let samples: [(Double, TimeInterval, Date?)] = [
            (0, 3_600, reset), (1, 7_200, reset), (0, 7_260, nil), (2, 7_320, reset),
        ]
        for (used, offset, end) in samples {
            payload = QuotaHistoryStore.record(
                payload: payload, accountKey: key, app: .claude, kind: .claudePrimary,
                snapshot: snapshot(kind: .fiveHour, usedPercent: used, reset: end),
                sampledAt: start.addingTimeInterval(offset)
            )
        }
        let period = try XCTUnwrap(QuotaHistoryStore.timelinePeriods(
            payload: payload, accountKey: key, limitKind: .fiveHour,
            now: start.addingTimeInterval(7_320)
        ).first)
        XCTAssertEqual(period.entries.map(\.windowIndex), [0, 0, 0])
        XCTAssertEqual(period.entries.map(\.deltaPercent), [-1, 1, -2])
        XCTAssertTrue(period.entries.allSatisfy { $0.source == .change })
    }

    func testWeeklyTimelineKeepsPreviousCycleWhenResetPointShifted() {
        let now = Date(timeIntervalSince1970: 1_788_000_000)
        let currentEnd = now.addingTimeInterval(3 * 24 * 60 * 60)
        let currentStart = currentEnd.addingTimeInterval(-7 * 24 * 60 * 60)
        // 上一周期的重置点比「currentEnd − 7 天」早 2 天：停用一段时间后窗口重新起算。
        let previousEnd = currentStart.addingTimeInterval(-2 * 24 * 60 * 60)
        let key = "claude:primary"
        var payload = QuotaHistoryPayload(dayStart: QuotaHistoryStore.todayStart(now: now))

        for (used, offset) in [(30.0, -6.0), (45.0, -5.0)] {
            payload = QuotaHistoryStore.record(
                payload: payload,
                accountKey: key,
                app: .claude,
                kind: .claudePrimary,
                snapshot: snapshot(kind: .weekly, usedPercent: used, reset: previousEnd),
                sampledAt: previousEnd.addingTimeInterval(offset * 24 * 60 * 60)
            )
        }
        for (used, offset) in [(10.0, 1.0), (25.0, 2.0)] {
            payload = QuotaHistoryStore.record(
                payload: payload,
                accountKey: key,
                app: .claude,
                kind: .claudePrimary,
                snapshot: snapshot(kind: .weekly, usedPercent: used, reset: currentEnd),
                sampledAt: currentStart.addingTimeInterval(offset * 24 * 60 * 60)
            )
        }

        let periods = QuotaHistoryStore.timelinePeriods(
            payload: payload,
            accountKey: key,
            limitKind: .weekly,
            now: now
        )

        XCTAssertEqual(periods.map(\.kind), [.currentCycle, .previousCycle])
        // 上一周期的边界跟随事件自身的 resets_at，而不是「当前周期起点」硬推。
        XCTAssertEqual(periods[1].end, previousEnd)
        XCTAssertEqual(periods[1].start, previousEnd.addingTimeInterval(-7 * 24 * 60 * 60))
        XCTAssertTrue(periods[1].entries.contains { $0.source == .change && $0.deltaPercent == -15 })
        XCTAssertTrue(periods[0].entries.contains { $0.source == .change && $0.deltaPercent == -15 })
        // 两个周期不共享事件。
        let currentIDs = Set(periods[0].entries.map(\.id))
        let previousIDs = Set(periods[1].entries.map(\.id))
        XCTAssertTrue(currentIDs.isDisjoint(with: previousIDs))
    }

    func testWeeklyTimelineSeparatesCurrentAndPreviousQuotaCycles() {
        let now = Date(timeIntervalSince1970: 1_788_000_000)
        let currentEnd = now.addingTimeInterval(3 * 24 * 60 * 60)
        let currentStart = currentEnd.addingTimeInterval(-7 * 24 * 60 * 60)
        let previousStart = currentStart.addingTimeInterval(-7 * 24 * 60 * 60)
        let key = "claude:primary"
        var payload = QuotaHistoryPayload(dayStart: QuotaHistoryStore.todayStart(now: now))

        // 上一额度周期：50% → 40%。
        payload = QuotaHistoryStore.record(
            payload: payload,
            accountKey: key,
            app: .claude,
            kind: .claudePrimary,
            snapshot: snapshot(kind: .weekly, usedPercent: 50, reset: currentStart),
            sampledAt: previousStart.addingTimeInterval(60 * 60)
        )
        payload = QuotaHistoryStore.record(
            payload: payload,
            accountKey: key,
            app: .claude,
            kind: .claudePrimary,
            snapshot: snapshot(kind: .weekly, usedPercent: 60, reset: currentStart.addingTimeInterval(1)),
            sampledAt: previousStart.addingTimeInterval(2 * 60 * 60)
        )

        // 当前额度周期：75% → 65%，首个样本是跨周期新基线。
        payload = QuotaHistoryStore.record(
            payload: payload,
            accountKey: key,
            app: .claude,
            kind: .claudePrimary,
            snapshot: snapshot(kind: .weekly, usedPercent: 25, reset: currentEnd),
            sampledAt: currentStart.addingTimeInterval(60 * 60)
        )
        payload = QuotaHistoryStore.record(
            payload: payload,
            accountKey: key,
            app: .claude,
            kind: .claudePrimary,
            snapshot: snapshot(kind: .weekly, usedPercent: 35, reset: currentEnd.addingTimeInterval(1)),
            sampledAt: currentStart.addingTimeInterval(2 * 60 * 60)
        )
        payload = QuotaHistoryStore.record(
            payload: payload,
            accountKey: key,
            app: .claude,
            kind: .claudePrimary,
            snapshot: snapshot(kind: .weekly, usedPercent: 35, reset: currentEnd.addingTimeInterval(1)),
            sampledAt: now
        )

        let periods = QuotaHistoryStore.timelinePeriods(
            payload: payload,
            accountKey: key,
            limitKind: .weekly,
            now: now
        )

        XCTAssertEqual(periods.map(\.kind), [.currentCycle, .previousCycle])
        // 周期边界跟随最新采样的 resets_at，含服务端的秒级抖动，按同窗语义做容差比较。
        XCTAssertEqual(periods[0].start.timeIntervalSince(currentStart), 0, accuracy: 60)
        XCTAssertEqual(periods[0].end.timeIntervalSince(currentEnd), 0, accuracy: 60)
        XCTAssertEqual(periods[1].start.timeIntervalSince(previousStart), 0, accuracy: 60)
        XCTAssertEqual(periods[1].end.timeIntervalSince(currentStart), 0, accuracy: 60)
        XCTAssertTrue(periods[0].entries.contains { $0.source == .sample && $0.remainingPercent == 65 })
        XCTAssertTrue(periods[0].entries.contains { $0.source == .change && $0.deltaPercent == -10 })
        XCTAssertTrue(periods[1].entries.contains { $0.source == .change && $0.deltaPercent == -10 })
    }

    func testHistoryPrunesSamplesOlderThanRetentionWindow() {
        let old = Date(timeIntervalSince1970: 2_000) - 20 * 86_400
        var payload = QuotaHistoryPayload(dayStart: QuotaHistoryStore.todayStart(now: old))
        payload = QuotaHistoryStore.record(
            payload: payload,
            accountKey: "codex:primary",
            app: .codex,
            kind: .codexPrimary,
            snapshot: snapshot(kind: .weekly, usedPercent: 60, reset: nil),
            sampledAt: old
        )
        payload = QuotaHistoryStore.record(
            payload: payload,
            accountKey: "codex:primary",
            app: .codex,
            kind: .codexPrimary,
            snapshot: snapshot(kind: .weekly, usedPercent: 40, reset: nil),
            sampledAt: old.addingTimeInterval(60)
        )
        XCTAssertEqual(payload.events.count, 1)

        // 下次采样回到「现在」：20 天前的老事件与样本被 15 天保留窗口清掉。
        let now = Date()
        payload = QuotaHistoryStore.record(
            payload: payload,
            accountKey: "codex:primary",
            app: .codex,
            kind: .codexPrimary,
            snapshot: snapshot(kind: .weekly, usedPercent: 90, reset: nil),
            sampledAt: now
        )
        XCTAssertTrue(
            payload.events.allSatisfy { $0.sampledAt >= now.addingTimeInterval(-15 * 86_400) }
        )
        XCTAssertTrue(
            payload.lastSamples.values.allSatisfy { $0.sampledAt >= now.addingTimeInterval(-15 * 86_400) }
        )
    }

    func testHistorySkipsCrossWindowDelta() {
        let start = Date(timeIntervalSince1970: 1_000)
        let oldEnd = start.addingTimeInterval(604_800)
        let newEnd = oldEnd.addingTimeInterval(604_800)
        let key = "codex:primary"
        var payload = QuotaHistoryPayload(dayStart: QuotaHistoryStore.todayStart(now: start))

        // 旧窗内：已用 56% → 58%（剩余 44 → 42），正常同窗差分
        payload = QuotaHistoryStore.record(
            payload: payload,
            accountKey: key,
            app: .codex,
            kind: .codexPrimary,
            snapshot: snapshot(kind: .weekly, usedPercent: 56, reset: oldEnd),
            sampledAt: start
        )
        payload = QuotaHistoryStore.record(
            payload: payload,
            accountKey: key,
            app: .codex,
            kind: .codexPrimary,
            snapshot: snapshot(kind: .weekly, usedPercent: 58, reset: oldEnd.addingTimeInterval(1)),
            sampledAt: start.addingTimeInterval(60)
        )
        XCTAssertEqual(payload.events.count, 1)
        XCTAssertEqual(payload.events.first?.deltaPercent, -2)

        // 跨周滚动（resets_at 偏移一个窗口、剩余回到 100）：不产变动事件，仅更新基线
        payload = QuotaHistoryStore.record(
            payload: payload,
            accountKey: key,
            app: .codex,
            kind: .codexPrimary,
            snapshot: snapshot(kind: .weekly, usedPercent: 0, reset: newEnd),
            sampledAt: start.addingTimeInterval(120)
        )
        XCTAssertEqual(payload.events.count, 1, "跨窗滚动不产生变动事件")
        let series = QuotaHistoryStore.seriesKey(accountKey: key, limitKind: .weekly)
        XCTAssertEqual(payload.lastSamples[series]?.remainingPercent, 100)

        // 新窗内首次变化：before 必须取新窗基线 100，而不是旧窗的 42
        payload = QuotaHistoryStore.record(
            payload: payload,
            accountKey: key,
            app: .codex,
            kind: .codexPrimary,
            snapshot: snapshot(kind: .weekly, usedPercent: 2, reset: newEnd.addingTimeInterval(2)),
            sampledAt: start.addingTimeInterval(180)
        )
        XCTAssertEqual(payload.events.count, 2)
        XCTAssertEqual(payload.events.last?.beforeRemainingPercent, 100)
        XCTAssertEqual(payload.events.last?.deltaPercent, -2)
    }

    func testHistorySticksToTailWhenLastSampleBroken() {
        let start = Date(timeIntervalSince1970: 1_000)
        let end = start.addingTimeInterval(604_800)
        let key = "codex:primary"
        var payload = QuotaHistoryPayload(dayStart: QuotaHistoryStore.todayStart(now: start))
        payload = QuotaHistoryStore.record(
            payload: payload,
            accountKey: key,
            app: .codex,
            kind: .codexPrimary,
            snapshot: snapshot(kind: .weekly, usedPercent: 20, reset: end),
            sampledAt: start
        )
        payload = QuotaHistoryStore.record(
            payload: payload,
            accountKey: key,
            app: .codex,
            kind: .codexPrimary,
            snapshot: snapshot(kind: .weekly, usedPercent: 21, reset: end.addingTimeInterval(1)),
            sampledAt: start.addingTimeInterval(60)
        )
        XCTAssertEqual(payload.events.count, 1)
        XCTAssertEqual(payload.events.first?.deltaPercent, -1)

        // 模拟旧值污染：lastSample 被改写成 44%，与链尾（79）脱节
        let series = QuotaHistoryStore.seriesKey(accountKey: key, limitKind: .weekly)
        var polluted = payload
        polluted.lastSamples[series]?.remainingPercent = 44

        // 采样值未变（剩余 79）：不产虚假事件，链条接回链尾
        let same = QuotaHistoryStore.record(
            payload: polluted,
            accountKey: key,
            app: .codex,
            kind: .codexPrimary,
            snapshot: snapshot(kind: .weekly, usedPercent: 21, reset: end.addingTimeInterval(1)),
            sampledAt: start.addingTimeInterval(120)
        )
        XCTAssertEqual(same.events.count, 1, "污染基线不产虚假变动事件")

        // 后续真实变化：before 应为链尾指回的 79，而不是 44
        let next = QuotaHistoryStore.record(
            payload: same,
            accountKey: key,
            app: .codex,
            kind: .codexPrimary,
            snapshot: snapshot(kind: .weekly, usedPercent: 22, reset: end.addingTimeInterval(1)),
            sampledAt: start.addingTimeInterval(180)
        )
        XCTAssertEqual(next.events.count, 2)
        XCTAssertEqual(next.events.last?.beforeRemainingPercent, 79)
        XCTAssertEqual(next.events.last?.deltaPercent, -1)
    }

    func testHistoryKeepsSameWindowJitterEvents() {
        let start = Date(timeIntervalSince1970: 1_000)
        let end = start.addingTimeInterval(604_800)
        let key = "codex:primary"
        var payload = QuotaHistoryPayload(dayStart: QuotaHistoryStore.todayStart(now: start))
        payload = QuotaHistoryStore.record(
            payload: payload,
            accountKey: key,
            app: .codex,
            kind: .codexPrimary,
            snapshot: snapshot(kind: .weekly, usedPercent: 40, reset: end),
            sampledAt: start
        )
        XCTAssertEqual(payload.events.count, 0)

        // resets_at 秒级抖动（2 秒）：仍视为同窗，正常产事件
        payload = QuotaHistoryStore.record(
            payload: payload,
            accountKey: key,
            app: .codex,
            kind: .codexPrimary,
            snapshot: snapshot(kind: .weekly, usedPercent: 41, reset: end.addingTimeInterval(2)),
            sampledAt: start.addingTimeInterval(60)
        )
        XCTAssertEqual(payload.events.count, 1)
        XCTAssertEqual(payload.events.first?.deltaPercent, -1)
    }

    func testCleanupInconsistentChainsRemovesBrokenDeltas() {
        let start = Date(timeIntervalSince1970: 1_000)
        let end = start.addingTimeInterval(604_800)
        let endNew = end.addingTimeInterval(604_800)

        // 断链链：before 恒为 44，与「前一事件 after」不衔接 → 除链首外全部删除
        func event(_ t: TimeInterval, before: Int, after: Int, resetsAt: Date = end) -> QuotaChangeEvent {
            QuotaChangeEvent(
                id: "\(t)",
                accountKey: "claude:primary",
                app: .claude,
                kind: .claudePrimary,
                sampledAt: start.addingTimeInterval(t),
                limitID: "weekly",
                limitKind: .weekly,
                beforeRemainingPercent: before,
                afterRemainingPercent: after,
                deltaPercent: after - before,
                resetsAt: resetsAt
            )
        }
        var payload = QuotaHistoryPayload(dayStart: start)
        payload.events = [
            event(0, before: 44, after: 80),
            event(60, before: 44, after: 79),
            event(120, before: 79, after: 78),
            event(180, before: 78, after: 77),
        ]
        let cleaned = QuotaHistoryStore.cleanupInconsistentChains(payload)
        XCTAssertEqual(cleaned.events.map(\.afterRemainingPercent), [80])

        // 跨窗差分：相邻事件 resets_at 差一个窗口 → 后者删除
        var cross = QuotaHistoryPayload(dayStart: start)
        cross.events = [
            event(0, before: 44, after: 42, resetsAt: end),
            event(60, before: 42, after: 100, resetsAt: endNew),
        ]
        let cleaned2 = QuotaHistoryStore.cleanupInconsistentChains(cross)
        XCTAssertEqual(cleaned2.events.count, 1)
        XCTAssertEqual(cleaned2.events.first?.afterRemainingPercent, 42)
    }

    func testHistoryRecordsInitialDropAndTimelineStartWhenContinuousCrossWindowSampleAlreadyConsumed() throws {
        let dayStart = QuotaHistoryStore.todayStart(now: Date(timeIntervalSince1970: 1_788_000_000))
        let oldFiveHourEnd = dayStart.addingTimeInterval(18 * 3_600 + 56 * 60)
        let oldWeeklyEnd = dayStart.addingTimeInterval(5 * 86_400)
        let newStart = dayStart.addingTimeInterval(15 * 3_600 + 2 * 60)
        let newFiveHourEnd = newStart.addingTimeInterval(5 * 3_600)
        let newWeeklyEnd = newStart.addingTimeInterval(7 * 86_400)
        let key = "antigravity:primary:test"

        func agySnapshot(fiveHourUsed: Double, fiveHourEnd: Date, weeklyUsed: Double, weeklyEnd: Date) -> QuotaSnapshot {
            QuotaSnapshot(
                app: .antigravity,
                primaryLimit: QuotaLimit(
                    id: "gemini-5h",
                    kind: .fiveHour,
                    displayName: "Gemini 5H",
                    window: QuotaWindow(usedPercent: fiveHourUsed, resetsAt: fiveHourEnd, windowSeconds: 18_000),
                    isActive: true
                ),
                secondaryLimit: QuotaLimit(
                    id: "gemini-weekly",
                    kind: .weekly,
                    displayName: "Gemini Weekly",
                    window: QuotaWindow(usedPercent: weeklyUsed, resetsAt: weeklyEnd, windowSeconds: 604_800),
                    isActive: false
                ),
                planType: "Google AI Pro",
                fetchedAt: newStart
            )
        }

        var payload = QuotaHistoryPayload(dayStart: dayStart)
        // 旧窗口最后两次采样（包含 15:07 服务端尚未切窗的滞后响应）
        payload = QuotaHistoryStore.record(
            payload: payload, accountKey: key, app: .antigravity, kind: .antigravityPrimary,
            snapshot: agySnapshot(fiveHourUsed: 25, fiveHourEnd: oldFiveHourEnd, weeklyUsed: 41, weeklyEnd: oldWeeklyEnd),
            sampledAt: newStart.addingTimeInterval(26)
        )
        payload = QuotaHistoryStore.record(
            payload: payload, accountKey: key, app: .antigravity, kind: .antigravityPrimary,
            snapshot: agySnapshot(fiveHourUsed: 27, fiveHourEnd: oldFiveHourEnd, weeklyUsed: 42, weeklyEnd: oldWeeklyEnd),
            sampledAt: newStart.addingTimeInterval(4 * 60 + 27)
        )
        // 15:13 首次切到新窗口时已消耗至 97% / 98%
        payload = QuotaHistoryStore.record(
            payload: payload, accountKey: key, app: .antigravity, kind: .antigravityPrimary,
            snapshot: agySnapshot(fiveHourUsed: 3, fiveHourEnd: newFiveHourEnd, weeklyUsed: 2, weeklyEnd: newWeeklyEnd),
            sampledAt: newStart.addingTimeInterval(10 * 60 + 27)
        )
        // 15:17 周额度小幅回升到 99%
        payload = QuotaHistoryStore.record(
            payload: payload, accountKey: key, app: .antigravity, kind: .antigravityPrimary,
            snapshot: agySnapshot(fiveHourUsed: 3, fiveHourEnd: newFiveHourEnd, weeklyUsed: 1, weeklyEnd: newWeeklyEnd),
            sampledAt: newStart.addingTimeInterval(14 * 60 + 27)
        )

        let fiveHourEvents = payload.events.filter { $0.limitKind == .fiveHour }
        let weeklyEvents = payload.events.filter { $0.limitKind == .weekly }
        XCTAssertEqual(fiveHourEvents.last?.beforeRemainingPercent, 100)
        XCTAssertEqual(fiveHourEvents.last?.afterRemainingPercent, 97)
        XCTAssertEqual(fiveHourEvents.last?.deltaPercent, -3)
        XCTAssertEqual(weeklyEvents.map(\.deltaPercent), [-1, -2, 1])

        let fiveHourPeriod = try XCTUnwrap(QuotaHistoryStore.timelinePeriods(
            payload: payload, accountKey: key, limitKind: .fiveHour,
            now: newStart.addingTimeInterval(15 * 60)
        ).first)
        XCTAssertEqual(fiveHourPeriod.totalDelta, -5)
        let newFiveHourEntries = fiveHourPeriod.entries.filter { $0.windowIndex == 1 }
        XCTAssertEqual(newFiveHourEntries.map(\.remainingPercent), [100, 97, 97])
        XCTAssertEqual(newFiveHourEntries.first?.sampledAt, newStart)
        XCTAssertEqual(newFiveHourEntries.first?.source, .sample)

        let weeklyPeriods = QuotaHistoryStore.timelinePeriods(
            payload: payload, accountKey: key, limitKind: .weekly,
            now: newStart.addingTimeInterval(15 * 60)
        )
        let currentWeekly = try XCTUnwrap(weeklyPeriods.first { $0.kind == .currentCycle })
        XCTAssertEqual(currentWeekly.totalDelta, -1)
        XCTAssertEqual(currentWeekly.entries.map(\.remainingPercent), [100, 98, 99])
        XCTAssertEqual(currentWeekly.entries.first?.sampledAt, newStart)
        XCTAssertNil(currentWeekly.entries.first?.deltaPercent)
    }

    func testCleanupInconsistentChainsBackfillsContinuousCrossWindowInitialDropAndKeepsStartFromHundred() {
        let start = Date(timeIntervalSince1970: 1_788_000_000)
        let oldEnd = start.addingTimeInterval(3 * 86_400)
        let newStart = start.addingTimeInterval(10 * 60)
        let newEnd = newStart.addingTimeInterval(7 * 86_400)
        let laterEnd = newEnd.addingTimeInterval(7 * 86_400)

        func event(_ at: Date, before: Int, after: Int, resetsAt: Date) -> QuotaChangeEvent {
            QuotaChangeEvent(
                id: "\(Int(at.timeIntervalSince1970))|\(before)|\(after)",
                accountKey: "antigravity:primary:test",
                app: .antigravity,
                kind: .antigravityPrimary,
                sampledAt: at,
                limitID: "gemini-weekly",
                limitKind: .weekly,
                beforeRemainingPercent: before,
                afterRemainingPercent: after,
                deltaPercent: after - before,
                resetsAt: resetsAt
            )
        }

        // 1) 连续在线跨窗后缺失 100 -> 98，首条事件直接是 98 -> 99：应补回 100 -> 98 且幂等
        var payload = QuotaHistoryPayload(dayStart: QuotaHistoryStore.todayStart(now: start))
        payload.events = [
            event(start.addingTimeInterval(14 * 60), before: 59, after: 58, resetsAt: oldEnd),
            event(start.addingTimeInterval(24 * 60), before: 98, after: 99, resetsAt: newEnd),
        ]
        let cleaned = QuotaHistoryStore.cleanupInconsistentChains(payload)
        XCTAssertEqual(cleaned.events.map(\.beforeRemainingPercent), [59, 100, 98])
        XCTAssertEqual(cleaned.events.map(\.afterRemainingPercent), [58, 98, 99])
        XCTAssertEqual(cleaned.events.map(\.deltaPercent), [-1, -2, 1])
        XCTAssertEqual(cleaned, QuotaHistoryStore.cleanupInconsistentChains(cleaned))

        // 2) 旧窗收尾恰好回到 100%，新窗首条就是 100 -> 97：不能被误判成跨窗假差值而整段删光
        var fromHundred = QuotaHistoryPayload(dayStart: QuotaHistoryStore.todayStart(now: start))
        fromHundred.events = [
            event(start, before: 99, after: 100, resetsAt: oldEnd),
            event(newStart.addingTimeInterval(5 * 60), before: 100, after: 97, resetsAt: newEnd),
            event(newStart.addingTimeInterval(10 * 60), before: 97, after: 96, resetsAt: newEnd),
        ]
        let cleanedFromHundred = QuotaHistoryStore.cleanupInconsistentChains(fromHundred)
        XCTAssertEqual(cleanedFromHundred.events.map(\.deltaPercent), [1, -3, -1])

        // 3) 相邻事件跨度超过容差（如离线数天）：不回补 100 -> 90
        var gapped = QuotaHistoryPayload(dayStart: QuotaHistoryStore.todayStart(now: start))
        gapped.events = [
            event(start, before: 60, after: 55, resetsAt: newEnd),
            event(newEnd.addingTimeInterval(2 * 3_600), before: 90, after: 85, resetsAt: laterEnd),
        ]
        let cleanedGapped = QuotaHistoryStore.cleanupInconsistentChains(gapped)
        XCTAssertEqual(cleanedGapped.events.map(\.deltaPercent), [-5, -5])
    }

    func testClaudePrimaryAccountKeyNormalizesAndHashesEmail() {
        let first = QuotaHistoryAccountKey.claudePrimary(email: " User@Example.COM ")
        let same = QuotaHistoryAccountKey.claudePrimary(email: "user@example.com")
        let other = QuotaHistoryAccountKey.claudePrimary(email: "other@example.com")

        XCTAssertEqual(first, same)
        XCTAssertNotEqual(first, other)
        XCTAssertTrue(first.hasPrefix("claude:primary:"))
        XCTAssertFalse(first.contains("example.com"), "账号键不应落盘明文邮箱")
        XCTAssertEqual(QuotaHistoryAccountKey.claudePrimary(email: nil), "claude:primary")
    }

    func testQuotaHistoryMigratesLegacyClaudeKeyToCurrentAccount() {
        let start = Date(timeIntervalSince1970: 1_000)
        let accountKey = QuotaHistoryAccountKey.claudePrimary(email: "user@example.com")
        var payload = QuotaHistoryPayload(dayStart: QuotaHistoryStore.todayStart(now: start))
        for (offset, used) in [(0.0, 10.0), (60.0, 20.0)] {
            payload = QuotaHistoryStore.record(
                payload: payload,
                accountKey: "claude:primary",
                app: .claude,
                kind: .claudePrimary,
                snapshot: snapshot(kind: .fiveHour, usedPercent: used, reset: start.addingTimeInterval(18_000)),
                sampledAt: start.addingTimeInterval(offset)
            )
        }

        let migrated = QuotaHistoryStore.migratingLegacyClaudeAccountKey(payload, to: accountKey)

        let series = QuotaHistoryStore.seriesKey(accountKey: accountKey, limitKind: .fiveHour)
        XCTAssertNil(migrated.lastSamples["claude:primary"])
        XCTAssertEqual(migrated.lastSamples[series]?.accountKey, accountKey)
        XCTAssertTrue(migrated.events.allSatisfy { $0.accountKey == accountKey })
    }

    func testQuotaHistoryMigrationKeepsCodexSeriesUntouched() {
        let start = Date(timeIntervalSince1970: 1_000)
        let codexKey = "codex:primary:505d1da1-4b83-4209-bae2-8fe138250019"
        let accountKey = QuotaHistoryAccountKey.claudePrimary(email: "user@example.com")
        var payload = QuotaHistoryPayload(dayStart: QuotaHistoryStore.todayStart(now: start))
        for (offset, used) in [(0.0, 10.0), (60.0, 20.0)] {
            payload = QuotaHistoryStore.record(
                payload: payload,
                accountKey: codexKey,
                app: .codex,
                kind: .codexPrimary,
                snapshot: snapshot(kind: .fiveHour, usedPercent: used, reset: start.addingTimeInterval(18_000)),
                sampledAt: start.addingTimeInterval(offset)
            )
        }

        let migrated = QuotaHistoryStore.migratingLegacyClaudeAccountKey(payload, to: accountKey)

        let codexSeries = QuotaHistoryStore.seriesKey(accountKey: codexKey, limitKind: .fiveHour)
        XCTAssertEqual(migrated.lastSamples[codexSeries]?.accountKey, codexKey, "Codex 系列不能被 Claude 迁移改写")
        XCTAssertEqual(migrated.events.count, 1)
        XCTAssertTrue(migrated.events.allSatisfy { $0.accountKey == codexKey })
    }

    func testCycleStoreRecordsFiveHourAndWeeklyButExcludesModelWeekly() {
        let sampledAt = Date(timeIntervalSince1970: 1_000)
        let fiveHourEnd = sampledAt.addingTimeInterval(18_000)
        let weeklyEnd = sampledAt.addingTimeInterval(604_800)
        let snapshot = QuotaSnapshot(
            app: .claude,
            primaryLimit: .standard(
                kind: .fiveHour,
                window: QuotaWindow(usedPercent: 12, resetsAt: fiveHourEnd, windowSeconds: 18_000)
            ),
            secondaryLimit: .standard(
                kind: .weekly,
                window: QuotaWindow(usedPercent: 34, resetsAt: weeklyEnd, windowSeconds: 604_800)
            ),
            modelLimits: [
                .model(
                    id: "opus",
                    displayName: "Opus",
                    window: QuotaWindow(usedPercent: 50, resetsAt: weeklyEnd, windowSeconds: 604_800),
                    isActive: true
                )
            ],
            planType: nil,
            fetchedAt: sampledAt
        )

        let result = QuotaCycleStore.record(
            payload: QuotaCyclePayload(trackingStartedAt: sampledAt),
            accountKey: "claude:primary",
            app: .claude,
            snapshot: snapshot,
            source: .api,
            sampledAt: sampledAt
        )

        XCTAssertEqual(Set(result.records.map(\.limitKind)), Set([.fiveHour, .weekly]))
        XCTAssertEqual(result.records.count, 2)
    }

    func testCycleStoreRecordsInactiveWeeklyWindow() {
        // is_active 只表示「当前哪个限制在起约束作用」；非当前约束的 weekly
        // 窗口同样返回有效 percent，周期记录必须继续采样，否则页面停在旧值。
        let sampledAt = Date(timeIntervalSince1970: 1_000)
        let weeklyEnd = sampledAt.addingTimeInterval(604_800)
        let snapshot = QuotaSnapshot(
            app: .claude,
            primaryLimit: .standard(
                kind: .fiveHour,
                window: QuotaWindow(usedPercent: 12, resetsAt: sampledAt.addingTimeInterval(18_000), windowSeconds: 18_000),
                isActive: true
            ),
            secondaryLimit: .standard(
                kind: .weekly,
                window: QuotaWindow(usedPercent: 34, resetsAt: weeklyEnd, windowSeconds: 604_800),
                isActive: false
            ),
            modelLimits: [],
            planType: nil,
            fetchedAt: sampledAt
        )

        let result = QuotaCycleStore.record(
            payload: QuotaCyclePayload(trackingStartedAt: sampledAt),
            accountKey: "claude:primary",
            app: .claude,
            snapshot: snapshot,
            source: .api,
            sampledAt: sampledAt
        )

        let weeklyRecord = result.records.first { $0.limitKind == .weekly }
        XCTAssertEqual(result.records.count, 2)
        XCTAssertEqual(weeklyRecord?.latestUsedPercent, 34)
        XCTAssertEqual(weeklyRecord?.allowanceSegments.first?.maximumUsedPercent, 34)
    }

    func testCycleStoreDeduplicatesSnapshotsAndRollsAtNewReset() {
        let sampledAt = Date(timeIntervalSince1970: 1_000)
        let firstReset = sampledAt.addingTimeInterval(18_000)
        var payload = QuotaCyclePayload(trackingStartedAt: sampledAt)
        payload = QuotaCycleStore.record(
            payload: payload,
            accountKey: "codex:primary:test",
            app: .codex,
            snapshot: snapshot(kind: .fiveHour, usedPercent: 10, reset: firstReset),
            source: .api,
            sampledAt: sampledAt
        )
        payload = QuotaCycleStore.record(
            payload: payload,
            accountKey: "codex:primary:test",
            app: .codex,
            snapshot: snapshot(kind: .fiveHour, usedPercent: 25, reset: firstReset),
            source: .api,
            sampledAt: sampledAt.addingTimeInterval(60)
        )
        XCTAssertEqual(payload.records.count, 1)
        XCTAssertEqual(payload.records.first?.latestUsedPercent, 25)
        XCTAssertEqual(payload.records.first?.latestAllowanceSegment?.maximumUsedPercent, 25)

        payload = QuotaCycleStore.record(
            payload: payload,
            accountKey: "codex:primary:test",
            app: .codex,
            snapshot: snapshot(
                kind: .fiveHour,
                usedPercent: 1,
                reset: firstReset.addingTimeInterval(18_000)
            ),
            source: .api,
            sampledAt: firstReset.addingTimeInterval(60)
        )
        XCTAssertEqual(payload.records.count, 2)
    }

    func testCycleStoreCreatesNewAllowanceWhenUsageResetsWithoutChangingResetTime() throws {
        let sampledAt = Date(timeIntervalSince1970: 1_000)
        let resetAt = sampledAt.addingTimeInterval(18_000)
        var payload = QuotaCycleStore.record(
            payload: QuotaCyclePayload(trackingStartedAt: sampledAt),
            accountKey: "claude:primary",
            app: .claude,
            snapshot: snapshot(kind: .fiveHour, usedPercent: 80, reset: resetAt),
            source: .api,
            sampledAt: sampledAt
        )
        let benefitResetAt = sampledAt.addingTimeInterval(60)
        payload = QuotaCycleStore.record(
            payload: payload,
            accountKey: "claude:primary",
            app: .claude,
            snapshot: snapshot(kind: .fiveHour, usedPercent: 0, reset: resetAt),
            source: .api,
            sampledAt: benefitResetAt
        )

        let cycle = try XCTUnwrap(payload.records.first)
        XCTAssertEqual(payload.records.count, 1)
        XCTAssertEqual(cycle.latestUsedPercent, 0)
        XCTAssertEqual(cycle.extraResetCount, 1)
        XCTAssertEqual(cycle.allowanceSegments.count, 2)
        XCTAssertEqual(cycle.allowanceSegments[0].endAt, benefitResetAt)
        XCTAssertEqual(cycle.allowanceSegments[1].startReason, .extraReset)
        XCTAssertEqual(cycle.allowanceSegments[1].baselineUsedPercent, 0)
    }

    func testCycleStoreDoesNotTreatSmallPercentageCorrectionAsExtraReset() throws {
        let sampledAt = Date(timeIntervalSince1970: 1_000)
        let resetAt = sampledAt.addingTimeInterval(18_000)
        var payload = QuotaCycleStore.record(
            payload: QuotaCyclePayload(trackingStartedAt: sampledAt),
            accountKey: "claude:primary",
            app: .claude,
            snapshot: snapshot(kind: .fiveHour, usedPercent: 25, reset: resetAt),
            source: .api,
            sampledAt: sampledAt
        )
        payload = QuotaCycleStore.record(
            payload: payload,
            accountKey: "claude:primary",
            app: .claude,
            snapshot: snapshot(kind: .fiveHour, usedPercent: 24, reset: resetAt),
            source: .api,
            sampledAt: sampledAt.addingTimeInterval(60)
        )

        let cycle = try XCTUnwrap(payload.records.first)
        XCTAssertEqual(cycle.extraResetCount, 0)
        XCTAssertEqual(cycle.latestUsedPercent, 24)
        XCTAssertEqual(cycle.latestAllowanceSegment?.maximumUsedPercent, 25)
    }

    func testCycleStoreClosesOverlappingCycleWhenOfficialResetTimeChanges() throws {
        let firstStart = Date(timeIntervalSince1970: 100_000)
        let firstReset = firstStart.addingTimeInterval(604_800)
        var payload = QuotaCycleStore.record(
            payload: QuotaCyclePayload(trackingStartedAt: firstStart),
            accountKey: "codex:primary:test",
            app: .codex,
            snapshot: snapshot(kind: .weekly, usedPercent: 40, reset: firstReset),
            source: .api,
            sampledAt: firstStart
        )
        let newStart = firstStart.addingTimeInterval(3_600)
        payload = QuotaCycleStore.record(
            payload: payload,
            accountKey: "codex:primary:test",
            app: .codex,
            snapshot: snapshot(
                kind: .weekly,
                usedPercent: 0,
                reset: newStart.addingTimeInterval(604_800)
            ),
            source: .api,
            sampledAt: newStart
        )

        XCTAssertEqual(payload.records.count, 2)
        let oldCycle = try XCTUnwrap(payload.records.first { $0.scheduledEndAt == firstReset })
        XCTAssertEqual(oldCycle.endAt, newStart)
        XCTAssertEqual(oldCycle.allowanceSegments.last?.endAt, newStart)
    }

    func testCycleStoreMergesSameCycleWhenResetAtJitters() {
        let sampledAt = Date(timeIntervalSince1970: 1_000)
        let firstReset = sampledAt.addingTimeInterval(604_800)
        var payload = QuotaCyclePayload(trackingStartedAt: sampledAt)
        // Codex 服务端 reset_at 秒级抖动：每次返回相差 1~3 秒。
        let jitters: [(TimeInterval, Double)] = [(3, 10), (1, 25), (2, 40)]
        for (index, jitter) in jitters.enumerated() {
            payload = QuotaCycleStore.record(
                payload: payload,
                accountKey: "codex:primary:test",
                app: .codex,
                snapshot: snapshot(
                    kind: .weekly,
                    usedPercent: jitter.1,
                    reset: firstReset.addingTimeInterval(jitter.0)
                ),
                source: .api,
                sampledAt: sampledAt.addingTimeInterval(TimeInterval(index) * 60)
            )
        }

        XCTAssertEqual(payload.records.count, 1, "reset_at 抖动不应产生重复周期记录")
        XCTAssertEqual(payload.records.first?.latestUsedPercent, 40)
    }

    func testCycleStoreKeepsActiveCycleWhenResetAtDriftsWithoutUsageReset() throws {
        let sampledAt = Date(timeIntervalSince1970: 100_000)
        let firstReset = sampledAt.addingTimeInterval(604_800)
        var payload = QuotaCyclePayload(trackingStartedAt: sampledAt)
        let samples: [(minutes: TimeInterval, usedPercent: Double)] = [
            (0, 0),
            (17, 0),
            (19, 0),
            (21, 20),
        ]

        for sample in samples {
            payload = QuotaCycleStore.record(
                payload: payload,
                accountKey: "codex:primary:test",
                app: .codex,
                snapshot: snapshot(
                    kind: .weekly,
                    usedPercent: sample.usedPercent,
                    reset: firstReset.addingTimeInterval(sample.minutes * 60)
                ),
                source: .api,
                sampledAt: sampledAt.addingTimeInterval(sample.minutes * 60)
            )
        }

        let cycle = try XCTUnwrap(payload.records.first)
        XCTAssertEqual(payload.records.count, 1, "额度未回落时 reset_at 分钟级漂移仍属于同一周期")
        XCTAssertEqual(cycle.startAt, sampledAt)
        XCTAssertEqual(cycle.endAt, firstReset.addingTimeInterval(21 * 60))
        XCTAssertEqual(cycle.latestUsedPercent, 20)
        XCTAssertEqual(cycle.allowanceSegments.count, 1)
    }

    func testCycleStoreDoesNotMergeLowUsageEarlyWeeklyReset() throws {
        let sampledAt = Date(timeIntervalSince1970: 100_000)
        let week: TimeInterval = 604_800
        let firstReset = sampledAt.addingTimeInterval(week)
        var payload = QuotaCycleStore.record(
            payload: QuotaCyclePayload(trackingStartedAt: sampledAt),
            accountKey: "codex:primary:test",
            app: .codex,
            snapshot: snapshot(kind: .weekly, usedPercent: 4, reset: firstReset),
            source: .api,
            sampledAt: sampledAt
        )
        let earlyResetAt = sampledAt.addingTimeInterval(2 * 86_400)
        payload = QuotaCycleStore.record(
            payload: payload,
            accountKey: "codex:primary:test",
            app: .codex,
            snapshot: snapshot(
                kind: .weekly,
                usedPercent: 2,
                reset: earlyResetAt.addingTimeInterval(week)
            ),
            source: .api,
            sampledAt: earlyResetAt
        )

        XCTAssertEqual(payload.records.count, 2, "低用量提前重置不能被第三重活跃匹配串成一期")
        let old = try XCTUnwrap(payload.records.first { $0.scheduledEndAt == firstReset })
        XCTAssertEqual(old.endAt, earlyResetAt)
    }

    func testCycleRebuildReasonListsChangedEntriesWithRedactedAccount() {
        let accountKey = "codex:primary:acct-secret-123"
        let reason = AppState.cycleRebuildReason(
            app: .codex,
            previousPartition: [
                "cycle|\(accountKey)|primary|2000|0.0|active",
                "cycle|\(accountKey)|secondary|9000|0.0|active",
            ],
            nextPartition: [
                "cycle|\(accountKey)|primary|2000|0.0|2000.0",
                "cycle|\(accountKey)|primary|4000|2000.0|active",
                "cycle|\(accountKey)|secondary|9000|0.0|active",
            ],
            accountSegmentsChanged: false,
            accountKeys: [accountKey]
        )

        XCTAssertFalse(reason.contains("acct-secret-123"), "账号键必须脱敏")
        XCTAssertTrue(reason.hasPrefix("app=codex"))
        XCTAssertTrue(reason.contains("removed=[cycle|acct#"))
        XCTAssertTrue(reason.contains("|primary|2000|0.0|active]"))
        XCTAssertTrue(reason.contains("|primary|4000|2000.0|active]"))
        XCTAssertFalse(reason.contains("secondary"), "未变化的条目不应出现")
        XCTAssertFalse(reason.contains("accountSegmentsChanged"))
    }

    func testCycleStoreKeepsScheduledEndAtUnderSubsecondJitter() throws {
        let sampledAt = Date(timeIntervalSince1970: 1_000)
        let firstReset = sampledAt.addingTimeInterval(18_000)
        var payload = QuotaCycleStore.record(
            payload: QuotaCyclePayload(trackingStartedAt: sampledAt),
            accountKey: "claude:primary",
            app: .claude,
            snapshot: snapshot(kind: .fiveHour, usedPercent: 10, reset: firstReset),
            source: .api,
            sampledAt: sampledAt
        )
        // Claude 服务端 resets_at 亚秒级抖动：容差内应保留既有边界，
        // 否则 cycleUsagePartition 会把漂移误判为周期滚动并触发全量重建。
        let jitters: [(TimeInterval, Double)] = [(0.1, 15), (0.9, 20)]
        for (index, jitter) in jitters.enumerated() {
            payload = QuotaCycleStore.record(
                payload: payload,
                accountKey: "claude:primary",
                app: .claude,
                snapshot: snapshot(
                    kind: .fiveHour,
                    usedPercent: jitter.1,
                    reset: firstReset.addingTimeInterval(jitter.0)
                ),
                source: .api,
                sampledAt: sampledAt.addingTimeInterval(TimeInterval(index + 1) * 60)
            )
        }

        let cycle = try XCTUnwrap(payload.records.first)
        XCTAssertEqual(payload.records.count, 1, "亚秒抖动不应产生重复周期记录")
        XCTAssertEqual(cycle.scheduledEndAt, firstReset, "亚秒抖动不应改写 scheduledEndAt")
        XCTAssertEqual(cycle.endAt, firstReset, "亚秒抖动不应滚动 endAt")
        XCTAssertEqual(cycle.latestUsedPercent, 20)
    }

    func testCycleStoreKeepsStartAtUnderEarlierSubsecondJitter() throws {
        let sampledAt = Date(timeIntervalSince1970: 1_000)
        let firstReset = sampledAt.addingTimeInterval(18_000)
        var payload = QuotaCycleStore.record(
            payload: QuotaCyclePayload(trackingStartedAt: sampledAt),
            accountKey: "claude:primary",
            app: .claude,
            snapshot: snapshot(kind: .fiveHour, usedPercent: 10, reset: firstReset),
            source: .api,
            sampledAt: sampledAt
        )
        let firstStart = try XCTUnwrap(payload.records.first).startAt
        // resets_at 逐次略早于此前所有采样时，startAt 不应跟着前移，否则每次都会改变周期指纹。
        for (index, jitter) in [-0.06, -0.3, -2.0].enumerated() {
            payload = QuotaCycleStore.record(
                payload: payload,
                accountKey: "claude:primary",
                app: .claude,
                snapshot: snapshot(
                    kind: .fiveHour,
                    usedPercent: 10,
                    reset: firstReset.addingTimeInterval(jitter)
                ),
                source: .api,
                sampledAt: sampledAt.addingTimeInterval(TimeInterval(index + 1) * 60)
            )
        }
        XCTAssertEqual(payload.records.count, 1)
        XCTAssertEqual(payload.records.first?.startAt, firstStart, "容差内的提前抖动不应改写 startAt")

        // 提前量达到容差时照常前移。
        let earlierReset = firstReset.addingTimeInterval(-6)
        payload = QuotaCycleStore.record(
            payload: payload,
            accountKey: "claude:primary",
            app: .claude,
            snapshot: snapshot(kind: .fiveHour, usedPercent: 10, reset: earlierReset),
            source: .api,
            sampledAt: sampledAt.addingTimeInterval(5 * 60)
        )
        XCTAssertEqual(payload.records.count, 1)
        XCTAssertEqual(payload.records.first?.startAt, earlierReset.addingTimeInterval(-18_000))
    }

    func testCycleStoreRollsScheduledEndAtWhenDriftReachesTolerance() throws {
        let sampledAt = Date(timeIntervalSince1970: 1_000)
        let firstReset = sampledAt.addingTimeInterval(18_000)
        var payload = QuotaCycleStore.record(
            payload: QuotaCyclePayload(trackingStartedAt: sampledAt),
            accountKey: "claude:primary",
            app: .claude,
            snapshot: snapshot(kind: .fiveHour, usedPercent: 10, reset: firstReset),
            source: .api,
            sampledAt: sampledAt
        )
        // 5s 为容差边界（≥5s 即写入新边界），随后再从 5s 处漂移 6s 应继续更新。
        for (index, drift) in [5, 11].enumerated() {
            let newReset = firstReset.addingTimeInterval(TimeInterval(drift))
            payload = QuotaCycleStore.record(
                payload: payload,
                accountKey: "claude:primary",
                app: .claude,
                snapshot: snapshot(
                    kind: .fiveHour,
                    usedPercent: 10 + Double(index) * 5,
                    reset: newReset
                ),
                source: .api,
                sampledAt: sampledAt.addingTimeInterval(TimeInterval(index + 2) * 60)
            )
        }

        let cycle = try XCTUnwrap(payload.records.first)
        XCTAssertEqual(payload.records.count, 1, "真实滚动仍应复用同一条周期记录")
        XCTAssertEqual(cycle.scheduledEndAt, firstReset.addingTimeInterval(11))
        XCTAssertEqual(cycle.endAt, firstReset.addingTimeInterval(11))
        XCTAssertEqual(cycle.latestUsedPercent, 15)
    }

    func testCycleStoreReusesFinishedCycleWhenServerReportsLateDriftedWindow() throws {
        let sampledAt = Date(timeIntervalSince1970: 100_000)
        let firstReset = sampledAt.addingTimeInterval(604_800)
        var payload = QuotaCycleStore.record(
            payload: QuotaCyclePayload(trackingStartedAt: sampledAt),
            accountKey: "claude:primary",
            app: .claude,
            snapshot: snapshot(kind: .weekly, usedPercent: 10, reset: firstReset),
            source: .api,
            sampledAt: sampledAt
        )
        // 采样时刻已过周期结束、服务端仍返回漂移的旧窗口 resets_at（差 <60s）、用量未回落：
        // 应视为同一周期的漂移视图更新原记录，而不是新建周期把旧记录误砍成残片。
        payload = QuotaCycleStore.record(
            payload: payload,
            accountKey: "claude:primary",
            app: .claude,
            snapshot: snapshot(kind: .weekly, usedPercent: 30, reset: firstReset.addingTimeInterval(0.5)),
            source: .api,
            sampledAt: firstReset.addingTimeInterval(120)
        )

        let cycle = try XCTUnwrap(payload.records.first)
        XCTAssertEqual(payload.records.count, 1, "晚到的旧窗口采样不应新建周期记录")
        XCTAssertEqual(cycle.endAt, firstReset, "不应滚动或收口已结束周期的边界")
        XCTAssertEqual(cycle.latestUsedPercent, 30)
        XCTAssertEqual(cycle.allowanceSegments.count, 1)
        XCTAssertEqual(cycle.allowanceSegments.first?.maximumUsedPercent, 30)
        XCTAssertNil(cycle.allowanceSegments.first?.endAt, "segment 不应被收口")
    }

    func testCloseOverlappingCyclesSkipsNearIdenticalStartRecord() throws {
        let start = Date(timeIntervalSince1970: 100_000)
        let week: TimeInterval = 604_800
        let oldStart = start.addingTimeInterval(0.3)
        var existing = cycleRecord(id: "drift-a", accountKey: "claude:primary", app: .claude,
                                   start: oldStart, end: oldStart.addingTimeInterval(week))
        var payload = QuotaCyclePayload(trackingStartedAt: start)
        payload.records = [existing]

        // 新采样 resets_at 与旧记录 endAt 差 0.5s（漂移），但用量明显回落，看起来像真重置：
        // record() 走新建分支，closeOverlappingCycles 不应把起点仅差毫秒级的旧记录误砍成残片。
        let driftedEnd = oldStart.addingTimeInterval(week).addingTimeInterval(0.5)
        payload = QuotaCycleStore.record(
            payload: payload,
            accountKey: "claude:primary",
            app: .claude,
            snapshot: snapshot(kind: .weekly, usedPercent: 2, reset: driftedEnd),
            source: .api,
            sampledAt: oldStart.addingTimeInterval(week + 120)
        )

        let kept = try XCTUnwrap(payload.records.first { $0.id == "drift-a" })
        XCTAssertEqual(kept.endAt, oldStart.addingTimeInterval(week), "起点漂移的旧记录不应被收口成残片")
        XCTAssertNil(kept.allowanceSegments.first?.endAt, "旧记录 segment 不应被收口")
        XCTAssertEqual(payload.records.count, 2, "回落采样应新建周期，但旧记录保持完整")
    }

    func testCloseOverlappingCyclesKeepsAdjacentCyclesWithSecondLevelOverlap() throws {
        let start = Date(timeIntervalSince1970: 100_000)
        let week: TimeInterval = 604_800
        let boundary = start.addingTimeInterval(week)
        let existing = cycleRecord(
            id: "earlier",
            accountKey: "claude:primary",
            app: .claude,
            start: start,
            end: boundary,
            usedPercent: 40
        )
        var payload = QuotaCyclePayload(trackingStartedAt: start)
        payload.records = [existing]

        // 新周期起点因独立 resets_at 抖动比旧周期终点早 1 秒。
        // 用量明显回落会走新建分支，但不应截短前一真实周期。
        let newStart = boundary.addingTimeInterval(-1)
        payload = QuotaCycleStore.record(
            payload: payload,
            accountKey: "claude:primary",
            app: .claude,
            snapshot: snapshot(
                kind: .weekly,
                usedPercent: 0,
                reset: newStart.addingTimeInterval(week)
            ),
            source: .api,
            sampledAt: newStart
        )

        let kept = try XCTUnwrap(payload.records.first { $0.id == "earlier" })
        XCTAssertEqual(payload.records.count, 2)
        XCTAssertEqual(kept.endAt, boundary, "秒级边界重叠不应截短旧周期")
        XCTAssertNil(kept.allowanceSegments.first?.endAt)
    }

    func testCleaningUpLegacyPayloadDropsShardsAndMergesOverlaps() throws {
        let start = Date(timeIntervalSince1970: 100_000)
        let week: TimeInterval = 604_800
        var payload = QuotaCyclePayload(version: 3, trackingStartedAt: start)
        payload.records = [
            cycleRecord(id: "dup-b", accountKey: "codex:primary:a", app: .codex,
                        start: start.addingTimeInterval(3), end: start.addingTimeInterval(3 + week)),
            cycleRecord(id: "dup-a", accountKey: "codex:primary:a", app: .codex,
                        start: start, end: start.addingTimeInterval(week)),
            cycleRecord(id: "shard-1", accountKey: "codex:primary:a", app: .codex,
                        start: start.addingTimeInterval(1), end: start.addingTimeInterval(2)),
            cycleRecord(id: "shard-2", accountKey: "codex:primary:a", app: .codex,
                        start: start.addingTimeInterval(week + 1), end: start.addingTimeInterval(week + 2)),
        ]

        let cleaned = QuotaCycleStore.cleaningUpLegacyPayload(payload)

        XCTAssertEqual(cleaned.records.count, 1, "残片应被删除、重叠完整周期应合并为一条")
        let kept = try XCTUnwrap(cleaned.records.first)
        XCTAssertEqual(kept.endAt, start.addingTimeInterval(3 + week), "应保留 endAt 最晚的周期")
        XCTAssertEqual(kept.firstSampleAt, start)
        XCTAssertEqual(kept.lastSampleAt, start.addingTimeInterval(3 + week))
        XCTAssertEqual(kept.reportedUsedPercent, 25, "重复 initial 段不能把额度百分比累加")
    }

    func testCleaningUpPayloadKeepsAdjacentCyclesWithSubsecondBoundaryOverlap() throws {
        let start = Date(timeIntervalSince1970: 100_000)
        let week: TimeInterval = 604_800
        // 相邻的两个真实周期，边界分别由各自采样时刻的 resets_at 推出，两侧抖动叠加
        // 会让后一周期的起点比前一周期的终点略早。这种亚秒毛刺不是重复记录：若按
        // 重叠去重，merging 只保留 base 的 startAt / endAt，较早那整段周期历史会被
        // 永久吞掉且无法从日志重建。
        var payload = QuotaCyclePayload(version: 3, trackingStartedAt: start)
        payload.records = [
            cycleRecord(id: "earlier", accountKey: "claude:primary", app: .claude,
                        start: start, end: start.addingTimeInterval(week + 0.67)),
            cycleRecord(id: "later", accountKey: "claude:primary", app: .claude,
                        start: start.addingTimeInterval(week + 0.51),
                        end: start.addingTimeInterval(2 * week)),
        ]

        let cleaned = QuotaCycleStore.cleaningUpLegacyPayload(payload)

        XCTAssertEqual(cleaned.records.count, 2, "亚秒级边界重叠只是抖动毛刺，两个周期都应保留")
        let earlier = try XCTUnwrap(cleaned.records.first { $0.id == "earlier" })
        XCTAssertEqual(earlier.startAt, start, "较早周期的时间段不应被吞掉")
        XCTAssertEqual(earlier.endAt, start.addingTimeInterval(week + 0.67))
    }

    func testCleaningUpPayloadDoesNotMergeAdjacentCyclesAfterOneSecondTruncation() throws {
        let start = Date(timeIntervalSince1970: 100_000)
        let week: TimeInterval = 604_800
        let scheduledBoundary = start.addingTimeInterval(week)
        let jitteredBoundary = scheduledBoundary.addingTimeInterval(-1)
        var earlier = cycleRecord(
            id: "earlier",
            accountKey: "claude:primary",
            app: .claude,
            start: start,
            end: jitteredBoundary,
            usedPercent: 30
        )
        earlier.scheduledEndAt = scheduledBoundary
        let later = cycleRecord(
            id: "later",
            accountKey: "claude:primary",
            app: .claude,
            start: jitteredBoundary,
            end: jitteredBoundary.addingTimeInterval(week),
            usedPercent: 35
        )

        let cleaned = QuotaCycleStore.cleaningUpLegacyPayload(QuotaCyclePayload(
            version: 4,
            trackingStartedAt: start,
            records: [earlier, later]
        ))

        XCTAssertEqual(cleaned.records.count, 2, "1 秒边界截断不是 reset 漂移残片")
        XCTAssertNotNil(cleaned.records.first { $0.id == "earlier" })
        XCTAssertNotNil(cleaned.records.first { $0.id == "later" })
    }

    func testCleaningUpPayloadCoalescesResetDriftButKeepsRealUsageReset() throws {
        let start = Date(timeIntervalSince1970: 100_000)
        let trueReset = start.addingTimeInterval(2 * 24 * 60 * 60)
        let minute: TimeInterval = 60

        var beforeReset = cycleRecord(
            id: "before-reset",
            accountKey: "codex:primary:a",
            app: .codex,
            start: start,
            end: trueReset,
            usedPercent: 100
        )
        beforeReset.scheduledEndAt = start.addingTimeInterval(604_800)

        var fragmentA = cycleRecord(
            id: "fragment-a",
            accountKey: "codex:primary:a",
            app: .codex,
            start: trueReset,
            end: trueReset.addingTimeInterval(17 * minute),
            usedPercent: 0
        )
        fragmentA.scheduledEndAt = trueReset.addingTimeInterval(604_800)

        var fragmentB = cycleRecord(
            id: "fragment-b",
            accountKey: "codex:primary:a",
            app: .codex,
            start: fragmentA.endAt,
            end: fragmentA.endAt.addingTimeInterval(2 * minute),
            usedPercent: 0
        )
        fragmentB.scheduledEndAt = fragmentB.startAt.addingTimeInterval(604_800)

        let current = cycleRecord(
            id: "current",
            accountKey: "codex:primary:a",
            app: .codex,
            start: fragmentB.endAt.addingTimeInterval(1),
            end: fragmentB.endAt.addingTimeInterval(604_801),
            usedPercent: 20
        )

        let cleaned = QuotaCycleStore.cleaningUpLegacyPayload(QuotaCyclePayload(
            version: 4,
            trackingStartedAt: start,
            records: [current, fragmentB, fragmentA, beforeReset]
        ))

        XCTAssertEqual(cleaned.records.count, 2)
        XCTAssertNotNil(cleaned.records.first { $0.id == "before-reset" }, "100% → 0% 是真实重置")
        let merged = try XCTUnwrap(cleaned.records.first { $0.id == "current" })
        XCTAssertEqual(merged.startAt, trueReset, "相邻片段相差 1 秒仍应合并")
        XCTAssertEqual(merged.latestUsedPercent, 20)
        XCTAssertEqual(merged.reportedUsedPercent, 20)
        XCTAssertEqual(merged.allowanceSegments.count, 1)
    }

    func testCycleStoreKeepsSeparateCyclesWhenWindowScheduleShifts() {
        // 服务端制式换档（如周四 11:34 → 周一 09:01）：新旧窗口的恢复时刻差数天。
        // 旧周期残片与新建周期不得归并，否则聚合被伪长周期污染。
        let start = Date(timeIntervalSince1970: 100_000)
        let week: TimeInterval = 604_800
        var earlier = cycleRecord(
            id: "legacy-truncated",
            accountKey: "codex:primary:a",
            app: .codex,
            start: start.addingTimeInterval(-4 * 86_400),
            end: start,
            usedPercent: 38
        )
        earlier.scheduledEndAt = start.addingTimeInterval(3 * 86_400)
        let later = cycleRecord(
            id: "shifted-window",
            accountKey: "codex:primary:a",
            app: .codex,
            start: start,
            end: start.addingTimeInterval(week),
            usedPercent: 40
        )

        let cleaned = QuotaCycleStore.cleaningUpLegacyPayload(QuotaCyclePayload(
            version: 4,
            trackingStartedAt: start,
            records: [earlier, later]
        ))

        XCTAssertEqual(cleaned.records.count, 2, "恢复时刻差数天的换档片段不得合并")
        XCTAssertNotNil(cleaned.records.first { $0.id == "legacy-truncated" })
        XCTAssertNotNil(cleaned.records.first { $0.id == "shifted-window" })
    }

    func testCycleStoreRepairsOversizedCycleWindowStart() {
        let start = Date(timeIntervalSince1970: 100_000)
        let week: TimeInterval = 604_800
        var oversized = cycleRecord(
            id: "oversized",
            accountKey: "codex:primary:a",
            app: .codex,
            start: start,
            end: start.addingTimeInterval(week + 4 * 86_400),
            usedPercent: 56
        )
        oversized.scheduledEndAt = start.addingTimeInterval(week + 4 * 86_400)

        let (repaired, ids) = QuotaCycleStore.repairingOversizedCycles(QuotaCyclePayload(
            version: 4,
            trackingStartedAt: start,
            records: [oversized]
        ))
        XCTAssertEqual(ids, ["oversized"])
        XCTAssertEqual(
            repaired.records.first?.startAt,
            start.addingTimeInterval(4 * 86_400),
            "超长记录起点 = 恢复时刻 − 窗口长度"
        )

        let (again, secondIDs) = QuotaCycleStore.repairingOversizedCycles(repaired)
        XCTAssertTrue(secondIDs.isEmpty, "修复后应幂等")
    }

    func testCycleStoreCreatesAccountSegmentsWithoutBackdatingSwitchedAccount() {
        let firstSample = Date(timeIntervalSince1970: 100_000)
        var payload = QuotaCycleStore.record(
            payload: QuotaCyclePayload(trackingStartedAt: firstSample),
            accountKey: "codex:primary:a",
            app: .codex,
            snapshot: snapshot(
                kind: .weekly,
                usedPercent: 20,
                reset: firstSample.addingTimeInterval(604_800)
            ),
            source: .api,
            sampledAt: firstSample
        )
        let switchedAt = firstSample.addingTimeInterval(3_600)
        payload = QuotaCycleStore.record(
            payload: payload,
            accountKey: "codex:primary:b",
            app: .codex,
            snapshot: snapshot(
                kind: .weekly,
                usedPercent: 5,
                reset: firstSample.addingTimeInterval(604_800)
            ),
            source: .api,
            sampledAt: switchedAt
        )

        XCTAssertEqual(payload.accountSegments.count, 2)
        XCTAssertEqual(payload.accountSegments[0].startAt, firstSample)
        XCTAssertEqual(payload.accountSegments[0].endAt, switchedAt)
        XCTAssertEqual(payload.accountSegments[1].startAt, switchedAt)
        XCTAssertNil(payload.accountSegments[1].endAt)
    }

    func testCycleStoreMigratesLegacyClaudeKeyWithoutChangingCycleID() throws {
        let sampledAt = Date(timeIntervalSince1970: 100_000)
        let accountKey = QuotaHistoryAccountKey.claudePrimary(email: "user@example.com")
        let payload = QuotaCycleStore.record(
            payload: QuotaCyclePayload(trackingStartedAt: sampledAt),
            accountKey: "claude:primary",
            app: .claude,
            snapshot: snapshot(
                kind: .fiveHour,
                usedPercent: 20,
                reset: sampledAt.addingTimeInterval(18_000)
            ),
            source: .api,
            sampledAt: sampledAt
        )
        let legacyID = try XCTUnwrap(payload.records.first?.id)

        let migrated = QuotaCycleStore.migratingLegacyClaudeAccountKey(payload, to: accountKey)

        XCTAssertEqual(migrated.records.first?.id, legacyID, "保留 cycleID 才能继续命中已有 rollup")
        XCTAssertEqual(migrated.records.first?.accountKey, accountKey)
        XCTAssertEqual(migrated.accountSegments.first?.accountKey, accountKey)
    }

    func testCycleStoreRequiresResetAndMarksMissingWindowLengthAsInferred() {
        let sampledAt = Date(timeIntervalSince1970: 100_000)
        let missingReset = QuotaSnapshot(
            app: .codex,
            primaryLimit: .standard(
                kind: .weekly,
                window: QuotaWindow(usedPercent: 10, resetsAt: nil, windowSeconds: 604_800)
            ),
            secondaryLimit: nil,
            planType: nil,
            fetchedAt: sampledAt
        )
        var payload = QuotaCycleStore.record(
            payload: QuotaCyclePayload(trackingStartedAt: sampledAt),
            accountKey: "codex:primary:a",
            app: .codex,
            snapshot: missingReset,
            source: .api,
            sampledAt: sampledAt
        )
        XCTAssertTrue(payload.records.isEmpty)

        let missingLength = QuotaSnapshot(
            app: .codex,
            primaryLimit: .standard(
                kind: .weekly,
                window: QuotaWindow(
                    usedPercent: 10,
                    resetsAt: sampledAt.addingTimeInterval(604_800),
                    windowSeconds: nil
                )
            ),
            secondaryLimit: nil,
            planType: nil,
            fetchedAt: sampledAt
        )
        payload = QuotaCycleStore.record(
            payload: payload,
            accountKey: "codex:primary:a",
            app: .codex,
            snapshot: missingLength,
            source: .api,
            sampledAt: sampledAt
        )
        XCTAssertEqual(payload.records.first?.boundaryQuality, .inferred)
    }

    func testQuotaCycleV2RecordMigratesIntoInitialAllowanceSegment() throws {
        let data = Data(#"""
        {
          "id": "legacy",
          "accountKey": "codex:primary:test",
          "app": "codex",
          "limitID": "weekly",
          "limitKind": "weekly",
          "startAt": 0,
          "endAt": 604800,
          "firstSampleAt": 0,
          "lastSampleAt": 60,
          "maximumUsedPercent": 37,
          "source": "api",
          "boundaryQuality": "observed"
        }
        """#.utf8)

        let cycle = try JSONDecoder().decode(QuotaCycleRecord.self, from: data)
        XCTAssertEqual(cycle.scheduledEndAt, cycle.endAt)
        XCTAssertEqual(cycle.latestUsedPercent, 37)
        XCTAssertEqual(cycle.allowanceSegments.count, 1)
        XCTAssertEqual(cycle.latestAllowanceSegment?.maximumUsedPercent, 37)
    }

    @MainActor
    func testCycleUsageUsesHalfOpenBoundariesAndDoesNotCrossAccounts() {
        let start = Date(timeIntervalSince1970: 10_000)
        let first = cycleRecord(
            id: "first",
            accountKey: "codex:primary:a",
            app: .codex,
            start: start,
            end: start.addingTimeInterval(100)
        )
        let second = cycleRecord(
            id: "second",
            accountKey: "codex:primary:a",
            app: .codex,
            start: first.endAt,
            end: first.endAt.addingTimeInterval(100)
        )
        let otherAccount = cycleRecord(
            id: "other",
            accountKey: "codex:primary:b",
            app: .codex,
            start: start,
            end: second.endAt
        )
        let entry = UsageEntry(
            app: .codex,
            conversationKey: "codex:test",
            model: "gpt-5.6",
            speed: .standard,
            day: UsageDay.startOfDay(for: first.endAt),
            timestamp: first.endAt,
            inputTokens: 100,
            outputTokens: 20,
            cacheReadTokens: 0,
            cacheCreationTokens: 0,
            costUSD: 1,
            costBreakdown: nil
        )
        let aggregator = CycleUsageAggregator()
        aggregator.ingest(
            entries: [entry],
            cycles: [first, second, otherAccount],
            accountSegments: [QuotaCycleAccountSegment(
                id: "a",
                accountKey: "codex:primary:a",
                app: .codex,
                startAt: start,
                endAt: nil
            )]
        )

        XCTAssertEqual(aggregator.snapshot().count, 1)
        XCTAssertEqual(aggregator.snapshot().first?.cycleID, "second")
    }

    @MainActor
    func testCycleUsageRebuildKeepsEntriesInTheirAccountSegments() {
        let start = Calendar.current.startOfDay(for: Date(timeIntervalSince1970: 200_000))
        let switchedAt = start.addingTimeInterval(3_600)
        let end = start.addingTimeInterval(7_200)
        let oldCycle = cycleRecord(
            id: "old-account",
            accountKey: "codex:primary:a",
            app: .codex,
            start: start,
            end: end
        )
        let newCycle = cycleRecord(
            id: "new-account",
            accountKey: "codex:primary:b",
            app: .codex,
            start: start,
            end: end
        )
        func entry(at timestamp: Date) -> UsageEntry {
            UsageEntry(
                app: .codex,
                conversationKey: "codex:test",
                model: "gpt-5.6",
                speed: .standard,
                day: start,
                timestamp: timestamp,
                inputTokens: 10,
                outputTokens: 0,
                cacheReadTokens: 0,
                cacheCreationTokens: 0,
                costUSD: 1,
                costBreakdown: nil
            )
        }
        let aggregator = CycleUsageAggregator()
        aggregator.ingest(
            entries: [entry(at: start.addingTimeInterval(60)), entry(at: switchedAt.addingTimeInterval(60))],
            cycles: [oldCycle, newCycle],
            accountSegments: [
                QuotaCycleAccountSegment(
                    id: "a",
                    accountKey: oldCycle.accountKey,
                    app: .codex,
                    startAt: start,
                    endAt: switchedAt
                ),
                QuotaCycleAccountSegment(
                    id: "b",
                    accountKey: newCycle.accountKey,
                    app: .codex,
                    startAt: switchedAt,
                    endAt: nil
                ),
            ]
        )

        XCTAssertEqual(Set(aggregator.snapshot().map(\.cycleID)), Set(["old-account", "new-account"]))
        XCTAssertEqual(aggregator.snapshot().reduce(0) { $0 + $1.inputTokens }, 20)
    }

    @MainActor
    func testOtherAgentCodexSubscriptionUsageCountsOnlyWhenIncluded() {
        let start = Date(timeIntervalSince1970: 300_000)
        let cycle = cycleRecord(
            id: "codex-weekly",
            accountKey: "codex:primary:a",
            app: .codex,
            start: start,
            end: start.addingTimeInterval(3_600)
        )
        let segments = [QuotaCycleAccountSegment(
            id: "a",
            accountKey: cycle.accountKey,
            app: .codex,
            startAt: start,
            endAt: nil
        )]
        func entry(_ app: UsageApp, _ conversationKey: String, _ model: String, input: Int) -> UsageEntry {
            UsageEntry(
                app: app,
                conversationKey: conversationKey,
                model: model,
                speed: .standard,
                day: UsageDay.startOfDay(for: start),
                timestamp: start.addingTimeInterval(60),
                inputTokens: input,
                outputTokens: 0,
                cacheReadTokens: 0,
                cacheCreationTokens: 0,
                costUSD: 1,
                costBreakdown: nil
            )
        }
        let aggregator = CycleUsageAggregator()
        aggregator.ingest(
            entries: [
                entry(.codex, "codex:a", "gpt-5.6", input: 100),
                entry(.pi, "pi:a", "openai-codex/gpt-5.6", input: 10),
                // Pi 的 `openai/` 是 API Key，不消耗订阅额度。
                entry(.pi, "pi:b", "openai/gpt-5.6", input: 1_000),
                entry(.pi, "pi:c", "deepseek/deepseek-v4", input: 1_000),
                // DSH 的模型标签是 `provider/model`，只有 `openai-codex` 渠道走 Codex 订阅。
                entry(.dsh, "dsh:a", "openai-codex/gpt-6.1-sol", input: 3),
                entry(.dsh, "dsh:b", "commandcode/deepseek/deepseek-v4.1-flash", input: 1_000),
            ],
            cycles: [cycle],
            accountSegments: segments
        )
        aggregator.replaceConversations(
            app: .opencode,
            conversationKeys: ["opencode:a"],
            entries: [entry(.opencode, "opencode:a", "openai/gpt-5.6", input: 5)],
            cycles: [cycle],
            accountSegments: segments
        )

        func totalInput(otherAgentSources: Set<UsageApp>) -> Int? {
            aggregator.summaries(
                cycles: [cycle],
                kind: .weekly,
                app: .codex,
                otherAgentSources: otherAgentSources
            ).first?.totals.inputTokens
        }
        let allSources = CycleUsageAggregator.otherAgentSourceApps
        XCTAssertEqual(totalInput(otherAgentSources: []), 100)
        XCTAssertEqual(totalInput(otherAgentSources: allSources), 118)
        XCTAssertEqual(totalInput(otherAgentSources: [.pi, .dsh]), 113)

        // OpenCode 刷新会话给出完整用量，按会话替换而不是累加。
        aggregator.replaceConversations(
            app: .opencode,
            conversationKeys: ["opencode:a"],
            entries: [entry(.opencode, "opencode:a", "openai/gpt-5.6", input: 7)],
            cycles: [cycle],
            accountSegments: segments
        )
        XCTAssertEqual(totalInput(otherAgentSources: allSources), 120)

        // 只重建 Pi 时不动 Codex 与 OpenCode 的桶。
        aggregator.rebuildRange(
            exactEntries: [entry(.pi, "pi:a", "openai-codex/gpt-5.6", input: 20)],
            cycles: [cycle],
            accountSegments: segments,
            affectedCycleIDs: [cycle.id],
            sourceApps: [.pi]
        )
        XCTAssertEqual(totalInput(otherAgentSources: []), 100)
        XCTAssertEqual(totalInput(otherAgentSources: allSources), 130)

        // DSH 换 generation / 重扫时按会话替换，其余会话不受影响。
        aggregator.replaceConversations(
            app: .dsh,
            conversationKeys: ["dsh:a"],
            entries: [entry(.dsh, "dsh:a", "openai-codex/gpt-6.1-sol", input: 4)],
            cycles: [cycle],
            accountSegments: segments
        )
        XCTAssertEqual(totalInput(otherAgentSources: allSources), 131)
    }

    @MainActor
    func testAntigravityCycleAttributionAndIndependentToggle() {
        XCTAssertEqual(CycleUsageAggregator.cycleApp(app: .pi, model: "antigravity/gemini-3.8-flash"), .antigravity)
        XCTAssertEqual(CycleUsageAggregator.cycleApp(app: .pi, model: "magpie/agy-cli/gemini-4-hydrogen"), .antigravity)
        XCTAssertEqual(CycleUsageAggregator.cycleApp(app: .opencode, model: "antigravity-acp/gemini-4-hydrogen"), .antigravity)
        XCTAssertEqual(CycleUsageAggregator.cycleApp(app: .dsh, model: "agy/gemini-4-neon"), .antigravity)
        XCTAssertEqual(CycleUsageAggregator.cycleApp(app: .pi, model: "google-antigravity/gemini-4-hydrogen"), .antigravity)
        XCTAssertNil(CycleUsageAggregator.cycleApp(app: .pi, model: "antigravity/gemini-4-argon"))
        XCTAssertEqual(CycleUsageAggregator.cycleApp(app: .pi, model: "magpie/agy-cli/gemini-4-carbon"), .antigravity)
        XCTAssertNil(
            CycleUsageAggregator.cycleApp(
                app: .pi,
                model: "magpie/agy-cli/gemini-4-carbon",
                includesAntigravityCarbon: false
            )
        )
        XCTAssertNil(CycleUsageAggregator.cycleApp(app: .pi, model: "antigravity/claude-sonnet-5"))
        XCTAssertNil(CycleUsageAggregator.cycleApp(app: .pi, model: "google/gemini-4-hydrogen"))

        let start = Date(timeIntervalSince1970: 200_000)
        let end = start.addingTimeInterval(5 * 3600)
        let agyCycle = cycleRecord(
            id: "antigravity-weekly", accountKey: "primary:user@example.com", app: .antigravity,
            start: start, end: end
        )
        let segments = [
            QuotaCycleAccountSegment(
                id: "a", accountKey: agyCycle.accountKey, app: .antigravity, startAt: start, endAt: nil
            )
        ]
        func makeEntry(_ app: UsageApp, _ key: String, _ model: String, input: Int) -> UsageEntry {
            UsageEntry(
                app: app,
                conversationKey: key,
                model: model,
                speed: .standard,
                day: UsageDay.startOfDay(for: start),
                timestamp: start.addingTimeInterval(600),
                inputTokens: input,
                outputTokens: 0,
                cacheReadTokens: 0,
                cacheCreationTokens: 0,
                costUSD: Decimal(input) / 1000
            )
        }

        let aggregator = CycleUsageAggregator()
        aggregator.ingest(
            entries: [
                makeEntry(.antigravity, "agy:1", "gemini-4-hydrogen", input: 100),
                makeEntry(.pi, "pi:1", "magpie/agy-cli/gemini-4-hydrogen", input: 25),
                makeEntry(.pi, "pi:2", "antigravity/gemini-4-argon", input: 40),
                makeEntry(.opencode, "oc:1", "agy/gemini-3.8-flash", input: 10),
                makeEntry(.dsh, "dsh:1", "antigravity-acp/gemini-4-hydrogen", input: 5)
            ],
            cycles: [agyCycle],
            accountSegments: segments
        )

        func totalInput(_ sourcesByApp: [UsageApp: Set<UsageApp>]) -> Int? {
            aggregator.summaries(
                cycles: [agyCycle],
                kind: .weekly,
                app: .antigravity,
                otherAgentSourcesByApp: sourcesByApp,
                now: start.addingTimeInterval(3600)
            ).first?.totals.inputTokens
        }

        XCTAssertEqual(totalInput([:]), 100)
        XCTAssertEqual(totalInput([.codex: CycleUsageAggregator.otherAgentSourceApps]), 100)
        XCTAssertEqual(totalInput([.antigravity: CycleUsageAggregator.otherAgentSourceApps]), 140)
        XCTAssertEqual(totalInput([.antigravity: [.pi, .dsh]]), 130)

        // agy 插件对话库已覆盖：始终计入，日志里经 Magpie 的同一批请求（25）不再计；直连的照旧。
        func bridgedInput(_ sources: Set<UsageApp>, coverageStart: Date) -> Int? {
            let bridge = CycleUsageAggregator()
            bridge.ingest(
                entries: [makeEntry(.antigravity, "agy:bridge", "gemini-4-hydrogen", input: 30)],
                cycles: [agyCycle], accountSegments: segments
            )
            return aggregator.summaries(
                cycles: [agyCycle], kind: .weekly, app: .antigravity,
                otherAgentSourcesByApp: [.antigravity: sources],
                bridgeBuckets: bridge.snapshot(), bridgeCoverageStart: coverageStart,
                now: start.addingTimeInterval(3600)
            ).first?.totals.inputTokens
        }
        XCTAssertEqual(bridgedInput([], coverageStart: start), 130)
        XCTAssertEqual(bridgedInput(CycleUsageAggregator.otherAgentSourceApps, coverageStart: start), 145)
        XCTAssertEqual(bridgedInput([.pi], coverageStart: end), 155)
        XCTAssertTrue(CycleUsageAggregator.isBridgedAntigravityModel("magpie-anthropic/agy-cli/gemini-4-hydrogen"))
        XCTAssertFalse(CycleUsageAggregator.isBridgedAntigravityModel("antigravity/gemini-4-hydrogen"))
        XCTAssertFalse(CycleUsageAggregator.isSubscriptionUsage(app: .antigravity, model: "claude-sonnet-5-5"))
        XCTAssertTrue(CycleUsageAggregator.isSubscriptionUsage(app: .antigravity, model: "gemini-4-carbon"))
        XCTAssertFalse(
            CycleUsageAggregator.isSubscriptionUsage(
                app: .antigravity,
                model: "gemini-4-carbon",
                includesAntigravityCarbon: false
            )
        )
    }

    @MainActor
    func testAntigravityCarbonIncludedOnlyWhenNoIndependentCarbonQuota() {
        let sharedSnapshot = AntigravityQuotaClient.parse(root: ["groups": antigravitySummaryGroups()]).snapshot
        XCTAssertFalse(sharedSnapshot.hasIndependentAntigravityCarbonQuota)

        let independentGroups = antigravityGroupsWithArgon() + [[
            "displayName": "Gemini 4 Carbon",
            "buckets": [[
                "bucketId": "gemini-carbon-wtu-weekly",
                "displayName": "Gemini 4 Carbon Weekly Limit",
                "window": "weekly",
                "remainingFraction": 0.5,
                "resetTime": "2026-11-26T03:40:17Z",
            ]],
        ]]
        let independentSnapshot = AntigravityQuotaClient.parse(root: ["groups": independentGroups]).snapshot
        XCTAssertTrue(independentSnapshot.hasIndependentAntigravityCarbonQuota)

        // AntigravitySummaryGroups 的 gemini-weekly resetTime 为 2026-10-25T15:40:17Z，remaining=0.8439504（已用 > 0）。
        let sampledAt = Date(timeIntervalSince1970: 1_792_800_000) // 2026-10-24 左右
        var cyclePayload = QuotaCycleStore.record(
            payload: QuotaCyclePayload(trackingStartedAt: sampledAt.addingTimeInterval(-3600)),
            accountKey: "antigravity:primary:user@example.com",
            app: .antigravity,
            snapshot: sharedSnapshot,
            source: .antigravityCLI,
            sampledAt: sampledAt
        )
        let sharedWeekly = cyclePayload.records.first { $0.limitID == "gemini-weekly" }
        XCTAssertEqual(sharedWeekly?.hasIndependentCarbonQuota, false)

        cyclePayload = QuotaCycleStore.record(
            payload: cyclePayload,
            accountKey: "antigravity:primary:user@example.com",
            app: .antigravity,
            snapshot: independentSnapshot,
            source: .antigravityCLI,
            sampledAt: sampledAt.addingTimeInterval(300)
        )
        let updatedWeekly = cyclePayload.records.first { $0.limitID == "gemini-weekly" }
        XCTAssertEqual(updatedWeekly?.hasIndependentCarbonQuota, true)

        let start = Date(timeIntervalSince1970: 400_000)
        let end = start.addingTimeInterval(7 * 24 * 3600)
        var sharedCycle = cycleRecord(
            id: "agy-shared", accountKey: "antigravity:primary:user@example.com", app: .antigravity,
            start: start, end: end
        )
        sharedCycle.hasIndependentCarbonQuota = false

        var independentCycle = cycleRecord(
            id: "agy-independent", accountKey: "antigravity:primary:user@example.com", app: .antigravity,
            start: start.addingTimeInterval(10 * 24 * 3600),
            end: end.addingTimeInterval(10 * 24 * 3600)
        )
        independentCycle.hasIndependentCarbonQuota = true

        var legacyCycle = cycleRecord(
            id: "agy-legacy", accountKey: "antigravity:primary:user@example.com", app: .antigravity,
            start: start.addingTimeInterval(20 * 24 * 3600),
            end: end.addingTimeInterval(20 * 24 * 3600)
        )
        legacyCycle.hasIndependentCarbonQuota = nil

        let segments = [
            QuotaCycleAccountSegment(
                id: "seg", accountKey: "antigravity:primary:user@example.com",
                app: .antigravity, startAt: start, endAt: nil
            ),
        ]
        func makeEntry(_ app: UsageApp, _ key: String, _ model: String, at ts: Date, input: Int) -> UsageEntry {
            UsageEntry(
                app: app,
                conversationKey: key,
                model: model,
                speed: .standard,
                day: UsageDay.startOfDay(for: ts),
                timestamp: ts,
                inputTokens: input,
                outputTokens: 0,
                cacheReadTokens: 0,
                cacheCreationTokens: 0,
                costUSD: Decimal(input) / 1000,
                costBreakdown: nil
            )
        }

        let entries = [
            makeEntry(.antigravity, "agy:s1", "gemini-4-neon", at: start.addingTimeInterval(600), input: 100),
            makeEntry(.antigravity, "agy:s2", "gemini-4-carbon", at: start.addingTimeInterval(700), input: 200),
            makeEntry(.pi, "pi:s1", "antigravity/gemini-4-carbon", at: start.addingTimeInterval(800), input: 50),
            makeEntry(.antigravity, "agy:i1", "gemini-4-neon", at: independentCycle.startAt.addingTimeInterval(600), input: 100),
            makeEntry(.antigravity, "agy:i2", "gemini-4-carbon", at: independentCycle.startAt.addingTimeInterval(700), input: 200),
            makeEntry(.pi, "pi:i1", "antigravity/gemini-4-carbon", at: independentCycle.startAt.addingTimeInterval(800), input: 50),
            makeEntry(.antigravity, "agy:l1", "gemini-4-neon", at: legacyCycle.startAt.addingTimeInterval(600), input: 100),
            makeEntry(.antigravity, "agy:l2", "gemini-4-carbon", at: legacyCycle.startAt.addingTimeInterval(700), input: 200),
        ]

        let aggregator = CycleUsageAggregator()
        aggregator.ingest(
            entries: entries,
            cycles: [sharedCycle, independentCycle, legacyCycle],
            accountSegments: segments
        )
        let bridge = CycleUsageAggregator()
        bridge.ingest(
            entries: [
                makeEntry(.antigravity, "agy:b1", "gemini-4-carbon", at: start.addingTimeInterval(900), input: 30),
                makeEntry(.antigravity, "agy:b2", "gemini-4-carbon", at: independentCycle.startAt.addingTimeInterval(900), input: 30),
            ],
            cycles: [sharedCycle, independentCycle],
            accountSegments: segments
        )

        let sharedAndIndependent = aggregator.summaries(
            cycles: [sharedCycle, independentCycle, legacyCycle],
            kind: .weekly,
            app: .antigravity,
            otherAgentSourcesByApp: [.antigravity: [.pi]],
            bridgeBuckets: bridge.snapshot(),
            bridgeCoverageStart: start,
            antigravityHasIndependentCarbonQuota: false,
            now: legacyCycle.endAt
        )
        let byID = Dictionary(uniqueKeysWithValues: sharedAndIndependent.map { ($0.cycle.id, $0.totals.inputTokens) })
        XCTAssertEqual(byID["agy-shared"], 380, "共享池周期应计入 Carbon（自身 + 其他 Agent + Bridge）")
        XCTAssertEqual(byID["agy-independent"], 100, "独立 Carbon 周期应排除 Carbon")
        XCTAssertEqual(byID["agy-legacy"], 300, "旧周期按当前快照回退为共享时应计入 Carbon")

        let legacyWithIndependentFallback = aggregator.summaries(
            cycles: [legacyCycle],
            kind: .weekly,
            app: .antigravity,
            otherAgentSourcesByApp: [:],
            antigravityHasIndependentCarbonQuota: true,
            now: legacyCycle.endAt
        )
        XCTAssertEqual(legacyWithIndependentFallback.first?.totals.inputTokens, 100)

        let daily = UsageAggregator()
        daily.ingest(entries)
        XCTAssertEqual(
            daily.subscriptionCost(for: .antigravity, from: UsageDay.startOfDay(for: start), to: end, antigravityIncludesCarbon: true),
            Decimal(string: "0.3")
        )
        XCTAssertEqual(
            daily.subscriptionCost(for: .antigravity, from: UsageDay.startOfDay(for: start), to: end, antigravityIncludesCarbon: false),
            Decimal(string: "0.1")
        )
        XCTAssertEqual(
            daily.otherAgentSubscriptionCost(
                for: .antigravity,
                sources: [.pi],
                from: UsageDay.startOfDay(for: start),
                to: end,
                antigravityIncludesCarbon: true
            ),
            Decimal(string: "0.05")
        )
        XCTAssertEqual(
            daily.otherAgentSubscriptionCost(
                for: .antigravity,
                sources: [.pi],
                from: UsageDay.startOfDay(for: start),
                to: end,
                antigravityIncludesCarbon: false
            ),
            0
        )
    }

    func testSubscriptionUsageMatchesOnlyOfficialModels() {
        let codex: [(String, Bool)] = [
            ("gpt-6.1-sol", true),
            ("codex-auto-review", true),
            ("o4-mini", true),
            ("openai/gpt-5.6", true),
            ("openai-codex/gpt-5.6", true),
            ("commandcode/deepseek/deepseek-v4.1-flash", false),
            ("openai/deepseek/deepseek-v4", false),
            ("grok-4.7", false),
            ("deepseek-v4", false),
            ("claude-sonnet-5", false),
        ]
        for (model, expected) in codex {
            XCTAssertEqual(CycleUsageAggregator.isSubscriptionUsage(app: .codex, model: model), expected, model)
        }
        let claude: [(String, Bool)] = [
            ("claude-opus-5", true),
            ("Claude-Sonnet-5", true),
            ("deepseek-v4", false),
            ("glm-5.3", false),
            ("gpt-6.1-sol", false),
            ("<synthetic>", false),
        ]
        for (model, expected) in claude {
            XCTAssertEqual(CycleUsageAggregator.isSubscriptionUsage(app: .claude, model: model), expected, model)
        }
        XCTAssertTrue(CycleUsageAggregator.isSubscriptionUsage(app: .pi, model: "openai-codex/gpt-5.6"))
    }

    func testSubscriptionCostExcludesNonSubscriptionModels() {
        let start = Date(timeIntervalSince1970: 300_000)
        let day = UsageDay.startOfDay(for: start)
        func entry(_ app: UsageApp, _ model: String, input: Int, cost: Decimal) -> UsageEntry {
            UsageEntry(
                app: app,
                conversationKey: "\(app.rawValue):\(model)",
                model: model,
                speed: .standard,
                day: day,
                timestamp: start.addingTimeInterval(60),
                inputTokens: input,
                outputTokens: 0,
                cacheReadTokens: 0,
                cacheCreationTokens: 0,
                costUSD: cost,
                costBreakdown: nil
            )
        }
        let entries = [
            entry(.codex, "gpt-6.1-sol", input: 100, cost: 1),
            entry(.codex, "commandcode/deepseek/deepseek-v4.1-flash", input: 1_000, cost: 10),
            entry(.codex, "grok-4.7", input: 1_000, cost: 10),
            entry(.claude, "claude-opus-5", input: 200, cost: 2),
            entry(.claude, "deepseek-v4", input: 1_000, cost: 10),
        ]

        let daily = UsageAggregator()
        daily.ingestLocal(entries)
        XCTAssertEqual(daily.subscriptionCost(for: .codex, from: day, to: day.addingTimeInterval(86_400)), 1)
        XCTAssertEqual(daily.subscriptionCost(for: .claude, from: day, to: day.addingTimeInterval(86_400)), 2)
        XCTAssertEqual(daily.todaySubscriptionCost(for: .codex, now: start), 1)

        // 周期桶仍保存全部用量，汇总时只计订阅模型。
        var cycles: [QuotaCycleRecord] = []
        var segments: [QuotaCycleAccountSegment] = []
        for app in [UsageApp.codex, .claude] {
            let cycle = cycleRecord(
                id: "\(app.rawValue)-weekly",
                accountKey: "\(app.rawValue):primary",
                app: app,
                start: start,
                end: start.addingTimeInterval(3_600)
            )
            cycles.append(cycle)
            segments.append(QuotaCycleAccountSegment(
                id: app.rawValue,
                accountKey: cycle.accountKey,
                app: app,
                startAt: start,
                endAt: nil
            ))
        }
        let aggregator = CycleUsageAggregator()
        aggregator.ingest(entries: entries, cycles: cycles, accountSegments: segments)
        XCTAssertEqual(aggregator.snapshot().count, 5)
        func totalInput(_ app: UsageApp) -> Int? {
            aggregator.summaries(cycles: cycles, kind: .weekly, app: app).first?.totals.inputTokens
        }
        XCTAssertEqual(totalInput(.codex), 100)
        XCTAssertEqual(totalInput(.claude), 200)
    }

    func testCycleForecastStartsWithAnyObservedUsage() {
        let cycle = cycleRecord(
            id: "forecast",
            accountKey: "claude:primary",
            app: .claude,
            start: Date(timeIntervalSince1970: 1_000),
            end: Date(timeIntervalSince1970: 2_000),
            usedPercent: 20
        )
        var totals = UsageTotals.zero
        totals.inputTokens = 1_000
        totals.costUSD = 40
        let summary = CycleUsageSummary(
            cycle: cycle,
            totals: totals,
            currentAllowanceTotals: totals,
            quality: .exact
        )
        XCTAssertEqual(summary.estimatedFullAllowanceTokens, 5_000)
        XCTAssertEqual(summary.estimatedFullAllowanceCostUSD, 200)
        XCTAssertEqual(summary.forecastConfidence, .rough)

        var lowUsage = cycle
        lowUsage.latestUsedPercent = 9.9
        lowUsage.allowanceSegments[0].latestUsedPercent = 9.9
        lowUsage.allowanceSegments[0].maximumUsedPercent = 9.9
        let lowSummary = CycleUsageSummary(
            cycle: lowUsage,
            totals: totals,
            currentAllowanceTotals: totals,
            quality: .exact
        )
        XCTAssertEqual(lowSummary.estimatedFullAllowanceTokens, 10_101)
        if let projectedCost = lowSummary.estimatedFullAllowanceCostUSD {
            XCTAssertEqual(
                NSDecimalNumber(decimal: projectedCost).doubleValue,
                404.04,
                accuracy: 0.01
            )
        } else {
            XCTFail("Low-observation cost should still be forecast")
        }
        XCTAssertEqual(lowSummary.forecastConfidence, .early)
    }

    func testCycleForecastUsesObservedDeltaAfterNonzeroBaseline() {
        var cycle = cycleRecord(
            id: "baseline",
            accountKey: "claude:primary",
            app: .claude,
            start: Date(timeIntervalSince1970: 1_000),
            end: Date(timeIntervalSince1970: 2_000),
            usedPercent: 40
        )
        cycle.allowanceSegments[0].baselineUsedPercent = 20
        var totals = UsageTotals.zero
        totals.inputTokens = 1_000
        totals.costUSD = 20
        let summary = CycleUsageSummary(
            cycle: cycle,
            totals: totals,
            currentAllowanceTotals: totals,
            quality: .exact
        )

        XCTAssertEqual(summary.forecastObservedPercent, 20)
        XCTAssertEqual(summary.estimatedFullAllowanceTokens, 5_000)
        XCTAssertEqual(summary.estimatedFullAllowanceCostUSD, 100)

        let incompleteSummary = CycleUsageSummary(
            cycle: cycle,
            totals: totals,
            currentAllowanceTotals: totals,
            quality: .incomplete
        )
        XCTAssertEqual(incompleteSummary.estimatedFullAllowanceTokens, 5_000)
        XCTAssertEqual(incompleteSummary.estimatedFullAllowanceCostUSD, 100)
        XCTAssertEqual(incompleteSummary.forecastConfidence, .rough)
    }

    func testCycleForecastRequiresObservedUsageAndAValueBasis() {
        var cycle = cycleRecord(
            id: "forecast-basis",
            accountKey: "claude:primary",
            app: .claude,
            start: Date(timeIntervalSince1970: 1_000),
            end: Date(timeIntervalSince1970: 2_000),
            usedPercent: 0
        )
        var totals = UsageTotals.zero
        totals.inputTokens = 1_000
        totals.costUSD = 20

        let noObservedUsage = CycleUsageSummary(
            cycle: cycle,
            totals: totals,
            currentAllowanceTotals: totals,
            quality: .exact
        )
        XCTAssertNil(noObservedUsage.estimatedFullAllowanceTokens)
        XCTAssertNil(noObservedUsage.estimatedFullAllowanceCostUSD)
        XCTAssertNil(noObservedUsage.forecastConfidence)

        cycle.latestUsedPercent = 20
        cycle.allowanceSegments[0].latestUsedPercent = 20
        cycle.allowanceSegments[0].maximumUsedPercent = 20

        var tokensOnly = totals
        tokensOnly.costUSD = 0
        let noCostBasis = CycleUsageSummary(
            cycle: cycle,
            totals: tokensOnly,
            currentAllowanceTotals: tokensOnly,
            quality: .exact
        )
        XCTAssertEqual(noCostBasis.estimatedFullAllowanceTokens, 5_000)
        XCTAssertNil(noCostBasis.estimatedFullAllowanceCostUSD)

        let noTokenBasis = CycleUsageSummary(
            cycle: cycle,
            totals: .zero,
            currentAllowanceTotals: .zero,
            quality: .exact
        )
        XCTAssertNil(noTokenBasis.estimatedFullAllowanceTokens)
        XCTAssertNil(noTokenBasis.estimatedFullAllowanceCostUSD)
        XCTAssertNil(noTokenBasis.forecastConfidence)
    }

    func testCycleForecastRequiresObservedIncreaseWhenBaselineIsFull() {
        // 首次采样已为 100%、之后没有继续增长时，实际观察增量为 0，
        // 不能把官方快照的 100% 当成可靠的本机预估依据。
        var cycle = cycleRecord(
            id: "full-baseline",
            accountKey: "claude:primary",
            app: .claude,
            start: Date(timeIntervalSince1970: 1_000),
            end: Date(timeIntervalSince1970: 2_000),
            usedPercent: 100
        )
        cycle.allowanceSegments[0].baselineUsedPercent = 100
        cycle.allowanceSegments[0].maximumUsedPercent = 100
        cycle.allowanceSegments[0].latestUsedPercent = 100

        var totals = UsageTotals.zero
        totals.inputTokens = 1_000
        totals.costUSD = 20

        let summary = CycleUsageSummary(
            cycle: cycle,
            totals: totals,
            currentAllowanceTotals: totals,
            quality: .exact
        )

        XCTAssertEqual(summary.forecastObservedPercent, 0)
        XCTAssertNil(summary.estimatedFullAllowanceTokens)
        XCTAssertNil(summary.estimatedFullAllowanceCostUSD)
        XCTAssertNil(summary.forecastConfidence)
    }

    func testCycleUsageRollupRejectsV3ForOneTimeRebuild() throws {
        var legacy = CycleUsageRollupPayload()
        legacy.version = 3
        let legacyData = try JSONEncoder().encode(legacy)
        XCTAssertNil(CycleUsageRollupCache.decode(legacyData))

        let current = CycleUsageRollupPayload()
        let currentData = try JSONEncoder().encode(current)
        XCTAssertEqual(
            CycleUsageRollupCache.decode(currentData)?.version,
            CycleUsageRollupPayload.currentVersion
        )

        var legacyV4 = CycleUsageRollupPayload()
        legacyV4.initialRebuildCompletedAt = Date(timeIntervalSince1970: 1_000)
        legacyV4.initialRebuildCompletedApps = nil
        let legacyV4Data = try JSONEncoder().encode(legacyV4)
        XCTAssertEqual(
            CycleUsageRollupCache.decode(legacyV4Data)?.effectiveInitialRebuildCompletedApps,
            [.codex, .claude],
            "旧 v4 的全局完成时间应兼容迁移为两个 Provider 均已完成"
        )

        var partialV4 = CycleUsageRollupPayload()
        partialV4.initialRebuildCompletedApps = [.codex]
        let partialV4Data = try JSONEncoder().encode(partialV4)
        XCTAssertEqual(
            CycleUsageRollupCache.decode(partialV4Data)?.effectiveInitialRebuildCompletedApps,
            [.codex]
        )
    }

    func testCycleForecastUsesKnownCostWhenSomeUsageIsUnpriced() {
        let cycle = cycleRecord(
            id: "partially-unpriced",
            accountKey: "claude:primary",
            app: .claude,
            start: Date(timeIntervalSince1970: 1_000),
            end: Date(timeIntervalSince1970: 2_000),
            usedPercent: 20
        )
        var totals = UsageTotals.zero
        totals.inputTokens = 1_000
        totals.costUSD = 20
        totals.hasUnpricedUsage = true
        let summary = CycleUsageSummary(
            cycle: cycle,
            totals: totals,
            currentAllowanceTotals: totals,
            quality: .incomplete
        )

        XCTAssertEqual(summary.estimatedFullAllowanceTokens, 5_000)
        XCTAssertEqual(summary.estimatedFullAllowanceCostUSD, 100)
        XCTAssertEqual(summary.forecastConfidence, .rough)
    }

    func testCycleForecastExcludesUsageBeforeExtraReset() {
        let start = Date(timeIntervalSince1970: 1_000)
        let resetAt = Date(timeIntervalSince1970: 1_500)
        var cycle = cycleRecord(
            id: "benefit-reset",
            accountKey: "claude:primary",
            app: .claude,
            start: start,
            end: Date(timeIntervalSince1970: 2_000),
            usedPercent: 80
        )
        cycle.allowanceSegments[0].endAt = resetAt
        cycle.allowanceSegments.append(QuotaCycleAllowanceSegment(
            id: "benefit-reset-current",
            startAt: resetAt,
            endAt: nil,
            baselineUsedPercent: 0,
            latestUsedPercent: 20,
            maximumUsedPercent: 20,
            firstSampleAt: resetAt,
            lastSampleAt: resetAt.addingTimeInterval(60),
            startReason: .extraReset
        ))
        cycle.latestUsedPercent = 20
        var total = UsageTotals.zero
        total.inputTokens = 5_000
        total.costUSD = 50
        var current = UsageTotals.zero
        current.inputTokens = 1_000
        current.costUSD = 10
        let summary = CycleUsageSummary(
            cycle: cycle,
            totals: total,
            currentAllowanceTotals: current,
            quality: .estimated
        )

        XCTAssertEqual(summary.estimatedFullAllowanceTokens, 5_000)
        XCTAssertEqual(summary.estimatedFullAllowanceCostUSD, 50)
    }

    @MainActor
    func testCycleUsageRebuildRangeKeepsHistoryBucketsAndRefillsAffectedOnes() {
        let start = Calendar.current.startOfDay(for: Date(timeIntervalSince1970: 300_000))
        let oldCycle = cycleRecord(
            id: "old-cycle",
            accountKey: "codex:primary:a",
            app: .codex,
            start: start.addingTimeInterval(-30 * 24 * 3_600),
            end: start.addingTimeInterval(-25 * 24 * 3_600)
        )
        let affectedCycle = cycleRecord(
            id: "affected-cycle",
            accountKey: "codex:primary:a",
            app: .codex,
            start: start,
            end: start.addingTimeInterval(7_200)
        )
        func entry(at timestamp: Date, input: Int) -> UsageEntry {
            UsageEntry(
                app: .codex,
                conversationKey: "codex:test",
                model: "gpt-5.6",
                speed: .standard,
                day: UsageDay.startOfDay(for: timestamp),
                timestamp: timestamp,
                inputTokens: input,
                outputTokens: 0,
                cacheReadTokens: 0,
                cacheCreationTokens: 0,
                costUSD: 1,
                costBreakdown: nil
            )
        }
        let segment = QuotaCycleAccountSegment(
            id: "a",
            accountKey: "codex:primary:a",
            app: .codex,
            startAt: start.addingTimeInterval(-30 * 24 * 3_600),
            endAt: nil
        )
        let aggregator = CycleUsageAggregator()
        // 先灌入历史桶（100 tokens）+ 受影响窗口桶（10 tokens）
        aggregator.ingest(
            entries: [
                entry(at: oldCycle.startAt.addingTimeInterval(60), input: 100),
                entry(at: affectedCycle.startAt.addingTimeInterval(60), input: 10),
            ],
            cycles: [oldCycle, affectedCycle],
            accountSegments: [segment]
        )
        XCTAssertEqual(aggregator.snapshot().count, 2)

        // 扫描结果同时含旧周期和受影响周期；只能重灌 affected-cycle。
        let rebuildEntries = [
            entry(at: oldCycle.startAt.addingTimeInterval(120), input: 999),
            entry(at: affectedCycle.startAt.addingTimeInterval(120), input: 50),
        ]
        aggregator.rebuildRange(
            exactEntries: rebuildEntries,
            cycles: [oldCycle, affectedCycle],
            accountSegments: [segment],
            affectedCycleIDs: ["affected-cycle"]
        )
        // 相同范围重复重建必须幂等，不能再次累加。
        aggregator.rebuildRange(
            exactEntries: rebuildEntries,
            cycles: [oldCycle, affectedCycle],
            accountSegments: [segment],
            affectedCycleIDs: ["affected-cycle"]
        )

        let byID = Dictionary(grouping: aggregator.snapshot(), by: \.cycleID)
        XCTAssertEqual(byID["old-cycle"]?.first?.inputTokens, 100, "窗口外的历史桶必须原样保留")
        XCTAssertEqual(byID["affected-cycle"]?.first?.inputTokens, 50, "受影响周期内的桶应被新扫描结果重灌")
        XCTAssertEqual(aggregator.snapshot().count, 2)
    }

    @MainActor
    func testCycleUsageRebuildRangeWithEmptyAffectedSetIsNoOp() {
        let start = Date(timeIntervalSince1970: 400_000)
        let cycle = cycleRecord(
            id: "cycle",
            accountKey: "codex:primary:a",
            app: .codex,
            start: start,
            end: start.addingTimeInterval(3_600)
        )
        func entry(at timestamp: Date, input: Int) -> UsageEntry {
            UsageEntry(
                app: .codex,
                conversationKey: "codex:test",
                model: "gpt-5.6",
                speed: .standard,
                day: UsageDay.startOfDay(for: timestamp),
                timestamp: timestamp,
                inputTokens: input,
                outputTokens: 0,
                cacheReadTokens: 0,
                cacheCreationTokens: 0,
                costUSD: 1,
                costBreakdown: nil
            )
        }
        let segment = QuotaCycleAccountSegment(
            id: "a",
            accountKey: "codex:primary:a",
            app: .codex,
            startAt: start,
            endAt: nil
        )
        let aggregator = CycleUsageAggregator()
        aggregator.ingest(
            entries: [entry(at: start.addingTimeInterval(60), input: 100)],
            cycles: [cycle],
            accountSegments: [segment]
        )
        // 空受影响集合 = 没有需要重建的周期，不清桶也不追加。
        aggregator.rebuildRange(
            exactEntries: [entry(at: start.addingTimeInterval(120), input: 50)],
            cycles: [cycle],
            accountSegments: [segment],
            affectedCycleIDs: []
        )
        let snapshot = aggregator.snapshot()
        XCTAssertEqual(snapshot.count, 1)
        XCTAssertEqual(snapshot.first?.inputTokens, 100)
    }

    func testCycleUsageAffectedCycleIDsIncludesCyclesCrossingRebuildStart() {
        let dateFrom = Date(timeIntervalSince1970: 10_000)
        let dateTo = Date(timeIntervalSince1970: 20_000)
        let before = cycleRecord(
            id: "before",
            accountKey: "codex:primary:a",
            app: .codex,
            start: dateFrom.addingTimeInterval(-2_000),
            end: dateFrom
        )
        let crossing = cycleRecord(
            id: "crossing",
            accountKey: "codex:primary:a",
            app: .codex,
            start: dateFrom.addingTimeInterval(-1_000),
            end: dateFrom.addingTimeInterval(1_000)
        )
        let inside = cycleRecord(
            id: "inside",
            accountKey: "codex:primary:a",
            app: .codex,
            start: dateFrom,
            end: dateTo
        )
        let after = cycleRecord(
            id: "after",
            accountKey: "codex:primary:a",
            app: .codex,
            start: dateTo,
            end: dateTo.addingTimeInterval(1_000)
        )

        XCTAssertEqual(
            UsageService.affectedCycleIDs(
                cycles: [before, crossing, inside, after],
                since: dateFrom,
                until: dateTo
            ),
            Set(["crossing", "inside"])
        )
        XCTAssertEqual(
            UsageService.rebuildScanStart(
                windowStart: dateFrom,
                cycles: [before, crossing, inside, after],
                affectedCycleIDs: Set(["crossing", "inside"])
            ),
            crossing.startAt,
            "重建扫描必须扩展到跨窗口周期的真实起点"
        )
    }

    func testCycleRebuildAvailabilityTreatsMissingRootAsEmptyAndIsolatesProviderFailures() {
        let claude = ClaudeJSONLScanner.Result(
            entries: [],
            conversationSeeds: [],
            newState: [:],
            newSeenIds: [],
            filesScanned: 0,
            linesParsed: 0,
            failedFileCount: 0
        )
        let codex = CodexJSONLScanner.Result(
            entries: [],
            conversationSeeds: [],
            newState: [:],
            newSeenIds: [],
            filesScanned: 0,
            linesParsed: 0,
            failedFileCount: 0
        )
        let start = Date(timeIntervalSince1970: 10_000)
        let claudeCycle = cycleRecord(
            id: "claude",
            accountKey: "claude:primary",
            app: .claude,
            start: start,
            end: start.addingTimeInterval(18_000)
        )
        let codexCycle = cycleRecord(
            id: "codex",
            accountKey: "codex:primary:a",
            app: .codex,
            start: start,
            end: start.addingTimeInterval(18_000)
        )

        XCTAssertEqual(
            UsageService.cycleRebuildFailedApps(
                claude: claude,
                codex: codex,
                cycles: [claudeCycle, codexCycle]
            ),
            [],
            "从未创建过的 Claude 日志目录表示空数据，不是读取失败"
        )

        var unreadableClaude = claude
        unreadableClaude.failedFileCount = 1
        XCTAssertEqual(
            UsageService.cycleRebuildFailedApps(
                claude: unreadableClaude,
                codex: codex,
                cycles: [codexCycle]
            ),
            [],
            "非受影响 Provider 的读取失败不应阻塞本轮重建"
        )
        let failedApps = UsageService.cycleRebuildFailedApps(
            claude: unreadableClaude,
            codex: codex,
            cycles: [claudeCycle, codexCycle]
        )
        XCTAssertEqual(
            failedApps,
            [.claude],
            "真正读取失败时只冻结对应 Provider"
        )
        XCTAssertEqual(
            UsageService.cycleRebuildableCycleIDs(
                cycles: [claudeCycle, codexCycle],
                requestedCycleIDs: [claudeCycle.id, codexCycle.id],
                failedApps: failedApps
            ),
            [codexCycle.id],
            "Claude 失败时 Codex 周期仍应继续清桶重灌"
        )

        let completedApps = UsageService.updatedInitialCycleRebuildApps(
            completedApps: [],
            requestedApps: [.codex, .claude, .pi, .opencode, .dsh],
            failedApps: [.claude]
        )
        XCTAssertEqual(completedApps, [.codex, .pi, .opencode, .dsh])
        XCTAssertEqual(
            UsageService.pendingInitialCycleRebuildApps(
                cycles: [claudeCycle, codexCycle],
                completedApps: completedApps
            ),
            [.claude],
            "下次启动只应重试失败的 Claude，不应再次全量扫描 Codex"
        )
    }

    func testCycleAxisCostUsesCompactTieredPrecision() {
        XCTAssertEqual(StatsFormatter.axisCost(120), "$120")
        XCTAssertEqual(StatsFormatter.axisCost(12.6), "$13")
        XCTAssertEqual(StatsFormatter.axisCost(1.25), "$1.25")
        XCTAssertEqual(StatsFormatter.axisCost(0.5), "$0.50")
        XCTAssertEqual(StatsFormatter.axisCost(0.125), "$0.125")
    }

    func testCompactTokenFollowsSelectedUnits() {
        XCTAssertEqual(StatsFormatter.compactToken(67_723_700, usesChineseUnits: true), "6772.37 万")
        XCTAssertEqual(StatsFormatter.compactToken(123_000_000, usesChineseUnits: true), "1.23 亿")
        XCTAssertEqual(StatsFormatter.compactToken(67_723_700, usesChineseUnits: false), "67.72M")
        XCTAssertEqual(StatsFormatter.compactToken(248_300, usesChineseUnits: false), "248.3k")
        XCTAssertEqual(StatsFormatter.compactToken(1_230_000_000, usesChineseUnits: false), "1.23B")
        XCTAssertEqual(StatsFormatter.compactToken(999, usesChineseUnits: false), "999")
    }

    func testSuccessfulCycleRebuildPreservesUnrelatedScanWarning() {
        let scanWarning = "usage scan incomplete: 1 log source(s) unreadable; retrying next scan"

        XCTAssertEqual(
            UsageService.lastErrorAfterCycleRebuild(
                current: scanWarning,
                rebuildWarning: nil
            ),
            scanWarning,
            "受限重建成功不能抹掉前置增量扫描发现的读取失败"
        )
        XCTAssertNil(
            UsageService.lastErrorAfterCycleRebuild(
                current: "cycle usage rebuild incomplete: Claude Code logs unreadable",
                rebuildWarning: nil
            ),
            "周期重建恢复成功后应清除自己留下的旧告警"
        )
        XCTAssertEqual(
            UsageService.lastErrorAfterCycleRebuild(
                current: scanWarning,
                rebuildWarning: "cycle usage rebuild incomplete: Codex logs unreadable"
            ),
            "cycle usage rebuild incomplete: Codex logs unreadable"
        )
    }

    @MainActor
    func testCycleUsageAggregatorSeparatesUsageAcrossAllowanceReset() throws {
        let start = Date(timeIntervalSince1970: 1_000)
        let benefitResetAt = Date(timeIntervalSince1970: 1_500)
        var cycle = cycleRecord(
            id: "allowance-buckets",
            accountKey: "claude:primary",
            app: .claude,
            start: start,
            end: Date(timeIntervalSince1970: 2_000),
            usedPercent: 80
        )
        cycle.allowanceSegments[0].endAt = benefitResetAt
        cycle.allowanceSegments.append(QuotaCycleAllowanceSegment(
            id: "allowance-buckets-current",
            startAt: benefitResetAt,
            endAt: nil,
            baselineUsedPercent: 0,
            latestUsedPercent: 20,
            maximumUsedPercent: 20,
            firstSampleAt: benefitResetAt,
            lastSampleAt: benefitResetAt.addingTimeInterval(60),
            startReason: .extraReset
        ))
        cycle.latestUsedPercent = 20
        func entry(at timestamp: Date, tokens: Int) -> UsageEntry {
            UsageEntry(
                app: .claude,
                conversationKey: "claude:test",
                model: "claude-sonnet-5",
                speed: .standard,
                day: UsageDay.startOfDay(for: timestamp),
                timestamp: timestamp,
                inputTokens: tokens,
                outputTokens: 0,
                cacheReadTokens: 0,
                cacheCreationTokens: 0,
                costUSD: Decimal(tokens) / 100,
                costBreakdown: nil
            )
        }
        let aggregator = CycleUsageAggregator()
        aggregator.ingest(
            entries: [
                entry(at: Date(timeIntervalSince1970: 1_200), tokens: 400),
                entry(at: Date(timeIntervalSince1970: 1_600), tokens: 100),
            ],
            cycles: [cycle],
            accountSegments: [QuotaCycleAccountSegment(
                id: "claude",
                accountKey: cycle.accountKey,
                app: .claude,
                startAt: start,
                endAt: nil
            )]
        )

        let summary = try XCTUnwrap(aggregator.summaries(
            cycles: [cycle],
            kind: .weekly,
            app: .claude,
            now: cycle.endAt.addingTimeInterval(1)
        ).first)
        XCTAssertEqual(summary.totals.totalTokens, 500)
        XCTAssertEqual(summary.currentAllowanceTotals.totalTokens, 100)
        XCTAssertEqual(summary.estimatedFullAllowanceTokens, 500)
    }

    @MainActor
    func testCycleUsageAggregatorComputesNormalizedModelSharesAndRespectsResetSegment() throws {
        let start = Date(timeIntervalSince1970: 10_000)
        let resetAt = Date(timeIntervalSince1970: 11_000)
        var cycle = cycleRecord(
            id: "codex-model-shares",
            accountKey: "codex:primary",
            app: .codex,
            start: start,
            end: Date(timeIntervalSince1970: 12_000),
            usedPercent: 60
        )
        cycle.allowanceSegments[0].endAt = resetAt
        cycle.allowanceSegments.append(QuotaCycleAllowanceSegment(
            id: "codex-model-shares-current",
            startAt: resetAt,
            endAt: nil,
            baselineUsedPercent: 0,
            latestUsedPercent: 25,
            maximumUsedPercent: 25,
            firstSampleAt: resetAt,
            lastSampleAt: resetAt.addingTimeInterval(60),
            startReason: .extraReset
        ))
        cycle.latestUsedPercent = 25

        func makeEntry(
            app: UsageApp,
            at timestamp: Date,
            model: String,
            input: Int,
            cacheRead: Int = 0,
            cost: Decimal?
        ) -> UsageEntry {
            UsageEntry(
                app: app,
                conversationKey: "\(app.rawValue):conv",
                model: model,
                speed: .standard,
                day: UsageDay.startOfDay(for: timestamp),
                timestamp: timestamp,
                inputTokens: input,
                outputTokens: 0,
                cacheReadTokens: cacheRead,
                cacheCreationTokens: 0,
                costUSD: cost,
                costBreakdown: nil
            )
        }

        let aggregator = CycleUsageAggregator()
        aggregator.ingest(
            entries: [
                // 重置前：gpt-5.3-codex $40
                makeEntry(app: .codex, at: start.addingTimeInterval(100), model: "gpt-5.3-codex", input: 100, cost: 40),
                // 当前额度段：Codex 本机 gpt-5.4 $6 + Pi 订阅 openai-codex/gpt-5.4 $2（应归并成 gpt-5.4 共 $8）
                makeEntry(app: .codex, at: resetAt.addingTimeInterval(100), model: "gpt-5.4", input: 100, cacheRead: 900, cost: 6),
                makeEntry(app: .pi, at: resetAt.addingTimeInterval(120), model: "openai-codex/gpt-5.4", input: 50, cacheRead: 450, cost: 2),
                // 当前额度段：gpt-5.3-codex $2
                makeEntry(app: .codex, at: resetAt.addingTimeInterval(200), model: "gpt-5.3-codex", input: 500, cost: 2),
            ],
            cycles: [cycle],
            accountSegments: [QuotaCycleAccountSegment(
                id: "codex",
                accountKey: cycle.accountKey,
                app: .codex,
                startAt: start,
                endAt: nil
            )]
        )

        let summary = try XCTUnwrap(aggregator.summaries(
            cycles: [cycle],
            kind: .weekly,
            app: .codex,
            otherAgentSources: [.pi],
            now: cycle.endAt.addingTimeInterval(1)
        ).first)

        // 当前额度段总费用 $10：gpt-5.4 占 80%，gpt-5.3-codex 占 20%
        XCTAssertEqual(summary.currentAllowanceModelShareBasis, .cost)
        XCTAssertEqual(summary.currentAllowanceModelShares.map(\.model), ["gpt-5.4", "gpt-5.3-codex"])
        XCTAssertEqual(summary.currentAllowanceModelShares[0].share, 0.8, accuracy: 0.0001)
        XCTAssertEqual(summary.currentAllowanceModelShares[1].share, 0.2, accuracy: 0.0001)

        // 整周期总费用 $50：gpt-5.3-codex $42 (84%) 在前，gpt-5.4 $8 (16%) 在后
        XCTAssertEqual(summary.modelShareBasis, .cost)
        XCTAssertEqual(summary.modelShares.map(\.model), ["gpt-5.3-codex", "gpt-5.4"])
        XCTAssertEqual(summary.modelShares[0].share, 0.84, accuracy: 0.0001)
        XCTAssertEqual(summary.modelShares[1].share, 0.16, accuracy: 0.0001)
    }

    @MainActor
    func testCycleModelSharesFallBackToTokensWhenUnpricedAndSummarizeGroupsRest() {
        var a = UsageTotals.zero
        a.inputTokens = 600
        a.hasUnpricedUsage = true
        var b = UsageTotals.zero
        b.inputTokens = 250
        b.hasUnpricedUsage = true
        var c = UsageTotals.zero
        c.inputTokens = 100
        c.hasUnpricedUsage = true
        var d = UsageTotals.zero
        d.inputTokens = 50
        d.hasUnpricedUsage = true

        let shares = CycleUsageSummary.buildModelShares(from: [
            "model-a": a,
            "model-b": b,
            "model-c": c,
            "model-d": d,
        ])
        XCTAssertEqual(shares.map(\.model), ["model-a", "model-b", "model-c", "model-d"])
        XCTAssertEqual(shares[0].share, 0.6, accuracy: 0.0001)
        XCTAssertEqual(shares[1].share, 0.25, accuracy: 0.0001)

        let cardDisplay = CycleModelShareDisplay.summarize(shares, maxVisible: 2)
        XCTAssertEqual(cardDisplay.visible.map(\.model), ["model-a", "model-b"])
        XCTAssertEqual(cardDisplay.otherShare ?? -1, 0.15, accuracy: 0.0001)

        let noRest = CycleModelShareDisplay.summarize(Array(shares.prefix(2)), maxVisible: 2)
        XCTAssertEqual(noRest.visible.map(\.model), ["model-a", "model-b"])
        XCTAssertNil(noRest.otherShare)

        XCTAssertEqual(CycleModelShareDisplay.shortName("claude-opus-5.5", for: .claude), "opus-5.5")
        XCTAssertEqual(CycleModelShareDisplay.shortName("Claude-Sonnet-5", for: .claude), "Sonnet-5")
        XCTAssertEqual(CycleModelShareDisplay.shortName("claude-", for: .claude), "claude-")
        XCTAssertEqual(CycleModelShareDisplay.shortName("gemini-4-neon", for: .antigravity), "4-neon")
        XCTAssertEqual(CycleModelShareDisplay.shortName("gpt-5.4", for: .codex), "gpt-5.4")
    }

    func testCycleSummaryDistinguishesEmptyInferredHistory() {
        let cycle = cycleRecord(
            id: "empty-history",
            accountKey: "claude:primary",
            app: .claude,
            start: Date(timeIntervalSince1970: 1_000),
            end: Date(timeIntervalSince1970: 2_000)
        )
        let empty = CycleUsageSummary(cycle: cycle, totals: .zero, quality: .estimated)
        XCTAssertFalse(empty.hasLocalUsage)
        XCTAssertNil(empty.estimatedFullAllowanceTokens)
        XCTAssertNil(empty.estimatedFullAllowanceCostUSD)
        XCTAssertNil(empty.forecastConfidence)

        var unpriced = UsageTotals.zero
        unpriced.requestCount = 1
        unpriced.hasUnpricedUsage = true
        XCTAssertTrue(CycleUsageSummary(cycle: cycle, totals: unpriced, quality: .estimated).hasLocalUsage)
    }

    @MainActor
    func testCycleRebuildIgnoresEntriesBeforeFeatureTrackingStarted() throws {
        let day = Calendar.current.startOfDay(for: Date(timeIntervalSince1970: 100_000))
        let cycle = cycleRecord(
            id: "weekly-residual",
            accountKey: "claude:primary",
            app: .claude,
            start: day,
            end: Calendar.current.date(byAdding: .day, value: 1, to: day)!
        )
        let beforeTracking = UsageEntry(
            app: .claude,
            conversationKey: "claude:test",
            model: "claude-opus-4-8",
            speed: .standard,
            day: day,
            timestamp: day.addingTimeInterval(60),
            inputTokens: 40,
            outputTokens: 0,
            cacheReadTokens: 0,
            cacheCreationTokens: 0,
            costUSD: 4,
            costBreakdown: nil
        )
        var afterTracking = beforeTracking
        afterTracking.timestamp = day.addingTimeInterval(180)
        let aggregator = CycleUsageAggregator()
        aggregator.rebuild(
            exactEntries: [beforeTracking, afterTracking],
            cycles: [cycle],
            accountSegments: [QuotaCycleAccountSegment(
                id: "claude",
                accountKey: "claude:primary",
                app: .claude,
                startAt: day.addingTimeInterval(120),
                endAt: nil
            )]
        )
        let summary = try XCTUnwrap(aggregator.summaries(
            cycles: [cycle],
            kind: .weekly,
            app: .claude,
            now: cycle.endAt.addingTimeInterval(1)
        ).first)

        XCTAssertEqual(summary.totals.totalTokens, 40)
        XCTAssertEqual(summary.totals.costUSD, 4)
    }

    func testClaudeAssistantUsageMapsFastStandardAndMissingSpeed() throws {
        let fast = try XCTUnwrap(ClaudeJSONLScanner.parseAssistantLine(claudeAssistantLine(
            messageID: "msg-fast",
            speed: "fast"
        )))
        let standard = try XCTUnwrap(ClaudeJSONLScanner.parseAssistantLine(claudeAssistantLine(
            messageID: "msg-standard",
            speed: "standard"
        )))
        let unknown = try XCTUnwrap(ClaudeJSONLScanner.parseAssistantLine(claudeAssistantLine(
            messageID: "msg-unknown",
            speed: nil
        )))

        XCTAssertEqual(fast.speed, .fast)
        XCTAssertEqual(standard.speed, .standard)
        XCTAssertEqual(unknown.speed, .unknown)
        XCTAssertEqual(fast.cacheReadTokens, 30)
        XCTAssertEqual(fast.cacheCreationTokens, 40)
    }

    func testClaudeRepeatedStreamingLinesKeepSameMessageIdentity() throws {
        let first = try XCTUnwrap(ClaudeJSONLScanner.parseAssistantLine(claudeAssistantLine(
            messageID: "msg-stream",
            speed: "fast",
            outputTokens: 10,
            stopReason: nil
        )))
        let completed = try XCTUnwrap(ClaudeJSONLScanner.parseAssistantLine(claudeAssistantLine(
            messageID: "msg-stream",
            speed: "fast",
            outputTokens: 20,
            stopReason: "end_turn"
        )))
        var candidates: [String: ClaudeJSONLScanner.ParsedAssistant] = [:]
        ClaudeJSONLScanner.mergeCandidate(first, into: &candidates)
        ClaudeJSONLScanner.mergeCandidate(completed, into: &candidates)

        XCTAssertEqual(candidates.count, 1)
        XCTAssertEqual(candidates["msg-stream"]?.outputTokens, 20)
        XCTAssertEqual(candidates["msg-stream"]?.stopReason, "end_turn")
        XCTAssertFalse(ClaudeJSONLScanner.isComplete(first))
        XCTAssertTrue(ClaudeJSONLScanner.isComplete(completed))
    }

    func testClaudeCacheCreationTTLParsingPreservesAggregate() throws {
        let legacy = try XCTUnwrap(ClaudeJSONLScanner.parseAssistantLine(claudeAssistantLine(
            messageID: "msg-legacy-cache",
            speed: "standard",
            cacheCreationTokens: 40
        )))
        XCTAssertEqual(legacy.cacheCreationTokens, 40)
        XCTAssertEqual(legacy.cacheCreation5mTokens, 40)
        XCTAssertEqual(legacy.cacheCreation1hTokens, 0)

        let detailed = try XCTUnwrap(ClaudeJSONLScanner.parseAssistantLine(claudeAssistantLine(
            messageID: "msg-detailed-cache",
            speed: "standard",
            cacheCreationTokens: 100,
            cacheCreation5mTokens: 40,
            cacheCreation1hTokens: 60
        )))
        XCTAssertEqual(detailed.cacheCreationTokens, 100)
        XCTAssertEqual(detailed.cacheCreation5mTokens, 40)
        XCTAssertEqual(detailed.cacheCreation1hTokens, 60)

        let mismatched = try XCTUnwrap(ClaudeJSONLScanner.parseAssistantLine(claudeAssistantLine(
            messageID: "msg-mismatched-cache",
            speed: "standard",
            cacheCreationTokens: 100,
            cacheCreation5mTokens: 1,
            cacheCreation1hTokens: 30
        )))
        XCTAssertEqual(mismatched.cacheCreationTokens, 100)
        XCTAssertEqual(mismatched.cacheCreation5mTokens, 70)
        XCTAssertEqual(mismatched.cacheCreation1hTokens, 30)

        let clamped = try XCTUnwrap(ClaudeJSONLScanner.parseAssistantLine(claudeAssistantLine(
            messageID: "msg-clamped-cache",
            speed: "standard",
            cacheCreationTokens: 100,
            cacheCreation5mTokens: 20,
            cacheCreation1hTokens: 130
        )))
        XCTAssertEqual(clamped.cacheCreationTokens, 100)
        XCTAssertEqual(clamped.cacheCreation5mTokens, 0)
        XCTAssertEqual(clamped.cacheCreation1hTokens, 100)
    }

    func testCodexServiceTierTransitionsAndDefaultFallback() {
        let transitions = ["default", "priority", "default"].map {
            CodexJSONLScanner.speed(fromServiceTier: $0)
        }

        XCTAssertEqual(transitions, [.standard, .fast, .standard])
        XCTAssertEqual(CodexJSONLScanner.speed(fromServiceTier: "future-tier"), .standard)
        XCTAssertEqual(CodexJSONLScanner.speed(fromServiceTier: nil), .standard)
    }

    func testCodexThreadSettingsFixtureReadsNestedPriorityTier() throws {
        let fixture: [String: Any] = [
            "type": "event_msg",
            "payload": [
                "type": "thread_settings_applied",
                "thread_settings": [
                    "model": "gpt-5.6-sol",
                    "service_tier": "priority",
                ],
            ],
        ]

        let settings = try XCTUnwrap(CodexJSONLScanner.threadSettings(from: fixture))

        XCTAssertEqual(settings.model, "gpt-5.6-sol")
        XCTAssertEqual(settings.speed, .fast)

        let omittedTier: [String: Any] = [
            "type": "event_msg",
            "payload": [
                "type": "thread_settings_applied",
                "thread_settings": [
                    "model": "trae-cn/kimi-k3.1-pro-max",
                ],
            ],
        ]
        XCTAssertEqual(CodexJSONLScanner.threadSettings(from: omittedTier)?.speed, .standard)

        let nullTier: [String: Any] = [
            "type": "event_msg",
            "payload": [
                "type": "thread_settings_applied",
                "thread_settings": [
                    "model": "workbuddy/deepseek-v4.1-flash",
                    "service_tier": NSNull(),
                ],
            ],
        ]
        XCTAssertEqual(CodexJSONLScanner.threadSettings(from: nullTier)?.speed, .standard)

        let unknownTier: [String: Any] = [
            "type": "event_msg",
            "payload": [
                "type": "thread_settings_applied",
                "thread_settings": [
                    "model": "gpt-6.2-sol",
                    "service_tier": "future-tier",
                ],
            ],
        ]
        XCTAssertEqual(CodexJSONLScanner.threadSettings(from: unknownTier)?.speed, .standard)
    }

    func testCodexIncrementalStateKeepsFastTierAndCumulativeSignature() throws {
        let state = ScanFileState(
            mtime: 10,
            offset: 200,
            lastModel: "gpt-5.6-sol",
            lastServiceTier: .fast,
            lastCodexTotalUsageSignature: "100:20:0:30:5:150",
            conversationID: "thread-1",
            conversationCwd: "/tmp/project",
            conversationGitBranch: nil,
            conversationIsSidechain: nil,
            fallbackTitle: nil
        )

        let decoded = try JSONDecoder().decode(
            ScanFileState.self,
            from: JSONEncoder().encode(state)
        )

        XCTAssertEqual(decoded.lastServiceTier, .fast)
        XCTAssertEqual(decoded.lastCodexTotalUsageSignature, state.lastCodexTotalUsageSignature)
    }

    func testCodexTruncationResetsTierModelAndDuplicateGuard() {
        var state = ScanFileState(
            mtime: 10,
            offset: 200,
            lastModel: "gpt-5.6-sol",
            lastServiceTier: .fast,
            lastCodexTotalUsageSignature: "signature",
            conversationID: "thread-1",
            conversationCwd: "/tmp/project",
            conversationGitBranch: nil,
            conversationIsSidechain: nil,
            fallbackTitle: nil
        )

        CodexJSONLScanner.resetForTruncation(&state)

        XCTAssertEqual(state.offset, 0)
        XCTAssertNil(state.lastModel)
        XCTAssertNil(state.lastServiceTier)
        XCTAssertNil(state.lastCodexTotalUsageSignature)
        XCTAssertEqual(state.conversationID, "thread-1")
    }

    func testCodexCumulativeUsageSignatureFiltersOnlyUnchangedTotals() {
        let total: [String: Any] = [
            "input_tokens": 100,
            "cached_input_tokens": 20,
            "output_tokens": 30,
            "reasoning_output_tokens": 5,
            "total_tokens": 150,
        ]
        var changed = total
        changed["output_tokens"] = 31

        XCTAssertEqual(
            CodexJSONLScanner.totalUsageSignature(total),
            CodexJSONLScanner.totalUsageSignature(total)
        )
        XCTAssertNotEqual(
            CodexJSONLScanner.totalUsageSignature(total),
            CodexJSONLScanner.totalUsageSignature(changed)
        )
        XCTAssertNil(CodexJSONLScanner.totalUsageSignature([:]))
    }

    func testFastPricingUsesExplicitTierRatesAndKeepsUnpricedAsNil() throws {
        let standard = try XCTUnwrap(Pricing.costBreakdown(
            app: .codex,
            model: "gpt-5.6-sol",
            speed: .standard,
            input: 100_000,
            output: 100_000,
            cacheRead: 100_000,
            cacheCreation: 100_000,
            at: Date(timeIntervalSince1970: 0),
            inputTotal: 100_000
        ))
        XCTAssertEqual(standard.input, 0.5)
        XCTAssertEqual(standard.output, 3)
        XCTAssertEqual(standard.cacheRead, 0.05)
        XCTAssertEqual(standard.cacheCreation, 0.625)

        let claude = try XCTUnwrap(Pricing.costBreakdown(
            app: .claude,
            model: "claude-opus-4-8",
            speed: .fast,
            input: 1_000_000,
            output: 1_000_000,
            cacheRead: 1_000_000,
            cacheCreation: 1_000_000,
            at: Date(timeIntervalSince1970: 0)
        ))
        XCTAssertEqual(claude.input, 10)
        XCTAssertEqual(claude.output, 50)
        XCTAssertEqual(claude.cacheRead, 1)
        XCTAssertEqual(claude.cacheCreation, 12.5)

        let codex = try XCTUnwrap(Pricing.costBreakdown(
            app: .codex,
            model: "gpt-5.6-sol",
            speed: .fast,
            input: 100_000,
            output: 100_000,
            cacheRead: 100_000,
            cacheCreation: 100_000,
            at: Date(timeIntervalSince1970: 0),
            inputTotal: 100_000
        ))
        XCTAssertEqual(codex.input, 1)
        XCTAssertEqual(codex.output, 6)
        XCTAssertEqual(codex.cacheRead, 0.1)
        XCTAssertEqual(codex.cacheCreation, 1.25)

        // GPT-5.6 Fast 超过 272K 按官方 Fast 长上下文价（促销前 $20 / $90）。
        XCTAssertEqual(Pricing.costBreakdown(
            app: .codex,
            model: "gpt-5.6-sol",
            speed: .fast,
            input: 272_001,
            output: 1,
            cacheRead: 0,
            cacheCreation: 0,
            at: Date(timeIntervalSince1970: 0),
            inputTotal: 272_001
        ), CostBreakdown(input: Decimal(string: "5.44002")!, output: Decimal(string: "0.00009")!, cacheRead: 0, cacheCreation: 0))
        XCTAssertNil(Pricing.costBreakdown(
            app: .claude,
            model: "claude-future-model",
            speed: .fast,
            input: 1,
            output: 1,
            cacheRead: 0,
            cacheCreation: 0,
            at: Date(timeIntervalSince1970: 0)
        ))
        XCTAssertNil(Pricing.costBreakdown(
            app: .claude,
            model: "claude-opus-4-8",
            speed: .unknown,
            input: 1,
            output: 1,
            cacheRead: 0,
            cacheCreation: 0,
            at: Date(timeIntervalSince1970: 0)
        ))
    }

    func testLiteLLMDecoderSeparatesStandardAndOpenAIPriorityRates() throws {
        let data = Data(#"""
        {
          "gpt-future": {
            "litellm_provider": "openai",
            "input_cost_per_token": 0.000005,
            "output_cost_per_token": 0.000030,
            "cache_read_input_token_cost": 0.0000005,
            "input_cost_per_token_priority": 0.000010,
            "output_cost_per_token_priority": 0.000060,
            "cache_read_input_token_cost_priority": 0.000001
          },
          "claude-future": {
            "litellm_provider": "anthropic",
            "input_cost_per_token": 0.000005,
            "output_cost_per_token": 0.000025,
            "input_cost_per_token_priority": 0.000010,
            "output_cost_per_token_priority": 0.000050
          }
        }
        """#.utf8)

        let decoded = try LiteLLMPricingDecoder.decode(data)
        XCTAssertEqual(decoded.standard["gpt-future"], ModelPrice(
            input: 5,
            output: 30,
            cacheRead: 0.5,
            cacheCreation: 0
        ))
        XCTAssertEqual(decoded.codexFast["gpt-future"], ModelPrice(
            input: 10,
            output: 60,
            cacheRead: 1,
            cacheCreation: 0
        ))
        XCTAssertNil(decoded.codexFast["claude-future"])
        XCTAssertTrue(decoded.claudeFast.isEmpty)
    }

    func testModelsDevDecoderReadsOfficialFastModeAndIgnoresReseller() throws {
        let data = Data(#"""
        {
          "anthropic": {
            "models": {
              "claude-opus-5": {
                "cost": {
                  "input": 5,
                  "output": 25,
                  "cache_read": 0.5,
                  "cache_write": 6.25
                },
                "experimental": {
                  "modes": {
                    "fast": {
                      "cost": {
                        "input": 10,
                        "output": 50,
                        "cache_read": 1,
                        "cache_write": 12.5
                      }
                    }
                  }
                }
              }
            }
          },
          "reseller": {
            "models": {
              "claude-opus-5": {
                "cost": {"input": 1, "output": 1},
                "experimental": {
                  "modes": {
                    "fast": {"cost": {"input": 2, "output": 2}}
                  }
                }
              }
            }
          }
        }
        """#.utf8)

        let decoded = try ModelsDevPricingDecoder.decode(data)
        XCTAssertEqual(decoded.standard["claude-opus-5"], ModelPrice(
            input: 5,
            output: 25,
            cacheRead: 0.5,
            cacheCreation: 6.25
        ))
        XCTAssertEqual(decoded.claudeFast["claude-opus-5"], ModelPrice(
            input: 10,
            output: 50,
            cacheRead: 1,
            cacheCreation: 12.5
        ))
        XCTAssertNil(decoded.codexFast["claude-opus-5"])
    }

    func testMissingPriceRefreshSkipsUnknownTierAndIntentionalInternalModel() {
        XCTAssertFalse(Pricing.needsRemotePriceRefresh(
            model: "future-model",
            app: .codex,
            speed: .unknown
        ))
        XCTAssertFalse(Pricing.needsRemotePriceRefresh(
            model: "codex-auto-review",
            app: .codex,
            speed: .standard
        ))
        XCTAssertTrue(Pricing.needsRemotePriceRefresh(
            model: "ccbar-pi-future-model-019fc5c5",
            app: .pi,
            speed: .standard
        ))
        XCTAssertTrue(Pricing.needsRemotePriceRefresh(
            model: "ccbar-opencode-future-model-019fc5c5",
            app: .opencode,
            speed: .standard
        ))
        XCTAssertEqual(Pricing.normalize(model: "openai-codex/gpt-5.5-codex"), "gpt-5.5-codex")
        XCTAssertEqual(Pricing.normalize(model: "anthropic/claude-sonnet-4-5"), "claude-sonnet-4-5")
        // 转售标签只在查价时剥除，存储身份（normalize）保持旧规则，避免旧快照对账错位。
        XCTAssertEqual(Pricing.normalize(model: "commandcode/z-ai/glm-5.3-flash"), "z-ai/glm-5.3-flash")
        XCTAssertEqual(Pricing.pricingKey(model: "commandcode/z-ai/glm-5.3-flash"), "glm-5.3-flash")
        XCTAssertEqual(Pricing.pricingKey(model: "antigravity/gemini-3.8-flash"), "gemini-3.8-flash")
        XCTAssertEqual(Pricing.pricingKey(model: "deepseek-account/deepseek-flash"), "deepseek-flash")
        XCTAssertEqual(
            Pricing.pricingKey(model: "deepseek-official/commandcode/deepseek/deepseek-v4.1-flash"),
            "deepseek-v4.1-flash"
        )
    }

    func testPiCursorAliasesKeepChannelSpeedAndContextPrices() throws {
        func price(_ model: String) -> CostBreakdown? {
            Pricing.costBreakdown(
                app: .pi, model: model, speed: .standard,
                input: 1_000_000, output: 1_000_000,
                cacheRead: 1_000_000, cacheCreation: 0,
                at: Date(timeIntervalSince1970: 0)
            )
        }
        XCTAssertEqual(price("cursor/composer-2.5:slow"),
                       CostBreakdown(input: 0.5, output: 2.5, cacheRead: 0.2, cacheCreation: 0))
        XCTAssertEqual(price("magpie/cursor/composer-2.5:fast"),
                       CostBreakdown(input: 3, output: 15, cacheRead: 0.5, cacheCreation: 0))
        XCTAssertEqual(price("cursor/grok-4.7@256k:fast"),
                       CostBreakdown(input: 4, output: 12, cacheRead: 1, cacheCreation: 0))
        XCTAssertEqual(price("magpie/cursor/grok-4.7@500k:fast"),
                       CostBreakdown(input: 6, output: 18, cacheRead: 1.5, cacheCreation: 0))
        // 未写速度时没有 Cursor 自有价，按型号官方价计。
        XCTAssertEqual(price("cursor/composer-2.5"),
                       CostBreakdown(input: 0.5, output: 2.5, cacheRead: 0.2, cacheCreation: 0))
        XCTAssertEqual(price("magpie/cursor/composer-2.5"),
                       CostBreakdown(input: 0.5, output: 2.5, cacheRead: 0.2, cacheCreation: 0))
        XCTAssertNil(price("magpie/cursor/grok-4.7@500k:unknown"))
        XCTAssertNil(price("cursor/new-model:fast"), "没有 Cursor Fast 价时不能用 Standard 价顶替")
        XCTAssertNil(price("cursor/grok-4.7-256k:fast"))
        XCTAssertNil(Pricing.costBreakdown(
            app: .codex, model: "cursor/composer-2.5:fast", speed: .fast,
            input: 1, output: 1, cacheRead: 0, cacheCreation: 0, at: Date()
        ))
    }

    func testModelIdentityParsesCursorRoutesAndPreservesUnknownIdentifiers() {
        let identity = ModelIdentity.parse("magpie/cursor/grok-4.7@256k:fast")
        XCTAssertEqual(identity.raw, "magpie/cursor/grok-4.7@256k:fast")
        XCTAssertEqual(identity.entry, "magpie")
        XCTAssertEqual(identity.channel, .cursor)
        XCTAssertEqual(identity.model, "grok-4.7")
        XCTAssertEqual(identity.context, "256k")
        XCTAssertEqual(identity.speed, .fast)
        XCTAssertEqual(identity.channelPricingKey, "cursor-sdk:grok-4.7:256k:fast")
        XCTAssertEqual(identity.pricingIdentity, "cursor/grok-4.7@256k:fast")
        XCTAssertEqual(ModelIdentity.parse("cursor/new-model@1m:slow").model, "new-model")
        XCTAssertEqual(ModelIdentity.parse("cursor/composer-2.5").speed, .unspecified)
        XCTAssertNil(ModelIdentity.parse("cursor/composer-2.5").channelPricingKey)
        XCTAssertEqual(ModelIdentity.parse("cursor/model@20261027:fast").name, "model")
        XCTAssertEqual(ModelIdentity.parse("unknown/cursor/model:fast").channel, .cursor)
        for value in ["cursor/model@0k:fast", "cursor/model:unknown", "cursor/model@latest"] {
            let parsed = ModelIdentity.parse(value)
            XCTAssertFalse(parsed.isResolved)
            XCTAssertEqual(parsed.model, value)
            XCTAssertNil(parsed.channelPricingKey)
        }
    }

    func testPricingUsesOfficialModelPriceAcrossChannels() {
        func price(_ model: String, app: UsageApp = .pi, speed: UsageSpeed = .standard,
                   inputTotal: Int? = nil) -> CostBreakdown? {
            Pricing.costBreakdown(
                app: app, model: model, speed: speed,
                input: 1_000_000, output: 1_000_000,
                cacheRead: 1_000_000, cacheCreation: 0,
                at: Date(timeIntervalSince1970: 1_800_000_000), inputTotal: inputTotal
            )
        }
        let flash = price("deepseek-v4.1-flash")
        XCTAssertNotNil(flash)
        for model in [
            "trae-cn/deepseek-v4.1-flash-1017-max",
            "magpie/trae-cn/DeepSeek-V4.1-Flash-1017-max",
            "magpie/workbuddy/deepseek-v4.1-flash",
            "magpie/workbuddy-ai/deepseek-v4.1-flash-sg",
            "deepseek-v41-flash-1017",
            "cursor/deepseek-v41-flash-1017",
            "opencode/deepseek-v4.1-flash-free",
            "opencode2dsh/deepseek-v4.1-flash-free",
            "magpie/opencode-zen-free/deepseek-v4.1-flash-free",
            "some-new-gateway/deepseek-v4.1-flash"
        ] {
            XCTAssertEqual(price(model), flash, model)
        }
        XCTAssertEqual(price("commandcode/minimax/minimax-m3-free"), price("minimax-m3"))
        XCTAssertEqual(price("grok-4-7"), price("grok-4.7"))
        XCTAssertEqual(price("cursor/grok-4.7@256k", inputTotal: 256_001),
                       CostBreakdown(input: 4, output: 12, cacheRead: 1, cacheCreation: 0))
        // 原名本身有价时不能被去后缀改写：Command Code 的 Fast 变体单独定价。
        XCTAssertEqual(price("commandcode/deepseek/deepseek-v4.1-flash-fast"),
                       CostBreakdown(input: 0.32, output: 1.16, cacheRead: 0.032, cacheCreation: 0))
        XCTAssertNil(price("opencode/mimo-v2.5-free"))
        XCTAssertNil(price("codex-auto-review", app: .codex))

        XCTAssertEqual(Pricing.pricingKey(model: "trae-cn/deepseek-v4.1-flash-1017-max"),
                       "deepseek-v4.1-flash-1017-max")
        XCTAssertEqual(ModelIdentity.parse("trae-cn/deepseek-v4.1-flash-1017-max").model, "deepseek-v4.1-flash")
        XCTAssertEqual(ModelIdentity.parse("composer-2.5-fast").model, "composer-2.5")
        XCTAssertEqual(ModelIdentity.parse("grok-4.7-high-fast").model, "grok-4.7")
        XCTAssertEqual(ModelIdentity.parse("opencode/mimo-v2.5-free").model, "mimo-v2.5-free")
        XCTAssertEqual(ModelIdentity.parse("magpie/workbuddy-ai/deepseek-v4.1-flash-sg").model,
                       "deepseek-v4.1-flash")
    }

    func testGPT55StandardLongContextProAndFastRates() throws {
        let standardShort = try XCTUnwrap(Pricing.costBreakdown(
            app: .codex,
            model: "gpt-5.5",
            speed: .standard,
            input: 100_000,
            output: 100_000,
            cacheRead: 100_000,
            cacheCreation: 0,
            at: Date(timeIntervalSince1970: 0),
            inputTotal: 272_000
        ))
        XCTAssertEqual(standardShort.input, 0.5)
        XCTAssertEqual(standardShort.output, 3)
        XCTAssertEqual(standardShort.cacheRead, 0.05)

        let standardLong = try XCTUnwrap(Pricing.costBreakdown(
            app: .codex,
            model: "gpt-5.5",
            speed: .standard,
            input: 100_000,
            output: 100_000,
            cacheRead: 100_000,
            cacheCreation: 0,
            at: Date(timeIntervalSince1970: 0),
            inputTotal: 272_001
        ))
        XCTAssertEqual(standardLong.input, 1)
        XCTAssertEqual(standardLong.output, 4.5)
        XCTAssertEqual(standardLong.cacheRead, 0.1)

        let fast = try XCTUnwrap(Pricing.costBreakdown(
            app: .codex,
            model: "gpt-5.5",
            speed: .fast,
            input: 100_000,
            output: 100_000,
            cacheRead: 100_000,
            cacheCreation: 0,
            at: Date(timeIntervalSince1970: 0),
            inputTotal: 100_000
        ))
        XCTAssertEqual(fast.input, 1.25)
        XCTAssertEqual(fast.output, 7.5)
        XCTAssertEqual(fast.cacheRead, 0.125)

        let pro = try XCTUnwrap(Pricing.costBreakdown(
            app: .codex,
            model: "gpt-5.5-pro",
            speed: .standard,
            input: 100_000,
            output: 100_000,
            cacheRead: 100_000,
            cacheCreation: 0,
            at: Date(timeIntervalSince1970: 0),
            inputTotal: 100_000
        ))
        XCTAssertEqual(pro.input, 3)
        XCTAssertEqual(pro.output, 18)
        XCTAssertEqual(pro.cacheRead, 3)
    }

    func testGPT56SolPromoPricingOnlyAppliesFromEffectiveDate() throws {
        let beforePromo = ISO8601DateFormatter().date(from: "2026-08-20T23:59:59Z")!
        let promo = ISO8601DateFormatter().date(from: "2026-08-21T00:00:00Z")!

        for model in ["gpt-5.6", "gpt-5.6-sol"] {
            let oldShort = try XCTUnwrap(Pricing.costBreakdown(
                app: .codex, model: model, speed: .standard,
                input: 1_000_000, output: 1_000_000, cacheRead: 1_000_000, cacheCreation: 1_000_000,
                at: beforePromo, inputTotal: 100_000
            ))
            XCTAssertEqual(oldShort, CostBreakdown(input: 5, output: 30, cacheRead: 0.5, cacheCreation: 6.25))

            let promoShort = try XCTUnwrap(Pricing.costBreakdown(
                app: .codex, model: model, speed: .standard,
                input: 1_000_000, output: 1_000_000, cacheRead: 1_000_000, cacheCreation: 1_000_000,
                at: promo, inputTotal: 100_000
            ))
            XCTAssertEqual(promoShort, CostBreakdown(input: 4, output: 20, cacheRead: 0.4, cacheCreation: 5))

            let promoLong = try XCTUnwrap(Pricing.costBreakdown(
                app: .codex, model: model, speed: .standard,
                input: 1_000_000, output: 1_000_000, cacheRead: 1_000_000, cacheCreation: 1_000_000,
                at: promo, inputTotal: 272_001
            ))
            XCTAssertEqual(promoLong, CostBreakdown(input: 8, output: 30, cacheRead: 0.8, cacheCreation: 10))

            let oldFast = try XCTUnwrap(Pricing.costBreakdown(
                app: .codex, model: model, speed: .fast,
                input: 1_000_000, output: 1_000_000, cacheRead: 1_000_000, cacheCreation: 1_000_000,
                at: beforePromo, inputTotal: 100_000
            ))
            XCTAssertEqual(oldFast, CostBreakdown(input: 10, output: 60, cacheRead: 1, cacheCreation: 12.5))

            let promoFast = try XCTUnwrap(Pricing.costBreakdown(
                app: .codex, model: model, speed: .fast,
                input: 1_000_000, output: 1_000_000, cacheRead: 1_000_000, cacheCreation: 1_000_000,
                at: promo, inputTotal: 100_000
            ))
            XCTAssertEqual(promoFast, CostBreakdown(input: 8, output: 40, cacheRead: 0.8, cacheCreation: 10))

            let oldFastLong = try XCTUnwrap(Pricing.costBreakdown(
                app: .codex, model: model, speed: .fast,
                input: 1_000_000, output: 1_000_000, cacheRead: 1_000_000, cacheCreation: 1_000_000,
                at: beforePromo, inputTotal: 272_001
            ))
            XCTAssertEqual(oldFastLong, CostBreakdown(input: 20, output: 90, cacheRead: 2, cacheCreation: 25))

            let promoFastLong = try XCTUnwrap(Pricing.costBreakdown(
                app: .codex, model: model, speed: .fast,
                input: 1_000_000, output: 1_000_000, cacheRead: 1_000_000, cacheCreation: 1_000_000,
                at: promo, inputTotal: 272_001
            ))
            XCTAssertEqual(promoFastLong, CostBreakdown(input: 16, output: 60, cacheRead: 1.6, cacheCreation: 20))
        }
    }

    func testGPT6AndClaudeOpus55Rates() throws {
        let date = ISO8601DateFormatter().date(from: "2026-09-23T00:00:00Z")!

        let astraShort = try XCTUnwrap(Pricing.costBreakdown(
            app: .codex, model: "gpt-6-astra", speed: .standard,
            input: 1_000_000, output: 1_000_000, cacheRead: 1_000_000, cacheCreation: 1_000_000,
            at: date, inputTotal: 272_000
        ))
        XCTAssertEqual(astraShort, CostBreakdown(input: 10, output: 50, cacheRead: 1, cacheCreation: 12.5))

        let astraLong = try XCTUnwrap(Pricing.costBreakdown(
            app: .codex, model: "gpt-6-astra", speed: .standard,
            input: 1_000_000, output: 1_000_000, cacheRead: 1_000_000, cacheCreation: 1_000_000,
            at: date, inputTotal: 272_001
        ))
        XCTAssertEqual(astraLong, CostBreakdown(input: 20, output: 75, cacheRead: 2, cacheCreation: 25))

        let astraFast = try XCTUnwrap(Pricing.costBreakdown(
            app: .codex, model: "gpt-6-astra", speed: .fast,
            input: 1_000_000, output: 1_000_000, cacheRead: 1_000_000, cacheCreation: 0,
            at: date, inputTotal: 100_000
        ))
        XCTAssertEqual(astraFast, CostBreakdown(input: 20, output: 100, cacheRead: 2, cacheCreation: 0))
        XCTAssertEqual(Pricing.billingEquivalentMultiplier(app: .codex, model: "gpt-6-astra", speed: .fast), 2.5)

        let opusStandard = try XCTUnwrap(Pricing.costBreakdown(
            app: .claude, model: "claude-opus-5-5", speed: .standard,
            input: 1_000_000, output: 1_000_000, cacheRead: 1_000_000, cacheCreation: 1_000_000,
            cacheCreation1h: 1_000_000, at: date
        ))
        XCTAssertEqual(opusStandard, CostBreakdown(input: 4, output: 20, cacheRead: 0.2, cacheCreation: 13))

        let opusFast = try XCTUnwrap(Pricing.costBreakdown(
            app: .claude, model: "claude-opus-5-5", speed: .fast,
            input: 1_000_000, output: 1_000_000, cacheRead: 1_000_000, cacheCreation: 1_000_000,
            at: date
        ))
        XCTAssertEqual(opusFast, CostBreakdown(input: 8, output: 40, cacheRead: 0.4, cacheCreation: 10))
        XCTAssertEqual(Pricing.billingEquivalentMultiplier(app: .claude, model: "claude-opus-5-5", speed: .fast), 2)
    }

    func testOctober2026OfficialPriceUpdates() throws {
        let beforeCut = ISO8601DateFormatter().date(from: "2026-10-06T23:59:59Z")!
        let afterCut = ISO8601DateFormatter().date(from: "2026-10-07T00:00:00Z")!
        let nextYear = ISO8601DateFormatter().date(from: "2027-01-01T00:00:00Z")!

        for model in ["claude-sonnet-5-5", "claude-sonnet-5.5"] {
            let oldCache = try XCTUnwrap(Pricing.costBreakdown(
                app: .claude, model: model, speed: .standard,
                input: 0, output: 0, cacheRead: 1_000_000, cacheCreation: 0,
                at: beforeCut
            ))
            XCTAssertEqual(oldCache.cacheRead, 0.20)

            let newCache = try XCTUnwrap(Pricing.costBreakdown(
                app: .claude, model: model, speed: .standard,
                input: 0, output: 0, cacheRead: 1_000_000, cacheCreation: 0,
                at: afterCut
            ))
            XCTAssertEqual(newCache.cacheRead, 0.10)
        }

        for model in ["claude-haiku-5-5", "claude-haiku-5.5"] {
            let short = try XCTUnwrap(Pricing.costBreakdown(
                app: .claude, model: model, speed: .standard,
                input: 1_000_000, output: 1_000_000, cacheRead: 1_000_000, cacheCreation: 1_000_000,
                cacheCreation1h: 1_000_000, at: afterCut, inputTotal: 100_000
            ))
            XCTAssertEqual(short, CostBreakdown(input: 0.10, output: 0.50, cacheRead: 0.01, cacheCreation: 0.325))

            let long = try XCTUnwrap(Pricing.costBreakdown(
                app: .claude, model: model, speed: .standard,
                input: 1_000_000, output: 1_000_000, cacheRead: 1_000_000, cacheCreation: 1_000_000,
                cacheCreation1h: 1_000_000, at: afterCut, inputTotal: 100_001
            ))
            XCTAssertEqual(long, CostBreakdown(input: 0.50, output: 2.50, cacheRead: 0.05, cacheCreation: 1.625))
        }

        let flashNow = try XCTUnwrap(Pricing.costBreakdown(
            app: .opencode, model: "gemini-3.6-flash", speed: .standard,
            input: 1_000_000, output: 1_000_000, cacheRead: 1_000_000, cacheCreation: 0,
            at: afterCut
        ))
        XCTAssertEqual(flashNow, CostBreakdown(input: 0.75, output: 3.75, cacheRead: 0.075, cacheCreation: 0))

        let flashLater = try XCTUnwrap(Pricing.costBreakdown(
            app: .opencode, model: "gemini-3.6-flash", speed: .standard,
            input: 1_000_000, output: 1_000_000, cacheRead: 1_000_000, cacheCreation: 0,
            at: nextYear
        ))
        XCTAssertEqual(flashLater, CostBreakdown(input: 1.50, output: 7.50, cacheRead: 0.15, cacheCreation: 0))

        let grokLong = try XCTUnwrap(Pricing.costBreakdown(
            app: .opencode, model: "grok-4-7", speed: .standard,
            input: 1_000_000, output: 1_000_000, cacheRead: 1_000_000, cacheCreation: 0,
            at: afterCut, inputTotal: 256_001
        ))
        XCTAssertEqual(grokLong, CostBreakdown(input: 4, output: 12, cacheRead: 1, cacheCreation: 0))

        let flashX = try XCTUnwrap(Pricing.costBreakdown(
            app: .opencode, model: "commandcode/z-ai/glm-5.3-flashx", speed: .standard,
            input: 1_000_000, output: 1_000_000, cacheRead: 1_000_000, cacheCreation: 0,
            at: afterCut
        ))
        XCTAssertEqual(flashX, CostBreakdown(input: 0.37, output: 1.25, cacheRead: 0.075, cacheCreation: 0))

        let m27 = try XCTUnwrap(Pricing.costBreakdown(
            app: .opencode, model: "minimax/minimax-m2.7", speed: .standard,
            input: 1_000_000, output: 1_000_000, cacheRead: 1_000_000, cacheCreation: 1_000_000,
            at: afterCut
        ))
        XCTAssertEqual(m27, CostBreakdown(input: 0.30, output: 1.20, cacheRead: 0.06, cacheCreation: 0.375))
    }

    /// GPT-6.1 Sol：与 GPT-6 Sol 同价，但缓存输入减半为 $0.10；长上下文与 Fast 沿用同一套规则。
    func testGPT61SolRates() throws {
        let date = ISO8601DateFormatter().date(from: "2026-09-30T00:00:00Z")!

        let short = try XCTUnwrap(Pricing.costBreakdown(
            app: .codex, model: "gpt-6.1-sol", speed: .standard,
            input: 1_000_000, output: 1_000_000, cacheRead: 1_000_000, cacheCreation: 1_000_000,
            at: date, inputTotal: 272_000
        ))
        XCTAssertEqual(short, CostBreakdown(input: 2, output: 10, cacheRead: 0.1, cacheCreation: 2.5))

        let long = try XCTUnwrap(Pricing.costBreakdown(
            app: .codex, model: "gpt-6.1-sol", speed: .standard,
            input: 1_000_000, output: 1_000_000, cacheRead: 1_000_000, cacheCreation: 1_000_000,
            at: date, inputTotal: 272_001
        ))
        XCTAssertEqual(long, CostBreakdown(input: 4, output: 15, cacheRead: 0.2, cacheCreation: 5))

        let fast = try XCTUnwrap(Pricing.costBreakdown(
            app: .codex, model: "gpt-6.1-sol", speed: .fast,
            input: 1_000_000, output: 1_000_000, cacheRead: 1_000_000, cacheCreation: 1_000_000,
            at: date, inputTotal: 100_000
        ))
        XCTAssertEqual(fast, CostBreakdown(input: 4, output: 20, cacheRead: 0.2, cacheCreation: 5))
        XCTAssertEqual(Pricing.billingEquivalentMultiplier(app: .codex, model: "gpt-6.1-sol", speed: .fast), 2.5)
        XCTAssertEqual(Pricing.billingEquivalentMultiplier(app: .codex, model: "gpt-6.2-sol", speed: .fast), 2)
        XCTAssertEqual(Pricing.billingEquivalentMultiplier(app: .codex, model: "gpt-6.2-astra", speed: .fast), 2)

        let fastLong = try XCTUnwrap(Pricing.costBreakdown(
            app: .codex, model: "gpt-6.1-sol", speed: .fast,
            input: 1_000_000, output: 1_000_000, cacheRead: 1_000_000, cacheCreation: 1_000_000,
            at: date, inputTotal: 272_001
        ))
        XCTAssertEqual(fastLong, CostBreakdown(input: 8, output: 30, cacheRead: 0.4, cacheCreation: 10))

        // GPT-5.5 Fast 仍没有长上下文价。
        XCTAssertNil(Pricing.costBreakdown(
            app: .codex, model: "gpt-5.5", speed: .fast,
            input: 272_001, output: 1, cacheRead: 0, cacheCreation: 0,
            at: date, inputTotal: 272_001
        ))
    }

    func testClaudeCacheCreationTTLUsesSeparateStandardAndFastRates() throws {
        let standard5m = try XCTUnwrap(Pricing.costBreakdown(
            app: .claude,
            model: "claude-sonnet-5",
            speed: .standard,
            input: 0,
            output: 0,
            cacheRead: 0,
            cacheCreation: 100_000,
            at: Date(timeIntervalSince1970: 0)
        ))
        XCTAssertEqual(standard5m.cacheCreation, 0.25)

        let standard1h = try XCTUnwrap(Pricing.costBreakdown(
            app: .claude,
            model: "claude-sonnet-5",
            speed: .standard,
            input: 0,
            output: 0,
            cacheRead: 0,
            cacheCreation: 0,
            cacheCreation1h: 100_000,
            at: Date(timeIntervalSince1970: 0)
        ))
        XCTAssertEqual(standard1h.cacheCreation, 0.4)

        let standardMixed = try XCTUnwrap(Pricing.costBreakdown(
            app: .claude,
            model: "claude-sonnet-5",
            speed: .standard,
            input: 0,
            output: 0,
            cacheRead: 0,
            cacheCreation: 100_000,
            cacheCreation1h: 100_000,
            at: Date(timeIntervalSince1970: 0)
        ))
        XCTAssertEqual(standardMixed.cacheCreation, 0.65)

        let opus48Fast5m = try XCTUnwrap(Pricing.costBreakdown(
            app: .claude,
            model: "claude-opus-4-8",
            speed: .fast,
            input: 0,
            output: 0,
            cacheRead: 0,
            cacheCreation: 100_000,
            at: Date(timeIntervalSince1970: 0)
        ))
        XCTAssertEqual(opus48Fast5m.cacheCreation, 1.25)

        let opus48Fast1h = try XCTUnwrap(Pricing.costBreakdown(
            app: .claude,
            model: "claude-opus-4-8",
            speed: .fast,
            input: 0,
            output: 0,
            cacheRead: 0,
            cacheCreation: 0,
            cacheCreation1h: 100_000,
            at: Date(timeIntervalSince1970: 0)
        ))
        XCTAssertEqual(opus48Fast1h.cacheCreation, 2)

        let opus48Fast = try XCTUnwrap(Pricing.costBreakdown(
            app: .claude,
            model: "claude-opus-4-8",
            speed: .fast,
            input: 0,
            output: 0,
            cacheRead: 0,
            cacheCreation: 100_000,
            cacheCreation1h: 100_000,
            at: Date(timeIntervalSince1970: 0)
        ))
        XCTAssertEqual(opus48Fast.cacheCreation, 3.25)

        for model in ["claude-opus-4-7", "claude-opus-4-6"] {
            let historicalFast5m = try XCTUnwrap(Pricing.costBreakdown(
                app: .claude,
                model: model,
                speed: .fast,
                input: 0,
                output: 0,
                cacheRead: 0,
                cacheCreation: 100_000,
                at: Date(timeIntervalSince1970: 0)
            ))
            XCTAssertEqual(historicalFast5m.cacheCreation, 3.75)

            let historicalFast1h = try XCTUnwrap(Pricing.costBreakdown(
                app: .claude,
                model: model,
                speed: .fast,
                input: 0,
                output: 0,
                cacheRead: 0,
                cacheCreation: 0,
                cacheCreation1h: 100_000,
                at: Date(timeIntervalSince1970: 0)
            ))
            XCTAssertEqual(historicalFast1h.cacheCreation, 6)

            let historicalFast = try XCTUnwrap(Pricing.costBreakdown(
                app: .claude,
                model: model,
                speed: .fast,
                input: 0,
                output: 0,
                cacheRead: 0,
                cacheCreation: 100_000,
                cacheCreation1h: 100_000,
                at: Date(timeIntervalSince1970: 0)
            ))
            XCTAssertEqual(historicalFast.cacheCreation, 9.75)
        }

        let haikuStandard = try XCTUnwrap(Pricing.costBreakdown(
            app: .claude,
            model: "claude-haiku-4-5",
            speed: .standard,
            input: 0,
            output: 0,
            cacheRead: 0,
            cacheCreation: 100_000,
            cacheCreation1h: 100_000,
            at: Date(timeIntervalSince1970: 0)
        ))
        XCTAssertEqual(haikuStandard.cacheCreation, 0.325)
    }

    @MainActor
    func testUnknownPriceStillAggregatesAsZeroCost() {
        let entry = UsageEntry(
            app: .codex,
            conversationKey: "codex:auto-review",
            model: "codex-auto-review",
            speed: .standard,
            day: Date(timeIntervalSince1970: 0),
            timestamp: Date(timeIntervalSince1970: 0),
            inputTokens: 100,
            outputTokens: 10,
            cacheReadTokens: 20,
            cacheCreationTokens: 0,
            costUSD: Pricing.cost(
                app: .codex,
                model: "codex-auto-review",
                speed: .standard,
                input: 100,
                output: 10,
                cacheRead: 20,
                cacheCreation: 0,
                at: Date(timeIntervalSince1970: 0)
            ),
            costBreakdown: nil
        )
        XCTAssertNil(entry.costUSD)

        let usage = UsageAggregator()
        usage.ingest([entry])
        let bucket = usage.snapshot().first
        XCTAssertEqual(bucket?.costUSD, 0)
        XCTAssertEqual(bucket?.inputTokens, 100)
        XCTAssertEqual(bucket?.outputTokens, 10)
        XCTAssertEqual(bucket?.cacheReadTokens, 20)
    }

    @MainActor
    func testResolvedCostMatchesDailyAndConversationRollups() {
        let timestamp = Date(timeIntervalSince1970: 1_786_075_934)
        let breakdown = CostBreakdown(
            input: Decimal(string: "0.01")!,
            output: Decimal(string: "0.02")!,
            cacheRead: Decimal(string: "0.003")!,
            cacheCreation: Decimal(string: "0.004")!
        )
        let entry = UsageEntry(
            app: .opencode,
            conversationKey: "opencode:resolved-cost",
            model: "openai-codex/gpt-5.5-codex",
            speed: .standard,
            day: UsageDay.startOfDay(for: timestamp),
            timestamp: timestamp,
            inputTokens: 1_000,
            outputTokens: 2_000,
            cacheReadTokens: 300,
            cacheCreationTokens: 400,
            costUSD: breakdown.total,
            costBreakdown: breakdown
        )

        assertRollupsMatch(entries: [entry], seeds: [])
    }

    func testFastEquivalentTokensAreSeparateFromRawTokens() {
        var breakdown = UsageSpeedBreakdown()
        breakdown.add(speed: .standard, totals: usageTotals(tokens: 100), app: .codex, model: "gpt-5.6-sol")
        breakdown.add(speed: .fast, totals: usageTotals(tokens: 100), app: .codex, model: "gpt-5.6-sol")

        XCTAssertEqual(breakdown.summary, .mixed)
        XCTAssertEqual(breakdown.standard.totalTokens + breakdown.fast.totalTokens, 200)
        XCTAssertEqual(breakdown.fastBillingEquivalentTokens, 250)
        XCTAssertEqual(breakdown.fastMinimumMultiplier, 2.5)
        XCTAssertEqual(breakdown.fastMaximumMultiplier, 2.5)
        XCTAssertEqual(Pricing.billingEquivalentMultiplier(app: .codex, model: "gpt-5.6-sol", speed: .fast), 2.5)
        XCTAssertEqual(Pricing.billingEquivalentMultiplier(app: .claude, model: "claude-opus-4-7", speed: .fast), 6)

        var fastOnly = UsageSpeedBreakdown()
        fastOnly.add(speed: .fast, totals: usageTotals(tokens: 100), app: .claude, model: "claude-opus-4-8")
        XCTAssertEqual(fastOnly.summary, .fast)

        var unpriced = UsageSpeedBreakdown()
        unpriced.add(speed: .fast, totals: usageTotals(tokens: 100), app: .codex, model: "gpt-future")
        XCTAssertTrue(unpriced.hasUnpricedFastEquivalent)
        XCTAssertNil(unpriced.fastMinimumMultiplier)
    }

    @MainActor
    func testFastMultiplierHidesKnownRangeWhenUnknownModelsAreMixedIn() {
        var breakdown = UsageSpeedBreakdown()
        breakdown.add(speed: .fast, totals: usageTotals(tokens: 100), app: .codex, model: "gpt-5.6-sol")
        breakdown.add(speed: .fast, totals: usageTotals(tokens: 100), app: .codex, model: "gpt-future")

        XCTAssertEqual(breakdown.fast.totalTokens, 200)
        XCTAssertEqual(breakdown.fastBillingEquivalentTokens, 250)
        XCTAssertEqual(breakdown.fastMinimumMultiplier, 2.5)
        XCTAssertTrue(breakdown.hasUnpricedFastEquivalent)
        XCTAssertEqual(StatsFormatter.fastMultiplier(breakdown), "—")
    }

    @MainActor
    func testCodexFixtureScansTierTransitionsIncrementallyAndAfterTruncation() async throws {
        let temporary = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: temporary) }
        let sessions = temporary.appendingPathComponent("sessions", isDirectory: true)
        let archived = temporary.appendingPathComponent("archived", isDirectory: true)
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: archived, withIntermediateDirectories: true)
        let conversationID = "11111111-1111-4111-8111-111111111111"
        let file = try copyFixture(
            named: "codex-fast-scan",
            to: sessions.appendingPathComponent("rollout-2026-07-16T00-00-00-\(conversationID).jsonl")
        )

        let first = await CodexJSONLScanner.scan(previous: [:], roots: [sessions, archived], indexedTitles: [:])
        XCTAssertEqual(first.entries.map(\.speed), [.standard, .fast, .standard])
        XCTAssertEqual(first.entries.map(\.requestCount).reduce(0, +), 3)
        XCTAssertEqual(first.newState[conversationID]?.lastServiceTier, .standard)
        assertRollupsMatch(entries: first.entries, seeds: first.conversationSeeds)

        try appendJSONL("""
        {"timestamp":"2026-07-16T00:00:09Z","type":"event_msg","payload":{"type":"thread_settings_applied","thread_settings":{"model":"gpt-5.6-sol","service_tier":"priority"}}}
        {"timestamp":"2026-07-16T00:00:10Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":350,"cached_input_tokens":70,"output_tokens":45,"reasoning_output_tokens":7,"total_tokens":395},"last_token_usage":{"input_tokens":100,"cached_input_tokens":20,"output_tokens":15,"reasoning_output_tokens":2,"total_tokens":115}}}}
        {"timestamp":"2026-07-16T00:00:11Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":500,"cached_input_tokens":100,"output_tokens":70,"reasoning_output_tokens":10,"total_tokens":570},"last_token_usage":{"input_tokens":150,"cached_input_tokens":30,"output_tokens":25,"reasoning_output_tokens":3,"total_tokens":175}}}}
        """, to: file)

        let second = await CodexJSONLScanner.scan(previous: first.newState, roots: [sessions, archived], indexedTitles: [:])
        XCTAssertEqual(second.entries.count, 1)
        XCTAssertEqual(second.entries.first?.speed, .fast)
        XCTAssertEqual(second.newState[conversationID]?.lastServiceTier, .fast)

        let unchanged = await CodexJSONLScanner.scan(previous: second.newState, roots: [sessions, archived], indexedTitles: [:])
        XCTAssertTrue(unchanged.entries.isEmpty)
        XCTAssertEqual(unchanged.linesParsed, 0)

        let truncated = """
        {"timestamp":"2026-07-16T02:00:00Z","type":"session_meta","payload":{"id":"\(conversationID)","cwd":"/tmp/ccbar-fixture"}}
        {"timestamp":"2026-07-16T02:00:01Z","type":"turn_context","payload":{"model":"gpt-5.6-terra"}}
        {"timestamp":"2026-07-16T02:00:02Z","type":"event_msg","payload":{"type":"thread_settings_applied","thread_settings":{"model":"gpt-5.6-terra","service_tier":"priority"}}}
        {"timestamp":"2026-07-16T02:00:03Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":50,"cached_input_tokens":10,"output_tokens":5,"reasoning_output_tokens":1,"total_tokens":55},"last_token_usage":{"input_tokens":50,"cached_input_tokens":10,"output_tokens":5,"reasoning_output_tokens":1,"total_tokens":55}}}}

        """
        try Data(truncated.utf8).write(to: file, options: [.atomic])

        let afterTruncation = await CodexJSONLScanner.scan(previous: second.newState, roots: [sessions, archived], indexedTitles: [:])
        XCTAssertEqual(afterTruncation.entries.count, 1)
        XCTAssertEqual(afterTruncation.entries.first?.model, "gpt-5.6-terra")
        XCTAssertEqual(afterTruncation.entries.first?.speed, .fast)
        XCTAssertEqual(afterTruncation.newState[conversationID]?.lastModel, "gpt-5.6-terra")
    }

    @MainActor
    func testClaudeFixtureDefersPartialLineDeduplicatesFilesAndResumesByOffset() throws {
        let temporary = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: temporary) }
        let projects = temporary.appendingPathComponent("projects", isDirectory: true)
        let container = projects.appendingPathComponent("fixture-project", isDirectory: true)
        try FileManager.default.createDirectory(at: container, withIntermediateDirectories: true)
        let mainFile = try copyFixture(
            named: "claude-fast-scan",
            to: container.appendingPathComponent("claude-session.jsonl")
        )
        let duplicateLine = try fixtureLine(named: "claude-fast-scan", containing: "\"msg-standard\"")
        try Data("\(duplicateLine)\n".utf8).write(
            to: container.appendingPathComponent("duplicate.jsonl"),
            options: [.atomic]
        )
        let emptyIndex = ConversationTitleIndex.ClaudeIndex(titles: [:], projects: [:])

        let first = ClaudeJSONLScanner.scan(
            previous: [:],
            seenMessageIds: [],
            root: projects,
            conversationIndex: emptyIndex
        )
        XCTAssertEqual(first.entries.count, 3)
        XCTAssertEqual(first.entries.filter { $0.speed == .standard }.count, 1)
        XCTAssertEqual(first.entries.filter { $0.speed == .fast }.count, 1)
        XCTAssertEqual(first.entries.filter { $0.speed == .unknown }.count, 1)
        XCTAssertFalse(first.newSeenIds.contains("msg-stream"))
        XCTAssertEqual(first.newSeenIds.filter { $0 == "msg-standard" }.count, 1)
        assertRollupsMatch(entries: first.entries, seeds: first.conversationSeeds)

        try appendJSONL(claudeAssistantLine(
            messageID: "msg-stream",
            speed: "fast",
            outputTokens: 40,
            stopReason: "end_turn",
            cacheCreationTokens: 50,
            cacheCreation5mTokens: 20,
            cacheCreation1hTokens: 30,
            sessionID: "claude-fixture-session"
        ), to: mainFile)

        let second = ClaudeJSONLScanner.scan(
            previous: first.newState,
            seenMessageIds: first.newSeenIds,
            root: projects,
            conversationIndex: emptyIndex
        )
        let streamed = try XCTUnwrap(second.entries.first)
        XCTAssertEqual(second.entries.count, 1)
        XCTAssertEqual(streamed.speed, .fast)
        XCTAssertEqual(streamed.cacheCreationTokens, 50)
        XCTAssertEqual(streamed.costBreakdown?.cacheCreation, Decimal(plainString: "0.00085"))
        XCTAssertEqual(second.newSeenIds.filter { $0 == "msg-stream" }.count, 1)

        let unchanged = ClaudeJSONLScanner.scan(
            previous: second.newState,
            seenMessageIds: second.newSeenIds,
            root: projects,
            conversationIndex: emptyIndex
        )
        XCTAssertTrue(unchanged.entries.isEmpty)
        XCTAssertEqual(unchanged.linesParsed, 0)
    }

    /// 落盘 schema 的版本号守卫：任何一处结构变更都必须在这里显式改数，避免忘记 bump
    /// 导致旧缓存与新字段混用（DSH 贡献缓存同样纳入守卫）。
    func testFastCacheSchemaVersionsAreUpgradedTogether() {
        XCTAssertEqual(ScanState.currentVersion, 15)
        XCTAssertEqual(UsageRollupPayload.currentVersion, 10)
        XCTAssertEqual(ConversationRollupPayload.currentVersion, 8)
        XCTAssertEqual(DshContributionPayload.currentVersion, 2)
        XCTAssertEqual(QuotaCyclePayload.currentVersion, 4)
        XCTAssertEqual(CycleUsageRollupPayload.currentVersion, 4)
        XCTAssertEqual(PricingCatalogCachePayload.currentVersion, 2)
        XCTAssertEqual(Pricing.fingerprint(knownUsage: []).count, 64)
    }

    /// 价格变化不再自动失效缓存：指纹漂移时扫描缓存仍然有效。
    /// 缓存目录一律注入临时目录：测试绝不能读写用户真机缓存，删掉 watermark
    /// 会让下一次启动全量重扫 GB 级日志。
    func testScanCacheLoadKeepsStateWhenPricingFingerprintDiffers() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        var state = ScanState()
        state.generationID = "gen-fingerprint-drift"
        state.pricingFingerprint = "stale-fingerprint"
        try ScanCache.save(state, in: directory)

        guard case .valid(let loaded) = ScanCache.load(in: directory) else {
            return XCTFail("价格指纹不同不应使扫描缓存失效")
        }
        XCTAssertEqual(loaded.generationID, "gen-fingerprint-drift")
    }

    /// 结构失效路径必须保留：版本不匹配仍然全量重建。
    func testScanCacheLoadStillInvalidatesOnVersionMismatch() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        var state = ScanState()
        state.generationID = "gen-version-mismatch"
        state.version = ScanState.currentVersion + 1
        try ScanCache.save(state, in: directory)

        guard case .invalidated = ScanCache.load(in: directory) else {
            return XCTFail("版本不匹配仍必须使扫描缓存失效")
        }
    }

    /// 价格变化不再自动失效缓存：指纹漂移时日聚合 rollup 的桶保留。
    func testUsageRollupCacheLoadKeepsBucketsWhenPricingFingerprintDiffers() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        var payload = UsageRollupPayload()
        payload.generationID = "gen-rollup-drift"
        payload.pricingFingerprint = "stale-fingerprint"
        payload.buckets = [
            UsageBucket(
                app: .claude,
                model: "claude-test",
                speed: .standard,
                day: Date(timeIntervalSince1970: 1_788_000_000),
                inputTokens: 10,
                outputTokens: 5,
                cacheReadTokens: 0,
                cacheCreationTokens: 0,
                costUSD: 0,
                requestCount: 1,
                hasUnpricedUsage: false
            )
        ]
        try UsageRollupCache.save(payload, in: directory)

        let loaded = UsageRollupCache.load(in: directory)
        XCTAssertEqual(loaded.generationID, "gen-rollup-drift")
        XCTAssertEqual(loaded.buckets.count, 1)
    }

    // MARK: - Reset Credits

    func testCodexResetCreditsClientParsesCountAndDates() {
        let root: [String: Any] = [
            "available_count": 2,
            "credits": [
                [
                    "status": "active",
                    "title": "Full reset",
                    "granted_at": "2026-12-01T08:00:00.250Z",
                    "expires_at": "2026-12-10T12:30:00Z",
                ],
                [
                    "status": "active",
                    "title": "Bonus reset",
                    "granted_at": 1_796_000_000,
                    "expires_at": 1_797_000_000.0,
                ],
            ],
        ]

        let parsed = CodexResetCreditsClient.parse(root: root)
        XCTAssertEqual(parsed.availableCount, 2)
        XCTAssertEqual(parsed.credits.count, 2)
        XCTAssertEqual(parsed.credits[0].title, "Full reset")
        XCTAssertNotNil(parsed.credits[0].grantedAt)
        XCTAssertNotNil(parsed.credits[0].expiresAt)
        XCTAssertEqual(parsed.credits[1].grantedAt, Date(timeIntervalSince1970: 1_796_000_000))
        XCTAssertEqual(parsed.credits[1].expiresAt, Date(timeIntervalSince1970: 1_797_000_000))
    }

    func testResetCreditsSnapshotEffectiveCountAndExpiration() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let expired = ResetCreditItem(
            status: "active",
            title: "Full reset",
            grantedAt: now.addingTimeInterval(-3600),
            expiresAt: now.addingTimeInterval(-60)
        )
        let soon = ResetCreditItem(
            status: "active",
            title: "Full reset",
            grantedAt: now.addingTimeInterval(-1800),
            expiresAt: now.addingTimeInterval(3600)
        )
        let later = ResetCreditItem(
            status: "AVAILABLE",
            title: "Weekly reset",
            grantedAt: now.addingTimeInterval(-900),
            expiresAt: now.addingTimeInterval(7200)
        )
        let used = ResetCreditItem(
            status: "used",
            title: "Old reset",
            grantedAt: now.addingTimeInterval(-7200),
            expiresAt: now.addingTimeInterval(1800)
        )

        let partial = ResetCreditsSnapshot(
            availableCount: 3,
            credits: [expired, later, soon, used],
            fetchedAt: now
        )
        XCTAssertEqual(partial.effectiveAvailableCount(at: now), 2)
        XCTAssertEqual(partial.earliestExpiration(after: now), soon.expiresAt)
        XCTAssertEqual(partial.activeCredits(at: now).map(\.expiresAt), [soon.expiresAt, later.expiresAt])

        let allExpired = ResetCreditsSnapshot(
            availableCount: 1,
            credits: [expired],
            fetchedAt: now
        )
        XCTAssertEqual(allExpired.effectiveAvailableCount(at: now), 0)
        XCTAssertNil(allExpired.earliestExpiration(after: now))

        let countOnly = ResetCreditsSnapshot(
            availableCount: 2,
            credits: [],
            fetchedAt: now
        )
        XCTAssertEqual(countOnly.effectiveAvailableCount(at: now), 2)

        let noExpiry = ResetCreditsSnapshot(
            availableCount: 1,
            credits: [ResetCreditItem(status: "active", title: "Full reset", grantedAt: nil, expiresAt: nil)],
            fetchedAt: now
        )
        XCTAssertEqual(noExpiry.effectiveAvailableCount(at: now), 1)
    }

    func testResetCreditsRefreshPolicy() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let prevQuota = CodexQuotaClient.parse(root: codexRoot(primarySeconds: 18_000, secondarySeconds: 604_800)).snapshot
        let sameQuota = prevQuota
        let droppedQuota = QuotaSnapshot(
            app: .codex,
            primaryLimit: .standard(
                kind: .fiveHour,
                window: QuotaWindow(usedPercent: 0, resetsAt: nil, windowSeconds: 18_000)
            ),
            secondaryLimit: prevQuota.secondaryLimit,
            planType: nil,
            fetchedAt: now
        )
        let activeCredits = ResetCreditsSnapshot(
            availableCount: 1,
            credits: [ResetCreditItem(status: "active", title: "Full reset", grantedAt: nil, expiresAt: now.addingTimeInterval(3600))],
            fetchedAt: now.addingTimeInterval(-600)
        )

        XCTAssertTrue(ResetCreditsRefreshPolicy.shouldRefresh(
            attempt: nil,
            currentCredits: nil,
            previousQuota: nil,
            currentQuota: sameQuota,
            reason: .periodic,
            now: now
        ))

        let recentSuccess = ResetCreditsRefreshPolicy.Attempt(at: now.addingTimeInterval(-10 * 60), succeeded: true)
        XCTAssertFalse(ResetCreditsRefreshPolicy.shouldRefresh(
            attempt: recentSuccess,
            currentCredits: activeCredits,
            previousQuota: prevQuota,
            currentQuota: sameQuota,
            reason: .periodic,
            now: now
        ))
        XCTAssertTrue(ResetCreditsRefreshPolicy.shouldRefresh(
            attempt: ResetCreditsRefreshPolicy.Attempt(at: now.addingTimeInterval(-30 * 60), succeeded: true),
            currentCredits: activeCredits,
            previousQuota: prevQuota,
            currentQuota: sameQuota,
            reason: .periodic,
            now: now
        ))

        let recentFailure = ResetCreditsRefreshPolicy.Attempt(at: now.addingTimeInterval(-10 * 60), succeeded: false)
        XCTAssertFalse(ResetCreditsRefreshPolicy.shouldRefresh(
            attempt: recentFailure,
            currentCredits: activeCredits,
            previousQuota: prevQuota,
            currentQuota: sameQuota,
            reason: .periodic,
            now: now
        ))
        XCTAssertTrue(ResetCreditsRefreshPolicy.shouldRefresh(
            attempt: ResetCreditsRefreshPolicy.Attempt(at: now.addingTimeInterval(-15 * 60), succeeded: false),
            currentCredits: activeCredits,
            previousQuota: prevQuota,
            currentQuota: sameQuota,
            reason: .periodic,
            now: now
        ))

        XCTAssertFalse(ResetCreditsRefreshPolicy.shouldRefresh(
            attempt: ResetCreditsRefreshPolicy.Attempt(at: now.addingTimeInterval(-5), succeeded: true),
            currentCredits: activeCredits,
            previousQuota: prevQuota,
            currentQuota: sameQuota,
            reason: .userInitiated,
            now: now
        ))
        XCTAssertTrue(ResetCreditsRefreshPolicy.shouldRefresh(
            attempt: ResetCreditsRefreshPolicy.Attempt(at: now.addingTimeInterval(-20), succeeded: true),
            currentCredits: activeCredits,
            previousQuota: prevQuota,
            currentQuota: sameQuota,
            reason: .userInitiated,
            now: now
        ))

        XCTAssertTrue(ResetCreditsRefreshPolicy.shouldRefresh(
            attempt: recentSuccess,
            currentCredits: activeCredits,
            previousQuota: prevQuota,
            currentQuota: droppedQuota,
            reason: .periodic,
            now: now
        ))
        XCTAssertFalse(ResetCreditsRefreshPolicy.shouldRefresh(
            attempt: recentSuccess,
            currentCredits: ResetCreditsSnapshot(availableCount: 0, credits: [], fetchedAt: now),
            previousQuota: prevQuota,
            currentQuota: droppedQuota,
            reason: .periodic,
            now: now
        ))
    }

    func testQuotaCacheRoundTripsResetCreditsAndDecodesLegacyPayload() throws {
        let fetchedAt = Date(timeIntervalSince1970: 1_800_000_000)
        let snapshot = QuotaSnapshot(
            app: .codex,
            primaryLimit: nil,
            secondaryLimit: nil,
            planType: "Plus",
            fetchedAt: fetchedAt
        )
        let credits = ResetCreditsSnapshot(
            availableCount: 2,
            credits: [
                ResetCreditItem(
                    status: "active",
                    title: "Full reset",
                    grantedAt: fetchedAt.addingTimeInterval(-1000),
                    expiresAt: fetchedAt.addingTimeInterval(86_400)
                )
            ],
            fetchedAt: fetchedAt
        )
        let payload = QuotaCachePayload(
            providers: [
                .codex: QuotaCacheRecord(
                    snapshot: snapshot,
                    source: .api,
                    updatedAt: fetchedAt,
                    accountID: "codex-1",
                    resetCredits: credits
                )
            ],
            importedCodex: [
                "acc-1": QuotaCacheRecord(
                    snapshot: snapshot,
                    source: .api,
                    updatedAt: fetchedAt,
                    resetCredits: credits
                )
            ]
        )

        let data = try JSONEncoder().encode(payload)
        let decoded = try JSONDecoder().decode(QuotaCachePayload.self, from: data)
        XCTAssertEqual(decoded.codex?.resetCredits, credits)
        XCTAssertEqual(decoded.importedCodex?["acc-1"]?.resetCredits, credits)

        let legacyData = Data("""
        {
          "version": 4,
          "providers": {
            "codex": {
              "snapshot": {
                "app": "codex",
                "primaryLimit": null,
                "secondaryLimit": null,
                "auxiliaryLimits": [],
                "modelLimits": [],
                "planType": "Plus",
                "fetchedAt": 0
              },
              "source": "api",
              "updatedAt": 0,
              "accountID": "codex-1"
            }
          }
        }
        """.utf8)
        let legacyDecoded = try JSONDecoder().decode(QuotaCachePayload.self, from: legacyData)
        XCTAssertNil(legacyDecoded.codex?.resetCredits)
    }

    private func codexRoot(
        primarySeconds: Int,
        secondarySeconds: Int?
    ) -> [String: Any] {
        var rate: [String: Any] = [
            "primary_window": [
                "used_percent": 32,
                "limit_window_seconds": primarySeconds,
                "reset_at": 1_800_000_000,
            ],
        ]
        if let secondarySeconds {
            rate["secondary_window"] = [
                "used_percent": 12,
                "limit_window_seconds": secondarySeconds,
                "reset_at": 1_800_100_000,
            ]
        } else {
            rate["secondary_window"] = NSNull()
        }
        return ["plan_type": "plus", "rate_limit": rate]
    }

    private func snapshot(
        kind: QuotaLimitKind,
        usedPercent: Double,
        reset: Date?
    ) -> QuotaSnapshot {
        let seconds: Int?
        switch kind {
        case .fiveHour: seconds = 18_000
        case .weekly, .modelWeekly: seconds = 604_800
        case .unknown: seconds = nil
        }
        let window = QuotaWindow(
            usedPercent: usedPercent,
            resetsAt: reset,
            windowSeconds: seconds
        )
        return QuotaSnapshot(
            app: .codex,
            primaryLimit: .standard(kind: kind, window: window),
            secondaryLimit: nil,
            planType: "plus",
            fetchedAt: Date(timeIntervalSince1970: 1_000)
        )
    }

    private func snapshot(
        fiveHour: Double,
        weekly: Double,
        fiveHourEnd: Date,
        weeklyEnd: Date
    ) -> QuotaSnapshot {
        QuotaSnapshot(
            app: .claude,
            primaryLimit: .standard(
                kind: .fiveHour,
                window: QuotaWindow(usedPercent: fiveHour, resetsAt: fiveHourEnd, windowSeconds: 18_000)
            ),
            secondaryLimit: .standard(
                kind: .weekly,
                window: QuotaWindow(usedPercent: weekly, resetsAt: weeklyEnd, windowSeconds: 604_800)
            ),
            planType: nil,
            fetchedAt: Date(timeIntervalSince1970: 1_000)
        )
    }

    private func cycleRecord(
        id: String,
        accountKey: String,
        app: UsageApp,
        start: Date,
        end: Date,
        usedPercent: Double = 25
    ) -> QuotaCycleRecord {
        QuotaCycleRecord(
            id: id,
            accountKey: accountKey,
            app: app,
            limitID: "weekly",
            limitKind: .weekly,
            startAt: start,
            endAt: end,
            scheduledEndAt: end,
            firstSampleAt: start,
            lastSampleAt: end,
            latestUsedPercent: usedPercent,
            allowanceSegments: [QuotaCycleAllowanceSegment(
                id: "\(id)-allowance",
                startAt: start,
                endAt: nil,
                baselineUsedPercent: 0,
                latestUsedPercent: usedPercent,
                maximumUsedPercent: usedPercent,
                firstSampleAt: start,
                lastSampleAt: end,
                startReason: .initial
            )],
            source: .api,
            boundaryQuality: .observed
        )
    }

    private func claudeAssistantLine(
        messageID: String,
        speed: String?,
        outputTokens: Int = 20,
        stopReason: String? = "end_turn",
        cacheCreationTokens: Int = 40,
        cacheCreation5mTokens: Int? = nil,
        cacheCreation1hTokens: Int? = nil,
        sessionID: String = "session-1"
    ) -> String {
        var usage: [String: Any] = [
            "input_tokens": 100,
            "output_tokens": outputTokens,
            "cache_read_input_tokens": 30,
            "cache_creation_input_tokens": cacheCreationTokens,
        ]
        if let speed { usage["speed"] = speed }
        if cacheCreation5mTokens != nil || cacheCreation1hTokens != nil {
            usage["cache_creation"] = [
                "ephemeral_5m_input_tokens": cacheCreation5mTokens ?? 0,
                "ephemeral_1h_input_tokens": cacheCreation1hTokens ?? 0,
            ]
        }
        var message: [String: Any] = [
            "id": messageID,
            "model": "claude-opus-4-8",
            "usage": usage,
        ]
        if let stopReason { message["stop_reason"] = stopReason }
        let root: [String: Any] = [
            "type": "assistant",
            "sessionId": sessionID,
            "cwd": "/tmp/project",
            "timestamp": "2026-07-16T00:00:00Z",
            "message": message,
        ]
        let data = try! JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    private func makeTemporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("CCBarTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func copyFixture(named name: String, to destination: URL) throws -> URL {
        let source = try XCTUnwrap(
            Bundle(for: QuotaParsingTests.self).url(forResource: name, withExtension: "jsonl")
        )
        try FileManager.default.copyItem(at: source, to: destination)
        return destination
    }

    private func fixtureLine(named name: String, containing needle: String) throws -> String {
        let source = try XCTUnwrap(
            Bundle(for: QuotaParsingTests.self).url(forResource: name, withExtension: "jsonl")
        )
        let text = try String(contentsOf: source, encoding: .utf8)
        return try XCTUnwrap(text.split(separator: "\n").map(String.init).first { $0.contains(needle) })
    }

    private func appendJSONL(_ text: String, to url: URL) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        var value = text
        if !value.hasSuffix("\n") { value.append("\n") }
        try handle.write(contentsOf: Data(value.utf8))
    }

    @MainActor
    private func assertRollupsMatch(entries: [UsageEntry], seeds: [ConversationSeed]) {
        let usage = UsageAggregator()
        let conversations = ConversationAggregator()
        usage.ingest(entries)
        conversations.ingest(entries: entries, seeds: seeds)
        let usageBuckets = usage.snapshot()
        let conversationBuckets = conversations.snapshot().buckets

        for app in UsageApp.allCases {
            for model in Set(entries.filter { $0.app == app }.map(\.model)) {
                for speed in UsageSpeed.allCases {
                    let daily = usageBuckets.filter { $0.app == app && $0.model == model && $0.speed == speed }
                    let detail = conversationBuckets.filter { $0.app == app && $0.model == model && $0.speed == speed }
                    XCTAssertEqual(daily.reduce(0) { $0 + $1.inputTokens }, detail.reduce(0) { $0 + $1.inputTokens })
                    XCTAssertEqual(daily.reduce(0) { $0 + $1.outputTokens }, detail.reduce(0) { $0 + $1.outputTokens })
                    XCTAssertEqual(daily.reduce(0) { $0 + $1.cacheReadTokens }, detail.reduce(0) { $0 + $1.cacheReadTokens })
                    XCTAssertEqual(daily.reduce(0) { $0 + $1.cacheCreationTokens }, detail.reduce(0) { $0 + $1.cacheCreationTokens })
                    XCTAssertEqual(daily.reduce(0) { $0 + $1.requestCount }, detail.reduce(0) { $0 + $1.requestCount })
                    let dailyCost = daily.reduce(Decimal.zero) { $0 + $1.costUSD }
                    let conversationCost = detail.reduce(Decimal.zero) { $0 + $1.costUSD }
                    let componentCost = detail.reduce(Decimal.zero) {
                        $0 + $1.inputCostUSD + $1.outputCostUSD + $1.cacheReadCostUSD + $1.cacheCreationCostUSD
                    }
                    XCTAssertEqual(dailyCost, conversationCost)
                    XCTAssertEqual(conversationCost, componentCost)
                }
            }
        }
    }

    private func usageTotals(tokens: Int) -> UsageTotals {
        UsageTotals(
            inputTokens: tokens,
            outputTokens: 0,
            cacheReadTokens: 0,
            cacheCreationTokens: 0,
            costUSD: 0,
            requestCount: 1,
            hasUnpricedUsage: false
        )
    }
}
