import XCTest
@testable import CCBar

final class ManualQuotaTests: XCTestCase {
    private let base = Date(timeIntervalSince1970: 1_700_000_000)

    func testSameCycleOverwriteKeepsCycleStartAndUsesLatestValues() {
        let oldReset = base.addingTimeInterval(3 * 3600)
        let previous = ManualQuotaWindowEntry(
            remainingPercent: 80,
            resetsAt: oldReset,
            recordedAt: base,
            cycleStartAt: base.addingTimeInterval(-2 * 3600)
        )
        let newReset = oldReset.addingTimeInterval(10 * 60)
        let nextNow = base.addingTimeInterval(1800)
        let saved = ManualQuotaWindowEntry.resolvedForSave(
            kind: .fiveHour,
            remainingPercent: 55,
            resetsAt: newReset,
            previous: previous,
            now: nextNow
        )
        XCTAssertEqual(saved.cycleStartAt, previous.cycleStartAt)
        XCTAssertEqual(saved.remainingPercent, 55)
        XCTAssertEqual(saved.resetsAt, newReset)
        XCTAssertEqual(saved.recordedAt, nextNow)
    }

    func testNewCycleOrChangedResetRecomputesCycleStart() {
        let oldReset = base.addingTimeInterval(2 * 3600)
        let previous = ManualQuotaWindowEntry(
            remainingPercent: 80,
            resetsAt: oldReset,
            recordedAt: base,
            cycleStartAt: base.addingTimeInterval(-3 * 3600)
        )
        let newReset = oldReset.addingTimeInterval(2 * 3600)
        let saved = ManualQuotaWindowEntry.resolvedForSave(
            kind: .fiveHour,
            remainingPercent: 90,
            resetsAt: newReset,
            previous: previous,
            now: base.addingTimeInterval(600)
        )
        XCTAssertEqual(saved.cycleStartAt, newReset.addingTimeInterval(-5 * 3600))

        // 旧周期已结束，即使新重置时间只差 10 分钟也算新周期
        let afterReset = oldReset.addingTimeInterval(60)
        let afterOldEnded = ManualQuotaWindowEntry.resolvedForSave(
            kind: .fiveHour,
            remainingPercent: 95,
            resetsAt: oldReset.addingTimeInterval(600),
            previous: previous,
            now: afterReset
        )
        XCTAssertTrue(afterOldEnded.cycleStartAt != previous.cycleStartAt)
    }

    func testClearingResetDateKeepsUnendedCycleStart() {
        let oldReset = base.addingTimeInterval(4 * 3600)
        let previous = ManualQuotaWindowEntry(
            remainingPercent: 60,
            resetsAt: oldReset,
            recordedAt: base,
            cycleStartAt: base.addingTimeInterval(-3600)
        )
        let saved = ManualQuotaWindowEntry.resolvedForSave(
            kind: .fiveHour,
            remainingPercent: 50,
            resetsAt: nil,
            previous: previous,
            now: base.addingTimeInterval(600)
        )
        XCTAssertNil(saved.resetsAt)
        XCTAssertEqual(saved.cycleStartAt, previous.cycleStartAt)
    }

    func testFreshnessBucketsRespectResetAndAgeThresholds() {
        let e = ManualQuotaWindowEntry(
            remainingPercent: 50,
            resetsAt: base.addingTimeInterval(10 * 3600),
            recordedAt: base,
            cycleStartAt: base
        )
        XCTAssertEqual(e.freshness(kind: .fiveHour, now: base.addingTimeInterval(30 * 60)), .fresh)
        XCTAssertEqual(e.freshness(kind: .fiveHour, now: base.addingTimeInterval(2 * 3600)), .stale)
        XCTAssertEqual(e.freshness(kind: .fiveHour, now: base.addingTimeInterval(6 * 3600)), .expired)

        // 超过 resetsAt 优先级最高
        let pastReset = ManualQuotaWindowEntry(
            remainingPercent: 50,
            resetsAt: base.addingTimeInterval(2 * 3600),
            recordedAt: base,
            cycleStartAt: base
        )
        XCTAssertEqual(pastReset.freshness(kind: .fiveHour, now: base.addingTimeInterval(2 * 3600)), .expiredReset)

        let week = ManualQuotaWindowEntry(
            remainingPercent: 50,
            resetsAt: nil,
            recordedAt: base,
            cycleStartAt: base
        )
        XCTAssertEqual(week.freshness(kind: .weekly, now: base.addingTimeInterval(25 * 3600)), .stale)
        XCTAssertEqual(week.freshness(kind: .weekly, now: base.addingTimeInterval(8 * 86400)), .expired)
    }

