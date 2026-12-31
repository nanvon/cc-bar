import CoreServices
import Foundation
import os

/// 解析软链接链的最终指向，不要求目标实际存在；断链返回预期的目标路径。
private nonisolated func unresolvedSymlinkDestination(of url: URL) -> URL? {
    let fileManager = FileManager.default
    var current = url
    var visited = Set<String>()
    var followedLink = false
    while visited.insert(current.path).inserted {
        guard let destination = try? fileManager.destinationOfSymbolicLink(atPath: current.path) else {
            return followedLink ? current : nil
        }
        followedLink = true
        let next: URL
        if destination.hasPrefix("/") {
            next = URL(fileURLWithPath: destination)
        } else {
            next = URL(fileURLWithPath: destination, relativeTo: current.deletingLastPathComponent())
        }
        current = next.standardizedFileURL
    }
    return nil
}

/// FSEvents 回调跑在后台队列，用锁盒子承接，避免每个事件都往主 actor 跳一次。
/// 初值 true：stream 尚未起来时门控直接放行。
/// 刻意放在顶层而非嵌套进 `UsageLogWatcher`：嵌套类型会继承外层的 `@MainActor`
/// 隔离，而这个盒子必须能在 FSEvents 的后台回调里直接访问。
private final class UsageLogChangeFlag: Sendable {
    private nonisolated struct State: Sendable {
        var changed = true
        var matcher = UsageLogPathMatcher(directories: [], files: [])
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func updateMatcher(_ matcher: UsageLogPathMatcher) {
        state.withLock {
            $0.matcher = matcher
            $0.changed = true
        }
    }

    func mark() {
        state.withLock { $0.changed = true }
    }

    /// FSEvents 回调入口：只有本批事件里有用量日志相关的路径才置位。
    func handle(paths: [String], flags: [FSEventStreamEventFlags]) {
        state.withLock {
            if $0.matcher.shouldMark(paths: paths, flags: flags) { $0.changed = true }
        }
    }

    /// 读取并清零。
    func consume() -> Bool {
        state.withLock { value in
            let current = value.changed
            value.changed = false
            return current
        }
    }
}

/// 判断 FSEvents 上报的路径是否属于扫描器实际读取的日志。
///
/// 监听仍落在 provider 顶层目录（子目录可能尚未创建），但顶层目录里大部分写入与用量无关
/// （设置、缓存、shell 快照、锁文件等）。尤其 SQLite 只读打开 `opencode.db` 也会改写同目录的
/// `-shm`：不过滤的话，CCBar 自己的每次扫描都会让下一轮门控放行，门控形同虚设。
nonisolated struct UsageLogPathMatcher: Sendable {
    /// Antigravity 标题摘要文件（包含 `-wal`）。
    private static let antigravitySummaryFileNames: Set<String> = [
        "agyhub_summaries_proto.pb",
        "jetbox_summaries_proto.pb",
        "conversation_summaries.db",
        "conversation_summaries.db-wal",
    ]

    /// 日志目录：路径等于它或位于其下即命中。
    let directories: [String]
    /// 精确文件路径。
    let files: Set<String>
    /// SQLite 库所在目录（Antigravity 每个对话一个库）：其下除 `-shm` 外的写入都算变化。
    var databaseDirectories: [String] = []
    /// 动态扩展的 Antigravity 父目录（如 T3 Code）：其下仅放行 conversations/annotations/摘要库，过滤 log、cache 与 `-shm`。
    var dynamicAntigravityParents: [String] = []

    static func standard(
        roots: UsageScanRoots = .production,
        apps: Set<UsageApp> = Set(UsageApp.localApps)
    ) -> UsageLogPathMatcher {
        var directories: [URL] = []
        if apps.contains(.claude) { directories.append(roots.claudeRoot) }
        if apps.contains(.codex) { directories.append(contentsOf: roots.codexRoots) }
        if apps.contains(.pi) { directories.append(roots.piRoot) }
        if apps.contains(.dsh) { directories.append(contentsOf: roots.dshRoots) }
        let antigravityRoots = apps.contains(.antigravity) ? roots.antigravityRoots : []
        directories.append(contentsOf: antigravityRoots.map { $0.appendingPathComponent("annotations") })
        // Orca 的 agy 会话根会随新对话出现：监听父目录本身，子目录里的写入都算变化。
        directories.append(contentsOf: antigravityRoots.filter {
            AntigravityScanner.isOrcaSessionsDirectory($0)
        })
        let t3Parents = antigravityRoots.filter { AntigravityScanner.isT3ProvidersDirectory($0) }
        // 只认数据库本体和 WAL；`-shm` 读者也会写，不代表有新数据。
        let database = roots.opencodeDatabaseURL
        var files = antigravityRoots.flatMap { root in
            antigravitySummaryFileNames.map { root.appendingPathComponent($0) }
        }
        if apps.contains(.opencode) {
            files.append(database)
            files.append(database.deletingLastPathComponent()
                .appendingPathComponent(database.lastPathComponent + "-wal"))
        }
        if apps.contains(.claude) || apps.contains(.antigravity) {
            files.append(roots.kettuSessionsURL)
        }
        let bridgeRoots = apps.contains(.antigravity) ? roots.antigravityBridgeRoots : []
        return UsageLogPathMatcher(
            directories: pathVariants(directories),
            files: Set(pathVariants(files)),
            databaseDirectories: pathVariants(
                AntigravityScanner.conversationDirectories(roots: antigravityRoots + bridgeRoots)
            ),
            dynamicAntigravityParents: pathVariants(t3Parents)
        )
    }

    /// FSEvents 可能上报软链接路径或解析后的真实路径；断链还要保留预期目标，
    /// 否则 App 启动时外置盘未挂载、稍后才挂载时，真实路径事件会被过滤掉。
    static func pathVariants(_ urls: [URL]) -> [String] {
        var paths = Set<String>()
        for url in urls {
            paths.insert(url.path)
            paths.insert(url.resolvingSymlinksInPath().path)
            if let destination = unresolvedSymlinkDestination(of: url) {
                paths.insert(destination.path)
                paths.insert(destination.resolvingSymlinksInPath().path)
            }
        }
        return Array(paths)
    }

    func matches(_ path: String) -> Bool {
        if files.contains(path) { return true }
        if !path.hasSuffix("-shm"), databaseDirectories.contains(where: { path.hasPrefix($0 + "/") }) {
            return true
        }
        if !path.hasSuffix("-shm"), dynamicAntigravityParents.contains(where: { parent in
            guard path.hasPrefix(parent + "/") else { return false }
            let relative = String(path.dropFirst(parent.count + 1))
            if relative == "conversations" || relative.hasSuffix("/conversations") || relative.contains("/conversations/") {
                return true
            }
            if relative == "annotations" || relative.hasSuffix("/annotations") || relative.contains("/annotations/") {
                return true
            }
            let fileName = (relative as NSString).lastPathComponent
            return Self.antigravitySummaryFileNames.contains(fileName)
        }) {
            return true
        }
        return directories.contains { path == $0 || path.hasPrefix($0 + "/") }
    }

    /// 事件被合并或丢弃、监听根被移动时无法确定具体路径，按有变化处理。
    func shouldMark(paths: [String], flags: [FSEventStreamEventFlags]) -> Bool {
        guard paths.count == flags.count else { return true }
        let uncertain = FSEventStreamEventFlags(
            kFSEventStreamEventFlagMustScanSubDirs
                | kFSEventStreamEventFlagUserDropped
                | kFSEventStreamEventFlagKernelDropped
                | kFSEventStreamEventFlagRootChanged
        )
        return zip(paths, flags).contains { path, flag in
            flag & uncertain != 0 || matches(path)
        }
    }
}

/// 本地日志目录的变化门控。
///
/// 周期用量扫描原本每轮都会递归枚举全部日志目录并逐文件取 mtime/size——本机实测
/// 2535 个 jsonl / 314 个目录，5 分钟一轮就是每天约 180 万次 stat，绝大多数轮次
/// 一个字节都没变。这里用 FSEvents 监听日志根目录，只有真的发生过写入才让那一轮
/// 扫描继续。
///
/// **失败一律退化成「每轮都扫」**：stream 起不来、路径不存在、事件漏报，都只会让
/// 门控多放行，不会让数据停更。另外无论有没有事件，超过 `maxSkipInterval` 必定
/// 强制扫一次兜底。
@MainActor
final class UsageLogWatcher {
    static let shared = UsageLogWatcher()

