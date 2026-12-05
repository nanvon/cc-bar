import XCTest
@testable import CCBar

final class OpenCodeGoQuotaTests: XCTestCase {
    private var tempHome: URL!

    override func setUpWithError() throws {
        tempHome = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempHome, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempHome)
    }

    // MARK: - 能力与默认值

    func testQuotaAppCapabilitiesAndOrder() {
        XCTAssertNil(QuotaApp.opencodeGo.usageApp, "OpenCode Go 额度不作为本地用量数据源")

        let desc = QuotaProviderDescriptor.descriptor(for: .opencodeGo)
        XCTAssertEqual(desc?.title, "OpenCode Go")
        XCTAssertEqual(desc?.showsCost, false)
        XCTAssertEqual(desc?.supportsMenuBar, true)
        XCTAssertEqual(desc?.supportsFloatingHUD, true)

        let order = QuotaProviderDescriptor.allProviders.map(\.app)
        XCTAssertEqual(order.last, .opencodeGo)
        XCTAssertEqual(order.firstIndex(of: .opencodeGo), order.firstIndex(of: .commandCode).map { $0 + 1 })
    }

    func testDefaultsMatchCommandCode() {
        let defaults = ProviderDisplaySettings.defaults(for: .opencodeGo)
        XCTAssertFalse(defaults.enabled, "首次默认关闭，开启前不联网")
        XCTAssertTrue(defaults.menuBar)
        XCTAssertTrue(defaults.floatingHUD)
    }

    func testRefreshPlanFollowsSwitch() {
        let off = QuotaRefreshPlan.make(showCodex: false, showClaude: false, showCursor: false, hasVisibleImported: false)
        XCTAssertFalse(off.refreshOpenCodeGo)
        let on = QuotaRefreshPlan.make(
            showCodex: false, showClaude: false, showCursor: false, showOpenCodeGo: true, hasVisibleImported: false
        )
        XCTAssertTrue(on.refreshOpenCodeGo)
    }

    // MARK: - 凭据

    func testReadsOpenCodeAuthFile() throws {
        try writeJSON(#"{"opencode-go": {"type": "api", "key": "  sk-opencode-go-111  "}}"#,
                      to: ".local/share/opencode/auth.json")
        let session = OpenCodeGoAuth.load(homeDirectory: tempHome, environment: [:])
        XCTAssertEqual(session?.source, .opencode)
        XCTAssertEqual(session?.apiKey, "sk-opencode-go-111")
    }

    func testOpenCodeTakesPriorityOverPiAndEnvironment() throws {
        try writeJSON(#"{"opencode-go": {"type": "api", "key": "sk-opencode-go-111"}}"#,
                      to: ".local/share/opencode/auth.json")
        try writeJSON(#"{"opencode-go": {"type": "api_key", "key": "sk-pi-go-222222"}}"#,
                      to: ".pi/agent/auth.json")
        let session = OpenCodeGoAuth.load(homeDirectory: tempHome, environment: ["OPENCODE_API_KEY": "sk-env-go-333333"])
        XCTAssertEqual(session?.source, .opencode)
    }

    func testFallsBackToPiThenEnvironment() throws {
        try writeJSON(#"{"anthropic": {"type": "api", "key": "sk-ant-unrelated"}}"#,
                      to: ".local/share/opencode/auth.json")
        try writeJSON(#"{"opencode-go": {"type": "api_key", "apiKey": "sk-pi-go-222222"}}"#,
                      to: ".pi/agent/auth.json")
        var session = OpenCodeGoAuth.load(homeDirectory: tempHome, environment: ["OPENCODE_API_KEY": "sk-env-go-333333"])
        XCTAssertEqual(session?.source, .pi)
        XCTAssertEqual(session?.apiKey, "sk-pi-go-222222")

        try FileManager.default.removeItem(at: tempHome.appendingPathComponent(".pi/agent/auth.json"))
        session = OpenCodeGoAuth.load(homeDirectory: tempHome, environment: ["OPENCODE_API_KEY": "sk-env-go-333333"])
        XCTAssertEqual(session?.source, .environment)
        XCTAssertEqual(session?.apiKey, "sk-env-go-333333")
    }

    func testHonorsXDGDataHome() throws {
        let xdg = tempHome.appendingPathComponent("xdg-data")
        try writeJSON(#"{"opencode-go": {"type": "api", "key": "sk-xdg-go-444444"}}"#,
                      to: "xdg-data/opencode/auth.json")
        let session = OpenCodeGoAuth.load(homeDirectory: tempHome, environment: ["XDG_DATA_HOME": xdg.path])
        XCTAssertEqual(session?.source, .opencode)
        XCTAssertEqual(session?.apiKey, "sk-xdg-go-444444")
        XCTAssertEqual(
            OpenCodeGoAuth.openCodeAuthURL(homeDirectory: tempHome, environment: ["XDG_DATA_HOME": "relative/path"]),
            tempHome.appendingPathComponent(".local/share/opencode/auth.json"),
            "相对路径的 XDG_DATA_HOME 不可信，回到默认位置"
        )
    }

    func testRejectsInvalidKeys() throws {
        XCTAssertNil(OpenCodeGoAuth.sanitizeKey("short"))
        XCTAssertNil(OpenCodeGoAuth.sanitizeKey("sk-has\u{0}control-char"))
        XCTAssertEqual(OpenCodeGoAuth.sanitizeKey("\n sk-opencode-go-111 \t"), "sk-opencode-go-111")

        try writeJSON(#"{"opencode-go": {"type": "api", "key": "short"}}"#, to: ".local/share/opencode/auth.json")
        let session = OpenCodeGoAuth.load(homeDirectory: tempHome, environment: ["OPENCODE_API_KEY": "sk-env-go-333333"])
        XCTAssertEqual(session?.source, .environment, "无效 key 不采用，继续找下一个来源")
    }

    func testAccountKeyIsFullDigestWithoutKeyFragments() {
        let session = OpenCodeGoAuthSession(apiKey: "sk-opencode-go-111", source: .opencode)
        XCTAssertEqual(session.accountKey.count, 64)
        XCTAssertFalse(session.accountKey.contains("opencode"))
        XCTAssertNotEqual(session.accountKey, OpenCodeGoAuthSession(apiKey: "sk-opencode-go-112", source: .opencode).accountKey)
    }

    // MARK: - 响应解析

    func testParsesAllThreeWindows() throws {
        let snapshot = try XCTUnwrap(OpenCodeGoQuotaClient.parse(root: usage(
            rolling: ["status": "ok", "percent": 4, "resetsAt": "2026-08-13T16:27:38.287Z"],
            weekly: ["status": "ok", "percent": 3.5, "resetsAt": "2026-08-17T00:00:00Z"],
            monthly: ["status": "ok", "percent": 1, "resetsAt": "2026-09-13T06:06:01.287Z"]
        )))
        XCTAssertEqual(snapshot.app, .opencodeGo)
        XCTAssertNil(snapshot.planType)

        let rolling = try XCTUnwrap(snapshot.primaryLimit)
        XCTAssertEqual(rolling.id, "opencode-go-rolling")
        XCTAssertEqual(rolling.kind, .fiveHour)
        XCTAssertEqual(rolling.window.usedPercent, 4)
        XCTAssertEqual(rolling.window.remainingPercent, 96)
        XCTAssertEqual(rolling.window.windowSeconds, 18_000)
        XCTAssertEqual(try XCTUnwrap(rolling.window.resetsAt).timeIntervalSince1970, 1_786_638_458.287, accuracy: 0.001)

        let weekly = try XCTUnwrap(snapshot.secondaryLimit)
        XCTAssertEqual(weekly.id, "opencode-go-weekly")
        XCTAssertEqual(weekly.kind, .weekly)
        XCTAssertEqual(weekly.window.usedPercent, 3.5)
        XCTAssertNotNil(weekly.window.resetsAt, "不带毫秒的 ISO8601 也要能解析")

        XCTAssertEqual(snapshot.auxiliaryLimits.map(\.id), ["opencode-go-monthly"])
        XCTAssertEqual(snapshot.auxiliaryLimits.first?.kind, .unknown)
        XCTAssertEqual(snapshot.auxiliaryLimits.first?.displayName, "MONTHLY")
    }

    func testRateLimitedWindowIsFullyUsed() throws {
        let snapshot = try XCTUnwrap(OpenCodeGoQuotaClient.parse(root: usage(
            rolling: ["status": "rate-limited", "percent": 87],
            weekly: ["status": "rate-limited"],
            monthly: ["status": "ok", "percent": 20]
        )))
        XCTAssertEqual(snapshot.primaryLimit?.window.usedPercent, 100)
        XCTAssertEqual(snapshot.secondaryLimit?.window.usedPercent, 100, "rate-limited 即使缺 percent 也按用完处理")
        XCTAssertEqual(snapshot.auxiliaryLimits.first?.window.usedPercent, 20)
    }

    func testClampsAndSkipsInvalidWindows() throws {
        let snapshot = try XCTUnwrap(OpenCodeGoQuotaClient.parse(root: usage(
            rolling: ["status": "ok", "percent": 140],
            weekly: ["status": "ok", "percent": "not-a-number"],
            monthly: ["status": "ok", "percent": true]
        )))
        XCTAssertEqual(snapshot.primaryLimit?.window.usedPercent, 100)
        XCTAssertNil(snapshot.secondaryLimit, "无法解析的窗口不伪造 0%")
        XCTAssertTrue(snapshot.auxiliaryLimits.isEmpty, "布尔值不能当成百分比")

        let negative = try XCTUnwrap(OpenCodeGoQuotaClient.parse(root: usage(rolling: ["percent": -5])))
        XCTAssertEqual(negative.primaryLimit?.window.usedPercent, 0)
        XCTAssertNil(negative.primaryLimit?.window.resetsAt)
    }

    func testReturnsNilWhenNoWindowParses() {
        XCTAssertNil(OpenCodeGoQuotaClient.parse(root: [:]))
        XCTAssertNil(OpenCodeGoQuotaClient.parse(root: ["usage": "unexpected"]))
        XCTAssertNil(OpenCodeGoQuotaClient.parse(root: usage(rolling: ["status": "ok"])))
    }

    // MARK: - Go 模型与价格目录

    private let modelsFixture = """
    {
      "object": "list",
      "data": [
        {
          "id": "deepseek-v4.1-flash",
          "name": "DeepSeek V4.1 Flash 1017",
          "type": "chat",
          "canonical_id": "deepseek/deepseek-v4.1-flash-1017",
          "limit": { "context": 1000000, "output": 384000 },
          "cost": {
            "text": {
              "input": { "price": 0.15, "cache": { "read": 0.003 } },
              "output": { "price": 0.6 }
            },
            "multipliers": [ { "factor": 2 } ]
          },
          "go": { "monthly_usage": { "go": 100, "go-plus": 200, "go-teams": 105 }, "featured": true }
        },
        {
          "id": "jev-1.14",
          "name": "Jev 1.14",
          "type": "decision",
          "limit": { "context": 64000, "output": null },
          "cost": {
            "text": {
              "input": { "price": 0.042 },
              "output": { "price": 0 }
            }
          },
          "go": { "monthly_usage": { "go": 10, "go-plus": 40, "go-teams": 15 } }
        },
        {
          "id": "iceman-contributor-free",
          "name": "Iceman Contributor Free",
          "type": "chat",
          "cost": {
            "text": {
              "input": { "price": 0, "cache": { "read": 0 } },
              "output": { "price": 0 }
            }
          },
          "go": { "monthly_usage": { "go": 0, "go-plus": 0, "go-teams": 0 } }
        }
      ]
    }
    """

    func testModelsParseFullEntry() throws {
        let result = OpenCodeGoModelsClient.parse(data: Data(modelsFixture.utf8))
        let models = try XCTUnwrap(try? result.get())
        XCTAssertEqual(models.count, 3)

        let deepseek = try XCTUnwrap(models.first { $0.id == "deepseek-v4.1-flash" })
        XCTAssertEqual(deepseek.displayName, "DeepSeek V4.1 Flash 1017")
        XCTAssertEqual(deepseek.type, "chat")
        XCTAssertEqual(deepseek.inputPrice, 0.15)
        XCTAssertEqual(deepseek.outputPrice, 0.6)
        XCTAssertEqual(deepseek.cacheReadPrice, 0.003)
        XCTAssertEqual(deepseek.limit?.context, 1_000_000)
        XCTAssertEqual(deepseek.limit?.output, 384_000)
        XCTAssertEqual(deepseek.peakMultiplier, 2)
        XCTAssertEqual(deepseek.go?.featured, true)
    }

    func testModelsParseTolerantOfMissingFields() throws {
        let result = OpenCodeGoModelsClient.parse(data: Data(modelsFixture.utf8))
        let models = try XCTUnwrap(try? result.get())
        // cache.read 缺失只让该字段为 nil，模型本身保留。
        let jev = try XCTUnwrap(models.first { $0.id == "jev-1.14" })
        XCTAssertNil(jev.cacheReadPrice)
        XCTAssertEqual(jev.inputPrice, 0.042)
        XCTAssertEqual(jev.outputPrice, 0)
        // limit.output 为 JSON null 时不影响解析。
        XCTAssertNil(jev.limit?.output)
        XCTAssertEqual(jev.limit?.context, 64_000)
        // 免费模型保留，价格读作 0 而不是 nil（0 = 免费，nil = 未标注）。
        let free = try XCTUnwrap(models.first { $0.id == "iceman-contributor-free" })
        XCTAssertEqual(free.outputPrice, 0)
        XCTAssertEqual(free.cacheReadPrice, 0)
    }

    func testModelsTierAllowanceReadsHyphenatedKeys() throws {
        let result = OpenCodeGoModelsClient.parse(data: Data(modelsFixture.utf8))
        let models = try XCTUnwrap(try? result.get())
        let deepseek = try XCTUnwrap(models.first { $0.id == "deepseek-v4.1-flash" })

        XCTAssertEqual(OpenCodeGoTier.go.monthlyAllowance(deepseek), 100)
        XCTAssertEqual(OpenCodeGoTier.goPlus.monthlyAllowance(deepseek), 200)
        XCTAssertEqual(OpenCodeGoTier.goTeams.monthlyAllowance(deepseek), 105)
    }

    func testModelsDisplayNameFallsBackToID() throws {
        let json = """
        { "data": [ { "id": "bare-model" } ] }
        """
        let result = OpenCodeGoModelsClient.parse(data: Data(json.utf8))
        let models = try XCTUnwrap(try? result.get())
        XCTAssertEqual(models.count, 1)
        XCTAssertEqual(models[0].displayName, "bare-model")
        XCTAssertNil(models[0].outputPrice)
        XCTAssertNil(OpenCodeGoTier.go.monthlyAllowance(models[0]))
    }

    func testModelsParseRejectsEmptyOrInvalidPayload() {
        for payload in ["{}", "not json", #"{ "data": [] }"#, #"{ "data": [ { "id": "" } ] }"#] {
            switch OpenCodeGoModelsClient.parse(data: Data(payload.utf8)) {
            case .success(let models):
                XCTFail("expected failure for payload \(payload), got \(models.count) models")
            case .failure:
                break
            }
        }
    }

    func testModelsRefreshIntervalIsFiveHours() {
        XCTAssertEqual(OpenCodeGoModelsStore.refreshInterval, 5 * 3600)
    }

    // MARK: - 倍率调度算法

    /// 与 DeepSeek 官方文档一致：工作日 01–04 / 06–10 UTC，共 35 小时 / 168。
    private var weekdayPeakMultipliers: [OpenCodeGoModel.Cost.Multiplier] {
        func hour(_ gte: String?, _ lt: String?) -> OpenCodeGoModel.Cost.Multiplier.Clause {
            OpenCodeGoModel.Cost.Multiplier.Clause(
                utcDays: nil,
                utcHours: OpenCodeGoModel.Cost.Multiplier.HourCondition(gte: gte, lt: lt),
                any: nil,
                all: nil
            )
        }
        func window(_ start: String, _ end: String) -> OpenCodeGoModel.Cost.Multiplier.Clause {
            OpenCodeGoModel.Cost.Multiplier.Clause(
                utcDays: nil,
                utcHours: nil,
                any: nil,
                all: [hour(start, nil), hour(nil, end)]
            )
        }
        return [
            OpenCodeGoModel.Cost.Multiplier(
                factor: 2,
                when: OpenCodeGoModel.Cost.Multiplier.When(
                    utcDays: OpenCodeGoModel.Cost.Multiplier.DayCondition(
                        `in`: ["mon", "tue", "wed", "thu", "fri"]
                    ),
                    any: [window("01:00", "04:00"), window("06:00", "10:00")],
                    all: nil
                )
            )
        ]
    }

    func testMultiplierScheduleMatchesDeepSeekPeakHours() {
        // 5 天 × (3 + 4) 小时 = 35 槽，占 168 槽的 20.83%。
        XCTAssertEqual(
            OpenCodeGoMultiplierSchedule.peakShare(for: weekdayPeakMultipliers),
            35.0 / 168.0,
            accuracy: 0.0001
        )
    }

    func testMultiplierScheduleMaxFactor() {
        XCTAssertEqual(OpenCodeGoMultiplierSchedule.maxFactor(for: weekdayPeakMultipliers), 2)
        XCTAssertNil(OpenCodeGoMultiplierSchedule.maxFactor(for: nil))
        XCTAssertNil(OpenCodeGoMultiplierSchedule.maxFactor(for: []))
    }

    /// 有倍率的模型在详情里展示「高峰时段可得 1/N」；N 由数据驱动，不写死。
    func testMultiplierFactorScalesShortfall() {
        for factor in [2.0, 3.0, 5.0] {
            let model = Self.model(factor: factor)
            XCTAssertEqual(model.peakFactor, factor)
            // 红段占比 = 1 - 1/factor（×2 → 一半，×3 → 2/3）。
            XCTAssertEqual(1 - 1 / factor, 1 - 1 / model.peakFactor!, accuracy: 0.0001)
        }
    }

    func testMultiplierScheduleIgnoresInvalidRules() {
        XCTAssertEqual(OpenCodeGoMultiplierSchedule.peakShare(for: nil), 0)
        XCTAssertEqual(OpenCodeGoMultiplierSchedule.peakShare(for: []), 0)
        // factor 缺失 / 为 0 / 为负都不能产生高峰标记。
        let bogus = [
            OpenCodeGoModel.Cost.Multiplier(factor: nil, when: nil),
            OpenCodeGoModel.Cost.Multiplier(factor: 0, when: nil),
            OpenCodeGoModel.Cost.Multiplier(factor: -2, when: nil),
        ]
        XCTAssertEqual(OpenCodeGoMultiplierSchedule.peakShare(for: bogus), 0)
        XCTAssertNil(OpenCodeGoMultiplierSchedule.maxFactor(for: bogus))
    }

    /// 构造一个只有倍率的最小模型，用于验证倍率相关纯逻辑。
    private static func model(factor: Double) -> OpenCodeGoModel {
        let json = """
        {
          "data": [{
            "id": "probe",
            "type": "chat",
            "cost": {
              "text": { "input": { "price": 1 }, "output": { "price": 2 } },
              "multipliers": [{ "factor": \(factor) }]
            }
          }]
        }
        """
        let result = OpenCodeGoModelsClient.parse(data: Data(json.utf8))
        return (try? result.get())?.first ?? OpenCodeGoModel(
            id: "fallback", name: nil, type: "chat", canonicalId: nil,
            limit: nil, cost: nil, go: nil, family: nil, knowledge: nil,
            releaseDate: nil, lastUpdated: nil, description: nil, openWeights: nil
        )
    }

    // MARK: - 购买力（含高峰倍率）

    func testEffectivePricesUseOffPeakBaseline() throws {
        let result = OpenCodeGoModelsClient.parse(data: Data(modelsFixture.utf8))
        let models = try XCTUnwrap(try? result.get())
        let deepseek = try XCTUnwrap(models.first { $0.id == "deepseek-v4.1-flash" })

        // 排序与条形统一按低谷价：API 的 price 就是基准价，倍率只在高峰时段加成。
        // 因此有 ×2 的模型有效价仍等于 0.15 / 0.6，展示不随当前时间变化。
        XCTAssertEqual(deepseek.effectiveInputPrice, 0.15)
        XCTAssertEqual(deepseek.effectiveOutputPrice, 0.6)
        XCTAssertTrue(deepseek.hasPeakMultiplier)
        XCTAssertEqual(deepseek.peakFactor, 2)

        // 无倍率的模型有效价等于基础价。
        let jev = try XCTUnwrap(models.first { $0.id == "jev-1.14" })
        XCTAssertEqual(jev.effectiveInputPrice, 0.042)
        XCTAssertFalse(jev.hasPeakMultiplier)
    }

    func testIsFreeRequiresBothPricesZero() throws {
        let result = OpenCodeGoModelsClient.parse(data: Data(modelsFixture.utf8))
        let models = try XCTUnwrap(try? result.get())

        // iceman 输入输出都为 0 → 免费。
        XCTAssertTrue(try XCTUnwrap(models.first { $0.id == "iceman-contributor-free" }).isFree)

        // jev 输入 0.042、输出 0 → 不是免费（输出不单独收费，但输入要钱）。
        XCTAssertFalse(try XCTUnwrap(models.first { $0.id == "jev-1.14" }).isFree)

        // deepseek 两者都非 0 → 不是免费。
        XCTAssertFalse(try XCTUnwrap(models.first { $0.id == "deepseek-v4.1-flash" }).isFree)
    }

    func testPurchasingPowerSortsCheapestFirst() throws {
        let result = OpenCodeGoModelsClient.parse(data: Data(modelsFixture.utf8))
        let models = try XCTUnwrap(try? result.get())
        let rows = models.map { CatalogRowModel(go: $0, tier: .go) }
        let sorted = CatalogRanking.rows(models: rows, sort: .outputValue)

        // 输出口径：iceman 完全免费（+∞）最前；deepseek 输出价 $0.6/M 最贵，排最后。
        XCTAssertEqual(sorted.first?.displayName, "Iceman Contributor Free")
        XCTAssertEqual(sorted.last?.displayName, "DeepSeek V4.1 Flash 1017")
    }

    func testBlendedPurchasingPowerUsesWeightedPrice() throws {
        let result = OpenCodeGoModelsClient.parse(data: Data(modelsFixture.utf8))
        let models = try XCTUnwrap(try? result.get())
        let deepseek = try XCTUnwrap(models.first { $0.id == "deepseek-v4.1-flash" })

        // 低谷价 in 0.15 / out 0.6，按 75:25 加权 = 0.1125 + 0.15 = 0.2625。
        let blended = try XCTUnwrap(CatalogSort.blendedUnitPrice(input: 0.15, output: 0.6))
        XCTAssertEqual(blended, 0.2625, accuracy: 0.0001)

        let row = CatalogRowModel(go: deepseek, tier: .go)
        let power = try XCTUnwrap(CatalogSort.blendedValue.value(for: row))
        XCTAssertEqual(power, 1_000_000 / 0.2625, accuracy: 1)
    }

    func testBlendedIsDefaultFirstCase() {
        XCTAssertEqual(CatalogSort.allCases.first, .blendedValue)
    }

    func testSpecialModelsAreNotRanked() throws {
        let result = OpenCodeGoModelsClient.parse(data: Data(modelsFixture.utf8))
        let models = try XCTUnwrap(try? result.get())

        // 只有 chat 参与排名。
        XCTAssertTrue(try XCTUnwrap(models.first { $0.id == "deepseek-v4.1-flash" }).isRankedLLM)
        XCTAssertFalse(try XCTUnwrap(models.first { $0.id == "jev-1.14" }).isRankedLLM)
    }

    func testPurchasingPowerFallsBackToInputWhenOutputIsZero() throws {
        let result = OpenCodeGoModelsClient.parse(data: Data(modelsFixture.utf8))
        let models = try XCTUnwrap(try? result.get())
        let jev = try XCTUnwrap(models.first { $0.id == "jev-1.14" })

        // 输出价 0 时按输入价 0.042 计算购买力，而不是当成免费。
        let row = CatalogRowModel(go: jev, tier: .go)
        let power = try XCTUnwrap(CatalogSort.outputValue.value(for: row))
        XCTAssertTrue(power.isFinite, "输出不单独收费时不应返回 +∞")
        XCTAssertEqual(power, 1_000_000 / 0.042, accuracy: 1)
    }

    /// 输出价**缺失**（未标注）时不能回退按输入价算：否则同一行会一边显示
    /// `out —`、一边给出「输出每美元 1M token」，两个数字互相矛盾。
    /// 只有输出价明确为 0（不单独收输出费）才回退。
    func testOutputPowerIsUnrankedWhenOutputPriceIsMissing() {
        let missingOutput = Self.catalogRow(input: 1, output: nil)
        XCTAssertNil(CatalogSort.outputValue.value(for: missingOutput),
                     "未标注输出价时不应凭空给出输出购买力")

        let zeroOutput = Self.catalogRow(input: 1, output: 0)
        let power = CatalogSort.outputValue.value(for: zeroOutput)
        XCTAssertEqual(power, 1_000_000, "输出价明确为 0 时按输入价回退")

        let quoted = Self.catalogRow(input: 1, output: 4)
        XCTAssertEqual(CatalogSort.outputValue.value(for: quoted), 250_000,
                       "有输出报价时用自己的价格")
    }

    /// 综合口径同样不能在价格不完整时凭空造数：缺一边就是未知，不是免费。
    /// 输入 $0 / 输出未标注的模型曾算出综合价 0 → 购买力 `+∞` → 排最前并显示
    /// `free`，而 `isFree` 明明是 false。
    func testBlendedPriceRequiresBothQuotes() throws {
        XCTAssertNil(CatalogSort.blendedUnitPrice(input: 0, output: nil),
                     "输出未标注时不能假设免费")
        XCTAssertNil(CatalogSort.blendedUnitPrice(input: nil, output: 4),
                     "输入未标注时不能假设免费")
        XCTAssertNil(CatalogSort.blendedUnitPrice(input: nil, output: nil))

        // 不完整的价格对购买力为 nil：不排名，也不显示 free。
        let halfQuoted = Self.catalogRow(input: 0, output: nil)
        XCTAssertFalse(halfQuoted.isFree)
        XCTAssertNil(CatalogSort.blendedValue.value(for: halfQuoted),
                     "缺报价的行不应得到 +∞ 购买力")

        // 明确为 0 的那一边正常参与加权，不需要特判。
        XCTAssertEqual(
            try XCTUnwrap(CatalogSort.blendedUnitPrice(input: 2, output: 0)), 1.5, accuracy: 0.0001)
        XCTAssertEqual(
            try XCTUnwrap(CatalogSort.blendedUnitPrice(input: 0, output: 4)), 1.0, accuracy: 0.0001)
        XCTAssertEqual(
            try XCTUnwrap(CatalogSort.blendedUnitPrice(input: 2, output: 10)), 4.0, accuracy: 0.0001)
    }

    // MARK: - models.dev 展示目录

    /// 目录与计价共用同一次解码：`api.json` 里只切出白名单 provider，
    /// 已下线模型不进目录，类型缺失时按「有文本输出即 chat」归一。
    func testModelsDevCatalogExtractsProvidersAndSkipsDeprecated() throws {
        let json = """
        {
          "anthropic": {
            "name": "Anthropic",
            "models": {
              "claude-sonnet-5": {
                "name": "Claude Sonnet 5",
                "cost": {"input": 2, "output": 10, "cache_read": 0.2},
                "limit": {"context": 1000000, "output": 128000},
                "modalities": {"input": ["text"], "output": ["text"]},
                "release_date": "2026-06-29",
                "open_weights": false
              },
              "claude-old": {
                "name": "Claude Old",
                "status": "deprecated",
                "cost": {"input": 9, "output": 9},
                "modalities": {"input": ["text"], "output": ["text"]}
              }
            }
          },
          "openai": {
            "name": "OpenAI",
            "models": {
              "text-embedding-3-small": {
                "name": "text-embedding-3-small",
                "type": "embedding",
                "cost": {"input": 0.02, "output": 0},
                "limit": {"context": 8191, "output": 0},
                "modalities": {"input": ["text"], "output": ["text"]}
              }
            }
          },
          "google": {"name": "Google", "models": {"gemini-embedding-2": {"name": "Gemini Embedding 2", "type": "embedding", "cost": {"input": 0.1, "output": 0}, "modalities": {"input": ["text"], "output": ["text"]}}}},
          "commandcode": {"name": "CommandCode", "models": {"stealth/glyph-cluster:free": {"name": "Glyph Cluster", "cost": {"input": 0, "output": 0}, "modalities": {"input": ["text"], "output": ["text"]}}}},
          "reseller": {"name": "Reseller", "models": {"whatever": {"cost": {"input": 1, "output": 1}}}}
        }
        """

        let decoded = try ModelsDevPricingDecoder.decode(Data(json.utf8))
        XCTAssertEqual(Set(decoded.providerCatalogs.keys), ["anthropic", "openai", "google", "commandcode"])

        let anthropic = try XCTUnwrap(decoded.providerCatalogs["anthropic"])
        XCTAssertEqual(anthropic.name, "Anthropic")
        // deprecated 的 claude-old 不进目录。
        XCTAssertEqual(anthropic.models.map(\.id), ["claude-sonnet-5"])

        let sonnet = try XCTUnwrap(anthropic.models.first)
        XCTAssertEqual(sonnet.type, "chat")
        XCTAssertEqual(sonnet.inputPrice, 2)
        XCTAssertEqual(sonnet.outputPrice, 10)
        XCTAssertEqual(sonnet.cacheReadPrice, 0.2)
        XCTAssertEqual(sonnet.contextLimit, 1_000_000)
        XCTAssertEqual(sonnet.outputLimit, 128_000)
        XCTAssertEqual(sonnet.releaseDate, "2026-06-29")
        XCTAssertEqual(sonnet.openWeights, false)

        // 显式标注的 embedding 保持原类型，不会被当成 chat。
        XCTAssertEqual(decoded.providerCatalogs["openai"]?.models.first?.type, "embedding")
        // 未知 provider 不进入目录。
        XCTAssertNil(decoded.providerCatalogs["reseller"])
    }

    /// 目录行进入统一行模型后，只有 chat 参与排名，免费模型购买力为 +∞。
    func testModelsDevCatalogRowsNormalizeIntoCatalogRowModel() throws {
        let json = """
        {
          "anthropic": {"name": "Anthropic", "models": {
            "claude-sonnet-5": {"name": "Claude Sonnet 5", "cost": {"input": 2, "output": 10}, "modalities": {"input": ["text"], "output": ["text"]}}
          }},
          "openai": {"name": "OpenAI", "models": {}},
          "google": {"name": "Google", "models": {
            "gemma-free": {"name": "Gemma Free", "cost": {"input": 0, "output": 0}, "modalities": {"input": ["text"], "output": ["text"]}}
          }},
          "commandcode": {"name": "CommandCode", "models": {}}
        }
        """

        let decoded = try ModelsDevPricingDecoder.decode(Data(json.utf8))
        let sonnet = CatalogRowModel(dev: try XCTUnwrap(decoded.providerCatalogs["anthropic"]?.models.first))
        XCTAssertTrue(sonnet.isRankedLLM)
        XCTAssertFalse(sonnet.isFree)
        XCTAssertNil(sonnet.monthlyAllowance)
        // 输入 $2 / 输出 $10，按 75:25 加权 = 2 × 0.75 + 10 × 0.25 = $4/M，
        // 购买力 = 1,000,000 / 4 = 250,000。
        XCTAssertEqual(
            try XCTUnwrap(CatalogSort.blendedValue.value(for: sonnet)),
            1_000_000 / (2 * 0.75 + 10 * 0.25),
            accuracy: 1
        )

        let free = CatalogRowModel(dev: try XCTUnwrap(decoded.providerCatalogs["google"]?.models.first))
        XCTAssertTrue(free.isFree)
        XCTAssertEqual(CatalogSort.blendedValue.value(for: free), .infinity)

        // 月额度只属于 OpenCode Go：非 Go 数据源不提供该排序口径。
        XCTAssertFalse(ModelCatalogSource.anthropic.supportsTierAllowance)
        XCTAssertTrue(ModelCatalogSource.openCodeGo.supportsTierAllowance)
        XCTAssertEqual(ModelCatalogSource.commandcode.rawValue, "commandcode")
    }

    /// 缓存编解码策略必须成对：`save` 用 `.iso8601`，`load` 也必须是 `.iso8601`。
    /// 只用默认 decoder 会期望数字时间戳，把自己写出的缓存当成 miss，
    /// 表现是每次重启都重新联网、离线时页面为空。
    func testGoModelsCacheRoundTripsWithISO8601Dates() throws {
        let result = OpenCodeGoModelsClient.parse(data: Data(modelsFixture.utf8))
        let models = try XCTUnwrap(try? result.get())
        let fetchedAt = Date(timeIntervalSince1970: 1_800_000_000)

        let data = try OpenCodeGoModelsCache.encodeForTesting(models, fetchedAt: fetchedAt)
        let decoded = try XCTUnwrap(OpenCodeGoModelsCache.decodeForTesting(data))
        XCTAssertEqual(decoded.models.count, models.count)
        XCTAssertEqual(decoded.models.first { $0.id == "deepseek-v4.1-flash" }?.peakFactor, 2)
        // `.iso8601` 精确到秒，比较时容忍亚秒差。
        XCTAssertEqual(decoded.fetchedAt.timeIntervalSince1970,
                       fetchedAt.timeIntervalSince1970, accuracy: 1)

        // 用默认解码策略读同一份数据会因为 `fetchedAt` 是字符串而失败。
        // 这证明上面的往返确实覆盖了策略差异，而不是两边碰巧都能解。
        XCTAssertThrowsError(try JSONDecoder().decode(CacheDateProbe.self, from: data))

        // 版本不符按无缓存处理，避免旧结构混进新代码。
        XCTAssertNil(try OpenCodeGoModelsCache.decodeForTesting(Data(#"{"version":1,"fetchedAt":"2026-01-01T00:00:00Z","models":[]}"#.utf8)))
    }

    /// 只用于证明「默认策略解不了这份数据」的最小探针。
    private struct CacheDateProbe: Decodable {
        var version: Int
        var fetchedAt: Date
    }

    /// 只关心价格的目录行测试替身。
    private static func catalogRow(input: Double?, output: Double?) -> CatalogRowModel {
        CatalogRowModel(
            id: "test", rawID: "test", displayName: "Test", type: "chat",
            canonicalId: nil, inputPrice: input, outputPrice: output,
            cacheReadPrice: nil, peakFactor: nil, peakHoursShare: 0,
            contextLimit: nil, outputLimit: nil, family: nil, knowledge: nil,
            releaseDate: nil, lastUpdated: nil, description: nil,
            openWeights: nil, featured: nil, monthlyAllowance: nil
        )
    }

    // MARK: - Helpers



    private func usage(        rolling: [String: Any]? = nil,
        weekly: [String: Any]? = nil,
        monthly: [String: Any]? = nil
    ) -> [String: Any] {
        var usage: [String: Any] = [:]
        usage["rolling"] = rolling
        usage["weekly"] = weekly
        usage["monthly"] = monthly
        return ["usage": usage]
    }

    private func writeJSON(_ json: String, to relativePath: String) throws {
        let url = tempHome.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(json.utf8).write(to: url)
    }
}