    func testSnapshotMappingHandlesSingleWindowAndAntigravityPools() {
        let entry = ManualQuotaProviderEntry(
            fiveHour: nil,
            weekly: ManualQuotaWindowEntry(
                remainingPercent: 42.5,
                resetsAt: base.addingTimeInterval(86400),
                recordedAt: base,
                cycleStartAt: base
            ),
            updatedAt: base
        )
        let claudeSnap = entry.toQuotaSnapshot(for: .claude)
        XCTAssertTrue(claudeSnap?.primaryLimit?.kind == .weekly)
        XCTAssertTrue(claudeSnap?.secondaryLimit == nil)
        XCTAssertTrue(claudeSnap?.primaryWindow?.remainingPercent == 42.5)

        let fiveAndWeek = ManualQuotaProviderEntry(
            fiveHour: ManualQuotaWindowEntry(
                remainingPercent: 70,
                resetsAt: base.addingTimeInterval(3600),
                recordedAt: base,
                cycleStartAt: base
            ),
            weekly: entry.weekly,
            updatedAt: base
        )
        let agySnap = fiveAndWeek.toQuotaSnapshot(for: .antigravity)
        XCTAssertTrue(agySnap?.geminiWindow?.remainingPercent == 70)
        XCTAssertTrue(agySnap?.geminiWeekly?.remainingPercent == 42.5)
        XCTAssertTrue(agySnap?.fiveHourLimit?.id == "gemini-5h")
        XCTAssertTrue(agySnap?.weeklyLimit?.id == "gemini-weekly")
        XCTAssertTrue(entry.toQuotaSnapshot(for: .cursor) == nil)
    }

    func testStorageRoundTripFiltersUnsupportedApps() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let url = tempDir.appendingPathComponent("manual-quota.json")

        let payload = ManualQuotaPayload(providers: [
            .codex: ManualQuotaProviderEntry(
                fiveHour: ManualQuotaWindowEntry(
                    remainingPercent: 66,
                    resetsAt: base.addingTimeInterval(3600),
                    recordedAt: base,
                    cycleStartAt: base
                ),
                weekly: nil,
                updatedAt: base
            ),
            .cursor: ManualQuotaProviderEntry(
                fiveHour: ManualQuotaWindowEntry(
                    remainingPercent: 66,
                    resetsAt: nil,
                    recordedAt: base,
                    cycleStartAt: base
                ),
                weekly: nil,
                updatedAt: base
            )
        ])
        try ManualQuotaStorage.save(payload, to: url)
        let loaded = ManualQuotaStorage.load(from: url)
        XCTAssertTrue(loaded.providers[.codex]?.fiveHour?.remainingPercent == 66)
        XCTAssertTrue(loaded.providers[.cursor] == nil)
    }
}

