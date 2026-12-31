import XCTest
@testable import CCBar

/// 不读真实钥匙串、不使用真实账号、不调用 agy。覆盖 Antigravity 只读凭据识别与 `agy -p "/usage"` 解析链路。
final class AntigravityCredentialsTests: XCTestCase {
    private var home: URL!

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("ccbar-ag-auth-\(UUID())")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: home) }

    private func keychain(_ json: String) -> AntigravityCredentials.CLITokenLoad {
        AntigravityCredentials.parseKeychainToken(Data(("go-keyring-base64:" + Data(json.utf8).base64EncodedString()).utf8))
    }

    private func write(_ path: String, _ text: String) throws {
        let url = home.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    func testGUIKeychainOnlyIsDetectedWithoutAnyLegacyFileOrCLI() throws {
        let loaded = keychain(#"{"auth_method":"oauth-personal","token":{"access_token":"gui","refresh_token":"refresh","expiry":"2099-01-01T00:00:00.123456789Z"}}"#)
        let account = try XCTUnwrap(AntigravityCredentials.load(homeDirectory: home, keychainLoader: { loaded }))
        XCTAssertEqual(account.source, .keychain)
        XCTAssertEqual(account.accessToken, "gui")
        XCTAssertEqual(account.refreshToken, "refresh")
        XCTAssertFalse(AntigravityCredentials.isExpired(expiryDate: account.expiryDate))
        XCTAssertNotNil(account.credentialSignature)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: home.path).isEmpty)
    }

    func testCurrentGUIAccountWinsOverStaleLegacyFiles() throws {
        try write(".gemini/jetski-standalone-oauth-token", #"{"token":{"access_token":"old-user"}}"#)
        try write(".gemini/antigravity-cli/antigravity-oauth-token", #"{"access_token":"old-cli-user"}"#)
        let loaded = keychain(#"{"token":{"access_token":"current-gui-user"}}"#)
        let account = try AntigravityCredentials.load(homeDirectory: home, keychainLoader: { loaded })
        XCTAssertEqual(account?.accessToken, "current-gui-user")
    }

    func testDeniedOrMalformedKeychainDoesNotUseAnotherAccountsFile() throws {
        try write(".gemini/jetski-standalone-oauth-token", #"{"token":{"access_token":"old-user"}}"#)
        for loaded in [AntigravityCredentials.CLITokenLoad.unreadable(.transport("denied")), keychain("{}"), keychain("not json")] {
            XCTAssertThrowsError(try AntigravityCredentials.load(homeDirectory: home, keychainLoader: { loaded }))
        }
    }

    func testMissingKeychainRetainsLegacyCLITokenSupport() throws {
        try write(".gemini/antigravity-cli/antigravity-oauth-token", #"{"token":{"access_token":"cli","refresh_token":"r"}}"#)
        let account = try AntigravityCredentials.load(homeDirectory: home, keychainLoader: { .missing })
        XCTAssertEqual(account?.source, .cliToken)
        XCTAssertEqual(account?.accessToken, "cli")
    }

    func testRawCamelCaseKeychainAndRefreshOnlyCredentials() throws {
        let loaded = AntigravityCredentials.parseKeychainToken(Data(#"{"refreshToken":"r","expiresAt":1790000000000}"#.utf8))
        let account = try XCTUnwrap(AntigravityCredentials.load(homeDirectory: home, keychainLoader: { loaded }))
        XCTAssertNil(account.accessToken)
        XCTAssertEqual(account.refreshToken, "r")
        XCTAssertEqual(account.expiryDate?.timeIntervalSince1970, 1_790_000_000)
    }

    func testKeychainExtractsIdTokenEmailFallback() throws {
        let loaded = keychain(#"{"auth_method":"oauth-personal","id_token_email":"user@example.com","token":{"access_token":"gui","refresh_token":"refresh","expiry":"2099-01-01T00:00:00Z"}}"#)
        let account = try XCTUnwrap(AntigravityCredentials.load(homeDirectory: home, keychainLoader: { loaded }))
        XCTAssertEqual(account.email, "user@example.com")
    }

    func testLoadCLITokenReadsKeychainOnceAndFallsBackToLegacyFile() throws {
        var calls = 0
        let loaded = keychain(#"{"token":{"access_token":"valid","refresh_token":"r","expiry":"2099-01-01T00:00:00Z"}}"#)
        let result = AntigravityCredentials.loadCLIToken(homeDirectory: home) {
            calls += 1
            return loaded
        }
        XCTAssertEqual(calls, 1)
        guard case .found(let token) = result else { return XCTFail("expected found token") }
        XCTAssertTrue(token.isValid)

        try write(".gemini/antigravity-cli/antigravity-oauth-token", #"{"token":{"access_token":"legacy","expiry":"2000-01-01T00:00:00Z"}}"#)
        let fallback = AntigravityCredentials.loadCLIToken(homeDirectory: home) { .missing }
        guard case .found(let legacy) = fallback else { return XCTFail("expected fallback cli token") }
        XCTAssertEqual(legacy.source, .cliToken)
        XCTAssertFalse(legacy.isValid)
    }

    func testKeychainLookupPrefersUnifiedAccountAndFallsBackOnlyOnMissing() throws {
        var queriedAccounts: [String] = []
        let unified = keychain(#"{"auth_method":"oauth-personal","id_token_email":"u@example.com","unified":true,"writer_id":"w","token":{"access_token":"unified","refresh_token":"r","expiry":"2099-01-01T00:00:00Z"}}"#)
        let legacy = keychain(#"{"token":{"access_token":"legacy"}}"#)

        // 1. 优先命中 antigravity-unified，不再回读旧账户。
        let first = AntigravityCredentials.loadCLITokenFromKeychain { service, account in
            XCTAssertEqual(service, "gemini")
            queriedAccounts.append(account)
            return account == "antigravity-unified" ? unified : legacy
        }
        XCTAssertEqual(queriedAccounts, ["antigravity-unified"])
        guard case .found(let unifiedToken) = first else { return XCTFail("expected unified token") }
        XCTAssertEqual(unifiedToken.accessToken, "unified")
        XCTAssertEqual(unifiedToken.account.email, "u@example.com")

        // 2. antigravity-unified 存在但读取受拒/损坏时立即报错，不降级借用旧账户。
        queriedAccounts.removeAll()
        let denied = AntigravityCredentials.loadCLITokenFromKeychain { _, account in
            queriedAccounts.append(account)
            return account == "antigravity-unified" ? .unreadable(.transport("denied")) : legacy
        }
        XCTAssertEqual(queriedAccounts, ["antigravity-unified"])
        guard case .unreadable = denied else { return XCTFail("expected unreadable error") }

        // 3. 仅当 antigravity-unified 缺失时才兼容旧账户 antigravity。
        queriedAccounts.removeAll()
        let fallback = AntigravityCredentials.loadCLITokenFromKeychain { _, account in
            queriedAccounts.append(account)
            return account == "antigravity" ? legacy : .missing
        }
        XCTAssertEqual(queriedAccounts, ["antigravity-unified", "antigravity"])
        guard case .found(let legacyToken) = fallback else { return XCTFail("expected legacy token") }
        XCTAssertEqual(legacyToken.accessToken, "legacy")
    }

    func testCLIQueryDoesNotLockOutExpiredTokenOnTransientFailureAndRecoversOnForceRefresh() async throws {
        let suiteName = "ccbar-ag-cli-test-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let expiredWithRefresh = keychain(#"{"token":{"access_token":"old","refresh_token":"refresh","expiry":"2000-01-01T00:00:00Z"}}"#)
        let dummyExe = home.appendingPathComponent("agy")

        // 1. access_token 过期但有 refresh_token，若遇到超时等瞬断，应返回 .failure 并进入有限退避冷却而非判登出。
        let clock = MutableClock(Date(timeIntervalSince1970: 1_800_000_000))
        let timeoutQuery = AntigravityQuotaClient.CLIQuery(
            defaults: defaults,
            now: { clock.now },
            loadCLIToken: { expiredWithRefresh },
            cliExecutable: { dummyExe },
            proxyEnvironment: { [:] },
            runCLI: { _, _ in
                .init(data: nil, errorData: nil, exitStatus: 1, timedOut: true, drained: true)
            },
            loginStatus: { _, _ in .unknown }
        )
        let transient = await timeoutQuery.fetch(sessionKey: "s1", force: false)
        guard case .failure(.transport) = transient else {
            return XCTFail("expected transient transport failure, got \(transient)")
        }
        XCTAssertNil(defaults.string(forKey: "antigravityCLISignedOutTokenSignatureV1"))

        // 2. 确认过期凭据遇到明确登录失效会进入登出退避冷却，期间自动刷新跳过、手动 force 刷新可立刻恢复，
        //    且不向 UserDefaults 写入永久锁。
        let shouldSucceed = AtomicBox(false)
        let runCount = AtomicBox(0)
        let authQuery = AntigravityQuotaClient.CLIQuery(
            defaults: defaults,
            now: { clock.now },
            loadCLIToken: { expiredWithRefresh },
            cliExecutable: { dummyExe },
            proxyEnvironment: { [:] },
            runCLI: { _, _ in
                runCount.withLock { $0 += 1 }
                if !shouldSucceed.get() {
                    return .init(data: nil, errorData: Data("Not logged in.".utf8), exitStatus: 1, timedOut: false, drained: true)
                }
                let json = Data(#"{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"gemini-5h","name":"5H","window":"5h","remaining_fraction":0.9,"reset_time":"2099-01-01T00:00:00Z"}]}]}}}"#.utf8)
                return .init(data: json, errorData: nil, exitStatus: 0, timedOut: false, drained: true)
            },
            loginStatus: { _, _ in .unknown }
        )

        guard case .signedOut = await authQuery.fetch(sessionKey: "s1", force: false) else {
            return XCTFail("expected signedOut on auth failure")
        }
        XCTAssertEqual(runCount.get(), 1)
        XCTAssertNil(defaults.string(forKey: "antigravityCLISignedOutTokenSignatureV1"))

        shouldSucceed.set(true)
        // 退避冷却期内自动刷新跳过，避免重试风暴；手动 force 刷新可以立刻重检并恢复。
        guard case .signedOut = await authQuery.fetch(sessionKey: "s1", force: false) else {
            return XCTFail("expected auto refresh to back off during signedOut cooldown")
        }
        XCTAssertEqual(runCount.get(), 1)
        guard case .success(let snapshot) = await authQuery.fetch(sessionKey: "s1", force: true) else {
            return XCTFail("expected manual force refresh to recover")
        }
        XCTAssertEqual(runCount.get(), 2)
        XCTAssertEqual(snapshot.primaryWindow?.remainingPercent ?? 0, 90, accuracy: 0.01)
    }

    func testCLIQueryLocksSignedOutFromLoginStatusWithoutRunningUsage() async throws {
        let suiteName = "ccbar-ag-cli-status-test-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let usageRuns = AtomicBox(0)
        let statusRuns = AtomicBox(0)
        let clock = MutableClock(Date(timeIntervalSince1970: 1_800_000_000))
        let token = keychain(#"{"token":{"access_token":"a","refresh_token":"r","expiry":"2000-01-01T00:00:00Z"}}"#)
        let query = AntigravityQuotaClient.CLIQuery(
            defaults: defaults,
            now: { clock.now },
            loadCLIToken: { token },
            cliExecutable: { URL(fileURLWithPath: "/nonexistent/agy") },
            proxyEnvironment: { [:] },
            runCLI: { _, _ in
                usageRuns.withLock { $0 += 1 }
                return .init(data: nil, errorData: nil, exitStatus: 1, timedOut: false, drained: true)
            },
            loginStatus: { _, _ in
                statusRuns.withLock { $0 += 1 }
                return .signedOut
            }
        )

        guard case .signedOut = await query.fetch(sessionKey: "s", force: false) else {
            return XCTFail("expected signedOut from login status")
        }
        XCTAssertEqual(statusRuns.get(), 1)
        XCTAssertEqual(usageRuns.get(), 0)
        // 冷却期内自动刷新不再调用 login --status，也不持久化永久锁。
        guard case .signedOut = await query.fetch(sessionKey: "s", force: false) else {
            return XCTFail("expected signedOut backoff")
        }
        XCTAssertEqual(statusRuns.get(), 1)
        XCTAssertNil(defaults.string(forKey: "antigravityCLISignedOutTokenSignatureV1"))
    }

    func testCLIQueryTransientFailureAutoRecoversAfterBoundedBackoffWithUnchangedCredential() async throws {
        let suiteName = "ccbar-ag-cli-auto-recover-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let clock = MutableClock(Date(timeIntervalSince1970: 1_800_000_000))
        let validToken = keychain(#"{"token":{"access_token":"live","refresh_token":"r","expiry":"2099-01-01T00:00:00Z"}}"#)
        let outcome = AtomicBox<AntigravityQuotaClient.CLIRun>(
            .init(
                data: Data(#"{"status":"ERROR","error":{"message":"backend temporarily unavailable"}}"#.utf8),
                errorData: nil,
                exitStatus: 1,
                timedOut: false,
                drained: true
            )
        )
        let runs = AtomicBox(0)

        let query = AntigravityQuotaClient.CLIQuery(
            defaults: defaults,
            now: { clock.now },
            loadCLIToken: { validToken },
            cliExecutable: { URL(fileURLWithPath: "/nonexistent/agy") },
            proxyEnvironment: { [:] },
            runCLI: { _, _ in
                runs.withLock { $0 += 1 }
                return outcome.get()
            },
            loginStatus: { _, _ in .signedIn }
        )

        // 1. 首次遇到 status=ERROR exit 1：判为临时失败（不是 decode 也不是 signedOut），进入 2 分钟退避。
        guard case .failure(.transport) = await query.fetch(sessionKey: "s", force: false) else {
            return XCTFail("expected transient transport failure")
        }
        XCTAssertEqual(runs.get(), 1)

        // 2. 60 秒后仍在 2 分钟退避内：跳过 agy，避免重试风暴。
        clock.advance(by: 60)
        guard case .failure(.transport) = await query.fetch(sessionKey: "s", force: false) else {
            return XCTFail("expected cached transient failure during cooldown")
        }
        XCTAssertEqual(runs.get(), 1)

        // 3. 到达 2 分钟后服务端恢复，凭据完全未变：自动刷新自行恢复并取回 5h + 周额度。
        clock.advance(by: 60)
        outcome.set(.init(
            data: Data(#"{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"gemini-5h","name":"5H","window":"5h","remaining_fraction":0.74,"reset_time":"2099-01-01T00:00:00Z"},{"id":"gemini-weekly","name":"Weekly","window":"weekly","remaining_fraction":0.478,"reset_time":"2099-01-07T00:00:00Z"}]}]}}}"#.utf8),
            errorData: nil,
            exitStatus: 0,
            timedOut: false,
            drained: true
        ))
        guard case .success(let snapshot) = await query.fetch(sessionKey: "s", force: false) else {
            return XCTFail("expected automatic recovery after cooldown")
        }
        XCTAssertEqual(runs.get(), 2)
        XCTAssertEqual(snapshot.primaryWindow?.remainingPercent ?? 0, 74, accuracy: 0.01)
        XCTAssertEqual(snapshot.weeklyLimit?.window.remainingPercent ?? 0, 47.8, accuracy: 0.01)
    }

    func testCLIQueryValidTokenRequiresConfirmedAuthFailureAndStillAutoRecoversAfterBoundedBackoff() async throws {
        let suiteName = "ccbar-ag-cli-confirm-auth-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let clock = MutableClock(Date(timeIntervalSince1970: 1_800_000_000))
        let validToken = keychain(#"{"token":{"access_token":"live","refresh_token":"r","expiry":"2099-01-01T00:00:00Z"}}"#)
        let authFailing = AtomicBox(true)
        let runs = AtomicBox(0)

        let query = AntigravityQuotaClient.CLIQuery(
            defaults: defaults,
            now: { clock.now },
            loadCLIToken: { validToken },
            cliExecutable: { URL(fileURLWithPath: "/nonexistent/agy") },
            proxyEnvironment: { [:] },
            runCLI: { _, _ in
                runs.withLock { $0 += 1 }
                if authFailing.get() {
                    return .init(data: nil, errorData: Data("HTTP 401 UNAUTHENTICATED".utf8), exitStatus: 1, timedOut: false, drained: true)
                }
                let json = Data(#"{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"gemini-5h","name":"5H","window":"5h","remaining_fraction":0.8,"reset_time":"2099-01-01T00:00:00Z"}]}]}}}"#.utf8)
                return .init(data: json, errorData: nil, exitStatus: 0, timedOut: false, drained: true)
            },
            loginStatus: { _, _ in .unknown }
        )

        // 1. 有效未过期凭据首次遇到登录类报错：不立刻提示“重新登录”，先按临时失败短退避 2 分钟。
        guard case .failure(.transport) = await query.fetch(sessionKey: "s", force: false) else {
            return XCTFail("expected first auth glitch on valid token to stay transient")
        }
        XCTAssertEqual(runs.get(), 1)

        // 2. 2 分钟后再次连续登录失效：确认为真实 .signedOut，进入 15 分钟有限退避。
        clock.advance(by: 2 * 60)
        guard case .signedOut = await query.fetch(sessionKey: "s", force: false) else {
            return XCTFail("expected second consecutive auth failure to confirm signedOut")
        }
        XCTAssertEqual(runs.get(), 2)

        // 3. 15 分钟冷却内不重复拉起 agy。
        clock.advance(by: 10 * 60)
        guard case .signedOut = await query.fetch(sessionKey: "s", force: false) else {
            return XCTFail("expected signedOut during 15m backoff")
        }
        XCTAssertEqual(runs.get(), 2)

        // 4. 15 分钟到期后仍失败：保持 .signedOut 不来回抖动，退避升级到 30 分钟。
        clock.advance(by: 5 * 60)
        guard case .signedOut = await query.fetch(sessionKey: "s", force: false) else {
            return XCTFail("expected confirmed signedOut to stay signedOut on re-probe failure")
        }
        XCTAssertEqual(runs.get(), 3)

        clock.advance(by: 20 * 60)
        guard case .signedOut = await query.fetch(sessionKey: "s", force: false) else {
            return XCTFail("expected 30m signedOut backoff to hold")
        }
        XCTAssertEqual(runs.get(), 3)

        // 5. 30 分钟到期后远端恢复（凭据未变）：自动复探成功恢复，不永久锁死。
        authFailing.set(false)
        clock.advance(by: 10 * 60)
        guard case .success(let snapshot) = await query.fetch(sessionKey: "s", force: false) else {
            return XCTFail("expected auto-recovery after bounded signedOut backoff")
        }
        XCTAssertEqual(runs.get(), 4)
        XCTAssertEqual(snapshot.primaryWindow?.remainingPercent ?? 0, 80, accuracy: 0.01)
    }

    func testCLIQueryClearsLegacyPersistedLockOnRestartAndCredentialChangeResetsBackoff() async throws {
        let suiteName = "ccbar-ag-cli-restart-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let tokenA = keychain(#"{"token":{"access_token":"tok-a","refresh_token":"r-a","expiry":"2000-01-01T00:00:00Z"}}"#)
        let tokenB = keychain(#"{"token":{"access_token":"tok-b","refresh_token":"r-b","expiry":"2099-01-01T00:00:00Z"}}"#)
        guard case .found(let foundA) = tokenA else { return XCTFail("expected tokenA") }
        // 模拟从旧版本升级/重启时 UserDefaults 仍残存永久登出签名。
        defaults.set(foundA.signature, forKey: "antigravityCLISignedOutTokenSignatureV1")

        let currentToken = AtomicBox(tokenA)
        let shouldFailAuth = AtomicBox(false)
        let clock = MutableClock(Date(timeIntervalSince1970: 1_800_000_000))
        let runs = AtomicBox(0)

        let query = AntigravityQuotaClient.CLIQuery(
            defaults: defaults,
            now: { clock.now },
            loadCLIToken: { currentToken.get() },
            cliExecutable: { URL(fileURLWithPath: "/nonexistent/agy") },
            proxyEnvironment: { [:] },
            runCLI: { _, _ in
                runs.withLock { $0 += 1 }
                if shouldFailAuth.get() {
                    return .init(data: nil, errorData: Data("invalid_grant".utf8), exitStatus: 1, timedOut: false, drained: true)
                }
                let json = Data(#"{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"gemini-5h","name":"5H","window":"5h","remaining_fraction":0.88,"reset_time":"2099-01-01T00:00:00Z"}]}]}}}"#.utf8)
                return .init(data: json, errorData: nil, exitStatus: 0, timedOut: false, drained: true)
            },
            loginStatus: { _, _ in .unknown }
        )

        // 重启初始化即清理旧永久锁，自动刷新直接成功。
        XCTAssertNil(defaults.string(forKey: "antigravityCLISignedOutTokenSignatureV1"))
        guard case .success = await query.fetch(sessionKey: "s", force: false) else {
            return XCTFail("expected fresh instance after restart not to be locked out")
        }
        XCTAssertEqual(runs.get(), 1)

        // 进入 signedOut 15 分钟冷却后，用户重新登录导致凭据变化：无需等冷却结束即刻复探恢复。
        shouldFailAuth.set(true)
        guard case .signedOut = await query.fetch(sessionKey: "s", force: false) else {
            return XCTFail("expected signedOut")
        }
        XCTAssertEqual(runs.get(), 2)

        shouldFailAuth.set(false)
        currentToken.set(tokenB)
        guard case .success(let recovered) = await query.fetch(sessionKey: "s", force: false) else {
            return XCTFail("expected credential change to bypass signedOut cooldown immediately")
        }
        XCTAssertEqual(runs.get(), 3)
        XCTAssertEqual(recovered.primaryWindow?.remainingPercent ?? 0, 88, accuracy: 0.01)
    }

    func testCLIQueryWakeClearsTransientCooldownOnlyAndCoalescesConcurrentFetches() async throws {
        let suiteName = "ccbar-ag-cli-wake-conc-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let clock = MutableClock(Date(timeIntervalSince1970: 1_800_000_000))
        let validToken = keychain(#"{"token":{"access_token":"live","refresh_token":"r","expiry":"2099-01-01T00:00:00Z"}}"#)
        let runs = AtomicBox(0)
        let mode = AtomicBox<String>("network")
        let gate = DispatchSemaphore(value: 0)
        let entered = DispatchSemaphore(value: 0)

        let query = AntigravityQuotaClient.CLIQuery(
            defaults: defaults,
            now: { clock.now },
            loadCLIToken: { validToken },
            cliExecutable: { URL(fileURLWithPath: "/nonexistent/agy") },
            proxyEnvironment: { [:] },
            runCLI: { _, _ in
                runs.withLock { $0 += 1 }
                switch mode.get() {
                case "network":
                    return .init(data: nil, errorData: Data("dial tcp: connection refused".utf8), exitStatus: 1, timedOut: false, drained: true)
                case "rateLimit":
                    return .init(data: nil, errorData: Data("HTTP 429 RESOURCE_EXHAUSTED".utf8), exitStatus: 1, timedOut: false, drained: true)
                case "blockingSuccess":
                    entered.signal()
                    if runs.get() == 2 { _ = gate.wait(timeout: .now() + 5) }
                    let json = Data(#"{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"gemini-5h","name":"5H","window":"5h","remaining_fraction":0.66,"reset_time":"2099-01-01T00:00:00Z"}]}]}}}"#.utf8)
                    return .init(data: json, errorData: nil, exitStatus: 0, timedOut: false, drained: true)
                default:
                    let json = Data(#"{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"gemini-5h","name":"5H","window":"5h","remaining_fraction":0.66,"reset_time":"2099-01-01T00:00:00Z"}]}]}}}"#.utf8)
                    return .init(data: json, errorData: nil, exitStatus: 0, timedOut: false, drained: true)
                }
            },
            loginStatus: { _, _ in .signedIn }
        )

        // 1. 网络失败进入 2 分钟冷却；唤醒清临时冷却后立刻复试并单飞去重并发请求。
        guard case .failure(.network(.cannotConnect)) = await query.fetch(sessionKey: "s", force: false) else {
            return XCTFail("expected network cannotConnect failure")
        }
        XCTAssertEqual(runs.get(), 1)

        await query.clearTransientCooldownOnWake()
        mode.set("blockingSuccess")

        async let first = query.fetch(sessionKey: "s", force: false)
        // 等第一个请求进入 runCLI 后再发起并发手动刷新，验证合并到同一在途调用且不拉起第二个 agy 进程。
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .utility).async {
                _ = entered.wait(timeout: .now() + 5)
                continuation.resume()
            }
        }
        async let second = query.fetch(sessionKey: "s", force: true)
        async let other = query.fetch(sessionKey: "other", force: true)
        try await Task.sleep(nanoseconds: 50_000_000)
        gate.signal()

        let (r1, r2) = await (first, second)
        guard case .success(let s1) = r1, case .success(let s2) = r2 else {
            return XCTFail("expected both coalesced callers to succeed")
        }
        guard case .success = await other else { return XCTFail("new session must query independently") }
        XCTAssertEqual(runs.get(), 3, "only callers from the same session may share a result")
        XCTAssertEqual(s1.primaryWindow?.remainingPercent ?? 0, 66, accuracy: 0.01)
        XCTAssertEqual(s2.primaryWindow?.remainingPercent ?? 0, 66, accuracy: 0.01)

        // 2. 429 退避不会被唤醒解除。
        mode.set("rateLimit")
        guard case .failure(let err) = await query.fetch(sessionKey: "s", force: true), err.isRateLimited else {
            return XCTFail("expected 429 failure")
        }
        XCTAssertEqual(runs.get(), 4)
        await query.clearTransientCooldownOnWake()
        guard case .failure(let stillLimited) = await query.fetch(sessionKey: "s", force: false), stillLimited.isRateLimited else {
            return XCTFail("expected 429 backoff to remain active after wake")
        }
        XCTAssertEqual(runs.get(), 4)
    }

    func testLoginRateLimitStopsUsageUntilDeadlineEvenOnForce() async throws {
        let clock = MutableClock(Date(timeIntervalSince1970: 1_800_000_000))
        let suiteName = "ccbar-ag-login-limit-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let checks = AtomicBox(0)
        let token = AntigravityCredentials.CLIToken(
            accessToken: "live", expiryDate: clock.now.addingTimeInterval(660), signature: "a"
        )
        let query = AntigravityQuotaClient.CLIQuery(
            defaults: defaults,
            now: { clock.now },
            loadCLIToken: { .found(token) },
            cliExecutable: { URL(fileURLWithPath: "/nonexistent/agy") },
            proxyEnvironment: { [:] },
            runCLI: { _, _ in
                XCTFail("must not run usage after rate limit")
                return .init(data: nil, errorData: nil, exitStatus: 1, timedOut: false, drained: true)
            },
            loginStatus: { _, _ in
                checks.withLock { $0 += 1 }
                return .rateLimited
            }
        )
        for delay: TimeInterval in [0, 599, 1] {
            clock.advance(by: delay)
            await query.clearTransientCooldownOnWake()
            guard case .failure(let error) = await query.fetch(sessionKey: "s", force: true), error.isRateLimited else {
                return XCTFail("expected rate limit")
            }
            XCTAssertEqual(checks.get(), delay == 1 ? 2 : 1)
        }
        // 凭据仍有 60 秒有效期，不能提前判定过期。
        XCTAssertTrue(token.isValid(at: clock.now))
        clock.advance(by: 60)
        XCTAssertFalse(token.isValid(at: clock.now))
    }

    func testStructuredCodesAndIncompleteAuthOutput() {
        func evaluate(_ value: String, drained: Bool = true) -> Result<QuotaSnapshot, QuotaError> {
            AntigravityQuotaClient.evaluateCLIRun(.init(
                data: Data(value.utf8), errorData: nil, exitStatus: 1, timedOut: false, drained: drained
            ))
        }
        for json in [#"{"error":{"code":429,"status":"ERROR"}}"#, #"{"code":"429"}"#] {
            guard case .failure(let error) = evaluate(json), error.isRateLimited else {
                return XCTFail("missed structured rate limit")
            }
        }
        guard case .failure(.antigravitySignedOut) = evaluate(#"{"error":{"code":401}}"#),
              case .failure(.transport) = evaluate("Not logged in", drained: false),
              case .failure(.transport) = evaluate("HTTP 503 Please sign in"),
              case .failure(.transport) = evaluate("error code 40123"),
              case .failure(.transport) = evaluate("error code 42923")
        else { return XCTFail("misclassified CLI failure") }
    }

    func testCLIQueryMissingOrUnrefreshableExpiredTokenSignsOutWithoutRunningCLI() async throws {
        let suiteName = "ccbar-ag-cli-local-signout-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let runs = AtomicBox(0)
        let expiredNoRefresh = keychain(#"{"token":{"access_token":"old","expiry":"2000-01-01T00:00:00Z"}}"#)
        for load in [AntigravityCredentials.CLITokenLoad.missing, expiredNoRefresh] {
            let query = AntigravityQuotaClient.CLIQuery(
                defaults: defaults,
                loadCLIToken: { load },
                cliExecutable: { URL(fileURLWithPath: "/nonexistent/agy") },
                proxyEnvironment: { [:] },
                runCLI: { _, _ in
                    runs.withLock { $0 += 1 }
                    return .init(data: nil, errorData: nil, exitStatus: 0, timedOut: false, drained: true)
                },
                loginStatus: { _, _ in
                    runs.withLock { $0 += 1 }
                    return .signedIn
                }
            )
            guard case .signedOut = await query.fetch(sessionKey: "s", force: false) else {
                return XCTFail("expected signedOut for missing or unrefreshable expired token")
            }
        }
        XCTAssertEqual(runs.get(), 0)
    }

    func testEvaluateLoginStatusOnlyTreatsExplicitSignedOutExitOneAsSignedOut() {
        func run(_ exit: Int32?, _ stderr: String = "", stdout: String = "", timedOut: Bool = false, drained: Bool = true) -> AntigravityQuotaClient.CLIRun {
            .init(
                data: stdout.isEmpty ? nil : Data(stdout.utf8),
                errorData: stderr.isEmpty ? nil : Data(stderr.utf8),
                exitStatus: exit,
                timedOut: timedOut,
                drained: drained
            )
        }
        XCTAssertEqual(AntigravityQuotaClient.evaluateLoginStatus(run(0)), .signedIn)
        XCTAssertEqual(AntigravityQuotaClient.evaluateLoginStatus(run(1, "Not signed in.")), .signedOut)
        XCTAssertEqual(AntigravityQuotaClient.evaluateLoginStatus(run(1, stdout: "Status: Not logged in")), .signedOut)
        XCTAssertEqual(AntigravityQuotaClient.evaluateLoginStatus(run(1, "oauth2: invalid_grant")), .signedOut)
        // 旧版 agy 不认识该命令、沙箱启动失败、超时、空输出、网络/代理/钥匙串/5xx/HTML 拦截均不能判成未登录。
        XCTAssertEqual(AntigravityQuotaClient.evaluateLoginStatus(run(1, "")), .unknown)
        XCTAssertEqual(AntigravityQuotaClient.evaluateLoginStatus(run(1, "Not signed in.", drained: false)), .unknown)
        XCTAssertEqual(AntigravityQuotaClient.evaluateLoginStatus(run(1, "dial tcp: connection refused")), .unknown)
        XCTAssertEqual(AntigravityQuotaClient.evaluateLoginStatus(run(1, "keychain error: interaction is not allowed")), .unknown)
        XCTAssertEqual(AntigravityQuotaClient.evaluateLoginStatus(run(1, "HTTP 503 service unavailable")), .unknown)
        XCTAssertEqual(AntigravityQuotaClient.evaluateLoginStatus(run(1, "HTTP 429 rate limit exceeded")), .rateLimited)
        XCTAssertEqual(AntigravityQuotaClient.evaluateLoginStatus(run(1, "<html>Please sign in to corporate proxy</html>")), .unknown)
        XCTAssertEqual(AntigravityQuotaClient.evaluateLoginStatus(run(1, "Error: unknown command \"login\"")), .unknown)
        XCTAssertEqual(AntigravityQuotaClient.evaluateLoginStatus(run(2, "flag provided but not defined: -status")), .unknown)
        XCTAssertEqual(AntigravityQuotaClient.evaluateLoginStatus(run(71)), .unknown)
        XCTAssertEqual(AntigravityQuotaClient.evaluateLoginStatus(run(nil)), .unknown)
        XCTAssertEqual(AntigravityQuotaClient.evaluateLoginStatus(run(1, "Not signed in.", timedOut: true)), .unknown)
    }

    func testAgyAlwaysRunsInsideNoBrowserSandbox() {
        let agy = URL(fileURLWithPath: "/Users/test/.local/bin/agy")
        let invocation = AntigravityQuotaClient.sandboxedInvocation(executable: agy, arguments: ["login", "--status"])
        XCTAssertEqual(invocation.executable.path, "/usr/bin/sandbox-exec")
        XCTAssertEqual(invocation.arguments.first, "-p")
        XCTAssertEqual(Array(invocation.arguments.suffix(3)), [agy.path, "login", "--status"])
        let profile = AntigravityQuotaClient.noBrowserSandboxProfile
        XCTAssertTrue(profile.contains(#"(deny process-exec (literal "/usr/bin/open"))"#))
        XCTAssertTrue(profile.contains(#"(deny process-exec (literal "/usr/bin/osascript"))"#))
        XCTAssertTrue(profile.contains("(deny lsopen)"))
    }

    func testParseCLISupportsUsageAndQuotaCommandsAndArgonCarbonOrder() throws {
        for commandName in ["usage", "quota"] {
            let root: [String: Any] = [
                "status": "SUCCESS",
                "num_turns": 0,
                "command": [
                    "name": commandName,
                    "data": [
                        "groups": [
                            [
                                "name": "Gemini 4 Argon",
                                "buckets": [[
                                    "id": "gemini-argon-wtu-weekly",
                                    "name": "Gemini 4 Argon Weekly Limit",
                                    "window": "weekly",
                                    "remaining_fraction": 0.75,
                                    "reset_time": "2099-01-01T00:00:00Z",
                                ]],
                            ],
                            [
                                "name": "Gemini Models",
                                "buckets": [
                                    [
                                        "id": "gemini-weekly",
                                        "name": "Weekly Limit Remaining",
                                        "window": "weekly",
                                        "remaining_fraction": 0.85,
                                        "reset_time": "2099-01-01T00:00:00Z",
                                    ],
                                    [
                                        "id": "gemini-5h",
                                        "name": "Five Hour Limit Remaining",
                                        "window": "5h",
                                        "remaining_fraction": 0.9,
                                        "reset_time": "2099-01-01T00:00:00Z",
                                    ],
                                ],
                            ],
                            [
                                "name": "Claude and GPT models",
                                "buckets": [
                                    [
                                        "id": "3p-5h",
                                        "name": "Five Hour Limit Remaining",
                                        "window": "5h",
                                        "remaining_fraction": 0.6,
                                        "reset_time": "2099-01-01T00:00:00Z",
                                    ],
                                    [
                                        "id": "3p-weekly",
                                        "name": "Weekly Limit Remaining",
                                        "window": "weekly",
                                        "remaining_fraction": 0.7,
                                        "reset_time": "2099-01-01T00:00:00Z",
                                    ],
                                ],
                            ],
                        ],
                    ],
                ],
            ]
            let snapshot = try XCTUnwrap(AntigravityQuotaClient.parseCLI(root: root))
            XCTAssertEqual(snapshot.allLimits.map(\.id), [
                "gemini-5h", "gemini-weekly", "claude-5h", "claude-weekly", "gemini-argon-wtu-weekly",
            ])
            XCTAssertEqual(snapshot.primaryWindow?.remainingPercent ?? 0, 90, accuracy: 0.01)
            XCTAssertEqual(snapshot.auxiliaryLimits.last?.window.remainingPercent ?? 0, 75, accuracy: 0.01)
        }
    }

    func testEvaluateCLIRunHandlesRateLimitAuthNetworkErrorAndIncompleteOutput() throws {
        let rateLimitData = try JSONSerialization.data(withJSONObject: [
            "status": "ERROR",
            "response": "HTTP 429 RESOURCE_EXHAUSTED",
        ])
        let rateLimited = AntigravityQuotaClient.evaluateCLIRun(.init(
            data: rateLimitData, errorData: nil, exitStatus: 1, timedOut: false, drained: true
        ))
        guard case .failure(let rateErr) = rateLimited, rateErr.isRateLimited else {
            return XCTFail("expected rate limit failure")
        }

        let authErr = AntigravityQuotaClient.evaluateCLIRun(.init(
            data: nil, errorData: Data("Not logged in. Please sign in again.".utf8), exitStatus: 1, timedOut: false, drained: true
        ))
        guard case .failure(.antigravitySignedOut) = authErr else {
            return XCTFail("expected antigravitySignedOut")
        }

        // JSON status=ERROR exit 1 不应被误归为 decode("返回的数据无法识别")。
        let backendErrData = try JSONSerialization.data(withJSONObject: [
            "status": "ERROR",
            "error": ["message": "quota service temporarily unavailable (trace 1740199)"],
        ])
        let backendErr = AntigravityQuotaClient.evaluateCLIRun(.init(
            data: backendErrData, errorData: nil, exitStatus: 1, timedOut: false, drained: true
        ))
        guard case .failure(.transport) = backendErr else {
            return XCTFail("expected transport error rather than decode or false 401 match, got \(backendErr)")
        }

        // JSON / stderr 中的网络与代理错误应归为 .network，而非 .decode 或 .antigravitySignedOut。
        let netErrData = try JSONSerialization.data(withJSONObject: [
            "status": "ERROR",
            "error": ["message": "Post https://example.invalid: dial tcp 127.0.0.1:7890: connect: connection refused"],
        ])
        let netErr = AntigravityQuotaClient.evaluateCLIRun(.init(
            data: netErrData, errorData: nil, exitStatus: 1, timedOut: false, drained: true
        ))
        guard case .failure(.network(.cannotConnect)) = netErr else {
            return XCTFail("expected network cannotConnect, got \(netErr)")
        }

        let timeoutNet = AntigravityQuotaClient.evaluateCLIRun(.init(
            data: nil, errorData: Data("context deadline exceeded".utf8), exitStatus: 1, timedOut: false, drained: true
        ))
        guard case .failure(.network(.timedOut)) = timeoutNet else {
            return XCTFail("expected network timedOut, got \(timeoutNet)")
        }

        let tlsNet = AntigravityQuotaClient.evaluateCLIRun(.init(
            data: nil, errorData: Data("x509: certificate signed by unknown authority".utf8), exitStatus: 1, timedOut: false, drained: true
        ))
        guard case .failure(.network(.tls)) = tlsNet else {
            return XCTFail("expected network tls, got \(tlsNet)")
        }

        // 代理 / 门户返回的 HTML 含 401 / sign in 不能误判为 Antigravity 已登出。
        let proxyHTML = AntigravityQuotaClient.evaluateCLIRun(.init(
            data: nil, errorData: Data("<html><title>401 Unauthorized - Please sign in</title></html>".utf8), exitStatus: 1, timedOut: false, drained: true
        ))
        guard case .failure(.transport) = proxyHTML else {
            return XCTFail("expected HTML proxy error not to trigger signedOut, got \(proxyHTML)")
        }

        // 真正 status=SUCCESS 且正常退出但缺少可识别结构时，才归类为 .decode。
        let unknownSuccessSchema = try JSONSerialization.data(withJSONObject: [
            "status": "SUCCESS",
            "command": ["name": "usage", "data": ["groups": []]],
        ])
        let decodeErr = AntigravityQuotaClient.evaluateCLIRun(.init(
            data: unknownSuccessSchema, errorData: nil, exitStatus: 0, timedOut: false, drained: true
        ))
        guard case .failure(.decode) = decodeErr else {
            return XCTFail("expected decode error for clean exit 0 SUCCESS with empty groups, got \(decodeErr)")
        }

        let truncated = AntigravityQuotaClient.evaluateCLIRun(.init(
            data: Data("{\"status\":\"SUCCESS\"".utf8), errorData: nil, exitStatus: 0, timedOut: true, drained: true
        ))
        guard case .failure(.transport) = truncated else {
            return XCTFail("expected transport error for truncated JSON")
        }
    }

    nonisolated private final class MutableClock: @unchecked Sendable {
        private let lock = NSLock()
        private var current: Date
        init(_ initial: Date) { self.current = initial }
        var now: Date { lock.withLock { current } }
        func advance(by seconds: TimeInterval) { lock.withLock { current = current.addingTimeInterval(seconds) } }
    }

    nonisolated private final class AtomicBox<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var value: T
        init(_ initial: T) { self.value = initial }
        func get() -> T { lock.withLock { value } }
        func set(_ next: T) { lock.withLock { value = next } }
        func withLock<R>(_ body: (inout T) -> R) -> R { lock.withLock { body(&value) } }
    }

    func testCLIExecutableDiscoveryChecksPathAndFallbackLocations() {
        let foundInHome = AntigravityQuotaClient.cliExecutable(
            environment: ["PATH": "/usr/bin:/bin"],
            homeDirectory: home,
            isExecutable: { $0 == home.appendingPathComponent(".local/bin/agy").path }
        )
        XCTAssertEqual(foundInHome, home.appendingPathComponent(".local/bin/agy"))

        let missing = AntigravityQuotaClient.cliExecutable(
            environment: ["PATH": "/usr/bin:/bin"],
            homeDirectory: home,
            isExecutable: { _ in false }
        )
        XCTAssertNil(missing)
    }

    func testSandboxedMockCLIEndToEndTransientErrorThenAutoRecovery() async throws {
        guard FileManager.default.isExecutableFile(atPath: AntigravityQuotaClient.sandboxExecutable.path) else {
            throw XCTSkip("sandbox-exec unavailable")
        }
        let suiteName = "ccbar-ag-cli-sandbox-e2e-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let stateFile = home.appendingPathComponent("mock-agy-mode")
        let mockCLI = home.appendingPathComponent("mock-agy.sh")
        let script = """
        #!/bin/sh
        mode=$(cat "\(stateFile.path)" 2>/dev/null || echo "fail")
        if [ "$1" = "login" ] && [ "$2" = "--status" ]; then
            if [ "$mode" = "fail" ]; then
                echo "dial tcp 127.0.0.1:7890: connect: connection refused" >&2
                exit 1
            fi
            exit 0
        fi
        if [ "$mode" = "fail" ]; then
            echo '{"status":"ERROR","error":{"message":"quota service temporarily unavailable"}}'
            exit 1
        fi
        echo '{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"gemini-5h","name":"Five Hour Limit Remaining","window":"5h","remaining_fraction":0.74,"reset_time":"2099-01-01T00:00:00Z"},{"id":"gemini-weekly","name":"Weekly Limit Remaining","window":"weekly","remaining_fraction":0.478,"reset_time":"2099-01-07T00:00:00Z"}]}]}}}'
        exit 0
        """
        try Data(script.utf8).write(to: mockCLI)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockCLI.path)
        try Data("fail".utf8).write(to: stateFile)

        let clock = MutableClock(Date(timeIntervalSince1970: 1_800_000_000))
        let validToken = keychain(#"{"token":{"access_token":"live","refresh_token":"r","expiry":"2099-01-01T00:00:00Z"}}"#)
        // 使用真实默认 runCLI / loginStatus（走 /usr/bin/sandbox-exec），仅指向临时目录中的 mock 脚本。
        let query = AntigravityQuotaClient.CLIQuery(
            defaults: defaults,
            now: { clock.now },
            loadCLIToken: { validToken },
            cliExecutable: { mockCLI },
            proxyEnvironment: { ["PATH": "/usr/bin:/bin"] }
        )

        // 1. login --status 网络报错 exit 1 + /usage JSON ERROR exit 1：不误锁 signedOut，不误归 decode。
        guard case .failure(.transport) = await query.fetch(sessionKey: "e2e", force: false) else {
            return XCTFail("expected transient transport failure through real sandbox-exec")
        }
        XCTAssertNil(defaults.string(forKey: "antigravityCLISignedOutTokenSignatureV1"))

        // 2. 2 分钟后模拟服务恢复（凭据未变），自动刷新自行取回 5h 与周额度。
        try Data("ok".utf8).write(to: stateFile)
        clock.advance(by: 2 * 60)
        guard case .success(let snapshot) = await query.fetch(sessionKey: "e2e", force: false) else {
            return XCTFail("expected sandboxed mock CLI to auto-recover after backoff")
        }
        XCTAssertEqual(snapshot.primaryWindow?.remainingPercent ?? 0, 74, accuracy: 0.01)
        XCTAssertEqual(snapshot.weeklyLimit?.window.remainingPercent ?? 0, 47.8, accuracy: 0.01)
    }

    func testUnbridgedNSURLErrorCannotConnectMapsToCannotConnect() {
        let rawError = NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotConnectToHost)
        guard case .network(.cannotConnect) = QuotaError.from(transport: rawError) else {
            return XCTFail("expected .network(.cannotConnect)")
        }
    }
}
