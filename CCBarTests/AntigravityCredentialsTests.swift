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

        // 1. access_token 过期但有 refresh_token，若遇到超时等瞬断，应返回 .failure 并进入冷却而非写死 signedOut。
        let timeoutQuery = AntigravityQuotaClient.CLIQuery(
            defaults: defaults,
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

        // 2. 确认明确登录失效才会写入 signedOut 锁，且手动 force 刷新可绕过锁重检并在成功后清除锁。
        nonisolated final class Flag: @unchecked Sendable {
            private let lock = NSLock()
            private var value = false
            func get() -> Bool { lock.withLock { value } }
            func set(_ next: Bool) { lock.withLock { value = next } }
        }
        let shouldSucceed = Flag()
        let authQuery = AntigravityQuotaClient.CLIQuery(
            defaults: defaults,
            loadCLIToken: { expiredWithRefresh },
            cliExecutable: { dummyExe },
            proxyEnvironment: { [:] },
            runCLI: { _, _ in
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
        XCTAssertNotNil(defaults.string(forKey: "antigravityCLISignedOutTokenSignatureV1"))

        shouldSucceed.set(true)
        // 自动刷新继续跳过，避免弹登录页；手动 force 刷新可以重检并解除锁定。
        guard case .signedOut = await authQuery.fetch(sessionKey: "s1", force: false) else {
            return XCTFail("expected auto refresh to stay skipped while signedOutSignature matches")
        }
        guard case .success(let snapshot) = await authQuery.fetch(sessionKey: "s1", force: true) else {
            return XCTFail("expected manual force refresh to recover")
        }
        XCTAssertEqual(snapshot.primaryWindow?.remainingPercent ?? 0, 90, accuracy: 0.01)
        XCTAssertNil(defaults.string(forKey: "antigravityCLISignedOutTokenSignatureV1"))
    }

    func testCLIQueryLocksSignedOutFromLoginStatusWithoutRunningUsage() async throws {
        let suiteName = "ccbar-ag-cli-status-test-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        nonisolated final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func increment() { lock.withLock { value += 1 } }
            func get() -> Int { lock.withLock { value } }
        }
        let usageRuns = Counter()
        let token = keychain(#"{"token":{"access_token":"a","refresh_token":"r","expiry":"2000-01-01T00:00:00Z"}}"#)
        let query = AntigravityQuotaClient.CLIQuery(
            defaults: defaults,
            loadCLIToken: { token },
            cliExecutable: { URL(fileURLWithPath: "/nonexistent/agy") },
            proxyEnvironment: { [:] },
            runCLI: { _, _ in
                usageRuns.increment()
                return .init(data: nil, errorData: nil, exitStatus: 1, timedOut: false, drained: true)
            },
            loginStatus: { _, _ in .signedOut }
        )

        guard case .signedOut = await query.fetch(sessionKey: "s", force: false) else {
            return XCTFail("expected signedOut from login status")
        }
        XCTAssertEqual(usageRuns.get(), 0)
        XCTAssertNotNil(defaults.string(forKey: "antigravityCLISignedOutTokenSignatureV1"))
    }

    func testEvaluateLoginStatusOnlyTreatsPlainExitOneAsSignedOut() {
        func run(_ exit: Int32?, _ stderr: String = "", timedOut: Bool = false) -> AntigravityQuotaClient.CLIRun {
            .init(data: nil, errorData: Data(stderr.utf8), exitStatus: exit, timedOut: timedOut, drained: true)
        }
        XCTAssertEqual(AntigravityQuotaClient.evaluateLoginStatus(run(0)), .signedIn)
        XCTAssertEqual(AntigravityQuotaClient.evaluateLoginStatus(run(1, "Not signed in.")), .signedOut)
        // 旧版 agy 不认识该命令、沙箱启动失败、超时都不能判成未登录。
        XCTAssertEqual(AntigravityQuotaClient.evaluateLoginStatus(run(1, "Error: unknown command \"login\"")), .unknown)
        XCTAssertEqual(AntigravityQuotaClient.evaluateLoginStatus(run(2, "flag provided but not defined: -status")), .unknown)
        XCTAssertEqual(AntigravityQuotaClient.evaluateLoginStatus(run(71)), .unknown)
        XCTAssertEqual(AntigravityQuotaClient.evaluateLoginStatus(run(nil)), .unknown)
        XCTAssertEqual(AntigravityQuotaClient.evaluateLoginStatus(run(1, timedOut: true)), .unknown)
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

    func testEvaluateCLIRunHandlesRateLimitAuthAndIncompleteOutput() throws {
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

        let truncated = AntigravityQuotaClient.evaluateCLIRun(.init(
            data: Data("{\"status\":\"SUCCESS\"".utf8), errorData: nil, exitStatus: 0, timedOut: true, drained: true
        ))
        guard case .failure(.transport) = truncated else {
            return XCTFail("expected transport error for truncated JSON")
        }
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

    func testUnbridgedNSURLErrorCannotConnectMapsToCannotConnect() {
        let rawError = NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotConnectToHost)
        guard case .network(.cannotConnect) = QuotaError.from(transport: rawError) else {
            return XCTFail("expected .network(.cannotConnect)")
        }
    }
}