    /// 即使一个事件都没收到，也至少这么久做一次完整扫描。
    /// FSEvents 可能因权限、卷类型或事件合并而漏报，兜底保证数据不会停更。
    private static let maxSkipInterval: TimeInterval = 30 * 60

    /// 事件合并窗口。门控本身不需要低延迟（扫描周期是分钟级），
    /// 窗口给大一点可以把一次编码会话里的密集写入合并成很少的几次回调。
    private static let latency: CFTimeInterval = 2.0

    private let changeFlag = UsageLogChangeFlag()
    private let queue = DispatchQueue(label: "com.ccbar.usage-log-watcher", qos: .utility)
    private var stream: FSEventStreamRef?
    /// 已成功纳入监听的路径；用于判断是否有新出现的日志根需要重建 stream。
    private var watchedRoots: Set<String> = []
    private var enabledApps: Set<UsageApp> = []
    private var lastScanStartedAt: Date?
    private var suspendedForTermination = false

    private init() {}

    /// 各扫描器的日志根。监听的是 provider 的顶层目录而不是精确的 sessions 子目录：
    /// 子目录可能尚未创建，而 FSEvents 只监听创建 stream 时已存在的路径。
    /// 顶层目录里的无关写入由 `UsageLogPathMatcher` 按文件路径过滤掉。
    nonisolated static func candidateRoots(
        apps: Set<UsageApp>,
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> [String] {
        let candidates: [(UsageApp, String)] = [
            (.claude, ".claude"),
            (.claude, ".claude/projects"),
            (.codex, ".codex"),
            (.codex, ".codex/sessions"),
            (.codex, ".codex/archived_sessions"),
            (.pi, ".pi"),
            (.pi, ".pi/agent/sessions"),
            (.opencode, ".local/share/opencode"),
            // DSH：默认根 `~/.dsh/sessions`，这里监听顶层目录（sessions 可能尚未创建）。
            (.dsh, ".dsh"),
            // DS Bot：模型类 Bot 的会话写在 `~/.ds-bot/sessions`，与 DSH 共用格式，监听顶层目录。
            (.dsh, ".ds-bot"),
            // Antigravity：`~/.gemini/antigravity*/conversations` 与 `~/.config/antigravity`。
            (.antigravity, ".gemini"),
            (.antigravity, ".config/antigravity"),
            // Orca 的 agy 会话数据根，子目录按会话创建。
            (.antigravity, "Library/Application Support/orca/agy-sessions"),
            // T3 Code 的 agy Provider 数据根，按实例哈希和运行时目录展开。
            (.antigravity, ".t3/userdata/providers/antigravity"),
            // Magpie 的 agy 插件数据根。
            (.antigravity, ".local/state/magpie-agy-bridge/agy-home"),
        ]
        var urls = candidates.compactMap { app, path in
            apps.contains(app) ? home.appendingPathComponent(path, isDirectory: true) : nil
        }
        if apps.contains(.claude) || apps.contains(.antigravity) {
            urls.append(home.appendingPathComponent("Library/Application Support/Kettu/state", isDirectory: true))
        }
        return UsageLogPathMatcher.pathVariants(urls)
    }

    func updateSources(_ apps: Set<UsageApp>) {
        guard apps != enabledApps else { return }
        enabledApps = apps
        stopStream()
        changeFlag.updateMatcher(.standard(apps: apps))
        if !apps.isEmpty, !suspendedForTermination { startIfNeeded() }
    }

    /// 周期扫描的门控：返回 true 表示这一轮应该真的扫。
    /// 标记在扫描**开始前**清零，扫描期间产生的新事件会重新置位、由下一轮接手。
    func shouldScan(apps: Set<UsageApp>, now: Date = Date()) -> Bool {
        guard !suspendedForTermination else { return false }
        if apps == enabledApps {
            if !apps.isEmpty { startIfNeeded() }
        } else {
            updateSources(apps)
        }
        guard !apps.isEmpty else { return false }
        let forced = lastScanStartedAt.map { now.timeIntervalSince($0) >= Self.maxSkipInterval } ?? true
        let changed = changeFlag.consume()
        guard changed || forced else { return false }
        lastScanStartedAt = now
        return true
    }

    /// 扫描留下了还没读完的内容（例如末尾仍在写的消息）：下一轮周期扫描不受门控跳过。
    func requestRescan() {
        changeFlag.mark()
    }

    func suspendForTermination() {
        suspendedForTermination = true
        stopStream()
    }

    func resumeAfterCancelledTermination() {
        suspendedForTermination = false
        changeFlag.mark()
        if !enabledApps.isEmpty { startIfNeeded() }
    }

    // MARK: - FSEvents

    private func startIfNeeded() {
        let existing = Set(Self.candidateRoots(apps: enabledApps).filter {
            FileManager.default.fileExists(atPath: $0)
        })
        guard !existing.isEmpty else {
            // 一个日志根都没有：没什么可监听的，门控保持放行由扫描器自己发现空目录。
            stopStream()
            changeFlag.mark()
            return
        }
        // 已在监听且没有新出现的根 → 无需重建。
        if stream != nil, existing == watchedRoots { return }

        // 启动后新建软链接或稍后挂载时，除了重建 stream，
        // 匹配规则也要重新收集解析后的目标路径。
        changeFlag.updateMatcher(.standard(apps: enabledApps))
        stopStream()
        // context 被 FSEventStreamCreate 拷贝，栈上的临时变量即可；
        // info 指向的盒子由本单例强持有，因此 retain/release 留空。
        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(changeFlag).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )

        let callback: FSEventStreamCallback = { _, info, count, eventPaths, eventFlags, _ in
            guard let info else { return }
            let sink = Unmanaged<UsageLogChangeFlag>.fromOpaque(info).takeUnretainedValue()
            // UseCFTypes：eventPaths 是 CFArray<CFString>。取不到路径时按有变化处理。
            guard let paths = unsafeBitCast(eventPaths, to: NSArray.self) as? [String] else {
                sink.mark()
                return
            }
            let flags = Array(UnsafeBufferPointer(start: eventFlags, count: count))
            sink.handle(paths: paths, flags: flags)
        }

        guard let created = FSEventStreamCreate(
            kCFAllocatorDefault,
            callback,
            &context,
            Array(existing) as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            Self.latency,
            // WatchRoot：日志根被整体移动/重建时收到通知，不至于一直盯着旧 inode。
            // FileEvents + UseCFTypes：逐文件上报路径，供 UsageLogPathMatcher 过滤无关写入。
            UInt32(
                kFSEventStreamCreateFlagWatchRoot
                    | kFSEventStreamCreateFlagFileEvents
                    | kFSEventStreamCreateFlagUseCFTypes
            )
        ) else {
            // 建流失败：保持放行，行为与没有门控时一致。
            changeFlag.mark()
            AppLog.warn(.usage, "FSEventStreamCreate failed; falling back to full scan each cycle")
            return
        }

        FSEventStreamSetDispatchQueue(created, queue)
        guard FSEventStreamStart(created) else {
            FSEventStreamInvalidate(created)
            FSEventStreamRelease(created)
            changeFlag.mark()
            AppLog.warn(.usage, "FSEventStreamStart failed; falling back to full scan each cycle")
            return
        }
        stream = created
        watchedRoots = existing
        // 建流之前发生的写入不会补发，先放行一轮把差量扫进来。
        changeFlag.mark()
    }

    private func stopStream() {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
        watchedRoots = []
    }
}