extension ManualQuotaTests {
    func testManualNetConsumptionAndWeeklyRatio() {
        let kind = ManualQuotaWindowKind.weekly
        let reset = base.addingTimeInterval(6 * 86400)

        // 首次录入：累计净消耗为 0，不出现比值
        let first = ManualQuotaWindowEntry.resolvedForSave(
            kind: kind, remainingPercent: 100, resetsAt: reset, previous: nil, now: base
        )
        XCTAssertEqual(first.netConsumedPercent, 0)

        // 第二次录入：周从 100 -> 96（掉 4%，未到 5% 门槛）
        let second = ManualQuotaWindowEntry.resolvedForSave(
            kind: kind, remainingPercent: 96, resetsAt: reset, previous: first, now: base.addingTimeInterval(3600)
        )
        XCTAssertEqual(second.netConsumedPercent, 4)
        var entry = ManualQuotaProviderEntry(
            fiveHour: ManualQuotaWindowEntry(remainingPercent: 50, resetsAt: nil, recordedAt: base, cycleStartAt: base, netConsumedPercent: 30),
            weekly: second,
            updatedAt: base
        )
        XCTAssertNil(entry.weeklyToFiveHourRatio())

        // 第三次录入：周小幅回补到 97，不累加也不扣减；再掉到 93，累计净消耗达 8%（4 + 4）
        let rebound = ManualQuotaWindowEntry.resolvedForSave(
            kind: kind, remainingPercent: 97, resetsAt: reset, previous: second, now: base.addingTimeInterval(7200)
        )
        XCTAssertEqual(rebound.netConsumedPercent, 4)
        let third = ManualQuotaWindowEntry.resolvedForSave(
            kind: kind, remainingPercent: 93, resetsAt: reset.addingTimeInterval(600), previous: rebound, now: base.addingTimeInterval(9000)
        )
        XCTAssertEqual(third.netConsumedPercent, 8)
        entry.weekly = third
        let ratio = entry.weeklyToFiveHourRatio()
        XCTAssertEqual(ratio?.fiveHourConsumedPercent, 30)
        XCTAssertEqual(ratio?.weeklyConsumedPercent, 8)
        XCTAssertEqual(ratio?.ratio ?? 0, 30.0 / 8.0, accuracy: 0.0001)

        // 换周期（重置时间变化 > 30 分钟）：累计清零
        let nextCycle = ManualQuotaWindowEntry.resolvedForSave(
            kind: kind, remainingPercent: 100, resetsAt: reset.addingTimeInterval(86400), previous: third, now: base.addingTimeInterval(9600)
        )
        XCTAssertEqual(nextCycle.netConsumedPercent, 0)
    }
}

extension ManualQuotaTests {
    func testSameCycleEdgeCasesWithoutResetDates() {
        let kind = ManualQuotaWindowKind.fiveHour
        // 旧记录 6 小时前录入、没填 resetsAt：已超出 5H 窗口，本次补填 resetsAt 应按新周期处理
        let old = ManualQuotaWindowEntry(
            remainingPercent: 80,
            resetsAt: nil,
            recordedAt: base,
            cycleStartAt: base,
            netConsumedPercent: 25
        )
        let stalePatch = ManualQuotaWindowEntry.resolvedForSave(
            kind: kind,
            remainingPercent: 60,
            resetsAt: base.addingTimeInterval(10 * 3600),
            previous: old,
            now: base.addingTimeInterval(6 * 3600)
        )
        XCTAssertNotEqual(stalePatch.cycleStartAt, old.cycleStartAt)
        XCTAssertEqual(stalePatch.netConsumedPercent, 0)

        // 旧记录 1 小时前录入、未填 resetsAt：补填 resetsAt 对应周期起点早于旧记录，属同周期
        let freshOld = ManualQuotaWindowEntry(
            remainingPercent: 80,
            resetsAt: nil,
            recordedAt: base.addingTimeInterval(3600),
            cycleStartAt: base,
            netConsumedPercent: 10
        )
        let sameCycle = ManualQuotaWindowEntry.resolvedForSave(
            kind: kind,
            remainingPercent: 65,
            resetsAt: base.addingTimeInterval(4 * 3600),
            previous: freshOld,
            now: base.addingTimeInterval(2 * 3600)
        )
        XCTAssertEqual(sameCycle.cycleStartAt, base)
        XCTAssertEqual(sameCycle.netConsumedPercent, 25) // 10 + (80-65)

        // 新旧都没填 resetsAt：超过一个窗口时长自动按新周期清零
        let bothNilOld = ManualQuotaWindowEntry(
            remainingPercent: 90,
            resetsAt: nil,
            recordedAt: base,
            cycleStartAt: base,
            netConsumedPercent: 10
        )
        let afterWindow = ManualQuotaWindowEntry.resolvedForSave(
            kind: kind,
            remainingPercent: 50,
            resetsAt: nil,
            previous: bothNilOld,
            now: base.addingTimeInterval(6 * 3600)
        )
        XCTAssertEqual(afterWindow.netConsumedPercent, 0)
    }

