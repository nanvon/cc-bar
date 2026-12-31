import Darwin
import Foundation

/// Antigravity 额度客户端：仅通过官方 `agy` CLI（`agy -p "/usage" --output-format json`）获取额度。
///
/// cc-bar 不提取 client secret、不自行刷新 Google OAuth 令牌，也不直连 Google Cloud Code 接口，
/// 仅由官方签名二进制发起查询并在低频策略下解析其结构化输出；未安装 `agy` 时只保留本地对话与用量统计。
nonisolated enum AntigravityQuotaClient {
    /// 解析结果，保留 `Fetched` 结构供本地单测及快照构建复用。
    struct Fetched: Sendable {
        var snapshot: QuotaSnapshot
        var account: AntigravityAccount
    }

    enum CLIResult: Sendable {
        case success(QuotaSnapshot)
        case failure(QuotaError)
        /// agy 的登录态失效或缺失，需要用户在终端运行 agy 重新登录。此时不调用 agy。
        case signedOut
        /// 本机未检测到官方 agy CLI（仅安装桌面端 / IDE 时不提供在线额度查询）。
        case cliMissing
    }

    struct CLIRun: Sendable {
        /// nil 表示进程没启动，或 stdout 读不出来（超过 1 MiB / 读取失败）。
        var data: Data?
        /// stderr 摘要（最多 64 KiB），仅用于识别 429 或登录失效错误。
        var errorData: Data?
        /// nil 表示没能确认进程已经退出。
        var exitStatus: Int32?
        var timedOut: Bool
        /// 读取线程是否在超时内排空；false 时 `data` 可能不完整。
        var drained: Bool
    }

    /// `agy login --status` 的结论。只有明确未登录才算 `.signedOut`；旧版 agy 不支持该命令、超时等都算 `.unknown`。
    enum CLILoginStatus: Sendable, Equatable {
        case signedIn
        case rateLimited
        case signedOut
        case unknown
    }

    /// 启动 agy 的沙箱：禁止它及其子进程执行 `open` / `osascript`，也禁止经 LaunchServices 打开 URL 或 App。
    /// agy 登录失效时会自己拉起浏览器登录页（不看 `BROWSER`），cc-bar 不允许出现这种行为。
    static let sandboxExecutable = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
    static let noBrowserSandboxProfile = """
        (version 1)
        (allow default)
        (deny process-exec (literal "/usr/bin/open"))
        (deny process-exec (literal "/usr/bin/osascript"))
        (deny lsopen)
        """

    /// 所有 agy 调用都经沙箱启动，返回实际要执行的程序与参数。
    static func sandboxedInvocation(executable: URL, arguments: [String]) -> (executable: URL, arguments: [String]) {
        (sandboxExecutable, ["-p", noBrowserSandboxProfile, executable.path] + arguments)
    }

    static func isCLIAvailable() -> Bool {
        cliExecutable() != nil
    }

    static func fetchCLIQuota(sessionKey: String, force: Bool = false) async -> CLIResult {
        await CLIQuery.shared.fetch(sessionKey: sessionKey, force: force)
    }

    static func clearTransientCooldownOnWake() async {
        await CLIQuery.shared.clearTransientCooldownOnWake()
    }

    // MARK: - CLI 查询（仅调用官方 agy）

    actor CLIQuery {
        static let shared = CLIQuery()
        private static let legacySignedOutDefaultsKey = "antigravityCLISignedOutTokenSignatureV1"
        private static let rateLimitCooldown: TimeInterval = 10 * 60

        private var trackedSignature: String?
        private var transientFailureCount: Int = 0
        private var transientRetryAfter: Date?
        private var lastError: QuotaError = .transport("Antigravity CLI quota unavailable")

        /// 有效未过期凭据首次遇到登录类错误时先记待确认，连续两次才升级为明确已登出，避免单次瞬断误报。
        private var unconfirmedAuthFailureSignature: String?
        /// 确认登录失效后仅进入有限退避冷却（15/30/60 分钟），不持久化永久锁死；凭据变化或手动刷新立即重检。
        private var signedOutSignature: String?
        private var signedOutConfirmCount: Int = 0
        private var signedOutRetryAfter: Date?

        /// 单飞任务：防止 actor 重入期间并发拉起多个 `agy` 子进程。
        private var inFlight: (key: String, task: Task<CLIResult, Never>)?

        private let defaults: UserDefaults
        private let nowHandler: @Sendable () -> Date
        private let loadCLITokenHandler: @Sendable () async -> AntigravityCredentials.CLITokenLoad
        private let cliExecutableHandler: @Sendable () -> URL?
        private let proxyEnvironmentHandler: @Sendable () -> [String: String]?
        private let runCLIHandler: @Sendable (URL, [String: String]) -> CLIRun
        private let loginStatusHandler: @Sendable (URL, [String: String]) -> CLILoginStatus

        init(
            defaults: UserDefaults = .standard,
            now: @escaping @Sendable () -> Date = { Date() },
            loadCLIToken: @escaping @Sendable () async -> AntigravityCredentials.CLITokenLoad = {
                await Task.detached(priority: .utility) { AntigravityCredentials.loadCLIToken() }.value
            },
            cliExecutable: @escaping @Sendable () -> URL? = { AntigravityQuotaClient.cliExecutable() },
            proxyEnvironment: @escaping @Sendable () -> [String: String]? = {
                NetworkProxy.subprocessEnvironment(base: ProcessInfo.processInfo.environment)
            },
            runCLI: @escaping @Sendable (URL, [String: String]) -> CLIRun = { executable, environment in
                AntigravityQuotaClient.runCLI(executable: executable, environment: environment)
            },
            loginStatus: @escaping @Sendable (URL, [String: String]) -> CLILoginStatus = { executable, environment in
                AntigravityQuotaClient.checkLoginStatus(executable: executable, environment: environment)
            }
        ) {
            self.defaults = defaults
            self.nowHandler = now
            // 清理旧版本遗留的永久登出锁，避免升级或重启后凭据有效仍被永久跳过。
            defaults.removeObject(forKey: Self.legacySignedOutDefaultsKey)
            self.loadCLITokenHandler = loadCLIToken
            self.cliExecutableHandler = cliExecutable
            self.proxyEnvironmentHandler = proxyEnvironment
            self.runCLIHandler = runCLI
            self.loginStatusHandler = loginStatus
        }

        func clearTransientCooldownOnWake() {
            if !lastError.isRateLimited {
                transientRetryAfter = nil
            }
        }

        func fetch(sessionKey: String, force: Bool) async -> CLIResult {
            // 同一登录共享包括钥匙串读取在内的整次查询。切换登录时等旧任务结束，绝不借用其结果。
            while let existing = inFlight {
                if existing.key == sessionKey { return await existing.task.value }
                _ = await existing.task.value
            }
            let task = Task<CLIResult, Never> {
                defer { self.inFlight = nil }
                return await self.query(force: force)
            }
            inFlight = (sessionKey, task)
            return await task.value
        }

        private func query(force: Bool) async -> CLIResult {
            // 429 是服务级退避，手动刷新、唤醒和凭据变化都不能绕过。
            if lastError.isRateLimited, let until = transientRetryAfter, nowHandler() < until {
                return .failure(lastError)
            }
            guard let executable = cliExecutableHandler() else {
                return .cliMissing
            }
            // 代理配置不可用时不让 agy 绕开代理直连。
            guard let environment = proxyEnvironmentHandler() else {
                return .failure(.network(.proxyUnavailable))
            }
            // 仅在存在钥匙串 / CLI 登录态时调用 agy，防止未登录时白跑子进程。
            let token: AntigravityCredentials.CLIToken
            switch await loadCLITokenHandler() {
            case .found(let found):
                token = found
            case .missing:
                resetState()
                trackedSignature = nil
                return .signedOut
            case .unreadable(let error):
                let now = nowHandler()
                if !force, let retryAfter = transientRetryAfter, now < retryAfter {
                    return .failure(lastError)
                }
                recordTransientFailure(error, now: now, detail: "keychain read failed")
                return .failure(error)
            }

            let now = nowHandler()
            if trackedSignature != token.signature {
                trackedSignature = token.signature
                resetState()
            }

            if token.refreshToken == nil, !token.isValid(at: now) {
                return .signedOut
            }

            if !force {
                if signedOutSignature == token.signature,
                   let retryAfter = signedOutRetryAfter,
                   now < retryAfter
                {
                    return .signedOut
                }
                if let retryAfter = transientRetryAfter, now < retryAfter {
                    return .failure(lastError)
                }
            }

            return await executeSandboxedQuery(executable: executable, environment: environment, token: token)
        }

        private func executeSandboxedQuery(
            executable: URL,
            environment: [String: String],
            token: AntigravityCredentials.CLIToken
        ) async -> CLIResult {
            // 先用 `agy login --status` 确认登录态；明确未登录就不再跑 `/usage`。
            let statusHandler = loginStatusHandler
            let status = await Task.detached(priority: .utility) {
                statusHandler(executable, environment)
            }.value
            if status == .rateLimited {
                let error = QuotaError.http(429, "Antigravity CLI login status is rate limited")
                recordTransientFailure(error, now: nowHandler())
                return .failure(error)
            }
            if status == .signedOut {
                return handleAuthFailure(
                    token: token,
                    now: nowHandler(),
                    detail: "login --status reported signed out"
                )
            }

            let handler = runCLIHandler
            let run = await Task.detached(priority: .utility) {
                handler(executable, environment)
            }.value
            let completedAt = nowHandler()
            let result = AntigravityQuotaClient.evaluateCLIRun(run, fetchedAt: completedAt)
            switch result {
            case .success(let snapshot):
                resetState()
                defaults.removeObject(forKey: Self.legacySignedOutDefaultsKey)
                return .success(snapshot)
            case .failure(let error):
                if case .antigravitySignedOut = error {
                    return handleAuthFailure(
                        token: token,
                        now: completedAt,
                        detail: AntigravityQuotaClient.describe(run)
                    )
                }
                // 超时、429、网络瞬断、非 SUCCESS 错误等均不判登出，走有限退避自动恢复。
                recordTransientFailure(error, now: completedAt, detail: AntigravityQuotaClient.describe(run))
                return .failure(error)
            }
        }

        private func handleAuthFailure(
            token: AntigravityCredentials.CLIToken,
            now: Date,
            detail: String
        ) -> CLIResult {
            // 本地仍持有未过期 access_token 且尚未确认登出时，单次登录类报错可能是唤醒 / Keychain / 服务端瞬断；
            // 先按临时失败短退避复检，连续两次仍报登录失效再确认登出并提醒用户。
            if token.isValid(at: now),
               signedOutSignature != token.signature,
               unconfirmedAuthFailureSignature != token.signature
            {
                let error = QuotaError.transport("Antigravity CLI authentication check failed")
                recordTransientFailure(error, now: now, detail: "unconfirmed auth failure: \(detail)")
                unconfirmedAuthFailureSignature = token.signature
                return .failure(error)
            }
            markSignedOut(token.signature, now: now, detail: detail)
            return .signedOut
        }

        private func recordTransientFailure(_ error: QuotaError, now: Date, detail: String? = nil) {
            unconfirmedAuthFailureSignature = nil
            signedOutSignature = nil
            signedOutConfirmCount = 0
            signedOutRetryAfter = nil
            lastError = error
            if error.isRateLimited {
                transientRetryAfter = now.addingTimeInterval(Self.rateLimitCooldown)
            } else {
                transientFailureCount += 1
                let cooldown = QuotaRefreshPolicy.failureCooldown(
                    for: .antigravity,
                    consecutiveFailures: transientFailureCount,
                    error: error
                ) ?? (2 * 60)
                transientRetryAfter = now.addingTimeInterval(cooldown)
            }
            var message = "antigravity CLI fetch failed: \(Redact.message(error.description))"
            if let detail, !detail.isEmpty { message += " (\(detail))" }
            AppLog.warn(.quota, message)
        }

        private func markSignedOut(_ signature: String, now: Date, detail: String? = nil) {
            unconfirmedAuthFailureSignature = nil
            transientFailureCount = 0
            transientRetryAfter = nil
            signedOutSignature = signature
            signedOutConfirmCount += 1
            let cooldown = QuotaRefreshPolicy.failureCooldown(
                for: .antigravity,
                consecutiveFailures: signedOutConfirmCount,
                error: .antigravitySignedOut
            ) ?? (15 * 60)
            signedOutRetryAfter = now.addingTimeInterval(cooldown)
            var message = "antigravity CLI signed out; backing off \(Int(cooldown))s until retry or credential change"
            if let detail, !detail.isEmpty { message += " (\(detail))" }
            AppLog.info(.credentials, message)
        }

        private func resetState() {
            transientFailureCount = 0
            transientRetryAfter = nil
            unconfirmedAuthFailureSignature = nil
            signedOutSignature = nil
            signedOutConfirmCount = 0
            signedOutRetryAfter = nil
        }
    }

    static func cliExecutable(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory home: URL = FileManager.default.homeDirectoryForCurrentUser,
        isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) -> URL? {
        let path = environment["PATH"] ?? ""
        let directories = path.split(separator: ":").map(String.init) + [
            home.appendingPathComponent(".local/bin").path,
            "/opt/homebrew/bin", "/usr/local/bin",
            home.appendingPathComponent(".gemini/bin").path,
            home.appendingPathComponent(".gemini/antigravity/bin").path,
        ]
        return directories.lazy.filter { $0.hasPrefix("/") }.map {
            URL(fileURLWithPath: $0).appendingPathComponent("agy")
        }.first { isExecutable($0.path) }
    }

    /// 按 stdout 判定成败，不要求进程正常退出：agy 可能已经输出完整 JSON，
    /// 却因为收尾、争锁迟迟不退。JSON 不完整时解析不出来，不会把半截数据当成功。
    static func evaluateCLIRun(_ run: CLIRun, fetchedAt: Date = Date()) -> Result<QuotaSnapshot, QuotaError> {
        let stderrText = run.errorData.flatMap { String(data: $0, encoding: .utf8) }?.lowercased() ?? ""
        if let data = run.data,
           let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if root["status"] as? String == "SUCCESS" {
                if let snapshot = parseCLI(root: root, fetchedAt: fetchedAt) {
                    return .success(snapshot)
                }
                if run.exitStatus == 0, !run.timedOut, run.drained {
                    return .failure(.decode("Antigravity CLI quota unavailable"))
                }
                return .failure(.transport("Antigravity CLI quota unavailable"))
            }
            let errDict = root["error"] as? [String: Any]
            let errText = (root["error"] as? String)
                ?? (errDict?["message"] as? String)
                ?? ""
            let status = errDict?["status"] as? String ?? root["status"] as? String ?? ""
            let code = (errDict?["code"] ?? root["code"]).map { String(describing: $0) } ?? ""
            let topMessage = root["message"] as? String ?? ""
            let message = [
                root["response"] as? String ?? "",
                errText,
                status,
                code.isEmpty ? "" : "code: \(code)",
                topMessage,
                stderrText,
            ].joined(separator: " ").lowercased()
            return .failure(classifyFailureText(message, incomplete: run.timedOut || !run.drained || run.exitStatus == nil))
        }
        let stdoutText = run.data.flatMap { String(data: $0, encoding: .utf8) }?.lowercased() ?? ""
        let combined = stdoutText + " " + stderrText
        return .failure(classifyFailureText(combined, incomplete: run.timedOut || !run.drained || run.exitStatus == nil))
    }

    private static func classifyFailureText(_ text: String, incomplete: Bool) -> QuotaError {
        if isRateLimitText(text) {
            return .http(429, "Antigravity CLI quota is rate limited")
        }
        if isInterceptedHTML(text) {
            return .transport("Antigravity CLI quota blocked by proxy")
        }
        if let networkKind = classifyNetworkFailure(text) {
            return .network(networkKind)
        }
        if incomplete || isTransientServiceError(text) {
            return .transport("Antigravity CLI quota unavailable")
        }
        if isAuthFailureText(text) {
            return .antigravitySignedOut
        }
        return .transport("Antigravity CLI quota unavailable")
    }

    private static func isRateLimitText(_ text: String) -> Bool {
        if containsHTTPCode(429, in: text) { return true }
        return [
            "rate limit", "rate_limit", "resource_exhausted", "too many requests",
            "429 too many", "429 resource_exhausted", "(429)", "[429]",
        ].contains(where: text.contains)
    }

    private static func containsHTTPCode(_ code: Int, in text: String) -> Bool {
        let pattern = #"\b(?:http(?:/1\.1|/2)?|status(?:[ _]code)?|code|error):?\s+\#(code)\b"#
        return text.range(of: pattern, options: .regularExpression) != nil
    }

    private static func isInterceptedHTML(_ text: String) -> Bool {
        text.contains("<html") || text.contains("<!doctype")
    }

    private static func classifyNetworkFailure(_ text: String) -> NetworkFailureKind? {
        if ["not connected to internet", "network is unreachable", "no route to host", "network is down"]
            .contains(where: text.contains) {
            return .offline
        }
        if ["x509:", "tls handshake", "certificate signed by unknown authority", "certificate has expired",
            "certificate is not valid", "ssl handshake"].contains(where: text.contains) {
            return .tls
        }
        if ["context deadline exceeded", "i/o timeout", "client.timeout", "operation timed out",
            "connection timed out", "request timed out"].contains(where: text.contains) {
            return .timedOut
        }
        if ["connection refused", "connection reset", "no such host", "dial tcp", "proxyconnect",
            "bad gateway", "unexpected eof", "broken pipe", "cannot connect",
            "network connection was lost", "dns lookup failed", "socks connect"].contains(where: text.contains) {
            return .cannotConnect
        }
        return nil
    }

    private static func isAuthFailureText(_ text: String) -> Bool {
        if containsHTTPCode(401, in: text) { return true }
        return [
            "unauthenticated", "invalid_grant", "not logged in", "not signed in",
            "signed out", "logged out", "not authenticated", "login required",
            "authentication required", "please sign in", "please log in", "sign in again",
            "re-authenticate", "reauthenticate", "token has been expired or revoked",
            "oauth token revoked",
            "401 unauthorized", "401 unauthenticated", "(401)", "[401]",
        ].contains(where: text.contains)
    }

    private static func isTransientServiceError(_ text: String) -> Bool {
        if text.range(of: #"\b5[0-9]{2}\b"#, options: .regularExpression) != nil {
            return true
        }
        return [
            "keychain", "errsec", "interaction is not allowed", "permission denied",
            "operation not permitted", "sandbox", "proxy authentication required",
            "service unavailable", "temporarily unavailable", "internal server error",
        ].contains(where: text.contains)
    }

    private static func isExplicitSignedOutStatusText(_ text: String) -> Bool {
        [
            "not signed in", "not logged in", "signed out", "logged out",
            "not authenticated", "unauthenticated", "login required", "authentication required",
            "please sign in", "please log in", "sign in again",
            "no credentials", "no active login", "invalid_grant",
            "re-authenticate", "reauthenticate",
        ].contains(where: text.contains)
    }

    /// 失败日志用：只描述进程层面发生了什么，不打印 stdout（可能含账号相关内容）。
    private static func describe(_ run: CLIRun) -> String {
        guard let exitStatus = run.exitStatus else { return "did not start or exit" }
        var parts = ["exit \(exitStatus)"]
        if run.timedOut { parts.append("timed out") }
        if !run.drained { parts.append("stdout not drained") }
        if run.data == nil { parts.append("no readable stdout") }
        return parts.joined(separator: ", ")
    }

    private static func runCLI(executable: URL, environment: [String: String]) -> CLIRun {
        runSandboxedCLI(
            executable: executable,
            arguments: ["-p", "/usage", "--output-format", "json", "--log-file", "/dev/null"],
            environment: environment,
            timeout: 30
        )
    }

    /// 在沙箱里执行 `agy login --status`，只读判断登录态。
    private static func checkLoginStatus(executable: URL, environment: [String: String]) -> CLILoginStatus {
        evaluateLoginStatus(runSandboxedCLI(
            executable: executable,
            arguments: ["login", "--status"],
            environment: environment,
            timeout: 10
        ))
    }

    /// 退出码 0 为已登录；退出码 1 仅在输出完整且明确包含未登录语义时判 `.signedOut`。
    /// 明确限流时停止查询并退避。旧版不支持该命令、超时、输出未排空、空输出、钥匙串/网络/代理/5xx 等临时错误一律按 `.unknown` 处理，交由沙箱内 `/usage` 判定。
    static func evaluateLoginStatus(_ run: CLIRun) -> CLILoginStatus {
        guard !run.timedOut, run.drained, let exitStatus = run.exitStatus else { return .unknown }
        if exitStatus == 0 { return .signedIn }
        guard exitStatus == 1 else { return .unknown }
        let text = [run.data, run.errorData].compactMap { $0.flatMap { String(data: $0, encoding: .utf8) } }
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard !text.isEmpty else { return .unknown }
        let unsupported = [
            "unknown command", "unknown flag", "unknown option",
            "usage:", "not defined", "unrecognized",
            "invalid flag", "invalid option", "invalid argument", "invalid command",
        ].contains(where: text.contains)
        if isRateLimitText(text) { return .rateLimited }
        if unsupported || isInterceptedHTML(text) || classifyNetworkFailure(text) != nil || isTransientServiceError(text) {
            return .unknown
        }
        return isExplicitSignedOutStatusText(text) ? .signedOut : .unknown
    }

    private static func runSandboxedCLI(
        executable: URL,
        arguments: [String],
        environment: [String: String],
        timeout: TimeInterval
    ) -> CLIRun {
        // 沙箱不可用时不启动 agy，宁可查不到额度也不让它有机会打开浏览器。
        guard FileManager.default.isExecutableFile(atPath: sandboxExecutable.path) else {
            AppLog.warn(.quota, "antigravity CLI not started: sandbox-exec unavailable")
            return CLIRun(data: nil, errorData: nil, exitStatus: nil, timedOut: false, drained: false)
        }
        let invocation = sandboxedInvocation(executable: executable, arguments: arguments)
        let process = Process()
        process.executableURL = invocation.executable
        process.arguments = invocation.arguments
        var environment = environment
        environment["AGY_CLI_DISABLE_AUTO_UPDATE"] = "true"
        environment["BROWSER"] = "/usr/bin/true"
        for key in ["GEMINI_API_KEY", "GOOGLE_API_KEY", "ANTHROPIC_API_KEY", "OPENAI_API_KEY"] {
            environment.removeValue(forKey: key)
        }
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        let output = Pipe()
        let errorOutput = Pipe()
        process.standardOutput = output
        process.standardError = errorOutput
        let completed = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in completed.signal() }
        do {
            try process.run()
        } catch {
            return CLIRun(data: nil, errorData: nil, exitStatus: nil, timedOut: false, drained: false)
        }
        output.fileHandleForWriting.closeFile()
        errorOutput.fileHandleForWriting.closeFile()

        let buffer = BoundedOutput(limit: 1024 * 1024)
        let errorBuffer = BoundedOutput(limit: 64 * 1024)
        let reader = DispatchGroup()
        reader.enter()
        DispatchQueue.global(qos: .utility).async {
            defer { reader.leave() }
            drain(handle: output.fileHandleForReading, into: buffer) {
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            }
        }
        reader.enter()
        DispatchQueue.global(qos: .utility).async {
            defer { reader.leave() }
            drain(handle: errorOutput.fileHandleForReading, into: errorBuffer, onOverflow: {})
        }

        let timedOut = completed.wait(timeout: .now() + timeout) == .timedOut
        if timedOut {
            process.terminate()
            if completed.wait(timeout: .now() + 0.5) == .timedOut {
                kill(process.processIdentifier, SIGKILL)
                _ = completed.wait(timeout: .now() + 1)
            }
        }
        let drained = reader.wait(timeout: .now() + 1) == .success
        output.fileHandleForReading.closeFile()
        errorOutput.fileHandleForReading.closeFile()
        let exitStatus: Int32? = process.isRunning ? nil : process.terminationStatus
        return CLIRun(
            data: buffer.result(),
            errorData: errorBuffer.result(),
            exitStatus: exitStatus,
            timedOut: timedOut,
            drained: drained
        )
    }

    private static func drain(handle: FileHandle, into buffer: BoundedOutput, onOverflow: () -> Void) {
        do {
            while let chunk = try handle.read(upToCount: 8192), !chunk.isEmpty {
                if !buffer.append(chunk) {
                    onOverflow()
                    break
                }
            }
        } catch {
            buffer.invalidate()
        }
    }

    nonisolated private final class BoundedOutput: @unchecked Sendable {
        private let lock = NSLock()
        private let limit: Int
        private var data = Data()
        private var valid = true

        init(limit: Int) {
            self.limit = limit
        }

        func append(_ chunk: Data) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard valid, data.count + chunk.count <= limit else {
                valid = false
                return false
            }
            data.append(chunk)
            return true
        }

        func invalidate() {
            lock.lock()
            defer { lock.unlock() }
            valid = false
        }

        func result() -> Data? {
            lock.lock()
            defer { lock.unlock() }
            return valid ? data : nil
        }
    }

    // MARK: - Parse

    /// 解析 `agy -p "/usage" --output-format json`（兼容 `/quota` 别名）的结构化输出。
    static func parseCLI(root: [String: Any], fetchedAt: Date = Date()) -> QuotaSnapshot? {
        guard root["status"] as? String == "SUCCESS",
              let command = root["command"] as? [String: Any],
              ["usage", "quota"].contains(command["name"] as? String ?? ""),
              let data = command["data"] as? [String: Any],
              let groups = data["groups"] as? [[String: Any]]
        else { return nil }
        let normalized = groups.map { group -> [String: Any] in
            let buckets = (group["buckets"] as? [[String: Any]] ?? []).map { bucket -> [String: Any] in
                var result = bucket
                result["bucketId"] = bucket["id"]
                result["displayName"] = bucket["name"]
                result["remainingFraction"] = bucket["remaining_fraction"]
                result["resetTime"] = bucket["reset_time"]
                return result
            }
            return ["displayName": group["name"] as? String ?? "", "buckets": buckets]
        }
        let snapshot = parse(root: ["groups": normalized], fetchedAt: fetchedAt).snapshot
        return snapshot.allLimits.isEmpty ? nil : snapshot
    }

    private static let groupedLimitOrder = [
        "gemini-5h", "gemini-weekly", "gemini-carbon-wtu-weekly", "claude-5h", "claude-weekly", "gemini-argon-wtu-weekly",
    ]

    private static func assigningGroupedLimits(_ limits: [QuotaLimit], onto snapshot: inout QuotaSnapshot) {
        let sorted = limits.sorted {
            (groupedLimitOrder.firstIndex(of: $0.id) ?? 99) < (groupedLimitOrder.firstIndex(of: $1.id) ?? 99)
        }
        snapshot.primaryLimit = sorted.first
        snapshot.secondaryLimit = sorted.dropFirst().first
        snapshot.auxiliaryLimits = Array(sorted.dropFirst(2))
    }

    /// 兼容旧缓存中仍把 Argon 放在 primaryLimit 的快照，按当前分组展示顺序重排。
    static func reorderedGroupedSnapshot(_ snapshot: QuotaSnapshot) -> QuotaSnapshot {
        guard snapshot.app == .antigravity,
              snapshot.primaryLimit?.id == "gemini-argon-wtu-weekly"
        else { return snapshot }
        let limits = [snapshot.primaryLimit, snapshot.secondaryLimit].compactMap { $0 } + snapshot.auxiliaryLimits
        guard limits.count > 1 else { return snapshot }
        var updated = snapshot
        assigningGroupedLimits(limits, onto: &updated)
        return updated
    }

    nonisolated static func parse(root: [String: Any], fetchedAt: Date = Date()) -> Fetched {
        let root = root["response"] as? [String: Any] ?? root
        var fiveHour: QuotaWindow?
        var weekly: QuotaWindow?
        var geminiWindow: QuotaWindow?
        var geminiWeekly: QuotaWindow?
        var argonWeekly: QuotaWindow?
        var carbonWeekly: QuotaWindow?
        var claude5h: QuotaWindow?
        var claudeWeekly: QuotaWindow?
        var planType: String?
        var hasGroupedData = false

        if let paid = root["paidTier"] as? [String: Any],
           let paidPlan = paidTierPlanName(paid)
        {
            planType = paidPlan
        } else if let cur = root["currentTier"] as? [String: Any], let id = cur["id"] as? String {
            planType = tierPlanName(id)
        } else if let cur = root["currentTier"] as? String {
            planType = tierPlanName(cur)
        } else if let allowed = root["allowedTiers"] as? [[String: Any]], let first = allowed.first, let id = first["id"] as? String {
            planType = tierPlanName(id)
        } else if let tier = root["tier"] as? [String: Any], let id = tier["id"] as? String {
            planType = tierPlanName(id)
        }

        if let groups = root["groups"] as? [[String: Any]] {
            let parsed = parseGroups(groups, fetchedAt: fetchedAt)
            claude5h = parsed.fiveHour
            claudeWeekly = parsed.weekly
            geminiWindow = parsed.geminiWindow ?? geminiWindow
            geminiWeekly = parsed.geminiWeekly ?? geminiWeekly
            argonWeekly = parsed.argonWeekly
            carbonWeekly = parsed.carbonWeekly
            hasGroupedData = parsed.fiveHour != nil || parsed.weekly != nil
                || parsed.geminiWindow != nil || parsed.geminiWeekly != nil || argonWeekly != nil
                || carbonWeekly != nil
            if planType == nil { planType = parsed.planType }
        }

        if let quota = root["quota"] as? [String: Any] {
            let parsed = parseQuotaDict(quota, fetchedAt: fetchedAt)
            fiveHour = fiveHour ?? parsed.fiveHour
            weekly = weekly ?? parsed.weekly
            geminiWindow = geminiWindow ?? parsed.geminiWindow
            geminiWeekly = geminiWeekly ?? parsed.geminiWeekly
        }
        if let buckets = root["buckets"] as? [[String: Any]] {
            let parsed = parseBuckets(buckets, fetchedAt: fetchedAt)
            fiveHour = parsed.fiveHour ?? fiveHour
            weekly = parsed.weekly ?? weekly
            geminiWindow = parsed.geminiWindow ?? geminiWindow
            geminiWeekly = parsed.geminiWeekly ?? parsed.geminiWeekly
        }
        if fiveHour == nil, weekly == nil, geminiWindow == nil, geminiWeekly == nil, claude5h == nil, claudeWeekly == nil {
            if let info = root["quotaInfo"] as? [String: Any] {
                let parsed = parseQuotaDict(info, fetchedAt: fetchedAt)
                fiveHour = fiveHour ?? parsed.fiveHour
                weekly = weekly ?? parsed.weekly
                geminiWindow = geminiWindow ?? parsed.geminiWindow
                geminiWeekly = geminiWeekly ?? parsed.geminiWeekly
            }
        }

        fiveHour = clearingPlaceholderReset(fiveHour)
        weekly = clearingPlaceholderReset(weekly)
        geminiWindow = clearingPlaceholderReset(geminiWindow)
        geminiWeekly = clearingPlaceholderReset(geminiWeekly)
        argonWeekly = clearingPlaceholderReset(argonWeekly)
        carbonWeekly = clearingPlaceholderReset(carbonWeekly)
        claude5h = clearingPlaceholderReset(claude5h)
        claudeWeekly = clearingPlaceholderReset(claudeWeekly)

        let primaryLimit: QuotaLimit?
        let secondaryLimit: QuotaLimit?
        let auxiliaryLimits: [QuotaLimit]
        if hasGroupedData {
            var limits: [QuotaLimit] = []
            if let geminiWindow {
                limits.append(QuotaLimit(id: "gemini-5h", kind: .fiveHour, displayName: "Gemini 5H", window: geminiWindow, isActive: nil))
            }
            if let geminiWeekly {
                limits.append(QuotaLimit(id: "gemini-weekly", kind: .weekly, displayName: "Gemini WK", window: geminiWeekly, isActive: nil))
            }
            if let carbonWeekly {
                limits.append(QuotaLimit(id: "gemini-carbon-wtu-weekly", kind: .modelWeekly, displayName: "Gemini 4 Carbon", window: carbonWeekly, isActive: nil))
            }
            if let claude5h { limits.append(QuotaLimit(id: "claude-5h", kind: .fiveHour, displayName: "Claude 5H", window: claude5h, isActive: nil)) }
            if let claudeWeekly { limits.append(QuotaLimit(id: "claude-weekly", kind: .weekly, displayName: "Claude WK", window: claudeWeekly, isActive: nil)) }
            if let argonWeekly {
                limits.append(QuotaLimit(id: "gemini-argon-wtu-weekly", kind: .modelWeekly, displayName: "Gemini 4 Argon", window: argonWeekly, isActive: nil))
            }
            primaryLimit = limits.first
            secondaryLimit = limits.dropFirst().first
            auxiliaryLimits = Array(limits.dropFirst(2))
        } else {
            let primaryWindow = fiveHour ?? weekly
            let secondaryWindow = fiveHour != nil ? weekly : nil
            primaryLimit = primaryWindow.map { QuotaLimit.standard(kind: QuotaSnapshot.kind(for: $0, fallback: .fiveHour), window: $0) }
            secondaryLimit = secondaryWindow.map { QuotaLimit.standard(kind: QuotaSnapshot.kind(for: $0, fallback: .weekly), window: $0) }
            auxiliaryLimits = []
        }

        let snapshot = QuotaSnapshot(
            app: .antigravity,
            primaryLimit: primaryLimit,
            secondaryLimit: secondaryLimit,
            auxiliaryLimits: auxiliaryLimits,
            geminiWindow: hasGroupedData ? nil : geminiWindow,
            geminiWeekly: hasGroupedData ? nil : geminiWeekly,
            planType: planType,
            fetchedAt: fetchedAt
        )
        let account = AntigravityAccount(email: nil, planType: planType, source: .cliToken)
        return Fetched(snapshot: snapshot, account: account)
    }

    // MARK: - Groups & buckets parser

    private struct GroupParsed {
        var fiveHour: QuotaWindow?
        var weekly: QuotaWindow?
        var geminiWindow: QuotaWindow?
        var geminiWeekly: QuotaWindow?
        var argonWeekly: QuotaWindow?
        var carbonWeekly: QuotaWindow?
        var planType: String?
    }

    private static func isGeminiBucket(id: String, groupName: String) -> Bool {
        if id.hasPrefix("gemini") { return true }
        if id.hasPrefix("3p") || id.hasPrefix("third") || id.hasPrefix("claude") || id.hasPrefix("gpt") {
            return false
        }
        return groupName.contains("gemini")
    }

    private static func parseGroups(_ groups: [[String: Any]], fetchedAt: Date) -> GroupParsed {
        var result = GroupParsed()
        var disabledFiveHour = false
        var disabledGeminiFiveHour = false
        for group in groups {
            guard let groupBuckets = group["buckets"] as? [[String: Any]] else { continue }
            let groupName = ((group["displayName"] as? String) ?? "").lowercased()
            for bucket in groupBuckets {
                let id = (bucket["bucketId"] as? String ?? "").lowercased()
                let name = (bucket["displayName"] as? String ?? "").lowercased()
                let windowTag = (bucket["window"] as? String ?? "").lowercased()
                let isGemini = isGeminiBucket(id: id, groupName: groupName)
                let isWeekly = id.contains("week") || windowTag.contains("week") || name.contains("week")
                let isFiveHour = windowTag == "5h"
                    || id.contains("5h")
                    || name.contains("5h")
                    || name.contains("5-hour")
                    || name.contains("5 hour")
                    || name.contains("five hour")

                if bucket["disabled"] as? Bool == true {
                    if id != "gemini-argon-wtu-weekly", id != "gemini-carbon-wtu-weekly", !isWeekly, isFiveHour {
                        if isGemini {
                            disabledGeminiFiveHour = true
                        } else {
                            disabledFiveHour = true
                        }
                    }
                    continue
                }

                guard let remaining = remainingFraction(in: bucket), remaining.isFinite,
                      (0...1).contains(remaining) else { continue }
                let reset = resetDate(value: bucket["resetTime"])

                if id == "gemini-argon-wtu-weekly" {
                    adoptMin(&result.argonWeekly, remaining: remaining, reset: reset, windowSeconds: 7 * 24 * 3600)
                    continue
                }
                if id == "gemini-carbon-wtu-weekly" {
                    adoptMin(&result.carbonWeekly, remaining: remaining, reset: reset, windowSeconds: 7 * 24 * 3600)
                    continue
                }

                if isGemini {
                    if isWeekly {
                        adoptMin(&result.geminiWeekly, remaining: remaining, reset: reset, windowSeconds: 7 * 24 * 3600)
                    } else {
                        adoptMin(&result.geminiWindow, remaining: remaining, reset: reset, windowSeconds: 5 * 3600)
                    }
                } else if isWeekly {
                    adoptMin(&result.weekly, remaining: remaining, reset: reset, windowSeconds: 7 * 24 * 3600)
                } else {
                    adoptMin(&result.fiveHour, remaining: remaining, reset: reset, windowSeconds: 5 * 3600)
                }
            }
        }
        // 周额度用尽后，官方会把同组 5 小时桶置为 disabled（且仍带 remaining_fraction=1、reset_time=nil）。
        // 这时保留 5 小时行并标记为受周限停用，未达周限或非 5 小时禁用桶仍跳过。
        if result.fiveHour == nil, disabledFiveHour,
           let weekly = result.weekly, weekly.remainingPercent <= 0.01
        {
            result.fiveHour = .cappedByWeeklyLimit(windowSeconds: 5 * 3600)
        }
        if result.geminiWindow == nil, disabledGeminiFiveHour,
           let geminiWeekly = result.geminiWeekly, geminiWeekly.remainingPercent <= 0.01
        {
            result.geminiWindow = .cappedByWeeklyLimit(windowSeconds: 5 * 3600)
        }
        return result
    }

    private static func bucketFamily(_ bucket: [String: Any]) -> Family {
        let model = (bucket["modelId"] as? String ?? bucket["model"] as? String ?? "").lowercased()
        let bucketID = (bucket["bucketId"] as? String ?? "").lowercased()
        if model.contains("gemini") || model.contains("tab_") || model.contains("chat_") {
            return bucketID.contains("week") || bucketID.contains("weekly") ? .geminiWeekly : .geminiWindow
        }
        if bucketID.contains("week") || bucketID.contains("weekly") { return .weekly }
        if model.contains("claude") || model.contains("gpt") || model.contains("opus") || model.contains("sonnet") { return .thirdPartyWindow }
        return .internalPlaceholder
    }

    private enum Family {
        case weekly
        case geminiWeekly
        case geminiWindow
        case thirdPartyWindow
        case internalPlaceholder
    }

    private static func parseBuckets(_ buckets: [[String: Any]], fetchedAt: Date) -> GroupParsed {
        var result = GroupParsed()
        for bucket in buckets {
            guard let remaining = remainingFraction(in: bucket) else { continue }
            let family = bucketFamily(bucket)
            guard family != .internalPlaceholder else { continue }
            let reset = resetDate(value: bucket["resetTime"] ?? bucket["reset_time"])
            if remaining >= 1.0, reset == nil { continue }
            switch family {
            case .weekly:
                adoptMin(&result.weekly, remaining: remaining, reset: reset, windowSeconds: 7 * 24 * 3600)
            case .geminiWeekly:
                adoptMin(&result.geminiWeekly, remaining: remaining, reset: reset, windowSeconds: 7 * 24 * 3600)
            case .geminiWindow:
                adoptMin(&result.geminiWindow, remaining: remaining, reset: reset, windowSeconds: 5 * 3600)
            case .thirdPartyWindow:
                adoptMin(&result.fiveHour, remaining: remaining, reset: reset, windowSeconds: 5 * 3600)
            case .internalPlaceholder:
                continue
            }
        }
        return result
    }

    private static func adoptMin(_ slot: inout QuotaWindow?, remaining: Double, reset: Date?, windowSeconds: Int?) {
        guard let existing = slot else {
            slot = QuotaWindow(usedPercent: max(0, min(100, 100 - remaining * 100)), resetsAt: reset, windowSeconds: windowSeconds)
            return
        }
        if remaining < existing.remainingPercent / 100 {
            slot = QuotaWindow(usedPercent: max(0, min(100, 100 - remaining * 100)), resetsAt: reset, windowSeconds: windowSeconds)
        } else if remaining == existing.remainingPercent / 100, existing.resetsAt == nil, reset != nil {
            slot = QuotaWindow(usedPercent: max(0, min(100, 100 - remaining * 100)), resetsAt: reset, windowSeconds: windowSeconds)
        }
    }

    private static func parseQuotaDict(_ dict: [String: Any], fetchedAt: Date) -> GroupParsed {
        var result = GroupParsed()
        for (k, v) in dict {
            guard let bucket = v as? [String: Any], let remaining = remainingFraction(in: bucket) else { continue }
            let key = k.lowercased()
            let reset = resetDate(value: bucket["resetTime"] ?? bucket["reset_time"])
            let isWeekly = key.contains("week")
            let windowSecs: Int = isWeekly ? 7 * 24 * 3600 : 5 * 3600
            let window = QuotaWindow(usedPercent: max(0, min(100, 100 - remaining * 100)), resetsAt: reset, windowSeconds: windowSecs)
            if key.contains("gemini") {
                if key.contains("week") { result.geminiWeekly = window } else { result.geminiWindow = window }
            } else {
                if key.contains("week") { result.weekly = window } else { result.fiveHour = window }
            }
        }
        return result
    }

    // MARK: - Helpers

    /// 窗口在首次使用后才开始计时。未开始时服务端仍会返回占位 `resetTime`
    /// （有时是「请求时刻 + 窗口时长」，有时在旧周期刚结束的过渡期内直接沿用「上一轮重置时刻 + 窗口时长」）。
    /// 只要用量为 0 即视为尚未真正开启计时，统一清空 `resetsAt`，界面据此显示「尚未使用」，
    /// 与 `QuotaCycleStore` 按 `usedPercent <= 0` 不建周期保持一致。
    private static func clearingPlaceholderReset(_ window: QuotaWindow?) -> QuotaWindow? {
        guard var window, window.usedPercent == 0 else { return window }
        window.resetsAt = nil
        return window
    }

    private static func remainingFraction(in bucket: [String: Any]) -> Double? {
        if let v = bucket["remainingFraction"] as? Double { return v }
        if let v = bucket["remaining_fraction"] as? Double { return v }
        if let v = bucket["remaining"] as? Double { return v > 1 ? v / 100 : v }
        if let v = bucket["remainingPercent"] as? Double { return 1 - v / 100 }
        if let s = bucket["remainingFraction"] as? String, let d = Double(s) { return d }
        if let n = bucket["remainingFraction"] as? NSNumber { return n.doubleValue }
        if let used = bucket["usedPercent"] as? Double { return 1 - used / 100 }
        return nil
    }

    private static func tierPlanName(_ id: String) -> String {
        id == "free-tier" ? "Free" : id
    }

    private static func paidTierPlanName(_ tier: [String: Any]) -> String? {
        if let id = nonEmpty(tier["id"] as? String), id == "free-tier" { return tierPlanName(id) }
        return nonEmpty(tier["name"] as? String) ?? nonEmpty(tier["id"] as? String)
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else {
            return nil
        }
        return value
    }

    private static func resetDate(value: Any?) -> Date? {
        if let s = value as? String {
            let iso = ISO8601DateFormatter()
            iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let d = iso.date(from: s) {
                guard d.timeIntervalSince1970 > 0 else { return nil }
                return d
            }
            iso.formatOptions = [.withInternetDateTime]
            if let d = iso.date(from: s) {
                guard d.timeIntervalSince1970 > 0 else { return nil }
                return d
            }
            if let n = Double(s) {
                guard n > 0 else { return nil }
                return Date(timeIntervalSince1970: n > 1e12 ? n / 1000 : n)
            }
        }
        if let n = value as? Double {
            guard n > 0 else { return nil }
            return Date(timeIntervalSince1970: n > 1e12 ? n / 1000 : n)
        }
        if let n = value as? Int {
            guard n > 0 else { return nil }
            return Date(timeIntervalSince1970: Double(n) > 1e12 ? Double(n) / 1000 : Double(n))
        }
        return nil
    }
}