    func testManualCycleSplitsCrossBoundaryConversationByEntryTimestamp() {
        let cycleStart = base.addingTimeInterval(5 * 3600)
        let cycleEnd = cycleStart.addingTimeInterval(5 * 3600)
        let entry = ManualQuotaProviderEntry(
            fiveHour: ManualQuotaWindowEntry(
                remainingPercent: 56,
                resetsAt: cycleEnd,
                recordedAt: cycleStart.addingTimeInterval(90 * 60),
                cycleStartAt: cycleStart
            ),
            weekly: nil,
            updatedAt: cycleStart.addingTimeInterval(90 * 60)
        )
        guard let cycle = entry.manualCycleRecord(for: .antigravity, kind: .fiveHour) else {
            return XCTFail("expected manual five-hour cycle record")
        }
        XCTAssertEqual(cycle.source, .manual)
        XCTAssertEqual(cycle.startAt, cycleStart)
        XCTAssertEqual(cycle.endAt, cycleEnd)
        XCTAssertEqual(cycle.latestUsedPercent, 44)

        let segments = ManualQuotaProviderEntry.manualAccountSegments(for: [cycle])
        let day = Calendar.current.startOfDay(for: cycleStart)
        let beforeEntry = UsageEntry(
            app: .antigravity,
            conversationKey: "antigravity:shared-conv",
            model: "gemini-4-helium",
            speed: .standard,
            day: day,
            timestamp: cycleStart.addingTimeInterval(-3600),
            inputTokens: 1000,
            outputTokens: 200,
            cacheReadTokens: 300,
            cacheCreationTokens: 0,
            requestCount: 1,
            costUSD: Decimal(string: "1.5")
        )
        let insideEntry = UsageEntry(
            app: .antigravity,
            conversationKey: "antigravity:shared-conv",
            model: "gemini-4-helium",
            speed: .standard,
            day: day,
            timestamp: cycleStart.addingTimeInterval(1800),
            inputTokens: 400,
            outputTokens: 100,
            cacheReadTokens: 0,
            cacheCreationTokens: 0,
            requestCount: 1,
            costUSD: Decimal(string: "0.5")
        )
        let afterEntry = UsageEntry(
            app: .antigravity,
            conversationKey: "antigravity:shared-conv",
            model: "gemini-4-helium",
            speed: .standard,
            day: day,
            timestamp: cycleEnd,
            inputTokens: 900,
            outputTokens: 100,
            cacheReadTokens: 0,
            cacheCreationTokens: 0,
            requestCount: 1,
            costUSD: Decimal(string: "2.0")
        )

        let aggregator = CycleUsageAggregator()
        aggregator.rebuild(
            exactEntries: [beforeEntry, insideEntry, afterEntry],
            cycles: [cycle],
            accountSegments: segments
        )
        let summaries = aggregator.summaries(
            cycles: [cycle],
            kind: .fiveHour,
            app: .antigravity,
            otherAgentSourcesByApp: [:],
            now: cycleStart.addingTimeInterval(2 * 3600)
        )
        XCTAssertEqual(summaries.count, 1)
        XCTAssertEqual(summaries[0].currentAllowanceTotals.totalTokens, 500)
        XCTAssertEqual(summaries[0].currentAllowanceTotals.costUSD, Decimal(string: "0.5"))
        XCTAssertEqual(summaries[0].currentAllowanceTotals.requestCount, 1)
    }

    func testManualCycleSourceAppsRespectsExternalAndFrozenFlags() {
        let cycle = ManualQuotaProviderEntry(
            fiveHour: ManualQuotaWindowEntry(
                remainingPercent: 70,
                resetsAt: base.addingTimeInterval(5 * 3600),
                recordedAt: base,
                cycleStartAt: base
            ),
            weekly: nil,
            updatedAt: base
        ).manualCycleRecord(for: .antigravity, kind: .fiveHour)!

        let apps = UsageService.manualCycleSourceApps(
            cycles: [cycle],
            otherAgentSourcesByApp: [.antigravity: [.dsh, .opencode]],
            localUsageApps: [.antigravity, .dsh, .claude],
            isDshHistoryFrozen: true
        )
        XCTAssertEqual(apps, [.antigravity])

        let withDsh = UsageService.manualCycleSourceApps(
            cycles: [cycle],
            otherAgentSourcesByApp: [.antigravity: [.dsh, .pi]],
            localUsageApps: [.antigravity, .dsh, .pi],
            isDshHistoryFrozen: false
        )
        XCTAssertEqual(withDsh, [.antigravity, .dsh, .pi])
    }
}
